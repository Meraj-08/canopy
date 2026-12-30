"""Deterministic voice routing and speculative utterance endpointing."""

from __future__ import annotations

import re
import time
from dataclasses import dataclass
from enum import Enum

from ..guardrails import VoiceEvidence
from ..instant import match_instant_command
from ..multilingual import (
    ambiguous_relative_date,
    correction_date,
    detect_language,
    is_urgent_stop,
    split_wake_prefix,
    written_reply,
)
from ..risk_words import contains_risk_category, is_consequential_request, matches_confirm_label


class VoiceIntentKind(str, Enum):
    URGENT_STOP = "urgent_stop"
    GOAL_CORRECTION = "goal_correction"
    DESKTOP_COMMAND = "desktop_command"
    DICTATION = "dictation"
    WRITTEN_CONFIRMATION = "written_confirmation"


@dataclass(frozen=True, slots=True)
class VoiceContext:
    evidence: VoiceEvidence = VoiceEvidence()
    push_to_talk: bool = False
    bystander: bool = False
    active_goal: bool = False
    dictating: bool = False
    lesson_active: bool = False
    focused_editor: str | None = None  # Caller supplies a verified editor identity.
    guide: bool = False


@dataclass(frozen=True, slots=True)
class VoiceIntent:
    """Dispatch only the typed route. Dictation payloads are literal editor input."""

    kind: VoiceIntentKind
    language: str
    written_reply: str
    reason: str
    payload: str | None = None
    editor: str | None = None


_DICTATION_PREFIX = re.compile(
    r"^(?:(?P<english>(?:please[, ]+)?(?:dictate|type))|लिखो|लिखिए|likho|likh do)(?:\s+|$)", re.I,
)
_DICTATION_LABEL = re.compile(r"^the (?:word|phrase|sentence|line)(?:\s+|[.!?]*$)", re.I)
_BYSTANDER = re.compile(
    r"^(?:(?:hey |hi )?(?:mom|dad|guys|bro|everyone)|माँ|मां|पापा|दोस्तों|"
    r"mummy|papa|yaar)(?=$|[\s,.!?।])", re.I,
)
_UNCERTAIN = re.compile(
    r"^(?:maybe|perhaps|i think|शायद|shayad|शायद ही)(?=$|[\s,.!?।])|"
    r"\[(?:noise|inaudible|unclear|music|silence)\]|…|\.\.\.", re.I,
)
# Only final, explicitly addressed Guide questions. Never treat a question
# mark on an imperative as permission to execute it.
_GUIDE_QUESTION = re.compile(
    r"(?:(?:how (?:long|far|much)|what|where|when|who) (?:is|are)|what about) "
    r"(?:[a-z0-9'-]+ ){0,15}[a-z0-9][a-z0-9'-]*", re.ASCII | re.I,
)
_COMMAND_START = re.compile(
    r"^(?:(?:please|कृपया) )?"
    r"(?:(?:open|launch|click|scroll|move|minimize|maximize|find|search|show|close|read) \S.+|"
    r"(?:save|undo|clear overlay)(?: it| that)?|"
    r"(?:खोलो|दिखाओ|ढूँढो|ढूंढो|खोजो|kholo|dikhao|dhundho|khojo) \S.+)",
    re.I,
)
_COMMAND_END = re.compile(
    r"^\S.+ (?:खोलो|खोल दो|दिखाओ|बंद करो|सेव करो|खोजो|ढूँढो|ढूंढो|स्क्रॉल करो|"
    r"kholo|khol do|dikhao|band karo|save karo|dhundho|khojo|scroll karo)$", re.I,
)
_COMPOUND_COMMAND = re.compile(
    r"\b(?:and|or|then|aur|phir)\b|(?:^| )(?:और|या|फिर)(?: |$)|[;\n]", re.I,
)
_UNRESOLVED_TARGET = re.compile(
    r"^(?:(?:please|कृपया) )?(?:"
    r"(?:open|launch|click|move|minimize|maximize|find|search|show|close|read) "
    r"(?:it|this|that|something|things?|whatever|the (?:app|button|file|window|thing))|"
    r"(?:ये|वो|इसे|उसे|यह|वह|ye|yeh|wo|woh|ise|use|isko|usko) (?:खोलो|खोल दो|दिखाओ|kholo|khol do|dikhao))$", re.I,
)
_COMMAND_NEGATION = re.compile(r"(?:^| )(?:नहीं|मत|nahi|nahin|mat)$", re.I)
# Explicitly supported reversible commands that contain words also present in the broad button-risk table.
_CLEAR_OVERLAY_COMMAND = re.compile(r"^(?:(?:please|कृपया) )?clear overlay$", re.I)
_CLOSE_APP_COMMAND = re.compile(r"^(?:(?:please|कृपया) )?(\S+(?:\s+\S+)?)\s+(?:बंद करो|band karo)$", re.I)
_BLOCKED_CLOSE_TARGETS = frozenset({"all", "everything", "sab", "सब", "account", "खाता", "file", "फ़ाइल", "फाइल"})
_READ_ONLY_COMMAND = re.compile(
    r"^(?:(?:please|कृपया) )?(?:"
    # Verb first: "show my order status", "dikhao order status".
    r"(?:open|find|search|read|show|scroll|खोलो|दिखाओ|खोजो|ढूँढो|ढूंढो|kholo|dikhao|khojo|dhundho) \S.+|"
    # Verb last: "order status dikhao", "payment receipt खोलो".
    r"\S.*? (?:खोलो|खोल दो|दिखाओ|खोजो|ढूँढो|ढूंढो|स्क्रॉल करो|"
    r"kholo|khol do|dikhao|khojo|dhundho|scroll karo))$",
    re.I,
)
# Hindi and Hinglish negate or chain an action before the closing verb ("mat dikhao", "karke dikhao").
_READ_ONLY_BLOCKER = re.compile(
    r"(?:^| )(?:नहीं|मत|न|ना|nahi|nahin|mat|na|कर|करके|करो|करें|kar|karke|karo|karein)(?= |$)", re.I,
)
# The "karo" that belongs to the scroll verb itself is not a chained action.
_SCROLL_VERB_END = re.compile(r" (?:scroll karo|स्क्रॉल करो)$", re.I)


def _is_explicitly_supported_safe_command(clean: str) -> bool:
    if _CLEAR_OVERLAY_COMMAND.fullmatch(clean):
        return True
    if (
        _READ_ONLY_COMMAND.fullmatch(clean)
        and not _COMPOUND_COMMAND.search(clean)
        and not _READ_ONLY_BLOCKER.search(_SCROLL_VERB_END.sub("", clean))
        and not contains_risk_category(clean, "delete", "send", "password")
    ):
        return True
    match = _CLOSE_APP_COMMAND.fullmatch(clean)
    if not match:
        return False
    target = match.group(1)
    # Require the target itself to be free of any risk word (e.g. account, UPI, payment, खाता).
    return (
        not matches_confirm_label(target)
        and not any(word.casefold() in _BLOCKED_CLOSE_TARGETS for word in target.split())
    )


# These messages remain written-only and describe the next step without
# repeating an untrusted transcript or suggesting that any action was sent.
_ENGLISH_RECOVERY = {
    "voice_gate_closed": "Start with “Canopy” and repeat, or type your request.",
    "low_confidence": "I couldn’t verify the words. Repeat after “Canopy” or type your request.",
    "noise_floor": "The microphone audio was unclear. Try a quieter spot or type your request.",
    "missing_voice_evidence": "I couldn’t verify the speech. Record again or type your request.",
    "invalid_voice_evidence": "I couldn’t verify the speech. Record again or type your request.",
    "no_dictation_target": "Focus the intended editable field and repeat, or enter the text yourself.",
    "no_active_goal": "There’s no active voice goal to correct. State the full request in writing.",
    "compound_command": "Give one spoken command at a time, or type the full request.",
}


def classify_utterance(
    transcript: str, context: VoiceContext = VoiceContext(), *, is_final: bool = True,
) -> VoiceIntent:
    """Route an utterance without I/O. Only a standalone interrupt can route on a partial."""
    text, awake = split_wake_prefix(transcript)
    language = detect_language(text or transcript)
    clean = " ".join(text.split()).rstrip(" .,!।")

    def confirm(reason: str) -> VoiceIntent:
        return VoiceIntent(VoiceIntentKind.WRITTEN_CONFIRMATION, language, written_reply(
            language, _ENGLISH_RECOVERY.get(reason, "Please confirm your request in writing."),
            "कृपया अपना अनुरोध लिखकर पुष्टि करें।",
            "Apni request likhkar confirm karein.",
        ), reason)

    if is_urgent_stop(transcript, is_final=is_final):
        return VoiceIntent(VoiceIntentKind.URGENT_STOP, language, written_reply(
            language, "Stopped.", "रोक दिया गया है।", "Rok diya gaya hai.",
        ), "urgent_stop")

    if not is_final or not clean or len(text) > 2048:
        return confirm("partial_or_invalid_transcript")
    if context.bystander or _BYSTANDER.search(clean):
        return confirm("bystander")
    from ..lesson import request
    lesson = request(transcript, active=context.lesson_active)
    addressed = awake or bool(re.match(r"^pip[,.:! ]", transcript.strip(), re.I))
    lesson_turn = (lesson == "teach" and addressed) or (lesson in ("handoff", "pause", "resume") and context.lesson_active)
    if not (awake or context.push_to_talk or context.dictating or lesson_turn):
        return confirm("voice_gate_closed")
    # An exact risky verb or unresolved target can only tighten the route.
    # Dictation without an address, recognized lesson turns, and explicitly supported
    # clear-overlay / app-close forms are exempt from the broad control-label table.
    if (awake or context.push_to_talk) and not (lesson_turn and not context.dictating) and (
        _UNRESOLVED_TARGET.fullmatch(clean)
        or (
            not _DICTATION_PREFIX.match(text)
            and not _is_explicitly_supported_safe_command(clean)
            and is_consequential_request(clean)
        )
    ):
        return confirm("requires_written_confirmation")
    if reason := context.evidence.rejection_reason():
        return confirm(reason)
    if _UNCERTAIN.search(text):
        return confirm("uncertain_transcript")

    if lesson_turn and not context.dictating:
        return VoiceIntent(VoiceIntentKind.DESKTOP_COMMAND, language, "", "lesson", payload=transcript)
    directed = awake or context.push_to_talk
    if prefix := _DICTATION_PREFIX.match(text):
        literal = text[prefix.end():]
        if prefix["english"] and (label := _DICTATION_LABEL.match(literal)):
            literal = literal[label.end():]
        if not literal.strip():
            return confirm("ambiguous_request")
        if not context.focused_editor:
            return confirm("no_dictation_target")
        return VoiceIntent(VoiceIntentKind.DICTATION, language, "", "explicit_dictation",
                           payload=literal, editor=context.focused_editor)

    if not awake and context.dictating:
        if not context.focused_editor:
            return confirm("no_dictation_target")
        # Dictation stays literal until a wake address explicitly switches to commands.
        return VoiceIntent(VoiceIntentKind.DICTATION, language, "", "dictation_mode",
                           payload=text, editor=context.focused_editor)

    if day := correction_date(clean):
        if not context.active_goal:
            return confirm("no_active_goal")
        return VoiceIntent(VoiceIntentKind.GOAL_CORRECTION, language, written_reply(
            language, "Checking the remaining steps.", "बाकी चरण जाँच रहा हूँ।",
            "Baaki steps check kar raha hoon.",
        ), "date_correction", payload=day)

    if ambig := ambiguous_relative_date(clean):
        if ambig == "kal":
            return VoiceIntent(VoiceIntentKind.WRITTEN_CONFIRMATION, language, written_reply(
                language,
                "Do you mean yesterday or tomorrow? Please type the date.",
                "क्या आपका मतलब बीता कल है या आने वाला कल? कृपया तारीख़ लिखें।",
                "Beeta kal ya aane wala kal? Kripya exact date likhein.",
            ), "ambiguous_relative_date")
        return VoiceIntent(VoiceIntentKind.WRITTEN_CONFIRMATION, language, written_reply(
            language,
            "Do you mean the day before yesterday or the day after tomorrow? Please type the date.",
            "क्या आपका मतलब बीता परसों है या आने वाला परसों? कृपया तारीख़ लिखें।",
            "Beeta parso ya aane wala parso? Kripya exact date likhein.",
        ), "ambiguous_relative_date")

    question = clean.removesuffix("?").strip()
    if (context.guide and awake and not context.active_goal and not context.dictating
            and not context.lesson_active and not _COMPOUND_COMMAND.search(text)
            and not TRAILING_INCOMPLETE_RE.search(question) and _GUIDE_QUESTION.fullmatch(question)):
        return VoiceIntent(VoiceIntentKind.DESKTOP_COMMAND, language, "", "guide_question", payload=text)

    if (not directed or clean.endswith("?") or TRAILING_INCOMPLETE_RE.search(clean)
            or _COMMAND_NEGATION.search(clean)):
        return confirm("ambiguous_request")
    if _COMPOUND_COMMAND.search(text):
        return confirm("compound_command")
    shortcut = match_instant_command(clean)
    if shortcut or _COMMAND_START.fullmatch(clean) or _COMMAND_END.fullmatch(clean):
        return VoiceIntent(VoiceIntentKind.DESKTOP_COMMAND, language, "", "desktop_command", payload=text)
    return confirm("ambiguous_request")


class EndpointState(str, Enum):
    INCOMPLETE = "incomplete"
    SPECULATIVE_READY = "speculative_ready"
    FINAL_READY = "final_ready"
    CORRECTION_NEEDED = "correction_needed"
    URGENT_STOP = "urgent_stop"
    WRITTEN_CONFIRMATION = "written_confirmation"


@dataclass(slots=True, frozen=True)
class EndpointDecision:
    state: EndpointState
    text: str
    reason: str
    silence_ms: float
    reused_speculative: bool = False
    replacement_date: str | None = None
    intent: VoiceIntent | None = None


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
        if is_urgent_stop(text, is_final=False):
            self.reset()
            intent = classify_utterance(text, is_final=False)
            return EndpointDecision(EndpointState.URGENT_STOP, text, intent.reason, 0.0, intent=intent)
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

    def on_final(self, final_text: str, *, context: VoiceContext | None = None) -> EndpointDecision:
        cleaned = " ".join(final_text.strip().split())
        speculative = self._speculative_sent_text
        self.reset()
        intent = None
        if context is not None or is_urgent_stop(cleaned):
            intent = classify_utterance(final_text, context or VoiceContext())
            if intent.kind == VoiceIntentKind.URGENT_STOP:
                return EndpointDecision(EndpointState.URGENT_STOP, cleaned, intent.reason, 0.0, intent=intent)
            if intent.kind == VoiceIntentKind.WRITTEN_CONFIRMATION:
                return EndpointDecision(EndpointState.WRITTEN_CONFIRMATION, "", intent.reason, 0.0, intent=intent)
            if intent.kind == VoiceIntentKind.DICTATION:
                return EndpointDecision(EndpointState.FINAL_READY, intent.payload or "", intent.reason,
                                        0.0, intent=intent)
        if not cleaned:
            return EndpointDecision(EndpointState.INCOMPLETE, "", "empty_final", 0.0)
        day = intent.payload if intent and intent.kind == VoiceIntentKind.GOAL_CORRECTION else (
            correction_date(split_wake_prefix(cleaned)[0]) if intent is None else None
        )
        if day:
            return EndpointDecision(EndpointState.CORRECTION_NEEDED, cleaned,
                                    "date_correction", 0.0, replacement_date=day, intent=intent)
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
                    intent=intent,
                )
            return EndpointDecision(
                EndpointState.CORRECTION_NEEDED,
                cleaned,
                "final_differs_from_speculative",
                0.0,
                reused_speculative=False,
                intent=intent,
            )

        return EndpointDecision(EndpointState.FINAL_READY, cleaned, "final_transcript", 0.0, intent=intent)
