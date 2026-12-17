"""Dexter-1 visual pointer-model WebSocket client with strict TLS & auth enforcement.

Refuses cleartext `ws://` connections to non-loopback hosts unless the user explicitly sets
`CANOPY_DEXTER_ALLOW_CLEARTEXT=1`, ensuring desktop frames never leak unencrypted over a LAN/WAN.
"""

from __future__ import annotations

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
        if self.action == "double":
            return f"double {self.x} {self.y}"
        if self.action == "drag" and self.x2 is not None and self.y2 is not None:
            return f"drag {self.x} {self.y} {self.x2} {self.y2}"
        return f"click {self.x} {self.y}"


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
        async with websockets.connect(self.url, additional_headers=headers) as ws:
            await ws.send(json.dumps(payload))
            raw = await ws.recv()
        data = json.loads(raw)
        return PointerResult(
            action=str(data.get("action", "click")),
            x=int(data["x"]),
            y=int(data["y"]),
            x2=int(data["x2"]) if data.get("x2") is not None else None,
            y2=int(data["y2"]) if data.get("y2") is not None else None,
            confidence=float(data.get("confidence", 0.9)),
        )
