"""Google Gemini Live API (BidiGenerateContent) WebSocket client (text-only replies, audio-in only)."""

from __future__ import annotations

import base64
import binascii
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

GEMINI_LIVE_WS_BASE = (
    "wss://generativelanguage.googleapis.com/ws/"
    "google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
)


class GeminiLiveClient(RealtimeTransport):
    """Builds and parses Gemini Live API BidiGenerateContent frames with strict text-only replies."""

    vendor = "gemini"

    def __init__(
        self,
        model: str = "",
        key_env: str = "GEMINI_API_KEY",
        *,
        egress_policy: EgressPolicy | None = None,
        text_only: bool = True,
    ) -> None:
        if not text_only:
            raise AudioOutputBlockedError("Canopy enforces text-only replies; audio output is disabled")
        self.model = model
        self.key_env = key_env
        self.egress_policy = egress_policy
        self.text_only = True

    def websocket_url(self) -> str:
        self.validate_egress(GEMINI_LIVE_WS_BASE, self.egress_policy)
        if not self.model or f"{self.vendor}:{self.model.removeprefix('models/')}" in UNAVAILABLE:
            raise ValueError("No compatible live model selected. Choose a new model or ask a written question.")
        key = os.environ.get(self.key_env)
        if not key:
            raise RuntimeError(f"Missing {self.key_env} for Gemini Live")
        return f"{GEMINI_LIVE_WS_BASE}?key={key}"

    def build_setup_payload(self, system_instruction: str) -> dict[str, Any]:
        if not self.model:
            raise ValueError("Live hints require a model with text-only replies. Ask a written question instead.")
        model_path = self.model if self.model.startswith("models/") else f"models/{self.model}"
        return {
            "setup": {
                "model": model_path,
                "generationConfig": {
                    # Strictly written responses only; audio output is forbidden.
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
        if len(pcm16) % 2 != 0:
            raise ValueError("PCM16 audio payload must have an even byte length")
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

    def build_cancel_payload(self) -> dict[str, Any]:
        return {"clientContent": {"turnComplete": True}}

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
            return {"kind": "ready", "text_only": True, "playback_allowed": False}

        if "toolCallCancellation" in event:
            raw_ids = (event.get("toolCallCancellation") or {}).get("ids") or []
            return {
                "kind": "cancelled",
                "cancelled_ids": [str(cid) for cid in raw_ids],
                "playback_allowed": False,
            }

        if "goAway" in event:
            return {
                "kind": "go_away",
                "time_left": (event.get("goAway") or {}).get("timeLeft"),
                "playback_allowed": False,
            }

        if "error" in event:
            err = event.get("error") if isinstance(event.get("error"), dict) else {}
            return {
                "kind": "error",
                "code": err.get("code") or err.get("status") or "provider_error",
                "message": str(err.get("message", "")),
                "playback_allowed": False,
            }

        if "toolCall" in event:
            calls: list[RealtimeToolCall] = []
            proposals = []
            for fc in event["toolCall"].get("functionCalls", []):
                args = fc.get("args")
                call = RealtimeToolCall(
                    call_id=str(fc.get("id", "")),
                    name=str(fc.get("name", "")),
                    arguments=dict(args) if isinstance(args, dict) else {},
                )
                calls.append(call)
                proposals.append(validate_tool_call_to_proposal(call))
            return {
                "kind": "tool_calls",
                "calls": calls,
                "proposals": proposals,
                "executable": False,
                "playback_allowed": False,
            }

        if "serverContent" in event:
            sc = event["serverContent"]
            if sc.get("interrupted"):
                return {"kind": "interrupted", "reason": "server_interrupted", "playback_allowed": False}
            texts: list[str] = []
            dropped_audio_bytes = 0
            audio_blocked = False
            for part in sc.get("modelTurn", {}).get("parts", []):
                if "text" in part:
                    texts.append(str(part["text"]))
                inline = part.get("inlineData")
                if inline and str(inline.get("mimeType", "")).lower().startswith("audio/"):
                    audio_blocked = True
                    raw_data = inline.get("data", "")
                    if isinstance(raw_data, str) and raw_data:
                        try:
                            dropped_audio_bytes += len(base64.b64decode(raw_data))
                        except (binascii.Error, ValueError):
                            dropped_audio_bytes += len(raw_data)
            result: dict[str, Any] = {
                "kind": "content",
                "text": "".join(texts),
                "audio_pcm": b"",
                "audio_blocked": audio_blocked,
                "dropped_audio_bytes": dropped_audio_bytes,
                "playback_allowed": False,
                "turn_complete": bool(sc.get("turnComplete", False)),
            }
            if audio_blocked:
                result["reason"] = TEXT_ONLY_POLICY_REASON
            return result

        return {"kind": "unknown", "playback_allowed": False}
