"""Deterministic offline tests for cli.py doctor readiness and scripts/bundle.sh --verify-only."""

from __future__ import annotations

import io
import json
import os
import plistlib
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import unittest
import urllib.request
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "brain" / "src"))

from canopy_brain import cli  # noqa: E402

BUNDLE_SCRIPT = REPO_ROOT / "scripts" / "bundle.sh"
NOTICES = REPO_ROOT / "Resources" / "ThirdPartyNotices.txt"


def _make_executable(path: Path, content: str = "#!/bin/sh\necho ok\n") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _write_plist(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as fh:
        plistlib.dump(data, fh)


def _make_synthetic_repo(root: Path, *, with_venv: bool = True, venv_version: str = "3.11.13", include_cli: bool = True) -> None:
    (root / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
    (root / "Resources").mkdir(parents=True, exist_ok=True)
    (root / "Resources" / "CanopyIcon.png").write_bytes(b"\x89PNG\r\n\x1a\n")
    (root / "Resources" / "hindi.gbnf").write_text("root ::= \"ok\"\n", encoding="utf-8")
    shutil.copyfile(NOTICES, root / "Resources" / NOTICES.name)
    pkg = root / "brain" / "src" / "canopy_brain"
    pkg.mkdir(parents=True, exist_ok=True)
    (pkg / "__init__.py").write_text("__version__ = '2.0.0'\n", encoding="utf-8")
    if include_cli:
        (pkg / "cli.py").write_text("# cli\n", encoding="utf-8")
    (root / "brain" / "pyproject.toml").write_text("[project]\nname = 'canopy-brain'\n", encoding="utf-8")
    if with_venv:
        _make_executable(
            root / ".venv" / "bin" / "python3",
            f"#!/bin/sh\necho '{venv_version}'\n",
        )


def _make_synthetic_bundle(
    bundle_dir: Path,
    name: str,
    *,
    bundle_id: str | None = None,
    usage_overrides: dict[str, str | None] | None = None,
    include_whisper_bin: bool = False,
    include_whisper_model: bool = False,
    include_whisper_license: bool = False,
    sign: bool = True,
) -> Path:
    bundle = bundle_dir / f"{name}.app"
    _make_executable(bundle / "Contents" / "MacOS" / name)
    plist_data: dict[str, str] = {
        "CFBundleExecutable": name,
        "CFBundleIdentifier": bundle_id if bundle_id is not None else f"dev.canopy.{name}",
        "CFBundleName": name,
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "0.1",
        "LSMinimumSystemVersion": "14.0",
        "NSPrincipalClass": "NSApplication",
    }
    if name == "Canopy":
        res = bundle / "Contents" / "Resources"
        res.mkdir(parents=True, exist_ok=True)
        (res / "Canopy.icns").write_bytes(b"icns")
        (res / "hindi.gbnf").write_text("root ::= \"ok\"\n", encoding="utf-8")
        shutil.copyfile(NOTICES, res / NOTICES.name)
        plist_data["CFBundleIconFile"] = "Canopy.icns"
        plist_data["NSScreenCaptureUsageDescription"] = "Capture a selected window."
        plist_data["NSCameraUsageDescription"] = "Hand pose game."
        plist_data["NSMicrophoneUsageDescription"] = "Record voice commands."
        plist_data["NSSpeechRecognitionUsageDescription"] = "Transcribe commands."
        if usage_overrides:
            for key, val in usage_overrides.items():
                if val is None:
                    plist_data.pop(key, None)
                else:
                    plist_data[key] = val
        if include_whisper_bin:
            _make_executable(bundle / "Contents" / "MacOS" / "whisper-cli")
        if include_whisper_model:
            (res / "ggml-base.bin").write_bytes(b"model-bytes")
        if include_whisper_license:
            (res / "whisper-license.txt").write_text("MIT\n", encoding="utf-8")

    _write_plist(bundle / "Contents" / "Info.plist", plist_data)
    if sign and shutil.which("codesign"):
        if name == "Canopy" and include_whisper_bin:
            subprocess.run(
                ["codesign", "--force", "--sign", "-", str(bundle / "Contents" / "MacOS" / "whisper-cli")],
                check=True,
                capture_output=True,
            )
        subprocess.run(["codesign", "--force", "--sign", "-", str(bundle)], check=True, capture_output=True)
    return bundle


class TestDoctorReadiness(unittest.TestCase):
    def _no_network_guard(self, *args, **kwargs):
        raise AssertionError("Doctor must not make network calls")

    def test_doctor_reports_offline_readiness_without_network_or_leaking_secrets(self) -> None:
        secret_key = "sk-super-secret-do-not-print"
        secret_token = "tok-" + ("a" * 40)
        with (
            patch.object(socket, "create_connection", side_effect=self._no_network_guard),
            patch.object(urllib.request, "urlopen", side_effect=self._no_network_guard),
        ):
            report = cli.collect_doctor_report(
                host="127.0.0.1",
                port=8765,
                environ={"OPENAI_API_KEY": secret_key, "CANOPY_OWNER_TOKEN": secret_token},
                python_version=(3, 11, 13),
                python_executable="/tmp/.venv/bin/python3",
                in_virtualenv=True,
                module_probe=lambda name: {"httpx": "0.28.1", "websockets": "14.1", "pytest": None}[name],
                signing_probe=lambda _: {
                    "available": True,
                    "verified": True,
                    "class": "developer-id",
                    "identity": "Developer ID Application: Test Org (TEAM123)",
                    "team_id": "TEAM123",
                },
            )
        self.assertFalse(report["network_calls_made"])
        self.assertFalse(report["credentials_accessed"])
        self.assertNotEqual(report["status"], "blocked")
        self.assertTrue(report["provider_keys_present"]["openai"])
        self.assertFalse(report["provider_keys_present"]["anthropic"])
        rendered = cli._format_doctor_report(report)
        serialized = json.dumps(report)
        self.assertNotIn(secret_key, rendered)
        self.assertNotIn(secret_key, serialized)
        self.assertNotIn(secret_token, rendered)
        self.assertNotIn(secret_token, serialized)
        self.assertIn("API Keys detected (names only, never values):", rendered)

    def test_doctor_blocks_old_python_missing_deps_and_non_loopback(self) -> None:
        report = cli.collect_doctor_report(
            host="0.0.0.0",
            port=80,
            environ={},
            python_version=(3, 9, 6),
            python_executable="/usr/bin/python3",
            in_virtualenv=False,
            module_probe=lambda _: None,
        )
        self.assertEqual(report["status"], "blocked")
        by_id = {c["id"]: c for c in report["checks"]}
        self.assertEqual(by_id["python_version"]["status"], "blocked")
        self.assertEqual(by_id["python_isolation"]["status"], "warning")
        self.assertEqual(by_id["dependencies"]["status"], "blocked")
        self.assertIn("httpx", by_id["dependencies"]["message"])
        self.assertIn("websockets", by_id["dependencies"]["message"])
        self.assertEqual(by_id["loopback_bind"]["status"], "blocked")
        self.assertIn("127.0.0.1", by_id["loopback_bind"]["remediation"])

    def test_doctor_requires_bundled_third_party_notices(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            app = _make_synthetic_bundle(Path(tmp), "Canopy", sign=False)
            notices = app / "Contents" / "Resources" / NOTICES.name
            self.assertEqual(cli._check_bundle_layout(app), (True, []))
            for scenario in ("missing", "empty", "symlink"):
                with self.subTest(scenario=scenario):
                    notices.unlink(missing_ok=True)
                    if scenario == "empty":
                        notices.touch()
                    elif scenario == "symlink":
                        notices.symlink_to(NOTICES)
                    ok, issues = cli._check_bundle_layout(app)
                    self.assertFalse(ok)
                    self.assertIn("missing Contents/Resources/ThirdPartyNotices.txt", issues)

    def test_doctor_signing_and_bundle_layout_caveats(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bundle_dir = Path(tmp)
            model_only = _make_synthetic_bundle(
                bundle_dir / "model-only",
                "Canopy",
                include_whisper_bin=False,
                include_whisper_model=True,
                sign=False,
            )
            adhoc = cli.collect_doctor_report(
                app_bundle=model_only,
                python_version=(3, 12, 0),
                in_virtualenv=True,
                module_probe=lambda name: "1.0.0" if name in ("httpx", "websockets") else None,
                signing_probe=lambda _: {"available": True, "verified": True, "class": "ad-hoc", "identity": "ad-hoc (-)"},
            )
            by_id = {c["id"]: c for c in adhoc["checks"]}
            self.assertEqual(by_id["bundle_layout"]["status"], "blocked")
            self.assertIn("whisper", by_id["bundle_layout"]["message"])
            self.assertEqual(by_id["packaging_signing"]["status"], "warning")
            self.assertIn("TCC", by_id["packaging_signing"]["message"])

            invalid = cli.collect_doctor_report(
                app_bundle=model_only,
                python_version=(3, 12, 0),
                in_virtualenv=True,
                module_probe=lambda name: "1.0.0" if name in ("httpx", "websockets") else None,
                signing_probe=lambda _: {"available": True, "verified": False, "class": "unsigned-or-invalid"},
            )
            invalid_by_id = {c["id"]: c for c in invalid["checks"]}
            self.assertEqual(invalid_by_id["packaging_signing"]["status"], "blocked")

            helper_only = _make_synthetic_bundle(
                bundle_dir / "helper-only",
                "Canopy",
                include_whisper_bin=True,
                include_whisper_model=False,
                sign=False,
            )
            ok, issues = cli._check_bundle_layout(helper_only)
            self.assertTrue(ok, issues)

            legacy_pair = _make_synthetic_bundle(
                bundle_dir / "legacy-pair",
                "Canopy",
                include_whisper_bin=True,
                include_whisper_model=True,
                sign=False,
            )
            ok, issues = cli._check_bundle_layout(legacy_pair)
            self.assertTrue(ok, issues)

            # Reject unsafe/partial files: non-executable helper, empty model, symlink helper.
            nonexec = _make_synthetic_bundle(
                bundle_dir / "nonexec",
                "Canopy",
                include_whisper_bin=True,
                include_whisper_model=False,
                sign=False,
            )
            (nonexec / "Contents" / "MacOS" / "whisper-cli").chmod(0o644)
            ok, issues = cli._check_bundle_layout(nonexec)
            self.assertFalse(ok)
            self.assertTrue(any("not executable" in i for i in issues), issues)

            empty_model = _make_synthetic_bundle(
                bundle_dir / "empty-model",
                "Canopy",
                include_whisper_bin=True,
                include_whisper_model=True,
                sign=False,
            )
            (empty_model / "Contents" / "Resources" / "ggml-base.bin").write_bytes(b"")
            ok, issues = cli._check_bundle_layout(empty_model)
            self.assertFalse(ok)
            self.assertTrue(any("empty" in i for i in issues), issues)

            symlink_helper = _make_synthetic_bundle(
                bundle_dir / "symlink-helper",
                "Canopy",
                include_whisper_bin=False,
                include_whisper_model=False,
                sign=False,
            )
            target = bundle_dir / "outside-whisper-cli"
            _make_executable(target)
            (symlink_helper / "Contents" / "MacOS" / "whisper-cli").symlink_to(target)
            ok, issues = cli._check_bundle_layout(symlink_helper)
            self.assertFalse(ok)
            self.assertTrue(any("unsafe" in i for i in issues), issues)

    def test_doctor_cli_json_exit_codes(self) -> None:
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = cli.main(["doctor", "--json", "--host", "127.0.0.1", "--port", "8765"])
        self.assertEqual(rc, 0)
        payload = json.loads(buf.getvalue())
        self.assertFalse(payload["network_calls_made"])
        self.assertFalse(payload["credentials_accessed"])

        buf_bad = io.StringIO()
        with redirect_stdout(buf_bad):
            rc_bad = cli.main(["doctor", "--json", "--host", "0.0.0.0"])
        self.assertEqual(rc_bad, 1)
        payload_bad = json.loads(buf_bad.getvalue())
        self.assertEqual(payload_bad["status"], "blocked")


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("codesign"), "macOS codesign required")
class TestBundleVerifyOnly(unittest.TestCase):
    def _run_bundle(self, args: list[str], env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        run_env = os.environ.copy()
        run_env.pop("CANOPY_SIGN_IDENTITY", None)
        if env:
            run_env.update(env)
        return subprocess.run(
            ["/bin/bash", str(BUNDLE_SCRIPT), *args],
            env=run_env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_dry_run_distinguishes_adhoc_and_developer_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _make_synthetic_repo(repo, with_venv=False)

            res_adhoc = self._run_bundle(["--dry-run", "--json", "--repo-root", str(repo)])
            self.assertEqual(res_adhoc.returncode, 0, res_adhoc.stdout + res_adhoc.stderr)
            data_adhoc = json.loads(res_adhoc.stdout)
            self.assertEqual(data_adhoc["signing_class"], "ad-hoc")
            checks = {c["id"]: c for c in data_adhoc["checks"]}
            self.assertEqual(checks["signing_identity_planned"]["status"], "warn")
            self.assertIn("TCC", checks["signing_identity_planned"]["message"])
            self.assertEqual(checks["python_runtime"]["status"], "warn")
            self.assertIn("Accessibility", checks["usage_desc_accessibility_tcc"]["message"])

            res_devid = self._run_bundle(
                ["--dry-run", "--json", "--repo-root", str(repo)],
                env={"CANOPY_SIGN_IDENTITY": "Developer ID Application: Example Team (TEAM123456)"},
            )
            self.assertEqual(res_devid.returncode, 0, res_devid.stdout + res_devid.stderr)
            data_devid = json.loads(res_devid.stdout)
            self.assertEqual(data_devid["signing_class"], "developer-id")
            devid_checks = {c["id"]: c for c in data_devid["checks"]}
            self.assertEqual(devid_checks["signing_identity_planned"]["status"], "pass")

    def test_verify_only_passes_on_valid_adhoc_signed_bundles(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            dist = repo / "dist"
            _make_synthetic_repo(repo, with_venv=True, venv_version="3.11.13")
            _make_synthetic_bundle(
                dist,
                "Canopy",
                include_whisper_bin=True,
                include_whisper_model=True,
                include_whisper_license=True,
            )
            _make_synthetic_bundle(dist, "FieldNotes")

            res = self._run_bundle(["--verify-only", "--json", "--repo-root", str(repo), "--bundle-dir", str(dist)])
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            data = json.loads(res.stdout)
            self.assertEqual(data["counts"]["fail"], 0)
            self.assertEqual(data["signing_class"], "ad-hoc")
            checks = {c["id"]: c for c in data["checks"]}
            self.assertEqual(checks["bundle_license_Canopy"]["status"], "pass")
            self.assertEqual(checks["bundle_id_Canopy"]["status"], "pass")
            self.assertEqual(checks["bundle_id_FieldNotes"]["status"], "pass")
            self.assertEqual(checks["bundle_ids_distinct"]["status"], "pass")
            self.assertEqual(checks["usage_desc_NSMicrophoneUsageDescription"]["status"], "pass")
            self.assertEqual(checks["usage_desc_NSScreenCaptureUsageDescription"]["status"], "pass")
            self.assertEqual(checks["usage_desc_NSCameraUsageDescription"]["status"], "pass")
            self.assertEqual(checks["helper_whisper_pair"]["status"], "pass")
            self.assertEqual(checks["codesign_verify_whisper_cli"]["status"], "pass")
            self.assertEqual(checks["python_runtime"]["status"], "pass")
            self.assertEqual(checks["signing_identity_Canopy"]["status"], "warn")
            self.assertIn("TCC", checks["signing_identity_Canopy"]["message"])

    def test_verify_only_rejects_bad_bundle_id_usage_whisper_and_unsigned(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            dist = repo / "dist"
            _make_synthetic_repo(repo, with_venv=True, venv_version="3.9.6", include_cli=False)
            _make_synthetic_bundle(
                dist,
                "Canopy",
                bundle_id="com.wrong.id",
                usage_overrides={
                    "NSMicrophoneUsageDescription": "   ",
                    "NSScreenCaptureUsageDescription": None,
                },
                include_whisper_bin=False,
                include_whisper_model=True,
                sign=False,
            )
            _make_synthetic_bundle(dist, "FieldNotes", sign=True)

            res = self._run_bundle(["--verify-only", "--json", "--repo-root", str(repo), "--bundle-dir", str(dist)])
            self.assertEqual(res.returncode, 1)
            data = json.loads(res.stdout)
            checks = {c["id"]: c for c in data["checks"]}
            self.assertEqual(checks["bundle_id_Canopy"]["status"], "fail")
            self.assertEqual(checks["usage_desc_NSMicrophoneUsageDescription"]["status"], "fail")
            self.assertEqual(checks["usage_desc_NSScreenCaptureUsageDescription"]["status"], "fail")
            self.assertEqual(checks["helper_whisper_pair"]["status"], "fail")
            self.assertEqual(checks["codesign_verify_Canopy"]["status"], "fail")
            self.assertEqual(checks["python_brain_layout"]["status"], "fail")
            self.assertEqual(checks["python_runtime"]["status"], "fail")

    def test_verify_only_missing_bundles_and_require_python(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            _make_synthetic_repo(repo, with_venv=False)
            res = self._run_bundle(
                ["--verify-only", "--require-python", "--json", "--repo-root", str(repo), "--bundle-dir", str(repo / "dist")]
            )
            self.assertEqual(res.returncode, 1)
            checks = {c["id"]: c for c in json.loads(res.stdout)["checks"]}
            self.assertEqual(checks["bundle_exists_Canopy"]["status"], "fail")
            self.assertEqual(checks["bundle_exists_FieldNotes"]["status"], "fail")
            self.assertEqual(checks["python_runtime"]["status"], "fail")


if __name__ == "__main__":
    unittest.main()
