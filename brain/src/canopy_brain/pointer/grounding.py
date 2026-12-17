"""Hybrid AX -> Pointer-Model -> Vision TargetResolver with coordinate proximity guard.

Guarantees that:
1. Semantic AX elements (#N) always win first (0ms, zero vision cost, Background-mode compatible).
2. Secure text fields are never matched or returned.
3. Raw pixel coordinates from a Live model are only accepted if they fall within a tight
   radius of a target previously returned by `find` (preventing hallucinated clicks).
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from difflib import SequenceMatcher

from ..protocol import AXElement
from .dexter import DexterPointerClient


@dataclass(slots=True, frozen=True)
class GroundedTarget:
    source: str  # "ax_exact" | "ax_fuzzy" | "dexter"
    x: float
    y: float
    element_ref: int | None = None
    label: str = ""
    confidence: float = 1.0


class TargetResolver:
    """Resolves natural-language UI descriptions and guards raw coordinate clicks."""

    def __init__(self, *, pointer_client: DexterPointerClient | None = None, proximity_radius_px: float = 48.0) -> None:
        self.pointer_client = pointer_client
        self.proximity_radius_px = proximity_radius_px
        self._recent_found: list[GroundedTarget] = []

    def clear_history(self) -> None:
        self._recent_found.clear()

    async def find(
        self,
        description: str,
        *,
        elements: list[AXElement],
        role: str = "",
        frame_jpeg: bytes | None = None,
    ) -> GroundedTarget | None:
        desc = description.strip().lower()
        role_l = role.strip().lower()

        # 1. Exact AX match (0ms)
        exact = [
            el
            for el in elements
            if not el.secure
            and el.enabled
            and (not role_l or el.role.lower() == role_l)
            and el.label.strip().lower() == desc
        ]
        if len(exact) == 1:
            el = exact[0]
            target = GroundedTarget(
                source="ax_exact",
                x=el.frame[0] + el.frame[2] / 2.0,
                y=el.frame[1] + el.frame[3] / 2.0,
                element_ref=el.ref,
                label=el.label,
                confidence=1.0,
            )
            self._recent_found.append(target)
            return target

        # 2. Fuzzy AX match
        best: tuple[float, AXElement] | None = None
        for el in elements:
            if el.secure or not el.enabled:
                continue
            if role_l and el.role.lower() != role_l:
                continue
            lbl = el.label.strip().lower()
            if not lbl:
                continue
            score = SequenceMatcher(None, desc, lbl).ratio()
            if desc in lbl or lbl in desc:
                score = max(score, 0.85)
            if score >= 0.72 and (best is None or score > best[0]):
                best = (score, el)

        if best is not None:
            score, el = best
            target = GroundedTarget(
                source="ax_fuzzy",
                x=el.frame[0] + el.frame[2] / 2.0,
                y=el.frame[1] + el.frame[3] / 2.0,
                element_ref=el.ref,
                label=el.label,
                confidence=round(score, 3),
            )
            self._recent_found.append(target)
            return target

        # 3. Dexter pointer-model fallback
        if self.pointer_client is not None and frame_jpeg:
            res = await self.pointer_client.locate(description, frame_jpeg)
            target = GroundedTarget(
                source="dexter",
                x=float(res.x),
                y=float(res.y),
                element_ref=None,
                label=description,
                confidence=res.confidence,
            )
            self._recent_found.append(target)
            return target

        return None

    def is_coordinate_grounded(self, x: float, y: float) -> bool:
        """Verify raw coordinates are near a target returned by `find`."""
        for t in self._recent_found:
            if math.hypot(x - t.x, y - t.y) <= self.proximity_radius_px:
                return True
        return False
