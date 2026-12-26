import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "production-e2e.py"


def load_script():
    spec = importlib.util.spec_from_file_location("production_e2e", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader
    spec.loader.exec_module(module)
    return module


class ProductionE2EHarnessTests(unittest.TestCase):
    def test_workspace_is_new_and_contains_no_recording(self):
        harness = load_script()
        with tempfile.TemporaryDirectory() as parent:
            workspace = Path(parent) / "isolated"
            config_path, token = harness.prepare_workspace(workspace, preflight=False, timeout=60)
            config = json.loads(config_path.read_text())
            self.assertTrue(config["operatorPresent"])
            self.assertEqual(config["disposableToken"], token)
            self.assertEqual(
                sorted(path.name for path in workspace.iterdir()),
                [".canopy-production-e2e", "config.json", "target.txt"],
            )
            with self.assertRaisesRegex(RuntimeError, "new or empty"):
                harness.prepare_workspace(workspace, preflight=True, timeout=60)

    def test_fixture_or_incomplete_evidence_is_rejected(self):
        harness = load_script()
        base = {
            "schemaVersion": 1, "outcome": "passed", "provenance": "production-real",
            "blocker": None, "fixtureSignals": [], "appExecutable": "Canopy",
            "plannerIsLocalNoCost": True, "microphonePermission": True,
            "screenPermission": True, "accessibilityPermission": True,
            "operatorPresent": True, "realMicrophoneStarted": True,
            "realScreenFrameCaptured": True, "disposableTokenObserved": True,
            "configuredPlannerObserved": True, "modelTurnObserved": True,
        }
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "evidence.json"
            path.write_text(json.dumps(base))
            harness.validate_evidence(path, require_live=True)
            base["fixtureSignals"] = ["simulated-audio"]
            path.write_text(json.dumps(base))
            with self.assertRaisesRegex(RuntimeError, "fixture"):
                harness.validate_evidence(path, require_live=True)
            base["fixtureSignals"] = []
            base["realScreenFrameCaptured"] = False
            path.write_text(json.dumps(base))
            with self.assertRaisesRegex(RuntimeError, "real E2E evidence incomplete"):
                harness.validate_evidence(path, require_live=True)


if __name__ == "__main__":
    unittest.main()
