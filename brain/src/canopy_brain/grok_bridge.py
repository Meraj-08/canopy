"""Tool-provider bridge for unmodified Grok CLI (grok 1.0.116) over ACP stdio."""
from __future__ import annotations

import asyncio
from contextlib import suppress
from dataclasses import dataclass
import json
import os
from pathlib import Path
import signal
from typing import Any

from .grok_profile import ROUTE_ID, GrokProfile, checked_binary, sandbox_command
from .subscription import SubscriptionError, tools_unverified
from .subscription_grok import resolve_grok_binary
from .tool_provider_mcp import (
    ALLOWED_TOOLS,
    DEFAULT_MAX_STEPS,
    DEFAULT_MAX_TOOL_CALLS,
    ToolCallback,
    ToolProviderAudit,
    ToolProviderMCPServer,
)

MAX_PROMPT_CHARS = 8_000
DEFAULT_MAX_SECONDS = 120.0
ALLOWED_GROK_MCP_NAMES = frozenset(ALLOWED_TOOLS) | frozenset(f"mcp__canopy__{t}" for t in ALLOWED_TOOLS)


def _kill_process_group(proc: asyncio.subprocess.Process) -> None:
    if proc.returncode is not None:
        return
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
    except OSError:
        with suppress(ProcessLookupError):
            proc.terminate()


async def _terminate_and_reap(proc: asyncio.subprocess.Process, grace: float = 2.0) -> None:
    if proc.returncode is not None:
        return
    _kill_process_group(proc)
    try:
        await asyncio.wait_for(proc.wait(), timeout=grace)
        return
    except TimeoutError:
        pass
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except OSError:
        with suppress(ProcessLookupError):
            proc.kill()
    with suppress(Exception):
        await asyncio.wait_for(proc.wait(), timeout=2.0)


@dataclass
class GrokTaskRunResult:
    summary: str
    asked_question: str | None
    audit: ToolProviderAudit
    stop_reason: str


class GrokToolBridge:
    """Runs one task with unmodified grok agent stdio and Canopy as MCP tool provider."""

    def __init__(
        self,
        *,
        binary: str | None = None,
        profile_base: Path | None = None,
        allow_https: bool = True,
        base_url: str | None = None,
        extra_env: dict[str, str] | None = None,
        verify_binary: bool = True,
        max_steps: int = DEFAULT_MAX_STEPS,
        max_tool_calls: int = DEFAULT_MAX_TOOL_CALLS,
        max_seconds: float = DEFAULT_MAX_SECONDS,
    ) -> None:
        self._explicit_binary = binary
        self._profile_base = profile_base
        self._allow_https = allow_https
        self._base_url = base_url
        self._extra_env = dict(extra_env or {})
        self._verify_binary = verify_binary
        self._max_steps = max_steps
        self._max_tool_calls = max_tool_calls
        self._max_seconds = max_seconds
        self._proc: asyncio.subprocess.Process | None = None
        self._stopped = False

    def stop(self) -> None:
        self._stopped = True
        if self._proc is not None:
            _kill_process_group(self._proc)

    async def run_task(
        self,
        *,
        task_prompt: str,
        model: str | None = None,
        on_read_window: ToolCallback | None = None,
        on_propose_action: ToolCallback | None = None,
        on_ask_user: ToolCallback | None = None,
        on_finish: ToolCallback | None = None,
    ) -> GrokTaskRunResult:
        prompt = task_prompt.strip()
        if not prompt:
            raise SubscriptionError("invalid_request", "Task prompt cannot be empty.")
        if len(prompt) > MAX_PROMPT_CHARS:
            raise SubscriptionError(
                "prompt_too_large",
                "Keep Grok task prompts short; Canopy does not replay long histories.",
            )

        binary = resolve_grok_binary(self._explicit_binary)
        if not binary:
            raise SubscriptionError("unavailable", "Grok CLI (`grok`) is not installed.")
        if self._verify_binary and not checked_binary(binary):
            raise tools_unverified(ROUTE_ID)

        async with ToolProviderMCPServer(
            on_read_window=on_read_window,
            on_propose_action=on_propose_action,
            on_ask_user=on_ask_user,
            on_finish=on_finish,
            max_tool_calls=self._max_tool_calls,
            max_steps=self._max_steps,
        ) as mcp:
            with GrokProfile(self._profile_base) as profile:
                profile.prepare()
                cmd = (
                    *sandbox_command(
                        binary,
                        profile.root,
                        profile.work_dir,
                        allow_https=self._allow_https,
                    ),
                    *profile.acp_args(base_url=self._base_url),
                )
                env = profile.environment()
                env.update(self._extra_env)

                proc = await asyncio.create_subprocess_exec(
                    *cmd,
                    cwd=str(profile.work_dir),
                    env=env,
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.PIPE,
                    start_new_session=True,
                )
                self._proc = proc
                try:
                    return await asyncio.wait_for(
                        self._drive_acp(proc, profile, mcp, prompt=prompt, model=model),
                        timeout=self._max_seconds,
                    )
                except TimeoutError:
                    mcp.stop()
                    raise SubscriptionError(
                        "timeout",
                        "Grok reached the task time limit and was stopped.",
                    ) from None
                finally:
                    mcp.stop()
                    await _terminate_and_reap(proc)
                    self._proc = None

    async def _drive_acp(
        self,
        proc: asyncio.subprocess.Process,
        profile: GrokProfile,
        mcp: ToolProviderMCPServer,
        *,
        prompt: str,
        model: str | None,
    ) -> GrokTaskRunResult:
        assert proc.stdin is not None and proc.stdout is not None
        next_id = 0
        pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        chunks: list[str] = []
        violation: list[str] = []

        async def send_json(obj: dict[str, Any]) -> None:
            proc.stdin.write((json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8"))
            await proc.stdin.drain()

        async def request(method: str, params: dict[str, Any], timeout: float = 30.0) -> dict[str, Any]:
            nonlocal next_id
            next_id += 1
            rid = next_id
            fut: asyncio.Future[dict[str, Any]] = asyncio.get_running_loop().create_future()
            pending[rid] = fut
            await send_json({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
            try:
                msg = await asyncio.wait_for(fut, timeout=timeout)
            finally:
                pending.pop(rid, None)
            if "error" in msg:
                err = msg["error"]
                text = str(err.get("message") or "") if isinstance(err, dict) else str(err)
                raise SubscriptionError("inference_failed", text or "Grok request failed.")
            result = msg.get("result")
            return result if isinstance(result, dict) else {}

        async def reader() -> None:
            while True:
                line = await proc.stdout.readline()
                if not line:
                    break
                try:
                    msg = json.loads(line.decode("utf-8", "replace"))
                except json.JSONDecodeError:
                    continue
                if not isinstance(msg, dict):
                    continue

                # Refuse every host capability and permission request from Grok.
                if "method" in msg and "id" in msg:
                    rid = msg["id"]
                    if msg.get("method") == "session/request_permission":
                        await send_json(
                            {"jsonrpc": "2.0", "id": rid, "result": {"outcome": {"outcome": "cancelled"}}}
                        )
                    else:
                        await send_json(
                            {
                                "jsonrpc": "2.0",
                                "id": rid,
                                "error": {"code": -32601, "message": "Host capabilities are disabled."},
                            }
                        )
                    continue

                if "id" in msg and msg["id"] in pending:
                    fut = pending[msg["id"]]
                    if not fut.done():
                        fut.set_result(msg)
                    continue

                if msg.get("method") == "session/update":
                    params = msg.get("params") or {}
                    update = params.get("update") if isinstance(params, dict) else None
                    if not isinstance(update, dict):
                        continue
                    kind = str(update.get("sessionUpdate") or "")
                    if kind in {"tool_call", "tool_call_update"}:
                        tool_name = str(update.get("name") or "")
                        if tool_name and tool_name not in ALLOWED_GROK_MCP_NAMES:
                            violation.append(tool_name)
                    elif kind == "agent_message_chunk":
                        content = update.get("content")
                        if isinstance(content, dict) and content.get("type") in {None, "text"}:
                            text = content.get("text")
                            if isinstance(text, str) and text:
                                chunks.append(text)

            for fut in list(pending.values()):
                if not fut.done():
                    fut.set_exception(SubscriptionError("unavailable", "Grok closed unexpectedly."))

        read_task = asyncio.create_task(reader())
        try:
            await request(
                "initialize",
                {
                    "protocolVersion": 1,
                    "clientCapabilities": {
                        "fs": {"readTextFile": False, "writeTextFile": False},
                        "terminal": False,
                    },
                    "clientInfo": {"name": "Canopy", "version": "1.0"},
                },
            )
            new_res = await request(
                "session/new",
                {
                    "cwd": str(profile.work_dir),
                    "mcpServers": [
                        {
                            "type": "http",
                            "name": "canopy",
                            "url": mcp.url,
                            "headers": [{"name": "Authorization", "value": f"Bearer {mcp.token}"}],
                        }
                    ],
                },
            )
            session_id = str(new_res.get("sessionId") or "")
            if not session_id:
                raise SubscriptionError("unavailable", "Grok did not return a session ID.")
            if model:
                await request("session/set_model", {"sessionId": session_id, "modelId": model})
            prompt_res = await request(
                "session/prompt",
                {"sessionId": session_id, "prompt": [{"type": "text", "text": prompt}]},
                timeout=self._max_seconds,
            )
            if self._stopped:
                raise SubscriptionError("stopped", "Task stopped.")
            if violation:
                raise SubscriptionError(
                    "tools_unverified",
                    f"Grok attempted an unexpected tool ({violation[0]}). Stopped.",
                )
            summary = mcp.audit.finished_summary or "".join(chunks).strip()
            return GrokTaskRunResult(
                summary=summary,
                asked_question=mcp.audit.asked_question,
                audit=mcp.audit,
                stop_reason=str(prompt_res.get("stopReason") or ""),
            )
        finally:
            read_task.cancel()
            with suppress(asyncio.CancelledError):
                await read_task
