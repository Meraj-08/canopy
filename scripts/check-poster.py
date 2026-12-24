#!/usr/bin/env python3
"""Reopen a Canopy poster against an independent plan. Never run the JSX."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import struct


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


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path)
    parser.add_argument("plan", type=Path)
    args = parser.parse_args()
    try:
        verify(args.project, json.loads(args.plan.read_text(encoding="utf-8")))
    except (OSError, ValueError, KeyError, TypeError, struct.error) as error:
        parser.exit(1, f"Poster check failed: {error}\n")
    print("Verified the exported PNG layers and editable type instructions.")
