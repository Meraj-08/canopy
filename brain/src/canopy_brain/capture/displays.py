"""Multi-display Retina coordinate transform and clamping engine."""

from __future__ import annotations

from ..protocol import DisplayInfo


class DisplayLayout:
    """Maps screenshot pixel coordinates to logical OS points across multi-monitor setups."""

    def __init__(self, displays: list[DisplayInfo]) -> None:
        if not displays:
            raise ValueError("DisplayLayout requires at least one DisplayInfo")
        self._by_id: dict[int, DisplayInfo] = {d.id: d for d in displays}
        self._primary = displays[0]

    def get(self, display_id: int | None = None) -> DisplayInfo:
        if display_id is None:
            return self._primary
        return self._by_id.get(display_id, self._primary)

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
            if ox <= x_pt <= ox + disp.width_pt and oy <= y_pt <= oy + disp.height_pt:
                return disp
        return None
