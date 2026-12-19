"""Fast typed Decision Engine for bounded, parallel agent judgments.

Answers bounded questions (`is_for_me`, `is_step_done`, `is_risky`, `is_plan_stale`,
`verify_evidence`) in milliseconds without waking the heavy planner model.
"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass
from enum import Enum
from typing import Any

from .multilingual import correction_date


class DecisionKind(str, Enum):
    IS_FOR_ME = "is_for_me"
    IS_STEP_DONE = "is_step_done"
    IS_RISKY = "is_risky"
    IS_PLAN_STALE = "is_plan_stale"
    VERIFY_EVIDENCE = "verify_evidence"


@dataclass(slots=True, frozen=True)
class Decision:
    kind: DecisionKind
    answer: bool
    confidence: float
    reason: str
    latency_ms: float
    backend: str = "local"


SIDE_CONVERSATION_RE = re.compile(
    r"^(hey\s+(mom|dad|bro|man|guys)|hold on|one sec|wait a second|excuse me|yeah|uh huh|mm hmm)\b",
    re.IGNORECASE,
)

ACTIONABLE_SPEECH_RE = re.compile(
    r"\b(open|click|type|scroll|move|minimize|maximize|find|search|save|export|draw|highlight|show|guide|undo|stop|close|read|kholo|खोलो|बंद|रखो|हटाओ)\b",
    re.IGNORECASE,
)

HIGH_RISK_TEXT_RE = re.compile(
    r"\b(delete|erase|rm\s+-rf|send\s+(email|message)|transfer|pay|purchase|wire|submit\s+order|drop\s+table)\b",
    re.IGNORECASE,
)


class DecisionEngine:
    """Fast local heuristic + pluggable remote structured decider."""

    def __init__(self, backend: str = "local") -> None:
        self.backend = backend

    async def decide(self, kind: DecisionKind, context: dict[str, Any]) -> Decision:
        t0 = time.perf_counter()

        if kind == DecisionKind.IS_FOR_ME:
            transcript = str(context.get("transcript", "")).strip()
            if not transcript or len(transcript) < 2:
                return self._make(kind, False, 0.99, "empty_transcript", t0)
            if SIDE_CONVERSATION_RE.search(transcript):
                return self._make(kind, False, 0.92, "side_conversation_filtered", t0)
            if correction_date(transcript):
                return self._make(kind, True, 1.0, "date_correction", t0)
            if "canopy" in transcript.lower() or ACTIONABLE_SPEECH_RE.search(transcript):
                return self._make(kind, True, 0.94, "actionable_intent_detected", t0)
            # Short question directed at screen
            if transcript.endswith("?") or len(transcript.split()) >= 3:
                return self._make(kind, True, 0.72, "conversational_request", t0)
            return self._make(kind, False, 0.65, "ambiguous_fragment", t0)

        if kind == DecisionKind.IS_STEP_DONE:
            ok = bool(context.get("ok", False))
            expected = str(context.get("expected", "")).strip().lower()
            observed_text = str(context.get("observed_text", "")).lower()
            if not ok:
                return self._make(kind, False, 0.98, "command_returned_error", t0)
            if expected:
                matched = expected in observed_text
                return self._make(
                    kind,
                    matched,
                    0.96 if matched else 0.88,
                    "expected_evidence_matched" if matched else "expected_evidence_missing",
                    t0,
                )
            return self._make(kind, False, 1.0, "missing_effect_predicate", t0)

        if kind == DecisionKind.IS_RISKY:
            line = str(context.get("line", ""))
            label = str(context.get("element_label", ""))
            combined = f"{line} {label}"
            if HIGH_RISK_TEXT_RE.search(combined):
                return self._make(kind, True, 0.93, "high_risk_pattern_detected", t0)
            return self._make(kind, False, 0.90, "low_risk_local_action", t0)

        if kind == DecisionKind.IS_PLAN_STALE:
            plan_app = str(context.get("plan_app", "")).lower()
            current_app = str(context.get("current_app", "")).lower()
            plan_seq = int(context.get("plan_frame_seq", 0))
            current_seq = int(context.get("current_frame_seq", 0))
            for key in ("revision", "material_revision", "target"):
                if f"plan_{key}" in context and context[f"plan_{key}"] != context.get(f"current_{key}"):
                    return self._make(kind, True, 1.0, f"{key}_changed", t0)
            if plan_app and current_app and plan_app != current_app:
                return self._make(kind, True, 0.97, f"app_changed:{plan_app}->{current_app}", t0)
            if "plan_material_revision" not in context and current_seq - plan_seq > 15:
                return self._make(kind, True, 0.80, "frame_drift_exceeded", t0)
            return self._make(kind, False, 0.91, "screen_context_fresh", t0)

        if kind == DecisionKind.VERIFY_EVIDENCE:
            expected = str(context.get("expect", "")).strip().lower()
            actual = str(context.get("actual", "")).lower()
            if not expected:
                return self._make(kind, True, 0.8, "no_assertion", t0)
            ok = expected in actual
            return self._make(
                kind,
                ok,
                0.98 if ok else 0.95,
                "assertion_verified" if ok else f"assertion_failed:expected={expected!r}",
                t0,
            )

        return self._make(kind, False, 0.5, "unknown_decision_kind", t0)

    def _make(self, kind: DecisionKind, answer: bool, confidence: float, reason: str, t0: float) -> Decision:
        return Decision(
            kind=kind,
            answer=answer,
            confidence=confidence,
            reason=reason,
            latency_ms=round((time.perf_counter() - t0) * 1000.0, 3),
            backend=self.backend,
        )
