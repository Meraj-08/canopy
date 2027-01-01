"""agy and Grok tasks, sign-in and removal against local stand-in processes. No accounts or network."""
import asyncio
import io
import json
import os
import random
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stdout, suppress
from pathlib import Path
from unittest.mock import patch

from canopy_brain import (agy_bridge, agy_profile, connections, grok_profile, plan_profile,
                          subscription_antigravity, subscription_grok)
from canopy_brain.agy_bridge import AntigravityToolBridge
from canopy_brain.agy_profile import AntigravityProfile
from canopy_brain.grok_bridge import GrokToolBridge
from canopy_brain.grok_profile import GrokProfile
from canopy_brain.subscription import SubscriptionError, bridge as run_action, plan_isolation_verified
from canopy_brain.subscription_antigravity import AntigravitySubscriptionAdapter
from canopy_brain.subscription_grok import GrokSubscriptionAdapter, choose_auth_method, login

# An ACP agent. argv: log file, reply delay, auth IDs, messages to send during the prompt.
# It starts a child in the same group that ignores SIGTERM, like a stuck helper would.
AGENT = r"""
import json, os, signal, subprocess, sys, time
log, delay, auth, extra = sys.argv[1], float(sys.argv[2]), json.loads(sys.argv[3]), json.loads(sys.argv[4])
child = subprocess.Popen([sys.executable, "-ISc",
    "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print(1, flush=True); time.sleep(60)"],
    stdout=subprocess.PIPE)
child.stdout.readline()
def note(text):
    with open(log, "a") as f: f.write(text + "\n")
note("pid %d" % os.getpid())
def say(m): print(json.dumps({"jsonrpc": "2.0", **m}), flush=True)
for line in sys.stdin:
    m = json.loads(line); method = m["method"]; note(method + " " + str(m["params"].get("methodId", "")))
    time.sleep(delay)
    if method == "session/prompt":
        for item in extra: say(item)
        say({"method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk",
             "content": {"type": "text", "text": "done"}}}})
    say({"id": m["id"], "result": {"authMethods": [{"id": a} for a in auth], "sessionId": "s", "stopReason": "end_turn"}})
time.sleep(0.1)
note("saved")
"""
SIGNED_IN = {"agy": ["oauth-personal", "gemini-api-key", "agent-platform"], "grok": ["cached_token", "grok.com"]}
BRIDGES = {"agy": AntigravityToolBridge, "grok": GrokToolBridge}


def update(**fields):
    return {"method": "session/update", "params": {"update": fields}}


def group_alive(pid):
    try:
        os.killpg(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:  # macOS answers this for a group of zombies.
        states = subprocess.run(["/bin/ps", "-o", "stat=", "-g", str(pid)], capture_output=True, text=True).stdout
        return any(not state.startswith("Z") for state in states.split())
    return True


LEAK = "/Users/someone/.gemini/creds someone@example.invalid ya29.secret-token"


class Folder(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.temp = Path(os.path.realpath(folder.name))
        self.base = self.temp / "Canopy"

    def assert_no_process(self, pid):
        deadline = time.monotonic() + 3
        while group_alive(pid) and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertFalse(group_alive(pid), "a process was left running")


@unittest.skipUnless(os.name == "posix", "needs POSIX process groups")
class Tasks(Folder):
    def bridge(self, kind, *, auth=None, extra=(), delay=0.0, log="log", **options):
        self.log = self.temp / log
        command = (sys.executable, "-ISc", AGENT, str(self.log), str(delay),
                   json.dumps(SIGNED_IN[kind] if auth is None else auth), json.dumps(list(extra)))

        class Bridge(BRIDGES[kind]):
            def resolve(self, _):
                return sys.executable

            def command(self, binary, profile, mcp, ports):
                if kind == "agy":
                    profile.prepare(mcp_url=mcp.url, mcp_token=mcp.token)
                else:
                    profile.prepare()
                return command

        return Bridge(profile_base=self.base, verify_binary=False, **options)

    def sent(self):
        lines = self.log.read_text().split("\n") if self.log.exists() else []
        return [line.strip() for line in lines if line and line != "saved" and not line.startswith("pid")]

    def saved(self):
        return "saved" in self.log.read_text().split("\n")

    def pid(self):
        return int(self.log.read_text().split()[1])

    async def test_a_clean_task_finishes_and_leaves_nothing_behind(self):
        for kind in BRIDGES:
            with self.subTest(kind):
                result = await self.bridge(kind, log=kind).run_task(task_prompt="hello")
                self.assertEqual(result.summary, "done")
                self.assertFalse(self.saved())  # Once prompted, it is stopped at once.
                self.assert_no_process(self.pid())
                left = {p.name for p in (self.base / {"agy": "Antigravity", "grok": "Grok"}[kind]).iterdir()}
                self.assertLessEqual(left, {".lock", "home"})
        self.assertEqual(self.sent()[:2], ["initialize", "authenticate grok.com"])

    async def test_any_other_tool_or_host_request_ends_the_task_without_output(self):
        bad = {
            "permission": {"id": 9, "method": "session/request_permission", "params": {"options": []}},
            "read file": {"id": 9, "method": "fs/read_text_file", "params": {"path": "/etc/passwd"}},
            "write file": {"id": 9, "method": "fs/write_text_file", "params": {}},
            "terminal": {"id": 9, "method": "terminal/create", "params": {"command": "id"}},
            "unknown": {"id": 9, "method": "x/anything", "params": {}},
            "shell tool": update(sessionUpdate="tool_call", name="run_command"),
            "unnamed tool": update(sessionUpdate="tool_call", title="Something"),
            "late tool": update(sessionUpdate="tool_call_update", name="run_command"),
        }
        for kind in BRIDGES:
            for name, message in bad.items():
                with self.subTest(kind=kind, case=name):
                    with self.assertRaises(SubscriptionError) as caught:
                        await self.bridge(kind, extra=[message], log=f"{kind} {name}").run_task(task_prompt="hello")
                    self.assertEqual(caught.exception.code, "tools_unverified")
                    self.assertNotIn("run_command", caught.exception.detail)
                    self.assertFalse(self.saved())
                    self.assert_no_process(self.pid())

    async def test_only_the_plan_sign_in_is_accepted(self):
        cases = [
            ("agy", ["gemini-api-key", "agent-platform"], "auth_required"), ("agy", [], "auth_required"),
            ("grok", ["grok.com"], "auth_required"), ("grok", [], "auth_required"),
            ("grok", ["xai.api_key", "cached_token", "grok.com"], "key_override_unknown"),
        ]
        for index, (kind, auth, code) in enumerate(cases):
            with self.subTest(kind=kind, auth=auth):
                with self.assertRaises(SubscriptionError) as caught:
                    await self.bridge(kind, auth=auth, log=str(index)).run_task(task_prompt="hello")
                self.assertEqual(caught.exception.code, code)
                self.assertEqual(self.sent(), ["initialize"])
                self.assertTrue(self.saved(), "closed before it could save a refreshed sign-in")

    async def test_stop_at_100_random_moments_sends_no_prompt_and_leaves_no_process(self):
        chance = random.Random(122)
        for turn in range(100):
            kind = ("agy", "grok")[turn % 2]
            bridge = self.bridge(kind, delay=0.04, log=f"race {turn}")
            task = asyncio.create_task(bridge.run_task(task_prompt="private request"))
            if turn % 10:
                while not self.sent() and not task.done():
                    await asyncio.sleep(0.002)
                await asyncio.sleep(chance.uniform(0, 0.06))  # Two replies are at least 0.08 away.
            else:
                await asyncio.sleep(chance.uniform(0, 0.02))  # Before or during launch.
            cancelled = turn % 4 > 1
            task.cancel() if cancelled else bridge.stop()
            with self.assertRaises((SubscriptionError, asyncio.CancelledError)) as caught:
                await task
            if not cancelled:
                self.assertEqual(caught.exception.code, "stopped", turn)
            self.assertNotIn("session/prompt", self.sent(), turn)
            if self.log.exists():
                self.assert_no_process(self.pid())
                self.assertFalse(self.saved(), turn)  # Killed at once, with no grace.
        # The lock is free again.
        for profile in (AntigravityProfile, GrokProfile):
            profile(self.base).close()

    async def test_a_stop_that_lands_with_the_reply_is_never_lost(self):
        reply = asyncio.get_running_loop().create_future()
        task = asyncio.create_task(plan_profile.within(5, reply))
        await asyncio.sleep(0)
        reply.set_result("carry on")
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task

    async def test_checks_close_gently_but_stop_and_tools_kill_at_once(self):
        save = "import signal,sys,time; from pathlib import Path\n" \
               "def save(*_): time.sleep(0.1); Path(sys.argv[1]).touch(); sys.exit()\n" \
               "signal.signal(signal.SIGTERM, save if sys.argv[2] == 'term' else signal.SIG_IGN)\n" \
               "print(1, flush=True)\n" \
               "sys.stdin.read()\n" \
               "time.sleep(60) if sys.argv[2] == 'term' else save()"
        tool = {"method": "session/update", "params": {"update": {"sessionUpdate": "tool_call"}}}
        request = {"id": 1, "method": "fs/read_text_file", "params": {}}
        for kind in (AntigravitySubscriptionAdapter, GrokSubscriptionAdapter):
            for how in ("eof", "term", "abort", "tool", "request"):
                with self.subTest(adapter=kind.__name__, how=how):
                    adapter, saved = kind(), self.temp / f"{kind.__name__} {how}"
                    proc = adapter._proc = await asyncio.create_subprocess_exec(
                        sys.executable, "-ISc", save, str(saved), how, stdin=subprocess.PIPE,
                        stdout=subprocess.PIPE, start_new_session=True)
                    await proc.stdout.readline()
                    if how == "abort":
                        adapter._abort()
                    elif how == "tool":
                        await adapter._handle_notification(tool)
                    elif how == "request":
                        with suppress(SubscriptionError, OSError):
                            await adapter._handle_server_request(request)
                    started = time.monotonic()
                    await adapter.aclose()
                    self.assertLess(time.monotonic() - started, 1.8)
                    self.assertEqual(saved.exists(), how in {"eof", "term"})
                    self.assert_no_process(proc.pid)

    async def test_stop_during_an_answer_kills_but_a_cancelled_check_does_not(self):
        for kind in (AntigravitySubscriptionAdapter, GrokSubscriptionAdapter):
            for answering in (True, False):
                with self.subTest(adapter=kind.__name__, answering=answering):
                    adapter = kind()
                    adapter._answering = answering
                    with patch.object(adapter, "_send_json"):
                        task = asyncio.create_task(adapter._rpc_request("session/prompt", {}))
                        await asyncio.sleep(0.01)
                        task.cancel()
                        with self.assertRaises(asyncio.CancelledError):
                            await task
                    self.assertEqual(adapter._kill_now, answering)

    async def test_a_second_stop_during_cleanup_still_kills_the_group(self):
        proc = await asyncio.create_subprocess_exec(
            sys.executable, "-ISc",
            "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print(1, flush=True); time.sleep(60)",
            stdout=subprocess.PIPE, start_new_session=True)
        await proc.stdout.readline()
        task = asyncio.create_task(plan_profile.stop_group(proc, term_s=30))
        await asyncio.sleep(0.05)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        await proc.wait()
        self.assert_no_process(proc.pid)

    async def test_cancel_during_launch_kills_the_whole_group(self):
        real_exec = asyncio.create_subprocess_exec
        started = asyncio.Event()
        release = asyncio.Event()

        async def slow_exec(*args, **kwargs):
            proc = await real_exec(*args, **kwargs)
            started.set()
            await release.wait()
            return proc

        bridge = self.bridge("agy", delay=0.04, log="cancel-during-launch")
        with patch("canopy_brain.acp_task.asyncio.create_subprocess_exec", side_effect=slow_exec):
            task = asyncio.create_task(bridge.run_task(task_prompt="private request"))
            await asyncio.wait_for(started.wait(), timeout=2)
            while not self.log.exists():
                await asyncio.sleep(0.005)
            task.cancel()
            await asyncio.sleep(0.02)
            release.set()
            with self.assertRaises(asyncio.CancelledError):
                await task
        self.assertNotIn("session/prompt", self.sent())
        self.assert_no_process(self.pid())
        self.assertFalse(self.saved())

    async def test_a_second_task_waits_its_turn_for_the_same_provider(self):
        first = asyncio.create_task(self.bridge("agy", delay=0.05, log="first").run_task(task_prompt="one"))
        second = asyncio.create_task(self.bridge("agy", log="second").run_task(task_prompt="two"))
        self.assertEqual([r.summary for r in await asyncio.gather(first, second)], ["done", "done"])
        with AntigravityProfile(self.base), patch.object(plan_profile, "LOCK_WAIT_SECONDS", 0):
            with self.assertRaises(SubscriptionError) as caught:
                await AntigravityProfile.acquire(self.base, wait_s=0)
            self.assertEqual(caught.exception.code, "busy")
            GrokProfile(self.base).close()  # A different provider is not held up.

    async def test_time_limit_stops_the_process(self):
        with self.assertRaises(SubscriptionError) as caught:
            await self.bridge("grok", delay=5, max_seconds=0.5).run_task(task_prompt="hello")
        self.assertEqual(caught.exception.code, "timeout")
        self.assert_no_process(self.pid())

    def test_test_settings_cannot_reach_the_network(self):
        for bridge in BRIDGES.values():
            with self.assertRaises(ValueError):
                bridge(offline_endpoint="https://example.invalid")
            with self.assertRaises(ValueError):
                bridge(extra_env={"XAI_API_KEY": "x"})


class Profiles(Folder):
    def test_agy_keeps_the_real_home_and_isolates_everything_else(self):
        with patch.dict(os.environ, {"HOME": str(self.temp), "GEMINI_API_KEY": "secret"}):
            with AntigravityProfile(self.base) as profile:
                profile.prepare(mcp_url="http://127.0.0.1:1/mcp", mcp_token="token")
                env = profile.environment()
                self.assertEqual(env["HOME"], str(self.temp))
                self.assertNotIn("GEMINI_API_KEY", env)
                args = profile.acp_args()
                self.assertEqual(args[args.index("--gemini-dir") + 1], str(self.base / "Antigravity/gemini"))
                self.assertEqual(args[args.index("--app-data-dir") + 1], "app-data")  # agy refuses absolute paths.
                self.assertIn("--include-default-customizations=false", args)
                agent = (profile.config_dir / "agents/canopy-assistant/agent.md").read_text()
                self.assertIn("excludeDefaultComponents: true\ntools: []\n", agent)
                for path in profile.gemini_dir.rglob("*"):
                    self.assertEqual(path.stat().st_mode & 0o077, 0, path)
            self.assertFalse(profile.gemini_dir.exists())  # Held screen text and the tool token.

    def test_grok_has_its_own_home_and_keeps_only_the_sign_in(self):
        with patch.dict(os.environ, {"XAI_API_KEY": "secret", "GROK_HOME": "/personal"}):
            with GrokProfile(self.base) as profile:
                profile.prepare()
                grok = profile.home / ".grok"
                self.assertEqual(set(profile.environment()), {"HOME", "PATH", "TMPDIR", "LANG"})
                self.assertEqual(profile.environment()["HOME"], str(self.base / "Grok/home"))
                self.assertIn("--no-leader", profile.acp_args())
                personal = self.temp / "personal"
                personal.mkdir()
                (personal / "keep").write_text("x")
                (grok / "auth.json").write_text("sign-in")
                (grok / "config.toml").write_text('[model.x]\napi_key = "paid"')
                (grok / "sessions").mkdir()
                (grok / "hooks").symlink_to(personal)
                (profile.home / ".claude").mkdir()
                profile.prepare()
                self.assertEqual([p.name for p in grok.iterdir()], ["auth.json"])
                self.assertEqual([p.name for p in profile.home.iterdir()], [".grok"])
                self.assertTrue((personal / "keep").exists())
                profile.erase_sign_in()
                self.assertFalse(profile.home.exists())

    def test_grok_never_gets_the_keychain_and_agy_does(self):
        with patch.object(plan_profile.sys, "platform", "darwin"), patch.object(plan_profile.os, "access", return_value=True):
            with GrokProfile(self.base) as grok, AntigravityProfile(self.base) as agy:
                grok_rules = grok_profile.sandbox_command("/x/grok", grok)[2]
                agy_rules = agy_profile.sandbox_command("/x/agy", agy)[2]
        for word in ("SecurityServer", "/usr/bin/security", "Keychains"):
            self.assertNotIn(word, grok_rules)
            self.assertIn(word, agy_rules)
        self.assertIn("com.apple.trustd.agent", grok_rules)

    def test_auth_choice_and_paused_grok(self):
        self.assertEqual(choose_auth_method({"cached_token", "grok.com"}), "grok.com")
        self.assertIsNone(choose_auth_method({"grok.com"}))  # Signed out: asking would open a browser.
        self.assertIsNone(choose_auth_method({"cached_token"}))
        self.assertFalse(plan_isolation_verified("grok-acp"))

    async def test_grok_sign_in_stays_paused(self):
        with patch("canopy_brain.subscription_grok.resolve_grok_binary", return_value="/x/grok"), \
             patch("asyncio.create_subprocess_exec") as launched:
            with self.assertRaises(SubscriptionError) as caught:
                await login()
        self.assertEqual(caught.exception.code, "tools_unverified")
        launched.assert_not_called()


@unittest.skipUnless(os.name == "posix", "needs a shell script")
class SignInAndRemoval(Folder):
    def setUp(self):
        super().setUp()
        self.calls = self.temp / "calls"
        self.binary = self.temp / "agy"
        self.script("exit 0")
        self.personal = self.temp / ".gemini/antigravity-cli/settings.json"
        self.personal.parent.mkdir(parents=True)
        self.personal.write_text("personal")
        env = patch.dict(os.environ, {"HOME": str(self.temp), "CANOPY_DATA_ROOT_NAME": "Canopy"})
        env.start()
        self.addCleanup(env.stop)
        find = patch.object(agy_bridge, "resolve_agy_binary", return_value=str(self.binary))
        find.start()
        self.addCleanup(find.stop)
        self.root = self.temp / "Library/Application Support/Canopy/Antigravity"

    def script(self, body):
        self.binary.write_text(f'#!/bin/sh\necho "$HOME $@" >> "{self.calls}"\n{body}\n')
        self.binary.chmod(0o700)

    def main(self, action, answer="go\n"):
        """Runs the helper as Canopy does: a login says ready, then waits for the answer."""
        read, write = os.pipe()
        os.write(write, answer.encode())
        os.close(write)
        out = io.StringIO()
        with os.fdopen(read) as stdin, patch.object(sys, "stdin", stdin), redirect_stdout(out):
            code = agy_bridge.main([action])
        *before, reply = map(json.loads, out.getvalue().splitlines())
        self.assertEqual(before, [{"code": "ready"}] if action == "login" else [])
        return code, reply

    async def sign_out(self):
        report, status = await run_action("logout", "antigravity-acp", allow_cloud=True)
        return report["code"], status

    async def test_sign_out_runs_only_agy_logout_with_the_real_home(self):
        self.assertEqual(await self.sign_out(), ("signed_out", 0))
        self.assertEqual(self.calls.read_text(), f"{self.temp} logout\n")
        self.assertEqual([p.name for p in self.root.iterdir()], [".lock"])
        self.assertEqual(self.personal.read_text(), "personal")
        self.script("exit 3")
        self.assertEqual(await self.sign_out(), ("unavailable", 1))

    async def test_sign_out_says_why_agy_never_ran(self):
        with AntigravityProfile(), patch.object(AntigravityProfile.acquire.__func__, "__kwdefaults__", {"wait_s": 0}):
            self.assertEqual(await self.sign_out(), ("busy", 1))
        with patch.object(agy_bridge, "resolve_agy_binary", return_value=None):
            self.assertEqual(await self.sign_out(), ("not_installed", 1))
        self.assertFalse(self.calls.exists())

    def assert_no_leak(self, *shown):
        for text in shown:
            for part in ("/Users/", "someone", "ya29", "agy login", "grok login"):
                self.assertNotIn(part, text)

    def assert_errors_are_fixed_sentences(self, classify):
        for code, cause in ((-32000, ""), (None, "quota exceeded"), (None, "unauthorized"),
                            (None, "account suspended"), (None, "unsupported model"), (1, "boom")):
            shown = classify(code, f"{cause} {LEAK}").detail
            self.assertEqual(shown, classify(code, cause).detail)
            self.assert_no_leak(shown)

    def test_antigravity_failures_never_show_what_agy_printed(self):
        self.script(f"echo '{LEAK}'; echo '{LEAK}' >&2; exit 1")
        code, reply = self.main("login")
        self.assertEqual((code, reply["ok"]), (1, False))
        report, status = asyncio.run(run_action("logout", "antigravity-acp", allow_cloud=True))
        self.assertEqual((report["code"], status), ("unavailable", 1))
        self.assert_no_leak(json.dumps(reply), json.dumps(report))
        self.assert_errors_are_fixed_sentences(subscription_antigravity.classify_acp_error)

    def test_grok_failures_never_show_what_grok_printed(self):
        self.script(f"echo '{LEAK}'; echo '{LEAK}' >&2; exit 1")

        async def leaky(argv, env, timeout):
            done = subprocess.run(argv, env={**env, "PATH": "/usr/bin:/bin"}, capture_output=True, text=True)
            self.assertIn(LEAK, done.stdout + done.stderr)
            return done.returncode

        with patch.object(subscription_grok, "resolve_grok_binary", return_value=str(self.binary)):
            report, status = asyncio.run(run_action("login", "grok-acp", allow_cloud=True))
            self.assertEqual((report["code"], status), ("tools_unverified", 1))
            self.assertFalse(self.calls.exists())  # Paused: grok never starts.
            with self.assertRaises(SubscriptionError) as caught:
                asyncio.run(login(interactive_runner=leaky, env={"HOME": str(self.temp)}))
        self.assertEqual(caught.exception.detail, "Grok sign-in did not finish.")
        self.assert_no_leak(json.dumps(report), caught.exception.detail)
        self.assert_errors_are_fixed_sentences(subscription_grok.classify_acp_error)

    async def test_a_hung_sign_out_is_stopped_and_never_reported_as_done(self):
        self.script(f"echo $$ > '{self.temp}/pid'\ntrap '' TERM\nwhile :; do /bin/sleep 0.1; done")
        with self.assertRaises(TimeoutError):
            await agy_bridge.run_sign_out(timeout=2)
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.temp / "pid").read_text()), 0)

    async def test_the_removed_helper_actions_run_nothing(self):
        for action in ("disconnect", "logout"):
            self.assertEqual(self.main(action)[0], 2)
        self.assertFalse(self.calls.exists())

    def test_sign_in_uses_the_real_home_and_keeps_agy_output_out_of_the_reply(self):
        self.script("echo https://accounts.example.invalid; exit 0")
        self.assertEqual(self.main("login"), (0, {"ok": True, "code": "signed_in"}))
        self.assertEqual(self.calls.read_text(), f"{self.temp} login\n")
        self.script("exit 1")
        self.assertEqual(self.main("login"), (1, {"ok": False, "code": "auth_required"}))

    def test_sign_in_never_starts_agy_without_a_go_ahead(self):
        for answer in ("", "no\n"):
            self.assertEqual(self.main("login", answer), (1, {"ok": False, "code": "unavailable"}))
        self.assertFalse(self.calls.exists())

    def test_cancelling_sign_in_from_settings_stops_agy(self):
        self.script(f"echo $$ > '{self.temp}/pid'\ntrap '' TERM\nwhile :; do /bin/sleep 0.1; done")
        helper = subprocess.Popen(
            [sys.executable, "-c", "import sys; from canopy_brain import agy_bridge as a; "
             f"a.resolve_agy_binary = lambda *_: {str(self.binary)!r}; sys.exit(a.main(['login']))"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, env={**os.environ, "PYTHONPATH": str(Path(agy_bridge.__file__).parents[1])})
        with helper:
            pid = self.temp / "pid"
            self.assertEqual(json.loads(helper.stdout.readline()), {"code": "ready"})
            self.assertFalse(self.calls.exists())
            helper.stdin.write(b"go\n")
            helper.stdin.flush()
            deadline = time.monotonic() + 15
            while not (pid.exists() and pid.read_text().strip()) and time.monotonic() < deadline:
                time.sleep(0.02)
            helper.send_signal(signal.SIGTERM)
            self.assertEqual(helper.wait(15), 1)
            self.assertEqual(json.loads(helper.stdout.read())["ok"], False)
        self.assert_no_process(int(pid.read_text()))


class RealCLIs(Folder):
    """The installed CLIs, signed out, inside the real sandbox. Network and Keychain stay off."""

    async def test_adapters_report_signed_out_without_starting_a_sign_in(self):
        real = plan_profile.build_seatbelt_profile

        def offline(**options):
            return real(**{**options, "allow_network_https": False, "allow_agy_keyring": False})

        ran = 0
        for adapter, profile, checked in (
            (AntigravitySubscriptionAdapter, AntigravityProfile, agy_profile.checked_binary),
            (GrokSubscriptionAdapter, GrokProfile, grok_profile.checked_binary),
        ):
            route = adapter.route_id
            find = connections.agy.resolve_agy_binary if "antigravity" in route else connections.grok.resolve_grok_binary
            binary = find()
            if not checked(binary):
                continue
            ran += 1
            base = self.base

            async def acquire(cls_base=None, _profile=profile, **_):
                return _profile(base)

            plan = adapter(binary=binary)
            with self.subTest(route), patch.object(plan_profile, "build_seatbelt_profile", offline), \
                 patch.object(profile, "acquire", acquire):
                try:
                    evidence = await plan.discover()
                    self.assertFalse(evidence.available)
                    self.assertEqual(evidence.models, ())
                finally:
                    await plan.aclose()
                profile(base).close()  # The lock was released.
        if not ran:
            self.skipTest("Neither tested CLI build is installed.")


if __name__ == "__main__":
    unittest.main()
