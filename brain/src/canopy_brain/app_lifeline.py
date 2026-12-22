"""Stop the brain when the Canopy app that launched it goes away.

Canopy passes a pipe as standard input and holds the other end open for as long as it lives.
macOS closes that end however Canopy ends (quit, crash or force quit), so the read below returns.
"""
from __future__ import annotations

import asyncio
import contextlib
import os
import signal
import threading
import time
from collections.abc import Callable, Coroutine
from typing import Any

LIFELINE_ENV = "CANOPY_STOP_WITH_APP"
STOP_GRACE_SECONDS = 2.0


def take_lifeline() -> int | None:
    """Claim the app's pipe, and keep it away from anything the brain launches itself."""
    if os.environ.pop(LIFELINE_ENV, None) != "1":
        return None
    lifeline = os.dup(0)
    null = os.open(os.devnull, os.O_RDONLY)
    os.dup2(null, 0)
    os.close(null)
    return lifeline


def _wait_for_app(lifeline: int, stop: Callable[[], None]) -> None:
    with contextlib.suppress(OSError):
        while os.read(lifeline, 64):
            pass
    stop()


async def serve_until_stopped(serving: Coroutine[Any, Any, None], lifeline: int | None = None) -> None:
    """Serve until SIGTERM or the app's exit, close cleanly, and never outlast the grace period."""
    loop = asyncio.get_running_loop()
    task = asyncio.ensure_future(serving)
    stopping = threading.Event()

    def force_exit() -> None:
        time.sleep(STOP_GRACE_SECONDS)
        os._exit(0)

    def stop() -> None:
        if stopping.is_set():
            return
        stopping.set()
        threading.Thread(target=force_exit, daemon=True).start()
        with contextlib.suppress(RuntimeError):
            loop.call_soon_threadsafe(task.cancel)

    with contextlib.suppress(NotImplementedError, RuntimeError, ValueError):
        loop.add_signal_handler(signal.SIGTERM, stop)
    if lifeline is not None:
        threading.Thread(target=_wait_for_app, args=(lifeline, stop), daemon=True).start()
    try:
        await task
    except asyncio.CancelledError:
        if not stopping.is_set():
            raise
