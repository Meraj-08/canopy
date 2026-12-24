"""English / Hindi (Devanagari) / Hinglish intent router and natural bilingual responder.
Gives Canopy native instant-command understanding in English, Hindi, and Hinglish without waiting on a cloud LLM.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

DEVANAGARI_RE = re.compile(r"[\u0900-\u097F]")

HINGLISH_MARKERS = frozenset(
    {
        "kholo", "khol", "band", "karo", "kar", "ruko", "roko", "rok", "dikhao", "dikha",
        "batao", "bata", "likho", "likh", "jao", "pichla", "wapas", "mera", "meri",
        "isme", "pe", "mein", "aur", "se", "ko", "nahi", "nahin", "haan", "theek",
        "abhi", "mat", "kal", "neeche", "upar", "kijiye", "sambhal", "sambhalta",
        "sambhalti", "chhod", "bas", "sunna", "bajay",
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
# - सुनना बंद करो (stop listening)
# - छोड़ दो / बस करो (leave it / stop now)
# - मैं संभालता हूँ / मैं संभालती हूँ (I'll take over)
_URGENT_STOP = re.compile(
    r"(?:(?:please|कृपया)[ ,]+)?"
    r"(?:stop(?: listening| recording| the (?:current )?task)?|"
    r"cancel(?: (?:it|that|recording|the (?:current )?task))?|"
    r"abort|halt|take ?over|(?:i'll|i will|let me) take over|"
    r"(?P<final_only>stop voice capture|(?:i'll|i will|let me) take it from here)|"
    r"ruko|roko|ruk jao|rok do|band karo|cancel karo|chhod do|bas karo|sunna band karo|"
    r"main sambhal lunga|main sambhal lungi|main sambhalta hoon|main sambhalti hoon|"
    r"रोको|रुको|रुक जाओ|रोक दो|बंद करो|रद्द करो|छोड़ दो|बस करो|सुनना बंद करो|"
    r"मैं संभाल लूँगा|मैं संभाल लूँगी|मैं संभालता हूँ|मैं संभालती हूँ)"
    r"(?:[ ,]+(?:now|please|अभी|abhi))?",
    re.I,
)


def split_wake_prefix(text: str) -> tuple[str, bool]:
    command, count = _WAKE_PREFIX.subn("", text.strip(), count=1)
    return command, bool(count)


def is_urgent_stop(text: str, *, is_final: bool = True) -> bool:
    """Match a standalone interrupt. Longer conversational aliases require a final."""
    command, _ = split_wake_prefix(text)
    cleaned = " ".join(command.replace("’", "'").split()).rstrip(" .,!?:।")
    match = _URGENT_STOP.fullmatch(cleaned)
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
_DATE_CHANGE = re.compile(
    r"(?:(?:actually|instead|no|नहीं|nahi|nahin)[, ]+)?"
    r"(?:(?P<use>use|make it|(?:change|switch) (?:it|the date) to) )?"
    r"(?P<day>[^ ]+)"
    r"(?P<suffix> instead| (?:का |को |के लिए |ka |ko |ke liye )?"
    r"(?:कर दो|करो|kar do|karo))?"
)


def correction_date(text: str) -> str | None:
    """Accept one explicit replacement only. Never extract a date from a larger goal."""
    cleaned = " ".join(text.casefold().split()).rstrip(".!।")
    match = _DATE_CHANGE.fullmatch(cleaned)
    if match and (match["use"] or match["suffix"] or cleaned.startswith("actually")):
        return _WEEKDAYS.get(match["day"])
    return None


# Hindi correction wordings marked for native speaker review:
# - दरअसल, <action> / इसके बजाय <action> / नहीं, <action>
_GENERAL_CORRECTION = re.compile(
    r"^(?:(?:actually|instead|no|नहीं|दरअसल|इसके बजाय|nahi|nahin)[, ]+"
    r"(?:(?:use|open|switch to|change (?:it|that) to|make it)\s+)?)"
    r"(?P<target>.+?)"
    r"(?:\s+(?:instead|बजाय|के बजाय|bajay|ke bajay|खोलो|में लिखो|करो|use karo|kholo|mein likho|likho))?$",
    re.I,
)
_CORRECTION_NEAR_MISS = re.compile(
    r"^(?:no[, ]+(?:thanks|thank you|problem|worries|way)|"
    r"actually[, ]+(?:i am|i'm) (?:fine|good|okay)|"
    r"not now|"
    r"नहीं[, ]+(?:धन्यवाद|शुक्रिया|ठीक है|रहने दो)|"
    r"दरअसल रहने दो|"
    r"nahi[, ]+(?:theek hai|shukriya|rehne do|chhodo)|"
    r"actually rehne do)$",
    re.I,
)


def correction_action(text: str) -> str | None:
    """Extract an explicit non-date goal correction in English, Hindi, or Hinglish."""
    cleaned = " ".join(text.strip().split()).rstrip(".!।")
    if not cleaned or _CORRECTION_NEAR_MISS.fullmatch(cleaned):
        return None
    if correction_date(cleaned) is not None:
        return None
    match = _GENERAL_CORRECTION.fullmatch(cleaned)
    if not match:
        return None
    target = match.group("target").strip(" ,.!।")
    if len(target.split()) < 1 or target.casefold() in {"no", "yes", "it", "that", "this", "नहीं", "हाँ", "nahi", "haan"}:
        return None
    return target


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
