"""Mail command constraints and count-only receipts. No message data or grants."""
from __future__ import annotations

import re

APP = "com.apple.mail"
_PROOF = {
    "read": r"Mail read matched [0-9]{1,3}",
    "search": r"Mail search matched [0-9]{1,3}",
    "prepare": r"Mail selection verified (?:[1-9]|1[0-6]), kept [0-9]{1,3}",
    "archive": r"Mail archive verified (?:[1-9]|1[0-6]), kept [0-9]{1,3}",
    "category": "Mail category verified",
    "smart": "Mail Smart Mailbox verified",
    "favorite": "Mail favorite verified",
}
FIXED_PROOF = "(?:" + "|".join(_PROOF.values()) + ")"
_WORDS = ("zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten")
_KEEP = re.compile(r"\b(?:newest|latest|most recent)\s+([0-9]+|[a-z]+)\b", re.I)


def proof_matches(operation: str, evidence: str, keep: int | None = None) -> bool:
    return (operation in _PROOF and isinstance(evidence, str)
            and re.fullmatch(_PROOF[operation], evidence) is not None
            and (keep is None or evidence.endswith(f", kept {keep}")))


def requested_keep(goal: str) -> int | None:
    counts = _KEEP.findall(goal.casefold())
    if not counts:
        return None
    token = counts[-1]
    if token.isdecimal() and len(token) <= 4:
        return int(token)
    return _WORDS.index(token) if token in _WORDS else -1


def archive_scope(args: dict) -> tuple:
    return tuple(args[key] for key in ("target", "value", "text", "count"))


def requires_mail(goal: str) -> bool:
    return bool(re.search(r"\b(?:archive|smart mailbox|categor(?:y|ies)|search)\b", goal, re.I))
