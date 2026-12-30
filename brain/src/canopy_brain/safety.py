"""2-Tier Safety Gate, PII/Credential Privacy Shield, and HMAC Single-Use Dispatch Permits.

Safety is enforced in code on the user's machine — never left solely to an LLM:
- Tier 1 (<1ms deterministic): blocks dangerous shell/system inputs, enforces mode & app-scope
  isolation, guards secure password fields, and flags destructive/external-send actions.
- Tier 2 (async fast decision escalation): overlaps with streaming to score nuanced risk.
- PrivacyShield: redacts API keys, credit cards, OTPs, and sensitive app titles before any
  context leaves the device, recording a transparent "What Left Your Mac" audit trail.
- PermitIssuer: signs single-use HMAC-SHA256 permits so replayed or stale commands cannot fire.
"""

from __future__ import annotations

import hashlib
import hmac
import re
import secrets
import time
from dataclasses import dataclass, field
from enum import Enum
from typing import Any

from .commands import (VIEW_COMMAND, Command, CommandKind, REVIEWED_GESTURES, SLIDER_LABELS,
                       SLIDER_PERCENT, drags_file, everyday_app, is_selection_shortcut, valid_gesture, valid_ink_text)
from .desktop_manipulation import (
    is_protected_app,
    parse_modifiers,
    validate_open_folder,
    validate_open_url,
)
from .goal_check import APP_NAMES
from .risk_words import RiskLabelMatcher
from .secret_text import bare_prompt, label_has_value, mask_values, sensitive_lines, split_marker
from .protocol import AXElement, ExecutionMode


class SafetyDecision(str, Enum):
    ALLOW = "allow"
    CONFIRM = "confirm"
    DENY = "deny"


@dataclass(slots=True, frozen=True)
class RiskAssessment:
    decision: SafetyDecision
    reason: str
    tier: int = 1  # 1 = deterministic rule, 2 = fast decision model
    risk_score: float = 0.0  # 0.0 .. 1.0
    countdown_s: int = 0


# Hard-blocked terminal/shell/credential patterns
DANGEROUS_TEXT_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("destructive_rm", re.compile(r"\brm\s+-[a-zA-Z]*[rf][a-zA-Z]*\b", re.IGNORECASE)),
    ("sudo_escalation", re.compile(r"(?:^|[;&|]\s*)sudo\b", re.IGNORECASE)),
    ("pipe_to_shell", re.compile(r"\b(curl|wget)\b.+\|\s*(sh|bash|zsh)\b", re.IGNORECASE)),
    ("disk_wipe", re.compile(r"\b(mkfs|dd\s+if=|diskutil\s+erase)\b", re.IGNORECASE)),
    ("insecure_chmod", re.compile(r"\bchmod\s+(-R\s+)?777\b", re.IGNORECASE)),
    ("keychain_dump", re.compile(r"\bsecurity\s+dump-keychain\b", re.IGNORECASE)),
    ("ssh_private_key", re.compile(r"~/.ssh/id_(rsa|ed25519)|/etc/shadow", re.IGNORECASE)),
)

# Key combos that always require explicit human confirmation
CONFIRM_KEY_COMBOS = frozenset({
    "cmd+q",
    "cmd+w",
    "cmd+backspace",
    "cmd+delete",
    "cmd+shift+backspace",
    "cmd+shift+delete",
    "alt+f4",
    "ctrl+alt+delete",
})

# Element labels that indicate external sends, deletes, financial actions, or credentials
# in English, Hindi (Devanagari), and Hinglish (Latin), mirroring ActionRisk.swift.
CONFIRM_ELEMENT_LABELS = RiskLabelMatcher()

SENSITIVE_APP_NAMES = frozenset({
    "1password",
    "bitwarden",
    "keepassxc",
    "keychain access",
    "keychainaccess",
    "passwords",
    "lastpass",
    "dashlane",
})

_APP_IDENTITIES = {
    alias.casefold(): bundle.casefold()
    for bundle, name in APP_NAMES.items()
    for alias in (bundle, name)
}


def _identity(name: str | None) -> str:
    key = (name or "").casefold()
    return _APP_IDENTITIES.get(key, key)


def _reviewable_gesture(cmd: Command, app: str, elements: dict[int, AXElement]) -> bool:
    """Match GesturePreview.operation. Native hit testing and readback remain mandatory."""
    if (cmd.element_ref is not None or cmd.options or cmd.draw_id is not None
            or not valid_gesture(cmd.kind, cmd.args) or any(e.secure for e in elements.values())):
        return False
    target, effect = cmd.args["target"], cmd.args["expect"]
    if cmd.kind == CommandKind.REVIEWED_CLICK:
        if app == "com.apple.calculator":
            return bool(re.fullmatch("[0-9]", target) and re.fullmatch("[0-9]{1,9}", effect)
                        and effect.endswith(target))
        return (app in {"com.apple.finder", "com.apple.Preview", "com.apple.TextEdit"}
                and bool(VIEW_COMMAND.fullmatch(target))
                and effect == ("Hide" if target.startswith("Show") else "Show") + target[4:])
    if target == "selection":
        focused = [e for e in elements.values() if e.focused]
        return (app == "com.apple.TextEdit" and len(focused) == 1
                and focused[0].role == "AXTextArea" and focused[0].enabled and not focused[0].ambiguous
                and "@" not in effect and not CONFIRM_ELEMENT_LABELS.search(effect))
    if app == "com.apple.finder" and drags_file(cmd.args):
        # The Mac resolves the real file and folder, and never overwrites or copies.
        return target != effect
    sliders = [e for e in elements.values() if e.label == target]
    return (target in SLIDER_LABELS
            and bool(SLIDER_PERCENT.fullmatch(effect))
            and len(sliders) == 1 and sliders[0].role == "AXSlider"
            and sliders[0].enabled and not sliders[0].ambiguous)


class SafetyGate:
    """Deterministic Tier-1 + optional Tier-2 risk gate."""

    def __init__(
        self,
        *,
        confirmations_enabled: bool = True,
        drive_consent: bool = False,
        target_app: str | None = None,
        excluded_apps: set[str] | None = None,
        general: bool = False,
    ) -> None:
        # The authenticated Mac classifies each input itself (act.general.v1).
        # This gate stays a second, stricter opinion and never approves for it.
        self.general = general
        self.confirmations_enabled = confirmations_enabled
        self.drive_consent = drive_consent
        self.target_app = target_app
        self.excluded_apps = {a.lower() for a in (excluded_apps or set())} | SENSITIVE_APP_NAMES

    def evaluate(
        self,
        cmd: Command,
        *,
        mode: ExecutionMode,
        elements: dict[int, AXElement] | None = None,
        active_app: str | None = None,
    ) -> RiskAssessment:
        # Read-only & overlay commands
        if cmd.is_read_only:
            if cmd.is_draw and cmd.element_ref is not None and elements:
                el = elements.get(cmd.element_ref)
                if el and el.secure:
                    return RiskAssessment(
                        SafetyDecision.DENY,
                        "draw_secure_field: refusing to draw over a password/secure field",
                        tier=1,
                        risk_score=1.0,
                    )
            return RiskAssessment(SafetyDecision.ALLOW, "read_only_or_overlay", tier=1, risk_score=0.0)

        # Guide mode never dispatches mutating input
        if mode == ExecutionMode.GUIDE:
            return RiskAssessment(
                SafetyDecision.DENY,
                "guide_mode_blocks_input: Guide mode only points, draws, and explains",
                tier=1,
                risk_score=0.0,
            )

        # Drive mode requires explicit user opt-in
        if mode == ExecutionMode.DRIVE and not self.drive_consent:
            return RiskAssessment(
                SafetyDecision.DENY,
                "drive_consent_required: turn on 'Let Pip use my pointer and keyboard' in Canopy Settings first",
                tier=1,
                risk_score=0.9,
            )

        # Excluded / password-manager apps are strictly off-limits
        # Do not allow a benign command argument to mask a sensitive foreground
        # app or a blocked scoped target. Menu titles are not application names.
        named_app = None
        extra_apps: list[str] = []
        if cmd.kind in (CommandKind.MINIMIZE, CommandKind.MAXIMIZE, CommandKind.OPEN):
            named_app = cmd.args.get("target")
        elif cmd.kind == CommandKind.MOVE_WINDOW:
            named_app = cmd.args.get("app")
        elif cmd.kind == CommandKind.CROSS_DRAG:
            named_app = cmd.args.get("app")
            if dst := cmd.args.get("dest_app"):
                extra_apps.append(dst)
        elif cmd.kind == CommandKind.DISPLAY_FOCUS:
            named_app = cmd.args.get("app")
        relevant = {_identity(name) for name in (named_app, *extra_apps, active_app, self.target_app) if name}
        if any(ex in name for ex in self.excluded_apps for name in relevant) or any(
            is_protected_app(a) for a in (named_app, *extra_apps) if a
        ):
            return RiskAssessment(
                SafetyDecision.DENY,
                "excluded_app_protected: refusing automated input in a protected app",
                tier=1,
                risk_score=1.0,
            )

        live = mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND)
        if live:
            scope = _identity(self.target_app)
            observed = _identity(active_app)
            named = _identity(named_app)
            if ((scope and observed and scope != observed)
                    or (scope and named and scope != named)
                    or (named and observed and cmd.kind not in (CommandKind.OPEN, CommandKind.CROSS_DRAG, CommandKind.DISPLAY_FOCUS) and named != observed)
                    or "*" in relevant):
                return RiskAssessment(SafetyDecision.DENY, "off_target_window: application scope changed")
            if cmd.kind == CommandKind.EVERYDAY:
                if (not self.general or mode != ExecutionMode.DRIVE or not active_app
                        or active_app != everyday_app(cmd.args) or not self.confirmations_enabled or cmd.element_ref is not None
                        or any(e.secure for e in (elements or {}).values())):
                    return RiskAssessment(SafetyDecision.DENY, "unsupported_everyday_scope")
                return RiskAssessment(SafetyDecision.CONFIRM, "review_everyday", risk_score=0.85, countdown_s=30)
            if cmd.kind == CommandKind.MAIL:
                if (not self.general or mode != ExecutionMode.DRIVE or active_app != "com.apple.mail"
                        or not self.confirmations_enabled or cmd.element_ref is not None
                        or any(e.secure for e in (elements or {}).values())):
                    return RiskAssessment(SafetyDecision.DENY, "unsupported_mail_scope")
                return RiskAssessment(SafetyDecision.CONFIRM, "review_mail_scope", risk_score=0.85, countdown_s=30)
            if cmd.kind == CommandKind.CROSS_DRAG:
                if mode != ExecutionMode.DRIVE or any(e.secure for e in (elements or {}).values()):
                    return RiskAssessment(SafetyDecision.DENY, "cross_drag_requires_drive_and_no_secure_fields")
                src_id = _identity(cmd.args.get("app"))
                dst_id = _identity(cmd.args.get("dest_app"))
                if not src_id or not dst_id:
                    return RiskAssessment(SafetyDecision.DENY, "cross_drag_missing_app_identity")
                if scope and src_id != scope:
                    return RiskAssessment(SafetyDecision.DENY, "off_target_window: cross_drag source out of scope")
                if mods := cmd.args.get("modifiers"):
                    try:
                        parse_modifiers(mods)
                    except ValueError:
                        return RiskAssessment(SafetyDecision.DENY, "invalid_drag_modifiers")
                is_cross_app = src_id != dst_id
                if is_cross_app or cmd.args.get("modifiers"):
                    if not self.confirmations_enabled:
                        return RiskAssessment(SafetyDecision.DENY, "cross_app_drag_requires_confirmation")
                    return RiskAssessment(
                        SafetyDecision.CONFIRM,
                        "confirm_cross_app_drag" if is_cross_app else "confirm_modified_cross_window_drag",
                        risk_score=0.85,
                        countdown_s=30,
                    )
                return RiskAssessment(SafetyDecision.ALLOW, "passed_cross_window_drag_gate", risk_score=0.3)
            if cmd.kind == CommandKind.VISUAL_ACT:
                desc = str(cmd.args.get("target") or "")
                if (not self.general or mode != ExecutionMode.DRIVE or not self.confirmations_enabled
                        or not active_app or any(e.secure for e in (elements or {}).values())
                        or not desc.strip()):
                    return RiskAssessment(SafetyDecision.DENY, "unsupported_visual_act")
                if re.search(r"\b(captcha|recaptcha|hcaptcha|turnstile|human verification|i am not a robot)\b", desc, re.I):
                    return RiskAssessment(SafetyDecision.DENY, "human_verification_blocked", risk_score=1.0)
                if mods := cmd.args.get("modifiers"):
                    try:
                        parse_modifiers(mods)
                    except ValueError:
                        return RiskAssessment(SafetyDecision.DENY, "invalid_visual_modifiers")
                return RiskAssessment(SafetyDecision.CONFIRM, "visual_coordinate_target_unknown", risk_score=0.9, countdown_s=30)
            if cmd.kind == CommandKind.CANVAS:
                if mode != ExecutionMode.DRIVE or not active_app or any(e.secure for e in (elements or {}).values()):
                    return RiskAssessment(SafetyDecision.DENY, "canvas_requires_drive_and_no_secure_fields")
                canvas_op = cmd.args.get("canvas_op")
                if canvas_op not in {"draw", "handwriting", "pan", "zoom", "resize", "marquee"}:
                    return RiskAssessment(SafetyDecision.DENY, "unknown_canvas_op")
                if mods := cmd.args.get("modifiers"):
                    try:
                        parse_modifiers(mods)
                    except ValueError:
                        return RiskAssessment(SafetyDecision.DENY, "invalid_canvas_modifiers")
                if canvas_op == "handwriting" and (
                        not valid_ink_text(cmd.args.get("value")) or cmd.args.get("modifiers")):
                    return RiskAssessment(SafetyDecision.DENY, "invalid_canvas_handwriting")
                if canvas_op in {"draw", "handwriting", "resize"}:
                    if not self.confirmations_enabled:
                        return RiskAssessment(SafetyDecision.DENY, "canvas_mutation_requires_confirmation")
                    return RiskAssessment(SafetyDecision.CONFIRM, f"confirm_canvas_{canvas_op}", risk_score=0.75, countdown_s=30)
                return RiskAssessment(SafetyDecision.ALLOW, f"passed_canvas_{canvas_op}", risk_score=0.2)
            if cmd.kind == CommandKind.OPEN_URL:
                if mode != ExecutionMode.DRIVE:
                    return RiskAssessment(SafetyDecision.DENY, "open_url_requires_drive")
                ok, detail = validate_open_url(str(cmd.args.get("target") or ""))
                if not ok:
                    return RiskAssessment(SafetyDecision.DENY, f"invalid_open_url:{detail}", risk_score=1.0)
                if not self.confirmations_enabled:
                    return RiskAssessment(SafetyDecision.DENY, "open_url_requires_confirmation")
                return RiskAssessment(SafetyDecision.CONFIRM, f"confirm_open_url:{detail}", risk_score=0.7, countdown_s=30)
            if cmd.kind == CommandKind.OPEN_FOLDER:
                if mode != ExecutionMode.DRIVE:
                    return RiskAssessment(SafetyDecision.DENY, "open_folder_requires_drive")
                raw_path = str(cmd.args.get("target") or "")
                import os
                ok, detail = validate_open_folder(raw_path, home_dir=os.path.expanduser("~"))
                # Keep path/traversal/protected-location/package validation strict offline even if folder doesn't exist in test env
                if not ok and detail != "folder_not_found":
                    return RiskAssessment(SafetyDecision.DENY, f"invalid_open_folder:{detail}", risk_score=1.0)
                if not self.confirmations_enabled:
                    return RiskAssessment(SafetyDecision.DENY, "open_folder_requires_confirmation")
                return RiskAssessment(SafetyDecision.CONFIRM, f"confirm_open_folder:{raw_path}", risk_score=0.65, countdown_s=30)
            if cmd.kind == CommandKind.DISPLAY_FOCUS:
                if mode != ExecutionMode.DRIVE:
                    return RiskAssessment(SafetyDecision.DENY, "display_focus_requires_drive")
                if not str(cmd.args.get("display") or "").strip() or not str(cmd.args.get("app") or "").strip():
                    return RiskAssessment(SafetyDecision.DENY, "display_focus_missing_target")
                return RiskAssessment(SafetyDecision.ALLOW, "passed_display_focus", risk_score=0.2)
            if mode == ExecutionMode.BACKGROUND and cmd.kind == CommandKind.OPEN:
                return RiskAssessment(SafetyDecision.DENY, "background_activation_forbidden")
            if cmd.kind == CommandKind.NEW_DOCUMENT and (
                mode != ExecutionMode.DRIVE or active_app != "com.apple.TextEdit"
                or cmd.args or cmd.element_ref is not None
            ):
                return RiskAssessment(SafetyDecision.DENY, "requires_foreground_textedit")
            if cmd.element_ref is not None and cmd.element_ref not in (elements or {}):
                return RiskAssessment(SafetyDecision.DENY, "unknown_element")
            if cmd.kind in (CommandKind.CLICK, CommandKind.DOUBLE, CommandKind.DRAG, CommandKind.SELECT):
                if cmd.element_ref is None:
                    return RiskAssessment(SafetyDecision.DENY, "observed_control_required")
            if cmd.kind in REVIEWED_GESTURES:
                if (mode != ExecutionMode.DRIVE or not self.confirmations_enabled or not active_app
                        or not _reviewable_gesture(cmd, active_app, elements or {})):
                    return RiskAssessment(SafetyDecision.DENY, "unsupported_visual_gesture")
                return RiskAssessment(SafetyDecision.CONFIRM, "visual_review_required", countdown_s=30)
            if cmd.kind == CommandKind.PIXEL_CLICK:
                if (not self.general or mode != ExecutionMode.DRIVE or not self.confirmations_enabled
                        or not active_app or any(e.secure for e in (elements or {}).values())):
                    return RiskAssessment(SafetyDecision.DENY, "unsupported_pixel_click")
                return RiskAssessment(SafetyDecision.CONFIRM, "pixel_target_unknown", risk_score=0.9, countdown_s=30)
            if cmd.kind == CommandKind.VISUAL_CLICK:
                title = cmd.args.get("target")
                matches = [e for e in (elements or {}).values() if e.label == title]
                if (mode != ExecutionMode.DRIVE or cmd.element_ref is not None
                        or set(cmd.args) != {"x", "y", "target", "expect"}
                        or any(type(cmd.args[k]) is not int or not 0 <= cmd.args[k] < 100000 for k in ("x", "y"))
                        or not isinstance(title, str) or not VIEW_COMMAND.fullmatch(title)
                        or cmd.args["expect"] != ("Hide" if title.startswith("Show") else "Show") + title[4:]
                        or len(matches) != 1 or matches[0].role != "AXButton" or matches[0].secure
                        or not matches[0].enabled or matches[0].ambiguous):
                    return RiskAssessment(SafetyDecision.DENY, "unique_reversible_visual_button_required")
            if cmd.kind == CommandKind.MENU and self.general:
                if self.confirmations_enabled and CONFIRM_ELEMENT_LABELS.search(cmd.args.get("value", "")):
                    return RiskAssessment(SafetyDecision.CONFIRM, "confirm_high_impact_menu", risk_score=0.85,
                                          countdown_s=30)
            elif cmd.kind == CommandKind.MENU:
                if cmd.args.get("target") != "View" or not VIEW_COMMAND.fullmatch(cmd.args.get("value", "")):
                    return RiskAssessment(SafetyDecision.DENY, "unsupported_menu_action")
            if cmd.kind in (CommandKind.TYPE, CommandKind.PRESS) and elements:
                if any(e.focused and (e.secure or not e.enabled) for e in elements.values()):
                    return RiskAssessment(SafetyDecision.DENY, "focused_control_protected")

        # Secure field protection for AX writes
        if cmd.element_ref is not None and elements:
            el = elements.get(cmd.element_ref)
            if el is not None:
                pressing = cmd.kind in (CommandKind.AX_PRESS, CommandKind.CLICK)
                row = self.general and cmd.kind == CommandKind.SELECT and el.role == "AXRow"
                if el.ambiguous and not (self.general and (pressing or row) and el.same_label):
                    return RiskAssessment(SafetyDecision.DENY, "ambiguous_element")
                if el.secure:
                    return RiskAssessment(
                        SafetyDecision.DENY,
                        "secure_field_protected: refusing to read or write secure text fields",
                        tier=1,
                        risk_score=1.0,
                    )
                if not el.enabled:
                    return RiskAssessment(
                        SafetyDecision.DENY,
                        f"element_disabled: #{el.ref} ({el.label}) is disabled",
                        tier=1,
                        risk_score=0.2,
                    )
                if live and cmd.kind == CommandKind.DRAG:
                    if el.role != "AXSlider" or not SLIDER_PERCENT.fullmatch(cmd.args.get("value", "")):
                        return RiskAssessment(SafetyDecision.DENY, "slider_required")
                if live and cmd.kind == CommandKind.SELECT and el.role != "AXPopUpButton" and not row:
                    return RiskAssessment(SafetyDecision.DENY, "dropdown_required")
                if live and row and cmd.args.get("value") != el.label:
                    return RiskAssessment(SafetyDecision.DENY, "row_name_required")

        # Hard-block dangerous typed shell/credential strings
        if cmd.kind in {CommandKind.TYPE, CommandKind.AX_SET}:
            text = str(cmd.args.get("text") or cmd.args.get("value") or "")
            for name, pattern in DANGEROUS_TEXT_PATTERNS:
                if pattern.search(text):
                    return RiskAssessment(
                        SafetyDecision.DENY,
                        f"blocked_dangerous_text:{name}",
                        tier=1,
                        risk_score=1.0,
                    )

        # Key combo confirmation
        if cmd.kind == CommandKind.PRESS:
            combo = str(cmd.args.get("keys", "")).lower()
            if combo in CONFIRM_KEY_COMBOS:
                if self.confirmations_enabled and mode != ExecutionMode.DRY_RUN:
                    return RiskAssessment(
                        SafetyDecision.CONFIRM,
                        f"confirm_destructive_shortcut:{combo}",
                        tier=1,
                        risk_score=0.8,
                        countdown_s=15,
                    )
            if live and cmd.element_ref is not None:
                editor = (elements or {}).get(cmd.element_ref)
                if not editor or not editor.focused or editor.role not in {"AXTextField", "AXTextArea", "AXComboBox"}:
                    return RiskAssessment(SafetyDecision.DENY, "focused_editor_required")
            if live and self.general and cmd.element_ref is None and set(cmd.args) == {"keys"}:
                if mode != ExecutionMode.DRIVE and not is_selection_shortcut(combo):
                    return RiskAssessment(SafetyDecision.DENY, "shortcut_requires_drive")
            elif live and (not is_selection_shortcut(combo) or set(cmd.args) != {"keys"}):
                return RiskAssessment(SafetyDecision.DENY, "unsupported_shortcut")

        # Label-based confirmation for sends/deletes/payments
        if cmd.element_ref is not None and elements and (el := elements.get(cmd.element_ref)):
            # Text in a field named "Send a message" stays editable until it is submitted.
            typing = self.general and cmd.kind == CommandKind.AX_SET
            # A row is named by its content. The Mac decides whether selecting it must ask.
            row = self.general and cmd.kind == CommandKind.SELECT and el.role == "AXRow"
            if CONFIRM_ELEMENT_LABELS.search(el.label) and not typing and not row:
                if self.confirmations_enabled and mode != ExecutionMode.DRY_RUN:
                    return RiskAssessment(
                        SafetyDecision.CONFIRM,
                        f"confirm_high_impact_control:{el.label}",
                        tier=1,
                        risk_score=0.85,
                        countdown_s=20,
                    )
                if live:
                    return RiskAssessment(SafetyDecision.DENY, "unsupported_high_impact_action")

            if el.same_label and not el.same_label.distinct and mode != ExecutionMode.DRY_RUN:
                if not self.confirmations_enabled:
                    return RiskAssessment(SafetyDecision.DENY, "ambiguous_element")
                return RiskAssessment(SafetyDecision.CONFIRM, "confirm_indistinct_control", risk_score=0.85,
                                      countdown_s=30)

        if live and not active_app and cmd.kind != CommandKind.OPEN:
            return RiskAssessment(SafetyDecision.DENY, "missing_observation_target")
        return RiskAssessment(SafetyDecision.ALLOW, "passed_tier1_gate", tier=1, risk_score=0.1)


@dataclass(slots=True, frozen=True)
class PrivacyAuditEntry:
    ts: float
    provider: str
    redactions: dict[str, int]
    frame_included: bool
    target_app: str | None
    char_count: int

    def to_dict(self) -> dict[str, Any]:
        return {
            "ts": round(self.ts, 3),
            "provider": self.provider,
            "redactions": dict(self.redactions),
            "frame_included": self.frame_included,
            "target_app": self.target_app,
            "char_count": self.char_count,
        }


def _luhn_valid(digits: str) -> bool:
    if not (13 <= len(digits) <= 19) or not digits.isdigit():
        return False
    total = 0
    reverse = digits[::-1]
    for i, ch in enumerate(reverse):
        n = int(ch)
        if i % 2 == 1:
            n *= 2
            if n > 9:
                n -= 9
        total += n
    return total % 10 == 0


PII_PATTERNS: tuple[tuple[str, re.Pattern[str], str], ...] = (
    ("openai_key", re.compile(r"\bsk-[A-Za-z0-9_-]{20,}\b"), "[REDACTED_API_KEY]"),
    ("github_token", re.compile(r"\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"), "[REDACTED_GH_TOKEN]"),
    ("google_api_key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b"), "[REDACTED_GOOGLE_KEY]"),
    ("aws_access_key", re.compile(r"\bAKIA[0-9A-Z]{16}\b"), "[REDACTED_AWS_KEY]"),
    ("bearer_jwt", re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"), "[REDACTED_JWT]"),
    ("us_ssn", re.compile(r"\b\d{3}-\d{2}-\d{4}\b"), "[REDACTED_SSN]"),
    ("india_pan", re.compile(r"\b[A-Z]{5}\d{4}[A-Z]\b"), "[REDACTED_PAN]"),
    ("otp_code", re.compile(r"(?i)(otp|verification code|passcode|2fa)[\s:=#-]{1,6}(\d{4,8})\b"), r"\1 [REDACTED_OTP]"),
)

CARD_CANDIDATE_RE = re.compile(r"\b(?:\d[ -]*?){13,19}\b")


class PrivacyShield:
    """Scrubs credentials & PII from outbound prompts/AX text and maintains a live audit trail."""

    def __init__(self, max_audit_entries: int = 200) -> None:
        self._audit: list[PrivacyAuditEntry] = []
        self._max_audit = max_audit_entries

    REQUEST_BLOCKED = ("Your request seems to contain a password, code or card number, so Canopy stopped. "
                       "Please type it into the app yourself.")

    def scrub_text(self, text: str) -> tuple[str, dict[str, int]]:
        """Compatibility for unmigrated callers only. Use the source-specific APIs below."""
        return self._scrub_identifiers(text)

    def scrub_area(self, text: str, *, recipient: str = "online") -> tuple[str, dict[str, int]]:
        """Withhold an entire area unless the caller has established a local recipient."""
        lines = text.splitlines(keepends=True)
        marked = sensitive_lines(lines)
        counts = {}
        for i, line in enumerate(lines):
            _, found = self._scrub_identifiers(line)
            if found:
                marked.add(i)
                for key, n in found.items():
                    counts[key] = counts.get(key, 0) + n
        if len(lines) > 1:
            # AX may split a key across fragments. Without a trustworthy
            # boundary for the credential, withhold even on a local route.
            joined = "".join(text.splitlines())
            _, merged = self._scrub_identifiers(joined)
            if (any(n > counts.get(key, 0) for key, n in merged.items())
                    or (not marked and split_marker(text.splitlines()))):
                return "", {"split_secret": 1}
        if not marked:
            return text, {}
        counts["secret_lines"] = len(marked)
        if recipient != "local":
            return "", counts
        hidden = set()
        for i in marked:
            limit = i + 1 if bare_prompt(lines, i) else i + 6
            for j in range(i, min(limit, len(lines))):
                if not lines[j].strip():
                    break
                hidden.add(j)
        return "".join(line for i, line in enumerate(lines) if i not in hidden), counts

    def scrub_label(self, text: str) -> tuple[str, dict[str, int]]:
        """One control name, never an entire window or arbitrary screen text."""
        if len(text.splitlines()) > 1:
            return self.scrub_area(text)
        _, counts = self.scrub_request(text)
        if not counts and label_has_value(text):
            counts = {"secret_label": 1}
        return ("" if counts else text), counts

    def scrub_request(self, text: str) -> tuple[str, dict[str, int]]:
        """Preserve unrelated request text. Callers must stop on any redaction."""
        masked, hits = mask_values(text)
        masked, counts = self._scrub_identifiers(masked)
        if hits:
            counts["secret_values"] = hits
        return masked, counts

    @staticmethod
    def _scrub_identifiers(text: str) -> tuple[str, dict[str, int]]:
        counts: dict[str, int] = {}
        out = text
        for label, pat, repl in PII_PATTERNS:
            out, n = pat.subn(repl, out)
            if n:
                counts[label] = counts.get(label, 0) + n

        # Luhn-verified credit card redaction
        card_hits = 0

        def _replace_card(match: re.Match[str]) -> str:
            nonlocal card_hits
            digits = re.sub(r"\D", "", match.group(0))
            if _luhn_valid(digits):
                card_hits += 1
                return "[REDACTED_CARD]"
            return match.group(0)

        out = CARD_CANDIDATE_RE.sub(_replace_card, out)
        if card_hits:
            counts["credit_card"] = card_hits
        return out, counts

    def record_egress(
        self,
        *,
        provider: str,
        redactions: dict[str, int],
        frame_included: bool,
        target_app: str | None,
        char_count: int,
    ) -> PrivacyAuditEntry:
        entry = PrivacyAuditEntry(
            ts=time.time(),
            provider=provider,
            redactions=dict(redactions),
            frame_included=frame_included,
            target_app=target_app,
            char_count=char_count,
        )
        self._audit.append(entry)
        if len(self._audit) > self._max_audit:
            self._audit = self._audit[-self._max_audit :]
        return entry

    def audit_log(self, limit: int = 50) -> list[dict[str, Any]]:
        return [e.to_dict() for e in self._audit[-limit:]]


@dataclass(slots=True, frozen=True)
class DispatchPermit:
    permit_id: str
    session_id: str
    cmd_id: str
    target_app: str
    frame_seq: int
    issued_at: float
    expires_at: float
    signature: str
    capture_generation: int | None = None
    window_id: int | None = None
    display_id: int | None = None
    display_scale: float | None = None
    # ApprovalSession compares fresh grants to a sub-millisecond request time.
    # Rounding can move issuance outside the request-to-completion interval.
    precise_issue_time: bool = field(default=False, kw_only=True, compare=False, repr=False)

    def to_dict(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "permit_id": self.permit_id,
            "session_id": self.session_id,
            "cmd_id": self.cmd_id,
            "target_app": self.target_app,
            "frame_seq": self.frame_seq,
            "issued_at": self.issued_at if self.precise_issue_time else round(self.issued_at, 3),
            "expires_at": round(self.expires_at, 3),
            "signature": self.signature,
        }
        if self.capture_generation is not None:
            payload["capture_generation"] = self.capture_generation
        if self.window_id is not None:
            payload["window_id"] = self.window_id
        if self.display_id is not None:
            payload["display_id"] = self.display_id
        if self.display_scale is not None:
            payload["display_scale"] = self.display_scale
        return payload


class PermitIssuer:
    """Issues and verifies single-use HMAC-SHA256 dispatch permits (replay-proof)."""

    def __init__(self, secret: bytes | None = None, ttl_s: float = 15.0) -> None:
        self._secret = secret or secrets.token_bytes(32)
        self.ttl_s = ttl_s
        self._consumed: set[str] = set()
        self._revoked_sessions: set[str] = set()

    def _sign(
        self,
        permit_id: str,
        session_id: str,
        cmd_id: str,
        target_app: str,
        frame_seq: int,
        expires_at: float,
        *,
        capture_generation: int | None = None,
        window_id: int | None = None,
        display_id: int | None = None,
        display_scale: float | None = None,
    ) -> str:
        base = f"{permit_id}|{session_id}|{cmd_id}|{target_app}|{frame_seq}|{expires_at:.3f}"
        if (
            capture_generation is not None
            or window_id is not None
            or display_id is not None
            or display_scale is not None
        ):
            gen_part = "" if capture_generation is None else str(capture_generation)
            win_part = "" if window_id is None else str(window_id)
            disp_part = "" if display_id is None else str(display_id)
            scale_part = "" if display_scale is None else f"{display_scale:.2f}"
            base = f"{base}|{gen_part}|{win_part}|{disp_part}|{scale_part}"
        return hmac.new(self._secret, base.encode("utf-8"), hashlib.sha256).hexdigest()

    def issue(
        self,
        *,
        session_id: str,
        cmd_id: str,
        target_app: str,
        frame_seq: int,
        now: float | None = None,
        reviewed_gesture: bool = False,
        native_question: bool = False,
        precise_issue_time: bool = False,
        capture_generation: int | None = None,
        window_id: int | None = None,
        display_id: int | None = None,
        display_scale: float | None = None,
    ) -> DispatchPermit:
        t = time.time() if now is None else now
        pid = secrets.token_hex(12)
        # Only a step the Mac may ask about holds its permit across a 30s question.
        exp = t + (35.0 if reviewed_gesture or native_question else self.ttl_s)
        sig = self._sign(
            pid,
            session_id,
            cmd_id,
            target_app,
            frame_seq,
            exp,
            capture_generation=capture_generation,
            window_id=window_id,
            display_id=display_id,
            display_scale=display_scale,
        )
        return DispatchPermit(
            permit_id=pid,
            session_id=session_id,
            cmd_id=cmd_id,
            target_app=target_app,
            frame_seq=frame_seq,
            issued_at=t,
            precise_issue_time=precise_issue_time,
            expires_at=exp,
            signature=sig,
            capture_generation=capture_generation,
            window_id=window_id,
            display_id=display_id,
            display_scale=display_scale,
        )

    def action_proof(self, command: dict[str, Any], permit: DispatchPermit) -> str:
        """Bind the permit to every executable argument, independent of JSON ordering."""
        fields = ("text", "value", "keys", "target", "app", "position", "button", "expect",
                  "x", "y", "dx", "dy", "count", "ms")
        values = [permit.signature, command["kind"], command.get("element")]
        values.extend(command["args"].get(field) for field in fields)
        # Appended only when present, so older commands keep the same proof.
        if "review" in command["args"]:
            values.append(command["args"]["review"])
        args = command["args"]
        if "repeat_index" in args or "repeat_total" in args:
            index, total = args.get("repeat_index"), args.get("repeat_total")
            if (command["kind"] != "ax_press" or type(index) is not int or type(total) is not int
                    or not 1 <= index <= total or not 2 <= total <= 20):
                raise ValueError("Invalid press position")
            values.extend(("repeat", index, total))
        manip_fields = ("modifiers", "dest_app", "display", "dest_display", "canvas_op", "points", "operation")
        if any(args.get(f) is not None for f in manip_fields):
            values.append("manip")
            values.extend(args.get(f) for f in manip_fields)
        if command["kind"] == "everyday":
            values.extend(args.get(field) for field in ("item", "new_name", "destination", "payload"))
        if "save_stamp" in args:
            values.extend(("textedit-save", args["save_stamp"]))
        payload = bytearray(b"canopy action\n")
        for value in values:
            if value is None:
                payload.extend(b"-:")
            else:
                raw = str(value).encode()
                payload.extend(str(len(raw)).encode() + b":" + raw)
        return hmac.digest(self._secret, payload, "sha256").hex()

    def revoke_session(self, session_id: str) -> None:
        """Instantly invalidates all outstanding permits for a session (e.g. Esc x2 kill-switch)."""
        self._revoked_sessions.add(session_id)

    def consume(self, permit: DispatchPermit, now: float | None = None) -> tuple[bool, str | None]:
        """Verify signature, session status, expiry, and single-use consumption."""
        if permit.session_id in self._revoked_sessions:
            return False, "permit_session_revoked"
        if permit.permit_id in self._consumed:
            return False, "permit_replayed"
        t = time.time() if now is None else now
        if t > permit.expires_at:
            return False, "permit_expired"
        expected = self._sign(
            permit.permit_id,
            permit.session_id,
            permit.cmd_id,
            permit.target_app,
            permit.frame_seq,
            permit.expires_at,
            capture_generation=permit.capture_generation,
            window_id=permit.window_id,
            display_id=permit.display_id,
            display_scale=permit.display_scale,
        )
        if not hmac.compare_digest(expected, permit.signature):
            return False, "permit_invalid"
        self._consumed.add(permit.permit_id)
        return True, None
