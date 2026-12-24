"""Prefer unambiguous AX controls. Visual localization provides guidance only."""

from __future__ import annotations

import asyncio
import math
import re
import unicodedata
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from enum import Enum
from time import monotonic

from websockets.exceptions import WebSocketException

from ..capture.displays import DisplayLayout
from ..protocol import AXElement, ExecutionMode
from .dexter import DexterPointerClient


# Veto only. Keep in sync with VerifiedTarget and target-lookalikes.json.
_LOOK_ALIKES = str.maketrans({
    char: group[0]
    for group in ("aаАαΑ", "bвВβΒ", "cсС", "dԁ", "eеЕεΕ", "hнНηΗ", "iіІιΙ",
                  "jјЈ", "kкКκΚ", "mмМμΜ", "nΝ", "oоОοΟՕօ", "pрРρΡ", "qԛ",
                  "sѕЅ", "tтТτΤ", "uυ", "vν", "wԝ", "xхХχΧ", "yуУΥ", "zζΖ")
    for char in group[1:]
})
_INVISIBLE = re.compile(
    r"[\u00ad\u034f\u180e\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufe00-\ufe0f\ufeff\U000e0000-\U000e007f\U000e0100-\U000e01ef]"
)


def _comparison_key(text: str) -> str:
    visible = unicodedata.normalize("NFKD", _INVISIBLE.sub("", text))
    mapped = visible.translate(_LOOK_ALIKES).lower()
    return " ".join(unicodedata.normalize("NFKC", mapped).split())


@dataclass(slots=True, frozen=True)
class GroundedTarget:
    source: str
    x: float
    y: float
    element_ref: int | None = None
    label: str = ""
    confidence: float = 1.0

    @property
    def guide_only(self) -> bool:
        return self.element_ref is None


class TargetRefusal(Enum):
    UNCONFIRMED = "I couldn’t confirm that control."
    PROTECTED = "I can’t use a protected field."
    AMBIGUOUS = "I found more than one possible control."
    LOOK_ALIKE = "The control names look too similar."
    STALE = "I need a new picture of this window."
    UNAVAILABLE = "I can’t use that control right now."


class TargetResolver:
    """One current binding. Clear it on capture invalidation or scope change."""

    def __init__(self, *, pointer_client: DexterPointerClient | None = None,
                 proximity_radius_px: float = 48.0) -> None:
        self.pointer_client = pointer_client
        self.proximity_radius_px = proximity_radius_px
        self._generation = 0
        self.clear_history()

    def clear_history(self) -> None:
        self._generation += 1
        self._bound: GroundedTarget | None = None
        self._bounds = (0., 0., 0., 0.)
        self._scale = 1.
        self.ambiguous = False
        self.refusal: TargetRefusal | None = None

    async def find(
        self, description: str, *, elements: list[AXElement], role: str = "",
        frame_jpeg: bytes | None = None, mode: ExecutionMode = ExecutionMode.GUIDE,
        layout: DisplayLayout | None = None, display_id: int | None = None,
        size_px: tuple[int, int] | None = None, crop_px: tuple[int, int] = (0, 0),
        rotation: int = 0, refresh: Callable[[], Awaitable[list[AXElement]]] | None = None,
        timeout_s: float = 1.5, frame_monotonic: float | None = None,
    ) -> GroundedTarget | None:
        self.clear_history()
        generation = self._generation
        self.refusal = TargetRefusal.UNCONFIRMED
        if not description.strip() or timeout_s <= 0 or len(description) > 512:
            return None
        key = _comparison_key(description)

        if not key:
            return None

        def fresh() -> bool:
            return frame_monotonic is not None and 0 <= monotonic() - frame_monotonic <= 1.5

        try:
            async with asyncio.timeout(min(1.5, timeout_s)):
                for attempt in range(3):
                    if generation != self._generation:
                        return None
                    if any(e.secure or e.role == "AXSecureTextField" for e in elements):
                        self.refusal = TargetRefusal.PROTECTED
                        return None
                    matches = [e for e in elements if e.label == description]
                    if any(e.label != description and _comparison_key(e.label) == key
                           for e in elements):
                        self.refusal = TargetRefusal.LOOK_ALIKE
                        return None
                    if len(matches) > 1 or any(e.ambiguous or e.same_label is not None for e in matches):
                        self.ambiguous = True
                        self.refusal = TargetRefusal.AMBIGUOUS
                        return None
                    if matches:
                        el = matches[0]
                        if el.ref <= 0 or sum(e.ref == el.ref for e in elements) != 1:
                            self.ambiguous = True
                            self.refusal = TargetRefusal.AMBIGUOUS
                            return None
                        if not el.role or (role and el.role != role) or len(el.frame) != 4:
                            return None
                        left, top, w, h = el.frame
                        if min(w, h) <= 0 or not all(map(math.isfinite, el.frame)):
                            return None
                        if el.enabled:
                            x, y = left + w / 2, top + h / 2
                            if layout is not None:
                                if display_id is None:
                                    return None
                                layout.point_to_pixel(x, y, display_id=display_id)
                                self._scale = layout.get(display_id).scale
                            self._bounds = el.frame
                            self._bound = GroundedTarget("ax_exact", x, y, el.ref, el.label)
                            self.refusal = None
                            return self._bound
                        self.refusal = TargetRefusal.UNAVAILABLE
                        return None
                    if not refresh or attempt == 2:
                        break
                    # The old picture is no longer bound to the refreshed scan.
                    frame_jpeg = None
                    elements = await refresh()

                if (matches or mode != ExecutionMode.GUIDE or not self.pointer_client
                        or not frame_jpeg or not layout or display_id is None or not size_px):
                    return None
                if not fresh():
                    self.refusal = TargetRefusal.STALE
                    return None
                # Validate the crop before disclosing any pixels.
                layout.capture_to_point(0, 0, display_id=display_id, size_px=size_px,
                                        crop_px=crop_px, rotation=rotation)
                res = await self.pointer_client.locate(description, frame_jpeg)
                if generation != self._generation:
                    return None
                if not fresh():
                    self.refusal = TargetRefusal.STALE
                    return None
                if res.action != "click" or not 0.5 <= res.confidence <= 1:
                    return None
                x, y = layout.capture_to_point(res.x, res.y, display_id=display_id,
                                               size_px=size_px, crop_px=crop_px, rotation=rotation)
                self.refusal = None
                return GroundedTarget("dexter", x, y, label=description, confidence=res.confidence)
        except (OSError, ValueError, WebSocketException):
            return None

    def is_coordinate_grounded(self, x: float, y: float) -> bool:
        """A proximity check in global AX points, never a dispatch permit."""
        t = self._bound
        left, top, w, h = self._bounds
        return (t is not None and left <= x < left + w and top <= y < top + h
                and math.hypot(x - t.x, y - t.y) * self._scale <= self.proximity_radius_px)
