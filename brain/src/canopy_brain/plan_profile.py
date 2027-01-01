"""One provider's private Canopy folder, held under its exclusive lock."""
from __future__ import annotations

import asyncio
import hashlib
import json
import os
import signal
import subprocess
import sys
import time
from collections.abc import Sequence
from contextlib import suppress
from pathlib import Path
from typing import Self

from .subscription import SubscriptionError, tools_unverified, within
from .subscription_isolation import (
    SANDBOX_EXEC_PATH,
    SubscriptionIsolationError,
    SubscriptionLockTimeoutError,
    build_seatbelt_profile,
    ensure_provider_profile,
    provider_lock,
    wipe_provider_profile,
)

TESTED_OSVERSION = b"26C62"
LOCK_WAIT_SECONDS = 10.0


def checked_build(binary: str | None, *, size: int, digest: str) -> bool:
    """Whether this is the exact CLI build and macOS build the offline checks ran on."""
    if not binary or sys.platform != "darwin" or not os.access(SANDBOX_EXEC_PATH, os.X_OK):
        return False
    try:
        if os.stat(binary).st_size != size:  # Cheap first: a passive scan starts nothing.
            return False
        version = subprocess.check_output(
            ["/usr/sbin/sysctl", "-n", "kern.osversion"], timeout=2, stderr=subprocess.DEVNULL)
        if version.strip() != TESTED_OSVERSION:
            return False
        with open(os.path.realpath(binary), "rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest() == digest
    except (OSError, subprocess.SubprocessError):
        return False


def sandboxed(binary: str, **options: object) -> tuple[str, ...]:
    """``sandbox-exec`` prefix that runs ``binary`` under the shared deny-default profile."""
    if sys.platform != "darwin" or not os.access(SANDBOX_EXEC_PATH, os.X_OK):
        raise tools_unverified(str(options["route_id"]))
    program = os.path.realpath(binary)
    return SANDBOX_EXEC_PATH, "-p", build_seatbelt_profile(vendor_binary=program, **options), program


def write_private(path: Path, content: str) -> None:
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(content)


def signal_group(proc: asyncio.subprocess.Process, sig: signal.Signals) -> None:
    """Signal a child started with ``start_new_session=True`` and everything it started."""
    # Its pid is also its group id. The group can outlive the child itself.
    with suppress(ProcessLookupError, PermissionError):
        os.killpg(proc.pid, sig)


async def stop_group(
    proc: asyncio.subprocess.Process, *, now: bool = False, eof_s: float = 0.4, term_s: float = 0.6,
) -> None:
    """End the whole group and reap the child.

    An ordinary close lets the CLI finish saving a refreshed sign-in, well inside the two
    seconds after which the app kills this helper. ``now`` is for Stop, tool requests and any session that sent a prompt.
    """
    try:
        if proc.stdin is not None:
            with suppress(OSError):
                proc.stdin.close()
        if not now and proc.returncode is None:
            with suppress(TimeoutError):
                await within(eof_s, proc.wait())
        if not now and proc.returncode is None:
            signal_group(proc, signal.SIGTERM)
            with suppress(TimeoutError):
                await within(term_s, proc.wait())
    finally:
        signal_group(proc, signal.SIGKILL)  # Also when a Stop interrupts the wait.
    with suppress(TimeoutError):
        await within(2.0, proc.wait())


async def app_says_go(timeout: float = 30.0) -> bool:
    """Ask Canopy right before a login that opens a browser. Only ``go`` counts.

    The checks before it take time, and a task or live session may have started meanwhile.
    """
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=64)
    # Not a thread: a blocked read would keep this helper alive after Cancel.
    transport, _ = await loop.connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(reader), os.fdopen(os.dup(sys.stdin.fileno()), "rb", buffering=0))
    try:
        print(json.dumps({"code": "ready"}), flush=True)
        async with asyncio.timeout(timeout):
            return await reader.readline() == b"go\n"
    except (TimeoutError, ValueError):
        return False
    finally:
        transport.close()


class LockedProfile:
    """Holds ``Canopy/<Provider>/.lock`` until ``close``. Raises ``busy`` when another task has it."""

    route_id: str
    name: str
    transient: tuple[str, ...]  # Direct children removed before and after every use.

    def __init__(self, base_dir: Path | None = None) -> None:
        self._base = base_dir
        self._lock = None
        try:
            self.root = ensure_provider_profile(self.route_id, base_dir=base_dir, create_subdirs=False).root
            lock = provider_lock(self.root / ".lock", timeout_s=0)
            lock.__enter__()
        except SubscriptionLockTimeoutError:
            raise SubscriptionError(
                "busy", f"Another {self.name} task or check is already running. Wait for it to finish.") from None
        except SubscriptionIsolationError:
            raise tools_unverified(self.route_id) from None
        self._lock = lock

    @classmethod
    async def acquire(cls, base_dir: Path | None = None, *, wait_s: float = LOCK_WAIT_SECONDS) -> Self:
        """Wait briefly for a running check to finish, without blocking the event loop."""
        deadline = time.monotonic() + wait_s
        while True:
            try:
                return cls(base_dir)
            except SubscriptionError as error:
                if error.code != "busy" or time.monotonic() >= deadline:
                    raise
            await asyncio.sleep(0.05)

    @property
    def work_dir(self) -> Path:
        return self.root / "work"

    @property
    def tmp_dir(self) -> Path:
        return self.root / "tmp"

    def _make(self, *folders: Path) -> None:
        for folder in folders:
            path = self.root
            for part in folder.relative_to(self.root).parts:  # mkdir(parents=True) ignores mode.
                path /= part
                path.mkdir(mode=0o700, exist_ok=True)

    def wipe(self, names: Sequence[str] | None = None) -> None:
        try:
            wipe_provider_profile(
                self.route_id, base_dir=self._base, only=names or self.transient, lock_held=True)
        except SubscriptionIsolationError:
            raise tools_unverified(self.route_id) from None

    def close(self) -> None:
        lock, self._lock = self._lock, None
        if lock is None:
            return
        try:
            self.wipe()
        except SubscriptionError:
            pass  # The next use wipes again and refuses to start if it cannot.
        finally:
            lock.__exit__(None, None, None)

    def __enter__(self) -> Self:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()
