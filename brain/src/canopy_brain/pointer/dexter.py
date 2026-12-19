"""Dexter-1 visual pointer-model WebSocket client with strict TLS & auth enforcement.

Refuses cleartext `ws://` connections to non-loopback hosts unless the user explicitly sets
`CANOPY_DEXTER_ALLOW_CLEARTEXT=1`, ensuring desktop frames never leak unencrypted over a LAN/WAN.
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
from dataclasses import dataclass
from urllib.parse import urlparse

import websockets

LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})


@dataclass(slots=True, frozen=True)
class PointerResult:
    action: str  # click | double | drag | scroll
    x: int
    y: int
    x2: int | None = None
    y2: int | None = None
    confidence: float = 0.0

    def to_command_line(self) -> str:
        raise ValueError("Unbound visual coordinates are Guide-only")


def validate_dexter_url(url: str, *, allow_cleartext: bool | None = None) -> None:
    """Enforce wss:// for any remote Dexter server; ws:// allowed on loopback only."""
    parsed = urlparse(url)
    if parsed.scheme not in {"ws", "wss"}:
        raise ValueError(f"Dexter URL must use ws:// or wss://, got {url!r}")
    host = (parsed.hostname or "").lower()
    if not host:
        raise ValueError(f"Dexter URL missing host: {url!r}")
    allow = (
        allow_cleartext
        if allow_cleartext is not None
        else os.environ.get("CANOPY_DEXTER_ALLOW_CLEARTEXT") == "1"
    )
    if parsed.scheme == "ws" and host not in LOOPBACK_HOSTS and not allow:
        raise ValueError(
            f"Refusing cleartext ws:// to remote host {host!r}. "
            "Use wss://, an SSH tunnel, or set CANOPY_DEXTER_ALLOW_CLEARTEXT=1."
        )


class DexterPointerClient:
    """Queries a Dexter-1 pointer-model server for a single UI step."""

    def __init__(self, url: str, *, server_key: str | None = None, allow_cleartext: bool | None = None) -> None:
        validate_dexter_url(url, allow_cleartext=allow_cleartext)
        self.url = url
        self.server_key = server_key or os.environ.get("CANOPY_DEXTER_KEY")

    async def locate(self, instruction: str, frame_jpeg: bytes) -> PointerResult:
        headers = {"Authorization": f"Bearer {self.server_key}"} if self.server_key else {}
        payload = {
            "instruction": instruction,
            "image_jpeg_b64": base64.b64encode(frame_jpeg).decode("ascii"),
        }
        async with asyncio.timeout(1.5), websockets.connect(
            self.url, additional_headers=headers, max_size=4096, close_timeout=0.1
        ) as ws:
            await ws.send(json.dumps(payload))
            raw = await ws.recv()
        data = json.loads(raw)
        if (not isinstance(data, dict) or data.get("action", "click") != "click"
                or any(type(data.get(k)) is not int or data[k] < 0 for k in ("x", "y"))
                or type(data.get("confidence")) not in (int, float)
                or not 0 <= data["confidence"] <= 1):
            raise ValueError("Invalid localization response")
        return PointerResult(
            action="click", x=data["x"], y=data["y"], confidence=data["confidence"],
        )
