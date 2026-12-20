"""Offline fixtures for the opt-in local development identity plan.

These tests never sign, read a keychain, or build a bundle. Stub executables
record any unexpected signing-tool lookup and must stay unused.
"""

from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "local-dev-identity.py"
MAKEFILE = REPO_ROOT / "Makefile"
BUNDLE_SCRIPT = REPO_ROOT / "scripts" / "bundle.sh"
IDENTITY = "Local Dev: Example"
FALSE_FLAGS = (
    "executed",
    "keychain_accessed",
    "certificate_created",
    "trust_settings_changed",
    "ad_hoc_fallback",
    "production_notary",
    "tcc_permissions_granted",
    "tcc_persistence_promised",
)


class LocalDevSigningTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.marker = self.tmp / "tool-marker"
        stub = self.tmp / "bin"
        stub.mkdir()
        for name in ("codesign", "security"):
            path = stub / name
            path.write_text(
                "#!/bin/sh\n"
                f"echo {name} >> {self.marker}\n"
                "exit 99\n",
                encoding="utf-8",
            )
            path.chmod(path.stat().st_mode | stat.S_IXUSR)
        self.stub_path = str(stub) + os.pathsep + os.environ.get("PATH", "")
        self.make_bin = shutil.which("make")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def write_catalog(self, text: str, name: str = "identities.txt") -> Path:
        path = self.tmp / name
        path.write_text(text, encoding="utf-8")
        return path

    def run_plan(
        self,
        args: list[str],
        env: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        merged = os.environ.copy()
        merged.pop("CANOPY_LOCAL_DEV_IDENTITY", None)
        merged.pop("CANOPY_LOCAL_DEV_IDENTITIES_FILE", None)
        merged["PATH"] = self.stub_path
        if env:
            merged.update(env)
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            cwd=self.tmp,
            env=merged,
            text=True,
            capture_output=True,
            check=False,
        )

    def assert_tools_unused(self) -> None:
        self.assertFalse(self.marker.exists(), self.marker.read_text() if self.marker.exists() else "")

    def test_unique_catalog_line_is_a_plan_only(self) -> None:
        catalog = self.write_catalog(
            "# existing identities supplied by the caller\n"
            "\n"
            f"{IDENTITY}\n"
            "  # indented comment\n"
        )
        result = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        payload = json.loads(result.stdout)
        self.assertEqual(payload["mode"], "plan-only")
        self.assertEqual(payload["identity"], IDENTITY)
        self.assertEqual(payload["catalog_entries"], 1)
        self.assertEqual(payload["sign_arguments"], ["--force", "--sign", IDENTITY])
        for flag in FALSE_FLAGS:
            self.assertIs(payload[flag], False)
        self.assert_tools_unused()

    def test_missing_plan_and_missing_values_fail_usage(self) -> None:
        catalog = self.write_catalog(f"{IDENTITY}\n")
        missing_plan = self.run_plan(["--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(missing_plan.returncode, 2)
        self.assertEqual(missing_plan.stdout, "")
        unknown = self.run_plan(["--plan", "--apply", "--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(unknown.returncode, 2)
        self.assertEqual(unknown.stdout, "")
        missing_identity = self.run_plan(["--plan", "--catalog", str(catalog)])
        self.assertEqual(missing_identity.returncode, 2)
        self.assert_tools_unused()

    def test_flag_and_environment_must_agree(self) -> None:
        catalog = self.write_catalog(f"{IDENTITY}\nOther Local Dev\n")
        result = self.run_plan(
            ["--plan", "--identity", IDENTITY, "--catalog", str(catalog)],
            env={"CANOPY_LOCAL_DEV_IDENTITY": "Other Local Dev"},
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("disagree", result.stderr)
        self.assertNotIn("Other Local Dev", result.stderr)
        self.assertEqual(result.stdout, "")
        self.assert_tools_unused()

    def test_missing_identity_does_not_fall_back(self) -> None:
        catalog = self.write_catalog("Other Local Dev\n-\n")
        result = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(result.returncode, 4)
        self.assertIn("missing", result.stderr)
        self.assertNotIn("Other Local Dev", result.stderr)
        self.assertNotIn("-", result.stdout)
        self.assertEqual(result.stdout, "")
        self.assert_tools_unused()

    def test_duplicate_exact_line_is_ambiguous(self) -> None:
        catalog = self.write_catalog(f"{IDENTITY}\n{IDENTITY}\n")
        result = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(result.returncode, 3)
        self.assertIn("ambiguous", result.stderr)
        self.assertEqual(result.stdout, "")
        self.assert_tools_unused()

    def test_proper_prefix_is_ambiguous_without_echoing_other_lines(self) -> None:
        longer = f"{IDENTITY} Team"
        catalog = self.write_catalog(f"{IDENTITY}\n{longer}\n")
        exact_and_prefix = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(exact_and_prefix.returncode, 3)
        self.assertNotIn("Team", exact_and_prefix.stderr)
        prefix_only = self.run_plan(
            ["--plan", "--identity", "Local Dev:", "--catalog", str(catalog)]
        )
        self.assertEqual(prefix_only.returncode, 3)
        self.assertNotIn(IDENTITY, prefix_only.stderr)
        two_prefixes = self.write_catalog("Local Dev: Alpha\nLocal Dev: Beta\n", name="two.txt")
        either = self.run_plan(["--plan", "--identity", "Local Dev:", "--catalog", str(two_prefixes)])
        self.assertEqual(either.returncode, 3)
        self.assertNotIn("Alpha", either.stderr)
        self.assertNotIn("Beta", either.stderr)
        self.assert_tools_unused()

    def test_trailing_space_is_a_different_identity(self) -> None:
        catalog = self.write_catalog(f"{IDENTITY} \nOther Local Dev\n")
        result = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(result.returncode, 3)
        self.assertNotIn("Other Local Dev", result.stderr)
        other = self.write_catalog("Other Local Dev \n", name="other.txt")
        missing = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(other)])
        self.assertEqual(missing.returncode, 4)
        spaced = self.run_plan(["--plan", "--identity", f"{IDENTITY} ", "--catalog", str(catalog)])
        self.assertEqual(spaced.returncode, 2)
        self.assertEqual(spaced.stdout, "")
        self.assert_tools_unused()

    def test_comments_only_catalog_is_missing(self) -> None:
        catalog = self.write_catalog("# none\n\n  # still a comment\n")
        result = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(result.returncode, 4)
        self.assert_tools_unused()

    def test_ad_hoc_and_developer_id_are_rejected_even_when_listed(self) -> None:
        names = [
            "-",
            "adhoc",
            "Ad-Hoc",
            "AD HOC",
            "Developer ID Application: Example Team",
            "Developer ID Installer: Example Team",
        ]
        catalog = self.write_catalog("\n".join(names) + "\n")
        for name in names:
            result = self.run_plan(["--plan", "--identity", name, "--catalog", str(catalog)])
            self.assertEqual(result.returncode, 5, name)
            self.assertEqual(result.stdout, "")
            self.assertNotIn("Example Team", result.stderr)
        self.assert_tools_unused()

    def test_rejected_identity_does_not_require_a_readable_catalog(self) -> None:
        result = self.run_plan(["--plan", "--identity", "-", "--catalog", str(self.tmp / "absent.txt")])
        self.assertEqual(result.returncode, 5)
        self.assert_tools_unused()

    def test_invalid_catalog_fails_closed(self) -> None:
        missing = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(self.tmp / "absent.txt")])
        self.assertEqual(missing.returncode, 6)
        link = self.tmp / "linked.txt"
        target = self.write_catalog(f"{IDENTITY}\n", name="target.txt")
        link.symlink_to(target)
        linked = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(link)])
        self.assertEqual(linked.returncode, 6)
        oversized = self.tmp / "big.txt"
        oversized.write_bytes(b"A" * ((64 * 1024) + 1))
        large = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(oversized)])
        self.assertEqual(large.returncode, 6)
        nul = self.tmp / "nul.txt"
        nul.write_bytes(b"Local Dev: Example\0\n")
        self.assertEqual(
            self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(nul)]).returncode,
            6,
        )
        bad_utf = self.tmp / "bad.txt"
        bad_utf.write_bytes(b"\xff\n")
        self.assertEqual(
            self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(bad_utf)]).returncode,
            6,
        )
        too_many = self.write_catalog("\n".join(f"Local Dev {index}" for index in range(257)) + "\n")
        self.assertEqual(
            self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(too_many)]).returncode,
            6,
        )
        self.assert_tools_unused()

    def test_crlf_catalog_matches_the_identity(self) -> None:
        catalog = self.tmp / "crlf.txt"
        catalog.write_bytes(f"# note\r\n{IDENTITY}\r\n".encode("utf-8"))
        result = self.run_plan(["--plan", "--identity", IDENTITY, "--catalog", str(catalog)])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["identity"], IDENTITY)
        self.assert_tools_unused()

    def test_sign_identity_env_does_not_change_the_plan(self) -> None:
        catalog = self.write_catalog(f"{IDENTITY}\n")
        result = self.run_plan(
            ["--plan", "--identity", IDENTITY, "--catalog", str(catalog)],
            env={"CANOPY_SIGN_IDENTITY": "-"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout)
        self.assertIs(payload["ad_hoc_fallback"], False)
        self.assertIs(payload["production_notary"], False)
        self.assertEqual(payload["sign_arguments"][-1], IDENTITY)
        self.assert_tools_unused()

    def test_production_bundle_default_stays_separate(self) -> None:
        bundle = BUNDLE_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('SIGN_IDENTITY="${CANOPY_SIGN_IDENTITY:--}"', bundle)
        makefile = MAKEFILE.read_text(encoding="utf-8")
        app_lines = [line for line in makefile.splitlines() if line.startswith("app:")]
        self.assertEqual(app_lines, ["app: brain"])
        recipe = makefile.split("local-dev-sign:", 1)[1]
        self.assertNotIn("bundle.sh", recipe)
        self.assertNotIn("codesign", recipe)
        self.assertNotIn("security", recipe)
        script = SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("subprocess", script)
        self.assertNotIn("os.system", script)
        self.assertNotIn("security", script)

    def test_make_plan_succeeds_and_missing_values_fail(self) -> None:
        if self.make_bin is None:
            self.fail("make is required to check the local-dev-sign target")
        catalog = self.write_catalog(f"{IDENTITY}\n")
        dist = REPO_ROOT / "dist"
        dist_existed = dist.exists()
        env = os.environ.copy()
        env["PATH"] = self.stub_path
        env.pop("CANOPY_LOCAL_DEV_IDENTITY", None)
        env.pop("CANOPY_LOCAL_DEV_IDENTITIES_FILE", None)
        missing = subprocess.run(
            [self.make_bin, "-j", "1", "local-dev-sign"],
            cwd=REPO_ROOT,
            env=env,
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(missing.returncode, 2, missing.stderr)
        self.assertIn("CANOPY_LOCAL_DEV_IDENTITY is required", missing.stderr)
        self.assertEqual(missing.stdout, "")
        planned = subprocess.run(
            [
                self.make_bin,
                "-j",
                "1",
                "local-dev-sign",
                f"CANOPY_LOCAL_DEV_IDENTITY={IDENTITY}",
                f"CANOPY_LOCAL_DEV_IDENTITIES_FILE={catalog}",
            ],
            cwd=REPO_ROOT,
            env=env,
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(planned.returncode, 0, planned.stderr)
        payload = json.loads(planned.stdout)
        self.assertEqual(payload["identity"], IDENTITY)
        self.assertIs(payload["executed"], False)
        self.assertIs(payload["tcc_persistence_promised"], False)
        self.assertFalse(dist.exists()) if not dist_existed else self.assertTrue(dist.exists())
        self.assert_tools_unused()


if __name__ == "__main__":
    unittest.main()
