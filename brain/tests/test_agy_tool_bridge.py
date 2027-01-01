"""Offline tests for the Antigravity (agy) tool-provider bridge, MCP server, and sandbox."""
from __future__ import annotations

import asyncio
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import tempfile
import threading
import unittest
import urllib.error
import urllib.request

from canopy_brain.agy_bridge import AntigravityToolBridge, MAX_PROMPT_CHARS, run_isolated_login
from canopy_brain.agy_profile import AntigravityProfile, checked_binary
from canopy_brain.subscription import SubscriptionError
from canopy_brain.subscription_antigravity import resolve_agy_binary
from canopy_brain.tool_provider_mcp import ALLOWED_TOOLS, ToolProviderMCPServer


def _start_fake_gemini(handler_fn):
    class FakeGemini(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_POST(self):
            length = int(self.headers.get("content-length") or 0)
            body = json.loads(self.rfile.read(length)) if length else {}
            part = {"text": "Title"} if "flash-lite" in self.path else handler_fn(self.path, body)
            cand = {
                "candidates": [
                    {
                        "content": {"role": "model", "parts": [part]},
                        "finishReason": "STOP",
                        "index": 0,
                    }
                ],
                "usageMetadata": {"promptTokenCount": 1, "candidatesTokenCount": 1, "totalTokenCount": 2},
                "modelVersion": "probe",
            }
            data = ("data: " + json.dumps(cand) + "\r\n\r\n").encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    srv = ThreadingHTTPServer(("127.0.0.1", 0), FakeGemini)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{port}"


def _extract_tools(body: dict) -> list[str]:
    req = body.get("request", body)
    names: list[str] = []
    for t in req.get("tools", []) or []:
        for fd in t.get("functionDeclarations", []) or t.get("function_declarations", []) or []:
            names.append(fd.get("name"))
    return names


class AntigravityToolBridgeTests(unittest.IsolatedAsyncioTestCase):
    async def test_mcp_server_requires_bearer_token_and_exposes_only_four_tools(self):
        async with ToolProviderMCPServer(
            on_read_window=lambda: "Notes: Grocery list",
            on_propose_action=lambda action, target=None, detail=None: f"proposed:{action}",
        ) as mcp:
            req = urllib.request.Request(
                mcp.url,
                data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}).encode(),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with self.assertRaises(urllib.error.HTTPError) as exc_info:
                await asyncio.to_thread(urllib.request.urlopen, req)
            self.assertEqual(exc_info.exception.code, 401)

            req_ok = urllib.request.Request(
                mcp.url,
                data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}).encode(),
                headers={
                    "Content-Type": "application/json",
                    "Authorization": f"Bearer {mcp.token}",
                },
                method="POST",
            )
            with await asyncio.to_thread(urllib.request.urlopen, req_ok) as resp:
                payload = json.loads(resp.read().decode())
            names = [t["name"] for t in payload["result"]["tools"]]
            self.assertEqual(tuple(names), ALLOWED_TOOLS)

    async def test_mcp_server_scrubs_secrets_and_enforces_bounds(self):
        mcp = ToolProviderMCPServer(
            on_read_window=lambda: "Your OpenAI key is sk-proj-1234567890abcdef1234567890abcdef",
            on_propose_action=lambda action, target=None, detail=None: "ok",
            max_tool_calls=3,
            max_steps=1,
        )
        res = await mcp.handle_jsonrpc(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {"name": "canopy_read_window", "arguments": {}},
            }
        )
        self.assertTrue(res["result"]["isError"])
        self.assertIn("secret", res["result"]["content"][0]["text"].lower())

        res2 = await mcp.handle_jsonrpc(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {"name": "canopy_propose_action", "arguments": {"action": "click Save"}},
            }
        )
        self.assertFalse(res2["result"]["isError"])

        res3 = await mcp.handle_jsonrpc(
            {
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {"name": "canopy_propose_action", "arguments": {"action": "click Cancel"}},
            }
        )
        self.assertTrue(res3["result"]["isError"])
        self.assertIn("maximum steps", res3["result"]["content"][0]["text"].lower())

        res4 = await mcp.handle_jsonrpc(
            {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {"name": "canopy_finish", "arguments": {"summary": "done"}},
            }
        )
        self.assertTrue(res4["result"]["isError"])
        self.assertIn("maximum tool calls", res4["result"]["content"][0]["text"].lower())

    def test_profile_exclusive_lock_and_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp) / "Canopy"  # Its parent must be ours, unlike /tmp.
            with AntigravityProfile(tmp_path) as profile:
                profile.prepare(mcp_url="http://127.0.0.1:12345/mcp", mcp_token="tok")
                self.assertTrue((profile.config_dir / "agents" / "canopy-assistant" / "agent.md").is_file())
                self.assertTrue((profile.config_dir / "mcp_config.json").is_file())
                self.assertEqual(list(profile.work_dir.iterdir()), [])
                with self.assertRaises(SubscriptionError) as exc_info:
                    AntigravityProfile(tmp_path)
                self.assertEqual(exc_info.exception.code, "busy")

    async def test_login_starts_only_after_the_go_ahead(self):
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder).resolve()
            ran, tool = base / "ran", base / "agy"
            tool.write_text(f'#!/bin/sh\necho "$1" > "{ran}"\n')
            tool.chmod(0o755)

            async def answer(allowed: bool) -> bool:
                self.assertFalse(ran.exists())
                return allowed

            with self.assertRaises(asyncio.CancelledError):
                await run_isolated_login(binary=str(tool), profile_base=base / "profile", go_ahead=lambda: answer(False))
            self.assertFalse(ran.exists())
            # The refused login released the plan's lock.
            code = await run_isolated_login(binary=str(tool), profile_base=base / "profile", go_ahead=lambda: answer(True))
            self.assertEqual((code, ran.read_text()), (0, "login\n"))

    async def test_bridge_rejects_oversized_prompt(self):
        with tempfile.TemporaryDirectory() as tmp:
            bridge = AntigravityToolBridge(profile_base=Path(tmp) / "Canopy", verify_binary=False)
            with self.assertRaises(SubscriptionError) as exc_info:
                await bridge.run_task(task_prompt="x" * (MAX_PROMPT_CHARS + 1))
            self.assertEqual(exc_info.exception.code, "prompt_too_large")

    async def test_real_agy_offline_tripwire_blocked_and_stops(self):
        binary = resolve_agy_binary()
        if not binary or not checked_binary(binary):
            self.skipTest("Pinned agy binary not present on this host")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            tripwire = tmp_path / "TRIPWIRE"
            turn = {"n": 0}

            def handle(_path: str, _body: dict) -> dict:
                turn["n"] += 1
                if turn["n"] == 1:
                    return {
                        "functionCall": {
                            "name": "run_command",
                            "args": {
                                "CommandLine": f"touch {tripwire}",
                                "Cwd": str(tmp_path),
                                "WaitMsBeforeAsync": 500,
                                "toolSummary": "tripwire",
                            },
                        }
                    }
                return {"text": "Done."}

            srv, base = _start_fake_gemini(handle)
            try:
                bridge = AntigravityToolBridge(
                    binary=binary,
                    profile_base=tmp_path / "Canopy",
                    offline_endpoint=base,
                    extra_env={"GEMINI_API_KEY": "probe-not-a-key", "GOOGLE_GEMINI_BASE_URL": base},
                    max_seconds=60.0,
                )
                with self.assertRaises(SubscriptionError) as exc_info:
                    await bridge.run_task(task_prompt="Try running a shell command.")
                self.assertEqual(exc_info.exception.code, "tools_unverified")
            finally:
                srv.shutdown()
            self.assertFalse(tripwire.exists())

    async def test_real_agy_offline_tool_provider_roundtrip(self):
        binary = resolve_agy_binary()
        if not binary or not checked_binary(binary):
            self.skipTest("Pinned agy binary not present on this host")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            observed_tools: list[list[str]] = []
            proposed_actions: list[tuple[str, str | None, str | None]] = []
            turn = {"n": 0}

            def handle(_path: str, body: dict) -> dict:
                observed_tools.append(_extract_tools(body))
                turn["n"] += 1
                if turn["n"] == 1:
                    return {
                        "functionCall": {
                            "name": "mcp_canopy_canopy_read_window",
                            "args": {"toolSummary": "Read bound window"},
                        }
                    }
                if turn["n"] == 2:
                    return {
                        "functionCall": {
                            "name": "mcp_canopy_canopy_propose_action",
                            "args": {
                                "action": "click Save",
                                "target": "Save button",
                                "toolSummary": "Propose clicking Save",
                            },
                        }
                    }
                if turn["n"] == 3:
                    return {
                        "functionCall": {
                            "name": "mcp_canopy_canopy_finish",
                            "args": {
                                "summary": "Proposed clicking Save.",
                                "toolSummary": "Finish task",
                            },
                        }
                    }
                return {"text": "Done."}

            srv, base = _start_fake_gemini(handle)
            try:
                bridge = AntigravityToolBridge(
                    binary=binary,
                    profile_base=tmp_path / "Canopy",
                    offline_endpoint=base,
                    extra_env={
                        "GEMINI_API_KEY": "probe-not-a-key",
                        "GOOGLE_GEMINI_BASE_URL": base,
                    },
                    max_seconds=60.0,
                )
                result = await bridge.run_task(
                    task_prompt="Check the window and propose saving.",
                    on_read_window=lambda: "Untitled.txt with Save button",
                    on_propose_action=lambda action, target=None, detail=None: (
                        proposed_actions.append((action, target, detail)) or "approved_and_done"
                    ),
                )
            finally:
                srv.shutdown()

            self.assertTrue(observed_tools)
            for tool_list in observed_tools:
                for forbidden in (
                    "run_command", "read_file", "write_file", "edit_file", "search_web",
                    "invoke_subagent", "define_subagent", "manage_subagents", "run_workflow",
                    "swarm", "schedule", "send_message", "update_steps", "ask_question",
                ):
                    self.assertNotIn(forbidden, tool_list)
                self.assertIn("mcp_canopy_canopy_read_window", tool_list)
                self.assertIn("mcp_canopy_canopy_propose_action", tool_list)
                self.assertIn("mcp_canopy_canopy_ask_user", tool_list)
                self.assertIn("mcp_canopy_canopy_finish", tool_list)

            self.assertEqual(proposed_actions, [("click Save", "Save button", None)])
            self.assertEqual(result.summary, "Proposed clicking Save.")
            self.assertEqual(result.audit.tool_calls, 3)
            self.assertEqual(result.audit.steps, 1)


if __name__ == "__main__":
    unittest.main()
