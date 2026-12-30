"""Ordinary Drive through the session wire, with synthetic voice, planner and AX."""
import asyncio
from dataclasses import replace
from uuid import UUID
from unittest.mock import PropertyMock, patch

if __package__:
    from .test_preliminary_voice import PairedOpenFixture, Socket
else:
    from test_preliminary_voice import PairedOpenFixture, Socket

from canopy_brain.protocol import Envelope, make_owner_proof
from canopy_brain.safety import DispatchPermit, PermitIssuer

OPEN = 'plan 1 [[],[["app","TextEdit",[]],["document","create a new document",[1]],["text","amber",[2]]]] :: open TextEdit'
CREATE = 'node 2 :: new_document'
TYPE = 'node 3 :: type amber'
REVIEW = "12345678-ABCD-4ABC-8ABC-123456789012"
REQUEST = "AAAAAAAA-1111-4222-8333-444444444444"
PROOF = "AX verified a new focused blank unsaved TextEdit document"
FIELD = dict(ref=2, label="Body", role="AXTextArea", focused=True, enabled=True, secure=False,
             frame=[20, 20, 500, 300])


class DocumentSession:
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

    async def draft_scan(self):
        edit = await self.reviewed_edit()
        review = dict(review_id=REVIEW, creation_cmd_id=self.actions[1]["cmd_id"], field_ref=7)
        scan = dict(self.draft, capture_generation=self.session.capture_generation + 1,
                    elements=[dict(FIELD, ref=7)], draft_review=review)
        return edit, scan

    async def terminal_receipt(self):
        edit, scan = await self.draft_scan()
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        receipt = (await self.read("task.updated")).data["draft_decline"]
        await self.read("budget.update")
        return receipt

    def refuse_draft(self, edit, **changes):
        refusal = dict(ok=False, verified=False, dispatch_certainty="not_sent", retryable=False,
                       decision="draft_declined", message="Review ended.")
        self.result(edit, None, "", **dict(refusal, **changes))


class DocumentFixture(DocumentSession):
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

    async def test_creation_binds_task_before_review_without_progress(self):
        self.assertIsNone(self.session.on_progress)
        creation = await self.start_creation()
        task_id = next(reversed(self.session.tasks))
        self.assertRegex(task_id, r"^task_[0-9a-f]{8}$")
        self.assertRegex(creation, rf"^draft-{task_id}-[0-9a-f]{{32}}-[0-9]{{4,}}$")
        self.assertEqual(len(creation), 57)
        action = self.actions[1]
        permit = DispatchPermit(**action["permit"])
        verifier = PermitIssuer(secret=b"test-owner")
        self.assertEqual(verifier.action_proof(action, permit), action["action_proof"])
        other = "task_00000000" if task_id != "task_00000000" else "task_11111111"
        substituted = creation.replace(task_id, other)
        self.assertEqual(verifier.consume(replace(permit, cmd_id=substituted)), (False, "permit_invalid"))
        self.assertEqual(verifier.consume(permit), (True, None))
        self.assertEqual(verifier.consume(permit), (False, "permit_replayed"))

        self.result(creation, self.draft)
        edit = (await self.read("action.execute")).data
        for step in (self.actions[0], edit):
            self.assertRegex(step["cmd_id"], r"^[0-9a-f]{32}-[0-9]{4,}$")
        review = dict(review_id=REVIEW, creation_cmd_id=substituted, field_ref=2)
        scan = dict(self.draft, capture_generation=self.session.capture_generation + 1, draft_review=review)
        self.observation("ax.elements", scan, cmd_id=edit["cmd_id"])
        self.refuse_draft(edit["cmd_id"])
        data = (await self.read("task.updated")).data
        self.assertEqual(data["task"]["status"], "declined")
        self.assertNotIn("draft_decline", data)

    async def test_terminal_draft_receipt(self):
        edit, scan = await self.draft_scan()
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        data = (await self.read("task.updated")).data
        self.assertEqual(data["task"]["status"], "declined")
        self.assertTrue(self.actions[1]["cmd_id"].startswith(f"draft-{data['task']['task_id']}-"))
        self.assertEqual(data.get("draft_decline"), dict(
            session_id=self.sid, task_id=data["task"]["task_id"], review_id=REVIEW,
            creation_cmd_id=self.actions[1]["cmd_id"], declined_cmd_id=edit))
        self.assertEqual(len(self.actions), 3)
        self.assertIsNone(self.session._document_origin)
        self.assertIsNone(self.session.pending_effect)
        await self.read("budget.update")
        self.refuse_draft(edit)
        await self.read("error")
        self.assertIsNone(self.session._draft_decline)

    async def test_duplicate_draft_result(self):
        edit, scan = await self.draft_scan()
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        self.refuse_draft(edit)
        await self.read("error")
        self.assertNotIn("draft_decline", (await self.read("task.updated")).data)

    async def test_result_before_draft_scan(self):
        edit, scan = await self.draft_scan()
        self.refuse_draft(edit)
        self.observation("ax.elements", scan, cmd_id=edit)
        await self.read("error")
        self.assertNotIn("draft_decline", (await self.read("task.updated")).data)

    async def test_stop_after_draft_scan(self):
        edit, scan = await self.draft_scan()
        self.observation("ax.elements", scan, cmd_id=edit)
        self.submit("live.stop")
        data = (await self.read("task.updated")).data
        self.assertEqual(data["task"]["status"], "stopped")
        self.assertNotIn("draft_decline", data)
        await self.read("live.state")

    async def test_wrong_command_before_draft_scan(self):
        edit, scan = await self.draft_scan()
        self.observation("ax.elements", scan, cmd_id=self.actions[1]["cmd_id"])
        await self.read("error")
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        self.assertNotIn("draft_decline", (await self.read("task.updated")).data)

    async def test_wrong_session_before_draft_scan(self):
        edit, scan = await self.draft_scan()
        self.socket.inbox.put_nowait(Envelope("ax.elements", dict(scan, cmd_id=edit),
                                             session="other").to_json())
        await self.read("error")
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        self.assertNotIn("draft_decline", (await self.read("task.updated")).data)

    async def test_draft_scan_without_result(self):
        with patch.object(type(self.session.desktop), "gesture_timeout", new_callable=PropertyMock,
                          return_value=0.25):
            edit, scan = await self.draft_scan()
            self.observation("ax.elements", scan, cmd_id=edit)
            self.assertNotIn("draft_decline", (await self.read("task.updated")).data)
        self.assertEqual(self.session.pending_effect.command_id, edit)
        self.assertIsNone(self.session._draft_decline)

    async def test_disconnect_after_draft_scan(self):
        edit, scan = await self.draft_scan()
        self.observation("ax.elements", scan, cmd_id=edit)
        await self.disconnect()
        self.assertIsNone(self.session._draft_decline)

    async def test_replayed_draft_uuid(self):
        edit, scan = await self.draft_scan()
        self.session._document_bindings.add(UUID(REVIEW.lower()))
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        self.assertNotIn("draft_decline", (await self.read("task.updated")).data)

    async def test_duplicate_draft_scan(self):
        edit, scan = await self.draft_scan()
        for _ in range(2):
            self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        await self.read("error")
        self.assertNotIn("draft_decline", (await self.read("task.updated")).data)

    async def test_draft_journal_failure(self):
        edit, scan = await self.draft_scan()
        with patch.object(self.session, "_record_effect", return_value=False):
            self.observation("ax.elements", scan, cmd_id=edit)
            self.refuse_draft(edit)
            self.assertNotIn("draft_decline", (await self.read("task.updated")).data)
        self.assertEqual(self.session.pending_effect.command_id, edit)

    async def test_draft_expired_before_terminal(self):
        edit, scan = await self.draft_scan()
        record = self.session._record_effect

        def expire(*args, **kwargs):
            self.session._draft_decline.expires = 0
            return record(*args, **kwargs)

        with patch.object(self.session, "_record_effect", expire):
            self.observation("ax.elements", scan, cmd_id=edit)
            self.refuse_draft(edit)
            self.assertNotIn("draft_decline", (await self.read("task.updated")).data)

    async def test_replaced_draft_task(self):
        edit, scan = await self.draft_scan()
        task = next(reversed(self.session.tasks.values()))
        self.session.tasks[task.task_id] = replace(task, status="declined")
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        self.assertNotIn("draft_decline", (await self.read("task.updated")).data)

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


def invalid_decline(*, proof=None, scan=None, result=None):
    async def check(self):
        edit, observation = await self.draft_scan()
        observation["draft_review"].update(proof or {})
        observation.update(scan or {})
        self.observation("ax.elements", observation, cmd_id=edit)
        self.refuse_draft(edit, **(result or {}))
        data = (await self.read("task.updated")).data
        self.assertNotIn("draft_decline", data)
        if not result and not {"window_id", "scope_id"}.intersection(scan or {}):
            self.assertEqual(data["task"]["status"], "declined")
        self.assertEqual(len(self.actions), 3)
    return check


for name, changes in {
    "missing": dict(scan=dict(draft_review=None)),
    "wrong_creation": dict(proof=dict(creation_cmd_id="other")),
    "bad_review": dict(proof=dict(review_id="not-a-uuid")),
    "extra": dict(proof=dict(extra=True)),
    "prior_ref": dict(proof=dict(field_ref=2)),
    "ambiguous": dict(scan=dict(elements=[dict(FIELD, ref=7), FIELD])),
    "nonblank": dict(scan=dict(elements=[dict(FIELD, ref=7, value="changed")])),
    "window_drift": dict(scan=dict(window_id=77)),
    "scope_drift": dict(scan=dict(scope_id="55555555-5555-5555-5555-555555555555")),
    "stale_display": dict(scan=dict(display_id=2)),
    "truncated": dict(scan=dict(scan_status="truncated")),
    "secure": dict(scan=dict(elements=[dict(FIELD, ref=7, secure=True)])),
    "ambiguous_field": dict(scan=dict(elements=[dict(FIELD, ref=7, ambiguous=True)])),
    "generation_gap": dict(scan=dict(capture_generation=99)),
    "generic": dict(result=dict(decision=None)),
    "approved": dict(result=dict(approved=True)),
    "uncertain": dict(result=dict(dispatch_certainty="possibly_sent")),
}.items():
    setattr(DocumentFixture, "test_draft_receipt_" + name, invalid_decline(**changes))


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


class TestDraftProgress(DocumentSession, PairedOpenFixture):
    spoken = False
    options = dict(PairedOpenFixture.options, revoked_tasks=[],
                   capabilities=[*PairedOpenFixture.options["capabilities"], "task.progress"])

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.progress = []
        send = self.socket.send

        async def capture(wire):
            event = Envelope.from_json(wire)
            if event.type == "task.progress":
                self.progress.append(event.data["id"])
            else:
                await send(wire)

        self.socket.send = capture

    async def test_progress_does_not_reopen_task(self):
        receipt = await self.terminal_receipt()
        self.assertTrue(self.progress)
        self.submit("draft.correction.check", draft_decline=receipt, request_id=REQUEST)
        self.assertTrue((await self.read("draft.correction.checked")).data["matched"])
        self.assertFalse(self.session.tasks[receipt["task_id"]].resumable)

    async def test_decline_receipt_cannot_resume_with_replacement(self):
        edit, scan = await self.draft_scan()
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit)
        receipt = (await self.read("task.updated")).data["draft_decline"]
        await self.read("budget.update")
        calls = len(self.prompts)
        for token in (receipt["review_id"], self.progress[-1]):
            self.submit("task.resume", text="resume", resume_id=token,
                        correction="Correct declined draft to Blue")
            await self.read("task.started")
            self.assertEqual((await self.closed(3))["status"], "blocked")
            await self.read("budget.update")
        self.assertEqual(len(self.prompts), calls)
        self.assertFalse(self.session.tasks[receipt["task_id"]].resumable)
        self.assertIsNone(self.session._draft_decline)
        self.assertIsNone(self.session._document_origin)
        self.assertIsNone(self.session.pending_effect)


class TestPrivateDraft(DocumentSession, PairedOpenFixture):
    spoken = False
    options = dict(PairedOpenFixture.options, private_history=True)

    async def test_private_receipt_is_not_retained(self):
        receipt = await self.terminal_receipt()
        self.assertIsNone(self.session._deferred_draft)
        self.submit("draft.correction.check", draft_decline=receipt, request_id=REQUEST)
        self.assertEqual((await self.read("draft.correction.checked")).data, dict(request_id=REQUEST, matched=False))


class TestDeferredDraft(DocumentSession, PairedOpenFixture):
    spoken = False

    async def check(self, receipt, matched=False, **changes):
        data = dict(draft_decline=receipt, request_id=REQUEST)
        self.submit("draft.correction.check", **dict(data, **changes))
        reply = await self.read("draft.correction.checked")
        self.assertEqual(reply.data, dict(request_id=changes.get("request_id", REQUEST), matched=matched))

    async def test_check_before_task_spends_request_id(self):
        await self.check({})
        receipt = await self.terminal_receipt()
        await self.check(receipt)
        await self.check(receipt, request_id="BBBBBBBB-1111-4222-8333-444444444444")

    async def test_one_match_never_dispatches(self):
        receipt = await self.terminal_receipt()
        calls = len(self.prompts)
        await self.check(receipt, True)
        await self.check(receipt)
        self.assertEqual(len(self.prompts), calls)
        self.assertEqual(len(self.actions), 3)
        self.assertEqual(list(self.session.tasks), [receipt["task_id"]])
        self.assertFalse(self.session.tasks[receipt["task_id"]].resumable)
        self.assertIsNone(self.session.pending_effect)
        self.assertIsNone(self.session._document_origin)

    async def test_rejects_literal_without_echo_or_retry(self):
        receipt = await self.terminal_receipt()
        calls = len(self.prompts)
        await self.check(receipt, text="  Blue  ")
        await self.check(receipt)
        self.assertEqual(len(self.prompts), calls)

    async def test_review_uuid_is_not_a_new_request(self):
        receipt = await self.terminal_receipt()
        await self.check(receipt, request_id=REVIEW.lower())
        await self.check(receipt)

    async def test_bad_request_id_never_echoed(self):
        receipt = await self.terminal_receipt()
        self.submit("draft.correction.check", draft_decline=receipt, request_id="private text")
        self.assertEqual((await self.read("draft.correction.checked")).data, {"matched": False})
        await self.check(receipt)

    async def test_wrong_session_spends_attempt(self):
        receipt = await self.terminal_receipt()
        data = dict(draft_decline=receipt, request_id=REQUEST)
        self.socket.inbox.put_nowait(Envelope("draft.correction.check", data, session="other").to_json())
        self.assertEqual((await self.read("error")).data["code"], "no_session")
        await self.check(receipt)

    async def test_resume_id_is_not_a_new_request(self):
        receipt = await self.terminal_receipt()
        await self.check(receipt, request_id=self.session.tasks[receipt["task_id"]].resume_id)

    async def test_consent_revocation_cannot_be_reversed(self):
        receipt = await self.terminal_receipt()
        self.session.set_mode(self.session.mode, drive_consent=False)
        self.session.set_mode(self.session.mode, drive_consent=True)
        await self.check(receipt)

    async def test_uncertain_decline_never_correlates(self):
        edit, scan = await self.draft_scan()
        self.observation("ax.elements", scan, cmd_id=edit)
        self.refuse_draft(edit, dispatch_certainty="possibly_sent")
        terminal = (await self.read("task.updated")).data
        self.assertNotIn("draft_decline", terminal)
        await self.read("budget.update")
        await self.check(dict(session_id=self.sid, task_id=terminal["task"]["task_id"], review_id=REVIEW,
                              creation_cmd_id=self.actions[1]["cmd_id"], declined_cmd_id=edit))

    async def test_stale_target(self):
        receipt = await self.terminal_receipt()
        self.session.observed_window_id += 1
        await self.check(receipt)

    async def test_expired_before_timer_fires(self):
        receipt = await self.terminal_receipt()
        self.session._deferred_draft.expires = 0
        await self.check(receipt)

    async def test_idle_expiry_clears_metadata(self):
        receipt = await self.terminal_receipt()
        draft = self.session._deferred_draft
        draft.expires = 0
        self.session.defer_draft(draft)
        await asyncio.sleep(0.01)
        self.assertIsNone(self.session._deferred_draft)
        self.assertIsNone(self.session._draft_timer)
        await self.check(receipt)

    async def test_stop(self):
        receipt = await self.terminal_receipt()
        self.submit("live.stop")
        await self.read("live.state")
        await self.check(receipt)

    async def test_revocation(self):
        receipt = await self.terminal_receipt()
        self.submit("observation.held", reason="scope_revoked")
        await self.check(receipt)
        self.assertTrue(self.session.scope_revoked)

    async def test_takeover(self):
        receipt = await self.terminal_receipt()
        self.submit("task.pause")
        await self.read("task.pausing")
        self.assertIsNone((await self.read("task.paused")).data["resume_id"])
        await self.check(receipt)

    async def test_duplicate_result(self):
        receipt = await self.terminal_receipt()
        self.refuse_draft(receipt["declined_cmd_id"])
        await self.read("error")
        await self.check(receipt)

    async def test_malformed_frame(self):
        receipt = await self.terminal_receipt()
        self.socket.inbox.put_nowait("{")
        await self.read("error")
        await self.check(receipt)

    async def test_disconnect(self):
        await self.terminal_receipt()
        await self.disconnect()
        self.assertIsNone(self.session._deferred_draft)
        self.assertIsNone(self.session._draft_timer)

    async def test_peer_cannot_use_or_restore_receipt(self):
        receipt = await self.terminal_receipt()
        peer = Socket()
        handler = asyncio.create_task(self.server.handle_connection(peer))
        try:
            nonce = "second-draft-owner"
            options = dict(self.options, owner_nonce=nonce, owner_proof=make_owner_proof("test-owner", nonce))
            peer.inbox.put_nowait(Envelope("session.create", options).to_json())
            created = await asyncio.wait_for(peer.sent.get(), 1)
            self.assertEqual(created.type, "session.created")
            data = dict(draft_decline=receipt, request_id=REQUEST)
            peer.inbox.put_nowait(Envelope("draft.correction.check", data, session=created.session).to_json())
            reply = await asyncio.wait_for(peer.sent.get(), 1)
            self.assertEqual(reply.data, dict(request_id=REQUEST, matched=False))
        finally:
            peer.inbox.put_nowait(None)
            await asyncio.wait_for(handler, 1)
        await self.check(receipt)

    async def test_early_check_during_terminal_send(self):
        send = self.socket.send
        release = asyncio.Event()

        async def suspend(wire):
            await send(wire)
            if Envelope.from_json(wire).type == "budget.update":
                await release.wait()

        self.socket.send = suspend
        try:
            receipt = await self.terminal_receipt()
            await self.check(receipt)
        finally:
            release.set()
        await self.check(receipt)


def wrong_receipt(field):
    async def test(self):
        receipt = await self.terminal_receipt()
        await self.check(dict(receipt, **{field: "other"}))
        await self.check(receipt)
    return test


for field in ("session_id", "task_id", "review_id", "creation_cmd_id", "declined_cmd_id", "extra"):
    setattr(TestDeferredDraft, "test_wrong_" + field, wrong_receipt(field))
