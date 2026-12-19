"""Volatile observation history. Pixel changes invalidate plans, never prove effects."""

from __future__ import annotations

import hashlib
import time
from collections import deque
from dataclasses import dataclass, field
from io import BytesIO

# Half-open rectangles (x, y, width, height) in capture-local pixels.
Region = tuple[int, int, int, int]
MAX_BYTES = 8 * 1024 * 1024


def _digest(data: bytes) -> str:
    return hashlib.blake2b(data, digest_size=12).hexdigest()


@dataclass(slots=True, frozen=True)
class CapturedFrame:
    seq: int
    ts: float
    jpeg: bytes = field(repr=False)
    digest: str
    display_id: int = 1
    target_app: str | None = None
    width_px: int = 0
    height_px: int = 0
    sensitive_regions: tuple[Region, ...] = ()
    changed_regions: tuple[Region, ...] = ()
    revision: int = 0
    generation: int = 0


def _tiles(width: int, height: int, luma: bytes) -> dict[Region, str]:
    """Hash a bounded grid of decoded samples, independent of JPEG container metadata."""
    if not (0 < width * height == len(luma) <= MAX_BYTES and width > 0):
        raise ValueError("Expected one luminance sample per pixel")
    dx, dy = (width + 15) // 16, (height + 15) // 16
    result = {}
    for y in range(0, height, dy):
        for x in range(0, width, dx):
            w, h = min(dx, width - x), min(dy, height - y)
            result[x, y, w, h] = _digest(b"".join(
                luma[i:i + w] for i in range(y * width + x, (y + h) * width + x, width)
            ))
    return result


def _jpeg_tiles(jpeg: bytes, width: int, height: int) -> dict[Region, str]:
    """Use an optional local decoder. Opaque frames fall back to exact comparison."""
    if not jpeg.startswith(b"\xff\xd8"):
        return {}
    try:
        from PIL import Image

        with Image.open(BytesIO(jpeg), formats=("JPEG",)) as image:
            w, h = image.size
            if w * h > MAX_BYTES or (width and w != width) or (height and h != height):
                return {}
            # Decode luminance directly to avoid chroma upsampling bleed
            # across the boundary of an animated region.
            image.draft("L", image.size)
            return _tiles(w, h, image.convert("L").tobytes())
    except (ImportError, OSError, ValueError):
        return {}


def _inside(tile: Region, bounds: Region) -> bool:
    x, y, w, h = tile
    a, b, width, height = bounds
    return a <= x and b <= y and x + w <= a + width and y + h <= b + height


class FrameRingBuffer:
    """Keep only bounded, upload-eligible changes or redacted metadata in memory.

    Supply decoded luminance alongside encoded frames on hosts without Pillow.
    Banner hints come from the local observer, never from model output.
    """

    def __init__(self, max_frames: int = 16, min_interval_s: float = 0.25,
                 *, max_bytes: int = MAX_BYTES) -> None:
        self.max_frames = max(1, min(128, max_frames))
        self.min_interval_s = min_interval_s
        self.max_bytes = max_bytes
        self._frames: deque[CapturedFrame] = deque()
        self.revision = self.accepted_count = self.dropped_unchanged = 0
        self.dropped_rate_limited = self.dropped_banner = 0
        self.clear()

    def clear(self) -> None:
        self._frames.clear()
        self._bytes = 0
        self._scope = None
        self._context = None
        self._tiles: dict[Region, str] = {}
        self._motion: set[Region] = set()
        self._digest = None
        self._generation = -1
        self._seq = -1
        self._pending = False
        self._pending_regions: tuple[Region, ...] = ()
        self.last_change = "empty"
        self.revision += 1

    def push(
        self, *, seq: int, jpeg: bytes, ts: float | None = None,
        display_id: int = 1, target_app: str | None = None,
        width_px: int = 0, height_px: int = 0, force: bool = False,
        luma: bytes | None = None, sensitive_regions: tuple[Region, ...] = (),
        banner_regions: tuple[Region, ...] = (), generation: int = 0,
        focus: str = "", modal: str = "", navigation: str = "",
    ) -> CapturedFrame | None:
        if generation < self._generation or (generation == self._generation and seq <= self._seq):
            return None
        if not jpeg or len(jpeg) > min(MAX_BYTES, self.max_bytes):
            self.clear()
            self._generation, self._seq = generation, seq
            return None
        t = time.monotonic() if ts is None else ts
        scope = (generation, display_id, target_app, width_px, height_px, sensitive_regions)
        if scope != self._scope:
            self.clear()
            self._scope = scope
        self._generation, self._seq = generation, seq
        # Metadata alone cannot certify that an encoded image was masked.
        if sensitive_regions:
            jpeg, luma = b"", None
        tiles = (_tiles(width_px, height_px, luma) if luma is not None
                 else _jpeg_tiles(jpeg, width_px, height_px))
        digest = _digest(jpeg)
        context = tuple(_digest(value.encode()) for value in (focus, modal, navigation))
        semantic = self._context != context
        changed = {r for r in tiles if tiles[r] != self._tiles.get(r)}
        comparable = bool(tiles) and tiles.keys() == self._tiles.keys()
        same = not changed if comparable else digest == self._digest
        # Learn only repeated small edge motion. New tiles always break the
        # pattern, even when the banner is still animating under a dialog.
        height = max((y + h for _, y, _, h in tiles), default=0)
        edge = {r for r in changed if r[1] == 0 or r[1] + r[3] == height}
        repeated = edge & self._motion if len(edge) >= 4 else set()
        banner = comparable and bool(changed) and all(
            r in repeated or any(_inside(r, b) for b in banner_regions) for r in changed
        )
        self._motion = edge if comparable and not semantic and 4 <= len(edge) <= 16 else set()
        self._tiles, self._digest, self._context = tiles, digest, context
        if semantic or not (same or banner):
            self.revision += 1
            self.last_change = "material"
            self._pending = True
            self._pending_regions = tuple(sorted(changed))
        else:
            self.last_change = "banner" if banner else "unchanged"
            if not self._pending:
                if banner:
                    self.dropped_banner += 1
                else:
                    self.dropped_unchanged += 1
                return None

        previous = self.latest
        if not semantic and previous:
            if digest == previous.digest and not tiles:
                self._pending = False
                self.dropped_unchanged += 1
                return None
            if not force and t - previous.ts < self.min_interval_s:
                self.dropped_rate_limited += 1
                return None
        frame = CapturedFrame(seq, t, jpeg, digest, display_id, target_app,
                              width_px, height_px, sensitive_regions, self._pending_regions, self.revision, generation)
        while len(self._frames) >= self.max_frames or self._bytes + len(jpeg) > self.max_bytes:
            self._bytes -= len(self._frames.popleft().jpeg)
        self._frames.append(frame)
        self._bytes += len(jpeg)
        self._pending = False
        self.accepted_count += 1
        return frame

    @property
    def generation(self) -> int:
        return self._generation

    @property
    def latest_seq(self) -> int:
        """Last observed sequence, including frames suppressed for upload."""
        return self._seq

    @property
    def latest(self) -> CapturedFrame | None:
        return self._frames[-1] if self._frames else None

    def recent(self, n: int = 4) -> list[CapturedFrame]:
        return list(self._frames)[-n:] if n > 0 else []

    def get_by_seq(self, seq: int) -> CapturedFrame | None:
        return next((f for f in reversed(self._frames) if f.seq == seq), None)
