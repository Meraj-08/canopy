"""Safe, reversible preliminary action extraction, stabilization, and idempotent handoff.

Allows Canopy to begin strictly safe, reversible preliminary steps (focusing/opening
a named app, scrolling or toggling a read-only view, focusing an observed search
field, or pre-scanning the target window) from stabilized partial speech while
enforcing strict safety invariants:
- Never execute irreversible, destructive, text-modifying, or approval-requiring
  actions from partial speech.
- Immediately cancel/supersede preliminary work on mid-utterance Stop or
  English/Hindi/Hinglish correction.
- Never duplicate a verified preliminary action when the final transcript arrives.
"""

from __future__ import annotations

import re
import shlex
import time
from collections.abc import Mapping
from dataclasses import dataclass, field
from enum import Enum

from .commands import VIEW_COMMAND, Command, CommandKind, parse_command
from .decider import HIGH_RISK_TEXT_RE
from .goal_check import APP_NAMES
from .instant import APP_ALIASES, only_refuses_open, open_conflicts_with_request
from .instant_shortcuts import match_scoped_instant
from .multilingual import (
    ambiguous_relative_date,
    correction_date,
    detect_language,
    is_urgent_stop,
    split_wake_prefix,
)
from .protocol import AXElement, ExecutionMode
from .risk_words import contains_risk_category, is_consequential_request, matches_confirm_label
from .safety import DANGEROUS_TEXT_PATTERNS, SENSITIVE_APP_NAMES, PrivacyShield


class PreliminaryKind(str, Enum):
    OPEN_APP = "open_app"
    SCROLL = "scroll"
    VIEW_NAV = "view_nav"
    FOCUS = "focus"
    PRE_SCAN = "pre_scan"


class PreliminaryStatus(str, Enum):
    INCOMPLETE = "incomplete"
    READY = "ready"
    REFUSED = "refused"
    CORRECTION = "correction"
    STOP = "stop"


REVERSIBLE_COMMAND_KINDS: frozenset[CommandKind] = frozenset({
    CommandKind.OPEN,
    CommandKind.SCROLL,
    CommandKind.FOCUS,
    CommandKind.MOVE_WINDOW,
    CommandKind.MAXIMIZE,
    CommandKind.MINIMIZE,
    CommandKind.INSPECT,
    CommandKind.VERIFY,
})

_BROWSER_APPS: frozenset[str] = frozenset({
    "com.apple.safari",
    "com.google.chrome",
    "org.mozilla.firefox",
    "company.thebrowser.browser",
    "com.microsoft.edgemac",
    "com.brave.browser",
    "safari",
    "google chrome",
    "chrome",
})

_PROTECTED_APPS: frozenset[str] = SENSITIVE_APP_NAMES | frozenset({
    "terminal",
    "com.apple.terminal",
    "localhost",
})

_CLAUSE_SPLIT_RE = re.compile(
    r"\s*(?:[,;।]|\b(?:and|then|aur|phir)\b|और|फिर)\s*",
    re.IGNORECASE,
)
_OPEN_TO_SPLIT_RE = re.compile(
    r"^((?:please\s+|कृपया\s+)?(?:open|launch|start|switch\s+to|go\s+to|focus)\s+[a-zA-Z0-9 ]+?)\s+to\s+(.+)$",
    re.IGNORECASE,
)
_OPEN_EN_RE = re.compile(
    r"^(?:please\s+)?(?:open|launch|start|focus|switch\s+to|go\s+to)\s+(.+)$",
    re.IGNORECASE,
)
_OPEN_HI_RE = re.compile(
    r"^(?:कृपया\s+)?(.+?)\s+(?:खोलो|खोल\s+दो|चालू\s+करो|kholo|khol\s+do|chalu\s+karo|open\s+karo)$",
    re.IGNORECASE,
)
_FOCUS_RE = re.compile(
    r"^(?:please\s+)?(?:focus|go\s+to|select)\s+(?:the\s+)?([a-zA-Z0-9 ]+?)(?:\s+(?:bar|field|box))?$",
    re.IGNORECASE,
)
_READ_ONLY_LOOKUP_RE = re.compile(
    r"^(?:please\s+|कृपया\s+)?(?:"
    r"(?:find|search|read|show|check|look|inspect|summarize|list|tell\s+me|what(?:'s|\s+is))\b|"
    r"(?:देखो|दिखाओ|ढूँढो|ढूंढो|खोजो|पढ़ो|बताओ|dekho|dikhao|dhundho|khojo|batao)\b"
    r")",
    re.IGNORECASE,
)
_MID_CORRECTION_RE = re.compile(
    r"(?:^|[,;\s])(?:actually|instead|wait\s+no|never\s*mind|scratch\s+that|change\s+that|sorry|"
    r"darasal|nahi|nahin|mat|badal\s+do|दरअसल|नहीं|मत|बदल\s+दो)(?=$|[,;\s.!।])|"
    r"^(?:no|nope)[,\s]|"
    r"\b(?:don't|do\s+not|dont|never)\b",
    re.IGNORECASE,
)
_DICTATION_OR_WRITE_RE = re.compile(
    r"^(?:(?:please[, ]+)?(?:dictate|type|write|insert|enter|compose|draft)|लिखो|लिखिए|likho|likh\s+do)\b",
    re.IGNORECASE,
)
_CREATION_RE = re.compile(
    r"\b(?:create|make|new)\s+(?:a\s+)?(?:new\s+)?(?:blank\s+)?(?:document|doc|file|note|folder|email|message)\b",
    re.IGNORECASE,
)
_BYSTANDER_RE = re.compile(
    r"^(?:(?:hey |hi )?(?:mom|dad|guys|bro|everyone)|माँ|मां|पापा|दोस्तों|mummy|papa|yaar)(?=$|[\s,.!?।])",
    re.IGNORECASE,
)
_UNCERTAIN_RE = re.compile(
    r"^(?:maybe|perhaps|i think|शायद|shayad|शायद ही)(?=$|[\s,.!?।])|"
    r"\[(?:noise|inaudible|unclear|music|silence)\]|…|\.\.\.",
    re.IGNORECASE,
)
_UNRESOLVED_OPEN_RE = re.compile(
    r"^(?:it|this|that|something|anything|whatever|the\s+(?:app|window|file|thing)|इसे|ये|वो|यह|वह|isko|usko)$",
    re.IGNORECASE,
)
_SCROLL_CLAUSES: dict[str, tuple[str, int, str]] = {
    "scroll down": ("scroll_down", -420, "scroll up"),
    "page down": ("scroll_down", -420, "scroll up"),
    "scroll down a bit": ("scroll_down", -210, "scroll up a bit"),
    "नीचे स्क्रॉल करो": ("scroll_down", -420, "ऊपर स्क्रॉल करो"),
    "नीचे थोड़ा स्क्रॉल करो": ("scroll_down", -210, "ऊपर थोड़ा स्क्रॉल करो"),
    "neeche scroll karo": ("scroll_down", -420, "oopar scroll karo"),
    "neeche thoda scroll karo": ("scroll_down", -210, "oopar thoda scroll karo"),
    "scroll up": ("scroll_up", 420, "scroll down"),
    "page up": ("scroll_up", 420, "scroll down"),
    "scroll up a bit": ("scroll_up", 210, "scroll down a bit"),
    "ऊपर स्क्रॉल करो": ("scroll_up", 420, "नीचे स्क्रॉल करो"),
    "ऊपर थोड़ा स्क्रॉल करो": ("scroll_up", 210, "नीचे थोड़ा स्क्रॉल करो"),
    "oopar scroll karo": ("scroll_up", 420, "neeche scroll karo"),
    "oopar thoda scroll karo": ("scroll_up", 210, "neeche thoda scroll karo"),
}


def is_reversible_command(cmd: Command) -> bool:
    """Return True only when ``cmd`` is strictly reversible or read-only inspection."""
    if cmd.kind in REVERSIBLE_COMMAND_KINDS:
        return True
    if cmd.kind == CommandKind.MENU:
        return cmd.args.get("target") == "View" and bool(VIEW_COMMAND.fullmatch(cmd.args.get("value", "")))
    if cmd.kind == CommandKind.PRESS:
        keys = str(cmd.args.get("keys", "")).lower()
        return keys in {"cmd+[", "cmd+]"}
    if cmd.kind == CommandKind.SELECT:
        return False
    return False


def is_partial_stop(text: str) -> bool:
    """Return True when the whole partial or its trailing clause is an urgent stop."""
    if is_urgent_stop(text, is_final=False):
        return True
    body, _ = split_wake_prefix(text)
    if "," in body or ";" in body:
        tail = re.split(r"[,;]", body)[-1].strip()
        if tail and is_urgent_stop(tail, is_final=False):
            return True
    return False


def detect_partial_correction(text: str) -> bool:
    """Return True when a partial or final utterance contains a correction or negation cue."""
    body, _ = split_wake_prefix(text)
    clean = " ".join(body.replace("’", "'").split()).rstrip(" .,!।")
    if not clean:
        return False
    if _MID_CORRECTION_RE.search(clean):
        return True
    if correction_date(clean) or ambiguous_relative_date(clean):
        return True
    if only_refuses_open(clean):
        return True
    return False


def _is_protected_app(name: str | None) -> bool:
    if not name:
        return False
    low = name.strip().casefold()
    resolved = APP_NAMES.get(name, name).strip().casefold()
    return any(p in low or p in resolved for p in _PROTECTED_APPS)


def _split_leading_clause(body: str) -> tuple[str, str, bool]:
    """Return `(leading_clause, trailing_text, has_delimiter)`."""
    clean = " ".join(body.strip().split())
    if not clean:
        return "", "", False
    # Check trailing conjunction first ("Canopy, open Safari and")
    parts = _CLAUSE_SPLIT_RE.split(clean, maxsplit=1)
    if len(parts) > 1:
        return parts[0].strip(" .,!।"), parts[1].strip(), True
    if m := _OPEN_TO_SPLIT_RE.fullmatch(clean):
        return m.group(1).strip(" .,!।"), m.group(2).strip(), True
    return clean.strip(" .,!।"), "", False


def _resolve_open_target(clause: str) -> tuple[str | None, str | None]:
    """Return `(resolved_app, refusal_reason)` for an open/focus-app clause."""
    low = clause.lower().strip(".!?,।")
    raw_target: str | None = None
    if m := _OPEN_EN_RE.fullmatch(low):
        raw_target = m.group(1).strip()
    elif m := _OPEN_HI_RE.fullmatch(clause.strip(".!?,।")):
        raw_target = m.group(1).strip()
    if not raw_target:
        return None, None
    raw_target = re.sub(r"\s+app$", "", raw_target, flags=re.IGNORECASE).strip()
    if _UNRESOLVED_OPEN_RE.fullmatch(raw_target):
        return None, "unresolved_target"
    if _is_protected_app(raw_target):
        return None, "protected_app"
    resolved = APP_ALIASES.get(raw_target.lower())
    if not resolved:
        return None, None
    if _is_protected_app(resolved):
        return None, "protected_app"
    return resolved, None


def _is_unsafe_partial_intent(clause: str, full_body: str) -> str | None:
    """Return a non-empty refusal reason if the intent is irreversible, destructive, text-modifying, or approval-requiring."""
    for name, pat in DANGEROUS_TEXT_PATTERNS:
        if pat.search(full_body):
            return f"dangerous_text:{name}"
    if _DICTATION_OR_WRITE_RE.match(clause):
        return "text_modifying"
    if _CREATION_RE.search(clause):
        return "text_modifying"
    if HIGH_RISK_TEXT_RE.search(clause):
        return "irreversible_or_risky"
    if contains_risk_category(clause, "delete", "send", "pay", "password"):
        return "irreversible_or_risky"
    if is_consequential_request(clause) or matches_confirm_label(clause):
        return "approval_requiring"
    if re.search(
        r"\b(?:draw|sketch|handwrite|ink|stroke|annotate|highlight|cross_drag|visual_act|mouse_hold|"
        r"right\s+click|double\s+click|triple\s+click)\b",
        clause,
        re.IGNORECASE,
    ):
        return "irreversible_or_risky"
    if re.match(r"^(?:please\s+)?(?:press|click|tap|drag|save|delete|remove|trash|close|quit|minimize|maximize|move)\b",
                clause, re.IGNORECASE):
        return "not_preliminary_safe"
    return None


@dataclass(frozen=True, slots=True)
class PreliminaryAction:
    kind: PreliminaryKind
    intent: str
    command: Command
    target_app: str | None
    opposite_command: str | None
    clause: str
    dedupe_key: tuple[str, ...]
    language: str
    read_only: bool
    spoken_command: str = ""


@dataclass(frozen=True, slots=True)
class PreliminaryAssessment:
    status: PreliminaryStatus
    action: PreliminaryAction | None = None
    reason: str = ""
    language: str = "en"
    delimited: bool = False


@dataclass(frozen=True, slots=True)
class PreliminaryReceipt:
    action: PreliminaryAction
    verified: bool
    target_bundle: str | None = None
    speech_start_ns: int | None = None
    first_action_ns: int | None = None
    cmd_id: str | None = None
    evidence: str = ""
    retracted: bool = False
    superseded: bool = False


@dataclass(frozen=True, slots=True)
class FinalHandoff:
    already_satisfied: bool
    retract_previous: bool
    opposite_command: str | None
    deduplicated_actions: tuple[PreliminaryAction, ...]
    remaining_text: str
    reason: str


def extract_preliminary_action(
    transcript: str,
    *,
    mode: ExecutionMode = ExecutionMode.DRIVE,
    active_app: str | None = None,
    elements: Mapping[int, AXElement] | None = None,
    dictating: bool = False,
    lesson_active: bool = False,
    push_to_talk: bool = False,
    require_wake: bool = True,
    allow_prescan: bool = True,
) -> PreliminaryAssessment:
    """Identify a strictly safe, reversible preliminary action from a partial transcript."""
    if not isinstance(transcript, str) or not transcript.strip():
        return PreliminaryAssessment(PreliminaryStatus.INCOMPLETE, reason="empty")

    body, awake = split_wake_prefix(transcript)
    lang = detect_language(body or transcript)

    if is_partial_stop(transcript):
        return PreliminaryAssessment(PreliminaryStatus.STOP, reason="urgent_stop", language=lang)

    if detect_partial_correction(transcript):
        return PreliminaryAssessment(PreliminaryStatus.CORRECTION, reason="mid_utterance_correction", language=lang)

    if PrivacyShield().scrub_request(transcript)[1]:
        return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason="private_request", language=lang)

    clean_full = " ".join(body.split()).rstrip(" .,!।")
    if not clean_full:
        return PreliminaryAssessment(PreliminaryStatus.INCOMPLETE, reason="awaiting_command", language=lang)

    if dictating or lesson_active or _BYSTANDER_RE.search(clean_full) or _UNCERTAIN_RE.search(body):
        return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason="context_blocked", language=lang)

    if require_wake and not (awake or push_to_talk):
        return PreliminaryAssessment(PreliminaryStatus.INCOMPLETE, reason="voice_gate_closed", language=lang)

    if mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE):
        return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason="mode_cannot_act", language=lang)

    leading, trailing, delimited = _split_leading_clause(body)
    if not leading:
        return PreliminaryAssessment(PreliminaryStatus.INCOMPLETE, reason="empty_clause", language=lang)

    # 1. Scroll (strictly bounded, reversible with exact opposite)
    low_leading = leading.lower().strip(".!?,।")
    if scroll_spec := _SCROLL_CLAUSES.get(low_leading):
        for name, pat in DANGEROUS_TEXT_PATTERNS:
            if pat.search(clean_full):
                return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason=f"dangerous_text:{name}", language=lang)
        intent, dy, opposite = scroll_spec
        cmd = parse_command(f"scroll 640 400 0 {dy}")
        assert cmd is not None
        return PreliminaryAssessment(
            PreliminaryStatus.READY,
            PreliminaryAction(
                kind=PreliminaryKind.SCROLL,
                intent=intent,
                command=cmd,
                target_app=active_app,
                opposite_command=opposite,
                clause=leading,
                dedupe_key=("scroll", str(dy)),
                language=lang,
                read_only=False,
                spoken_command=low_leading,
            ),
            reason="safe_reversible_scroll",
            language=lang,
            delimited=delimited,
        )

    # 2. Open / Focus named app
    app_name, open_refusal = _resolve_open_target(leading)
    if open_refusal:
        return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason=open_refusal, language=lang)
    if app_name is not None:
        if open_conflicts_with_request(clean_full, app_name):
            return PreliminaryAssessment(PreliminaryStatus.CORRECTION, reason="conflicting_open", language=lang)
        if mode == ExecutionMode.BACKGROUND:
            if active_app and APP_NAMES.get(active_app, active_app).casefold() == app_name.casefold():
                cmd = parse_command(f'inspect {shlex.quote(active_app)}')
                assert cmd is not None
                return PreliminaryAssessment(
                    PreliminaryStatus.READY,
                    PreliminaryAction(
                        kind=PreliminaryKind.PRE_SCAN,
                        intent="pre_scan",
                        command=cmd,
                        target_app=active_app,
                        opposite_command=None,
                        clause=leading,
                        dedupe_key=("inspect", active_app.casefold()),
                        language=lang,
                        read_only=True,
                    ),
                    reason="background_prescan_fallback",
                    language=lang,
                    delimited=delimited,
                )
            return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason="background_activation_forbidden", language=lang)
        cmd = parse_command(f'open "{app_name}"')
        assert cmd is not None
        return PreliminaryAssessment(
            PreliminaryStatus.READY,
            PreliminaryAction(
                kind=PreliminaryKind.OPEN_APP,
                intent="open_app",
                command=cmd,
                target_app=app_name,
                opposite_command=None,
                clause=leading,
                dedupe_key=("open", app_name.casefold()),
                language=lang,
                read_only=False,
                spoken_command=f"open {app_name}",
            ),
            reason="safe_reversible_open",
            language=lang,
            delimited=delimited,
        )

    # 3. Reversible View menu / browser navigation
    if low_leading in {"go back", "go forward", "back", "forward", "पीछे जाओ", "आगे जाओ"}:
        if active_app and active_app.casefold() in _BROWSER_APPS:
            going_back = low_leading in {"go back", "back", "पीछे जाओ"}
            cmd = parse_command("press cmd+[" if going_back else "press cmd+]")
            assert cmd is not None
            return PreliminaryAssessment(
                PreliminaryStatus.READY,
                PreliminaryAction(
                    kind=PreliminaryKind.VIEW_NAV,
                    intent="nav_back" if going_back else "nav_forward",
                    command=cmd,
                    target_app=active_app,
                    opposite_command="go forward" if going_back else "go back",
                    clause=leading,
                    dedupe_key=("press", "cmd+[" if going_back else "cmd+]"),
                    language=lang,
                    read_only=False,
                    spoken_command="go back" if going_back else "go forward",
                ),
                reason="safe_browser_nav",
                language=lang,
                delimited=delimited,
            )

    if scoped := match_scoped_instant(leading, elements=elements):
        if len(scoped.commands) == 1 and scoped.commands[0].kind == CommandKind.MENU:
            cmd = scoped.commands[0]
            title = cmd.args.get("value", "")
            opposite = (("hide " if title.startswith("Show ") else "show ") + title[5:].lower()) if len(title) > 5 else None
            return PreliminaryAssessment(
                PreliminaryStatus.READY,
                PreliminaryAction(
                    kind=PreliminaryKind.VIEW_NAV,
                    intent=scoped.intent,
                    command=cmd,
                    target_app=active_app,
                    opposite_command=opposite,
                    clause=leading,
                    dedupe_key=("menu", "View", title.casefold()),
                    language=lang,
                    read_only=False,
                    spoken_command=leading,
                ),
                reason="safe_view_chrome",
                language=lang,
                delimited=delimited,
            )

    # 4. Focus observed non-secure field
    if elements and (m_focus := _FOCUS_RE.fullmatch(leading)):
        field_name = m_focus.group(1).strip().casefold()
        if not matches_confirm_label(field_name):
            matches = [
                el for el in elements.values()
                if el.enabled and not el.secure and not el.ambiguous
                and el.role in {"AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"}
                and el.label and el.label.strip().casefold() == field_name
            ]
            if len(matches) == 1:
                target_el = matches[0]
                cmd = parse_command(f"focus #{target_el.ref}")
                assert cmd is not None
                return PreliminaryAssessment(
                    PreliminaryStatus.READY,
                    PreliminaryAction(
                        kind=PreliminaryKind.FOCUS,
                        intent="focus",
                        command=cmd,
                        target_app=active_app,
                        opposite_command=None,
                        clause=leading,
                        dedupe_key=("focus", target_el.label.casefold()),
                        language=lang,
                        read_only=False,
                    ),
                    reason="safe_observed_focus",
                    language=lang,
                    delimited=delimited,
                )

    # 5. Refuse irreversible / destructive / text-modifying / approval-requiring intents
    if refuse_reason := _is_unsafe_partial_intent(leading, clean_full):
        return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason=refuse_reason, language=lang)

    # 6. Pre-scan target window for read-only general requests
    if (allow_prescan and active_app and not _is_protected_app(active_app)
            and _READ_ONLY_LOOKUP_RE.search(leading) and len(leading.split()) >= 2):
        cmd = parse_command(f"inspect {shlex.quote(active_app)}")
        assert cmd is not None
        return PreliminaryAssessment(
            PreliminaryStatus.READY,
            PreliminaryAction(
                kind=PreliminaryKind.PRE_SCAN,
                intent="pre_scan",
                command=cmd,
                target_app=active_app,
                opposite_command=None,
                clause=leading,
                dedupe_key=("inspect", active_app.casefold()),
                language=lang,
                read_only=True,
            ),
            reason="safe_read_only_prescan",
            language=lang,
            delimited=delimited,
        )

    return PreliminaryAssessment(PreliminaryStatus.INCOMPLETE, reason="no_safe_preliminary_action", language=lang)


class PreliminaryTracker:
    """Tracks partial transcript stabilization, cancellation, and idempotent final handoff for one utterance."""

    def __init__(
        self,
        *,
        stabilize_count: int = 2,
        stabilize_ms: float = 180.0,
    ) -> None:
        self.stabilize_count = max(1, stabilize_count)
        self.stabilize_ms = stabilize_ms
        self.speech_start_ns: int | None = None
        self.first_action_ns: int | None = None
        self._last_text: str = ""
        self._candidate_key: tuple[str, ...] | None = None
        self._candidate_hits: int = 0
        self._candidate_first_ts: float = 0.0
        self.dispatched: PreliminaryAction | None = None
        self.receipt: PreliminaryReceipt | None = None
        self.cancelled: bool = False
        self.cancel_reason: str | None = None
        self.refused_reasons: list[str] = []

    def reset(self) -> None:
        self.speech_start_ns = None
        self.first_action_ns = None
        self._last_text = ""
        self._candidate_key = None
        self._candidate_hits = 0
        self._candidate_first_ts = 0.0
        self.dispatched = None
        self.receipt = None
        self.cancelled = False
        self.cancel_reason = None
        self.refused_reasons.clear()

    def mark_speech_start(self, monotonic_ns: int | None = None) -> int:
        if self.speech_start_ns is None:
            self.speech_start_ns = time.monotonic_ns() if monotonic_ns is None else monotonic_ns
        return self.speech_start_ns

    def record_receipt(
        self,
        action: PreliminaryAction,
        *,
        verified: bool,
        target_bundle: str | None = None,
        first_action_ns: int | None = None,
        cmd_id: str | None = None,
        evidence: str = "",
    ) -> PreliminaryReceipt:
        ts = (time.monotonic_ns() if first_action_ns is None else first_action_ns) if verified else None
        if verified and ts is not None and self.first_action_ns is None:
            self.first_action_ns = ts
        receipt = PreliminaryReceipt(
            action=action,
            verified=verified,
            target_bundle=target_bundle,
            speech_start_ns=self.speech_start_ns,
            first_action_ns=ts,
            cmd_id=cmd_id,
            evidence=evidence,
        )
        self.receipt = receipt
        return receipt

    def time_to_first_reversible_action_ms(self) -> float | None:
        if self.speech_start_ns is None or self.first_action_ns is None:
            return None
        if self.first_action_ns < self.speech_start_ns:
            return None
        return round((self.first_action_ns - self.speech_start_ns) / 1_000_000.0, 2)

    def cancel(self, reason: str = "cancelled") -> PreliminaryReceipt | None:
        self.cancelled = True
        self.cancel_reason = reason
        if self.receipt is not None:
            self.receipt = PreliminaryReceipt(
                action=self.receipt.action,
                verified=self.receipt.verified,
                target_bundle=self.receipt.target_bundle,
                speech_start_ns=self.receipt.speech_start_ns,
                first_action_ns=self.receipt.first_action_ns,
                cmd_id=self.receipt.cmd_id,
                evidence=self.receipt.evidence,
                retracted=self.receipt.retracted,
                superseded=True,
            )
        return self.receipt

    def on_partial(
        self,
        text: str,
        *,
        now: float | None = None,
        paused: bool = False,
        mode: ExecutionMode = ExecutionMode.DRIVE,
        active_app: str | None = None,
        elements: Mapping[int, AXElement] | None = None,
        dictating: bool = False,
        lesson_active: bool = False,
        push_to_talk: bool = False,
        require_wake: bool = True,
        allow_prescan: bool = True,
    ) -> PreliminaryAssessment:
        t = time.monotonic() if now is None else now
        if self.speech_start_ns is None and text.strip():
            self.mark_speech_start()

        assessment = extract_preliminary_action(
            text,
            mode=mode,
            active_app=active_app,
            elements=elements,
            dictating=dictating,
            lesson_active=lesson_active,
            push_to_talk=push_to_talk,
            require_wake=require_wake,
            allow_prescan=allow_prescan,
        )

        if assessment.status in (PreliminaryStatus.STOP, PreliminaryStatus.CORRECTION):
            self.cancel(assessment.reason)
            return assessment

        if self.cancelled:
            return PreliminaryAssessment(
                PreliminaryStatus.CORRECTION if self.cancel_reason == "mid_utterance_correction" else PreliminaryStatus.REFUSED,
                reason=self.cancel_reason or "cancelled",
                language=assessment.language,
            )

        if assessment.status == PreliminaryStatus.REFUSED:
            self.refused_reasons.append(assessment.reason)
            return assessment

        if assessment.status != PreliminaryStatus.READY or assessment.action is None:
            return assessment

        if self.dispatched is not None:
            # Never dispatch a second preliminary action in the same utterance.
            return PreliminaryAssessment(
                PreliminaryStatus.INCOMPLETE,
                reason="preliminary_already_dispatched",
                language=assessment.language,
            )

        action = assessment.action
        if action.dedupe_key == self._candidate_key:
            self._candidate_hits += 1
        else:
            self._candidate_key = action.dedupe_key
            self._candidate_hits = 1
            self._candidate_first_ts = t
        self._last_text = text

        elapsed_ms = (t - self._candidate_first_ts) * 1000.0
        stabilized = (
            assessment.delimited
            or paused
            or self._candidate_hits >= self.stabilize_count
            or elapsed_ms >= self.stabilize_ms
        )
        if not stabilized:
            return PreliminaryAssessment(
                PreliminaryStatus.INCOMPLETE,
                reason="stabilizing_partial",
                language=assessment.language,
            )

        self.dispatched = action
        return assessment

    def reconcile_final(
        self,
        final_text: str,
        *,
        mode: ExecutionMode = ExecutionMode.DRIVE,
        active_app: str | None = None,
        elements: Mapping[int, AXElement] | None = None,
        push_to_talk: bool = False,
        require_wake: bool = True,
    ) -> FinalHandoff:
        """Idempotently hand off from any preliminary step to the final plan."""
        action = self.dispatched
        receipt = self.receipt
        if is_urgent_stop(final_text, is_final=True):
            return FinalHandoff(
                already_satisfied=False,
                retract_previous=bool(receipt and receipt.verified and action and action.opposite_command),
                opposite_command=action.opposite_command if action else None,
                deduplicated_actions=(),
                remaining_text="",
                reason="urgent_stop",
            )

        if self.cancelled or detect_partial_correction(final_text):
            return FinalHandoff(
                already_satisfied=False,
                retract_previous=bool(receipt and receipt.verified and action and action.opposite_command),
                opposite_command=action.opposite_command if action else None,
                deduplicated_actions=(),
                remaining_text=final_text,
                reason="superseded_by_correction",
            )

        if action is None:
            return FinalHandoff(
                already_satisfied=False,
                retract_previous=False,
                opposite_command=None,
                deduplicated_actions=(),
                remaining_text=final_text,
                reason="no_preliminary_action",
            )

        body, _ = split_wake_prefix(final_text)
        leading, trailing, _ = _split_leading_clause(body)
        final_leading = extract_preliminary_action(
            final_text,
            mode=mode,
            active_app=active_app,
            elements=elements,
            push_to_talk=push_to_talk,
            require_wake=require_wake,
            allow_prescan=action.kind == PreliminaryKind.PRE_SCAN,
        )

        # If preliminary was executed (or proven) and final still begins with the same dedupe_key:
        if final_leading.action is not None and final_leading.action.dedupe_key == action.dedupe_key:
            verified = receipt is None or receipt.verified
            if verified:
                if not trailing and action.kind != PreliminaryKind.PRE_SCAN:
                    return FinalHandoff(
                        already_satisfied=True,
                        retract_previous=False,
                        opposite_command=None,
                        deduplicated_actions=(action,),
                        remaining_text="",
                        reason="already_satisfied",
                    )
                return FinalHandoff(
                    already_satisfied=False,
                    retract_previous=False,
                    opposite_command=None,
                    deduplicated_actions=(action,),
                    remaining_text=trailing or final_text,
                    reason="deduplicated_prefix" if trailing else "prescan_ready",
                )
            return FinalHandoff(
                already_satisfied=False,
                retract_previous=False,
                opposite_command=None,
                deduplicated_actions=(),
                remaining_text=body.strip() or final_text,
                reason="preliminary_unverified_retry",
            )

        # Final request diverged from preliminary action.
        return FinalHandoff(
            already_satisfied=False,
            retract_previous=bool(receipt and receipt.verified and action.opposite_command),
            opposite_command=action.opposite_command,
            deduplicated_actions=(),
            remaining_text=final_text,
            reason="final_diverged",
        )
