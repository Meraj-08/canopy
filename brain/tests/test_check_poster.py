"""The saved-poster check on made-up files. No Photoshop document or app is involved."""
import importlib.util
import struct
import tempfile
import unittest
import zlib
from copy import deepcopy
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/check-poster.py"
spec = importlib.util.spec_from_file_location("check_poster", SCRIPT)
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)

FONT = "HelveticaNeue-Bold"
PLAN = dict(rasters=[dict(name="Artwork"), dict(name="Subject"), dict(name="Lighting")],
            captions=[dict(text="C A N O P Y", baseline=125, size=31, font=FONT, tracking=0),
                      dict(text="रात (I)", baseline=1391.5, size=170, font=FONT, tracking=60),
                      dict(text="UP", baseline=1570, size=170, font=FONT, tracking=60),
                      dict(text="C I T Y", baseline=1690, size=31, font=FONT, tracking=0)])


# A small writer that follows Adobe's published layout.
def block(data):
    return struct.pack(">I", len(data)) + data


def unicode(text):
    return struct.pack(">I", len(text.encode("utf-16-be")) // 2) + text.encode("utf-16-be")


def engine_string(text):
    raw = b"\xfe\xff" + text.encode("utf-16-be")
    return b"(" + raw.replace(b"\\", b"\\\\").replace(b"(", b"\\(").replace(b")", b"\\)") + b")"


def type_block(row):
    settings = b"""

<<
	/EngineDict
	<<
		/Editor << /Text %s >>
		/ParagraphRun << /RunArray [ << /ParagraphSheet << /Properties << /Justification %d >> >> >> ] >>
		/StyleRun << /RunArray [ << /StyleSheet << /StyleSheetData << /Font 1 /FontSize %.5f %s >> >> >> ] /IsJoinable 2 >>
	>>
	/ResourceDict
	<<
		/FontSet [ << /Name %s /Script 0 >> << /Name %s >> ]
		/StyleSheetSet [ << /Name %s /StyleSheetData << /Font 0 /FontSize 12.0 /Tracking 0 /FauxBold false >> >> ]
	>>
>>""" % (engine_string(row["text"] + "\r"), row.get("align", 2), row["size"] / row.get("scale", 1),
         b"/Tracking %d" % row["tracking"] if row["tracking"] else b"",
         engine_string("AdobeInvisFont"), engine_string(row["font"]), engine_string("Normal"))
    scale = row.get("scale", 1)
    items = (block(b"")[:4] + b"Txt " + b"TEXT" + unicode(row["text"] + "\0"),
             block(b"")[:4] + b"Ornt" + b"enum" + struct.pack(">I", 0) + b"Ornt" + struct.pack(">I", 0) + b"Hrzn",
             block(b"bounds")[:4] + b"bounds" + b"Objc" + unicode("") + struct.pack(">I", 0) + b"bnds"
             + struct.pack(">I", 1) + struct.pack(">I", 0) + b"Left" + b"UntF" + b"#Pnt" + struct.pack(">d", -40.0),
             block(b"TextIndex")[:4] + b"TextIndex" + b"long" + struct.pack(">i", 0),
             block(b"EngineData")[:4] + b"EngineData" + b"tdta" + block(settings))
    text = unicode("") + struct.pack(">I", 0) + b"TxLr" + struct.pack(">I", len(items)) + b"".join(items)
    return (struct.pack(">H6d", 1, scale, row.get("turn", 0), 0, scale, row.get("x", 600), row["baseline"])
            + struct.pack(">HI", 50, 16) + text)


def record(name, kind=None, box=(0, 0, 1200, 1800), flags=8, opacity=255, extra=b""):
    left, top, right, bottom = box
    short = name.encode("mac-roman", "replace")[:31]
    pascal = bytes([len(short)]) + short
    pascal += b"\0" * (-len(pascal) % 4)
    blocks = b"8BIMluni" + block(unicode(name) + b"\0" * (len(unicode(name)) % 4))
    if kind:
        data = type_block(kind)
        blocks += b"8BIMTySh" + block(data + b"\0" * (-len(data) % 2))
    body = block(b"") + block(b"") + pascal + blocks + extra
    return (struct.pack(">iiiiH", top, left, bottom, right, 0) + b"8BIMnorm"
            + bytes([opacity, 0, flags, 0]) + block(body))


def psd(layers, size=(1200, 1800), dpi=72, mode=3):
    resolution = struct.pack(">IHHIHH", dpi << 16, 1, 1, dpi << 16, 1, 1)
    resources = b"8BIM" + struct.pack(">HBB", 1005, 0, 0) + block(resolution)
    info = struct.pack(">h", -len(layers)) + b"".join(layers)
    info += b"\0" * (len(info) % 2)
    return (struct.pack(">4sH6sHIIHH", b"8BPS", 1, bytes(6), 4, size[1], size[0], 8, mode)
            + block(b"") + block(resources) + block(block(info) + block(b"")))


def layers_for(plan):
    return [record(r["name"]) for r in plan["rasters"]] + [
        record(c["text"], c, box=(100, int(c["baseline"]) - 30, 1100, int(c["baseline"]))) for c in plan["captions"]]


def png(rows, filters=(0,)):
    """`rows` are RGB byte rows. The filter types are cycled, as real encoders mix them."""
    raw, above = b"", bytes(3600)
    for y, row in enumerate(rows):
        method = filters[y % len(filters)]
        shifted, corner = bytes(3) + row[:-3], bytes(3) + above[:-3]
        def guess(a, b, c):
            if method == 4:
                p = a + b - c
                return min((a, b, c), key=lambda v: abs(p - v))
            return (0, a, b, (a + b) // 2)[method]
        raw += bytes([method]) + (row if method == 0 else bytes(
            v - guess(a, b, c) & 255 for v, a, b, c in zip(row, shifted, above, corner)))
        above = row
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1200, 1800, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 1)) + chunk(b"IEND", b""))


class SavedPosterTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def check(self, data, plan=PLAN):
        path = self.root / "poster.psd"
        path.write_bytes(data)
        checker.verify_psd(path, plan)

    def test_a_saved_document_keeps_its_layers_and_live_type(self):
        self.check(psd(layers_for(PLAN)))
        self.check(psd([record("Layer 1", box=(0, 0, 0, 0))] + layers_for(PLAN)))
        # Photoshop can store a resized type layer as a smaller size and a scale.
        scaled = deepcopy(PLAN)
        scaled["captions"][1]["scale"] = 2
        self.check(psd(layers_for(scaled)))

    def test_text_is_read_and_not_guessed_from_the_layer_name(self):
        renamed = deepcopy(PLAN)
        renamed["captions"][2]["text"] = "DOWN"
        good = layers_for(PLAN)
        good[5] = record("UP", renamed["captions"][2])
        with self.assertRaisesRegex(ValueError, "Changed text"):
            self.check(psd(good))

    def test_every_change_after_saving_is_noticed(self):
        good = layers_for(PLAN)
        title = PLAN["captions"][2]
        cases = {
            "no longer editable": good[:5] + [record("UP")] + good[6:],
            "Missing, merged": good[:-1],
            "extra layer": good + [record("Sketch")],
            "or order": [good[1], good[0], *good[2:]],
            "type order": good[:4] + [good[5], good[4], good[6]],
            "hidden": [good[0], record("Subject", flags=10), *good[2:]],
            "faded": [good[0], record("Subject", opacity=90), *good[2:]],
            "grouped": [good[0], record("Subject", extra=b"8BIMlsct" + block(bytes(4))), *good[2:]],
        }
        for change, reason in [(dict(align=0), "alignment"), (dict(x=560), "alignment"), (dict(baseline=1540), "position"),
                               (dict(size=120), "type size"), (dict(font="Helvetica"), "font"),
                               (dict(tracking=0), "tracking"), (dict(turn=0.2), "rotated")]:
            cases[reason + str(change)] = good[:5] + [record("UP", title | change)] + good[6:]
        for reason, layers in cases.items():
            with self.subTest(reason), self.assertRaisesRegex(ValueError, reason.split("{")[0]):
                self.check(psd(layers))

    def test_wrong_or_damaged_documents_fail(self):
        good = layers_for(PLAN)
        whole = psd(good)
        for data in [psd(good, size=(1800, 1200)), psd(good, dpi=300), psd(good, mode=4), psd([]), b"", b"8BPS",
                     whole[:len(whole) // 2], whole.replace(b"8BIMnorm", b"8XIMnorm", 1),
                     whole.replace(b"\x00\x0aEngineData", b"\x7f\x0aEngineData", 1)]:
            with self.subTest(size=len(data)), self.assertRaises((ValueError, KeyError, struct.error)):
                self.check(data)

    def test_picture_comparison_accepts_antialiasing_and_notices_a_missing_line(self):
        plain = [bytes([10, 16, 41]) * 1200 for _ in range(1800)]
        line = bytes([10, 16, 41]) * 300 + bytes([255, 242, 203]) * 600 + bytes([10, 16, 41]) * 300
        soft = bytes([14, 20, 45]) * 300 + bytes([250, 238, 200]) * 600 + bytes([14, 20, 45]) * 300
        def write(name, row, **options):
            path = self.root / name
            path.write_bytes(png(plain[:1670] + [row] * 20 + plain[1690:], **options))
            return path
        meant = write("meant.png", line)
        checker.compare_pictures(write("same.png", soft, filters=(1, 2, 3, 4, 0)), meant)
        with self.assertRaisesRegex(ValueError, "differs near"):
            checker.compare_pictures(write("missing.png", plain[0]), meant)
        damaged = self.root / "damaged.png"
        damaged.write_bytes(meant.read_bytes()[:-30])
        with self.assertRaises((ValueError, zlib.error)):
            checker.compare_pictures(damaged, meant)


if __name__ == "__main__":
    unittest.main()
