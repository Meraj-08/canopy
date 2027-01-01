"""Offline unit tests for Google Antigravity (`agy`) subscription adapter."""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from canopy_brain.provider_routes import (
    Billing,
    Capability,
    Identity,
    RouteRequest,
    select_route,
)
from canopy_brain import agy_profile, subscription_antigravity as agy_mod
from canopy_brain.subscription_antigravity import (
    AntigravitySubscriptionAdapter,
    OFFICIAL_DOCS,
    ROUTE_ID,
    SubscriptionError,
    build_login_plan,
    check_auth_status,
    classify_acp_error,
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
    """In-memory ACP v1 JSON-RPC server process for deterministic offline testing."""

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


def _make_fake_binary(tmp: Path, name: str = "agy") -> str:
    binary = tmp / name
    binary.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    binary.chmod(0o755)
    return str(binary.resolve())


def _standard_agy_handler(
    *,
    models: list[dict] | None = None,
    current_model: str = "gemini-4-neon-medium",
    image_cap: bool = True,
    confirm_set_model: bool = True,
    prompt_reply: str = 'say "Ready"\ndone "Planned"',
    prompt_error: dict | None = None,
    server_request_during_prompt: dict | None = None,
    tool_call_update_during_prompt: bool = False,
    auth_error_on_session_new: bool = False,
    grouped_options: bool = False,
):
    model_list = models if models is not None else [
        {"value": "gemini-4-neon-medium", "name": "Gemini 4 Neon (Medium)"},
        {"value": "gemini-4-hydrogen-high", "name": "Gemini 4 Hydrogen (High)"},
        {"value": "gemini-pro-orchestrator", "name": "Orchestrator (Neon)"},
        {"value": "claude-sonnet-5-5", "name": "Claude Sonnet 5.5"},
    ]
    state = {"session_seq": 0, "current": current_model}

    def config_options():
        if grouped_options:
            opts = [{"group": "gemini", "name": "Gemini", "options": model_list}]
        else:
            opts = model_list
        return [
            {
                "id": "model",
                "name": "Model",
                "category": "model",
                "type": "select",
                "currentValue": state["current"],
                "options": opts,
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
                        "agentInfo": {"name": "Antigravity ACP Server", "version": "1.5.31"},
                        "agentCapabilities": {"promptCapabilities": {"image": image_cap}},
                        "authMethods": [
                            {"id": "oauth-personal", "name": "Continue with Google"},
                            {"id": "gemini-api-key", "name": "Gemini API key"},
                        ],
                    },
                }
            ]
        if method == "session/new":
            if auth_error_on_session_new:
                return [
                    {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "error": {"code": -32000, "message": "Authentication required"},
                    }
                ]
            state["session_seq"] += 1
            sid = f"agy-sess-{state['session_seq']}"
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
                            "update": {"sessionUpdate": "tool_call", "title": "run shell"},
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


class AntigravitySubscriptionTests(unittest.IsolatedAsyncioTestCase):
    async def test_passive_installation_and_direct_calls_never_touch_account(self):
        with tempfile.TemporaryDirectory() as td, patch.object(Path, "home", return_value=Path(td)), \
                patch.object(agy_mod, "_read_cli_settings") as settings, \
                patch("asyncio.create_subprocess_exec") as launch:
            for folder in (".npm-global", ".npm", ".volta"):
                directory = Path(td) / folder / "bin"
                directory.mkdir(parents=True)
                binary = _make_fake_binary(directory)
                self.assertEqual(agy_mod.resolve_agy_binary(search_path=".:relative"), binary)
                adapter = AntigravitySubscriptionAdapter(binary=binary)
                for operation in (adapter.discover(), check_auth_status(binary=binary), login(binary=binary)):
                    with self.assertRaises(SubscriptionError) as error:
                        await operation
                    self.assertEqual(error.exception.code, "tools_unverified")
                Path(binary).unlink()
            settings.assert_not_called()
            launch.assert_not_called()

    async def test_split_model_requires_cli_and_correlated_session_confirmation(self):
        for level_id, drift in (("thought_level", False), ("thinking_level", False), ("effort", True)):
            with self.subTest(level=level_id), tempfile.TemporaryDirectory() as td:
                tmp = Path(td)
                binary = _make_fake_binary(tmp)
                settings = tmp / "settings.json"
                settings.write_text('{"useG1Credits":false}')
                base = "gemini-4-neon"
                model = base + "-high"
                state = {"model": "gemini-4-carbon", level_id: "low"}
                default = _standard_agy_handler()

                async def runner(argv, env, timeout):
                    return 0, {
                        "login": "fixture",
                        "usage": '{"useG1Credits":false,"remainingPercent":75}',
                        "models": f"{model}  Gemini Neon High\n{base}-max Gemini Max\ngemini-other-high Other",
                    }[argv[1]], ""

                def handler(msg, proc):
                    replies = default(msg, proc)
                    if msg.get("method") in ("session/new", "session/set_config_option"):
                        params = msg["params"]
                        if "configId" in params:
                            state[params["configId"]] = params["value"]
                            if drift and params["configId"] == level_id:
                                state["model"] = "gemini-4-carbon"
                        replies[0]["result"]["configOptions"] = [
                            {"id": key, "category": category, "type": "select", "currentValue": state[key],
                             "options": [{"value": v} for v in values]}
                            for key, category, values in (("model", "model", [base, "gemini-4-carbon"]),
                                                          (level_id, "thought_level", ["low", "high"]))
                        ]
                    return replies

                proc = _FakeAcpProcess(handler)

                async def factory(*args):
                    return proc

                adapter = AntigravitySubscriptionAdapter(binary=binary, settings_path=settings,
                                                         command_runner=runner, process_factory=factory)
                try:
                    evidence = await adapter.discover()
                    self.assertEqual({o.model for o in evidence.models}, {base, "gemini-4-carbon", model})
                    request = adapter.complete(model=model, system="fixture", user="fixture", images=[])
                    if drift:
                        with self.assertRaises(SubscriptionError) as err:
                            await request
                        self.assertEqual(err.exception.code, "model_pin_unverified")
                    else:
                        self.assertIn("Ready", await request)
                    self.assertEqual([(m["params"]["configId"], m["params"]["value"]) for m in proc.received
                                      if m.get("method") == "session/set_config_option"],
                                     [("model", base), (level_id, "high")])
                    self.assertEqual(sum(m.get("method") == "session/prompt" for m in proc.received), int(not drift))
                finally:
                    await adapter.aclose()

    async def test_no_real_acp_process_without_tool_isolation(self):
        adapter = AntigravitySubscriptionAdapter()
        with patch("asyncio.create_subprocess_exec") as launch, self.assertRaises(SubscriptionError) as error:
            await adapter._start_acp("agy", {})
        self.assertEqual(error.exception.code, "tools_unverified")
        launch.assert_not_called()

    async def test_usage_timeout_is_distinct(self):
        async def slow(argv, env, timeout):
            self.assertEqual(timeout, 30.0)
            raise SubscriptionError("timeout", "Timed out")
        adapter = AntigravitySubscriptionAdapter(command_runner=slow)
        with self.assertRaises(SubscriptionError) as error:
            await adapter._probe_usage("fake", {})
        self.assertEqual(error.exception.code, "timeout")

    def test_official_docs_and_login_plans(self):
        self.assertEqual(ROUTE_ID, "antigravity-acp")
        self.assertTrue(all(url.startswith("https://antigravity.google/docs/") for url in OFFICIAL_DOCS))

        with tempfile.TemporaryDirectory() as td:
            binary = _make_fake_binary(Path(td))
            fast = build_login_plan(binary=binary)
            self.assertEqual(fast.argv, (binary, "login"))
            self.assertEqual(fast.display_command, "agy login")
            self.assertTrue(fast.browser_flow)

            headless = build_login_plan(no_browser=True, binary=binary)
            self.assertEqual(headless.argv, (binary, "login", "--no-browser"))
            self.assertFalse(headless.browser_flow)

            acp_term = build_login_plan(terminal_acp_login=True, binary=binary)
            self.assertEqual(acp_term.argv, (binary, "acp", "--login"))
            self.assertFalse(acp_term.browser_flow)

        with self.assertRaises(SubscriptionError) as missing:
            build_login_plan(binary="/nonexistent/path/to/agy")
        self.assertEqual(missing.exception.code, "unavailable")

    async def test_login_strips_api_keys_and_verifies_status(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            settings = tmp / "settings.json"
            captured_env: dict[str, str] = {}
            captured_argv: list[tuple[str, ...]] = []

            async def interactive(argv, env, timeout):
                captured_argv.append(tuple(argv))
                captured_env.update(env)
                return 0

            async def status_cmd(argv, env, timeout):
                captured_argv.append(tuple(argv))
                self.assertNotIn("GEMINI_API_KEY", env)
                self.assertNotIn("AGY_ADC_AUTH", env)
                return 0, "Signed in", ""

            res = await login(
                binary=binary,
                settings_path=settings,
                interactive_runner=interactive,
                status_runner=status_cmd,
                env={
                    "PATH": os.environ.get("PATH", ""),
                    "GEMINI_API_KEY": "secret-key",
                    "AGY_ADC_AUTH": "true",
                    "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/adc.json",
                },
            )
            self.assertTrue(res.signed_in)
            self.assertEqual(captured_argv[0], (binary, "login"))
            self.assertEqual(captured_argv[1], (binary, "login", "--status"))
            self.assertNotIn("GEMINI_API_KEY", captured_env)
            self.assertNotIn("AGY_ADC_AUTH", captured_env)
            self.assertNotIn("GOOGLE_APPLICATION_CREDENTIALS", captured_env)

            async def failing_interactive(argv, env, timeout):
                return 1

            with self.assertRaises(SubscriptionError) as err:
                await login(binary=binary, settings_path=settings, interactive_runner=failing_interactive)
            self.assertEqual(err.exception.code, "auth_required")

    async def test_check_auth_status_rejects_gemini_api_key_mode(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            settings = tmp / "settings.json"
            settings.write_text(json.dumps({"modelProvider": "gemini"}), encoding="utf-8")

            called = False

            async def cmd_runner(argv, env, timeout):
                nonlocal called
                called = True
                return 0, "", ""

            status = await check_auth_status(
                binary=binary,
                settings_path=settings,
                command_runner=cmd_runner,
            )
            self.assertFalse(status.authenticated)
            self.assertEqual(status.code, "auth_required")
            self.assertFalse(called)

    def test_conflicting_billing_and_ambiguous_options(self):
        for usage in ({"payAsYouGo": False},
                      {"payAsYouGo": "unknown", "useG1Credits": False},
                      {"enableAiCreditOverages": True, "useG1Credits": False}):
            self.assertFalse(parse_usage_payload(json.dumps(usage)).overage_explicitly_disabled)
        option = {"type": "select", "id": "model", "options": [{"value": "example"}]}
        for options in ([option, option], [dict(option, options=option["options"] * 2)]):
            self.assertEqual(agy_mod._select_option({"configOptions": options}, {"model"}), ("", (), None))

    def test_parse_usage_payload_variants(self):
        ok = parse_usage_payload(
            json.dumps(
                {
                    "plan": "Google AI Pro",
                    "useG1Credits": False,
                    "quotas": [
                        {"group": "Gemini models", "remainingPercent": 80},
                        {"group": "Claude and GPT", "remainingPercent": 0},
                    ],
                }
            )
        )
        self.assertTrue(ok.quota_available)
        self.assertFalse(ok.overage_or_payg)
        self.assertTrue(ok.overage_explicitly_disabled)
        self.assertIs(ok.group_availability.get("gemini"), True)
        self.assertIs(ok.group_availability.get("claude"), False)

        exhausted = parse_usage_payload(json.dumps({"quotas": [{"group": "Gemini", "remainingFraction": 0.0}]}))
        self.assertIs(exhausted.quota_available, False)

        payg = parse_usage_payload(json.dumps({"planType": "workspace_pay_as_you_go", "quotas": [{"remaining": 100}]}))
        self.assertTrue(payg.overage_or_payg)

        unknown = parse_usage_payload("not-json")
        self.assertIsNone(unknown.quota_available)

    async def test_only_the_usage_report_runs_outside_the_sandbox(self):
        class Started(Exception):
            pass

        seen = []

        async def start(*argv, **options):
            seen.append((argv, options["env"]))
            raise Started

        with tempfile.TemporaryDirectory() as td:
            binary = _make_fake_binary(Path(td))
            with agy_profile.AntigravityProfile(Path(td) / "base") as profile:
                adapter = AntigravitySubscriptionAdapter(binary=binary)
                adapter._profile = profile
                with patch.object(asyncio, "create_subprocess_exec", start), \
                     patch.object(agy_profile, "sandbox_command", lambda tool, _: ("SANDBOX", tool)):
                    for args in [("usage", "--json"), ("usage",), ("usage", "--json", "-p"), ("login", "--status"), ("-p", "hi")]:
                        with self.assertRaises(Started):
                            await adapter._run_profile_command((binary, *args), profile.environment(), 1)
                    with self.assertRaises(Started):
                        await adapter._start_acp(binary, profile.environment())
                adapter._profile = None
        self.assertEqual(seen[0][0], (binary, "usage", "--json"))
        self.assertTrue(all(argv[:2] == ("SANDBOX", binary) for argv, _ in seen[1:]))
        # No key, token or setting of this process reaches it.
        self.assertEqual(set(seen[0][1]), {"HOME", "PATH", "TMPDIR", "LANG"})

    async def test_discover_select_route_complete_and_turn_isolation(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            settings = tmp / "settings.json"
            settings.write_text(json.dumps({"useG1Credits": False}), encoding="utf-8")

            launched: list[tuple[list[str], str, dict[str, str]]] = []
            proc = _FakeAcpProcess(_standard_agy_handler(grouped_options=True))

            async def process_factory(argv, cwd, env):
                launched.append((list(argv), cwd, dict(env)))
                return proc

            async def cmd_runner(argv, env, timeout):
                if argv[1:] == ("login", "--status"):
                    return 0, "Signed in", ""
                if argv[1:] == ("usage", "--json"):
                    return (
                        0,
                        json.dumps(
                            {
                                "plan": "Google AI Pro",
                                "useG1Credits": False,
                                "quotas": [
                                    {"group": "Gemini models", "remainingPercent": 72},
                                    {"group": "Claude models", "remainingPercent": 0},
                                ],
                            }
                        ),
                        "",
                    )
                raise AssertionError(f"Unexpected command: {argv}")

            adapter = AntigravitySubscriptionAdapter(
                binary=binary,
                settings_path=settings,
                command_runner=cmd_runner,
                process_factory=process_factory,
                env={"PATH": os.environ.get("PATH", ""), "GEMINI_API_KEY": "must-strip"},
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
                self.assertEqual(len(launched), 1)
                argv, cwd, env = launched[0]
                self.assertEqual(argv, [binary, "acp", "--stdio", "--disable-telemetry", "--include-default-customizations=false", "--sandbox"])
                self.assertNotEqual(cwd, str(tmp))
                self.assertEqual(list(Path(cwd).iterdir()), [])
                self.assertNotIn("GEMINI_API_KEY", env)

                # Verify provider_routes.select_route accepts exact pinned model.
                req_current = RouteRequest(
                    ROUTE_ID,
                    "gemini-4-neon-medium",
                    Billing.INCLUDED,
                    required=frozenset({Capability.TEXT, Capability.IMAGE_INPUT}),
                    allow_cloud=True,
                )
                readiness = select_route(req_current, evidence)
                self.assertTrue(readiness.ready)

                # Verify Orchestrator router model fails exact pin check.
                req_router = RouteRequest(
                    ROUTE_ID,
                    "gemini-pro-orchestrator",
                    Billing.INCLUDED,
                    allow_cloud=True,
                )
                self.assertEqual(select_route(req_router, evidence).code, "model_pin_unverified")

                # Verify another exact model requests ACP config switch and completes on same connection.
                req_other = RouteRequest(
                    ROUTE_ID,
                    "gemini-4-hydrogen-high",
                    Billing.INCLUDED,
                    allow_cloud=True,
                )
                readiness_other = select_route(req_other, evidence)
                self.assertEqual(readiness_other.code, "acp_model_unconfirmed")
                self.assertIsNotNone(readiness_other.acp_config)

                out1 = await adapter.complete(
                    model="gemini-4-hydrogen-high",
                    system="You are Canopy",
                    user="Focus search",
                    images=[PNG_BYTES],
                )
                self.assertIn('done "Planned"', out1)

                # Second turn must open a fresh session/new on the SAME connection (no 2nd initialize)
                # and accept JPEG frames matching canopy_brain.subscription.image_mime_type.
                out2 = await adapter.complete(
                    model="gemini-4-neon-medium",
                    system="You are Canopy",
                    user="Second isolated turn",
                    images=[JPEG_BYTES],
                )
                self.assertIn('say "Ready"', out2)

                methods = [m.get("method") for m in proc.received if "method" in m]
                self.assertEqual(methods.count("initialize"), 1)
                self.assertEqual(methods.count("session/new"), 2)
                self.assertEqual(methods.count("session/set_config_option"), 2)
                prompt_msgs = [m for m in proc.received if m.get("method") == "session/prompt"]
                self.assertEqual(prompt_msgs[0]["params"]["prompt"][1]["mimeType"], "image/png")
                self.assertEqual(prompt_msgs[1]["params"]["prompt"][1]["mimeType"], "image/jpeg")

                # Verify clientCapabilities explicitly disabled fs and terminal.
                init_msg = next(m for m in proc.received if m.get("method") == "initialize")
                self.assertEqual(
                    init_msg["params"]["clientCapabilities"],
                    {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False},
                )

                # Verify per-group quota exhaustion blocks Claude model even when Gemini has quota.
                with self.assertRaises(SubscriptionError) as claude_err:
                    await adapter.complete(
                        model="claude-sonnet-5-5",
                        system="sys",
                        user="usr",
                        images=[],
                    )
                self.assertEqual(claude_err.exception.code, "quota_exhausted")

                # Verify unsupported image bytes rejected.
                with self.assertRaises(SubscriptionError) as img_err:
                    await adapter.complete(
                        model="gemini-4-neon-medium",
                        system="sys",
                        user="usr",
                        images=[b"GIF89a-unsupported"],
                    )
                self.assertEqual(img_err.exception.code, "unsupported")
            finally:
                await adapter.aclose()
                await adapter.aclose()  # idempotent
            self.assertTrue(proc.terminated)
            self.assertFalse(Path(launched[0][1]).exists())

    async def test_overages_and_unverified_billing_fail_closed(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            settings = tmp / "settings.json"
            settings.write_text(json.dumps({"useG1Credits": True}), encoding="utf-8")

            proc = _FakeAcpProcess(_standard_agy_handler())

            async def process_factory(argv, cwd, env):
                return proc

            async def cmd_runner(argv, env, timeout):
                if argv[1:] == ("login", "--status"):
                    return 0, "", ""
                return 0, json.dumps({"quotas": [{"group": "Gemini", "remainingPercent": 50}]}), ""

            adapter = AntigravitySubscriptionAdapter(
                binary=binary,
                settings_path=settings,
                command_runner=cmd_runner,
                process_factory=process_factory,
            )
            try:
                evidence = await adapter.discover()
                self.assertFalse(evidence.no_paid_fallback)
                req = RouteRequest(ROUTE_ID, "gemini-4-neon-medium", Billing.INCLUDED, allow_cloud=True)
                self.assertEqual(select_route(req, evidence).code, "billing_unverified")
                with self.assertRaises(SubscriptionError) as err:
                    await adapter.complete(model="gemini-4-neon-medium", system="s", user="u", images=[])
                self.assertEqual(err.exception.code, "billing_unverified")
            finally:
                await adapter.aclose()

            # Also fail closed when settings.json has useG1Credits=false but
            # `agy usage --json` omits explicit overage-disabled fields.
            settings.write_text(json.dumps({"useG1Credits": False}), encoding="utf-8")
            proc2 = _FakeAcpProcess(_standard_agy_handler())

            async def process_factory2(argv, cwd, env):
                return proc2

            adapter2 = AntigravitySubscriptionAdapter(
                binary=binary,
                settings_path=settings,
                command_runner=cmd_runner,
                process_factory=process_factory2,
            )
            try:
                evidence2 = await adapter2.discover()
                self.assertTrue(evidence2.available)
                self.assertIs(evidence2.quota_available, True)
                self.assertFalse(evidence2.no_paid_fallback)
                req = RouteRequest(ROUTE_ID, "gemini-4-neon-medium", Billing.INCLUDED, allow_cloud=True)
                self.assertEqual(select_route(req, evidence2).code, "billing_unverified")
                with self.assertRaises(SubscriptionError) as err2:
                    await adapter2.complete(model="gemini-4-neon-medium", system="s", user="u", images=[])
                self.assertEqual(err2.exception.code, "billing_unverified")
            finally:
                await adapter2.aclose()

    async def test_permission_request_tool_call_and_nested_tool_output_denied(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            settings = tmp / "settings.json"
            settings.write_text(json.dumps({"useG1Credits": False}), encoding="utf-8")

            async def cmd_runner(argv, env, timeout):
                if argv[1:] == ("login", "--status"):
                    return 0, "", ""
                return 0, json.dumps({"useG1Credits": False, "quotas": [{"group": "Gemini", "remainingPercent": 90}]}), ""

            cases = [
                (
                    "permission_request",
                    _standard_agy_handler(
                        server_request_during_prompt={
                            "jsonrpc": "2.0",
                            "id": 99,
                            "method": "session/request_permission",
                            "params": {"options": [{"optionId": "allow", "name": "Allow"}]},
                        }
                    ),
                ),
                (
                    "fs_read_request",
                    _standard_agy_handler(
                        server_request_during_prompt={
                            "jsonrpc": "2.0",
                            "id": 100,
                            "method": "fs/read_text_file",
                            "params": {"path": "/etc/passwd"},
                        }
                    ),
                ),
                (
                    "tool_call_update",
                    _standard_agy_handler(tool_call_update_during_prompt=True),
                ),
                (
                    "nested_canopy_tool_line",
                    _standard_agy_handler(prompt_reply='canopy_act "click #1"'),
                ),
            ]
            for name, handler in cases:
                with self.subTest(case=name):
                    proc = _FakeAcpProcess(handler)

                    async def factory(argv, cwd, env, _proc=proc):
                        return _proc

                    adapter = AntigravitySubscriptionAdapter(
                        binary=binary,
                        settings_path=settings,
                        command_runner=cmd_runner,
                        process_factory=factory,
                    )
                    try:
                        await adapter.discover()
                        with self.assertRaises(SubscriptionError) as err:
                            await adapter.complete(
                                model="gemini-4-neon-medium",
                                system="sys",
                                user="usr",
                                images=[],
                            )
                        self.assertEqual(err.exception.code, "inference_failed")
                        if name == "permission_request":
                            reply = next(m for m in proc.received if m.get("id") == 99)
                            self.assertEqual(reply["result"]["outcome"]["outcome"], "cancelled")
                        if name == "fs_read_request":
                            reply = next(m for m in proc.received if m.get("id") == 100)
                            self.assertEqual(reply["error"]["code"], -32601)
                    finally:
                        await adapter.aclose()

    async def test_acp_error_classification_excludes_provider_secrets(self):
        secret = "ya29.super-secret-oauth-token user@example.com"
        err_quota = classify_acp_error(-32603, f"RESOURCE_EXHAUSTED: {secret}")
        self.assertEqual(err_quota.code, "quota_exhausted")
        self.assertNotIn("ya29.super-secret", err_quota.detail)
        self.assertNotIn("user@example.com", err_quota.detail)

        err_auth = classify_acp_error(-32000, f"Authentication required for {secret}")
        self.assertEqual(err_auth.code, "auth_required")
        self.assertNotIn("ya29.super-secret", err_auth.detail)

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            settings = tmp / "settings.json"
            settings.write_text(json.dumps({"useG1Credits": False}), encoding="utf-8")

            proc = _FakeAcpProcess(
                _standard_agy_handler(
                    prompt_error={"code": -32603, "message": f"429 quota exceeded {secret}"}
                )
            )

            async def factory(argv, cwd, env):
                return proc

            async def cmd_runner(argv, env, timeout):
                if argv[1:] == ("login", "--status"):
                    return 0, "", ""
                return 0, json.dumps({"useG1Credits": False, "quotas": [{"group": "Gemini", "remainingPercent": 40}]}), ""

            adapter = AntigravitySubscriptionAdapter(
                binary=binary,
                settings_path=settings,
                command_runner=cmd_runner,
                process_factory=factory,
            )
            try:
                await adapter.discover()
                with self.assertRaises(SubscriptionError) as caught:
                    await adapter.complete(model="gemini-4-neon-medium", system="s", user="u", images=[])
                self.assertEqual(caught.exception.code, "quota_exhausted")
                self.assertNotIn("ya29.super-secret", caught.exception.detail)
                self.assertNotIn("user@example.com", caught.exception.detail)
            finally:
                await adapter.aclose()

    async def test_unconfirmed_pin_missing_image_cap_and_auth_required_discovery(self):
        # Missing binary -> available=False
        missing_adapter = AntigravitySubscriptionAdapter(binary="/nonexistent/agy")
        try:
            ev = await missing_adapter.discover()
            self.assertFalse(ev.available)
        finally:
            await missing_adapter.aclose()

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            binary = _make_fake_binary(tmp)
            settings = tmp / "settings.json"
            settings.write_text(json.dumps({"useG1Credits": False}), encoding="utf-8")

            async def cmd_runner(argv, env, timeout):
                if argv[1:] == ("login", "--status"):
                    return 0, "", ""
                return 0, json.dumps({"useG1Credits": False, "quotas": [{"group": "Gemini", "remainingPercent": 80}]}), ""

            # Auth required on session/new (-32000) -> discover returns available=False, identity=None.
            auth_proc = _FakeAcpProcess(_standard_agy_handler(auth_error_on_session_new=True))

            async def auth_factory(argv, cwd, env):
                return auth_proc

            auth_adapter = AntigravitySubscriptionAdapter(
                binary=binary,
                settings_path=settings,
                command_runner=cmd_runner,
                process_factory=auth_factory,
            )
            try:
                ev = await auth_adapter.discover()
                self.assertFalse(ev.available)
                self.assertIsNone(ev.identity)
            finally:
                await auth_adapter.aclose()

            # Unconfirmed model pin and missing image capability.
            pin_proc = _FakeAcpProcess(
                _standard_agy_handler(image_cap=False, confirm_set_model=False)
            )

            async def pin_factory(argv, cwd, env):
                return pin_proc

            pin_adapter = AntigravitySubscriptionAdapter(
                binary=binary,
                settings_path=settings,
                command_runner=cmd_runner,
                process_factory=pin_factory,
            )
            try:
                ev = await pin_adapter.discover()
                self.assertTrue(ev.available)
                self.assertNotIn(Capability.IMAGE_INPUT, ev.models[0].capabilities)
                with self.assertRaises(SubscriptionError) as img_err:
                    await pin_adapter.complete(
                        model="gemini-4-neon-medium",
                        system="s",
                        user="u",
                        images=[PNG_BYTES],
                    )
                self.assertEqual(img_err.exception.code, "unsupported")

                with self.assertRaises(SubscriptionError) as pin_err:
                    await pin_adapter.complete(
                        model="gemini-4-hydrogen-high",
                        system="s",
                        user="u",
                        images=[],
                    )
                self.assertEqual(pin_err.exception.code, "model_pin_unverified")
            finally:
                await pin_adapter.aclose()


if __name__ == "__main__":
    unittest.main()
