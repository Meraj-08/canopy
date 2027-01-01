"""Runs the sign-in of the user's own, unmodified Claude Code or Grok Build.

This signs in the company's own app, not Canopy. It never turns on a Canopy model route.
The client opens the browser, finishes the sign-in and keeps the account. Canopy never reads
its files, never forwards or logs what it prints, and learns only signed in, signed out or unknown.

- https://code.claude.com/docs/en/cli-reference (``claude auth login`` and ``claude auth status``)
- https://docs.grok.com/build/cli/reference (``grok login --oauth`` and ``grok models``)
"""
from __future__ import annotations

import asyncio
import json
import os
import signal
import sys
import tempfile
from collections.abc import Callable, Mapping
from dataclasses import dataclass

from .external_claude import resolve_claude_binary
from .plan_profile import app_says_go, stop_group
from .subscription_grok import resolve_grok_binary

LOGIN_TIMEOUT = 300.0
STATUS_TIMEOUT = 15.0
_MAX_STATUS = 64 * 1024
# No keys, tokens, addresses or Python settings: a key in the environment would hide the real sign-in.
_INHERITED = ("HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "XDG_CONFIG_HOME")
_PLANS = frozenset({"pro", "max", "team", "enterprise"})


@dataclass(frozen=True, slots=True)
class Status:
    code: str  # signed_in, signed_out, not_installed, unknown, timeout, cancelled or login_failed
    plan: str | None = None


def _claude_status(text: str) -> Status:
    """Only an explicit ``loggedIn`` counts. A crash or new format must never look signed out."""
    try:
        report = json.loads(text)
    except ValueError:
        return Status("unknown")
    signed_in = report.get("loggedIn") if isinstance(report, dict) else None
    if signed_in is True:
        plan = report.get("subscriptionType")
        return Status("signed_in", plan if isinstance(plan, str) and plan in _PLANS else None)
    return Status("signed_out" if signed_in is False else "unknown")


def _grok_status(text: str) -> Status:
    line = text.strip()
    if line.startswith("You are logged in with "):
        return Status("signed_in")
    return Status("signed_out" if line == "You are not authenticated." else "unknown")


@dataclass(frozen=True, slots=True)
class Client:
    resolve: Callable[[Mapping[str, str]], str | None]
    login: tuple[str, ...]
    status: tuple[str, ...]
    read: Callable[[str], Status]
    first_line: bool = False  # Grok says it first, then goes on to start its agent and list models.


CLIENTS: Mapping[str, Client] = {
    "claude-code": Client(lambda env: resolve_claude_binary(env=env), ("auth", "login"),
                          ("auth", "status", "--json"), _claude_status),
    "grok-build": Client(lambda env: resolve_grok_binary(search_path=env.get("PATH")), ("login", "--oauth"),
                         ("models",), _grok_status, first_line=True),
}


def _environment() -> dict[str, str]:
    env = {key: os.environ[key] for key in _INHERITED if key in os.environ}
    return env | {"GROK_DISABLE_AUTOUPDATER": "1", "DISABLE_AUTOUPDATER": "1"}


async def _start(binary: str, arguments: tuple[str, ...], cwd: str, stdout: int) -> asyncio.subprocess.Process:
    return await asyncio.create_subprocess_exec(
        binary, *arguments, cwd=cwd, env=_environment(), stdin=asyncio.subprocess.DEVNULL,
        stdout=stdout, stderr=asyncio.subprocess.DEVNULL, start_new_session=True, limit=_MAX_STATUS)


async def _status(client: Client, binary: str, cwd: str) -> Status:
    proc = await _start(binary, client.status, cwd, asyncio.subprocess.PIPE)
    try:
        async with asyncio.timeout(STATUS_TIMEOUT):
            output = await (proc.stdout.readline() if client.first_line else proc.stdout.read(_MAX_STATUS))
    except (TimeoutError, ValueError):
        return Status("unknown")
    finally:
        await stop_group(proc)
    return client.read(output.decode("utf-8", "replace"))


async def status(name: str) -> Status:
    client = CLIENTS[name]
    binary = client.resolve(_environment())
    if not binary:
        return Status("not_installed")
    # An empty folder, so no project's settings are loaded.
    with tempfile.TemporaryDirectory() as cwd:
        return await _status(client, binary, cwd)


async def login(name: str) -> Status:
    """Starts a sign-in only after the client said it is signed out, because a new one replaces the old."""
    client = CLIENTS[name]
    binary = client.resolve(_environment())
    if not binary:
        return Status("not_installed")
    with tempfile.TemporaryDirectory() as cwd:
        before = await _status(client, binary, cwd)
        if before.code != "signed_out":
            return before
        if not await app_says_go():
            return Status("cancelled")
        proc = await _start(binary, client.login, cwd, asyncio.subprocess.DEVNULL)
        try:
            async with asyncio.timeout(LOGIN_TIMEOUT):
                await proc.wait()
        except TimeoutError:
            return Status("timeout")
        finally:
            await stop_group(proc)  # Also on Cancel, with everything it started.
        # Its exit code alone never counts as signed in.
        after = await _status(client, binary, cwd)
        return Status("login_failed") if after.code == "signed_out" else after


async def _until_stopped(action: str, name: str) -> Status:
    """Canopy cancels with SIGTERM. Cancel first, so the client is stopped too."""
    task = asyncio.current_task()
    assert task is not None
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, task.cancel)
    return await (login(name) if action == "login" else status(name))


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if len(args) != 2 or args[0] not in {"status", "login"} or args[1] not in CLIENTS:
        print(json.dumps({"code": "unsupported"}))
        return 2
    try:
        result = asyncio.run(_until_stopped(*args))
    except asyncio.CancelledError:
        result = Status("cancelled")
    except OSError:
        result = Status("unknown")
    print(json.dumps({"code": result.code, "plan": result.plan}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
