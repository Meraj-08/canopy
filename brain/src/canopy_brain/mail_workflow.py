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
_ORDER = r"(?:newest|latest|most recent)"
_COUNT = rf"(?:0|[1-9][0-9]{{0,2}}|1000|{'|'.join(_WORDS)})"
_KEEP = re.compile(
    rf"(?:^|\b(?:keep(?:ing)?|preserv(?:e|ing)|except) (?:the )?)"
    rf"(?:{_ORDER} ({_COUNT})|({_COUNT}) {_ORDER})"
    r"(?: (?:messages|emails|matches))?(?=$|(?:[,.;!?]| (?:and|then)) (?!\d))", re.I
)
_PREFIX = r"^(?:in (?:apple )?mail |(?:can|could|would) you (?:please )?)?"
_LITERAL = r"\ufffc([0-9]{1,8})\ufffc"
_SCOPE = rf"{_LITERAL} in {_LITERAL} of (?:the )?account {_LITERAL}"
_FILTER = {
    "search": r"(?:search(?: for)?|find) ",
    "read": r"read selected (?:headers|messages) matching ",
    "archive": r"archive (?:all )?(?:messages|emails) matching ",
}
_NAME = rf"(?:[a-z][a-z0-9-]{{0,95}}|{_LITERAL})"
_VIEW = r"(?:open|show|select|switch to) (?:the )?"
_ORGANIZE = {
    "category": rf"{_VIEW}(?P<name>{_NAME}) category",
    "smart": rf"{_VIEW}(?P<name>{_NAME}) smart mailbox",
    "favorite": rf"add (?:the )?(?P<name>{_NAME}) smart mailbox to favorites",
}


def proof_matches(operation: str, evidence: str, keep: int | None = None) -> bool:
    return (operation in _PROOF and isinstance(evidence, str)
            and re.fullmatch(_PROOF[operation], evidence) is not None
            and (keep is None or evidence.endswith(f", kept {keep}")))


def requested_keep(goal: str) -> int | None:
    # A word boundary can split a grouped or fractional number. Accept only
    # one complete count phrase. An ambiguous preservation request fails closed.
    text = " ".join(goal.casefold().split()).rstrip(".!?।")
    orders = re.findall(rf"\b{_ORDER}\b", text)
    if not orders:
        return 0 if re.search(r"\barchive all (?:messages|emails)\b", text) else None
    match = _KEEP.search(text)
    if len(orders) != 1 or not match:
        return -1
    token = match[1] or match[2]
    return int(token) if token.isdecimal() else _WORDS.index(token)


def matches_scope(clauses: list[str], literals: list[str], args: dict) -> bool:
    """Only a scoped user clause may request message access, even before review."""
    # Exact app activations have already been removed. Any remaining clause
    # could restrict which headers may be previewed, even across punctuation.
    if len(clauses) != 1:
        return False
    part = clauses[0]
    operation = requested_operation(part)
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
    # Require an affirmative filter. A substring anywhere in a sentence
    # cannot distinguish "matching" from "not matching" or an exclusion.
    match = re.match(_PREFIX + _FILTER[operation] + _SCOPE, part, re.I)
    if not match:
        return False
    suffix = part[match.end():]
    if suffix and (operation != "archive" or not suffix.startswith(" ")
                   or not _KEEP.fullmatch(suffix[1:].casefold().removeprefix("while "))):
        return False
    indices = [int(i) for i in match.groups()]
    return (all(i < len(literals) for i in indices)
            and tuple(literals[i] for i in indices) == (args["text"], args["value"], args["target"]))


def organization_target(clause: str, operation: str) -> str | None:
    """Return the name or masked literal only for an exact organization request."""
    if operation not in _ORGANIZE:
        return None
    match = re.fullmatch(_PREFIX + _ORGANIZE[operation] + r"(?: in (?:apple )?mail)?", clause, re.I)
    return match["name"] if match else None


def matches_organization(clauses: list[str], literals: list[str], args: dict) -> bool:
    """Bind the named destination before any native review or signature."""
    operation = args["operation"]
    parts = [part for part in clauses if requested_operation(part) == operation]
    if len(parts) != 1:
        return False
    name = organization_target(parts[0], operation)
    if name is None:
        return False
    if quoted := re.fullmatch(_LITERAL, name):
        index = int(quoted[1])
        if index >= len(literals):
            return False
        name = literals[index]
    return args["text"] == name and (operation != "favorite" or
                                     (args["target"] == "Smart Mailboxes" and args["value"] == name))


def archive_scope(args: dict) -> tuple:
    return tuple(args[key] for key in ("target", "value", "text", "count"))


def requires_mail(goal: str) -> bool:
    return bool(re.search(r"\b(?:archive|smart mailbox|categor(?:y|ies)|search|read|find|favorites)\b", goal, re.I))


def requested_operation(clause: str) -> str | None:
    """Use masked goal clauses, so search terms cannot grant a write."""
    clause = re.sub(_PREFIX, "", clause.lower())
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
