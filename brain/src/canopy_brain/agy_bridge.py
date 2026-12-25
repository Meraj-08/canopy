"""Runs one Canopy task in the user's unmodified Antigravity CLI (agy 1.6.2), and its sign-in.

Sign-in, Disconnect and Sign out run agy's own commands. Canopy never sees the
Google sign-in, which agy shares through the Keychain with the Antigravity app and IDE.
"""
from __future__ import annotations

import asyncio
import json
import signal
import sys
from collections.abc import Coroutine
from pathlib import Path
from typing import Any

from .acp_task import MAX_PROMPT_CHARS, AcpTaskBridge, TaskRunResult
from .agy_profile import MCP_SERVER_NAME, ROUTE_ID, AntigravityProfile, checked_binary, sandbox_command
from .plan_profile import stop_group
from .subscription import SubscriptionError
from .subscription_antigravity import AUTH_METHOD, classify_acp_error, resolve_agy_binary
from .tool_provider_mcp import ALLOWED_TOOLS, ToolProviderMCPServer

__all__ = ["MAX_PROMPT_CHARS", "AntigravityToolBridge", "TaskRunResult", "run_disconnect", "run_isolated_login", "run_sign_out"]


class AntigravityToolBridge(AcpTaskBridge):
    route_id = ROUTE_ID
    name = "Antigravity"
    tool_names = frozenset(f"mcp_{MCP_SERVER_NAME}_{tool}" for tool in ALLOWED_TOOLS)

    def resolve(self, binary: str | None) -> str | None:
        return resolve_agy_binary(binary)

    def checked(self, binary: str) -> bool:
        return checked_binary(binary)

    async def open_profile(self) -> AntigravityProfile:
        return await AntigravityProfile.acquire(self._profile_base)

    def command(
        self, binary: str, profile: AntigravityProfile, mcp: ToolProviderMCPServer, ports: list[int],
    ) -> tuple[str, ...]:
        offline = self._offline_endpoint is not None
        profile.prepare(mcp_url=mcp.url, mcp_token=mcp.token,
                        extra_settings={"modelProvider": "gemini"} if offline else None)
        return (*sandbox_command(binary, profile, allow_https=not offline, allow_agy_keyring=not offline,
                                 loopback_ports=ports),
                *profile.acp_args(cloud_code_endpoint=self._offline_endpoint))

    def auth_method(self, offered: set[str]) -> str | None:
        if self._offline_endpoint is not None:
            return "gemini-api-key"  # A placeholder key for the fake local provider.
        if AUTH_METHOD not in offered:
            raise SubscriptionError("auth_required", "Antigravity did not offer Google sign-in.")
        # Never call authenticate here: signed out, it would open a browser. The saved
        # Google sign-in is agy's default, and the profile and environment hold no key.
        return None

    def classify(self, code: int | None, message: str) -> SubscriptionError:
        return classify_acp_error(code, message)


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
    with await AntigravityProfile.acquire(profile_base) as profile:
        profile.prepare()
        env = profile.environment()
        argv = [resolved, "login", *(["--no-browser"] if no_browser else [])]
        proc = await asyncio.create_subprocess_exec(
            *argv,
            cwd=str(profile.work_dir),
            env=env,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL,  # Settings reads this helper's stdout as JSON.
            stderr=asyncio.subprocess.DEVNULL,
            start_new_session=True,
        )
        try:
            return await asyncio.wait_for(proc.wait(), timeout=timeout)
        except (TimeoutError, asyncio.CancelledError):
            await stop_group(proc)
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
    with await AntigravityProfile.acquire(profile_base) as profile:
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
            await stop_group(proc)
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
