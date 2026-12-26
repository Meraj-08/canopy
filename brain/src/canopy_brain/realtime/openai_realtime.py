"""OpenAI Realtime API WebSocket wire protocol client (text-only replies, audio-in only).

Hosted sessions use the current protocol. `dialect="v1"` keeps the older event shape that
local servers still implement. OpenAI itself no longer accepts that one.
https://developers.openai.com/api/docs/guides/realtime#beta-to-ga-migration
"""

from __future__ import annotations

import base64
import binascii
import json
import os
from typing import Any

from ..egress.catalog import UNAVAILABLE
from ..egress.policy import EgressPolicy
from .base import (
    LIVE_TOOL_DECLARATIONS,
    TEXT_ONLY_POLICY_REASON,
    AudioOutputBlockedError,
    RealtimeToolCall,
    RealtimeTransport,
    validate_tool_call_to_proposal,
)

OPENAI_REALTIME_WS_BASE = "wss://api.openai.com/v1/realtime"


class OpenAIRealtimeClient(RealtimeTransport):
    """Builds and parses OpenAI Realtime WebSocket events with strict text-only replies."""

    vendor = "openai"

    def __init__(
        self,
        model: str = "",
        key_env: str = "OPENAI_API_KEY",
        *,
        egress_policy: EgressPolicy | None = None,
        text_only: bool = True,
        dialect: str = "ga",
    ) -> None:
        if not text_only:
            raise AudioOutputBlockedError("Canopy enforces text-only replies; audio output is disabled")
        if dialect not in ("ga", "v1"):
            raise ValueError("Unknown Realtime dialect")
        self.dialect = dialect
        self.model = model
        self.key_env = key_env
        self.egress_policy = egress_policy
        self.text_only = True

    def websocket_url(self) -> str:
        url = f"{OPENAI_REALTIME_WS_BASE}?model={self.model}"
        self.validate_egress(url, self.egress_policy)
        if not self.model or f"{self.vendor}:{self.model.removeprefix('models/')}" in UNAVAILABLE:
            raise ValueError("No compatible live model selected. Choose a new model or ask a written question.")
        return url

    def headers(self) -> dict[str, str]:
        key = os.environ.get(self.key_env)
        if not key:
            raise RuntimeError(f"Missing {self.key_env} for OpenAI Realtime")
        return {"Authorization": f"Bearer {key}", **({"OpenAI-Beta": "realtime=v1"} if self.dialect == "v1" else {})}

    def build_setup_payload(self, system_instruction: str) -> dict[str, Any]:
        tools = [
            {
                "type": "function",
                "name": t["name"],
                "description": t["description"],
                "parameters": t["parameters"],
            }
            for t in LIVE_TOOL_DECLARATIONS
        ]
        turn_detection = {"type": "server_vad", "silence_duration_ms": 380, "interrupt_response": True}
        # Audio is input-only; model replies must be text-only.
        if self.dialect == "v1":
            shape = {"modalities": ["text"], "input_audio_format": "pcm16", "turn_detection": turn_detection}
        else:
            shape = {"type": "realtime", "output_modalities": ["text"], "audio": {"input": {
                "format": {"type": "audio/pcm", "rate": 24_000}, "turn_detection": turn_detection}}}
        return {"type": "session.update", "session": {"instructions": system_instruction, **shape, "tools": tools}}

    def build_audio_payload(self, pcm16: bytes, sample_rate: int = 24_000) -> dict[str, Any]:
        if len(pcm16) % 2 != 0:
            raise ValueError("PCM16 audio payload must have an even byte length")
        return {
            "type": "input_audio_buffer.append",
            "audio": base64.b64encode(pcm16).decode("ascii"),
        }

    def build_frame_payload(self, jpeg: bytes) -> dict[str, Any]:
        b64 = base64.b64encode(jpeg).decode("ascii")
        return {
            "type": "conversation.item.create",
            "item": {
                "type": "message",
                "role": "user",
                "content": [
                    {"type": "input_image", "image_url": f"data:image/jpeg;base64,{b64}"}
                ],
            },
        }

    def build_cancel_payload(self) -> dict[str, Any]:
        return {"type": "response.cancel"}

    def build_tool_response_payload(self, call_id: str, name: str, result: dict[str, Any]) -> dict[str, Any]:
        return {
            "type": "conversation.item.create",
            "item": {
                "type": "function_call_output",
                "call_id": call_id,
                "output": json.dumps(result, separators=(",", ":")),
            },
        }

    def parse_server_event(self, event: dict[str, Any]) -> dict[str, Any]:
        ev_type = str(event.get("type", ""))
        if ev_type == "session.updated":
            return {"kind": "ready", "text_only": True, "playback_allowed": False}
        if ev_type == "input_audio_buffer.speech_started":
            return {"kind": "barge_in", "reason": "speech_started", "playback_allowed": False}
        if ev_type == "response.cancelled":
            return {"kind": "cancelled", "reason": "response_cancelled", "playback_allowed": False}
        if ev_type in {"response.audio.delta", "response.output_audio.delta"}:
            raw_delta = event.get("delta", "")
            dropped = 0
            if isinstance(raw_delta, str) and raw_delta:
                try:
                    dropped = len(base64.b64decode(raw_delta))
                except (binascii.Error, ValueError):
                    dropped = len(raw_delta)
            return {
                "kind": "audio_blocked",
                "audio_pcm": b"",
                "audio_blocked": True,
                "dropped_audio_bytes": dropped,
                "playback_allowed": False,
                "reason": TEXT_ONLY_POLICY_REASON,
            }
        if ev_type in {"response.output_text.delta", "response.text.delta",
                       "response.output_audio_transcript.delta", "response.audio_transcript.delta"}:
            return {
                "kind": "text",
                "text": str(event.get("delta", "")),
                "source": "audio_transcript" if "transcript" in ev_type else "text",
                "playback_allowed": False,
            }
        if ev_type == "response.function_call_arguments.done":
            raw_args = event.get("arguments", "{}")
            if isinstance(raw_args, str):
                try:
                    parsed = json.loads(raw_args)
                except ValueError as exc:
                    return {
                        "kind": "error",
                        "code": "invalid_tool_arguments",
                        "message": f"Malformed function call arguments: {exc}",
                        "playback_allowed": False,
                    }
            elif isinstance(raw_args, dict):
                parsed = dict(raw_args)
            else:
                return {
                    "kind": "error",
                    "code": "invalid_tool_arguments",
                    "message": "Function call arguments must be a JSON object",
                    "playback_allowed": False,
                }
            if not isinstance(parsed, dict):
                return {
                    "kind": "error",
                    "code": "invalid_tool_arguments",
                    "message": "Decoded function call arguments must be a JSON object",
                    "playback_allowed": False,
                }
            call = RealtimeToolCall(
                call_id=str(event.get("call_id", "")),
                name=str(event.get("name", "")),
                arguments=parsed,
            )
            proposal = validate_tool_call_to_proposal(call)
            return {
                "kind": "tool_calls",
                "calls": [call],
                "proposals": [proposal],
                "executable": False,
                "playback_allowed": False,
            }
        if ev_type == "error":
            err = event.get("error") if isinstance(event.get("error"), dict) else {}
            return {
                "kind": "error",
                "code": err.get("code"),
                "message": str(err.get("message", "")),
                "playback_allowed": False,
            }
        return {"kind": "unknown", "playback_allowed": False}
