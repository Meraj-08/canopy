#!/usr/bin/env python3
"""Reopen a Canopy poster against an independent plan. Never run the JSX.

With --psd it also reads a saved layered document, and with --png and
--reference it compares a picture exported from it with the intended one.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import struct
import zlib


# A leading zero can turn a JSX integer into an octal literal.
DECIMAL = r"(?:0|[1-9][0-9]*)(?:\.[0-9]+)?"
CAPTION = re.compile(
    r'caption\(("(?:\\u[0-9A-F]{4})+"), ' + rf'({DECIMAL}), ({DECIMAL}), '
    r'("(?:\\u[0-9A-F]{4})+"), (0|-?[1-9][0-9]*)\);'
)

# Fixed instructions in Canopy's export format. Only the asset list and
# caption arguments vary. Reject extra statements even after the last layer.
TEMPLATE = '''#target photoshop
(function () {
var names = @assets;
var files = [];
for (var n = 0; n < names.length; n++) {
var art = new File(new File($.fileName).parent.fsName + "/" + names[n] + ".png");
if (!art.exists) throw new Error("Keep all PNG files beside Create Poster.jsx.");
files.push(art);
}
var doc = app.documents.add(UnitValue(1200, "px"), UnitValue(1800, "px"), 72,
"Canopy Poster", NewDocumentMode.RGB, DocumentFill.TRANSPARENT);
for (var n = 0; n < files.length; n++) {
var place = new ActionDescriptor();
place.putPath(charIDToTypeID("null"), files[n]);
executeAction(charIDToTypeID("Plc "), place, DialogModes.NO);
doc.activeLayer.name = names[n];
}
function caption(label, y, size, face, spacing) {
var layer = doc.artLayers.add();
layer.kind = LayerKind.TEXT;
layer.name = label;
var text = layer.textItem;
text.contents = label;
text.justification = Justification.CENTER;
text.position = [UnitValue(600, "px"), UnitValue(y, "px")];
text.size = UnitValue(size, "pt");
text.tracking = spacing;
try { text.font = face; } catch (e) { text.fauxBold = true; }
var ink = new SolidColor();
ink.rgb.hexValue = "FFF2CB";
text.color = ink;
}
@captions
}());'''


def verify(folder, plan):
    rasters = plan["rasters"]
    names = [item["name"] for item in rasters]
    if names not in (["Artwork"], ["Artwork", "Subject"], ["Artwork", "Lighting"],
                     ["Artwork", "Subject", "Lighting"]):
        raise ValueError("Unexpected raster layer order")
    expected_files = {name + ".png" for name in names}
    if {file.name for file in folder.glob("*.png")} != expected_files:
        raise ValueError("Missing or extra PNG layer")
    for item in rasters:
        path = folder / (item["name"] + ".png")
        with path.open("rb") as image:
            header = image.read(24)
            if (header[:16] != b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR"
                    or struct.unpack(">II", header[16:]) != (1200, 1800)):
                raise ValueError("Incorrect PNG format or size")
            image.seek(0)
            if hashlib.file_digest(image, "sha256").hexdigest() != item["sha256"]:
                raise ValueError("Raster differs from the saved artwork")

    captions = plan["captions"]
    if len(captions) not in (3, 4):
        raise ValueError("Expected three or four type layers")
    source = (folder / "Create Poster.jsx").read_text(encoding="utf-8")
    # read_text normalizes CRLF and CR. Other Unicode boundaries are data.
    actual = [line.strip(" \t") for line in source.removesuffix("\n").split("\n")]
    template = TEMPLATE.replace("@assets", json.dumps(names)).replace(
        "@captions", "\n".join(["@caption"] * len(captions)))
    previous = 0
    rows = iter(captions)
    for line, expected in zip(actual, template.split("\n"), strict=True):
        if expected != "@caption":
            if line != expected:
                raise ValueError("Changed document, layer order or type instructions")
            continue
        match = CAPTION.fullmatch(line)
        if not match:
            raise ValueError("Invalid type layer")
        label, y, size, face, tracking = match.groups()
        row = next(rows)
        if (json.loads(label) != row["text"] or json.loads(face) != row["font"]
                or int(tracking) != row["tracking"]):
            raise ValueError("Changed text, font or tracking")
        if not (previous < float(y) < 1800 and 0 < float(size) <= 235
                and math.isclose(float(y), row["baseline"], abs_tol=1e-6)
                and math.isclose(float(size), row["size"], abs_tol=1e-6)):
            raise ValueError("Changed baseline spacing or type size")
        previous = float(y)


class Reader:
    """Bounded big-endian reads. A short or oversized field is an error, never a guess."""

    def __init__(self, data):
        self.data, self.at = data, 0

    @property
    def left(self):
        return len(self.data) - self.at

    def take(self, size):
        if not 0 <= size <= self.left:
            raise ValueError("Damaged Photoshop document")
        self.at += size
        return self.data[self.at - size:self.at]

    def unpack(self, form):
        values = struct.unpack(">" + form, self.take(struct.calcsize(">" + form)))
        return values[0] if len(values) == 1 else values

    def block(self):
        return Reader(self.take(self.unpack("I")))

    def text(self):
        return self.take(self.unpack("I") * 2).decode("utf-16-be").rstrip("\0")

    def key(self):
        return self.take(self.unpack("I") or 4)


def descriptor(r, depth=0):
    r.text()
    r.key()
    return {r.key(): value(r, r.take(4), depth) for _ in range(r.unpack("I"))}


def value(r, kind, depth):
    if depth > 16:
        raise ValueError("Damaged Photoshop document")
    if kind in (b"Objc", b"GlbO"):
        return descriptor(r, depth + 1)
    if kind == b"VlLs":
        return [value(r, r.take(4), depth + 1) for _ in range(r.unpack("I"))]
    if kind == b"TEXT":
        return r.text()
    if kind in (b"tdta", b"alis"):
        return bytes(r.take(r.unpack("I")))
    if kind == b"enum":
        return r.key(), r.key()
    if kind == b"UntF":
        return r.unpack("4sd")[1]
    if kind in (b"type", b"GlbC"):
        return r.text(), r.key()
    simple = {b"doub": "d", b"long": "i", b"comp": "q", b"bool": "?"}
    if kind not in simple:
        raise ValueError("Unsupported data in a type layer")
    return r.unpack(simple[kind])


ENGINE = re.compile(rb"\s*(?:(<<|>>|\[|\])|/([^\s<>\[\]()/]+)|\(((?:\\.|[^\\)])*)\)|([^\s<>\[\]()/]+))", re.S)


def engine(data):
    """Photoshop's text engine data: nested << /Key value >> and [ ... ]."""
    stack, keys, at = [[]], [None], 0
    data = data.rstrip(b"\0 \t\r\n")

    def add(item):
        if isinstance(stack[-1], list):
            stack[-1].append(item)
        elif keys[-1] is None:
            raise ValueError("Damaged type settings")
        else:
            stack[-1][keys[-1]] = item
            keys[-1] = None

    while at < len(data):
        token = ENGINE.match(data, at)
        if not token:
            raise ValueError("Damaged type settings")
        at = token.end()
        mark, name, string, word = token.groups()
        if mark in (b"<<", b"["):
            if len(stack) > 32:
                raise ValueError("Damaged type settings")
            stack.append({} if mark == b"<<" else [])
            keys.append(None)
        elif mark:
            done = stack.pop()
            keys.pop()
            if not stack or isinstance(done, dict) != (mark == b">>"):
                raise ValueError("Damaged type settings")
            add(done)
        elif name is not None:
            if isinstance(stack[-1], dict) and keys[-1] is None:
                keys[-1] = name.decode("latin-1")
            else:
                add(name.decode("latin-1"))
        elif string is not None:
            raw = re.sub(rb"\\(.)", rb"\1", string, flags=re.S)
            add(raw[2:].decode("utf-16-be") if raw[:2] == b"\xfe\xff" else raw.decode("latin-1"))
        elif word in (b"true", b"false"):
            add(word == b"true")
        else:
            add(float(word))
    if len(stack) != 1 or len(stack[0]) != 1 or not isinstance(stack[0][0], dict):
        raise ValueError("Damaged type settings")
    return stack[0][0]


def type_layer(r):
    """What an editable type layer says, where it is anchored and how it is set."""
    if r.unpack("H") != 1:
        raise ValueError("Unsupported type layer")
    xx, xy, yx, yy, x, y = r.unpack("6d")
    if r.unpack("HI") != (50, 16):
        raise ValueError("Unsupported type layer")
    text = descriptor(r)
    settings = engine(text[b"EngineData"])
    body, shared = settings["EngineDict"], settings["ResourceDict"]
    normal = (shared.get("StyleSheetSet") or [{}])[0].get("StyleSheetData", {})
    styles = [normal | run["StyleSheet"].get("StyleSheetData", {}) for run in body["StyleRun"]["RunArray"]]
    paragraphs = [run["ParagraphSheet"].get("Properties", {}) for run in body["ParagraphRun"]["RunArray"]]
    if not styles or not paragraphs or abs(xy) > 1e-6 or abs(yx) > 1e-6 or abs(xx - yy) > 1e-6:
        raise ValueError("A type layer was rotated or stretched")
    return dict(text=text[b"Txt "], x=x, baseline=y,
                centered=all(p.get("Justification") == 2 for p in paragraphs),
                styles=[(shared["FontSet"][int(s["Font"])]["Name"], s["FontSize"] * yy, s.get("Tracking", 0.0))
                        for s in styles])


def read_psd(path):
    if path.stat().st_size > 1 << 30:
        raise ValueError("Photoshop document is too large to check")
    r = Reader(path.read_bytes())
    signature, version, _, _, height, width, depth, mode = r.unpack("4sH6sHIIHH")
    if (signature, version, depth, mode) != (b"8BPS", 1, 8, 3):
        raise ValueError("Expected an 8-bit RGB Photoshop document")
    r.block()
    resources, resolution = r.block(), None
    while resources.left:
        if resources.take(4) != b"8BIM":
            raise ValueError("Damaged Photoshop document")
        number, size = resources.unpack("HB")
        resources.take(size + (size + 1) % 2)
        size = resources.unpack("I")
        data = resources.take(size)
        resources.take(min(size % 2, resources.left))
        if number == 1005:
            resolution = struct.unpack(">I", data[:4])[0] / 65536, struct.unpack(">I", data[8:12])[0] / 65536
    info = r.block().block()
    layers = []
    for _ in range(abs(info.unpack("h"))):
        top, left, bottom, right, channels = info.unpack("iiiiH")
        info.take(channels * 6)
        signature, _, opacity, clipping, flags, _ = info.unpack("4s4sBBBB")
        if signature != b"8BIM":
            raise ValueError("Damaged Photoshop document")
        extra = info.block()
        extra.block()
        extra.block()
        size = extra.unpack("B")
        layer = dict(name=extra.take(size).decode("mac-roman"), box=(left, top, right, bottom), type=None,
                     group=False, plain=opacity == 255 and clipping == 0 and not flags & 2)
        extra.take(-(size + 1) % 4)
        while extra.left >= 12:
            signature, key = extra.unpack("4s4s")
            if signature not in (b"8BIM", b"8B64"):
                raise ValueError("Damaged Photoshop document")
            block = extra.block()
            # Some versions pad a block. Zeroes cannot start the next one.
            while extra.left and extra.data[extra.at] == 0:
                extra.take(1)
            if key == b"luni":
                layer["name"] = block.text()
            elif key == b"TySh":
                layer["type"] = type_layer(block)
            elif key in (b"lsct", b"lsdk"):
                layer["group"] = True
        layers.append(layer)
    return dict(size=(width, height), resolution=resolution, layers=layers)


def verify_psd(path, plan):
    """A saved document must still have every artwork layer and live, centered type above them."""
    document = read_psd(path)
    if document["size"] != (1200, 1800) or document["resolution"] != (72, 72):
        raise ValueError("Changed document size or resolution")
    layers = document["layers"]
    # A new transparent document starts with one empty layer, which may stay at the bottom.
    if layers and layers[0]["type"] is None and layers[0]["box"] == (0, 0, 0, 0):
        layers = layers[1:]
    rasters, captions = plan["rasters"], plan["captions"]
    if len(layers) != len(rasters) + len(captions):
        raise ValueError("Missing, merged or extra layer")
    if any(layer["group"] or not layer["plain"] for layer in layers):
        raise ValueError("A layer is hidden, clipped, faded or grouped")
    for layer, item in zip(layers, rasters):
        left, top, right, bottom = layer["box"]
        if layer["name"] != item["name"] or layer["type"] or left >= right or top >= bottom:
            raise ValueError("Changed artwork layer or order")
    for layer, row in zip(layers[len(rasters):], captions):
        live = layer["type"]
        if live is None:
            raise ValueError("Type is no longer editable")
        if live["text"] != row["text"]:
            raise ValueError("Changed text or type order")
        if not live["centered"] or abs(live["x"] - 600) > 1 or abs(live["baseline"] - row["baseline"]) > 1:
            raise ValueError("Changed type alignment or position")
        for font, size, tracking in live["styles"]:
            if font != row["font"] or abs(size - row["size"]) > 0.5 or abs(tracking - row["tracking"]) > 0.5:
                raise ValueError("Changed font, type size or tracking")


def read_png(path):
    """Rows of an 8-bit RGB or RGBA picture, shown over black."""
    r = Reader(path.read_bytes())
    if r.take(8) != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Expected a PNG picture")
    header, packed, kind = None, [], None
    while kind != b"IEND":
        size, kind = r.unpack("I4s")
        data = r.take(size)
        if r.unpack("I") != zlib.crc32(kind + data):
            raise ValueError("Damaged PNG picture")
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", data)
        elif kind == b"IDAT":
            packed.append(data)
    if header is None or header[:3] != (1200, 1800, 8) or header[3] not in (2, 6) or header[4:] != (0, 0, 0):
        raise ValueError("Incorrect PNG format or size")
    step = 3 if header[3] == 2 else 4
    stride = 1200 * step
    unpacker = zlib.decompressobj()
    raw = unpacker.decompress(b"".join(packed), 1800 * (stride + 1) + 1)
    if len(raw) != 1800 * (stride + 1):
        raise ValueError("Damaged PNG picture")
    rows, above = [], bytearray(stride)
    for y in range(1800):
        method, row = raw[y * (stride + 1)], bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        if method > 4:
            raise ValueError("Damaged PNG picture")
        if method == 2:
            row = bytearray(a + b & 255 for a, b in zip(row, above))
        elif method:
            for i in range(stride):
                a = row[i - step] if i >= step else 0
                b = above[i]
                if method == 1:
                    guess = a
                elif method == 3:
                    guess = (a + b) // 2
                else:
                    c = above[i - step] if i >= step else 0
                    p, q, s = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                    guess = a if p <= q and p <= s else b if q <= s else c
                row[i] = row[i] + guess & 255
        above = row
        if step == 4:
            alpha = row[3::4]
            rows.append([bytes(v * o // 255 for v, o in zip(row[c::4], alpha)) for c in range(3)])
        else:
            rows.append([bytes(row[c::3]) for c in range(3)])
    return rows


BLOCK = 40


def compare_pictures(path, reference):
    """Compare average color in small squares, so antialiasing may differ but content may not."""
    made, meant = read_png(path), read_png(reference)
    for top in range(0, 1800, BLOCK):
        for left in range(0, 1200, BLOCK):
            for c in range(3):
                a, b = (sum(sum(rows[y][c][left:left + BLOCK]) for y in range(top, top + BLOCK))
                        for rows in (made, meant))
                if abs(a - b) > 12 * BLOCK * BLOCK:
                    raise ValueError(f"Exported picture differs near {left + BLOCK // 2}, {top + BLOCK // 2}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("project", type=Path)
    parser.add_argument("plan", type=Path)
    parser.add_argument("--psd", type=Path, help="layered document saved from the project")
    parser.add_argument("--png", type=Path, help="picture exported from that document")
    parser.add_argument("--reference", type=Path, help="picture the poster should look like")
    args = parser.parse_args()
    if (args.png is None) != (args.reference is None):
        parser.error("--png and --reference go together")
    try:
        plan = json.loads(args.plan.read_text(encoding="utf-8"))
        verify(args.project, plan)
        if args.psd:
            verify_psd(args.psd, plan)
        if args.png:
            compare_pictures(args.png, args.reference)
    except (OSError, ValueError, KeyError, TypeError, IndexError, struct.error, zlib.error) as error:
        parser.exit(1, f"Poster check failed: {error}\n")
    print("Verified the exported PNG layers and editable type instructions.")
    if args.psd:
        print("Verified the saved layers, their order and the editable type.")
    if args.png:
        print("Verified the exported picture against the intended one.")
