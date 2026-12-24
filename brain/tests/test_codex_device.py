import asyncio
import os
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from canopy_brain import codex_device as device, codex_profile as profile, plan_proxy, subscription
from canopy_brain import subscription_codex as codex


class DeviceTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.object(profile, "root", return_value=self.base))

    def test_closed_routes_and_changed_binary(self):
        for route in ("claude-code", "grok-acp", "antigravity-acp"):
            self.assertFalse(subscription.plan_isolation_verified(route))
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
            self.assertEqual(await device.session("logout", self.fail), "local_only")
        self.assertFalse(Path(owner.name).exists())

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
