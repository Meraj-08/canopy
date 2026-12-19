"""Prefer unambiguous AX controls. Visual localization provides guidance only."""

from __future__ import annotations

import asyncio
import math
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from difflib import SequenceMatcher

from websockets.exceptions import WebSocketException

from ..capture.displays import DisplayLayout
from ..protocol import AXElement, ExecutionMode
from .dexter import DexterPointerClient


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

    async def find(
        self, description: str, *, elements: list[AXElement], role: str = "",
        frame_jpeg: bytes | None = None, mode: ExecutionMode = ExecutionMode.GUIDE,
        layout: DisplayLayout | None = None, display_id: int | None = None,
        size_px: tuple[int, int] | None = None, crop_px: tuple[int, int] = (0, 0),
        rotation: int = 0, refresh: Callable[[], Awaitable[list[AXElement]]] | None = None,
        timeout_s: float = 1.5,
    ) -> GroundedTarget | None:
        self.clear_history()
        generation = self._generation
        desc, role = description.strip().casefold(), role.strip().casefold()
        if not desc or timeout_s <= 0 or len(desc) > 512:
            return None
        try:
            async with asyncio.timeout(min(1.5, timeout_s)):
                for attempt in range(3):
                    if generation != self._generation:
                        return None
                    if any(e.secure or e.role == "AXSecureTextField" for e in elements):
                        # A later AX refresh cannot make the original screenshot safe.
                        frame_jpeg = None
                    candidates = []
                    for el in elements:
                        label = el.label.strip().casefold()
                        if not label or (role and el.role.casefold() != role):
                            continue
                        if len(label) > 1024:
                            continue
                        score = SequenceMatcher(None, desc, label).ratio()
                        if desc in label or label in desc:
                            score = max(score, 0.85)
                        if score >= 0.72:
                            candidates.append((score, el))
                    exact = [match for match in candidates if match[0] == 1]
                    matches = exact or candidates
                    if len(matches) > 1 or any(el.ambiguous for _, el in matches):
                        self.ambiguous = True
                        return None
                    if matches:
                        score, el = matches[0]
                        left, top, w, h = el.frame
                        if (el.secure or el.role == "AXSecureTextField" or min(w, h) <= 0
                                or not all(map(math.isfinite, el.frame))
                                or sum(e.ref == el.ref for e in elements) != 1):
                            return None
                        if el.enabled:
                            x, y = left + w / 2, top + h / 2
                            if layout is not None:
                                if display_id is None:
                                    return None
                                layout.point_to_pixel(x, y, display_id=display_id)
                                self._scale = layout.get(display_id).scale
                            self._bounds = el.frame
                            self._bound = GroundedTarget("ax_exact" if exact else "ax_fuzzy",
                                                         x, y, el.ref, el.label, round(score, 3))
                            return self._bound
                    if not refresh or attempt == 2:
                        break
                    elements = await refresh()

                if (matches or mode != ExecutionMode.GUIDE or not self.pointer_client
                        or not frame_jpeg or not layout or display_id is None or not size_px):
                    return None
                # Validate the crop before disclosing any pixels.
                layout.capture_to_point(0, 0, display_id=display_id, size_px=size_px,
                                        crop_px=crop_px, rotation=rotation)
                res = await self.pointer_client.locate(description, frame_jpeg)
                if (generation != self._generation or res.action != "click"
                        or not 0.5 <= res.confidence <= 1):
                    return None
                x, y = layout.capture_to_point(res.x, res.y, display_id=display_id,
                                               size_px=size_px, crop_px=crop_px, rotation=rotation)
                return GroundedTarget("dexter", x, y, label=description, confidence=res.confidence)
        except (OSError, ValueError, WebSocketException):
            return None

    def is_coordinate_grounded(self, x: float, y: float) -> bool:
        """A proximity check in global AX points, never a dispatch permit."""
        t = self._bound
        left, top, w, h = self._bounds
        return (t is not None and left <= x < left + w and top <= y < top + h
                and math.hypot(x - t.x, y - t.y) * self._scale <= self.proximity_radius_px)
