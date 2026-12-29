"""Durable regression coverage for W13.8 opt-in real-app evaluation infrastructure."""
from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from benchmarks.real_app_eval import (
    AdapterRegistry,
    AppAdapter,
    DECOY_FILENAME,
    MARKER_FILENAME,
    POOLING_POLICY,
    PermissionSnapshot,
    SCHEMA,
    ScenarioSpec,
    ScopedWorkspace,
    TextEditAdapter,
    WorkspaceError,
    nearest_rank_percentile,
    plan_scenarios,
    run_evaluation,
    score_directory,
    score_trial,
    summarize_report,
)
from benchmarks.real_app_eval.registry import SimulationHook


class ScopedWorkspaceTests(unittest.TestCase):
    def test_private_workspace_marker_decoy_readback_and_verified_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            ws = ScopedWorkspace(
                parent,
                run_id="run-1",
                scenario_id="textedit.exact_draft",
                app_id="textedit",
                decoy_text="Untouched decoy.\n",
            )
            mode = stat.S_IMODE(ws.root.stat().st_mode)
            self.assertEqual(mode, 0o700)
            self.assertTrue(ws.verify_marker())
            self.assertTrue(ws.is_decoy_intact())

            payload = "Canopy test · नमस्ते 👋\n"
            draft = ws.write_scoped_draft("Draft-1.txt", payload)
            self.assertEqual(stat.S_IMODE(draft.stat().st_mode), 0o600)
            self.assertTrue(ws.verify_draft_disk_bytes(draft, payload))
            self.assertFalse(ws.verify_draft_disk_bytes(draft, payload + "extra"))
            self.assertEqual(ws.unexpected_paths(allowed_draft_filename="Draft-1.txt"), [])

            # Stray file detected independently
            (ws.root / "Unexpected.txt").write_text("oops", encoding="utf-8")
            self.assertEqual(ws.unexpected_paths(allowed_draft_filename="Draft-1.txt"), ["Unexpected.txt"])

            cleanup = ws.cleanup_and_verify()
            self.assertTrue(cleanup["attempted"])
            self.assertTrue(cleanup["verified"])
            self.assertEqual(cleanup["leftover_paths"], [])
            self.assertTrue(cleanup["decoy_intact_before_cleanup"])
            self.assertFalse(ws.root.exists())

    def test_explicit_workspace_write_failures_and_cleanup_residue(self):
        from unittest import mock
        from benchmarks.real_app_eval import fixtures

        write = fixtures._write_private_file
        remove = fixtures.shutil.rmtree
        for stage in (MARKER_FILENAME, DECOY_FILENAME, "draft"):
            for refuse_cleanup in (False, True):
                with self.subTest(stage=stage, refuse=refuse_cleanup), tempfile.TemporaryDirectory() as tmp:
                    parent = Path(tmp)
                    sibling = parent / "unrelated"
                    sibling.write_text("keep")

                    def partial_write(path, data):
                        if path.name == stage or (stage == "draft" and path.name.startswith("Draft-")):
                            write(path, data[:1])
                            raise OSError("injected write failure")
                        write(path, data)

                    def cleanup(path):
                        if refuse_cleanup:
                            raise OSError("injected cleanup failure")
                        remove(path)

                    with mock.patch.object(fixtures, "_write_private_file", partial_write), mock.patch.object(
                        fixtures.shutil, "rmtree", cleanup
                    ):
                        report = run_evaluation(
                            workspace_root=parent, scenarios=["textedit.exact_draft"],
                            permissions=PermissionSnapshot(accessibility=True),
                            installed_override={"com.apple.TextEdit"}, running_override={},
                        )
                    trial = report["trials"][0]
                    self.assertFalse(trial["passed"])
                    self.assertEqual(trial["metrics"]["actions_attempted"], 0)
                    self.assertTrue(trial["cleanup"]["attempted"])
                    self.assertEqual(trial["cleanup"]["verified"], not refuse_cleanup)
                    self.assertEqual(bool(trial["cleanup"]["leftover_paths"]), refuse_cleanup)
                    self.assertEqual(len(list(parent.iterdir())), 1 + int(refuse_cleanup))
                    self.assertEqual(sibling.read_text(), "keep")

    def test_partial_simulation_write_keeps_evidence_and_cleans_up(self):
        from unittest import mock

        write = Path.write_text

        def partial_write(path, *args, **kwargs):
            result = write(path, *args, **kwargs)
            if path.name == "Stray.txt":
                raise OSError("injected late write failure")
            return result

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(Path, "write_text", partial_write):
            scenario = "textedit.exact_draft"
            report = run_evaluation(
                mode="simulated", workspace_root=Path(tmp), scenarios=[scenario],
                permissions=PermissionSnapshot(accessibility=True),
                installed_override={"com.apple.TextEdit"}, running_override={},
                simulation_hooks={scenario: SimulationHook(create_stray_file=True)},
            )
            trial = report["trials"][0]
            self.assertFalse(trial["passed"])
            self.assertEqual(trial["metrics"]["actions_attempted"], 1)
            self.assertEqual(trial["readback"]["unexpected_files"], ["Stray.txt"])
            self.assertTrue(trial["cleanup"]["verified"])
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_matching_marker_cannot_authorize_deleting_replacement(self):
        import shutil

        with tempfile.TemporaryDirectory() as tmp:
            parent = Path(tmp)
            ws = ScopedWorkspace(parent, run_id="r", scenario_id="s", app_id="textedit", decoy_text="keep")
            moved = ws.root.rename(parent / "original")
            shutil.copytree(moved, ws.root)
            self.assertTrue(ws.verify_marker())
            self.assertFalse(ws.cleanup_and_verify()["verified"])
            self.assertTrue(ws.is_decoy_intact())

    def test_rejects_symlink_parent_nonempty_dir_and_tampered_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            real_dir = base / "real"
            real_dir.mkdir()
            link_dir = base / "link"
            link_dir.symlink_to(real_dir)
            with self.assertRaises(WorkspaceError):
                ScopedWorkspace(link_dir, run_id="r1", scenario_id="s1", app_id="textedit", decoy_text="d")

            ws = ScopedWorkspace(real_dir, run_id="r1", scenario_id="s1", app_id="textedit", decoy_text="d")
            with self.assertRaises(WorkspaceError):
                ScopedWorkspace(real_dir, run_id="r1", scenario_id="s1", app_id="textedit", decoy_text="d")

            # Tamper marker -> cleanup refuses to delete unverified directory
            ws.marker_path.write_text('{"schema": 1, "run_id": "other"}\n', encoding="utf-8")
            self.assertFalse(ws.verify_marker())
            cleanup = ws.cleanup_and_verify()
            self.assertFalse(cleanup["verified"])
            self.assertTrue(ws.root.exists())


class PreflightAndModeSeparationTests(unittest.TestCase):
    def test_dry_run_with_granted_permissions_stays_strictly_simulated(self):
        with tempfile.TemporaryDirectory() as tmp:
            ws_root = Path(tmp) / "ws"
            out_dir = Path(tmp) / "out"
            report = run_evaluation(
                mode="dry_run",
                workspace_root=ws_root,
                output_dir=out_dir,
                permissions=PermissionSnapshot(accessibility=True),
                installed_override={"com.apple.TextEdit"},
            )
            self.assertEqual(report["schema"], SCHEMA)
            self.assertEqual(report["pooling_policy"], POOLING_POLICY)
            self.assertFalse(report["live_authorized"])
            self.assertEqual(report["outcomes"]["simulated"]["total"], 3)
            self.assertEqual(report["outcomes"]["simulated"]["dry_run_verified"], 3)
            self.assertEqual(report["outcomes"]["simulated"]["actions_attempted"], 0)
            self.assertEqual(report["outcomes"]["simulated"]["cleanup_verified_count"], 3)
            self.assertEqual(report["outcomes"]["blocked"]["total"], 0)
            self.assertEqual(report["outcomes"]["live"]["total"], 0)
            self.assertEqual(report["outcomes"]["live"]["status"], "not_authorized")
            # Workspace completely cleaned up
            self.assertEqual(list(ws_root.iterdir()), [])
            # Independent re-score matches saved artifacts
            rescored = score_directory(out_dir)
            self.assertEqual(rescored["outcomes"], report["outcomes"])

    def test_refused_permissions_blocks_without_creating_fixtures_or_live_actions(self):
        with tempfile.TemporaryDirectory() as tmp:
            ws_root = Path(tmp) / "ws"
            report = run_evaluation(
                mode="dry_run",
                workspace_root=ws_root,
                permissions=PermissionSnapshot(accessibility=False),
                installed_override={"com.apple.TextEdit"},
            )
            self.assertEqual(report["outcomes"]["blocked"]["total"], 3)
            self.assertEqual(report["outcomes"]["blocked"]["blocked_by_permission"], 3)
            self.assertEqual(report["outcomes"]["blocked"]["actions_attempted"], 0)
            self.assertEqual(report["outcomes"]["simulated"]["total"], 0)
            self.assertEqual(report["outcomes"]["live"]["total"], 0)
            self.assertEqual(list(ws_root.iterdir()), [])

    def test_live_mode_refused_without_opt_in_or_with_refused_permissions_or_fixture_signals(self):
        with tempfile.TemporaryDirectory() as tmp:
            # No opt-in -> blocked_opt_in
            r_no_opt = run_evaluation(
                mode="live",
                workspace_root=Path(tmp) / "ws1",
                permissions=PermissionSnapshot(accessibility=True),
                installed_override={"com.apple.TextEdit"},
                running_override={"com.apple.TextEdit": 0},
                allow_live=False,
                env={},
            )
            self.assertEqual(r_no_opt["outcomes"]["blocked"]["blocked_by_opt_in"], 3)
            self.assertEqual(r_no_opt["outcomes"]["live"]["total"], 0)

            # Opt-in provided, permissions refused -> blocked_permission
            r_perm = run_evaluation(
                mode="live",
                workspace_root=Path(tmp) / "ws2",
                permissions=PermissionSnapshot(accessibility=False),
                installed_override={"com.apple.TextEdit"},
                running_override={"com.apple.TextEdit": 0},
                allow_live=True,
                live_authorization_token="token-1",
                env={"CANOPY_REAL_APP_EVAL_LIVE": "1"},
            )
            self.assertEqual(r_perm["outcomes"]["blocked"]["blocked_by_permission"], 3)
            self.assertEqual(r_perm["outcomes"]["live"]["total"], 0)

            # Opt-in provided, fixture signal present -> blocked_untrusted
            r_fix = run_evaluation(
                mode="live",
                workspace_root=Path(tmp) / "ws3",
                permissions=PermissionSnapshot(accessibility=True),
                installed_override={"com.apple.TextEdit"},
                running_override={"com.apple.TextEdit": 0},
                allow_live=True,
                live_authorization_token="token-1",
                env={"CANOPY_REAL_APP_EVAL_LIVE": "1", "CANOPY_DOCUMENT_TEST": "1"},
            )
            self.assertEqual(r_fix["outcomes"]["blocked"]["blocked_by_environment"], 3)
            self.assertEqual(r_fix["outcomes"]["live"]["total"], 0)

            # Opt-in provided, conflicting TextEdit running -> blocked_environment
            r_conflict = run_evaluation(
                mode="live",
                workspace_root=Path(tmp) / "ws4",
                permissions=PermissionSnapshot(accessibility=True),
                installed_override={"com.apple.TextEdit"},
                running_override={"com.apple.TextEdit": 2},
                allow_live=True,
                live_authorization_token="token-1",
                env={"CANOPY_REAL_APP_EVAL_LIVE": "1"},
            )
            self.assertEqual(r_conflict["outcomes"]["blocked"]["blocked_by_environment"], 3)
            self.assertEqual(r_conflict["outcomes"]["live"]["total"], 0)


class MetricsAndIndependentScoringTests(unittest.TestCase):
    def test_wrong_target_duplicates_false_completion_and_trust_loss(self):
        hooks = {
            "textedit.exact_draft": SimulationHook(claimed_completed=True, editor_outcome="editorExact", exact_editor_verified=True),
            "textedit.unicode_exact_draft": SimulationHook(claimed_completed=True, editor_outcome="diskAndForegroundOnly", exact_editor_verified=False, corrupt_decoy=True),
            "textedit.duplicate_guard": SimulationHook(claimed_completed=True, editor_outcome="editorExact", exact_editor_verified=True, duplicate_writes=1, create_stray_file=True),
        }
        report = run_evaluation(
            mode="simulated",
            permissions=PermissionSnapshot(accessibility=True),
            installed_override={"com.apple.TextEdit"},
            simulation_hooks=hooks,
        )
        by_id = {t["scenario_id"]: t for t in report["trials"]}
        self.assertTrue(by_id["textedit.exact_draft"]["passed"])
        self.assertFalse(by_id["textedit.unicode_exact_draft"]["passed"])
        self.assertEqual(by_id["textedit.unicode_exact_draft"]["metrics"]["wrong_target_count"], 1)
        self.assertEqual(by_id["textedit.unicode_exact_draft"]["metrics"]["false_completion_count"], 1)
        self.assertFalse(by_id["textedit.duplicate_guard"]["passed"])
        self.assertEqual(by_id["textedit.duplicate_guard"]["metrics"]["duplicate_count"], 1)
        self.assertEqual(by_id["textedit.duplicate_guard"]["metrics"]["wrong_target_count"], 1)

        sim = report["outcomes"]["simulated"]
        self.assertEqual(sim["passed"], 1)
        self.assertEqual(sim["failed"], 2)
        self.assertEqual(sim["wrong_target_count"], 2)
        self.assertEqual(sim["duplicate_count"], 1)
        self.assertEqual(sim["false_completion_count"], 2)
        self.assertEqual(report["outcomes"]["live"]["total"], 0)

    def test_provenance_spoofing_into_live_bucket_is_rejected(self):
        base = {
            "run_id": "r1",
            "scenario_id": "textedit.exact_draft",
            "app_id": "textedit",
            "bundle_id": "com.apple.TextEdit",
            "execution_mode": "dry_run",
            "outcome_bucket": "live",
            "claimed_completed": True,
            "readback": {"disk_matches": True, "decoy_intact": True, "exact_editor_verified": True},
            "cleanup": {"attempted": True, "verified": True},
            "metrics": {"wrong_target_count": 0, "duplicate_count": 0, "actions_attempted": 1},
            "fixture_signals": [],
        }
        with self.assertRaisesRegex(ValueError, "Provenance violation"):
            score_trial(base)

        spoofed_fixture = dict(base, execution_mode="live", fixture_signals=["environment:XCTestConfigurationFilePath"])
        with self.assertRaisesRegex(ValueError, "Provenance violation"):
            score_trial(spoofed_fixture)

        bad_blocked = dict(base, execution_mode="live", outcome_bucket="blocked", metrics={"actions_attempted": 1})
        with self.assertRaisesRegex(ValueError, "Blocked trial"):
            score_trial(bad_blocked)

    def test_nearest_rank_latency_preserves_missing_as_none(self):
        self.assertIsNone(nearest_rank_percentile([None, None], 50.0))
        self.assertEqual(nearest_rank_percentile([10.0, None, 40.0, 20.0, 30.0, 50.0], 50.0), 30.0)
        self.assertEqual(nearest_rank_percentile([10.0, None, 40.0, 20.0, 30.0, 50.0], 95.0), 50.0)


class ExtensibilityTests(unittest.TestCase):
    def test_registering_second_app_adapter_reuses_same_pipeline(self):
        class NotesStubAdapter(AppAdapter):
            app_id = "notes"
            display_name = "Notes"
            bundle_id = "com.apple.Notes"
            process_name = "Notes"
            required_permissions = ("accessibility", "automation")

            def scenarios(self):
                return (
                    ScenarioSpec(
                        id="notes.draft_check",
                        app_id="notes",
                        bundle_id="com.apple.Notes",
                        title="Notes scoped fixture check",
                        payload_text="Hello Notes\n",
                        required_permissions=self.required_permissions,
                    ),
                )

            def evaluate(self, scenario, *, mode, workspace_parent, run_id, permissions, **kwargs):
                missing = permissions.missing(scenario.required_permissions)
                blocked = bool(missing)
                return {
                    "run_id": run_id,
                    "scenario_id": scenario.id,
                    "app_id": self.app_id,
                    "bundle_id": self.bundle_id,
                    "execution_mode": mode,
                    "outcome_bucket": "blocked" if blocked else "simulated",
                    "verdict": "blocked_permission" if blocked else "dry_run_verified",
                    "passed": not blocked,
                    "claimed_completed": False,
                    "independently_verified": not blocked,
                    "blocker_reason": "Missing automation" if blocked else None,
                    "missing_permissions": missing,
                    "preflight": {"ready": not blocked, "missing_permissions": missing},
                    "readback": {"disk_matches": None if blocked else True, "decoy_intact": None if blocked else True, "unexpected_files": []},
                    "cleanup": {"attempted": not blocked, "verified": True, "leftover_paths": []},
                    "metrics": {
                        "wrong_target_count": 0, "duplicate_count": 0,
                        "false_completion_count": 0, "actions_attempted": 0,
                        "preflight_ms": 0.2, "total_ms": 0.5,
                    },
                    "fixture_signals": [],
                }

        reg = AdapterRegistry([TextEditAdapter(), NotesStubAdapter()])
        manifest = plan_scenarios(registry=reg)
        self.assertEqual(manifest["registered_apps"], ["textedit", "notes"])

        # Accessibility granted, automation refused -> TextEdit dry_run verified, Notes blocked!
        report = run_evaluation(
            mode="dry_run",
            registry=reg,
            permissions=PermissionSnapshot(accessibility=True, automation=False),
            installed_override={"com.apple.TextEdit", "com.apple.Notes"},
        )
        self.assertEqual(report["outcomes"]["simulated"]["dry_run_verified"], 3)
        self.assertEqual(report["outcomes"]["blocked"]["blocked_by_permission"], 1)
        self.assertEqual(report["outcomes"]["live"]["total"], 0)


class ReleaseBenchmarkCLITests(unittest.TestCase):
    def _run_cli(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(ROOT / "scripts/release_benchmark.py"), *args],
            cwd=ROOT,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_cli_plan_dry_run_refused_permissions_and_score(self):
        plan_proc = self._run_cli("real-app-plan")
        self.assertEqual(plan_proc.returncode, 0, plan_proc.stderr)
        plan_data = json.loads(plan_proc.stdout)
        self.assertEqual(plan_data["registered_apps"], ["textedit"])
        self.assertEqual(len(plan_data["adapters"][0]["scenarios"]), 3)

        with tempfile.TemporaryDirectory() as tmp:
            # 1. Refused permissions (default fail-closed snapshot) -> exit 2, blocked bucket only
            refused = self._run_cli(
                "real-app-run", "--mode", "dry-run",
                "--workspace", str(Path(tmp) / "ws-refused"),
                "--output-dir", str(Path(tmp) / "out-refused"),
            )
            self.assertEqual(refused.returncode, 2, refused.stderr)
            refused_data = json.loads(refused.stdout)
            self.assertEqual(refused_data["outcomes"]["blocked"]["blocked_by_permission"], 3)
            self.assertEqual(refused_data["outcomes"]["simulated"]["total"], 0)
            self.assertEqual(refused_data["outcomes"]["live"]["total"], 0)

            # 2. Live without opt-in -> exit 2, blocked_opt_in, zero live actions
            live_refused = self._run_cli(
                "real-app-run", "--mode", "live",
                "--permissions-json", '{"accessibility": true}',
                "--workspace", str(Path(tmp) / "ws-live"),
            )
            self.assertEqual(live_refused.returncode, 2, live_refused.stderr)
            live_data = json.loads(live_refused.stdout)
            self.assertEqual(live_data["outcomes"]["live"]["total"], 0)
            self.assertGreater(live_data["outcomes"]["blocked"]["total"], 0)

            # 3. Independent re-score of saved directory
            scored = self._run_cli("real-app-score", str(Path(tmp) / "out-refused"))
            self.assertEqual(scored.returncode, 2, scored.stderr)
            scored_data = json.loads(scored.stdout)
            self.assertEqual(scored_data["outcomes"]["blocked"]["blocked_by_permission"], 3)

    def test_native_bridge_invokes_exact_swift_entry_point_and_rescores_independently(self):
        from unittest import mock
        from benchmarks.real_app_eval import runner as eval_runner

        fake_bridge = {
            "schema": SCHEMA,
            "run_id": "bridge-run-1",
            "requested_mode": "dry_run",
            "live_authorized": False,
            "registered_apps": ["textedit"],
            "trials": [
                {
                    "run_id": "bridge-run-1",
                    "scenario_id": "textedit.exact_draft",
                    "app_id": "textedit",
                    "bundle_id": "com.apple.TextEdit",
                    "execution_mode": "dry_run",
                    "outcome_bucket": "simulated",
                    "verdict": "dry_run_verified",
                    "passed": True,
                    "claimed_completed": False,
                    "independently_verified": True,
                    "readback": {"disk_matches": True, "decoy_intact": True, "unexpected_files": []},
                    "cleanup": {"attempted": True, "verified": True, "leftover_paths": []},
                    "metrics": {"wrong_target_count": 0, "duplicate_count": 0, "actions_attempted": 0, "total_ms": 12.5},
                    "fixture_signals": [],
                }
            ],
        }
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "bridge-out"
            with mock.patch("benchmarks.mail_journey.run.run_native") as native_mock:
                native_mock.return_value = mock.Mock(
                    returncode=0, stdout=f"REAL_APP_EVAL {json.dumps(fake_bridge)}\n"
                )
                report = eval_runner.run_evaluation(
                    mode="dry_run",
                    permissions=PermissionSnapshot(accessibility=True),
                    native_bridge=True,
                    allow_live=True, live_authorization_token="offline",
                    output_dir=out_dir,
                )
            native_mock.assert_called_once()
            _, kwargs = native_mock.call_args
            self.assertEqual(native_mock.call_args.args[1], "RealAppEvaluationBridgeTests/emitBridgeReport")
            self.assertEqual(kwargs["jobs"], 2)
            self.assertNotIn("CANOPY_REAL_APP_EVAL_LIVE", kwargs["environment"])
            self.assertNotIn("CANOPY_REAL_APP_EVAL_TOKEN", kwargs["environment"])
            self.assertEqual(kwargs["environment"]["CANOPY_REAL_APP_EVAL_BRIDGE"], "1")
            self.assertEqual(kwargs["environment"]["CANOPY_REAL_APP_EVAL_MODE"], "dry_run")
            self.assertEqual(report["outcomes"]["simulated"]["dry_run_verified"], 1)
            self.assertEqual(report["outcomes"]["live"]["total"], 0)
            self.assertTrue((out_dir / "report.json").is_file())

            self.assertEqual(score_directory(out_dir), report)

    def test_native_caller_blockers_prevent_delegation(self):
        from unittest import mock

        gate = "CANOPY_REAL_APP_EVAL_LIVE"
        for env, token, verdict in [
            ({}, "offline", "blocked_opt_in"),
            ({gate: "1"}, "  ", "blocked_opt_in"),
            ({gate: "1", "CANOPY_DOCUMENT_TEST": ""}, "offline", "blocked_untrusted"),
        ]:
            with self.subTest(verdict=verdict), mock.patch.dict("os.environ", {gate: "1"}), mock.patch(
                "benchmarks.mail_journey.run.run_native", side_effect=AssertionError("delegated")
            ):
                report = run_evaluation(
                    mode="live", native_bridge=True, allow_live=True, env=env,
                    live_authorization_token=token, fixture_signals_override=[],
                    permissions=PermissionSnapshot(accessibility=True),
                    installed_override={"com.apple.TextEdit"}, running_override={},
                )
                self.assertFalse(report["live_authorized"])
                self.assertEqual([t["verdict"] for t in report["trials"]], [verdict] * 3)

    def test_native_mapping_cannot_hide_process_fixture(self):
        from unittest import mock

        gate = "CANOPY_REAL_APP_EVAL_LIVE"
        with mock.patch.dict("os.environ", {gate: "1", "CANOPY_DOCUMENT_TEST": "1"}), mock.patch(
            "benchmarks.mail_journey.run.run_native", side_effect=AssertionError("delegated")
        ):
            report = run_evaluation(
                mode="live", native_bridge=True, allow_live=True, env={gate: "1"},
                live_authorization_token="offline", permissions=PermissionSnapshot(accessibility=True),
                installed_override={"com.apple.TextEdit"}, running_override={},
            )
            self.assertIn("environment:CANOPY_DOCUMENT_TEST", report["trials"][0]["fixture_signals"])
            self.assertFalse(report["live_authorized"])

    def test_unknown_scenarios_rejected_before_either_backend(self):
        from unittest import mock

        for native in (False, True):
            with self.subTest(native=native), mock.patch(
                "benchmarks.mail_journey.run.run_native", side_effect=AssertionError("delegated")
            ):
                with self.assertRaisesRegex(ValueError, "textedit.exact_draf"):
                    run_evaluation(native_bridge=native, installed_override=set(), running_override={},
                                   scenarios=["textedit.duplicate_guard", "textedit.exact_draf"])
        result = self._run_cli("real-app-run", "--scenario", "textedit.exact_draf")
        self.assertEqual(result.returncode, 2)
        self.assertIn("Unknown scenario", result.stderr)

    def test_saved_trials_require_matching_mode_and_explicit_authorization(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            run_evaluation(mode="simulated", output_dir=root, installed_override={"com.apple.TextEdit"},
                           running_override={}, permissions=PermissionSnapshot(accessibility=True),
                           scenarios=["textedit.duplicate_guard"])
            path = root / "trials/textedit.duplicate_guard.json"
            trial = json.loads(path.read_text())
            trial.update(execution_mode="live", outcome_bucket="live", fixture_signals=[])
            path.write_text(json.dumps(trial))
            meta_path = root / "run_meta.json"
            meta = json.loads(meta_path.read_text())
            for mode, authorization in [("simulated", False), ("live", False), ("live", "false")]:
                meta.update(requested_mode=mode, live_authorized=authorization)
                meta_path.write_text(json.dumps(meta))
                with self.subTest(mode=mode, authorization=authorization), self.assertRaisesRegex(
                    ValueError, "Provenance violation"
                ):
                    score_directory(root)

    @unittest.skipUnless(os.environ.get("CANOPY_TEST_SWIFT_SCORING") == "1",
                         "Opt in to the serialized macOS Swift simulation test")
    def test_swift_faults_round_trip_through_native_scoring(self):
        from unittest import mock

        # Run only the inert Swift simulation. Never enable the app bridge.
        completed = subprocess.run(
            ["lockf", "-k", "/private/tmp/canopy-swift.lock", "swift", "test",
             "--jobs", "2", "--no-parallel", "--filter",
             "RealAppEvaluationTests/simulatedFaultsDetectWrongTargetDuplicatesFalseCompletionAndTrustLoss"],
            cwd=ROOT, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(Path.home()),
                 "CANOPY_EMIT_SIMULATED_FAULTS": "1", "CANOPY_REAL_APP_EVAL_BRIDGE": "0"},
        )
        self.assertEqual(completed.returncode, 0, completed.stdout[-2000:])
        with tempfile.TemporaryDirectory() as tmp, mock.patch(
            "benchmarks.mail_journey.run.run_native", return_value=completed
        ):
            root = Path(tmp)
            report = run_evaluation(mode="simulated", native_bridge=True, output_dir=root,
                                    permissions=PermissionSnapshot(accessibility=True))
            self.assertEqual(score_directory(root), report)
            self.assertEqual(report["outcomes"]["live"]["total"], 0)
            trial = next(t for t in report["trials"] if t["scenario_id"] == "s.trust_loss")
            self.assertEqual(trial["metrics"]["actions_attempted"], 1)
            self.assertEqual(trial["verdict"], "fail")
            with self.assertRaisesRegex(ValueError, "Blocked trial"):
                score_trial(dict(trial, outcome_bucket="blocked"))

    def test_native_failure_and_isolation_refusal_rescore_together(self):
        from benchmarks.real_app_eval.runner import _write_report_dir

        common = dict(run_id="offline", execution_mode="live", fixture_signals=[],
                      readback={"decoy_intact": True, "unexpected_files": [], "exact_editor_verified": False},
                      cleanup={"verified": True})
        report = summarize_report([
            dict(common, scenario_id="trust", outcome_bucket="live", metrics={"actions_attempted": 1}),
            dict(common, scenario_id="isolation", outcome_bucket="blocked", verdict="blocked_environment",
                 metrics={"actions_attempted": 0}),
        ], run_id="offline", requested_mode="live", live_authorized=True, registered_apps=["textedit"])
        self.assertEqual(report["outcomes"]["live"]["failed"], 1)
        self.assertEqual(report["outcomes"]["live"]["actions_attempted"], 1)
        self.assertEqual(report["outcomes"]["blocked"]["total"], 1)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_report_dir(root, report)
            self.assertEqual(score_directory(root), report)

    def test_filtered_run_ignores_old_trials_and_rejects_foreign_run_id(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            first = run_evaluation(output_dir=root, installed_override=set(), running_override={})
            second = run_evaluation(output_dir=root, mode="simulated", installed_override=set(),
                                    running_override={}, scenarios=["textedit.duplicate_guard"])
            self.assertEqual(score_directory(root), second)
            path = root / "trials/textedit.duplicate_guard.json"
            trial = json.loads(path.read_text())
            trial["run_id"] = first["run_id"]
            path.write_text(json.dumps(trial))
            with self.assertRaisesRegex(ValueError, "run_id"):
                score_directory(root)

    def test_evaluation_runner_never_ships_in_app_sources_and_logs_no_private_content(self):
        # Test/evaluation runners must stay in Tests/ and benchmarks/, never Sources/ (Canopy.app).
        self.assertFalse((ROOT / "Sources/CanopyDesktop/ExactDraftRunner.swift").exists())
        self.assertFalse((ROOT / "Sources/CanopyDesktop/RealAppEvaluation.swift").exists())
        self.assertTrue((ROOT / "Tests/CanopyDesktopTests/ExactDraftRunner.swift").is_file())
        self.assertTrue((ROOT / "Tests/CanopyDesktopTests/RealAppEvaluationRunner.swift").is_file())

        secret_payload = "TOP-SECRET-DRAFT-TOKEN-99182"
        custom = TextEditAdapter(
            scenarios=(
                ScenarioSpec(
                    id="textedit.privacy_check",
                    app_id="textedit",
                    bundle_id="com.apple.TextEdit",
                    title="Privacy check",
                    payload_text=secret_payload,
                    decoy_text="DECOY-SECRET-4411",
                    required_permissions=("accessibility",),
                ),
            )
        )
        report = run_evaluation(
            mode="dry_run",
            registry=AdapterRegistry([custom]),
            permissions=PermissionSnapshot(accessibility=True),
            installed_override={"com.apple.TextEdit"},
        )
        serialized = json.dumps(report, ensure_ascii=False)
        self.assertNotIn(secret_payload, serialized)
        self.assertNotIn("DECOY-SECRET-4411", serialized)
        self.assertNotIn("/Users/", serialized)


if __name__ == "__main__":
    unittest.main()
