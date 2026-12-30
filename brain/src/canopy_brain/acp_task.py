"""Runs one task in an unmodified vendor CLI over ACP, with Canopy's tools as its only tools.

The CLI runs its own agent loop. Canopy offers four bounded MCP tools and ends the
task on any other tool, permission, file, terminal or host request.
"""
from __future__ import annotations

import asyncio
import json
import signal
from abc import ABC, abstractmethod
from collections.abc import Mapping
from contextlib import suppress
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

from .egress.policy import EgressViolation
from .plan_profile import LockedProfile, signal_group, stop_group, within
from .subscription import SubscriptionError, tools_unverified
from .tool_provider_mcp import (
    DEFAULT_MAX_STEPS,
    DEFAULT_MAX_TOOL_CALLS,
    ToolCallback,
    ToolProviderAudit,
    ToolProviderMCPServer,
)

MAX_PROMPT_CHARS = 8_000
DEFAULT_MAX_SECONDS = 120.0
_RPC_LINE_LIMIT = 4 * 1024 * 1024


@dataclass
class TaskRunResult:
    summary: str
    asked_question: str | None
    audit: ToolProviderAudit
    stop_reason: str
    usage: dict[str, Any] = field(default_factory=dict)


class AcpTaskBridge(ABC):
    route_id: str
    name: str
    tool_names: frozenset[str]
    proposal_only = False

    def __init__(
        self,
        *,
        binary: str | None = None,
        profile_base: Path | None = None,
        offline_endpoint: str | None = None,
        extra_env: Mapping[str, str] | None = None,
        verify_binary: bool = True,
        max_steps: int = DEFAULT_MAX_STEPS,
        max_tool_calls: int = DEFAULT_MAX_TOOL_CALLS,
        max_seconds: float = DEFAULT_MAX_SECONDS,
    ) -> None:
        """``offline_endpoint`` is for tests: a local fake provider, with all other network off."""
        if offline_endpoint is not None and not offline_endpoint.startswith("http://127.0.0.1:"):
            raise ValueError("An offline endpoint must be on this Mac.")
        if extra_env and offline_endpoint is None:
            raise ValueError("Extra environment is only for offline tests.")
        self._binary = binary
        self._profile_base = profile_base
        self._offline_endpoint = offline_endpoint
        self._extra_env = dict(extra_env or {})
        self._verify_binary = verify_binary
        self._max_steps = max_steps
        self._max_tool_calls = max_tool_calls
        self._max_seconds = max_seconds
        self._proc: asyncio.subprocess.Process | None = None
        self._stopped = False
        self._prompted = False

    @abstractmethod
    def resolve(self, binary: str | None) -> str | None: ...

    @abstractmethod
    def checked(self, binary: str) -> bool: ...

    @abstractmethod
    async def open_profile(self) -> LockedProfile: ...

    @abstractmethod
    def command(self, binary: str, profile: Any, mcp: ToolProviderMCPServer, ports: list[int]) -> tuple[str, ...]:
        """Prepare the profile and return the sandboxed command."""

    @abstractmethod
    def auth_method(self, offered: set[str]) -> str | None:
        """Choose the sign-in to use, None to rely on the CLI's own, or raise ``auth_required``."""

    @abstractmethod
    def classify(self, code: int | None, message: str) -> SubscriptionError: ...

    def mcp_servers(self, mcp: ToolProviderMCPServer) -> list[dict[str, Any]]:
        return []

    def stop(self) -> None:
        self._stopped = True
        if self._proc is not None:
            signal_group(self._proc, signal.SIGKILL)

    def _check_stopped(self) -> None:
        if self._stopped:
            raise SubscriptionError("stopped", "Task stopped.")

    async def run_task(
        self,
        *,
        task_prompt: str,
        model: str | None = None,
        on_read_window: ToolCallback | None = None,
        on_propose_action: ToolCallback | None = None,
        on_ask_user: ToolCallback | None = None,
        on_finish: ToolCallback | None = None,
    ) -> TaskRunResult:
        prompt = task_prompt.strip()
        if not prompt:
            raise SubscriptionError("invalid_request", "Task prompt cannot be empty.")
        if len(prompt) > MAX_PROMPT_CHARS:
            raise SubscriptionError("prompt_too_large", f"This request is too long for {self.name}.")
        binary = self.resolve(self._binary)
        if not binary:
            raise SubscriptionError("unavailable", f"{self.name} is not installed.")
        if self._verify_binary and not await asyncio.to_thread(self.checked, binary):
            raise tools_unverified(self.route_id)

        async with ToolProviderMCPServer(
            proposal_only=self.proposal_only, on_read_window=on_read_window, on_propose_action=on_propose_action,
            on_ask_user=on_ask_user, on_finish=on_finish,
            max_tool_calls=self._max_tool_calls, max_steps=self._max_steps,
        ) as mcp:
            with await self.open_profile() as profile:
                ports = [urlsplit(url).port for url in (mcp.url, self._offline_endpoint) if url]
                command = self.command(binary, profile, mcp, ports)
                self._check_stopped()
                launch = asyncio.create_task(asyncio.create_subprocess_exec(
                    *command, cwd=profile.work_dir, env={**profile.environment(), **self._extra_env},
                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.DEVNULL, start_new_session=True, limit=_RPC_LINE_LIMIT,
                ))
                try:
                    proc = await asyncio.shield(launch)
                except asyncio.CancelledError:
                    # The child may already be running in its own group; wait so we kill the whole group.
                    while not launch.done():
                        with suppress(asyncio.CancelledError):
                            await asyncio.wait({launch})
                    if not launch.cancelled() and launch.exception() is None:
                        await stop_group(launch.result(), now=True)
                    raise
                self._proc = proc
                kill_now = self._prompted = False
                try:
                    async with asyncio.timeout(self._max_seconds):
                        return await self._drive(proc, profile, mcp, prompt, model)
                except asyncio.CancelledError:
                    kill_now = True
                    raise
                except (SubscriptionError, EgressViolation):
                    self._check_stopped()
                    raise
                except TimeoutError:
                    kill_now = True
                    self._check_stopped()
                    raise SubscriptionError("timeout", f"{self.name} took too long and was stopped.") from None
                except (OSError, ValueError):  # Closed pipe, or a line over the limit.
                    self._check_stopped()
                    raise SubscriptionError("unavailable", f"{self.name} closed unexpectedly.") from None
                finally:
                    mcp.stop()
                    # Once prompted, nothing watches for tool calls after this, and more time could
                    # mean another paid request.
                    await stop_group(proc, now=kill_now or self._stopped or self._prompted)
                    self._proc = None

    async def _drive(
        self, proc: asyncio.subprocess.Process, profile: LockedProfile, mcp: ToolProviderMCPServer,
        prompt: str, model: str | None,
    ) -> TaskRunResult:
        assert proc.stdin is not None and proc.stdout is not None
        pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        chunks: list[str] = []
        failure: list[SubscriptionError] = []

        def fail(error: SubscriptionError) -> None:
            failure.append(error)
            for future in pending.values():
                if not future.done():
                    future.set_exception(error)

        async def request(method: str, params: dict[str, Any], timeout: float = 45.0) -> dict[str, Any]:
            if failure:
                raise failure[0]
            number = len(sent) + 1
            sent.append(method)
            future = pending[number] = asyncio.get_running_loop().create_future()
            try:
                line = json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": params})
                proc.stdin.write(line.encode() + b"\n")
                await proc.stdin.drain()
                message = await within(timeout, future)
            finally:
                pending.pop(number, None)
            error = message.get("error")
            if error is not None:
                error = error if isinstance(error, dict) else {}
                raise self.classify(error.get("code"), str(error.get("message") or ""))
            result = message.get("result")
            return result if isinstance(result, dict) else {}

        def forbidden(message: dict[str, Any]) -> bool:
            if "method" in message and "id" in message:
                return True  # Permission, file, terminal and every other host request.
            update = _update(message)
            kind = update.get("sessionUpdate")
            tool = update.get("name")
            # A progress update may omit the name. The call that starts one may not.
            return kind in {"tool_call", "tool_call_update"} and tool not in self.tool_names and (
                bool(tool) or kind == "tool_call")

        async def read() -> None:
            try:
                while line := await proc.stdout.readline():
                    try:
                        message = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(message, dict):
                        continue
                    if forbidden(message):
                        mcp.stop()
                        signal_group(proc, signal.SIGKILL)
                        return fail(tools_unverified(self.route_id))
                    future = pending.get(message.get("id")) if "id" in message else None
                    if future is not None:
                        if not future.done():
                            future.set_result(message)
                        continue
                    update = _update(message)
                    content = update.get("content")
                    if update.get("sessionUpdate") == "agent_message_chunk" and isinstance(content, dict):
                        if isinstance(content.get("text"), str):
                            chunks.append(content["text"])
            except (OSError, ValueError):
                pass
            fail(SubscriptionError("unavailable", f"{self.name} closed unexpectedly."))

        sent: list[str] = []
        reader = asyncio.create_task(read())
        try:
            hello = await request("initialize", {
                "protocolVersion": 1,
                "clientCapabilities": {"fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False},
                "clientInfo": {"name": "Canopy", "version": "1.0"},
            })
            method = self.auth_method(auth_method_ids(hello))
            if method is not None:
                await request("authenticate", {"methodId": method, "_meta": {"headless": True}})
            session = (await request(
                "session/new", {"cwd": str(profile.work_dir), "mcpServers": self.mcp_servers(mcp)},
            )).get("sessionId")
            if not isinstance(session, str) or not session:
                raise SubscriptionError("unavailable", f"{self.name} did not start a session.")
            if model:
                await request("session/set_model", {"sessionId": session, "modelId": model})
            self._check_stopped()  # Last chance before anything about the task is sent.
            self._prompted = True
            reply = await request(
                "session/prompt", {"sessionId": session, "prompt": [{"type": "text", "text": prompt}]},
                timeout=self._max_seconds,
            )
            self._check_stopped()
            if failure:
                raise failure[0]
            usage = reply.get("usage")
            return TaskRunResult(
                summary=mcp.audit.finished_summary or "".join(chunks).strip(),
                asked_question=mcp.audit.asked_question, audit=mcp.audit,
                stop_reason=str(reply.get("stopReason") or ""), usage=usage if isinstance(usage, dict) else {},
            )
        finally:
            reader.cancel()
            await asyncio.wait({reader})  # Unlike awaiting it, this never hides a Stop.


def auth_method_ids(hello: Mapping[str, Any]) -> set[str]:
    methods = hello.get("authMethods")
    return {
        str(entry.get("id") or "").strip() for entry in (methods if isinstance(methods, list) else [])
        if isinstance(entry, dict)
    } - {""}


def _update(message: dict[str, Any]) -> dict[str, Any]:
    params = message.get("params") if message.get("method") == "session/update" else None
    update = params.get("update") if isinstance(params, dict) else None
    return update if isinstance(update, dict) else {}
