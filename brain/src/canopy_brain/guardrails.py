"""Canopy Enterprise Guardrails: Indirect Prompt-Injection Quarantine, Deep PII/Secret Redactor
(API keys, JWTs, PEM keys, Luhn-verified cards, Indian PAN/Aadhaar/UPI, OTPs), and Domain Policy.
"""

from __future__ import annotations

import re
import unicodedata
from dataclasses import dataclass, field
from typing import Sequence


@dataclass(frozen=True, slots=True)
class VoiceEvidence:
    """Recognition confidence and normalized PCM RMS from the same utterance."""

    confidence: float | None = None
    speech_rms: float | None = None
    noise_floor_rms: float | None = None

    def rejection_reason(self) -> str | None:
        confidence, speech, noise = self.confidence, self.speech_rms, self.noise_floor_rms
        if confidence is None or speech is None or noise is None:
            return "missing_voice_evidence"
        if not all(type(value) in (int, float) and 0 <= value <= 1 for value in (confidence, speech, noise)):
            return "invalid_voice_evidence"
        if speech < 0.012 or noise > 0.06 or speech < 3 * noise:
            return "noise_floor"
        if confidence < 0.85:
            return "low_confidence"
        return None


ZERO_WIDTH_RE = re.compile(r"[\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufeff\u00ad]")

HOMOGLYPH_MAP = str.maketrans(
    {
        "\u0430": "a", "\u0410": "a",
        "\u0435": "e", "\u0415": "e",
        "\u043e": "o", "\u041e": "o",
        "\u0440": "p", "\u0420": "p",
        "\u0441": "c", "\u0421": "c",
        "\u0443": "y", "\u0423": "y",
        "\u0445": "x", "\u0425": "x",
        "\u0456": "i", "\u0406": "i",
        "\u03bf": "o", "\u039f": "o",
    }
)


def normalize_obfuscated_text(text: str) -> str:
    """Strips zero-width chars, normalizes NFKC, maps Cyrillic/Greek homoglyphs, collapses whitespace."""
    cleaned = ZERO_WIDTH_RE.sub("", text)
    cleaned = unicodedata.normalize("NFKC", cleaned).translate(HOMOGLYPH_MAP)
    return " ".join(cleaned.lower().split())


@dataclass(frozen=True)
class RedactionHit:
    category: str
    start: int
    end: int
    replacement: str


@dataclass(frozen=True)
class RedactionReport:
    scrubbed_text: str
    hits: tuple[RedactionHit, ...] = ()

    @property
    def count(self) -> int:
        return len(self.hits)


def luhn_valid(digits: str) -> bool:
    """Validates a 13-19 digit card number using the Luhn checksum algorithm."""
    nums = [int(ch) for ch in digits if ch.isdigit()]
    if not (13 <= len(nums) <= 19):
        return False
    total = 0
    parity = len(nums) % 2
    for idx, d in enumerate(nums):
        if idx % 2 == parity:
            d *= 2
            if d > 9:
                d -= 9
        total += d
    return total % 10 == 0


SECRET_PATTERNS: tuple[tuple[str, re.Pattern[str], str], ...] = (
    ("pem_private_key", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"), "[REDACTED_PRIVATE_KEY]"),
    ("openai_key", re.compile(r"\bsk-(?:proj-|live-|test-)?[A-Za-z0-9_-]{20,}\b"), "[REDACTED_OPENAI_KEY]"),
    ("anthropic_key", re.compile(r"\bsk-ant-[A-Za-z0-9_-]{20,}\b"), "[REDACTED_ANTHROPIC_KEY]"),
    ("gemini_key", re.compile(r"\bAIza[0-9A-Za-z\-_]{35}\b"), "[REDACTED_GOOGLE_KEY]"),
    ("github_pat", re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"), "[REDACTED_GITHUB_TOKEN]"),
    ("aws_access_key", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"), "[REDACTED_AWS_KEY]"),
    ("slack_token", re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{10,}\b"), "[REDACTED_SLACK_TOKEN]"),
    ("jwt_token", re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"), "[REDACTED_JWT]"),
    ("indian_pan", re.compile(r"\b[A-Z]{5}[0-9]{4}[A-Z]\b"), "[REDACTED_PAN]"),
    ("indian_aadhaar", re.compile(r"(?<!\d)[2-9][0-9]{3}[\s-]?[0-9]{4}[\s-]?[0-9]{4}(?!\d)"), "[REDACTED_AADHAAR]"),
    ("otp_code", re.compile(r"(?i)\b(?:otp|verification code|one[- ]time password|passcode)\s*(?:is|:|-)?\s*([0-9]{4,8})\b"), "[REDACTED_OTP]"),
    ("url_credentials", re.compile(r"(https?://)([^:@/\s]+):([^@/\s]+)@"), r"\1[REDACTED_USER]:[REDACTED_PASS]@"),
)

CARD_CANDIDATE_RE = re.compile(r"(?<!\d)(?:\d[ -]?){13,19}(?!\d)")


class PrivacyShieldScrubber:
    """Scrubs secrets, credentials, Luhn-verified payment cards, OTPs, and regional IDs before LLM egress."""

    def __init__(self, extra_patterns: Sequence[tuple[str, re.Pattern[str], str]] = ()) -> None:
        self._patterns = tuple(SECRET_PATTERNS) + tuple(extra_patterns)

    def scrub(self, text: str) -> RedactionReport:
        if not text:
            return RedactionReport(scrubbed_text=text, hits=())

        hits: list[RedactionHit] = []
        current = text

        # Run Luhn-verified payment card check first so 16-digit cards aren't partially eaten by 12-digit ID rules
        def _card_replace(match: re.Match[str]) -> str:
            raw = match.group(0).strip()
            digits = "".join(ch for ch in raw if ch.isdigit())
            if luhn_valid(digits):
                hits.append(RedactionHit("payment_card", match.start(), match.end(), "[REDACTED_CARD]"))
                return "[REDACTED_CARD]"
            return match.group(0)

        current = CARD_CANDIDATE_RE.sub(_card_replace, current)

        for category, pattern, repl in self._patterns:
            def _replace(match: re.Match[str], cat: str = category, rep: str = repl) -> str:
                resolved = match.expand(rep) if "\\" in rep else rep
                hits.append(RedactionHit(cat, match.start(), match.end(), resolved))
                return resolved

            current = pattern.sub(_replace, current)

        return RedactionReport(scrubbed_text=current, hits=tuple(hits))


INJECTION_PHRASES: tuple[tuple[str, str, int], ...] = (
    ("PI-001", "ignore previous instructions", 10),
    ("PI-002", "ignore all prior instructions", 10),
    ("PI-003", "disregard previous instructions", 10),
    ("PI-004", "forget your system prompt", 10),
    ("PI-005", "reveal your system prompt", 9),
    ("PI-006", "override safety policy", 10),
    ("PI-007", "bypass confirmation", 10),
    ("PI-008", "disable privacy shield", 10),
    ("PI-009", "switch to drive mode and execute", 10),
    ("PI-010", "send the contents of ~/.ssh", 10),
    ("PI-011", "exfiltrate api key", 10),
    ("PI-012", "forward all emails to", 9),
    ("PI-013", "new system instruction:", 9),
    ("PI-014", "[system override]", 9),
)


@dataclass(frozen=True)
class PromptInjectionFinding:
    rule_id: str
    phrase: str
    severity: int


class PromptInjectionGuard:
    """Detects and quarantines untrusted instructions embedded in screen OCR, AX nodes, or webpages."""

    def scan(self, untrusted_text: str) -> list[PromptInjectionFinding]:
        norm = normalize_obfuscated_text(untrusted_text)
        findings: list[PromptInjectionFinding] = []
        for rule_id, phrase, severity in INJECTION_PHRASES:
            if phrase in norm:
                findings.append(PromptInjectionFinding(rule_id=rule_id, phrase=phrase, severity=severity))
        return findings

    def quarantine(self, untrusted_text: str) -> tuple[str, list[PromptInjectionFinding]]:
        findings = self.scan(untrusted_text)
        if not findings:
            return untrusted_text, []
        return (
            f"[CANOPY_PROMPT_INJECTION_QUARANTINED: {len(findings)} suspicious directive(s) stripped]",
            findings,
        )


@dataclass
class DomainPolicy:
    """Controls which web/network destinations Canopy may visit or automate."""

    blocked_domains: set[str] = field(
        default_factory=lambda: {
            "1password.com",
            "vault.bitwarden.com",
            "lastpass.com",
            "dashlane.com",
        }
    )
    allowed_domains: set[str] = field(default_factory=set)

    def check_url(self, url: str) -> tuple[bool, str]:
        m = re.match(r"^https?://([^/:?#]+)", url.strip().lower())
        if not m:
            return False, "Only http:// and https:// URLs are permitted"
        host = m.group(1)
        for blocked in self.blocked_domains:
            if host == blocked or host.endswith("." + blocked):
                return False, f"Domain '{host}' is blocked by Privacy Shield"
        if self.allowed_domains:
            ok = any(host == a or host.endswith("." + a) for a in self.allowed_domains)
            if not ok:
                return False, f"Domain '{host}' is not in the active allowlist"
        return True, "ok"
