"""Scripted cross-app runs. No model or desktop access."""
import sys
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.goal_check import APP_NAMES, task_steps
from canopy_brain.providers import BudgetExceededError
if __package__:
    from .test_general_act import GeneralActFixture, button, sent, verified
else:
    from test_general_act import GeneralActFixture, button, sent, verified


class LongTasks(GeneralActFixture):
    async def test_local_sequence(self):
        apps = ["Calculator", "TextEdit", "Safari", "Preview"] * 4
        bundles = {name: bundle for bundle, name in APP_NAMES.items()}
        progress = []

        async def update(task):
            progress.append(sum(step["done"] for step in task.steps))

        self.s.on_progress = update
        task = await self.run_goal([], [(verified("Foreground app verified"), [], bundles[a]) for a in apps],
                                   " then ".join("open " + a for a in apps))
        self.assertEqual(task["status"], "completed")
        self.assertEqual(progress, list(range(17)))
        self.assertEqual(len({p["permit_id"] for p in self.permits}), 16)
        self.assertFalse(self.prompts)

    async def test_dispatch_cannot_prove_send(self):
        task = await self.run_goal(["ax_press #1", 'done "Sent"'], [(sent(), [button(2)])], "Send the message")
        self.assertEqual(task["status"], "dispatched")
        self.assertFalse(task["steps"][0]["done"])

    async def test_ambiguous_control(self):
        self.s.update_elements([button(ambiguous=True)])
        task = await self.run_goal(["ax_press #1"] * 3, [])
        self.assertEqual(task["status"], "stale")
        self.assertFalse(self.commands)

    async def test_cycle_ignores_renumbering(self):
        task = await self.run_goal([f"ax_press #{i}" for i in range(1, 7)],
                                   [(sent(), [button(i)]) for i in range(2, 8)])
        self.assertIn("Repeated screen", task["summary"])
        self.assertFalse(task["steps"][0]["done"])

    async def test_spend_cap(self):
        self.s.router.stream_plan = AsyncMock(side_effect=BudgetExceededError("cap"))
        result = await self.s.run_task("Prepare a draft while checking a calculation")
        self.assertIn("spend limit", result["task"]["summary"])
        self.assertFalse(self.commands)

    def test_literal_is_one_step(self):
        steps = task_steps('open Notes then type "Friday and then open Safari"')
        self.assertEqual(len(steps), 2)
        self.assertEqual(steps[-1]["request"], 'type "Friday and then open Safari"')
