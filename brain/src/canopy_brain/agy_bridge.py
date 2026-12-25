"""Tool-provider bridge for unmodified Antigravity (agy 1.6.2) over ACP.

Unmodified agy runs its own agent loop for one task while Canopy provides
bounded MCP tools. Real HOME is preserved so macOS Keychain lookup works;
config/agents/MCP/settings are isolated via --gemini-dir and --app-data-dir.
Only oauth-personal is accepted in production (gemini-api-key and agent-platform
are rejected). Stop kills the entire process group.
"""
from __future__ import annotations

import asyncio
from collections.abc import Coroutine
from contextlib import suppress
from dataclasses import dataclass
import json
import os
from pathlib import Path
import signal
import sys
from typing import Any

from .agy_profile import (
    MCP_SERVER_NAME,
    ROUTE_ID,
    AntigravityProfile,
    checked_binary,
    sandbox_command,
)
from .subscription import SubscriptionError, tools_unverified
from .subscription_antigravity import classify_acp_error, resolve_agy_binary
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
ALLOWED_ACP_TOOL_PREFIX = f"mcp_{MCP_SERVER_NAME}_"
ALLOWED_ACP_TOOL_NAMES = frozenset(f"{ALLOWED_ACP_TOOL_PREFIX}{t}" for t in ALLOWED_TOOLS)
SUBSCRIPTION_AUTH_METHOD = "oauth-personal"
_RPC_LINE_LIMIT = 4 * 1024 * 1024


def _signal_group(proc: asyncio.subprocess.Process, sig: signal.Signals) -> None:
    # Every child starts its own session, so its pid is also its group id. The
    # group can outlive the leader, so never skip it because the leader exited.
    with suppress(ProcessLookupError, PermissionError):
        os.killpg(proc.pid, sig)


async def _terminate_and_reap(proc: asyncio.subprocess.Process, grace: float = 2.0) -> None:
    if proc.returncode is None:
        _signal_group(proc, signal.SIGTERM)
        with suppress(TimeoutError):
            await asyncio.wait_for(proc.wait(), timeout=grace)
    _signal_group(proc, signal.SIGKILL)
    with suppress(TimeoutError):
        await asyncio.wait_for(proc.wait(), timeout=2.0)


@dataclass
class TaskRunResult:
    summary: str
    asked_question: str | None
    audit: ToolProviderAudit
    stop_reason: str
    usage: dict[str, Any]


class AntigravityToolBridge:
    """Runs one task with unmodified agy ACP as agent and Canopy as MCP tool provider."""

    def __init__(
        self,
        *,
        binary: str | None = None,
        profile_base: Path | None = None,
        allow_https: bool = True,
        allow_agy_keyring: bool = True,
        cloud_code_endpoint: str | None = None,
        extra_env: dict[str, str] | None = None,
        extra_settings: dict[str, Any] | None = None,
        offline_test_auth: str | None = None,
        verify_binary: bool = True,
        max_steps: int = DEFAULT_MAX_STEPS,
        max_tool_calls: int = DEFAULT_MAX_TOOL_CALLS,
        max_seconds: float = DEFAULT_MAX_SECONDS,
    ) -> None:
        # The offline tests answer as a fake local Gemini with a placeholder key.
        # That path can never reach the network, so it can never reach an account.
        offline = not allow_https and (cloud_code_endpoint or "").startswith("http://127.0.0.1:")
        if (offline_test_auth or extra_env or extra_settings) and not offline:
            raise ValueError("Test settings require an offline local endpoint.")
        self._explicit_binary = binary
        self._profile_base = profile_base
        self._allow_https = allow_https
        self._allow_agy_keyring = allow_agy_keyring
        self._cloud_code_endpoint = cloud_code_endpoint
        self._extra_env = dict(extra_env or {})
        self._extra_settings = dict(extra_settings or {})
        self._offline_test_auth = offline_test_auth
        self._verify_binary = verify_binary
        self._max_steps = max_steps
        self._max_tool_calls = max_tool_calls
        self._max_seconds = max_seconds
        self._proc: asyncio.subprocess.Process | None = None
        self._stopped = False

    def stop(self) -> None:
        self._stopped = True
        if self._proc is not None:
            _signal_group(self._proc, signal.SIGTERM)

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
            raise SubscriptionError(
                "prompt_too_large",
                "Keep Antigravity task prompts short; Canopy does not replay long histories.",
            )

        binary = resolve_agy_binary(self._explicit_binary)
        if not binary:
            raise SubscriptionError("unavailable", "Antigravity CLI (`agy`) is not installed.")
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
            with AntigravityProfile(self._profile_base) as profile:
                profile.prepare(
                    mcp_url=mcp.url,
                    mcp_token=mcp.token,
                    extra_settings=self._extra_settings or None,
                )
                cmd = (
                    *sandbox_command(
                        binary,
                        profile.root,
                        profile.work_dir,
                        allow_https=self._allow_https,
                        allow_agy_keyring=self._allow_agy_keyring,
                        user_home=profile.real_home,
                    ),
                    *profile.acp_args(cloud_code_endpoint=self._cloud_code_endpoint),
                )
                env = profile.environment()
                env.update(self._extra_env)
                self._check_stopped()

                proc = await asyncio.create_subprocess_exec(
                    *cmd,
                    cwd=str(profile.work_dir),
                    env=env,
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.DEVNULL,
                    start_new_session=True,
                    limit=_RPC_LINE_LIMIT,
                )
                self._proc = proc
                try:
                    return await asyncio.wait_for(
                        self._drive_acp(proc, profile, mcp, prompt=prompt, model=model),
                        timeout=self._max_seconds,
                    )
                except SubscriptionError:
                    self._check_stopped()
                    raise
                except OSError:  # Includes TimeoutError and a pipe closed by Stop.
                    self._check_stopped()
                    raise SubscriptionError(
                        "timeout",
                        "Antigravity reached the task time limit and was stopped.",
                    ) from None
                finally:
                    mcp.stop()
                    await _terminate_and_reap(proc)
                    self._proc = None

    async def _drive_acp(
        self,
        proc: asyncio.subprocess.Process,
        profile: AntigravityProfile,
        mcp: ToolProviderMCPServer,
        *,
        prompt: str,
        model: str | None,
    ) -> TaskRunResult:
        assert proc.stdin is not None and proc.stdout is not None
        next_id = 0
        pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        chunks: list[str] = []
        violated = asyncio.Event()

        async def send_json(obj: dict[str, Any]) -> None:
            data = (json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8")
            proc.stdin.write(data)
            await proc.stdin.drain()

        async def request(method: str, params: dict[str, Any], timeout: float = 45.0) -> dict[str, Any]:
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
                code = err.get("code") if isinstance(err, dict) else None
                text = str(err.get("message") or "") if isinstance(err, dict) else str(err)
                raise classify_acp_error(code, text)
            result = msg.get("result")
            return result if isinstance(result, dict) else {}

        def abort() -> None:
            violated.set()
            mcp.stop()
            _signal_group(proc, signal.SIGKILL)
            fail_pending(tools_unverified(ROUTE_ID))

        def fail_pending(error: SubscriptionError) -> None:
            for fut in pending.values():
                if not fut.done():
                    fut.set_exception(error)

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

                # Permission, file, terminal and every other host request ends the task.
                if "method" in msg and "id" in msg:
                    abort()
                    return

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
                        name = update.get("name")
                        # Updates may omit the name; the call that starts one may not.
                        if name not in ALLOWED_ACP_TOOL_NAMES and (name or kind == "tool_call"):
                            abort()
                            return
                    elif kind == "agent_message_chunk":
                        content = update.get("content")
                        if isinstance(content, dict) and content.get("type") in {None, "text"}:
                            text = content.get("text")
                            if isinstance(text, str) and text:
                                chunks.append(text)

            fail_pending(SubscriptionError("unavailable", "Antigravity closed unexpectedly."))

        read_task = asyncio.create_task(reader())
        try:
            init_res = await request(
                "initialize",
                {
                    "protocolVersion": 1,
                    "clientCapabilities": {
                        "fs": {"readTextFile": False, "writeTextFile": False},
                        "terminal": False,
                    },
                    "clientInfo": {"name": "Canopy", "version": "1.0"},
                },
                timeout=30.0,
            )
            auth_methods = {
                str(a.get("id") or "").strip()
                for a in (init_res.get("authMethods") or [])
                if isinstance(a, dict)
            }
            wanted = self._offline_test_auth or SUBSCRIPTION_AUTH_METHOD
            if wanted not in auth_methods:
                raise SubscriptionError("auth_required", "Antigravity did not offer Google sign-in.")
            if self._offline_test_auth:
                await request("authenticate", {"methodId": wanted}, timeout=20.0)

            new_res = await request(
                "session/new",
                {"cwd": str(profile.work_dir), "mcpServers": []},
                timeout=30.0,
            )
            session_id = str(new_res.get("sessionId") or "")
            if not session_id:
                raise SubscriptionError("unavailable", "Antigravity did not return a session ID.")

            if model:
                await request(
                    "session/set_model",
                    {"sessionId": session_id, "modelId": model},
                    timeout=15.0,
                )

            self._check_stopped()
            prompt_res = await request(
                "session/prompt",
                {
                    "sessionId": session_id,
                    "prompt": [{"type": "text", "text": prompt}],
                },
                timeout=self._max_seconds,
            )
            self._check_stopped()
            if violated.is_set():
                raise tools_unverified(ROUTE_ID)
            summary = mcp.audit.finished_summary or "".join(chunks).strip()
            return TaskRunResult(
                summary=summary,
                asked_question=mcp.audit.asked_question,
                audit=mcp.audit,
                stop_reason=str(prompt_res.get("stopReason") or ""),
                usage=prompt_res.get("usage") if isinstance(prompt_res.get("usage"), dict) else {},
            )
        finally:
            read_task.cancel()
            with suppress(asyncio.CancelledError):
                await read_task


async def run_isolated_login(
    *,
    binary: str | None = None,
    profile_base: Path | None = None,
    no_browser: bool = False,
    timeout: float = 300.0,
) -> int:
    """Phase A: agy's own sign-in with the real HOME. `agy login` accepts no isolation flags."""
    resolved = resolve_agy_binary(binary)
    if not resolved:
        raise SubscriptionError("unavailable", "Antigravity CLI (`agy`) is not installed.")
    with AntigravityProfile(profile_base) as profile:
        profile.prepare()
        env = profile.environment()
        argv = [resolved, "login", *(["--no-browser"] if no_browser else [])]
        proc = await asyncio.create_subprocess_exec(
            *argv,
            cwd=str(profile.work_dir),
            env=env,
            start_new_session=True,
        )
        try:
            return await asyncio.wait_for(proc.wait(), timeout=timeout)
        except (TimeoutError, asyncio.CancelledError):
            await _terminate_and_reap(proc)
            raise


def run_disconnect(*, profile_base: Path | None = None) -> None:
    """Safe Disconnect: remove Canopy's Antigravity folder contents without calling agy logout."""
    with AntigravityProfile(profile_base) as profile:
        profile.wipe()


async def run_sign_out(
    *,
    binary: str | None = None,
    profile_base: Path | None = None,
    timeout: float = 30.0,
) -> int:
    """Explicit Sign Out: run agy logout (shared macOS Keychain) and wipe Canopy/Antigravity/."""
    resolved = resolve_agy_binary(binary)
    if not resolved:
        raise SubscriptionError("unavailable", "Antigravity CLI (`agy`) is not installed.")
    with AntigravityProfile(profile_base) as profile:
        env = profile.environment()
        proc = await asyncio.create_subprocess_exec(
            resolved,
            "logout",
            cwd=str(profile.root),
            env=env,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.DEVNULL,
            start_new_session=True,
        )
        try:
            rc = await asyncio.wait_for(proc.wait(), timeout=timeout)
        except (TimeoutError, asyncio.CancelledError):
            await _terminate_and_reap(proc)
            raise
        profile.wipe()
        return rc


async def _cancel_on_sigterm(job: Coroutine[Any, Any, int]) -> int:
    """Settings stops this helper with SIGTERM. Cancel first, so agy is stopped too."""
    task = asyncio.create_task(job)
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, task.cancel)
    return await task


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    action = args[0] if args else "status"
    try:
        if action == "login":
            rc = asyncio.run(_cancel_on_sigterm(run_isolated_login()))
            print(json.dumps({"ok": rc == 0, "code": "signed_in" if rc == 0 else "auth_required"}))
            return 0 if rc == 0 else 1
        if action == "disconnect":
            run_disconnect()
            print(json.dumps({"ok": True, "code": "disconnected"}))
            return 0
        if action == "logout":
            rc = asyncio.run(_cancel_on_sigterm(run_sign_out()))
            print(json.dumps({"ok": rc == 0, "code": "signed_out" if rc == 0 else "unavailable"}))
            return 0 if rc == 0 else 1
        print(json.dumps({"ok": False, "code": "unsupported"}))
        return 2
    except SubscriptionError as exc:
        print(json.dumps({"ok": False, "code": exc.code, "detail": exc.detail}))
        return 1
    except (OSError, asyncio.CancelledError):  # OSError includes TimeoutError.
        print(json.dumps({"ok": False, "code": "unavailable"}))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
