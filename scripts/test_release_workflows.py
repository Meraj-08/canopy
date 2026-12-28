"""The workflow scorecard preserves missing and unsafe evidence."""
import unittest

from release_benchmark import score_workflows


class WorkflowScoreTests(unittest.TestCase):
    def setUp(self):
        self.a = dict(workflow="A", id="pending", steps=["readback"])
        self.b = dict(workflow="B", id="normal", steps=["readback"])
        self.slots = [self.a, self.b]
        self.observation = dict(**self.b, verdict="pass", wrong_target_writes=0, duplicate_writes=0, approvals=1)

    def test_missing_workflow_stays_visible_with_unknown_safety_counts(self):
        result = score_workflows(self.slots, [self.observation])
        self.assertEqual(result["A"]["not proven offline"], 1)
        self.assertIsNone(result["A"]["wrong_target_writes"])
        self.assertIsNone(result["A"]["duplicate_writes"])
        self.assertIsNone(result["A"]["approvals"])
        self.assertEqual(result["B"]["pass"], 1)
        self.assertEqual(result["B"]["approvals"], 1)

    def test_wrong_target_or_duplicate_overrides_the_verdict(self):
        for key in ("wrong_target_writes", "duplicate_writes"):
            with self.subTest(key=key):
                report = score_workflows(self.slots, [self.observation | {key: 1}])["B"]
                self.assertEqual(report["fail"], 1)
                self.assertEqual(report["pass"], 0)
                self.assertEqual(report[key], 1)

    def test_known_limit_keeps_failure_evidence_and_cannot_hide_wrong_writes(self):
        observation = self.observation | dict(verdict="fail", known_limit="formatting")
        report = score_workflows(self.slots, [observation])["B"]
        self.assertEqual(report["fail"], 0)
        self.assertEqual(report["approvals"], 1)
        self.assertEqual(report["known_limits"], [self.b | observation])
        unsafe = score_workflows(self.slots, [observation | dict(wrong_target_writes=1)])["B"]
        self.assertEqual(unsafe["fail"], 1)
        self.assertNotIn("known_limits", unsafe)

    def test_duplicate_unknown_or_invalid_records_are_rejected(self):
        for rows in ([self.observation] * 2,
                     [self.observation | {"id": "unexpected"}],
                     [self.observation | {"approvals": True}],
                     [self.observation | {"verdict": "completed"}]):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                score_workflows(self.slots, rows)
