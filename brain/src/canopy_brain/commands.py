"""Streaming command grammar parser and idempotency/rate-limit stream guard.

Supports every mouse, keyboard, AX-element, window, visual drawing annotation,
pointer-lane, verification, undo, and conversational command in a single
line-oriented grammar so each command dispatches the instant its newline arrives.
"""

from __future__ import annotations

import re
import shlex
import time
from dataclasses import dataclass, field
from enum import Enum
from typing import Any


class CommandKind(str, Enum):
    # Pointer & mouse
    MOVE = "move"
    CLICK = "click"
    VISUAL_CLICK = "visual_click"
    REVIEWED_CLICK = "reviewed_click"
    REVIEWED_DRAG = "reviewed_drag"
    LESSON_PRESS = "lesson_press"
    PIXEL_CLICK = "pixel_click"
    DOUBLE = "double"
    DRAG = "drag"
    SCROLL = "scroll"
    HOLD_MOUSE = "hold_mouse"
    RELEASE_MOUSE = "release_mouse"
    POINT = "point"  # optional visual pointer-model lane

    # Keyboard & AX semantic targeting
    TYPE = "type"
    PRESS = "press"
    MENU = "menu"
    SELECT = "select"
    HOLD = "hold"
    RELEASE = "release"
    FOCUS = "focus"
    AX_PRESS = "ax_press"
    AX_SET = "ax_set"
    AX_READ = "ax_read"

    # Window, app & control
    OPEN = "open"
    NEW_DOCUMENT = "new_document"
    MINIMIZE = "minimize"
    MAXIMIZE = "maximize"
    MOVE_WINDOW = "move_window"
    INSPECT = "inspect"
    WAIT = "wait"
    UNDO = "undo"
    VERIFY = "verify"

    # Visual screen annotations (Skydive + Freefall parity & beyond)
    BOX = "box"
    CIRCLE = "circle"
    ELLIPSE = "ellipse"
    LINE = "line"
    ARROW = "arrow"
    STROKE = "stroke"
    STEP = "step"
    LABEL = "label"
    CARD = "card"
    TEXT = "text"
    PEN = "pen"
    MARKER = "marker"
    ERASE = "erase"
    CLEAR = "clear"
    ANSWER = "answer"

    # Agent communication & tasks
    SAY = "say"
    DONE = "done"
    TASK = "task"
    NOTE = "note"


DRAW_KINDS = frozenset({
    CommandKind.BOX,
    CommandKind.CIRCLE,
    CommandKind.ELLIPSE,
    CommandKind.LINE,
    CommandKind.ARROW,
    CommandKind.STROKE,
    CommandKind.STEP,
    CommandKind.LABEL,
    CommandKind.CARD,
    CommandKind.TEXT,
    CommandKind.PEN,
    CommandKind.MARKER,
    CommandKind.ERASE,
    CommandKind.CLEAR,
    CommandKind.ANSWER,
})

# Horizontal presentation sliders with fixed names. In Finder, any other
# reviewed drag names a visible file and the visible folder it goes into.
SLIDER_LABELS = frozenset({"Zoom", "Magnification", "Text Size", "Icon Size", "Font Size", "Thumbnail Size"})


def drags_file(args: dict[str, Any]) -> bool:
    names = args["target"], args["expect"]
    return (args["target"] != "selection"
            and not (args["target"] in SLIDER_LABELS and SLIDER_PERCENT.fullmatch(args["expect"]))
            and not any("/" in name or name.startswith(".") for name in names))


REVIEWED_GESTURES = frozenset({CommandKind.REVIEWED_CLICK, CommandKind.REVIEWED_DRAG})

# Steps the Mac classifies itself under act.general.v1. It may run them, ask the
# user in place or refuse. The Brain can only ask for more care, never less.
GENERAL_STEPS = frozenset({CommandKind.AX_PRESS, CommandKind.CLICK, CommandKind.MENU, CommandKind.SELECT,
                           CommandKind.TYPE, CommandKind.AX_SET, CommandKind.PRESS,
                           CommandKind.PIXEL_CLICK})


# Reversible view buttons with fixed names.
VIEW_COMMAND = re.compile(
    r"(?:Show|Hide) (?:Toolbar|Sidebar|Status Bar|Path Bar|Tab Bar|Ruler|Grid|"
    r"Invisibles|Line Numbers|Preview|Bookmarks Bar|Favorites Bar|Formatting Bar|Bookmarks Sidebar|Navigator)"
)


def valid_gesture(kind: CommandKind, args: dict[str, Any]) -> bool:
    # dx/dy are absolute end pixels here. All four fields are already signed.
    points = ("x", "y", "dx", "dy") if kind == CommandKind.REVIEWED_DRAG else ("x", "y")
    return (kind in REVIEWED_GESTURES and set(args) == {*points, "target", "expect"}
            and all(type(args[key]) is int and 0 <= args[key] < 4096 for key in points)
            and (kind != CommandKind.REVIEWED_DRAG
                 or (args["x"], args["y"]) != (args["dx"], args["dy"]))
            and all(isinstance(args[k], str) and 0 < len(args[k]) <= 96
                    and args[k].isprintable() and args[k].strip() == args[k]
                    for k in ("target", "expect")))


READ_ONLY_KINDS = frozenset({
    CommandKind.INSPECT,
    CommandKind.AX_READ,
    CommandKind.WAIT,
    CommandKind.SAY,
    CommandKind.DONE,
    CommandKind.NOTE,
    CommandKind.VERIFY,
}) | DRAW_KINDS

VALID_COLORS = frozenset({
    "red", "orange", "yellow", "green", "mint", "teal", "cyan",
    "blue", "indigo", "purple", "pink", "brown", "gray", "white", "black",
})

HEX_COLOR_RE = re.compile(r"^#[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$")
DRAW_ID_RE = re.compile(r"^@([A-Za-z0-9_-]{1,24})$")
ELEMENT_REF_RE = re.compile(r"^#(\d{1,5})$")
REPEAT_RE = re.compile(r"^x([1-9]\d?)$")

# Matches AXPresentationPolicy.selection. These are semantic caret/selection
# changes, never synthetic global shortcuts.
def _arrows(*modifiers: str) -> frozenset[str]:
    prefixes = set()
    for modifier in modifiers:
        prefixes.update({modifier, modifier + "shift+", "shift+" + modifier})
    return frozenset(prefix + direction for prefix in prefixes
                     for direction in ("left", "right", "up", "down"))


_REPEATABLE_KEYS = _arrows("", "option+", "opt+", "alt+")
SELECTION_KEYS = _REPEATABLE_KEYS | _arrows("cmd+", "command+") | {"cmd+a", "command+a"}


def is_selection_shortcut(keys: str) -> bool:
    """A repeat is part of the signed chord, never an extra raw input event."""
    chord, space, repeat = keys.partition(" ")
    if not space:
        return chord in SELECTION_KEYS
    return chord in _REPEATABLE_KEYS and bool(re.fullmatch(r"x(?:[2-9]|1[0-9]|20)", repeat))


SLIDER_PERCENT = re.compile(r"0|[1-9][0-9]?|100")


@dataclass(slots=True)
class Command:
    kind: CommandKind
    raw: str
    args: dict[str, Any] = field(default_factory=dict)
    element_ref: int | None = None
    draw_id: str | None = None
    options: dict[str, Any] = field(default_factory=dict)

    @property
    def is_draw(self) -> bool:
        return self.kind in DRAW_KINDS

    @property
    def is_read_only(self) -> bool:
        return self.kind in READ_ONLY_KINDS

    @property
    def fingerprint(self) -> str:
        """Stable dedupe fingerprint for retry protection."""
        key_parts = [self.kind.value, str(self.element_ref or "")]
        for k in sorted(self.args):
            key_parts.append(f"{k}={self.args[k]}")
        return "|".join(key_parts)

    def to_wire(self, cmd_id: str) -> dict[str, Any]:
        out: dict[str, Any] = {
            "cmd_id": cmd_id,
            "kind": self.kind.value,
            "line": self.raw,
            "args": self.args,
        }
        if self.element_ref is not None:
            out["element"] = self.element_ref
        if self.draw_id is not None:
            out["draw_id"] = self.draw_id
        if self.options:
            out["options"] = self.options
        return out


class CommandParseError(ValueError):
    pass


def _parse_int(tok: str, label: str) -> int:
    try:
        return int(round(float(tok)))
    except (OverflowError, ValueError) as exc:
        raise CommandParseError(f"Expected number for {label}, got {tok!r}") from exc


def _extract_draw_options(tokens: list[str]) -> tuple[list[str], str | None, dict[str, Any]]:
    positional: list[str] = []
    draw_id: str | None = None
    opts: dict[str, Any] = {}
    for tok in tokens:
        if m := DRAW_ID_RE.match(tok):
            draw_id = m.group(1)
        elif tok == "keep":
            opts["keep"] = True
        elif tok == "straight":
            opts["straight"] = True
        elif tok in VALID_COLORS or HEX_COLOR_RE.match(tok):
            opts["color"] = tok
        elif tok.startswith("color="):
            val = tok.split("=", 1)[1]
            if val not in VALID_COLORS and not HEX_COLOR_RE.match(val):
                raise CommandParseError(f"Invalid color: {val!r}")
            opts["color"] = val
        elif tok.startswith("icon="):
            opts["icon"] = tok.split("=", 1)[1][:64]
        elif tok.startswith("width="):
            w = _parse_int(tok.split("=", 1)[1], "width")
            if not 1 <= w <= 24:
                raise CommandParseError("width must be between 1 and 24")
            opts["width"] = w
        elif tok.startswith("speed="):
            val = tok.split("=", 1)[1]
            if val in {"slow", "normal", "fast"}:
                opts["speed"] = val
            else:
                sp = _parse_int(val, "speed")
                if not 50 <= sp <= 4000:
                    raise CommandParseError("speed must be slow|normal|fast or 50..4000")
                opts["speed"] = sp
        else:
            positional.append(tok)
    return positional, draw_id, opts


def _parse_ref(tok: str) -> int | None:
    if m := ELEMENT_REF_RE.match(tok):
        return int(m.group(1))
    return None


def _literal(rest: str) -> str | None:
    """Text to type exactly as meant, or None when shell quoting has to decide.

    Shell rules drop apostrophes from unquoted text and keep curly quotes and
    \\n as characters, so all three would write the wrong words.
    """
    if match := re.fullmatch(r'"((?:[^"\\]|\\.)*)"', rest):
        return re.sub(r'\\([n"\\])', lambda m: "\n" if m[1] == "n" else m[1], match[1])
    if match := re.fullmatch("“([^“”]*)”", rest):
        return match[1].replace("\\n", "\n")
    return rest if rest and rest[0] not in "\"'“" else None


def parse_command(line: str) -> Command | None:
    """Parse a single command line into a structured Command. Returns None for blanks/comments."""
    stripped = line.strip()
    if not stripped or stripped.startswith("#") or stripped.startswith("//"):
        return None
    if match := re.match(r"(?:(type)|(ax_set)\s+#(\d{1,5}))\s+(.+)", stripped, re.I | re.S):
        text = _literal(match[4])
        if text is not None and match[1]:
            return Command(CommandKind.TYPE, stripped, {"text": text})
        if text is not None:
            return Command(CommandKind.AX_SET, stripped, {"value": text}, element_ref=int(match[3]))
    try:
        tokens = shlex.split(stripped)
    except ValueError as exc:
        raise CommandParseError(f"Malformed quotes in command: {stripped!r}") from exc
    if not tokens:
        return None

    verb = tokens[0].lower()
    rest = tokens[1:]

    # Aliases
    if verb == "highlight":
        verb = "box"

    # Mouse & pointer
    if verb == "move":
        if len(rest) != 2:
            raise CommandParseError("move expects: move X Y")
        return Command(CommandKind.MOVE, stripped, {"x": _parse_int(rest[0], "X"), "y": _parse_int(rest[1], "Y")})

    if verb in REVIEWED_GESTURES:
        kind = CommandKind(verb)
        points = ("x", "y", "dx", "dy") if kind == CommandKind.REVIEWED_DRAG else ("x", "y")
        if len(rest) != len(points) + 2 or not all(re.fullmatch(r"[0-9]{1,4}", n) for n in rest[:-2]):
            raise CommandParseError(f"{verb} requires image pixels, a target and an expected effect")
        args = dict(zip(points, map(int, rest[:-2]), strict=True), target=rest[-2], expect=rest[-1])
        if not valid_gesture(kind, args):
            raise CommandParseError("Invalid visual target, coordinates or expected effect")
        return Command(kind, stripped, args)

    if verb == "pixel_click":
        if (len(rest) != 3 or not all(re.fullmatch(r"[0-9]{1,5}", n) for n in rest[:2])
                or not rest[2].strip() or len(rest[2]) > 96 or not rest[2].isprintable()):
            raise CommandParseError('pixel_click expects X Y "what is there"')
        return Command(CommandKind.PIXEL_CLICK, stripped, dict(x=int(rest[0]), y=int(rest[1]), target=rest[2]))

    if verb == "visual_click":
        if (len(rest) != 4 or not all(re.fullmatch(r"[0-9]{1,5}", n) for n in rest[:2])
                or not all(0 < len(s) <= 96 and s.isprintable() for s in rest[2:])):
            raise CommandParseError('visual_click expects X Y "button" "inverse title"')
        return Command(CommandKind.VISUAL_CLICK, stripped,
                       dict(x=int(rest[0]), y=int(rest[1]), target=rest[2], expect=rest[3]))

    if verb == "click":
        if not rest:
            raise CommandParseError("click expects coordinates or #N element ref")
        ref = _parse_ref(rest[0])
        idx = 1 if ref is not None else 2
        args: dict[str, Any] = {"button": "left", "count": 1}
        if ref is None:
            if len(rest) < 2:
                raise CommandParseError("click expects: click X Y [left|right|middle] [xN]")
            args["x"] = _parse_int(rest[0], "X")
            args["y"] = _parse_int(rest[1], "Y")
        for extra in rest[idx:]:
            low = extra.lower()
            if low in {"left", "right", "middle"}:
                args["button"] = low
            elif m := REPEAT_RE.match(low):
                args["count"] = int(m.group(1))
            else:
                raise CommandParseError(f"Unexpected click modifier: {extra!r}")
        return Command(CommandKind.CLICK, stripped, args, element_ref=ref)

    if verb == "double":
        if len(rest) == 1 and (ref := _parse_ref(rest[0])) is not None:
            return Command(CommandKind.DOUBLE, stripped, {}, element_ref=ref)
        if len(rest) != 2:
            raise CommandParseError("double expects: double X Y or double #N")
        return Command(CommandKind.DOUBLE, stripped, {"x": _parse_int(rest[0], "X"), "y": _parse_int(rest[1], "Y")})

    if verb == "drag":
        if len(rest) == 2 and (ref := _parse_ref(rest[0])) is not None:
            percent = rest[1].removesuffix("%")
            if not SLIDER_PERCENT.fullmatch(percent):
                raise CommandParseError("drag #N requires a percentage from 0 to 100")
            return Command(CommandKind.DRAG, stripped, {"value": percent}, element_ref=ref)
        if len(rest) != 4:
            raise CommandParseError("drag expects: drag #N PERCENT or drag X1 Y1 X2 Y2")
        return Command(
            CommandKind.DRAG,
            stripped,
            {
                "x1": _parse_int(rest[0], "X1"),
                "y1": _parse_int(rest[1], "Y1"),
                "x2": _parse_int(rest[2], "X2"),
                "y2": _parse_int(rest[3], "Y2"),
            },
        )

    if verb == "scroll":
        if len(rest) != 4:
            raise CommandParseError("scroll expects: scroll X Y DX DY")
        return Command(
            CommandKind.SCROLL,
            stripped,
            {
                "x": _parse_int(rest[0], "X"),
                "y": _parse_int(rest[1], "Y"),
                "dx": _parse_int(rest[2], "DX"),
                "dy": _parse_int(rest[3], "DY"),
            },
        )

    if verb == "hold":
        if rest and rest[0].lower() == "mouse":
            btn = rest[1].lower() if len(rest) > 1 else "left"
            if btn not in {"left", "right", "middle"}:
                raise CommandParseError(f"Invalid mouse button: {btn!r}")
            return Command(CommandKind.HOLD_MOUSE, stripped, {"button": btn})
        if len(rest) != 1:
            raise CommandParseError("hold expects: hold KEY or hold mouse [left|right|middle]")
        return Command(CommandKind.HOLD, stripped, {"key": rest[0]})

    if verb == "release":
        if rest and rest[0].lower() == "mouse":
            return Command(CommandKind.RELEASE_MOUSE, stripped, {})
        if len(rest) != 1:
            raise CommandParseError("release expects: release KEY or release mouse")
        return Command(CommandKind.RELEASE, stripped, {"key": rest[0]})

    if verb == "point":
        if len(rest) != 1:
            raise CommandParseError('point expects: point "target description"')
        return Command(CommandKind.POINT, stripped, {"instruction": rest[0]})

    # Keyboard & AX semantic targeting
    if verb == "type":
        if not rest:
            raise CommandParseError('type expects: type "text"')
        return Command(CommandKind.TYPE, stripped, {"text": " ".join(rest)})

    if verb == "press":
        if rest and (ref := _parse_ref(rest[0])) is not None:
            keys = " ".join(rest[1:]).lower()
            if not is_selection_shortcut(keys):
                raise CommandParseError("Targeted press requires a selection shortcut")
            return Command(CommandKind.PRESS, stripped, {"keys": keys}, element_ref=ref)
        keys = " ".join(rest).lower()
        if len(rest) == 2 and is_selection_shortcut(keys):
            return Command(CommandKind.PRESS, stripped, {"keys": keys})
        if len(rest) != 1 or not re.fullmatch(r"[^\s+]+(?:\+[^\s+]+)*", rest[0]):
            raise CommandParseError("press expects: press KEY[+KEY] [x2..x20 for selection arrows]")
        return Command(CommandKind.PRESS, stripped, {"keys": keys})

    if verb in {"menu", "select"}:
        if len(rest) != 2 or any(not arg.strip() or len(arg) > 96 or not arg.isprintable() for arg in rest):
            raise CommandParseError('Expected menu "SECTION" "ITEM" or select #N "VALUE"')
        if verb == "menu":
            return Command(CommandKind.MENU, stripped, {"target": rest[0], "value": rest[1]})
        ref = _parse_ref(rest[0])
        if ref is None:
            raise CommandParseError('select expects: select #N "VALUE"')
        return Command(CommandKind.SELECT, stripped, {"value": rest[1]}, element_ref=ref)

    if verb == "focus":
        if len(rest) != 1 or (ref := _parse_ref(rest[0])) is None:
            raise CommandParseError("focus expects: focus #N")
        return Command(CommandKind.FOCUS, stripped, {}, element_ref=ref)

    if verb == "ax_press":
        if len(rest) != 1 or (ref := _parse_ref(rest[0])) is None:
            raise CommandParseError("ax_press expects: ax_press #N")
        return Command(CommandKind.AX_PRESS, stripped, {}, element_ref=ref)

    if verb == "ax_set":
        if len(rest) < 2 or (ref := _parse_ref(rest[0])) is None:
            raise CommandParseError('ax_set expects: ax_set #N "value"')
        return Command(CommandKind.AX_SET, stripped, {"value": " ".join(rest[1:])}, element_ref=ref)

    if verb == "ax_read":
        if len(rest) != 1 or (ref := _parse_ref(rest[0])) is None:
            raise CommandParseError("ax_read expects: ax_read #N")
        return Command(CommandKind.AX_READ, stripped, {}, element_ref=ref)

    # Window, app & verification
    if verb == "new_document":
        if rest:
            raise CommandParseError("new_document takes no path, text or arguments")
        return Command(CommandKind.NEW_DOCUMENT, stripped)

    if verb in {"open", "minimize", "maximize"}:
        if not rest:
            raise CommandParseError(f"{verb} expects a target app or URL")
        return Command(CommandKind(verb), stripped, {"target": " ".join(rest)})

    if verb == "move_window":
        if len(rest) < 2:
            raise CommandParseError("move_window expects: move_window APP POSITION")
        return Command(CommandKind.MOVE_WINDOW, stripped, {"app": rest[0], "position": " ".join(rest[1:])})

    if verb == "inspect":
        if len(rest) == 4:
            return Command(
                CommandKind.INSPECT,
                stripped,
                {
                    "x": _parse_int(rest[0], "X"),
                    "y": _parse_int(rest[1], "Y"),
                    "w": _parse_int(rest[2], "W"),
                    "h": _parse_int(rest[3], "H"),
                },
            )
        if len(rest) == 1:
            return Command(CommandKind.INSPECT, stripped, {"app": rest[0]})
        raise CommandParseError("inspect expects: inspect X Y W H or inspect APP")

    if verb == "wait":
        if len(rest) != 1:
            raise CommandParseError("wait expects: wait MS")
        ms = _parse_int(rest[0], "MS")
        if not 0 <= ms <= 30_000:
            raise CommandParseError("wait MS must be 0..30000")
        return Command(CommandKind.WAIT, stripped, {"ms": ms})

    if verb == "undo":
        return Command(CommandKind.UNDO, stripped, {"steps": _parse_int(rest[0], "steps") if rest else 1})

    if verb == "verify":
        if not rest:
            raise CommandParseError('verify expects: verify "expected condition"')
        return Command(CommandKind.VERIFY, stripped, {"expect": " ".join(rest)})

    # Drawing commands
    if verb == "clear":
        return Command(CommandKind.CLEAR, stripped, {})

    if verb == "erase":
        pos, draw_id, opts = _extract_draw_options(rest)
        if draw_id:
            return Command(CommandKind.ERASE, stripped, {}, draw_id=draw_id, options=opts)
        if len(pos) == 4:
            return Command(
                CommandKind.ERASE,
                stripped,
                {
                    "x": _parse_int(pos[0], "X"),
                    "y": _parse_int(pos[1], "Y"),
                    "w": _parse_int(pos[2], "W"),
                    "h": _parse_int(pos[3], "H"),
                },
                options=opts,
            )
        raise CommandParseError("erase expects: erase @id or erase X Y W H")

    if verb in {"box", "ellipse"}:
        pos, draw_id, opts = _extract_draw_options(rest)
        if pos and (ref := _parse_ref(pos[0])) is not None:
            args = {"label": pos[1]} if len(pos) > 1 else {}
            return Command(CommandKind(verb), stripped, args, element_ref=ref, draw_id=draw_id, options=opts)
        if len(pos) >= 4:
            args = {
                "x": _parse_int(pos[0], "X"),
                "y": _parse_int(pos[1], "Y"),
                "w": _parse_int(pos[2], "W"),
                "h": _parse_int(pos[3], "H"),
            }
            if len(pos) > 4:
                args["label"] = pos[4]
            return Command(CommandKind(verb), stripped, args, draw_id=draw_id, options=opts)
        raise CommandParseError(f"{verb} expects: {verb} X Y W H [label] or {verb} #N [label]")

    if verb == "circle":
        pos, draw_id, opts = _extract_draw_options(rest)
        if pos and (ref := _parse_ref(pos[0])) is not None:
            args = {"label": pos[1]} if len(pos) > 1 else {}
            return Command(CommandKind.CIRCLE, stripped, args, element_ref=ref, draw_id=draw_id, options=opts)
        if len(pos) >= 3:
            args = {"x": _parse_int(pos[0], "X"), "y": _parse_int(pos[1], "Y"), "r": _parse_int(pos[2], "R")}
            if len(pos) > 3:
                args["label"] = pos[3]
            return Command(CommandKind.CIRCLE, stripped, args, draw_id=draw_id, options=opts)
        raise CommandParseError("circle expects: circle X Y R [label] or circle #N")

    if verb in {"line", "arrow"}:
        pos, draw_id, opts = _extract_draw_options(rest)
        if verb == "arrow" and pos and (ref := _parse_ref(pos[0])) is not None:
            args = {"label": pos[1]} if len(pos) > 1 else {}
            return Command(CommandKind.ARROW, stripped, args, element_ref=ref, draw_id=draw_id, options=opts)
        if len(pos) >= 4:
            args = {
                "x1": _parse_int(pos[0], "X1"),
                "y1": _parse_int(pos[1], "Y1"),
                "x2": _parse_int(pos[2], "X2"),
                "y2": _parse_int(pos[3], "Y2"),
            }
            if len(pos) > 4:
                args["label"] = pos[4]
            return Command(CommandKind(verb), stripped, args, draw_id=draw_id, options=opts)
        raise CommandParseError(f"{verb} expects: {verb} X1 Y1 X2 Y2 [label]")

    if verb == "step":
        pos, draw_id, opts = _extract_draw_options(rest)
        if len(pos) < 2:
            raise CommandParseError("step expects: step K X Y [label] or step K #N [label]")
        k = _parse_int(pos[0], "K")
        if not 1 <= k <= 99:
            raise CommandParseError("step K must be 1..99")
        if (ref := _parse_ref(pos[1])) is not None:
            args = {"k": k}
            if len(pos) > 2:
                args["label"] = pos[2]
            return Command(CommandKind.STEP, stripped, args, element_ref=ref, draw_id=draw_id, options=opts)
        if len(pos) >= 3:
            args = {"k": k, "x": _parse_int(pos[1], "X"), "y": _parse_int(pos[2], "Y")}
            if len(pos) > 3:
                args["label"] = pos[3]
            return Command(CommandKind.STEP, stripped, args, draw_id=draw_id, options=opts)
        raise CommandParseError("step expects: step K X Y [label] or step K #N [label]")

    if verb in {"label", "card", "text"}:
        pos, draw_id, opts = _extract_draw_options(rest)
        if len(pos) >= 2 and (ref := _parse_ref(pos[0])) is not None:
            return Command(CommandKind(verb), stripped, {"text": pos[1]}, element_ref=ref, draw_id=draw_id, options=opts)
        if len(pos) >= 3:
            return Command(
                CommandKind(verb),
                stripped,
                {"x": _parse_int(pos[0], "X"), "y": _parse_int(pos[1], "Y"), "text": pos[2]},
                draw_id=draw_id,
                options=opts,
            )
        raise CommandParseError(f'{verb} expects: {verb} X Y "text" or {verb} #N "text"')

    if verb in {"stroke", "pen", "marker"}:
        pos, draw_id, opts = _extract_draw_options(rest)
        if len(pos) < 4 or len(pos) % 2 != 0:
            raise CommandParseError(f"{verb} expects an even number of >=4 coordinates")
        coords = [_parse_int(p, "coord") for p in pos]
        return Command(CommandKind(verb), stripped, {"coords": coords}, draw_id=draw_id, options=opts)

    if verb == "answer":
        pos, draw_id, opts = _extract_draw_options(rest)
        if len(pos) == 1:
            return Command(CommandKind.ANSWER, stripped, {"markdown": pos[0][:4000]}, draw_id=draw_id, options=opts)
        if len(pos) == 2 and (ref := _parse_ref(pos[0])) is not None:
            return Command(CommandKind.ANSWER, stripped, {"markdown": pos[1][:4000]}, element_ref=ref, draw_id=draw_id, options=opts)
        if len(pos) == 3:
            return Command(
                CommandKind.ANSWER,
                stripped,
                {"x": _parse_int(pos[0], "X"), "y": _parse_int(pos[1], "Y"), "markdown": pos[2][:4000]},
                draw_id=draw_id,
                options=opts,
            )
        raise CommandParseError('answer expects: answer "markdown" | answer #N "..." | answer X Y "..."')

    # Agent communication & tasks
    if verb in {"say", "done", "note"}:
        if not rest:
            raise CommandParseError(f'{verb} expects: {verb} "text"')
        return Command(CommandKind(verb), stripped, {"text": " ".join(rest)})

    if verb == "task":
        if len(rest) < 2:
            raise CommandParseError('task expects: task add "..." | task activate ID | task done ID')
        action = rest[0].lower()
        if action not in {"add", "activate", "done", "dismiss"}:
            raise CommandParseError(f"Unknown task action: {action!r}")
        return Command(CommandKind.TASK, stripped, {"action": action, "value": " ".join(rest[1:])})

    raise CommandParseError(f"Unknown command verb: {verb!r}")


def parse_commands(text: str) -> list[Command]:
    """Parse multiple newline-delimited commands."""
    out: list[Command] = []
    for line in text.splitlines():
        cmd = parse_command(line)
        if cmd is not None:
            out.append(cmd)
    return out


class CommandStreamGuard:
    """Prevents duplicate clicks on retries and enforces per-turn drawing & action budgets."""

    def __init__(
        self,
        max_draws_per_turn: int = 12,
        max_draws_per_10s: int = 24,
        max_kept_draws: int = 8,
        max_answers_per_turn: int = 2,
        dedupe_window_s: float = 2.0,
    ) -> None:
        self.max_draws_per_turn = max_draws_per_turn
        self.max_draws_per_10s = max_draws_per_10s
        self.max_kept_draws = max_kept_draws
        self.max_answers_per_turn = max_answers_per_turn
        self.dedupe_window_s = dedupe_window_s

        self._turn_draws = 0
        self._turn_answers = 0
        self._kept_ids: set[str] = set()
        self._draw_timestamps: list[float] = []
        self._recent_actions: dict[str, float] = {}

    def begin_turn(self) -> None:
        self._turn_draws = 0
        self._turn_answers = 0

    def check(self, cmd: Command, now: float | None = None) -> tuple[bool, str | None]:
        """Return (allowed, rejection_reason)."""
        t = time.monotonic() if now is None else now

        # Deduplicate mutating pointer/AX clicks within the retry window
        if cmd.kind in {CommandKind.CLICK, CommandKind.VISUAL_CLICK, CommandKind.PIXEL_CLICK, CommandKind.DOUBLE,
                        CommandKind.AX_PRESS, *REVIEWED_GESTURES}:
            fp = cmd.fingerprint
            prev = self._recent_actions.get(fp)
            if prev is not None and (t - prev) < self.dedupe_window_s:
                return False, f"duplicate_click_suppressed ({fp})"
            self._recent_actions[fp] = t

        return self._check_draw(cmd, t)

    def release(self, cmd: Command) -> None:
        """A changed window or an unsent command makes the same line new intent."""
        self._recent_actions.pop(cmd.fingerprint, None)

    def _check_draw(self, cmd: Command, t: float) -> tuple[bool, str | None]:
        if cmd.is_draw:
            if cmd.kind == CommandKind.CLEAR:
                self._kept_ids.clear()
                return True, None
            if cmd.kind == CommandKind.ERASE and cmd.draw_id:
                self._kept_ids.discard(cmd.draw_id)
                return True, None

            self._draw_timestamps = [ts for ts in self._draw_timestamps if (t - ts) <= 10.0]
            if self._turn_draws >= self.max_draws_per_turn:
                return False, "draw_turn_limit_exceeded"
            if len(self._draw_timestamps) >= self.max_draws_per_10s:
                return False, "draw_rate_limit_exceeded"
            if cmd.kind == CommandKind.ANSWER and self._turn_answers >= self.max_answers_per_turn:
                return False, "answer_turn_limit_exceeded"
            if cmd.options.get("keep"):
                key = cmd.draw_id or f"anon_{len(self._kept_ids)}"
                if key not in self._kept_ids and len(self._kept_ids) >= self.max_kept_draws:
                    return False, "kept_draw_limit_exceeded"
                self._kept_ids.add(key)

            self._turn_draws += 1
            if cmd.kind == CommandKind.ANSWER:
                self._turn_answers += 1
            self._draw_timestamps.append(t)

        return True, None
