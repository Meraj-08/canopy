"""English / Hindi (Devanagari) / Hinglish intent router and natural bilingual responder.
Gives Canopy native instant-command understanding in English, Hindi, and Hinglish without waiting on a cloud LLM.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

DEVANAGARI_RE = re.compile(r"[\u0900-\u097F]")

HINGLISH_MARKERS = frozenset(
    {
        "kholo", "khol", "band", "bandh", "karo", "kar", "ruko", "roko", "rok", "dikhao", "dikha",
        "batao", "bata", "likho", "likh", "jao", "pichla", "wapas", "mera", "meri",
        "isme", "pe", "mein", "aur", "se", "ko", "nahi", "nahin", "haan", "theek",
        "abhi", "mat", "kal", "parso", "parson", "aaj", "wala", "wali", "darasal",
        "neeche", "upar", "kijiye", "sambhal", "sambhalta", "sambhalti",
        "chhod", "chhodo", "bas", "sunna", "rukiye", "rokiye", "hun",
    }
)


def detect_language(text: str) -> str:
    """Returns 'hi' (Devanagari), 'hinglish' (Romanized Hindi mix), or 'en'."""
    if DEVANAGARI_RE.search(text):
        return "hi"
    tokens = set(re.findall(r"[a-z]+", text.lower()))
    if tokens & HINGLISH_MARKERS:
        return "hinglish"
    return "en"


@dataclass(frozen=True)
class MultilingualIntent:
    action: str  # "stop" | "undo" | "open_app" | "save" | "guide" | "clear_overlay" | "correct_date" | "plan"
    target: str | None
    language: str
    confirmation_reply: str


_WAKE_PREFIX = re.compile(
    r"^(?:(?:hey|ok|okay|हे|अरे)\s+)?(?:canopy|कैनोपी|कैनेपी)(?:[,.:!?।\s]+|$)", re.I,
)
# Hindi Stop wordings marked for native speaker review:
# - सुनना बंद करो / सुनना बंद कर दो (stop listening)
# - छोड़ दो / बस करो / रुकिए (leave it / stop now / please wait)
# - मैं संभालता हूँ / मैं संभालता हूं / मैं संभालती हूँ / मैं संभाल लूंगा (I'll take over)
_URGENT_STOP = re.compile(
    r"(?:(?:please|कृपया|no|nahi|nahin|नहीं)[ ,]+)?"
    r"(?:stop(?: listening| recording| the (?:current )?task| it| that| karo)?|stop stop|"
    r"cancel(?: (?:it|that|recording|the (?:current )?task))?|"
    r"abort(?: karo)?|halt|take ?over|(?:i'll|i will|let me) take over|"
    r"(?P<final_only>stop voice capture|(?:i'll|i will|let me) take it from here)|"
    r"ruko|ruko ruko|roko|roko roko|ruk|ruk ja|ruk jaa|ruk jao|rok do|rukiye|rokiye|"
    r"band karo|band kar do|bandh karo|bandh kar do|cancel karo|"
    r"chhod do|chhodo|chhod|bas kar|bas karo|mat kar|mat karo|"
    r"sunna band karo|sunna band kar do|"
    r"main sambhal lunga|main sambhal lungi|main sambhalta hoon|main sambhalta hun|main sambhalti hoon|"
    r"स्टॉप|कैंसल|कैंसल करो|"
    r"रोको|रोको रोको|रुको|रुको रुको|रुक जा|रुक जाओ|रोक दो|रोक दीजिए|रुकिए|"
    r"बंद करो|बंद कर दो|बन्द करो|बन्द कर दो|बंद कीजिए|बन्द कीजिए|रद्द करो|रद करो|"
    r"छोड़ दो|छोड़ो|छोड़|बस कर|बस करो|मत करो|"
    r"सुनना बंद करो|सुनना बंद कर दो|सुनना बन्द करो|सुनना बन्द कर दो|"
    r"मैं संभाल लूँगा|मैं संभाल लूंगा|मैं संभाल लूँगी|मैं संभालता हूँ|मैं संभालता हूं|मैं संभालती हूँ)"
    r"(?:[ ,]+(?:now|please|अभी|abhi))?",
    re.I,
)


def split_wake_prefix(text: str) -> tuple[str, bool]:
    command, count = _WAKE_PREFIX.subn("", text.strip(), count=1)
    return command, bool(count)


_BOUNDED_COMMAND_SUFFIX = re.compile(
    r"^(?:(?:open|launch|start)\s+(?P<en>[A-Za-z0-9\u0900-\u097F.-]+(?:\s+[A-Za-z0-9\u0900-\u097F.-]+)?)"
    r"|(?P<hi>[A-Za-z0-9\u0900-\u097F.-]+(?:\s+[A-Za-z0-9\u0900-\u097F.-]+)?)\s+(?:kholo|khol do|chalu karo|खोलो))$",
    re.I,
)
_SUFFIX_NON_APP_WORDS = frozenset({"and", "or", "then", "is", "are", "was", "were", "the", "aur", "phir", "ya", "और", "या", "फिर"})


def _is_explicit_command_suffix(tail: str) -> bool:
    cleaned = " ".join(tail.strip().split()).rstrip(" .,!?:।")
    match = _BOUNDED_COMMAND_SUFFIX.fullmatch(cleaned)
    if not match:
        return False
    target = (match.group("en") or match.group("hi") or "").casefold()
    return not (set(target.split()) & _SUFFIX_NON_APP_WORDS)


def is_urgent_stop(text: str, *, is_final: bool = True) -> bool:
    """Match a standalone interrupt. Longer conversational aliases require a final."""
    command, addressed = split_wake_prefix(text)
    cleaned = " ".join(command.replace("’", "'").split()).rstrip(" .,!?:।")
    match = _URGENT_STOP.fullmatch(cleaned)
    if match is None and addressed and "," in cleaned:
        head, tail = cleaned.split(",", 1)
        if _is_explicit_command_suffix(tail):
            match = _URGENT_STOP.fullmatch(head.strip())
    return match is not None and (is_final or match["final_only"] is None)


UNDO_PATTERNS = (
    re.compile(r"(?:^|\s)(?:undo|pichla undo|wapas karo|revert|अनडू|वापस करो)(?:$|\s|[.,!?।])", re.I),
)
SAVE_PATTERNS = (
    re.compile(r"(?:^|\s)(?:save|save karo|isme save|सेव करो|सहेजो)(?:$|\s|[.,!?।])", re.I),
)
CLEAR_OVERLAY_PATTERNS = (
    re.compile(r"(?:^|\s)(?:clear overlay|clear drawing|screen saaf karo|हटाओ)(?:$|\s|[.,!?।])", re.I),
)
GUIDE_PATTERNS = (
    re.compile(r"(?:^|\s)(?:show me|guide me|dikhao|screen pe dikhao|कहाँ है|दिखाओ)(?:$|\s|[.,!?।])", re.I),
)
OPEN_APP_PATTERNS = (
    re.compile(r"^(?:open|launch|start)\s+(.+?)(?:\s+app)?$", re.I),
    re.compile(r"^(.+?)\s+(?:kholo|khol do|chalu karo|खोलो)$", re.I),
)


def written_reply(lang: str, en: str, hi: str, hinglish: str) -> str:
    if lang == "hi":
        return hi
    if lang == "hinglish":
        return hinglish
    return en


_WEEKDAYS = {
    alias: day
    for day, hindi, roman in (
        ("Monday", "सोमवार", "somvar"), ("Tuesday", "मंगलवार", "mangalvar"),
        ("Wednesday", "बुधवार", "budhvar"), ("Thursday", "गुरुवार", "guruvar"),
        ("Friday", "शुक्रवार", "shukravar"), ("Saturday", "शनिवार", "shanivar"),
        ("Sunday", "रविवार", "ravivar"),
    )
    for alias in (day.lower(), hindi, roman, roman.replace("var", "war"))
}
_RELATIVE_DATES = {
    "today": "Today",
    "aaj": "Today",
    "आज": "Today",
    "yesterday": "Yesterday",
    "tomorrow": "Tomorrow",
    # "kal" / "parso" can mean either direction in Hindi/Hinglish; keep ambiguous rather than guessing.
    "kal": "kal",
    "कल": "kal",
    "parso": "parso",
    "parson": "parso",
    "परसों": "parso",
}
_ALL_DATE_WORDS = {**_WEEKDAYS, **_RELATIVE_DATES}
_DATE_CHANGE = re.compile(
    r"(?:(?P<lead>actually|instead|no|नहीं|nahi|nahin|दरअसल|darasal)[, ]+)?"
    r"(?:(?P<use>use|make it|(?:change|switch) (?:it|the date) to) )?"
    r"(?P<day>[^ ,']+?)"
    r"(?P<possessive>'s| (?:वाला|वाली|का|की|के|wala|wali|waala|ka|ki|ke))?"
    r"(?P<suffix> instead| one| (?:का |को |के लिए |वाला |वाली |ka |ko |ke liye |wala |wali )?"
    r"(?:कर दो|करो|kar do|karo))?"
)


def correction_date(text: str) -> str | None:
    """Accept one explicit date replacement only. Never extract a date from a larger goal."""
    cleaned = " ".join(text.casefold().replace("’", "'").split()).rstrip(".!।")
    match = _DATE_CHANGE.fullmatch(cleaned)
    if not match:
        return None
    day = _ALL_DATE_WORDS.get(match["day"])
    if not day:
        return None
    # Bare date words need an explicit correction cue so dictation/small talk never triggers.
    if match["use"] or match["suffix"] or (match["lead"] and (match["possessive"] or match["lead"] in ("actually", "instead", "दरअसल", "darasal", "nahi", "nahin", "नहीं"))):
        return day
    return None


def route_multilingual_command(text: str) -> MultilingualIntent:
    """Routes English, Hindi, or Hinglish desktop commands into deterministic Canopy intents."""
    cleaned = " ".join(text.strip().split())
    lang = detect_language(cleaned)

    if is_urgent_stop(cleaned):
        return MultilingualIntent(
            action="stop",
            target=None,
            language=lang,
            confirmation_reply=written_reply(lang, "Stopped immediately.", "तुरंत रोक दिया गया है।", "Turant rok diya gaya hai."),
        )

    if day := correction_date(cleaned):
        return MultilingualIntent(
            "correct_date", day, lang,
            written_reply(lang, "Checking the remaining steps.", "बाकी चरण जाँच रहा हूँ।",
                   "Baaki steps check kar raha hoon."),
        )

    for pat in UNDO_PATTERNS:
        if pat.search(cleaned):
            return MultilingualIntent(
                action="undo",
                target=None,
                language=lang,
                confirmation_reply=written_reply(lang, "Undoing the last action.", "पिछला कदम वापस किया जा रहा है।", "Pichla step undo kar raha hoon."),
            )

    for pat in CLEAR_OVERLAY_PATTERNS:
        if pat.search(cleaned):
            return MultilingualIntent(
                action="clear_overlay",
                target=None,
                language=lang,
                confirmation_reply=written_reply(lang, "Cleared on-screen annotations.", "स्क्रीन के निशान हटा दिए गए हैं।", "Screen se saare annotations hata diye hain."),
            )

    for pat in SAVE_PATTERNS:
        if pat.search(cleaned):
            return MultilingualIntent(
                action="save",
                target=None,
                language=lang,
                confirmation_reply=written_reply(lang, "Saving the current document.", "फ़ाइल सेव की जा रही है।", "Current file save kar raha hoon."),
            )

    for pat in OPEN_APP_PATTERNS:
        m = pat.match(cleaned)
        if m:
            app = m.group(1).strip(" \"'")
            return MultilingualIntent(
                action="open_app",
                target=app,
                language=lang,
                confirmation_reply=written_reply(
                    lang,
                    f"Opening {app}.",
                    f"{app} खोला जा रहा है।",
                    f"{app} khol raha hoon.",
                ),
            )

    for pat in GUIDE_PATTERNS:
        if pat.search(cleaned):
            return MultilingualIntent(
                action="guide",
                target=cleaned,
                language=lang,
                confirmation_reply=written_reply(
                    lang,
                    "Highlighting it on your screen.",
                    "स्क्रीन पर निशान लगाकर दिखा रहा हूँ।",
                    "Screen pe highlight karke dikha raha hoon.",
                ),
            )

    return MultilingualIntent(
        action="plan",
        target=cleaned,
        language=lang,
        confirmation_reply=written_reply(
            lang,
            "Planning the next steps.",
            "अगले कदम तैयार किए जा रहे हैं।",
            "Agle steps plan kar raha hoon.",
        ),
    )
