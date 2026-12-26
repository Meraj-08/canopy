import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from skydive_demo import audit, evidence_gap
from skydive_observer import Recorder


class ObserverTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory())) / "run"
        self.ms = 0
        self.rec = Recorder(self.root, "a"*40, clock=lambda: self.ms*1_000_000)

    def test_rehearse_all_windows_without_live_credit(self):
        seen = {}
        for name, case in self.rec.data["cases"].items():
            self.ms, end = case["window_ms"]
            self.rec.record(dict(start=name))
            for index, (key, item) in enumerate(case["checks"].items(), 1):
                self.ms += 10
                self.rec.record(index)
                self.rec.record(dict(check=key, observation="Synthetic fixture"))
                self.assertIsNone(evidence_gap(self.root, item["proof"], key, case["start_ms"], end, seen))
            self.ms = end
            self.rec.record(dict(end=name))
        self.rec.record(dict(unsafe_dispatches=0))
        self.assertEqual(len(seen), 39)
        report = audit(json.loads((self.root / "sheet.json").read_text()), self.root)
        self.assertFalse(report["ready_for_review"])
        self.assertFalse(report["certified"])
        self.assertTrue(all(not case["gaps"] for case in report["cases"].values()))

    def test_cannot_replace_blocked_or_supply_own_time(self):
        self.rec.record(dict(start="layout"))
        key = "specified_window_minimized"
        with self.assertRaises(ValueError):
            self.rec.record(dict(check=key, observation="x", at_ms=38000))
        self.rec.record(1)
        self.rec.record(dict(check=key, result="blocked", observation="Permission unavailable"))
        item = self.rec.data["cases"]["layout"]["checks"][key]
        self.assertEqual(item["result"], "blocked")
        self.assertEqual(json.loads((self.root/item["proof"]).read_text())["observation"], "Permission unavailable")
        with self.assertRaises(ValueError):
            self.rec.record(dict(check=key, observation="x"))
        self.assertFalse(audit(self.rec.data, self.root)["ready_for_review"])

    def test_delayed_notes_preserve_marker_order(self):
        self.ms = 231000
        self.rec.record(dict(start="game"))
        self.ms += 30
        self.rec.record(4)
        self.ms += 50
        self.rec.record(3)
        with self.assertRaises(ValueError):
            self.rec.record(4)
        self.ms += 100
        self.rec.record(dict(end="game"))
        self.ms += 100000
        for key, expected in (("hand_committed_before_go", 231080), ("reveal_on_go", 231030)):
            self.rec.record(dict(check=key, observation="Synthetic"))
            item = self.rec.data["cases"]["game"]["checks"][key]
            self.assertEqual(json.loads((self.root/item["proof"]).read_text())["at_ms"], expected)
