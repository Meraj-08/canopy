"""Mail command constraints and count-only receipts. No message data or grants."""
from __future__ import annotations

import re
from collections.abc import Iterator
from dataclasses import dataclass
from enum import Enum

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
_LITERAL = r"\ufffc([0-9]{1,8})\ufffc"
_HI_MATCH = r"(?:से मेल खाते|वाले)"
_HINGLISH_ADJECTIVE = r"(?:waale|wale|vaale)"
_HINGLISH_MATCH = rf"(?:se (?:matching|match karne wale)|{_HINGLISH_ADJECTIVE})"
_HI_SEARCH = r"(?: वाले(?: संदेश| ईमेल)?)? (?:खोजो|ढूँढो|ढूंढो|सर्च करो)"
_HINGLISH_SEARCH = rf"(?: {_HINGLISH_ADJECTIVE}(?: messages| emails)?)? (?:search karo|dhundo|dhoondo|khojo)"
_HI_PREPARE = rf" {_HI_MATCH} संदेश आर्काइव के लिए चुनो"
_HINGLISH_PREPARE = rf" {_HINGLISH_MATCH} messages archive ke liye select karo"
_EN_NUMBERS = "zero one two three four five six seven eight nine ten eleven twelve"
_HINGLISH_NUMBERS = "zero ek do teen chaar|char paanch|panch chhe|chhah saat aath nau das gyarah baarah|barah"


@dataclass(frozen=True)
class Wording:
    scope: str
    search: str
    read: str
    archive: str
    order: str
    keep: str
    numbers: str
    cues: str
    example: str
    count_example: str
    prepare: str = ""


# Scope positions are named because Hindi puts the account first. Only masked
# literals can fill these slots. No regex below inspects message text.
_WORDING = {
    "en": Wording(
        r"{query} in {mailbox} of (?:the )?account {account}",
        r"(?:search(?: for)?|find) {scope}", r"read selected (?:headers|messages) matching {scope}",
        r"archive (?:all )?(?:messages|emails) matching {scope}",
        r"(?:newest|latest|most recent)", r"(?:keep(?:ing)?|preserv(?:e|ing)|except) (?:the )?",
        _EN_NUMBERS,
        r"\b(?:archive|smart mailbox|categor(?:y|ies)|search|read|find|favorites)\b",
        'Try this — Search for "PR" in "Inbox" of account "Work".',
        'The Mail plan has the wrong count. Try “keep the newest 5”.'),
    "hi": Wording(
        r"(?:(?:मेल|mail) में )?{account} (?:खाते|अकाउंट) के {mailbox} में {query}",
        "{scope}" + _HI_SEARCH,
        r"{scope} से मेल खाते (?:चुने हुए|चयनित) (?:संदेश|ईमेल|हेडर) पढ़ो",
        rf"{{scope}} {_HI_MATCH} (?:सभी )?(?:संदेश|ईमेल) (?:आर्काइव|संग्रहित) करो",
        r"(?:सबसे नए|सबसे नये|नवीनतम|लेटेस्ट)", r"{order} {count}(?: संदेश| ईमेल)? रखो",
        "शून्य एक दो तीन चार पाँच|पांच छह|छः सात आठ नौ दस ग्यारह बारह",
        r"खोजो|ढूँढो|ढूंढो|सर्च|पढ़ो|आर्काइव|संग्रहित|रखो",
        'ऐसे कहें — "Work" खाते के "Inbox" में "PR" खोजो।',
        'संख्या मेल नहीं खाती। ऐसे कहें — सबसे नए ५ रखो।',
        "{scope}" + _HI_PREPARE),
    "hinglish": Wording(
        r"(?:mail (?:mein|me) )?{account} (?:account|khate) ke {mailbox} (?:mein|me) {query}",
        "{scope}" + _HINGLISH_SEARCH,
        r"{scope} se (?:matching|match karne wale) selected (?:messages|emails|headers) (?:padho|read karo)",
        rf"{{scope}} {_HINGLISH_MATCH} (?:sab |saare |all )?(?:messages|emails) archive karo",
        r"(?:latest|newest|sabse naye|sabse nae)", r"{order} {count}(?: messages| emails)? rakho",
        " ".join(f"{local}|{english}" if local != english else local
                 for local, english in zip(_HINGLISH_NUMBERS.split(), _EN_NUMBERS.split(), strict=True)),
        r"\b(?:khojo|dhundo|dhoondo|padho|rakho|(?:archive|search|read) karo|alawa)\b",
        'Aise bolo — "Work" account ke "Inbox" mein "PR" search karo.',
        'Count galat hai. Aise bolo — latest 5 rakho.',
        "{scope}" + _HINGLISH_PREPARE),
}
_EN = _WORDING["en"]
_WORDS = _EN.numbers.split()
_ORDER = _EN.order
_COUNT = rf"(?:0|[1-9][0-9]{{0,2}}|1000|{'|'.join(_WORDS)})"
_KEEP = re.compile(
    rf"(?:^|\b{_EN.keep})(?:{_ORDER} ({_COUNT})|({_COUNT}) {_ORDER})"
    r"(?: (?:messages|emails|matches))?(?=$|(?:[,.;!?]| (?:and|then)) (?!\d))", re.I
)
_PREFIX = r"^(?:in (?:apple )?mail |(?:can|could|would) you (?:please )?)?"


def _number_words(words: Wording) -> dict[str, int]:
    return {word: i for i, variants in enumerate(words.numbers.split()) for word in variants.split("|")}


def _keep_pattern(words: Wording) -> str:
    digits = r"0|[1-9][0-9]{0,2}|1000|०|[१-९][०-९]{0,2}|१०००"
    return words.keep.format(order=words.order, count=rf"(?P<count>{digits}|{'|'.join(_number_words(words))})")


def _value(words: Wording, token: str) -> int:
    return int(token) if token.isdecimal() else _number_words(words)[token.casefold()]


def localized_correction(text: str) -> int | None:
    """None for unrelated requests, -1 for an incomplete or ambiguous correction."""
    text = " ".join(text.split()).rstrip(".!।")
    for words in (_WORDING["hi"], _WORDING["hinglish"]):
        if match := re.fullmatch(_keep_pattern(words), text, re.I):
            return _value(words, match["count"])
        if re.match(words.order + r"(?: |$)", text, re.I):
            return -1
    return None


def _scope_match(part: str, words: Wording, operation: str) -> re.Match | None:
    slots = {key: rf"\ufffc(?P<{key}>[0-9]{{1,8}})\ufffc" for key in ("query", "mailbox", "account")}
    pattern = getattr(words, operation).format(scope=words.scope.format(**slots))
    if words is _EN:
        pattern = _PREFIX + pattern
        if operation == "archive":
            pattern += r"(?: (?P<suffix>.+))?"
    elif operation in {"archive", "prepare"}:
        pattern += rf"(?:,? {_keep_pattern(words)})?"
    return re.fullmatch(pattern, part, re.I)


def localized_request(part: str) -> tuple[str, re.Match, int] | None:
    if part.count("\ufffc") != 6:
        return None
    for words in (_WORDING["hi"], _WORDING["hinglish"]):
        for operation in ("search", "read", "archive", "prepare"):
            if match := _scope_match(part, words, operation):
                token = match.groupdict().get("count")
                return operation, match, _value(words, token) if token else 0
    return None


def scope_refusal(masked: str, *, wrong_count: bool = False) -> str:
    words = next((w for w in (_WORDING["hi"], _WORDING["hinglish"]) if re.search(w.cues, masked, re.I)), _EN)
    return words.count_example if wrong_count else words.example


_NAME = rf"(?:[a-z][a-z0-9-]{{0,95}}|{_LITERAL})"
_VIEW = r"(?:open|show|select|switch to) (?:the )?"
_ORG_PREFIX = re.compile(r"^(?:मेल|mail) (?:में|mein|me) ", re.I)
_ORGANIZE = {
    "category": rf"{_VIEW}(?P<name>{_NAME}) category",
    "smart": rf"{_VIEW}(?P<name>{_NAME}) smart mailbox",
    "favorite": rf"add (?:the )?(?P<name>{_NAME}) smart mailbox to favorites",
}


def proof_matches(operation: str, evidence: str, keep: int | None = None) -> bool:
    return (operation in _PROOF and isinstance(evidence, str)
            and re.fullmatch(_PROOF[operation], evidence) is not None
            and (keep is None or evidence.endswith(f", kept {keep}")))


def explicit_all(clause: str) -> bool:
    # Only call on grammar-matched syntax with quoted literals masked.
    return not {"all", "सभी", "sab", "saare"}.isdisjoint(clause.casefold().split())


def requested_keep(goal: str) -> int | None:
    # A word boundary can split a grouped or fractional number. Accept only
    # one complete count phrase. An ambiguous preservation request fails closed.
    text = " ".join(goal.casefold().split()).rstrip(".!?।")
    if parsed := localized_request(text):
        return parsed[2] if parsed[0] in {"archive", "prepare"} and (parsed[2] or explicit_all(text)) else None
    if live := parse_live_clause(text):
        return live.keep if live.operation != "search" else None
    orders = re.findall(rf"\b{_ORDER}\b", text)
    if not orders or "rakho" in text:
        if (count := localized_correction(text)) is not None:
            return count
    if not orders:
        return 0 if re.search(r"\barchive all (?:messages|emails)\b", text) else None
    match = _KEEP.search(text)
    if len(orders) != 1 or not match:
        return -1
    token = match[1] or match[2]
    return int(token) if token.isdecimal() else _WORDS.index(token)


def _english_scope(clause: str, operation: str) -> re.Match | None:
    match = _scope_match(clause, _EN, operation)
    if not match:
        return None
    suffix = match.groupdict().get("suffix")
    if suffix and not _KEEP.fullmatch(suffix.casefold().removeprefix("while ")):
        return None
    return match


def matches_scope(clauses: list[str], literals: list[str], args: dict) -> bool:
    """Only a scoped user clause may request message access, even before review."""
    # Exact app activations have already been removed. Any remaining clause
    # could restrict which headers may be previewed, even across punctuation.
    if len(clauses) != 1:
        return False
    part = clauses[0]
    if parse_live_clause(part):
        # Unquoted slots are constructed only by the local route.
        return False
    parsed = localized_request(part)
    operation = parsed[0] if parsed else _english_operation(part)
    # Search can preview an archive. Reading selected headers cannot authorize
    # searching the rest of the list, or vice versa.
    allowed = {
        "read": {"read"},
        "search": {"search", "archive"},
        "prepare": {"archive", "prepare"},
        "archive": {"archive"},
    }
    if operation not in allowed.get(args["operation"], set()):
        return False
    # Require an affirmative filter. A substring anywhere in a sentence
    # cannot distinguish "matching" from "not matching" or an exclusion.
    if parsed:
        _, match, _ = parsed
    else:
        match = _english_scope(part, operation)
        if not match:
            return False
    indices = [int(match[key]) for key in ("query", "mailbox", "account")]
    return (all(i < len(literals) for i in indices)
            and tuple(literals[i] for i in indices) == (args["text"], args["value"], args["target"]))


def organization_target(clause: str, operation: str) -> str | None:
    """Return the name or masked literal only for an exact organization request."""
    if operation not in _ORGANIZE:
        return None
    clause = _ORG_PREFIX.sub("", clause)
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
    return any(re.search(words.cues, goal, re.I) for words in _WORDING.values())


class Destination(Enum):
    MAIL = "mail"
    OTHER = "other"
    UNKNOWN = "unknown"


NEGATIVE = re.compile(
    r"(?:^|(?<=[\s,;.!?।]))(?:no|nahi|nahin|नहीं|मत|mat|do not|not|never|don't|dont)(?=$|[\s,;.!?।]),?", re.I)


@dataclass(frozen=True)
class MailClause:
    text: str
    destination: Destination
    negative: bool
    affirmative: str  # Refusal checks only. Never use this to authorize a command.


def walk_goal(goal: str, *, active_app: str | None = APP, negative_replacement: bool = False) -> Iterator[MailClause]:
    # goal_check uses the single-clause grammar above to keep counts attached.
    from .goal_check import _clauses, _CORRECTION_PREFIX, _INLINE_APP, requested_app

    destination = Destination.MAIL if active_app == APP else Destination.UNKNOWN
    # A trailing app name can also be a mailbox in a negated replacement.
    # Keep the stricter refusal for this ambiguity without granting a positive command.
    ambiguous = negative_replacement and active_app == APP and parse_live_clause(goal) is not None
    pending_cue = False
    for text in _clauses(goal):
        negative = pending_cue or bool(NEGATIVE.search(text))
        pending_cue = bool(NEGATIVE.fullmatch(text))
        part = _CORRECTION_PREFIX.sub("", " ".join(NEGATIVE.sub(" ", text).split()))
        app = "Mail" if part.casefold() == "मेल खोलो" else requested_app(part)
        if app:
            destination = Destination.MAIL if app.casefold() == "mail" else Destination.OTHER
        elif target := _INLINE_APP.search(part):
            name = target[1] or target[2] or target[3]
            destination = Destination.MAIL if name.casefold() in {"mail", "मेल"} else Destination.OTHER
        yield MailClause(text, Destination.MAIL if ambiguous else destination, negative, part)


def _complete_mail_clause(clause: str) -> bool:
    if live := parse_live_clause(clause):
        return bool(live.account and live.mailbox)
    if localized_request(clause):
        return True
    operation = _english_operation(clause)
    if operation in _ORGANIZE:
        return organization_target(clause, operation) is not None
    return bool(operation and _english_scope(clause, operation))


def is_mail_clause(clause: str, *, destination: Destination, parked_archive: bool) -> bool:
    if _complete_mail_clause(clause):
        return True
    if destination is Destination.OTHER:
        return False
    # A search term cannot become an archive or count instruction.
    if (_english_operation(clause) == "search"
            or any(re.fullmatch(words.search.format(scope=r".+"), clause, re.I)
                   for words in _WORDING.values())):
        return destination is Destination.MAIL
    if destination is Destination.MAIL:
        return bool(requested_operation(clause) or requires_mail(clause) or requested_keep(clause) is not None
                    or _parse_count(clause) is not None)
    if parked_archive and (_parse_count(clause) is not None or localized_correction(clause) is not None or _KEEP.fullmatch(clause)):
        return True
    return bool(re.fullmatch(
        _PREFIX + r"archive (?:.* )?(?:messages|emails)(?: .*)?"
        r"|(?:.* )?(?:messages|emails) archive karo|(?:.* )?(?:संदेश|ईमेल) (?:आर्काइव|संग्रहित) करो",
        clause, re.I))


def requested_operation(clause: str) -> str | None:
    """Use masked goal clauses, so search terms cannot grant a write."""
    if live := parse_live_clause(clause):
        return live.operation
    if parsed := localized_request(clause):
        return parsed[0]
    return _english_operation(clause)


def _english_operation(clause: str) -> str | None:
    if _ORG_PREFIX.match(clause):
        return next((op for op in _ORGANIZE if organization_target(clause, op)), None)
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


@dataclass(frozen=True)
class LiveRequest:
    operation: str
    account: str
    mailbox: str
    query: str
    keep: int
    # Retain the user's original scope when correcting an unfinished request.
    before_count: str
    after_count: str

    def corrected(self, count: int) -> str:
        return self.before_count + str(count) + self.after_count

    def arguments(self, prepared: bool) -> dict:
        op = "prepare" if self.operation == "archive" and not prepared else self.operation
        args = dict(operation=op, expect="mail_live", target=self.account, value=self.mailbox, text=self.query)
        if op != "search":
            args["count"] = self.keep
        return args


@dataclass(frozen=True)
class LiveWords:
    prefix: str
    search: str
    archive: str
    prepare: str
    previous: str
    keep: str
    rest: str
    scope: str


# Separators are reserved, never a fallback part of a filter or name.
_LIVE = {
    "en": LiveWords(
        r"(?:in (?:apple )?mail,? )?", r"search (?:for )?(?!for(?: |$))(.+)",
        r"archive (?:(?:(?:all |old )?(?:messages|emails)|the old ones) )?matching (.+)",
        r"prepare (?:messages )?matching (.+) for archive", r"archive (?:those|the search) matches",
        r"(?:(?:but |and )?keep|leaving|keeping) (?:the )?(?:newest|latest|last|most recent) {n}",
        r"and archive the rest matching (.+)",
        r"(?P<query>.+?)(?: in (?!account )(?P<mailbox>.+?))?(?: (?:of|in) account (?P<account>.+))?"),
    "hi": LiveWords(
        r"(?:(?:मेल|mail) में,? )?", r"(.+?)" + _HI_SEARCH,
        rf"(.+) {_HI_MATCH} (?:सभी )?(?:संदेश|ईमेल) (?:आर्काइव|संग्रहित) करो",
        r"(.+)" + _HI_PREPARE, r"खोज के परिणाम आर्काइव करो",
        r"(?:(?:लेकिन|पर|और) )?(?:सबसे नए|नवीनतम|आखिरी|अंतिम) {n}(?: संदेश)? (?:रखो|रखते हुए)",
        r"और (.+) से मेल खाते बाकी संदेश आर्काइव करो",
        r"(?:(?P<account>.+?) (?:खाते|अकाउंट) (?:के |में ))?(?:(?P<mailbox>.+?) में )?(?P<query>.+)"),
    "hinglish": LiveWords(
        r"(?:mail (?:mein|me),? )?", r"(.+?)" + _HINGLISH_SEARCH,
        rf"(.+?) {_HINGLISH_MATCH} (?:sab |saare |all )?(?:messages|emails) archive karo",
        r"(.+?)" + _HINGLISH_PREPARE, r"search results archive karo",
        r"(?:(?:lekin|par|aur) )?(?:latest|newest|last|sabse naye|aakhri) {n}(?: messages)? (?:rakho|rakhte hue)",
        r"aur (.+) se matching baaki messages archive karo",
        r"(?:(?P<account>.+?) (?:account|khate) (?:ke |mein |me ))?(?:(?P<mailbox>.+?) (?:mein|me) )?(?P<query>.+)"),
}
_DIGITS = r"0|[1-9][0-9]{0,2}|1000|०|[१-९][०-९]{0,2}|१०००"
_RESERVED = set("""
for search prepare all old older oldest the ones rest unread read flagged unflagged starred from before after since until
with attachments attachment week today yesterday tomorrow only sender subject dated messages emails
aaj kal आज कल
पुराने पुरानी पुराना अपठित पिछले पहले बाद सिर्फ केवल साथ सभी खोजो सर्च संदेश ईमेल
purane purana purani pichle pehle baad sirf bas sab saare messages emails
in of account and or then but keep keeping leaving latest newest last recent matching archive
not no never nor neither minus ignore excluding avoid other than don't dont except without unless skip only instead plus
के में खाते अकाउंट से और या फिर लेकिन पर रखो रखते नए नवीनतम आखिरी अंतिम आर्काइव नहीं नही मत छोड़कर छोडकर अलावा बिना
account khate ke mein me se aur ya phir lekin par rakho rakhte naye aakhri karo nahi nahin nhi mat alawa alava bina
वाले waale wale vaale chhodkar
""".split())
for _words in _WORDING.values():
    _RESERVED.update(_number_words(_words))


def _live_keep(language: str) -> str:
    names = "|".join(_number_words(_WORDING[language]))
    return _LIVE[language].keep.format(n=rf"(?P<count>{_DIGITS}|{names})")


def _single_mail_clause(clauses: list[MailClause]) -> bool:
    return len(clauses) == 1 and clauses[0].destination is Destination.MAIL and not clauses[0].negative


def live_count(change: str) -> int | None:
    return _parse_count(change) if _single_mail_clause(list(walk_goal(change))) else None


def live_request(goal: str) -> LiveRequest | None:
    # Parse original syntax so splitting can never discard an unsupported word.
    return parse_live_clause(goal) if _single_mail_clause(list(walk_goal(goal))) else None


def _parse_count(change: str) -> int | None:
    for language in _LIVE:
        if match := re.fullmatch(_live_keep(language), change.strip().rstrip(".!।"), re.I):
            return _value(_WORDING[language], match["count"])
    return None


def _literal_words(value: str) -> bool:
    # No punctuation clauses, extra counts, or implicit scope cues inside a slot.
    return (len(value) <= 96 and not _RESERVED.intersection(value.casefold().split())
            and all(c.isalpha() or c == " " or "\u0900" <= c <= "\u0963" for c in value))


def parse_live_clause(goal: str) -> LiveRequest | None:
    """Parse one unquoted request, without consulting the screen or a planner."""
    text = " ".join(goal.split()).rstrip(".!।")
    if len(text) > 420 or not text or any(c in text for c in '"“”‘’\ufffc'):
        return None
    if not re.search(r"search|archive|prepare|खोजो|ढूँढो|ढूंढो|सर्च|आर्काइव|संग्रहित|dhundo|dhoondo|khojo", text, re.I):
        return None
    for language, words in _LIVE.items():
        original = part = re.sub("^" + words.prefix, "", text, flags=re.I)
        count = 0
        if first := re.fullmatch(_live_keep(language) + " " + words.rest, part, re.I):
            count = _value(_WORDING[language], first["count"])
            scope = first[2]
            operation = "archive"
            split = first.span("count")
        else:
            suffix = re.search(r",? " + _live_keep(language) + "$", part, re.I)
            if suffix:
                count = _value(_WORDING[language], suffix["count"])
                part = part[:suffix.start()]
                split = suffix.span("count")
            else:
                lead, tail = {"en": (" keep the newest ", ""), "hi": (" सबसे नए ", " रखो"),
                              "hinglish": (" latest ", " rakho")}[language]
                original = part + lead + tail
                split = (len(part + lead), len(part + lead))
            if re.fullmatch(words.previous, part, re.I):
                if not count:
                    return None
                return LiveRequest("archive", "", "", "", count, original[:split[0]], original[split[1]:])
            for operation in ("search", "archive", "prepare"):
                if match := re.fullmatch(getattr(words, operation), part, re.I):
                    break
            else:
                continue
            if operation == "search" and suffix:
                return None
            scope = match[1]
        # A missing or zero cutoff cannot mean every match. “All” is
        # grammar syntax only, never a token in a filter or name.
        if operation != "search" and not count and not explicit_all(part):
            return None
        fields = re.fullmatch(words.scope, scope, re.I)
        if not fields or not all(_literal_words(v) for v in fields.groups() if v):
            # "Search results archive karo" starts like an English search.
            continue
        if fields["query"].casefold() in {"the old ones", "the rest", "old ones", "them", "those", "बाकी", "baaki"}:
            return None
        return LiveRequest(operation, fields["account"] or "", fields["mailbox"] or "",
                           fields["query"], count, original[:split[0]], original[split[1]:])
    return None


def unclear_live_request(goal: str, *, active_app: str | None = APP) -> str | None:
    return _unclear_clauses(walk_goal(goal, active_app=active_app))


def route_goal(goal: str, active_app: str | None) -> tuple[list[str], LiveRequest | None, str | None]:
    """Use the same destination snapshot for validation, local dispatch and fallback."""
    clauses = list(walk_goal(goal, active_app=active_app))
    live = parse_live_clause(goal) if active_app == APP and _single_mail_clause(clauses) else None
    return [c.text for c in clauses], live, None if live else _unclear_clauses(iter(clauses))


def _unclear_clauses(clauses: Iterator[MailClause]) -> str | None:
    for clause in clauses:
        text = clause.text
        if any(organization_target(text, op) is not None for op in _ORGANIZE):
            continue
        if _complete_mail_clause(text) or parse_live_clause(text):
            continue
        if clause.destination is Destination.MAIL and (example := _unclear_example(text)):
            return example
    return None


def _unclear_example(masked: str) -> str | None:
    if "\ufffc" in masked:
        return None
    if re.search(r"आर्काइव|संग्रहित|खोजो|ढूँढो|ढूंढो|सर्च करो|सबसे नए|आखिरी", masked):
        return "फ़िल्टर साफ़ बताएं। जैसे — PR से मेल खाते संदेश आर्काइव करो, सबसे नए पाँच रखो।"
    if re.search(r"\b(?:archive karo|search karo|rakho|dhundo|dhoondo|khojo)\b", masked, re.I):
        return "Filter batao. Jaise — PR se matching messages archive karo, latest paanch rakho."
    if re.search(r"\b(?:archive|search|prepare|keep the (?:last|newest|latest))\b", masked, re.I):
        return "Specify one filter and one count. Try “Archive messages matching PR but keep the newest 5”."
    return None
