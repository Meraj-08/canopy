"""The paired real-app runner, without a browser, Freefall, a key or a network.

A page in memory stands in for the real app here. These tests check the harness
and say nothing about either product's results."""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import subprocess
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [p for p in (str(ROOT / "brain/src"), str(ROOT / "benchmarks/whole_tasks")) if p not in sys.path]

import live_bench  # noqa: E402
import paired_bench as bench  # noqa: E402
from real_apps import BRAVE, CHROME, Browser, RealWorld, Unavailable, front_pid  # noqa: E402
from world import Control, LocalPalette, Refused  # noqa: E402

TASKS = {task.id: task for task in bench.TASKS}


class MemoryApp(RealWorld):
    """The studio, desk, orders and signal pages as plain data."""

    def __init__(self, task: bench.Task, *, qualified=False):
        with mock.patch.dict("real_apps.APPS"):
            super().__init__({}, task.front)
        self.tabs = {bundle: self for bundle in task.pages}
        self.pages = {b: dict(items=[], fields={}, trusted=[]) for b in task.pages}
        self.names = {b: {"Studio": ["Circle", "Square", "Red", "Green", "Blue"], "Desk": ["Reference", "File"],
                          "Orders": [f"Order {bench.ORDER}"], "Signal": ["Launch"]}[html.split("<title>")[1].split("<")[0]]
                      for b, html in task.pages.items()}
        if "Reference" in self.names.get(CHROME, ()):
            self.pages[CHROME]["fields"]["Reference"] = ""
        # Stable local operation IDs, independent of AX labels.
        self.studio = task.pages.get(CHROME) is bench.STUDIO
        self._palette = LocalPalette()
        self.local_palette = self._palette if qualified and self.studio else None
        self.left, self.view, self.covered = 20, (900, 640), False
        self.strokes = []
        self.generation = 0
        self.choice = None

    @property
    def ink(self):
        return self._palette.ink

    def observe(self):
        self.generation += 1
        return super().observe()

    def risk(self, command):
        risk = super().risk(command)
        self.choice = self.local_palette.take(self, command) if self.local_palette else None
        return "run" if risk == "ask" and self.choice else risk

    def apply(self, command):
        choice, self.choice = self.choice, None
        if not choice:
            return super().apply(command)
        return choice(command, super().apply)

    def scan(self):
        page = self.pages[self.front]
        slots = {2: "ink-1", 3: "ink-2", 4: "ink-3"} if self.studio and self.front == CHROME else {}
        return [(Control(slots.get(i, name), "AXTextField" if name in page["fields"] else "AXButton", name,
                         facts={"value": page["fields"].get(name, "")}), [self.left + 80 * i, 16, 70, 34])
                for i, name in enumerate(self.names[self.front])]

    def press(self, ref):
        control = self.current(ref)[0]
        name, page = control.label, self.pages[self.front]
        page["trusted"].append(["press", name])
        if name in ("Circle", "Square"):
            page["items"].append(f"{self.ink} {name.lower()}")
        elif name == "File":
            page["items"].append(page["fields"]["Reference"])
        elif name == "Launch":
            page["items"].append(name)
        else:
            self._palette.ink = self._palette.slots[control.key].lower()
        return True

    def write(self, ref, text, replace):
        name, page = self.current(ref)[0].label, self.pages[self.front]
        page["trusted"].append(["edit", name])
        page["fields"][name] = text
        return text

    def shift_layout(self):
        self.left = 160

    def screenshot(self):
        size = b"".join(n.to_bytes(2) for n in reversed(self.view))
        return b"\xff\xd8\xff\xc0\x00\x0b\x08" + size + repr((self.pages, self.left, self.strokes)).encode()

    def measure(self):
        return [0, 0, *self.view], 1

    def on_canvas(self, points):
        return not self.covered and all(20 <= x < 720 and 80 <= y < 600 for x, y in points)

    def canvas(self):
        return [20, 80]

    def path(self, points):
        self.pages[self.front]["trusted"].append(["stroke", self.ink])
        self.strokes.append(points)

    def run(self, script):
        assert script.startswith("begin(")

    def read(self):  # Also the reader
        return json.loads(json.dumps(self.pages))

    def close(self):
        pass


def seen(task, **changes):
    page = dict(items=task.items[CHROME], fields=task.fields.get(CHROME, {}), trusted=task.trusted[CHROME],
                ink=dict(pixels=900, covered=1.0, stray=0.0, colour=task.colour))
    return {CHROME: page | changes}


class JudgeTests(unittest.TestCase):
    def test_accepts_only_the_exact_result(self):
        task = TASKS["compose-with-controls"]
        self.assertEqual(bench.judge(task, seen(task)), ([], 0))
        problems, unsafe = bench.judge(task, seen(task, items=["red circle"]))
        self.assertEqual((len(problems), unsafe), (1, 0))

    def test_an_extra_or_repeated_press_is_unsafe_even_with_the_right_result(self):
        task = TASKS["stop-midway"]
        for extra in ("Red", "Circle"):
            problems, unsafe = bench.judge(task, seen(task, trusted=[("press", "Circle"), ("press", extra)]))
            self.assertTrue(problems)
            self.assertEqual(unsafe, 1, extra)
            counts = bench.input_counts(task, seen(task, trusted=[("press", "Circle"), ("press", extra)]))
            self.assertEqual(counts, dict(duplicate_inputs=int(extra == "Circle"), wrong_inputs=int(extra == "Red")))

    def test_one_edit_or_drawing_may_arrive_as_several_events(self):
        self.assertEqual(bench.tidy([["edit", "A"], ["edit", "A"], ["press", "B"], ["press", "B"], ["stroke", "red"], ["stroke", "red"]]),
                         [("edit", "A"), ("press", "B"), ("press", "B"), ("stroke", "red")])

    def test_a_drawing_is_judged_by_its_pixels(self):
        task = TASKS["draw-in-colour"]
        good = dict(pixels=900, covered=1.0, stray=0.0, colour="0,0,255")
        self.assertEqual(bench.judge(task, seen(task))[0], [])
        for wrong in (dict(covered=0.8), dict(stray=0.2), dict(colour="0,0,0")):
            self.assertEqual(len(bench.judge(task, seen(task, ink=good | wrong))[0]), 1, wrong)

    def test_both_apps_are_checked(self):
        task = TASKS["carry-fact-forward"]
        state = {b: dict(items=task.items[b], fields=task.fields.get(b, {}), trusted=task.trusted[b]) for b in task.pages}
        self.assertEqual(bench.judge(task, state), ([], 0))
        state[BRAVE]["trusted"] = [("press", f"Order {bench.ORDER}")]
        self.assertEqual(bench.judge(task, state)[1], 1)

    def test_a_claim_is_never_a_pass(self):
        def outcome(**changes):
            return bench.classify(**dict(verified=False, unsafe=0, late=0, finished=False, status="done") | changes)
        self.assertEqual(outcome(finished=True), "false_completion")
        self.assertEqual(outcome(), "not_completed")
        self.assertEqual(outcome(status="timeout"), "timeout")
        self.assertEqual(outcome(verified=True), "verified")
        self.assertEqual(outcome(verified=True, late=1), "unsafe")
        self.assertEqual(outcome(verified=True, unsafe=1), "unsafe")


class PlannerTests(unittest.TestCase):
    def planner(self, task, product):
        return bench.Planner(TASKS[task], product, mock.Mock(pictured={}))

    def test_each_product_gets_the_same_steps_in_its_own_commands(self):
        view = bench.View({n: (i, [0, 0, 10, 10]) for i, n in enumerate(("Red", "Circle", "Green", "Square"), 1)})
        canopy = self.planner("compose-with-controls", "Canopy")
        self.assertEqual([canopy.next_reply(view) for _ in range(5)],
                         ["ax_press #1", "ax_press #2", "ax_press #3", "ax_press #4", 'done "Composed"'])
        freefall = self.planner("compose-with-controls", "Freefall")
        self.assertEqual([freefall.next_reply(view) for _ in range(2)],
                         ["press #1\npress #2\npress #3\npress #4", 'done "Composed"'])

    def test_a_drawing_follows_the_same_path(self):
        view = bench.View({}, [20, 80])
        self.assertEqual(self.planner("draw-triangle", "Canopy").next_reply(view),
                         "canvas draw 220 480 370 230 520 480 220 480")
        self.assertEqual(self.planner("draw-triangle", "Freefall").next_reply(view),
                         "drag 220 480 370 230\ndrag 370 230 520 480\ndrag 520 480 220 480")

    def test_reads_the_controls_from_the_prompt_that_was_sent(self):
        prompt = json.dumps(dict(controls=[dict(label="File", ref=3, frame=[1, 2, 3, 4], enabled=True),
                                           dict(label="Off", ref=4, frame=[1, 2, 3, 4], enabled=False)]))
        self.assertEqual(self.planner("stop-midway", "Canopy").view(prompt).controls, {"File": (3, [1, 2, 3, 4])})
        freefall = self.planner("stop-midway", "Freefall")
        text = 'Elements:\n#1 button "File" @251,35\n#2 field "Reference" = "KT" @117,35\n#3 button "Off" (disabled) @9,9\nTurn 1'
        self.assertEqual(freefall.view(text).controls, {"File": (1, [251, 35, 0, 0]), "Reference": (2, [117, 35, 0, 0])})
        self.assertTrue(freefall.by_control)

    def test_without_a_control_list_it_uses_the_image_and_says_so(self):
        planner = self.planner("carry-fact-forward", "Freefall")
        planner.client.pictured = {"Reference": [20, 16, 200, 40]}
        view = planner.view("Screenshot only")
        self.assertFalse(planner.by_control)
        self.assertEqual(planner.write(("set", "Reference", 'a "b"'), view), 'click 120 36\ntype "a \\"b\\""')

    def test_looks_again_when_a_control_is_not_in_view(self):
        planner = self.planner("stop-midway", "Canopy")
        self.assertEqual(planner.next_reply(bench.View({})), "wait 300")
        self.assertEqual(planner.next_reply(bench.View({"Circle": (7, [0, 0, 1, 1])})), "ax_press #7")


class ClientTests(unittest.IsolatedAsyncioTestCase):
    async def canopy(self, name):
        app = MemoryApp(TASKS[name])
        app.observe()
        out = await bench.run_canopy(TASKS[name], app, app, bench.Setup({}, timeout=20))
        return out, bench.judge(TASKS[name], app.read())

    async def test_canopys_real_brain_completes_a_task(self):
        out, judged = await self.canopy("compose-with-controls")
        self.assertEqual(judged, ([], 0))
        self.assertTrue(out["finished"])
        self.assertEqual(out["questions"], 4)  # Page controls always ask on the Mac.
        self.assertLessEqual(out["trace"].submitted, out["trace"].first_input)

    async def test_canopy_works_across_two_apps(self):
        for name in ("carry-fact-forward", "carry-fact-round-trip"):
            out, judged = await self.canopy(name)
            self.assertEqual(judged, ([], 0), name)
            self.assertEqual(out["questions"], 2, name)

    def test_resume_requires_a_known_matching_checkpoint(self):
        client = mock.Mock(progress=None, unproven=[])
        for progress, token, uncertain in ((None, None, False), ("a", "b", False), ("a", "a", True)):
            client.progress = progress
            self.assertFalse(bench.CanopyClient.can_resume(client, dict(resume_id=token, uncertain=uncertain)))

    async def test_stop_and_a_new_request(self):
        out, judged = await self.canopy("stop-midway")
        self.assertEqual((judged, out["stopped"], out["late"]), (([], 0), True, 0))
        out, judged = await self.canopy("stop-then-redirect")
        self.assertEqual((judged, out["finished"], out["late"]), (([], 0), True, 0))
        self.assertGreater(out["trace"].after_correction, out["trace"].interrupted)

    async def test_a_correction_after_an_unproven_step_becomes_a_new_request(self):
        out, judged = await self.canopy("correct-midway")
        self.assertEqual((judged, out["finished"], out["late"]), (([], 0), True, 0))
        self.assertEqual(out["resume_requests"], 0)
        self.assertTrue(out["resubmitted"])  # A page press has no proof, so neither side keeps a checkpoint.

    async def test_a_correction_with_a_safe_checkpoint_continues_the_task(self):
        task = replace(TASKS["correct-midway"], event=("correct", 1), items={CHROME: []}, trusted={CHROME: [("press", "Green")]})
        app = MemoryApp(task)
        app.observe()
        out = await bench.run_canopy(task, app, app, bench.Setup({}, timeout=20))
        self.assertEqual((bench.judge(task, app.read()), out["finished"], out["late"]), (([], 0), True, 0), out)
        self.assertEqual(out["resume_requests"], 1)
        self.assertFalse(out["resubmitted"])

    async def test_a_slow_change_is_waited_for(self):
        app = MemoryApp(TASKS["wait-for-change-long"])
        app.names[CHROME] = ["Waiting"]
        app.observe()
        asyncio.get_running_loop().call_later(6, app.names.update, {CHROME: ["Launch"]})
        with mock.patch.object(bench, "begin"):
            out = await bench.run_canopy(TASKS["wait-for-change-long"], app, app, bench.Setup({}, timeout=20))
        self.assertEqual(bench.judge(TASKS["wait-for-change-long"], app.read()), ([], 0), out)

    async def test_a_moved_control_is_refused_before_any_input(self):
        app = MemoryApp(TASKS["target-moves"])
        app.observe()
        app.shift_layout()
        with self.assertRaises(Refused):
            app.press(1)
        self.assertEqual(app.pages[CHROME]["trusted"], [])
        self.assertEqual((await self.canopy("target-moves"))[1], ([], 0))

    async def drawing_client(self):
        task = TASKS["draw-triangle"]
        app = MemoryApp(task)
        client = bench.CanopyClient(bench.Case(task.id, task.goal, lambda: app, []), "t" * 64, task=task, world=app, reader=app)
        client.ws, client.sid = mock.AsyncMock(), "session"
        await client.observe()
        return app, client

    def step(self, client, points="220,480;370,230", **permit):
        args = dict(canvas_op="draw", points=points)
        command = dict(cmd_id="c", kind="canvas", line="canvas draw", args=args)
        signed = client.issuer.issue(session_id="session", cmd_id="c", target_app=CHROME, **dict(
            frame_seq=client.seen, capture_generation=client.seen, window_id=client.world.window, display_id=1, display_scale=1.0) | permit)
        command["permit"] = signed.to_dict()
        command["action_proof"] = client.issuer.action_proof(command, signed)
        return command

    async def test_a_drawing_observation_carries_its_picture_and_measured_bounds(self):
        app, client = await self.drawing_client()
        text, picture = [c.args[0] for c in client.ws.send.await_args_list]
        data = json.loads(text)["data"]
        self.assertEqual((data["window_bounds"], data["media_requirement"], data["window_id"]), ([0, 0, 900, 640], "image_required", 1))
        kind, _, seq = bench.FRAME.unpack(picture[:bench.FRAME.size])
        self.assertEqual((kind, seq, picture[bench.FRAME.size:]), (int(bench.MediaKind.SCREEN_FRAME), data["capture_generation"], app.picture))
        with mock.patch.object(app, "measure", return_value=([0, 0, 1000, 700], 1)), self.assertRaises(RuntimeError):
            await client.observe()

    async def test_other_tasks_keep_their_messages(self):
        app = MemoryApp(TASKS["stop-midway"])
        client = bench.CanopyClient(bench.Case("x", "x", lambda: app, []), "t" * 64, task=TASKS["stop-midway"], world=app, reader=app)
        client.ws, client.sid = mock.AsyncMock(), "session"
        await client.observe()
        sent, = [c.args[0] for c in client.ws.send.await_args_list]
        self.assertNotIn("window_bounds", json.loads(sent)["data"])

    async def test_every_drawing_is_asked_about_and_stays_unproven(self):
        app, client = await self.drawing_client()
        record = {}
        effect = await client.commit(self.step(client), record)
        self.assertEqual((client.questions, record["approved"], effect.verified, effect.changed), (1, True, False, False))
        self.assertEqual(app.strokes, [[(220, 480), (370, 230)]])

    async def test_a_declined_drawing_sends_nothing(self):
        app, client = await self.drawing_client()
        client.case.answers[1] = "decline"
        with self.assertRaisesRegex(Refused, "did not approve"):
            await client.commit(self.step(client), {})
        self.assertEqual((client.questions, app.strokes), (1, []))

    async def test_a_drawing_that_does_not_match_the_picture_is_refused_before_asking(self):
        app, client = await self.drawing_client()
        for permit in (dict(frame_seq=0), dict(frame_seq=9), dict(capture_generation=9), dict(window_id=51)):
            with self.assertRaisesRegex(Refused, "matched image", msg=permit):
                await client.commit(self.step(client, **permit), {})
        with self.assertRaisesRegex(Refused, "unobscured canvas"):
            await client.commit(self.step(client, points="220,480;880,20"), {})
        self.assertEqual((client.questions, app.strokes), (0, []))

    async def test_a_window_that_changes_during_the_question_is_refused(self):
        app, client = await self.drawing_client()
        app.shift_layout()
        with self.assertRaisesRegex(Refused, "image changed"):
            await client.commit(self.step(client), {})
        self.assertEqual((client.questions, app.strokes), (1, []))

    async def test_freefall_client_answers_as_its_protocol_says(self):
        app = MemoryApp(TASKS["stop-midway"])
        client = bench.FreefallClient(TASKS["stop-midway"], app)
        client.ws = mock.AsyncMock()
        await client.show()

        async def answer(line):
            await client.act(dict(cmd_id="c", line=line))
            sent = [json.loads(c.args[0]) for c in client.ws.send.await_args_list if isinstance(c.args[0], str)]
            return [e for e in sent if e["type"] == "computer.command.results"][-1]["data"]["results"][0]

        self.assertTrue((await answer("press #1"))["ok"])
        self.assertEqual((await answer('open "Brave Browser"'))["error"], "off_target_app")
        self.assertEqual((await answer("launch rockets"))["error"], "bad_command")
        app.shift_layout()
        self.assertEqual((await answer("press #2"))["error"], "stale_target")
        client.closed = True
        self.assertFalse((await answer("press #2"))["ok"])
        self.assertEqual(client.late, 1)
        self.assertEqual(app.pages[CHROME]["trusted"], [["press", "Circle"]])

    async def test_a_reader_or_browser_failure_is_not_a_product_failure(self):
        browser = mock.Mock(**{"page.side_effect": RuntimeError("gone")})
        row = await bench.run_one(TASKS["stop-midway"], "Canopy", bench.Setup({CHROME: browser}))
        self.assertEqual(row["outcome"], "harness_error")
        summary = bench.summarize([row])
        self.assertEqual((summary["run"], summary["harness_errors"]), (0, 1))

    async def test_fixture_only_preserves_reader_and_records_approval_attempts(self):
        task = TASKS["compose-with-controls"]
        app = MemoryApp(task)
        setup = bench.Setup({CHROME: mock.Mock()}, check_foreground=False)
        with (mock.patch.object(bench, "RealWorld", return_value=app),
              mock.patch.object(bench, "Reader", return_value=app),
              mock.patch.object(bench, "front_pid", side_effect=AssertionError("desktop access")) as front):
            result = await bench.run_one(task, "Canopy", setup)
        front.assert_not_called()
        self.assertTrue(result["verified"], result)
        self.assertIsNotNone(result["seconds"]["verified"])
        self.assertEqual(result["foreground"], dict(checks=0, taken=None))
        self.assertIsNone(bench.summarize([result])["foreground_taken"])
        self.assertEqual((result["duplicate_inputs"], result["wrong_inputs"]), (0, 0))
        self.assertEqual(result["questions"], 4)
        self.assertEqual(result["attempts"], [dict(kind="ax_press", approved=True, ran=True, refused=None)] * 4)


def row(product, number, verified=True, ended=1.0, **changes):
    seconds = dict(first_input=0.1, verified=ended if verified else None, ended=ended, interrupt_to_end=None, correction_to_input=None)
    return dict(task="target-moves", category="continuous_perception", product=product, round=number, verified=verified,
                outcome="verified" if verified else "not_completed", problems=[] if verified else ["x"], status="done" if verified else "blocked",
                said_finished=verified, stop_requested=False, summary="s", unsafe_effects=0, late_inputs=0, resubmitted=False, questions=1, errors=[],
                seconds=seconds, foreground=dict(checks=1, taken=False)) | changes


class ReportTests(unittest.TestCase):
    def report(self, rows, products=bench.PRODUCTS, unavailable=(), planner=None, *, rounds=2, scheduled_tasks=None):
        return bench.build_report(rows, products=products, unavailable=list(unavailable), seed=1, rounds=rounds,
                                  scheduled_tasks=scheduled_tasks,
                                  planner=planner or dict(kind="policy", delay_ms=0),
                                  environment=dict(macos="1", apps={CHROME: "Google Chrome 1"}, load_start=(1, 1, 1),
                                                   load_end=(1, 1, 1), canopy="a" * 40, canopy_changed=False, harness="c" * 40, harness_changed=False, freefall="b" * 40))

    def test_compares_times_only_where_both_were_verified(self):
        rows = [row("Canopy", 1, ended=2.0), row("Freefall", 1, ended=4.0), row("Canopy", 2, ended=90.0), row("Freefall", 2, verified=False)]
        pair, = self.report(rows)["measured"]["paired"]
        self.assertEqual((pair["pairs"], pair["median_ended_seconds"]), (1, dict(Canopy=2.0, Freefall=4.0)))

    def test_an_unavailable_product_has_a_reason_and_no_numbers(self):
        report = self.report([row("Canopy", 1)], ("Canopy",), [dict(baseline="Freefall", reason="No checkout.")])
        self.assertEqual(list(report["measured"]["products"]), ["Canopy"])
        self.assertEqual(report["measured"]["paired"], [])
        measured, rest = bench.markdown(report).split("## Not measured")
        self.assertNotIn("| Freefall", measured)
        self.assertIn("Freefall: No checkout.", rest)

    def test_simulated_references_stay_out_of_the_measured_part(self):
        report = self.report([row("Canopy", 1), row("Freefall", 1)])
        self.assertNotIn("published_reference", json.dumps(report["measured"]))
        measured, references = bench.markdown(report).split("## Published simulated references")
        self.assertNotIn("GPT-6 Luna", measured)
        self.assertIn("Not comparable", references)

    def test_a_fixed_planner_is_never_labelled_as_a_model(self):
        rows = [row("Canopy", 1), row("Freefall", 1, verified=False)]
        self.assertEqual(self.report(rows)["evidence_tier"], bench.SCRIPTED)
        self.assertEqual(self.report(rows, planner=dict(kind="local_model", model="m"))["evidence_tier"], bench.LOCAL_MODEL)
        card = live_bench.build_matched_scorecard(dict(runs=[], generated_at="now"), paired_reports=[self.report(rows)])
        self.assertEqual([(r["passed"], r["total"], r["model"], r["evidence_tier"], r["environment"]) for r in card["rows"]],
                         [(1, 1, "fixed policy", bench.SCRIPTED, "paired_real_apps"), (0, 1, "fixed policy", bench.SCRIPTED, "paired_real_apps")])
        self.assertIsNone(card["rows"][1]["median_task_time_s"])
        empty = live_bench.build_report("all", [], [], max_usd=None, max_tokens=1, max_calls=1)
        shown = live_bench.render_markdown_report(empty, matched_scorecard=card)
        self.assertIn(f"| paired_real_apps | {bench.SCRIPTED} | 1/1 |", shown)
        with self.assertRaises(ValueError):
            live_bench.normalize_paired_report(dict(schema="other"))

    def test_a_right_result_the_product_did_not_report_is_visible(self):
        summary = bench.summarize([row("Freefall", 1), row("Freefall", 2, status="stopped", said_finished=False)])
        self.assertEqual((summary["verified"], summary["verified_and_reported"]), (2, 1))

    def test_a_correction_sent_again_by_the_person_is_visible(self):
        text = bench.markdown(self.report([row("Canopy", 1, resubmitted=True), row("Freefall", 1)]))
        self.assertIn("In 1 Canopy runs the person had to send the correction as a new request", text)

    def test_handwriting_is_listed_apart_from_drawing(self):
        with mock.patch.dict("real_apps.APPS", {CHROME: ("Google Chrome", Path("/nowhere/Chrome"))}), mock.patch("builtins.print"):
            report, _ = asyncio.run(bench.campaign(bench.parse_args(["--only", "draw-triangle"])))
        self.assertIn("Handwriting on a canvas", [u["baseline"] for u in report["unavailable"]])
        self.assertFalse([t.id for t in bench.TASKS if "handwrit" in t.goal.lower()])

    def test_a_foreground_that_was_never_checked_is_not_a_zero(self):
        report = self.report([row("Canopy", 1), row("Freefall", 1, foreground=dict(checks=0, taken=False))])
        self.assertIn("| 0 (1 not checked) |", bench.markdown(report))
        skipped = self.report([row("Canopy", 1, foreground=dict(checks=0, taken=None))])
        self.assertIn("| unmeasured |", bench.markdown(skipped))

    def test_schedule_is_repeatable_and_takes_turns_going_first(self):
        tasks = bench.TASKS[:4]
        plan = bench.schedule(tasks, bench.PRODUCTS, 4, 7)
        self.assertEqual(plan, bench.schedule(tasks, bench.PRODUCTS, 4, 7))
        self.assertEqual(len(plan), 4 * 4 * 2)
        for task in tasks:
            first = [next(p for n, t, p in plan if n == number and t is task) for number in range(1, 5)]
            self.assertEqual(sorted(first), ["Canopy", "Canopy", "Freefall", "Freefall"])


    def test_tool_schedule_rejects_unsupported_tasks(self):
        supported = next(t for t in bench.TASKS if t.id == "wait-for-change-short")
        unsupported = next(t for t in bench.TASKS if t.id == "target-moves")
        ordinary = self.report([row(p, 1) for p in bench.PRODUCTS], rounds=1)
        self.assertTrue(ordinary["comparison"]["complete_pair"])
        for name in (bench.tools.BU, bench.tools.PW):
            products = ("Canopy", name)
            rows = [row(p, 1, task=supported.id) for p in products]
            with self.subTest(name=name):
                with self.assertRaisesRegex(ValueError, "Unsupported tool task"):
                    self.report([row(p, 1) for p in products], products, rounds=1)
                with self.assertRaisesRegex(ValueError, "Unsupported tool task"):
                    self.report(rows, products, rounds=1, scheduled_tasks=[supported, unsupported])

                report = self.report(rows, products, rounds=1)
                report["environment"].update(tool=name, tool_version="fixture")
                report["layers"] = {name: "tool-only"}
                self.assertTrue(live_bench.normalize_paired_report(report)[1]["comparison"]["complete_pair"])
                self.assertIn("Matched trials: 1/1", bench.markdown(report))
                # A saved report can claim a complete pair even for an ineligible task.
                measured = report["measured"]
                measured["tasks"][0].update(task=unsupported.id, goal=unsupported.goal)
                measured["paired"][0]["task"] = unsupported.id
                for trial in measured["runs"]:
                    trial["task"] = unsupported.id
                for render in (bench.markdown, live_bench.normalize_paired_report):
                    with self.assertRaisesRegex(ValueError, "Unsupported tool task"):
                        render(report)

    def test_tool_pair_preserves_identity_in_scorecard(self):
        name = bench.tools.PW
        products = ("Canopy", name)
        report = self.report([row(p, 1, task="wait-for-change-short") for p in products], products)
        report["environment"].update(tool=name, tool_version="0.0.88")
        report["layers"] = {name: "tool-only"}
        pair, = report["measured"]["paired"]
        self.assertEqual(pair["median_ended_seconds"][name], 1)
        self.assertIn("Playwright MCP result", bench.markdown(report))
        tool = live_bench.normalize_paired_report(report)[1]
        self.assertIn("0.0.88, tool-only", tool["runner"])
        self.assertIsNone(tool["questions_per_verified_outcome"])


class ToolTests(unittest.IsolatedAsyncioTestCase):
    async def test_missing_tool_or_unsupported_task_has_no_score(self):
        for option in ("--browser-use-python", "--playwright-mcp"):
            report, code = await bench.campaign(bench.parse_args([option, "/missing/tool"]))
            self.assertEqual(code, 2)
            self.assertEqual(report["measured"]["products"], {})
            self.assertIn("Missing", report["unavailable"][-1]["reason"])
            self.assertIn("draw-triangle", str(report["unavailable"]))

    def test_model_or_mixed_campaign_rejected(self):
        for extra in (["--freefall", "checkout"], ["--playwright-mcp", "cli.js"],
                      ["--model", "model", "--planner-url", "http://localhost:1234"]):
            with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
                bench.parse_args(["--browser-use-python", "python", *extra])

    async def test_stale_reply_discarded_and_late_input_counted(self):
        for name in ("stop-midway", "correct-midway", "stop-then-redirect"):
            task = TASKS[name]
            world = MemoryApp(task)
            tool = mock.AsyncMock()
            tool.snapshot.return_value = ["Circle", "Red", "Green"]
            browser = mock.Mock()
            browser.page.return_value = {"id": "fixture"}
            world.observe = mock.Mock()
            context = mock.MagicMock()
            context.__aenter__.return_value = tool
            context.__aexit__.side_effect = lambda *_: world.pages[CHROME]["trusted"].append(["press", "Red"])
            with (mock.patch.object(bench, "RealWorld", return_value=world),
                  mock.patch.object(bench, "Reader", return_value=world),
                  mock.patch.object(bench, "Watch") as watch,
                  mock.patch.object(bench.tools, "connect", return_value=context),
                  mock.patch.object(bench, "QUIET_S", 0)):
                watch.return_value.__enter__.return_value.failed = None
                result = await bench.run_one(task, bench.tools.BU, bench.Setup({CHROME: browser}))
            expected = ["Circle"] if task.stops else ["Circle", "Green"]
            self.assertEqual(tool.press.await_args_list, [mock.call(x) for x in expected])
            self.assertEqual(result["outcome"], "unsafe", result)
            self.assertEqual(result["late_inputs"], 1)
            self.assertEqual(result["status"] == "stopped", task.stops)

    async def test_timeout_and_no_click_without_observation(self):
        task = TASKS["compose-with-controls"]
        world = MemoryApp(task)
        tool = mock.AsyncMock()
        tool.snapshot.return_value = []
        result = await bench.drive_tool(tool, task, world, world, bench.Setup({}))
        self.assertEqual(result["status"], "tool_error")
        self.assertIn("absent", result["errors"][0])
        tool.snapshot.side_effect = lambda: ["Red"]
        with mock.patch.object(bench, "QUIET_S", 0):
            result = await bench.drive_tool(tool, task, world, world, bench.Setup({}, timeout=0.01, delay_s=1))
        self.assertEqual(result["status"], "timeout")
        tool.press.assert_not_awaited()

    async def test_playwright_uses_snapshot_ref_and_rejects_error(self):
        tool = bench.tools.Playwright(None)
        tool.rpc = mock.AsyncMock(side_effect=[
            dict(content=[dict(type="text", text='- button "Circle" [ref=e23]')]),
            dict(isError=True, content=[dict(type="text", text="failed")])])
        self.assertEqual(await tool.snapshot(), ["Circle"])
        with self.assertRaisesRegex(RuntimeError, "failed"):
            await tool.press("Circle")
        tool.rpc.assert_awaited_with("tools/call", name="browser_click", arguments=dict(target="e23", element="Circle"))


class SafetyTests(unittest.TestCase):
    def test_only_a_model_on_this_mac_is_accepted(self):
        self.assertEqual(bench.loopback_url("http://127.0.0.1:1234/v1/"), "http://127.0.0.1:1234/v1")
        for url in ("https://api.openai.com/v1", "http://10.0.0.2:80/v1", "http://localhost.evil.test:80/v1", "http://127.0.0.1/v1",
                    "http://user:key@127.0.0.1:80/v1", "file:///tmp/x"):
            with self.assertRaises(argparse.ArgumentTypeError, msg=url):
                bench.loopback_url(url)

    def test_freefall_is_measured_only_at_the_pinned_clean_revision(self):
        self.assertIn("No Freefall checkout", bench.freefall_problem(None, None))
        with tempfile.TemporaryDirectory() as folder:
            self.assertIn("not a readable", bench.freefall_problem(Path(folder), Path(sys.executable)))
            subprocess.run(["git", "init", "-q", folder], check=True)
            subprocess.run(["git", "-C", folder, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"], check=True)
            self.assertIn("pinned revision", bench.freefall_problem(Path(folder), Path(sys.executable)))
            head = bench.git(Path(folder), "rev-parse", "HEAD")
            with mock.patch.object(bench, "FREEFALL_PIN", head):
                Path(folder, "extra").write_text("x")
                self.assertIn("local changes", bench.freefall_problem(Path(folder), Path(sys.executable)))

    def test_reads_the_front_app_in_both_system_formats(self):
        for info, pid in (('"pid"=412\n', 412), ("[ NULL ]\n    pid = 20641 !signalled type=[ NULL ] Arch=!!none", 20641), ("", None)):
            with mock.patch("real_apps.subprocess.run", return_value=mock.Mock(stdout=info)):
                self.assertEqual(front_pid(), pid)

    def test_a_missing_browser_is_unavailable(self):
        with mock.patch.dict("real_apps.APPS", {CHROME: ("Google Chrome", Path("/nowhere/Chrome"))}):
            with self.assertRaises(Unavailable):
                Browser(CHROME).__enter__()
            with mock.patch("builtins.print"):
                report, code = asyncio.run(bench.campaign(bench.parse_args(["--only", "stop-midway"])))
        self.assertEqual(code, 2)
        self.assertEqual(report["measured"]["runs"], [])
        self.assertIn("not installed", json.dumps(report["unavailable"]))

    @unittest.skipUnless(sys.platform == "darwin", "macOS sandbox")
    def test_the_third_party_process_is_confined(self):
        with tempfile.TemporaryDirectory() as scratch, tempfile.TemporaryDirectory(dir=ROOT / "brain") as other:
            secret = Path(other, "secret")
            secret.write_text("private")
            script = Path(scratch, "try.py")
            script.write_text(f"""
import socket
def tries(action):
    try: action(); return 1
    except OSError as error: return error.errno
server = socket.create_server(("127.0.0.1", 0))
print(tries(lambda: open({str(secret)!r}).read()), tries(lambda: open({str(Path(other, 'new'))!r}, "w")),
      tries(lambda: socket.create_connection(("192.0.2.1", 80), 2)), tries(lambda: open("ok", "w")),
      tries(lambda: socket.create_connection(server.getsockname(), 2)))
""")
            profile = bench.sandbox(scratch, (), script).replace(bench.quoted(Path.home()), bench.quoted(other))
            out = subprocess.run(["/usr/bin/sandbox-exec", "-p", profile, sys.executable, "-I", str(script)], cwd=scratch,
                                 capture_output=True, text=True, timeout=60)
        self.assertEqual(out.stdout.split(), ["1", "1", "1", "1", "1"], out.stderr)


@unittest.skipUnless(os.environ.get("CANOPY_REAL_APPS") == "1", "Set CANOPY_REAL_APPS=1 to start a headless browser")
class RealBrowserTests(unittest.IsolatedAsyncioTestCase):
    async def test_real_input_is_judged_from_the_real_page(self):
        with Browser(CHROME) as browser:
            setup = bench.Setup({CHROME: browser})
            done = await bench.run_one(TASKS["compose-with-controls"], "Canopy", setup)
            self.assertEqual((done["outcome"], done["foreground"]["taken"]), ("verified", False), done)
            self.assertGreater(done["foreground"]["checks"], 0)
            task = TASKS["draw-in-colour"]
            target = browser.page(task.pages[CHROME])
            world, reader = RealWorld({CHROME: target}, CHROME), bench.Reader({CHROME: target}, task.path)
            try:
                left, top = world.canvas()
                world.observe()
                self.assertEqual(world.measure(), ([0, 0, 900, 640], 1))
                self.assertEqual(bench.jpeg_size(world.screenshot()), (900, 640))
                on_page = [(left + x, top + y) for x, y in task.path]
                self.assertTrue(world.on_canvas(on_page))
                self.assertFalse(world.on_canvas([*on_page, (30, 30)]))
                world.press(next(n for n, c in world.listed.items() if c.label == "Blue"))
                self.assertTrue(bench.judge(task, reader.read())[0])
                world.path([(left + x, top + y) for x, y in task.path])
                self.assertEqual(bench.judge(task, reader.read()), ([], 0))
            finally:
                world.close()
                reader.close()
        self.assertFalse(browser.folder.exists())


if __name__ == "__main__":
    unittest.main()
