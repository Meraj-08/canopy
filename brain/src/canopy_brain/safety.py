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

from .commands import Command, CommandKind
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

# Element labels that indicate external sends, deletes, or financial actions
CONFIRM_ELEMENT_LABELS = re.compile(
    r"\b(send|post|publish|delete|remove|trash|erase|pay|purchase|buy|checkout|transfer|submit|wire|confirm order|quit)\b",
    re.IGNORECASE,
)

SENSITIVE_APP_NAMES = frozenset({
    "1password",
    "bitwarden",
    "keepassxc",
    "keychain access",
    "passwords",
    "lastpass",
    "dashlane",
})


class SafetyGate:
    """Deterministic Tier-1 + optional Tier-2 risk gate."""

    def __init__(
        self,
        *,
        confirmations_enabled: bool = True,
        drive_consent: bool = False,
        target_app: str | None = None,
        excluded_apps: set[str] | None = None,
    ) -> None:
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
                "drive_consent_required: enable 'Allow Drive mode' in Settings first",
                tier=1,
                risk_score=0.9,
            )

        # Excluded / password-manager apps are strictly off-limits
        target_check = (cmd.args.get("target") or cmd.args.get("app") or active_app or "").lower()
        if target_check and any(ex in target_check for ex in self.excluded_apps):
            return RiskAssessment(
                SafetyDecision.DENY,
                f"excluded_app_protected: refusing automated input in {target_check!r}",
                tier=1,
                risk_score=1.0,
            )

        # Private/Background scope enforcement
        if mode == ExecutionMode.BACKGROUND and self.target_app:
            if active_app and active_app.lower() != self.target_app.lower():
                if cmd.kind in {CommandKind.CLICK, CommandKind.DOUBLE, CommandKind.DRAG, CommandKind.TYPE}:
                    if cmd.element_ref is None:
                        return RiskAssessment(
                            SafetyDecision.DENY,
                            f"off_target_window: background mode scoped to {self.target_app!r}, not {active_app!r}",
                            tier=1,
                            risk_score=0.85,
                        )

        # Secure field protection for AX writes
        if cmd.element_ref is not None and elements:
            el = elements.get(cmd.element_ref)
            if el is not None:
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
            combo = str(cmd.args.get("keys", "")).lower().replace(" ", "")
            if combo in CONFIRM_KEY_COMBOS:
                if self.confirmations_enabled and mode != ExecutionMode.DRY_RUN:
                    return RiskAssessment(
                        SafetyDecision.CONFIRM,
                        f"confirm_destructive_shortcut:{combo}",
                        tier=1,
                        risk_score=0.8,
                        countdown_s=15,
                    )

        # Label-based confirmation for sends/deletes/payments
        if cmd.element_ref is not None and elements and (el := elements.get(cmd.element_ref)):
            if CONFIRM_ELEMENT_LABELS.search(el.label):
                if self.confirmations_enabled and mode != ExecutionMode.DRY_RUN:
                    return RiskAssessment(
                        SafetyDecision.CONFIRM,
                        f"confirm_high_impact_control:{el.label}",
                        tier=1,
                        risk_score=0.85,
                        countdown_s=20,
                    )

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

    def scrub_text(self, text: str) -> tuple[str, dict[str, int]]:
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

    def to_dict(self) -> dict[str, Any]:
        return {
            "permit_id": self.permit_id,
            "session_id": self.session_id,
            "cmd_id": self.cmd_id,
            "target_app": self.target_app,
            "frame_seq": self.frame_seq,
            "issued_at": round(self.issued_at, 3),
            "expires_at": round(self.expires_at, 3),
            "signature": self.signature,
        }


class PermitIssuer:
    """Issues and verifies single-use HMAC-SHA256 dispatch permits (replay-proof)."""

    def __init__(self, secret: bytes | None = None, ttl_s: float = 15.0) -> None:
        self._secret = secret or secrets.token_bytes(32)
        self.ttl_s = ttl_s
        self._consumed: set[str] = set()
        self._revoked_sessions: set[str] = set()

    def _sign(self, permit_id: str, session_id: str, cmd_id: str, target_app: str, frame_seq: int, expires_at: float) -> str:
        payload = f"{permit_id}|{session_id}|{cmd_id}|{target_app}|{frame_seq}|{expires_at:.3f}".encode("utf-8")
        return hmac.new(self._secret, payload, hashlib.sha256).hexdigest()

    def issue(self, *, session_id: str, cmd_id: str, target_app: str, frame_seq: int, now: float | None = None) -> DispatchPermit:
        t = time.time() if now is None else now
        pid = secrets.token_hex(12)
        exp = t + self.ttl_s
        sig = self._sign(pid, session_id, cmd_id, target_app, frame_seq, exp)
        return DispatchPermit(
            permit_id=pid,
            session_id=session_id,
            cmd_id=cmd_id,
            target_app=target_app,
            frame_seq=frame_seq,
            issued_at=t,
            expires_at=exp,
            signature=sig,
        )

    def action_proof(self, command: dict[str, Any], permit: DispatchPermit) -> str:
        """Bind the permit to every executable argument, independent of JSON ordering."""
        fields = ("text", "value", "keys", "target", "app", "position", "button", "expect",
                  "x", "y", "dx", "dy", "count", "ms")
        values = [permit.signature, command["kind"], command.get("element")]
        values.extend(command["args"].get(field) for field in fields)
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
        )
        if not hmac.compare_digest(expected, permit.signature):
            return False, "permit_invalid"
        self._consumed.add(permit.permit_id)
        return True, None
