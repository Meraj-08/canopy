"""Offline connection discovery with synthetic CLI and loopback responses."""
import asyncio
import io
import json
import os
import subprocess
import sys
import time
import tempfile
import unittest
from contextlib import redirect_stdout
from dataclasses import asdict, replace
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import httpx

from canopy_brain import connections as c
from canopy_brain.provider_routes import AcpSession, Capability, ModelOffer, RouteEvidence


async def fixture_process(argv, cwd, env):
    return await asyncio.create_subprocess_exec(
        *argv, cwd=cwd, env=env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )


async def fixture_usage(argv, env, timeout):
    output = await c._command(argv[0], tuple(argv[1:]), env)
    return 0, output.decode(), ""


class Connections(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(c.subscription, "_provider_environment",
                                       return_value={"PATH": str(self.directory)}))
        self.enterContext(patch.object(c.codex, "resolve_codex_binary", return_value="/unused"))
        self.enterContext(patch.object(c.claude, "resolve_claude_binary", return_value="/unused"))
        self.settings = self.enterContext(patch.object(
            c.agy, "_read_cli_settings", return_value=SimpleNamespace(api_key_mode=False)))

        self.responses = {}
        self.calls = []
        client = httpx.AsyncClient

        def send(request):
            self.calls.append(str(request.url))
            self.assertEqual(request.method, "GET")
            self.assertNotIn("authorization", request.headers)
            return self.responses.get(request.url.port, httpx.Response(200, json={"data": []}))

        def factory(**kwargs):
            self.assertEqual(kwargs, {"trust_env": False, "follow_redirects": False})
            return client(transport=httpx.MockTransport(send), **kwargs)

        self.enterContext(patch.object(c.httpx, "AsyncClient", factory))

    def executable(self, name, body):
        path = self.directory / name
        path.write_text("#!/bin/sh\n" + body)
        path.chmod(0o700)

    async def scan(self, **kwargs):
        report = await c.discover_connections(**kwargs)
        self.assertNotIn("fake:demo", json.dumps(asdict(report)))
        self.assertEqual(report.state, "ready" if report.recommended else "no_model")
        return report, {r.route_id: r for r in report.connections}

    async def test_passive_and_saved_keys(self):
        with patch.object(c.codex, "make_adapter") as adapter:
            report, rows = await self.scan(stored_keys={"anthropic-api": True, "gemini-api": False})
            adapter.assert_not_called()
        self.assertIsNone(report.recommended)
        self.assertEqual(rows["codex-app-server"].code, "tools_unverified")
        self.assertNotIn("codex-acp", rows)
        self.assertTrue(rows["claude-code"].installed)
        self.assertIsNone(rows["claude-code"].signed_in)
        self.assertEqual(rows["claude-code"].code, "unsupported")
        self.assertEqual(rows["anthropic-api"].code, "key_unverified")
        self.assertEqual(rows["gemini-api"].code, "key_missing")
        self.assertIsNone(rows["openai-api"].key_stored)
        self.assertIn("upstream", rows["openrouter-api"].recipient)

    async def test_passive_scan_does_not_open_sign_in_files_or_launch_tools(self):
        for tool in ("agy", "grok", "codex", "claude"):
            self.executable(tool, "exit 99")
        with patch("builtins.open") as opened, patch("io.open") as path_opened, \
             patch("asyncio.create_subprocess_exec") as launched:
            report, rows = await self.scan()
        opened.assert_not_called()
        path_opened.assert_not_called()
        launched.assert_not_called()
        self.settings.assert_not_called()
        for route in ("antigravity-acp", "grok-acp", "codex-app-server"):
            self.assertEqual(rows[route].code, "tools_unverified")
            self.assertIsNone(rows[route].signed_in)
        self.assertEqual(set(self.calls), {f"http://127.0.0.1:{p}/v1/models" for p in (11434, 1234, 8000)})
        self.assertIsNone(report.recommended)

    async def test_search_path_is_absolute_and_key_shapes_never_escape(self):
        env = {"PATH": f".:relative::{self.directory}"}
        with patch.object(c.subscription, "_provider_environment", return_value=env), \
             patch.object(c.shutil, "which", return_value=None) as which:
            await self.scan()
        for call in which.call_args_list:
            self.assertTrue(all(os.path.isabs(part) for part in call.kwargs["path"].split(os.pathsep)))
        self.assertTrue({"gemini", "ollama", "lms", "vllm"}.issubset({call.args[0] for call in which.call_args_list}))
        for value in ("AIzaExample", "xai-example", "XAI-example"):
            self.assertFalse(c._model_id(value))

    async def test_empty_path_uses_system_directories(self):
        env = {"PATH": ".::relative"}
        with patch.object(c.subscription, "_provider_environment", return_value=env), \
             patch.object(c.shutil, "which", return_value=None) as which:
            await self.scan()
        for call in which.call_args_list:
            if call.args[0] in {"ollama", "gemini", "vllm", "lms"}:
                self.assertEqual(call.kwargs["path"], "/usr/bin:/bin")

    async def test_api_catalog_excludes_realtime_and_never_replaces_retired_choice(self):
        item = next(entry for entry in c.catalog.MODEL_CATALOG if entry.vendor == "openai" and not entry.realtime)
        catalog = [replace(item, spec="openai:current"), replace(item, spec="openai:retired"),
                   replace(item, spec="openai:audio", realtime=True)]
        with patch.object(c.catalog, "MODEL_CATALOG", catalog), \
             patch.object(c.catalog, "UNAVAILABLE", {"openai:retired"}, create=True):
            for saved, expected in (
                ("openai:retired", "model_unavailable"),
                ("openai:audio", "model_unverified"),
                ("openai-realtime:audio", "model_unverified"),
                ("openai:current", "key_unverified"),
            ):
                _, rows = await self.scan(saved_api_model=saved, stored_keys={"openai-api": True})
                row = rows["openai-api"]
                self.assertEqual(row.models, ("current",))
                self.assertEqual(row.code, expected)
                self.assertIsNone(row.provider_spec)
                self.assertFalse(row.usable)

    async def test_unlisted_openrouter_model_is_unchecked_not_retired(self):
        with patch.object(c.catalog, "UNAVAILABLE", set(), create=True):
            _, rows = await self.scan(saved_api_model="openrouter:other/chat", stored_keys={"openrouter-api": True})
        row = rows["openrouter-api"]
        self.assertEqual(row.code, "model_unverified")
        self.assertIn("hasn’t been checked", row.detail)
        self.assertTrue(row.key_stored)
        self.assertFalse(row.usable)

    async def test_missing_retirement_metadata_preserves_key_status(self):
        with patch.object(c, "catalog", SimpleNamespace(MODEL_CATALOG=c.catalog.MODEL_CATALOG)):
            _, rows = await self.scan(saved_api_model="openai:example", stored_keys={"openai-api": True})
        row = rows["openai-api"]
        self.assertEqual(row.code, "key_unverified")
        self.assertEqual(row.models, ())
        self.assertFalse(row.usable)

    async def test_local_scope_and_ranking(self):
        self.responses[11434] = httpx.Response(200, json={"data": [
            {"id": "a-cloud"}, {"id": "z:7b"}, {"id": "remote", "remote_host": "elsewhere"}]})
        self.responses[1234] = httpx.Response(302, headers={"location": "https://example.invalid"})
        _, rows = await self.scan()
        self.assertEqual(rows["ollama-local"].models, ("z:7b",))
        self.assertFalse(rows["ollama-local"].usable)
        self.assertEqual(rows["lmstudio-local"].code, "wrong_version")
        self.assertEqual(rows["vllm-local"].code, "no_model")
        self.assertEqual(set(self.calls), {f"http://127.0.0.1:{p}/v1/models" for p in (11434, 1234, 8000)})
        report, rows = await self.scan(verified_local={"ollama-local": ["a-cloud", "remote", "z:7b"]})
        self.assertEqual(report.recommended, "ollama-local")
        self.assertEqual(rows["ollama-local"].provider_spec, "ollama:z:7b")

    async def test_unverified_plans_never_launch_an_account_probe(self):
        for tool in ("agy", "grok", "codex"):
            self.executable(tool, "exit 99")
        with patch("asyncio.create_subprocess_exec") as launched:
            for route in ("codex-app-server", "grok-acp", "antigravity-acp"):
                report, rows = await self.scan(check_online=route, managed_billing=True,
                                               stored_keys={"openai-api": True})
                row = rows[route]
                self.assertEqual(row.code, "tools_unverified")
                self.assertEqual(row.detail, c.subscription.tools_unverified(route).detail)
                self.assertIsNone(row.signed_in)
                self.assertIsNone(report.recommended)
            launched.assert_not_called()
            self.settings.assert_not_called()

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_timeout_is_retryable_and_distinct_from_offline(self):
        self.assertGreaterEqual(c._CHECK_TIMEOUT, 30)
        with patch.object(c, "_plan", side_effect=TimeoutError):
            _, rows = await self.scan(check_online="codex-app-server")
        row = rows["codex-app-server"]
        self.assertEqual(row.code, "timeout")
        self.assertIn("Try again", row.detail)
        self.assertFalse(row.usable)

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_busy_plan_is_not_reported_as_offline(self):
        for route, name in (("codex-app-server", "Codex"), ("antigravity-acp", "Gemini via Antigravity"),
                            ("grok-acp", "Grok")):
            with self.subTest(route):
                self.executable("agy", "exit 0")
                self.executable("grok", "exit 0")
                busy = c.subscription.SubscriptionError("busy", f"Close the other {name} check and try again.")
                with patch.object(c, "_plan", side_effect=busy) as plan:
                    report, rows = await self.scan(check_online=route)
                plan.assert_called_once()
                row = rows[route]
                self.assertEqual(row.code, "busy")
                self.assertEqual(row.detail, f"Another {name} check is running. Try again when it finishes.")
                self.assertFalse(row.usable)
                self.assertIsNone(report.recommended)

    # Exercise the protocol with synthetic, isolated transports only.
    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_agy_api_key_mode_blocks_account_probes(self):
        self.executable("agy", "exit 99")
        self.settings.return_value.api_key_mode = True
        with patch.object(c, "_command") as command, patch.object(c.agy, "make_adapter") as adapter:
            _, rows = await self.scan(check_online="antigravity-acp", managed_billing=True)
        command.assert_not_called()
        adapter.assert_not_called()
        row = rows["antigravity-acp"]
        self.assertEqual(row.code, "model_unverified")
        self.assertIsNone(row.signed_in)
        self.assertFalse(row.usable)

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_agy_status_and_usage(self):
        for rc, code in [(1, "signed_out"), (2, "wrong_version"), (9, "offline"), (0, "limit_reached")]:
            self.executable("agy", f"""
case "$*" in
  'login --status') echo private-output; exit {rc};;
  'usage --json') echo '{{"quotas":[{{"group":"Gemini","remainingFraction":0}}]}}';;
  *) exit 99;;
esac""")
            report, rows = await self.scan(check_online="antigravity-acp")
            self.assertEqual(rows["antigravity-acp"].code, code)
            self.assertNotIn("private-output", str(report))

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_grok_fallback_matches_runtime(self):
        for folder in (".grok/bin", ".local/bin"):
            (self.directory / folder).mkdir(parents=True)
            self.executable(folder + "/grok", "exit 99")
        with patch.object(Path, "home", return_value=self.directory), \
             patch.dict(os.environ, {"PATH": str(self.directory)}), \
             patch.object(c.grok, "make_adapter") as make, \
             patch.object(c, "_plan", side_effect=lambda row, *_: row):
            expected = c.grok.resolve_grok_binary()
            await self.scan(check_online="grok-acp")
        self.assertEqual(expected, str((self.directory / ".grok/bin/grok").resolve()))
        self.assertEqual(make.call_args.kwargs["binary"], expected)

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    @patch.object(c.grok, "make_adapter", lambda **kwargs: c.grok.GrokSubscriptionAdapter(
        **kwargs, process_factory=fixture_process, command_runner=fixture_usage))
    async def test_grok_status_without_config(self):
        binary = self.directory / "grok"
        # macOS splits shebangs on spaces in an app bundle's interpreter path.
        interpreter = self.directory / "fixture-python"
        interpreter.symlink_to(sys.executable)
        binary.write_text("#!" + str(interpreter) + """
import json, sys
if sys.argv[1:] == ["usage", "--json"]:
    print(json.dumps({"weeklyPool": {"remainingPercent": 70}}))
    sys.exit()
assert sys.argv[-3:] == ["agent", "--no-leader", "stdio"]
for line in sys.stdin:
    msg = json.loads(line)
    if msg["method"] == "initialize":
        result = {"protocolVersion": 1, "authMethods": [{"id": "cached_token"}, {"id": "grok.com"}]}
    elif msg["method"] == "authenticate":
        assert msg["params"]["methodId"] == "grok.com"
        result = {}
    elif msg["method"] == "session/new":
        result = {"sessionId": "test", "configOptions": [
            {"id": "model", "category": "model", "type": "select", "currentValue": "grok-4.7",
             "options": [{"value": "grok-4.7", "name": "Grok 4.7"}]}]}
    else:
        sys.exit(99)
    print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}), flush=True)
""")
        binary.chmod(0o700)
        with patch.object(c.grok, "_default_config_path", return_value=self.directory / "missing"):
            for managed in (False, True):
                _, rows = await self.scan(check_online="grok-acp", managed_billing=managed)
                self.assertTrue(rows["grok-acp"].signed_in)
                self.assertEqual(rows["grok-acp"].code, "ready" if managed else "billing_unverified")

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    @patch.object(c.grok, "make_adapter", lambda **kwargs: c.grok.GrokSubscriptionAdapter(
        **kwargs, process_factory=fixture_process, command_runner=fixture_usage))
    async def test_grok_custom_settings_never_opened(self):
        self.executable("grok", "exit 99")
        config = self.directory / "config.toml"
        config.touch()
        with patch.object(c.grok, "_default_config_path", return_value=config), patch("io.open") as opened:
            report, rows = await self.scan(check_online="grok-acp", managed_billing=True)
        opened.assert_not_called()
        self.assertEqual(rows["grok-acp"].code, "model_unverified")
        self.assertIsNone(report.recommended)

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_managed_plan_requires_exact_acp_and_positive_quota(self):
        for route, module, command in [("grok-acp", c.grok, "grok"), ("antigravity-acp", c.agy, "agy")]:
            self.executable(command, """echo '{"quotas":[{"group":"Gemini","remainingPercent":50}]}'""")
            evidence = RouteEvidence(
                route, (ModelOffer("chat", frozenset({Capability.TEXT}), exact_model=True),),
                available=True, identity=c.Identity.SUBSCRIPTION, billing=c.Billing.INCLUDED,
                quota_available=True, provider_managed_eligible=True, exact_routing=True,
                acp_session=AcpSession("session", "model", frozenset({"chat"}), "chat"))
            with patch.object(module, "make_adapter", return_value=AsyncMock()) as make:
                adapter = make.return_value
                adapter.discover.return_value = evidence
                _, rows = await self.scan(check_online=route)
                self.assertTrue(rows[route].signed_in)
                self.assertEqual(rows[route].detail, f"This uses your {rows[route].recipient} plan. "
                                 "If extra charges are turned on in your account, tasks can cost extra, "
                                 "and Canopy can't check or limit that.")
                self.assertFalse(rows[route].usable)
                self.assertEqual(rows[route].code, "billing_unverified")
                self.assertEqual(rows[route].models, ("chat",))
                for change, expected in [({}, "ready"), ({"quota_available": False}, "limit_reached"),
                                         ({"quota_available": None}, "quota_unknown"),
                                         ({"provider_managed_eligible": False}, "model_unverified"),
                                         ({"acp_session": None}, "model_unverified"),
                                         ({"identity": c.Identity.API_KEY}, "signed_out")]:
                    adapter.discover.return_value = replace(evidence, **change)
                    report, rows = await self.scan(check_online=route, managed_billing=True)
                    self.assertEqual(rows[route].code, expected)
                    self.assertEqual(report.recommended, route if expected == "ready" else None)
                adapter.complete.assert_not_called()

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_included_usage_is_not_an_agreement(self):
        route = "codex-app-server"
        adapter = AsyncMock()
        adapter.discover.return_value = RouteEvidence(
            route, (ModelOffer("chat", frozenset({Capability.TEXT}), exact_model=True),),
            available=True, identity=c.Identity.SUBSCRIPTION, billing=c.Billing.INCLUDED,
            quota_available=True, no_paid_fallback=True, exact_routing=True)
        with patch.object(c.codex, "make_adapter", return_value=adapter):
            report, rows = await self.scan(check_online=route, stored_keys={"openai-api": True})
        self.assertIsNone(report.recommended)
        self.assertEqual(rows[route].code, "billing_unverified")
        self.assertIsNone(rows[route].provider_spec)
        adapter.complete.assert_not_called()

    @patch.object(c.subscription, "plan_isolation_verified", lambda _: True, create=True)
    async def test_codex_managed_billing_and_quota(self):
        route = "codex-app-server"
        evidence = RouteEvidence(route, (ModelOffer("chat", frozenset({Capability.TEXT}), exact_model=True),),
                                 available=True, identity=c.Identity.SUBSCRIPTION, billing=c.Billing.INCLUDED,
                                 quota_available=True, provider_managed_eligible=True, exact_routing=True)
        with patch.object(c.codex, "make_adapter", return_value=AsyncMock()) as make:
            adapter = make.return_value
            adapter.discover.return_value = evidence
            report, rows = await self.scan(check_online=route)
            self.assertEqual(rows[route].code, "billing_unverified")
            self.assertIsNone(report.recommended)
            report, rows = await self.scan(check_online=route, managed_billing=True)
            self.assertEqual(report.recommended, route)
            self.assertEqual(rows[route].provider_spec, route + ":chat")
            limit = c.codex.evaluate_rate_limits({"rateLimits": {
                "primary": {"usedPercent": 100, "resetsAt": 1800000000},
                "secondary": {"usedPercent": 20, "resetsAt": 1900000000}}})
            adapter.discover.return_value = replace(evidence, quota_available=False, reset_at=limit.reset_at)
            _, rows = await self.scan(check_online=route, managed_billing=True)
            self.assertEqual(rows[route].code, "limit_reached")
            self.assertEqual(rows[route].reset_at, 1800000000)
            self.assertEqual(adapter.aclose.await_count, 3)
            adapter.complete.assert_not_called()

    async def test_bad_input(self):
        for args in ({"check_online": "all"}, {"managed_billing": 1},
                     {"stored_keys": {"openai-api": "invalid"}}, {"verified_local": {"vllm-local": "x"}}):
            with self.assertRaises(ValueError):
                await self.scan(**args)


class Bridge(unittest.TestCase):
    @unittest.skipUnless(os.name == "posix", "POSIX signal handling")
    def test_sigterm_reaps_unresponsive_vendor_before_escalation(self):
        program = """
from canopy_brain import connections as c
async def offline(route, *_):
    return c.Connection(route.id, route.provider, "This Mac", True)
c._local = offline
import asyncio

async def fixture_process(argv, cwd, env):
    return await asyncio.create_subprocess_exec(
        *argv, cwd=cwd, env=env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )

async def fixture_transport(binary, env, cwd):
    return c.codex.SubprocessCodexTransport(await fixture_process([binary], cwd, env))
c.codex.make_adapter = lambda *args, **kw: c.codex.CodexSubscriptionAdapter(
    *args, **kw, transport_factory=fixture_transport)
c.grok.make_adapter = lambda **kw: c.grok.GrokSubscriptionAdapter(**kw, process_factory=fixture_process)
c.subscription.plan_isolation_verified = lambda _: True
raise SystemExit(c.main())
"""
        for route, tool in [("antigravity-acp", "agy"), ("codex-app-server", "codex"), ("grok-acp", "grok")]:
            with self.subTest(route=route), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                marker = root / "pid"
                binary = root / tool
                binary.write_text(f"#!/bin/sh\ntrap '' TERM\necho $$ > '{marker}'\nexec /bin/sleep 10\n")
                binary.chmod(0o700)
                env = {"PATH": folder, "HOME": folder, "PYTHONPATH": str(Path(c.__file__).parents[1])}
                with subprocess.Popen([sys.executable, "-c", program], env=env, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
                    try:
                        proc.stdin.write(json.dumps({"check_online": route}).encode())
                        proc.stdin.close()
                        deadline = time.monotonic() + 6
                        while not marker.exists() and proc.poll() is None and time.monotonic() < deadline:
                            time.sleep(0.02)
                        self.assertTrue(marker.exists(), route)
                        pid = int(marker.read_text())
                        proc.terminate()
                        self.assertEqual(proc.wait(timeout=2), 1)
                        with self.assertRaises(ProcessLookupError):
                            os.kill(pid, 0)
                        self.assertEqual(proc.stdout.read(), b"")
                    finally:
                        if proc.poll() is None:
                            proc.kill()

    def test_json(self):
        out = io.StringIO()
        with patch.object(c.sys, "stdin") as stdin, redirect_stdout(out), patch.object(
            c, "discover_connections", return_value=c.ConnectionReport("no_model", None, ())
        ):
            stdin.buffer.read.return_value = b"{}"
            self.assertEqual(c.main(), 0)
        self.assertEqual(json.loads(out.getvalue()), dict(schema_version=1, state="no_model",
                                                          recommended=None, connections=[]))

    def test_environment_allowlist(self):
        with patch.object(os, "environ", {"HOME": "/tmp", "OPENAI_API_KEY": "excluded"}):
            self.assertEqual(c.subscription._provider_environment(), {"HOME": "/tmp"})
