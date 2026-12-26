"""Unicode-safe English, Hindi (Devanagari), and Hinglish risk-word checks.

Mirrors Swift's ``ActionRisk.normalized``, ``ActionRisk.words``, and ``dangers``
table so sending, deleting, paying, and password/credential words trigger the
same ask-first rule on both the Python brain and the Mac app.

Negation words ("don't", "mat", "nahi", "मत", "नहीं") deliberately do NOT
clear a risk match: a label or request mentioning a consequential action asks
first (fail-closed).
"""

from __future__ import annotations

import re
import unicodedata
from dataclasses import dataclass

from .guardrails import normalize_obfuscated_text

# Categories aligned with ActionRisk.swift.
ASK_CATEGORIES = frozenset({"delete", "pay", "send", "password"})
ACTION_CATEGORIES = frozenset({"delete", "pay", "send"})

_CAMEL_RE = re.compile(r"(?<=[a-z])(?=[A-Z])")
_EXTRA_ACCESS_PHRASES = (
    "sign in", "sign out", "sign up", "log in", "log out", "log off",
    "shut down", "turn off", "turn on", "force quit", "confirm order",
)


def normalize_risk_text(text: str) -> str:
    """NFKD-normalize, strip combining accents/nukta/format chars, fold chandrabindu."""
    out: list[str] = []
    for ch in unicodedata.normalize("NFKD", text):
        cp = ord(ch)
        if 0x0300 <= cp <= 0x036F or cp == 0x093C:
            continue
        if cp == 0x0901:
            out.append("\u0902")
            continue
        if unicodedata.category(ch) == "Cf":
            continue
        out.append(ch)
    return " ".join("".join(out).lower().split())


def _is_word_char(ch: str) -> bool:
    return unicodedata.category(ch)[0] in {"L", "M", "N"}


def _split_words(text: str) -> list[str]:
    norm = normalize_risk_text(text)
    words: list[str] = []
    buf: list[str] = []
    for ch in norm:
        if _is_word_char(ch):
            buf.append(ch)
        elif buf:
            words.append("".join(buf))
            buf.clear()
    if buf:
        words.append("".join(buf))
    return words


def risk_words(text: str) -> list[str]:
    """Words of a label or command; camelCase yields both joined and split words."""
    plain = _split_words(text)
    spaced = _split_words(_CAMEL_RE.sub(" ", text))
    found = plain if plain == spaced else plain + spaced
    return found + _undisguised(text, plain)


def _undisguised(text: str, plain: list[str]) -> list[str]:
    """Words hidden by lookalike letters or spacing, as in a Cyrillic "Send" or "S e n d".

    Only adds words, so a disguise can never lower a risk. The Mac refuses these labels itself.
    """
    extra: list[str] = []
    if any("a" <= ch <= "z" for ch in text.lower()) and any("\u0370" <= ch <= "\u052f" for ch in text):
        extra += _split_words(normalize_obfuscated_text(text))
    run: list[str] = []
    for word in [*plain, ""]:
        if len(word) == 1:
            run.append(word)
            continue
        if len(run) >= 3:
            extra.append("".join(run))
        run = []
    return extra


@dataclass(frozen=True, slots=True)
class _Rule:
    category: str
    exact: frozenset[str]
    stems: tuple[str, ...]

    def matches(self, word: str) -> bool:
        return word in self.exact or any(word.startswith(stem) for stem in self.stems)


def _rule(category: str, exact: tuple[str, ...], stems: tuple[str, ...]) -> _Rule:
    return _Rule(
        category=category,
        exact=frozenset(normalize_risk_text(w) for w in exact),
        stems=tuple(normalize_risk_text(s) for s in stems),
    )


_RULES: tuple[_Rule, ...] = (
    _rule(
        "delete",
        (
            "trash", "bin", "clear", "discard", "reset", "wipe", "format", "empty", "cut",
            "band", "bandh", "revert", "overwrite", "replace", "archive", "end", "leave",
            "unlink", "unpair", "dilit", "saaf", "khatam", "gayab", "quit",
            "डिलिट", "रद", "खत्म",
        ),
        (
            "deactiv", "disconnect", "delet", "remov", "eras", "destroy", "purg", "terminat",
            "eliminar", "borrar", "supprim", "effacer", "loschen", "excluir", "apagar",
            "hata", "mita", "nikal", "khali", "radd", "cancel", "uda",
            "हटा", "मिटा", "डिलीट", "निकाल", "खाली", "रद्द", "बंद", "बन्द", "रीसेट", "साफ",
            "उड़ा", "उडा",
        ),
    ),
    _rule(
        "pay",
        (
            "pay", "pays", "paid", "paypal", "payment", "payments", "paytm", "gpay", "phonepe",
            "buy", "order", "orders", "donate", "upi", "wire", "bid", "tip", "rent", "invest",
            "pagar", "comprar", "payer", "acheter", "kaufen", "bezahlen",
            "paisa", "paise", "rupay", "rupee", "rupees", "daan", "chanda", "kharcha", "kiraya",
            "पे", "पेटीएम", "पैसा", "पैसे", "यूपीआई", "रुपया", "रुपये", "रुपए", "रूपये",
            "किराया",
        ),
        (
            "purchas", "checkout", "transfer", "refund", "withdraw", "subscri", "unsubscri",
            "book", "kharid", "khareed", "bhugtan", "bhugtaan", "jama", "chuka", "bech",
            "भुगतान", "भुक्तान", "पेमेंट", "खरीद", "ऑर्डर", "आर्डर", "ट्रांसफर", "स्थानांतर",
            "जमा", "सदस्यता", "दान", "चुका", "बेच",
        ),
    ),
    _rule(
        "send",
        (
            "send", "sends", "sending", "resend", "post", "posts", "tweet", "reply", "share",
            "forward", "fwd", "call", "dial", "apply", "invite", "react", "vote", "report",
            "enviar", "envoyer", "senden", "jawab", "prakashit",
            "सेंड", "सेण्ड", "कॉल", "ट्वीट", "रिप्लाई", "रीप्लाई", "फॉरवर्ड", "ब्रॉडकास्ट",
        ),
        (
            "submit", "publish", "upload", "broadcast", "announc", "bhej", "sajha", "saajha",
            "भेज", "पोस्ट", "शेयर", "साझा", "प्रकाशित", "सबमिट", "अपलोड", "जवाब", "रिपोर्ट",
        ),
    ),
    _rule(
        "password",
        (
            "password", "passwd", "passwrd", "pswrd", "pswd", "pasword",
            "passphrase", "passcode", "pascode", "passkey", "pin", "otp", "cvv",
            "cvc", "secret", "token", "credential", "credentials", "pwd",
            "aadhaar", "aadhar", "kunji", "kunjee", "gupt", "chabi", "chaabi",
            "ओटीपी", "पिन", "पासकोड", "पासकी", "सीक्रेट", "टोकन", "गुप्त", "कुंजी", "चाबी",
            "आधार",
        ),
        (
            "पासवर्ड", "क्रेडेंशियल", "वेरिफिकेशन",
        ),
    ),
    _rule(
        "access",
        (
            "allow", "grant", "revoke", "trust", "agree", "consent", "login", "logout",
            "signin", "signout", "signup", "key", "keys",
            "block", "unblock", "ban", "deny", "enable", "disable", "unlock", "admin",
            "private", "protected", "secure", "incognito", "permission", "permissions",
        ),
        (
            "authori", "authenti", "approv", "accept", "verif", "anumati", "manzoor",
            "manjoor", "sweekar", "swikar", "sahmat",
            "अनुमति", "स्वीकार", "सहमत", "मंजूर", "लॉग", "साइन",
        ),
    ),
)

_SHELL_DANGER_RE = re.compile(r"\b(?:rm\s+-rf|drop\s+table)\b", re.IGNORECASE)


def risk_category(text: str) -> str | None:
    """Return the first matching ask-first risk category, or None."""
    if not text:
        return None
    words = risk_words(text)
    for rule in _RULES:
        if any(rule.matches(word) for word in words):
            return rule.category
    joined = f" {' '.join(words)} "
    if any(f" {phrase} " in joined for phrase in _EXTRA_ACCESS_PHRASES):
        return "access"
    return None


def contains_risk_category(text: str, *categories: str) -> bool:
    """True if any word falls in one of the categories, even when an earlier category also matches."""
    if not text:
        return False
    words = risk_words(text)
    return any(
        rule.category in categories and any(rule.matches(word) for word in words)
        for rule in _RULES
    )


def matches_confirm_label(text: str) -> bool:
    """True if a control label, menu item, or editor name carries a risk word."""
    return risk_category(text) is not None


def matches_shell_danger(text: str) -> bool:
    """True if text contains dangerous shell/SQL patterns (e.g. rm -rf, drop table)."""
    return bool(_SHELL_DANGER_RE.search(text or ""))


def matches_action_or_shell_risk(text: str) -> bool:
    """True if text mentions delete/pay/send words or dangerous shell/SQL patterns."""
    return risk_category(text) in ACTION_CATEGORIES or matches_shell_danger(text)


def matches_high_risk_text(text: str) -> bool:
    """True if action text or element label matches send/delete/pay/password or dangerous shell patterns."""
    return risk_category(text) in ASK_CATEGORIES or matches_shell_danger(text)


def is_consequential_request(text: str) -> bool:
    """True if an addressed spoken request mentions sending, deleting, paying, or credentials."""
    return risk_category(text) in ASK_CATEGORIES


class RiskLabelMatcher:
    """Regex-like wrapper exposing ``.search(text)`` for compatibility."""

    def search(self, text: str) -> bool:
        return matches_confirm_label(text)


class HighRiskTextMatcher:
    """Regex-like wrapper exposing ``.search(text)`` for compatibility."""

    def search(self, text: str) -> bool:
        return matches_high_risk_text(text)
