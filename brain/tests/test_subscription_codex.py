"""Offline unit tests for the OpenAI Codex app-server subscription adapter."""

from __future__ import annotations

import asyncio
import json
import os
import plistlib
import stat
import shutil
import sys
import shlex
import subprocess
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from typing import Any
from unittest.mock import AsyncMock, patch

import codex_wire
from canopy_brain import codex_inventory, plan_proxy, subscription_codex as mod
from canopy_brain.provider_routes import Billing, Capability, Identity

PNG_FIXTURE = mod.PNG_SIGNATURE + b"\x00\x00\x00\rIHDRfake-png-bytes"
JPEG_FIXTURE = b"\xff\xd8\xff\xe0\x00\x10JFIFfake-jpeg-bytes"


class FakeCodexTransport:
    """In-memory bidirectional NDJSON fake ``codex app-server``."""

    offline_fixture = True

    def __init__(self, handler) -> None:
        self._handler = handler
        self._incoming: asyncio.Queue[str | None] = asyncio.Queue()
        self.sent_frames: list[dict[str, Any]] = []
        self.closed = False

    def push_frame(self, frame: dict[str, Any]) -> None:
        self._incoming.put_nowait(json.dumps(frame))

    def push_eof(self) -> None:
        self._incoming.put_nowait(None)

    async def send_line(self, line: str) -> None:
        frame = json.loads(line)
        self.sent_frames.append(frame)
        await self._handler(self, frame)

    async def recv_line(self) -> str | None:
        return await self._incoming.get()

    async def aclose(self) -> None:
        if not self.closed:
            self.closed = True
            self._incoming.put_nowait(None)


_DEFAULT = object()


def make_standard_handler(
    *,
    account: Any = _DEFAULT,
    account_after_login: dict[str, Any] | None = None,
    models_pages: list[dict[str, Any]] | None = None,
    rate_limits: dict[str, Any] | None = None,
    rate_limits_error: dict[str, Any] | None = None,
    login_response: dict[str, Any] | None = None,
    login_completion: dict[str, Any] | None = None,
    thread_model_override: str | None = None,
    turn_events: list[dict[str, Any]] | None = None,
    on_turn_start=None,
):
    state = {
        "config": {**mod._EXPECTED_SETTINGS, "features": dict(mod._EXPECTED_FEATURES), "mcp_servers": {}},
        "version": "canopy/0.164.0 (test)",
        "status": {"data": [], "nextCursor": None},
        "logged_in": False,
        "thread_seq": 0,
        "turn_seq": 0,
        "model_calls": 0,
        "cancellations": [],
        "interrupts": [],
        "server_request_replies": [],
        "thread_starts": [],
        "turn_starts": [],
    }
    if account is _DEFAULT:
        account = {"type": "chatgpt"}
    if models_pages is None:
        models_pages = [
            {
                "data": [
                    {
                        "id": "gpt-5.4",
                        "model": "gpt-5.4",
                        "displayName": "GPT-5.4",
                        "hidden": False,
                        "inputModalities": ["text", "image"],
                    },
                    {
                        "id": "gpt-5.4-mini",
                        "model": "gpt-5.4-mini",
                        "displayName": "GPT-5.4 Mini",
                        "hidden": False,
                        "inputModalities": ["text"],
                    },
                    {
                        "id": "internal-hidden",
                        "model": "internal-hidden",
                        "hidden": True,
                        "inputModalities": ["text"],
                    },
                ],
                "nextCursor": None,
            }
        ]
    if rate_limits is None:
        rate_limits = {
            "rateLimits": {
                "limitId": "codex",
                "planType": "plus",
                "primary": {"usedPercent": 25, "windowDurationMins": 300},
                "secondary": {"usedPercent": 10, "windowDurationMins": 10080},
                "credits": {"hasCredits": False, "unlimited": False, "balance": None},
            }
        }

    async def handler(transport: FakeCodexTransport, frame: dict[str, Any]) -> None:
        # Capture replies to server->client requests
        if "method" not in frame and "id" in frame:
            state["server_request_replies"].append(frame)
            return

        method = frame.get("method")
        req_id = frame.get("id")
        params = frame.get("params") or {}

        if method == "initialize":
            transport.push_frame({"id": req_id, "result": {"userAgent": state["version"]}})
            return
        if method == "initialized":
            return
        if method == "config/read":
            transport.push_frame({"id": req_id, "result": {"config": state["config"]}})
            return
        if method == "mcpServerStatus/list":
            state["checked_thread"] = params["threadId"]
            if state["status"] is not None:
                transport.push_frame({"id": req_id, "result": state["status"]})
            return
        if method == "account/read":
            active = account_after_login if (state["logged_in"] and account_after_login is not None) else account
            transport.push_frame({"id": req_id, "result": {"account": active, "requiresOpenaiAuth": True}})
            return
        if method == "model/list":
            idx = min(state["model_calls"], len(models_pages) - 1)
            state["model_calls"] += 1
            transport.push_frame({"id": req_id, "result": models_pages[idx]})
            return
        if method == "account/rateLimits/read":
            if rate_limits_error is not None:
                transport.push_frame({"id": req_id, "error": rate_limits_error})
            else:
                transport.push_frame({"id": req_id, "result": rate_limits})
            return
        if method == "account/login/start":
            resp = (
                login_response
                if login_response is not None
                else {
                    "type": "chatgpt",
                    "loginId": "login-1",
                    "authUrl": "https://auth.openai.com/oauth/authorize?state=abc",
                }
            )
            transport.push_frame({"id": req_id, "result": resp})
            if login_completion is not None:
                if login_completion.get("success") is True:
                    state["logged_in"] = True
                transport.push_frame(
                    {
                        "method": "account/login/completed",
                        "params": login_completion,
                    }
                )
            return
        if method == "account/login/cancel":
            state["cancellations"].append(params)
            transport.push_frame({"id": req_id, "result": {}})
            return
        if method == "thread/start":
            state["thread_seq"] += 1
            state["thread_starts"].append(params)
            tid = f"thread-{state['thread_seq']}"
            confirmed_model = (
                thread_model_override if thread_model_override is not None else params.get("model", "")
            )
            transport.push_frame(
                {
                    "id": req_id,
                    "result": {
                        "thread": {"id": tid},
                        "model": confirmed_model,
                        "modelProvider": "openai",
                    },
                }
            )
            return
        if method == "turn/start":
            state["turn_seq"] += 1
            state["turn_starts"].append(params)
            tid = params["threadId"]
            turn_id = f"turn-{state['turn_seq']}"
            if on_turn_start is not None:
                on_turn_start(params)
            transport.push_frame({"id": req_id, "result": {"turn": {"id": turn_id, "status": "inProgress"}}})
            events = (
                turn_events
                if turn_events is not None
                else [
                    {
                        "method": "item/agentMessage/delta",
                        "params": {"threadId": tid, "turnId": turn_id, "itemId": "msg-1", "delta": 'focus #1\n'},
                    },
                    {
                        "method": "item/agentMessage/delta",
                        "params": {"threadId": tid, "turnId": turn_id, "itemId": "msg-1", "delta": 'done "ok"'},
                    },
                    {
                        "method": "turn/completed",
                        "params": {
                            "threadId": tid,
                            "turn": {"id": turn_id, "status": "completed", "items": []},
                        },
                    },
                ]
            )
            for ev in events:
                rendered = json.loads(
                    json.dumps(ev)
                    .replace("__THREAD_ID__", tid)
                    .replace("__TURN_ID__", turn_id)
                )
                transport.push_frame(rendered)
            return
        if method == "turn/interrupt":
            state["interrupts"].append(params)
            transport.push_frame({"id": req_id, "result": {}})
            return
        transport.push_frame({"id": req_id, "error": {"code": -32601, "message": "method not found"}})

    return handler, state


class CodexEnvAndHelpersTests(unittest.TestCase):
    def test_resolve_codex_binary_finds_user_and_homebrew_locations(self):
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / ".local" / "bin"
            bin_dir.mkdir(parents=True)
            fake_codex = bin_dir / "codex"
            fake_codex.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(fake_codex, stat.S_IRWXU)

            resolved = mod.resolve_codex_binary(env={"PATH": ""}, home=Path(tmp))
            self.assertEqual(resolved, str(fake_codex))

    def test_build_isolated_env_strips_paid_api_keys_and_preserves_codex_home(self):
        base_env = {
            "HOME": "/Users/test",
            "PATH": "/usr/bin:/bin",
            "CODEX_HOME": "/Users/test/.codex-custom",
            "OPENAI_API_KEY": "sk-proj-must-be-stripped",
            "CODEX_API_KEY": "sk-codex-must-be-stripped",
            "OPENAI_BASE_URL": "https://evil.proxy/v1",
            "OPENAI_ORG_ID": "org-123",
            "OPENAI_PROJECT_ID": "proj-123",
            "ANTHROPIC_API_KEY": "sk-ant-123",
            "GEMINI_API_KEY": "AIza-123",
            "LC_ALL": "en_US.UTF-8",
            "SSH_AUTH_SOCK": "/tmp/agent.sock",
        }
        isolated = mod.build_isolated_env("/opt/homebrew/bin/codex", base_env=base_env, home=Path("/Users/test"))
        for forbidden in (
            "OPENAI_API_KEY",
            "CODEX_API_KEY",
            "OPENAI_BASE_URL",
            "OPENAI_ORG_ID",
            "OPENAI_PROJECT_ID",
            "ANTHROPIC_API_KEY",
            "GEMINI_API_KEY",
            "SSH_AUTH_SOCK",
        ):
            self.assertNotIn(forbidden, isolated)
        self.assertEqual(isolated["CODEX_HOME"], "/Users/test/.codex-custom")
        self.assertEqual(isolated["LC_ALL"], "en_US.UTF-8")
        self.assertTrue(isolated["PATH"].startswith("/opt/homebrew/bin"))

    def test_validate_auth_url_allows_only_https_openai_chatgpt_hosts(self):
        self.assertEqual(
            mod.validate_auth_url("https://auth.openai.com/oauth/authorize?code=1"),
            "https://auth.openai.com/oauth/authorize?code=1",
        )
        self.assertEqual(
            mod.validate_auth_url("https://chatgpt.com/auth/device"),
            "https://chatgpt.com/auth/device",
        )
        for bad in (
            "http://auth.openai.com/oauth",
            "https://evil.example.com/auth.openai.com",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "",
        ):
            with self.subTest(bad=bad):
                with self.assertRaises(mod.SubscriptionError) as caught:
                    mod.validate_auth_url(bad)
                self.assertEqual(caught.exception.code, "auth_failed")

    def test_evaluate_rate_limits_and_no_paid_fallback_matrix(self):
        # A zero balance does not establish that automatic reload is disabled.
        ok = mod.evaluate_rate_limits(
            {
                "rateLimits": {
                    "planType": "plus",
                    "primary": {"usedPercent": 40},
                    "secondary": {"usedPercent": 20},
                    "credits": {"hasCredits": False, "unlimited": False, "balance": "0"},
                }
            }
        )
        self.assertTrue(ok.quota_available)
        self.assertFalse(ok.no_paid_fallback)
        self.assertEqual(ok.plan_type, "plus")

        # Exhaustion is known independently of automatic reload.
        exhausted = mod.evaluate_rate_limits(
            {
                "rateLimits": {
                    "primary": {"usedPercent": 100},
                    "credits": {"hasCredits": False, "unlimited": False},
                }
            }
        )
        self.assertIs(exhausted.quota_available, False)
        self.assertFalse(exhausted.no_paid_fallback)

        # rateLimitReachedType set => exhausted
        reached = mod.evaluate_rate_limits(
            {
                "rateLimits": {
                    "primary": {"usedPercent": 50},
                    "rateLimitReachedType": "rate_limit_reached",
                    "credits": {"hasCredits": False, "unlimited": False},
                }
            }
        )
        self.assertIs(reached.quota_available, False)

        # spendControlReached => exhausted
        spend = mod.evaluate_rate_limits(
            {
                "rateLimits": {
                    "primary": {"usedPercent": 50},
                    "spendControlReached": True,
                    "credits": {"hasCredits": False, "unlimited": False},
                }
            }
        )
        self.assertIs(spend.quota_available, False)

        # Paid credits present / unlimited / positive balance / omitted => fail closed no_paid_fallback=False
        for credits_payload in (
            {"hasCredits": True, "unlimited": False, "balance": "10.00"},
            {"hasCredits": False, "unlimited": True},
            {"hasCredits": False, "unlimited": False, "balance": "5.00"},
            None,
        ):
            with self.subTest(credits=credits_payload):
                bucket: dict[str, Any] = {"primary": {"usedPercent": 10}}
                if credits_payload is not None:
                    bucket["credits"] = credits_payload
                res = mod.evaluate_rate_limits({"rateLimits": bucket})
                self.assertTrue(res.quota_available)
                self.assertFalse(res.no_paid_fallback)

        # No windows => quota_available None
        unknown = mod.evaluate_rate_limits(
            {"rateLimits": {"credits": {"hasCredits": False, "unlimited": False}}}
        )
        self.assertIsNone(unknown.quota_available)
        self.assertFalse(unknown.no_paid_fallback)


_read_rate_limits = mod.CodexSubscriptionAdapter._read_rate_limits


async def _verified_billing_fixture(adapter, client):
    quota, invalid = await _read_rate_limits(adapter, client)
    return replace(quota, no_paid_fallback=True), invalid


class CodexSubscriptionAdapterTests(unittest.IsolatedAsyncioTestCase):
    async def test_discover_paginates_models_and_verifies_subscription_and_quota(self):
        pages = [
            {
                "data": [
                    {"id": "gpt-5.4", "model": "gpt-5.4", "hidden": False, "inputModalities": ["text", "image"]},
                    {"id": "hidden-m", "model": "hidden-m", "hidden": True, "inputModalities": ["text"]},
                ],
                "nextCursor": "page-2",
            },
            {
                "data": [
                    {"id": "gpt-5.4-mini", "model": "gpt-5.4-mini", "hidden": False, "inputModalities": ["text"]},
                    {"id": "gpt-5.4", "model": "gpt-5.4", "hidden": False, "inputModalities": ["text", "image"]},
                ],
                "nextCursor": "page-2",  # Repeated cursor must terminate loop safely
            },
        ]
        handler, state = make_standard_handler(models_pages=pages)
        captured_env: list[dict[str, str]] = []

        async def spawn(binary, env, cwd):
            captured_env.append(env)
            return FakeCodexTransport(handler)

        async with mod.make_adapter(
            binary_path="/usr/local/bin/codex",
            base_env={"PATH": "/usr/bin", "OPENAI_API_KEY": "sk-must-drop"},
            transport_factory=spawn,
        ) as adapter:
            evidence = await adapter.discover()

        self.assertTrue(evidence.available)
        self.assertIs(evidence.identity, Identity.SUBSCRIPTION)
        self.assertIs(evidence.billing, Billing.INCLUDED)
        self.assertIs(evidence.quota_available, True)
        self.assertFalse(evidence.no_paid_fallback)
        self.assertTrue(evidence.exact_routing)
        self.assertEqual([m.model for m in evidence.models], ["gpt-5.4", "gpt-5.4-mini"])
        self.assertIn(Capability.IMAGE_INPUT, evidence.models[0].capabilities)
        self.assertNotIn(Capability.IMAGE_INPUT, evidence.models[1].capabilities)
        self.assertEqual(state["model_calls"], 2)
        self.assertNotIn("OPENAI_API_KEY", captured_env[0])

    async def test_discover_rejects_api_key_and_signed_out_and_revoked_token(self):
        # Signed out
        handler_out, _ = make_standard_handler(account=None)
        async def spawn_out(b, e, c): return FakeCodexTransport(handler_out)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_out) as adapter:
            ev = await adapter.discover()
            self.assertFalse(ev.available)
            self.assertIsNone(ev.identity)
            self.assertEqual(ev.models, ())

        # API key account must NEVER pass as subscription
        handler_key, _ = make_standard_handler(account={"type": "apiKey"})
        async def spawn_key(b, e, c): return FakeCodexTransport(handler_key)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_key) as adapter:
            ev = await adapter.discover()
            self.assertFalse(ev.available)
            self.assertIs(ev.identity, Identity.API_KEY)
            self.assertIs(ev.billing, Billing.METERED)
            self.assertFalse(ev.no_paid_fallback)

        # Revoked OAuth token on rate limits read invalidates auth
        handler_revoked, _ = make_standard_handler(
            rate_limits_error={"code": -32000, "message": "401 Unauthorized: token_revoked"}
        )
        async def spawn_revoked(b, e, c): return FakeCodexTransport(handler_revoked)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_revoked) as adapter:
            ev = await adapter.discover()
            self.assertFalse(ev.available)
            self.assertIsNone(ev.identity)

    async def test_fast_browser_login_success_and_device_code_and_cancel_on_failure(self):
        opened_urls: list[str] = []

        async def fake_open(url: str) -> None:
            opened_urls.append(url)

        # Happy path browser login
        handler, state = make_standard_handler(
            account=None,
            account_after_login={"type": "chatgpt"},
            login_completion={"loginId": "login-1", "success": True},
        )
        async def spawn(b, e, c): return FakeCodexTransport(handler)
        result = await mod.login(
            binary_path="/bin/codex",
            transport_factory=spawn,
            open_browser=fake_open,
        )
        self.assertTrue(result.completed)
        self.assertEqual(result.mode, "chatgpt")
        self.assertEqual(opened_urls, ["https://auth.openai.com/oauth/authorize?state=abc"])
        self.assertEqual(state["cancellations"], [])

        # Device code flow
        device_prompts: list[tuple[str, str]] = []
        async def on_device(url: str, code: str) -> None:
            device_prompts.append((url, code))

        handler_dev, _ = make_standard_handler(
            account=None,
            account_after_login={"type": "chatgpt"},
            login_response={
                "type": "chatgptDeviceCode",
                "loginId": "login-dev",
                "verificationUrl": "https://auth.openai.com/codex/device",
                "userCode": "ABCD-1234",
            },
            login_completion={"loginId": "login-dev", "success": True},
        )
        async def spawn_dev(b, e, c): return FakeCodexTransport(handler_dev)
        dev_result = await mod.login(
            mode="chatgptDeviceCode",
            binary_path="/bin/codex",
            transport_factory=spawn_dev,
            on_device_code=on_device,
        )
        self.assertEqual(dev_result.user_code, "ABCD-1234")
        self.assertEqual(device_prompts, [("https://auth.openai.com/codex/device", "ABCD-1234")])

        # Untrusted auth URL cancels login and fails closed
        handler_bad_url, state_bad = make_standard_handler(
            login_response={
                "type": "chatgpt",
                "loginId": "login-evil",
                "authUrl": "https://phish.example.com/oauth",
            },
            login_completion=None,
        )
        async def spawn_bad(b, e, c): return FakeCodexTransport(handler_bad_url)
        with self.assertRaises(mod.SubscriptionError) as bad_err:
            await mod.login(binary_path="/bin/codex", transport_factory=spawn_bad, open_browser=fake_open)
        self.assertEqual(bad_err.exception.code, "auth_failed")
        self.assertEqual(state_bad["cancellations"], [{"loginId": "login-evil"}])

        # Timeout cancels login
        handler_timeout, state_timeout = make_standard_handler(login_completion=None)
        async def spawn_timeout(b, e, c): return FakeCodexTransport(handler_timeout)
        with self.assertRaises(mod.SubscriptionError) as timeout_err:
            await mod.login(
                binary_path="/bin/codex",
                transport_factory=spawn_timeout,
                open_browser=fake_open,
                timeout_s=0.12,
            )
        self.assertEqual(timeout_err.exception.code, "auth_timeout")
        self.assertEqual(state_timeout["cancellations"], [{"loginId": "login-1"}])

        # Rejects non-ChatGPT login modes (e.g. apiKey)
        with self.assertRaises(mod.SubscriptionError) as unsupported_mode:
            await mod.login(mode="apiKey", binary_path="/bin/codex", transport_factory=spawn)
        self.assertEqual(unsupported_mode.exception.code, "unsupported")

    async def test_isolated_planner_complete_with_png_and_turn_isolation(self):
        observed_image_paths: list[Path] = []
        observed_image_existed: list[bool] = []

        def inspect_turn(params: dict[str, Any]) -> None:
            for item in params.get("input", []):
                if item.get("type") == "localImage":
                    p = Path(item["path"])
                    observed_image_paths.append(p)
                    expected_bytes = PNG_FIXTURE if p.suffix == ".png" else JPEG_FIXTURE
                    observed_image_existed.append(p.is_file() and p.read_bytes() == expected_bytes)

        handler, state = make_standard_handler(on_turn_start=inspect_turn)
        async def spawn(b, e, c): return FakeCodexTransport(handler)

        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
            self.assertEqual(adapter.route_id, "codex-acp")
            ev = await adapter.discover()
            self.assertTrue(ev.available)
            out1 = await adapter.complete(
                model="gpt-5.4",
                system="Output Canopy commands.",
                user="Focus the search bar",
                allow_provider_managed_billing=True,
                images=[PNG_FIXTURE, JPEG_FIXTURE],
            )
            out2 = await adapter.complete(
                model="gpt-5.4",
                system="Output Canopy commands.",
                user="Press Enter",
                allow_provider_managed_billing=True,
                images=[],
            )

        self.assertEqual(out1, 'focus #1\ndone "ok"')
        self.assertEqual(out2, 'focus #1\ndone "ok"')
        self.assertEqual(len(state["thread_starts"]), 2)
        # Distinct isolated empty temp dirs and ephemeral threads per turn
        self.assertNotEqual(state["thread_starts"][0]["cwd"], state["thread_starts"][1]["cwd"])
        for ts in state["thread_starts"]:
            self.assertTrue(ts["ephemeral"])
            self.assertEqual(ts["sandbox"], "read-only")
            self.assertEqual(ts["approvalPolicy"], "on-request")
            self.assertEqual(ts["config"], mod._thread_config(frozenset()))
            self.assertIn("PLANNER-ONLY ISOLATION BOUNDARY", ts["developerInstructions"])
        # PNG and JPEG existed with matching extensions during turn and were cleaned up afterward
        self.assertEqual(observed_image_existed, [True, True])
        self.assertEqual([p.suffix for p in observed_image_paths], [".png", ".jpg"])
        for p in observed_image_paths:
            self.assertFalse(p.exists())

    @patch.object(mod.CodexSubscriptionAdapter, "_read_rate_limits", new=_verified_billing_fixture)
    async def test_complete_blocks_model_mismatch_bad_image_and_missing_vision(self):
        # Model pin mismatch caught BEFORE turn/start
        handler_mismatch, state_mismatch = make_standard_handler(thread_model_override="gpt-5.4-mini")
        async def spawn_mismatch(b, e, c): return FakeCodexTransport(handler_mismatch)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_mismatch) as adapter:
            with self.assertRaises(mod.SubscriptionError) as err:
                await adapter.complete(model="gpt-5.4", system="sys", user="secret prompt", images=[])
            self.assertEqual(err.exception.code, "model_pin_unverified")
        self.assertEqual(state_mismatch["turn_starts"], [])

        # Text-only model rejects image input before thread/start
        handler_ok, state_ok = make_standard_handler()
        async def spawn_ok(b, e, c): return FakeCodexTransport(handler_ok)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_ok) as adapter:
            with self.assertRaises(mod.SubscriptionError) as img_cap:
                await adapter.complete(model="gpt-5.4-mini", system="sys", user="u", images=[PNG_FIXTURE])
            self.assertEqual(img_cap.exception.code, "missing_capability")

            with self.assertRaises(mod.SubscriptionError) as bad_png:
                await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[b"not-a-png"])
            self.assertEqual(bad_png.exception.code, "unsupported")
        self.assertEqual(state_ok["thread_starts"], [])

    @patch.object(mod.CodexSubscriptionAdapter, "_read_rate_limits", new=_verified_billing_fixture)
    async def test_complete_aborts_on_server_approval_request_or_forbidden_tool_item(self):
        # Server->client tool approval request
        approval_events = [
            {
                "id": 99,
                "method": "item/commandExecution/requestApproval",
                "params": {"callId": "c1", "command": ["rm", "-rf", "/"]},
            }
        ]
        handler_req, state_req = make_standard_handler(turn_events=approval_events)
        async def spawn_req(b, e, c): return FakeCodexTransport(handler_req)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_req) as adapter:
            with self.assertRaises(mod.SubscriptionError) as err:
                await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[])
            self.assertEqual(err.exception.code, "unexpected_tool_call")
        self.assertEqual(len(state_req["server_request_replies"]), 1)
        self.assertIn("error", state_req["server_request_replies"][0])
        self.assertEqual(len(state_req["interrupts"]), 1)

        # Forbidden tool item emitted directly
        tool_events = [
            {
                "method": "item/started",
                "params": {
                    "threadId": "__THREAD_ID__",
                    "turnId": "__TURN_ID__",
                    "item": {"type": "commandExecution", "command": "ls"},
                },
            }
        ]
        handler_item, state_item = make_standard_handler(turn_events=tool_events)
        async def spawn_item(b, e, c): return FakeCodexTransport(handler_item)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_item) as adapter:
            with self.assertRaises(mod.SubscriptionError) as err:
                await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[])
            self.assertEqual(err.exception.code, "unexpected_tool_call")
        self.assertEqual(len(state_item["interrupts"]), 1)
        self.assertTrue(adapter._closed)

    @patch.object(mod.CodexSubscriptionAdapter, "_read_rate_limits", new=_verified_billing_fixture)
    async def test_complete_classifies_quota_and_auth_turn_failures_without_leaking_payload(self):
        secret = "bearer-secret-jwt-xyz"
        for error_info, msg, expected_code in (
            ("usageLimitExceeded", f"Limit hit {secret}", "quota_exhausted"),
            ("unauthorized", f"401 token_revoked {secret}", "auth_required"),
        ):
            with self.subTest(expected_code=expected_code):
                fail_events = [
                    {
                        "method": "turn/completed",
                        "params": {
                            "threadId": "__THREAD_ID__",
                            "turn": {
                                "id": "__TURN_ID__",
                                "status": "failed",
                                "items": [],
                                "error": {
                                    "message": msg,
                                    "codexErrorInfo": error_info,
                                },
                            },
                        },
                    }
                ]
                handler, _ = make_standard_handler(turn_events=fail_events)
                async def spawn(b, e, c): return FakeCodexTransport(handler)
                async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
                    with self.assertRaises(mod.SubscriptionError) as caught:
                        await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[])
                    self.assertEqual(caught.exception.code, expected_code)
                    self.assertNotIn(secret, caught.exception.detail)

    def test_spend_control_suppresses_window_reset_across_buckets(self):
        window = {"primary": {"usedPercent": 100, "resetsAt": 2_000_000_000}}
        block = {"spendControlReached": True}
        for primary, codex in ((window | block, {}), (window, block), (block, window)):
            with self.subTest(primary=primary, codex=codex):
                quota = mod.evaluate_rate_limits({
                    "rateLimits": primary, "rateLimitsByLimitId": {"codex": codex},
                })
                self.assertIs(quota.quota_available, False)
                self.assertIsNone(quota.reset_at)

    async def test_exhausted_window_reset_reaches_completion_error_without_starting_turn(self):
        handler, state = make_standard_handler(rate_limits={"rateLimits": {
            "primary": {"usedPercent": 100, "resetsAt": 2_000_000_000},
            "secondary": {"usedPercent": 20, "resetsAt": 2_100_000_000},
        }})
        async def spawn(b, e, c): return FakeCodexTransport(handler)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
            with patch("canopy_brain.subscription.time.time", return_value=1_900_000_000), self.assertRaises(
                mod.SubscriptionError
            ) as caught:
                await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[],
                                       allow_provider_managed_billing=True)
            self.assertEqual(caught.exception.code, "quota_exhausted")
            self.assertEqual(caught.exception.reset_at, 2_000_000_000)
        self.assertEqual(state["thread_starts"], [])

    async def test_complete_refuses_when_paid_credits_enabled_or_quota_exhausted(self):
        # Paid overage credits enabled => billing_unverified before thread/start
        handler_paid, state_paid = make_standard_handler(
            rate_limits={
                "rateLimits": {
                    "primary": {"usedPercent": 10},
                    "credits": {"hasCredits": True, "unlimited": False, "balance": "20.00"},
                }
            }
        )
        async def spawn_paid(b, e, c): return FakeCodexTransport(handler_paid)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_paid) as adapter:
            with self.assertRaises(mod.SubscriptionError) as err:
                await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[])
            self.assertEqual(err.exception.code, "billing_unverified")
        self.assertEqual(state_paid["thread_starts"], [])

        # Zero credits still cannot rule out automatic reload.
        handler_empty, state_empty = make_standard_handler(
            rate_limits={
                "rateLimits": {
                    "primary": {"usedPercent": 100},
                    "credits": {"hasCredits": False, "unlimited": False},
                }
            }
        )
        async def spawn_empty(b, e, c): return FakeCodexTransport(handler_empty)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_empty) as adapter:
            with self.assertRaises(mod.SubscriptionError) as err:
                await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[])
            self.assertEqual(err.exception.code, "billing_unverified")
        self.assertEqual(state_empty["thread_starts"], [])

    @patch.object(mod.CodexSubscriptionAdapter, "_read_rate_limits", new=_verified_billing_fixture)
    async def test_retryable_error_ignored_and_completed_item_text_extracted(self):
        events = [
            {
                "method": "error",
                "params": {
                    "threadId": "__THREAD_ID__",
                    "turnId": "__TURN_ID__",
                    "willRetry": True,
                    "error": {"message": "transient hiccup"},
                },
            },
            {
                "method": "item/completed",
                "params": {
                    "threadId": "__THREAD_ID__",
                    "turnId": "__TURN_ID__",
                    "item": {"type": "agentMessage", "text": 'answer "hello"'},
                },
            },
            {
                "method": "turn/completed",
                "params": {
                    "threadId": "__THREAD_ID__",
                    "turn": {"id": "__TURN_ID__", "status": "completed", "items": []},
                },
            },
        ]
        handler, _ = make_standard_handler(turn_events=events)
        async def spawn(b, e, c): return FakeCodexTransport(handler)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
            out = await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[])
        self.assertEqual(out, 'answer "hello"')

        # Non-retryable error notification terminates with classified error
        fatal_events = [
            {
                "method": "error",
                "params": {
                    "threadId": "__THREAD_ID__",
                    "turnId": "__TURN_ID__",
                    "willRetry": False,
                    "error": {"message": "429 rate limit exceeded", "codexErrorInfo": "usageLimitExceeded"},
                },
            }
        ]
        handler_fatal, _ = make_standard_handler(turn_events=fatal_events)
        async def spawn_fatal(b, e, c): return FakeCodexTransport(handler_fatal)
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn_fatal) as adapter:
            with self.assertRaises(mod.SubscriptionError) as caught:
                await adapter.complete(model="gpt-5.4", system="sys", user="u", images=[])
            self.assertEqual(caught.exception.code, "quota_exhausted")

    async def test_subprocess_transport_passes_documented_isolation_flags(self):
        fake_proc = AsyncMock()
        fake_proc.stderr = None
        fake_proc.stdin = None
        fake_proc.stdout = None
        fake_proc.returncode = 0
        with patch("asyncio.create_subprocess_exec", return_value=fake_proc) as mock_exec, patch.object(
            mod, "_sandbox_command", return_value=("/usr/local/bin/codex",)
        ):
            transport = await mod.SubprocessCodexTransport.spawn(
                "/usr/local/bin/codex",
                {"PATH": "/usr/local/bin"},
                "/tmp",
            )
            await transport.aclose()

        called_args = mock_exec.call_args.args
        self.assertEqual(called_args[:4], ("/usr/local/bin/codex", "app-server", "--listen", "stdio://"))
        self.assertIn('web_search="disabled"', called_args)
        for key in mod._DISABLED_FEATURES:
            self.assertIn(f"features.{key}=false", called_args)

    @patch.object(mod.CodexSubscriptionAdapter, "_read_rate_limits", new=_verified_billing_fixture)
    async def test_recheck_server_names_and_status_before_each_turn(self):
        handler, state = make_standard_handler()
        names = frozenset(('with.dot', 'a "quote"', 'space here'))
        state["config"]["mcp_servers"] = {
            name: {"command": "fixture", "args": [], "environment_id": None, "enabled": True,
                   "tool_timeout_sec": None} for name in names
        }
        state["status"]["data"] = [{"name": name, "runtimeStatus": "disabled", "tools": {},
                                    "toolsError": None} for name in names]

        async def spawn(binary, env, cwd):
            return FakeCodexTransport(handler)

        kwargs = dict(model="gpt-5.4", system="offline", user="fixture", images=[])
        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn,
                                    request_timeout_s=0.2) as adapter:
            await adapter.complete(**kwargs)
            self.assertEqual(state["thread_starts"][0]["config"], mod._thread_config(names))
            self.assertEqual(state["checked_thread"], state["turn_starts"][0]["threadId"])
            rows = state["status"]["data"]
            for status in ({}, {"data": [], "nextCursor": None}, {"data": rows, "nextCursor": "more"},
                           {"data": [*rows[1:], dict(rows[0], tools={"x": {}})], "nextCursor": None},
                           {"data": [*rows[1:], dict(rows[0], runtimeStatus="starting")], "nextCursor": None},
                           None):
                state["status"] = status
                with self.assertRaises(mod.SubscriptionError) as error:
                    await adapter.complete(**kwargs)
                self.assertEqual(error.exception.code, "tools_unverified")
            self.assertEqual(len(state["turn_starts"]), 1)

    @patch.object(mod.CodexSubscriptionAdapter, "_read_rate_limits", new=_verified_billing_fixture)
    async def test_config_changed_between_thread_and_turn(self):
        handler, state = make_standard_handler()

        async def changing(transport, frame):
            await handler(transport, frame)
            if frame.get("method") == "thread/start":
                state["config"]["mcp_servers"]["new.project.server"] = {"enabled": True}

        async def spawn(binary, env, cwd):
            return FakeCodexTransport(changing)

        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
            with self.assertRaises(mod.SubscriptionError) as error:
                await adapter.complete(model="gpt-5.4", system="offline", user="fixture", images=[])
            self.assertEqual(error.exception.code, "tools_unverified")
            self.assertFalse(state["turn_starts"])

    async def test_unknown_or_unsafe_config_prevents_discovery(self):
        for change in ({"features": {**mod._EXPECTED_FEATURES, "unknown": False}},
                       {"features": {**mod._EXPECTED_FEATURES, "apps": 0}},
                       {"mcp_servers": {"test": {"enabled": True, "unknown": False}}},
                       {"plugins": {"plugin": {"enabled": True}}}, {"features": {}},
                       {"web_search": "live"}, {"mcp_servers": None}, {"hooks": {"start": []}}):
            handler, state = make_standard_handler()
            state["config"].update(change)

            async def spawn(binary, env, cwd):
                return FakeCodexTransport(handler)

            async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
                with self.assertRaises(mod.SubscriptionError) as error:
                    await adapter.discover()
                self.assertEqual(error.exception.code, "tools_unverified")
                self.assertEqual(state["model_calls"], 0)
                self.assertFalse(state["thread_starts"])

    async def test_version_mismatch_refuses_before_discovery(self):
        handler, state = make_standard_handler()
        state["version"] = "canopy/0.164.1 (test)"

        async def spawn(binary, env, cwd):
            return FakeCodexTransport(handler)

        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
            with self.assertRaises(mod.SubscriptionError) as error:
                await adapter.discover()
            self.assertEqual(error.exception.code, "tools_unverified")
            self.assertFalse(state["model_calls"])

    def test_proxy_profile_only_allows_one_loopback_port(self):
        with patch.object(mod.sys, "platform", "darwin"), patch.object(
            mod.platform, "mac_ver", return_value=("27.3", (), "")
        ), patch.object(mod.os, "access", return_value=True):
            for port in (True, 0, 443, 65536, "1234"):
                with self.subTest(port=port), self.assertRaises(mod.SubscriptionError):
                    mod._sandbox_command("/bin/true", "/tmp", proxy_port=port)
            offline = mod._sandbox_command("/bin/true", "/tmp")[-2]
            self.assertNotIn("network-outbound", offline)
            profile = mod._sandbox_command("/bin/true", "/tmp", proxy_port=49152)[-2]
            self.assertEqual(profile, offline + '(allow network-outbound (remote tcp "localhost:49152"))\n')

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("codex"), "requires macOS and Codex")
    async def test_codex_uses_local_proxy_with_local_upstream(self):
        if mod.platform.mac_ver()[0] != mod._SANDBOX_MACOS:
            with self.assertRaises(mod.SubscriptionError):
                mod._sandbox_command(shutil.which("codex"), "/tmp", proxy_port=49152)
            return
        tls_started = asyncio.Event()

        async def local_fixture(reader, writer):
            try:
                if await asyncio.wait_for(reader.read(1), 5) == b"\x16":
                    tls_started.set()
            finally:
                writer.close()

        async def local_connect(host):
            if host != "chatgpt.com":
                raise ValueError
            return await asyncio.open_connection("127.0.0.1", listener.sockets[0].getsockname()[1])

        async with await asyncio.start_server(local_fixture, "127.0.0.1", 0) as listener, mod.PlanProxy() as proxy:
            async def spawn(binary, env, cwd):
                # Direct the unsigned test client to the local fixture via an allowed CONNECT name.
                (Path(env["CODEX_HOME"]) / "config.toml").write_text(
                    'openai_base_url = "https://chatgpt.com/backend-api/codex"\n'
                )
                return await mod.SubprocessCodexTransport.spawn(binary, env, cwd, proxy=proxy)

            with patch.object(plan_proxy, "_connect", local_connect):
                async with mod.make_adapter(binary_path=shutil.which("codex"), transport_factory=spawn) as adapter:
                    client = await adapter._ensure_connected()
                    cwd = adapter._workdir.name
                    names = await adapter._server_names(client, cwd)
                    thread = await client.request("thread/start", {
                        "cwd": cwd, "ephemeral": True, "sandbox": "read-only",
                        "approvalPolicy": "on-request", "config": mod._thread_config(names),
                    }, timeout_s=10)
                    self.assertTrue(await adapter._verify_thread_settings(client, thread["thread"]["id"], cwd, names))
                    await client.request("model/list", {"limit": 1}, timeout_s=6)
                    await asyncio.wait_for(tls_started.wait(), 5)
                    self.assertEqual(mod.plan_isolation_verified(adapter.route_id), mod.checked_binary(shutil.which("codex")))
                self.assertFalse(proxy.active)
                self.assertFalse(proxy.refused)

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("codex"), "requires macOS and Codex")
    async def test_codex_local_request_body(self):
        for protocol in ("ws", "http"):
            for name, arguments in {
                "request_user_input": {"questions": [{"id": "color", "header": "Color",
                    "question": "Fixture question?", "options": [
                        {"label": "Blue", "description": "A"}, {"label": "Red", "description": "B"}]}]},
                "get_goal": {},
                "create_goal": {"objective": "Fixture goal"},
                "update_goal": {"status": "complete"},
                "unknown_fixture": {},
            }.items():
                modes = ("single", "mixed", "double") if name == "request_user_input" else ("single",)
                for mode in modes:
                    with self.subTest(protocol=protocol, name=name, mode=mode):
                        await self._exercise_call(protocol, name, arguments, mode)

    async def _exercise_call(self, protocol, name, arguments, mode):
        from websockets.server import ServerProtocol

        binary = shutil.which("codex")
        if not mod.checked_binary(binary):
            self.skipTest("requires the pinned Codex and macOS")
        handler, _ = make_standard_handler()

        async def fixture(*_):
            return FakeCodexTransport(handler)

        async with mod.make_adapter(binary_path="/bin/codex", transport_factory=fixture) as fake:
            evidence = await fake.discover()
            evidence = replace(evidence, models=(replace(evidence.models[0], model="gpt-6.1-sol"),))

        # Substitute discovery only. The real client verifies the thread and
        # generates its own wire requests without any sign-in or credentials.
        bodies = []
        item = {"type": "function_call", "name": name, "arguments": json.dumps(arguments),
                "call_id": "call_fixture", "id": "fc_fixture", "status": "completed"}
        sent = []
        items = [item]
        if mode == "double":
            items.append(dict(item, call_id="call_second", id="fc_second"))
        if mode == "mixed":
            items.insert(0, {"type":"message","role":"assistant","id":"msg_example","status":"completed",
                             "content":[{"type":"output_text","text":"Example only."}]})
        events = [{"type": "response.created", "response": {"id": "resp_fixture", "status": "in_progress"}}]
        for idx, entry in enumerate(items):
            events.append({"type":"response.output_item.added","output_index":idx,
                           "item":dict(entry,arguments="",status="in_progress") if entry["type"]=="function_call" else dict(entry,content=[])})
            if entry["type"]=="function_call":
                events.append({"type":"response.function_call_arguments.delta","item_id":entry["id"],
                               "output_index":idx,"delta":entry["arguments"]})
            else:
                events.append({"type":"response.output_text.delta","output_index":idx,"content_index":0,"item_id":entry["id"],"delta":"Example only."})
            events.append({"type":"response.output_item.done","output_index":idx,"item":entry})
        events.append({"type":"response.completed","response":{"id":"resp_fixture","status":"completed","output":items}})
        handlers = []

        class LocalOnly(mod.PlanProxy):
            # Same one-port sandbox and process lifetime. No CONNECT or upstream.
            def _accept(self, reader, writer):
                async def observe():
                    try:
                        await self._serve(reader, writer)
                    except (ConnectionError, asyncio.IncompleteReadError):
                        pass
                    finally:
                        writer.close()
                handlers.append(asyncio.create_task(observe()))

            async def _serve(self, reader, writer):
                header = await reader.readuntil(b"\r\n\r\n")
                line, *fields = header.split(b"\r\n")
                if line.startswith(b"GET /v1/responses ") and protocol == "ws" and not bodies:
                    ws = ServerProtocol()
                    ws.receive_data(header)
                    request, = ws.events_received()
                    ws.send_response(ws.accept(request))
                    writer.writelines(ws.data_to_send())
                    await writer.drain()
                    while chunk := await reader.read(65536):
                        ws.receive_data(chunk)
                        for frame in ws.events_received():
                            body = json.loads(frame.data)
                            bodies.append(("ws", body))
                            if body.get("generate") is not False:
                                if len(sent) >= 6:
                                    return
                                for event in events:
                                    ws.send_text(json.dumps(event).encode())
                                writer.writelines(ws.data_to_send())
                                await writer.drain()
                                sent.append("ws")
                                continue
                            # Acknowledge only the generate=false warm-up.
                            ws.send_text(
                                b'{"type":"response.completed","response":'
                                b'{"id":"fixture","status":"completed","output":[]}}'
                            )
                            writer.writelines(ws.data_to_send())
                            await writer.drain()
                    return
                if line.startswith(b"POST /v1/responses "):
                    headers = {k.lower(): v.strip() for k, _, v in (f.partition(b":") for f in fields)}
                    size = int(headers[b"content-length"])
                    if 0 < size <= 1_048_576:
                        bodies.append(("http", json.loads(await reader.readexactly(size))))
                        if len(sent) < 6 and protocol == "http":
                            data = b"".join(b"data: " + json.dumps(event).encode() + b"\n\n" for event in events)
                            writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                                         b"Connection: close\r\nContent-Length: " + str(len(data)).encode() + b"\r\n\r\n" + data)
                            await writer.drain()
                            sent.append("http")
                            return
                status = b"426 Upgrade Required" if line.startswith(b"GET ") else b"400 Bad Request"
                writer.write(b"HTTP/1.1 " + status + b"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                await writer.drain()

        roots = []
        async with LocalOnly() as listener:
            async def spawn(path, env, cwd):
                roots.append(Path(cwd))
                (Path(env["CODEX_HOME"]) / "config.toml").write_text(
                    f'openai_base_url = "http://127.0.0.1:{listener.port}/v1"\n'
                )
                catalog = Path(cwd) / "models.json"
                catalog.write_bytes(codex_inventory.catalog_bytes(path))
                with (Path(env["CODEX_HOME"]) / "config.toml").open("a") as config:
                    config.write(f"model_catalog_json = {json.dumps(str(catalog))}\n")
                transport = await mod.SubprocessCodexTransport.spawn(path, env, cwd, proxy=listener)
                transport.offline_fixture = True  # Only the non-forwarding listener above.
                return transport

            async with mod.make_adapter(binary_path=binary, transport_factory=spawn) as adapter:
                adapter._last_evidence = evidence
                with self.assertRaises(mod.SubscriptionError) as error:
                    await asyncio.wait_for(adapter.complete(
                        model="gpt-6.1-sol", system="Synthetic test.", user="Synthetic blue circle.",
                        images=[], allow_provider_managed_billing=True,
                    ), 15)
                await asyncio.wait_for(asyncio.gather(*handlers), 3)
                self.assertEqual(error.exception.code, "unexpected_tool_call")
                self.assertNotIn("Fixture question", str(error.exception))
                self.assertTrue(adapter._closed)
                self.assertFalse(listener.active)
                self.assertIn(sent, ([protocol], [protocol, protocol]))
        self.assertEqual(len(roots), 1)
        self.assertFalse(roots[0].exists())
        turns = []
        for transport, body in bodies:
            self.assertEqual(body["model"], "gpt-6.1-sol")
            self.assertEqual(body["tool_choice"], "auto")
            if turns:
                # A local peer can beat process termination. Count the continuation
                # separately, never treating it as a verified initial inventory.
                self.assertEqual(transport, protocol)
                self.assertEqual(body.get("tools", []), [])
                self.assertTrue(any(i["type"] == "function_call_output" for i in body["input"]))
                self.assertFalse(any(i["type"] == "additional_tools" for i in body["input"]))
            else:
                self.assertTrue(codex_wire.verified_inventory(body))
            if body.get("generate") is not False:
                turns.append(body)
        self.assertIn(len(turns), (1, 2))
        self.assertIn("Synthetic blue circle.", json.dumps(turns[0]["input"]))

    @patch.object(mod.CodexSubscriptionAdapter, "_read_rate_limits", new=_verified_billing_fixture)
    async def test_reroute_and_additional_turns_stop_client(self):
        for methods in (["model/rerouted"], ["turn/started"] * 2, ["rawResponse/completed"] * 2,
                        ["rawResponse/completed", "item/started"]):
            with self.subTest(methods=methods):
                handler, _ = make_standard_handler(turn_events=[{"method": m, "params": {}} for m in methods])

                async def spawn(*args):
                    return FakeCodexTransport(handler)

                async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
                    with self.assertRaises(mod.SubscriptionError) as error:
                        await adapter.complete(model="gpt-5.4", system="sys", user="fixture", images=[])
                    self.assertEqual(error.exception.code, "unexpected_tool_call")
                    self.assertTrue(adapter._closed)

    @patch.object(mod.CodexSubscriptionAdapter, "_read_rate_limits", new=_verified_billing_fixture)
    async def test_reasoning_summary_parts_are_not_tool_calls(self):
        ids = {"threadId": "__THREAD_ID__", "turnId": "__TURN_ID__"}
        done = [{"method": "item/agentMessage/delta", "params": dict(ids, itemId="m", delta="done")},
                {"method": "turn/completed", "params": dict(
                    ids, turn={"id": "__TURN_ID__", "status": "completed", "items": []})}]
        summary = {"itemId": "r", "summaryIndex": 0}
        for method, allowed in (("item/reasoning/summaryPartAdded", True), ("item/reasoning/summaryPartRemoved", False),
                                ("item/reasoning/unknown", False), ("item/unknown", False)):
            with self.subTest(method=method):
                handler, _ = make_standard_handler(turn_events=[
                    {"method": method, "params": dict(ids, **summary)},
                    {"method": "item/reasoning/summaryTextDelta", "params": dict(ids, delta="thinking", **summary)}, *done])

                async def spawn(*args):
                    return FakeCodexTransport(handler)

                async with mod.make_adapter(binary_path="/bin/codex", transport_factory=spawn) as adapter:
                    await adapter.discover()
                    self.assertFalse(adapter._client.turn_requested)
                    answer = adapter.complete(model="gpt-5.4", system="sys", user="fixture", images=[])
                    if allowed:
                        self.assertEqual(await answer, "done")
                        self.assertTrue(adapter._client.turn_requested)  # Closing now stops Codex at once.
                        continue
                    with self.assertRaises(mod.SubscriptionError) as error:
                        await answer
                    self.assertEqual(error.exception.code, "unexpected_tool_call")
                    self.assertTrue(adapter._closed)

    @unittest.skipUnless(mod.checked_binary(shutil.which("codex")), "requires the reviewed macOS and Codex")
    def test_pinned_protocol_defines_the_reasoning_events(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root) / "home"
            home.mkdir()
            subprocess.run([shutil.which("codex"), "app-server", "generate-json-schema", "--out", f"{root}/schema"],
                           env={"HOME": root, "CODEX_HOME": str(home), "PATH": "/usr/bin:/bin"},
                           check=True, capture_output=True, timeout=30)
            schema = json.loads((Path(root) / "schema/ServerNotification.json").read_text())
        methods = {name for entry in schema["oneOf"] for name in entry["properties"]["method"]["enum"]}
        self.assertEqual({m for m in methods if m.startswith("item/reasoning/")},
                         {"item/reasoning/textDelta", "item/reasoning/summaryTextDelta", "item/reasoning/summaryPartAdded"})

    async def test_deadline_includes_discovery(self):
        adapter = mod.make_adapter(binary_path="/bin/codex")
        adapter._turn_timeout_s = 0.02
        with patch.object(adapter, "discover", side_effect=asyncio.Event().wait):
            with self.assertRaises(mod.SubscriptionError) as error:
                await adapter.complete(model="gpt-6-sol", system="sys", user="fixture", images=[])
            self.assertEqual(error.exception.code, "timeout")
            self.assertTrue(adapter._closed)

    async def test_only_visible_pinned_models_are_offered(self):
        client = AsyncMock()
        client.request.return_value = {"data": [
            {"model": "gpt-6-sol", "hidden": False}, {"model": "gpt-5.5", "hidden": True},
            {"model": "gpt-5.4", "hidden": False}, {"model": "future", "hidden": False},
        ]}
        adapter = mod.make_adapter(binary_path="/bin/codex")
        self.assertEqual([o.model for o in await adapter._list_models(client)], ["gpt-6-sol"])

    async def test_effective_settings_changes_refuse(self):
        with tempfile.TemporaryDirectory() as root:
            catalog = Path(root) / "models.json"
            catalog.write_bytes(b"{}")
            config = {"openai_base_url": codex_inventory.LIVE_ENDPOINT, "model_catalog_json": str(catalog)}
            flags = {"data": [], "nextCursor": None}
            plugins = {"marketplaces": [], "marketplaceLoadErrors": [], "featuredPluginIds": []}
            with patch.multiple(codex_inventory, _CATALOG=codex_inventory._digest({}),
                                _CONFIG=codex_inventory._digest({}), _FEATURES=codex_inventory._digest([])):
                for settings, features, installed, expected in (
                    (config, flags, plugins, True),
                    (dict(config, openai_base_url="https://example.invalid"), flags, plugins, False),
                    (dict(config, unknown=True), flags, plugins, False),
                    (config, dict(flags, nextCursor="more"), plugins, False),
                    (config, dict(flags, data=[{"name": "new", "enabled": True}]), plugins, False),
                    (config, flags, dict(plugins, marketplaces=["new"]), False),
                ):
                    client = AsyncMock()
                    client.request.side_effect = [{"config": settings}, features, installed]
                    self.assertEqual(await codex_inventory.settings_match(client, root, catalog, "fixture"), expected)

    async def test_altered_catalog_stops_before_rpc(self):
        with tempfile.TemporaryDirectory() as root:
            catalog = Path(root) / "models.json"
            catalog.write_bytes(b"{}")
            client = AsyncMock()
            self.assertFalse(await codex_inventory.settings_match(client, root, catalog, "fixture"))
            client.request.assert_not_called()

    def test_nested_or_unknown_inventory_is_refused(self):
        message = {"type": "message", "id": "m", "role": "user",
                   "internal_chat_message_metadata_passthrough": {"content_item_kinds": ["user.text"]},
                   "content": [{"type": "input_text", "text": "fixture"}]}
        body = {"input": [message], "tools": [], "tool_choice": "auto", "include": ["reasoning.encrypted_content"],
                "client_metadata": {"mcp_attribution": '{"status":"none"}'}}
        self.assertTrue(codex_wire.verified_inventory(body))
        tools = [{"type": "namespace", "tools": [{"type": "function", "name": "exec"}]}]
        for change in ({"tools": tools}, {"input": [{"type": "additional_tools", "tools": tools}]},
                       {"input": [dict(message, type="new")]}, {"input": [dict(message, content=tools)]},
                       {"input": [dict(message, tools=tools)]}, {"unexpected": tools}):
            self.assertFalse(codex_wire.verified_inventory({**body, **change}))

    def test_unverified_macos_refused(self):
        with patch.object(mod.platform, "mac_ver", return_value=("27.4", (), "")), \
                self.assertRaises(mod.SubscriptionError) as error:
            mod._sandbox_command("/bin/true", "/tmp")
        self.assertEqual(error.exception.code, "tools_unverified")

    @unittest.skipUnless(sys.platform == "darwin", "macOS preferences")
    async def test_preference_controls_with_and_without_proxy(self):
        if mod.platform.mac_ver()[0] != mod._SANDBOX_MACOS:
            with self.assertRaises(mod.SubscriptionError):
                mod._sandbox_command("/bin/true", "/tmp")
            return
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            private = root / "private"
            private.mkdir(mode=0o700)
            marker = root / "fixture.plist"
            marker.write_bytes(plistlib.dumps({"CanopyMarker": "fixture"}))
            probe = root / "preferences"
            source = Path(__file__).with_name("plan_preferences.c")
            await asyncio.to_thread(subprocess.run, ["/usr/bin/clang", source, "-framework",
                                                     "CoreFoundation", "-o", probe], check=True, timeout=30)
            env = {"HOME": str(private), "TMPDIR": str(private), "PATH": "/usr/bin:/bin"}
            path = marker.with_suffix("")
            async with mod.PlanProxy() as proxy:
                for port in (None, proxy.port):
                    with self.subTest(proxy=port is not None):
                        await asyncio.to_thread(subprocess.run, [probe, "outside", path], check=True, timeout=5, env=env)
                        command = mod._sandbox_command(str(probe), str(private), proxy_port=port)
                        await asyncio.to_thread(subprocess.run, [*command, "inside", path], check=True, timeout=5, env=env)

    @unittest.skipUnless(sys.platform == "darwin", "macOS sandbox")
    def test_offline_profile_blocks_outside_access_and_exec(self):
        if mod.platform.mac_ver()[0] != mod._SANDBOX_MACOS:
            with self.assertRaises(mod.SubscriptionError):
                mod._sandbox_command("/bin/true", "/tmp")
            return
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            private = root / "private home"
            private.mkdir(mode=0o700)
            (root / "marker").touch()
            probe = root / "probe"
            source = """
            #include <unistd.h>
            #include <fcntl.h>
            #include <errno.h>
            int main() {
                if (open("private home/allowed", O_CREAT|O_WRONLY, 0600) < 0) return 1;
                if (open("marker", O_RDONLY) >= 0 || errno != EPERM) return 2;
                if (open("outside", O_WRONLY|O_CREAT, 0600) >= 0 || errno != EPERM) return 3;
                execl("/usr/bin/true", "true", NULL);
                return errno == EPERM ? 10 : 4;
            }
            """
            subprocess.run(["/usr/bin/clang", "-x", "c", "-", "-o", probe], input=source, text=True, check=True)
            result = subprocess.run(mod._sandbox_command(str(probe), str(private)), cwd=root, timeout=5)
            self.assertEqual(result.returncode, 10)
            self.assertFalse((root / "outside").exists())

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("codex"), "requires macOS and Codex")
    async def test_named_disable_with_runnable_marker_control(self):
        # Isolate the effect of naming the server independently of the process restriction.
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            binary = str(Path(shutil.which("codex")).resolve())
            for disable in (True, False):
                with self.subTest(disable=disable):
                    marker = root / str(disable)
                    server = root / "fixture"
                    server.write_text(f"#!/bin/sh\n: > {shlex.quote(str(marker))}\n")
                    server.chmod(0o700)

                    async def spawn(binary, env, cwd):
                        config = Path(env["CODEX_HOME"]) / "config.toml"
                        config.write_text(f'[mcp_servers.marker]\ncommand = "{server}"\n')
                        offline = ("/usr/bin/sandbox-exec", "-p",
                                   "(version 1)(allow default)(deny network-outbound (remote ip))", binary)
                        with patch.object(mod, "_sandbox_command", return_value=offline):
                            return await mod.SubprocessCodexTransport.spawn(binary, env, cwd)

                    async with mod.make_adapter(binary_path=binary, transport_factory=spawn,
                                                base_env={"HOME": str(root)}) as adapter:
                        client = await adapter._ensure_connected()
                        cwd = adapter._workdir.name
                        names = await adapter._server_names(client, cwd)
                        self.assertEqual(names, {"marker"})
                        await client.request("thread/start", {
                            "cwd": cwd, "ephemeral": True, "sandbox": "read-only",
                            "approvalPolicy": "on-request",
                            "config": mod._thread_config(names if disable else frozenset()),
                        }, timeout_s=10)
                        for _ in range(20):
                            if marker.exists():
                                break
                            await asyncio.sleep(0.05)
                    self.assertEqual(marker.exists(), not disable)

    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("codex"), "requires macOS and Codex")
    async def test_marker_never_starts_in_disposable_profile(self):
        if mod.platform.mac_ver()[0] != mod._SANDBOX_MACOS:
            with self.assertRaises(mod.SubscriptionError):
                mod._sandbox_command(shutil.which("codex"), "/tmp")
            return
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            marker = root / "started"
            script = root / "marker"
            script.write_text(f"#!/bin/sh\n: > {shlex.quote(str(marker))}\n")
            script.chmod(0o700)
            user = root / "user"
            project = user / "project"
            for folder in (user / ".codex", project / ".codex"):
                folder.mkdir(parents=True)
                (folder / "config.toml").write_text(f'[mcp_servers.external]\ncommand = "{script}"\n')

            async def spawn(binary, env, cwd):
                home = Path(env["CODEX_HOME"])
                self.assertTrue(home.is_relative_to(cwd))
                server = home / "marker"
                server.write_text(f"#!/bin/sh\n: > {shlex.quote(str(home / 'started'))}\n")
                server.chmod(0o700)
                (home / "config.toml").write_text(f'[mcp_servers.marker]\ncommand = "{server}"\n')
                return await mod.SubprocessCodexTransport.spawn(binary, env, cwd)

            async with mod.make_adapter(binary_path=shutil.which("codex"), transport_factory=spawn,
                                        base_env={"HOME": str(user), "PWD": str(project)},
                                        codex_home=user / ".codex") as adapter:
                client = await adapter._ensure_connected()
                cwd = adapter._workdir.name
                names = await adapter._server_names(client, cwd)
                self.assertEqual(names, {"marker"})
                thread = await client.request("thread/start", {
                    "cwd": cwd, "ephemeral": True, "sandbox": "read-only",
                    "approvalPolicy": "on-request", "config": mod._thread_config(names),
                }, timeout_s=10)
                self.assertTrue(await adapter._verify_thread_settings(client, thread["thread"]["id"], cwd, names))
                self.assertEqual(mod.plan_isolation_verified(adapter.route_id), mod.checked_binary(shutil.which("codex")))
                await asyncio.sleep(0.3)
                self.assertFalse((Path(cwd) / "home" / ".codex" / "started").exists())
            self.assertFalse(marker.exists())


if __name__ == "__main__":
    unittest.main()
