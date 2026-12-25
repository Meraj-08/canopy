"""Private, bidirectional pipe to the Canopy device-code window. No terminal mode."""
from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import stat
import sys

from . import subscription_codex as codex
from .subscription import SubscriptionError

PAGE = "https://auth.openai.com/codex/device"


async def session(action, send):
    adapter = codex.make_adapter("codex-app-server")
    adapter.erase_on_close = True
    if action != "login":
        return "unavailable"

    async def show(page, code):
        if page != PAGE or not re.fullmatch(r"[A-Z0-9-]{4,32}", code):
            raise SubscriptionError("unsupported", "Unexpected device sign-in page.")
        send({"page": PAGE, "code": code})

    async with adapter:
        async with asyncio.timeout(300):
            client = await adapter._ensure_connected()
            if (await adapter._read_account(client)).get("account", False) is not None:
                adapter.erase_on_close = False
                return "already_signed_in"
            await adapter.start_login(mode="chatgptDeviceCode", on_device_code=show, timeout_s=270)
            adapter.erase_on_close = False
            return "signed_in"


async def main():
    if not all(stat.S_ISFIFO(os.fstat(fd).st_mode) for fd in (0, 1)):
        return 1
    action = sys.stdin.buffer.readline(32)
    if action != b"login\n":
        return 1

    def send(frame):
        print(json.dumps(frame, separators=(",", ":")), flush=True)

    loop = asyncio.get_running_loop()
    job = asyncio.create_task(session(action.decode().strip(), send))

    def stop():
        loop.remove_reader(0)
        job.cancel()

    loop.add_reader(0, stop)
    try:
        result = {"status": await job}
    except SubscriptionError as exc:
        result = {"status": exc.code}
        if exc.code == "host_refused":
            result["message"] = exc.detail
    except (Exception, asyncio.CancelledError):
        result = {"status": "unavailable"}
    finally:
        loop.remove_reader(0)
    send(result)
    return 0


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    sys.exit(asyncio.run(main()))
