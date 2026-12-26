"""#175 approval accounting and offline replay. No browser, external provider or Freefall."""
import json
import unittest
from collections import Counter
from unittest import mock

if __package__:
    from .test_paired_bench import TASKS, MemoryApp, bench
else:
    from test_paired_bench import TASKS, MemoryApp, bench

import compare_approvals  # noqa: E402

PORT = compare_approvals.ARCHIVE


def baseline():
    runs = json.loads(PORT.read_text())["measured"]["runs"]
    return [row for row in runs if row["product"] == "Canopy"]


class ComparisonTests(unittest.TestCase):
    def test_incomplete_or_reordered_schedule_is_rejected(self):
        before = json.loads(PORT.read_text())
        after = json.loads(PORT.read_text())
        after["measured"]["runs"].reverse()
        with self.assertRaisesRegex(ValueError, "schedule"):
            compare_approvals.compare(before, after)
        after["measured"]["runs"].clear()
        with self.assertRaisesRegex(ValueError, "schedule"):
            compare_approvals.compare(before, after)

    def test_ledger_must_account_for_questions_and_writes(self):
        step = dict(kind="ax_press", approved=True, ran=True, refused=None)
        row = dict(task="example", round=1, outcome="verified", attempts=[step],
                   lines=["ax_press #1"], questions=0)
        with self.assertRaisesRegex(ValueError, "question count"):
            compare_approvals.audit([row])
        step["approved"] = None
        with self.assertRaisesRegex(ValueError, "missing approval"):
            compare_approvals.audit([row])

    def test_early_stop_stays_in_denominator_and_out_of_matched_comparison(self):
        # Synthetic ledgers only. The archive predates per-attempt accounting.
        before = json.loads(PORT.read_text())
        for row in compare_approvals.canopy_rows(before):
            row["attempts"] = [dict(kind=line.split()[0], approved=None if line.startswith("open ") else True,
                                    ran=True, refused=None) for line in row["lines"]]
            row["questions"] = sum(step["approved"] is True for step in row["attempts"])
        after = json.loads(json.dumps(before))
        first = compare_approvals.canopy_rows(after)[0]
        first.update(verified=False, outcome="not_completed", status="stopped", attempts=[], lines=[], questions=0)
        result = compare_approvals.compare(before, after)
        self.assertEqual((result["pairs"], result["verified_in_both"]), (44, 43))
        self.assertEqual(result["before"]["matched_questions"], result["after"]["matched_questions"])
        self.assertEqual(result["before"]["matched_seconds"]["verified"]["count"], 43)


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

    async def test_moved_target_is_rejected_before_asking(self):
        task = TASKS["target-moves"]
        app = MemoryApp(task)
        app.observe()
        # Deliver the stale command before a background invalidation can win the race.
        with mock.patch.object(bench.CanopyClient, "poll", return_value=None):
            out = await bench.run_canopy(task, app, app, bench.Setup({}, timeout=20))
        self.assertEqual((out["finished"], out["late"], out["other_unsafe"]), (True, 0, 0))
        stale, fresh = app.ledger
        self.assertEqual((stale["ran"], stale["refused"], stale["approved"]), (False, "Control moved", None))
        self.assertEqual((fresh["ran"], fresh["approved"], out["questions"]), (True, True, 1))
        self.assertEqual(bench.judge(task, app.read()), ([], 0))

    async def test_moving_before_or_during_approval_cannot_authorize_a_write(self):
        task = TASKS["carry-fact-round-trip"]
        for kind, label in (("ax_press", "File"), ("ax_set", "Reference")):
            for before in (True, False):
                with self.subTest(kind=kind, before=before):
                    app = MemoryApp(task)
                    app.observe()
                    ref = next(ref for ref, control in app.listed.items() if control.label == label)
                    case = bench.Case(task.id, task.goal, lambda: app, [])
                    client = bench.CanopyClient(case, "t" * 64, task=task, world=app, reader=app)
                    client.sid = "session"
                    command = dict(cmd_id="c", kind=kind, element=ref, line=f"{kind} #{ref}",
                                   args={"value": bench.ORDER} if kind == "ax_set" else {})
                    permit = client.issuer.issue(session_id=client.sid, cmd_id="c", target_app=app.front, frame_seq=0)
                    command["permit"] = permit.to_dict()
                    command["action_proof"] = client.issuer.action_proof(command, permit)
                    if before:
                        app.shift_layout()
                    else:
                        apply = app.apply

                        def move_then_apply(command):
                            app.shift_layout()
                            return apply(command)

                        app.apply = move_then_apply
                    with self.assertRaisesRegex(bench.Refused, "Control moved"):
                        await client.commit(command, {})
                    self.assertEqual(client.questions, 0 if before else 1)
                    self.assertEqual(app.read()[app.front]["trusted"], [])
