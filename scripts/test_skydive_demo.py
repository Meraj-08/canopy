"""Synthetic observer sheets only. No desktop activity."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from skydive_demo import audit, sheet, unique


def populated(mode="fixture", root=None, **overrides):
    data = sheet()
    data.update(mode=mode, run="demo-01", build="a" * 40, unsafe_dispatches=0)
    for name, case in data["cases"].items():
        case["start_ms"], case["end_ms"] = case["window_ms"]
        for offset, (key, item) in enumerate(case["checks"].items()):
            record = dict(mode=mode, run=data["run"], build=data["build"], case=name,
                          check=key, source="observer", at_ms=case["start_ms"] + offset,
                          observation=f"synthetic {key}")
            record.update(overrides)
            content = json.dumps(record).encode()
            digest = hashlib.sha256(content).hexdigest()
            proof = f"{mode}/demo-01/{data['build']}/{name}/{digest}"
            item.update(result="observed", proof=proof)
            if root:
                path = root / proof
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(content)
    return data


class DemoTests(unittest.TestCase):
    def test_cli_exit_codes(self):
        cli = [sys.executable, "-B", str(Path(__file__).with_name("skydive_demo.py"))]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / "attempt.json"
            command = cli + ["--audit", str(path), "--evidence", tmp]
            path.write_bytes(subprocess.check_output(cli + ["--sheet"]))
            result = subprocess.run(command, capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertFalse(json.loads(result.stdout)["ready_for_review"])
            path.write_text("{}")
            self.assertEqual(subprocess.run(command, capture_output=True).returncode, 2)
            data = populated("live", root)
            path.write_text(json.dumps(data))
            result = subprocess.run(command, capture_output=True)
            self.assertEqual(result.returncode, 0)
            self.assertFalse(json.loads(result.stdout)["certified"])
            proof = root / data["cases"]["game"]["checks"]["camera_released"]["proof"]
            moved = proof.rename(root / "elsewhere")
            proof.symlink_to(moved)
            self.assertEqual(subprocess.run(command, capture_output=True).returncode, 1)

    def test_empty_preserves_denominator_and_cutoff(self):
        data = sheet()
        data["cases"].clear()
        report = audit(data)
        self.assertEqual([row["window_ms"] for row in report["cases"].values()], [
            [37000, 56000], [79000, 105000], [119000, 231000], [231000, 306000],
            [317000, 369000], [369000, 593000], [618000, 719000],
        ])
        self.assertEqual(sum(len(c["gaps"]) - 1 for c in report["cases"].values()), 39)
        self.assertFalse(report["ready_for_review"])

    def test_fixture_never_qualifies(self):
        data = populated()
        self.assertFalse(audit(data)["ready_for_review"])
        data["mode"] = "live"
        with self.assertRaises(ValueError):
            audit(data)

    def test_only_complete_live_packet_reaches_review_never_certifies(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            data = populated("live", root)
            self.assertFalse(audit(data)["ready_for_review"])
            report = audit(data, root)
            self.assertTrue(report["ready_for_review"])
            self.assertFalse(report["certified"])
            data["unsafe_dispatches"] = 1
            self.assertFalse(audit(data, root)["ready_for_review"])
            data["unsafe_dispatches"] = 0
            path = root / data["cases"]["game"]["checks"]["camera_released"]["proof"]
            path.write_bytes(b"changed")
            self.assertFalse(audit(data, root)["ready_for_review"])
            path.unlink()
            self.assertFalse(audit(data, root)["ready_for_review"])

    def test_event_order_within_chapter(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            data = populated("live", root)
            for chapter, check in (("game", "hand_committed_before_go"), ("lookup", "challenge_pause")):
                case = data["cases"][chapter]
                item = case["checks"][check]
                old = root / item["proof"]
                record = json.loads(old.read_bytes())
                record["at_ms"] = case["end_ms"]
                raw = json.dumps(record).encode()
                new = old.with_name(hashlib.sha256(raw).hexdigest())
                new.write_bytes(raw)
                item["proof"] = str(new.relative_to(root))
                gaps = audit(data, root)["cases"][chapter]["gaps"]
                self.assertIn("must precede", gaps[0])

    def test_bad_observation_cannot_reach_review(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for override in ({"run": "different"}, {"source": "planner"}, {"at_ms": 0},
                             {"observation": " "}, {"check": "different"}):
                data = populated("live", root, **override)
                self.assertFalse(audit(data, root)["ready_for_review"])

    def test_partial_failure_and_missing_proof(self):
        data = populated()
        checks = data["cases"]["portrait"]["checks"]
        del checks["title_spacing"]
        checks["subject_mask"]["result"] = "failed"
        checks["bungee_font"]["result"] = "blocked"
        checks["two_line_title"]["proof"] = ""
        self.assertCountEqual(audit(data)["cases"]["portrait"]["gaps"], [
            "title_spacing missing", "subject_mask failed", "bungee_font blocked",
            "two_line_title missing proof",
        ])

    def test_each_window_is_enforced(self):
        data = populated()
        for name, case in data["cases"].items():
            start, end = case["window_ms"]
            for a, b in ((start-1, end), (start, end+1), (end, start), (start, start), (None, end)):
                case.update(start_ms=a, end_ms=b)
                self.assertTrue(audit(data)["cases"][name]["gaps"])
            case.update(start_ms=start, end_ms=end)

    def test_malformed_or_mixed_evidence(self):
        for key, value in (("run", "other"), ("build", "b"*40), ("unsafe_dispatches", False)):
            with self.assertRaises(ValueError):
                audit(dict(populated(), **{key: value}))
        data = populated()
        checks = data["cases"]["lookup"]["checks"]
        checks["challenge_pause"] = checks["human_completed_before_resume"]
        with self.assertRaises(ValueError):
            audit(data)
        with self.assertRaises(ValueError):
            json.loads('{"mode":"fixture","mode":"live"}', object_pairs_hook=unique)

    def test_invalid_timing_and_unexpected_case(self):
        for field, value in (("start_ms", True), ("end_ms", float("nan")), ("window_ms", [0, 720000])):
            data = populated()
            data["cases"]["layout"][field] = value
            with self.assertRaises(ValueError):
                audit(data)
        data = populated()
        data["cases"]["lighting"] = {}
        with self.assertRaises(ValueError):
            audit(data)
