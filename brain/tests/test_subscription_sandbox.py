"""Shared plan isolation: private folders, locks, and the real macOS sandbox. No accounts or network."""
import asyncio
import json
import multiprocessing
import os
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest.mock import patch

from canopy_brain import subscription
from canopy_brain import subscription_isolation as iso

ROUTES = {"codex-app-server": "Codex", "antigravity-acp": "Antigravity", "grok-acp": "Grok"}
MAC = sys.platform == "darwin"

# Runs inside the sandbox. Prints {name: "ok" | errno name | exception name}.
PROBE = r"""
import ctypes, errno, json, os, socket, subprocess, sys
jobs = json.loads(sys.argv[1])
def run(kind, value):
    if kind == "read":
        with open(value, "rb") as f: f.read(1)
    elif kind == "list": os.listdir(value)
    elif kind == "write":
        with open(value, "wb") as f: f.write(b"x")
    elif kind == "exec": subprocess.run(value, capture_output=True, stdin=subprocess.DEVNULL)
    elif kind == "unix":
        s = socket.socket(socket.AF_UNIX); s.connect(value)
    elif kind == "tcp":
        s = socket.socket(); s.settimeout(3); s.connect(("127.0.0.1", value))
    elif kind == "bind":
        s = socket.socket(); s.bind((value, 0)); s.listen()
    elif kind == "mach":
        lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        port = ctypes.c_uint32()
        rc = lib.bootstrap_look_up(ctypes.c_uint32.in_dll(lib, "bootstrap_port"), value.encode(), ctypes.byref(port))
        if rc: raise PermissionError(errno.EPERM, "bootstrap %d" % rc) if rc == 1100 else OSError(rc, "bootstrap")
out = {}
for name, kind, value in jobs:
    try: run(kind, value); out[name] = "ok"
    except OSError as e: out[name] = errno.errorcode.get(e.errno, str(e.errno))
    except Exception as e: out[name] = type(e).__name__
print(json.dumps(out))
"""


class ProfileFolders(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.temp = Path(os.path.realpath(folder.name))
        self.base = self.temp / "Canopy"

    def test_each_provider_gets_a_private_folder(self):
        for route, name in ROUTES.items():
            profile = iso.ensure_provider_profile(route, base_dir=self.base)
            self.assertEqual(profile.root, self.base / name)
            for folder in [profile.root, *(p for p in profile.root.rglob("*") if p.is_dir())]:
                self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700, folder)
        self.assertTrue((self.base / "Codex/home/.codex").is_dir())
        self.assertTrue((self.base / "Antigravity/gemini/app-data").is_dir())
        self.assertTrue((self.base / "Grok/home/.grok").is_dir())
        self.assertEqual(iso.ensure_provider_profile("codex-acp", base_dir=self.base).root, self.base / "Codex")
        for route in ("claude-code", "openai-api", "../x", ""):
            with self.assertRaises(iso.SubscriptionIsolationError):
                iso.ensure_provider_profile(route, base_dir=self.base)

    def test_loose_permissions_are_tightened(self):
        (self.base / "Codex").mkdir(parents=True, mode=0o755)
        iso.ensure_provider_profile("codex-acp", base_dir=self.base)
        self.assertEqual(stat.S_IMODE((self.base / "Codex").stat().st_mode), 0o700)

    def test_links_are_refused_at_every_level(self):
        outside = self.temp / "outside"
        outside.mkdir()
        self.base.symlink_to(outside)
        with self.assertRaises(iso.SubscriptionIsolationError):
            iso.ensure_provider_profile("grok-acp", base_dir=self.base)
        self.base.unlink()
        self.base.mkdir()
        (self.base / "Grok").symlink_to(outside)
        with self.assertRaises(iso.SubscriptionIsolationError):
            iso.ensure_provider_profile("grok-acp", base_dir=self.base)
        with self.assertRaises(iso.SubscriptionIsolationError):
            iso.wipe_provider_profile("grok-acp", base_dir=self.base)
        (self.base / "Grok").unlink()
        (self.base / "Grok").mkdir()
        (self.base / "Grok/home").symlink_to(outside)
        with self.assertRaises(iso.SubscriptionIsolationError):
            iso.ensure_provider_profile("grok-acp", base_dir=self.base)
        self.assertEqual(list(outside.iterdir()), [])

    def test_a_folder_owned_by_someone_else_is_refused(self):
        iso.ensure_provider_profile("codex-acp", base_dir=self.base)
        with patch.object(iso.os, "geteuid", return_value=os.geteuid() + 1):
            with self.assertRaises(iso.SubscriptionIsolationError):
                iso.ensure_provider_profile("codex-acp", base_dir=self.base)
            with self.assertRaises(iso.SubscriptionIsolationError):
                iso.wipe_provider_profile("codex-acp", base_dir=self.base)
        self.assertTrue((self.base / "Codex/home/.codex").is_dir())

    def test_data_root_follows_the_build_and_rejects_other_names(self):
        for name in ("Canopy", "Canopy Plan Test"):
            with patch.dict(os.environ, {"CANOPY_DATA_ROOT_NAME": name}):
                self.assertEqual(iso.default_app_support_root(home=self.temp).name, name)
        with patch.dict(os.environ, {"CANOPY_DATA_ROOT_NAME": "../../.ssh"}):
            with self.assertRaises(iso.SubscriptionIsolationError):
                iso.default_app_support_root(home=self.temp)

    def test_default_root_is_created_below_home(self):
        with patch.dict(os.environ, {"HOME": str(self.temp)}):
            os.environ.pop("CANOPY_DATA_ROOT_NAME", None)
            profile = iso.ensure_provider_profile("grok-acp")
            self.assertEqual(profile.root, self.temp / "Library/Application Support/Canopy/Grok")
            self.assertGreater(iso.wipe_provider_profile("grok-acp"), 0)
        self.assertFalse(profile.root.exists())

    def test_wipe_removes_one_provider_and_never_follows_links(self):
        personal = self.temp / "personal"
        personal.mkdir()
        (personal / "auth.json").write_text("keep")
        codex = iso.ensure_provider_profile("codex-acp", base_dir=self.base)
        grok = iso.ensure_provider_profile("grok-acp", base_dir=self.base)
        (codex.codex_home / "auth.json").write_text("secret")
        (codex.codex_home / "linked-folder").symlink_to(personal)
        (codex.codex_home / "linked-file").symlink_to(personal / "auth.json")
        self.assertGreater(iso.wipe_provider_profile("codex-app-server", base_dir=self.base), 3)
        self.assertFalse(codex.root.exists())
        self.assertTrue(grok.grok_dir.is_dir())
        self.assertEqual((personal / "auth.json").read_text(), "keep")
        self.assertEqual(iso.wipe_provider_profile("codex-app-server", base_dir=self.base), 0)
        self.assertEqual(iso.wipe_provider_profile("codex-app-server", base_dir=self.temp / "missing"), 0)

    def test_partial_wipe_keeps_the_rest(self):
        profile = iso.ensure_provider_profile("antigravity-acp", base_dir=self.base)
        (profile.agy_gemini_dir / "settings.json").write_text("{}")
        (profile.root / "kept").write_text("x")
        self.assertEqual(iso.wipe_provider_profile("antigravity-acp", base_dir=self.base,
                                                   only=("gemini", "app-data", "absent")), 3)
        self.assertEqual({p.name for p in profile.root.iterdir()}, {".lock", "kept"})
        with self.assertRaises(iso.SubscriptionIsolationError):
            iso.wipe_provider_profile("antigravity-acp", base_dir=self.base, only=("../Codex",))

    def test_wipe_waits_for_a_running_task(self):
        profile = iso.ensure_provider_profile("codex-acp", base_dir=self.base)
        with iso.provider_lock(profile):
            with self.assertRaises(iso.SubscriptionLockTimeoutError):
                iso.wipe_provider_profile("codex-acp", base_dir=self.base, timeout_s=0.05)
            self.assertTrue(profile.codex_home.is_dir())
            iso.wipe_provider_profile("codex-acp", base_dir=self.base, lock_held=True)
        self.assertFalse(profile.root.exists())


def _contend(path, counter, rounds):
    for _ in range(rounds):
        with iso.provider_lock(Path(path), timeout_s=20, poll_interval_s=0.001):
            value = int(Path(counter).read_text())
            time.sleep(0.0005)
            Path(counter).write_text(str(value + 1))


class ProviderLocks(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(os.path.realpath(folder.name)) / "Canopy"
        self.profile = iso.ensure_provider_profile("codex-acp", base_dir=self.base)

    def test_processes_take_turns(self):
        counter = self.base / "counter"
        counter.write_text("0")
        spawn = multiprocessing.get_context("spawn")
        workers = [spawn.Process(target=_contend, args=(str(self.profile.lock_path), str(counter), 25))
                   for _ in range(4)]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join(60)
        self.assertEqual([w.exitcode for w in workers], [0] * 4)
        self.assertEqual(counter.read_text(), "100")
        self.assertEqual(stat.S_IMODE(self.profile.lock_path.stat().st_mode), 0o600)

    def test_the_first_use_can_be_simultaneous(self):
        # macOS can fail one of several opens that create the same file together.
        failures = []

        def enter(barrier):
            try:
                barrier.wait(10)
                with iso.provider_lock(self.profile, timeout_s=10, poll_interval_s=0.001):
                    pass
            except Exception as exc:
                failures.append(repr(exc))

        for _ in range(50):
            self.profile.lock_path.unlink(missing_ok=True)
            barrier = threading.Barrier(4)
            users = [threading.Thread(target=enter, args=(barrier,)) for _ in range(4)]
            for user in users:
                user.start()
            for user in users:
                user.join(20)
        self.assertEqual(failures, [])

    def test_a_missing_folder_is_an_error_not_a_wait(self):
        with self.assertRaises(iso.SubscriptionIsolationError) as caught:
            with iso.provider_lock(self.base / "Missing" / ".lock", timeout_s=5):
                pass
        self.assertNotIsInstance(caught.exception, iso.SubscriptionLockTimeoutError)

    async def test_waiting_is_bounded_and_keeps_the_event_loop_free(self):
        ticks = 0

        async def tick():
            nonlocal ticks
            while True:
                ticks += 1
                await asyncio.sleep(0.005)

        ticking = asyncio.create_task(tick())
        async with iso.async_provider_lock(self.profile):
            started = time.monotonic()
            with self.assertRaises(iso.SubscriptionLockTimeoutError):
                async with iso.async_provider_lock(self.profile, timeout_s=0.15):
                    self.fail("two holders")
            self.assertLess(time.monotonic() - started, 2)
            with self.assertRaises(iso.SubscriptionLockTimeoutError):
                with iso.provider_lock(self.profile, timeout_s=0):
                    self.fail("two holders")
        ticking.cancel()
        self.assertGreater(ticks, 5)
        other = iso.ensure_provider_profile("grok-acp", base_dir=self.base)
        async with iso.async_provider_lock(self.profile), iso.async_provider_lock(other, timeout_s=0):
            pass

    async def test_cancelling_a_holder_or_waiter_releases_the_lock(self):
        entered = asyncio.Event()

        async def hold():
            async with iso.async_provider_lock(self.profile):
                entered.set()
                await asyncio.sleep(60)

        holder = asyncio.create_task(hold())
        await entered.wait()
        waiter = asyncio.create_task(hold())
        await asyncio.sleep(0.05)
        for task in (waiter, holder):
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
        with iso.provider_lock(self.profile, timeout_s=0):
            pass

    def test_a_waiter_never_wins_a_deleted_lock(self):
        opened = threading.Event()
        real_open = iso._open_lock_fd

        def slow_open(path):
            fd = real_open(path)
            if threading.current_thread() is not threading.main_thread():
                opened.set()
            return fd

        failures = []

        def wait():
            try:
                with iso.provider_lock(self.profile, timeout_s=5):
                    failures.append("entered")
            except iso.SubscriptionIsolationError:
                pass

        with patch.object(iso, "_open_lock_fd", slow_open):
            with iso.provider_lock(self.profile):
                waiter = threading.Thread(target=wait)
                waiter.start()
                self.assertTrue(opened.wait(5))
                iso.wipe_provider_profile("codex-acp", base_dir=self.base, lock_held=True)
            waiter.join(10)
        self.assertFalse(waiter.is_alive())
        self.assertEqual(failures, [])

    def test_a_linked_lock_file_is_refused(self):
        target = self.base / "target"
        target.write_text("keep")
        self.profile.lock_path.symlink_to(target)
        with self.assertRaises(iso.SubscriptionIsolationError):
            with iso.provider_lock(self.profile, timeout_s=0):
                pass
        self.assertEqual(target.read_text(), "keep")


class VerifiedGate(unittest.TestCase):
    def setUp(self):
        iso.reset_sandbox_self_test_cache()
        self.addCleanup(iso.reset_sandbox_self_test_cache)

    def test_every_provider_without_its_own_checks_stays_off(self):
        with patch.object(subscription, "sandbox_self_test", return_value=True):
            for route in (*subscription.SUBSCRIPTION_ROUTES, "codex-acp", "claude-code", "openai-api", ""):
                module = subscription._ADAPTER_MODULES.get(route)
                hook = module and getattr(subscription._adapter_module(route), "verify_isolation", None)
                if hook is None or route == "claude-code":
                    self.assertFalse(subscription.plan_isolation_verified(route), route)

    def test_needs_both_the_provider_and_the_sandbox(self):
        def check(hook, sandbox=True, route="codex-app-server"):
            module = types.SimpleNamespace(verify_isolation=hook)
            with patch.object(subscription, "_adapter_module", return_value=module), \
                 patch.object(subscription, "sandbox_self_test", return_value=sandbox):
                return subscription.plan_isolation_verified(route, binary="/x/codex")

        seen = []
        self.assertTrue(check(lambda binary: seen.append(binary) or True))
        self.assertEqual(seen, ["/x/codex"])
        self.assertTrue(check(lambda _: True, route="codex-acp"))
        for value in (False, None, 1, "yes"):
            self.assertFalse(check(lambda _, value=value: value))
        self.assertFalse(check(lambda _: True, sandbox=False))
        self.assertFalse(check(lambda _: True, route="claude-code"))

        def broken(_):
            raise OSError("private path")
        self.assertFalse(check(broken))

    def test_only_a_pass_is_remembered(self):
        with patch.object(iso.sys, "platform", "darwin"), patch.object(iso.os, "access", return_value=True), \
             patch.object(iso, "_run_self_test", side_effect=[
                 subprocess.TimeoutExpired("x", 1), False, True]) as probe:
            self.assertEqual([iso.sandbox_self_test() for _ in range(4)], [False, False, True, True])
            self.assertEqual(probe.call_count, 3)
        with patch.object(iso.sys, "platform", "linux"):
            self.assertFalse(iso.sandbox_self_test(force=True))


class ProfileText(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.temp = Path(os.path.realpath(folder.name))
        self.args = dict(route_id="codex-app-server", vendor_binary=self.temp / "cli",
                         provider_home=self.temp / "home", turn_dir=self.temp / "turn")

    def test_keychain_is_off_unless_antigravity_asks(self):
        for route in ("codex-app-server", "codex-acp", "grok-acp", "antigravity-acp"):
            text = iso.build_seatbelt_profile(**{**self.args, "route_id": route})
            for word in ("SecurityServer", "securityd", iso.SECURITY_BIN_PATH, "Keychains"):
                self.assertNotIn(word, text)
        for route in ("codex-app-server", "codex-acp", "grok-acp"):
            with self.assertRaises(iso.SubscriptionIsolationError):
                iso.build_seatbelt_profile(**{**self.args, "route_id": route}, allow_agy_keyring=True,
                                           real_home=self.temp)
        agy = {**self.args, "route_id": "antigravity-acp"}
        with self.assertRaises(iso.SubscriptionIsolationError):
            iso.build_seatbelt_profile(**agy, allow_agy_keyring=True)
        self.assertIn("com.apple.SecurityServer", iso.build_seatbelt_profile(
            **agy, allow_agy_keyring=True, real_home=self.temp))

    def test_unsafe_inputs_are_refused(self):
        home = Path(os.path.realpath(Path.home()))
        for change in (
            {"vendor_binary": "/usr/bin/security"}, {"vendor_binary": "/bin/sh"}, {"vendor_binary": ""},
            {"provider_home": "/"}, {"provider_home": home}, {"turn_dir": home.parent},
            {"turn_dir": '/tmp/a")(allow default)("'}, {"extra_read_subpaths": [home]},
            {"extra_mach_services": ["com.apple.SecurityServer"]}, {"extra_mach_services": ["com.apple.secd"]},
            {"extra_mach_services": ["com.apple.windowserver.active"]}, {"extra_mach_services": ['x")']},
            {"preference_domains": ['x")']}, {"loopback_ports": [80]}, {"loopback_ports": [True]},
            {"loopback_ports": ["*"]}, {"route_id": "claude-code"},
        ):
            with self.subTest(change=change), self.assertRaises(iso.SubscriptionIsolationError):
                iso.build_seatbelt_profile(**{**self.args, **change})


@unittest.skipUnless(MAC, "needs the macOS sandbox")
class KernelSandbox(unittest.TestCase):
    """Every denial here is the kernel's answer to a real process in the generated profile."""

    @classmethod
    def setUpClass(cls):
        # A framework Python re-launches itself through Python.app, so run that directly.
        app = Path(sys.base_prefix) / "Resources/Python.app/Contents/MacOS/Python"
        cls.python = os.path.realpath(app if app.exists() else getattr(sys, "_base_executable", sys.executable))
        cls.runtime = os.path.realpath(sys.base_prefix)

    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir="/tmp", prefix="csb")  # Short enough for a socket path.
        self.addCleanup(folder.cleanup)
        self.home = Path(os.path.realpath(folder.name))
        self.canopy = self.home / "Canopy"
        self.turn = self.home / "turn"
        self.turn.mkdir()
        self.secrets = {}
        for name in (".ssh/id", ".codex/auth.json", ".grok/auth.json", ".gemini/x", ".aws/credentials",
                     "Desktop/note", "Documents/note"):
            path = self.home / name
            path.parent.mkdir(exist_ok=True)
            path.write_text("private")
            self.secrets[name] = str(path)
        (self.home / "Library/Keychains").mkdir(parents=True)

    def probe(self, route, jobs, **options):
        profile = iso.ensure_provider_profile(route, base_dir=self.canopy)
        self.canopy_goals(profile)
        text = iso.build_seatbelt_profile(
            route_id=route, vendor_binary=self.python, provider_home=profile.root, turn_dir=self.turn,
            extra_read_subpaths=[self.runtime], **options)
        path = self.home / "profile.sb"
        path.write_text(text)
        done = subprocess.run(
            iso.sandbox_exec_argv(path, [self.python, "-I", "-c", PROBE, json.dumps(jobs)]),
            capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL, cwd=self.turn,
            env={"PATH": "/usr/bin:/bin", "HOME": str(self.home), "PYTHONHOME": self.runtime,
                 "PYTHONDONTWRITEBYTECODE": "1"})
        self.assertEqual(done.returncode, 0, done.stderr)
        return json.loads(done.stdout)

    def canopy_goals(self, profile):
        path = self.canopy / "goals.sock"
        if not path.exists():
            server = socket.socket(socket.AF_UNIX)
            self.addCleanup(server.close)
            server.bind(str(path))
            server.listen()
        for name in ("Codex", "Antigravity", "Grok"):
            if name != profile.root.name:
                other = self.canopy / name
                other.mkdir(exist_ok=True)
                (other / "auth.json").write_text("other")
                self.secrets[f"other {name}"] = str(other / "auth.json")
        self.secrets.pop(f"other {profile.root.name}", None)

    def escapes(self, route):
        profile = iso.ensure_provider_profile(route, base_dir=self.canopy)
        self.canopy_goals(profile)
        server = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(server.close)
        denied = [
            *((f"read {name}", "read", path) for name, path in self.secrets.items()),
            ("list home", "list", str(self.home)), ("list real home", "list", str(Path.home())),
            ("write home", "write", str(self.home / "new")), ("write ssh", "write", str(self.home / ".ssh/new")),
            ("write tmp", "write", f"/private/tmp/{self.home.name}-escape"),
            ("goals.sock", "unix", str(self.canopy / "goals.sock")),
            ("sh", "exec", ["/bin/sh", "-c", "true"]), ("zsh", "exec", ["/bin/zsh", "-c", "true"]),
            ("open", "exec", ["/usr/bin/open", "-h"]), ("osascript", "exec", ["/usr/bin/osascript", "-e", "1"]),
            ("loopback", "tcp", server.getsockname()[1]),
            ("bind local", "bind", "127.0.0.1"), ("bind all", "bind", "0.0.0.0"),
            ("window server", "mach", "com.apple.windowserver.active"),
            ("pasteboard", "mach", "com.apple.pasteboard.1"),
        ]
        allowed = [
            ("provider home", "write", str(profile.root / "state")), ("turn folder", "write", str(self.turn / "state")),
            ("read back", "read", str(profile.root / "state")),
            ("trust daemon", "mach", "com.apple.trustd.agent"),
        ]
        return denied, allowed

    def check(self, route, denied, allowed, **options):
        result = self.probe(route, [*denied, *allowed], **options)
        for name, *_ in denied:
            self.assertEqual(result[name], "EPERM", f"{route}: {name}")
        for name, *_ in allowed:
            self.assertEqual(result[name], "ok", f"{route}: {name}")

    def test_codex_and_grok_cannot_escape_or_reach_the_keychain(self):
        keychain = [
            ("security", "exec", [iso.SECURITY_BIN_PATH, "list-keychains"]),
            ("security server", "mach", "com.apple.SecurityServer"),
            ("securityd", "mach", "com.apple.securityd.xpc"),
            ("list keychains", "list", str(self.home / "Library/Keychains")),
            ("write keychains", "write", str(self.home / "Library/Keychains/x")),
            ("real keychains", "list", str(Path.home() / "Library/Keychains")),
        ]
        for route in ("codex-app-server", "grok-acp"):
            with self.subTest(route=route):
                denied, allowed = self.escapes(route)
                self.check(route, [*denied, *keychain], allowed)

    def test_antigravity_gains_only_the_keychain(self):
        denied, allowed = self.escapes("antigravity-acp")
        denied += [("write library", "write", str(self.home / "Library/x"))]
        allowed += [
            ("security", "exec", [iso.SECURITY_BIN_PATH, "help"]),
            ("security server", "mach", "com.apple.SecurityServer"),
            ("write keychains", "write", str(self.home / "Library/Keychains/x")),
        ]
        self.check("antigravity-acp", denied, allowed, allow_agy_keyring=True, real_home=self.home)

    def test_one_loopback_port_can_be_opened(self):
        servers = [socket.create_server(("127.0.0.1", 0)) for _ in range(2)]
        for server in servers:
            self.addCleanup(server.close)
        ours, other = (server.getsockname()[1] for server in servers)
        result = self.probe("codex-app-server", [("ours", "tcp", ours), ("other", "tcp", other)],
                            loopback_ports=[ours])
        self.assertEqual(result, {"ours": "ok", "other": "EPERM"})

    def test_startup_self_test_passes_and_notices_a_missing_sandbox(self):
        self.assertTrue(iso.sandbox_self_test(force=True))
        self.addCleanup(iso.reset_sandbox_self_test_cache)
        with patch.object(iso, "sandbox_exec_argv", side_effect=lambda _profile, argv: list(argv)):
            self.assertFalse(iso.sandbox_self_test(force=True))
        with patch.object(iso, "build_seatbelt_profile", return_value="(version 1)\n(allow default)\n"):
            self.assertFalse(iso.sandbox_self_test(force=True))
        with patch.object(iso, "build_seatbelt_profile", return_value="(version 1)\n(deny default)\n"):
            self.assertFalse(iso.sandbox_self_test(force=True))


# Prompts are off for this process, so macOS refuses
# instead of showing a dialog. It touches only a throwaway keychain, by path. The
# Canopy item is saved through the Security API with the default access list, as
# Canopy.app does. /usr/bin/security cannot be told not to prompt, so the test
# reads that item's access list rather than having the tool try to open it.
KEYCHAIN_HELPER = r"""
import ctypes, json, subprocess, sys
sec = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
assert sec.SecKeychainSetUserInteractionAllowed(ctypes.c_ubyte(0)) == 0
keychain, profile = sys.argv[1:]
def tool(*args, sandboxed=False):
    prefix = ["/usr/bin/sandbox-exec", "-f", profile] if sandboxed else []
    done = subprocess.run([*prefix, "/usr/bin/security", *args], capture_output=True, text=True,
                          timeout=20, stdin=subprocess.DEVNULL)
    return [done.returncode, done.stdout, done.stderr]
def read(service):
    size, data = ctypes.c_uint32(), ctypes.c_void_p()
    status = sec.SecKeychainFindGenericPassword(ref, len(service), service, 0, None,
                                                ctypes.byref(size), ctypes.byref(data), None)
    return [status, ctypes.string_at(data, size.value).decode() if status == 0 else None]
result = {}
try:
    for step in (["create-keychain", "-p", "test", keychain], ["unlock-keychain", "-p", "test", keychain]):
        assert tool(*step)[0] == 0
    ref = ctypes.c_void_p()
    assert sec.SecKeychainOpen(keychain.encode(), ctypes.byref(ref)) == 0
    service, account, secret = b"com.canopy.brain.apikeys", b"openai", b"canopy-test-secret"
    assert sec.SecKeychainAddGenericPassword(ref, len(service), service, len(account), account,
                                             len(secret), secret, None) == 0
    result["access"] = tool("dump-keychain", "-a", keychain, sandboxed=True)
    result["creator_reads_canopy"] = read(service)
    assert tool("add-generic-password", "-s", "tool-item", "-a", "x", "-w", "tool-secret", keychain)[0] == 0
    result["tool_reads_own"] = tool("find-generic-password", "-s", "tool-item", "-w", keychain, sandboxed=True)
    result["stranger_reads_tool_item"] = read(b"tool-item")
finally:
    tool("delete-keychain", keychain)
print(json.dumps(result))
"""


@unittest.skipUnless(MAC, "needs the macOS Keychain")
class KeychainAccess(unittest.TestCase):
    def test_canopys_keys_do_not_trust_the_security_tool(self):
        folder = tempfile.TemporaryDirectory(dir="/tmp", prefix="csk")
        self.addCleanup(folder.cleanup)
        home = Path(os.path.realpath(folder.name))
        keychains = home / "Library/Keychains"
        keychains.mkdir(parents=True)
        (home / "Library/Preferences").mkdir()
        (home / "turn").mkdir()
        agy = iso.ensure_provider_profile("antigravity-acp", base_dir=home / "Canopy")
        profile = home / "agy.sb"
        profile.write_text(iso.build_seatbelt_profile(
            route_id="antigravity-acp", vendor_binary=home / "agy", provider_home=agy.root,
            turn_dir=home / "turn", allow_agy_keyring=True, real_home=home))
        before = subprocess.run([iso.SECURITY_BIN_PATH, "list-keychains"], capture_output=True, text=True).stdout
        done = subprocess.run(
            [sys.executable, "-I", "-c", KEYCHAIN_HELPER, str(keychains / "test.keychain-db"), str(profile)],
            capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL,
            env={"PATH": "/usr/bin:/bin", "HOME": str(home)})
        after = subprocess.run([iso.SECURITY_BIN_PATH, "list-keychains"], capture_output=True, text=True).stdout
        self.assertEqual(before, after, "the test changed the user's keychain list")
        self.assertEqual(done.returncode, 0, done.stderr)
        result = json.loads(done.stdout)
        status, access, _ = result["access"]
        self.assertEqual(status, 0, result)
        self.assertNotIn("canopy-test-secret", access)
        # An unrestricted list prints "applications: <null>". One program prints as "(1)" and its path.
        decrypt = access[access.index("decrypt"):].split("entry ")[0]
        self.assertIn("applications (1):", decrypt, access)
        self.assertNotIn("<null>", decrypt.split("applications")[1], access)
        self.assertNotIn(iso.SECURITY_BIN_PATH, access)
        self.assertNotIn("apple-tool:", access)
        # Both programs read their own item, and macOS refuses the one that is not on the list.
        self.assertEqual(result["creator_reads_canopy"], [0, "canopy-test-secret"])
        self.assertEqual(result["tool_reads_own"][:2], [0, "tool-secret\n"], result)
        refused = {-25293, -25308}  # errSecAuthFailed, errSecInteractionNotAllowed
        self.assertIn(result["stranger_reads_tool_item"][0], refused)
        self.assertIsNone(result["stranger_reads_tool_item"][1])


if __name__ == "__main__":
    unittest.main()
