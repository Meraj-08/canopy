"""Run explicitly with the recovery observer installed: python -m unittest paired_task_owner."""
from dataclasses import replace

if __package__:
    from . import test_runtime_task_owner as runtime
else:
    import test_runtime_task_owner as runtime


class PairedOwnerTests(runtime.RuntimeOwnerTests):
    paired = True

    async def test_stale_revision_cannot_rebind(self):
        def probe(task, observed):
            self.session.observe_task_plan(task, replace(observed, plan_revision=0), 1)
            self.assertIsNone(self.session._plan_observation)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_plain_action_drops_prior_plan_before_dispatch(self):
        action, target = await self.park(plain_action=True)
        self.assertEqual(action["kind"], "open")
        self.assertEqual([event[2] for event in self.notifications], [0, 1, 1])
        self.assertIsNone(self.notifications[-1][1])
        self.assertIsNone(self.session._plan_observation)
        self.assertIsNone(self.session._verified_command)

        target.update(active_app="com.apple.Preview", window_id=43)
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **runtime.verified("Foreground app verified"))
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "handoff")
        self.assertEqual(task["commands_dispatched"], 2)
        self.assertFalse(task["steps"][1]["done"])
        self.assertEqual([event[2] for event in self.notifications], [0, 1, 1, 2])
        self.assertIsNone(self.notifications[3][1])
        self.assertIsNone(self.notifications[3][3])
