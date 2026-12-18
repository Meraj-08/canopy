"""Shared Realtime multimodal transport interface and tool schemas."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

LIVE_TOOL_DECLARATIONS: list[dict[str, Any]] = [
    {
        "name": "act",
        "description": "Execute one or more Canopy command lines through the safety gate and single-use permit issuer.",
        "parameters": {
            "type": "object",
            "required": ["commands"],
            "properties": {"commands": {"type": "string"}},
        },
    },
    {
        "name": "find",
        "description": "Resolve a described UI target via the live AX element table first, falling back to the pointer model.",
        "parameters": {
            "type": "object",
            "required": ["description"],
            "properties": {
                "description": {"type": "string"},
                "role": {"type": "string"},
            },
        },
    },
    {
        "name": "check",
        "description": "Ask the fast decision engine whether the current step is complete or verified.",
        "parameters": {
            "type": "object",
            "required": ["expected"],
            "properties": {"expected": {"type": "string"}},
        },
    },
    {
        "name": "draw",
        "description": "Draw a visual teaching annotation or answer card on screen (box, circle, arrow, step, card, answer, clear).",
        "parameters": {
            "type": "object",
            "required": ["command"],
            "properties": {"command": {"type": "string"}},
        },
    },
    {
        "name": "say",
        "description": "Show a concise written reply in the user's language. Never play audio or type it into an app.",
        "parameters": {
            "type": "object",
            "required": ["text"],
            "properties": {"text": {"type": "string"}},
        },
    },
    {
        "name": "task",
        "description": "Hand off a longer multi-step request to Canopy's streaming planner.",
        "parameters": {
            "type": "object",
            "required": ["text"],
            "properties": {"text": {"type": "string"}},
        },
    },
    {
        "name": "undo",
        "description": "Undo the most recent reversible desktop action.",
        "parameters": {"type": "object", "properties": {}},
    },
]


@dataclass(slots=True, frozen=True)
class RealtimeToolCall:
    call_id: str
    name: str
    arguments: dict[str, Any] = field(default_factory=dict)


class RealtimeTransport:
    """Base protocol contract for live audio and image input with written replies and tool calls."""

    def build_setup_payload(self, system_instruction: str) -> dict[str, Any]:
        raise NotImplementedError

    def build_audio_payload(self, pcm16: bytes, sample_rate: int = 24_000) -> dict[str, Any]:
        raise NotImplementedError

    def build_frame_payload(self, jpeg: bytes) -> dict[str, Any]:
        raise NotImplementedError

    def build_tool_response_payload(self, call_id: str, name: str, result: dict[str, Any]) -> dict[str, Any]:
        raise NotImplementedError

    def parse_server_event(self, event: dict[str, Any]) -> dict[str, Any]:
        raise NotImplementedError
