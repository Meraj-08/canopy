import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
import uuid
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "production-e2e.py"


def load_script():
    spec = importlib.util.spec_from_file_location("production_e2e", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader
    spec.loader.exec_module(module)
    return module


class ProductionE2EHarnessTests(unittest.TestCase):
    def test_app_process_has_bounded_timeout(self):
        harness = load_script()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            app = root / "Canopy.app"
            binary = app / "Contents" / "MacOS" / "Canopy"
            binary.parent.mkdir(parents=True)
            binary.touch()
            workspace = root / "isolated"
            args = type("Args", (), {"app": app, "workspace": workspace, "timeout": 60})()
            calls = 0

            def pids(name):
                nonlocal calls
                if name == "TextEdit":
                    calls += 1
                    return set() if calls <= 2 else {4321}
                return set()

            timeout = harness.subprocess.TimeoutExpired("Canopy", 75)
            with mock.patch.object(harness, "running_pids", side_effect=pids), \
                 mock.patch.object(harness.subprocess, "run", side_effect=[mock.Mock(), timeout]) as run, \
                 mock.patch.object(harness.os, "kill"):
                with self.assertRaisesRegex(RuntimeError, "startup allowance"):
                    harness.execute(args, preflight=True)
            self.assertEqual(run.call_args_list[-1].kwargs["timeout"], 75)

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
                "targetBundle": config["expectedTargetBundle"], "plannerRoute": "ollama",
                "plannerModel": "ollama:qwen3:8b",
                "plannerIsLocalNoCost": True,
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

    def test_planner_identity_must_match_supported_local_route(self):
        harness = load_script()
        valid = {"plannerRoute": "ollama", "plannerModel": "ollama:qwen3:8b"}
        harness.validate_planner_identity(valid)
        for changed in (
            {"plannerRoute": "ollama", "plannerModel": "openai:gpt-4.1"},
            {"plannerRoute": "openai", "plannerModel": "openai:gpt-4.1"},
            {"plannerRoute": "ollama", "plannerModel": "ollama:"},
            {"plannerRoute": "ollama", "plannerModel": "qwen3:8b"},
        ):
            with self.subTest(changed=changed), self.assertRaises(RuntimeError):
                harness.validate_planner_identity(changed)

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
                "targetBundle": config["expectedTargetBundle"], "plannerRoute": "ollama",
                "plannerModel": "ollama:qwen3:8b",
                "plannerIsLocalNoCost": True,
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
