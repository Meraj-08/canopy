"""Multi-display Retina coordinate transform and clamping engine."""

from __future__ import annotations

import math

from ..protocol import DisplayInfo


class DisplayLayout:
    """Maps screenshot pixel coordinates to logical OS points across multi-monitor setups."""

    def __init__(self, displays: list[DisplayInfo]) -> None:
        if not displays:
            raise ValueError("DisplayLayout requires at least one DisplayInfo")
        self._by_id: dict[int, DisplayInfo] = {d.id: d for d in displays}
        if len(self._by_id) != len(displays):
            raise ValueError("Duplicate display ID")
        for d in displays:
            if (not all(math.isfinite(v) for v in (*d.origin, d.scale, d.width_pt, d.height_pt))
                    or min(d.width_pt, d.height_pt, d.scale) <= 0):
                raise ValueError("Invalid display geometry")
        self._primary = displays[0]

    def get(self, display_id: int | None = None) -> DisplayInfo:
        if display_id is None:
            return self._primary
        if display_id not in self._by_id:
            raise ValueError("Unknown display")
        return self._by_id[display_id]

    def capture_to_point(
        self, x: float, y: float, *, display_id: int,
        size_px: tuple[int, int], crop_px: tuple[int, int] = (0, 0),
        rotation: int = 0, normalized: bool = False,
    ) -> tuple[float, float]:
        """Map a capture pixel to global AX points. Rotate clockwise before
        adding the display-local backing pixel offset of the oriented crop.
        """
        d = self.get(display_id)
        w, h = size_px
        left, top = crop_px
        if normalized:
            x, y = x * w, y * h
        if not (0 <= x < w and 0 <= y < h and rotation in (0, 90, 180, 270)):
            raise ValueError("Invalid capture position or rotation")
        # Rotate discrete pixel indices, including normalized values near 1.
        x, y = math.floor(x), math.floor(y)
        if rotation == 90:
            x, y, w, h = h - 1 - y, x, h, w
        elif rotation == 180:
            x, y = w - 1 - x, h - 1 - y
        elif rotation == 270:
            x, y, w, h = y, w - 1 - x, h, w
        if not (0 <= left <= d.width_pt * d.scale - w and 0 <= top <= d.height_pt * d.scale - h):
            raise ValueError("Capture outside selected display")
        return d.pixel_to_point(left + x, top + y)

    def point_to_pixel(self, x: float, y: float, *, display_id: int) -> tuple[float, float]:
        d = self.get(display_id)
        dx, dy = x - d.origin[0], y - d.origin[1]
        if not (0 <= dx < d.width_pt and 0 <= dy < d.height_pt):
            raise ValueError("Point outside selected display")
        return dx * d.scale, dy * d.scale

    def pixel_to_clamped_point(
        self,
        x_px: float,
        y_px: float,
        *,
        display_id: int | None = None,
    ) -> tuple[float, float]:
        disp = self.get(display_id)
        x_pt, y_pt = disp.pixel_to_point(x_px, y_px)
        min_x, min_y = disp.origin
        max_x = min_x + max(0.0, disp.width_pt - 1.0)
        max_y = min_y + max(0.0, disp.height_pt - 1.0)
        return (
            round(min(max(x_pt, min_x), max_x), 2),
            round(min(max(y_pt, min_y), max_y), 2),
        )

    def display_for_point(self, x_pt: float, y_pt: float) -> DisplayInfo | None:
        for disp in self._by_id.values():
            ox, oy = disp.origin
            if ox <= x_pt < ox + disp.width_pt and oy <= y_pt < oy + disp.height_pt:
                return disp
        return None
