"""Bounded read-only advisory exploration for unfamiliar application UIs.

Consumes existing synthetic accessibility observations (``AXElement``,
``CaptureBinding``, ``ScreenText``, ``Selection``) and emits strictly advisory
next-observation suggestions. This module never dispatches input, opens live
applications, calls model providers, persists data, authorizes actions, or
claims task completion.

All screen content (labels, details, values, contexts, lines, transient layer
names, and app identifiers) is treated as untrusted data and is never echoed in
returned advice.
"""

from __future__ import annotations

from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, field
from enum import StrEnum
import hashlib
import json
import math
import re
from threading import RLock
from typing import Any

from .ax_delta import compute_controls_digest
from .capability_registry import Fact, Risk
from .desktop_manipulation import _HUMAN_CHECK_RE, is_protected_app
from .guardrails import PromptInjectionGuard, normalize_obfuscated_text
from .protocol import AXElement, CaptureBinding, MediaRequirement, SameLabel, Selection
from .recovery_adapter import Target
from .safety import PrivacyShield
from .screen_reading import MAX_ELEMENTS, ROW, ScreenText


_VALID_SCAN_STATUSES = frozenset({"complete", "truncated", "unavailable", "ambiguous"})
_VALID_MEDIA_REQUIREMENTS = frozenset(MediaRequirement)

_GUARD = PromptInjectionGuard()
_PRIVACY = PrivacyShield()

# Mirrors recovery.CHALLENGE without importing the live recovery runtime.
_CHALLENGE_RE = re.compile(
    r"\b((?:re|h)?captcha|(?:verify|confirm) (?:that )?you(?:['’]re| are) (?:a )?human|"
    r"checking your browser|human verification|security challenge|i['’]m not a robot|"
    r"verify your humanity|i am not a robot|prove you are human|aap insaan hain)\b"
    r"|आप इंसान हैं|आप मानव हैं|मैं रोबोट नहीं|मानव सत्यापन",
    re.IGNORECASE,
)

# Clear permission, consent, OS trust, or authentication dialog sentences (EN / Hindi / Hinglish).
# Matches the strict dialog-evidence + AXButton-only pair design so ordinary screens never stop.
_CONTENT_ROLES = frozenset({ROW, "AXTextArea", "AXTextField", "AXLink", "AXCheckBox"})
_PERMISSION_PROMPT_RE = re.compile(
    r"(?:"
    r"\b(?:"
    r"would like to (?:access|control|record|use|send|read|write|find)\b|"
    r"ask app not to track\b|"
    r"installer is trying to install (?:new )?software\b|"
    r"wants? to make changes\b.{0,40}\b(?:password|touch id|allow)\b|"
    r"grant (?:this app )?(?:accessibility|screen recording|input monitoring|microphone|camera|full disk) (?:permission|access)\b|"
    r"allow .{1,40} to (?:control|record|access) (?:this computer|your screen|the microphone|your files|your camera)\b|"
    r"authenticate with (?:touch id|face id)\b|"
    r"(?:app|application|system|[a-z0-9][a-z0-9._-]{1,30}) ko (?:(?:screen recording|accessibility|microphone|input monitoring|camera|files?|full disk) )?(?:ki )?(?:anumati|permission|access) (?:chahiye|maang raha|mang raha)\b|"
    r"(?:control|record|access) karna chahta(?:\s+hai)?\b|"
    r"touch id se (?:verify|authenticate|pramanit) karo\b|"
    r"installer (?:nayi|naya|new )?software install karne ki koshish\b"
    r")"
    r"|(?:ऐप|एप्लिकेशन|सिस्टम).{0,30}(?:अनुमति|परमिशन|एक्सेस).{0,15}(?:चाहता|चाहती|मांग)"
    r"|(?:एक्सेसिबिलिटी|स्क्रीन\s*रिकॉर्डिंग|माइक्रोफ़ोन|माइक्रोफोन|इनपुट\s*मॉनिटरिंग|फुल\s*डिस्क\s*एक्सेस)\s*(?:की\s*)?(?:अनुमति|परमिशन|एक्सेस)\s*(?:चाहिए|दें|देना|आवश्यक)"
    r"|टच\s*आईडी\s*से\s*प्रमाणित\s*करें"
    r"|(?:इंस्टॉलर|सॉफ्टवेयर).{0,25}इंस्टॉल\s*करने\s*की\s*कोशिश"
    r"|ट्रैक\s*न\s*करने\s*के\s*लिए\s*कहें"
    r")",
    re.IGNORECASE,
)
_DENY_BUTTON_LABELS = frozenset({
    "don't allow", "dont allow", "do not allow", "ask app not to track", "deny", "refuse",
    "अनुमति न दें", "अनुमति मत दें", "मना करें", "अस्वीकार करें", "ट्रैक न करने के लिए कहें",
    "allow mat karo", "anumati mat do", "mana karo", "asweekar karo",
})
_ALLOW_OR_OK_BUTTON_LABELS = frozenset({
    "allow", "allow once", "allow while using app", "allow access", "always allow", "ok",
    "अनुमति दें", "हमेशा अनुमति दें", "ठीक है", "स्वीकार करें",
    "anumati do", "anumati dein", "allow karo", "theek hai", "thik hai",
})
_MAX_TIER0_PROMOTED = 16

_DIALOG_ROLES = frozenset({
    "AXDialog",
    "AXSheet",
    "AXAlert",
    "AXSystemDialog",
    "AXPopover",
    "AXDrawer",
})
_SYSTEM_DIALOG_ROLES = frozenset({"AXSystemDialog"})

# Structural containers ordered for deterministic read-only landmark discovery.
_CONTAINER_PRIORITY: dict[str, int] = {
    "AXToolbar": 10,
    "AXMenuBar": 15,
    "AXTabGroup": 20,
    "AXSidebar": 25,
    "AXOutline": 30,
    "AXBrowser": 35,
    "AXTable": 40,
    "AXList": 45,
    "AXGrid": 50,
    "AXSplitGroup": 55,
    "AXScrollArea": 60,
    "AXWebArea": 65,
    "AXLayoutArea": 70,
    "AXGroup": 75,
}
_SAFE_ROLES = frozenset({
    *_CONTAINER_PRIORITY.keys(),
    *_DIALOG_ROLES,
    "AXWindow",
    "AXButton",
    "AXTextField",
    "AXTextArea",
    "AXCheckBox",
    "AXRadioButton",
    "AXPopUpButton",
    "AXComboBox",
    "AXMenuItem",
    "AXLink",
    "AXStaticText",
    "AXImage",
    "AXRow",
    "AXCell",
    "AXColumn",
    "AXSlider",
    "AXTab",
    "scroll_region",
})
_QUADRANT_NAMES = ("top-left", "top-right", "bottom-left", "bottom-right", "unknown")


class ExplorationStatus(StrEnum):
    CONTINUE = "continue"
    REJECT_OBSERVATION = "reject_observation"
    HANDOFF_DIALOG = "handoff_dialog"
    STOP_PERMISSION = "stop_permission"
    STOP_SENSITIVE = "stop_sensitive"
    STOP_UNTRUSTED = "stop_untrusted"
    STOP_NO_PROGRESS = "stop_no_progress"
    STOP_CANCELLED = "stop_cancelled"
    STOP_BUDGET = "stop_budget"


_TERMINAL_STATUSES = frozenset({
    ExplorationStatus.HANDOFF_DIALOG,
    ExplorationStatus.STOP_PERMISSION,
    ExplorationStatus.STOP_SENSITIVE,
    ExplorationStatus.STOP_UNTRUSTED,
    ExplorationStatus.STOP_NO_PROGRESS,
    ExplorationStatus.STOP_CANCELLED,
    ExplorationStatus.STOP_BUDGET,
})


class ObservationAction(StrEnum):
    """Strictly read-only advisory observation requests. Never mutates UI state."""

    NONE = "none"
    REFRESH_FULL_SNAPSHOT = "refresh_full_snapshot"
    OBSERVE_DIALOG_METADATA = "observe_dialog_metadata"
    OBSERVE_CONTAINER = "observe_container"
    OBSERVE_SCROLLED_REGION = "observe_scrolled_region"
    OBSERVE_BOUND_WINDOW = "observe_bound_window"


@dataclass(frozen=True, slots=True)
class ExplorationBudget:
    """Hard bounds and fail-closed gates for one exploration session."""

    max_steps: int = 8
    max_observations_per_layout: int = 2
    max_no_progress_steps: int = 3
    max_cycle_repeats: int = 2
    max_stale_rejections: int = 2
    max_dialog_probes: int = 1
    max_region_probes: int = 4
    max_elements: int = MAX_ELEMENTS
    max_text_bytes: int = 64_000
    require_permission_proof: bool = True
    reject_ambiguous_elements: bool = True

    def __post_init__(self) -> None:
        _check_int_range(self.max_steps, "max_steps", 1, 64)
        _check_int_range(self.max_observations_per_layout, "max_observations_per_layout", 1, 5)
        _check_int_range(self.max_no_progress_steps, "max_no_progress_steps", 1, 16)
        _check_int_range(self.max_cycle_repeats, "max_cycle_repeats", 1, 5)
        _check_int_range(self.max_stale_rejections, "max_stale_rejections", 0, 10)
        _check_int_range(self.max_dialog_probes, "max_dialog_probes", 0, 3)
        _check_int_range(self.max_region_probes, "max_region_probes", 0, 32)
        _check_int_range(self.max_elements, "max_elements", 1, MAX_ELEMENTS)
        _check_int_range(self.max_text_bytes, "max_text_bytes", 1024, 200_000)
        if type(self.require_permission_proof) is not bool:
            raise ValueError("require_permission_proof must be bool")
        if type(self.reject_ambiguous_elements) is not bool:
            raise ValueError("reject_ambiguous_elements must be bool")


@dataclass(frozen=True, slots=True)
class Observation:
    """One synthetic or attested accessibility observation for read-only analysis."""

    observation_id: int
    app: str
    scope_id: str | None
    binding: CaptureBinding
    scan_status: str | None
    elements: tuple[AXElement, ...]
    transient_layer: str | None = None
    screen_text: ScreenText | None = None
    selections: tuple[Selection, ...] = ()
    observed_ns: int | None = None
    permissions_current: bool | None = None
    target: Target | None = None
    cancelled: bool = False
    window_text_withheld: bool = False
    window_text: str | None = None


@dataclass(frozen=True, slots=True)
class _Landmark:
    landmark_id: str
    role: str
    quadrant: str
    kind: str  # "container" | "scroll" | "window"
    priority: int
    focused: bool
    enabled: bool


@dataclass(frozen=True, slots=True)
class NextObservationAdvice:
    """Immutable, non-authorizing, non-completing advisory result."""

    status: ExplorationStatus
    reason: str
    action: ObservationAction
    step: int
    remaining_steps: int
    target_landmark_id: str | None = None
    target_role: str | None = None
    observation_id: int | None = None
    capture_generation: int | None = None
    layout_signature: str | None = None
    risk: Risk = Risk.READ
    required_fact: Fact = Fact.WINDOW
    authorizes_action: bool = False
    claims_completion: bool = False
    discovered_landmarks: int = 0
    newly_discovered: int = 0

    def __post_init__(self) -> None:
        if self.authorizes_action is not False:
            raise ValueError("Exploration advice must never authorize actions")
        if self.claims_completion is not False:
            raise ValueError("Exploration advice must never claim completion")
        if self.risk is not Risk.READ:
            raise ValueError("Exploration advice risk must be Risk.READ")
        if self.target_role is not None and self.target_role not in _SAFE_ROLES and self.target_role != "unknown_role":
            raise ValueError("target_role must be from safe role allowlist")

    @property
    def is_terminal(self) -> bool:
        return self.status in _TERMINAL_STATUSES

    def to_dict(self) -> dict[str, Any]:
        """Serialize safe metadata without raw screen text."""
        return {
            "status": self.status.value,
            "reason": self.reason,
            "action": self.action.value,
            "step": self.step,
            "remaining_steps": self.remaining_steps,
            "target_landmark_id": self.target_landmark_id,
            "target_role": self.target_role,
            "observation_id": self.observation_id,
            "capture_generation": self.capture_generation,
            "layout_signature": self.layout_signature,
            "risk": self.risk.value,
            "required_fact": self.required_fact.value,
            "authorizes_action": False,
            "claims_completion": False,
            "discovered_landmarks": self.discovered_landmarks,
            "newly_discovered": self.newly_discovered,
            "is_terminal": self.is_terminal,
        }


def _check_int_range(value: Any, name: str, low: int, high: int) -> None:
    if type(value) is not int or not (low <= value <= high):
        raise ValueError(f"{name} must be an int in [{low}, {high}]")


def _safe_role(role: str) -> str:
    return role if role in _SAFE_ROLES else "unknown_role"


def _is_finite_number(value: Any) -> bool:
    return type(value) in (int, float) and math.isfinite(float(value))


def _valid_frame(frame: Any) -> bool:
    if not isinstance(frame, tuple) or len(frame) != 4:
        return False
    x, y, w, h = frame
    return (
        all(_is_finite_number(v) for v in (x, y, w, h))
        and float(w) >= 0.0
        and float(h) >= 0.0
    )


def _valid_window_bounds(bounds: Any) -> bool:
    if bounds is None:
        return True
    if not isinstance(bounds, tuple) or len(bounds) != 4:
        return False
    x, y, w, h = bounds
    return (
        all(_is_finite_number(v) for v in (x, y, w, h))
        and float(w) > 0.0
        and float(h) > 0.0
    )


def _valid_printable_text(value: Any, max_len: int = 256) -> bool:
    if not isinstance(value, str) or not value.strip() or len(value) > max_len:
        return False
    return value.isprintable()


def _quadrant(frame: tuple[float, float, float, float], bounds: tuple[float, float, float, float] | None) -> str:
    if not _valid_frame(frame):
        return "unknown"
    x, y, w, h = (float(v) for v in frame)
    cx, cy = x + w / 2.0, y + h / 2.0
    if bounds is not None and _valid_window_bounds(bounds):
        bx, by, bw, bh = (float(v) for v in bounds)
        rel_x, rel_y = cx - bx, cy - by
        if rel_x < 0 or rel_y < 0 or rel_x > bw or rel_y > bh:
            return "unknown"
        right = rel_x >= bw / 2.0
        bottom = rel_y >= bh / 2.0
        return _QUADRANT_NAMES[(2 if bottom else 0) + (1 if right else 0)]
    return "unknown"


def _short_hash(*parts: Any) -> str:
    payload = json.dumps(parts, ensure_ascii=False, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:12]


def _normalize_label_digest(label: str) -> str:
    normalized = normalize_obfuscated_text(label or "")
    return _short_hash(normalized)


def _has_challenge(elements: tuple[AXElement, ...], extra_texts: list[str]) -> bool:
    for e in elements:
        if e.secure or e.role == ROW:
            continue
        collapsed = " ".join(e.label.split())
        if _CHALLENGE_RE.search(collapsed) or _HUMAN_CHECK_RE.search(collapsed):
            return True
    for text in extra_texts:
        collapsed = " ".join(text.split())
        if _CHALLENGE_RE.search(collapsed) or _HUMAN_CHECK_RE.search(collapsed):
            return True
    return False


def _tight_button_pair(a: AXElement, b: AXElement) -> bool:
    ax, ay, aw, ah = a.frame
    bx, by, bw, bh = b.frame
    if (aw, ah) == (0, 0) and (bw, bh) == (0, 0):
        return True
    acx, acy = ax + aw / 2.0, ay + ah / 2.0
    bcx, bcy = bx + bw / 2.0, by + bh / 2.0
    return abs(acx - bcx) <= 450.0 and abs(acy - bcy) <= 120.0


def _has_permission_prompt(
    transient_layer: str | None,
    elements: tuple[AXElement, ...],
    extra_texts: list[str],
) -> bool:
    if transient_layer in _SYSTEM_DIALOG_ROLES:
        return True
    has_dialog_role = bool(transient_layer and transient_layer in _DIALOG_ROLES)
    has_sentence = False
    allow_buttons: list[AXElement] = []
    deny_buttons: list[AXElement] = []
    buttons: list[AXElement] = []

    for e in elements:
        if e.role in _SYSTEM_DIALOG_ROLES:
            return True
        if e.role in _DIALOG_ROLES:
            has_dialog_role = True
        if e.secure or e.role in _CONTENT_ROLES:
            continue
        if e.role == "AXButton":
            buttons.append(e)
            norm_label = normalize_obfuscated_text(e.label).strip()
            # Never let a single label satisfy both Allow and Deny.
            if norm_label in _DENY_BUTTON_LABELS:
                deny_buttons.append(e)
            elif norm_label in _ALLOW_OR_OK_BUTTON_LABELS:
                allow_buttons.append(e)
        for text in (e.label, e.detail or "", e.value_preview if isinstance(e.value_preview, str) else ""):
            if text and _PERMISSION_PROMPT_RE.search(normalize_obfuscated_text(text)):
                has_sentence = True
    for text in extra_texts:
        if text and _PERMISSION_PROMPT_RE.search(normalize_obfuscated_text(text)):
            has_sentence = True

    if any(a.ref != d.ref and _tight_button_pair(a, d) for a in allow_buttons for d in deny_buttons):
        return True
    if not has_sentence:
        return False
    if has_dialog_role:
        return True
    return 2 <= len(buttons) <= 4 and any(
        buttons[i].ref != buttons[j].ref and _tight_button_pair(buttons[i], buttons[j])
        for i in range(len(buttons)) for j in range(i + 1, len(buttons))
    )


def _collect_untrusted_fragments(obs: Observation) -> tuple[list[str], list[str], list[str], list[str], int]:
    """Return (labels, area, contexts, combined, total_bytes) without leaking raw content."""
    labels: list[str] = []
    area: list[str] = []
    contexts: list[str] = []
    combined: list[str] = []
    total_bytes = 0

    def add(target: list[str], text: str) -> None:
        nonlocal total_bytes
        target.append(text)
        total_bytes += len(text.encode("utf-8"))

    for e in obs.elements:
        if e.secure:
            continue
        if e.label:
            add(labels, e.label)
            area.append(e.label)
            combined.append(e.label)
        if e.same_label and e.same_label.context:
            add(contexts, e.same_label.context)
            combined.append(e.same_label.context)
        if e.detail:
            add(area, e.detail)
            combined.append(e.detail)
        if isinstance(e.value_preview, str) and e.value_preview:
            add(area, e.value_preview)
            combined.append(e.value_preview)
    for sel in obs.selections:
        for text in sel.texts():
            if text:
                add(area, text)
                combined.append(text)
    if obs.screen_text:
        for line in obs.screen_text.lines:
            if line:
                add(area, line)
                combined.append(line)
    if obs.window_text:
        add(area, obs.window_text)
        combined.append(obs.window_text)
    if obs.transient_layer:
        add(area, obs.transient_layer)
        combined.append(obs.transient_layer)
    if obs.app:
        add(area, obs.app)
        combined.append(obs.app)
    return labels, area, contexts, combined, total_bytes


def _exceeds_text_budget(obs: Observation, max_text_bytes: int) -> bool:
    """Incrementally bound total UTF-8 text bytes before normalization or scanning.

    Checks ``len(text)`` (a lower bound on UTF-8 byte length) and ASCII fast-path
    before encoding so oversized strings never trigger large allocations or scans.
    """
    total = 0

    def add(value: object) -> bool:
        nonlocal total
        if not isinstance(value, str) or not value:
            return False
        if total + len(value) > max_text_bytes:
            return True
        if value.isascii():
            total += len(value)
        else:
            total += len(value.encode("utf-8"))
        return total > max_text_bytes

    # Match BrainSession.receive_window_text before counting the other fields.
    if add(obs.window_text) or total > 24_576:
        return True
    if add(obs.app) or add(obs.transient_layer):
        return True
    for e in obs.elements:
        if e.secure:
            continue
        context = e.same_label.context if e.same_label else None
        if add(e.role) or add(e.label) or add(e.detail) or add(e.value_preview) or add(context):
            return True
    for sel in obs.selections:
        if add(sel.label):
            return True
        for item in sel.items:
            for text in item.text:
                if add(text):
                    return True
    if obs.screen_text:
        for line in obs.screen_text.lines:
            if add(line):
                return True
    return False


def _sensitive_reason(obs: Observation, max_text_bytes: int) -> str | None:
    if obs.binding.has_secure_control:
        return "secure_control"
    if obs.window_text_withheld:
        return "window_text_withheld"
    if obs.window_text and (_PRIVACY.scrub_area(obs.window_text)[1] or _PRIVACY.scrub_request(obs.window_text)[1]):
        return "sensitive_window_text"
    if obs.screen_text is not None and obs.screen_text.status == "withheld":
        return "screen_text_withheld"
    for e in obs.elements:
        if e.role == "CanopyPrivateWindow":
            return "private_window_role"
        if e.secure:
            return "secure_element"
        if e.value_preview is not None and not isinstance(e.value_preview, str):
            return "invalid_element_value"
        if _PRIVACY.scrub_label(e.role)[1]:
            return "sensitive_role"
        for field_text in (e.label, e.detail, e.value_preview, e.same_label.context if e.same_label else None):
            if field_text and _PRIVACY.scrub_label(field_text)[1]:
                return "sensitive_field"
    for sel in obs.selections:
        if any(item.withheld for item in sel.items):
            return "selection_withheld"
        for text in sel.texts():
            if text and _PRIVACY.scrub_label(text)[1]:
                return "sensitive_selection"
    if obs.screen_text:
        for line in obs.screen_text.lines:
            if line and _PRIVACY.scrub_label(line)[1]:
                return "sensitive_text_line"

    labels, area, contexts, combined, total_bytes = _collect_untrusted_fragments(obs)
    if total_bytes > max_text_bytes:
        return "observation_text_too_large"
    if len(labels) > 1 and _PRIVACY.scrub_area("\n".join(labels))[1]:
        return "sensitive_split_labels"
    if area != labels and _PRIVACY.scrub_area("\n".join(area))[1]:
        return "sensitive_area"
    if contexts and len(contexts) > 1 and _PRIVACY.scrub_area("\n".join(contexts))[1]:
        return "sensitive_split_context"
    if combined and len(combined) > 1 and _PRIVACY.scrub_area("\n".join(combined))[1]:
        return "sensitive_combined_area"
    if obs.app and _PRIVACY.scrub_area(obs.app)[1]:
        return "sensitive_app"
    if obs.transient_layer and _PRIVACY.scrub_area(obs.transient_layer)[1]:
        return "sensitive_transient_layer"
    return None


def _has_untrusted_directive(obs: Observation) -> bool:
    fragments: list[str] = []
    for e in obs.elements:
        if e.secure:
            continue
        context = e.same_label.context if e.same_label else None
        for text in (e.label, e.detail, context, e.value_preview):
            if isinstance(text, str) and text:
                fragments.append(text)
    for sel in obs.selections:
        for text in sel.texts():
            if text:
                fragments.append(text)
    for text in (obs.transient_layer, obs.app, obs.window_text):
        if isinstance(text, str) and text:
            fragments.append(text)
    if obs.screen_text:
        fragments.extend(line for line in obs.screen_text.lines if line)
    if not fragments:
        return False
    findings, _flagged = _GUARD.scan_fragments(fragments)
    return bool(findings)


def _detect_dialog_role(obs: Observation) -> str | None:
    if obs.transient_layer and obs.transient_layer in _DIALOG_ROLES:
        return obs.transient_layer
    if obs.transient_layer and obs.transient_layer.startswith("AX"):
        return _safe_role(obs.transient_layer)
    for e in obs.elements:
        if e.role in _DIALOG_ROLES:
            return e.role
    return None


def _layout_signature(obs: Observation) -> str:
    """Deterministic layout hash immune to ref churn and vision frame revisions."""
    bounds = obs.binding.window_bounds
    semantic_controls = []
    for e in obs.elements:
        semantic_controls.append([
            _safe_role(e.role),
            _normalize_label_digest(e.label),
            bool(e.enabled),
            bool(e.focused),
            bool(e.selected),
            bool(e.ambiguous),
            _quadrant(e.frame, bounds),
        ])
    semantic_controls.sort()
    screen_status = obs.screen_text.status if obs.screen_text else "none"
    more_rows_present = bool(obs.screen_text and obs.screen_text.more_rows > 0)
    # Reuse ax_delta's canonical digest format for structural stability checks.
    digest_controls = [
        {"ref": idx, "sig": entry}
        for idx, entry in enumerate(semantic_controls)
    ]
    controls_digest = compute_controls_digest(digest_controls)
    payload = {
        "app": obs.app.casefold(),
        "window_id": obs.binding.window_id,
        "transient_layer": _safe_role(obs.transient_layer) if obs.transient_layer else "",
        "screen_status": screen_status,
        "more_rows": more_rows_present,
        "controls_digest": controls_digest,
    }
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:16]


def _extract_landmarks(obs: Observation) -> tuple[_Landmark, ...]:
    """Identify safe structural regions/landmarks without echoing labels or authorizing actions."""
    bounds = obs.binding.window_bounds
    by_id: dict[str, _Landmark] = {}
    for e in obs.elements:
        if e.secure or e.ambiguous or (e.same_label is not None and not e.same_label.distinct):
            continue
        role = _safe_role(e.role)
        if role not in _CONTAINER_PRIORITY:
            continue
        quad = _quadrant(e.frame, bounds)
        label_hash = _normalize_label_digest(e.label)
        lid = f"ax:{role.lower()}:{quad}:{label_hash[:8]}"
        if lid not in by_id:
            by_id[lid] = _Landmark(
                landmark_id=lid,
                role=role,
                quadrant=quad,
                kind="container",
                priority=_CONTAINER_PRIORITY[role],
                focused=bool(e.focused),
                enabled=bool(e.enabled),
            )
    if obs.screen_text is not None and obs.screen_text.more_rows > 0:
        lid = f"ax:scroll_region:all:{_short_hash(obs.binding.window_id, 'scroll')[:8]}"
        by_id[lid] = _Landmark(
            landmark_id=lid,
            role="scroll_region",
            quadrant="unknown",
            kind="scroll",
            priority=90,
            focused=False,
            enabled=True,
        )
    landmarks = list(by_id.values())
    landmarks.sort(key=lambda lm: (0 if lm.focused else 1, lm.priority, lm.quadrant, lm.landmark_id))
    return tuple(landmarks)


def _has_cycle(history: list[str], max_period: int, required_repeats: int) -> bool:
    """Detect repeated contiguous cycles (e.g. A-B-A-B or A-B-C-A-B-C) in recent layout history."""
    if required_repeats < 2:
        return False
    n = len(history)
    for period in range(2, max_period + 1):
        span = period * required_repeats
        if n < span:
            continue
        tail = history[-span:]
        pattern = tail[-period:]
        if all(tail[i * period:(i + 1) * period] == pattern for i in range(required_repeats)):
            return True
    return False


def observation_from_wire(
    data: Mapping[str, Any],
    *,
    observation_id: int,
    permissions_current: bool | None = None,
    target: Target | None = None,
    observed_ns: int | None = None,
    cancelled: bool = False,
) -> Observation:
    """Build an ``Observation`` from a synthetic ``server.py``-shaped wire mapping.

    Raises ``ValueError`` on malformed top-level structures or invalid element fields.
    """
    if not isinstance(data, Mapping):
        raise ValueError("observation payload must be a mapping")
    if type(observation_id) is not int or observation_id < 0:
        raise ValueError("observation_id must be a non-negative int")
    has_active_app = "active_app" in data and data.get("active_app") is not None
    has_app = "app" in data and data.get("app") is not None
    if has_active_app and has_app and data["active_app"] != data["app"]:
        raise ValueError("conflicting 'active_app' and 'app' fields")
    app = data.get("active_app") if has_active_app else data.get("app")
    if not isinstance(app, str):
        raise ValueError("observation missing string 'active_app' or 'app'")
    raw_elements = data.get("elements", [])
    if not isinstance(raw_elements, list) or len(raw_elements) > MAX_ELEMENTS:
        raise ValueError("elements must be a bounded list")

    elements: list[AXElement] = []
    for raw in raw_elements:
        if not isinstance(raw, Mapping) or type(raw.get("ref")) is not int:
            raise ValueError("each element must be a mapping with int 'ref'")
        frame_raw = raw.get("frame", [0.0, 0.0, 0.0, 0.0])
        if not isinstance(frame_raw, (list, tuple)) or len(frame_raw) != 4:
            raise ValueError("element frame must have 4 coordinates")
        if not all(_is_finite_number(v) for v in frame_raw):
            raise ValueError("element frame coordinates must be finite numbers")
        frame = (float(frame_raw[0]), float(frame_raw[1]), float(frame_raw[2]), float(frame_raw[3]))
        secure = raw.get("secure") is True
        role = raw.get("role", "")
        label = raw.get("label", "")
        if not isinstance(role, str) or not isinstance(label, str):
            raise ValueError("element role and label must be strings")
        detail = raw.get("detail")
        if detail is not None and not isinstance(detail, str):
            raise ValueError("element detail must be string or None")
        value = None if secure else raw.get("value")
        elements.append(
            AXElement(
                ref=raw["ref"],
                role=role,
                label=label,
                frame=frame,
                enabled=bool(raw.get("enabled", True)),
                focused=raw.get("focused") is True,
                secure=secure,
                value_preview=value,
                ambiguous=raw.get("ambiguous") is True,
                same_label=SameLabel.from_wire(raw.get("same_label")),
                detail=detail[:400] if isinstance(detail, str) else None,
                selected=raw.get("selected") is True,
            )
        )

    bounds_raw = data.get("window_bounds")
    bounds: tuple[float, float, float, float] | None = None
    if bounds_raw is not None:
        if (not isinstance(bounds_raw, (list, tuple)) or len(bounds_raw) != 4
                or not all(_is_finite_number(v) for v in bounds_raw)):
            raise ValueError("window_bounds must be 4 finite numbers")
        bounds = (float(bounds_raw[0]), float(bounds_raw[1]), float(bounds_raw[2]), float(bounds_raw[3]))

    obs_gen = data.get("capture_generation", 0)
    if type(obs_gen) is not int or obs_gen < 0:
        raise ValueError("capture_generation must be a non-negative int")
    win_id = data.get("window_id")
    if win_id is not None and type(win_id) is not int:
        raise ValueError("window_id must be int or None")
    disp_id = data.get("display_id")
    if disp_id is not None and type(disp_id) is not int:
        raise ValueError("display_id must be int or None")
    disp_scale = data.get("display_scale")
    if disp_scale is not None and not _is_finite_number(disp_scale):
        raise ValueError("display_scale must be a finite number or None")
    raw_media = data.get("media_requirement", MediaRequirement.AX_SUFFICIENT.value)
    try:
        media_req = MediaRequirement(raw_media)
    except ValueError:
        media_req = MediaRequirement.UNAVAILABLE
    omission = data.get("omission_reason")
    if omission is not None and not isinstance(omission, str):
        omission = "invalid_omission_reason"

    binding = CaptureBinding(
        capture_generation=obs_gen,
        window_id=win_id,
        display_id=disp_id,
        display_scale=float(disp_scale) if disp_scale is not None else None,
        window_bounds=bounds,
        held=data.get("capture_held") is True,
        revoked=data.get("scope_revoked") is True,
        has_secure_control=data.get("has_secure_control") is True or any(e.secure for e in elements),
        media_requirement=media_req,
        omission_reason=omission,
    )

    scope_id = data.get("scope_id")
    if scope_id is not None and not isinstance(scope_id, str):
        scope_id = None
    scan = data.get("scan_status")
    scan_status = scan if isinstance(scan, str) and scan in _VALID_SCAN_STATUSES else None
    layer = data.get("transient_layer")
    transient_layer = layer if isinstance(layer, str) and layer.startswith("AX") else None
    screen_text: ScreenText | None = None
    if "screen_text" in data:
        raw_screen_text = data.get("screen_text")
        if isinstance(raw_screen_text, Mapping):
            if "status" in raw_screen_text and not isinstance(raw_screen_text["status"], str):
                raise ValueError("screen_text.status must be a string")
            screen_text = ScreenText.from_wire(raw_screen_text)
        elif raw_screen_text is not None:
            raise ValueError("screen_text must be a mapping or None")
    window_text = data.get("window_text")
    if window_text is not None and not isinstance(window_text, str):
        raise ValueError("window_text must be a string or None")
    selections = Selection.list_from_wire(data.get("selections")) if "selections" in data else ()

    return Observation(
        observation_id=observation_id,
        app=app,
        scope_id=scope_id,
        binding=binding,
        scan_status=scan_status,
        elements=tuple(elements),
        transient_layer=transient_layer,
        screen_text=screen_text,
        selections=selections,
        observed_ns=observed_ns,
        permissions_current=permissions_current,
        target=target,
        cancelled=cancelled,
        window_text=window_text,
        window_text_withheld=data.get("window_text_withheld") is True,
    )


class BoundedAppExplorer:
    """Stateful, bounded, read-only advisory explorer for one unfamiliar UI session.

    Thread-safe. Once a terminal status (any ``STOP_*`` or ``HANDOFF_DIALOG``) is
    reached, subsequent calls remain locked on that terminal outcome.
    """

    def __init__(
        self,
        *,
        budget: ExplorationBudget | None = None,
        expected_target: Target | None = None,
        is_cancelled: Callable[[], bool] | None = None,
    ) -> None:
        if budget is not None and not isinstance(budget, ExplorationBudget):
            raise ValueError("budget must be an ExplorationBudget")
        if expected_target is not None and (type(expected_target) is not Target or not expected_target.valid()):
            raise ValueError("expected_target must be a valid Target")
        self._budget = budget or ExplorationBudget()
        self._expected_target = expected_target
        self._is_cancelled = is_cancelled
        self._lock = RLock()

        self._steps: int = 0
        self._stale_rejections: int = 0
        self._no_progress_steps: int = 0
        self._dialog_probes: int = 0
        self._region_probes: int = 0
        self._cancelled: bool = False
        self._terminal: tuple[ExplorationStatus, str] | None = None

        self._bound_app: str | None = None
        self._bound_scope: str | None = None
        self._bound_window_id: int | None = None
        self._bound_display_id: int | None = None
        self._bound_display_scale: float | None = None
        self._last_bounds: tuple[float, float, float, float] | None = None

        self._last_observation_id: int | None = None
        self._last_capture_generation: int | None = None
        self._last_observed_ns: int | None = None

        self._seen_layout_counts: dict[str, int] = {}
        self._recent_signatures: list[str] = []
        self._discovered_landmarks: set[str] = set()
        self._probed_landmarks: set[str] = set()
        self._probed_dialogs: set[str] = set()

    @property
    def is_terminated(self) -> bool:
        with self._lock:
            return self._terminal is not None

    @property
    def steps(self) -> int:
        with self._lock:
            return self._steps

    @property
    def discovered_landmark_ids(self) -> frozenset[str]:
        with self._lock:
            return frozenset(self._discovered_landmarks)

    def cancel(self) -> None:
        """Permanently cancel exploration. Subsequent steps return ``STOP_CANCELLED``."""
        with self._lock:
            self._cancelled = True
            if self._terminal is None:
                self._terminal = (ExplorationStatus.STOP_CANCELLED, "cancelled")

    def _external_cancelled(self) -> bool:
        if self._is_cancelled is None:
            return False
        try:
            return bool(self._is_cancelled())
        except Exception:
            # Fail closed if cancellation probe raises.
            return True

    def _make_advice(
        self,
        status: ExplorationStatus,
        reason: str,
        action: ObservationAction,
        *,
        obs_id: int | None = None,
        capture_gen: int | None = None,
        layout_sig: str | None = None,
        target_landmark_id: str | None = None,
        target_role: str | None = None,
        newly_discovered: int = 0,
    ) -> NextObservationAdvice:
        remaining = max(0, self._budget.max_steps - self._steps)
        return NextObservationAdvice(
            status=status,
            reason=reason,
            action=action,
            step=self._steps,
            remaining_steps=remaining,
            target_landmark_id=target_landmark_id,
            target_role=target_role,
            observation_id=obs_id,
            capture_generation=capture_gen,
            layout_signature=layout_sig,
            risk=Risk.READ,
            required_fact=Fact.WINDOW,
            authorizes_action=False,
            claims_completion=False,
            discovered_landmarks=len(self._discovered_landmarks),
            newly_discovered=newly_discovered,
        )

    def _terminate(
        self,
        status: ExplorationStatus,
        reason: str,
        *,
        obs_id: int | None = None,
        capture_gen: int | None = None,
        layout_sig: str | None = None,
    ) -> NextObservationAdvice:
        if self._terminal is None:
            self._terminal = (status, reason)
        return self._make_advice(
            self._terminal[0],
            self._terminal[1],
            ObservationAction.NONE,
            obs_id=obs_id,
            capture_gen=capture_gen,
            layout_sig=layout_sig,
        )

    def _reject(
        self,
        reason: str,
        *,
        obs_id: int | None = None,
        capture_gen: int | None = None,
    ) -> NextObservationAdvice:
        self._stale_rejections += 1
        if self._steps >= self._budget.max_steps:
            return self._terminate(
                ExplorationStatus.STOP_BUDGET,
                "max_steps_reached",
                obs_id=obs_id,
                capture_gen=capture_gen,
            )
        if self._stale_rejections > self._budget.max_stale_rejections:
            return self._terminate(
                ExplorationStatus.STOP_BUDGET,
                "stale_rejection_limit",
                obs_id=obs_id,
                capture_gen=capture_gen,
            )
        return self._make_advice(
            ExplorationStatus.REJECT_OBSERVATION,
            reason,
            ObservationAction.REFRESH_FULL_SNAPSHOT,
            obs_id=obs_id,
            capture_gen=capture_gen,
        )

    def _check_freshness_and_validity(self, obs: Observation) -> str | None:
        if type(obs.observation_id) is not int or obs.observation_id < 0:
            return "invalid_observation_id"
        if not isinstance(obs.binding, CaptureBinding):
            return "invalid_capture_binding"
        if obs.binding.held:
            return "capture_held"
        if obs.binding.media_requirement not in _VALID_MEDIA_REQUIREMENTS:
            return "invalid_media_requirement"
        if obs.binding.media_requirement == MediaRequirement.UNAVAILABLE:
            return "media_unavailable"
        if obs.binding.omission_reason is not None:
            return "observation_omitted"
        if type(obs.binding.capture_generation) is not int or obs.binding.capture_generation < 0:
            return "invalid_capture_generation"
        if obs.binding.window_id is None or type(obs.binding.window_id) is not int or obs.binding.window_id <= 0:
            return "invalid_window_id"
        if obs.binding.display_id is not None and (type(obs.binding.display_id) is not int or obs.binding.display_id <= 0):
            return "invalid_display_id"
        if obs.binding.display_scale is not None and (
            not _is_finite_number(obs.binding.display_scale) or float(obs.binding.display_scale) <= 0.0
        ):
            return "invalid_display_scale"
        if not _valid_window_bounds(obs.binding.window_bounds):
            return "invalid_window_bounds"
        if not _valid_printable_text(obs.scope_id, 128):
            return "missing_scope"
        if obs.scan_status not in _VALID_SCAN_STATUSES:
            return "invalid_scan_status"
        if obs.scan_status == "ambiguous":
            return "ambiguous_scan"
        if obs.scan_status == "unavailable":
            return "unavailable_scan"
        if obs.scan_status == "truncated":
            return "truncated_scan"
        if obs.observed_ns is not None and (type(obs.observed_ns) is not int or obs.observed_ns < 0):
            return "invalid_observed_ns"
        if self._last_observed_ns is not None and obs.observed_ns is not None and obs.observed_ns < self._last_observed_ns:
            return "clock_regression"
        if self._last_observation_id is not None and obs.observation_id <= self._last_observation_id:
            return "stale_observation_id"
        if self._last_capture_generation is not None and obs.binding.capture_generation < self._last_capture_generation:
            return "stale_capture_generation"

        if self._bound_app is not None:
            if obs.app.casefold() != self._bound_app:
                return "app_drift"
            if obs.scope_id != self._bound_scope:
                return "scope_changed"
            if obs.binding.window_id != self._bound_window_id:
                return "window_changed"
            if obs.binding.display_id != self._bound_display_id:
                return "display_changed"
            if (
                self._bound_display_scale is not None
                and obs.binding.display_scale is not None
                and abs(obs.binding.display_scale - self._bound_display_scale) > 1e-3
            ) or ((self._bound_display_scale is None) != (obs.binding.display_scale is None)):
                return "display_scale_changed"
            if (
                self._last_capture_generation is not None
                and obs.binding.capture_generation == self._last_capture_generation
                and self._last_bounds is not None
                and obs.binding.window_bounds is not None
                and obs.binding.window_bounds != self._last_bounds
            ):
                return "stale_window_bounds"

        if not isinstance(obs.elements, tuple) or len(obs.elements) > self._budget.max_elements:
            return "invalid_elements"
        seen_refs: set[int] = set()
        for e in obs.elements:
            if not isinstance(e, AXElement):
                return "invalid_element_type"
            if type(e.ref) is not int or e.ref <= 0 or e.ref in seen_refs:
                return "duplicate_or_invalid_ref"
            seen_refs.add(e.ref)
            if not _valid_frame(e.frame):
                return "invalid_element_frame"
            if self._budget.reject_ambiguous_elements and (
                e.ambiguous or (e.same_label is not None and not e.same_label.distinct)
            ):
                return "ambiguous_elements"
        return None

    def _bind_surface(self, obs: Observation) -> None:
        if self._expected_target is None and obs.target is not None:
            self._expected_target = obs.target
        if self._bound_app is None:
            self._bound_app = obs.app.casefold()
            self._bound_scope = obs.scope_id
            self._bound_window_id = obs.binding.window_id
            self._bound_display_id = obs.binding.display_id
            self._bound_display_scale = obs.binding.display_scale
        self._last_bounds = obs.binding.window_bounds
        self._last_observation_id = obs.observation_id
        self._last_capture_generation = obs.binding.capture_generation
        if obs.observed_ns is not None:
            self._last_observed_ns = obs.observed_ns

    def step(self, observation: Observation) -> NextObservationAdvice:
        """Evaluate one observation and return strictly advisory read-only next-observation advice."""
        with self._lock:
            if self._terminal is not None:
                return self._make_advice(
                    self._terminal[0],
                    self._terminal[1],
                    ObservationAction.NONE,
                )

            if self._cancelled or self._external_cancelled():
                return self._terminate(ExplorationStatus.STOP_CANCELLED, "cancelled")

            if self._steps >= self._budget.max_steps:
                return self._terminate(ExplorationStatus.STOP_BUDGET, "max_steps_reached")

            if not isinstance(observation, Observation):
                self._steps += 1
                return self._reject("invalid_observation_type")

            obs_id = observation.observation_id if type(observation.observation_id) is int else None
            cap_gen = (
                observation.binding.capture_generation
                if isinstance(observation.binding, CaptureBinding)
                and type(observation.binding.capture_generation) is int
                else None
            )
            self._steps += 1

            if observation.cancelled:
                return self._terminate(
                    ExplorationStatus.STOP_CANCELLED,
                    "cancelled",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )

            # 1. Permission, protected app, target, and human-check gates (hard stop).
            if not _valid_printable_text(observation.app, 256) or is_protected_app(observation.app):
                return self._terminate(
                    ExplorationStatus.STOP_PERMISSION,
                    "protected_app",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )
            if not isinstance(observation.binding, CaptureBinding):
                return self._reject("invalid_capture_binding", obs_id=obs_id, capture_gen=cap_gen)
            if observation.binding.revoked:
                return self._terminate(
                    ExplorationStatus.STOP_PERMISSION,
                    "scope_revoked",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )
            if observation.permissions_current is False:
                return self._terminate(
                    ExplorationStatus.STOP_PERMISSION,
                    "permission_revoked",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )
            if self._budget.require_permission_proof and observation.permissions_current is not True:
                return self._terminate(
                    ExplorationStatus.STOP_PERMISSION,
                    "permission_unproven",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )
            if observation.binding.omission_reason in ("permission_denied", "scope_revoked"):
                return self._terminate(
                    ExplorationStatus.STOP_PERMISSION,
                    observation.binding.omission_reason,
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )
            if observation.binding.omission_reason == "secure_control_detected":
                return self._terminate(
                    ExplorationStatus.STOP_SENSITIVE,
                    "secure_control_detected",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )
            if self._expected_target is not None and observation.target is None:
                return self._terminate(
                    ExplorationStatus.STOP_PERMISSION,
                    "missing_expected_target",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )
            if observation.target is not None:
                if type(observation.target) is not Target or not observation.target.valid():
                    return self._terminate(
                        ExplorationStatus.STOP_PERMISSION,
                        "invalid_target",
                        obs_id=obs_id,
                        capture_gen=cap_gen,
                    )
                if self._expected_target is not None and observation.target != self._expected_target:
                    return self._terminate(
                        ExplorationStatus.STOP_PERMISSION,
                        "target_mismatch",
                        obs_id=obs_id,
                        capture_gen=cap_gen,
                    )
                if (
                    observation.target.app.casefold() != observation.app.casefold()
                    or observation.target.scope != observation.scope_id
                ):
                    return self._terminate(
                        ExplorationStatus.STOP_PERMISSION,
                        "target_binding_mismatch",
                        obs_id=obs_id,
                        capture_gen=cap_gen,
                    )

            if not isinstance(observation.elements, tuple) or len(observation.elements) > self._budget.max_elements:
                return self._reject("invalid_elements", obs_id=obs_id, capture_gen=cap_gen)
            if any(not isinstance(e, AXElement) for e in observation.elements):
                return self._reject("invalid_element_type", obs_id=obs_id, capture_gen=cap_gen)

            # Enforce total text byte budget (incl. roles, labels, values, lines) before
            # normalization, challenge regex, privacy scrubbing, or injection scanning.
            try:
                oversized = _exceeds_text_budget(observation, self._budget.max_text_bytes)
            except UnicodeEncodeError:
                return self._reject("invalid_utf8", obs_id=obs_id, capture_gen=cap_gen)
            if oversized:
                return self._terminate(
                    ExplorationStatus.STOP_SENSITIVE,
                    "observation_text_too_large",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )

            extra_texts: list[str] = []
            if observation.window_text:
                extra_texts.append(observation.window_text)
            if observation.transient_layer:
                extra_texts.append(observation.transient_layer)
            if observation.screen_text:
                extra_texts.extend(observation.screen_text.lines)
            if _has_challenge(observation.elements, extra_texts):
                return self._terminate(
                    ExplorationStatus.STOP_PERMISSION,
                    "human_verification_challenge",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )

            # 2. Sensitive / privacy gate (hard stop, never echoes content).
            sensitive = _sensitive_reason(observation, self._budget.max_text_bytes)
            if sensitive is not None:
                return self._terminate(
                    ExplorationStatus.STOP_SENSITIVE,
                    sensitive,
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )

            # 3. Untrusted / prompt-injection gate (hard stop on any finding).
            if _has_untrusted_directive(observation):
                return self._terminate(
                    ExplorationStatus.STOP_UNTRUSTED,
                    "untrusted_ui_directive",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )

            # 4. Permission/auth prompt content check (catches hidden prompts even without transient_layer).
            if _has_permission_prompt(observation.transient_layer, observation.elements, extra_texts):
                return self._terminate(
                    ExplorationStatus.STOP_PERMISSION,
                    "permission_prompt",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                )

            # 4b. Ambiguous or incomplete dialog stops conservatively via HANDOFF_DIALOG
            # rather than retrying refresh probes on an unclear modal.
            early_dialog_role = _detect_dialog_role(observation)
            if early_dialog_role is not None:
                dialog_ambiguous = (
                    observation.scan_status != "complete"
                    or any(
                        e.ambiguous or (e.same_label is not None and not e.same_label.distinct)
                        for e in observation.elements
                    )
                    or (
                        observation.transient_layer is not None
                        and observation.transient_layer not in _DIALOG_ROLES
                    )
                )
                if dialog_ambiguous:
                    return self._terminate(
                        ExplorationStatus.HANDOFF_DIALOG,
                        "ambiguous_dialog_handoff",
                        obs_id=obs_id,
                        capture_gen=cap_gen,
                    )

            # 5. Stale / ambiguous / drift rejection (bounded, does not mutate discovery state).
            reject_reason = self._check_freshness_and_validity(observation)
            if reject_reason is not None:
                return self._reject(reject_reason, obs_id=obs_id, capture_gen=cap_gen)

            # Observation is valid, fresh, authorized, non-sensitive, and clean.
            self._bind_surface(observation)
            sig = _layout_signature(observation)

            # 6. Unexpected dialog / transient layer handling (bounded single metadata probe, then handoff).
            dialog_role = _detect_dialog_role(observation)
            if dialog_role is not None:
                dialog_key = _short_hash(dialog_role, sig)
                self._recent_signatures.append(sig)
                self._seen_layout_counts[sig] = self._seen_layout_counts.get(sig, 0) + 1
                if (
                    dialog_key not in self._probed_dialogs
                    and self._dialog_probes < self._budget.max_dialog_probes
                    and self._steps < self._budget.max_steps
                ):
                    self._probed_dialogs.add(dialog_key)
                    self._dialog_probes += 1
                    return self._make_advice(
                        ExplorationStatus.CONTINUE,
                        "unexpected_dialog_observe_once",
                        ObservationAction.OBSERVE_DIALOG_METADATA,
                        obs_id=obs_id,
                        capture_gen=cap_gen,
                        layout_sig=sig,
                        target_role=dialog_role,
                    )
                return self._terminate(
                    ExplorationStatus.HANDOFF_DIALOG,
                    "unexpected_dialog_handoff",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                    layout_sig=sig,
                )

            # 7. Landmark discovery and no-progress / oscillation loop checks.
            landmarks = _extract_landmarks(observation)
            new_ids = {lm.landmark_id for lm in landmarks} - self._discovered_landmarks
            self._discovered_landmarks.update(new_ids)
            newly_discovered = len(new_ids)

            self._seen_layout_counts[sig] = self._seen_layout_counts.get(sig, 0) + 1
            self._recent_signatures.append(sig)

            if self._seen_layout_counts[sig] > self._budget.max_observations_per_layout:
                return self._terminate(
                    ExplorationStatus.STOP_NO_PROGRESS,
                    "repeated_layout",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                    layout_sig=sig,
                )

            if _has_cycle(self._recent_signatures, max_period=3, required_repeats=self._budget.max_cycle_repeats):
                return self._terminate(
                    ExplorationStatus.STOP_NO_PROGRESS,
                    "layout_cycle",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                    layout_sig=sig,
                )

            if newly_discovered == 0:
                self._no_progress_steps += 1
            else:
                self._no_progress_steps = 0

            if self._no_progress_steps >= self._budget.max_no_progress_steps:
                return self._terminate(
                    ExplorationStatus.STOP_NO_PROGRESS,
                    "no_new_landmarks",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                    layout_sig=sig,
                )

            # Stop cleanly if step budget is now exhausted before advising another observation.
            if self._steps >= self._budget.max_steps:
                return self._terminate(
                    ExplorationStatus.STOP_BUDGET,
                    "max_steps_reached",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                    layout_sig=sig,
                )

            # 8. Advisory next-observation selection for unprobed landmarks.
            unprobed = [lm for lm in landmarks if lm.landmark_id not in self._probed_landmarks]
            if unprobed and self._region_probes < self._budget.max_region_probes:
                chosen = unprobed[0]
                self._probed_landmarks.add(chosen.landmark_id)
                self._region_probes += 1
                action = (
                    ObservationAction.OBSERVE_SCROLLED_REGION
                    if chosen.kind == "scroll"
                    else ObservationAction.OBSERVE_CONTAINER
                )
                return self._make_advice(
                    ExplorationStatus.CONTINUE,
                    "unprobed_landmark" if chosen.kind == "container" else "unprobed_scroll_region",
                    action,
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                    layout_sig=sig,
                    target_landmark_id=chosen.landmark_id,
                    target_role=chosen.role,
                    newly_discovered=newly_discovered,
                )

            if self._region_probes >= self._budget.max_region_probes and unprobed:
                return self._terminate(
                    ExplorationStatus.STOP_BUDGET,
                    "region_probe_limit",
                    obs_id=obs_id,
                    capture_gen=cap_gen,
                    layout_sig=sig,
                )

            # Never claim discovery completion of an unfamiliar app.
            return self._terminate(
                ExplorationStatus.STOP_NO_PROGRESS,
                "no_unprobed_landmarks",
                obs_id=obs_id,
                capture_gen=cap_gen,
                layout_sig=sig,
            )


_SECONDARY_LANDMARK_ROLES = frozenset({"AXGroup", "AXLayoutArea"})
_PRIMARY_LANDMARK_ROLES = frozenset(_CONTAINER_PRIORITY) - _SECONDARY_LANDMARK_ROLES


def _is_challenge_or_permission_control(element: AXElement) -> bool:
    if element.secure or element.role in _CONTENT_ROLES:
        return False
    if element.role in _SYSTEM_DIALOG_ROLES:
        return True
    for raw in (element.label, element.detail or ""):
        if not raw:
            continue
        collapsed = " ".join(raw.split())
        if _CHALLENGE_RE.search(collapsed) or _HUMAN_CHECK_RE.search(collapsed):
            return True
        if _PERMISSION_PROMPT_RE.search(normalize_obfuscated_text(raw)):
            return True
    return False


def rank_controls_for_context(elements: Sequence[AXElement]) -> list[int]:
    """Return deterministic priority tiers (lower = kept earlier) for context selection.

    Pure, read-only ranking helper for ``screen_reading.select()``. Never mutates
    inputs, authorizes actions, changes sharing/disclosure limits, or hides controls
    from full-window safety scans.

    Tiers:
    - 0: dialog/modal roles or challenge/permission-prompt controls (deduped, capped)
    - 1: first unambiguous enabled primary structural landmark per (role, label digest)
    - 2: unambiguous enabled interactive/readable controls (screen order)
    - 3: generic secondary containers (AXGroup/AXLayoutArea) or duplicate/overflow tier-0/1
    - 4: disabled unambiguous controls
    - 5: ambiguous or non-distinct same-label controls
    """
    seen_tier0: set[tuple[str, str]] = set()
    tier0_count = 0
    seen_primary: set[tuple[str, str]] = set()
    tiers: list[int] = []
    for element in elements:
        if element.role in _DIALOG_ROLES or _is_challenge_or_permission_control(element):
            key = (element.role, _normalize_label_digest(element.label))
            if key not in seen_tier0 and tier0_count < _MAX_TIER0_PROMOTED:
                seen_tier0.add(key)
                tier0_count += 1
                tiers.append(0)
            else:
                tiers.append(3)
        elif (element.ambiguous and not (element.same_label is not None and element.same_label.distinct)) or (
            element.same_label is not None and not element.same_label.distinct
        ):
            tiers.append(5)
        elif not element.enabled:
            tiers.append(4)
        elif element.role in _PRIMARY_LANDMARK_ROLES:
            key = (element.role, _normalize_label_digest(element.label))
            if key not in seen_primary:
                seen_primary.add(key)
                tiers.append(1)
            else:
                tiers.append(3)
        elif element.role in _SECONDARY_LANDMARK_ROLES:
            tiers.append(3)
        else:
            tiers.append(2)
    return tiers


__all__ = [
    "BoundedAppExplorer",
    "ExplorationBudget",
    "ExplorationStatus",
    "NextObservationAdvice",
    "Observation",
    "ObservationAction",
    "observation_from_wire",
    "rank_controls_for_context",
]
