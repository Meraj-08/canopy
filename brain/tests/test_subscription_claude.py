"""Offline tests for the fail-closed Claude Code subscription adapter."""

from __future__ import annotations

import os
import stat
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from canopy_brain import subscription_claude as mod
from canopy_brain.provider_routes import Billing, Identity, RouteRequest, select_route


class ClaudeSubscriptionComplianceTests(unittest.IsolatedAsyncioTestCase):
    async def test_discover_complete_and_login_fail_closed_without_subprocesses(self):
        env_with_key = {"ANTHROPIC_API_KEY": "sk-ant-secret-do-not-use"}
        with (
            patch.dict(os.environ, env_with_key, clear=False),
            patch("asyncio.create_subprocess_exec") as mock_exec,
            patch("asyncio.create_subprocess_shell") as mock_shell,
        ):
            with self.assertRaises(mod.SubscriptionError) as login_err:
                await mod.login("claude-code")
            self.assertEqual(login_err.exception.code, "unsupported")
            self.assertNotIn("sk-ant-secret", login_err.exception.detail)

            async with mod.make_adapter("claude-code") as adapter:
                with self.assertRaises(mod.SubscriptionError) as discover_err:
                    await adapter.discover()
                self.assertEqual(discover_err.exception.code, "unsupported")

                with self.assertRaises(mod.SubscriptionError) as complete_err:
                    await adapter.complete(
                        model="claude-sonnet-4-5",
                        system="system",
                        user="focus #1",
                        images=[],
                    )
                self.assertEqual(complete_err.exception.code, "unsupported")

            mock_exec.assert_not_called()
            mock_shell.assert_not_called()

    async def test_all_supported_route_aliases_fail_closed_and_unknown_rejected(self):
        for route_id in mod.SUPPORTED_ROUTE_IDS:
            with self.subTest(route_id=route_id):
                adapter = mod.make_adapter(route_id)
                self.assertEqual(adapter.route_id, route_id)
                with self.assertRaises(mod.SubscriptionError) as caught:
                    await adapter.discover()
                self.assertEqual(caught.exception.code, "unsupported")
                await adapter.aclose()

        with self.assertRaises(mod.SubscriptionError) as unknown:
            mod.make_adapter("unknown-claude-route")
        self.assertEqual(unknown.exception.code, "unknown_route")

        with self.assertRaises(mod.SubscriptionError) as unknown_login:
            await mod.login("unknown-claude-route")
        self.assertEqual(unknown_login.exception.code, "unknown_route")

    async def test_inspect_status_reports_compliance_and_official_docs(self):
        status = await mod.inspect_status(route_id="claude-code")
        self.assertFalse(status.supported)
        self.assertFalse(status.available)
        self.assertFalse(status.authenticated)
        self.assertEqual(status.code, "unsupported")
        self.assertEqual(status.recommended_route, "anthropic-api")
        self.assertIsNone(status.binary_installed)
        self.assertIn(
            "https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use",
            status.docs,
        )
        as_dict = status.to_dict()
        self.assertFalse(as_dict["supported"])
        self.assertEqual(as_dict["recommended_route"], "anthropic-api")

    async def test_unavailable_evidence_never_passes_select_route(self):
        evidence = mod.unavailable_evidence("claude-code")
        self.assertFalse(evidence.available)
        self.assertEqual(evidence.models, ())
        self.assertIsNone(evidence.identity)
        self.assertIsNone(evidence.billing)
        self.assertIsNone(evidence.quota_available)
        self.assertFalse(evidence.no_paid_fallback)

        outcome = select_route(
            RouteRequest("claude-code", "claude-sonnet-4-5", Billing.INCLUDED, allow_cloud=True),
            evidence,
        )
        self.assertFalse(outcome.ready)
        self.assertEqual(outcome.code, "unsupported")

    @patch("canopy_brain.external_claude._SYSTEM_BIN_DIRS", ())
    def test_resolve_claude_binary_locates_executable_without_running(self):
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / ".local" / "bin"
            bin_dir.mkdir(parents=True)
            fake_claude = bin_dir / "claude"
            fake_claude.write_text("#!/bin/sh\nexit 99\n", encoding="utf-8")
            os.chmod(fake_claude, stat.S_IRWXU)

            resolved = mod.resolve_claude_binary(env={"PATH": ""}, home=Path(tmp))
            self.assertEqual(resolved, str(fake_claude))

            self.assertEqual(mod.resolve_claude_binary(home=bin_dir, extra_dirs=[bin_dir]), str(fake_claude))
            self.assertIsNone(mod.resolve_claude_binary(home=bin_dir, extra_dirs=["."]))

            # Non-executable file is ignored.
            os.chmod(fake_claude, stat.S_IRUSR | stat.S_IWUSR)
            not_exec = mod.resolve_claude_binary(
                env={"PATH": str(bin_dir)},
                home=Path(tmp),
            )
            self.assertNotEqual(not_exec, str(fake_claude))

    def test_classify_error_sanitizes_provider_payloads_and_secrets(self):
        secret = "sk-ant-oat01-VERYSECRETTOKEN12345"
        cases = (
            ("HTTP 429 rate_limit_error " + secret, "", 429, "quota_exhausted"),
            ("Now using credits extra usage enabled " + secret, "", None, "billing_unverified"),
            ("401 unauthorized token revoked " + secret, "authentication_error", 401, "auth_required"),
            ("Third-party apps not permitted under Consumer Terms " + secret, "", 403, "unsupported"),
            ("unexpected upstream explosion " + secret, "", 500, "unavailable"),
        )
        for msg, err_type, status, expected_code in cases:
            with self.subTest(expected_code=expected_code):
                err = mod.classify_error(msg, error_type=err_type, http_status=status)
                self.assertEqual(err.code, expected_code)
                self.assertNotIn(secret, err.detail)
                self.assertNotIn("sk-ant-", err.detail)


if __name__ == "__main__":
    unittest.main()
