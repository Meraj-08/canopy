"""0ms multilingual deterministic fast-path recognizer (English, Hindi, Hinglish).

Handles common desktop intents locally in <0.5ms with zero API latency and zero token cost,
beating both OpenAI Skydive (cloud roundtrip) and Freefall (English-only shortcuts).
"""

from __future__ import annotations

import re
import shlex
from dataclasses import dataclass

from .commands import Command, CommandParseError, is_selection_shortcut, parse_command, parse_commands


@dataclass(slots=True, frozen=True)
class InstantMatch:
    intent: str
    language: str
    commands: list[Command]
    spoken_reply: str


APP_ALIASES: dict[str, str] = {
    "calculator": "Calculator",
    "calc": "Calculator",
    "कैलकुलेटर": "Calculator",
    "textedit": "TextEdit",
    "टेक्स्ट एडिट": "TextEdit",
    "टेक्स्टएडिट": "TextEdit",
    "text edit": "TextEdit",
    "safari": "Safari",
    "सफारी": "Safari",
    "chrome": "Google Chrome",
    "google chrome": "Google Chrome",
    "क्रोम": "Google Chrome",
    "finder": "Finder",
    "फाइंडर": "Finder",
    "notes": "Notes",
    "नोट्स": "Notes",
    "preview": "Preview",
    "calendar": "Calendar",
    "photos": "Photos",
    "maps": "Maps",
    "music": "Music",
    "freeform": "Freeform",
    "photo booth": "Photo Booth",
    "photoshop": "Adobe Photoshop",
    "chatgpt": "ChatGPT",
    "terminal": "Terminal",
    "codex": "Codex",
}

POSITIONS: dict[str, str] = {
    "left": "left",
    "बाएं": "left",
    "baayein": "left",
    "right": "right",
    "दाएं": "right",
    "daayein": "right",
    "center": "center",
    "बीच": "center",
    "top left": "top left",
    "top right": "top right",
    "bottom left": "bottom left",
    "bottom right": "bottom right",
    "full": "maximize",
}


def _resolve_app(raw: str) -> str | None:
    cleaned = raw.strip().strip(".!?,।").lower()
    return APP_ALIASES.get(cleaned)


def _detect_lang(text: str) -> str:
    if any("\u0900" <= ch <= "\u097F" for ch in text):
        return "hi"
    if re.search(r"\b(kholo|band karo|baayein|daayein|rakho|neeche|oopar)\b", text.lower()):
        return "hi-Latn"
    return "en"


_QUOTES = {'"': '"', "'": "'", "“": "”", "‘": "’"}
_AMBIGUOUS = re.compile(
    r"""[,;&|:]|[।!?](?=.)|\.(?:\s|[A-Za-z])|["“”‘]|(?<!\w)['’]|['’](?!\w)"""
    r"|(?:^|\s)(?:and|then|aur|phir|और|फिर|in|into|to|on|inside|within|through|via|using|with|for|onto|at|under|from|"
    r"over|across|में|mein|मे|par|पर|को|ko)(?=\s|$)", re.I)


def ambiguous_dictation(payload: str) -> bool:
    return bool(_AMBIGUOUS.search(payload))


def _dictation(payload: str, lang: str) -> InstantMatch:
    # Never promote a suffix of possible dictation to an executable command.
    # An empty plan is a local handoff, including for long or multiline input.
    end = _QUOTES.get(payload[0])
    if end and payload.endswith(end) and end not in payload[1:-1]:
        literal = payload[1:-1]
    elif not end and not ambiguous_dictation(payload):
        literal = payload
    else:
        literal = ""
    if not literal.strip() or len(payload) > 200 or len(payload.splitlines()) != 1:
        return InstantMatch("type", lang, [],
                            'Focus the intended editor and quote just the text to type. Request other actions separately.')
    return InstantMatch("type", lang, parse_commands("type " + shlex.quote(literal)), "Text entered.")


def match_instant_command(text: str, last_app: str | None = None) -> InstantMatch | None:
    """Attempt a 0ms local parse. Returns None if the request needs an LLM planner."""
    raw = text.strip()
    if m := re.fullmatch(r"(?:(?:(?:can|could|would|will)\s+you|please|kindly),?\s+){0,3}"
                         r"(?:type|लिखो|likho)\s+(.+)", raw, re.I | re.S):
        payload = m[1] if len(raw.splitlines()) == 1 else "\n"
        if payload[0] in _QUOTES and payload.endswith(_QUOTES[payload[0]] + "?"):
            payload = payload[:-1]
        return _dictation(payload, _detect_lang(raw))
    if not raw or len(raw) > 200 or len(raw.splitlines()) != 1:
        return None
    low = raw.lower().strip(".!?,।")
    lang = _detect_lang(raw)

    if low in {"select all", "select all text", "सब चुनो", "सभी चुनें", "sab chuno"}:
        return InstantMatch("press", lang, parse_commands("press cmd+a"), "Text selected.")
    if m := re.fullmatch(r"(?:press\s+(.+)|(.+?)\s+(?:दबाओ|dabao))", low):
        keys = m[1] or m[2]
        if is_selection_shortcut(keys):
            return InstantMatch("press", lang, parse_commands("press " + keys), "Selection changed.")
        return None
    # Phrase forms use the same finite, authenticated selection grammar as
    # explicit shortcuts. A word ends at its final grapheme, before whitespace.
    selection = re.fullmatch(
        r"select (?:the )?(previous|next) (?:([1-9]|1[0-9]|20) )?(words?|characters?|paragraphs?)", low
    ) or re.fullmatch(
        r"(पिछला|पिछले|अगला|अगले) (?:([1-9]|1[0-9]|20) )?(शब्द|अक्षर|अनुच्छेद) (?:चुनो|चुनें)", low
    )
    if selection:
        direction, count, unit = selection.groups()
        forward = direction in {"next", "अगला", "अगले"}
        paragraph = unit in {"paragraph", "paragraphs", "अनुच्छेद"}
        prefix = "shift+" if unit in {"character", "characters", "अक्षर"} else "option+shift+"
        arrows = ("up", "down") if paragraph else ("left", "right")
        keys = prefix + arrows[int(forward)]
        if count and count != "1":
            keys += " x" + count
        return InstantMatch("press", lang, parse_commands("press " + keys), "Selection changed.")
    # Keep explicit control references tied to this observation. Never turn a
    # coordinate drag into an implicit slider action or vice versa.
    if re.match(r"^(?:menu|select|drag)\s", low):
        try:
            control = parse_command(raw)
        except CommandParseError:
            return None
        if control and (control.element_ref is not None or control.kind.value == "menu"):
            return InstantMatch(control.kind.value, lang, [control], "Control updated.")
        return None

    # Only compose explicit, independently recognized app launches. Never
    # interpret a separator in dictated text as the start of another action.
    parts = re.split(r"\s+(?:then|फिर|phir)\s+", raw, flags=re.IGNORECASE)
    if 1 < len(parts) <= 4:
        chain = []
        for part in parts:
            match = match_instant_command(part)
            if not match or match.intent != "open_app":
                return None
            chain.append(match.commands[0])
        return InstantMatch("open_sequence", lang, chain, f"Verified {len(chain)} app launches.")

    # Clear drawings
    if low in {"clear", "clear drawings", "clear screen", "ड्राइंग हटाओ", "साफ करो"}:
        return InstantMatch(
            intent="clear_drawings",
            language=lang,
            commands=parse_commands("clear"),
            spoken_reply="Cleared." if lang == "en" else "हटा दिया।",
        )

    # Undo
    if low in {"undo", "undo that", "revert", "वापस करो", "अंडू"}:
        return InstantMatch(
            intent="undo",
            language=lang,
            commands=parse_commands("undo 1"),
            spoken_reply="Undoing last action." if lang == "en" else "पिछला बदलाव वापस कर रहा हूँ।",
        )

    # Scroll up/down
    if low in {"scroll down", "page down", "नीचे स्क्रॉल करो", "neeche scroll karo"}:
        return InstantMatch(
            intent="scroll_down",
            language=lang,
            commands=parse_commands("scroll 640 400 0 -420"),
            spoken_reply="Scrolling down.",
        )
    if low in {"scroll up", "page up", "ऊपर स्क्रॉल करो", "oopar scroll karo"}:
        return InstantMatch(
            intent="scroll_up",
            language=lang,
            commands=parse_commands("scroll 640 400 0 420"),
            spoken_reply="Scrolling up.",
        )

    # Back / Forward navigation
    if low in {"go back", "back", "पीछे जाओ"}:
        return InstantMatch(
            intent="nav_back",
            language=lang,
            commands=parse_commands("press cmd+["),
            spoken_reply="Going back.",
        )
    if low in {"go forward", "forward", "आगे जाओ"}:
        return InstantMatch(
            intent="nav_forward",
            language=lang,
            commands=parse_commands("press cmd+]"),
            spoken_reply="Going forward.",
        )

    # Two-app split: "Open TextEdit left and Safari right"
    m_split = re.match(
        r"^(?:open\s+)?([a-zA-Z ]+?)\s+(left|right)\s+and\s+(?:open\s+)?([a-zA-Z ]+?)\s+(left|right)$",
        low,
    )
    if m_split:
        app1 = _resolve_app(m_split.group(1))
        pos1 = m_split.group(2)
        app2 = _resolve_app(m_split.group(3))
        pos2 = m_split.group(4)
        if app1 and app2:
            script = (
                f'open "{app1}"\n'
                f'move_window "{app1}" {pos1}\n'
                f'open "{app2}"\n'
                f'move_window "{app2}" {pos2}\n'
                f'done "Arranged {app1} ({pos1}) and {app2} ({pos2})"'
            )
            return InstantMatch(
                intent="split_apps",
                language=lang,
                commands=parse_commands(script),
                spoken_reply=f"Placed {app1} on the {pos1} and {app2} on the {pos2}.",
            )

    # Hindi open + place: "सफारी खोलो और इसे बाएं रखो"
    m_hi_place = re.match(r"^(.+?)\s+खोलो\s+और\s+(?:इसे\s+)?(बाएं|दाएं|बीच)\s+रखो$", raw.strip(".!?,।"))
    if m_hi_place:
        app = _resolve_app(m_hi_place.group(1))
        pos = POSITIONS.get(m_hi_place.group(2))
        if app and pos:
            script = f'open "{app}"\nmove_window "{app}" {pos}\ndone "{app} opened and moved {pos}"'
            return InstantMatch(
                intent="open_and_place",
                language="hi",
                commands=parse_commands(script),
                spoken_reply=f"{app} खोलकर {m_hi_place.group(2)} रख दिया।",
            )

    # Open app (English / Hindi / Hinglish)
    m_open_en = re.match(r"^(?:open|launch|start)\s+(.+)$", low)
    if m_open_en:
        app = _resolve_app(m_open_en.group(1))
        if app:
            return InstantMatch(
                intent="open_app",
                language="en",
                commands=parse_commands(f'open "{app}"\ndone "Opened {app}"'),
                spoken_reply=f"Opening {app}.",
            )

    m_open_hi = re.match(r"^(.+?)\s+(?:खोलो|kholo)$", raw.strip(".!?,।"), re.IGNORECASE)
    if m_open_hi:
        app = _resolve_app(m_open_hi.group(1))
        if app:
            return InstantMatch(
                intent="open_app",
                language=lang,
                commands=parse_commands(f'open "{app}"\ndone "Opened {app}"'),
                spoken_reply=f"{app} खोल रहा हूँ।" if lang == "hi" else f"Opening {app}.",
            )

    # Minimize / Maximize
    m_min = re.match(r"^(?:minimize|hide)\s+(.+)$", low)
    if m_min:
        app = _resolve_app(m_min.group(1)) or (last_app if m_min.group(1) == "it" else None)
        if app:
            return InstantMatch(
                intent="minimize_app",
                language=lang,
                commands=parse_commands(f'minimize "{app}"\ndone "Minimized {app}"'),
                spoken_reply=f"Minimized {app}.",
            )

    m_max = re.match(r"^maximize\s+(.+)$", low)
    if m_max:
        app = _resolve_app(m_max.group(1)) or (last_app if m_max.group(1) == "it" else None)
        if app:
            return InstantMatch(
                intent="maximize_app",
                language=lang,
                commands=parse_commands(f'maximize "{app}"\ndone "Maximized {app}"'),
                spoken_reply=f"Maximized {app}.",
            )

    # Move app / "Move it to the left"
    m_move = re.fullmatch(
        r"move\s+(.+?)\s+(?:to\s+(?:the\s+)?)?"
        r"((?:top left|top right|bottom left|bottom right|left|right|center|maximize)"
        r"(?: on display [1-9][0-9]?)?|frame -?[0-9]{1,6} -?[0-9]{1,6} [0-9]{1,6} [0-9]{1,6})",
        low,
    )
    if m_move:
        target = m_move.group(1).strip()
        pos = m_move.group(2)
        if pos.startswith("frame "):
            width, height = map(int, pos.split()[-2:])
            if width < 160 or height < 100:
                return None
        app = _resolve_app(last_app or "") if target == "it" else _resolve_app(target)
        if app:
            return InstantMatch(
                intent="move_window",
                language=lang,
                commands=parse_commands(f'move_window "{app}" {pos}\ndone "Moved {app} to {pos}"'),
                spoken_reply=f"Moved {app} to {pos}.",
            )

    return None
