"""Gemini Computer Use action translator -> non-executable Canopy command proposals.

Converts Gemini Computer Use's normalized 0..1000 screen-space tool calls into
pixel-accurate Canopy commands or non-executable ToolProposals so they must pass
through the exact same SafetyGate, PrivacyShield, native broker, and single-use permit check.
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from typing import Any
from urllib.parse import urlparse

from ..commands import Command, parse_commands
from .base import ToolProposal

_MAX_SCROLL_MAGNITUDE = 5_000
_ALLOWED_NAVIGATE_SCHEMES = frozenset({"http", "https"})


@dataclass(slots=True, frozen=True)
class ComputerUseAction:
    name: str
    args: dict[str, Any] = field(default_factory=dict)


def _scale_coord(norm: float, extent_px: int) -> int:
    value = float(norm)
    if not math.isfinite(value):
        raise ValueError(f"Coordinate must be finite, got {norm!r}")
    if extent_px <= 0:
        raise ValueError(f"Frame extent must be positive, got {extent_px!r}")
    clamped = max(0.0, min(1000.0, value))
    return int(round((clamped / 1000.0) * extent_px))


def _escape_quoted_single_line(raw: str) -> str:
    """Escape text for a single double-quoted Canopy command argument without newlines."""
    sanitized = raw.replace("\r", " ").replace("\n", " ")
    return sanitized.replace("\\", "\\\\").replace('"', '\\"')


def _parse_single_line(line: str) -> Command:
    parsed = parse_commands(line)
    if len(parsed) != 1:
        raise ValueError(f"Expected exactly one parsed command from {line!r}, got {len(parsed)}")
    return parsed[0]


def convert_computer_use_action(
    action: ComputerUseAction,
    *,
    frame_width_px: int = 1440,
    frame_height_px: int = 900,
) -> list[Command]:
    """Translate a Gemini Computer Use action into one or more Canopy Commands.

    Never executes desktop input. Escapes quoted text to prevent newline command
    injection and validates URL schemes and coordinate bounds.
    """
    if frame_width_px <= 0 or frame_height_px <= 0:
        raise ValueError(
            f"Frame dimensions must be positive, got {frame_width_px}x{frame_height_px}"
        )

    name = action.name.strip().lower()
    a = action.args

    if name == "click_at":
        x = _scale_coord(a["x"], frame_width_px)
        y = _scale_coord(a["y"], frame_height_px)
        return [_parse_single_line(f"click {x} {y}")]

    if name == "hover_at":
        x = _scale_coord(a["x"], frame_width_px)
        y = _scale_coord(a["y"], frame_height_px)
        return [_parse_single_line(f"move {x} {y}")]

    if name == "type_text_at":
        x = _scale_coord(a["x"], frame_width_px)
        y = _scale_coord(a["y"], frame_height_px)
        text = _escape_quoted_single_line(str(a.get("text", "")))
        lines = [f"click {x} {y}"]
        if a.get("clear_before_typing"):
            lines.append("press cmd+a")
            lines.append("press backspace")
        lines.append(f'type "{text}"')
        if a.get("press_enter", True):
            lines.append("press return")
        return [_parse_single_line(line) for line in lines]

    if name == "scroll_at":
        x = _scale_coord(a.get("x", 500), frame_width_px)
        y = _scale_coord(a.get("y", 500), frame_height_px)
        direction = str(a.get("direction", "down")).lower()
        raw_mag = float(a.get("magnitude", 400))
        if not math.isfinite(raw_mag):
            raise ValueError(f"Scroll magnitude must be finite, got {a.get('magnitude')!r}")
        mag = max(0, min(_MAX_SCROLL_MAGNITUDE, int(round(raw_mag))))
        dx, dy = 0, 0
        if direction == "down":
            dy = -mag
        elif direction == "up":
            dy = mag
        elif direction == "left":
            dx = mag
        elif direction == "right":
            dx = -mag
        else:
            raise ValueError(f"Unsupported scroll direction: {direction!r}")
        return [_parse_single_line(f"scroll {x} {y} {dx} {dy}")]

    if name == "drag_and_drop":
        x1 = _scale_coord(a["x"], frame_width_px)
        y1 = _scale_coord(a["y"], frame_height_px)
        x2 = _scale_coord(a["destination_x"], frame_width_px)
        y2 = _scale_coord(a["destination_y"], frame_height_px)
        return [_parse_single_line(f"drag {x1} {y1} {x2} {y2}")]

    if name == "key_combination":
        keys = str(a.get("keys", "")).strip()
        if not keys or "\n" in keys or "\r" in keys:
            raise ValueError(f"Invalid key combination: {keys!r}")
        return [_parse_single_line(f"press {keys}")]

    if name == "navigate":
        url = str(a.get("url", "")).strip()
        if not url or "\n" in url or "\r" in url:
            raise ValueError(f"Invalid navigate URL: {url!r}")
        parsed_url = urlparse(url)
        if (parsed_url.scheme or "").lower() not in _ALLOWED_NAVIGATE_SCHEMES or not parsed_url.hostname:
            raise ValueError(f"Navigate URL must use http/https with a host, got {url!r}")
        escaped_url = _escape_quoted_single_line(url)
        return [_parse_single_line(f'open "{escaped_url}"')]

    if name == "go_back":
        return [_parse_single_line("press cmd+[")]

    if name == "go_forward":
        return [_parse_single_line("press cmd+]")]

    if name == "wait_5_seconds":
        return [_parse_single_line("wait 5000")]

    raise ValueError(f"Unsupported Gemini Computer Use action: {name!r}")


def propose_computer_use_action(
    action: ComputerUseAction,
    *,
    frame_width_px: int = 1440,
    frame_height_px: int = 900,
    generation: int = 0,
    epoch: int = 0,
    observation_id: str | None = None,
    call_id: str = "",
) -> ToolProposal:
    """Frame a Gemini Computer Use action as a non-executable ToolProposal."""
    try:
        commands = convert_computer_use_action(
            action,
            frame_width_px=frame_width_px,
            frame_height_px=frame_height_px,
        )
    except (KeyError, TypeError, ValueError) as exc:
        return ToolProposal(
            proposal_id=f"cu_{generation}_{epoch}",
            call_id=call_id,
            tool_name="act",
            arguments={"source": "computer_use", "action": action.name},
            generation=generation,
            epoch=epoch,
            observation_id=observation_id,
            executable=False,
            validation_error=str(exc),
        )
    lines = tuple(cmd.raw for cmd in commands)
    return ToolProposal(
        proposal_id=f"cu_{generation}_{epoch}",
        call_id=call_id,
        tool_name="act",
        arguments={"commands": "\n".join(lines)},
        generation=generation,
        epoch=epoch,
        observation_id=observation_id,
        executable=False,
        commands_preview=lines,
    )
