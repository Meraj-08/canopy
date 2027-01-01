import asyncio
import json
import signal
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from canopy_brain import codex_device as device, codex_profile as profile, connections, plan_proxy, subscription
from canopy_brain import subscription_codex as codex


class DeviceTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.object(profile, "root", return_value=self.base))

    def test_closed_routes_and_changed_binary(self):
        for route in ("claude-code", "grok-acp"):
            self.assertFalse(subscription.plan_isolation_verified(route))
        self.assertFalse(subscription.plan_isolation_verified("antigravity-acp", binary="/bin/true"))
        self.assertFalse(profile.checked_binary("/bin/true"))

    @unittest.skipUnless(os.name == "posix", "directory locking")
    def test_private_folder_lock_reopen_and_removal(self):
        owner = profile.Profile()
        owner.prepare(b"fixture")
        with self.assertRaises(subscription.SubscriptionError):
            profile.Profile()
        fixture = Path(owner.name) / "test"
        fixture.touch()
        root = Path(owner.name)
        account = root / "home/.codex/auth.json"
        account.touch()
        (root / "home/.codex/stale").touch()
        with self.assertRaises(subscription.SubscriptionError):
            profile.Profile()
        self.assertTrue(fixture.exists())
        owner.cleanup()
        reopened = profile.Profile()
        self.assertFalse(fixture.exists())
        self.assertTrue(account.exists())
        self.assertFalse((account.parent / "stale").exists())
        self.assertFalse(owner.catalog.exists())
        (root / "leftover").touch()
        reopened.prepare(b"new")
        self.assertFalse((root / "leftover").exists())
        reopened.erase()
        reopened.cleanup()
        self.assertFalse(fixture.exists())

    @unittest.skipUnless(os.name == "posix", "directory locking")
    async def test_logout_removes_local_profile_after_update(self):
        owner = profile.Profile()
        owner.cleanup()
        with patch.object(codex, "plan_isolation_verified", return_value=False):
            with self.assertRaises(subscription.SubscriptionError) as error:
                await codex.logout(env={"HOME": str(self.base)})
        self.assertEqual(error.exception.code, "local_only")
        self.assertFalse(Path(owner.name).exists())

    @unittest.skipUnless(os.name == "posix", "directory locking")
    async def test_reopen_after_killed_owner_and_cleanup_links(self):
        script = """
from canopy_brain import codex_profile as profile
from pathlib import Path
import sys, time
profile.root = lambda: Path(sys.argv[1])
owner = profile.Profile()
owner.prepare(b'fixture')
root = Path(owner.name)
(root / 'home/.codex/auth.json').write_bytes(b'fixture')
(root / 'planner-test').mkdir()
(root / 'planner-test/frame_0.png').write_bytes(b'synthetic')
print('ready', flush=True)
time.sleep(10)
"""
        child = await asyncio.create_subprocess_exec(
            sys.executable, "-c", script, str(self.base), stdout=asyncio.subprocess.PIPE,
        )
        root = self.base / "Codex"
        picture = root / "planner-test/frame_0.png"
        auth = root / "home/.codex/auth.json"
        try:
            self.assertEqual(await asyncio.wait_for(child.stdout.readline(), 5), b"ready\n")
            with self.assertRaises(subscription.SubscriptionError):
                profile.Profile()
            self.assertTrue(picture.exists())
        finally:
            if child.returncode is None:
                child.kill()
            await child.wait()
        outside = self.base / "outside"
        outside.write_bytes(b"untouched")
        (root / "link").symlink_to(outside)
        owner = profile.Profile()
        try:
            owner.prepare(b"new")
            self.assertFalse(picture.exists())
            self.assertFalse((root / "link").is_symlink())
            self.assertEqual(auth.read_bytes(), b"fixture")
            picture.parent.mkdir()
            picture.touch()
        finally:
            owner.cleanup()
        self.assertFalse(picture.exists())
        self.assertEqual(auth.read_bytes(), b"fixture")
        self.assertEqual(outside.read_bytes(), b"untouched")

    @unittest.skipUnless(os.name == "posix", "directory locking")
    def test_sign_in_symlink_refuses_and_releases_lock(self):
        owner = profile.Profile()
        owner.prepare(b"fixture")
        auth = Path(owner.name) / "home/.codex/auth.json"
        outside = self.base / "external"
        outside.write_bytes(b"untouched")
        auth.symlink_to(outside)
        with self.assertRaises(subscription.SubscriptionError):
            owner.cleanup()
        reopened = profile.Profile()
        try:
            with self.assertRaises(subscription.SubscriptionError):
                reopened.prepare(b"new")
        finally:
            reopened.erase()
            reopened.cleanup()
        self.assertEqual(outside.read_bytes(), b"untouched")

    @unittest.skipUnless(os.name == "posix", "process signals and directory locks")
    async def test_guard_deadline_and_stop_kill_child_before_cleanup(self):
        for mode in ("second_response", "tool", "timeout", "stop"):
            with self.subTest(mode=mode):
                owner = profile.Profile()
                owner.prepare(b"fixture")
                root = Path(owner.name)
                picture = root / "planner-test/frame_0.png"
                picture.parent.mkdir()
                picture.touch()
                auth = root / "home/.codex/auth.json"
                auth.write_bytes(b"fixture")
                frames = []
                if mode == "second_response":
                    # No raw items or tool events. Only the second response can stop this child.
                    frames = [{"method": "rawResponse/completed", "params": {}}] * 2
                elif mode == "tool":
                    frames = [{"method": "rawResponseItem/completed", "params": {"item": {"type": "function_call"}}}]
                script = "import time; print(" + repr("\n".join(map(json.dumps, frames))) + ", flush=True); time.sleep(5)"
                async with plan_proxy.PlanProxy() as proxy:
                    proc = await proxy.spawn(sys.executable, "-c", script, stdout=asyncio.subprocess.PIPE)
                    client = codex.CodexAppServerClient(codex.SubprocessCodexTransport(proc, proxy))
                    adapter = codex.make_adapter()
                    adapter._client, adapter._workdir = client, owner
                    async with adapter:
                        if frames:
                            await asyncio.wait_for(proc.wait(), 2)
                            self.assertTrue(client.tool_event_seen)
                            self.assertFalse(proxy.active)
                        else:
                            adapter._turn_timeout_s = 0.1
                            waiting = asyncio.Event()
                            with patch.object(adapter, "discover", side_effect=waiting.wait):
                                task = asyncio.create_task(adapter.complete(
                                    model="gpt-6-sol", system="fixture", user="fixture", images=[],
                                ))
                                if mode == "stop":
                                    await asyncio.sleep(0)
                                    task.cancel()
                                    with self.assertRaises(asyncio.CancelledError):
                                        await task
                                else:
                                    with self.assertRaises(subscription.SubscriptionError) as error:
                                        await task
                                    self.assertEqual(error.exception.code, "timeout")
                                self.assertFalse(proxy.active)
                        self.assertEqual(proc.returncode, -signal.SIGKILL)
                    self.assertFalse(picture.exists())
                    self.assertEqual(auth.read_bytes(), b"fixture")

    async def test_unapproved_account_stops_before_preflight_thread(self):
        adapter = codex.make_adapter()
        client = AsyncMock()
        client.request.return_value = {"workspaceRouting": {
            "backendOrigin": "https://us.chatgpt.com", "chatgptAccountId": "private-fixture",
        }}
        with self.assertRaises(subscription.SubscriptionError) as error:
            await adapter._preflight(client, str(self.base))
        self.assertEqual(error.exception.code, "account_address_unsupported")
        self.assertNotIn("private-fixture", str(error.exception))
        self.assertEqual(client.request.await_count, 1)
        self.assertEqual(client.request.await_args.args[0], "account/read")

    async def test_routing_refusal_survives_account_discovery(self):
        adapter = AsyncMock()
        route = SimpleNamespace(id="codex-app-server", provider="openai")
        adapter.discover.side_effect = subscription.SubscriptionError("account_address_unsupported", "fixture")
        with patch.object(codex, "resolve_codex_binary", return_value="/fixture"), \
                patch.object(subscription, "plan_isolation_verified", return_value=True), \
                patch.object(codex, "make_adapter", return_value=adapter):
            row = await connections._subscription(route, route.id, False, {})
        self.assertEqual(row.code, "account_address_unsupported")
        self.assertFalse(row.usable)
        adapter.aclose.assert_awaited_once()
        adapter.complete.assert_not_called()

    async def test_device_only_and_unexpected_page(self):
        for page, code, ok in [(device.PAGE, "DEMO-ONLY", True),
                               ("https://example.invalid/", "DEMO-ONLY", False),
                               (device.PAGE, "bad\ncode", False)]:
            adapter = AsyncMock()
            adapter._ensure_connected.return_value.request.return_value = {"account": None}
            adapter._read_account.return_value = {"account": None}
            async def start(*, mode, on_device_code, timeout_s):
                self.assertEqual(mode, "chatgptDeviceCode")
                await on_device_code(page, code)
            adapter.start_login.side_effect = start
            sent = []
            with patch.object(codex, "make_adapter", return_value=adapter):
                if ok:
                    self.assertEqual(await device.session("login", sent.append), "signed_in")
                    self.assertEqual(sent, [{"page": page, "code": code}])
                else:
                    with self.assertRaises(subscription.SubscriptionError):
                        await device.session("login", sent.append)
                    self.assertEqual(sent, [])
                self.assertEqual(adapter.erase_on_close, not ok)

    async def test_browser_sign_in_passes_on_only_openais_page(self):
        good = ("https://auth.openai.com/oauth/authorize?response_type=code&client_id=fixture"
                "&redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback&code_challenge=x"
                "&code_challenge_method=S256&state=fixture")
        bad = [
            good.replace("https://", "http://"),
            good.replace("auth.openai.com", "auth.openai.com.example.invalid"),
            good.replace("auth.openai.com", "user@auth.openai.com"),
            good.replace("auth.openai.com", "chatgpt.com"),
            good.replace("/oauth/authorize", "/log-in"),
            good.replace("127.0.0.1%3A1455", "example.invalid%3A1455"),
            good.replace("127.0.0.1%3A1455", "user%40127.0.0.1%3A1455"),
            good.replace("127.0.0.1%3A1455", "127.0.0.1%3Anope"),
            good + "&redirect_uri=http%3A%2F%2Fexample.invalid%2Fauth%2Fcallback",
            good.replace("&code_challenge_method=S256", ""),
            good.replace("response_type=code", "response_type=token"),
            good + "&x=\u202e", good + "&pad=" + "a" * 4096, "",
        ]
        for page, ok in [(good, True), *((page, False) for page in bad)]:
            with self.subTest(page=page[:80]):
                adapter = AsyncMock()
                adapter._read_account.return_value = {"account": None}

                async def start(*, mode, on_auth_url, timeout_s):
                    self.assertEqual(mode, "chatgpt")
                    await on_auth_url(page)
                adapter.start_login.side_effect = start
                sent = []
                with patch.object(codex, "make_adapter", return_value=adapter):
                    if ok:
                        self.assertEqual(await device.session("browser", sent.append), "signed_in")
                        self.assertEqual(sent, [{"page": page}])
                    else:
                        with self.assertRaises(subscription.SubscriptionError) as error:
                            await device.session("browser", sent.append)
                        self.assertNotIn("fixture", error.exception.detail)
                        self.assertEqual(sent, [])
                # A sign-in that did not finish leaves nothing behind.
                self.assertEqual(adapter.erase_on_close, not ok)

    async def test_an_existing_sign_in_opens_no_page(self):
        adapter = AsyncMock()
        adapter._read_account.return_value = {"account": {"type": "chatgpt"}}
        with patch.object(codex, "make_adapter", return_value=adapter):
            self.assertEqual(await device.session("browser", self.fail), "already_signed_in")
        adapter.start_login.assert_not_called()
        self.assertFalse(adapter.erase_on_close)

    async def test_live_sign_in_needs_the_matching_page_callback(self):
        async def unused(*_):
            self.fail("opened")
        for options in ({"mode": "chatgpt"}, {"mode": "chatgpt", "on_device_code": unused},
                        {"mode": "chatgptDeviceCode", "on_auth_url": unused}, {"mode": "apiKey"}):
            with self.assertRaises(subscription.SubscriptionError) as error:
                await codex.make_adapter("codex-app-server").start_login(**options)
            self.assertEqual(error.exception.code, "unsupported")

    async def test_missing_inventory_blocks_login_before_launch(self):
        with patch.object(codex, "plan_isolation_verified", return_value=True), \
                patch.object(codex.CodexSubscriptionAdapter, "_resolve_binary", return_value="/bin/true"), \
                patch.object(codex.codex_inventory, "catalog_bytes", side_effect=subscription.tools_unverified("codex-acp")), \
                patch.object(codex.Profile, "__init__") as profile:
            with self.assertRaises(subscription.SubscriptionError) as failure:
                await device.session("login", self.fail)
            self.assertEqual(failure.exception.code, "tools_unverified")
            profile.assert_not_called()

    @unittest.skipUnless(codex.checked_binary(shutil.which("codex")), "requires the reviewed macOS and Codex")
    async def test_real_launcher_unsigned_reopens_only_private_home(self):
        async def endpoint(reader, writer):
            writer.close()

        async with await asyncio.start_server(endpoint, "127.0.0.1", 0) as listener:
            async def connect(host):
                self.assertEqual(host, "chatgpt.com")
                return await asyncio.open_connection("127.0.0.1", listener.sockets[0].getsockname()[1])
            with patch.object(plan_proxy, "_connect", connect):
                for _ in range(2):
                    async with codex.make_adapter("codex-app-server") as adapter:
                        client = await adapter._ensure_connected()
                        self.assertFalse(client.tool_event_seen)
                        self.assertEqual(Path(adapter._workdir.name), self.base / "Codex")
                    self.assertFalse(adapter._proxy.active)
                    self.assertFalse(adapter._proxy.refused)
