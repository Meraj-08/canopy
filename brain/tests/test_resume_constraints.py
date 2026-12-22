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
