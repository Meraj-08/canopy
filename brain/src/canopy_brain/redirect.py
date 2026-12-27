"""A keep-count correction narrows existing Mail work. It never grants archive access."""
from __future__ import annotations

import re
from dataclasses import dataclass

from .commands import Command, CommandKind
from .goal_check import TASK_PREFIX, _APP, _clauses, _masked_goal, _QUOTED, requested_app
from . import mail_workflow as mail

MAIL = "com.apple.mail"
_NUMBERS = "one two three four five six seven eight nine ten eleven twelve".split()
_CORRECTION_PREFIX = re.compile(rf"^(?:(?:actually|instead|{TASK_PREFIX})[,\s]+)+", re.I)
_KEEP = re.compile(r"keep(?:ing)? (?:the )?(?:latest|newest|most recent) ", re.I)
# task_steps splits the original comma-separated request into clauses. Match
# the unfinished scope as a whole, never quoted dictation or a second action.
_ARCHIVE = re.compile(
    r'(?:(?:in )?(?:apple )?mail (?:then )?)?'
    r'archive (?:all )?(?:messages|emails) matching "(?P<query>[^"]+)" '
    r'in "(?P<mailbox>[^"]+)" of account "(?P<account>[^"]+)"'
    r'(?: (?:then |while )?(?P<keep>keep(?:ing)? .+))?', re.I)
_NEGATIVE = re.compile(
    r"(?:^|(?<=[\s,;.!?।]))(?:no|nahi|nahin|नहीं|मत|mat|do not|not|never|don't|dont)(?=$|[\s,;.!?।]),?", re.I)


def mail_negation_refusal(goal: str, correction: str = "", *, active_app: str | None) -> str | None:
    """Check the complete request before a verified step can split off the cue."""
    masked = _masked_goal(goal)
    leading = _NEGATIVE.match(_masked_goal(correction)) or _NEGATIVE.match(masked)
    if not leading and not _NEGATIVE.search(masked):
        return None
    in_mail = active_app == MAIL
    pending_cue = False
    for clause in _clauses(masked):
        # A comma can separate a standalone “no” from the clause it modifies.
        negative = leading or pending_cue or _NEGATIVE.search(clause)
        pending_cue = bool(_NEGATIVE.fullmatch(clause))
        part = _CORRECTION_PREFIX.sub("", " ".join(_NEGATIVE.sub(" ", clause).split()))
        if destination := requested_app(part):
            in_mail = destination.casefold() == "mail"
            continue
        # In an active Mail request “in Notes” can name a mailbox. Only an
        # explicit app switch above can disambiguate that from a Notes search.
        if negative and (live := mail.live_request(part)) and (in_mail or live.account):
            return mail.scope_refusal(masked)
        if target := re.search(rf"\bin (?:apple )?({_APP})(?!\w)", part, re.I):
            in_mail = target[1].casefold() == "mail"
        if negative and (mail.is_mail_clause(part, in_mail=in_mail)
                         or (in_mail and mail.live_count(part) is not None)):
            return mail.scope_refusal(masked)
    return None


def _count(text: str) -> int | None:
    text = " ".join(text.casefold().split()).rstrip(".!")
    if not (prefix := _KEEP.match(text)):
        return None
    number = re.sub(r" (?:messages|emails|matches)$", "", text[prefix.end():])
    if number in _NUMBERS:
        return _NUMBERS.index(number) + 1
    if re.fullmatch(r"0|[1-9][0-9]{0,2}|1000", number):
        return int(number)
    return None


def revise_remaining(app: str, remaining: str, change: str) -> str | None:
    """A relative exclusion must not replace the goal or expand an ambiguous scope."""
    # Match task_steps prefixes and nested correction cues before deciding
    # whether this is a new goal. Preserve the original text for other edits.
    exclusion = _CORRECTION_PREFIX.sub("", change.strip())
    live = mail.live_request(remaining)
    if live and live.operation in {"prepare", "archive"}:
        if (count := mail.live_count(exclusion)) is not None:
            return live.corrected(count) if app == MAIL and count > 0 else None
        if re.search(r"\b(?:keep|leaving|rakho|rakhte)\b|रखो|रखते", _masked_goal(exclusion), re.I) and not mail.live_request(change):
            return None
    count = mail.localized_correction(exclusion)
    if count is None:
        if not re.match(r"keep\s+(?:the\s+)?(?:latest|newest|most\s+recent)\b", exclusion, re.I):
            return change
        count = _count(exclusion)
    scope = ArchiveRevision.from_remaining(remaining)
    if app != MAIL or not count or count < 1 or not scope:
        return None
    return (f'archive messages matching "{scope.query}" in "{scope.mailbox}" '
            f'of account "{scope.account}" while keeping the newest {count}')


@dataclass
class ArchiveRevision:
    """Reconstructed from the user's goal. Selection proof never crosses a pause."""
    account: str
    mailbox: str
    query: str
    count: int | None
    prepared: bool = False
    archived: bool = False
    prepare_only: bool = False

    @classmethod
    def from_remaining(cls, remaining: str) -> ArchiveRevision | None:
        if live := mail.live_request(remaining):
            if live.operation == "search":
                return None
            return cls(live.account, live.mailbox, live.query, live.keep, prepare_only=live.operation == "prepare")
        if "\ufffc" not in remaining and (parsed := mail.localized_request(_masked_goal(remaining))):
            operation, match, _ = parsed
            keep = mail.requested_keep(_masked_goal(remaining))
            literals = [m[0][1:-1] for m in _QUOTED.finditer(remaining)]
            if operation != "archive" or any('"' in value or not value for value in literals):
                return None
            return cls(*(literals[int(match[key])] for key in ("account", "mailbox", "query")), keep)
        match = _ARCHIVE.fullmatch(remaining)
        if not match:
            return None
        count = mail.requested_keep(_masked_goal(remaining))
        if match["keep"] and _count(match["keep"]) is None:
            return None
        return cls(match["account"], match["mailbox"], match["query"], count)

    def permits(self, cmd: Command, app: str) -> bool:
        if cmd.kind == CommandKind.DONE:
            return self.archived or (self.prepare_only and self.prepared)
        if cmd.is_read_only:
            return True
        args = cmd.args
        if (app != MAIL or self.archived or (self.prepare_only and self.prepared) or cmd.kind.value != "mail"
                or args.get("target") != self.account or args.get("value") != self.mailbox
                or args.get("text") != self.query):
            return False
        if args.get("operation") == "search":
            return not self.prepared and "count" not in args
        return (args.get("operation") == ("archive" if self.prepared else "prepare")
                and type(args.get("count")) is int and args["count"] == self.count)
