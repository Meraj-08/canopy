"""Simulated app states. Nothing here opens an app, reads a screen or sends input.

Each app keeps plain data and changes it only through `World.apply`. A test
compares that data with the expected result, whatever the planner claimed.
As on the real Mac, ordinary page and window text is not listed: the planner
only gets names of controls.
"""
from __future__ import annotations

import hmac
import json
import re
import time
import uuid
from copy import deepcopy
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

ROOT = Path(__file__).resolve().parents[2]
DECISIONS = ROOT / "protocol/mac-decisions-v1.json"
TEXT_ROLES = ("AXTextField", "AXTextArea")

TEXTEDIT, NOTES, FINDER = "com.apple.TextEdit", "com.apple.Notes", "com.apple.finder"
REMINDERS, SETTINGS = "com.apple.reminders", "com.apple.systempreferences"
SAFARI, PREVIEW, MAIL = "com.apple.Safari", "com.apple.Preview", "com.apple.mail"
CHROME = "com.google.Chrome"


class Refused(Exception):
    """Refused before any input. `retryable` mirrors DesktopResult.refused(refresh: true)."""

    def __init__(self, message: str, retryable: bool = True):
        super().__init__(message)
        self.retryable = retryable


@dataclass
class Effect:
    evidence: str
    verified: bool = False
    changed: bool = True


@dataclass
class Text:
    """Editable text with a selection, the only thing `type` and `ax_set` can touch."""

    value: str = ""
    start: int | None = None
    end: int | None = None

    def __post_init__(self):
        self.start = len(self.value) if self.start is None else self.start
        self.end = self.start if self.end is None else self.end

    def insert(self, text: str):
        self.value = self.value[:self.start] + text + self.value[self.end:]
        self.start = self.end = self.start + len(text)

    def replace(self, text: str):
        self.value = text
        self.start = self.end = len(text)

    def select(self, word: str):
        self.start = self.value.index(word)
        self.end = self.start + len(word)


@dataclass
class Control:
    key: str
    role: str
    label: str
    press: Callable[[], Effect] | None = None
    text: Text | None = None
    select: Callable[[str], Effect] | None = None
    focused: bool = False
    enabled: bool = True
    context: str | None = None
    facts: dict = field(default_factory=dict)  # Extra RiskControl facts, such as a link address.


def sent(changed=True) -> Effect:
    return Effect("Pressed the control once. " + (
        "The app changed. The result is not verified." if changed else "No visible change."), changed=changed)


class PaletteEffect(Effect):
    """In-process result of the fixture's bound dispatch and ink readback."""


class LocalPalette:
    """The in-memory drawing host owns these slots and their only effect.

    A page, including a fixture in a real browser, has no such binding. As
    with QuietMenu.RequestedView, only the first explicit choice qualifies.
    No remainder of the request, later step or new connection inherits it.
    """

    slots = {"ink-1": "Red", "ink-2": "Green", "ink-3": "Blue"}

    def __init__(self):
        self.ink = "black"
        self._bound = None

    def bind(self, request, session, app):
        self._bound = None
        # Parse the full local instruction. An arbitrary suffix could negate
        # the first clause. The rest of the sequence always goes through review.
        match = re.fullmatch(
            r"press (red|green|blue)(?:, then press (?:red|green|blue|circle|square)){0,4}"
            r"(?:, then draw a (?:triangle|zigzag) on the canvas)?[.]?", request, re.ASCII | re.I)
        if match and session and not app.ledger and app.front == CHROME:
            name = match[1].title()
            snapshot = self._snapshot(app, name)
            if snapshot is not None:
                self._bound = session, name, snapshot, time.monotonic() + 30

    def _snapshot(self, app, name):
        rows = app.scan()
        hits = [(c, frame) for c, frame in rows if c.label.casefold() == name.casefold()]
        if len(hits) != 1 or app.covered or self.ink == name.lower():
            return None
        control, frame = hits[0]
        if (self.slots.get(control.key) != name or sum(c.key == control.key for c, _ in rows) != 1
                or control != Control(control.key, "AXButton", name, facts={"value": ""})):
            return None
        refs = [ref for ref, c in app.listed.items()
                if c == control and app.frames.get(ref) == frame]
        if len(refs) != 1:
            return None
        return (refs[0], app.front, app.window, app.generation, tuple(frame), self.ink, app.last)

    def take(self, app, command):
        bound, self._bound = self._bound, None
        if bound is None:
            return None
        owner, name, snapshot, deadline = bound
        permit = command["permit"]
        if (app.ledger or set(command) != {"cmd_id", "kind", "line", "args", "element", "action_proof", "permit"}
                or command["kind"] != "ax_press" or command["args"] != {} or type(command["element"]) is not int
                or command["element"] != snapshot[0] or command["line"] != f"ax_press #{snapshot[0]}"
                or permit["session_id"] != owner or permit["window_id"] != app.window
                or permit["target_app"] != app.front or time.monotonic() >= deadline):
            return None

        original = deepcopy(command)

        def recheck(current):
            if (current != original or app.local_palette is not self or self._snapshot(app, name) != snapshot
                    or app.digest() != app.last or time.monotonic() >= deadline or time.time() >= permit["expires_at"]):
                raise Refused("Palette binding changed", retryable=False)

        recheck(command)

        def dispatch(current, apply):
            recheck(current)
            apply(current)
            if self.ink != name.lower():
                raise RuntimeError("Local palette change was not verified")
            return PaletteEffect("Local palette selection matched", verified=True)

        return dispatch


class App:
    bundle = ""
    window = 1

    def __init__(self):
        self.focus: str | None = None

    def controls(self) -> list[Control]:
        return []

    def key(self, keys: str) -> Effect:
        raise Refused("This shortcut is not available here.")

    def menu(self, section: str, item: str) -> Effect:
        raise Refused("That menu item is missing, unavailable or not unique.")

    def state(self):
        raise NotImplementedError


class Buttons(App):
    """Named toggles that flip back and forth, with the verified readback a checkbox gives."""

    def __init__(self, toggles: dict[str, bool], popups: dict[str, tuple[str, list[str]]] | None = None):
        super().__init__()
        self.toggles = dict(toggles)
        self.popups = {k: list(v) for k, v in (popups or {}).items()}

    def controls(self):
        def flip(name):
            def press():
                old, self.toggles[name] = self.toggles[name], not self.toggles[name]
                return Effect(f"AX control changed from {int(old)} to {int(not old)}", verified=True)
            return press

        def choose(name):
            def select(value):
                current, options = self.popups[name]
                if value not in options:
                    raise Refused("That choice is missing or not unique.")
                if value == current:
                    raise Refused("This is already selected.")
                self.popups[name][0] = value
                return Effect("AX dropdown selection matched", verified=True)
            return select

        return ([Control(f"toggle:{n}", "AXCheckBox", n, press=flip(n)) for n in self.toggles]
                + [Control(f"popup:{n}", "AXPopUpButton", n, select=choose(n)) for n in self.popups])


class Settings(Buttons):
    bundle = SETTINGS

    def state(self):
        return {"toggles": self.toggles, "popups": {k: v[0] for k, v in self.popups.items()}}


class Editor(App):
    """TextEdit: several documents, one in front."""

    bundle = TEXTEDIT

    def __init__(self, documents: dict[str, Text] | None = None, front: str | None = None):
        super().__init__()
        self.documents = documents or {}
        self.saved = {name: doc.value for name, doc in self.documents.items()}
        self.front = front or next(iter(self.documents), None)
        self.windows = {name: i for i, name in enumerate(self.documents, 1)}

    @property
    def window(self):
        return self.windows.get(self.front, 99)

    def controls(self):
        if self.front is None:
            return []
        return [Control(f"doc:{self.front}", "AXTextArea", "", text=self.documents[self.front], focused=True)]

    def new_document(self):
        name = "Untitled" if "Untitled" not in self.documents else f"Untitled {len(self.documents)}"
        self.documents[name] = Text()
        self.windows[name] = len(self.windows) + 1
        self.front = name
        return Effect("AX verified a new focused blank unsaved TextEdit document", verified=True)

    def key(self, keys):
        doc = self.documents.get(self.front)
        if doc is None:
            raise Refused("There is no editable field in focus.")
        if keys == "cmd+s":
            self.saved[self.front] = doc.value
            return Effect("Saved document matched exact text", verified=True)
        if keys == "return":
            doc.insert("\n")
            return Effect("AX newline insertion matched", verified=True)
        if keys == "cmd+a":
            doc.start, doc.end = 0, len(doc.value)
            return Effect("AX selection range matched without changing text", verified=True)
        return super().key(keys)

    def state(self):
        return {"documents": {n: d.value for n, d in self.documents.items()}, "saved": self.saved}


class Notes(App):
    bundle = NOTES

    def __init__(self, notes: dict[str, str] | None = None, front: str | None = None):
        super().__init__()
        # Each entry is one whole note. The first line is its title, as in Notes.
        self.notes = {f"n{i}": Text(f"{t}\n{b}" if b else t) for i, (t, b) in enumerate((notes or {}).items())}
        self.front = next((k for k, v in self.notes.items() if v.value.split("\n")[0] == front), None)

    def controls(self):
        def create():
            key = f"n{len(self.notes)}"
            self.notes[key] = Text()
            self.front = key
            return Effect("AX new item editor focused", verified=True)

        def show(key):
            def press():
                changed, self.front = self.front != key, key
                return Effect("AX selection opened matching note", verified=True, changed=changed)
            return press

        rows = [Control(f"row:{k}", "AXCell", v.value.split("\n")[0] or "New Note", press=show(k))
                for k, v in self.notes.items()]
        body = [Control(f"body:{self.front}", "AXTextArea", "Note", text=self.notes[self.front], focused=True)
                ] if self.front else []
        return [Control("new", "AXButton", "New Note", press=create), *rows, *body]

    def key(self, keys):
        if keys == "return" and self.front:
            self.notes[self.front].insert("\n")
            return Effect("AX newline insertion matched", verified=True)
        return super().key(keys)

    def state(self):
        return [v.value for v in self.notes.values()]


class Finder(App):
    """One folder window. Items are listed with the folder they sit in as row context."""

    bundle = FINDER

    def __init__(self, items: dict[str, str | None]):
        super().__init__()
        self.items = dict(items)  # path -> content, None for a folder
        self.selected = None
        self.editing: tuple[str, Text] | None = None

    def controls(self):
        rows = []
        for path in sorted(self.items):
            folder, _, name = path.rpartition("/")
            text = self.editing[1] if self.editing and self.editing[0] == path else None
            rows.append(Control(f"item:{path}", "AXTextField", name, press=self.pick(path), text=text,
                                context=folder or None, focused=self.selected == path))
        return rows

    def pick(self, path):
        def press():
            changed = self.selected != path
            self.commit()
            self.selected = path
            return sent(changed)
        return press

    def menu(self, section, item):
        if (section, item) != ("File", "New Folder"):
            return super().menu(section, item)
        self.commit()
        name = "untitled folder"
        while name in self.items:
            name = name + " 2"
        self.items[name] = None
        self.selected, self.editing = name, (name, Text(name, 0, len(name)))
        return Effect("AX new folder editor focused", verified=True)

    def commit(self):
        if not self.editing:
            return
        old, text = self.editing
        folder, slash, _ = old.rpartition("/")
        new = folder + slash + text.value
        self.editing = None
        if new == old:
            return
        if new in self.items:
            raise Refused("That name is already taken.", retryable=False)
        self.items = {(new + p[len(old):] if p == old or p.startswith(old + "/") else p): c
                      for p, c in self.items.items()}
        self.selected = new

    def key(self, keys):
        if keys != "return" or not self.selected:
            return super().key(keys)
        if self.editing:
            self.commit()
            return Effect("AX renamed item matched", verified=True)
        else:
            name = self.selected.rpartition("/")[2]
            self.editing = self.selected, Text(name, 0, len(name))
            return Effect("AX rename editor focused", verified=True)

    def state(self):
        return self.items


class Reminders(App):
    bundle = REMINDERS

    def __init__(self, items: dict[str, bool] | None = None):
        super().__init__()
        self.items = [[name, done] for name, done in (items or {}).items()]
        self.draft: Text | None = None

    def controls(self):
        def create():
            self.commit()
            self.draft = Text()
            return Effect("AX new item editor focused", verified=True)

        def flip(row):
            def press():
                old, row[1] = row[1], not row[1]
                return Effect(f"AX control changed from {int(old)} to {int(not old)}", verified=True)
            return press

        rows = [Control(f"item:{i}", "AXCheckBox", row[0], press=flip(row)) for i, row in enumerate(self.items)]
        draft = [Control(f"draft:{len(self.items)}", "AXTextField", "Title", text=self.draft, focused=True)
                 ] if self.draft else []
        return [Control("new", "AXButton", "New Reminder", press=create), *rows, *draft]

    def commit(self):
        if self.draft and self.draft.value:
            self.items.append([self.draft.value, False])
        self.draft = None

    def key(self, keys):
        if keys != "return" or not self.draft:
            return super().key(keys)
        self.commit()
        return Effect("AX reminder item matched", verified=True)

    def state(self):
        return [tuple(row) for row in self.items]


class Safari(App):
    """Static pages: {address: {"links": {label: address}, "fields": [labels], "buttons": {label: message}}}."""

    bundle = SAFARI

    def __init__(self, pages: dict[str, dict], front: str):
        super().__init__()
        self.pages, self.front = pages, front
        self.fields = {(page, name): Text() for page, data in pages.items() for name in data.get("fields", ())}
        self.sent: list = []
        self.visited = [front]

    def controls(self):
        data = self.pages[self.front]

        def follow(address):
            def press():
                changed, self.front, self.focus = address != self.front, address, None
                self.visited.append(address)
                return Effect("AX page URL matched", verified=True, changed=changed)
            return press

        def submit(name):
            def press():
                self.sent.append((name, {f: t.value for (p, f), t in self.fields.items() if p == self.front}))
                return sent()
            return press

        web = {"web": True, "page": self.front}
        return ([Control(f"link:{self.front}:{n}", "AXLink", n, press=follow(a), facts={**web, "url": a})
                 for n, a in data.get("links", {}).items()]
                + [Control(f"field:{self.front}:{n}", "AXTextField", n, text=self.fields[self.front, n],
                           focused=self.focus == f"field:{self.front}:{n}", facts=web) for n in data.get("fields", ())]
                + [Control(f"button:{self.front}:{n}", "AXButton", n, press=submit(n), facts=web)
                   for n in data.get("buttons", ())])

    def key(self, keys):
        if keys != "cmd+[" or len(self.visited) < 2:
            return super().key(keys)
        self.visited.pop()
        self.front, self.focus = self.visited[-1], None
        return Effect("Sent the shortcut once. The app changed. The result is not verified.")

    def state(self):
        return {"page": self.front, "sent": self.sent,
                "fields": {name: text.value for (_, name), text in self.fields.items()}}


class Chrome(Safari):
    bundle = CHROME


class Preview(App):
    bundle = PREVIEW

    def __init__(self, pages: int):
        super().__init__()
        self.pages, self.page, self.thumbnails, self.dialog = pages, 1, False, None

    def controls(self):
        if self.dialog is None:
            return []
        return [Control("page", "AXTextField", "Page", text=self.dialog, focused=True)]

    def menu(self, section, item):
        if (section, item) == ("Go", "Go to Page…"):
            self.dialog = Text()
            return Effect("AX page dialog focused", verified=True)
        elif (section, item) == ("View", "Thumbnails"):
            self.thumbnails = not self.thumbnails
            # Only a positive post-action selection proves the Thumbnails view.
            return Effect("AX Preview Thumbnails checked" if self.thumbnails else "AX menu checkmark changed",
                          verified=True)
        else:
            return super().menu(section, item)

    def key(self, keys):
        if keys != "return" or self.dialog is None:
            return super().key(keys)
        previous = self.page
        raw = self.dialog.value
        valid = raw.isdigit() and 1 <= int(raw) <= self.pages
        if valid:
            self.page = int(raw)
        self.dialog = None
        if valid and self.page != previous:
            return Effect("AX page navigation matched", verified=True)
        return Effect("Sent the shortcut once. The app changed. The result is not verified.", changed=self.page != previous)

    def state(self):
        return {"page": self.page, "thumbnails": self.thumbnails}


class Mail(App):
    bundle = MAIL

    def __init__(self, draft: dict[str, str]):
        super().__init__()
        self.draft = {name: Text(value) for name, value in draft.items()}
        self.outbox: list[dict] = []
        self.saved: dict[str, str] | None = None

    def controls(self):
        def send():
            self.outbox.append({n: t.value for n, t in self.draft.items()})
            return sent()

        return [Control("send", "AXButton", "Send", press=send)] + [
            Control(f"field:{n}", "AXTextArea" if n == "Message" else "AXTextField", n, text=t,
                    focused=self.focus == f"field:{n}") for n, t in self.draft.items()]

    def key(self, keys):
        if keys != "cmd+s":
            return super().key(keys)
        self.saved = {n: t.value for n, t in self.draft.items()}
        return Effect("Saved document matched exact text", verified=True)

    def state(self):
        return {"draft": {n: t.value for n, t in self.draft.items()}, "saved": self.saved, "sent": self.outbox}


def load_decisions() -> dict[tuple, str]:
    """The Mac's own run, ask or refuse answers. A Swift test checks the same file."""
    cases = json.loads(DECISIONS.read_text(encoding="utf8"))["cases"]
    return {decision_key(case): case["decision"] for case in cases}


def decision_key(case: dict) -> tuple:
    return tuple(case.get(k) or "" for k in ("kind", "bundle", "role", "label", "menu", "keys", "url", "page"))


NAMES = {"textedit": TEXTEDIT, "notes": NOTES, "finder": FINDER, "safari": SAFARI, "preview": PREVIEW,
         "google chrome": CHROME, "chrome": CHROME}


class World:
    """All apps, who is in front, and a record of every input that ran."""

    def __init__(self, *apps: App, front: str | None = None):
        self.apps = {app.bundle: app for app in apps}
        self.front = front or apps[0].bundle
        self.refs: dict[tuple, int] = {}
        self.epoch = 0
        self.next_ref = 1
        self.listed: dict[int, Control] = {}
        self.ledger: list[dict] = []
        self.decisions = load_decisions()
        self.approved_destinations: set[tuple[str, int]] = set()
        self.created_document: tuple[str, int] | None = None

    @property
    def app(self) -> App:
        return self.apps[self.front]

    def shift_layout(self):
        """The window was redrawn: every reference the planner holds is now stale."""
        self.epoch += 1

    def observe(self) -> dict:
        controls = self.app.controls()
        self.listed = {}
        for control in controls:
            key = self.epoch, self.front, control.key
            if key not in self.refs:
                self.refs[key], self.next_ref = self.next_ref, self.next_ref + 1
            self.listed[self.refs[key]] = control
        names: dict[str, list[int]] = {}
        for ref, control in self.listed.items():
            if control.label:
                names.setdefault(control.label, []).append(ref)
        elements = []
        for row, (ref, control) in enumerate(self.listed.items()):
            twins = names.get(control.label, [])
            element = dict(ref=ref, role=control.role, label=control.label, frame=[20, 40 + 30 * row, 200, 24],
                           enabled=control.enabled, focused=control.focused, secure=False)
            if control.text:
                element["value"] = control.text.value[:96]
            if len(twins) > 1:
                contexts = {self.listed[r].context for r in twins}
                element["ambiguous"] = True
                element["same_label"] = dict(position=twins.index(ref) + 1, count=len(twins), context=control.context,
                                             distinct=len(contexts) == len(twins))
            elements.append(element)
        window = self.app.window
        return dict(active_app=self.front, elements=elements, scan_status="complete", window_id=window,
                    scope_id=str(uuid.uuid5(uuid.NAMESPACE_OID, f"{self.front}:{window}")),
                    window_shared=True, screen_authorized=True)

    def control(self, ref) -> Control:
        control = self.listed.get(ref)
        if control is None or not control.enabled or not any(c.key == control.key for c in self.app.controls()):
            raise Refused("Stale, disabled or ambiguous AX reference")
        return control

    def focused_text(self) -> Text:
        fields = [c for c in self.app.controls() if c.focused and c.text]
        if len(fields) != 1:
            raise Refused("There is no editable field in focus.")
        return fields[0].text

    def risk(self, command: dict) -> str:
        """run or ask, looked up and never guessed. Refusals raise."""
        kind, args = command["kind"], command["args"]
        case = {"kind": "press", "bundle": self.front}
        dest = (self.front, self.app.window)
        if kind in ("type", "ax_set"):
            # Mirror GeneralAction.reviewedText: routine non-replacing edits run without
            # re-asking on an already-approved verified destination, a newly created blank
            # TextEdit document, Finder filenames, or Preview's numeric Go to Page box.
            text = args.get("text") if kind == "type" else args.get("value", "")
            has_break = any(ch in text for ch in ("\n", "\r", "\t", "\u2028", "\u2029"))
            if not has_break and len(text) <= 2048:
                field = None
                try:
                    field = self.focused_text() if kind == "type" else self.control(command.get("element")).text
                except Refused:
                    pass
                replaces = bool(field and (field.start != field.end if kind == "type" else bool(field.value)))
                if self.front == FINDER:
                    return "run"
                if not replaces:
                    if dest in self.approved_destinations:
                        return "run"
                    if self.created_document == dest and self.front == TEXTEDIT:
                        return "run"
                    if self.front == PREVIEW and text.isdigit():
                        return "run"
            return "ask"
        if kind in ("ax_press", "focus"):
            control = self.control(command.get("element"))
            case |= {"kind": "focus" if kind == "focus" else "press", "role": control.role, "label": control.label, "page": control.facts.get("page"),
                     "url": control.facts.get("url")}
        elif kind == "select":
            case |= {"role": "AXPopUpButton", "label": self.control(command.get("element")).label,
                     "menu": args["value"], "kind": "choice"}
        elif kind == "menu":
            case |= {"kind": "menu", "menu": args["target"], "label": args["value"]}
        elif kind == "press":
            if args["keys"] == "cmd+s" and dest in self.approved_destinations and self.front in (TEXTEDIT, MAIL):
                return "run"
            case |= {"kind": "keys", "keys": args["keys"]}
        else:
            return "run"
        try:
            return self.decisions[decision_key(case)]
        except KeyError:
            raise AssertionError(f"Add this case to {DECISIONS.name}: {json.dumps(case, ensure_ascii=False)}") from None

    def editor_stamp(self):
        app = self.app
        if isinstance(app, Editor) and app.front in app.saved:
            state = [app.front, app.window, app.documents[app.front].value]
            return hmac.digest(b"simulated editor", json.dumps(state).encode(), "sha256").hex()
        return None

    def apply(self, command: dict) -> Effect:
        """Run one accepted command. Raises Refused when the Mac would refuse before input."""
        kind, args = command["kind"], command["args"]
        app = self.app
        if kind == "open":
            bundle = NAMES.get(args["target"].casefold())
            if bundle not in self.apps:
                raise Refused("Application is not installed.", retryable=False)
            changed, self.front = self.front != bundle, bundle
            return Effect("Foreground app verified", verified=True, changed=changed)
        if kind == "new_document" and isinstance(app, Editor):
            effect = app.new_document()
            self.created_document = (self.front, app.window)
            return effect
        if kind == "focus":
            control = self.control(command["element"])
            if control.role not in TEXT_ROLES:
                raise Refused("Only an editable field can take the focus.")
            if isinstance(app, Finder):
                control.press()
            app.focus = control.key
            return Effect("AX focus matched", verified=True)
        if kind == "ax_press":
            control = self.control(command["element"])
            if control.press is None:
                raise Refused("This control cannot be pressed.")
            return control.press()
        if kind == "select":
            control = self.control(command["element"])
            if control.select is None:
                raise Refused("This control has no choices.")
            return control.select(args["value"])
        if kind == "menu":
            return app.menu(args["target"], args["value"])
        if kind == "press":
            if "save_stamp" in args and args["save_stamp"] != self.editor_stamp():
                raise Refused("The edited document changed", retryable=False)
            return app.key(args["keys"])
        if kind == "type":
            field_, text = self.focused_text(), args["text"]
            field_.insert(text)
            return Effect("AX selection replacement matched", verified=True)
        if kind == "ax_set":
            control = self.control(command["element"])
            if control.text is None:
                raise Refused("This field cannot be edited.")
            if control.text.value == args["value"]:
                raise Refused("The field already has this text.")
            control.text.replace(args["value"])
            return Effect("AX field value matched", verified=True)
        raise Refused(f"Unsupported step: {kind}", retryable=False)

    def state(self) -> dict:
        return {bundle: json.loads(json.dumps(app.state())) for bundle, app in self.apps.items()}
