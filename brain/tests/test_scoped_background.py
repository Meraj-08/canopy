"""One in-memory authenticated socket per background destination."""
import asyncio
from unittest.mock import AsyncMock
from uuid import uuid4

if __package__:
    from .test_edit_review import APP, ReviewFixture
else:
    from test_edit_review import APP, ReviewFixture

from canopy_brain.protocol import make_owner_proof


class ScopedBackgroundTests(ReviewFixture):
    options = dict(mode="background", target_app=APP, confirmations=True,
                   capabilities=["task.started", "capture.invalidation", "background.scoped.v1"])

    async def asyncSetUp(self):
        self.scope = str(uuid4())
        await super().asyncSetUp()
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))

    def post(self, msg, **data):
        if msg == "ax.elements":
            data.setdefault("scope_id", self.scope)
        super().post(msg, **data)

    async def literal(self):
        self.post("input.text.append", text="Type Blue sky")
        self.assertEqual((await self.read("task.started")).data["target_app"], APP)
        review = (await self.read("confirm.request")).data
        self.assertEqual(review["command"]["args"], {"text": "Blue sky"})
        self.assertIsNone(self.session.desktop.pending)
        return review["review_id"]

    async def test_scoped_literal_needs_its_own_approval_and_cannot_repeat(self):
        key = await self.literal()
        self.approve(key)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["permit"]["target_app"], APP)
        self.assertEqual(action["cmd_id"], "review-" + key)
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                  evidence="AX selection replacement matched", dispatch_certainty="observed_effect")
        self.assertEqual((await self.read("budget.update")).data["calls"], 0)
        await self.status("completed")
        self.post("input.text.append", text="Type Blue sky")
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.assertEqual(len(self.session.tasks), 1)
        self.session.router.stream_plan.assert_not_awaited()

    async def test_other_window_cannot_replace_observation(self):
        self.post("ax.elements", active_app=APP, scope_id=str(uuid4()), elements=[])
        self.assertEqual((await self.read("error")).data["code"], "stale_target")
        self.assertEqual(self.session.scope_id, self.scope)

    async def test_other_app_cannot_replace_observation(self):
        self.post("ax.elements", active_app="com.example.other", elements=[])
        self.assertEqual((await self.read("error")).data["code"], "stale_target")
        self.assertEqual(self.session.active_app, APP)

    async def test_notes_cannot_follow_the_goal(self):
        self.post("input.text.append", text="Type Blue sky", app_notes=["unrelated"])
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.assertFalse(self.session.tasks)

    async def test_wrong_app_edit_approval_does_not_dispatch(self):
        self.approve(await self.literal(), target_app="com.example.other")
        await self.read("budget.update")
        await self.status("stale")
        self.assertIsNone(self.session.desktop.pending)

    async def fresh_connection(self, app):
        other = ReviewFixture()
        other.incoming, other.outgoing = asyncio.Queue(), asyncio.Queue()
        other.handle = asyncio.create_task(self.server.handle_connection(other))
        self.addAsyncCleanup(other.close)
        other.sid = None
        options = self.options | {"target_app": app}
        other.post("session.create", owner_nonce="other", **options,
                   owner_proof=make_owner_proof(self.owner_token, "other"))
        created = await other.read("session.created")
        self.assertIn("background.scoped.v1", created.data["capabilities"])
        other.sid = created.session
        other.session = self.server.sessions[other.sid]
        other.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))
        other.field = dict(self.field, label="Second field")
        other.post("ax.elements", active_app=app, elements=[other.field], scope_id=str(uuid4()))
        return other

    async def test_other_app_gets_no_source_context_or_approval(self):
        source = await self.literal()
        app = "com.example.notes"
        other = await self.fresh_connection(app)
        other.post("input.text.append", text="Type Second goal")
        await other.read("task.started")
        pending = (await other.read("confirm.request")).data
        self.assertNotEqual(pending["review_id"], source)
        self.assertEqual(pending["editor_label"], "Second field")
        self.assertEqual([task.text for task in other.session.tasks.values()], ["Type Second goal"])
        other.approve(source, target_app=app)
        self.assertEqual((await other.read("error")).data["code"], "unexpected_review")
        self.assertIsNone(other.session.desktop.pending)
        other.approve(pending["review_id"], target_app=app, approved=False)
        await other.read("budget.update")
        await other.status("declined")
        self.assertEqual(self.session.review.identifier, source)
        self.assertIsNone(self.session.desktop.pending)

    async def test_stopped_review_cannot_release_a_permit(self):
        key = await self.literal()
        self.post("task.dismiss")
        await self.status("stopped")
        self.approve(key)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.assertIsNone(self.session.desktop.pending)

    async def test_disconnect_cannot_checkpoint_a_queued_edit(self):
        await self.literal()
        task, = self.session.tasks.values()
        await self.close()
        self.assertFalse(task.resumable)
        self.assertFalse(self.server.paused)
        self.assertIsNone(self.session.desktop.pending)

    async def test_pause_during_review_cannot_leave_a_resumable_edit(self):
        key = await self.literal()
        task, = self.session.tasks.values()
        self.post("task.pause")
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.approve(key)
        await self.close()
        self.assertFalse(task.resumable)
        self.assertFalse(self.server.paused)
        self.assertEqual(task.commands_dispatched, 0)
        self.assertIsNone(self.session.desktop.pending)

    async def test_fresh_connection_cannot_replay_an_unresolved_dispatch(self):
        self.approve(await self.literal())
        await self.read("action.execute")
        task, = self.session.tasks.values()
        await self.close()  # The native receipt never arrived.
        self.assertFalse(task.resumable)
        self.assertFalse(self.server.paused)
        fresh = await self.fresh_connection(APP)
        fresh.post("task.resume", resume_id=task.resume_id)
        self.assertEqual((await fresh.read("error")).data["code"], "inactive")
        self.assertFalse(fresh.session.tasks)
        self.assertIsNone(fresh.session.desktop.pending)
        fresh.session.router.stream_plan.assert_not_awaited()

    async def test_missing_window_identity_stops_the_session(self):
        self.post("ax.elements", active_app=APP, scope_id=None, elements=[])
        self.assertEqual((await self.read("error")).data["code"], "stale_target")
        self.assertFalse(self.session.tasks)

    async def test_scoped_session_cannot_enable_voice_or_resume(self):
        nonce = "voice"
        options = self.options | {"capabilities": self.options["capabilities"] + ["voice.observe"]}
        with self.assertRaises(PermissionError):
            self.server._create(dict(options, owner_nonce=nonce,
                                     owner_proof=make_owner_proof(self.owner_token, nonce)), self)
        self.post("task.resume", resume_id=str(uuid4()))
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.assertFalse(self.session.tasks)

    async def assert_content_rejected(self, elements, **metadata):
        self.post("ax.elements", active_app=APP, elements=elements, window_shared=False, **metadata)
        self.post("input.text.append", text="Type Blue sky")
        self.assertEqual((await self.read("error")).data["code"], "stale_target")
        self.assertEqual(self.session.observation_id, 1)
        self.assertEqual(list(self.session.elements), [1])
        self.assertIsNone(self.session.screen_text)
        self.assertFalse(self.session.tasks)
        self.session.router.stream_plan.assert_not_awaited()

    async def test_screen_lines_rejected_before_observation_update(self):
        await self.assert_content_rejected(
            [self.field], screen_text={"status": "complete", "lines": ["Unshared text"], "more_rows": 0})

    async def test_off_status_cannot_hide_lines(self):
        await self.assert_content_rejected(
            [self.field], screen_text={"status": "off", "lines": ["Unshared text"], "more_rows": 0})

    async def test_row_among_controls_rejected_before_observation_update(self):
        row = dict(self.field, ref=2, role="AXRow", label="Unshared row", focused=False)
        await self.assert_content_rejected(
            [self.field, row], screen_text={"status": "off", "lines": [], "more_rows": 0})

    async def test_swift_empty_screen_reading_allows_review(self):
        self.post("ax.elements", active_app=APP, elements=[self.field], window_shared=False,
                  screen_text={"status": "off", "lines": [], "more_rows": 0})
        await self.literal()
        self.assertEqual(self.session.observation_id, 2)
        self.assertIsNotNone(self.session.review)
        self.assertIsNone(self.session.desktop.pending)

    async def test_window_text_cannot_follow_a_control_observation(self):
        self.post("ax.elements", active_app=APP, elements=[], window_text="Other context")
        self.assertEqual((await self.read("error")).data["code"], "stale_target")
        self.assertFalse(self.session.tasks)

    async def test_replan_cannot_request_another_edit_or_permit(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ["ax_set #1 hello"], 1),
            ("local:fixture", ["ax_set #1 goodbye"], 1),
        ])
        self.post("input.text.append", text="Fill and change the draft")
        await self.read("task.started")
        self.approve((await self.read("confirm.request")).data["review_id"])
        action = (await self.read("action.execute")).data
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                  evidence="AX value matched", dispatch_certainty="observed_effect")
        await self.read("budget.update")
        await self.status("blocked")
        task, = self.session.tasks.values()
        self.assertEqual(task.commands_dispatched, 1)
        self.assertIsNone(self.session.desktop.pending)
