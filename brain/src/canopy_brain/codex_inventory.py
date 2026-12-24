"""Inspect unsigned Codex offers in a disposable, loopback-only session."""

import asyncio
import hashlib
import json
from pathlib import Path

from .codex_profile import checked_binary
from .plan_proxy import PlanProxy
from .subscription import tools_unverified

# Sorted config/read (except the endpoint, checked separately) and the sorted
# experimentalFeature/list (name, enabled) pairs on the reviewed build. The
# latter reports unified_exec true despite the explicit false in config/read.
_CONFIG = "c826b529de7a735411f547314634297f438bbfcf9917f4220f9843b651d93638"
_FEATURES = "4044bd610b2d5b5216d8818d1f2ac8a9205940b1ce723c3af526fa4a74701836"
LIVE_ENDPOINT = "https://chatgpt.com/backend-api/codex"


def _digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


async def settings_match(client, cwd, endpoint, thread):
    config = dict((await client.request("config/read", {"cwd": cwd, "includeLayers": False}, timeout_s=5))["config"])
    if config.pop("openai_base_url", None) != endpoint or _digest(config) != _CONFIG:
        return False
    flags = await client.request("experimentalFeature/list", {"limit": 200, "threadId": thread}, timeout_s=5)
    if flags["nextCursor"] is not None or _digest(sorted((x["name"], x["enabled"]) for x in flags["data"])) != _FEATURES:
        return False
    plugins = await client.request("plugin/list", {
        "cwds": [cwd], "marketplaceKinds": ["local"], "forceRefetch": False,
    }, timeout_s=5)
    return plugins == {"marketplaces": [], "marketplaceLoadErrors": [], "featuredPluginIds": []}


# Pin the complete definition, including its parameter schema. Do not search
# descriptions for tool names. Only the reviewed wire structure is acceptable.
_INPUT_TOOL = "034bdea802f00bb2293408b897d28ff3e62ec4f0c48afbf92924b3ed902b8739"
_FIELDS = {
    "type", "model", "stream", "previous_response_id", "input", "tools", "tool_choice",
    "parallel_tool_calls", "reasoning", "store", "include", "prompt_cache_key", "generate",
    "text", "client_metadata",
}
_METADATA = {
    "session_id", "turn_id", "root_turn_id", "thread_id", "x-codex-window-id",
    "x-codex-ws-stream-request-start-ms", "x-codex-turn-metadata", "mcp_attribution",
    "x-codex-installation-id",
}
_KINDS = {
    "model.base_instructions", "generic.developer_instructions", "host_skills.instructions",
    "permissions.instructions", "collaboration_mode.instructions", "environments.environment_context", "user.text",
}


def _message(item):
    if (not isinstance(item, dict) or item.get("type") != "message"
            or item.keys() != {"type", "id", "role", "content", "internal_chat_message_metadata_passthrough"}
            or item["role"] not in ("developer", "user") or not isinstance(item["id"], str)):
        return False
    meta = item["internal_chat_message_metadata_passthrough"]
    content = item["content"]
    if (not isinstance(meta, dict) or meta.keys() - {"turn_id", "create_time", "content_item_kinds"}
            or not isinstance(content, list) or not content
            or not isinstance(meta.get("content_item_kinds"), list)
            or len(meta["content_item_kinds"]) != len(content)
            or not all(isinstance(k, str) and k in _KINDS for k in meta["content_item_kinds"])
            or any(isinstance(meta.get(key), (dict, list)) for key in ("turn_id", "create_time"))):
        return False
    return all(isinstance(c, dict) and c.keys() == {"type", "text"}
               and c["type"] == "input_text" and isinstance(c["text"], str) for c in content)


def verified_inventory(body):
    if (not isinstance(body, dict) or body.keys() - _FIELDS
            or body.get("type", "response.create") != "response.create"
            or body.get("tool_choice") != "auto" or _digest(body.get("tools")) != _INPUT_TOOL
            or not isinstance(body.get("input"), list) or not body["input"]
            or not all(_message(item) for item in body["input"])):
        return False
    for key in _FIELDS - {"input", "tools", "reasoning", "text", "include", "client_metadata"}:
        if isinstance(body.get(key), (dict, list)):
            return False
    for key, fields in (("reasoning", {"summary", "effort"}), ("text", {"verbosity"}),
                        ("client_metadata", _METADATA)):
        data = body.get(key, {})
        if not isinstance(data, dict) or data.keys() - fields or not all(isinstance(v, str) for v in data.values()):
            return False
    return (body.get("include") == ["reasoning.encrypted_content"]
            and body.get("client_metadata", {}).get("mcp_attribution") == '{"status":"none"}')


class _Loopback(PlanProxy):
    """Reuse port reservation and child teardown only. Never forward traffic."""

    def __init__(self, model):
        super().__init__()
        self.model = model
        self.seen = []
        self.done = asyncio.Event()
        self.failed = False

    def record(self, body, kind):
        if body.get("model") != self.model or not verified_inventory(body):
            raise ValueError
        if kind != "warmup" and "Canopy local inventory." not in json.dumps(body["input"]):
            raise ValueError
        self.seen.append(kind)

    async def _serve(self, reader, writer):
        try:
            header = await reader.readuntil(b"\r\n\r\n")
            line, *fields = header.split(b"\r\n")
            if line == b"GET /v1/responses HTTP/1.1":
                if not self.seen:
                    await self.websocket(header, reader, writer)
                    return
                status = b"426 Upgrade Required"
            elif line == b"POST /v1/responses HTTP/1.1":
                lengths = [int(f.split(b":", 1)[1]) for f in fields if f.lower().startswith(b"content-length:")]
                if len(lengths) != 1 or not 0 < lengths[0] <= 1048576:
                    raise ValueError
                self.record(json.loads(await reader.readexactly(lengths[0])), "http")
                status = b"400 Bad Request"
                self.done.set()
            else:
                # No CONNECT, catalog or other request is forwarded.
                status = b"403 Forbidden"
            writer.write(b"HTTP/1.1 " + status + b"\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
            await writer.drain()
        except Exception:
            self.failed = True
            self.done.set()

    async def websocket(self, header, reader, writer):
        from websockets.server import ServerProtocol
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
                if body.get("generate") is not False:
                    self.record(body, "ws")
                    return  # Close to exercise the HTTP fallback.
                self.record(body, "warmup")
                ws.send_text(b'{"type":"response.completed","response":{"id":"fixture","status":"completed","output":[]}}')
                writer.writelines(ws.data_to_send())
                await writer.drain()


async def check_local(binary, model):
    from . import subscription_codex as codex
    try:
        if not checked_binary(binary):
            raise ValueError
        async with asyncio.timeout(12), _Loopback(model) as listener:
            endpoint = f"http://127.0.0.1:{listener.port}/v1"

            async def spawn(path, env, cwd):
                (Path(env["CODEX_HOME"]) / "config.toml").write_text(f'openai_base_url = "{endpoint}"\n')
                return await codex.SubprocessCodexTransport.spawn(path, env, cwd, proxy=listener)

            async with codex.make_adapter(binary_path=binary, transport_factory=spawn) as adapter:
                client = await adapter._ensure_connected()
                cwd = adapter._workdir.name
                response = await client.request("thread/start", codex._planner_thread(
                    cwd, model, "Local check.", frozenset()), timeout_s=5)
                thread = response["thread"]["id"]
                if (response["model"] != model or not await settings_match(client, cwd, endpoint, thread)
                        or not await adapter._verify_thread_settings(client, thread, cwd, frozenset())):
                    raise ValueError
                await client.request("turn/start", codex._planner_turn(thread, model, [
                    {"type": "text", "text": "Canopy local inventory."},
                ]), timeout_s=5)
                await listener.done.wait()
                if listener.failed or listener.seen != ["warmup", "ws", "http"] or client.tool_event_seen:
                    raise ValueError
    except Exception:
        raise tools_unverified("codex-app-server") from None
