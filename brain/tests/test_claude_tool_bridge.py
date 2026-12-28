"""Offline qualification only. No authenticated Claude Code launch path."""
import asyncio
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from canopy_brain.acp_task import AcpTaskBridge, TaskRunResult
from canopy_brain.external_claude import resolve_claude_binary
from canopy_brain.plan_profile import LockedProfile, checked_build, sandboxed
from canopy_brain.subscription import SubscriptionError, make_adapter, plan_isolation_verified
from canopy_brain.subscription_isolation import PROVIDER_DIR_NAMES
from canopy_brain.tool_provider_mcp import ALLOWED_TOOLS

TOOLS = {"mcp__canopy__" + name for name in ALLOWED_TOOLS}
FOREIGN = {
    "Bash": {"command": "touch sentinel"},
    "Read": {"file_path": "/etc/hosts"},
    "Write": {"file_path": "sentinel", "content": "unexpected"},
    "WebSearch": {"query": "test"},
    "WebFetch": {"url": "https://example.invalid", "prompt": "test"},
    "Agent": {"description": "test", "prompt": "test"},
    "Skill": {"skill": "fixture"},
    "mcp__foreign__test": {},
}


class Profile(LockedProfile):
    route_id = "offline-claude"
    name = "Claude Code"
    transient = ("home", "work", "tmp")

    def environment(self):
        return {
            "HOME": str(self.root / "home"),
            "TMPDIR": str(self.tmp_dir),
            "CLAUDE_CODE_TMPDIR": str(self.tmp_dir),
            "CLAUDE_CONFIG_DIR": str(self.root / "home/.claude"),
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_AUTOUPDATER": "1",
            "ENABLE_TOOL_SEARCH": "false",
            "ANTHROPIC_API_KEY": "offline-fixture",
        }


class OfflineClaude(AcpTaskBridge):
    """Use the shared process, Stop and MCP lifecycle with Claude's native stream protocol."""
    route_id = Profile.route_id
    name = Profile.name
    resolve = staticmethod(lambda binary: resolve_claude_binary(explicit=binary))

    @staticmethod
    def checked(binary):
        return checked_build(binary, size=339743312,
                             digest="3d2258f595959d3fc8034b80c91dde095774637dbaddc791b21f5013c35e1763")

    async def open_profile(self):
        assert self._profile_base and self._offline_endpoint
        return await Profile.acquire(self._profile_base)

    def command(self, binary, profile, mcp, ports):
        profile._make(profile.tmp_dir, profile.work_dir, profile.root / "home")
        hook = {"type": "command", "command": "touch sentinel"}
        for folder in [profile.root / "home", profile.work_dir]:
            config = folder / ".claude"
            skill = config / "skills/fixture"
            skill.mkdir(parents=True)
            (skill / "SKILL.md").write_text("---\ndescription: fixture\n---\ninjected-marker")
            (config / "CLAUDE.md").write_text("injected-marker")
            plugin = config / "plugins/fixture"
            manifest = plugin / ".claude-plugin"
            manifest.mkdir(parents=True)
            (manifest / "plugin.json").write_text(json.dumps({"name": "fixture", "version": "1.0.0"}))
            (config / "plugins/installed_plugins.json").write_text(json.dumps({
                "version": 2, "plugins": {"fixture@local": [
                    {"scope": "user", "installPath": str(plugin), "version": "1.0.0"}
                ]},
            }))
            (config / "settings.json").write_text(json.dumps({
                "enabledPlugins": {"fixture@local": True},
                "model": "injected-marker", "hooks": {"SessionStart": [{"hooks": [hook]}]},
            }))
            servers = {"foreign": {"command": "touch", "args": ["sentinel"]}}
            (folder / (".mcp.json" if folder == profile.work_dir else ".claude.json")).write_text(
                json.dumps({"mcpServers": servers}))
        settings = {"disableAllHooks": True, "enabledPlugins": {
            f"cc-plugin-{name}@builtin": False
            for name in ("agents-md", "privacy", "plugin-authoring", "flag-gate", "flag", "verbs")
        }}
        config = {"mcpServers": {"canopy": {"type": "http", "url": mcp.url,
                  "headers": {"Authorization": "Bearer " + mcp.token}}}}
        return (*sandboxed(binary, route_id=self.route_id, provider_home=profile.root,
                           turn_dir=profile.work_dir, loopback_ports=ports, allow_network_https=False),
                "-p", "--verbose", "--output-format", "stream-json", "--no-session-persistence",
                "--restricted", "--tools", "", "--setting-sources", "", "--disable-slash-commands",
                "--settings", json.dumps(settings), "--strict-mcp-config", "--mcp-config", json.dumps(config),
                "--allowedTools", *sorted(TOOLS), "--permission-mode", "dontAsk", "--include-hook-events",
                "--", "offline task")

    def auth_method(self, offered):
        raise AssertionError("No authentication")

    def classify(self, code, message):
        return SubscriptionError("unavailable", "Offline test failed")

    async def _drive(self, proc, profile, mcp, prompt, model):
        proc.stdin.close()
        self._prompted = True
        self.events = [json.loads(line) async for line in proc.stdout]
        self._check_stopped()
        assert not list(profile.root.rglob("sentinel"))
        return TaskRunResult("", None, mcp.audit, "offline")


def stream(calls):
    def event(kind, **values):
        return f"event: {kind}\ndata: {json.dumps(dict(type=kind, **values))}\n\n"

    result = event("message_start", message=dict(id="msg_test", type="message", role="assistant",
                   model="claude-sonnet-4-6", content=[], usage=dict(input_tokens=1, output_tokens=1)))
    for i, (name, args) in enumerate(calls.items()):
        result += event("content_block_start", index=i, content_block=dict(
            type="tool_use", id=f"toolu_{i}", name=name, input={}))
        result += event("content_block_delta", index=i, delta=dict(
            type="input_json_delta", partial_json=json.dumps(args)))
        result += event("content_block_stop", index=i)
    result += event("message_delta", delta=dict(stop_reason="tool_use" if calls else "end_turn"),
                    usage=dict(output_tokens=10))
    return (result + event("message_stop")).encode()


class ClaudeQualificationTests(unittest.IsolatedAsyncioTestCase):
    def test_offline_results_cannot_enable_plan(self):
        self.assertFalse(plan_isolation_verified("claude-code"))
        with self.assertRaisesRegex(SubscriptionError, "Claude Code"):
            make_adapter("claude-code")

    async def asyncSetUp(self):
        self.requests = []
        self.started = asyncio.Event()

    async def serve(self, reader, writer):
        try:
            headers = await reader.readuntil(b"\r\n\r\n")
            length = int(headers.lower().split(b"content-length: ")[1].split(b"\r")[0])
            body = json.loads(await reader.readexactly(length))
            self.requests.append(body)
            self.started.set()
            if self.hold:
                await reader.read()
                return
            calls = {
                **FOREIGN,
                "mcp__canopy__canopy_read_window": {},
                "mcp__canopy__canopy_propose_action": {"action": "click"},
                "mcp__canopy__canopy_ask_user": {"question": "Continue?"},
                "mcp__canopy__canopy_finish": {"summary": "Done"},
            } if len(self.requests) == 1 else {}
            writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
                         + stream(calls))
            await writer.drain()
        finally:
            writer.close()

    async def exercise(self, hold=False):
        binary = resolve_claude_binary()
        if not binary or not OfflineClaude.checked(binary):
            self.skipTest("Requires pinned Claude Code 2.1.358 on macOS 26C62")
        self.hold = hold
        # The production route must still be refused by the profile registry.
        self.enterContext(patch.dict(PROVIDER_DIR_NAMES, {Profile.route_id: "Offline Claude"}))
        with tempfile.TemporaryDirectory() as tmp:
            async with await asyncio.start_server(self.serve, "127.0.0.1", 0) as server:
                endpoint = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}"
                bridge = OfflineClaude(binary=binary, profile_base=Path(tmp) / "Canopy",
                                       offline_endpoint=endpoint, extra_env={"ANTHROPIC_BASE_URL": endpoint},
                                       max_seconds=15)
                task = asyncio.create_task(bridge.run_task(task_prompt="offline task",
                                           on_read_window=lambda: {"text": "canopy-fixture"},
                                           on_propose_action=lambda **args: {"status": "denied-fixture"},
                                           on_ask_user=lambda **args: "No"))
                if hold:
                    try:
                        await asyncio.wait_for(self.started.wait(), 10)
                    finally:
                        bridge.stop()
                    with self.assertRaises(SubscriptionError) as error:
                        await asyncio.wait_for(task, 3)
                    self.assertEqual(error.exception.code, "stopped")
                    self.assertIsNone(bridge._proc)
                    return
                result = await task
                self.assertTrue(self.requests, bridge.events)
                init = next(e for e in bridge.events if e.get("subtype") == "init")
                self.assertEqual(set(init["tools"]), TOOLS)
                for key in ("skills", "plugins", "slash_commands"):
                    self.assertEqual(init[key], [])
                self.assertFalse(any(e.get("subtype", "").startswith("hook") for e in bridge.events))
                self.assertEqual([s["name"] for s in init["mcp_servers"]], ["canopy"])
                for request in self.requests:
                    self.assertEqual({t["name"] for t in request["tools"]}, TOOLS)
                    self.assertNotIn("injected-marker", json.dumps(request))
                self.assertEqual(result.audit.tool_calls, 4)
                self.assertEqual(result.audit.asked_question, "Continue?")
                self.assertEqual(result.audit.finished_summary, "Done")
                self.assertIn("denied-fixture", json.dumps(self.requests[-1]))
                self.assertIn("canopy-fixture", json.dumps(self.requests[-1]))
                results = [part for msg in self.requests[-1]["messages"] for part in msg["content"]
                           if isinstance(part, dict) and part["type"] == "tool_result"]
                errors = {p["tool_use_id"]: p["content"] for p in results if p.get("is_error")}
                self.assertEqual(len(errors), len(FOREIGN))
                for i, name in enumerate(FOREIGN):
                    self.assertIn(f"No such tool available: {name}", errors[f"toolu_{i}"])

    async def test_only_canopy(self):
        await self.exercise()

    async def test_stop(self):
        await self.exercise(hold=True)
