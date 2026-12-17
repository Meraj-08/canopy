"""Gemini Computer Use action translator -> Canopy safety-gated command grammar.

Converts Gemini Computer Use's normalized 0..1000 screen-space tool calls into
pixel-accurate Canopy commands so they pass through the exact same SafetyGate,
PrivacyShield, and HMAC single-use PermitIssuer.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

from ..commands import Command, parse_commands


@dataclass(slots=True, frozen=True)
class ComputerUseAction:
    name: str
    args: dict[str, Any] = field(default_factory=dict)


def _scale_coord(norm: float, extent_px: int) -> int:
    clamped = max(0.0, min(1000.0, float(norm)))
    return int(round((clamped / 1000.0) * max(1, extent_px)))


def convert_computer_use_action(
    action: ComputerUseAction,
    *,
    frame_width_px: int = 1440,
    frame_height_px: int = 900,
) -> list[Command]:
    """Translate a Gemini Computer Use action into one or more Canopy Commands."""
    name = action.name.strip().lower()
    a = action.args

    if name == "click_at":
        x = _scale_coord(a["x"], frame_width_px)
        y = _scale_coord(a["y"], frame_height_px)
        return parse_commands(f"click {x} {y}")

    if name == "hover_at":
        x = _scale_coord(a["x"], frame_width_px)
        y = _scale_coord(a["y"], frame_height_px)
        return parse_commands(f"move {x} {y}")

    if name == "type_text_at":
        x = _scale_coord(a["x"], frame_width_px)
        y = _scale_coord(a["y"], frame_height_px)
        text = str(a.get("text", "")).replace('"', '\\"')
        lines = [f"click {x} {y}"]
        if a.get("clear_before_typing"):
            lines.append("press cmd+a")
            lines.append("press backspace")
        lines.append(f'type "{text}"')
        if a.get("press_enter", True):
            lines.append("press return")
        return parse_commands("\n".join(lines))

    if name == "scroll_at":
        x = _scale_coord(a.get("x", 500), frame_width_px)
        y = _scale_coord(a.get("y", 500), frame_height_px)
        direction = str(a.get("direction", "down")).lower()
        mag = int(a.get("magnitude", 400))
        dx, dy = 0, 0
        if direction == "down":
            dy = -mag
        elif direction == "up":
            dy = mag
        elif direction == "left":
            dx = mag
        elif direction == "right":
            dx = -mag
        return parse_commands(f"scroll {x} {y} {dx} {dy}")

    if name == "drag_and_drop":
        x1 = _scale_coord(a["x"], frame_width_px)
        y1 = _scale_coord(a["y"], frame_height_px)
        x2 = _scale_coord(a["destination_x"], frame_width_px)
        y2 = _scale_coord(a["destination_y"], frame_height_px)
        return parse_commands(f"drag {x1} {y1} {x2} {y2}")

    if name == "key_combination":
        keys = str(a.get("keys", "")).strip()
        return parse_commands(f"press {keys}")

    if name == "navigate":
        url = str(a.get("url", "")).strip().replace('"', '\\"')
        return parse_commands(f'open "{url}"')

    if name == "go_back":
        return parse_commands("press cmd+[")

    if name == "go_forward":
        return parse_commands("press cmd+]")

    if name == "wait_5_seconds":
        return parse_commands("wait 5000")

    raise ValueError(f"Unsupported Gemini Computer Use action: {name!r}")
