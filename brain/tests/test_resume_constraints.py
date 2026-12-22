import copy
import unittest

if __package__:
    from . import test_long_task_review as checkpoints
else:
    import test_long_task_review as checkpoints

from canopy_brain.goal_check import task_steps


class ResumeConstraints(unittest.IsolatedAsyncioTestCase):
    async def test_never_replace_pending_constraints(self):
        f = checkpoints.LongTaskReview()
        f.setUp()
        original, saved = await f.pause_after_first_step()
        for sep, wait, step in ((" then ", "wait for my confirmation", 'type "Thursday"'),
                                (" फिर ", "पहले मुझसे पूछो", 'लिखो "Thursday"'),
                                (" phir ", "pehle mujhse pucho", 'likho "Thursday"')):
            for clauses in ([wait, step], [step, wait, "open Notes"], [step, wait]):
                for change in ("use Monday", 'press "Report"'):
                    with self.subTest(clauses=clauses, change=change):
                        task = copy.deepcopy(original)
                        task.text = "move Notes left" + sep + sep.join(clauses)
                        task.steps = task_steps(task.text)
                        task.steps[0].update(done=True, state="verified")
                        prior = copy.deepcopy(task.to_dict())
                        out = await f.s.resume_task((task, *saved[1:]), "actually, " + change)
                        self.assertFalse(f.commands)
                        self.assertEqual(task.to_dict(), prior)
                        self.assertIn(wait, out["task"]["summary"])
                        self.assertIn("whole request", out["task"]["summary"])


class ConsumedCorrection(checkpoints.ReviewFixture):
    options = checkpoints.DismissalReview.options
    reconnect = checkpoints.DismissalReview.reconnect
    observe_target = checkpoints.DismissalReview.observe_target
    pause_and_reconnect = checkpoints.DismissalReview.pause_and_reconnect

    async def test_private_correction_consumes_checkpoint_without_starting_work(self):
        token = await self.pause_and_reconnect()
        self.session.router.stream_plan = checkpoints.AsyncMock()
        for text in ("type 4111 1111 1111 1111", "type card 4111 1111 1111 1111 please"):
            self.post("task.resume", resume_id=token, text="resume", correction="Actually, " + text)
            reply = (await self.read("task.updated")).data
            self.assertEqual(reply, self.session.private_request_stop())
            self.assertNotIn(token, self.server.paused)
            self.assertFalse(self.session.tasks)
        self.session.router.stream_plan.assert_not_awaited()

    async def test_private_saved_request_ends_resume_with_only_the_privacy_notice(self):
        token = await self.pause_and_reconnect()
        task = self.server.paused[token][1][0]
        task.text = "wait for 4111 1111 1111 1111\n" + "x" * 512
        task.steps = task_steps(task.text)
        self.target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        self.post("ax.elements", **self.target)
        self.session.router.stream_plan = checkpoints.AsyncMock()
        for i, correction in enumerate(("Actually, use Friday", "Actually, use Monday", "")):
            self.post("task.resume", resume_id=token, text="resume", correction=correction)
            await self.read("task.started")
            reply = (await self.read("task.updated")).data["task"]
            await self.read("budget.update")
            self.assertNotIn(token, self.server.paused)
            self.assertEqual(reply["status"], "blocked")
            self.assertFalse(reply["resumable"])
            self.assertNotIn("resume_id", reply)
            self.assertNotIn("4111", str(reply))
            self.assertNotIn("\n", reply["summary"])
            self.assertLess(len(reply["summary"]), 256)
            if not i:
                self.assertEqual(reply["summary"], self.session.privacy.REQUEST_BLOCKED)
            else:
                self.assertIn("nothing to resume", reply["summary"].lower())
        self.session.router.stream_plan.assert_not_awaited()
