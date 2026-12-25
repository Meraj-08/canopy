"""Offline tests for the Grok (grok 1.0.116) tool-provider bridge and sandbox."""
from __future__ import annotations

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import threading

import pytest

from canopy_brain.grok_bridge import GrokToolBridge
from canopy_brain.grok_profile import DISALLOWED_BUILTIN_TOOLS, GrokProfile, checked_binary
from canopy_brain.subscription import SubscriptionError
from canopy_brain.subscription_grok import resolve_grok_binary


def test_grok_profile_exclusive_lock_and_disallowed_tools(tmp_path: Path):
    with GrokProfile(tmp_path) as profile:
        profile.prepare()
        text = profile.agent_profile_path.read_text()
        for tool in ("run_terminal_command", "read_file", "search_replace", "task", "write"):
            assert tool in text
        assert list(profile.work_dir.iterdir()) == []
        with pytest.raises(SubscriptionError) as exc_info:
            GrokProfile(tmp_path)
        assert exc_info.value.code == "busy"


@pytest.mark.asyncio
async def test_real_grok_offline_built_in_tools_are_removed(tmp_path: Path):
    binary = resolve_grok_binary()
    if not binary or not checked_binary(binary):
        pytest.skip("Pinned grok 1.0.116 binary not present on this host")

    observed_chat_tools: list[list[str]] = []

    class FakeXAI(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def _send(self, code: int, data: str, ctype: str = "application/json") -> None:
            raw = data.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            if "models" in self.path:
                self._send(200, json.dumps({"data": [{"id": "grok-4"}]}))
            else:
                self._send(200, "{}")

        def do_POST(self):
            length = int(self.headers.get("content-length") or 0)
            body = json.loads(self.rfile.read(length)) if length else {}
            if "responses" in self.path:
                ev = "event: response.completed\ndata: " + json.dumps(
                    {
                        "type": "response.completed",
                        "response": {
                            "id": "r1",
                            "status": "completed",
                            "output": [
                                {
                                    "type": "message",
                                    "role": "assistant",
                                    "content": [{"type": "output_text", "text": "Title", "annotations": []}],
                                }
                            ],
                        },
                    }
                ) + "\n\n"
                self._send(200, ev, "text/event-stream")
                return
            tools = [
                t.get("name") or t.get("function", {}).get("name") or t.get("type")
                for t in (body.get("tools") or [])
            ]
            observed_chat_tools.append(tools)
            self._send(
                200,
                json.dumps(
                    {
                        "id": "c1",
                        "choices": [{"message": {"role": "assistant", "content": "ok"}, "finish_reason": "stop"}],
                    }
                ),
            )

    srv = ThreadingHTTPServer(("127.0.0.1", 0), FakeXAI)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}"
    try:
        bridge = GrokToolBridge(
            binary=binary,
            profile_base=tmp_path,
            allow_https=False,  # Strict offline sandbox: no external network!
            base_url=base,
            extra_env={"XAI_API_KEY": "probe-not-a-key"},
            max_seconds=25.0,
        )
        # Grok's streaming chat/completions parser may wait or finish; either way
        # we capture the exact POST /chat/completions tool list offline.
        try:
            await bridge.run_task(task_prompt="Reply with ok.")
        except SubscriptionError:
            pass
    finally:
        srv.shutdown()

    assert observed_chat_tools, "Expected at least one POST /chat/completions request from grok"
    for tool_list in observed_chat_tools:
        for forbidden in DISALLOWED_BUILTIN_TOOLS:
            assert forbidden not in tool_list
        assert tool_list == []
