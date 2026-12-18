"""OpenAI Realtime API WebSocket wire protocol client."""

from __future__ import annotations

import base64
import json
import os
from typing import Any

from .base import LIVE_TOOL_DECLARATIONS, RealtimeToolCall, RealtimeTransport

OPENAI_REALTIME_WS_BASE = "wss://api.openai.com/v1/realtime"


class OpenAIRealtimeClient(RealtimeTransport):
    """Builds and parses OpenAI Realtime WebSocket events including barge-in cancellation."""

    def __init__(self, model: str = "gpt-4o-realtime-preview", key_env: str = "OPENAI_API_KEY") -> None:
        self.model = model
        self.key_env = key_env

    def websocket_url(self) -> str:
        return f"{OPENAI_REALTIME_WS_BASE}?model={self.model}"

    def headers(self) -> dict[str, str]:
        key = os.environ.get(self.key_env)
        if not key:
            raise RuntimeError(f"Missing {self.key_env} for OpenAI Realtime")
        return {
            "Authorization": f"Bearer {key}",
            "OpenAI-Beta": "realtime=v1",
        }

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
        return {
            "type": "session.update",
            "session": {
                "instructions": system_instruction,
                "modalities": ["text"],
                "input_audio_format": "pcm16",
                "turn_detection": {"type": "server_vad", "silence_duration_ms": 380},
                "tools": tools,
            },
        }

    def build_audio_payload(self, pcm16: bytes, sample_rate: int = 24_000) -> dict[str, Any]:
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
            return {"kind": "ready"}
        if ev_type == "input_audio_buffer.speech_started":
            return {"kind": "barge_in"}
        if ev_type in {
            "response.text.delta", "response.output_text.delta",
            "response.audio_transcript.delta", "response.output_audio_transcript.delta",
        }:
            delta = event.get("delta")
            if isinstance(delta, str):
                return {"kind": "text", "text": delta}
        if ev_type == "response.function_call_arguments.done":
            raw_args = event.get("arguments", "{}")
            parsed = json.loads(raw_args) if isinstance(raw_args, str) else dict(raw_args)
            call = RealtimeToolCall(
                call_id=str(event.get("call_id", "")),
                name=str(event.get("name", "")),
                arguments=parsed,
            )
            return {"kind": "tool_calls", "calls": [call]}
        # Even legacy audio or nested response.done payloads must not reach callers.
        return {"kind": "unknown"}
