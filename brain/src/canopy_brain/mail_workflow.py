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
_WORDS = ("zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve")
_KEEP = re.compile(
    r"\b(?:newest|latest|most recent)\s+([0-9]+|[a-z]+)\b|"
    rf"\b([0-9]+|{'|'.join(_WORDS)})\s+(?:newest|latest|most recent)\b", re.I
)


def proof_matches(operation: str, evidence: str, keep: int | None = None) -> bool:
    return (operation in _PROOF and isinstance(evidence, str)
            and re.fullmatch(_PROOF[operation], evidence) is not None
            and (keep is None or evidence.endswith(f", kept {keep}")))


def requested_keep(goal: str) -> int | None:
    counts = _KEEP.findall(goal.casefold())
    if not counts:
        return None
    first, last = counts[-1]
    token = first or last
    if token.isdecimal() and len(token) <= 4:
        return int(token)
    return _WORDS.index(token) if token in _WORDS else -1


def matches_scope(clauses: list[str], literals: list[str], args: dict) -> bool:
    """Only a scoped user clause may request message access, even before review."""
    literal = r"\ufffc([0-9]{1,8})\ufffc"
    scope = rf"{literal} in {literal} of account {literal}"
    scopes = [(requested_operation(part), match) for part in clauses
              for match in re.finditer(scope, part, re.I)]
    if len(scopes) != 1:
        return False
    operation, match = scopes[0]
    # Search can preview an archive. Reading selected headers cannot authorize
    # searching the rest of the list, or vice versa.
    allowed = {
        "read": {"read"},
        "search": {"search", "archive"},
        "prepare": {"archive"},
        "archive": {"archive"},
    }
    if operation not in allowed.get(args["operation"], set()):
        return False
    indices = [int(i) for i in match.groups()]
    return (all(i < len(literals) for i in indices)
            and tuple(literals[i] for i in indices) == (args["text"], args["value"], args["target"]))


def archive_scope(args: dict) -> tuple:
    return tuple(args[key] for key in ("target", "value", "text", "count"))


def requires_mail(goal: str) -> bool:
    return bool(re.search(r"\b(?:archive|smart mailbox|categor(?:y|ies)|search|read|find|favorites)\b", goal, re.I))


def requested_operation(clause: str) -> str | None:
    """Use masked goal clauses, so search terms cannot grant a write."""
    clause = re.sub(r"^(?:in (?:apple )?mail |(?:can|could|would) you (?:please )?)", "", clause.lower())
    if match := re.match(r"(archive|search|find|read)\b", clause):
        return "search" if match[1] == "find" else match[1]
    if re.match(r"(?:add|favorite)\b.*\bfavorites?\b", clause):
        return "favorite"
    if re.match(r"(?:open|show|select|switch to)\b", clause):
        if re.search(r"\bsmart mailbox\b", clause):
            return "smart"
        if re.search(r"\bcategor(?:y|ies)\b", clause):
            return "category"
    return None
