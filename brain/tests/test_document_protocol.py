"""Production in-memory session and dispatch with a synthetic planner and desktop.

These checks exercise the protocol. They cannot establish native TextEdit behavior.
"""
import json
import unittest
from unittest.mock import AsyncMock

if __package__:
    from .test_edit_review import APP, ReviewFixture
else:
    from test_edit_review import APP, ReviewFixture

from canopy_brain.commands import CommandParseError, parse_command
from canopy_brain.protocol import ExecutionMode
from canopy_brain.safety import SafetyDecision, SafetyGate


GOAL = "Open TextEdit, create a new blank document, and type Canopy test."
START = "com.apple.finder"
TYPE = 'type "Canopy test"'
NEW = "new_document"


class DocumentScopeTests(unittest.TestCase):
    def test_new_document_does_not_accept_file_paths_text_or_refs(self):
        for suffix in ("draft.txt", "#1", '"Canopy test"', '""'):
            with self.subTest(suffix=suffix), self.assertRaises(CommandParseError):
                parse_command(f"{NEW} {suffix}")

    def test_creation_requires_drive_consent_and_exact_app(self):
        for mode, app, consent in [
            (ExecutionMode.BACKGROUND, APP, True),
            (ExecutionMode.GUIDE, APP, True),
            (ExecutionMode.DRIVE, APP, False),
            (ExecutionMode.DRIVE, START, True),
            (ExecutionMode.DRIVE, None, True),
        ]:
            with self.subTest(mode=mode, app=app, consent=consent):
                gate = SafetyGate(drive_consent=consent)
                decision = gate.evaluate(parse_command(NEW), mode=mode, active_app=app)
                self.assertEqual(decision.decision, SafetyDecision.DENY)


class DocumentProtocolTests(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, capabilities=["task.started"])

    async def action(self, kind, app=APP):
        data = (await self.read("action.execute")).data
        self.assertEqual(data["kind"], kind)
        self.assertEqual(data["permit"]["target_app"], app)
        self.assertEqual(data["permit"]["cmd_id"], data["cmd_id"])
        self.assertTrue(data["action_proof"])
        return data

    def observed(self, action, elements, evidence):
        self.post("ax.elements", active_app=APP, elements=elements, cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence=evidence,
                  editors={} if action["kind"] == "open" else {APP: "local"})

    async def launch(self, *plans, goal=GOAL, blocked=False):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:synthetic", [line], 1) for line in ("open TextEdit", *plans)
        ])
        self.post("ax.elements", active_app=START, elements=[])
        self.post("input.text.append", text=goal)
        self.assertEqual((await self.read("task.started")).data["target_app"], START)
        if blocked:
            return
        opened = await self.action("open", START)
        self.assertEqual(opened["args"], {"target": "TextEdit"})
        self.observed(opened, [self.field], "Frontmost application verified: com.apple.TextEdit")

    async def create(self, *plans, before=(), editor=None):
        await self.launch(*before, NEW, *plans)
        create = await self.action(NEW)
        self.assertEqual(create["args"], {})
        self.draft = dict(self.field, ref=2) if editor is None else editor
        self.observed(create, [self.draft], "AX verified a new focused blank unsaved TextEdit document")

    async def review(self):
        request = (await self.read("confirm.request")).data
        self.assertEqual(request["editor_ref"], self.draft["ref"])
        self.assertEqual(request["target_app"], APP)
        self.assertEqual(request["command"]["kind"], "type")
        self.assertEqual(request["command"]["args"], {"text": "Canopy test", "expect": NEW})
        self.assertNotIn("permit", request["command"])
        self.assertIsNone(self.session.desktop.pending)
        return request

    async def write(self, request):
        self.approve(request["review_id"], elements=[self.draft])
        action = await self.action("type")
        for key, value in request["command"].items():
            self.assertEqual(action[key], value)
        return action

    async def test_creation_review_edit_and_independent_goal_check(self):
        await self.create(TYPE, "done ok", "complete")
        request = await self.review()
        action = await self.write(request)
        self.observed(action, [self.draft], "AX selection replacement matched")
        self.observed(await self.action("inspect"), [self.draft], "Current")
        outcome = (await self.read("task.updated")).data
        self.assertEqual(outcome["route"], "planner")
        task = outcome["task"]
        self.assertEqual(task["task_id"], request["task_id"])
        self.assertEqual(task["status"], "completed")
        self.assertEqual((task["commands_dispatched"], task["commands_verified"]), (4, 4))
        calls = self.session.router.stream_plan.await_args_list
        self.assertEqual(len(calls), 5)
        prompts = [json.loads(call.kwargs["prompt"]) for call in calls]
        self.assertEqual([p["controls"][0]["ref"] for p in prompts[1:3]], [1, 2])
        receipts = prompts[-1]["receipts"]
        self.assertEqual([r["action"] for r in receipts], ["open", NEW, "type"])
        self.assertEqual(receipts[-1]["dictation_clauses"], [2])

    async def test_polite_document_request_replans_before_any_existing_editor_review(self):
        await self.launch(TYPE, NEW, TYPE, "done ok", "complete",
                          goal='Could you create a blank document and type "Canopy test"?')
        create = await self.action(NEW)
        self.draft = dict(self.field, ref=2)
        self.observed(create, [self.draft], "New blank editor")
        action = await self.write(await self.review())
        self.observed(action, [self.draft], "AX selection replacement matched")
        self.observed(await self.action("inspect"), [self.draft], "Current")
        await self.status("completed")

    async def test_normalized_notes_scope_cannot_create_in_textedit(self):
        await self.launch(NEW, blocked=True, goal="Could you bring up Notes and create a blank document?")
        await self.status("blocked")

    async def test_premature_edit_is_replanned_before_review(self):
        await self.create(TYPE, before=(TYPE,))
        request = await self.review()
        self.approve(request["review_id"], approved=False, elements=[self.draft])
        await self.status("declined")
        task = self.session.tasks[request["task_id"]]
        self.assertEqual(task.commands_dispatched, 2)

    async def test_creation_ack_with_same_editor_is_insufficient(self):
        await self.create(TYPE, editor=self.field)
        await self.status("unverified")

    async def test_new_editor_must_be_a_focused_text_area(self):
        await self.create(TYPE, editor=dict(self.field, ref=3, role="AXTextField"))
        await self.status("unverified")

    async def test_creation_ack_without_observation_stops_before_review(self):
        await self.launch(NEW, TYPE)
        action = await self.action(NEW)
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Claimed creation")
        await self.status("unverified")

    async def test_ambiguous_creation_failure_is_not_retried(self):
        await self.launch(NEW, NEW, TYPE)
        action = await self.action(NEW)
        self.post("ax.elements", active_app=APP, elements=[], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=False, retryable=True,
                  message="No verified new blank TextEdit document")
        await self.status("failed")
        self.assertEqual(self.session.router.stream_plan.await_count, 2)

    async def test_off_target_replacement_never_reaches_approval(self):
        await self.create('ax_set #1 "Canopy test"')
        await self.status("stale")

    async def test_old_editor_cannot_approve_the_new_editor(self):
        await self.create(TYPE)
        request = await self.review()
        self.approve(request["review_id"], elements=[self.field])
        await self.status("stale")

    async def test_editor_change_after_approved_write_blocks_success(self):
        await self.create(TYPE, "done ok", "complete")
        action = await self.write(await self.review())
        self.observed(action, [self.field], "AX selection replacement matched")
        await self.status("stale")
        self.assertEqual(self.session.router.stream_plan.await_count, 3)

    async def test_stop_discards_approval_without_repeating_creation(self):
        await self.create(TYPE)
        request = await self.review()
        self.post("task.dismiss")
        await self.status("stopped")
        self.approve(request["review_id"], elements=[self.draft])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.assertEqual(self.session.tasks[request["task_id"]].commands_dispatched, 2)

    async def test_early_done_cannot_substitute_for_typing(self):
        await self.create("done ok", "complete")
        await self.status("unverified")
        self.assertEqual(self.session.router.stream_plan.await_count, 3)

    async def test_new_file_cannot_dispatch_an_unsaved_editor(self):
        await self.launch(NEW, blocked=True, goal="Open TextEdit and create a new file")
        await self.status("blocked")

    async def test_blank_document_cannot_complete_after_an_extra_write(self):
        await self.launch(NEW, TYPE, "done ok", "complete", goal="Open TextEdit and create a blank document")
        create = await self.action(NEW)
        self.draft = dict(self.field, ref=2)
        self.observed(create, [self.draft], "New blank editor")
        await self.status("blocked")
        self.assertEqual(self.session.router.stream_plan.await_count, 3)

    async def test_instruction_in_quoted_text_cannot_authorize_creation(self):
        await self.launch(NEW, goal='Open TextEdit and type "create a new document"')
        await self.status("blocked")

    async def test_different_requested_editor_never_authorizes_textedit_creation(self):
        await self.launch(NEW, blocked=True, goal="Create a new document in Notes")
        await self.status("blocked")

    async def test_document_constraint_cannot_mask_duplicate_insertion(self):
        await self.create(TYPE, TYPE)
        action = await self.write(await self.review())
        self.observed(action, [self.draft], "AX selection replacement matched")
        await self.status("blocked")

    async def test_blank_document_survives_read_only_followup(self):
        await self.launch(NEW, "inspect TextEdit", "done ok", "complete",
                          goal="Open TextEdit and create a blank document then inspect TextEdit")
        draft = dict(self.field, ref=2)
        for kind in (NEW, "inspect", "inspect"):
            self.observed(await self.action(kind), [draft], "Blank editor verified")
        await self.status("completed")
