"""Google Gemini Live API (BidiGenerateContent) WebSocket wire protocol client."""

from __future__ import annotations

import base64
import os
from typing import Any

from .base import LIVE_TOOL_DECLARATIONS, RealtimeToolCall, RealtimeTransport

GEMINI_LIVE_WS_BASE = (
    "wss://generativelanguage.googleapis.com/ws/"
    "google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
)


class GeminiLiveClient(RealtimeTransport):
    """Builds and parses Gemini Live API BidiGenerateContent JSON frames."""

    def __init__(self, model: str = "gemini-2.5-flash", key_env: str = "GEMINI_API_KEY") -> None:
        self.model = model
        self.key_env = key_env

    def websocket_url(self) -> str:
        key = os.environ.get(self.key_env)
        if not key:
            raise RuntimeError(f"Missing {self.key_env} for Gemini Live")
        return f"{GEMINI_LIVE_WS_BASE}?key={key}"

    def build_setup_payload(self, system_instruction: str) -> dict[str, Any]:
        model_path = self.model if self.model.startswith("models/") else f"models/{self.model}"
        return {
            "setup": {
                "model": model_path,
                "generationConfig": {
                    "responseModalities": ["TEXT"],
                    "temperature": 0.2,
                },
                "systemInstruction": {
                    "parts": [{"text": system_instruction}],
                },
                "tools": [{"functionDeclarations": LIVE_TOOL_DECLARATIONS}],
            }
        }

    def build_audio_payload(self, pcm16: bytes, sample_rate: int = 24_000) -> dict[str, Any]:
        return {
            "realtimeInput": {
                "mediaChunks": [
                    {
                        "mimeType": f"audio/pcm;rate={sample_rate}",
                        "data": base64.b64encode(pcm16).decode("ascii"),
                    }
                ]
            }
        }

    def build_frame_payload(self, jpeg: bytes) -> dict[str, Any]:
        return {
            "realtimeInput": {
                "mediaChunks": [
                    {
                        "mimeType": "image/jpeg",
                        "data": base64.b64encode(jpeg).decode("ascii"),
                    }
                ]
            }
        }

    def build_tool_response_payload(self, call_id: str, name: str, result: dict[str, Any]) -> dict[str, Any]:
        return {
            "toolResponse": {
                "functionResponses": [
                    {
                        "id": call_id,
                        "name": name,
                        "response": result,
                    }
                ]
            }
        }

    def parse_server_event(self, event: dict[str, Any]) -> dict[str, Any]:
        if "setupComplete" in event:
            return {"kind": "ready"}

        if "toolCall" in event:
            calls = [
                RealtimeToolCall(
                    call_id=str(fc.get("id", "")),
                    name=str(fc.get("name", "")),
                    arguments=dict(fc.get("args") or {}),
                )
                for fc in event["toolCall"].get("functionCalls", [])
            ]
            return {"kind": "tool_calls", "calls": calls}

        if "serverContent" in event:
            sc = event["serverContent"]
            if sc.get("interrupted"):
                return {"kind": "interrupted"}
            texts: list[str] = []
            for part in sc.get("modelTurn", {}).get("parts", []):
                # Never decode inline audio or expose a model's private thought parts.
                if isinstance(part, dict) and not part.get("thought") and isinstance(part.get("text"), str):
                    texts.append(part["text"])
            # Preserve a legacy peer's written output transcript without
            # treating the user's input transcript as an assistant reply.
            transcript = sc.get("outputTranscription")
            if not texts and isinstance(transcript, dict) and isinstance(transcript.get("text"), str):
                texts.append(transcript["text"])
            return {
                "kind": "content",
                "text": "".join(texts),
                "turn_complete": bool(sc.get("turnComplete", False)),
            }

        return {"kind": "unknown"}
