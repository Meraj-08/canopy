"""Real connection loop, synthetic observations and in-memory journals only."""
import asyncio
from unittest.mock import AsyncMock

if __package__:
    from .test_edit_review import ReviewFixture
    from .test_general_act import verified
else:
    from test_edit_review import ReviewFixture
    from test_general_act import verified

from canopy_brain.protocol import make_owner_proof
from canopy_brain.storage.journal import JournalStatus


class RuntimeOwnerTests(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, confirmations=True, revoked_tasks=[],
                   capabilities=["task.started", "capture.invalidation", "act.general.v1", "task.progress"])

    async def park(self):
        target = dict(active_app="com.apple.Notes", window_id=42, elements=[], scan_status="complete",
                      scope_id="11111111-1111-1111-1111-111111111111")
        self.post("ax.elements", **dict(target, active_app="com.apple.TextEdit", window_id=41))
        waiting = asyncio.Event()

        async def plan(**kwargs):
            if waiting.is_set():
                await asyncio.Future()
            waiting.set()
            return "local:fixture", ["open Notes"], 1

        self.session.router.stream_plan = plan
        self.post("input.text.append", text='open Notes then type "Thursday"')
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "open")
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Foreground app verified"))
        progress = (await self.read("task.progress")).data
        self.assertEqual([step["done"] for step in progress["steps"]], [True, False])
        self.session.mail_selection = (self.session.observation_id, "synthetic")
        unused = self.session.permits.issue(session_id=self.sid, cmd_id="unused",
                                            target_app=target["active_app"], frame_seq=1)
        self.post("task.pause")
        await self.read("task.pausing")
        paused = (await self.read("task.paused")).data
        self.assertEqual(paused, dict(resume_id=token, uncertain=False))
        self.assertIsNone(self.session.mail_selection)
        self.assertEqual(self.session.permits.consume(unused), (False, "permit_session_revoked"))
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Foreground app verified"))
        await self.close()
        self.assertIn(token, self.server.paused)
        self.sid = None
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.post("session.create", owner_nonce="next", owner_proof=make_owner_proof(self.owner_token, "next"),
                  **self.options)
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        self.session.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check editor"'], 1))
        target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        self.post("ax.elements", **target)
        return token, target

    async def test_corrected_task_rechecks_without_reopening_or_claiming_completion(self):
        token, target = await self.park()
        self.post("task.resume", resume_id=token, text="resume", correction="actually, use Friday")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "inspect")
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Inspected"))
        await self.read("task.progress")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["text"], 'open Notes then type "Friday"')
        self.assertEqual(task["status"], "handoff")
        self.assertEqual([step["done"] for step in task["steps"]], [True, False])
        self.assertNotIn(token, self.server.paused)

    async def blocked(self, private, kind, correction):
        token, _ = await self.park()
        journal = self.server.private_journal if private else self.server.journal
        row = journal.record_intent(session_id="previous", permit_id="fixture", command_kind=kind,
                                    target_app="example.other")
        self.assertTrue(journal.mark(row, JournalStatus.UNCERTAIN, reason="timeout"))
        self.post("task.resume", resume_id=token, text="resume", correction=correction)
        await self.read("task.started")
        await self.status("blocked")
        self.session.router.stream_plan.assert_not_awaited()
        self.assertEqual([entry.action_id for entry in journal.unresolved()], [row])
        self.assertNotIn(token, self.server.paused)

    async def test_mail_fences_plain_continue(self):
        await self.blocked(False, "mail.send", "")

    async def test_private_drawing_fences_correction(self):
        await self.blocked(True, "draw.box", "actually, use Friday")

    async def test_stale_stop_during_inspection_discards_late_result(self):
        token, target = await self.park()
        self.post("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "inspect")
        self.session.mail_selection = (self.session.observation_id, "synthetic")
        self.post("task.dismiss", task_id="stale", plan_revision=0)
        await self.status("stopped")
        self.assertIsNone(self.session.mail_selection)
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Inspected"))
        await self.close()
        self.assertFalse(self.server.paused)
        self.session.router.stream_plan.assert_not_awaited()
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertTrue(self.outgoing.empty())

    async def test_missing_journal_authority_blocks_resume(self):
        token, _ = await self.park()
        self.session.other_history = None
        self.post("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        await self.status("blocked")
        self.session.router.stream_plan.assert_not_awaited()
