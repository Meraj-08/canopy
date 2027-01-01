"""Private, bidirectional pipe to Canopy's ChatGPT sign-in. No terminal mode.

``browser`` passes on OpenAI's own sign-in page, which returns to Codex on this Mac.
``login`` shows a device code instead, for when the browser can't return.
"""
from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import stat
import sys
from urllib.parse import parse_qs, urlsplit

from . import subscription_codex as codex
from .subscription import SubscriptionError

PAGE = "https://auth.openai.com/codex/device"


def checked_browser_page(url):
    """Accept only OpenAI's sign-in page returning to this Mac. Never include the address in an error."""
    try:
        page = urlsplit(url)
        query = parse_qs(page.query, strict_parsing=True)
        back = urlsplit(query["redirect_uri"][0])
        safe = (len(url) <= 4096 and url.isascii() and url.isprintable()
                and (page.scheme, page.netloc, page.path) == ("https", "auth.openai.com", "/oauth/authorize")
                and len(query["redirect_uri"]) == 1 and query["response_type"] == ["code"]
                and query["code_challenge_method"] == ["S256"]
                and back.scheme == "http" and back.hostname in ("127.0.0.1", "localhost")
                and back.port is not None and back.username is None and back.path == "/auth/callback")
    except (KeyError, ValueError):
        safe = False
    if not safe:
        raise SubscriptionError("unsupported", "Unexpected sign-in page.")
    return url


async def session(action, send):
    adapter = codex.make_adapter("codex-app-server")
    adapter.erase_on_close = True
    if action not in ("login", "browser"):
        return "unavailable"

    async def open_page(url):
        send({"page": checked_browser_page(url)})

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
            if action == "browser":
                await adapter.start_login(mode="chatgpt", on_auth_url=open_page, timeout_s=270)
            else:
                await adapter.start_login(mode="chatgptDeviceCode", on_device_code=show, timeout_s=270)
            adapter.erase_on_close = False
            return "signed_in"


async def main():
    if not all(stat.S_ISFIFO(os.fstat(fd).st_mode) for fd in (0, 1)):
        return 1
    action = sys.stdin.buffer.readline(32)
    if action not in (b"login\n", b"browser\n"):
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
    except TimeoutError:
        result = {"status": "auth_timeout"}
    except (Exception, asyncio.CancelledError):
        result = {"status": "unavailable"}
    finally:
        loop.remove_reader(0)
    send(result)
    return 0


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    sys.exit(asyncio.run(main()))
