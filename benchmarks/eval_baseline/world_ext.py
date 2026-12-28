"""Extended simulated apps for the 40-task representative baseline.

Reuses `benchmarks/whole_tasks/world.py` without modifying it, adding:
- Window geometry state (`minimized`, `maximized`, `position`) on existing apps
- `CanvasStudio` supporting `canvas draw`, `handwriting`, `pan`, `zoom`, `resize`,
  and palette/shape buttons, with a deterministic minimal JPEG fixture frame.

Nothing here opens an app, captures a screen, uses credentials, or sends real input.
"""
from __future__ import annotations

import json
import sys
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
WHOLE_TASKS = ROOT / "benchmarks/whole_tasks"
if str(WHOLE_TASKS) not in sys.path:
    sys.path.insert(0, str(WHOLE_TASKS))

from world import (  # noqa: E402
    App,
    CHROME,
    Control,
    Editor,
    Effect,
    FINDER,
    MAIL,
    NOTES,
    PREVIEW,
    REMINDERS,
    Refused,
    SAFARI,
    SETTINGS,
    TEXTEDIT,
    World,
    sent,
)

# Minimal valid 1x1 JPEG bytes (SOI + APP0 + DQT + SOF0 + DHT + SOS + EOI).
# Used only to satisfy the brain's frame presence check in offline canvas simulation.
FIXTURE_JPEG = (
    b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00"
    b"\xff\xdb\x00C\x00\x08\x06\x06\x07\x06\x05\x08\x07\x07\x07\t\t\x08\n\x0c"
    b"\x14\r\x0c\x0b\x0b\x0c\x19\x12\x13\x0f\x14\x1d\x1a\x1f\x1e\x1d\x1a\x1c"
    b"\x1c $.' \",#\x1c\x1c(7),01444\x1f'9=82<.342\xff\xc0\x00\x0b\x08\x00\x01"
    b"\x00\x01\x01\x01\x11\x00\xff\xc4\x00\x1f\x00\x00\x01\x05\x01\x01\x01\x01"
    b"\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x01\x02\x03\x04\x05\x06\x07\x08"
    b"\t\n\x0b\xff\xda\x00\x08\x01\x01\x00\x00?\x00\xfb\xd3\xff\xd9"
)

CANVAS_BOUNDS = [0, 0, 900, 640]


@dataclass
class WindowState:
    minimized: bool = False
    maximized: bool = False
    position: str = "default"


class CanvasStudio(App):
    """Simulated creative canvas app (Freeform/Chrome studio equivalent)."""

    bundle = CHROME
    window = 51

    def __init__(self, *, require_image: bool = True, provide_image: bool = True,
                 buttons: tuple[str, ...] = ("Red", "Green", "Blue", "Circle", "Square")):
        super().__init__()
        self.require_image = require_image
        self.provide_image = provide_image
        self.buttons = buttons
        self.ink = "black"
        self.shapes: list[str] = []
        self.strokes: list[dict[str, Any]] = []
        self.handwriting: list[dict[str, Any]] = []
        self.pan_offset: list[int] = [0, 0]
        self.zoom_delta: int = 0
        self.resized_region: list[int] | None = None
        self.marquees: list[list[int]] = []

    def controls(self) -> list[Control]:
        def press_button(label: str):
            def _press() -> Effect:
                low = label.lower()
                if low in ("red", "green", "blue"):
                    self.ink = low
                elif low in ("circle", "square"):
                    self.shapes.append(f"{self.ink} {low}")
                return sent(True)
            return _press

        btns = [
            Control(f"btn:{label}", "AXButton", label, press=press_button(label),
                    facts={"web": True, "page": "https://studio.test/"})
            for label in self.buttons
        ]
        canvas_group = Control("canvas:main", "AXGroup", "Studio Canvas")
        return [canvas_group, *btns]

    def apply_canvas(self, args: dict[str, Any]) -> Effect:
        op = args.get("canvas_op")
        if op == "draw":
            pts = args.get("points", "")
            self.strokes.append({"ink": self.ink, "points": pts, "mod": args.get("modifiers")})
            return Effect("Canvas stroke dispatched. Read back image to confirm.", verified=False, changed=True)
        if op == "handwriting":
            self.handwriting.append({
                "ink": self.ink,
                "box": [args.get("x"), args.get("y"), args.get("dx"), args.get("dy")],
                "text": args.get("value", ""),
            })
            return Effect("Canvas handwriting dispatched. Read back image to confirm.", verified=False, changed=True)
        if op == "pan":
            self.pan_offset[0] += int(args.get("dx", 0)) - int(args.get("x", 0))
            self.pan_offset[1] += int(args.get("dy", 0)) - int(args.get("y", 0))
            return Effect("Canvas pan dispatched.", verified=False, changed=True)
        if op == "zoom":
            self.zoom_delta += int(args.get("dy", 0))
            return Effect("Canvas zoom dispatched.", verified=False, changed=True)
        if op == "resize":
            self.resized_region = [int(args.get("x", 0)), int(args.get("y", 0)),
                                   int(args.get("dx", 0)), int(args.get("dy", 0))]
            return Effect("Canvas resize dispatched.", verified=False, changed=True)
        if op == "marquee":
            self.marquees.append([int(args.get("x", 0)), int(args.get("y", 0)),
                                  int(args.get("dx", 0)), int(args.get("dy", 0))])
            return Effect("Canvas marquee dispatched.", verified=False, changed=True)
        raise Refused(f"Unsupported canvas op: {op}", retryable=False)

    def state(self) -> dict[str, Any]:
        return {
            "ink": self.ink,
            "shapes": list(self.shapes),
            "strokes": list(self.strokes),
            "handwriting": list(self.handwriting),
            "pan_offset": list(self.pan_offset),
            "zoom_delta": self.zoom_delta,
            "resized_region": list(self.resized_region) if self.resized_region is not None else None,
            "marquees": list(self.marquees),
        }


class BaselineWorld(World):
    """Extends `World` with window geometry tracking and canvas execution."""

    def __init__(self, *apps: App, front: str | None = None):
        super().__init__(*apps, front=front)
        self.windows: dict[str, WindowState] = {app.bundle: WindowState() for app in apps}
        self.capture_gen = 0
        self.last_frame: bytes | None = None

    def observe(self) -> dict:
        data = super().observe()
        app = self.app
        if isinstance(app, CanvasStudio) and app.provide_image:
            self.capture_gen += 1
            self.last_frame = FIXTURE_JPEG
            data.update(
                capture_generation=self.capture_gen,
                display_id=1,
                display_scale=1.0,
                window_bounds=CANVAS_BOUNDS,
                media_requirement="image_required" if app.require_image else "optional",
            )
        elif isinstance(app, CanvasStudio) and not app.provide_image:
            self.last_frame = None
            data.update(media_requirement="unavailable")
        return data

    def risk(self, command: dict) -> str:
        kind = command["kind"]
        if kind in ("minimize", "maximize", "move_window"):
            return "run"
        if kind == "canvas":
            op = command["args"].get("canvas_op")
            if op in ("draw", "handwriting", "resize"):
                return "ask"
            return "run"
        if kind == "ax_press" and isinstance(self.app, CanvasStudio):
            # Mirror ActionRisk.drivePress: browser studio buttons always ask.
            return "ask"
        return super().risk(command)

    def _resolve_target_bundle(self, name: str | None) -> str:
        if not name:
            return self.front
        low = name.strip().casefold()
        mapping = {
            "textedit": TEXTEDIT,
            "notes": NOTES,
            "finder": FINDER,
            "reminders": REMINDERS,
            "system settings": SETTINGS,
            "settings": SETTINGS,
            "safari": SAFARI,
            "preview": PREVIEW,
            "mail": MAIL,
            "google chrome": CHROME,
            "chrome": CHROME,
        }
        bundle = mapping.get(low, name)
        if bundle not in self.apps:
            raise Refused("Application is not installed.", retryable=False)
        return bundle

    def apply(self, command: dict) -> Effect:
        kind, args = command["kind"], command["args"]
        if kind == "minimize":
            bundle = self._resolve_target_bundle(args.get("target"))
            self.windows[bundle].minimized = True
            self.windows[bundle].maximized = False
            return Effect("AX minimized state matched", verified=True)
        if kind == "maximize":
            bundle = self._resolve_target_bundle(args.get("target"))
            self.windows[bundle].maximized = True
            self.windows[bundle].minimized = False
            return Effect("AX position and size matched", verified=True)
        if kind == "move_window":
            bundle = self._resolve_target_bundle(args.get("app"))
            pos = str(args.get("position") or "").strip().lower()
            self.windows[bundle].position = pos
            self.windows[bundle].minimized = False
            return Effect("AX position and size matched", verified=True)
        if kind == "canvas":
            if not isinstance(self.app, CanvasStudio):
                raise Refused("No active canvas surface.", retryable=False)
            if not self.app.provide_image or self.last_frame is None:
                raise Refused("A matched image of the current window is required.", retryable=False)
            return self.app.apply_canvas(args)
        return super().apply(command)

    def state(self) -> dict:
        base = super().state()
        base["_windows"] = {
            bundle: {
                "minimized": ws.minimized,
                "maximized": ws.maximized,
                "position": ws.position,
            }
            for bundle, ws in self.windows.items()
        }
        return base
