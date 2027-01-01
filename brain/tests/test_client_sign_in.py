import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from canopy_brain import client_sign_in as sign_in, subscription

SOURCE = Path(sign_in.__file__).resolve().parents[1]

# Stands in for both companies' commands. Opens no page and knows no account.
FAKE = """#!{python}
import json, os, signal, subprocess, sys, time
from pathlib import Path
home = Path(os.environ["HOME"])
name, args = Path(sys.argv[0]).name, sys.argv[1:]
with (home / "calls").open("a") as log:
    log.write(json.dumps([name, args, sorted(os.environ), os.listdir("."), sys.stdin.read()]) + "\\n")
mode = (home / "mode").read_text() if (home / "mode").exists() else ""
signed = (home / "signed").exists()
if args in (["auth", "login"], ["login", "--oauth"]):
    print("SECRET-LOGIN-OUTPUT", flush=True)
    print("SECRET-LOGIN-OUTPUT", file=sys.stderr, flush=True)
    if mode == "wait":
        child = subprocess.Popen(["/bin/sleep", "60"])
        (home / "pids").write_text(f"{{os.getpid()}} {{child.pid}}")
        time.sleep(60)
    if mode != "declined":
        (home / "signed").touch()
    sys.exit(0)
if mode == "garbled":
    print("SECRET-STATUS something new")
    sys.exit(1)
if name == "claude":
    print(json.dumps({{"loggedIn": signed, "email": "SECRET@example.test", "subscriptionType": "max" if signed else None}}))
    sys.exit(0 if signed else 1)
print("You are logged in with grok.com." if signed else "You are not authenticated.", flush=True)
print("SECRET-MODEL-LIST", flush=True)
time.sleep(60)
"""
LOGINS = {"claude-code": ["auth", "login"], "grok-build": ["login", "--oauth"]}


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


@unittest.skipUnless(os.name == "posix", "process groups")
class ClientSignInTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        (self.home / "bin").mkdir()
        for name in ("claude", "grok"):
            tool = self.home / "bin" / name
            tool.write_text(FAKE.format(python=sys.executable))
            tool.chmod(0o755)

    def start(self, action: str, client: str) -> subprocess.Popen:
        env = {"HOME": str(self.home), "PATH": f"{self.home / 'bin'}:/usr/bin:/bin", "PYTHONPATH": str(SOURCE),
               "PYTHONDONTWRITEBYTECODE": "1", "XAI_API_KEY": "SECRET", "ANTHROPIC_API_KEY": "SECRET"}
        return subprocess.Popen([sys.executable, "-m", "canopy_brain.client_sign_in", action, client], env=env,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def run_helper(self, action: str, client: str, answer: str = "go\n") -> dict:
        helper = self.start(action, client)
        out = helper.stdout.readline()
        if json.loads(out)["code"] == "ready":
            self.assertEqual(self.logins(), [])  # The login waits for Canopy.
            out, err = helper.communicate(answer, timeout=30)
        else:
            _, err = helper.communicate(timeout=30)
        self.assertNotIn("SECRET", out + err)
        return json.loads(out)

    def calls(self) -> list:
        log = self.home / "calls"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def logins(self) -> list:
        return [call[1] for call in self.calls() if "login" in call[1]]

    def test_signs_in_with_the_official_command_and_reports_only_the_status(self):
        for client, command in LOGINS.items():
            with self.subTest(client):
                (self.home / "signed").unlink(missing_ok=True)
                (self.home / "calls").unlink(missing_ok=True)
                self.assertEqual(self.run_helper("status", client), {"code": "signed_out", "plan": None})
                self.assertEqual(self.logins(), [])
                plan = "max" if client == "claude-code" else None
                self.assertEqual(self.run_helper("login", client), {"code": "signed_in", "plan": plan})
                self.assertEqual(self.logins(), [command])
                for _name, _args, names, folder, typed in self.calls():
                    self.assertFalse({"XAI_API_KEY", "ANTHROPIC_API_KEY", "PYTHONPATH"} & set(names))
                    self.assertEqual((folder, typed), ([], ""))

    def test_never_replaces_an_existing_or_unclear_sign_in(self):
        for client in LOGINS:
            (self.home / "signed").touch()
            self.assertEqual(self.run_helper("login", client)["code"], "signed_in")
            (self.home / "mode").write_text("garbled")
            self.assertEqual(self.run_helper("login", client)["code"], "unknown")
            (self.home / "mode").unlink()
        self.assertEqual(self.logins(), [])

    def test_a_finished_command_without_an_account_is_not_signed_in(self):
        (self.home / "mode").write_text("declined")
        for client in LOGINS:
            (self.home / "calls").unlink(missing_ok=True)
            self.assertEqual(self.run_helper("login", client)["code"], "login_failed")

    def test_cancel_stops_the_client_and_everything_it_started(self):
        (self.home / "mode").write_text("wait")
        for client in LOGINS:
            with self.subTest(client):
                pids = self.home / "pids"
                pids.unlink(missing_ok=True)
                helper = self.start("login", client)
                self.assertEqual(json.loads(helper.stdout.readline())["code"], "ready")
                helper.stdin.write("go\n")
                helper.stdin.flush()
                deadline = time.monotonic() + 20
                while not (pids.exists() and pids.read_text()) and time.monotonic() < deadline:
                    time.sleep(0.02)
                helper.send_signal(signal.SIGTERM)
                out, err = helper.communicate(timeout=10)
                self.assertEqual(json.loads(out)["code"], "cancelled")
                self.assertNotIn("SECRET", out + err)
                time.sleep(0.1)
                self.assertFalse([pid for pid in map(int, pids.read_text().split()) if alive(pid)])

    def test_no_login_starts_without_a_go_ahead(self):
        for client in LOGINS:
            for answer in ("", "no\n", "go", "x" * 200):
                self.assertEqual(self.run_helper("login", client, answer)["code"], "cancelled")
            helper = self.start("login", client)
            helper.stdout.readline()
            helper.send_signal(signal.SIGTERM)  # Cancel while it waits for the answer.
            out, _ = helper.communicate(timeout=10)
            self.assertEqual(json.loads(out)["code"], "cancelled")
        self.assertEqual(self.logins(), [])

    def test_unknown_requests_start_nothing(self):
        for action, client in (("logout", "claude-code"), ("login", "codex")):
            self.assertEqual(self.run_helper(action, client), {"code": "unsupported"})
        self.assertEqual(self.calls(), [])

    def test_status_reading_is_strict(self):
        for text in ("", "[]", "{}", '{"loggedIn": "yes"}', "Error: not logged in"):
            self.assertEqual(sign_in._claude_status(text).code, "unknown")
        self.assertIsNone(sign_in._claude_status('{"loggedIn": true, "subscriptionType": "x@example.test"}').plan)
        for text in ("", "You are using XAI_API_KEY.", "Error: You are logged in with grok.com."):
            self.assertEqual(sign_in._grok_status(text).code, "unknown")

    def test_a_client_sign_in_never_opens_a_model_route(self):
        for route in ("claude-code", "grok-acp"):
            self.assertFalse(subscription.plan_isolation_verified(route))


if __name__ == "__main__":
    unittest.main()
