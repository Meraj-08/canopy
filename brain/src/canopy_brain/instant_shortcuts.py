"""Instant phrases that stay on commands the native executor already verifies.

Scroll follow-ups repeat one verified vertical scroll. Tab, zoom and view
phrases resolve only to an observed popup, an observed settings tab, or a
reversible View menu item. Key chords and URLs are not invented here.
"""

from __future__ import annotations

import math
import re
import shlex
from collections.abc import Mapping
from dataclasses import dataclass

from .commands import Command, CommandKind, parse_command
from .protocol import AXElement

FOLLOWUP_WINDOW_S = 15.0
SCROLL_LIMIT = 4000
SCROLL_ANCHOR_X = 640
SCROLL_ANCHOR_Y = 400
SCROLL_BIT_DY = 210

_SELECTED = frozenset({"1", "true"})
_UNSELECTED = frozenset({"0", "false"})
_ZOOM_STEPS = ("25%", "50%", "75%", "100%", "125%", "150%", "175%", "200%")
_TAB_LABELS = frozenset({
    "General", "Appearance", "View", "Layout", "Display", "Preview", "Editor",
    "Text", "Formatting", "Fonts", "Colors", "Style", "Inspector", "Sidebar",
    "Advanced", "New Document", "Open and Save",
})
_VIEW_NOUNS = {
    "toolbar": "Toolbar",
    "sidebar": "Sidebar",
    "status bar": "Status Bar",
    "path bar": "Path Bar",
    "tab bar": "Tab Bar",
    "ruler": "Ruler",
    "grid": "Grid",
    "invisibles": "Invisibles",
    "line numbers": "Line Numbers",
    "preview": "Preview",
    "bookmarks bar": "Bookmarks Bar",
    "favorites bar": "Favorites Bar",
    "formatting bar": "Formatting Bar",
    "bookmarks sidebar": "Bookmarks Sidebar",
    "navigator": "Navigator",
}

# Exact utterances only. Each value is (language, half).
_FOLLOWUPS = {
    "again": ("en", False),
    "a little more": ("en", True),
    "फिर से": ("hi", False),
    "दोबारा": ("hi", False),
    "थोड़ा और": ("hi", True),
    "और थोड़ा": ("hi", True),
    "phir se": ("hi-Latn", False),
    "dobara": ("hi-Latn", False),
    "thoda aur": ("hi-Latn", True),
    "aur thoda": ("hi-Latn", True),
}
_SCROLL_BIT = {
    "scroll down a bit": ("en", -SCROLL_BIT_DY, "scroll_down", "Scrolling down a little."),
    "scroll up a bit": ("en", SCROLL_BIT_DY, "scroll_up", "Scrolling up a little."),
    "नीचे थोड़ा स्क्रॉल करो": ("hi", -SCROLL_BIT_DY, "scroll_down", "थोड़ा नीचे स्क्रॉल कर रहा हूँ।"),
    "ऊपर थोड़ा स्क्रॉल करो": ("hi", SCROLL_BIT_DY, "scroll_up", "थोड़ा ऊपर स्क्रॉल कर रहा हूँ।"),
    "neeche thoda scroll karo": ("hi-Latn", -SCROLL_BIT_DY, "scroll_down", "Scrolling down a little."),
    "oopar thoda scroll karo": ("hi-Latn", SCROLL_BIT_DY, "scroll_up", "Scrolling up a little."),
}
_ZOOM = {
    "zoom in": ("en", 1),
    "enlarge results": ("en", 1),
    "make the results bigger": ("en", 1),
    "नतीजे बड़े करो": ("hi", 1),
    "results bade karo": ("hi-Latn", 1),
    "zoom out": ("en", -1),
    "ज़ूम इन": ("hi", 1),
    "ज़ूम आउट": ("hi", -1),
    "zoom badhao": ("hi-Latn", 1),
    "zoom ghatao": ("hi-Latn", -1),
}
_TABS = {
    "next tab": ("en", 1),
    "previous tab": ("en", -1),
    "अगला टैब": ("hi", 1),
    "पिछला टैब": ("hi", -1),
    "agla tab": ("hi-Latn", 1),
    "pichla tab": ("hi-Latn", -1),
}


@dataclass(frozen=True, slots=True)
class ScrollFollowupContext:
    """Turn identity. Every field must match the stored receipt."""

    session_id: str
    mode: str
    target: str
    now_s: float
    scope_id: str | None = None


@dataclass(frozen=True, slots=True)
class VerifiedScrollReceipt:
    session_id: str
    mode: str
    target: str
    x: int
    y: int
    dx: int
    dy: int
    verified_at_s: float
    scope_id: str | None = None


class ScrollFollowupMemory:
    """One session's last verified vertical scroll.

    Call ``note`` after every command result, using ``time.monotonic`` for
    ``now_s`` on both ``note`` and ``ScrollFollowupContext``. Only
    ``status == "verified"`` on an executor-eligible scroll (``dx == 0``,
    nonzero ``dy`` within ±4000, no element) stores a receipt. Any other
    scroll result clears it. Other commands leave it unchanged. ``again`` /
    ``a little more`` then require the same session, mode, target and
    capture ``scope_id`` within 15 seconds. ``None`` matches only ``None``.
    Pass that context into ``match_instant_command``; an exact
    follow-up never returns None and must not call the planner.
    """

    def __init__(self) -> None:
        self._receipt: VerifiedScrollReceipt | None = None

    @property
    def receipt(self) -> VerifiedScrollReceipt | None:
        return self._receipt

    def note(
        self,
        command: Command,
        *,
        session_id: str,
        mode: str,
        target: str,
        status: str,
        now_s: float,
        scope_id: str | None = None,
    ) -> VerifiedScrollReceipt | None:
        if command.kind != CommandKind.SCROLL:
            return self._receipt
        receipt = _receipt_from_scroll(
            command,
            session_id=session_id,
            mode=mode,
            target=target,
            status=status,
            now_s=now_s,
            scope_id=scope_id,
        )
        self._receipt = receipt
        return receipt


def _match(intent: str, language: str, commands: list[Command], spoken_reply: str):
    from .instant import InstantMatch

    return InstantMatch(intent, language, commands, spoken_reply)


def match_scoped_instant(
    text: str,
    *,
    followup: VerifiedScrollReceipt | None = None,
    followup_context: ScrollFollowupContext | None = None,
    elements: Mapping[int, AXElement] | None = None,
):
    """Match one exact shortcut, or return None so another parser can run."""
    phrase = _phrase(text)
    if not phrase:
        return None
    if phrase in _FOLLOWUPS:
        return _followup(phrase, followup, followup_context)
    viewed = _view(phrase)
    if viewed is not None:
        return viewed
    bit = _SCROLL_BIT.get(phrase)
    if bit is not None:
        language, dy, intent, reply = bit
        return _match(intent, language, [_scroll(SCROLL_ANCHOR_X, SCROLL_ANCHOR_Y, dy)], reply)
    if elements is None:
        return None
    zoom = _ZOOM.get(phrase)
    if zoom is not None:
        return _zoom(zoom[0], zoom[1], elements)
    tab = _TABS.get(phrase)
    if tab is not None:
        return _tab(tab[0], tab[1], elements)
    return None


def _followup(
    phrase: str,
    followup: VerifiedScrollReceipt | None,
    context: ScrollFollowupContext | None,
):
    language, half = _FOLLOWUPS[phrase]
    dy = _repeat_dy(followup, context, half=half)
    if dy is None or followup is None:
        reply = _unavailable(language)
        return _match("scroll_followup_unavailable", language, [_done(reply)], reply)
    reply = "थोड़ा और स्क्रॉल कर रहा हूँ।" if half and language == "hi" else (
        "Scrolling a little more." if half else (
            "वही स्क्रॉल दोहरा रहा हूँ।" if language == "hi" else "Scrolling again."
        )
    )
    intent = "scroll_a_little_more" if half else "scroll_again"
    return _match(intent, language, [_scroll(followup.x, followup.y, dy)], reply)


def _repeat_dy(
    followup: VerifiedScrollReceipt | None,
    context: ScrollFollowupContext | None,
    *,
    half: bool,
) -> int | None:
    if followup is None or context is None or not _same_window(followup, context):
        return None
    dy = followup.dy
    if half:
        dy = int(dy / 2)
    if dy == 0 or dy < -SCROLL_LIMIT or dy > SCROLL_LIMIT:
        return None
    return dy


def _same_window(followup: VerifiedScrollReceipt, context: ScrollFollowupContext) -> bool:
    now = _time(context.now_s)
    if now is None:
        return False
    age = now - followup.verified_at_s
    return (
        followup.session_id == context.session_id
        and followup.mode == context.mode
        and followup.target == context.target
        and followup.scope_id == context.scope_id
        and 0 <= age <= FOLLOWUP_WINDOW_S
    )


def _receipt_from_scroll(
    command: Command,
    *,
    session_id: str,
    mode: str,
    target: str,
    status: str,
    now_s: float,
    scope_id: str | None,
) -> VerifiedScrollReceipt | None:
    when = _time(now_s)
    if (
        status != "verified"
        or when is None
        or command.element_ref is not None
        or set(command.args) != {"x", "y", "dx", "dy"}
        or not _identity(session_id)
        or not _identity(mode)
        or not _identity(target)
        or not _scope_id(scope_id)
    ):
        return None
    x, y, dx, dy = (command.args[key] for key in ("x", "y", "dx", "dy"))
    if not all(type(part) is int for part in (x, y, dx, dy)):
        return None
    if dx != 0 or dy == 0 or dy < -SCROLL_LIMIT or dy > SCROLL_LIMIT:
        return None
    return VerifiedScrollReceipt(session_id, mode, target, x, y, dx, dy, when, scope_id)


def _view(phrase: str):
    verb, _, noun = phrase.partition(" ")
    if verb not in {"show", "hide"} or noun not in _VIEW_NOUNS:
        return None
    title = f"{verb.title()} {_VIEW_NOUNS[noun]}"
    command = parse_command(f'menu View {shlex.quote(title)}')
    if command is None or command.kind != CommandKind.MENU:
        return None
    reply = f"{title}."
    return _match("view_chrome", "en", [command], reply)


def _zoom(language: str, step: int, elements: Mapping[int, AXElement]):
    control = _unique(elements, role="AXPopUpButton", label="Zoom")
    if control is None or control.value_preview not in _ZOOM_STEPS:
        return None
    index = _ZOOM_STEPS.index(control.value_preview) + step
    if not 0 <= index < len(_ZOOM_STEPS):
        return None
    requested = _ZOOM_STEPS[index]
    command = parse_command(f"select #{control.ref} {shlex.quote(requested)}")
    if command is None or command.kind != CommandKind.SELECT or command.element_ref != control.ref:
        return None
    intent = "zoom_in" if step > 0 else "zoom_out"
    reply = f"Zoom {requested}." if language == "en" else f"ज़ूम {requested}।"
    return _match(intent, language, [command], reply)


def _tab(language: str, step: int, elements: Mapping[int, AXElement]):
    # A hidden value or unsupported tab still occupies its place in the strip.
    tabs = [el for el in elements.values() if el.role == "AXTab"]
    if len(tabs) < 2:
        return None
    frames = [_frame(el) for el in tabs]
    if any(frame is None for frame in frames):
        return None
    xs, ys = zip(*frames)
    if len(set(ys)) == 1 and len(set(xs)) == len(tabs):
        positions = xs
    elif len(set(xs)) == 1 and len(set(ys)) == len(tabs):
        positions = ys
    else:
        return None
    ordered = [tab for _, tab in sorted(zip(positions, tabs), key=lambda pair: pair[0])]
    selected = [i for i, el in enumerate(ordered)
                if isinstance(el.value_preview, str) and el.value_preview.casefold() in _SELECTED]
    if len(selected) != 1:
        return None
    current = selected[0]
    index = current + step
    if not 0 <= index < len(ordered):
        return None
    target = ordered[index]
    for el in (ordered[current], target):
        if (el.label not in _TAB_LABELS or not el.enabled or el.secure or el.ambiguous
                or elements.get(el.ref) is not el or sum(t.label == el.label for t in tabs) != 1):
            return None
    if not isinstance(target.value_preview, str) or target.value_preview.casefold() not in _UNSELECTED:
        return None
    command = parse_command(f"ax_press #{target.ref}")
    if command is None or command.kind != CommandKind.AX_PRESS or command.element_ref != target.ref:
        return None
    intent = "next_tab" if step > 0 else "previous_tab"
    reply = f"{target.label} tab." if language == "en" else f"{target.label} टैब।"
    return _match(intent, language, [command], reply)


def _unique(elements: Mapping[int, AXElement], *, role: str, label: str) -> AXElement | None:
    found = [
        element for element in elements.values()
        if element.role == role and element.label == label and element.enabled and not element.secure and not element.ambiguous
    ]
    if len(found) != 1 or found[0].ref not in elements or elements[found[0].ref] is not found[0]:
        return None
    return found[0]


def _frame(element: AXElement) -> tuple[float, float] | None:
    frame = element.frame
    if len(frame) != 4:
        return None
    if not all(type(n) in (float, int) and -1e7 < n < 1e7 for n in frame):
        return None
    if frame[2] <= 0 or frame[3] <= 0:
        return None
    return float(frame[0]), float(frame[1])


def _scroll(x: int, y: int, dy: int) -> Command:
    command = parse_command(f"scroll {x} {y} 0 {dy}")
    if command is None:
        raise RuntimeError("eligible scroll line did not parse")
    return command


def _done(text: str) -> Command:
    command = parse_command("done " + shlex.quote(text))
    if command is None:
        raise RuntimeError("written reply did not parse")
    return command


def _unavailable(language: str) -> str:
    if language == "hi":
        return "दोहराने के लिए हाल का स्क्रॉल नहीं है।"
    return "No recent scroll to repeat."


def _phrase(text: str) -> str | None:
    if not isinstance(text, str) or "\n" in text or len(text) > 200:
        return None
    cleaned = " ".join(text.strip().strip(".!?,।").casefold().split())
    return cleaned or None


def _scope_id(value: object) -> bool:
    return value is None or _identity(value)


def _identity(value: object) -> bool:
    return isinstance(value, str) and 0 < len(value) <= 200 and value == value.strip() and "\n" not in value and "\x00" not in value


def _time(value: object) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    number = float(value)
    if not math.isfinite(number):
        return None
    return number


_BROWSER_REQUESTS = {
    "copy": (r'(?:copy|write) "([^"]+)" from (?:this|the) page (?:to|into) (?:the |my )?original document',
             r'पेज से "([^"]+)" मूल दस्तावेज़ में लिखो',
             r'page se "([^"]+)" original document mein likho'),
    "open": (r'open local page "([^"]+)"', r'लोकल पेज "([^"]+)" खोलो', r'local page "([^"]+)" kholo'),
    "search": (r'(?:search for|find) "([^"]+)"', r'"([^"]+)" खोजो', r'"([^"]+)" search karo'),
    "follow": (r'(?:follow|open) (?:the )?result "([^"]+)"', r'नतीजा "([^"]+)" खोलो',
               r'result "([^"]+)" kholo'),
    "scroll": (r'scroll to "([^"]+)"', r'"([^"]+)" तक स्क्रॉल करो', r'"([^"]+)" tak scroll karo'),
    "switch_tab": (r'(?:switch to|open) tab "([^"]+)"', r'टैब "([^"]+)" खोलो', r'tab "([^"]+)" kholo'),
    "next_tab": tuple(phrase for phrase, (_, step) in _TABS.items() if step > 0),
    "previous_tab": tuple(phrase for phrase, (_, step) in _TABS.items() if step < 0),
    "back": (r'(?:go )?back', 'वापस जाओ', 'wapas jao'),
    "zoom": tuple(phrase for phrase, (_, step) in _ZOOM.items() if step > 0),
    "zoom_out": tuple(phrase for phrase, (_, step) in _ZOOM.items() if step < 0),
    "weather": ('read the weather', 'मौसम बताओ', 'mausam batao'),
    "traffic": ('read the traffic', 'ट्रैफ़िक बताओ', 'traffic batao'),
}


def browser_request(request: str) -> tuple[str, str] | None:
    """Match one user instruction without parsing page text or a planner reply."""
    if len(request) > 512 or request.splitlines() != [request]:
        return None
    stripped = request.strip()
    for action, patterns in _BROWSER_REQUESTS.items():
        for pattern in patterns:
            if match := re.fullmatch(pattern, stripped, re.I):
                if match.groups():
                    value = match[1]
                    if not value.strip():
                        return None
                    return action, value
                return action, ""
    return None


_FORM_REQUESTS = (
    ("read_form", re.compile(r"read (?:the|this) form", re.I)),
    ("fill", re.compile(r'fill(?: in)? "(?P<field>[^"]+)" with "(?P<value>[^"]*)"', re.I)),
    ("check", re.compile(r'(?:check|tick) "(?P<field>[^"]+)"', re.I)),
    ("uncheck", re.compile(r'(?:uncheck|untick) "(?P<field>[^"]+)"', re.I)),
    ("choose", re.compile(r'(?:choose|select) "(?P<value>[^"]+)" (?:for|in) "(?P<field>[^"]+)"', re.I)),
)


def browser_form_request(request: str) -> tuple[str, str, str] | None:
    """Match one user instruction about one form field: action, field, value."""
    if len(request) > 4608 or request.splitlines() != [request]:
        return None
    for action, pattern in _FORM_REQUESTS:
        if match := pattern.fullmatch(request.strip()):
            groups = match.groupdict()
            field = groups.get("field") or ""
            return None if action != "read_form" and not field.strip() else (action, field, groups.get("value") or "")
    return None
