"""Tool-provider bridge for unmodified Antigravity (agy 1.6.2) over ACP.

Unmodified agy runs its own agent loop for one task while Canopy provides
bounded MCP tools. Real HOME is preserved so macOS Keychain lookup works;
config/agents/MCP/settings are isolated via --gemini-dir and --app-data-dir.
Only oauth-personal is accepted in production (gemini-api-key and agent-platform
are rejected). Stop kills the entire process group.
"""
from __future__ import annotations

import asyncio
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
ALLOWED_SUBSCRIPTION_AUTH_METHODS = frozenset({"oauth-personal"})
REJECTED_AUTH_METHODS = frozenset({"gemini-api-key", "agent-platform"})


def _kill_process_group(proc: asyncio.subprocess.Process) -> None:
    if proc.returncode is not None:
        return
    try:
        pgid = os.getpgid(proc.pid)
        os.killpg(pgid, signal.SIGTERM)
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
        pgid = os.getpgid(proc.pid)
        os.killpg(pgid, signal.SIGKILL)
    except OSError:
        with suppress(ProcessLookupError):
            proc.kill()
    with suppress(Exception):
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
        auth_method: str | None = None,
        allow_test_auth_method: bool = False,
        verify_binary: bool = True,
        max_steps: int = DEFAULT_MAX_STEPS,
        max_tool_calls: int = DEFAULT_MAX_TOOL_CALLS,
        max_seconds: float = DEFAULT_MAX_SECONDS,
    ) -> None:
        if auth_method in REJECTED_AUTH_METHODS and not allow_test_auth_method:
            raise SubscriptionError(
                "auth_required",
                "Antigravity subscription mode accepts Google Account sign-in (oauth-personal) only.",
            )
        self._explicit_binary = binary
        self._profile_base = profile_base
        self._allow_https = allow_https
        self._allow_agy_keyring = allow_agy_keyring
        self._cloud_code_endpoint = cloud_code_endpoint
        self._extra_env = dict(extra_env or {})
        self._extra_settings = dict(extra_settings or {})
        self._auth_method = auth_method
        self._allow_test_auth_method = allow_test_auth_method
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
        violation: list[str] = []
        session_id_box: list[str] = []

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

                if "method" in msg and "id" in msg:
                    rid = msg["id"]
                    method = str(msg.get("method") or "")
                    if method == "session/request_permission":
                        params = msg.get("params") or {}
                        options = params.get("options") if isinstance(params, dict) else None
                        reject_id = None
                        if isinstance(options, list):
                            for opt in options:
                                if isinstance(opt, dict) and str(opt.get("kind") or "").startswith("reject"):
                                    reject_id = opt.get("optionId")
                                    break
                        outcome = (
                            {"outcome": "selected", "optionId": reject_id}
                            if reject_id
                            else {"outcome": "cancelled"}
                        )
                        await send_json({"jsonrpc": "2.0", "id": rid, "result": {"outcome": outcome}})
                    else:
                        await send_json(
                            {
                                "jsonrpc": "2.0",
                                "id": rid,
                                "error": {
                                    "code": -32601,
                                    "message": "Host capabilities are disabled.",
                                },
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
                        if tool_name and tool_name not in ALLOWED_ACP_TOOL_NAMES:
                            violation.append(tool_name)
                            if session_id_box:
                                with suppress(Exception):
                                    await send_json(
                                        {
                                            "jsonrpc": "2.0",
                                            "method": "session/cancel",
                                            "params": {"sessionId": session_id_box[0]},
                                        }
                                    )
                    elif kind == "agent_message_chunk":
                        content = update.get("content")
                        if isinstance(content, dict) and content.get("type") in {None, "text"}:
                            text = content.get("text")
                            if isinstance(text, str) and text:
                                chunks.append(text)

            for fut in list(pending.values()):
                if not fut.done():
                    fut.set_exception(SubscriptionError("unavailable", "Antigravity closed unexpectedly."))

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
            if not self._allow_test_auth_method:
                if auth_methods and not (auth_methods & ALLOWED_SUBSCRIPTION_AUTH_METHODS):
                    raise SubscriptionError(
                        "auth_required",
                        "Antigravity did not offer Google Account sign-in (oauth-personal).",
                    )
            elif self._auth_method and self._auth_method in auth_methods:
                await request("authenticate", {"methodId": self._auth_method}, timeout=20.0)

            new_res = await request(
                "session/new",
                {"cwd": str(profile.work_dir), "mcpServers": []},
                timeout=30.0,
            )
            session_id = str(new_res.get("sessionId") or "")
            if not session_id:
                raise SubscriptionError("unavailable", "Antigravity did not return a session ID.")
            session_id_box.append(session_id)

            if model:
                await request(
                    "session/set_model",
                    {"sessionId": session_id, "modelId": model},
                    timeout=15.0,
                )

            prompt_res = await request(
                "session/prompt",
                {
                    "sessionId": session_id,
                    "prompt": [{"type": "text", "text": prompt}],
                },
                timeout=self._max_seconds,
            )
            if self._stopped:
                raise SubscriptionError("stopped", "Task stopped.")
            if violation:
                raise SubscriptionError(
                    "tools_unverified",
                    f"Antigravity attempted an unexpected tool ({violation[0]}). Stopped.",
                )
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
    """Phase A: Start agy's own sign-in with real HOME preserved (never overrides HOME)."""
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
    """Safe Disconnect: wipe Canopy/Antigravity/{gemini,app-data} via O_NOFOLLOW without calling agy logout."""
    with AntigravityProfile(profile_base) as profile:
        profile.disconnect()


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
        profile.disconnect()
        return rc


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    action = args[0] if args else "status"
    try:
        if action == "login":
            rc = asyncio.run(run_isolated_login())
            print(json.dumps({"ok": rc == 0, "code": "signed_in" if rc == 0 else "auth_required"}))
            return 0 if rc == 0 else 1
        if action == "disconnect":
            run_disconnect()
            print(json.dumps({"ok": True, "code": "disconnected"}))
            return 0
        if action == "logout":
            rc = asyncio.run(run_sign_out())
            print(json.dumps({"ok": rc == 0, "code": "signed_out" if rc == 0 else "unavailable"}))
            return 0 if rc == 0 else 1
        print(json.dumps({"ok": False, "code": "unsupported"}))
        return 2
    except SubscriptionError as exc:
        print(json.dumps({"ok": False, "code": exc.code, "detail": exc.detail}))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
