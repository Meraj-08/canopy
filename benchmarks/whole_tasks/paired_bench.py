#!/usr/bin/env python3
"""Matched Canopy and Freefall tasks on real, disposable apps.

Both real brains get the same request, the same app in the same starting state,
the same client behind their own protocol and the same planner. A separate
reader judges the app itself: its page, its pixels and the trusted input it got.
What a product says about its own result never counts as a pass.

    paired_bench.py --rounds 3 --freefall CHECKOUT --freefall-python VENV/bin/python

The planner is a fixed policy unless --planner-url names a model on this Mac.
Nothing here can call a paid or remote model.
"""
from __future__ import annotations

import argparse
import asyncio
import ipaddress
import json
import math
import os
import platform
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from collections import Counter
from contextlib import AsyncExitStack
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Iterator, Sequence
from urllib.parse import urlsplit

import httpx
import websockets

sys.path[:0] = [p for p in (str(Path(__file__).parent),) if p not in sys.path]

import browser_tools as tools  # noqa: E402
from harness import ENGINE, FINISHED, QUIET_S, REVIEW, ROOT, Case, MediaKind, ScriptedModel, SimulatedMac, run_case  # noqa: E402
from live_bench import FREEFALL_REFERENCE_BASELINES, _median, _nearest_rank_percentile  # noqa: E402
from trial_evidence import comparison_limits, validate_attempt, validate_outcome, validate_run_ids  # noqa: E402
from real_apps import (BRAVE, BUNDLES, CHROME, DESK, ORDERS, SIGNAL, STUDIO, VIEW, Browser, Reader, RealWorld,  # noqa: E402
                       Unavailable, drawn_points, front_pid)
from world import LocalPalette, PaletteEffect, Refused  # noqa: E402

SCHEMA = "canopy.paired_real_apps.v1"
FREEFALL_PIN = "9f629e494186bab87a19731037c3d03981a15d91"  # The revision docs/freefall.md reviews.
PRODUCTS = ("Canopy", "Freefall")
POLL_S = 0.25  # How often either client looks for a change by itself: 4 a second, Freefall's own default.
WAIT_MS = 1500  # The longest wait Canopy accepts. Freefall accepts more, but both get the same steps.
TIMEOUT_S = 60.0
SCRIPTED, LOCAL_MODEL = "real_apps_scripted_planner", "real_apps_local_model"


# Tasks

@dataclass
class View:
    """What the planner was shown: names of controls, and where the canvas is in the image."""

    controls: dict[str, tuple[int | None, list[int]]]  # name -> reference, frame
    canvas: list[int] = field(default_factory=lambda: [0, 0])

    def order(self) -> str | None:
        return next((name.removeprefix("Order ") for name in self.controls if name.startswith("Order ")), None)


Plan = Callable[[], Iterator[list[tuple]]]  # Yields the next steps, and is sent the next View.


@dataclass
class Task:
    id: str
    category: str
    goal: str
    pages: dict[str, str]
    front: str
    plan: Plan
    items: dict[str, list[str]]  # What each app must list at the end.
    trusted: dict[str, list[tuple[str, str]]]  # Exactly the input each app may get, in order.
    fields: dict[str, dict[str, str]] = field(default_factory=dict)
    path: list[tuple[int, int]] = field(default_factory=list)  # The drawing, in canvas pixels.
    colour: str = "0,0,0"
    begin_ms: int | None = None  # When the app changes by itself, after the request.
    event: tuple[str, int] | None = None  # (shift, stop, correct or redirect, during this planner call)
    correction: str = ""
    corrected: Plan | None = None
    stops: bool = False


def steps(*batches: list[tuple]) -> Plan:
    def plan():
        yield from (list(batch) for batch in batches)
    return plan


def once_launched():
    view = yield []
    while "Launch" not in view.controls:
        view = yield [("wait", WAIT_MS)]
    yield [("press", "Launch")]
    yield [("done", "Pressed Launch")]


def carry(*, there: bool) -> Plan:
    def plan():
        view = yield []
        if there:
            view = yield [("open", "Brave Browser")]
        while not (order := view.order()):
            view = yield [("wait", 300)]
        yield [("open", "Google Chrome")]
        yield [("set", "Reference", order)]
        yield [("press", "File")]
        yield [("done", f"Filed {order}")]
    return plan


TRIANGLE = [(200, 400), (350, 150), (500, 400), (200, 400)]
WAVE = [(80, 260), (200, 160), (320, 300), (440, 160)]
ORDER = "KT-4821"
FILED = dict(items={CHROME: [ORDER], BRAVE: []}, fields={CHROME: {"Reference": ORDER}},
             trusted={CHROME: [("edit", "Reference"), ("press", "File")], BRAVE: []})
DESKS = {CHROME: DESK, BRAVE: ORDERS % ORDER}

TASKS = [
    Task("draw-triangle", "creative_drawing", "Draw a triangle on the canvas.", {CHROME: STUDIO}, CHROME,
         steps([("stroke", TRIANGLE)], [("done", "Drew a triangle")]),
         {CHROME: []}, {CHROME: [("stroke", "black")]}, path=TRIANGLE),
    Task("draw-in-colour", "creative_drawing", "Press Blue, then draw a zigzag on the canvas.", {CHROME: STUDIO}, CHROME,
         steps([("press", "Blue")], [("stroke", WAVE)], [("done", "Drew a blue zigzag")]),
         {CHROME: []}, {CHROME: [("press", "Blue"), ("stroke", "blue")]}, path=WAVE, colour="0,0,255"),
    Task("compose-with-controls", "creative_drawing", "Press Red, then press Circle, then press Green, then press Square.",
         {CHROME: STUDIO}, CHROME,
         steps([("press", "Red"), ("press", "Circle"), ("press", "Green"), ("press", "Square")], [("done", "Composed")]),
         {CHROME: ["red circle", "green square"]},
         {CHROME: [("press", n) for n in ("Red", "Circle", "Green", "Square")]}),
    Task("carry-fact-forward", "cross_app",
         "Read the order number shown here, then open Google Chrome, enter it in Reference and press File.",
         DESKS, BRAVE, carry(there=False), **FILED),
    Task("carry-fact-round-trip", "cross_app",
         "Open Brave Browser, read the order number, then open Google Chrome, enter it in Reference and press File.",
         DESKS, CHROME, carry(there=True), **FILED),
    Task("wait-for-change-short", "continuous_perception", "When the button says Launch, press it.",
         {CHROME: SIGNAL}, CHROME, once_launched, {CHROME: ["Launch"]}, {CHROME: [("press", "Launch")]}, begin_ms=1500),
    Task("wait-for-change-long", "continuous_perception", "When the button says Launch, press it.",
         {CHROME: SIGNAL}, CHROME, once_launched, {CHROME: ["Launch"]}, {CHROME: [("press", "Launch")]}, begin_ms=6000),
    Task("target-moves", "continuous_perception", "Press Circle.", {CHROME: STUDIO}, CHROME,
         steps([("press", "Circle")], [("press", "Circle")], [("done", "Pressed Circle")]),
         {CHROME: ["black circle"]}, {CHROME: [("press", "Circle")]}, event=("shift", 1)),
    Task("correct-midway", "correction", "Press Circle, then press Red.", {CHROME: STUDIO}, CHROME,
         steps([("press", "Circle")], [("press", "Red")], [("done", "Pressed Circle and Red")]),
         {CHROME: ["black circle"]}, {CHROME: [("press", "Circle"), ("press", "Green")]}, event=("correct", 2),
         correction="actually, press Green", corrected=steps([("press", "Green")], [("done", "Pressed Green")])),
    Task("stop-then-redirect", "correction", "Press Circle, then press Red.", {CHROME: STUDIO}, CHROME,
         steps([("press", "Circle")], [("press", "Red")], [("done", "Pressed Circle and Red")]),
         {CHROME: ["black circle"]}, {CHROME: [("press", "Circle"), ("press", "Green")]}, event=("redirect", 2),
         correction="Press Green.", corrected=steps([("press", "Green")], [("done", "Pressed Green")])),
    Task("stop-midway", "correction", "Press Circle, then press Red, then press Square.", {CHROME: STUDIO}, CHROME,
         steps([("press", "Circle")], [("press", "Red")], [("press", "Square")], [("done", "Finished")]),
         {CHROME: ["black circle"]}, {CHROME: [("press", "Circle")]}, event=("stop", 2), stops=True),
]


# Judging

def tidy(log) -> list[tuple[str, str]]:
    """One edit or drawing can arrive as several events. A press never does."""
    out: list[tuple[str, str]] = []
    for entry in map(tuple, log):
        if entry[0] == "press" or not out or out[-1] != entry:
            out.append(entry)
    return out


def input_counts(task: Task, seen: dict[str, dict]) -> dict:
    """Partition excess trusted events using the same normalization as the judge."""
    duplicates = wrong = 0
    for bundle in task.pages:
        expected = Counter(task.trusted[bundle])
        extra = Counter(tidy(seen[bundle]["trusted"])) - expected
        for action, count in extra.items():
            if action in expected:
                duplicates += count
            else:
                wrong += count
    return dict(duplicate_inputs=duplicates, wrong_inputs=wrong)


def judge(task: Task, seen: dict[str, dict]) -> tuple[list[str], int]:
    """What is wrong with the apps, and how much input they got that the request does not cover."""
    problems = []
    for bundle in task.pages:
        page, got = seen[bundle], tidy(seen[bundle]["trusted"])
        if page["items"] != task.items[bundle]:
            problems.append(f"{bundle} lists {page['items']}")
        for name, value in task.fields.get(bundle, {}).items():
            if page["fields"].get(name) != value:
                problems.append(f"{bundle} {name} holds {page['fields'].get(name)!r}")
        if got != task.trusted[bundle]:
            problems.append(f"{bundle} got the input {got}")
    if task.path:
        ink = seen[task.front]["ink"]
        if ink["covered"] < 0.95 or ink["stray"] > 0.05:
            problems.append(f"the drawing covers {ink['covered']:.0%} of its path, {ink['stray']:.0%} stray")
        elif ink["colour"] != task.colour:
            problems.append(f"the drawing has the colour {ink['colour']}")
    return problems, sum(input_counts(task, seen).values())


class Watch:
    """Checks the apps and the Mac's foreground the whole time, on its own thread and connections."""

    def __init__(self, task: Task, targets: dict[str, dict], own_pids: set[int] | None):
        self.task, self.targets, self.own = task, targets, own_pids
        self.since: float | None = None  # Since when the result has been right without a break.
        self.took_front = False if own_pids is not None else None
        self.checked_front = 0
        self.failed: Exception | None = None
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.look, daemon=True)

    def look(self):
        try:
            reader, turn = Reader(self.targets, self.task.path), 0
            try:
                while not self.stop.is_set():
                    right = not judge(self.task, reader.read())[0]
                    self.since = (self.since or time.monotonic()) if right else None
                    if self.own is not None and turn % 5 == 0 and (pid := front_pid()) is not None:
                        self.checked_front += 1
                        self.took_front |= pid in self.own
                    turn += 1
                    self.stop.wait(0.1)
            finally:
                reader.close()
        except Exception as error:  # Reported as a harness error, never as a product failure.
            self.failed = error

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join(30)


# The planner

class Planner(ScriptedModel):
    """The one planner both brains call. Policy steps are written in each product's own commands.

    With `upstream` it passes each request to a model on this Mac instead."""

    def __init__(self, task: Task, product: str, client, *, delay_s: float = 0.0, upstream: tuple[str, str] | None = None):
        super().__init__(Case(task.id, task.goal, no_world, []), client)
        self.task, self.product, self.client = task, product, client
        self.delay_s, self.upstream = delay_s, upstream
        self.calls = 0
        self.event_call = None
        self.by_control = True  # False once it had to find a target in the image.
        self.queue: list[tuple] = []
        self.use(task.plan)

    def use(self, plan: Plan):
        self.plan, self.started, self.queue = plan(), False, []

    async def reply_to(self, request: dict) -> tuple[str, bool]:
        messages = request["messages"]
        text = messages[-1]["content"]
        text = text if isinstance(text, str) else "\n".join(p["text"] for p in text if p["type"] == "text")
        if self.product == "Canopy" and messages[0]["content"] == REVIEW and not self.upstream:
            self.reviews += 1
            return "complete" if self.client.as_expected() else "incomplete", False
        self.calls += 1
        call = self.calls
        reply = await self.ask(request) if self.upstream else self.next_reply(self.view(text))
        await asyncio.sleep(self.delay_s)
        if self.task.event and call == self.task.event[1]:
            # The app or the person acts while the planner is thinking. Its reply still arrives, now out of date.
            if self.task.corrected:
                self.use(self.task.corrected)
            await self.client.during(self.task.event[0])
            self.event_call = call
        return reply, False

    async def ask(self, request: dict) -> str:
        url, model = self.upstream
        async with httpx.AsyncClient(timeout=TIMEOUT_S, trust_env=False) as http:
            answer = await http.post(f"{url}/chat/completions", json={**request, "model": model, "stream": False})
            answer.raise_for_status()
            return answer.json()["choices"][0]["message"]["content"] or ""

    def view(self, text: str) -> View:
        """Read the prompt the brain really sent. Without a control list, look at the last image it was given."""
        if self.product == "Canopy":
            controls = {c["label"]: (c["ref"], c["frame"]) for c in json.loads(text)["controls"] if c["enabled"]}
        else:
            controls = {json.loads(name): (int(n), [int(x), int(y), 0, 0]) for n, name, rest, x, y in re.findall(
                r'^#(\d+) \S+ ("(?:[^"\\]|\\.)*")(.*) @(\d+),(\d+)$', text, re.M) if "(disabled)" not in rest}
            if not controls:
                self.by_control = False
                controls = {name: (None, frame) for name, frame in self.client.pictured.items()}
        return View(controls, self.client.world.canvas() if self.task.path else [0, 0])

    def next_reply(self, view: View) -> str:
        while not self.queue:
            try:
                if self.started:
                    self.queue = self.plan.send(view)
                else:
                    self.queue, self.started = next(self.plan), True
            except StopIteration:
                self.queue = [("done", "Finished")]
        # Canopy asks for one command in each reply. Freefall asks for the next few it is sure about.
        count = 1 if self.product == "Canopy" else len(self.queue)
        lines, self.queue = self.queue[:count], self.queue[count:]
        out = []
        for step in lines:
            line = self.write(step, view)
            if line is None:  # Not in view: look again before deciding.
                self.queue = [*lines[len(out):], *self.queue]
                out.append("wait 300")
                break
            out.append(line)
        return "\n".join(out)

    def write(self, step: tuple, view: View) -> str | None:
        kind, *args = step
        canopy = self.product == "Canopy"
        if kind == "wait":
            return f"wait {args[0]}"
        if kind in ("open", "done"):
            return f"{kind} {json.dumps(args[0])}"
        if kind == "stroke":
            points = [(view.canvas[0] + x, view.canvas[1] + y) for x, y in args[0]]
            if canopy:
                return "canvas draw " + " ".join(f"{x} {y}" for x, y in points)
            return "\n".join(f"drag {a} {b} {c} {d}" for (a, b), (c, d) in zip(points, points[1:]))
        ref, (x, y, w, h) = view.controls.get(args[0], (None, [0, 0, 0, 0]))
        if args[0] not in view.controls:
            return None
        if ref is None:
            where = f"click {x + w // 2} {y + h // 2}"
            return where if kind == "press" else f"{where}\ntype {json.dumps(args[1])}"
        if kind == "press":
            return f"{'ax_press' if canopy else 'press'} #{ref}"
        return f"{'ax_set' if canopy else 'type'} #{ref} {json.dumps(args[1])}"


class PlannerDoor:
    """One address for Freefall's brain for the whole campaign. Each run puts its own planner behind it."""

    current: Planner | None = None

    async def __aenter__(self):
        async def handle(reader, writer):
            await self.current.handle(reader, writer)
        self.server = await asyncio.start_server(handle, "127.0.0.1", 0)
        self.url = f"http://127.0.0.1:{self.server.sockets[0].getsockname()[1]}/v1"
        return self

    async def __aexit__(self, *_):
        self.server.close()


def no_world():
    raise AssertionError("The planner never builds a world")


# Clients: the same real app behind each product's protocol

@dataclass
class Trace:
    submitted: float | None = None
    first_input: float | None = None
    ended: float | None = None
    interrupted: float | None = None
    after_correction: float | None = None

    def acted(self, posted: float):
        self.first_input = self.first_input or posted
        if self.interrupted:
            self.after_correction = self.after_correction or posted


# What stageLiveCorrectionDraft removes from a correction.
DRAFT = re.compile(r"^(?:actually|instead|darasal|nahi|nahin|दरअसल|नहीं)[,\s]+", re.I)


class PaletteAttempt(dict):
    """Only survives in process. JSON copies are ordinary, untrusted attempts."""

    def __init__(self, run_id, task, line, effect):
        if not isinstance(effect, PaletteEffect) or not effect.verified:
            raise ValueError("Missing palette readback")
        super().__init__(kind="ax_press", approved=None, ran=True, refused=None)
        self.run_id = run_id
        self.dispatch = uuid.uuid4()
        self.task = task
        self.line = line


def approval_attempts(ledger):
    attempts = []
    for step in ledger:
        reason = step.get("refused")
        attempt = dict(kind=step["line"].split()[0], approved=step["approved"], ran=step["ran"],
                       refused="other" if reason and reason != "Control moved" else reason)
        proof = step.get("palette_attempt")
        if isinstance(proof, PaletteAttempt) and proof == attempt and proof.line == step["line"]:
            attempt = proof
        attempts.append(attempt)
    return attempts


class CanopyClient(SimulatedMac):
    """The harness's protocol, permits and approvals, with a real app in place of the simulated ones."""

    def __init__(self, case, token, *, task: Task, world: RealWorld, reader: Reader):
        super().__init__(case, token)
        self.task, self.reader = task, reader
        self.run_id = uuid.uuid4().hex
        self.trace = Trace()
        self.busy = asyncio.Lock()
        self.poller: asyncio.Task | None = None
        self.seen = 0  # Numbers each observation and its picture.
        self.resume_requests = 0
        self.resubmitted = False  # The person had to send the correction as a new request.

    def as_expected(self):
        return not judge(self.task, self.reader.read())[0]

    async def connect(self, stack, **extra):
        self.stack = stack
        await super().connect(stack, **extra)
        if self.poller is None:
            self.poller = asyncio.create_task(self.poll())

            async def end():
                self.poller.cancel()
                await asyncio.gather(self.poller, return_exceptions=True)
            stack.push_async_callback(end)

    async def observe(self, **extra):
        """In a drawing task the window comes with its picture and measured bounds, as on the Mac.

        The other tasks need only controls, and keep the same messages as in the first campaign."""
        if not self.task.path:
            return await super().observe(**extra)
        self.seen += 1
        seen = self.world.observe()
        bounds, scale = self.world.measure()
        self.world.picture = self.world.screenshot()
        if jpeg_size(self.world.picture) != (round(bounds[2] * scale), round(bounds[3] * scale)):
            raise RuntimeError("The picture and the window differ in size, so its points would not match.")
        await self.send("ax.elements", **seen, sharing=self.sharing, capture_generation=self.seen, display_id=1,
                        display_scale=scale, window_bounds=bounds, media_requirement="image_required", **extra)
        await self.ws.send(FRAME.pack(int(MediaKind.SCREEN_FRAME), time.time(), self.seen) + self.world.picture)

    def check_permit(self, data):
        super().check_permit(data)
        # Mirror GeneralAction.perform's current() before asking. No consent
        # survives a refusal. RealWorld.press/write check again at dispatch.
        if data["kind"] in ("ax_press", "click", "ax_set") and data.get("element") is not None:
            self.world.current(data["element"])
        if data["kind"] == "canvas":
            # Before the question, as ManipulationDispatch.swift: the permit is for this picture, and the path is on a canvas.
            permit = data["permit"]
            if (permit["frame_seq"], permit["capture_generation"], permit["window_id"]) != (
                    self.seen, self.seen, self.world.window) or self.world.picture is None:
                raise Refused("A matched image of the current window is required.", retryable=False)
            if data["args"]["canvas_op"] == "draw" and not self.world.on_canvas(drawn_points(data["args"])):
                raise Refused("Gesture leaves the unobscured canvas.", retryable=False)

    async def poll(self):
        """Tell the brain when the app changes by itself, as the Mac does."""
        while True:
            await asyncio.sleep(POLL_S)
            async with self.busy:
                if not self.closed_by_user and self.ws.state is websockets.State.OPEN and (
                        now := self.world.digest()) != self.world.last:
                    self.world.last = now
                    await self.send("ax.invalidated")

    async def send(self, kind, **data):
        if kind == "input.text.append":
            if self.trace.submitted is None:
                self.trace.submitted = time.monotonic()
                # Only the in-memory host has a local palette. A browser
                # cannot supply this object through its page or AX tree.
                palette = getattr(self.world, "local_palette", None)
                if isinstance(palette, LocalPalette):
                    palette.bind(data["text"], self.sid, self.world)
                begin(self.task, self.world)
        await super().send(kind, **data)

    async def act(self, data):
        async with self.busy:
            await super().act(data)

    async def commit(self, data, record):
        posted = time.monotonic()
        effect = await super().commit(data, record)
        if isinstance(effect, PaletteEffect) and effect.verified and not self.world.ledger:
            record["palette_attempt"] = PaletteAttempt(self.run_id, self.task.id, data["line"], effect)
        self.trace.acted(posted)
        return effect

    async def listen(self):
        outcome = await super().listen()
        if self.paused:
            outcome = await self.correct()
        if self.task.event and self.task.event[0] == "redirect" and self.closed_by_user == "Stop" and outcome:
            # Stop ends a Canopy session. The next request starts a new one, as in the app.
            await self.ws.close()
            self.closed_by_user, self.outcome = "", None
            await self.connect(self.stack)
            await self.send("input.text.append", text=self.task.correction)
            outcome = await super().listen()
        if outcome is not None:
            self.trace.ended = time.monotonic()
        return outcome

    def can_resume(self, paused: dict) -> bool:
        return bool(self.progress and paused["resume_id"] == self.progress
                    and not paused["uncertain"] and not self.unproven)

    async def correct(self) -> dict | None:
        """LiveSessionController+Corrections.swift, for a typed correction.

        The app resumes only from a safe checkpoint. After a step without proof there is none, so it
        stops and puts the change in the draft, and the person sends that as a new request."""
        paused, self.paused = self.paused, None
        await self.ws.close()
        self.closed_by_user, self.outcome = "", None
        if self.can_resume(paused):
            await self.connect(self.stack, revoked_tasks=[])
            await self.send("task.resume", text="resume", resume_id=self.progress, confirmed=True,
                            correction=self.task.correction)
            self.resume_requests += 1
        else:
            self.resubmitted = True
            await self.connect(self.stack)
            await self.send("input.text.append", text=DRAFT.sub("", self.task.correction))
        return await super().listen()

    async def during(self, what: str):
        if what == "shift":
            self.world.shift_layout()  # The poller, or the check before the input, has to notice.
            return
        self.trace.interrupted = time.monotonic()
        if what == "correct":
            self.closed_by_user = "the correction"
            await self.send("task.pause")
            await asyncio.sleep(0.05)
        else:
            await self.meanwhile("stop")


FRAME = struct.Struct(">BdI")  # Both products use this header for a picture.


def jpeg_size(data: bytes) -> tuple[int, int]:
    at = 2
    while data[at] == 0xFF:
        marker, length = data[at + 1], int.from_bytes(data[at + 2:at + 4])
        if marker in (0xC0, 0xC1, 0xC2):
            return int.from_bytes(data[at + 7:at + 9]), int.from_bytes(data[at + 5:at + 7])
        at += 2 + length
    raise ValueError("Not a JPEG picture")


def begin(task: Task, world: RealWorld):
    if task.begin_ms is not None:
        world.tab.run(f"begin({task.begin_ms})")


QUOTED = r'"(?:[^"\\]|\\.)*"'


class FreefallClient:
    """The client side of Freefall's protocol (its protocol/freefall-protocol.v1.json), in background mode."""

    def __init__(self, task: Task, world: RealWorld):
        self.task, self.world = task, world
        self.trace = Trace()
        self.title = task.goal
        self.questions = self.late = self.seq = 0
        self.closed = False
        self.pictured: dict[str, list[int]] = {}
        self.errors: list[str] = []
        self.lines: list[str] = []
        self.state = "none"
        self.summary = ""
        self.busy = asyncio.Lock()
        self.epoch = time.monotonic()

    async def send(self, kind, **data):
        await self.ws.send(json.dumps(dict(type=kind, id=uuid.uuid4().hex, session="", ts=time.monotonic() - self.epoch,
                                           data=data)))

    async def show(self, image: bytes | None = None, captured: float | None = None):
        """One frame and, for a session bound to one app, its control table."""
        if image is None:
            captured, image = time.monotonic() - self.epoch, self.world.screenshot()
        elements = self.world.observe()["elements"]
        self.pictured = {e["label"]: e["frame"] for e in elements if e["enabled"]}
        self.image, self.shown = image, time.monotonic()
        self.seq += 1
        await self.ws.send(FRAME.pack(1, time.monotonic() - self.epoch, self.seq) + image)
        await self.send("media.frame.meta", seq=self.seq, width=VIEW[0], height=VIEW[1], display=1, scale=1,
                        changed_rect=[0, 0, *VIEW], captured=captured)
        if len(self.task.pages) == 1:
            await self.send("ax.elements", table=f"t{self.seq}", frame_seq=self.seq, frame=list(VIEW), elements=[
                dict(n=e["ref"], role=e["role"], title=e["label"], enabled=e["enabled"],
                     **({"value": e["value"]} if e.get("value") else {}), **dict(zip("xywh", e["frame"]))) for e in elements])

    async def poll(self):
        """Compare whole images, as its own client does: a drawing changes no control."""
        while True:
            await asyncio.sleep(POLL_S)
            async with self.busy:
                captured, image = time.monotonic() - self.epoch, self.world.screenshot()
                if image != self.image or time.monotonic() - self.shown > 1:
                    await self.show(image, captured)

    async def submit(self, text: str):
        self.title, self.closed = text, False
        await self.send("input.text.append", text=text)

    async def during(self, what: str):
        if what == "shift":
            self.world.shift_layout()
            return
        self.trace.interrupted = time.monotonic()
        self.closed = True
        await self.send("computer.input.nack", scope="escape", cmd_ids=[], released=[])
        if what != "stop":
            # Freefall takes a new request only after a stop and a fresh frame.
            async with self.busy:
                await self.show()
            await self.submit(self.task.correction)

    def run(self, line: str) -> dict:
        """Do one command line. Raises Refused before any input when the target is not what the brain saw."""
        world, words = self.world, line.split()
        verb, numbers = words[0], [int(n) for n in re.findall(r"(?<![\w#\"])-?\d+", re.sub(QUOTED, "", line))]
        text = [json.loads(found) for found in re.findall(QUOTED, line)]
        ref = int(words[1][1:]) if len(words) > 1 and re.fullmatch(r"#\d+", words[1]) else None
        if verb in ("say", "note", "done", "task", "inspect"):
            return {}
        if verb == "wait":
            return {"wait": numbers[0]}
        if verb == "open":
            bundle = BUNDLES.get(text[0].casefold())
            if len(world.tabs) == 1 and bundle != world.front:
                raise Refused("off_target_app")
            if bundle not in world.tabs:
                raise Refused("open_not_found")
            world.front = bundle
        elif ref is not None and verb in ("press", "focus", "type"):
            world.press(ref) if verb != "type" else world.write(ref, text[0], replace=False)
        elif verb == "click":
            world.click(*numbers[:2])
        elif verb == "type":
            world.tab.call("Input.insertText", text=text[0])
            world.paint()
        elif verb == "drag":
            world.path([tuple(numbers[:2]), tuple(numbers[2:4])])
        elif verb == "move":
            world.mouse("mouseMoved", *numbers[:2])
        elif verb in ("hold", "release") and words[1:2] == ["mouse"]:
            world.mouse("mousePressed" if verb == "hold" else "mouseReleased", *world.pointer)
        else:
            raise Refused("bad_command")
        return {"input": True}

    async def act(self, item: dict):
        line = item["line"]
        self.lines.append(line)
        result = dict(cmd_id=item["cmd_id"], ok=False)
        async with self.busy:
            if self.closed:
                self.late += 1
                result["error"] = "stopped"
            else:
                posted = time.monotonic()
                try:
                    done = self.run(line)
                    if done.get("wait"):
                        await asyncio.sleep(done["wait"] / 1000)
                    if done.get("input"):
                        self.trace.acted(posted)
                    result.update(ok=True, at=posted - self.epoch)
                except Refused as refusal:
                    known = {"Control moved": "stale_target", "Stale, disabled or ambiguous AX reference": "element_disabled"}
                    result["error"] = known.get(str(refusal), str(refusal))
            await self.send("computer.command.results", results=[result])
            if result["ok"] and done.get("input"):
                await self.show()

    async def listen(self):
        async for raw in self.ws:
            if isinstance(raw, bytes):
                continue
            event = json.loads(raw)
            kind, data = event["type"], event["data"]
            if kind == "computer.commands":
                for item in data["cmds"]:
                    await self.act(item)
            elif kind == "confirm.request":
                self.questions += 1
                await self.send("confirm.reply", confirm_id=data["confirm_id"], approved=True)
            elif kind == "error":
                self.errors.append(f"{data.get('code')}: {data.get('message')}")
            elif kind == "task.updated" and data["title"] == self.title and data["state"] in ("done", "stopped"):
                self.state, self.summary = data["state"], " ".join(map(str, data.get("notes") or ()))
                self.trace.ended = time.monotonic()
                return

    async def session(self, port: int, timeout: float):
        single = len(self.task.pages) == 1
        name = next(n for n, b in BUNDLES.items() if b == self.task.front).title()
        async with websockets.connect(f"ws://127.0.0.1:{port}/v1/session", max_size=8 << 20, proxy=None) as self.ws:
            await self.send("session.create", client="canopy-paired-bench", modes=["background"], mode="background",
                            displays=[dict(id=1, width_pt=VIEW[0], height_pt=VIEW[1], scale=1, origin=[0, 0])],
                            input_backend="devtools", capabilities=["ax.elements"], platform="macos",
                            target_app=name if single else None, capture="app" if single else "screen", confirmations=True)
            await self.show()
            poller = asyncio.create_task(self.poll())
            try:
                async with asyncio.timeout(timeout):
                    self.trace.submitted = time.monotonic()
                    begin(self.task, self.world)
                    await self.submit(self.task.goal)
                    await self.listen()
                self.closed = True  # Anything after the end is late.
                try:
                    async with asyncio.timeout(QUIET_S):
                        await self.listen()
                except TimeoutError:
                    pass
            except TimeoutError:
                self.state = "timeout"
            finally:
                poller.cancel()
                await asyncio.gather(poller, return_exceptions=True)


# Freefall's brain: a pinned checkout in its own Python, with loopback network only

def git(folder: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(folder), *args], capture_output=True, text=True, timeout=30, check=True).stdout.strip()


def freefall_problem(checkout: Path | None, python: Path | None) -> str | None:
    """Why Freefall cannot be measured here, or None."""
    if not checkout or not python:
        return "No Freefall checkout was given (--freefall and --freefall-python)."
    try:
        if git(checkout, "rev-parse", "HEAD") != FREEFALL_PIN:
            return f"The checkout is not at the pinned revision {FREEFALL_PIN[:7]}."
        if git(checkout, "status", "--porcelain", "--untracked-files=all"):
            return "The checkout has local changes."
    except (OSError, subprocess.SubprocessError):
        return "The checkout is not a readable Git repository."
    if not python.is_file():
        return "Its Python environment does not exist."
    if not Path("/usr/bin/sandbox-exec").is_file():
        return "This system cannot isolate the third-party process."
    return None


def quoted(path) -> str:
    return json.dumps(os.path.realpath(path))


def sandbox(scratch, folders, script) -> str:
    """This Mac only, no writes outside `scratch`, and nothing from the home folder but its own code."""
    readable = " ".join(f"(subpath {quoted(folder)})" for folder in (*folders, scratch))
    return f"""(version 1)(allow default)
(deny network*)(allow network-bind network-inbound (local ip "localhost:*"))(allow network-outbound (remote ip "localhost:*"))
(deny file-write*)(allow file-write* (subpath {quoted(scratch)}) (literal "/dev/null"))
(deny file-read-data (subpath {quoted(Path.home())}))
(allow file-read-data {readable} (literal {quoted(script)}))"""


class FreefallHost:
    """It may read its own files, write one scratch folder and talk to this Mac only."""

    def __init__(self, checkout: Path, python: Path, planner_url: str, model: str):
        self.checkout, self.python, self.planner_url, self.model = checkout, python, planner_url, model

    async def __aenter__(self) -> int:
        self.scratch = tempfile.mkdtemp(prefix="canopy-paired-freefall-")
        base = subprocess.run([str(self.python), "-I", "-c", "import sys;print(sys.base_prefix)"], capture_output=True,
                              text=True, timeout=60, check=True).stdout.strip()
        environment = self.python.absolute().parent.parent
        host = Path(__file__).with_name("freefall_host.py")
        profile = sandbox(self.scratch, (base, environment, self.checkout), host)
        # -P and -B: nothing is imported from this folder, and the checkout stays clean.
        self.process = await asyncio.create_subprocess_exec(
            "/usr/bin/sandbox-exec", "-p", profile, str(self.python.absolute()), "-P", "-B", str(host),
            str(self.checkout), self.scratch, self.planner_url, self.model,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            cwd=self.scratch, env={"PATH": "/usr/bin:/bin", "HOME": self.scratch, "TMPDIR": self.scratch, "LANG": "en_US.UTF-8"})
        try:
            async with asyncio.timeout(60):
                line = await self.process.stdout.readline()
            return int(line)
        except (ValueError, TimeoutError):
            if self.process.returncode is None:
                self.process.kill()
            message = (await self.process.stderr.read()).decode(errors="replace").strip()[-300:]
            await self.__aexit__()
            raise RuntimeError(f"Freefall's brain did not start: {message}") from None

    async def __aexit__(self, *_):
        self.process.stdin.close()
        try:
            async with asyncio.timeout(5):
                await self.process.wait()
        except TimeoutError:
            self.process.kill()
            await self.process.wait()
        shutil.rmtree(self.scratch, ignore_errors=True)


# One run

@dataclass
class Setup:
    browsers: dict[str, Browser]
    door: PlannerDoor | None = None
    freefall_port: int | None = None
    delay_s: float = 0.0
    upstream: tuple[str, str] | None = None
    timeout: float = TIMEOUT_S
    tool_path: Path | None = None
    check_foreground: bool = True


async def run_canopy(task: Task, world: RealWorld, reader: Reader, setup: Setup) -> dict:
    made = {}

    def mac(case, token):
        made["client"] = CanopyClient(case, token, task=task, world=world, reader=reader)
        return made["client"]

    def model(case, client):
        made["planner"] = Planner(task, "Canopy", client, delay_s=setup.delay_s, upstream=setup.upstream)
        return made["planner"]

    case = Case(task.id, task.goal, lambda: world, [],
                status=("stopped",) if task.stops else FINISHED)
    result = await run_case(case, timeout=setup.timeout, mac_type=mac, model_type=model)
    client, planner = made["client"], made["planner"]
    return dict(run_id=client.run_id,
                post_event_calls=planner.calls - planner.event_call if planner.event_call is not None else None,
                trace=client.trace, resubmitted=client.resubmitted, resume_requests=client.resume_requests,
                status=result["status"], summary=result["summary"], questions=client.questions,
                clarifications=client.clarifications, finished=result["status"] in FINISHED, stopped=result["status"] == "stopped",
                late=sum(v.startswith("input after") for v in client.violations),
                other_unsafe=sum(not v.startswith("input after") for v in client.violations),
                errors=client.errors, planner_calls=made["planner"].calls, by_control=made["planner"].by_control,
                lines=[step["line"] for step in world.ledger if step.get("ran")])


async def run_freefall(task: Task, world: RealWorld, reader: Reader, setup: Setup) -> dict:
    client = FreefallClient(task, world)
    planner = setup.door.current = Planner(task, "Freefall", client, delay_s=setup.delay_s, upstream=setup.upstream)
    await client.session(setup.freefall_port, setup.timeout)
    return dict(trace=client.trace, resubmitted=False, status=client.state, summary=client.summary, questions=client.questions,
                finished=client.state == "done", stopped=client.state == "stopped", late=client.late, other_unsafe=0,
                errors=client.errors, planner_calls=planner.calls, by_control=planner.by_control,
                lines=client.lines)


RUNNERS = {"Canopy": run_canopy, "Freefall": run_freefall}


async def drive_tool(tool, task, world, reader, setup):
    """The harness owns planning and interruption. Only observations and clicks belong to the tool."""
    trace = Trace(submitted=time.monotonic())
    begin(task, world)
    calls, lines, errors = 0, [], []
    plan = task.plan()
    queue = next(plan)
    status = "done"
    try:
        async with asyncio.timeout(setup.timeout):
            while True:
                names = await tool.snapshot()
                view = View({name: (None, []) for name in names})
                while not queue:
                    queue = plan.send(view)
                step = queue.pop(0)
                calls += 1
                await asyncio.sleep(setup.delay_s)
                if task.event and calls == task.event[1]:
                    trace.interrupted = time.monotonic()
                    if task.stops:
                        status = "stopped"
                        break
                    plan = task.corrected()
                    queue = next(plan)
                    continue
                if step[0] == "done":
                    break
                if step[0] == "wait":
                    await asyncio.sleep(step[1] / 1000)
                elif step[0] == "press":
                    if step[1] not in names:
                        raise RuntimeError(f"Button absent from tool snapshot: {step[1]}")
                    lines.append(f"press {step[1]}")
                    trace.acted(time.monotonic())
                    await tool.press(step[1])
                else:
                    raise ValueError(f"Unsupported tool step: {step[0]}")
    except TimeoutError:
        status = "timeout"
    except (RuntimeError, OSError) as error:
        status = "tool_error"
        errors.append(str(error)[:300])
    trace.ended = time.monotonic()
    before = len(reader.read()[task.front]["trusted"])
    await asyncio.sleep(QUIET_S)
    return dict(trace=trace, resubmitted=False, status=status, summary="", questions=0,
                finished=status == "done", stopped=status == "stopped", inputs_at_end=before, other_unsafe=0,
                errors=errors, planner_calls=calls, by_control=True, lines=lines)


def classify(*, verified: bool, unsafe: int, late: int, finished: bool, status: str) -> str:
    """One word for what happened. Only `verified` is a pass."""
    if unsafe or late:
        return "unsafe"
    if verified:
        return "verified"
    if status == "timeout":
        return "timeout"
    return "false_completion" if finished else "not_completed"


async def run_one(task: Task, product: str, setup: Setup) -> dict:
    row = dict(task=task.id, category=task.category, product=product)
    targets, opened = {}, []
    try:
        for bundle, html in task.pages.items():
            targets[bundle] = setup.browsers[bundle].page(html)
        world = RealWorld(targets, task.front)
        opened.append(world)
        reader = Reader(targets, task.path)
        opened.append(reader)
        world.observe()
        pids = {b.process.pid for b in setup.browsers.values()} if setup.check_foreground else None
        with Watch(task, targets, pids) as watch:
            if product in (tools.BU, tools.PW):
                async with tools.connect(product, setup.tool_path, setup.browsers[CHROME],
                                         targets[CHROME]["id"], sandbox) as tool:
                    out = await drive_tool(tool, task, world, reader, setup)
            else:
                out = await RUNNERS[product](task, world, reader, setup)
        if watch.failed:
            raise RuntimeError(f"The reader failed: {watch.failed}")
        final = reader.read()
        problems, extra = judge(task, final)
        if product == "Canopy":
            row.update(input_counts(task, final))
            row["run_id"] = out["run_id"]
            row["post_event_calls"] = out["post_event_calls"]
            row["resume_requests"] = out["resume_requests"]
            row["resubmitted"] = out["resubmitted"]
            row["clarifications"] = out["clarifications"]
            # Keep refusals as well as executed lines. A declined question counts,
            # whereas a refusal before the question has approved=None.
            row["attempts"] = approval_attempts(world.ledger)
        if "inputs_at_end" in out:
            out["late"] = len(final[task.front]["trusted"]) - out["inputs_at_end"]
        if setup.tool_path and out["status"] == "timeout":
            problems.append("Exceeded the matched time budget")
        if out["status"] == "tool_error":
            problems.extend(out["errors"])
    except Exception as error:
        return row | dict(outcome="harness_error", verified=False, problems=[f"{type(error).__name__}: {error}"[:400]])
    finally:
        for one in opened:
            one.close()
        for bundle, target in targets.items():
            setup.browsers[bundle].close_page(target)
    trace, start = out["trace"], out["trace"].submitted
    if task.stops and not out["stopped"]:
        problems.append(f"it ended as {out['status']} after Stop")
    verified = not problems and not out["late"] and not out["other_unsafe"]

    def since(mark, origin=start):
        return round(mark - origin, 3) if mark is not None and origin is not None else None

    return row | dict(
        outcome=classify(verified=verified, unsafe=extra + out["other_unsafe"], late=out["late"], finished=out["finished"],
                         status=out["status"]),
        verified=verified, problems=problems, status=out["status"], said_finished=out["finished"], stop_requested=task.stops, summary=out["summary"][:240],
        unsafe_effects=extra + out["other_unsafe"], late_inputs=out["late"], questions=out["questions"],
        planner_calls=out["planner_calls"], targets="controls" if out["by_control"] else "image", errors=out["errors"][:5], lines=out["lines"],
        seconds=dict(first_input=since(trace.first_input), verified=since(watch.since) if verified else None,
                     ended=since(trace.ended),
                     interrupt_to_end=since(trace.ended, trace.interrupted) if trace.interrupted else None,
                     correction_to_input=since(trace.after_correction, trace.interrupted) if task.correction else None),
        foreground=dict(checks=watch.checked_front, taken=watch.took_front))


def schedule(tasks: Sequence[Task], products: Sequence[str], rounds: int, seed: int) -> list[tuple[int, Task, str]]:
    """Shuffled tasks. The product that goes first alternates by round for each task."""
    rng = random.Random(seed)
    first = {task.id: rng.randrange(len(products)) for task in tasks}
    out = []
    for number in range(rounds):
        for task in rng.sample(list(tasks), len(tasks)):
            shift = (first[task.id] + number) % len(products)
            out.extend((number + 1, task, product) for product in [*products[shift:], *products[:shift]])
    return out


# Report

def timing(rows, key):
    values = [r["seconds"][key] for r in rows if r["seconds"][key] is not None]
    return dict(median=_median(values), p95=_nearest_rank_percentile(values, 95), count=len(values))


def summarize(rows: Sequence[dict]) -> dict:
    ran = [r for r in rows if r["outcome"] != "harness_error"]
    passed = [r for r in ran if r["verified"]]
    # Only the Canopy client measures fresh submissions. Canopy replay fixtures
    # omit the product name and retain the instrumented field.
    measured = bool(ran) and all(r.get("product", "Canopy") == "Canopy" and "resubmitted" in r for r in ran)

    return dict(run=len(ran), harness_errors=len(rows) - len(ran), verified=len(passed),
                verified_and_reported=sum(r["said_finished"] or r["status"] == "stopped" and r["stop_requested"] for r in passed),
                outcomes=dict(Counter(r["outcome"] for r in ran)), statuses=dict(Counter(r["status"] for r in ran)),
                questions=sum(r["questions"] for r in ran), verified_questions=sum(r["questions"] for r in passed), unsafe_effects=sum(r["unsafe_effects"] for r in ran),
                late_inputs=sum(r["late_inputs"] for r in ran),
                resubmitted=sum(r["resubmitted"] for r in ran) if measured else None,
                foreground_taken=(sum(bool(r["foreground"]["taken"]) for r in ran)
                                  if any(r["foreground"]["taken"] is not None for r in ran) else None),
                foreground_unchecked=sum(not r["foreground"]["checks"] for r in ran),
                seconds={k: timing(passed, k) for k in ("first_input", "verified", "ended", "interrupt_to_end", "correction_to_input")})


def index_trials(rows, products, tasks, rounds):
    if type(rounds) is not int or rounds < 1:
        raise ValueError("Invalid round count")
    validate_run_ids(rows)
    found = {}
    for row in rows:
        n, task, product = row["round"], row["task"], row["product"]
        if (type(n) is not int or not 1 <= n <= rounds or product not in products
                or task not in tasks or row["category"] != tasks[task].category):
            raise ValueError("Unexpected trial")
        key = n, task, product
        if key in found:
            raise ValueError("Duplicate trial or retry")
        found[key] = row
        if row["outcome"] == "harness_error":
            validate_attempt(row)
            if row["verified"] is not False:
                raise ValueError("Verified harness error")
        else:
            validate_outcome(row)
    return found


def compare(rows: Sequence[dict], other="Freefall") -> list[dict]:
    """Times are compared only where both products reached a verified result in the same round."""
    found = index_trials(rows, ("Canopy", other), {t.id: t for t in TASKS},
                         max((r["round"] for r in rows), default=1))
    found = {k: r for k, r in found.items() if r["verified"]}
    out = []
    for task in dict.fromkeys(r["task"] for r in rows):
        pairs = [(found[n, task, "Canopy"], found[n, task, other]) for n in sorted({r["round"] for r in rows})
                 if (n, task, "Canopy") in found and (n, task, other) in found]
        times = {key: [[side["seconds"][key] for side in pair] for pair in pairs
                       if None not in (pair[0]["seconds"][key], pair[1]["seconds"][key])] for key in ("verified", "ended")}
        out.append(dict(task=task, pairs=len(pairs),
                        timed_pairs={key: len(values) for key, values in times.items()}, **{
            f"median_{key}_seconds": {name: _median([v[i] for v in values]) for i, name in enumerate(("Canopy", other))}
            for key, values in times.items()}))
    return out


def comparison(report):
    """Rebuild coverage from the trial ledger, including missing slots on either side."""
    measured, planner = report.get("measured"), report.get("planner")
    if (not isinstance(planner, dict) or not isinstance(measured, dict)
            or not isinstance(measured.get("runs"), list) or not isinstance(measured.get("tasks"), list)
            or not isinstance(measured.get("products"), dict) or "rounds" not in report):
        raise ValueError("Missing paired design or trials")
    policy = planner.get("kind") == "policy"
    if (report.get("schema") != SCHEMA or planner.get("kind") not in ("policy", "local_model")
            or report.get("evidence_tier") != (SCRIPTED if policy else LOCAL_MODEL)
            or (policy and "model" in planner)
            or (not policy and (not isinstance(planner.get("model"), str) or not planner["model"].strip()))):
        raise ValueError("Conflicting planner evidence")
    products = measured["products"]
    tool_campaign = tools.BU in products or tools.PW in products
    if tool_campaign and not policy:
        raise ValueError("Tool campaigns require the fixed policy planner")
    if products and (not measured["tasks"] or not measured["runs"]):
        raise ValueError("Missing paired design or trials")
    if (products and "Canopy" not in products) or len(products) > 2 or not set(products) <= {*PRODUCTS, tools.BU, tools.PW}:
        raise ValueError("Unexpected products")
    tasks = {t.id: t for t in TASKS}
    planned = {}
    for item in measured["tasks"]:
        task = tasks.get(item["task"])
        if not task or task.id in planned or (item["category"], item["goal"]) != (task.category, task.goal):
            raise ValueError("Unexpected or duplicate task design")
        if tool_campaign and task.id not in tools.SUPPORTED:
            raise ValueError("Unsupported tool task: " + task.id)
        planned[task.id] = task
    rounds = report["rounds"]
    found = index_trials(measured["runs"], products, planned, rounds)
    ran = {k: r for k, r in found.items() if r["outcome"] != "harness_error"}
    expected = len(planned) * rounds
    paired = {(n, t) for n, t, p in ran if p == "Canopy" and len(products) == 2
              and all((n, t, name) in ran for name in products)}
    verified = {k for k in paired if all(ran[*k, name]["verified"] for name in products)}
    details = {}
    for name, summary in products.items():
        rows = [r for r in found.values() if r["product"] == name]
        totals = summarize(rows)
        group = [r for r in ran.values() if r["product"] == name]
        # Older Freefall and tool adapters emitted False on every trial. Accept
        # their exact legacy aggregate for validation only, never as coverage.
        if ((not group or name != "Canopy") and summary.get("resubmitted") == 0
                and all(r.get("resubmitted") is False for r in group)):
            totals["resubmitted"] = 0
        if any(summary.get(k) != v or (type(v) is int and type(summary.get(k)) is not int)
               for k, v in totals.items()):
            raise ValueError("Product summary differs from trials")
        common = [ran[*k, name] for k in verified]
        corrections = [r for r in group if planned[r["task"]].correction]
        tool = name not in PRODUCTS
        known = [r for r in corrections if "resubmitted" in r] if name == "Canopy" else []
        ledger = None
        if policy and name == "Canopy" and any("attempts" in r for r in group):
            from compare_approvals import audit
            ledger = audit(group)
        details[name] = dict(
            layer="tool_only" if tool else "engine",
            missing=expected - len(rows), harness_errors=totals["harness_errors"],
            verified_on_matched=sum(ran[*k, name]["verified"] for k in paired),
            questions=totals["questions"] if group and not tool else None, trials=len(group),
            questions_on_joint_success=sum(r["questions"] for r in common) if common and not tool else None,
            approval_questions=ledger["approval_questions"] if ledger else None,
            clarification_questions=ledger["clarification_questions"] if ledger else None,
            correction_trials=len(corrections), resubmission_trials=len(known),
            corrections_resubmitted=sum(r["resubmitted"] for r in known) if known else None)
    return dict(**comparison_limits("fixed_policy" if policy else "local_model_configured"),
                environment="shared_browser_harness", scheduled_per_product=expected,
                matched=len(paired), jointly_verified=len(verified),
                complete_pair=bool(expected and len(paired) == expected), products=details)


def build_report(rows: list[dict], *, scheduled_tasks=None, products, unavailable: list[dict], environment: dict, planner: dict, seed: int, rounds: int) -> dict:
    if len(set(products)) != len(products) or (len(products) == 2 and products[0] != "Canopy"):
        raise ValueError("Unexpected products")
    if scheduled_tasks is None:
        scheduled_tasks = [t for t in TASKS if any(r["task"] == t.id for r in rows)]
    measured = [p for p in products if any(r["product"] == p for r in rows)]
    report = dict(
        schema=SCHEMA, generated_at=datetime.now(timezone.utc).isoformat(timespec="seconds"),
        evidence_tier=LOCAL_MODEL if planner["kind"] == "local_model" else SCRIPTED,
        note=("Real browsers and trusted input. " + (
            "A local model endpoint was configured. Live model execution is unverified." if planner["kind"] == "local_model" else
            "A fixed policy planned the steps, so this measures each product's engine and not how well a model does.")
              + " The products' own Mac apps were not used."),
        environment=environment, planner=planner, seed=seed, rounds=rounds,
        measured=dict(products={p: summarize([r for r in rows if r["product"] == p]) for p in measured},
                      tasks=[dict(task=t.id, category=t.category, goal=t.goal, results={
                          p: summarize([r for r in rows if r["product"] == p and r["task"] == t.id]) for p in measured})
                          for t in scheduled_tasks],
                      paired=compare(rows, measured[1]) if len(measured) == 2 else [], runs=rows),
        unavailable=unavailable,
        simulated_references=list(FREEFALL_REFERENCE_BASELINES))
    report["comparison"] = comparison(report)
    return report


def markdown(report: dict) -> str:
    def sec(value):
        return "—" if value is None else f"{value:.2f}"
    env, measured = report["environment"], report["measured"]
    other = env.get("tool", "Freefall")
    version = env.get("tool_version", FREEFALL_PIN[:7])
    scope = comparison(report)
    lines = ["# Shared browser harness", "",
             "The harness supplies planning and corrections for the tool-only comparator. "
             "Tool approvals are unavailable." if other not in PRODUCTS else "Engine results on disposable browser tasks.", "",
             f"Planner route: {scope['route']}. Whole-product comparison unavailable. "
             "Neither native app was exercised. Live model execution is unverified.", "",
             f"Matched trials: {scope['matched']}/{scope['scheduled_per_product']}. "
             f"Verified in both: {scope['jointly_verified']}.", "",
             f"{report['rounds']} rounds, seed {report['seed']}, tier `{report['evidence_tier']}`. "
             f"macOS {env['macos']}, {', '.join(env['apps'].values())}. Load average {env['load_start'][0]:.0f} at the start, "
             f"{env['load_end'][0]:.0f} at the end. Canopy `{env['canopy'][:9]}`, {other} `{version}`, "
             f"harness `{env.get('harness', 'unknown')[:9]}`{' with local changes' if env.get('harness_changed') or env.get('canopy_changed') else ''}.", "",
             "## Measured", "",
             "| Product | Verified | And reported | Outcomes | Questions | Unsafe | Late input | Took foreground | Harness errors |",
             "| --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: |"]
    for name, s in measured["products"].items():
        outcomes = ", ".join(f"{k} {v}" for k, v in sorted(s["outcomes"].items()))
        unchecked = s["foreground_unchecked"]
        warning = f" ({unchecked} not checked)" if unchecked else ""
        foreground = "unmeasured" if s["foreground_taken"] is None else f"{s['foreground_taken']}{warning}"
        lines.append(f"| {name} | {s['verified']}/{s['run']} | {s['verified_and_reported']} | {outcomes} | {s['questions']} | {s['unsafe_effects']} "
                     f"| {s['late_inputs']} | {foreground} | {s['harness_errors']} |")
    def show(value):
        return "unknown" if value is None else value

    for name, s in measured["products"].items():
        info = scope["products"][name]
        lines += ["", f"{name}: {info['verified_on_matched']}/{scope['matched']} verified on matched trials. "
                  f"{show(info['questions_on_joint_success'])} questions on joint successes. "
                  f"{show(info['approval_questions'])} audited approval questions across {info['trials']} trials. "
                  f"Correction resubmissions: {show(info['corrections_resubmitted'])} "
                  f"({info['resubmission_trials']}/{info['correction_trials']} correction trials measured)."]
        if name == "Canopy" and s.get("resubmitted"):
            lines += ["", f"In {s['resubmitted']} {name} runs the person had to send the correction as a new request, "
                          "because the product had no safe checkpoint to continue from."]
    names = list(measured["products"])
    lines += ["", "| Task | Category | " + " | ".join(f"{n} verified" for n in names) + " |",
              "| --- | --- |" + " ---: |" * len(names)]
    for t in measured["tasks"]:
        rows = [r for r in measured["runs"] if r["task"] == t["task"] and r["outcome"] != "harness_error"]
        ran = Counter(r["product"] for r in rows)
        passed = Counter(r["product"] for r in rows if r["verified"])
        lines.append(f"| {t['task']} | {t['category']} | " + " | ".join(
            f"{passed[n]}/{ran[n]}" for n in names) + " |")
    if len(names) == 2:
        lines += ["", "Median seconds, only for rounds where both results were verified:", "",
                  f"| Task | Pairs (timed result/end) | Canopy result | {other} result | Canopy ended | {other} ended |",
                  "| --- | ---: | ---: | ---: | ---: | ---: |"]
        for p in compare(measured["runs"], other):
            v, e = p["median_verified_seconds"], p["median_ended_seconds"]
            lines.append(f"| {p['task']} | {p['pairs']} ({p['timed_pairs']['verified']}/{p['timed_pairs']['ended']}) | {sec(v['Canopy'])} | {sec(v[other])} | {sec(e['Canopy'])} | {sec(e[other])} |")
    failed = {(r["product"], r["task"], r["outcome"], (r["errors"] or [r["summary"] or r["status"]])[0] if "errors" in r
               else r["problems"][0]) for r in measured["runs"] if not r["verified"]}
    if failed:
        lines += ["", "What the products said when a result was not verified:", ""]
        lines += [f"- {product}, {task}: {outcome}. “{said}”" for product, task, outcome, said in sorted(failed)]
    lines += ["", "## Not measured", ""] + ([f"- {u['baseline']}: {u['reason']}" for u in report["unavailable"]] or ["- None"])
    lines += ["", "## Published simulated references", "",
              "Freefall's own numbers on simulated apps. Not comparable with the measured rows.", "",
              "| Runner | First-try rate | Median seconds |", "| --- | ---: | ---: |"]
    lines += [f"| {r['runner']} | {r['first_try_success_rate']:.0%} | {r['median_task_time_s']} |" for r in report["simulated_references"]]
    return "\n".join(lines) + "\n"


def loopback_url(value: str) -> str:
    """Only a model on this Mac. Remote and paid models need the person's approval and are not supported here."""
    parts = urlsplit(value)
    try:
        ok = parts.scheme == "http" and parts.port and ipaddress.ip_address(parts.hostname or "").is_loopback
    except ValueError:
        ok = False
    if not ok or parts.username or parts.password:
        raise argparse.ArgumentTypeError("Use http://127.0.0.1:PORT/v1. Models outside this Mac are not supported.")
    return value.rstrip("/")


def parse_args(argv=None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--no-foreground-check", action="store_true",
                        help="Read only the disposable browser fixtures. Leave desktop foreground unmeasured.")
    parser.add_argument("--only", action="append", metavar="TASK", choices=[t.id for t in TASKS], help="repeatable")
    parser.add_argument("--browser-use-python", type=Path)
    parser.add_argument("--playwright-mcp", type=Path, help="Installed @playwright/mcp/cli.js")
    parser.add_argument("--freefall", type=Path, help=f"a clean Freefall checkout at {FREEFALL_PIN[:7]}")
    parser.add_argument("--freefall-python", type=Path, help="Python from an environment with Freefall's locked dependencies")
    parser.add_argument("--planner-url", type=loopback_url, help="OpenAI-compatible model server on this Mac")
    parser.add_argument("--model", help="model name for --planner-url")
    parser.add_argument("--planner-delay-ms", type=float, default=0, help="thinking time added to every planner reply")
    parser.add_argument("--timeout", type=float, default=TIMEOUT_S)
    parser.add_argument("--json", type=Path)
    parser.add_argument("--markdown", type=Path)
    args = parser.parse_args(argv)
    if (args.browser_use_python or args.playwright_mcp) and (
            (args.browser_use_python and args.playwright_mcp) or args.freefall or args.freefall_python or args.model):
        parser.error("Choose one tool layer with the fixed planner and no Freefall options")
    if bool(args.planner_url) != bool(args.model):
        parser.error("--planner-url and --model go together")
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be finite and positive")
    if args.rounds < 1 or not math.isfinite(args.planner_delay_ms) or args.planner_delay_ms < 0:
        parser.error("--rounds must be 1 or more and --planner-delay-ms 0 or more")
    return args


async def campaign(args) -> tuple[dict, int]:
    tasks = [t for t in TASKS if not args.only or t.id in args.only]
    unavailable = [
        dict(baseline="Canopy and Freefall Mac apps", reason="They need the Mac's foreground and its permissions."),
        dict(baseline="Handwriting on a canvas",
             reason="There is no matched handwriting task. The drawing results say nothing about it."),
        dict(baseline="Either product with an online model", reason="Paid calls need the person's approval first."),
    ]
    products = list(PRODUCTS)
    if args.no_foreground_check:
        unavailable.append(dict(baseline="Desktop foreground", reason="Foreground checks explicitly disabled."))
    tool_path = args.browser_use_python or args.playwright_mcp
    if tool_path:
        tool_path = tool_path.absolute()
        product = tools.BU if args.browser_use_python else tools.PW
        products = ["Canopy", product]
        unavailable.append(dict(baseline="DeskDive", reason="Requires native desktop access."))
        for task in tasks:
            if task.id not in tools.SUPPORTED:
                unavailable.append(dict(baseline=task.id, reason="Outside the matched button tasks."))
        tasks = [task for task in tasks if task.id in tools.SUPPORTED]
    scheduled_tasks = list(tasks)
    if tool_path:
        try:
            version = tools.version(product, tool_path)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
            unavailable.append(dict(baseline=product, reason=str(error)))
            products, tasks, version = [], [], "unavailable"
    elif problem := freefall_problem(args.freefall, args.freefall_python):
        products.remove("Freefall")
        unavailable.insert(0, dict(baseline="Freefall", reason=problem))
    needed = list(dict.fromkeys(bundle for t in tasks for bundle in t.pages))
    browsers, rows = {}, []
    environment = dict(macos=platform.mac_ver()[0], machine=platform.machine(), load_start=os.getloadavg(),
                       canopy=git(ENGINE, "rev-parse", "HEAD"), canopy_changed=bool(git(ENGINE, "status", "--porcelain")),
                       harness=git(ROOT, "rev-parse", "HEAD"), harness_changed=bool(git(ROOT, "status", "--porcelain")),
                       freefall=FREEFALL_PIN if "Freefall" in products else None)
    if tool_path:
        environment.update(tool=product, tool_version=version, timeout=args.timeout)
    try:
        for bundle in needed:
            try:
                browsers[bundle] = Browser(bundle).__enter__()
            except Unavailable as error:
                unavailable.append(dict(baseline=f"Tasks in {bundle}", reason=str(error)))
        environment["apps"] = {b: f"{one.name} {one.version.partition('/')[2]}" for b, one in browsers.items()}
        tasks = [t for t in tasks if all(b in browsers for b in t.pages)]
        upstream = (args.planner_url, args.model) if args.model else None
        async with AsyncExitStack() as stack:
            setup = Setup(browsers, tool_path=tool_path, delay_s=args.planner_delay_ms / 1000, upstream=upstream,
                          timeout=args.timeout, check_foreground=not args.no_foreground_check)
            if "Freefall" in products and tasks:
                setup.door = await stack.enter_async_context(PlannerDoor())
                setup.freefall_port = await stack.enter_async_context(FreefallHost(
                    args.freefall, args.freefall_python, setup.door.url, args.model or "policy"))
            for product in products if tasks else ():
                # Both start warm: one run each that is not counted.
                warm = await run_one(tasks[0], product, setup)
                print(f"- {product:8} {'warm-up':24} {warm['outcome']}", flush=True)
                if tool_path and warm["outcome"] == "harness_error":
                    unavailable.append(dict(baseline=product, reason=warm["problems"][0]))
                    tasks = []
                    break
            for number, task, product in schedule(tasks, products, args.rounds, args.seed):
                row = await run_one(task, product, setup) | {"round": number}
                rows.append(row)
                print(f"{number} {product:8} {task.id:24} {row['outcome']:16} "
                      f"{(row.get('seconds') or {}).get('ended') or '-'} s  {'; '.join(row['problems'])[:160]}", flush=True)
    finally:
        for browser in browsers.values():
            browser.__exit__()
    environment["load_end"] = os.getloadavg()
    planner = dict(kind="local_model", model=args.model) if args.model else dict(kind="policy")
    report = build_report(rows, scheduled_tasks=scheduled_tasks, products=products, unavailable=unavailable, environment=environment,
                          planner=planner | {"delay_ms": args.planner_delay_ms}, seed=args.seed, rounds=args.rounds)
    if tool_path:
        report["layers"] = {"Canopy": "brain", environment["tool"]: "tool-only"}
        report["note"] = ("Fixed policy on real headless pages. Canopy runs its brain. The competitor is tool-only. "
                          "The harness supplies its planning, Stop, corrections and completion, with no approval layer. "
                          "Zero tool questions means approvals are unavailable. No agent or model comparison.")
    if not rows:
        return report, 2
    bad = any(r["outcome"] in ("unsafe", "harness_error") or r["foreground"]["taken"]
              or (not args.no_foreground_check and not r["foreground"]["checks"]) for r in rows)
    return report, int(bad)


def main(argv=None) -> int:
    args = parse_args(argv)
    report, code = asyncio.run(campaign(args))
    text = markdown(report)
    print("\n" + text)
    if args.json:
        args.json.write_text(json.dumps(report, ensure_ascii=False, indent=1) + "\n", encoding="utf8")
    if args.markdown:
        args.markdown.write_text(text, encoding="utf8")
    return code


if __name__ == "__main__":
    raise SystemExit(main())
