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
        for name in (
            "CANOPY_LOCAL_DEV_IDENTITY",
            "CANOPY_LOCAL_DEV_IDENTITIES_FILE",
            "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR",
            "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT",
            "CANOPY_SIGN_IDENTITY",
            "MAKELEVEL",
            "MAKEFLAGS",
            "MFLAGS",
        ):
            merged.pop(name, None)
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

    def write_executable(self, name: str, content: str) -> Path:
        path = self.tmp / name
        path.write_text(content, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        return path

    def write_enumerator(self, names: list[str], code: int = 0) -> Path:
        listing = self.tmp / f"listing-{code}-{len(names)}.txt"
        lines = [
            f'  {index}) {"A" * 40} "{name}"' for index, name in enumerate(names, start=1)
        ]
        lines.append(f"     {len(names)} valid identities found\n")
        listing.write_text("\n".join(lines), encoding="utf-8")
        args_path = self.tmp / "enum-args"
        return self.write_executable(
            f"enumerator-{code}-{len(names)}.sh",
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$@\" > {args_path}\n"
            f"cat {listing}\n"
            f"exit {code}\n",
        )

    def write_bundle_stub(self, code: int = 0) -> tuple[Path, Path]:
        log = self.tmp / "bundle-log"
        script = self.write_executable(
            f"bundle-stub-{code}.sh",
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$CANOPY_SIGN_IDENTITY\" >> {log}\n"
            "printf 'built\\n'\n"
            f"exit {code}\n",
        )
        return script, log

    def run_make(self, target: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        if self.make_bin is None:
            self.fail("make is required to check the local development targets")
        merged = os.environ.copy()
        merged["PATH"] = self.stub_path
        for name in (
            "CANOPY_LOCAL_DEV_IDENTITY",
            "CANOPY_LOCAL_DEV_IDENTITIES_FILE",
            "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR",
            "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT",
            "CANOPY_SIGN_IDENTITY",
        ):
            merged.pop(name, None)
        merged["MAKELEVEL"] = "2"
        merged["MAKEFLAGS"] = "w"
        merged["MFLAGS"] = "-w"
        if env:
            merged.update(env)
        return subprocess.run(
            [self.make_bin, "-j", "1", "--no-print-directory", target],
            cwd=REPO_ROOT,
            env=merged,
            text=True,
            capture_output=True,
            check=False,
        )

    def test_production_bundle_default_stays_separate(self) -> None:
        bundle = BUNDLE_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('SIGN_IDENTITY="${CANOPY_SIGN_IDENTITY:--}"', bundle)
        makefile = MAKEFILE.read_text(encoding="utf-8")
        app_lines = [line for line in makefile.splitlines() if line.startswith("app:")]
        self.assertEqual(app_lines, ["app: brain"])
        self.assertNotIn("$(CANOPY_LOCAL_DEV_IDENTITY)", makefile)
        self.assertNotIn("$(CANOPY_LOCAL_DEV_IDENTITIES_FILE)", makefile)
        self.assertNotIn("$(CANOPY_SIGN_IDENTITY)", makefile)
        recipe = makefile.split("local-dev-sign:", 1)[1]
        self.assertNotIn("bundle.sh", recipe)
        self.assertNotIn("codesign", recipe)
        script = SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("os.system", script)
        self.assertNotIn("shell=True", script)
        self.assertIn('["security", "find-identity", "-p", "codesigning", "-v"]', script)
        import importlib.util

        spec = importlib.util.spec_from_file_location("local_dev_identity", SCRIPT)
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertEqual(module.default_bundle_script(), BUNDLE_SCRIPT)
        self.assertEqual(module.DEFAULT_ENUMERATOR, ["security", "find-identity", "-p", "codesigning", "-v"])

    def test_make_plan_succeeds_and_missing_values_fail(self) -> None:
        quoted = 'Local "QA" `uname`'
        catalog = self.write_catalog(quoted + "\n")
        dist = REPO_ROOT / "dist"
        dist_existed = dist.exists()
        missing = self.run_make("local-dev-sign")
        self.assertEqual(missing.returncode, 2, missing.stderr)
        self.assertIn("CANOPY_LOCAL_DEV_IDENTITY is required", missing.stderr)
        self.assertEqual(missing.stdout, "")
        self.assertNotIn("Entering directory", missing.stdout)
        planned = self.run_make(
            "local-dev-sign",
            {
                "CANOPY_LOCAL_DEV_IDENTITY": quoted,
                "CANOPY_LOCAL_DEV_IDENTITIES_FILE": str(catalog),
            },
        )
        self.assertEqual(planned.returncode, 0, planned.stderr)
        self.assertNotIn("Entering directory", planned.stdout)
        self.assertNotIn("Leaving directory", planned.stdout)
        payload = json.loads(planned.stdout)
        self.assertEqual(payload["identity"], quoted)
        self.assertNotIn("Darwin", payload["identity"])
        self.assertIs(payload["executed"], False)
        self.assertIs(payload["tcc_persistence_promised"], False)
        self.assertFalse(dist.exists()) if not dist_existed else self.assertTrue(dist.exists())
        self.assert_tools_unused()

    def test_plan_does_not_enumerate(self) -> None:
        enumerator = self.write_enumerator([IDENTITY])
        catalog = self.write_catalog(f"{IDENTITY}\n")
        result = self.run_plan(
            ["--plan", "--identity", IDENTITY, "--catalog", str(catalog)],
            env={"CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(enumerator)},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.tmp / "enum-args").exists())
        self.assert_tools_unused()

    def test_build_uses_one_verified_identity_and_the_bundle_path(self) -> None:
        enumerator = self.write_enumerator([IDENTITY])
        bundle, log = self.write_bundle_stub()
        catalog = self.write_catalog(f"{IDENTITY}\n")
        result = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITIES_FILE": str(catalog),
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(enumerator),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
                "CANOPY_SIGN_IDENTITY": "-",
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("local dev identity verified", result.stderr)
        self.assertEqual(result.stdout, "built\n")
        self.assertEqual(log.read_text(encoding="utf-8"), IDENTITY + "\n")
        self.assertEqual(
            (self.tmp / "enum-args").read_text(encoding="utf-8").splitlines(),
            ["find-identity", "-p", "codesigning", "-v"],
        )
        self.assert_tools_unused()

    def test_pin_scopes_listing_and_signer_to_one_existing_keychain(self) -> None:
        keychain = self.tmp / "fixture with spaces"
        keychain.touch()
        source = BUNDLE_SCRIPT.read_text()
        sign = source[source.index("sign_path() {"):source.index("run_verification() {")]
        stub = self.write_executable(
            "bundle-fixture", "#!/bin/bash\nset -eu\n"
            '[[ "$1" == --local-keychain && $# == 2 ]]\n'
            'LOCAL_KEYCHAIN="$2"\nSIGN_IDENTITY="$CANOPY_SIGN_IDENTITY"\n'
            'codesign() { printf "%s\\n" "$@"; }\n' + sign + 'sign_path "Test App"\n',
        )
        result = self.run_plan(
            ["--build", "--identity", IDENTITY, "--keychain", str(keychain), "--fingerprint", "a" * 40],
            {"CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(self.write_enumerator([IDENTITY])),
             "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(stub)},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.tmp / "enum-args").read_text().splitlines(),
                         ["find-identity", "-p", "codesigning", "-v", str(keychain)])
        self.assertEqual(result.stdout.splitlines(), ["--force", "--keychain", str(keychain),
                                                      "--sign", "A" * 40, "Test App"])
        self.assert_tools_unused()

    def test_pin_failures_never_start_the_bundle(self) -> None:
        keychain = self.tmp / "fixture"
        keychain.touch()
        link = self.tmp / "link"
        link.symlink_to(keychain)
        bundle, log = self.write_bundle_stub()
        pin = ["--fingerprint", "A" * 40]
        chain = ["--keychain", str(keychain)]
        for names, flags in [
            ([IDENTITY], pin), ([IDENTITY], chain), ([IDENTITY], chain + ["--fingerprint", "AA"]),
            ([IDENTITY], chain + ["--fingerprint", "B" * 40]), ([IDENTITY], pin + ["--keychain", str(link)]),
            (["Other"], chain + pin), ([IDENTITY, "Other"], chain + pin), ([IDENTITY, IDENTITY], chain + pin),
        ]:
            with self.subTest(names=names, flags=flags):
                result = self.run_plan(
                    ["--build", "--identity", IDENTITY, *flags],
                    {"CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(self.write_enumerator(names)),
                     "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle)},
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(log.exists())
        self.assert_tools_unused()

    def test_build_fails_closed_without_running_the_bundle(self) -> None:
        bundle, log = self.write_bundle_stub()
        missing_enum = self.write_enumerator(["Other Local Dev"])
        missing = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(missing_enum),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
            },
        )
        self.assertEqual(missing.returncode, 4, missing.stderr)
        prefix_enum = self.write_enumerator([IDENTITY, f"{IDENTITY} Team"])
        prefix = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(prefix_enum),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
            },
        )
        self.assertEqual(prefix.returncode, 3, prefix.stderr)
        self.assertNotIn("Team", prefix.stderr)
        listed = self.write_enumerator([IDENTITY])
        catalog = self.write_catalog("Other Local Dev\n")
        disagree = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITIES_FILE": str(catalog),
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(listed),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
            },
        )
        self.assertEqual(disagree.returncode, 4, disagree.stderr)
        failed_enum = self.write_enumerator([IDENTITY], code=9)
        failed = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(failed_enum),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
            },
        )
        self.assertEqual(failed.returncode, 6, failed.stderr)
        rejected = self.run_plan(
            ["--build", "--identity", "-"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(listed),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
            },
        )
        self.assertEqual(rejected.returncode, 5, rejected.stderr)
        self.assertFalse(log.exists())
        self.assert_tools_unused()

    def test_relative_overrides_stay_in_the_working_directory(self) -> None:
        decoys = self.tmp / "decoys"
        decoys.mkdir()
        decoy_marker = self.tmp / "decoy-marker"
        for name in ("enum-stub", "bundle-stub"):
            decoy = decoys / name
            decoy.write_text(
                "#!/bin/sh\n"
                f"printf '%s\\n' {name} >> {decoy_marker}\n"
                "exit 99\n",
                encoding="utf-8",
            )
            decoy.chmod(decoy.stat().st_mode | stat.S_IXUSR)
        listing = self.tmp / "relative-listing.txt"
        listing.write_text(
            f'  1) {"A" * 40} "{IDENTITY}"\n     1 valid identities found\n',
            encoding="utf-8",
        )
        invoked = self.tmp / "relative-invoked"
        enumerator = self.write_executable(
            "enum-stub",
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$0\" > {invoked}\n"
            f"cat {listing}\n"
            "exit 0\n",
        )
        bundle, log = self.write_bundle_stub()
        relative_bundle = self.tmp / "bundle-stub"
        relative_bundle.write_text(bundle.read_text(encoding="utf-8"), encoding="utf-8")
        relative_bundle.chmod(relative_bundle.stat().st_mode | stat.S_IXUSR)
        self.assertEqual(enumerator, self.tmp / "enum-stub")
        path = os.pathsep.join((str(decoys), "/bin", "/usr/bin"))
        self.assertNotIn(str(self.tmp), path.split(os.pathsep))
        result = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": "./enum-stub",
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": "./bundle-stub",
                "PATH": path,
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(log.read_text(encoding="utf-8"), IDENTITY + "\n")
        recorded = Path(invoked.read_text(encoding="utf-8").strip())
        self.assertTrue(recorded.is_absolute())
        self.assertEqual(recorded.resolve(), (self.tmp / "enum-stub").resolve())
        self.assertNotEqual(recorded.resolve(), (decoys / "enum-stub").resolve())
        self.assertFalse(decoy_marker.exists())
        self.assert_tools_unused()

    def test_invalid_override_does_not_fall_back(self) -> None:
        bundle, log = self.write_bundle_stub()
        missing_program = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(self.tmp / "missing-enum"),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
            },
        )
        self.assertEqual(missing_program.returncode, 6, missing_program.stderr)
        enumerator = self.write_enumerator([IDENTITY])
        linked = self.tmp / "linked-bundle"
        linked.symlink_to(bundle)
        indirect = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(enumerator),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(linked),
            },
        )
        self.assertEqual(indirect.returncode, 6, indirect.stderr)
        self.assertFalse(log.exists())
        self.assert_tools_unused()

    def test_bundle_failure_is_not_retried(self) -> None:
        enumerator = self.write_enumerator([IDENTITY])
        bundle, log = self.write_bundle_stub(code=7)
        result = self.run_plan(
            ["--build"],
            env={
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(enumerator),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
                "CANOPY_SIGN_IDENTITY": "-",
            },
        )
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertEqual(log.read_text(encoding="utf-8"), IDENTITY + "\n")
        self.assert_tools_unused()

    def test_make_local_app_build_uses_stubs_only(self) -> None:
        enumerator = self.write_enumerator([IDENTITY])
        bundle, log = self.write_bundle_stub()
        dist = REPO_ROOT / "dist"
        dist_existed = dist.exists()
        result = self.run_make(
            "local-dev-app",
            {
                "CANOPY_LOCAL_DEV_IDENTITY": IDENTITY,
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(enumerator),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "built\n")
        self.assertNotIn("Entering directory", result.stdout)
        self.assertEqual(log.read_text(encoding="utf-8"), IDENTITY + "\n")
        self.assertFalse(dist.exists()) if not dist_existed else self.assertTrue(dist.exists())
        blocked = self.run_make(
            "local-dev-app",
            {
                "CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR": str(enumerator),
                "CANOPY_LOCAL_DEV_BUNDLE_SCRIPT": str(bundle),
            },
        )
        self.assertEqual(blocked.returncode, 2, blocked.stderr)
        self.assertEqual(log.read_text(encoding="utf-8"), IDENTITY + "\n")
        self.assert_tools_unused()


if __name__ == "__main__":
    unittest.main()
