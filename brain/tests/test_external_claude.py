"""Offline and subprocess-fixture tests for local Claude Code external ACP agent."""

from __future__ import annotations

import asyncio
import io
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import textwrap
import unittest
from unittest.mock import AsyncMock, patch

from canopy_brain import external_claude as mod
from canopy_brain import subscription_claude
from canopy_brain.cli import main as cli_main
from canopy_brain.mcp_server import CanopyMCPServer
from canopy_brain.provider_routes import Billing, RouteRequest, select_route


_AMBIENT = dict.fromkeys((
    "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
    "OPENAI_API_KEY", "XAI_API_KEY", "AWS_SESSION_TOKEN", "GH_TOKEN", "SSH_AUTH_SOCK",
    "CANOPY_OWNER_TOKEN", "HOST_SESSION_TOKEN", "HTTPS_PROXY", "NODE_OPTIONS",
    "DYLD_INSERT_LIBRARIES", "PYTHONPATH", "CLAUDE_CONFIG_DIR", "UNKNOWN_FUTURE_KEY",
    "LD_PRELOAD", "SHELL", "BASH_ENV", "XDG_CONFIG_HOME", "CLAUDE_MODEL_CONFIG",
), "fixture")


class ExternalEnvironmentTests(unittest.TestCase):
    def setUp(self):
        self.lookup = self.enterContext(patch.object(mod, "_account_home", return_value=None))

    def test_failed_account_lookup_never_reuses_launcher_home(self):
        source = {"HOME": "/fixture/untrusted"}
        with patch.object(mod.os, "environ", source):
            for result in (None, Path("relative")):
                self.lookup.return_value = result
                for base in (None, source):
                    self.assertNotIn("HOME", mod.build_external_agent_env(base_env=base))

    def test_only_explicit_helper_and_local_directories_survive(self):
        account = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.lookup.return_value = account
        source = {**_AMBIENT, "HOME": "/fixture/home", "TMPDIR": "/fixture/tmp",
                  "PATH": "/ambient:.:", "CLAUDE_CODE_EXECUTABLE": "/ambient/claude"}
        with patch.object(mod.os, "environ", source):
            for base in (None, source):
                child = mod.build_external_agent_env(
                    base_env=base, claude_binary="/cli/bin/claude",
                    extra_path_dirs=("/acp/bin", "/acp/bin", ".", "/one:/two"))
                self.assertEqual(child, {
                    "HOME": str(account), "TMPDIR": "/fixture/tmp",
                    "PATH": os.pathsep.join(("/acp/bin", "/cli/bin", *mod._SYSTEM_BIN_DIRS)),
                    "CLAUDE_CODE_EXECUTABLE": "/cli/bin/claude",
                })

    def test_no_ambient_executable_or_relative_directories(self):
        child = mod.build_external_agent_env(base_env={
            "HOME": ".", "TMPDIR": "tmp", "PATH": "/ambient", "CLAUDE_CODE_EXECUTABLE": "/ambient/cli"})
        self.assertEqual(child, {"PATH": os.pathsep.join(mod._SYSTEM_BIN_DIRS)})

    def test_relative_binary_cannot_select_workspace_executable(self):
        for binary in ("claude", "./claude", "bin/claude", "../bin/claude"):
            with self.subTest(binary=binary):
                child = mod.build_external_agent_env(base_env={}, claude_binary=binary)
                self.assertEqual(child, {"PATH": os.pathsep.join(mod._SYSTEM_BIN_DIRS)})


def _write_executable(path: Path, content: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    os.chmod(path, stat.S_IRWXU)
    return path


def _make_fake_claude_script(tmp: Path, *, logged_in: bool = True, login_exit: int = 0) -> Path:
    """Create an executable fake `claude` CLI that logs argv/env without network or secrets."""
    log_file = tmp / "claude_invocations.jsonl"
    script = textwrap.dedent(
        f"""\
        #!{sys.executable}
        import json, os, sys
        with open({str(log_file)!r}, "a", encoding="utf-8") as f:
            f.write(json.dumps({{
                "argv": sys.argv[1:],
                "home": os.environ.get("HOME"),
                "has_ambient": any(key in os.environ for key in {tuple(_AMBIENT)!r}),
                "has_owner_token": "CANOPY_OWNER_TOKEN" in os.environ,
                "has_mcp_pairs": "CANOPY_MCP_PAIRS" in os.environ,
                "has_mcp_token": "CANOPY_MCP_TOKEN" in os.environ,
            }}) + "\\n")
        args = sys.argv[1:]
        if args[:2] == ["auth", "status"]:
            print(json.dumps({{
                "loggedIn": {logged_in!r},
                "authMethod": "claudeai",
                "subscriptionType": "max",
                "email": "private-user@example.com",
                "token": "sk-ant-oat01-SHOULDNEVERLEAK999",
            }}))
            sys.exit(0 if {logged_in!r} else 1)
        if args[:2] == ["auth", "login"]:
            sys.stderr.write("Opening official Claude sign-in\\n")
            sys.exit({login_exit!r})
        sys.exit(0)
        """
    )
    return _write_executable(tmp / "bin" / "claude", script)


def _make_fake_acp_script(tmp: Path, *, behavior: str = "normal") -> tuple[Path, Path]:
    """Create a real subprocess JSON-RPC 2.0 `claude-agent-acp` fixture."""
    record_file = tmp / "acp_record.jsonl"
    script = textwrap.dedent(
        f"""\
        #!{sys.executable}
        import json, os, sys, time

        RECORD = {str(record_file)!r}
        BEHAVIOR = {behavior!r}

        def log(item):
            with open(RECORD, "a", encoding="utf-8") as f:
                f.write(json.dumps(item) + "\\n")

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        log({{
            "event": "startup",
            "home": os.environ.get("HOME"),
            "claude_exec": os.environ.get("CLAUDE_CODE_EXECUTABLE"),
            "has_ambient": any(key in os.environ for key in {tuple(_AMBIENT)!r}),
            "has_owner_token": "CANOPY_OWNER_TOKEN" in os.environ,
            "has_mcp_token_top_level": "CANOPY_MCP_TOKEN" in os.environ,
            "cwd": os.getcwd(),
        }})

        for raw in sys.stdin:
            line = raw.strip()
            if not line:
                continue
            msg = json.loads(line)
            log({{"event": "recv", "msg": msg}})
            method = msg.get("method")
            req_id = msg.get("id")
            params = msg.get("params") or {{}}

            if method == "initialize":
                send({{
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {{
                        "protocolVersion": 1,
                        "agentInfo": {{"name": "@agentclientprotocol/claude-agent-acp", "version": "0.99.0-fixture"}},
                        "agentCapabilities": {{"promptCapabilities": {{"image": True}}}},
                        "authMethods": [
                            {{"id": "claude-ai-login", "name": "Claude Subscription", "description": "Use Claude subscription", "type": "terminal"}},
                            {{"id": "console-login", "name": "Anthropic Console", "description": "Use Console API", "type": "terminal"}},
                        ],
                    }},
                }})
            elif method == "session/new":
                send({{
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {{"sessionId": "sess-fixture-001"}},
                }})
                if BEHAVIOR == "exit_after_ready":
                    sys.exit(1)
            elif method == "session/prompt":
                if BEHAVIOR == "auth_error":
                    send({{
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "error": {{"code": -32000, "message": "Not logged in sk-ant-oat01-SECRETTOKEN"}},
                    }})
                    continue
                if BEHAVIOR == "air_auth_failure":
                    send({{
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {{
                            "stopReason": "end_turn",
                            "_meta": {{
                                "jetbrains": {{
                                    "air": {{
                                        "version": 1,
                                        "sessionFailure": {{
                                            "id": "auth",
                                            "title": "Sign in required",
                                            "severity": "error",
                                            "actions": ["login"],
                                        }},
                                    }}
                                }}
                            }},
                        }},
                    }})
                    continue
                if BEHAVIOR == "cancel_responsive":
                    send({{
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {{
                            "sessionId": "sess-fixture-001",
                            "update": {{
                                "sessionUpdate": "agent_message_chunk",
                                "content": {{"type": "text", "text": "Starting work..."}},
                            }},
                        }},
                    }})
                    for next_raw in sys.stdin:
                        next_msg = json.loads(next_raw.strip())
                        log({{"event": "recv", "msg": next_msg}})
                        if next_msg.get("method") == "session/cancel":
                            send({{
                                "jsonrpc": "2.0",
                                "id": req_id,
                                "result": {{"stopReason": "cancelled"}},
                            }})
                            break
                    continue
                if BEHAVIOR == "wedged":
                    time.sleep(30)
                    continue

                if BEHAVIOR == "test_client_caps":
                    send({{
                        "jsonrpc": "2.0",
                        "id": 901,
                        "method": "fs/read_text_file",
                        "params": {{"path": "/etc/passwd"}},
                    }})
                    cap_reply = json.loads(sys.stdin.readline())
                    log({{"event": "cap_reply", "msg": cap_reply}})

                if BEHAVIOR == "permission":
                    send({{
                        "jsonrpc": "2.0",
                        "id": 77,
                        "method": "session/request_permission",
                        "params": {{
                            "sessionId": "sess-fixture-001",
                            "toolCall": {{
                                "toolCallId": "tc-1",
                                "title": "Run canopy_run_task",
                                "_meta": {{"claudeCode": {{"toolName": "mcp__canopy__canopy_run_task"}}}},
                            }},
                            "options": [
                                {{"optionId": "allow-once", "name": "Allow once", "kind": "allow_once"}},
                                {{"optionId": "reject", "name": "Deny", "kind": "reject_once"}},
                            ],
                        }},
                    }})
                    perm_reply = json.loads(sys.stdin.readline())
                    log({{"event": "perm_reply", "msg": perm_reply}})
                    outcome = (perm_reply.get("result") or {{}}).get("outcome") or {{}}
                    text = f"permission={{outcome.get('outcome')}}:{{outcome.get('optionId', '')}}"
                    send({{
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {{
                            "sessionId": "sess-fixture-001",
                            "update": {{
                                "sessionUpdate": "agent_message_chunk",
                                "content": {{"type": "text", "text": text}},
                            }},
                        }},
                    }})
                    send({{"jsonrpc": "2.0", "id": req_id, "result": {{"stopReason": "end_turn"}}}})
                    continue

                # Normal streaming output + MCP tool observation.
                send({{
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {{
                        "sessionId": "sess-fixture-001",
                        "update": {{
                            "sessionUpdate": "tool_call",
                            "toolCallId": "tc-canopy",
                            "title": "Check Canopy task",
                            "status": "in_progress",
                            "_meta": {{"claudeCode": {{"toolName": "mcp__canopy__canopy_task_status"}}}},
                        }},
                    }},
                }})
                prompt_text = params["prompt"][0]["text"]
                send({{
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {{
                        "sessionId": "sess-fixture-001",
                        "update": {{
                            "sessionUpdate": "agent_message_chunk",
                            "content": {{"type": "text", "text": "Hello from Claude ACP: "}},
                        }},
                    }},
                }})
                send({{
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {{
                        "sessionId": "sess-fixture-001",
                        "update": {{
                            "sessionUpdate": "agent_message_chunk",
                            "content": {{"type": "text", "text": prompt_text[:40]}},
                        }},
                    }},
                }})
                send({{
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {{"stopReason": "end_turn"}},
                }})
        """
    )
    return _write_executable(tmp / "bin" / "claude-agent-acp", script), record_file


class ExternalDiscoveryTests(unittest.TestCase):
    def test_ambient_paths_and_overrides_cannot_select_either_helper(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            home = root / "account"
            other = root / "ambient"
            env = {"HOME": str(other), "PATH": str(other / ".local/bin")}
            for key, name in ((mod.CLAUDE_EXECUTABLE_ENV_VAR, "claude"),
                              ("CLAUDE_CODE_EXECUTABLE", "claude"),
                              (mod.ACP_COMMAND_ENV_VAR, "claude-agent-acp")):
                env[key] = str(_write_executable(other / ".local/bin" / name, "fixture"))
            with patch.object(mod, "_account_home", return_value=home), \
                    patch.object(mod, "_SYSTEM_BIN_DIRS", ()), patch.dict(os.environ, env, clear=True):
                for source in (None, env):
                    self.assertIsNone(mod.resolve_claude_binary(env=source))
                    self.assertIsNone(mod.resolve_acp_adapter(env=source))
                cli = _write_executable(home / ".local/bin/claude", "fixture")
                acp = _write_executable(home / ".ao/tools/bin/claude-agent-acp", "fixture")
                self.assertEqual(mod.resolve_claude_binary(), str(cli))
                self.assertEqual(mod.resolve_acp_adapter(), (str(acp),))

    def test_system_install_and_explicit_selection_fail_closed(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            system = _write_executable(root / "system/claude", "fixture")
            explicit = _write_executable(root / "custom/cli", "fixture")
            with patch.object(mod, "_SYSTEM_BIN_DIRS", (str(system.parent),)):
                self.assertEqual(mod.resolve_claude_binary(home=root), str(system))
                self.assertEqual(mod.resolve_claude_binary(explicit=str(explicit)), str(explicit))
                for value in ("", "claude", "./claude", "~/bin/claude", str(root / "missing")):
                    self.assertIsNone(mod.resolve_claude_binary(explicit=value))


class ExternalClaudeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.account = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(mod, "_account_home", return_value=self.account))

    async def test_anthropic_planner_credential_never_reaches_external_acp(self):
        from canopy_brain.providers import build_adapter, parse_provider_spec
        from canopy_brain.server import CanopyBrainServer

        with tempfile.TemporaryDirectory() as td, patch.dict(os.environ, {"ANTHROPIC_API_KEY": "synthetic-planner"}):
            tmp = Path(td)
            brain = CanopyBrainServer(providers=[parse_provider_spec("anthropic:fixture")])
            planner = build_adapter(brain.providers[0])
            self.assertEqual(planner.api_key(), "synthetic-planner")
            fake_claude = _make_fake_claude_script(tmp)
            fake_acp, log = _make_fake_acp_script(tmp)
            mcp = AsyncMock(spec=CanopyMCPServer)
            mcp.availability.return_value = {"native": "available", "external_agent_mcp": "unknown"}
            # The CLI bridge and planner normally run separately. Exercise the
            # stricter case of the same process with its planner key present.
            async with mod.ClaudeExternalACPSession(
                cwd=tmp, opt_in=True, claude_binary=str(fake_claude), acp_adapter=str(fake_acp),
                env=dict(os.environ), home=tmp, attach_mcp=False,
                managed_settings_path=tmp / "no-managed-settings.json", mcp_server=mcp,
            ) as session:
                self.assertEqual(session.session_id, "sess-fixture-001")
                self.assertEqual(planner.api_key(), "synthetic-planner")
            startup = json.loads(log.read_text().splitlines()[0])
            self.assertFalse(startup["has_ambient"])
            self.assertFalse(startup["has_owner_token"])
            self.assertEqual(startup["home"], str(self.account))

    async def test_opt_in_disabled_by_default_blocks_login_and_acp_without_spawning(self):
        with (
            patch("asyncio.create_subprocess_exec") as mock_exec,
            patch.dict(os.environ, {}, clear=False),
        ):
            os.environ.pop(mod.OPT_IN_ENV_VAR, None)
            with self.assertRaises(mod.ExternalClaudeError) as login_err:
                await mod.login_official(opt_in=False)
            self.assertEqual(login_err.exception.code, "opt_in_required")

            session = mod.ClaudeExternalACPSession(cwd=Path.cwd(), opt_in=False)
            with self.assertRaises(mod.ExternalClaudeError) as start_err:
                await session.start()
            self.assertEqual(start_err.exception.code, "opt_in_required")
            mock_exec.assert_not_called()

    async def test_planner_route_stays_fail_closed_even_when_external_opt_in_enabled(self):
        with patch.dict(os.environ, {mod.OPT_IN_ENV_VAR: "1"}, clear=False):
            async with subscription_claude.make_adapter("claude-code") as adapter:
                with self.assertRaises(subscription_claude.SubscriptionError) as err:
                    await adapter.discover()
                self.assertEqual(err.exception.code, "unsupported")
            outcome = select_route(
                RouteRequest("claude-code", "claude-sonnet-4-5", Billing.INCLUDED, allow_cloud=True),
                subscription_claude.unavailable_evidence("claude-code"),
            )
            self.assertFalse(outcome.ready)
            self.assertEqual(outcome.code, "unsupported")

    async def test_independent_mcp_availability_and_managed_policy_matrix(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            cases = [
                ("missing_file_unpaired", None, "", {"native": "unpaired"}, True, "unpaired", "none", "unknown"),
                ("missing_file_available", None, "t" * 32, {"native": "available"}, True, "available", "none", "unknown"),
                ("missing_file_busy", None, "t" * 32, {"native": "busy"}, True, "busy", "none", "unknown"),
                ("missing_file_unavailable", None, "t" * 32, {"native": "unavailable"}, True, "unavailable", "none", "unavailable"),
                ("not_requested", None, "t" * 32, {"native": "available"}, False, "available", "none", "not_requested"),
                (
                    "managed_only_blocks",
                    json.dumps({"allowManagedMcpServersOnly": True}),
                    "t" * 32,
                    {"native": "available"},
                    True,
                    "available",
                    "blocked",
                    "blocked_by_managed_policy",
                ),
                (
                    "denied_canopy_blocks",
                    json.dumps({"deniedMcpServers": [{"serverName": "canopy"}]}),
                    "t" * 32,
                    {"native": "available"},
                    True,
                    "available",
                    "blocked",
                    "blocked_by_managed_policy",
                ),
                (
                    "allowed_without_canopy_blocks",
                    json.dumps({"allowedMcpServers": [{"serverName": "internal-only"}]}),
                    "t" * 32,
                    {"native": "available"},
                    True,
                    "available",
                    "blocked",
                    "blocked_by_managed_policy",
                ),
                (
                    "allowed_with_canopy_stays_unknown_until_agent_loads",
                    json.dumps({"allowedMcpServers": [{"serverName": "canopy"}]}),
                    "t" * 32,
                    {"native": "available"},
                    True,
                    "available",
                    "none",
                    "unknown",
                ),
                (
                    "malformed_managed_settings_reports_unknown",
                    "{not-json",
                    "t" * 32,
                    {"native": "available"},
                    True,
                    "available",
                    "unknown",
                    "unknown",
                ),
            ]
            for label, file_content, token, native_reply, attach_req, exp_native, exp_policy, exp_ext in cases:
                with self.subTest(case=label):
                    settings_path = tmp / f"{label}.json"
                    if file_content is not None:
                        settings_path.write_text(file_content, encoding="utf-8")
                    mcp_mock = AsyncMock(spec=CanopyMCPServer)
                    mcp_mock.availability.return_value = {**native_reply, "external_agent_mcp": "unknown"}
                    result = await mod.inspect_mcp_availability(
                        token=token,
                        managed_settings_path=settings_path,
                        attach_requested=attach_req,
                        mcp_server=mcp_mock,
                    )
                    self.assertEqual(result.native, exp_native)
                    self.assertEqual(result.managed_policy, exp_policy)
                    self.assertEqual(result.external_agent_mcp, exp_ext)

    @patch.object(mod, "_SYSTEM_BIN_DIRS", ())
    async def test_missing_helpers_explain_supported_install_location(self):
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            mcp = AsyncMock(spec=CanopyMCPServer)
            mcp.availability.return_value = {"native": "unavailable"}
            for name, code in (("claude", "binary_missing"), ("claude-agent-acp", "acp_adapter_missing")):
                report = await mod.inspect_status(
                    opt_in=True, home=home, env={}, check_auth=False, attach_mcp_requested=False,
                    managed_settings_path=home / "none", mcp_server=mcp)
                self.assertEqual(report["code"], code)
                for phrase in (name, "~/.local/bin", "PATH", "Node"):
                    self.assertIn(phrase, report["detail"])
                _write_executable(home / ".local/bin" / name, "fixture")

    @patch.object(mod, "_SYSTEM_BIN_DIRS", ())
    async def test_status_verifies_mcp_independently_of_missing_cli_and_sign_in(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            managed = tmp / "managed-settings.json"
            managed.write_text(json.dumps({"allowManagedMcpServersOnly": True}), encoding="utf-8")
            mcp_mock = AsyncMock(spec=CanopyMCPServer)
            mcp_mock.availability.return_value = {"native": "available", "external_agent_mcp": "unknown"}
            report = await mod.inspect_status(
                opt_in=False,
                env={"PATH": "", "CANOPY_CLAUDE_EXECUTABLE": str(tmp / "missing")},
                home=tmp,
                mcp_token="x" * 32,
                managed_settings_path=managed,
                attach_mcp_requested=True,
                mcp_server=mcp_mock,
            )
            self.assertEqual(report["code"], "opt_in_required")
            self.assertFalse(report["claude_binary"]["installed"])
            self.assertFalse(report["auth"]["authenticated"])
            # MCP availability and managed block were still checked independently!
            self.assertEqual(report["mcp"]["native"], "available")
            self.assertEqual(report["mcp"]["managed_policy"], "blocked")
            self.assertEqual(report["mcp"]["external_agent_mcp"], "blocked_by_managed_policy")
            self.assertIn("commercial agreement", report["deployment_terms"])

    async def test_official_login_and_auth_status_subprocess_fixtures_capture_no_secrets(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_claude = _make_fake_claude_script(tmp, logged_in=True, login_exit=0)
            env = {
                **_AMBIENT,
                "PATH": str(fake_claude.parent),
                "HOME": str(tmp),
                "CANOPY_OWNER_TOKEN": "owner-secret-token-should-not-pass",
                "CANOPY_MCP_PAIRS": "deadbeef",
                "CANOPY_MCP_TOKEN": "m" * 32,
            }

            auth = await mod.inspect_auth_status(claude_binary=str(fake_claude), env=env, home=tmp)
            self.assertTrue(auth.authenticated)
            self.assertEqual(auth.auth_method, "claudeai")
            self.assertEqual(auth.subscription_type, "max")
            serialized = json.dumps(auth.to_dict())
            self.assertNotIn("private-user@example.com", serialized)
            self.assertNotIn("sk-ant-", serialized)

            for method, expected_argv in (
                ("claudeai", ["auth", "login"]),
                ("console", ["auth", "login", "--console"]),
                ("sso", ["auth", "login", "--sso"]),
                ("native", ["auth", "login"]),
            ):
                with self.subTest(method=method):
                    res = await mod.login_official(
                        opt_in=True,
                        method=method,
                        claude_binary=str(fake_claude),
                        env=env,
                        home=tmp,
                    )
                    self.assertEqual(res["code"], "signed_in")
                    self.assertEqual(res["method"], method)
                    records = [
                        json.loads(line)
                        for line in (tmp / "claude_invocations.jsonl").read_text(encoding="utf-8").splitlines()
                    ]
                    self.assertEqual({record["home"] for record in records}, {str(self.account)})
                    self.assertFalse(any(record["has_ambient"] for record in records))
                    last = records[-1]
                    self.assertEqual(last["argv"], expected_argv)
                    self.assertFalse(last["has_owner_token"])
                    self.assertFalse(last["has_mcp_pairs"])
                    self.assertFalse(last["has_mcp_token"])

            # Non-zero exit produces auth_failed.
            failing_claude = _make_fake_claude_script(tmp / "fail", logged_in=False, login_exit=1)
            with self.assertRaises(mod.ExternalClaudeError) as err:
                await mod.login_official(opt_in=True, method="claudeai", claude_binary=str(failing_claude), env=env, home=tmp)
            self.assertEqual(err.exception.code, "auth_failed")

    async def test_acp_session_end_to_end_with_scoped_mcp_streaming_and_handoff_no_replay(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_claude = _make_fake_claude_script(tmp)
            fake_acp, record_file = _make_fake_acp_script(tmp, behavior="normal")
            managed = tmp / "no-managed-settings.json"
            mcp_mock = AsyncMock(spec=CanopyMCPServer)
            mcp_mock.availability.return_value = {"native": "available", "external_agent_mcp": "unknown"}

            events: list[dict] = []
            scoped_token = "s" * 40
            handoff = mod.HandoffPackage(
                handoff_id="handoff-001",
                goal="Finish drafting the release notes",
                mode="guide",
                target_app="com.apple.TextEdit",
                progress_summary="Opened Notes and inserted title",
                verified_actions=(
                    mod.VerifiedActionRecord("act-1", "focus", "Editor #1", "verified", "Focused field"),
                ),
                unresolved_actions=(
                    mod.VerifiedActionRecord("act-2", "type", "Editor #1", "unresolved", "Interrupted mid-write"),
                ),
                mcp_attached=True,
            )
            _, sys_append = mod.build_handoff_prompt(handoff)

            async with mod.ClaudeExternalACPSession(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(fake_acp),
                env={**_AMBIENT, "PATH": "/ambient", "HOME": str(tmp)},
                home=tmp,
                attach_mcp=True,
                mcp_token=scoped_token,
                managed_settings_path=managed,
                mcp_server=mcp_mock,
                system_prompt_append=sys_append,
                on_event=events.append,
            ) as session:
                self.assertEqual(session.session_id, "sess-fixture-001")
                self.assertTrue(session.mcp_attached)
                self.assertEqual([m["id"] for m in session.auth_methods], ["claude-ai-login", "console-login"])
                # Before Claude advertises Canopy MCP tools, status is honestly attached_unverified.
                await session._handle_notification({"method": "session/update", "params": {
                    "sessionId": session.session_id, "update": {
                        "sessionUpdate": "tool_call", "title": "mcp__canopy__canopy_run_task"}}})
                self.assertEqual(session.mcp_status.external_agent_mcp, "attached_unverified")

                turn = await session.send_handoff(handoff)
                self.assertEqual(turn["stop_reason"], "end_turn")
                self.assertIn("Hello from Claude ACP:", turn["output"])
                # After the fixture emitted tool_call for mcp__canopy__canopy_task_status, MCP upgrades to verified.
                self.assertEqual(session.mcp_status.external_agent_mcp, "verified")

                # Re-sending the same handoff_id is refused without replaying.
                with self.assertRaises(mod.ExternalClaudeError) as dup:
                    await session.send_handoff(handoff)
                self.assertEqual(dup.exception.code, "duplicate_handoff")

            records = [json.loads(line) for line in record_file.read_text(encoding="utf-8").splitlines()]
            startup = records[0]
            self.assertEqual(startup["home"], str(self.account))
            self.assertEqual(startup["claude_exec"], str(fake_claude))
            self.assertFalse(startup["has_ambient"])
            self.assertFalse(startup["has_owner_token"])
            self.assertFalse(startup["has_mcp_token_top_level"])

            init_msg = next(r["msg"] for r in records if r.get("msg", {}).get("method") == "initialize")
            self.assertEqual(init_msg["params"]["clientCapabilities"], {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False})

            new_msg = next(r["msg"] for r in records if r.get("msg", {}).get("method") == "session/new")
            mcp_servers = new_msg["params"]["mcpServers"]
            self.assertEqual(len(mcp_servers), 1)
            self.assertEqual(mcp_servers[0]["name"], "canopy")
            self.assertNotIn("type", mcp_servers[0])
            env_map = {item["name"]: item["value"] for item in mcp_servers[0]["env"]}
            self.assertEqual(env_map["CANOPY_MCP_TOKEN"], scoped_token)
            self.assertIn("DO NOT replay", new_msg["params"]["_meta"]["systemPrompt"]["append"])

            prompt_msg = next(r["msg"] for r in records if r.get("msg", {}).get("method") == "session/prompt")
            prompt_text = prompt_msg["params"]["prompt"][0]["text"]
            self.assertIn("VERIFIED COMPLETED ACTIONS (DO NOT REPLAY)", prompt_text)
            self.assertIn("[act-1] focus on Editor #1", prompt_text)
            self.assertIn("UNRESOLVED ACTIONS (INSPECT BEFORE ACTING", prompt_text)
            self.assertIn("[act-2] type on Editor #1", prompt_text)

    async def test_scoped_mcp_stdio_subprocess_ignores_workspace_and_notifications(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            # A workspace package must never replace the trusted Canopy MCP module.
            (tmp / "canopy_brain.py").write_text("raise SystemExit(9)", encoding="utf-8")
            token = "fixture-only-" * 4
            entry = mod.build_canopy_mcp_server_entry(token=token)
            env = {item["name"]: item["value"] for item in entry["env"]}
            proc = await asyncio.create_subprocess_exec(
                entry["command"], *entry["args"], cwd=tmp, env={**env, "HOME": td},
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            requests = [
                {"jsonrpc": "2.0", "id": 1, "method": "initialize"},
                {"jsonrpc": "2.0", "method": "notifications/initialized"},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            ]
            output, _ = await asyncio.wait_for(proc.communicate(
                "".join(json.dumps(req) + "\n" for req in requests).encode()), 20)
            self.assertEqual(proc.returncode, 0)
            self.assertNotIn(token.encode(), output)
            replies = [json.loads(line) for line in output.splitlines()]
            self.assertEqual([r["id"] for r in replies], [1, 2])
            self.assertEqual({tool["name"] for tool in replies[1]["result"]["tools"]},
                             {"canopy_run_task", "canopy_task_status", "canopy_stop"})

    async def test_malformed_handoff_and_unsafe_classification_rejected(self):
        for payload in ({"goal": None}, {"goal": "work", "verified_actions": [None]},
                        {"goal": "work", "verified_actions": [{"action": "type", "status": "unresolved"}]}):
            with self.assertRaises(mod.ExternalClaudeError):
                mod.HandoffPackage.from_dict(payload)

    async def test_managed_policy_prevents_mcp_attachment_and_require_mcp_fails_closed(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_claude = _make_fake_claude_script(tmp)
            fake_acp, record_file = _make_fake_acp_script(tmp, behavior="normal")
            managed = tmp / "managed-settings.json"
            managed.write_text(json.dumps({"allowManagedMcpServersOnly": True}), encoding="utf-8")
            mcp_mock = AsyncMock(spec=CanopyMCPServer)
            mcp_mock.availability.return_value = {"native": "available", "external_agent_mcp": "unknown"}

            # With require_mcp=True, fails closed before spawning claude-agent-acp.
            strict = mod.ClaudeExternalACPSession(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(fake_acp),
                attach_mcp=True,
                require_mcp=True,
                mcp_token="s" * 40,
                managed_settings_path=managed,
                mcp_server=mcp_mock,
            )
            with self.assertRaises(mod.ExternalClaudeError) as err:
                await strict.start()
            self.assertEqual(err.exception.code, "mcp_blocked")
            self.assertFalse(record_file.exists())

            # With require_mcp=False, starts honestly with mcpServers=[] and blocked status.
            async with mod.ClaudeExternalACPSession(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(fake_acp),
                attach_mcp=True,
                require_mcp=False,
                mcp_token="s" * 40,
                managed_settings_path=managed,
                mcp_server=mcp_mock,
            ) as session:
                self.assertFalse(session.mcp_attached)
                self.assertEqual(session.mcp_status.external_agent_mcp, "blocked_by_managed_policy")
                await session.send_handoff(mod.HandoffPackage(goal="Continue", mcp_attached=True))

            records = [json.loads(line) for line in record_file.read_text(encoding="utf-8").splitlines()]
            new_msg = next(r["msg"] for r in records if r.get("msg", {}).get("method") == "session/new")
            self.assertEqual(new_msg["params"]["mcpServers"], [])
            prompt = next(r["msg"] for r in records if r.get("msg", {}).get("method") == "session/prompt")
            self.assertIn("Canopy MCP: not attached", prompt["params"]["prompt"][0]["text"])
            managed.write_text("{broken", encoding="utf-8")
            strict = mod.ClaudeExternalACPSession(
                cwd=tmp, opt_in=True, claude_binary=str(fake_claude), acp_adapter=str(fake_acp),
                require_mcp=True, mcp_token="s" * 40, managed_settings_path=managed, mcp_server=mcp_mock,
            )
            with self.assertRaises(mod.ExternalClaudeError) as err:
                await strict.start()
            self.assertEqual(err.exception.code, "mcp_blocked")

    async def test_acp_permission_approval_denial_and_unadvertised_capability_rejection(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_claude = _make_fake_claude_script(tmp)
            fake_acp, record_file = _make_fake_acp_script(tmp, behavior="permission")
            mcp_mock = AsyncMock(spec=CanopyMCPServer)
            mcp_mock.availability.return_value = {"native": "unpaired", "external_agent_mcp": "unknown"}

            # Explicit approval passes selected optionId.
            async def approve(req):
                self.assertEqual(req["tool_name"], "mcp__canopy__canopy_run_task")
                return "allow-once"

            async with mod.ClaudeExternalACPSession(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(fake_acp),
                managed_settings_path=tmp / "none.json",
                mcp_server=mcp_mock,
                on_permission=approve,
            ) as session:
                turn = await session.prompt("Run task")
                self.assertIn("permission=selected:allow-once", turn["output"])

            # Without a permission handler, fails closed with cancelled.
            async with mod.ClaudeExternalACPSession(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(fake_acp),
                managed_settings_path=tmp / "none.json",
                mcp_server=mcp_mock,
                on_permission=None,
            ) as session:
                turn = await session.prompt("Run task")
                self.assertIn("permission=cancelled:", turn["output"])

            # Unadvertised fs/read_text_file receives JSON-RPC -32601.
            cap_acp, cap_record = _make_fake_acp_script(tmp / "cap", behavior="test_client_caps")
            async with mod.ClaudeExternalACPSession(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(cap_acp),
                managed_settings_path=tmp / "none.json",
                mcp_server=mcp_mock,
            ) as session:
                await session.prompt("Check caps")
            cap_records = [json.loads(line) for line in cap_record.read_text(encoding="utf-8").splitlines()]
            cap_reply = next(r["msg"] for r in cap_records if r.get("event") == "cap_reply")
            self.assertEqual(cap_reply["error"]["code"], -32601)

    async def test_acp_auth_errors_sanitized_and_cancel_handles_responsive_and_wedged_adapters(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_claude = _make_fake_claude_script(tmp)
            mcp_mock = AsyncMock(spec=CanopyMCPServer)
            mcp_mock.availability.return_value = {"native": "unpaired", "external_agent_mcp": "unknown"}

            for behavior in ("auth_error", "air_auth_failure"):
                with self.subTest(behavior=behavior):
                    acp_bin, _ = _make_fake_acp_script(tmp / behavior, behavior=behavior)
                    async with mod.ClaudeExternalACPSession(
                        cwd=tmp,
                        opt_in=True,
                        claude_binary=str(fake_claude),
                        acp_adapter=str(acp_bin),
                        managed_settings_path=tmp / "none.json",
                        mcp_server=mcp_mock,
                    ) as session:
                        with self.assertRaises(mod.ExternalClaudeError) as err:
                            await session.prompt("Hello")
                        self.assertEqual(err.exception.code, "auth_required")
                        self.assertNotIn("sk-ant-", err.exception.detail)

            # Responsive cancel sends ACP session/cancel and settles with stop_reason=cancelled.
            cancel_acp, cancel_record = _make_fake_acp_script(tmp / "cancel", behavior="cancel_responsive")
            started = asyncio.Event()

            def on_ev(ev):
                if ev.get("type") == "output.chunk":
                    started.set()

            async with mod.ClaudeExternalACPSession(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(cancel_acp),
                managed_settings_path=tmp / "none.json",
                mcp_server=mcp_mock,
                on_event=on_ev,
            ) as session:
                turn_task = asyncio.create_task(session.prompt("Long task"))
                await asyncio.wait_for(started.wait(), 5)
                await session.cancel()
                result = await asyncio.wait_for(turn_task, 5)
                self.assertEqual(result["stop_reason"], "cancelled")
            cancel_records = [json.loads(line) for line in cancel_record.read_text(encoding="utf-8").splitlines()]
            self.assertTrue(any(r.get("msg", {}).get("method") == "session/cancel" for r in cancel_records))

            # Wedged adapter is terminated promptly on cancel without hanging.
            wedged_acp, _ = _make_fake_acp_script(tmp / "wedged", behavior="wedged")
            async with mod.ClaudeExternalACPSession(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(wedged_acp),
                managed_settings_path=tmp / "none.json",
                mcp_server=mcp_mock,
                cancel_grace_seconds=0.2,
            ) as session:
                turn_task = asyncio.create_task(session.prompt("Hang"))
                await asyncio.sleep(0.1)
                await asyncio.wait_for(session.cancel(), 3)
                with self.assertRaises(mod.ExternalClaudeError) as err:
                    await asyncio.wait_for(turn_task, 3)
                self.assertEqual(err.exception.code, "cancelled")
                self.assertIsNotNone(session._proc.returncode)

    async def test_cli_closes_on_idle_adapter_disconnect_with_open_stdin(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            _make_fake_claude_script(tmp / ".local")
            _make_fake_acp_script(tmp / ".local", behavior="exit_after_ready")
            # Inject the synthetic account only inside this fixture process.
            bootstrap = (
                "from pathlib import Path; from canopy_brain import external_claude as mod; "
                "mod._account_home = Path.cwd; mod._SYSTEM_BIN_DIRS = (); "
                "from canopy_brain.cli import main; raise SystemExit(main())"
            )
            proc = await asyncio.create_subprocess_exec(
                sys.executable, "-c", bootstrap, "external-agent", "run",
                "--enable-external-agent", "--cwd", td, "--managed-settings", str(tmp / "none"),
                env={"HOME": td, "PYTHONPATH": str(Path(mod.__file__).resolve().parents[1])},
                cwd=td, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            try:
                events = await asyncio.wait_for(proc.stdout.read(), timeout=15)
                types = [json.loads(line)["type"] for line in events.splitlines()]
                self.assertIn("session.ready", types)
                self.assertEqual(types[-2:], ["error", "closed"])
                self.assertEqual(await proc.wait(), 1)
            finally:
                if proc.returncode is None:
                    proc.kill()
                    await proc.wait()

    async def test_stream_bridge_prompt_and_eof(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            fake_claude = _make_fake_claude_script(tmp)
            fake_acp, _ = _make_fake_acp_script(tmp, behavior="normal")
            managed = tmp / "managed-settings.json"
            managed.write_text(json.dumps({}), encoding="utf-8")

            stdin_lines = io.StringIO(
                json.dumps({"type": "prompt", "text": "Bridge smoke"}) + "\n"
                # EOF drains this prompt. Explicit close cancels an in-flight turn.
            )
            stdout_buf = io.StringIO()
            rc = await mod.run_stream_bridge(
                cwd=tmp,
                opt_in=True,
                claude_binary=str(fake_claude),
                acp_adapter=str(fake_acp),
                managed_settings_path=managed,
                stdin=stdin_lines,
                stdout=stdout_buf,
            )
            self.assertEqual(rc, 0)
            emitted = [json.loads(line) for line in stdout_buf.getvalue().splitlines() if line.strip()]
            types = [ev["type"] for ev in emitted]
            self.assertIn("mcp.status", types)
            self.assertIn("session.ready", types)
            self.assertIn("output.chunk", types)
            self.assertIn("turn.done", types)
            self.assertEqual(types[-1], "closed")


class ExternalClaudeCLITests(unittest.TestCase):
    def test_cli_external_agent_status_and_login(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            _make_fake_claude_script(tmp / ".local")
            _make_fake_acp_script(tmp / ".local", behavior="normal")
            managed = tmp / "managed-settings.json"
            managed.write_text(json.dumps({}), encoding="utf-8")

            with patch.object(mod, "_account_home", return_value=tmp), \
                    patch.object(mod, "_SYSTEM_BIN_DIRS", ()), patch.dict(os.environ, {"HOME": td}, clear=True):
                buf = io.StringIO()
                with patch("sys.stdout", buf):
                    rc = cli_main(["external-agent", "status", "--managed-settings", str(managed)])
                self.assertEqual(rc, 1)
                data = json.loads(buf.getvalue())
                self.assertEqual(data["code"], "opt_in_required")
                self.assertFalse((tmp / ".local/claude_invocations.jsonl").exists())

                buf = io.StringIO()
                with patch("sys.stdout", buf):
                    rc = cli_main(["external-agent", "status", "--enable-external-agent", "--managed-settings", str(managed)])
                self.assertEqual(rc, 0)
                data = json.loads(buf.getvalue())
                self.assertEqual(data["code"], "ready")
                self.assertTrue(data["auth"]["authenticated"])

                buf = io.StringIO()
                with patch("sys.stdout", buf):
                    rc = cli_main(["external-agent", "login", "--method", "console"])
                self.assertEqual(rc, 1)
                data = json.loads(buf.getvalue())
                self.assertEqual(data["code"], "opt_in_required")

                buf = io.StringIO()
                with patch("sys.stdout", buf):
                    rc = cli_main(["external-agent", "login", "--method", "console", "--enable-external-agent"])
                self.assertEqual(rc, 0)
                data = json.loads(buf.getvalue())
                self.assertEqual(data["code"], "signed_in")
                self.assertEqual(data["method"], "console")


if __name__ == "__main__":
    unittest.main()
