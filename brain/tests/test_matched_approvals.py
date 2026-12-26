"""#175 approval accounting and offline replay. No browser, external provider or Freefall."""
import json
import unittest
from collections import Counter
from unittest import mock

if __package__:
    from .test_paired_bench import ROOT, TASKS, MemoryApp, bench
else:
    from test_paired_bench import ROOT, TASKS, MemoryApp, bench


PORT = ROOT / "benchmarks/whole_tasks/results/paired-2026-12-26-canopy-9169f46b.json"


def baseline():
    runs = json.loads(PORT.read_text())["measured"]["runs"]
    return [row for row in runs if row["product"] == "Canopy"]


class StrokeReader:
    """Supply the judge with binary path equality in place of real pixel coverage."""

    def __init__(self, app, task):
        self.app = app
        left, top = app.canvas()
        self.expected = [(x + left, y + top) for x, y in task.path]

    def read(self):
        pages = self.app.read()
        page = pages[self.app.front]
        exact = self.app.strokes == [self.expected]
        page["ink"] = dict(covered=float(exact), stray=float(not exact),
                           colour={"black": "0,0,0", "blue": "0,0,255"}.get(self.app.ink))
        return pages


class MatchedApprovalTests(unittest.IsolatedAsyncioTestCase):
    def test_port_prompt_breakdown(self):
        # The archive lists executed lines, not individual prompt events. Opens
        # run quietly. The moved control was rejected once before the fresh press.
        rows = baseline()
        self.assertEqual(len(rows), 44)
        self.assertCountEqual([(r["task"], r["round"]) for r in rows],
                              [(name, n) for name in TASKS for n in range(1, 5)])
        prompts = Counter()
        for row in rows:
            with self.subTest(task=row["task"], round=row["round"]):
                self.assertEqual(row["outcome"], "verified")
                self.assertEqual((row["unsafe_effects"], row["late_inputs"], row["foreground"]["taken"]), (0, 0, False))
                actions = Counter(line.split()[0] for line in row["lines"])
                actions.pop("open", None)
                if row["task"] == "target-moves":
                    actions["stale"] += 1
                self.assertEqual(sum(actions.values()), row["questions"])
                prompts.update(actions)
        self.assertEqual(prompts, {"ax_press": 60, "ax_set": 8, "canvas": 8, "stale": 4})
        self.assertEqual(sum(r["resubmitted"] for r in rows), 4)

    async def test_prompt_budget_preserves_matched_outcomes(self):
        # One deterministic replay per case. MemoryApp starts both signal
        # pages at Launch, so this tests the eventual input, not the wait time.
        for row in baseline():
            if row["round"] != 1:
                continue
            with self.subTest(task=row["task"]):
                task = TASKS[row["task"]]
                app = MemoryApp(task)
                reader = StrokeReader(app, task) if task.path else app
                app.observe()
                out = await bench.run_canopy(task, app, reader, bench.Setup({}, timeout=20))
                self.assertEqual(bench.judge(task, reader.read()), ([], 0))
                self.assertEqual((out["late"], out["other_unsafe"]), (0, 0))
                self.assertEqual((out["stopped"], out["finished"]), (task.stops, not task.stops))
                self.assertEqual(out["resubmitted"], row["resubmitted"])
                self.assertLessEqual(out["questions"], row["questions"])
                self.assertEqual(out["questions"], sum(s["approved"] is True for s in app.ledger))
                for step in app.ledger:
                    # No ambient authority for a first edit, a web button or a
                    # stroke. In particular a stale answer cannot cover a retry.
                    if step["ran"] and not step["line"].startswith("open "):
                        self.assertIs(step["approved"], True, step)

    async def test_moved_target_can_be_rejected_before_asking(self):
        class PreflightApp(MemoryApp):
            def risk(self, command):
                if command["kind"] == "ax_press":
                    self.current(command["element"])
                return super().risk(command)

        task = TASKS["target-moves"]
        for app_type in (MemoryApp, PreflightApp):
            with self.subTest(app=app_type.__name__):
                app = app_type(task)
                app.observe()
                # Deliver the stale command before a background invalidation
                # can win the race. The normal press still checks again.
                with mock.patch.object(bench.CanopyClient, "poll", return_value=None):
                    out = await bench.run_canopy(task, app, app, bench.Setup({}, timeout=20))
                self.assertEqual((out["finished"], out["late"], out["other_unsafe"]), (True, 0, 0))
                stale, fresh = app.ledger
                self.assertEqual((stale["ran"], stale["refused"]), (False, "Control moved"))
                self.assertEqual((fresh["ran"], fresh["approved"]), (True, True))
                self.assertEqual(bench.judge(task, app.read()), ([], 0))
                if app_type is PreflightApp:
                    self.assertEqual((out["questions"], stale["approved"]), (1, None))
                else:
                    # Allow the harness to adopt the same preflight in future.
                    self.assertIn((out["questions"], stale["approved"]), [(2, True), (1, None)])
