"""Deterministic offline tests for app-owned readiness.json and combined doctor tooling."""

from __future__ import annotations

import io
import json
import socket
import sys
import tempfile
import unittest
import urllib.request
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "brain" / "src"))

from canopy_brain import doctor_readiness  # noqa: E402


def _healthy_terminal_kwargs(environ: dict[str, str] | None = None) -> dict:
    return {
        "host": "127.0.0.1",
        "port": 8765,
        "environ": environ or {},
        "python_version": (3, 12, 1),
        "python_executable": "/tmp/.venv/bin/python3",
        "in_virtualenv": True,
        "module_probe": lambda name: {"httpx": "0.28.1", "websockets": "14.1", "pytest": None}[name],
        "signing_probe": lambda _: {
            "available": True,
            "verified": True,
            "class": "developer-id",
            "identity": "Developer ID Application: Test Org (TEAM123)",
            "team_id": "TEAM123",
        },
    }


def _sample_readiness(
    updated_at: datetime,
    *,
    permissions: dict[str, bool] | None = None,
    issues: list[str] | None = None,
    shortcut: dict | None = None,
    planner_recipient: str = "demo",
    local_only: bool = False,
    unresolved_effects: int = 0,
    extra: dict | None = None,
) -> dict:
    payload: dict = {
        "schema_version": 1,
        "privacy": "allowlist_only",
        "source": "app",
        "updated_at": updated_at.isoformat().replace("+00:00", "Z"),
        "pid": 12345,
        "bundle_identifier": "dev.canopy.Canopy",
        "app_version": "0.2.0",
        "integration": "canopy_uses_planner",
        "mode": "background",
        "task_state": "idle",
        "connection": "connected",
        "planner_recipient": planner_recipient,
        "planner_fallback_recipient": None,
        "stt_recipient": "local_whisper",
        "microphone_capture": "off",
        "window_capture": "off",
        "app_target": "unknown",
        "permissions": permissions or {
            "accessibility": True,
            "screen_recording": True,
            "microphone": False,
            "input_monitoring": False,
            "camera": False,
        },
        "local_only": local_only,
        "drive_consent": False,
        "shortcut": shortcut or {
            "preferred": "controlSpace",
            "active": "controlSpace",
            "status": "active",
        },
        "unresolved_effects": unresolved_effects,
        "issues": issues or [],
        "excluded": list(doctor_readiness.EXCLUDED_FIELDS),
    }
    if extra:
        payload.update(extra)
    return payload


class TestAppReadinessDoctor(unittest.TestCase):
    def _no_network_guard(self, *args, **kwargs):
        raise AssertionError("Doctor must not make network calls")

    def test_fresh_readiness_with_missing_permission_provider_and_shortcut(self) -> None:
        now = datetime(2026, 12, 20, 15, 30, 0, tzinfo=timezone.utc)
        secret = "sk-live-never-print-007"
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "readiness.json"
            payload = _sample_readiness(
                now - timedelta(seconds=10),
                permissions={
                    "accessibility": False,
                    "screen_recording": False,
                    "microphone": False,
                    "input_monitoring": False,
                    "camera": False,
                },
                planner_recipient="openai",
                local_only=True,
                shortcut={
                    "preferred": "controlSpace",
                    "active": None,
                    "status": "unavailable",
                },
                issues=["accessibility", "planner_key", "planner_route", "shortcut_unavailable"],
                extra={"untrusted_note": f"secret {secret}", "goal": "delete files"},
            )
            path.write_text(json.dumps(payload), encoding="utf-8")

            with (
                patch.object(socket, "create_connection", side_effect=self._no_network_guard),
                patch.object(urllib.request, "urlopen", side_effect=self._no_network_guard),
            ):
                report = doctor_readiness.collect_combined_doctor_report(
                    readiness_path=path,
                    now=now,
                    **_healthy_terminal_kwargs({"OPENAI_API_KEY": secret}),
                )

            self.assertFalse(report["network_calls_made"])
            self.assertFalse(report["credentials_accessed"])
            self.assertEqual(report["app_status"], "warning")
            self.assertFalse(report["app_readiness"]["stale"])

            fix_ids = {f["id"] for f in report["actionable_fixes"]}
            self.assertIn("app_accessibility", fix_ids)
            self.assertIn("app_screen_recording", fix_ids)
            self.assertIn("app_planner_key", fix_ids)
            self.assertIn("app_planner_route", fix_ids)
            self.assertIn("app_shortcut_unavailable", fix_ids)

            rendered = doctor_readiness.format_combined_doctor_report(report)
            serialized = json.dumps(report)
            self.assertIn("Terminal", rendered)
            self.assertIn("System Settings > Privacy & Security > System & App Protection Override", rendered)
            self.assertIn("System Settings > Keyboard > Keyboard Shortcuts > Input Sources", rendered)
            self.assertNotIn(secret, rendered)
            self.assertNotIn(secret, serialized)
            self.assertNotIn("delete files", serialized)
            self.assertNotIn("untrusted_note", serialized)

    def test_stale_app_readiness_is_distinguished_from_terminal_status(self) -> None:
        now = datetime(2026, 12, 20, 15, 30, 0, tzinfo=timezone.utc)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "readiness.json"
            path.write_text(
                json.dumps(_sample_readiness(now - timedelta(minutes=20))),
                encoding="utf-8",
            )
            report = doctor_readiness.collect_combined_doctor_report(
                readiness_path=path,
                stale_after_seconds=300,
                now=now,
                **_healthy_terminal_kwargs(),
            )
            self.assertEqual(report["app_status"], "stale")
            self.assertTrue(report["app_readiness"]["stale"])
            self.assertEqual(report["terminal_status"], "warning")  # no bundle / owner token warnings
            self.assertEqual(report["status"], "warning")
            fix_ids = {f["id"] for f in report["actionable_fixes"]}
            self.assertIn("app_readiness_stale", fix_ids)
            rendered = doctor_readiness.format_combined_doctor_report(report)
            self.assertIn("STALE", rendered)
            self.assertIn("app=STALE", rendered)

    def test_missing_and_invalid_readiness_fail_safely(self) -> None:
        now = datetime(2026, 12, 20, 15, 30, 0, tzinfo=timezone.utc)
        with tempfile.TemporaryDirectory() as tmp:
            missing_path = Path(tmp) / "does-not-exist.json"
            missing = doctor_readiness.load_app_readiness(missing_path, now=now)
            self.assertEqual(missing["status"], "missing")
            self.assertFalse(missing["present"])
            self.assertTrue(missing["stale"])

            corrupt_path = Path(tmp) / "corrupt.json"
            corrupt_path.write_text("{not valid json sk-secret-abc", encoding="utf-8")
            corrupt = doctor_readiness.load_app_readiness(corrupt_path, now=now)
            self.assertEqual(corrupt["status"], "invalid")
            self.assertNotIn("sk-secret-abc", json.dumps(corrupt))

            wrong_schema_path = Path(tmp) / "wrong.json"
            wrong_schema_path.write_text(
                json.dumps({"schema_version": 99, "privacy": "raw", "secret": "sk-bad"}),
                encoding="utf-8",
            )
            wrong = doctor_readiness.load_app_readiness(wrong_schema_path, now=now)
            self.assertEqual(wrong["status"], "invalid")
            self.assertNotIn("sk-bad", json.dumps(wrong))

    def test_unresolved_effects_block_combined_doctor(self) -> None:
        now = datetime(2026, 12, 20, 15, 30, 0, tzinfo=timezone.utc)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "readiness.json"
            path.write_text(
                json.dumps(_sample_readiness(now, unresolved_effects=2, issues=["unresolved_effects"])),
                encoding="utf-8",
            )
            report = doctor_readiness.collect_combined_doctor_report(
                readiness_path=path,
                now=now,
                **_healthy_terminal_kwargs(),
            )
            self.assertEqual(report["app_status"], "blocked")
            self.assertEqual(report["status"], "blocked")
            fix = next(f for f in report["actionable_fixes"] if f["id"] == "unresolved_effects")
            self.assertIn("Do not retry automatically", fix["fix"])

    def test_metadata_filters_reject_secrets_and_unknown_bundle_ids(self) -> None:
        now = datetime(2026, 12, 20, 15, 30, 0, tzinfo=timezone.utc)
        secret = "sk-live-never-print-007"
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "readiness.json"
            payload = _sample_readiness(now)
            payload["app_version"] = secret
            payload["bundle_identifier"] = "evil.example.com"
            path.write_text(json.dumps(payload), encoding="utf-8")

            report = doctor_readiness.collect_combined_doctor_report(
                readiness_path=path,
                now=now,
                **_healthy_terminal_kwargs(),
            )
            rendered = doctor_readiness.format_combined_doctor_report(report)
            serialized = json.dumps(report)
            self.assertEqual(report["app_readiness"]["app_version"], "unknown")
            self.assertEqual(report["app_readiness"]["bundle_identifier"], "unknown")
            self.assertNotIn(secret, rendered)
            self.assertNotIn(secret, serialized)
            self.assertNotIn("evil.example.com", rendered)
            self.assertNotIn("evil.example.com", serialized)

    def test_non_boolean_consent_fields_are_rejected_as_invalid(self) -> None:
        now = datetime(2026, 12, 20, 15, 30, 0, tzinfo=timezone.utc)
        with tempfile.TemporaryDirectory() as tmp:
            for field in ("local_only", "drive_consent"):
                path = Path(tmp) / f"{field}.json"
                payload = _sample_readiness(now)
                payload[field] = "false"
                path.write_text(json.dumps(payload), encoding="utf-8")
                loaded = doctor_readiness.load_app_readiness(path, now=now)
                self.assertEqual(loaded["status"], "invalid", msg=f"{field}='false' must be rejected")
                self.assertEqual(loaded["error"], "readiness_boolean_field_invalid")

    def test_names_only_env_never_reads_secret_values(self) -> None:
        from collections.abc import Iterator, Mapping

        class TrapEnv(Mapping[str, str]):
            def __init__(self, keys: list[str]) -> None:
                self._keys = keys

            def __getitem__(self, key: str) -> str:
                raise AssertionError(f"Must not read env value for {key}")

            def __iter__(self) -> Iterator[str]:
                return iter(self._keys)

            def __len__(self) -> int:
                return len(self._keys)

        now = datetime(2026, 12, 20, 15, 30, 0, tzinfo=timezone.utc)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "readiness.json"
            path.write_text(json.dumps(_sample_readiness(now)), encoding="utf-8")
            kwargs = _healthy_terminal_kwargs()
            kwargs["environ"] = TrapEnv(["OPENAI_API_KEY", "CANOPY_OWNER_TOKEN"])
            report = doctor_readiness.collect_combined_doctor_report(
                readiness_path=path,
                now=now,
                **kwargs,
            )
            self.assertTrue(report["terminal_report"]["provider_keys_present"]["openai"])
            token_check = next(
                c for c in report["terminal_report"]["checks"] if c["id"] == "owner_token"
            )
            self.assertIn("unchecked", token_check["message"])
            self.assertEqual(token_check["status"], "warning")

    def test_cli_json_and_text_exit_codes(self) -> None:
        now = datetime.now(timezone.utc)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "readiness.json"
            path.write_text(json.dumps(_sample_readiness(now)), encoding="utf-8")

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = doctor_readiness.main(["--json", "--readiness-path", str(path)])
            self.assertEqual(rc, 0)
            payload = json.loads(buf.getvalue())
            self.assertFalse(payload["network_calls_made"])
            self.assertFalse(payload["credentials_accessed"])
            self.assertEqual(payload["app_readiness"]["source"], "app")

            buf_bad = io.StringIO()
            with redirect_stdout(buf_bad):
                rc_bad = doctor_readiness.main(["--readiness-path", str(path), "--host", "0.0.0.0"])
            self.assertEqual(rc_bad, 1)
            self.assertIn("Canopy.app's own readiness", buf_bad.getvalue())


if __name__ == "__main__":
    unittest.main()
