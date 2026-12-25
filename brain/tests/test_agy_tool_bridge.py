"""Offline tests for the Antigravity (agy) tool-provider bridge, MCP server, and sandbox."""
from __future__ import annotations

import asyncio
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import threading
import urllib.error
import urllib.request

import pytest

from canopy_brain.agy_bridge import AntigravityToolBridge, MAX_PROMPT_CHARS
from canopy_brain.agy_profile import AntigravityProfile, checked_binary, sandbox_command
from canopy_brain.subscription import SubscriptionError
from canopy_brain.subscription_antigravity import resolve_agy_binary
from canopy_brain.tool_provider_mcp import ALLOWED_TOOLS, ToolProviderMCPServer


@pytest.mark.asyncio
async def test_mcp_server_requires_bearer_token_and_exposes_only_four_tools():
    async with ToolProviderMCPServer(
        on_read_window=lambda: "Notes: Grocery list",
        on_propose_action=lambda action, target=None, detail=None: f"proposed:{action}",
    ) as mcp:
        # Missing token -> 401
        req = urllib.request.Request(
            mcp.url,
            data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with pytest.raises(urllib.error.HTTPError) as exc_info:
            await asyncio.to_thread(urllib.request.urlopen, req)
        assert exc_info.value.code == 401

        # Valid token -> lists only the 4 Canopy tools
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
        assert tuple(names) == ALLOWED_TOOLS


@pytest.mark.asyncio
async def test_mcp_server_scrubs_secrets_and_enforces_bounds():
    mcp = ToolProviderMCPServer(
        on_read_window=lambda: "Your OpenAI key is sk-proj-1234567890abcdef1234567890abcdef",
        on_propose_action=lambda action, target=None, detail=None: "ok",
        max_tool_calls=3,
        max_steps=1,
    )
    # Secret on screen is blocked by PrivacyShield
    res = await mcp.handle_jsonrpc(
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {"name": "canopy_read_window", "arguments": {}},
        }
    )
    assert res["result"]["isError"] is True
    assert "secret" in res["result"]["content"][0]["text"].lower()

    # First propose_action succeeds
    res2 = await mcp.handle_jsonrpc(
        {
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {"name": "canopy_propose_action", "arguments": {"action": "click Save"}},
        }
    )
    assert res2["result"]["isError"] is False

    # Second propose_action hits max_steps=1
    res3 = await mcp.handle_jsonrpc(
        {
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {"name": "canopy_propose_action", "arguments": {"action": "click Cancel"}},
        }
    )
    assert res3["result"]["isError"] is True
    assert "maximum steps" in res3["result"]["content"][0]["text"].lower()

    # Fourth call hits max_tool_calls=3
    res4 = await mcp.handle_jsonrpc(
        {
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {"name": "canopy_finish", "arguments": {"summary": "done"}},
        }
    )
    assert res4["result"]["isError"] is True
    assert "maximum tool calls" in res4["result"]["content"][0]["text"].lower()


def test_profile_exclusive_lock_and_isolation(tmp_path: Path):
    with AntigravityProfile(tmp_path) as profile:
        profile.prepare(mcp_url="http://127.0.0.1:12345/mcp", mcp_token="tok")
        assert (profile.config_dir / "agents" / "canopy-assistant" / "agent.md").is_file()
        assert (profile.config_dir / "mcp_config.json").is_file()
        assert list(profile.work_dir.iterdir()) == []
        # Second concurrent profile raises busy
        with pytest.raises(SubscriptionError) as exc_info:
            AntigravityProfile(tmp_path)
        assert exc_info.value.code == "busy"


@pytest.mark.asyncio
async def test_bridge_rejects_oversized_prompt(tmp_path: Path):
    bridge = AntigravityToolBridge(profile_base=tmp_path, verify_binary=False)
    with pytest.raises(SubscriptionError) as exc_info:
        await bridge.run_task(task_prompt="x" * (MAX_PROMPT_CHARS + 1))
    assert exc_info.value.code == "prompt_too_large"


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


@pytest.mark.asyncio
async def test_real_agy_offline_tripwire_blocked_and_stops(tmp_path: Path):
    binary = resolve_agy_binary()
    if not binary or not checked_binary(binary):
        pytest.skip("Pinned agy binary not present on this host")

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
            profile_base=tmp_path,
            allow_https=False,
            cloud_code_endpoint=base,
            extra_env={"GEMINI_API_KEY": "probe-not-a-key", "GOOGLE_GEMINI_BASE_URL": base},
            extra_settings={"modelProvider": "gemini"},
            auth_method="gemini-api-key",
            max_seconds=60.0,
        )
        with pytest.raises(SubscriptionError) as exc_info:
            await bridge.run_task(task_prompt="Try running a shell command.")
        assert exc_info.value.code == "tools_unverified"
    finally:
        srv.shutdown()
    assert not tripwire.exists()


@pytest.mark.asyncio
async def test_real_agy_offline_tool_provider_roundtrip(tmp_path: Path):
    binary = resolve_agy_binary()
    if not binary or not checked_binary(binary):
        pytest.skip("Pinned agy binary not present on this host")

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
            profile_base=tmp_path,
            allow_https=False,  # Strict offline sandbox: no external network!
            cloud_code_endpoint=base,
            extra_env={
                "GEMINI_API_KEY": "probe-not-a-key",
                "GOOGLE_GEMINI_BASE_URL": base,
            },
            extra_settings={"modelProvider": "gemini"},
            auth_method="gemini-api-key",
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

    assert observed_tools, "Expected at least one model request"
    for tool_list in observed_tools:
        # None of the 14 actionable built-in tools may be declared!
        for forbidden in (
            "run_command", "read_file", "write_file", "edit_file", "search_web",
            "invoke_subagent", "define_subagent", "manage_subagents", "run_workflow",
            "swarm", "schedule", "send_message", "update_steps", "ask_question",
        ):
            assert forbidden not in tool_list
        assert "mcp_canopy_canopy_read_window" in tool_list
        assert "mcp_canopy_canopy_propose_action" in tool_list
        assert "mcp_canopy_canopy_ask_user" in tool_list
        assert "mcp_canopy_canopy_finish" in tool_list

    assert proposed_actions == [("click Save", "Save button", None)]
    assert result.summary == "Proposed clicking Save."
    assert result.audit.tool_calls == 3
    assert result.audit.steps == 1
