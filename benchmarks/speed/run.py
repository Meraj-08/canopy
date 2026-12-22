"""Offline replay of test_planner_workloads with a progress-aware fake planner."""
import asyncio
import json
import sys
from collections import Counter
from pathlib import Path
from time import perf_counter_ns

brain = Path(__file__).resolve().parents[2] / "brain"
sys.path[:0] = [str(brain / "src"), str(brain / "tests")]
from canopy_brain.goal_check import APP_NAMES
from canopy_brain.protocol import AXElement
from test_general_act import GeneralActFixture, button, sent, verified


def tokens(text):
    return (len(text.encode()) + 3) // 4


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
        parts = Counter()
        calls = planner_ns = stale = 0

        async def planner(**kw):
            nonlocal calls, planner_ns, stale
            start = perf_counter_ns()
            calls += 1
            line = plans.pop(0)
            stale += line == "ax_press #999"
            parts["system"] += tokens(kw["system"])
            parts["output"] += tokens(line)
            prompt = kw["prompt"]
            fields = json.loads(prompt)
            # Attribute exact serialized bytes, rounding cumulative boundaries.
            offset = 1
            for key, value in fields.items():
                end = offset + len(json.dumps({key: value}, ensure_ascii=False,
                    separators=None if "receipts" in fields else (",", ":")).encode()) - 1
                group = key if key in ("controls", "feedback", "goal", "receipts") else "context"
                parts[group] += end // 4 - offset // 4
                offset = end
            parts["context"] += tokens(prompt) - offset // 4
            planner_ns += perf_counter_ns() - start
            return "local:fixture", [line], 0

        self.s.router.stream_plan = planner
        goal = (" phir " if case == "hinglish" else " then ").join(requests)
        start = perf_counter_ns()
        task = (await self.s.run_task(goal))["task"]
        local_ms = (perf_counter_ns() - start - planner_ns) / 1e6
        actual = [(c["kind"], c.get("element") or c["args"].get("target") or c["args"].get("text"))
                  for c in self.commands if c["kind"] != "inspect"]
        self.assertEqual(actual, expected)
        self.assertEqual(len(actual), len(set(actual)))
        self.assertEqual(len(self.commands) - len(actual), 3 if case == "slow" else 0)
        self.assertEqual(stale, 3 if case == "layout" else 0)
        self.assertEqual(task["status"], "dispatched" if case == "send" else "completed")
        self.assertEqual([s["state"] for s in task["steps"]],
                         ["sent" if case == "send" and i == 13 else "verified" for i in range(len(actual))])
        print(case, task["status"], calls, sum(parts.values()), dict(parts),
              round(local_ms / len(actual), 3), "ms/step including waits")


if __name__ == "__main__":
    for case in CASES:
        fixture = PlannerWorkloads()
        fixture.setUp()
        asyncio.run(fixture.workload(case))
