"""Bounded change-gated frame ring buffer for continuous screen observation."""

from __future__ import annotations

import hashlib
import time
from collections import deque
from dataclasses import dataclass


@dataclass(slots=True, frozen=True)
class CapturedFrame:
    seq: int
    ts: float
    jpeg: bytes
    digest: str
    display_id: int = 1
    target_app: str | None = None
    width_px: int = 0
    height_px: int = 0


class FrameRingBuffer:
    """Stores recent changed frames with exact-digest deduplication and rate limiting."""

    def __init__(self, max_frames: int = 16, min_interval_s: float = 0.25) -> None:
        self.max_frames = max(1, max_frames)
        self.min_interval_s = min_interval_s
        self._frames: deque[CapturedFrame] = deque(maxlen=self.max_frames)
        self._last_digest: str | None = None
        self._last_ts: float = -1e9
        self.accepted_count: int = 0
        self.dropped_unchanged: int = 0
        self.dropped_rate_limited: int = 0

    def push(
        self,
        *,
        seq: int,
        jpeg: bytes,
        ts: float | None = None,
        display_id: int = 1,
        target_app: str | None = None,
        width_px: int = 0,
        height_px: int = 0,
        force: bool = False,
    ) -> CapturedFrame | None:
        if not jpeg:
            return None
        t = time.monotonic() if ts is None else ts
        if not force and (t - self._last_ts) < self.min_interval_s:
            self.dropped_rate_limited += 1
            return None
        digest = hashlib.blake2b(jpeg, digest_size=12).hexdigest()
        if not force and digest == self._last_digest:
            self.dropped_unchanged += 1
            return None

        frame = CapturedFrame(
            seq=seq,
            ts=t,
            jpeg=jpeg,
            digest=digest,
            display_id=display_id,
            target_app=target_app,
            width_px=width_px,
            height_px=height_px,
        )
        self._frames.append(frame)
        self._last_digest = digest
        self._last_ts = t
        self.accepted_count += 1
        return frame

    @property
    def latest(self) -> CapturedFrame | None:
        return self._frames[-1] if self._frames else None

    def recent(self, n: int = 4) -> list[CapturedFrame]:
        if n <= 0:
            return []
        return list(self._frames)[-n:]

    def get_by_seq(self, seq: int) -> CapturedFrame | None:
        for f in reversed(self._frames):
            if f.seq == seq:
                return f
        return None
