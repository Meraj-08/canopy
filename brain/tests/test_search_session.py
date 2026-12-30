"""Offline Safari Search qualification. Synthetic AX, audio, transcript and HTTP only."""
import asyncio
from unittest.mock import patch

import httpx

from test_provider_streaming import Body, DONE, delta, event
from test_voice_session import VoiceSessionFixture
from canopy_brain.app_notes import AppNotesRouter
from canopy_brain.providers import parse_provider_spec
from canopy_brain.safety import DispatchPermit, PermitIssuer

# Voice admission accepts Click, but only a literal Focus clause enables press normalization.
FOCUS_GOAL = 'Focus "Search" then type "Ada"'
GOAL = 'Click "Search", type "Ada"'
PLAN = 'plan 1 [[],[["control","Search",[]],["text","Ada",[1]]]] :: focus #1\n'
EDIT = 'node 2 :: type "Ada"\n'
WINDOW = dict(active_app="com.apple.Safari", window_id=41, display_id=1,
              scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete")


class SearchSession:
    options = dict(mode="drive", drive_consent=True, capabilities=[
        "task.started", "voice.observe", "capture.invalidation", "act.general.v1",
    ])
    spoken = False

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.focuses = []
        self.last_id = "never-issued"
        self.writes = []
        self.requests = []
        queue = self.socket.sent
        self.sent = self.enterContext(patch.object(queue, "put_nowait", wraps=queue.put_nowait))
        self.verifier = PermitIssuer(secret=b"test-owner")
        self.issue = self.enterContext(patch.object(self.session.permits, "issue", wraps=self.session.permits.issue))

    def observe(self, kind, **ids):
        field = dict(ref=1 + len(self.focuses), label="Search", role="AXTextField",
                     frame=[1, 2, 30, 40], focused=bool(self.focuses))
        self.submit(kind, **WINDOW, **ids, elements=[field],
                    capture_generation=1 + len(self.focuses) + len(self.writes))

    async def begin(self, *streams, goal=GOAL, refused=False):
        def respond(request):
            self.requests.append(request)
            return httpx.Response(200, stream=streams[len(self.requests) - 1])

        self.session.router = AppNotesRouter([parse_provider_spec("ollama:fixture")],
                                             budget=self.session.budget, transport=httpx.MockTransport(respond))
        if self.spoken:
            self.stt.canned_text = "Canopy, " + goal
            self.submit("live.start", language_hint="en")
            await self.read("live.state")
            self.feed(1)
            if refused:
                self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
                return
            query = await self.read("ax.query")
            self.observe("ax.result", request_id=query.data["request_id"])
        else:
            self.observe("ax.elements")
            self.submit("input.text.append", text=goal)
        await self.read("task.started")

    async def action(self, kind):
        data = (await self.read("action.execute")).data
        self.assertEqual(data["kind"], kind)
        permit = DispatchPermit(**data["permit"])
        self.assertEqual(data["action_proof"], self.verifier.action_proof(data, permit))
        self.assertTrue(self.verifier.consume(permit)[0])
        self.assertEqual((permit.cmd_id, permit.session_id, permit.target_app),
                         (data["cmd_id"], self.sid, WINDOW["active_app"]))
        self.assertEqual((permit.window_id, permit.capture_generation), (41, 1 + len(self.focuses)))
        self.last_id = data["cmd_id"]
        return data

    async def focus(self, *, uncertain=False):
        action = await self.action("focus")
        self.focuses.append(action["element"])
        if uncertain:
            self.lost_readback(action)
            return action
        self.observe("ax.elements", cmd_id=action["cmd_id"])
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                    dispatch_certainty="observed_effect", evidence="AX focus matched")
        return action

    def lost_readback(self, action):
        self.submit("action.result", cmd_id=action["cmd_id"], ok=False, verified=False,
                    dispatch_certainty="possibly_sent", message="Lost readback")

    async def finish(self, status, requests, grants, focuses, writes, *, verified=0):
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], status, task)
        if status == "failed":
            self.assertEqual(task["commands_verified"], verified)
        if status != "stopped":
            await self.read("budget.update")
        # A stale acknowledgement is also an ordered barrier after shutdown.
        self.submit("action.result", cmd_id=self.last_id, ok=True, verified=True,
                    dispatch_certainty="observed_effect", evidence="AX selection replacement matched")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        events = (call.args[0] for call in self.sent.call_args_list)
        self.assertEqual(sum(e.type == "action.execute" for e in events), grants)
        self.assertEqual(len(self.requests), requests)
        self.assertEqual(self.issue.call_count, grants)
        self.assertEqual(self.focuses, focuses)
        self.assertEqual(self.writes, writes)
        return task

    async def edit(self, focus, *, approve):
        # Model an independent desktop decision. Even a valid grant can be declined.
        edit = await self.action("type")
        self.assertEqual(edit["args"]["text"], "Ada")
        self.assertNotEqual(focus["cmd_id"], edit["cmd_id"])
        self.assertNotEqual(focus["permit"]["permit_id"], edit["permit"]["permit_id"])
        if approve:
            self.writes.append(edit["args"]["text"])
            self.lost_readback(edit)
        else:
            self.submit("action.result", cmd_id=edit["cmd_id"], ok=False, verified=False,
                        dispatch_certainty="not_sent", message="You did not approve this step.")

    async def denied(self, first, second, goal=GOAL):
        await self.begin(first, second, goal=goal)
        await self.edit(await self.focus(), approve=False)
        task = await self.finish("failed", 2, 2, [1], [], verified=1)
        self.assertEqual(task["commands_blocked"], 1)
        self.assertEqual(task["text"], goal)

    async def test_structured_denied(self):
        await self.denied(Body(delta(PLAN), DONE), Body(delta(EDIT), DONE))

    async def test_plain_denied(self):
        await self.denied(Body(delta("focus #1\n"), DONE), Body(delta('type "Ada"\n'), DONE))

    async def test_cutoff_after_lookahead(self):
        await self.begin(Body(delta(PLAN), delta(EDIT), event({"choices": [{"finish_reason": "length"}]})))
        await self.finish("failed", 1, 0, [], [])

    async def test_interrupted_edit_keeps_only_focus_receipt(self):
        await self.begin(Body(delta(PLAN), DONE),
                         Body(delta(EDIT), delta('type "Ada"\n'), httpx.ReadError("lost stream")))
        await self.focus()
        await self.finish("failed", 2, 1, [1], [], verified=1)

    async def test_stop_before_edit_completion(self):
        waiting = asyncio.Event()
        late = asyncio.Event()

        class DelayedEdit(Body):
            async def __aiter__(self):
                yield delta(EDIT)
                waiting.set()
                try:
                    await asyncio.Future()
                except asyncio.CancelledError:
                    late.set()
                    yield DONE

        await self.begin(Body(delta(PLAN), DONE), DelayedEdit())
        await self.focus()
        await asyncio.wait_for(waiting.wait(), 1)
        self.submit("task.dismiss")
        await self.finish("stopped", 2, 1, [1], [])
        self.assertTrue(late.is_set())

    async def test_uncertain_edit(self):
        await self.begin(Body(delta(PLAN), DONE), Body(delta(EDIT), DONE))
        await self.edit(await self.focus(), approve=True)
        await self.finish("failed", 2, 2, [1], ["Ada"], verified=1)
        self.assertEqual(self.server.journal.unresolved_count(), 1)

    async def test_uncertain_focus(self):
        await self.begin(Body(delta(PLAN), DONE))
        await self.focus(uncertain=True)
        await self.finish("failed", 1, 1, [1], [])


class TypedSearchSession(SearchSession, VoiceSessionFixture):
    async def test_structured_focus_before_denied_edit(self):
        await self.denied(Body(delta(PLAN), DONE), Body(delta(EDIT), DONE), FOCUS_GOAL)

    async def test_plain_press_normalized_before_denied_edit(self):
        await self.denied(Body(delta("ax_press #1\n"), DONE), Body(delta('type "Ada"\n'), DONE), FOCUS_GOAL)


class SpokenSearchSession(SearchSession, VoiceSessionFixture):
    spoken = True

    async def test_compound_focus_needs_written_input(self):
        await self.begin(goal=FOCUS_GOAL, refused=True)
        self.assertFalse(self.requests)
        self.issue.assert_not_called()
