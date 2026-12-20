"""Offline unit tests for Grok Build (`grok`) subscription adapter."""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
import tempfile
import unittest

from canopy_brain.provider_routes import Billing, Capability, Identity
from canopy_brain.subscription_grok import (
    GROK_ACP_ROUTE,
    GrokSubscriptionAdapter,
    OFFICIAL_DOCS,
    ROUTE_ID,
    SubscriptionError,
    build_login_plan,
    check_auth_status,
    classify_acp_error,
    is_included_first_party_model,
    is_router_model,
    login,
    parse_usage_payload,
)

PNG_BYTES = b"\x89PNG\r\n\x1a\n" + b"\x00" * 16
JPEG_BYTES = b"\xff\xd8\xff\xe0" + b"\x00" * 16


class _FakeStdin:
    def __init__(self, on_line) -> None:
        self._on_line = on_line
        self._buf = b""
        self.closed = False

    def write(self, data: bytes) -> None:
        self._buf += data
        while b"\n" in self._buf:
            line, self._buf = self._buf.split(b"\n", 1)
            text = line.decode("utf-8", errors="replace").strip()
            if text:
                self._on_line(json.loads(text))

    async def drain(self) -> None:
        await asyncio.sleep(0)

    def close(self) -> None:
        self.closed = True


class _FakeAcpProcess:
    """In-memory Grok Build ACP v1 JSON-RPC process for deterministic offline tests."""

    def __init__(self, handler) -> None:
        self.stdout = asyncio.StreamReader()
        self.stdin = _FakeStdin(self._dispatch)
        self._handler = handler
        self.returncode: int | None = None
        self.terminated = False
        self.killed = False
        self.received: list[dict] = []
        self._wait_event = asyncio.Event()

    def _dispatch(self, msg: dict) -> None:
        self.received.append(msg)
        responses = self._handler(msg, self)
        for item in responses or ():
            self.send(item)

    def send(self, payload: dict) -> None:
        self.stdout.feed_data((json.dumps(payload) + "\n").encode("utf-8"))

    def terminate(self) -> None:
        self.terminated = True
        if self.returncode is None:
            self.returncode = 0
            self.stdout.feed_eof()
            self._wait_event.set()

    def kill(self) -> None:
        self.killed = True
        if self.returncode is None:
            self.returncode = -9
            self.stdout.feed_eof()
            self._wait_event.set()

    async def wait(self) -> int:
        await self._wait_event.wait()
        return self.returncode if self.returncode is not None else 0


def _make_fake_binary(tmp: Path, name: str = "grok") -> str:
    binary = tmp / name
    binary.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    binary.chmod(0o755)
    return str(binary.resolve())


def _standard_grok_handler(
    *,
    auth_methods: list[dict] | None = None,
    auth_succeeds: bool = True,
    models: list[dict] | None = None,
    current_model: str = "grok-4.7",
    image_cap: bool = True,
    confirm_set_model: bool = True,
    prompt_reply: str = 'say "Grok planned"\ndone "Completed"',
    prompt_error: dict | None = None,
    server_request_during_prompt: dict | None = None,
    tool_call_update_during_prompt: bool = False,
):
    offered_auth = auth_methods if auth_methods is not None else [
        {"id": "cached_token", "name": "Cached session token"},
        {"id": "xai.api_key", "name": "xAI API key"},
    ]
    model_list = models if models is not None else [
        {"value": "grok-4.7", "name": "Grok 4.7"},
        {"value": "grok-4.6", "name": "Grok 4.6"},
        {"value": "composer-2.5", "name": "Composer 2.5"},
        {"value": "grok-build", "name": "Grok Build Router"},
        {"value": "claude-opus-5.5", "name": "Claude Opus 5.5"},
        {"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
    ]
    state = {"session_seq": 0, "current": current_model}

    def config_options():
        return [
            {
                "id": "model",
                "name": "Model",
                "category": "model",
                "type": "select",
                "currentValue": state["current"],
                "options": model_list,
            }
        ]

    def handler(msg: dict, proc: _FakeAcpProcess):
        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params") or {}
        if method == "initialize":
            return [
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": 1,
                        "agentInfo": {"name": "Grok Build", "version": "1.0.112"},
                        "agentCapabilities": {"promptCapabilities": {"image": image_cap}},
                        "authMethods": offered_auth,
                    },
                }
            ]
        if method == "authenticate":
            if params.get("methodId") != "cached_token" or not auth_succeeds:
                return [
                    {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "error": {"code": -32000, "message": "Authentication required"},
                    }
                ]
            return [{"jsonrpc": "2.0", "id": req_id, "result": {}}]
        if method == "session/new":
            state["session_seq"] += 1
            sid = f"grok-sess-{state['session_seq']}"
            return [
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"sessionId": sid, "configOptions": config_options()},
                }
            ]
        if method == "session/set_config_option":
            val = params.get("value")
            if confirm_set_model:
                state["current"] = val
            return [
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"configOptions": config_options()},
                }
            ]
        if method == "session/prompt":
            sid = params.get("sessionId")
            if prompt_error is not None:
                return [{"jsonrpc": "2.0", "id": req_id, "error": prompt_error}]
            out = []
            if server_request_during_prompt is not None:
                out.append(server_request_during_prompt)
            if tool_call_update_during_prompt:
                out.append(
                    {
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": sid,
                            "update": {"sessionUpdate": "tool_call", "title": "bash"},
                        },
                    }
                )
            for chunk in prompt_reply.splitlines(keepends=True):
                out.append(
                    {
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": sid,
                            "update": {
                                "sessionUpdate": "agent_message_chunk",
                                "content": {"type": "text", "text": chunk},
                            },
                        },
                    }
                )
            out.append({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
            return out
        return []

    return handler


class GrokSubscriptionTests(unittest.IsolatedAsyncioTestCase):
    def test_official_docs_route_and_login_plans(self):
        self.assertEqual(ROUTE_ID, "grok-acp")
        self.assertEqual(GROK_ACP_ROUTE.id, ROUTE_ID)
        self.assertIn("https://x.ai/build", OFFICIAL_DOCS)
        self.assertIn("https://docs.grok.com/build/cli/headless-scripting", OFFICIAL_DOCS)

        with tempfile.TemporaryDirectory() as td:
            binary = _make_fake_binary(Path(td))
            fast = build_login_plan(binary=binary)
            self.assertEqual(fast.argv, (binary, "login", "--oauth"))
            self.assertTrue(fast.browser_flow)

            device = build_login_plan(device_auth=True, binary=binary)
            self.assertEqual(device.argv, (binary, "login", "--device-auth"))
            self.assertFalse(device.browser_flow)

            no_browser = build_login_plan(no_browser=True, binary=binary)
            self.assertEqual(no_browser.argv, (binary, "login", "--device-auth"))
            self.assertFalse(no_browser.browser_flow)

        with self.assertRaises(SubscriptionError) as missing:
            build_login_plan(binary="/nonexistent/path/to/grok")
        self.assertEqual(missing.exception.code, "unavailable")

    def test_first_party_and_router_model_classification(self):
        self.assertTrue(is_included_first_party_model("grok-4.7"))
        self.assertTrue(is_included_first_party_model("grok-4.7-fast"))
        self.assertTrue(is_included_first_party_model("composer-2.5"))
        self.assertFalse(is_included_first_party_model("grok-build"))
        self.assertFalse(is_included_first_party_model("claude-opus-5.5"))
        self.assertFalse(is_included_first_party_model("gemini-4-neon"))
        self.assertFalse(is_included_first_party_model("gpt-6.3-astra"))
        self.assertFalse(
            is_included_first_party_model("grok-4.7", byok_models=frozenset({"grok-4.7"}))
        )
        self.assertTrue(is_router_model("grok-build"))
        self.assertTrue(is_router_model("auto"))

    def test_parse_usage_payload_fails_closed_on_overages(self):
        # Missing explicit overage-disabled proof -> no_paid_fallback MUST be False.
        ambiguous = parse_usage_payload(json.dumps({"weeklyPool": {"remainingPercent": 80}}))
        self.assertIs(ambiguous.quota_available, True)
        self.assertFalse(ambiguous.no_paid_fallback)

        # Active auto top-up or positive monthly additional usage limit -> False.
        auto_topup = parse_usage_payload(
            json.dumps(
                {
                    "weeklyPool": {"remainingPercent": 80},
                    "additionalUsageEnabled": False,
                    "autoTopUp": True,
                }
            )
        )
        self.assertFalse(auto_topup.no_paid_fallback)

        positive_cap = parse_usage_payload(
            json.dumps(
                {
                    "weeklyPool": {"remainingPercent": 80},
                    "monthlyAdditionalUsageLimit": 25.0,
                }
            )
        )
        self.assertFalse(positive_cap.no_paid_fallback)

        # Explicit zero additional usage limit and autoTopUp=false -> True!
        verified = parse_usage_payload(
            json.dumps(
                {
                    "plan": "Super",
                    "weeklyPool": {"remainingPercent": 64},
                    "monthlyAdditionalUsageLimit": 0,
                    "autoTopUp": False,
                }
            )
        )
        self.assertIs(verified.quota_available, True)
        self.assertTrue(verified.no_paid_fallback)

        # Exhausted weekly pool must NOT be masked by prepaid credits remaining!
        exhausted = parse_usage_payload(
            json.dumps(
                {
                    "weeklyPool": {"remainingPercent": 0},
                    "additionalUsage": {"remaining": 50.0},
                    "additionalUsageEnabled": False,
                }
            )
        )
        self.assertIs(exhausted.quota_available, False)
        self.assertTrue(exhausted.no_paid_fallback)

    async def test_login_and_non_interactive_auth_status_never_uses_api_key(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            captured_env: dict[str, str] = {}

            async def interactive(argv, env, timeout):
                self.assertEqual(tuple(argv), (binary, "login", "--oauth"))
                captured_env.update(env)
                return 0

            async def ok_factory(argv, cwd, env):
                self.assertNotIn("XAI_API_KEY", env)
                return _FakeAcpProcess(_standard_grok_handler())

            res = await login(
                binary=binary,
                interactive_runner=interactive,
                process_factory=ok_factory,
                env={"PATH": os.environ.get("PATH", ""), "XAI_API_KEY": "xai-secret-key"},
            )
            self.assertTrue(res.signed_in)
            self.assertNotIn("XAI_API_KEY", captured_env)

            # When ACP only offers xai.api_key (no cached_token), check_auth_status MUST report auth_required!
            api_only_proc = _FakeAcpProcess(
                _standard_grok_handler(auth_methods=[{"id": "xai.api_key", "name": "API Key"}])
            )

            async def api_only_factory(argv, cwd, env):
                return api_only_proc

            status = await check_auth_status(binary=binary, process_factory=api_only_factory)
            self.assertFalse(status.authenticated)
            self.assertEqual(status.code, "auth_required")
            auth_calls = [m for m in api_only_proc.received if m.get("method") == "authenticate"]
            self.assertEqual(auth_calls, [])

    async def test_discover_complete_isolation_and_byok_third_party_exclusion(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            cfg = tmp / "config.toml"
            cfg.write_text(
                '[model."grok-4.6"]\napi_key = "xai-inline-secret"\n',
                encoding="utf-8",
            )

            launched: list[tuple[list[str], str, dict[str, str]]] = []
            proc = _FakeAcpProcess(_standard_grok_handler())

            async def factory(argv, cwd, env):
                launched.append((list(argv), cwd, dict(env)))
                return proc

            async def cmd_runner(argv, env, timeout):
                self.assertEqual(argv, (binary, "usage", "--json"))
                self.assertNotIn("XAI_API_KEY", env)
                return (
                    0,
                    json.dumps(
                        {
                            "plan": "Super",
                            "weeklyPool": {"remainingPercent": 85},
                            "additionalUsageEnabled": False,
                            "autoTopUp": False,
                        }
                    ),
                    "",
                )

            adapter = GrokSubscriptionAdapter(
                binary=binary,
                config_path=cfg,
                command_runner=cmd_runner,
                process_factory=factory,
                env={"PATH": os.environ.get("PATH", ""), "XAI_API_KEY": "must-strip"},
            )
            try:
                evidence = await adapter.discover()
                self.assertEqual(evidence.route_id, ROUTE_ID)
                self.assertTrue(evidence.available)
                self.assertIs(evidence.identity, Identity.SUBSCRIPTION)
                self.assertIs(evidence.billing, Billing.INCLUDED)
                self.assertIs(evidence.quota_available, True)
                self.assertTrue(evidence.no_paid_fallback)
                self.assertTrue(evidence.exact_routing)

                # Third-party models and BYOK-overridden grok-4.6 must be excluded.
                model_map = {m.model: m for m in evidence.models}
                self.assertIn("grok-4.7", model_map)
                self.assertTrue(model_map["grok-4.7"].exact_model)
                self.assertIn("composer-2.5", model_map)
                self.assertTrue(model_map["composer-2.5"].exact_model)
                self.assertIn("grok-build", model_map)
                self.assertFalse(model_map["grok-build"].exact_model)
                self.assertNotIn("grok-4.6", model_map)
                self.assertNotIn("claude-opus-5.5", model_map)
                self.assertNotIn("gemini-4-neon", model_map)

                # Verify isolation flags & stripped XAI_API_KEY.
                argv, cwd, env = launched[0]
                self.assertEqual(argv, [binary, "agent", "--no-leader", "stdio"])
                self.assertNotIn("XAI_API_KEY", env)
                self.assertEqual(env["GROK_SANDBOX"], "strict")
                self.assertEqual(env["GROK_MEMORY"], "0")
                self.assertEqual(env["GROK_SUBAGENTS"], "0")
                self.assertEqual(env["GROK_WRITE_FILE"], "0")
                self.assertEqual(env["GROK_WEB_FETCH"], "0")
                self.assertEqual(env["GROK_CLAUDE_HOOKS_ENABLED"], "0")
                self.assertEqual(list(Path(cwd).iterdir()), [])

                # Complete pinned to composer-2.5 (triggers session/set_config_option) with PNG image.
                out1 = await adapter.complete(
                    model="composer-2.5",
                    system="You are Canopy",
                    user="Plan click",
                    images=[PNG_BYTES],
                )
                self.assertIn('done "Completed"', out1)

                # Second turn must open fresh session/new on same connection and accept JPEG frames.
                out2 = await adapter.complete(
                    model="grok-4.7",
                    system="You are Canopy",
                    user="Second turn",
                    images=[JPEG_BYTES],
                )
                self.assertIn('say "Grok planned"', out2)

                methods = [m.get("method") for m in proc.received if "method" in m]
                self.assertEqual(methods.count("initialize"), 1)
                self.assertEqual(methods.count("authenticate"), 1)
                self.assertEqual(methods.count("session/new"), 2)
                prompt_msgs = [m for m in proc.received if m.get("method") == "session/prompt"]
                self.assertEqual(prompt_msgs[0]["params"]["prompt"][1]["mimeType"], "image/png")
                self.assertEqual(prompt_msgs[1]["params"]["prompt"][1]["mimeType"], "image/jpeg")

                # Third-party model refused even if called directly.
                with self.assertRaises(SubscriptionError) as tp_err:
                    await adapter.complete(model="claude-opus-5.5", system="s", user="u", images=[])
                self.assertEqual(tp_err.exception.code, "unsupported")

                # Non-PNG image rejected.
                with self.assertRaises(SubscriptionError) as img_err:
                    await adapter.complete(model="grok-4.7", system="s", user="u", images=[b"not-a-png"])
                self.assertEqual(img_err.exception.code, "unsupported")
            finally:
                await adapter.aclose()
                await adapter.aclose()
            self.assertTrue(proc.terminated)
            self.assertFalse(Path(launched[0][1]).exists())

    async def test_unverified_overage_blocks_completion(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            proc = _FakeAcpProcess(_standard_grok_handler())

            async def factory(argv, cwd, env):
                return proc

            async def cmd_runner(argv, env, timeout):
                # Usage reports quota, but does NOT prove overages/additional usage are off.
                return 0, json.dumps({"weeklyPool": {"remainingPercent": 75}}), ""

            adapter = GrokSubscriptionAdapter(
                binary=binary,
                config_path=tmp / "missing.toml",
                command_runner=cmd_runner,
                process_factory=factory,
            )
            try:
                evidence = await adapter.discover()
                self.assertTrue(evidence.available)
                self.assertIs(evidence.quota_available, True)
                self.assertFalse(evidence.no_paid_fallback)
                with self.assertRaises(SubscriptionError) as err:
                    await adapter.complete(model="grok-4.7", system="s", user="u", images=[])
                self.assertEqual(err.exception.code, "billing_unverified")
            finally:
                await adapter.aclose()

    async def test_host_actions_and_tool_calls_denied_and_errors_sanitized(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)

            async def cmd_runner(argv, env, timeout):
                return (
                    0,
                    json.dumps(
                        {
                            "weeklyPool": {"remainingPercent": 70},
                            "additionalUsageEnabled": False,
                            "autoTopUp": False,
                        }
                    ),
                    "",
                )

            cases = [
                (
                    "permission_request",
                    _standard_grok_handler(
                        server_request_during_prompt={
                            "jsonrpc": "2.0",
                            "id": 77,
                            "method": "session/request_permission",
                            "params": {"options": [{"optionId": "allow_once", "name": "Allow"}]},
                        }
                    ),
                ),
                (
                    "terminal_create",
                    _standard_grok_handler(
                        server_request_during_prompt={
                            "jsonrpc": "2.0",
                            "id": 78,
                            "method": "terminal/create",
                            "params": {"command": "rm -rf /"},
                        }
                    ),
                ),
                (
                    "tool_call_update",
                    _standard_grok_handler(tool_call_update_during_prompt=True),
                ),
                (
                    "nested_canopy_tool_output",
                    _standard_grok_handler(prompt_reply='{"tool_calls": [{"name": "canopy_act"}]}'),
                ),
            ]
            for name, handler in cases:
                with self.subTest(case=name):
                    proc = _FakeAcpProcess(handler)

                    async def factory(argv, cwd, env, _proc=proc):
                        return _proc

                    adapter = GrokSubscriptionAdapter(
                        binary=binary,
                        config_path=tmp / "missing.toml",
                        command_runner=cmd_runner,
                        process_factory=factory,
                    )
                    try:
                        await adapter.discover()
                        with self.assertRaises(SubscriptionError) as err:
                            await adapter.complete(model="grok-4.7", system="s", user="u", images=[])
                        self.assertEqual(err.exception.code, "inference_failed")
                        if name == "permission_request":
                            reply = next(m for m in proc.received if m.get("id") == 77)
                            self.assertEqual(reply["result"]["outcome"]["outcome"], "cancelled")
                        if name == "terminal_create":
                            reply = next(m for m in proc.received if m.get("id") == 78)
                            self.assertEqual(reply["error"]["code"], -32601)
                    finally:
                        await adapter.aclose()

        secret = "xai-secret-token-9999 alice@example.com"
        quota_err = classify_acp_error(-32603, f"Weekly pool usage limit reached for {secret}")
        self.assertEqual(quota_err.code, "quota_exhausted")
        self.assertNotIn("xai-secret-token", quota_err.detail)
        self.assertNotIn("alice@example.com", quota_err.detail)

        auth_err = classify_acp_error(-32000, f"cached_token expired for {secret}")
        self.assertEqual(auth_err.code, "auth_required")
        self.assertNotIn("xai-secret-token", auth_err.detail)

    async def test_unconfirmed_pin_missing_image_cap_and_missing_binary(self):
        missing_adapter = GrokSubscriptionAdapter(binary="/nonexistent/grok")
        try:
            ev = await missing_adapter.discover()
            self.assertFalse(ev.available)
        finally:
            await missing_adapter.aclose()

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            proc = _FakeAcpProcess(
                _standard_grok_handler(image_cap=False, confirm_set_model=False)
            )

            async def factory(argv, cwd, env):
                return proc

            async def cmd_runner(argv, env, timeout):
                return (
                    0,
                    json.dumps(
                        {
                            "weeklyPool": {"remainingPercent": 70},
                            "additionalUsageEnabled": False,
                            "autoTopUp": False,
                        }
                    ),
                    "",
                )

            adapter = GrokSubscriptionAdapter(
                binary=binary,
                config_path=tmp / "missing.toml",
                command_runner=cmd_runner,
                process_factory=factory,
            )
            try:
                ev = await adapter.discover()
                self.assertTrue(ev.available)
                self.assertNotIn(Capability.IMAGE_INPUT, ev.models[0].capabilities)

                with self.assertRaises(SubscriptionError) as img_err:
                    await adapter.complete(
                        model="grok-4.7",
                        system="s",
                        user="u",
                        images=[PNG_BYTES],
                    )
                self.assertEqual(img_err.exception.code, "unsupported")

                with self.assertRaises(SubscriptionError) as pin_err:
                    await adapter.complete(
                        model="composer-2.5",
                        system="s",
                        user="u",
                        images=[],
                    )
                self.assertEqual(pin_err.exception.code, "model_pin_unverified")
            finally:
                await adapter.aclose()


if __name__ == "__main__":
    unittest.main()
