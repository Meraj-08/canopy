"""Ordinary Drive through the session wire, with synthetic voice, planner and AX."""
import asyncio
from unittest.mock import PropertyMock, patch

if __package__:
    from .test_preliminary_voice import PairedOpenFixture, Socket
else:
    from test_preliminary_voice import PairedOpenFixture, Socket

from canopy_brain.protocol import Envelope, make_owner_proof

OPEN = 'plan 1 [[],[["app","TextEdit",[]],["document","create a new document",[1]],["text","amber",[2]]]] :: open TextEdit'
CREATE = 'node 2 :: new_document'
TYPE = 'node 3 :: type amber'
PROOF = "AX verified a new focused blank unsaved TextEdit document"
FIELD = dict(ref=2, label="Body", role="AXTextArea", focused=True, enabled=True, secure=False,
             frame=[20, 20, 500, 300])


class DocumentFixture:
    goal = "open TextEdit, create a new document, type amber"
    script = (OPEN, CREATE, TYPE, 'done "Typed"', 'complete')
    opened = dict(PairedOpenFixture.opened, elements=[dict(FIELD, ref=1, value="existing")])
    rescanned = dict(opened, capture_generation=3)

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.actions = []

    async def read(self, expected):
        event = await super().read(expected)
        if event.type == "action.execute":
            action = event.data
            self.assertTrue(action["action_proof"])
            self.assertEqual(action["permit"]["cmd_id"], action["cmd_id"])
            self.assertNotIn(action["cmd_id"], [a["cmd_id"] for a in self.actions])
            self.actions.append(action)
        return event

    async def start_creation(self):
        await self.begin(self.spoken)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "new_document")
        self.assertEqual(action["args"], {})
        self.draft = dict(self.opened, window_id=33, capture_generation=self.session.capture_generation + 1,
                          scope_id="44444444-4444-4444-4444-444444444444", elements=[FIELD])
        return action["cmd_id"]

    def result(self, cmd_id, scan, evidence=PROOF, **changes):
        if scan is not None:
            self.observation("ax.elements", scan, cmd_id=cmd_id)
        result = dict(cmd_id=cmd_id, ok=True, verified=True, evidence=evidence,
                      dispatch_certainty="observed_effect", partial_change=False)
        self.submit("action.result", **dict(result, **changes))

    async def reviewed_edit(self):
        creation = await self.start_creation()
        self.result(creation, self.draft)
        edit = (await self.read("action.execute")).data
        self.assertEqual([a["kind"] for a in self.actions], ["open", "new_document", "type"])
        self.assertEqual(edit["args"], dict(text=self.literal, expect="new_document", review="required"))
        self.assertEqual(edit["permit"]["window_id"], 33)
        self.assertEqual(edit["permit"]["capture_generation"], self.draft["capture_generation"])
        self.assertIsNone(self.session._document_origin)
        return edit["cmd_id"]

    async def closed(self, count=2):
        task = (await self.read("task.updated")).data["task"]
        self.assertNotEqual(task["status"], "completed", task)
        self.assertEqual(len(self.actions), count)
        return task

    async def test_verified(self):
        edit = await self.reviewed_edit()
        self.result(edit, dict(self.draft, capture_generation=self.session.capture_generation + 1,
                               elements=[dict(FIELD, value=self.literal)]), "AX selection replacement matched", approved=True)
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(len(self.actions), 3)

    async def test_lowercase_app(self):
        self.goal = "open textedit, create a new document, type amber"
        await self.test_verified()

    async def test_mixed_case_app(self):
        self.literal = "AmBeR"
        self.goal = f"open TeXtEdIt, create a new document, type {self.literal}"
        await self.test_verified()

    async def test_existing_document(self):
        self.goal = PairedOpenFixture.goal
        self.script = PairedOpenFixture.script
        await self.begin(self.spoken)
        edit = (await self.read("action.execute")).data
        self.assertEqual([a["kind"] for a in self.actions], ["open", "type"])
        self.assertEqual(edit["args"], {"text": "amber"})
        self.edited(edit["cmd_id"])
        self.submit("action.result", cmd_id=edit["cmd_id"], ok=True, verified=True,
                    evidence="AX selection replacement matched")
        task = (await self.read("task.updated")).data["task"]
        self.assertTrue(all(step["done"] for step in task["steps"]), task)

    async def test_open_alone_cannot_authorize_typing(self):
        self.opened = dict(self.opened, elements=[dict(FIELD, ref=1)])
        self.rescanned = dict(self.opened, capture_generation=3)
        self.script = (OPEN, "type amber", "type amber", "type amber")
        await self.begin(self.spoken)
        await self.closed(1)

    async def test_wrong_literal(self):
        self.script = (OPEN, CREATE, "type different")
        creation = await self.start_creation()
        self.result(creation, self.draft)
        await self.closed()

    async def test_pause_discards_creation(self):
        # Hold the planner after the creation receipt, before the edit.
        ready = asyncio.Event()
        original = self.session.router.stream_plan

        async def wait_for_edit(**kwargs):
            if len(self.prompts) == 2:
                ready.set()
                await asyncio.Future()
            return await original(**kwargs)

        with patch.object(self.session.router, "stream_plan", wait_for_edit):
            creation = await self.start_creation()
            self.result(creation, self.draft)
            await asyncio.wait_for(ready.wait(), 1)
            task = next(reversed(self.session.tasks.values()))
            self.assertEqual([row["action"] for row in task.verified_prefix], ["open", "new_document"])
            self.assertFalse(task.resumable)
            self.submit("task.pause")
            await self.read("task.pausing")
            self.assertIsNone((await self.read("task.paused")).data["resume_id"])
        await self.disconnect()
        self.socket = Socket()
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        nonce = "draft-resume"
        options = dict(self.options, confirmations=True, revoked_tasks=[],
                       capabilities=[*self.options["capabilities"], "task.progress"],
                       owner_nonce=nonce, owner_proof=make_owner_proof("test-owner", nonce))
        self.socket.inbox.put_nowait(Envelope("session.create", options).to_json())
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        self.observation("ax.elements", self.draft)
        for _ in range(2):
            self.submit("task.resume", text="resume", resume_id=task.resume_id, confirmed=True)
            await self.read("task.started")
            self.assertEqual((await self.closed())["status"], "blocked")
            await self.read("budget.update")

    async def test_missing_approval_receipt(self):
        edit = await self.reviewed_edit()
        self.result(edit, dict(self.draft, capture_generation=self.session.capture_generation + 1),
                    "AX selection replacement matched")
        await self.closed(3)
        self.assertIsNotNone(self.session.pending_effect)

    async def test_shorthand_cannot_use_existing_editor(self):
        self.goal = "open TextEdit, new document, type amber"
        self.script = ("open TextEdit", "type amber", "type amber")
        await self.begin(self.spoken)
        await self.closed(1)

    async def test_denied(self):
        edit = await self.reviewed_edit()
        self.result(edit, dict(self.draft, capture_generation=self.session.capture_generation + 1),
                    "", ok=False, verified=False, dispatch_certainty="not_sent",
                    message="You did not approve this step.")
        await self.closed(3)

    async def test_retry_hint_cannot_replan_unowned_draft(self):
        edit = await self.reviewed_edit()
        count = len(self.prompts)
        self.result(edit, dict(self.draft, capture_generation=self.session.capture_generation + 1),
                    "", ok=False, verified=False, retryable=True, dispatch_certainty="not_sent",
                    message="You did not approve this step.")
        self.assertNotEqual((await self.closed(3))["status"], "declined")
        self.assertEqual(len(self.prompts), count)

    async def test_stop_during_review(self):
        await self.reviewed_edit()
        self.submit("live.stop")
        self.assertEqual((await self.closed(3))["status"], "stopped")
        await self.read("live.state")

    async def decline(self, **changes):
        edit = await self.reviewed_edit()
        refusal = dict(ok=False, verified=False, dispatch_certainty="not_sent", retryable=False,
                       decision="draft_declined", message="Review ended.")
        self.result(edit, dict(self.draft, capture_generation=self.session.capture_generation + 1),
                    "", **dict(refusal, **changes))
        return edit

    async def test_explicit_decline_is_terminal(self):
        self.literal = "AmBeR"
        self.goal = f"open TextEdit, create a new document, type {self.literal}"
        edit = await self.decline()
        task = await self.closed(3)
        self.assertEqual(task["status"], "declined", task)
        self.assertEqual([step["done"] for step in task["steps"]], [True, True, False])
        record = next(reversed(self.session.tasks.values()))
        self.assertFalse(record.resumable)
        self.assertIsNone(self.session.pending_effect)
        self.assertIsNone(self.session._document_origin)
        await self.read("budget.update")
        self.result(edit, None, "AX selection replacement matched", approved=True)
        await self.read("error")
        self.assertEqual(record.status, "declined")
        self.assertEqual(len(self.actions), 3)

    async def test_decline_cannot_settle_creation(self):
        creation = await self.start_creation()
        self.result(creation, self.draft, "", ok=False, verified=False, dispatch_certainty="not_sent",
                    retryable=False, decision="draft_declined", message="Review ended.")
        self.assertNotEqual((await self.closed())["status"], "declined")
        self.assertEqual(self.session.pending_effect.command_id, creation)

    async def test_decline_does_not_bind_ambiguous_editor(self):
        edit = await self.reviewed_edit()
        scan = dict(self.draft, capture_generation=self.session.capture_generation + 1,
                    elements=[FIELD, dict(FIELD, ref=3)])
        self.result(edit, scan, "", ok=False, verified=False, dispatch_certainty="not_sent",
                    retryable=False, decision="draft_declined", message="Review ended.")
        await self.closed(3)
        self.assertIsNone(self.session._document_origin)
        self.assertFalse(next(reversed(self.session.tasks.values())).resumable)

    async def test_decline_with_approval_is_uncertain(self):
        edit = await self.decline(approved=True)
        self.assertNotEqual((await self.closed(3))["status"], "declined")
        self.assertEqual(self.session.pending_effect.command_id, edit)

    async def test_decline_with_retry_is_uncertain(self):
        edit = await self.decline(retryable=True)
        self.assertNotEqual((await self.closed(3))["status"], "declined")
        self.assertEqual(self.session.pending_effect.command_id, edit)

    async def test_decline_after_possible_send(self):
        edit = await self.decline(dispatch_certainty="possibly_sent")
        self.assertNotEqual((await self.closed(3))["status"], "declined")
        self.assertEqual(self.session.pending_effect.command_id, edit)

    async def test_lost_receipt(self):
        with patch.object(type(self.session.desktop), "gesture_timeout", new_callable=PropertyMock,
                          return_value=0.25):
            edit = await self.reviewed_edit()
            await self.closed(3)
        self.assertEqual(self.session.pending_effect.command_id, edit)

    async def test_duplicate_creation(self):
        self.script = (OPEN, CREATE, "new_document")
        creation = await self.start_creation()
        self.result(creation, self.draft)
        await self.closed()

    async def test_uncertain_edit(self):
        edit = await self.reviewed_edit()
        self.result(edit, None, "", ok=False, verified=False, dispatch_certainty="possibly_sent")
        await self.closed(3)
        self.assertIsNotNone(self.session.pending_effect)

    async def test_stop(self):
        await self.start_creation()
        self.submit("live.stop")
        self.assertEqual((await self.closed())["status"], "stopped")
        await self.read("live.state")

    async def test_dispatch_drift(self):
        process = self.session.process_command

        async def drift(cmd, **kwargs):
            if cmd.kind.value == "type":
                self.session.observed_window_id = 44
            return await process(cmd, **kwargs)

        with patch.object(self.session, "process_command", drift):
            creation = await self.start_creation()
            self.result(creation, self.draft)
            await self.closed()

    async def test_scope_drift_at_settlement(self):
        settle = self.session.settle_document_effect

        def changed(cmd_id):
            self.session.scope_id = "55555555-5555-5555-5555-555555555555"
            return settle(cmd_id)

        with patch.object(self.session, "settle_document_effect", changed):
            creation = await self.start_creation()
            self.result(creation, self.draft)
            await self.closed()

    async def test_no_observation(self):
        creation = await self.start_creation()
        self.result(creation, None)
        await self.closed()

    async def test_missing_certainty(self):
        creation = await self.start_creation()
        self.observation("ax.elements", self.draft, cmd_id=creation)
        self.submit("action.result", cmd_id=creation, ok=True, verified=True, evidence=PROOF, partial_change=False)
        await self.closed()

    async def test_missing_evidence(self):
        creation = await self.start_creation()
        self.result(creation, self.draft, "")
        await self.closed()

    async def test_wrong_evidence(self):
        creation = await self.start_creation()
        self.result(creation, self.draft, "Frontmost application verified: com.apple.TextEdit")
        await self.closed()

    async def test_unverified(self):
        creation = await self.start_creation()
        self.result(creation, self.draft, verified=False, dispatch_certainty="possibly_sent")
        await self.closed()


def invalid_creation(**changes):
    async def check(self):
        creation = await self.start_creation()
        self.result(creation, dict(self.draft, **changes))
        await self.closed()
    return check


for name, changes in {
    "existing_blank": dict(window_id=22),
    "existing_nonblank": dict(window_id=22, elements=[dict(FIELD, value="existing")]),
    "nonblank": dict(elements=[dict(FIELD, value="existing")]),
    "same_field": dict(elements=[dict(FIELD, ref=1)]),
    "duplicate_ref": dict(elements=[FIELD, dict(FIELD, focused=False)]),
    "ambiguous": dict(elements=[FIELD, dict(FIELD, ref=3)]),
    "missing_field": dict(elements=[]),
    "missing_window": dict(window_id=None),
    "missing_scope": dict(scope_id=None),
    "old_scope": dict(scope_id=DocumentFixture.opened["scope_id"]),
    "missing_generation": dict(capture_generation=None),
    "truncated": dict(scan_status="truncated"),
    "ambiguous_editor": dict(elements=[dict(FIELD, ambiguous=True)]),
    "missing_enabled": dict(elements=[{k: v for k, v in FIELD.items() if k != "enabled"}]),
    "missing_secure": dict(elements=[{k: v for k, v in FIELD.items() if k != "secure"}]),
    "disabled": dict(elements=[dict(FIELD, enabled=False)]),
}.items():
    setattr(DocumentFixture, "test_" + name, invalid_creation(**changes))


class TestTyped(DocumentFixture, PairedOpenFixture):
    spoken = False

    async def test_lowercase_app_requires_verified_open_even_when_active(self):
        self.script = ("new_document", "type amber")
        self.observation("ax.elements", self.opened)
        self.submit("input.text.append", text="open textedit, create a new document, type amber")
        await self.read("task.started")
        self.assertEqual((await self.closed(0))["status"], "stale")

    async def test_combined_open_and_create(self):
        self.goal = 'open a new TextEdit document, then type "amber"'
        self.script = ("open TextEdit", "new_document", "type amber", 'done "Typed"', 'complete')
        await self.test_verified()


class TestSpoken(DocumentFixture, PairedOpenFixture):
    spoken = True
