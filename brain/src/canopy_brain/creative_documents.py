"""Disposable Inkscape → Blender → Inkscape workflow for synthetic scenes."""

from __future__ import annotations

from dataclasses import dataclass
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from xml.etree import ElementTree as ET

from .creative import BLENDER
from .editable_export import Scene, Shape, from_rgb
from .workflows import WorkflowRunReport, WorkflowRunner, WorkflowSpec, WorkflowStep


INKSCAPE = Path("/Applications/Inkscape.app/Contents/MacOS/inkscape")
EXPORT = WorkflowSpec(
    "creative.editable", "Edit screenshot objects",
    "Round-trip shapes through Inkscape and Blender, then verify the final SVG.",
    ("creative", "local"),
    tuple(WorkflowStep(stage, stage.capitalize(), f"creative.{stage}", {"app": app}, max_retries=0)
          for stage, app in (("vectorize", "Inkscape"), ("create", "Blender"), ("edit", "Blender"),
                             ("reopen", "Blender"), ("export", "Inkscape"))),
)


@dataclass(frozen=True)
class Export:
    report: WorkflowRunReport
    svg: bytes | None = None
    blend: bytes | None = None


def _meshes(scene: Scene) -> dict:
    """Pixel geometry in the XY plane, ordered back to front by Z. Blender uses linear RGB."""
    meshes = {}
    for layer, obj in enumerate(scene.objects):
        x, y, w, h = obj.x, obj.y, obj.width, obj.height
        if obj.kind == "rect":
            points = [(x, y), (x, y + h), (x + w, y + h), (x + w, y)]
        else:
            angles = (math.tau * i / 64 for i in range(64))
            points = [(x + w * (1 + math.cos(a)) / 2, y + h * (1 - math.sin(a)) / 2)
                      for a in angles]
        srgb = (c / 255 for c in bytes.fromhex(obj.fill[1:]))
        meshes[obj.id] = {
            "vertices": [[px, -py, layer] for px, py in points],
            "color": [c / 12.92 if c <= .04045 else ((c + .055) / 1.055)**2.4 for c in srgb] + [1],
        }
    return meshes


def _from_meshes(width: int, height: int, observed: dict) -> Scene:
    """Reconstruct SVG primitives from verified Blender vertices and linear colors."""
    objects = []
    for name, mesh in sorted(observed.items(), key=lambda item: item[1]["vertices"][0][2]):
        xs, ys, _ = zip(*mesh["vertices"])
        left, top = round(min(xs)), -round(max(ys))
        w, h = round(max(xs)) - left, -round(min(ys)) - top
        kind = "rect" if len(xs) == 4 else "ellipse"
        srgb = (12.92 * c if c <= .0031308 else 1.055 * c**(1 / 2.4) - .055 for c in mesh["color"][:3])
        fill = "#" + bytes(round(c * 255) for c in srgb).hex()
        objects.append(Shape(name, kind, left, top, w, h, fill))
    return Scene(width, height, tuple(objects))


def _matches(actual, expected) -> bool:
    if isinstance(expected, dict):
        return (isinstance(actual, dict) and actual.keys() == expected.keys()
                and all(_matches(actual[k], v) for k, v in expected.items()))
    if isinstance(expected, list):
        return (isinstance(actual, list) and len(actual) == len(expected)
                and all(_matches(a, b) for a, b in zip(actual, expected)))
    return type(actual) in (int, float) and math.isclose(actual, expected, abs_tol=1e-7, rel_tol=1e-7)


def _read(path: Path) -> bytes:
    if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= 16_000_000:
        raise ValueError("Missing or oversized document")
    return path.read_bytes()


def _read_svg(data: bytes) -> Scene:
    """Read only the plain SVG subset emitted by this workflow, never arbitrary files."""
    root = ET.fromstring(data)
    ns = "{http://www.w3.org/2000/svg}"
    width, height = int(root.attrib["width"]), int(root.attrib["height"])
    if (root.tag != ns + "svg" or root.get("viewBox") != f"0 0 {width} {height}"
            or root.attrib.keys() - {"width", "height", "viewBox", "id", "version"}):
        raise ValueError("Unexpected SVG canvas")
    objects = []
    for node in root:
        if node.tag == ns + "defs" and not len(node) and not node.attrib.keys() - {"id"}:
            continue
        kind = node.tag.removeprefix(ns)
        if len(node) or node.tag != ns + kind or not {"id", "fill"} <= node.attrib.keys():
            raise ValueError("Expected a named, filled SVG primitive")
        if kind == "rect":
            keys = ("x", "y", "width", "height")
        elif kind == "ellipse":
            keys = ("cx", "cy", "rx", "ry")
        else:
            raise ValueError("Unexpected SVG element")
        if node.attrib.keys() != {"id", "fill", *keys}:
            raise ValueError("Unexpected SVG attributes")
        coords = [float(node.attrib[k]) for k in keys]
        if kind == "ellipse":
            cx, cy, rx, ry = coords
            coords = [cx - rx, cy - ry, rx * 2, ry * 2]
        if not all(v.is_integer() for v in coords):
            raise ValueError("Subpixel geometry")
        objects.append(Shape(node.attrib["id"], kind, *map(int, coords), node.attrib["fill"]))
    return Scene(width, height, tuple(objects))


class _Documents:
    def __init__(self, root, inkscape, blender, source, edited, target):
        self.root, self.inkscape, self.blender = root, inkscape, blender
        self.source, self.edited, self.target = source, edited, target
        self.index = 0
        self.svg = self.blend = None
        self.original = self.reopened = None

    def _run(self, args, payload=None):
        home = str(self.root)
        env = {key: home for key in ("HOME", "CFFIXED_USER_HOME", "TMPDIR", "BLENDER_USER_RESOURCES",
                                     "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "INKSCAPE_PROFILE_DIR")}
        env["PATH"] = "/usr/bin:/bin"
        result = subprocess.run(
            args, cwd=self.root, env=env, input=json.dumps(payload).encode() if payload else b"",
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=90, check=True,
        )
        return result.stdout.splitlines()

    def _vector(self, scene: Scene, stage: str) -> tuple[Scene, bytes]:
        src = self.root / f"{stage}-input.svg"
        out = self.root / f"{stage}.svg"
        with src.open("xb") as file:
            file.write(scene.svg())
        self._run([str(self.inkscape), "--export-plain-svg", f"--export-filename={out}", str(src)])
        data = _read(out)
        observed = _read_svg(data)
        if observed != scene:
            raise ValueError("Saved SVG mismatch")
        lines = self._run([str(self.inkscape), "--query-all", str(out)])
        bounds = []
        for line in lines:
            name, *box = line.decode().split(",")
            if name.startswith("shape-"):
                bounds.append((name, *map(float, box)))
        if (sorted(bounds) != sorted((s.id, s.x, s.y, s.width, s.height) for s in scene.objects)
                or _read(out) != data):
            raise ValueError("Reopened SVG mismatch")
        return observed, data

    def _native(self, stage: str) -> bytes:
        original = _meshes(self.original)
        edited = _meshes(self.edited)
        payload = {"create": original, "edit": {self.target: edited[self.target]}, "reopen": None}[stage]
        source = self.root / ("create.blend" if stage == "edit" else "edit.blend")
        if stage != "create" and _read(source) != self.blend:
            raise ValueError("Stale Blender input")
        lines = self._run([
            str(self.blender), "--background", "--factory-startup", "--offline-mode", "--disable-autoexec",
            "-noaudio", "--threads", "1", "--python-exit-code", "1",
            "--python", str(Path(__file__).with_name("_blender_objects.py")), "--", stage,
        ], payload)
        (line,) = [line for line in lines if line.startswith(b"OBJECTS ")]
        observation = json.loads(line[8:])
        before = observation["before"]
        if stage == "create":
            if before is not None:
                raise ValueError("Unexpected starting document")
        elif not _matches(before, original if stage == "edit" else edited) or _read(source) != self.blend:
            raise ValueError("Reopened Blender document mismatch")
        if not _matches(observation["after"], original if stage == "create" else edited):
            raise ValueError("Edited Blender scene mismatch")
        if stage == "reopen":
            self.reopened = _from_meshes(self.original.width, self.original.height, observation["after"])
            if self.reopened != self.edited:
                raise ValueError("Reconstructed scene mismatch")
        return _read(source if stage == "reopen" else self.root / f"{stage}.blend")

    def execute(self, step: WorkflowStep) -> tuple[bool, str]:
        if self.index >= len(EXPORT.steps) or step != EXPORT.steps[self.index]:
            return False, "Unexpected document step"
        stage = step.step_id
        try:
            if stage == "vectorize":
                self.original, data = self._vector(self.source, stage)
            elif stage == "export":
                self.svg = data = self._vector(self.reopened, stage)[1]
            else:
                self.blend = data = self._native(stage)
        except subprocess.TimeoutExpired:
            return False, "Application timed out, outcome unknown"
        except subprocess.CalledProcessError as exc:
            return False, f"Application exited with status {exc.returncode}"
        except (ValueError, KeyError, TypeError, OSError, ET.ParseError, OverflowError):
            return False, "Invalid document or readback"
        self.index += 1
        return True, f"{len(self.source.objects)} objects verified, sha256={sha256(data).hexdigest()}"


def run_editable_export(scene: Scene, revision: str, object_id: str, *,
                        inkscape: Path = INKSCAPE, blender: Path = BLENDER, **changes) -> Export:
    """Use trusted local executables only. Return both documents in memory after verification."""
    edited = scene.edit(revision, object_id, **changes)
    if edited == scene:
        raise ValueError("Expected a change")
    for app in (inkscape, blender):
        if sys.platform != "darwin" or not app.is_absolute() or not app.is_file() or not os.access(app, os.X_OK):
            raise RuntimeError("Requires local macOS Inkscape and Blender executables")
    with tempfile.TemporaryDirectory(prefix="canopy-objects-", dir="/private/tmp") as directory:
        documents = _Documents(Path(directory), inkscape, blender, scene, edited, object_id)
        report = WorkflowRunner(documents.execute).run(EXPORT, dry_run=False)
        return Export(report, documents.svg, documents.blend) if report.succeeded else Export(report)


def synthetic_scene() -> Scene:
    """Construct a screenshot in memory, then discard everything except RGB pixels."""
    pixels = bytearray()
    for y in range(120):
        for x in range(180):
            if (8 <= x < 40 and 8 <= y < 56) or (16 <= x < 72 and 84 <= y < 104):
                pixels.extend((24, 128, 112))
            elif (x + .5 - 116)**2 + (y + .5 - 44)**2 <= 28**2:
                pixels.extend((244, 128, 48))
            else:
                pixels.extend((255, 255, 255))
    return from_rgb(180, 120, bytes(pixels))


if __name__ == "__main__":
    scene = synthetic_scene()
    try:
        result = run_editable_export(scene, scene.revision, scene.objects[-1].id,
                                     dx=72, dy=-4, width=76, fill="#6030bc")
    except RuntimeError as error:
        sys.exit(f"Blocked: {error}")
    for record in result.report.records:
        print(record.step_id, record.status, record.message)
    sys.exit(0 if result.report.succeeded else 1)
