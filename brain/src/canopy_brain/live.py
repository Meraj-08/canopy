"""Always-on Live Realtime Voice + Screen Session with barge-in and early-start.

Streams partial transcripts and change-gated frames concurrently so Canopy can begin
preparing or executing the first safe step while the user is still finishing their sentence,
while respecting Esc x2 instant stop and human-input takeover priority.
"""

from __future__ import annotations

import time
from collections import deque
from dataclasses import dataclass, field
from enum import Enum
from typing import Any

from .decider import DecisionEngine, DecisionKind
from .instant import match_instant_command


class LiveState(str, Enum):
    IDLE = "idle"
    LISTENING = "listening"
    THINKING = "thinking"
    ACTING = "acting"
    SPEAKING = "speaking"
    STOPPED = "stopped"


@dataclass(slots=True)
class LiveConfig:
    live_provider: str = "gemini-live:gemini-2.5-flash"
    max_fps_active: float = 1.5
    max_fps_idle: float = 0.25
    early_start_min_words: int = 3
    language_hint: str = "auto"  # auto | en | hi


@dataclass(slots=True)
class LiveEvent:
    kind: str  # state | transcript | early_action | barge_in | frame_accepted | frame_dropped
    data: dict[str, Any] = field(default_factory=dict)
    ts: float = field(default_factory=time.time)


class LiveSession:
    """Manages continuous audio + screen frames, speculative early-start, and barge-in."""

    def __init__(self, config: LiveConfig | None = None, decider: DecisionEngine | None = None) -> None:
        self.config = config or LiveConfig()
        self.decider = decider or DecisionEngine("local")
        self.state = LiveState.IDLE
        self._last_frame_ts = 0.0
        self._last_partial = ""
        self._speaking_interrupted = False
        self.events: deque[LiveEvent] = deque(maxlen=256)

    def _emit(self, kind: str, data: dict[str, Any]) -> LiveEvent:
        ev = LiveEvent(kind=kind, data=data)
        self.events.append(ev)
        return ev

    def start(self) -> LiveEvent:
        self._last_frame_ts = 0.0
        self._last_partial = ""
        self.state = LiveState.LISTENING
        self._speaking_interrupted = False
        return self._emit("state", {"state": self.state.value, "provider": self.config.live_provider})

    def stop(self, reason: str = "user_stop") -> LiveEvent:
        self.state = LiveState.STOPPED
        self._last_partial = ""
        self.events.clear()
        self._speaking_interrupted = True
        return self._emit("state", {"state": self.state.value, "reason": reason})

    def on_user_barge_in(self) -> LiveEvent:
        """Immediately halt TTS voice output when the user speaks or touches mouse/keyboard."""
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return self._emit("state", {"state": self.state.value})
        self._speaking_interrupted = True
        self.state = LiveState.LISTENING
        return self._emit("barge_in", {"state": self.state.value})

    def accept_frame(self, seq: int, *, changed: bool = True, fresh_observation: bool = False, now: float | None = None) -> bool:
        """Throttle frame intake by active/idle FPS and change gating."""
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return False
        if not changed:
            self._emit("frame_dropped", {"seq": seq, "reason": "unchanged"})
            return False
        t = time.monotonic() if now is None else now
        fps = self.config.max_fps_active if self.state in {LiveState.LISTENING, LiveState.ACTING} else self.config.max_fps_idle
        min_interval = 1.0 / max(0.1, fps)
        if not fresh_observation and (t - self._last_frame_ts) < min_interval:
            self._emit("frame_dropped", {"seq": seq, "reason": "rate_limited"})
            return False
        self._last_frame_ts = t
        self._emit("frame_accepted", {"seq": seq})
        return True

    async def on_partial_transcript(self, text: str, *, is_final: bool = False) -> LiveEvent:
        """Check if a partial or final utterance is directed at Canopy and eligible for early-start."""
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return self._emit("state", {"state": self.state.value})
        if self.state == LiveState.SPEAKING and text.strip():
            self.on_user_barge_in()

        self._last_partial = text.strip()
        self._emit("transcript", {"text": self._last_partial, "final": is_final})

        words = self._last_partial.split()
        if not is_final and len(words) < self.config.early_start_min_words:
            return self.events[-1]

        decision = await self.decider.decide(DecisionKind.IS_FOR_ME, {"transcript": self._last_partial})
        if self.state in {LiveState.IDLE, LiveState.STOPPED}:
            return self._emit("state", {"state": self.state.value})
        if not decision.answer:
            return self._emit("state", {"state": self.state.value, "ignored_reason": decision.reason})

        instant = match_instant_command(self._last_partial)
        if instant is not None:
            self.state = LiveState.ACTING
            return self._emit(
                "early_action",
                {
                    "intent": instant.intent,
                    "language": instant.language,
                    "commands": [c.raw for c in instant.commands],
                    "spoken_reply": instant.spoken_reply,
                    "final": is_final,
                },
            )

        if is_final:
            self.state = LiveState.THINKING
            return self._emit("state", {"state": self.state.value, "handoff_to_planner": self._last_partial})

        return self.events[-1]
