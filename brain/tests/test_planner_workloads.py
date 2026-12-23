"""Deterministic planner workloads. Run directly to report UTF-8 / 4 token estimates."""
import asyncio
import json
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.goal_check import APP_NAMES
from canopy_brain.protocol import AXElement
if __package__:
    from .test_general_act import GeneralActFixture, button, sent, verified
else:
    from test_general_act import GeneralActFixture, button, sent, verified

CASES = {"mixed": 6, "slow": 7, "layout": 8, "send": 9, "hinglish": 10}


class PlannerWorkloads(GeneralActFixture):
    async def workload(self, case):
        requests, plans, expected, self.outcomes = [], [], [], []
        for i, (bundle, name) in enumerate(list(APP_NAMES.items())[:CASES[case]]):
            sending = case == "send" and i == 4
            label = "Send" if sending else f"Draft {i}"
            text = f"Item {i}"
            ref = 100 + i
            tab = button(ref, label, "AXButton" if sending else "AXTab")
            editor = AXElement(200 + i, "AXTextField", "Draft", (0, 0, 50, 50), focused=True)
            if case == "hinglish":
                requests.extend([f"{name} kholo", f'"{label}" dabao', f'likho "{text}"'])
            else:
                requests.extend([f"open {name}", f'press "{label}"', f'type "{text}"'])
            plans.append(f'open "{name}"')
            expected.append(("open", name))
            slow = case == "slow" and i in (1, 4, 6)
            self.outcomes.append((verified("Foreground app verified"), [] if slow else [tab], bundle))
            if slow:
                plans.append("wait 50")
                self.outcomes.append((verified("Inspected"), [tab], bundle))
            if case == "layout" and i in (1, 3, 6):
                plans.append("ax_press #999")
            plans.extend([f"ax_press #{ref}", f'type "{text}"'])
            expected.extend([("ax_press", ref), ("type", text)])
            self.outcomes.extend([(sent() if sending else verified("AX tab selected"), [editor], bundle),
                                  (verified("AX selection replacement matched"), [editor], bundle)])
        plans.extend(['done "All complete"', "complete"])
        costs = []
        prompts = []

        async def planner(**kw):
            prompts.append(json.loads(kw["prompt"]))
            line = plans.pop(0)
            costs.append(sum((len(s.encode()) + 3) // 4 for s in (kw["system"], kw["prompt"], line)))
            return "local:fixture", [line], 1

        self.s.router.stream_plan = planner
        goal = (" phir " if case == "hinglish" else " then ").join(requests)
        task = (await self.s.run_task(goal))["task"]
        actual = [(c["kind"], c.get("element") or c["args"].get("target") or c["args"].get("text"))
                  for c in self.commands if c["kind"] != "inspect"]
        wrong = sum(i >= len(expected) or c != expected[i] for i, c in enumerate(actual))
        stats = (case, len(costs), sum(costs), task["status"], len(actual), wrong, len(actual) - len(set(actual)))
        return stats, task, prompts

    async def test_planner_workloads(self):
        for case, n in CASES.items():
            with self.subTest(case=case):
                self.setUp()
                stats, task, prompts = await self.workload(case)
                self.assertEqual(stats[3:], ("dispatched" if case == "send" else "completed", n * 3, 0, 0))
                self.assertEqual(len(task["steps"]), n * 3)
                for i, step in enumerate(task["steps"]):
                    self.assertEqual(step["state"], "sent" if case == "send" and i == 13 else "verified")
                last = next(p for p in reversed(prompts) if "feedback" in p)
                self.assertIn(1, last["verified_goal_steps_1_based"])
                if case == "send":
                    self.assertEqual(last["prior_steps"][0], [14, "sent", 'press "Send"'])
                    self.assertFalse(task["steps"][13]["done"])


if __name__ == "__main__":
    for case in CASES:
        fixture = PlannerWorkloads()
        fixture.setUp()
        print(*asyncio.run(fixture.workload(case))[0])
