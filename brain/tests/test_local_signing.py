"""The local signing identity, using temporary keychains only. Never the user's own."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "local-signing.py"
WRAPPER = ROOT / "scripts" / "local-dev-identity.py"
NAME = "Canopy Local Dev"
SHA = "A" * 40


def load():
    spec = importlib.util.spec_from_file_location("local_signing", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def user_state() -> tuple[str, ...]:
    """What a local identity must never change."""
    commands = (["list-keychains", "-d", "user"], ["default-keychain"], ["login-keychain"], ["dump-trust-settings"],
                ["find-identity", "-p", "codesigning"], ["find-certificate", "-a", "-Z"])
    return tuple(subprocess.run(["/usr/bin/security", *command], capture_output=True, text=True, check=False).stdout
                 for command in commands)


class Temporary(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tmp = Path(folder.name).resolve()
        self.keychain = self.tmp / "signing.keychain-db"
        self.state = self.tmp / "state"
        self.password = self.state / "signing-keychain.password"
        self.fingerprint = self.state / "signing-identity.sha1"
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("CANOPY_")} | {
            "CANOPY_SIGNING_KEYCHAIN": str(self.keychain), "CANOPY_SIGNING_STATE_DIR": str(self.state)}

    def tool(self, name: str, body: str) -> Path:
        path = self.tmp / name
        path.write_text("#!/bin/sh\n" + body, encoding="utf-8")
        path.chmod(0o755)
        return path

    def run_script(self, script: Path, *args: str, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run([str(script), *args] if script.suffix == ".sh" else [sys.executable, str(script), *args],
                              env=self.env | env, capture_output=True, text=True, check=False)


@unittest.skipUnless(sys.platform == "darwin", "needs macOS keychains")
class RealKeychainTests(Temporary):
    def make(self) -> str:
        done = self.run_script(SCRIPT, "create")
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def sign(self, name: str, content: bytes) -> Path:
        path = self.tmp / name
        path.write_bytes(content)
        path.chmod(0o755)
        subprocess.run(["/usr/bin/codesign", "--force", "--keychain", str(self.keychain), "--sign",
                        self.fingerprint.read_text().strip(), "--identifier", "dev.canopy.test", str(path)],
                       check=True, capture_output=True, timeout=30)
        return path

    def requirement(self, path: Path) -> str:
        done = subprocess.run(["/usr/bin/codesign", "-d", "-r-", str(path)], capture_output=True, text=True, check=True)
        return done.stdout.strip()

    def test_create_reuses_one_identity_and_changes_nothing_else(self) -> None:
        before = user_state()
        sha = self.make()
        self.assertRegex(sha, r"\A[0-9A-F]{40}\Z")
        for path in (self.password, self.fingerprint):
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.make(), sha)
        subprocess.run(["/usr/bin/security", "lock-keychain", str(self.keychain)], check=True)
        status = self.run_script(SCRIPT, "status")
        self.assertEqual((status.returncode, status.stdout.strip()), (0, sha))
        self.assertEqual(user_state(), before)

    def test_requirement_names_the_certificate_and_survives_a_new_build(self) -> None:
        sha = self.make()
        first = self.sign("first", Path("/usr/bin/true").read_bytes())
        second = self.sign("second", Path("/usr/bin/false").read_bytes())
        self.assertEqual(self.requirement(first), self.requirement(second))
        self.assertIn(f'identifier "dev.canopy.test" and certificate leaf = H"{sha.lower()}"', self.requirement(first))
        self.assertNotIn("cdhash", self.requirement(first))

    def test_incomplete_changed_or_exposed_identity_is_never_replaced(self) -> None:
        self.make()
        originals = {path: path.read_bytes() for path in (self.password, self.fingerprint)}
        keychain = self.keychain.read_bytes()

        def refused() -> None:
            for command in ("create", "status", "build"):
                done = self.run_script(SCRIPT, command)
                self.assertEqual(done.returncode, 1, command)
                self.assertNotIn(originals[self.password].decode().strip(), done.stdout + done.stderr)
            self.assertTrue(self.keychain.exists())

        for path, content in originals.items():
            path.unlink()
            refused()
            self.assertFalse(path.exists())
            path.write_bytes(content)
            path.chmod(0o644)
            refused()
            path.chmod(0o600)
        self.fingerprint.write_text(SHA + "\n")
        refused()
        self.fingerprint.write_bytes(originals[self.fingerprint])
        self.keychain.unlink()
        self.assertEqual(self.run_script(SCRIPT, "create").returncode, 1)
        self.assertFalse(self.keychain.exists())
        self.keychain.write_bytes(keychain)
        self.assertEqual(self.run_script(SCRIPT, "status").returncode, 0)

    def test_interrupted_creation_leaves_nothing_behind(self) -> None:
        before = user_state()
        for watched, number in ((self.password, signal.SIGTERM), (self.password, signal.SIGHUP),
                                (self.keychain, signal.SIGINT), (self.keychain, signal.SIGTERM)):
            child = subprocess.Popen([sys.executable, str(SCRIPT), "create"], env=self.env, stderr=subprocess.PIPE)
            deadline = time.monotonic() + 20
            while not watched.exists() and child.poll() is None and time.monotonic() < deadline:
                time.sleep(0.001)
            child.send_signal(number)
            _, error = child.communicate(timeout=60)
            self.assertEqual(child.returncode, 1, error)
            self.assertFalse(self.keychain.exists() or self.password.exists() or self.fingerprint.exists())
        self.assertEqual(user_state(), before)

    def test_build_uses_the_recorded_certificate_and_release_paths_refuse_it(self) -> None:
        sha = self.make()
        log = self.tmp / "log"
        stub = self.tool("bundle-stub", f'printf "%s\\n" "$CANOPY_SIGN_IDENTITY" "$CANOPY_SIGN_KEYCHAIN" > "{log}"\n')
        done = self.run_script(SCRIPT, "build", CANOPY_LOCAL_DEV_BUNDLE_SCRIPT=str(stub))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(log.read_text().splitlines(), [sha, str(self.keychain)])

        folder = self.tmp / "apps"
        for name in ("Canopy", "FieldNotes"):
            contents = folder / f"{name}.app" / "Contents"
            (contents / "MacOS").mkdir(parents=True)
            (contents / "MacOS" / name).write_bytes(Path("/usr/bin/true").read_bytes())
            (contents / "MacOS" / name).chmod(0o755)
            (contents / "Info.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                f"<key>CFBundleExecutable</key><string>{name}</string>"
                f"<key>CFBundleIdentifier</key><string>dev.canopy.{name}</string></dict></plist>")
            if name == "Canopy":
                python = contents / "Resources" / "python" / "bin" / "python3"
                python.parent.mkdir(parents=True)
                python.write_text("#!/bin/sh\nexit 0\n")
                python.chmod(0o755)
                for file in ("runtime-manifest.json", "SHA256SUMS"):
                    (contents / "Resources" / file).write_text("{}\n")
            subprocess.run(["/usr/bin/codesign", "--force", "--keychain", str(self.keychain), "--sign", sha,
                            str(contents.parent)], check=True, capture_output=True, timeout=30)

        def verdict(*extra: str) -> dict:
            report = self.run_script(ROOT / "scripts" / "bundle.sh", "--verify-only", "--json", "--metadata-only",
                                     "--bundle-dir", str(folder), *extra)
            data = json.loads(report.stdout)
            self.assertEqual(data["signing_classes"]["Canopy"], "canopy-local")
            return {check["id"]: check["status"] for check in data["checks"]}

        self.assertEqual(verdict()["signing_identity_Canopy"], "warn")
        self.assertEqual(verdict("--check-notary")["signing_identity_Canopy"], "fail")
        def image(mode: str, output: str, *extra: str) -> subprocess.CompletedProcess[str]:
            return self.run_script(ROOT / "scripts" / "dmg.sh", "--mode", mode, "--bundle-dir", str(folder),
                                   "--output", str(self.tmp / output), *extra)

        runs = [(mode, output, *extra) for mode, output in (("release", "Canopy.dmg"), ("ad-hoc", "Canopy-adhoc.dmg"))
                for extra in ((), ("--dry-run",))]
        with ThreadPoolExecutor(len(runs)) as pool:
            for arguments, done in zip(runs, pool.map(lambda run: image(*run), runs)):
                self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
                self.assertIn("Signing mode mismatch for Canopy", done.stdout)
                self.assertFalse((self.tmp / arguments[1]).exists())


class GuardTests(Temporary):
    def test_bundle_refuses_a_release_check_or_a_loose_identity_before_building(self) -> None:
        swift = self.tool("swift", f'touch "{self.tmp}/built"\nexit 9\n')
        self.keychain.touch()
        path = f"{swift.parent}{os.pathsep}{os.environ['PATH']}"
        for identity, keychain, extra in ((SHA, self.keychain, ("--check-notary",)), (NAME, self.keychain, ()),
                                          ("-", self.keychain, ()), (SHA, self.tmp / "absent", ())):
            done = self.run_script(ROOT / "scripts" / "bundle.sh", "--bundle-dir", str(self.tmp / "out"), *extra,
                                   PATH=path, CANOPY_SIGN_IDENTITY=identity, CANOPY_SIGN_KEYCHAIN=str(keychain))
            self.assertEqual(done.returncode, 2, done.stderr)
        self.assertFalse((self.tmp / "built").exists())

    def test_wrapper_accepts_only_the_recorded_untrusted_identity(self) -> None:
        self.keychain.touch()
        log = self.tmp / "log"
        bundle = self.tool("bundle-stub", f'echo "$CANOPY_SIGN_IDENTITY" >> "{log}"\n')
        good = f'  1) {SHA} "{NAME}" (CSSMERR_TP_NOT_TRUSTED)'

        def build(*identities: str, sha: str = SHA, keychain: str | None = None, name: str = NAME) -> int:
            listing = "\n".join(["", "Policy: Code Signing", "  Matching identities", *identities,
                                 f"     {len(identities)} identities found", "", "  Valid identities only",
                                 "     0 valid identities found"])
            tool = self.tool("list-stub", f"cat <<'X'\n{listing}\nX\n")
            log.unlink(missing_ok=True)
            code = self.run_script(WRAPPER, "--build", "--identity", name, "--fingerprint", sha, "--keychain",
                                   keychain or str(self.keychain), CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR=str(tool),
                                   CANOPY_LOCAL_DEV_BUNDLE_SCRIPT=str(bundle)).returncode
            self.assertEqual(log.exists(), code == 0)
            return code

        self.assertEqual(build(good), 0)
        self.assertEqual(log.read_text(), SHA + "\n")
        self.assertEqual(build(), 4)
        self.assertEqual(build(good, good.replace("1)", "2)")), 3)
        self.assertEqual(build(good, f'  2) {"B" * 40} "Other"'), 3)
        self.assertEqual(build(good, sha="B" * 40), 4)
        self.assertEqual(build(good.replace(NAME, NAME + " 2")), 4)
        self.assertEqual(build(good.replace("NOT_TRUSTED", "CERT_EXPIRED")), 5)
        self.assertEqual(build("  unexpected output"), 6)
        self.assertEqual(build(good, sha=SHA.lower()), 6)
        self.assertEqual(build(good, keychain="relative"), 6)
        self.assertEqual(build(good, name="-"), 5)
        for extra in (("--build", "--keychain", str(self.keychain)), ("--build", "--fingerprint", SHA),
                      ("--plan", "--keychain", str(self.keychain), "--fingerprint", SHA)):
            self.assertEqual(self.run_script(WRAPPER, "--identity", NAME, *extra).returncode, 2)

    def test_plain_wrapper_build_drops_an_inherited_keychain(self) -> None:
        log = self.tmp / "log"
        bundle = self.tool("bundle-stub", f'echo "$CANOPY_SIGN_IDENTITY:$CANOPY_SIGN_KEYCHAIN" > "{log}"\n')
        tool = self.tool("list-stub", f"echo '  1) {SHA} \"Mine\"'\n")
        done = self.run_script(WRAPPER, "--build", "--identity", "Mine", CANOPY_SIGN_KEYCHAIN="/x",
                               CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR=str(tool), CANOPY_LOCAL_DEV_BUNDLE_SCRIPT=str(bundle))
        self.assertEqual((done.returncode, log.read_text()), (0, "Mine:\n"))

    def test_build_never_creates_an_identity(self) -> None:
        done = self.run_script(SCRIPT, "build")
        self.assertEqual(done.returncode, 1)
        self.assertIn("create", done.stderr)
        self.assertFalse(self.keychain.exists() or self.state.exists())

    def test_search_list_is_restored_exactly_on_every_exit(self) -> None:
        module = load()
        listed = self.tmp / "listed"
        original = ["/Users/x/login.keychain-db", "/Users/x/With Space.keychain-db"]
        module.SECURITY = str(self.tool("security", f"""shift; shift; shift
if [ "$1" = -s ]; then shift; : > "{listed}"; for path; do printf '    "%s"\\n' "$path" >> "{listed}"; done
else cat "{listed}"; fi
"""))
        text = "".join(f'    "{path}"\n' for path in original)
        ours = f'    "{self.keychain}"\n'

        def exits(how, added: str) -> str:
            listed.write_text(text)
            with mock.patch.dict(os.environ, self.env), contextlib.suppress(module.Problem, KeyError):
                with module.search_list_kept(module.Store()):
                    listed.write_text(added)
                    how()
            return listed.read_text()

        def fail() -> None:
            raise KeyError

        handlers = [signal.getsignal(number) for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)]
        interruptions = [lambda number=number: (os.kill(os.getpid(), number), time.sleep(1))
                         for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)]
        for how in (lambda: None, fail, *interruptions):
            self.assertEqual(exits(how, ours + text), text)
        self.assertEqual([signal.getsignal(number) for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)], handlers)
        # A change that is not ours belongs to the user.
        self.assertEqual(exits(lambda: None, '    "/Users/x/new"\n'), '    "/Users/x/new"\n')

    def test_a_possible_prompt_stops_the_run(self) -> None:
        module = load()
        module.PROMPT_TIMEOUT = 0.2
        with self.assertRaisesRegex(module.Problem, "do not approve"):
            module.run([str(self.tool("slow", "exec sleep 5\n"))], "Signing")

    def test_secrets_stay_out_of_arguments_and_trust_is_never_touched(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        for word in ("add-trusted-cert", "trust-settings", "sudo\"", "login.keychain", "delete-keychain"):
            self.assertNotIn(word, source)
        module = load()
        with mock.patch.object(module.subprocess, "run") as spawn, contextlib.redirect_stderr(io.StringIO()):
            spawn.return_value = mock.Mock(returncode=0, stdout="")
            module.security("Unlocking", "unlock-keychain", "-p", "hunter2", "/x")
        self.assertEqual(spawn.call_args.args[0], ["/usr/bin/security", "-i"])
        self.assertIn("hunter2", spawn.call_args.kwargs["input"])


if __name__ == "__main__":
    unittest.main()
