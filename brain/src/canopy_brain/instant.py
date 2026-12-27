"""0ms multilingual deterministic fast-path recognizer (English, Hindi, Hinglish).

Handles common desktop intents locally in <0.5ms with zero API latency and zero token cost,
beating both OpenAI Skydive (cloud roundtrip) and Freefall (English-only shortcuts).
"""

from __future__ import annotations

import re
import shlex
import unicodedata
from collections.abc import Mapping
from dataclasses import dataclass

from .commands import Command, CommandParseError, is_selection_shortcut, parse_command, parse_commands
from .protocol import AXElement
from .instant_shortcuts import ScrollFollowupContext, VerifiedScrollReceipt, match_scoped_instant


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
    "brave browser": "Brave Browser",
    "microsoft edge": "Microsoft Edge",
    "firefox": "Firefox",
    "mail": "Mail",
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
    "fullscreen": "maximize",
}


def _resolve_app(raw: str) -> str | None:
    cleaned = raw.strip().strip(".!?,।").lower()
    return APP_ALIASES.get(cleaned)


def is_app_display_name(name: str) -> bool:
    """Validate a display name only. The Mac must resolve it uniquely."""
    return (isinstance(name, str) and bool(name) and name == name.strip()
            and name[0].isalnum() and len(name) <= 200
            and name.casefold() not in {"localhost", "terminal"}
            and " -" not in name
            and all(c.isalnum() or c in " -" or unicodedata.category(c).startswith("M") for c in name)
            and len(name.encode()) <= 512)


_NO_OPEN = r"(?:do not|don't|dont|never) (?:open|launch|start)"
_NO_KHOLO = r"(?:mat|मत|nahi|nahin|नहीं|na) (?:kholo|kholna|खोलो|खोलना)"
_PRONOUNS = {"", "it", "that", "this", "इसे", "isko", "ise", "anything", "anything else", "कुछ", "kuch"}


_LAUNCH_QUOTES = str.maketrans({'’': "'", '“': '"', '”': '"'})


def only_refuses_open(text: str) -> bool:
    """Only a complete, standalone refusal can bypass the planner."""
    text = text.strip().rstrip(".!।").casefold().translate(_LAUNCH_QUOTES)
    match = re.fullmatch(rf"(?:please )?(?:{_NO_OPEN} (.+)|(.+) {_NO_KHOLO})", text)
    if not match:
        return False
    name = match[1] or match[2]
    return bool(_resolve_app(name) or re.fullmatch(r'"[^"]+"', name)
                or (" " not in name and is_app_display_name(name) and name not in _PRONOUNS))


def open_conflicts_with_request(goal: str, target: str) -> bool:
    """Constrain launches only. Never infer a prohibition from unrelated verbs."""
    text = " ".join(goal.casefold().translate(_LAUNCH_QUOTES).split())
    wanted = (_resolve_app(target) or target).casefold()
    aliases = {wanted} | {k for k, v in APP_ALIASES.items() if v.casefold() == wanted}

    # Treat a quoted value as a single noun, never as a command.
    text = re.sub(r'"([^"]*)"', lambda m: '"target"' if m[1] in aliases else '"other"', text)
    aliases.add('"target"')

    def names_target(phrase):
        return any(f" {name} " in f" {phrase} " for name in aliases)

    parts = re.split(r"[,;।.!?]| (?:then|फिर|phir|but|lekin|लेकिन|par|while|और|aur) "
                     r"| and (?=(?:then |open |launch |start |write |type ))", text)
    # Text being composed is data even when the user omitted quotes.
    clauses = [re.split(r"(?:^| )(?:type|write|likho|लिखो) ", part.strip(), 1)[0].strip()
               for part in parts if part.strip()]
    launch = re.compile(r"(?:^| )(?:open|launch|start|kholo|kholna|खोलो|खोलना)(?: |$)")
    positive = ambiguous = False
    for index, clause in enumerate(clauses):
        if match := re.search(rf"(?:^| ){_NO_OPEN}(?: (.*))?$", clause):
            excluded = match[1] or ""
        elif match := re.fullmatch(rf"(?:(.+?) )?{_NO_KHOLO}", clause):
            excluded = match[1] or ""
        elif match := re.fullmatch(r"keep (.+) closed|(.+?) (?:band rehne do|बंद ही रहने दो)", clause):
            excluded = match[1] or match[2]
        elif match := re.fullmatch(r"not (.+)|(.+) (?:nahi|nahin|नहीं)", clause):
            if not any(launch.search(clauses[i]) for i in (index - 1, index + 1) if 0 <= i < len(clauses)):
                continue
            excluded = match[1] or match[2]
        else:
            if launch.search(clause):
                positive |= names_target(clause)
            continue
        if names_target(excluded):
            return True
        ambiguous |= excluded in _PRONOUNS
    return ambiguous and not positive


def _normalize_instant_position(raw: str) -> str | None:
    cleaned = " ".join(raw.lower().strip().split())
    display = None
    if m := re.search(r"\s+on\s+(?:display|monitor)\s+([1-9][0-9]?)$", cleaned):
        display = int(m[1])
        cleaned = cleaned[: m.start()].strip()
    cleaned = re.sub(r"\s+(?:half|side|corner)$", "", cleaned)
    cleaned = re.sub(r"\b(top|bottom)-(left|right)\b", r"\1 \2", cleaned)
    if cleaned in ("maximise", "fullscreen", "full screen"):
        cleaned = "maximize"
    if cleaned not in {"left", "right", "center", "top left", "top right", "bottom left", "bottom right", "maximize"}:
        return None
    return f"{cleaned} on display {display}" if display is not None else cleaned


def _detect_lang(text: str) -> str:
    if any("\u0900" <= ch <= "\u097F" for ch in text):
        return "hi"
    if re.search(r"\b(kholo|band karo|baayein|daayein|rakho|neeche|oopar)\b", text.lower()):
        return "hi-Latn"
    return "en"


def reserved_paragraph_request(text: str) -> bool:
    normalized = " ".join(text.split()).strip(".!?,।").casefold()
    return ("canopy-selection-" in normalized or
            re.fullmatch(r"textedit (?:(scroll|select) then )?bold selection", normalized) is not None)


def native_paragraph_command(raw: str) -> InstantMatch | None:
    # This single-use reference resolves only inside the Mac's reviewed editor.
    # No selection, document title or screen instruction enters the command parser.
    if match := re.fullmatch(r"New TextEdit document with (canopy-selection-[a-z]{24})", raw):
        commands = parse_commands('open "TextEdit"\nnew_document\ntype ' + match[1])
        commands[-1].args.update(expect="new_document", review="required")
        return InstantMatch("paragraph", "en", commands, "")

    if re.fullmatch(r"type canopy-selection-[a-z]{24}", raw):
        commands = parse_commands(raw)
        commands[0].args["review"] = "required"
        return InstantMatch("paragraph_edit", "en", commands, "")

    if match := re.fullmatch(r"TextEdit (?:(scroll|select) then )?bold selection", raw):
        commands = parse_commands('menu "Format" "Font > Bold"')
        commands[0].args["review"] = "required"
        if match[1]:
            first = "scroll up a bit" if match[1] == "scroll" else "select previous paragraph"
            movement = match_instant_command(first)
            if not movement:
                return None
            commands.insert(0, movement.commands[0])
            if match[1] == "scroll":
                commands[0].args["review"] = "required"
        return InstantMatch("paragraph_edit", "en", commands, "")

    return None


def match_instant_command(
    text: str,
    last_app: str | None = None,
    *,
    followup: VerifiedScrollReceipt | None = None,
    followup_context: ScrollFollowupContext | None = None,
    elements: Mapping[int, AXElement] | None = None,
) -> InstantMatch | None:
    """Attempt a 0ms local parse. Returns None if the request needs an LLM planner."""
    raw = text.strip()
    if not raw or len(raw) > 200 or len(raw.splitlines()) != 1:
        return None
    low = raw.lower().strip(".!?,।")
    lang = _detect_lang(raw)

    if reserved_paragraph_request(raw):
        return None

    # Quote the entire payload, including embedded quotes and command-looking text.
    if m := re.fullmatch(r"(?:type|लिखो|likho)\s+(.+)", raw, re.IGNORECASE):
        return InstantMatch("type", lang, parse_commands("type " + shlex.quote(m[1])), "Text entered.")

    if "?" in raw or "？" in raw:
        return None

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
    if len(parts) > 1:
        if len(parts) > 4:
            return None
        chain = []
        for part in parts:
            if chain and _resolve_app(part):
                part = "open " + part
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

    # Two-app split with optional quadrants, center, and display targets:
    # e.g. "Open TextEdit left and Safari right"
    #      "Open Notes top-left on display 1 and Chrome bottom-right on display 2"
    pos_pat = r"(?:top[ -]left|top[ -]right|bottom[ -]left|bottom[ -]right|left|right|center)(?:\s+(?:half|side|corner))?(?:\s+on\s+(?:display|monitor)\s+[1-9][0-9]?)?"
    m_split = re.fullmatch(
        rf"(?:open\s+)?([a-zA-Z ]+?)\s+(?:to\s+(?:the\s+)?)?({pos_pat})\s+and\s+(?:open\s+)?([a-zA-Z ]+?)\s+(?:to\s+(?:the\s+)?)?({pos_pat})",
        low,
    )
    if m_split:
        app1 = _resolve_app(m_split.group(1))
        pos1 = _normalize_instant_position(m_split.group(2))
        app2 = _resolve_app(m_split.group(3))
        pos2 = _normalize_instant_position(m_split.group(4))
        if app1 and app2 and pos1 and pos2:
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

    # English open + place: "Open Safari on the right on display 2" / "Open TextEdit top-left"
    m_open_place_en = re.fullmatch(
        rf"(?:open|launch|start)\s+([a-zA-Z ]+?)\s+(?:on\s+(?:the\s+)?|to\s+(?:the\s+)?)?({pos_pat}|maximize|maximise|full\s*screen)(?:\s+on\s+(?:display|monitor)\s+([1-9][0-9]?))?",
        low,
    )
    if m_open_place_en:
        app = _resolve_app(m_open_place_en.group(1))
        raw_pos = m_open_place_en.group(2)
        if m_open_place_en.group(3) and " on display " not in raw_pos and " on monitor " not in raw_pos:
            raw_pos = f"{raw_pos} on display {m_open_place_en.group(3)}"
        pos = _normalize_instant_position(raw_pos)
        if app and pos:
            script = f'open "{app}"\nmove_window "{app}" {pos}\ndone "{app} opened and moved {pos}"'
            return InstantMatch(
                intent="open_and_place",
                language=lang,
                commands=parse_commands(script),
                spoken_reply=f"Opened {app} and placed it at {pos}.",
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

    m_max = re.fullmatch(
        r"(?:maximize|maximise|fullscreen|full screen)\s+(.+?)(?:\s+on\s+(?:display|monitor)\s+([1-9][0-9]?))?",
        low,
    )
    if m_max:
        app = _resolve_app(m_max.group(1)) or (last_app if m_max.group(1) == "it" else None)
        if app:
            display = m_max.group(2)
            if display:
                return InstantMatch(
                    intent="maximize_app",
                    language=lang,
                    commands=parse_commands(
                        f'move_window "{app}" maximize on display {display}\ndone "Maximized {app} on display {display}"'
                    ),
                    spoken_reply=f"Maximized {app} on display {display}.",
                )
            return InstantMatch(
                intent="maximize_app",
                language=lang,
                commands=parse_commands(f'maximize "{app}"\ndone "Maximized {app}"'),
                spoken_reply=f"Maximized {app}.",
            )

    # Move app / "Move it to the left" / "Move Safari top-right on monitor 2"
    m_move = re.fullmatch(
        r"move\s+(.+?)\s+(?:to\s+(?:the\s+)?)?"
        r"((?:top[ -]left|top[ -]right|bottom[ -]left|bottom[ -]right|left|right|center|maximize|maximise|full\s*screen)"
        r"(?:\s+(?:half|side|corner))?"
        r"(?: on (?:display|monitor) [1-9][0-9]?)?|frame -?[0-9]{1,6} -?[0-9]{1,6} [0-9]{1,6} [0-9]{1,6})",
        low,
    )
    if m_move:
        target = m_move.group(1).strip()
        raw_pos = m_move.group(2)
        if raw_pos.startswith("frame "):
            width, height = map(int, raw_pos.split()[-2:])
            if width < 160 or height < 100:
                return None
            pos = raw_pos
        else:
            pos = _normalize_instant_position(raw_pos)
            if not pos:
                return None
        app = _resolve_app(last_app or "") if target == "it" else _resolve_app(target)
        if app:
            return InstantMatch(
                intent="move_window",
                language=lang,
                commands=parse_commands(f'move_window "{app}" {pos}\ndone "Moved {app} to {pos}"'),
                spoken_reply=f"Moved {app} to {pos}.",
            )

    return match_scoped_instant(
        raw,
        followup=followup,
        followup_context=followup_context,
        elements=elements,
    )


@dataclass(frozen=True, slots=True)
class DirectRequest:
    """Resolve each action against its own observation, never a prebuilt list."""
    label: str | None
    count: int


def direct_request(text: str) -> DirectRequest | None:
    raw = text.strip().rstrip(".!।")
    if len(raw.splitlines()) != 1:
        return None
    if raw.casefold() in {"keep scrolling", "keep scrolling down", "scroll to the bottom",
                          "नीचे तक स्क्रॉल करो", "neeche tak scroll karo"}:
        return DirectRequest(None, 30)
    quoted = r'(?:"([^"]+)"|“([^”]+)”)'
    match = re.fullmatch(rf'(?:press {quoted}|{quoted} (?:dabao|दबाओ))(?: (\d+) (?:times?|baar|बार))?',
                         raw, re.I)
    if match:
        label = next(value for value in match.groups()[:-1] if value)
        count = match.groups()[-1] or "1"
    elif match := re.fullmatch(r'press (Load more) (\d+) times?', raw, re.I):
        label, count = match.groups()
    else:
        return None
    return DirectRequest(label, int(count) if len(count) <= 2 else 0)
