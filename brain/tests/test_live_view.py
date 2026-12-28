"""Live view, from the Mac's socket through the task to the hosted conversation and back.

The connection handler, planning loop, action vision, bridge and hosted session are the production
ones. Only the Mac, the planner's HTTP endpoint and the far end of the hosted socket are scripted.
"""
import asyncio
import base64
import json
import os
import re
import sys
import tomllib
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

import httpx
import websockets

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain import action_vision
from canopy_brain.capture.vision import MAX_AGE_S
from canopy_brain.protocol import AXElement, Envelope
from canopy_brain.providers import parse_provider_spec
from canopy_brain.realtime import live
from canopy_brain.realtime.hosted import KEPT_PICTURES, connect_hosted
from canopy_brain.realtime.live_contract import LIVE_CAPABILITY, LIVE_PROVIDER, LiveScope
from canopy_brain.server import CanopyBrainServer
from canopy_brain.sharing import SharingChoices
from test_continuous_vision import CAPABILITIES, SCOPE, TOKEN, Socket, VisionFixture, jpeg

LIVE = CAPABILITIES + ["vision.action.v1", "budget.reserve.v1", LIVE_CAPABILITY]
OPENAI = {"openai": {"text": True, "pictures": True}}
PLANNER = "openai:gpt-6.1-terra"


class Hosted:
    """The provider's end of one conversation. It refuses what the real one refuses."""

    def __init__(self, fixture, url, headers):
        self.fixture, self.url, self.headers = fixture, url, headers
        self.sent, self.events, self.items = [], asyncio.Queue(), {}
        self.deleted, self.cancelled, self.turns = [], [], []
        self.closed = False

    def push(self, kind, **data):
        self.events.put_nowait(json.dumps({"type": kind, **data}))

    async def recv(self):
        event = await self.events.get()
        if event is None:
            raise websockets.exceptions.ConnectionClosedError(None, None)
        return event

    async def close(self):
        self.closed = True

    async def send(self, wire):
        if self.closed:
            raise websockets.exceptions.ConnectionClosedError(None, None)
        event = json.loads(wire)
        self.sent.append(event)
        kind = event["type"]
        if kind == "session.update":
            if self.fixture.accept:
                self.push("session.updated", session=event["session"])
        elif kind == "conversation.item.create" and self.fixture.refuse(event):
            self.push("error", error={"event_id": event.get("event_id"), "code": "invalid_image"})
        elif kind == "conversation.item.create":
            self.items[event["item"].get("id") or f"text{len(self.items)}"] = event["item"]
        elif kind == "conversation.item.delete":
            self.deleted.append(event["item_id"])
            del self.items[event["item_id"]]
        elif kind == "response.cancel":
            self.cancelled.append(event["response_id"])
        elif kind == "response.create":
            response, used = event["response"], []
            for part in response.get("input", []):
                if part["type"] == "item_reference":
                    if part["id"] not in self.items:
                        return self.push("error", error={"event_id": event["event_id"], "code": "item_not_found"})
                    used.append(self.items[part["id"]])
                else:
                    used.append(part)
            turn = {"id": f"resp_{len(self.turns)}", "tag": response["metadata"], "request": response,
                    "seen": used if "input" in response else list(self.items.values()),
                    "remembered": response.get("conversation") != "none"}
            self.turns.append(turn)
            self.fixture.hosted_turns.append(turn)
            self.push("response.created", response={"id": turn["id"], "metadata": turn["tag"]})
            answer = self.fixture.verdict(turn) if not turn["remembered"] else self.fixture.reply(turn)
            if answer is not None:
                self.answer(turn, answer)

    def answer(self, turn, text, *, done=True):
        for word in text.split(" "):
            self.push("response.output_text.delta", response_id=turn["id"], delta=word + " ")
        if done:
            self.done(turn)

    def done(self, turn, status="completed", **usage):
        self.push("response.done", response={"id": turn["id"], "metadata": turn["tag"], "status": status, "usage": {
            "input_tokens": 1000, "output_tokens": 10, "input_token_details": {"cached_tokens": 400}} | usage})


def shown(turn):
    """The pictures one hosted turn could see, oldest first."""
    return [base64.b64decode(part["image_url"].partition(",")[2]) for item in turn["seen"]
            for part in item["content"] if part["type"] == "input_image"]


def asked(turn):
    return json.loads(turn["seen"][-1]["content"][-1]["text"])


class Mac(Socket):
    """Records every reservation, as the app does while it is busy with an action."""

    def __init__(self):
        super().__init__()
        self.reserved, self.record, self.states = [], True, []

    async def send(self, wire):
        event = Envelope.from_json(wire)
        if event.type == "budget.reserve" and self.record:
            self.reserved.append(event.data["committed_usd"])
            self.inbox.put_nowait(Envelope("budget.recorded", {"request_id": event.data["request_id"]},
                                           session=event.session).to_json())
            return
        if event.type == "realtime.live.state":
            self.states.append(event.data)
        await super().send(wire)


class LiveFixture(VisionFixture):
    launch = {}

    async def asyncSetUp(self):
        self.enterContext(patch.dict(os.environ, {"OPENAI_API_KEY": "fixture"}, clear=True))
        self.hosts, self.hosted_turns, self.accept = [], [], True
        self.verdict = lambda turn: "wait"
        self.reply = lambda turn: "It is exporting your file."
        self.refuse = lambda event: False
        self.bodies, self.decide = [], lambda pictures: "ax_press #1"
        self.converse = lambda body: "The planner says hello."
        self.arrived, self.release = asyncio.Event(), asyncio.Event()
        self.release.set()
        self.server = CanopyBrainServer(**({
            "providers": [parse_provider_spec(PLANNER)], "owner_token": TOKEN, "action_timeout": 5,
            "transport": httpx.MockTransport(self.model), "live_provider": LIVE_PROVIDER,
            "live_connector": self.dial} | self.launch))
        self.socket = Mac()
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        self.addAsyncCleanup(self.close)
        self.generation = 1
        self.enterContext(patch("canopy_brain.capture.vision.MIN_INTERVAL_S", 0))

    async def dial(self, url, headers, max_size):
        self.hosts.append(Hosted(self, url, headers))
        return self.hosts[-1]

    async def model(self, request):
        body = json.loads(request.content)
        self.bodies.append(body)
        text = json.dumps(body)
        self.arrived.set()
        if "user_message" in text:
            line = self.converse(body)
        elif "action_in_progress" in text:
            line = "wait"
        else:
            await self.release.wait()
            line = self.decide(body)
        events = [{"choices": [{"delta": {"content": line + "\n"}}]},
                  {"choices": [{"delta": {}, "finish_reason": "stop"}]},
                  {"choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": 10}}]
        return httpx.Response(200, content="".join(
            f"data: {json.dumps(e)}\n\n" for e in events).encode() + b"data: [DONE]\n\n")

    def observe(self, *args, **changes):
        super().observe(*args, **({"sharing": OPENAI} | changes))

    async def start(self, goal="Press Next", **options):
        created = await self.connect(LIVE, **({"live_consent": True} | options))
        self.bridge = self.session.live_bridge
        self.observe(1, "start")
        self.submit("input.text.append", text=goal)
        return created

    async def acting(self, **options):
        """A native press is in flight and the hosted conversation is warm."""
        await self.start(**options)
        self.command = (await self.read("action.execute")).data["cmd_id"]
        await self.settle(lambda: self.bridge.live)

    def say(self, text, identifier="q1"):
        self.submit("realtime.say", id=identifier, text=text)

    async def answer(self, identifier="q1"):
        while True:
            reply = (await self.read("realtime.reply")).data
            if reply["id"] == identifier and reply["final"]:
                return reply

    def finish(self, ok=True):
        self.observe(9, "finished", cmd_id=self.command)
        self.submit("action.result", cmd_id=self.command, ok=ok, verified=ok, dispatch_certainty="observed_effect")


class Conversation(LiveFixture):
    async def test_a_question_is_answered_while_the_native_action_is_still_running(self):
        await self.acting()
        self.assertIsNone(await self.later(2, "exporting", 1, cmd_id=self.command))
        self.say("What is happening?")
        reply = await self.answer()
        self.assertEqual({k: reply[k] for k in ("text", "status", "route", "frame_seq")}, {
            "text": "It is exporting your file.", "status": "answered", "route": "live", "frame_seq": 2})
        # The action was neither paused, repeated nor released by the conversation.
        self.assertFalse(self.session.desktop.pending[1].done())
        self.assertEqual(self.session.action_vision.command, self.command)
        turn = next(t for t in self.hosted_turns if t["remembered"])
        self.assertEqual(shown(turn), [jpeg("start"), jpeg("exporting")])
        self.assertEqual((asked(turn)["user_message"], asked(turn)["goal"], asked(turn)["action_in_progress"]),
                         ("What is happening?", "Press Next", "ax_press"))
        self.assertFalse([b for b in self.bodies if "user_message" in json.dumps(b)])

    async def test_partial_text_arrives_before_the_reply_ends(self):
        await self.acting()
        self.reply = lambda turn: None
        self.say("What is happening?")
        await self.settle(lambda: any(t["remembered"] for t in self.hosted_turns))
        turn = next(t for t in self.hosted_turns if t["remembered"])
        self.hosts[0].answer(turn, "Exporting now with", done=False)
        partial = (await self.read("realtime.reply")).data
        self.assertEqual((partial["text"], partial["final"]), ("Exporting now with", False))
        self.hosts[0].answer(turn, "ten left.")
        self.assertEqual((await self.answer())["text"], "Exporting now with ten left.")

    async def test_later_questions_reuse_the_connection_and_the_uploaded_pictures(self):
        await self.acting()
        for index, text in enumerate(("What is this?", "And that?")):
            self.say(text, f"q{index}")
            self.assertEqual((await self.answer(f"q{index}"))["status"], "answered")
        [host] = self.hosts
        images = [e for e in host.sent if e["type"] == "conversation.item.create"
                  and e["item"]["content"][0]["type"] == "input_image"]
        self.assertEqual(len(images), 1)
        # The warm conversation already holds the first question, so it is not sent again.
        self.assertNotIn("earlier_turns", asked(self.hosted_turns[-1]))

    async def test_old_pictures_leave_the_provider(self):
        await self.acting()
        for seq in range(2, 8):
            self.assertIsNone(await self.later(seq, f"moment {seq}", 1, cmd_id=self.command))
            await self.settle(lambda: self.hosts[0].sent[-1]["type"] != "session.update"
                              and any(f"pic{seq}x" in json.dumps(e) for e in self.hosts[0].sent))
        await self.settle(lambda: sum("pic" in k for k in self.hosts[0].items) == KEPT_PICTURES)
        self.assertEqual(len(self.hosts[0].deleted), 7 - KEPT_PICTURES)

    async def test_a_newer_question_replaces_an_unfinished_one(self):
        await self.acting()
        self.reply = lambda turn: None if "First" in json.dumps(asked(turn)) else "Second answer."
        self.say("First?", "a")
        await self.settle(lambda: any(t["remembered"] for t in self.hosted_turns))
        self.say("Second?", "b")
        first, second = await self.answer("a"), await self.answer("b")
        self.assertEqual((first["status"], first["text"]), ("superseded", ""))
        self.assertEqual(second["text"], "Second answer.")
        await self.settle(lambda: self.hosts[0].cancelled)

    async def test_private_and_malformed_questions_never_leave_this_mac(self):
        await self.acting()
        before = len(self.hosted_turns), len(self.bodies)
        self.say("My password is hunter2-Secret! what now?")
        self.assertEqual((await self.answer())["status"], "refused")
        for data in ({"id": "x"}, {"id": "x", "text": " "}, {"id": "x", "text": "a", "command": "ax_press #1"},
                     {"id": 4, "text": "a"}, {"id": "x", "text": "a" * 2001}):
            self.submit("realtime.say", **data)
            self.assertEqual((await self.read("error")).data["code"], "live_unavailable")
        self.assertEqual((len(self.hosted_turns), len(self.bodies)), before)

    async def test_a_reply_cannot_act(self):
        await self.acting()
        self.reply = lambda turn: "ax_press #1"
        self.say("Press it again")
        await self.answer()
        kinds = []
        while not self.socket.sent.empty():
            kinds.append(self.socket.sent.get_nowait().type)
        self.assertNotIn("action.execute", kinds)
        setup = self.hosts[0].sent[0]["session"]
        self.assertEqual((setup["tools"], setup["tool_choice"], setup["output_modalities"]), ([], "none", ["text"]))
        self.assertIsNone(setup["audio"]["input"]["turn_detection"])

    async def test_no_task_means_no_model_call(self):
        await self.connect(LIVE, live_consent=True)
        self.observe(1, "start")
        self.say("Hello?")
        self.assertEqual((await self.answer())["status"], "idle")
        self.assertFalse(self.hosts or self.bodies)


class Watching(LiveFixture):
    async def test_the_warm_session_pauses_the_action(self):
        self.verdict = lambda turn: "pause" if shown(turn)[-1] == jpeg("warning") else "wait"
        await self.acting()
        self.assertIsNone(await self.later(2, "warning", 1, cmd_id=self.command))
        self.assertEqual((await self.read("action.pause")).data, {"cmd_id": self.command, "seq": 2})
        [turn] = self.hosted_turns
        self.assertEqual(shown(turn), [jpeg("start"), jpeg("warning")])
        self.assertEqual(turn["request"]["conversation"], "none")
        self.assertEqual(len(self.bodies), 1)  # The planner's own decision only.

    async def test_a_verdict_and_an_answer_overlap_without_mixing(self):
        await self.acting()
        self.reply = lambda turn: None
        self.say("What is happening?")
        await self.settle(lambda: self.hosted_turns)
        self.verdict = lambda turn: "pause"
        self.assertIsNone(await self.later(2, "warning", 1, cmd_id=self.command))
        await self.read("action.pause")
        talk = next(t for t in self.hosted_turns if t["remembered"])
        watch = next(t for t in self.hosted_turns if not t["remembered"])
        self.assertNotIn("What is happening?", json.dumps(watch["seen"]))
        self.assertNotEqual(talk["id"], watch["id"])

    async def test_a_verdict_about_a_replaced_picture_is_ignored(self):
        self.verdict = lambda turn: None
        await self.acting()
        self.assertIsNone(await self.later(2, "warning", 1, cmd_id=self.command))
        await self.settle(lambda: len(self.hosted_turns) == 1)
        self.assertIsNone(await self.later(3, "calm", 1, cmd_id=self.command))
        self.verdict = lambda turn: "wait"
        self.hosts[0].answer(self.hosted_turns[0], "pause")
        await self.settle(lambda: len(self.hosted_turns) == 2)
        await asyncio.sleep(0.05)
        self.assertFalse(self.session.action_vision.paused)

    async def test_a_late_verdict_falls_back_to_the_planner_then_stops_costing_time(self):
        self.verdict = lambda turn: None
        with patch.object(live, "JUDGE_TIMEOUT_S", 0.05):
            await self.acting()
            for seq in (2, 3, 4):
                bodies = len(self.bodies)
                self.assertIsNone(await self.later(seq, f"moment {seq}", 1, cmd_id=self.command))
                await self.settle(lambda: len(self.bodies) == bodies + 1)
        self.assertEqual(len(self.hosted_turns), live.JUDGE_FAILURES)
        await self.settle(lambda: len(self.hosts[0].cancelled) == live.JUDGE_FAILURES)

    async def test_only_a_live_session_watches_for_longer(self):
        await self.acting()
        for seq in range(2, 2 + action_vision.LIVE_MAX_UPDATES):
            self.assertIsNone(await self.later(seq, f"moment {seq}", 1, cmd_id=self.command))
        self.assertEqual(await self.later(99, "more", 1, cmd_id=self.command), "frame_limit")


class Revocation(LiveFixture):
    async def pending(self):
        """A question and a verdict are both unanswered."""
        self.verdict = self.reply = lambda turn: None
        await self.acting()
        self.assertIsNone(await self.later(2, "exporting", 1, cmd_id=self.command))
        self.say("What is happening?")
        await self.settle(lambda: len(self.hosted_turns) == 2)
        self.say_turn = next(t for t in self.hosted_turns if t["remembered"])
        return self.hosts[0]

    async def silent(self, host):
        """Late provider events change nothing, and nothing more is sent."""
        sent = len(host.sent)
        for turn in host.turns:
            host.answer(turn, "pause")
        await asyncio.sleep(0.05)
        self.assertEqual(len(host.sent), sent)
        while not self.socket.sent.empty():
            event = self.socket.sent.get_nowait()
            self.assertNotIn(event.type, ("action.pause", "action.execute"))
            self.assertFalse(event.type == "realtime.reply" and event.data["text"])

    async def test_stop_ends_the_conversation_at_once(self):
        host = await self.pending()
        self.submit("task.dismiss")
        self.assertEqual((await self.answer())["status"], "stopped")
        await self.settle(lambda: host.closed)
        await self.silent(host)
        self.assertEqual({r.status for r in self.session.budget.reservations if r.role == "live"}, {"failed_pending"})

    async def test_stop_is_synchronous(self):
        host = await self.pending()
        inner = self.bridge._host
        self.session.stop_all()
        self.assertTrue(inner.closed)
        self.assertIsNone(self.bridge._host)
        self.assertFalse(inner._turns or inner._pictures)
        await self.silent(host)

    async def test_hold_and_revocation_end_it(self):
        for reason in ("capture_held", "scope_revoked"):
            with self.subTest(reason=reason):
                host = await self.pending()
                self.submit("observation.held", reason=reason)
                self.assertEqual((await self.answer())["status"], "stopped")
                await self.settle(lambda: host.closed)
                await self.silent(host)
                await self.close()
                await self.asyncSetUp()

    async def test_stop_does_not_wait_for_a_connection_that_is_still_opening(self):
        self.accept = False
        await self.start()
        await self.read("action.execute")
        await self.settle(lambda: self.hosts and self.hosts[0].sent)
        self.submit("task.dismiss")
        await self.settle(lambda: self.hosts[0].closed and not self.bridge._jobs)
        self.assertFalse(self.bridge.live)

    async def test_another_window_starts_an_empty_conversation(self):
        await self.acting()
        self.say("Remember the word heron")
        await self.answer()
        first = self.hosts[0]
        self.decide = lambda body: "wait 1500"
        # The action opened another window. Its result arrives with that window's first picture.
        self.observe(9, "other", cmd_id=self.command, window_id=8, scope_id="0" * 8 + SCOPE[8:])
        self.submit("action.result", cmd_id=self.command, ok=True, verified=True, dispatch_certainty="observed_effect")
        # The task itself stops on such a change. Until it does, the new window gets a new conversation.
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        await self.settle(lambda: len(self.hosts) == 2 and self.hosts[1].closed)
        self.assertTrue(first.closed)
        second = json.dumps(self.hosts[1].sent)
        self.assertNotIn("heron", second)
        self.assertNotIn(base64.b64encode(jpeg("start")).decode(), second)
        self.assertFalse(self.bridge.memory._history or self.bridge._latest)

    def leave(self, window, scope=SCOPE):
        """The window changes under a task whose questions only the planner has answered."""
        self.session.observed_window_id, self.session.scope_id = window, scope
        self.session.vision.restrict_to(self.session._vision_scope())

    async def test_leaving_and_returning_never_recovers_planner_history(self):
        async def refuse(*_):
            raise OSError

        for index, (window, scope) in enumerate(((None, SCOPE), (8, "0" * 8 + SCOPE[8:]))):
            with self.subTest(window=window):
                self.server.live_connector = refuse
                self.decide = lambda body: "wait 1500"
                await self.start()
                await self.settle(lambda: self.bridge._latest and not self.bridge._host)
                for number in range(2):
                    self.say(f"Remember heron {number}", f"a{number}")
                    self.assertEqual((await self.answer(f"a{number}"))["route"], "planner")
                self.assertIn("heron 0", json.dumps(self.bodies[-1]))
                self.bridge._latest = None  # As 209 found it: nothing hosted and no picture held.
                epoch = self.bridge.epoch
                self.leave(window, scope)
                self.assertGreater(self.bridge.epoch, epoch)
                for number in range(2):
                    self.say(f"Elsewhere {number}", f"b{number}")
                    self.assertEqual((await self.answer(f"b{number}"))["status"], "answered")
                    self.assertNotIn("heron", json.dumps(self.bodies[-1]))
                self.leave(7)
                self.say("Back?", "c")
                await self.answer("c")
                self.assertNotIn("heron", json.dumps(self.bodies[-1]))
                await self.close()
                await self.asyncSetUp()

    async def test_a_planner_answer_that_ignores_cancellation_is_dropped_after_drift(self):
        started, finish = asyncio.Event(), asyncio.Event()

        async def stubborn(text, earlier, epoch):
            started.set()
            while not finish.is_set():
                try:
                    await finish.wait()
                except asyncio.CancelledError:
                    finish.set()
            return "Late words about the old window."

        self.decide, self.accept = lambda body: "wait 1500", False
        await self.start()
        await self.settle(lambda: self.bridge._latest)
        with patch.object(self.bridge, "_ask_planner", stubborn), \
                patch.object(self.bridge.memory, "complete") as completed:
            self.say("What is this?")
            await asyncio.wait_for(started.wait(), 3)
            self.leave(8, "0" * 8 + SCOPE[8:])
            reply = await self.answer()
        self.assertEqual((reply["status"], reply["text"]), ("unavailable", ""))
        completed.assert_not_called()

    async def test_every_revocation_clears_memory(self):
        for end in (lambda s: s.stop_all(), lambda s: s.hold_capture(), lambda s: s.revoke_capture_scope(),
                    lambda s: self.leave(8, "0" * 8 + SCOPE[8:])):
            await self.acting()
            self.say("Remember the word heron")
            await self.answer()
            memory = self.bridge.memory
            self.assertTrue(memory._history)
            end(self.session)
            self.assertFalse(memory._history or memory._scope or self.bridge._latest or self.bridge._host)
            await self.close()
            await self.asyncSetUp()

    async def test_a_waiting_question_does_not_move_to_another_window(self):
        await self.acting()
        self.session.elements[2] = AXElement(2, "AXTextField", "Code", (0, 0, 9, 9), secure=True)
        self.bridge.show(live.LivePicture(50, 1.0, jpeg("late")))
        self.assertFalse(self.bridge._readable())
        self.say("What is in this window?")
        await self.settle(lambda: self.bridge._question)
        await asyncio.sleep(0.1)
        self.leave(8, "0" * 8 + SCOPE[8:])
        del self.session.elements[2]
        self.assertTrue(self.bridge._readable())
        self.assertEqual((await self.answer())["status"], "unavailable")
        self.assertNotIn("What is in this window?", json.dumps([h.sent for h in self.hosts] + self.bodies))

    async def test_a_question_asked_while_the_same_window_is_read_again_is_answered(self):
        self.decide = lambda body: "wait 1500"
        await self.start()
        await self.settle(lambda: self.bridge.live)
        await self.settle(lambda: self.session.vision._frames[-1].decision == "wait")
        self.submit("ax.invalidated")
        await self.settle(lambda: not self.bridge._readable())
        self.say("What is happening?")
        await self.settle(lambda: self.bridge._question)
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        self.observe(2, "again", cmd_id=inspect["cmd_id"])
        self.submit("action.result", cmd_id=inspect["cmd_id"], ok=True, verified=True, evidence="Inspected.",
                    dispatch_certainty="not_sent")
        self.assertEqual((await self.answer())["status"], "answered")

    async def test_a_scope_with_a_missing_part_never_opens_or_reuses_a_conversation(self):
        for missing in ("window_id", "display_id"):
            with self.subTest(missing=missing):
                self.decide = lambda body: "wait 1500"
                await self.connect(LIVE, live_consent=True)
                self.bridge = self.session.live_bridge
                with patch.object(self.bridge.memory, "begin", wraps=self.bridge.memory.begin) as remembered:
                    self.observe(1, "start", **{missing: None})
                    self.submit("input.text.append", text="Press Next")
                    await self.settle(lambda: self.bridge._task)
                    for index in range(2):
                        self.say(f"What about step {index}?", f"q{index}")
                        reply = await self.answer(f"q{index}")
                        self.assertEqual((reply["status"], reply["route"]), ("answered", "planner"))
                    self.assertIsNone(self.bridge.scope())
                    remembered.assert_not_called()
                self.assertFalse(self.hosts)
                self.assertNotIn("step 0", json.dumps(self.bodies[-1]))
                await self.close()
                await self.asyncSetUp()
        whole = LiveScope("a", 1, "t", "s", 1, "p")
        self.assertTrue(whole.complete)
        self.assertFalse(LiveScope("a", None, "t", None, None, "p").complete)

    async def test_the_next_task_starts_empty(self):
        await self.acting()
        self.say("Remember the word heron")
        await self.answer()
        self.decide = lambda body: "done finished"
        self.finish()
        await self.read("task.updated")
        await self.settle(lambda: self.hosts[0].closed)
        self.decide = lambda body: "wait 1500"
        self.submit("input.text.append", text="Press Next again")
        await self.settle(lambda: len(self.hosts) == 2 and self.bridge.live)
        self.say("Which word?", "q2")
        await self.answer("q2")
        self.assertNotIn("heron", json.dumps(self.hosts[1].sent))

    async def test_withdrawn_pictures_close_it(self):
        await self.acting()
        self.session.sharing = type(self.session.sharing)(text=frozenset({"openai"}))
        self.bridge.show(live.LivePicture(50, 1.0, jpeg("late")))
        await self.settle(lambda: self.hosts[0].closed)
        self.assertNotIn(base64.b64encode(jpeg("late")).decode(), json.dumps(self.hosts[0].sent))

    async def test_a_secure_field_closes_it(self):
        await self.acting()
        self.session.elements[2] = AXElement(2, "AXTextField", "Code", (0, 0, 9, 9), secure=True)
        self.bridge.show(live.LivePicture(50, 1.0, jpeg("late")))
        await self.settle(lambda: self.hosts[0].closed)
        self.say("What is the code?")
        with patch.object(live, "SETTLE_TIMEOUT_S", 0.05):
            self.assertEqual((await self.answer())["status"], "unavailable")


class QuestionPictureRetry(LiveFixture):
    async def _question(self, change):
        self.accept = False
        await self.start()
        await self.read("action.execute")
        attempts = []

        async def handle(request):
            attempts.append(request.url.host)
            if len(attempts) == 1:
                change()
                raise httpx.ConnectError("offline", request=request)
            return await self.model(request)

        self.session.router.adapters[0].transport = httpx.MockTransport(handle)
        with patch.object(self.session.privacy, "record_egress", wraps=self.session.privacy.record_egress) as audit:
            self.say("What is happening?")
            result = await self.answer()
            self.assertEqual(audit.call_count, 1)
            self.assertTrue(audit.call_args.kwargs["frame_included"])
        self.assertEqual(result["route"], "planner")
        return len(attempts), result["status"], self.session.budget.reservations[-1].status

    async def test_fresh_question_retries_once(self):
        self.assertEqual(await self._question(lambda: None), (2, "answered", "settled"))

    async def test_replaced_picture_cannot_be_resent(self):
        def replace():
            self.bridge.show(live.LivePicture(2, 2.0, jpeg("changed")))

        self.assertEqual(await self._question(replace), (1, "unavailable", "released"))

    async def test_question_retry_requires_original_scope(self):
        def switch():
            self.session.scope_id = "another-window"

        self.assertEqual(await self._question(switch), (1, "unavailable", "released"))

    async def test_question_retry_requires_picture_consent(self):
        def revoke():
            self.session.sharing = SharingChoices.from_wire({})

        self.assertEqual(await self._question(revoke), (1, "unavailable", "released"))

    async def test_question_retry_honors_stop(self):
        def stop():
            self.session.stopped = True

        self.assertEqual(await self._question(stop), (1, "unavailable", "released"))


class Fallback(LiveFixture):
    async def test_a_refused_connection_leaves_the_task_and_questions_working(self):
        async def refuse(*_):
            raise OSError("secret host detail")

        self.server.live_connector = refuse
        await self.start()
        self.command = (await self.read("action.execute")).data["cmd_id"]
        self.assertIsNone(await self.later(2, "exporting", 1, cmd_id=self.command))
        await self.settle(lambda: len(self.bodies) == 2)
        self.say("What is happening?")
        reply = await self.answer()
        self.assertEqual((reply["text"], reply["route"]), ("The planner says hello.", "planner"))
        self.assertFalse(self.session.desktop.pending[1].done())

    async def test_a_lost_connection_is_answered_by_the_planner_with_earlier_turns(self):
        await self.acting()
        self.say("What is happening?")
        await self.answer()
        self.reply = lambda turn: None
        self.say("And now?", "q2")
        await self.settle(lambda: len(self.hosted_turns) == 2)
        self.hosts[0].events.put_nowait(None)
        reply = await self.answer("q2")
        self.assertEqual((reply["text"], reply["route"], reply["status"]),
                         ("The planner says hello.", "planner", "answered"))
        self.assertIn("exporting your file", json.dumps(self.bodies[-1]))

    async def test_state_reports_live_then_fallback_with_latency(self):
        await self.acting()
        await self.settle(lambda: self.socket.states)
        state = self.socket.states[-1]
        self.assertEqual((state["state"], state["provider"]), ("live", LIVE_PROVIDER))
        self.assertGreaterEqual(state["connect_ms"], 0)
        self.say("What is happening?")
        await self.answer()
        host = self.bridge._host
        self.hosts[0].events.put_nowait(None)
        await self.settle(lambda: host.closed)
        self.assertIsNone(await self.later(2, "exporting", 1, cmd_id=self.command))
        await self.settle(lambda: len(self.socket.states) == 2)
        state = self.socket.states[-1]
        self.assertEqual((state["state"], state["reason"]), ("fallback", "connection_lost"))
        self.assertGreater(state["reply_ms"], 0)

    async def test_a_refused_turn_does_not_reach_the_user_as_provider_text(self):
        await self.acting()
        host = self.hosts[0]
        host.items.clear()
        self.verdict = lambda turn: "pause"
        self.assertIsNone(await self.later(2, "warning", 1, cmd_id=self.command))
        await self.settle(lambda: len(self.bodies) == 2)
        self.assertTrue(self.bridge.live)

    async def test_a_question_leaves_the_planners_own_connection_alone(self):
        self.release.clear()
        self.accept = False
        await self.start()
        await asyncio.wait_for(self.arrived.wait(), 3)
        self.say("What are you doing?")
        self.assertEqual((await self.answer())["route"], "planner")
        self.release.set()
        self.assertEqual((await self.read("action.execute")).data["kind"], "ax_press")


    async def test_a_refused_picture_is_never_answered_from_the_one_before(self):
        await self.acting()
        first = self.hosts[0]
        self.refuse = lambda event: "input_image" in json.dumps(event)
        self.assertIsNone(await self.later(2, "exporting", 1, cmd_id=self.command))
        self.say("What is happening?")
        reply = await self.answer()
        self.assertEqual((reply["status"], reply["route"], reply["frame_seq"]), ("answered", "planner", 2))
        self.assertTrue(first.closed)
        [body] = [b for b in self.bodies if "user_message" in json.dumps(b)]
        self.assertIn(base64.b64encode(jpeg("exporting")).decode(), json.dumps(body))
        self.assertNotIn(base64.b64encode(jpeg("start")).decode(), json.dumps(body))

    async def test_a_picture_refused_during_its_own_question_fails_that_question_over(self):
        await self.acting()
        self.refuse = lambda event: "input_image" in json.dumps(event)
        self.bridge._latest = live.LivePicture(2, 2.0, jpeg("exporting"))  # Not uploaded yet.
        self.say("What is happening?")
        reply = await self.answer()
        self.assertEqual((reply["route"], reply["frame_seq"]), ("planner", 2))
        self.assertEqual([r.status for r in self.session.budget.reservations if r.role == "live"], ["failed_pending"])


class Budget(LiveFixture):
    async def test_a_turn_must_fit_in_the_remaining_share(self):
        def committed(usd):
            return self.session.budget.reserve("openai-realtime", int(usd / 5e-6), 0, model="gpt-realtime-2.1",
                                               role="live", awaits_recording=True)

        for before, route in ((0.49, "planner"), (0.43, "live")):  # One question reserves $0.062288.
            with self.subTest(before=before):
                await self.acting()
                budget = self.session.budget
                budget.max_usd = 1.0
                committed(before)
                self.say("What is happening?")
                self.assertEqual((await self.answer())["route"], route)
                self.assertLessEqual(budget.committed_to("openai-realtime"), 0.5)
                self.assertIsNone(budget.cap_reason)
                await self.close()
                await self.asyncSetUp()

    async def test_every_paid_turn_is_recorded_first_and_settled_with_cached_tokens(self):
        await self.acting()
        self.assertFalse([r for r in self.session.budget.reservations if r.role == "live"])  # Connecting is free.
        self.say("What is happening?")
        await self.answer()
        [res] = [r for r in self.session.budget.reservations if r.role == "live"]
        self.assertEqual(res.status, "settled")
        self.assertAlmostEqual(res.actual_usd, (600 * 5 + 400 * 0.5 + 10 * 24) / 1e6)
        self.assertGreater(self.socket.reserved[-1], res.actual_usd)

    async def test_a_declined_reservation_sends_nothing(self):
        await self.acting()
        self.server.SPEND_RECORD_TIMEOUT = 0.05
        self.socket.record = False
        self.say("What is happening?")
        self.assertEqual((await self.answer())["status"], "unavailable")
        self.assertFalse(self.hosted_turns)

    async def test_live_view_cannot_spend_the_tasks_half(self):
        await self.acting()
        with patch.object(live, "BUDGET_SHARE", 0.0):
            self.say("What is happening?")
            self.assertEqual((await self.answer())["route"], "planner")
        self.assertFalse(self.hosted_turns)


class OptIn(LiveFixture):
    async def refused(self, capabilities=LIVE, **options):
        created = await self.connect(capabilities, **options)
        self.assertNotIn(LIVE_CAPABILITY, created.data["capabilities"])
        self.assertNotIn("live_provider", created.data)
        self.assertIsNone(self.session.live_bridge)
        self.observe(1, "start")
        self.submit("input.text.append", text="Press Next")
        await self.read("action.execute")
        self.submit("realtime.say", id="q", text="Hello")
        self.assertEqual((await self.read("error")).data["code"], "live_unavailable")
        self.assertFalse(self.hosts)

    async def test_the_connection_must_carry_consent(self):
        await self.refused()

    async def test_the_connection_must_ask(self):
        await self.refused([c for c in LIVE if c != LIVE_CAPABILITY], live_consent=True)

    async def test_spending_must_be_recorded(self):
        await self.refused([c for c in LIVE if c != "budget.reserve.v1"], live_consent=True)

    async def test_no_key(self):
        with patch.dict(os.environ, clear=True):
            created = await self.connect(LIVE, live_consent=True)
        self.assertNotIn(LIVE_CAPABILITY, created.data["capabilities"])

    async def test_granted(self):
        created = await self.start()
        self.assertIn(LIVE_CAPABILITY, created.data["capabilities"])
        self.assertEqual(created.data["live_provider"], LIVE_PROVIDER)
        await self.settle(lambda: self.hosts)
        self.assertEqual(self.hosts[0].url, "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1")
        self.assertNotIn("OpenAI-Beta", self.hosts[0].headers)


class NotLaunched(LiveFixture):
    launch = {"live_provider": None}

    async def test_the_launch_must_allow_it(self):
        created = await self.connect(LIVE, live_consent=True)
        self.assertNotIn(LIVE_CAPABILITY, created.data["capabilities"])


class AnotherCompany(LiveFixture):
    launch = {"providers": [parse_provider_spec("anthropic:claude-sonnet-5-6")]}

    async def test_live_view_never_adds_a_second_company(self):
        created = await self.connect(LIVE, live_consent=True)
        self.assertNotIn(LIVE_CAPABILITY, created.data["capabilities"])


class Launch(unittest.TestCase):
    def test_the_server_refuses_an_unsafe_live_launch(self):
        good = dict(live_provider=LIVE_PROVIDER, owner_token=TOKEN)
        plain = CanopyBrainServer(owner_token=TOKEN)
        self.assertIsNone(plain.live_provider)
        CanopyBrainServer(**good)
        for bad in (dict(local_only=True), dict(host="0.0.0.0"), dict(owner_token=None),
                    dict(live_provider="gemini-live:x")):
            with self.assertRaises(ValueError):
                CanopyBrainServer(**(good | bad))


class Dialing(unittest.IsolatedAsyncioTestCase):
    def test_the_package_requires_a_version_the_connector_accepts(self):
        root = Path(__file__).resolve().parents[2]
        declared = tomllib.loads((root / "brain/pyproject.toml").read_text())["project"]["dependencies"]
        [requirement] = [d for d in declared if d.startswith("websockets")]
        # Version 15 added the proxy option that the connector turns off.
        self.assertGreaterEqual(int(re.fullmatch(r"websockets>=(\d+)(?:\.\d+)*", requirement)[1]), 15)
        self.assertIn(f"`{requirement}`", (root / "docs/packaging.md").read_text())

    async def test_the_real_connector_sends_the_key_once_and_follows_no_redirect(self):
        seen = []

        async def echo(ws):
            seen.append(ws.request.headers.get("Authorization"))
            await ws.send(await ws.recv())

        async with websockets.serve(echo, "127.0.0.1", 0) as target:
            port = target.sockets[0].getsockname()[1]
            socket = await connect_hosted(f"ws://127.0.0.1:{port}", {"Authorization": "Bearer fixture"}, 1000)
            await socket.send("hi")
            self.assertEqual(await socket.recv(), "hi")
            await socket.close()
            self.assertEqual(seen, ["Bearer fixture"])

            def redirect(connection, request):
                response = connection.respond(302, "")
                response.headers["Location"] = f"ws://127.0.0.1:{port}"
                return response

            async with websockets.serve(echo, "127.0.0.1", 0, process_request=redirect) as origin:
                with self.assertRaises(Exception):
                    await connect_hosted(f"ws://127.0.0.1:{origin.sockets[0].getsockname()[1]}",
                                         {"Authorization": "Bearer fixture"}, 1000)
            self.assertEqual(len(seen), 1)


if __name__ == "__main__":
    unittest.main()
