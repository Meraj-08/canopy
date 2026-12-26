import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
import uuid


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
        with tempfile.TemporaryDirectory() as folder:
            workspace = Path(folder) / "isolated"
            config_path, _ = harness.prepare_workspace(workspace, preflight=False, timeout=60)
            config = json.loads(config_path.read_text())
            path = workspace / "evidence.json"
            base = {
                "schemaVersion": 1, "runID": config["runID"], "outcome": "passed",
                "provenance": "production-real", "blocker": None, "fixtureSignals": [],
                "appBundleID": "dev.canopy.Canopy", "appExecutable": "Canopy",
                "targetBundle": config["expectedTargetBundle"], "plannerIsLocalNoCost": True,
                "microphonePermission": True, "screenPermission": True,
                "accessibilityPermission": True, "inputMonitoringPermission": True,
                "operatorPresent": True, "microphoneDriver": "av-audio-engine",
                "screenDriver": "screen-capture-kit", "realMicrophoneStarted": True,
                "realScreenFrameCaptured": True, "disposableTokenObserved": True,
                "configuredPlannerObserved": True, "modelTurnObserved": True,
            }
            path.write_text(json.dumps(base))
            harness.validate_evidence(path, config_path=config_path, require_live=True)
            base["fixtureSignals"] = ["simulated-audio"]
            path.write_text(json.dumps(base))
            with self.assertRaisesRegex(RuntimeError, "fixture"):
                harness.validate_evidence(path, config_path=config_path, require_live=True)
            base["fixtureSignals"] = []
            base["realScreenFrameCaptured"] = False
            path.write_text(json.dumps(base))
            with self.assertRaisesRegex(RuntimeError, "real E2E evidence incomplete"):
                harness.validate_evidence(path, config_path=config_path, require_live=True)

    def test_evidence_is_bound_to_context_permissions_and_real_drivers(self):
        harness = load_script()
        with tempfile.TemporaryDirectory() as folder:
            workspace = Path(folder) / "isolated"
            config_path, _ = harness.prepare_workspace(workspace, preflight=False, timeout=60)
            config = json.loads(config_path.read_text())
            path = workspace / "evidence.json"
            evidence = {
                "schemaVersion": 1, "runID": config["runID"], "outcome": "passed",
                "provenance": "production-real", "blocker": None, "fixtureSignals": [],
                "appBundleID": "dev.canopy.Canopy", "appExecutable": "Canopy",
                "targetBundle": config["expectedTargetBundle"], "plannerIsLocalNoCost": True,
                "microphonePermission": True, "screenPermission": True,
                "accessibilityPermission": True, "inputMonitoringPermission": True,
                "operatorPresent": True, "microphoneDriver": "av-audio-engine",
                "screenDriver": "screen-capture-kit", "realMicrophoneStarted": True,
                "realScreenFrameCaptured": True, "disposableTokenObserved": True,
                "configuredPlannerObserved": True, "modelTurnObserved": True,
            }
            mutations = (
                ("runID", str(uuid.uuid4()), "runID"),
                ("targetBundle", "example.fixture", "target bundle"),
                ("inputMonitoringPermission", False, "permission missing"),
                ("microphoneDriver", "offline-submitted", "driver provenance"),
                ("screenDriver", "unknown", "driver provenance"),
            )
            for key, value, message in mutations:
                with self.subTest(key=key):
                    changed = dict(evidence)
                    changed[key] = value
                    path.write_text(json.dumps(changed))
                    with self.assertRaisesRegex(RuntimeError, message):
                        harness.validate_evidence(path, config_path=config_path, require_live=True)

    def test_preflight_is_explicitly_non_capture(self):
        harness = load_script()
        with tempfile.TemporaryDirectory() as folder:
            workspace = Path(folder) / "isolated"
            config_path, _ = harness.prepare_workspace(workspace, preflight=True, timeout=60)
            config = json.loads(config_path.read_text())
            evidence = {
                "schemaVersion": 1, "runID": config["runID"], "outcome": "preflightPassed",
                "provenance": "preflight-no-capture", "blocker": None, "fixtureSignals": [],
                "appBundleID": "dev.canopy.Canopy", "appExecutable": "Canopy",
                "targetBundle": config["expectedTargetBundle"], "microphonePermission": True,
                "screenPermission": True, "accessibilityPermission": True,
                "inputMonitoringPermission": True,
            }
            path = workspace / "evidence.json"
            path.write_text(json.dumps(evidence))
            harness.validate_evidence(path, config_path=config_path, require_live=False)
            evidence["provenance"] = "production-real"
            path.write_text(json.dumps(evidence))
            with self.assertRaisesRegex(RuntimeError, "capture did not run"):
                harness.validate_evidence(path, config_path=config_path, require_live=False)


if __name__ == "__main__":
    unittest.main()
