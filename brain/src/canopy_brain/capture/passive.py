"""Local, read-only analysis of authorized grayscale captures and optional PCM.

The owner supplies a new scope on window, permission or layout changes and
calls stop on revocation. No capture, network, execution or storage privileges.
"""
from collections import deque
from dataclasses import dataclass, field
from math import isfinite

from ..audio.vad import AdaptiveVAD
from .displays import DisplayLayout


@dataclass(frozen=True)
class Plane:
    width: int
    height: int
    pixels: bytes = field(repr=False)

    def __post_init__(self):
        if (type(self.width) is not int or type(self.height) is not int
                or min(self.width, self.height) < 1 or not isinstance(self.pixels, bytes)
                or len(self.pixels) != self.width * self.height or len(self.pixels) > 32_000_000):
            raise ValueError("Invalid 8-bit luma plane")


@dataclass(frozen=True)
class Crop:
    display: int
    plane: Plane
    offset: tuple[int, int] = (0, 0)
    rotation: int = 0


def locate(layout: DisplayLayout, crops: list[Crop], template: Plane):
    """Unique exact match only. Supply a native-resolution template per scale.

    Returns a guide point, never permission to click. Re-run on a fresh capture.
    """
    w, h = template.width, template.height
    if min(w, h) < 3 or max(template.pixels) - min(template.pixels) < 32:
        raise ValueError("Indistinct template")
    rows = [template.pixels[i:i+w] for i in range(0, len(template.pixels), w)]
    anchor = max(range(h), key=lambda i: len(set(rows[i])))
    suggestion = None
    attempts = 0
    for crop in crops:
        plane = crop.plane
        stride = plane.width
        geometry = dict(display_id=crop.display, size_px=(stride, plane.height),
                        crop_px=crop.offset, rotation=crop.rotation)
        layout.capture_to_point(0, 0, **geometry)
        if w > stride or h > plane.height:
            continue
        start = anchor * stride
        while (index := plane.pixels.find(rows[anchor], start)) >= 0:
            start = index + 1
            attempts += 1
            if attempts > 10000:
                return None
            y, x = divmod(index, stride)
            y -= anchor
            if x + w > stride or y + h > plane.height:
                continue
            if all(plane.pixels.startswith(row, (y+i)*stride+x) for i, row in enumerate(rows)):
                if suggestion is not None:
                    return None
                suggestion = crop.display, layout.capture_to_point(x+w//2, y+h//2, **geometry)
    return suggestion


@dataclass(frozen=True)
class Activity:
    at: float
    motion: bool
    speech: bool
    fired: bool


class Monitor:
    """Feed a fixed region at least once every two seconds. Alert once per episode."""

    def __init__(self, scope: str, condition: str, *, dwell=3.0):
        if not scope or condition not in ("motion", "still", "speaking_motion", "label"):
            raise ValueError("Missing scope or unsupported condition")
        if not isfinite(dwell) or dwell <= 0:
            raise ValueError("Invalid dwell")
        self.scope, self.condition, self.dwell = scope, condition, dwell
        self.history = deque(maxlen=720)
        self._reset()

    def _reset(self):
        self._last = None
        self._since = None
        self._alerted = False
        self._vad = AdaptiveVAD()

    def stop(self):
        self.scope = None
        self.history.clear()
        self._reset()

    def feed(self, scope, at, frame: Plane, *, pcm=b"", label_present=False):
        """at is monotonic seconds. PCM is aligned 20ms frames of mono 24kHz PCM16."""
        if not self.scope or scope != self.scope:
            self.stop()
            raise PermissionError("Observation scope lost")
        if (not isfinite(at) or (self.history and at <= self.history[-1].at)
                or len(pcm) % 960 or len(pcm) > 96000 or len(frame.pixels) > 262144):
            self.stop()
            raise ValueError("Invalid sample or timestamp")
        if self.history and at - self.history[-1].at > 2:
            self._reset()
        if self._last and (self._last.width, self._last.height) != (frame.width, frame.height):
            self._reset()
        motion = False
        if self._last:
            changed = sum(abs(a-b) >= 24 for a, b in zip(self._last.pixels, frame.pixels))
            motion = changed >= 0.05 * len(frame.pixels)
        # Each block ends at the sample timestamp. Do not carry hangover
        # across missing PCM, even if visual sampling remains regular.
        if not pcm or (self.history and at - self.history[-1].at > len(pcm) / 48000 + 1e-6):
            self._vad = AdaptiveVAD()
        speech = False
        for i in range(0, len(pcm), 960):
            speech |= self._vad.process_frame(pcm[i:i+960]).is_speech
        matches = {"motion": motion, "still": self._last is not None and not motion,
                   "speaking_motion": speech and motion, "label": label_present is True}
        self._last = frame
        if not matches[self.condition]:
            self._since = None
            self._alerted = False
        elif self._since is None:
            self._since = at
        fired = self._since is not None and at - self._since >= self.dwell and not self._alerted
        self._alerted |= fired
        event = Activity(at, motion, speech, fired)
        self.history.append(event)
        return event


async def observe(samples, monitor: Monitor, notify):
    """Consume a host's async sample stream with backpressure and a terminal purge.

    Each mapping supplies feed's arguments. Only alerts reach the host callback.
    """
    try:
        async for sample in samples:
            event = monitor.feed(**sample)
            del sample
            if event.fired:
                await notify(event)
    finally:
        monitor.stop()
