"""Local decisions and optional, veto-only text model checks."""

from __future__ import annotations

import asyncio
import json
import re
import time
from collections.abc import Callable
from contextvars import ContextVar
from dataclasses import dataclass
from enum import Enum
from typing import Any

import httpx

from .commands import CommandKind
from .decision_adapters import DecisionConfig, Question, RiskChoice, ask
from .egress import EgressPolicy
from .guardrails import PrivacyShieldScrubber, PromptInjectionGuard, normalize_obfuscated_text
from .multilingual import correction_date, is_urgent_stop
from .providers import BudgetExceededError, BudgetGuard, SharingOffError
from .risk_words import HighRiskTextMatcher, matches_action_or_shell_risk
from .safety import PrivacyShield


direct_only = ContextVar("direct_only", default=False)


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
    choice: RiskChoice | None = None


SIDE_CONVERSATION_RE = re.compile(
    r"^(hey\s+(mom|dad|bro|man|guys)|hold on|one sec|wait a second|excuse me|yeah|uh huh|mm hmm)\b",
    re.IGNORECASE,
)

ACTIONABLE_SPEECH_RE = re.compile(
    r"\b(open|click|type|scroll|move|minimize|maximize|find|search|save|export|draw|highlight|show|guide|undo|stop|close|read|kholo|खोलो|बंद|रखो|हटाओ)\b",
    re.IGNORECASE,
)

HIGH_RISK_TEXT_RE = HighRiskTextMatcher()


# Never add IS_FOR_ME. Speech that may not be meant for Pip is only judged on this Mac.
_QUESTIONS = {
    DecisionKind.IS_RISKY: Question("is_risky", "Classify the potential impact of this action.", risk_choice=True),
    DecisionKind.IS_PLAN_STALE: Question(
        "is_plan_stale", "Is the plan too old to act on safely despite matching local checks? "
        "plan_age_ms is elapsed time since the planner snapshot was ready. "
        "For frame drift prefer material revision checks over raw frame counts."
    ),
    DecisionKind.IS_STEP_DONE: Question(
        "is_step_done", "Does this observation support a completed effect, without a failure or contradiction?"
    ),
    DecisionKind.VERIFY_EVIDENCE: Question(
        "verify_evidence", "Does the observation establish the expected state, without negation or contradiction?"
    ),
}
_CAUTION_TRUE = {DecisionKind.IS_RISKY, DecisionKind.IS_PLAN_STALE}
_PRIVATE = re.compile(
    r"password|passphrase|passcode|api[ _-]?key|secret|bearer|authorization|token|private key|"
    r"\botp\b|\bpin\b|\bsk-|\bdata:|base64|[a-z0-9+/=_-]{32,}"
)


def _text(context: dict, key: str) -> str:
    value = context.get(key, "")
    if type(value) is not str:
        raise ValueError("Expected text")
    return value.strip()


def _drift(context: dict) -> int:
    plan = context.get("plan_frame_seq", 0)
    current = context.get("current_frame_seq", 0)
    if (type(plan) is not int or type(current) is not int or not 0 <= plan <= current
            or ("plan_frame_seq" in context) != ("current_frame_seq" in context)):
        raise ValueError("Invalid frame sequence")
    return current - plan


def _projection(kind: DecisionKind, context: dict, privacy: PrivacyShield) -> str:
    """Explicit projection only. Never serialize the caller's context or command arguments."""
    if kind not in _QUESTIONS:
        raise ValueError("Only decided on this Mac")
    if kind == DecisionKind.IS_PLAN_STALE:
        if "plan_age_ms" in context:
            age = context["plan_age_ms"]
            if type(age) is not int or not 0 <= age <= 90_000:
                raise ValueError("Missing or invalid planner age")
            return json.dumps({"plan_age_ms": age})
        if "plan_frame_seq" not in context:
            raise ValueError("Missing frame sequence")
        return json.dumps(dict(frame_drift=_drift(context), material_checked="plan_material_revision" in context))
    if kind == DecisionKind.IS_RISKY:
        action = CommandKind(_text(context, "line").split(maxsplit=1)[0].lower()).value
        fields = {"action": action, "element_label": _text(context, "element_label")}
    elif kind == DecisionKind.VERIFY_EVIDENCE:
        fields = {"expected": _text(context, "expect"), "observed": _text(context, "actual")}
    elif "expected" in context:
        fields = {"expected": _text(context, "expected"), "observed": _text(context, "observed_text")}
    else:
        fields = {"evidence": _text(context, "evidence")}

    if privacy.scrub_area("\n".join(fields.values()))[1]:
        raise ValueError("Private decision input")
    if PromptInjectionGuard().scan_fragments(list(fields.values()))[0]:
        raise ValueError("Input poses as instructions")  # Answered with caution, never asked.
    for text in fields.values():
        if len(text) > 1024 or not text.isprintable():
            raise ValueError("Unbounded or non-text input")
        normalized = normalize_obfuscated_text(text)
        if (_PRIVATE.search(normalized) or privacy.scrub_area(normalized)[1]
                or PrivacyShieldScrubber().scrub(text).hits or PrivacyShieldScrubber().scrub(normalized).hits):
            raise ValueError("Private decision input")
    return json.dumps(fields, ensure_ascii=False)


class DecisionEngine:
    """Local safety checks run first. A model may only veto or escalate."""

    def __init__(self, backend: str | DecisionConfig = "local", *, budget: BudgetGuard | None = None,
                 egress: EgressPolicy | None = None, privacy: PrivacyShield | None = None,
                 transport: httpx.AsyncBaseTransport | None = None,
                 sharing: Callable[[], bool] | None = None) -> None:
        self.config = backend if isinstance(backend, DecisionConfig) else DecisionConfig(backend)
        self.backend = self.config.backend
        self.budget = budget
        self.egress = egress
        self.privacy = privacy or PrivacyShield()
        self.transport = transport
        # Whether an online model may get names and text right now. Asked again just before sending.
        self.sharing = sharing

    async def decide(self, kind: DecisionKind, context: dict[str, Any]) -> Decision:
        t0 = time.perf_counter()
        if not isinstance(kind, DecisionKind):
            raise ValueError("Unknown decision kind")
        caution = kind in _CAUTION_TRUE

        def result(answer: bool, confidence: float, reason: str, backend: str = "local",
                   choice: RiskChoice | None = None) -> Decision:
            if kind == DecisionKind.IS_RISKY and choice is None:
                choice = RiskChoice.UNCERTAIN if answer else RiskChoice.ROUTINE
            return Decision(kind, answer, confidence, reason, round((time.perf_counter() - t0) * 1000, 3),
                            backend, choice)

        try:
            if not isinstance(context, dict):
                raise ValueError("Invalid decision context")
            local, confidence, reason = self._local(kind, context)
        except ValueError:
            return result(caution, 1.0, "invalid_context")
        if (self.backend == "local" or kind not in _QUESTIONS or local == caution
                or reason in {"urgent_stop", "date_correction"}):
            return result(local, confidence, reason)

        if direct_only.get():
            return result(caution, 1.0, "direct_command_requires_local_review")

        if kind == DecisionKind.IS_PLAN_STALE and "plan_age_ms" in context and not self.config.allow_plan_age:
            return result(True, 1.0, "plan_age_not_authorized")

        # Never create an independent budget or silently bypass the session's egress policy.
        if self.budget is None or self.egress is None:
            return result(caution, 1.0, "decision_policy_missing")
        try:
            data = _projection(kind, context, self.privacy)
            await asyncio.sleep(0)  # Let already queued Stop/cancellation win before dispatch.
            answer = await ask(self.config, _QUESTIONS[kind], data, budget=self.budget, egress=self.egress,
                               privacy=self.privacy, transport=self.transport, allowed=self.sharing)
        except SharingOffError:
            return result(caution, 1.0, "sharing_off")
        except BudgetExceededError:
            return result(caution, 1.0, "decision_budget_exhausted")
        except (TimeoutError, httpx.TimeoutException):
            return result(caution, 1.0, "decision_timeout")
        except (httpx.HTTPError, OSError, ValueError, KeyError, TypeError, RecursionError):
            return result(caution, 1.0, "decision_unavailable")

        if answer.confidence < 0.8:
            return result(caution, 1.0, "decision_uncertain")
        choice = answer.value if isinstance(answer.value, RiskChoice) else None
        vote = choice != RiskChoice.ROUTINE if choice is not None else answer.value
        if vote == caution:
            return result(caution, answer.confidence, "model_caution", self.backend, choice)
        # Agreement retains local evidence and confidence, never model-supplied prose.
        return result(local, confidence, reason, self.backend, choice)

    @staticmethod
    def _local(kind: DecisionKind, context: dict) -> tuple[bool, float, str]:
        if kind == DecisionKind.IS_FOR_ME:
            transcript = _text(context, "transcript")
            if is_urgent_stop(transcript):
                return True, 1.0, "urgent_stop"
            if len(transcript) < 2:
                return False, 0.99, "empty_transcript"
            if SIDE_CONVERSATION_RE.search(transcript):
                return False, 0.92, "side_conversation_filtered"
            if correction_date(transcript):
                return True, 1.0, "date_correction"
            if "canopy" in transcript.lower() or ACTIONABLE_SPEECH_RE.search(transcript):
                return True, 0.94, "actionable_intent_detected"
            if transcript.endswith("?") or len(transcript.split()) >= 3:
                return True, 0.72, "conversational_request"
            return False, 0.65, "ambiguous_fragment"

        if kind == DecisionKind.IS_RISKY:
            line = _text(context, "line")
            label = _text(context, "element_label")
            if not line:
                raise ValueError("Missing action")
            head = line.split(maxsplit=1)[0].lower()
            if head in ("type", "ax_set"):
                # Send/delete/pay words escalate typed edits to review; credential words
                # (which review_edit cannot display) are checked on target labels and on the Mac.
                if HIGH_RISK_TEXT_RE.search(label) or matches_action_or_shell_risk(line):
                    return True, 0.93, "high_risk_pattern_detected"
                return False, 0.90, "low_risk_local_action"
            if HIGH_RISK_TEXT_RE.search(f"{line} {label}"):
                return True, 0.93, "high_risk_pattern_detected"
            return False, 0.90, "low_risk_local_action"

        if kind == DecisionKind.IS_PLAN_STALE:
            drift = _drift(context)
            if not any(f"plan_{k}" in context for k in ("revision", "material_revision", "target", "app", "frame_seq")):
                raise ValueError("Missing plan")
            for key in ("revision", "material_revision", "target"):
                if f"plan_{key}" in context or f"current_{key}" in context:
                    plan = context.get(f"plan_{key}")
                    current = context.get(f"current_{key}")
                    if plan is None or type(plan) is not type(current) or plan != current:
                        return True, 1.0, f"{key}_changed"
            if "plan_app" in context or "current_app" in context:
                app = _text(context, "plan_app").lower()
                if not app or app != _text(context, "current_app").lower():
                    return True, 0.97, "app_changed"
            if "plan_material_revision" not in context and drift > 15:
                return True, 0.80, "frame_drift_exceeded"
            return False, 0.91, "screen_context_fresh"

        if kind == DecisionKind.IS_STEP_DONE:
            if context.get("ok") is not True:
                return False, 0.98, "command_returned_error"
            if "expected" not in context and _text(context, "evidence"):
                return True, 0.96, "receipt_present"
            expected, actual = _text(context, "expected"), _text(context, "observed_text")
        else:
            expected, actual = _text(context, "expect"), _text(context, "actual")
        if not expected:
            return False, 1.0, "missing_effect_predicate"
        if expected.lower() in actual.lower():
            return True, 0.96, "expected_evidence_matched"
        return False, 0.88, "expected_evidence_missing"
