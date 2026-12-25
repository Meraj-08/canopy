"""Codex plan isolation on this Mac: sandbox escapes, credentials, lock and Stop races.

Everything here is offline. The planner side runs a fake Codex executable through
the same lock, sign-in, connection and process code as the real one.
"""
import asyncio
import errno
import json
import os
import random
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from canopy_brain import codex_device as device, codex_inventory, codex_profile as profile
from canopy_brain import subscription, subscription_codex as codex
from canopy_brain.egress.policy import EgressViolation
from canopy_brain.providers import ModelRouter, parse_provider_spec
from test_subscription_codex import FakeCodexTransport, make_standard_handler

PROBE = r"""
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <servers/bootstrap.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
/* Exit status: 0 if the action worked, otherwise errno (99 for a denied Mach lookup). */
int main(int argc, char **argv) {
    const char *mode = argv[1], *target = argv[2];
    if (!strcmp(mode, "read")) return open(target, O_RDONLY) < 0 ? errno : 0;
    if (!strcmp(mode, "write")) return open(target, O_WRONLY | O_CREAT, 0600) < 0 ? errno : 0;
    if (!strcmp(mode, "exec")) { execl(target, target, "help", NULL); return errno; }
    if (!strcmp(mode, "unix")) {
        struct sockaddr_un a = {.sun_family = AF_UNIX};
        strlcpy(a.sun_path, target, sizeof a.sun_path);
        return connect(socket(AF_UNIX, SOCK_STREAM, 0), (void *)&a, sizeof a) ? errno : 0;
    }
    if (!strcmp(mode, "bind") || !strcmp(mode, "tcp")) {
        struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(atoi(target))};
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        int s = socket(AF_INET, SOCK_STREAM, 0);
        if (!strcmp(mode, "tcp")) return connect(s, (void *)&a, sizeof a) ? errno : 0;
        return bind(s, (void *)&a, sizeof a) || listen(s, 1) ? errno : 0;
    }
    if (!strcmp(mode, "mach")) {
        mach_port_t port;
        return bootstrap_look_up(bootstrap_port, target, &port) ? 99 : 0;
    }
    return 98;
}
"""


@unittest.skipUnless(sys.platform == "darwin" and codex.platform.mac_ver()[0] == codex._SANDBOX_MACOS,
                     "requires the reviewed macOS")
class SeatbeltEscapeTests(unittest.TestCase):
    def setUp(self):
        # A short path: Unix socket names are limited to 104 bytes.
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(dir="/tmp"))).resolve()
        self.private = self.root / "private"
        self.private.mkdir(mode=0o700)
        self.probe = self.root / "probe"
        subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", self.probe], input=PROBE, text=True, check=True)

    def run_probe(self, mode, target, *, sandboxed=True, port=None):
        command = [str(self.probe)]
        if sandboxed:
            command = codex._sandbox_command(str(self.probe), str(self.private), proxy_port=port)
        return subprocess.run([*command, mode, str(target)], cwd=self.private, timeout=10,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode

    def assert_blocked(self, mode, target, expected=errno.EPERM, **options):
        with self.subTest(mode=mode, target=str(target)):
            self.assertEqual(self.run_probe(mode, target, sandboxed=False), 0, "the probe itself must work")
            self.assertEqual(self.run_probe(mode, target, **options), expected)

    def test_private_folder_stays_usable(self):
        self.assertEqual(self.run_probe("write", self.private / "auth.json"), 0)
        self.assertEqual(self.run_probe("read", self.private / "auth.json"), 0)

    def test_user_files_are_unreadable_and_unwritable(self):
        for folder in (".ssh", ".codex", ".grok", ".aws", "Desktop", "Library/Keychains"):
            target = self.root / "home" / folder
            target.mkdir(parents=True)
            (target / "sentinel").touch()
            self.assert_blocked("read", target / "sentinel")
            self.assert_blocked("write", target / "sentinel")
        self.assertEqual(self.run_probe("write", self.root / "new"), errno.EPERM)
        self.assertFalse((self.root / "new").exists())

    def test_real_home_is_unreadable(self):
        # Opens folders only inside the sandbox. Never opens a personal file.
        home = Path.home()
        for folder in (home, home / ".ssh", home / ".codex", home / ".grok", home / "Desktop",
                       home / "Library/Keychains"):
            if folder.is_dir():
                with self.subTest(folder=folder.name):
                    self.assertEqual(self.run_probe("read", folder), errno.EPERM)

    def test_link_out_of_the_private_folder_is_blocked(self):
        (self.root / "secret").touch()
        (self.private / "link").symlink_to(self.root / "secret")
        self.assert_blocked("read", self.private / "link")

    def test_goals_socket_is_unreachable(self):
        path = self.root / "goals.sock"
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(path))
            server.listen()
            self.assert_blocked("unix", path)

    def test_no_shell_security_tool_or_other_program(self):
        for program in ("/usr/bin/security", "/usr/bin/true"):
            self.assert_blocked("exec", program)
        for program in ("/bin/sh", "/bin/zsh", "/usr/bin/osascript"):
            with self.subTest(program=program):
                self.assertEqual(self.run_probe("exec", program), errno.EPERM)

    def test_no_keychain_window_or_clipboard_service(self):
        for service in ("com.apple.SecurityServer", "com.apple.windowserver.active", "com.apple.pasteboard.1"):
            with self.subTest(service=service):
                self.assertEqual(self.run_probe("mach", service), 99)
        self.assertEqual(self.run_probe("mach", "com.apple.SecurityServer", sandboxed=False), 0)

    def test_only_the_plan_proxy_port_and_no_listener(self):
        with socket.create_server(("127.0.0.1", 0)) as allowed, socket.create_server(("127.0.0.1", 0)) as other:
            port, closed = allowed.getsockname()[1], other.getsockname()[1]
            self.assertEqual(self.run_probe("tcp", port, port=port), 0)
            self.assert_blocked("tcp", closed, port=port)
            self.assert_blocked("tcp", port)
        for port in (None, 49152):
            self.assert_blocked("bind", 0, port=port)


class ToolLockdownTests(unittest.IsolatedAsyncioTestCase):
    async def test_every_tool_item_and_approval_discards_the_answer(self):
        where = {"threadId": "__THREAD_ID__", "turnId": "__TURN_ID__"}
        answer = {"method": "item/agentMessage/delta", "params": {**where, "delta": 'answer "leaked"'}}
        done = {"method": "turn/completed", "params": {
            "threadId": "__THREAD_ID__", "turn": {"id": "__TURN_ID__", "status": "completed", "items": []}}}
        cases = [{"method": "item/started", "params": {**where, "item": {"type": kind, "id": "x"}}} for kind in (
            "commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch", "imageView",
            "collabAgentToolCall", "somethingNew")]
        cases += [{"id": 900, "method": method, "params": where} for method in (
            "item/commandExecution/requestApproval", "item/fileChange/requestApproval",
            "item/permissions/requestApproval", "item/tool/requestUserInput", "item/tool/call",
            "execCommandApproval", "applyPatchApproval", "fs/readTextFile", "terminal/create")]
        for case in cases:
            with self.subTest(case=case["method"], item=case["params"].get("item")):
                handler, state = make_standard_handler(turn_events=[answer, case, done])

                async def spawn(*_):
                    return FakeCodexTransport(handler)

                async with codex.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
                    with self.assertRaises(subscription.SubscriptionError) as error:
                        await adapter.complete(model="gpt-5.4", system="s", user="u", images=[],
                                               allow_provider_managed_billing=True)
                    self.assertEqual(error.exception.code, "unexpected_tool_call")
                    self.assertNotIn("leaked", error.exception.detail)
                self.assertFalse(any("result" in reply for reply in state["server_request_replies"]))


class StopWithReplyTests(unittest.IsolatedAsyncioTestCase):
    """Python 3.11's ``asyncio.wait_for`` drops a Stop that lands in the same moment as a reply."""

    async def test_stop_that_lands_with_any_reply_never_reaches_the_prompt(self):
        base, _ = make_standard_handler()
        seen = []

        async def count(transport, frame):
            seen.append(frame.get("method"))
            await base(transport, frame)

        async def run(handler):
            async def spawn(*_):
                return FakeCodexTransport(handler)

            async with codex.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
                return await adapter.complete(model="gpt-5.4", system="s", user="u", images=[],
                                              allow_provider_managed_billing=True)

        self.assertTrue(await run(count))
        before_prompt = [method for method in seen[:seen.index("turn/start")] if method != "initialized"]
        self.assertGreater(len(before_prompt), 6)

        for index, method in enumerate(before_prompt):
            with self.subTest(index=index, method=method):
                handler, state = make_standard_handler()
                calls = 0

                async def stop_with_reply(transport, frame):
                    nonlocal calls
                    if "id" in frame:
                        calls += 1
                        if calls == index + 1:
                            push = transport.push_frame

                            def together(reply):
                                # Let the reply resolve the request, and press Stop in the same step.
                                def deliver():
                                    pending = clients[0]._pending.pop(reply["id"])
                                    pending.set_result(reply["result"])
                                    task.cancel()
                                asyncio.get_running_loop().call_later(0.002, deliver)

                            transport.push_frame = together
                            try:
                                return await handler(transport, frame)
                            finally:
                                transport.push_frame = push
                    await handler(transport, frame)

                clients = []
                create = codex.CodexAppServerClient

                def remember(transport):
                    clients.append(create(transport))
                    return clients[-1]

                with patch.object(codex, "CodexAppServerClient", remember):
                    task = asyncio.create_task(run(stop_with_reply))
                    with self.assertRaises(asyncio.CancelledError):
                        await task
                self.assertEqual(state["turn_starts"], [])

    async def test_stop_that_lands_with_a_notification_is_kept(self):
        for steps in range(6):
            with self.subTest(steps=steps):
                transport = FakeCodexTransport(AsyncMock())
                client = codex.CodexAppServerClient(transport)
                returned = []

                async def wait():
                    returned.append(await client.next_notification(timeout_s=5))
                    await asyncio.sleep(5)  # Any later work. A kept Stop ends it here or sooner.

                task = asyncio.create_task(wait())
                await asyncio.sleep(0.002)
                client._notifications.put_nowait(("turn/completed", {}))
                for _ in range(steps):
                    await asyncio.sleep(0)
                task.cancel()
                done, _ = await asyncio.wait({task}, timeout=0.5)
                self.assertTrue(done, "the Stop was lost")
                self.assertTrue(task.cancelled())
                await client.aclose()

    async def test_stop_that_lands_as_sign_out_ends_is_kept(self):
        for steps in range(4):
            with self.subTest(steps=steps):
                exited = asyncio.get_running_loop().create_future()
                proc = AsyncMock(returncode=0)

                async def wait():
                    return await asyncio.shield(exited)

                proc.wait = wait
                with patch.object(codex, "plan_isolation_verified", return_value=True), \
                        patch.object(codex, "checked_binary", return_value=True), \
                        patch.object(asyncio, "create_subprocess_exec", return_value=proc), \
                        tempfile.TemporaryDirectory() as folder:
                    home = Path(folder)
                    workdir = AsyncMock(codex_home=home)
                    workdir.name = folder
                    adapter = codex.make_adapter(binary_path="/bin/codex")
                    task = asyncio.create_task(adapter._run_logout(workdir, 5))
                    await asyncio.sleep(0.01)
                    exited.set_result(0)
                    for _ in range(steps):
                        if task.done():
                            break
                        await asyncio.sleep(0)
                    if task.done():
                        continue  # It finished before Stop arrived.
                    task.cancel()
                    with self.assertRaises(asyncio.CancelledError):
                        await task


@unittest.skipUnless(os.name == "posix", "process groups and directory locks")
class LivePathTests(unittest.IsolatedAsyncioTestCase):
    """The live code path with a fake executable in place of Codex."""

    def setUp(self):
        self.base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.home = self.base / "user"
        (self.home / ".codex").mkdir(parents=True)
        (self.home / ".codex/auth.json").write_text("personal")
        self.support = self.base / "support"
        self.binary = self.base / "codex"
        source = Path(__file__).with_name("codex_fake_server.py").read_text()
        self.binary.write_text(f"#!{sys.executable} -I\n{source}")
        self.binary.chmod(0o700)
        self.configure()
        self.enterContext(patch.dict(os.environ, {
            "HOME": str(self.home), **dict.fromkeys(codex._FORBIDDEN_ENV_KEYS, "must-not-leak"),
        }))
        for target, name, value in (
            (profile, "root", lambda: self.support),
            (codex, "plan_isolation_verified", lambda _: True),
            (codex, "checked_binary", lambda _: True),
            (codex, "resolve_codex_binary", lambda **_: str(self.binary)),
            (codex, "_sandbox_command", self.sandbox_command),
            (codex_inventory, "catalog_bytes", lambda _: b"fixture"),
            (codex_inventory, "settings_match", AsyncMock(return_value=True)),
        ):
            self.enterContext(patch.object(target, name, value))
        self.sandboxed = 0

    def sandbox_command(self, binary, private, *, proxy_port=None):
        self.assertIsNotNone(proxy_port)
        self.sandboxed += 1
        return (binary,)

    def configure(self, **options):
        settings = {**codex._EXPECTED_SETTINGS, "features": codex._EXPECTED_FEATURES, "mcp_servers": {}}
        (self.base / "config.json").write_text(json.dumps({"settings": settings, **options}))

    def log(self, event=None):
        path = self.base / "log.jsonl"
        rows = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
        return [row for row in rows if event in (None, row["event"])]

    def methods(self):
        return [row["method"] for row in self.log("rpc")]

    def sign_in_fixture(self):
        owner = profile.Profile()
        owner.prepare(b"fixture")
        (owner.codex_home / "auth.json").touch(mode=0o600)
        owner.cleanup()
        return owner

    def assert_no_leftovers(self):
        for pid in {row["pid"] for row in self.log("start")}:
            with self.assertRaises(ProcessLookupError, msg="a Codex process outlived its check"):
                os.kill(pid, 0)
        profile.Profile(lock_timeout_s=0).cleanup()  # The lock is free at once.

    async def test_sign_in_then_sign_out_touches_only_canopys_folder(self):
        sent = []
        self.assertEqual(await device.session("login", sent.append), "signed_in")
        self.assertEqual([frame["code"] for frame in sent], ["DEMO-ONLY"])
        folder = self.support / "Codex"
        auth = folder / "home/.codex/auth.json"
        self.assertEqual(auth.stat().st_mode & 0o777, 0o600)
        for path in (folder, folder / "home", folder / "home/.codex"):
            self.assertEqual(path.stat().st_mode & 0o777, 0o700)
        self.assertEqual((folder / ".lock").stat().st_mode & 0o777, 0o600)

        inside, outside = self.log("start")
        self.assertEqual(self.sandboxed, 1)
        self.assertIn("HTTPS_PROXY", inside["env"])
        self.assertNotIn("HTTPS_PROXY", outside["env"])
        for row in (inside, outside):
            self.assertEqual(row["env"]["HOME"], str(self.home))
            self.assertEqual(row["env"]["CODEX_HOME"], os.path.realpath(folder / "home/.codex"))
            self.assertNotIn("must-not-leak", json.dumps(row["env"]))
            self.assertFalse(codex._FORBIDDEN_ENV_KEYS & set(row["env"]))
            self.assertIn('cli_auth_credentials_store="file"', row["args"])
        # Outside the sandbox Codex may only sign in. It never opens a thread or a turn.
        outside_calls = {row["method"] for row in self.log("rpc") if row["pid"] == outside["pid"]}
        self.assertIn("account/login/start", outside_calls)
        self.assertFalse({"thread/start", "turn/start", "model/list"} & outside_calls)

        self.assertIsNone(await codex.logout(env={"HOME": str(self.home)}))
        self.assertEqual(self.log("start")[-1]["args"][0], "logout")
        self.assertFalse(folder.exists())
        self.assertEqual((self.home / ".codex/auth.json").read_text(), "personal")
        self.assertEqual(os.listdir(self.home / ".codex"), ["auth.json"])

    async def test_refused_account_is_signed_out_and_removed(self):
        self.configure(account_type="apiKey")
        with self.assertRaises(subscription.SubscriptionError) as error:
            await device.session("login", lambda _: None)
        self.assertEqual(error.exception.code, "identity_unverified")
        self.assertIn("account/logout", self.methods())
        self.assertFalse((self.support / "Codex").exists())

    async def test_failed_or_missing_codex_still_removes_the_local_sign_in(self):
        for name, options in (("exit", {"logout_code": 1}), ("missing", {})):
            with self.subTest(name):
                self.configure(**options)
                self.sign_in_fixture()
                if name == "missing":
                    self.binary.unlink()
                with self.assertRaises(subscription.SubscriptionError) as error:
                    await codex.logout(env={"HOME": str(self.home)})
                self.assertEqual(error.exception.code, "local_only")
                self.assertFalse((self.support / "Codex").exists())

    async def test_sign_out_waits_for_the_lock_and_never_removes_a_busy_profile(self):
        owner = self.sign_in_fixture()
        busy = profile.Profile()
        try:
            async with codex.make_adapter(lock_timeout_s=0.1) as adapter:
                with self.assertRaises(subscription.SubscriptionError) as error:
                    await adapter.logout()
            self.assertEqual(error.exception.code, "busy")
            make = codex.make_adapter
            with patch.object(codex, "make_adapter", lambda **options: make(lock_timeout_s=0.1, **options)), \
                    self.assertRaises(subscription.SubscriptionError) as error:
                await codex.logout(env={"HOME": str(self.home)})
            self.assertEqual(error.exception.code, "busy")
            self.assertTrue((owner.codex_home / "auth.json").exists())
        finally:
            busy.cleanup()

    def test_removal_keeps_the_lock_until_the_sign_in_is_gone(self):
        self.sign_in_fixture()
        owner = profile.Profile()
        outside = self.base / "outside"
        outside.mkdir()
        (outside / "keep").touch()
        (owner.codex_home / "link").symlink_to(outside)
        wipe = profile.safe_wipe_tree

        def contended(path):
            with self.assertRaises(subscription.SubscriptionError):
                profile.Profile(lock_timeout_s=0)
            wipe(path)
            with self.assertRaises(subscription.SubscriptionError):
                profile.Profile(lock_timeout_s=0)

        with patch.object(profile, "safe_wipe_tree", contended):
            owner.erase()
        owner.cleanup()
        self.assertFalse((self.support / "Codex").exists())
        self.assertTrue((outside / "keep").exists())

    def test_files_that_reappear_during_removal_are_reported(self):
        owner = profile.Profile()
        unlink = Path.unlink

        def late(path, **options):
            unlink(path, **options)
            if path.name == ".lock":
                (path.parent / "late").touch()

        with patch.object(Path, "unlink", late), self.assertRaises(subscription.SubscriptionError) as error:
            owner.erase()
        self.assertEqual(error.exception.code, "cleanup_failed")
        owner.cleanup()

    def test_linked_or_shared_lock_and_folder_are_refused(self):
        outside = self.base / "outside"
        outside.write_text("untouched")
        profile.Profile().cleanup()
        lock = self.support / "Codex/.lock"
        lock.unlink()
        lock.symlink_to(outside)
        with self.assertRaises(subscription.SubscriptionError):
            profile.Profile()
        lock.unlink()
        shutil.rmtree(self.support / "Codex")
        (self.base / "elsewhere").mkdir(mode=0o700)
        (self.support / "Codex").symlink_to(self.base / "elsewhere")
        with self.assertRaises(subscription.SubscriptionError):
            profile.Profile()
        self.assertEqual(outside.read_text(), "untouched")
        self.assertEqual(os.listdir(self.base / "elsewhere"), [])

    async def test_repeated_stops_cannot_interrupt_cleanup(self):
        done = asyncio.Event()

        async def cleanup():
            await asyncio.sleep(0.05)
            done.set()

        task = asyncio.create_task(subscription.finish_cleanup(cleanup()))
        for _ in range(3):
            await asyncio.sleep(0.005)
            task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertTrue(done.is_set())

    async def test_stop_while_any_plan_is_closing_still_finishes(self):
        closing, closed = asyncio.Event(), asyncio.Event()

        async def aclose():
            closing.set()
            await asyncio.sleep(0.02)
            closed.set()

        async def use():
            async with subscription.open_adapter("codex-app-server"):
                pass

        with patch.object(subscription, "make_adapter", return_value=AsyncMock(aclose=aclose)):
            task = asyncio.create_task(use())
            await closing.wait()
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
        self.assertTrue(closed.is_set())

    async def test_cancelled_wait_never_keeps_the_lock(self):
        owner = profile.Profile()
        waits = [asyncio.create_task(profile.Profile.acquire(lock_timeout_s=5)) for _ in range(5)]
        await asyncio.sleep(0.05)
        for wait in waits:
            wait.cancel()
        await asyncio.gather(*waits, return_exceptions=True)
        owner.cleanup()
        profile.Profile(lock_timeout_s=0).cleanup()

    def test_shared_gate_needs_the_reviewed_codex_and_a_private_profile(self):
        with patch.object(subscription, "sandbox_self_test", return_value=True):
            for route in ("codex-app-server", "codex-acp"):
                self.assertTrue(subscription.plan_isolation_verified(route))
            self.assertFalse(self.support.exists(), "the check must not create anything")
            self.support.mkdir(mode=0o755)
            self.sign_in_fixture()
            self.assertTrue(subscription.plan_isolation_verified("codex-app-server"))
            (self.support / "Codex/home").chmod(0o755)
            self.assertFalse(subscription.plan_isolation_verified("codex-app-server"))
            (self.support / "Codex/home").chmod(0o700)
            with patch.object(codex, "checked_binary", return_value=False):
                self.assertFalse(subscription.plan_isolation_verified("codex-app-server"))
        with patch.object(subscription, "sandbox_self_test", return_value=False):
            self.assertFalse(subscription.plan_isolation_verified("codex-app-server"))

    async def test_shared_sign_out_hook(self):
        self.sign_in_fixture()
        await codex.logout(env={"HOME": str(self.home)})
        self.assertFalse((self.support / "Codex").exists())
        self.configure(logout_code=1)
        self.sign_in_fixture()
        with self.assertRaises(subscription.SubscriptionError) as error:
            await codex.logout(env={"HOME": str(self.home)})
        self.assertEqual(error.exception.code, "local_only")
        self.assertFalse((self.support / "Codex").exists())

    def router(self, snapshot=lambda: 0):
        return ModelRouter([parse_provider_spec("codex-app-server:gpt-5.5")], subscription_allow_cloud=True,
                           subscription_provider_billing="codex-app-server", subscription_snapshot=snapshot)

    async def test_discovery_and_turn_on_one_profile_never_overlap(self):
        self.sign_in_fixture()

        async def discover():
            async with codex.make_adapter("codex-app-server") as adapter:
                return (await adapter.discover()).available

        results = await asyncio.gather(discover(), self.router().stream_plan(prompt="fixture"), discover())
        self.assertEqual((results[0], results[2]), (True, True))
        self.assertEqual(self.methods().count("turn/start"), 1)  # So the race below could reach a turn.
        starts = self.log("start")
        self.assertEqual(len(starts), 3)
        self.assertEqual([row["overlap"] for row in starts], [[], [], []])
        self.assert_no_leftovers()

    async def test_100_random_stops_and_holds_send_nothing_and_leave_nothing(self):
        self.configure(delay=0.002)
        self.sign_in_fixture()
        make = codex.make_adapter
        chance = random.Random(122)
        reached = set()
        # Random sleeps can miss the entire handshake on a fast runner. Also
        # interrupt discovery at six distinct replies, independent of CPU speed.
        recv = codex.SubprocessCodexTransport.recv_line
        for index, target in enumerate([None] * 100 + list(range(1, 7))):
            kind = ("stop", "double stop", "takeover", "capture hold")[index % 4]
            with self.subTest(index=index, kind=kind):
                revision = 0
                fired = asyncio.Event()

                paused = asyncio.Event()
                replies = 0

                async def pause_on_reply(transport):
                    nonlocal replies
                    line = await recv(transport)
                    replies += 1
                    if replies == target:
                        paused.set()
                        await fired.wait()
                    return line

                def slow_adapter(*args, **kwargs):
                    adapter = make(*args, **kwargs)
                    discover = adapter.discover

                    async def held():
                        # The real check runs at its own pace. It only can't outrun the event.
                        evidence = await discover()
                        await fired.wait()
                        return evidence

                    adapter.discover = held
                    return adapter

                with patch.object(codex, "make_adapter", slow_adapter), patch.object(
                    codex.SubprocessCodexTransport, "recv_line", pause_on_reply if target else recv
                ):
                    task = asyncio.create_task(self.router(lambda: revision).stream_plan(prompt="private"))
                    before = len(self.log())
                    if target:
                        try:
                            await asyncio.wait_for(paused.wait(), timeout=5)
                        except TimeoutError:
                            task.cancel()
                            await asyncio.gather(task, return_exceptions=True)
                            raise
                    else:
                        await asyncio.sleep(chance.uniform(0, 0.25))
                    reached.add(len(self.log()) - before)
                    if "stop" in kind:
                        task.cancel()
                        if kind == "double stop":
                            await asyncio.sleep(chance.uniform(0, 0.01))
                            task.cancel()
                    else:
                        revision += 1
                    fired.set()
                    with self.assertRaises((asyncio.CancelledError, EgressViolation)):
                        await task
                self.assert_no_leftovers()
        self.assertGreater(len(reached), 5, "the stops must land at different points")
        self.assertNotIn("turn/start", self.methods())
        self.assertFalse(any(row["overlap"] for row in self.log("start")))
        self.assertTrue((self.support / "Codex/home/.codex/auth.json").exists())


if __name__ == "__main__":
    unittest.main()
