"""Bounded RGB screenshot to editable objects. No capture or user document paths."""

from __future__ import annotations

from dataclasses import dataclass, replace
from hashlib import sha256
import re
from xml.etree import ElementTree as ET


def _dimensions(width: int, height: int) -> None:
    if any(type(n) is not int or not 1 <= n <= 4096 for n in (width, height)) or width * height > 4_000_000:
        raise ValueError("Unsupported raster size")


@dataclass(frozen=True)
class Shape:
    id: str
    kind: str
    x: int
    y: int
    width: int
    height: int
    fill: str

    def __post_init__(self):
        _dimensions(self.width, self.height)
        if (self.kind not in ("rect", "ellipse") or not re.fullmatch(r"shape-[1-9][0-9]?", self.id)
                or not re.fullmatch(r"#[0-9a-f]{6}", self.fill)
                or type(self.x) is not int or type(self.y) is not int):
            raise ValueError("Invalid shape")


@dataclass(frozen=True)
class Scene:
    width: int
    height: int
    objects: tuple[Shape, ...]

    def __post_init__(self):
        _dimensions(self.width, self.height)
        if (type(self.objects) is not tuple or not 1 <= len(self.objects) <= 64
                or len({obj.id for obj in self.objects}) != len(self.objects)):
            raise ValueError("Expected 1 to 64 distinct objects")
        for obj in self.objects:
            if (obj.x < 0 or obj.y < 0 or obj.x + obj.width > self.width
                    or obj.y + obj.height > self.height):
                raise ValueError("Shape outside canvas")

    def svg(self) -> bytes:
        """Standalone editable export, in screenshot pixels and original stacking order."""
        root = ET.Element("svg", xmlns="http://www.w3.org/2000/svg",
                          width=str(self.width), height=str(self.height),
                          viewBox=f"0 0 {self.width} {self.height}")
        for obj in self.objects:
            if obj.kind == "rect":
                attrs = dict(x=obj.x, y=obj.y, width=obj.width, height=obj.height)
            else:
                rx, ry = obj.width / 2, obj.height / 2
                attrs = dict(cx=obj.x + rx, cy=obj.y + ry, rx=rx, ry=ry)
            ET.SubElement(root, obj.kind, id=obj.id, fill=obj.fill,
                          **{key: str(value) for key, value in attrs.items()})
        return ET.tostring(root, encoding="utf-8")

    @property
    def revision(self) -> str:
        return sha256(self.svg()).hexdigest()

    def edit(self, revision: str, object_id: str, *, dx: int = 0, dy: int = 0,
             width: int | None = None, height: int | None = None, fill: str | None = None) -> Scene:
        if revision != self.revision:
            raise ValueError("Stale scene")
        if type(dx) is not int or type(dy) is not int:
            raise ValueError("Expected integer pixel offsets")
        items = list(self.objects)
        for index, obj in enumerate(items):
            if obj.id == object_id:
                items[index] = replace(obj, x=obj.x + dx, y=obj.y + dy,
                                       width=obj.width if width is None else width,
                                       height=obj.height if height is None else height,
                                       fill=obj.fill if fill is None else fill)
                return replace(self, objects=tuple(items))
        raise ValueError("Unknown shape")


def from_rgb(width: int, height: int, pixels: bytes) -> Scene:
    """Segment 4-connected opaque colors on white, rejecting inexact reconstructions."""
    _dimensions(width, height)
    if type(pixels) is not bytes or len(pixels) != width * height * 3:
        raise ValueError("Expected tightly packed RGB8")
    seen = bytearray(width * height)
    objects = []
    for seed in range(len(seen)):
        if seen[seed]:
            continue
        color = pixels[3 * seed:3 * seed + 3]
        if color == b"\xff\xff\xff":
            continue
        if len(objects) >= 64:
            raise ValueError("Too many objects")
        label = len(objects) + 1
        seen[seed] = label
        pending = [seed]
        left = right = seed % width
        top = bottom = seed // width
        area = 0
        while pending:
            pos = pending.pop()
            y, x = divmod(pos, width)
            left, right, bottom = min(left, x), max(right, x), max(bottom, y)
            area += 1
            for neighbor in (pos - width, pos + width, pos - 1 if x else -1,
                             pos + 1 if x + 1 < width else -1):
                if (0 <= neighbor < len(seen) and not seen[neighbor]
                        and pixels[3 * neighbor:3 * neighbor + 3] == color):
                    seen[neighbor] = label
                    pending.append(neighbor)
        w, h = right - left + 1, bottom - top + 1
        if min(w, h) < 2:
            raise ValueError("Unsupported detail")
        kind = "rect"
        if area != w * h:
            kind = "ellipse"
            # Pixel centers must fit the inscribed ellipse exactly, including its edge.
            remaining = area
            for y in range(h):
                for x in range(w):
                    if ((2*x + 1 - w)*h)**2 + ((2*y + 1 - h)*w)**2 <= (w*h)**2:
                        if seen[(top + y) * width + left + x] != label:
                            raise ValueError("Unsupported component")
                        remaining -= 1
            if remaining:
                raise ValueError("Unsupported component")
        objects.append(Shape(f"shape-{label}", kind, left, top, w, h, "#" + color.hex()))
    return Scene(width, height, tuple(objects))
