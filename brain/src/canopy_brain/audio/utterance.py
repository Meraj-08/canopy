"""Semantic utterance endpointing and speculative early-start tracker.

Decides when a user's spoken request is complete enough to prepare a preview (even before the
final STT transcript arrives) and distinguishes trailing conjunctions ("open Safari and...")
from completed commands in both English and Hindi/Hinglish.
"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass
from enum import Enum

from ..multilingual import correction_date


class EndpointState(str, Enum):
    INCOMPLETE = "incomplete"
    SPECULATIVE_READY = "speculative_ready"
    FINAL_READY = "final_ready"
    CORRECTION_NEEDED = "correction_needed"


@dataclass(slots=True, frozen=True)
class EndpointDecision:
    state: EndpointState
    text: str
    reason: str
    silence_ms: float
    reused_speculative: bool = False
    replacement_date: str | None = None


TRAILING_INCOMPLETE_RE = re.compile(
    r"(?:\b(?:and|or|then|to|in|on|for|with|from|the|a|an|my|please|aur|और|को|में|पर|से|के)$)",
    re.IGNORECASE,
)

TERMINAL_PUNCT_RE = re.compile(r"[.?!।]$")


class UtteranceTracker:
    """Tracks partial transcripts, silence duration, speculative dispatch, and final corrections."""

    def __init__(
        self,
        *,
        short_silence_ms: float = 350.0,
        incomplete_silence_ms: float = 950.0,
        speculative_min_words: int = 2,
    ) -> None:
        self.short_silence_ms = short_silence_ms
        self.incomplete_silence_ms = incomplete_silence_ms
        self.speculative_min_words = speculative_min_words

        self._latest_partial: str = ""
        self._last_change_ts: float = 0.0
        self._speculative_sent_text: str | None = None

    def reset(self) -> None:
        self._latest_partial = ""
        self._last_change_ts = 0.0
        self._speculative_sent_text = None

    def on_partial(self, text: str, *, now: float | None = None) -> EndpointDecision:
        t = time.monotonic() if now is None else now
        cleaned = " ".join(text.strip().split())
        if cleaned != self._latest_partial:
            self._latest_partial = cleaned
            self._last_change_ts = t

        if not cleaned:
            return EndpointDecision(EndpointState.INCOMPLETE, "", "empty", 0.0)

        silence_ms = (t - self._last_change_ts) * 1000.0
        words = cleaned.split()
        ends_incomplete = bool(TRAILING_INCOMPLETE_RE.search(cleaned))

        if ends_incomplete:
            if silence_ms >= self.incomplete_silence_ms:
                return EndpointDecision(EndpointState.SPECULATIVE_READY, cleaned, "long_silence_after_conjunction", silence_ms)
            return EndpointDecision(EndpointState.INCOMPLETE, cleaned, "trailing_conjunction", silence_ms)

        if TERMINAL_PUNCT_RE.search(cleaned) and len(words) >= self.speculative_min_words:
            self._speculative_sent_text = cleaned
            return EndpointDecision(EndpointState.SPECULATIVE_READY, cleaned, "terminal_punctuation", silence_ms)

        if len(words) >= self.speculative_min_words and silence_ms >= self.short_silence_ms:
            self._speculative_sent_text = cleaned
            return EndpointDecision(EndpointState.SPECULATIVE_READY, cleaned, "short_silence_endpoint", silence_ms)

        return EndpointDecision(EndpointState.INCOMPLETE, cleaned, "awaiting_more_speech", silence_ms)

    def on_final(self, final_text: str) -> EndpointDecision:
        cleaned = " ".join(final_text.strip().split())
        if not cleaned:
            return EndpointDecision(EndpointState.INCOMPLETE, "", "empty_final", 0.0)

        speculative = self._speculative_sent_text
        self.reset()
        if day := correction_date(cleaned):
            return EndpointDecision(EndpointState.CORRECTION_NEEDED, cleaned,
                                    "date_correction", 0.0, replacement_date=day)
        if speculative is not None:
            norm_spec = speculative.lower().rstrip(".?!।")
            norm_final = cleaned.lower().rstrip(".?!।")
            if norm_spec == norm_final:
                return EndpointDecision(
                    EndpointState.FINAL_READY,
                    cleaned,
                    "matches_speculative",
                    0.0,
                    reused_speculative=True,
                )
            return EndpointDecision(
                EndpointState.CORRECTION_NEEDED,
                cleaned,
                "final_differs_from_speculative",
                0.0,
                reused_speculative=False,
            )

        return EndpointDecision(EndpointState.FINAL_READY, cleaned, "final_transcript", 0.0)
