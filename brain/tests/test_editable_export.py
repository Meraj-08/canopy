"""Offline tests for pixel reconstruction and disposable creative documents."""

from dataclasses import replace
import json
from pathlib import Path
from struct import pack, unpack
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from xml.etree import ElementTree as ET

from canopy_brain import creative_documents as documents
from canopy_brain.editable_export import Scene, Shape, from_rgb


def raster(*rows):
    colors = {".": "ffffff", "a": "dd4400", "b": "112233"}
    return len(rows[0]), len(rows), bytes.fromhex("".join(colors[c] for row in rows for c in row))


class ExtractionTests(unittest.TestCase):
    def setUp(self):
        self.scene = from_rgb(*raster(
            "aa...bb..",
            "aa..bbbb.",
            "....bbbb.",
            ".....bb..",
            "..aaa....",
            "..aaa....",
        ))

    def test_reconstruct_from_pixels_and_edit_only_second_orange_object(self):
        self.assertEqual(self.scene.objects, (
            Shape("shape-1", "rect", 0, 0, 2, 2, "#dd4400"),
            Shape("shape-2", "ellipse", 4, 0, 4, 4, "#112233"),
            Shape("shape-3", "rect", 2, 4, 3, 2, "#dd4400"),
        ))
        edited = self.scene.edit(self.scene.revision, "shape-3", dx=2, width=5, fill="#0000ff")
        self.assertEqual(edited.objects[:2], self.scene.objects[:2])
        self.assertEqual(edited.objects[2], Shape("shape-3", "rect", 4, 4, 5, 2, "#0000ff"))
        self.assertNotEqual(edited.revision, self.scene.revision)
        self.assertEqual(self.scene.objects[2].x, 2)
        root = ET.fromstring(edited.svg())
        self.assertEqual(root.get("viewBox"), "0 0 9 6")
        self.assertEqual([node.tag for node in root],
                         ["{http://www.w3.org/2000/svg}" + name for name in ("rect", "ellipse", "rect")])
        self.assertEqual(root[1].attrib, dict(id="shape-2", fill="#112233", cx="6.0", cy="2.0",
                                              rx="2.0", ry="2.0"))
        self.assertEqual(root[2].attrib, dict(id="shape-3", fill="#0000ff", x="4", y="4",
                                              width="5", height="2"))
        with self.assertRaisesRegex(ValueError, "Stale"):
            edited.edit(self.scene.revision, "shape-1", dx=1)

    def test_refuse_invalid_edits_and_duplicate_identity(self):
        for changes in (dict(dx=-1), dict(dy=5), dict(width=0), dict(height=2.5),
                        dict(dx=True), dict(fill="url(https://example.org)")):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.scene.edit(self.scene.revision, "shape-1", **changes)
        with self.assertRaisesRegex(ValueError, "Unknown"):
            self.scene.edit(self.scene.revision, "shape-4")
        with self.assertRaises(ValueError):
            replace(self.scene, objects=self.scene.objects[:1] * 2)

    def test_malformed_sparse_non_geometric_or_excessive_input(self):
        for data in ((1, 1, b""), (-1, -1, bytes(3)), (4096, 4096, b""),
                     raster("..", ".."), raster("a.", ".a"), raster("aa.", "aaa", ".aa"),
                     raster("aaa", "a.a", "aaa"), raster("aa."*65, "aa."*65)):
            with self.subTest(size=data[:2]), self.assertRaises(ValueError):
                from_rgb(*data)

    def test_adjacent_distinct_colors_and_non_square_ellipse(self):
        self.assertEqual(from_rgb(*raster(
            "aa.bbb.", "aabbbbb", "aa.bbb.",
        )), Scene(7, 3, (
            Shape("shape-1", "rect", 0, 0, 2, 3, "#dd4400"),
            Shape("shape-2", "ellipse", 2, 0, 5, 3, "#112233"),
        )))


class DocumentTests(unittest.TestCase):
    """Fake processes only. Native checks use python -m canopy_brain.creative_documents."""

    def setUp(self):
        self.scene = documents.synthetic_scene()
        self.target = "shape-3"
        self.changes = dict(dx=72, dy=-4, width=76, fill="#6030bc")
        self.edited = self.scene.edit(self.scene.revision, self.target, **self.changes)
        self.calls = []
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.addCleanup(self.directory.cleanup)

    def simulate(self, args, *, cwd, env, input, **kwargs):
        self.assertEqual(cwd, self.root)
        self.assertEqual(set(env.values()), {str(cwd), "/usr/bin:/bin"})
        self.assertTrue(kwargs["check"])
        self.assertEqual(kwargs["timeout"], 90)
        step = args[1] if args[1] != "--background" else args[-1]
        self.calls.append(step)
        stdout = b""
        if step == "--export-plain-svg":
            dest = Path(args[2].split("=", 1)[1])
            dest.write_bytes(Path(args[3]).read_bytes())
        elif step == "--query-all":
            observed = documents._read_svg(Path(args[2]).read_bytes())
            stdout = "".join(f"{s.id},{s.x},{s.y},{s.width},{s.height}\n" for s in observed.objects).encode()
        else:
            for flag in ("--offline-mode", "--factory-startup", "--disable-autoexec"):
                self.assertIn(flag, args)
            if step == "create":
                before = None
                after = json.loads(input)
            elif step == "edit":
                before = json.loads((cwd / "create.blend").read_bytes())
                changes = json.loads(input)
                self.assertEqual(list(changes), [self.target])
                after = before | changes
            else:
                self.assertEqual(input, b"")
                before = after = json.loads((cwd / "edit.blend").read_bytes())
            if step != "reopen":
                (cwd / f"{step}.blend").write_text(json.dumps(after))
            stdout = b"OBJECTS " + json.dumps(dict(before=before, after=after)).encode()
        return subprocess.CompletedProcess(args, 0, stdout)

    def run_fixture(self, effect):
        with patch.object(documents.sys, "platform", "darwin"), \
                patch.object(documents.tempfile, "TemporaryDirectory", return_value=self.directory), \
                patch.object(documents.subprocess, "run", side_effect=effect):
            result = documents.run_editable_export(
                self.scene, self.scene.revision, self.target, inkscape=Path(sys.executable),
                blender=Path(sys.executable), **self.changes)
        self.assertFalse(self.root.exists())
        return result

    def assert_failed_at(self, stage, effect):
        result = self.run_fixture(effect)
        self.assertFalse(result.report.succeeded)
        self.assertEqual(result.report.records[-1].step_id, stage)
        self.assertIsNone(result.svg)
        self.assertIsNone(result.blend)

    def test_verified_export_after_disposable_workspace_is_removed(self):
        result = self.run_fixture(self.simulate)
        self.assertTrue(result.report.succeeded, result.report)
        self.assertEqual(self.calls, ["--export-plain-svg", "--query-all", "create", "edit",
                                      "reopen", "--export-plain-svg", "--query-all"])
        self.assertEqual(documents._read_svg(result.svg), self.edited)
        self.assertEqual(json.loads(result.blend), documents._meshes(self.edited))
        self.assertEqual(result.report.records[2].message, result.report.records[3].message)

    def test_ellipse_edit_recovers_half_pixel_radii_and_float32_colors(self):
        self.target = "shape-2"
        self.changes = dict(dx=-13, dy=12, width=47, height=35, fill="#080bff")

        def rounded(*args, **kwargs):
            response = self.simulate(*args, **kwargs)
            if self.calls[-1] == "reopen":
                observation = json.loads(response.stdout[8:],
                                         parse_float=lambda v: unpack("f", pack("f", float(v)))[0])
                response.stdout = b"OBJECTS " + json.dumps(observation).encode()
            return response

        result = self.run_fixture(rounded)
        self.assertTrue(result.report.succeeded, result.report)
        scene = documents._read_svg(result.svg)
        self.assertEqual(scene.objects[1], Shape("shape-2", "ellipse", 75, 28, 47, 35, "#080bff"))
        self.assertEqual(scene.objects[::2], self.scene.objects[::2])

    def test_no_launch_on_bad_preflight_or_stale_edit(self):
        with patch.object(documents.subprocess, "run") as launch:
            with self.assertRaises(RuntimeError):
                documents.run_editable_export(self.scene, self.scene.revision, "shape-3",
                                              inkscape=self.root / "absent", **self.changes)
            with self.assertRaisesRegex(ValueError, "Stale"):
                documents.run_editable_export(self.scene, "old", "shape-3", **self.changes)
            with self.assertRaisesRegex(ValueError, "change"):
                documents.run_editable_export(self.scene, self.scene.revision, "shape-3")
            launch.assert_not_called()

    def test_duplicate_observation(self):
        def duplicate(*args, **kwargs):
            response = self.simulate(*args, **kwargs)
            if self.calls[-1] == "create":
                response.stdout *= 2
            return response

        self.assert_failed_at("create", duplicate)

    def test_wrong_saved_vertex_with_unchanged_bounds(self):
        def corrupt(*args, **kwargs):
            response = self.simulate(*args, **kwargs)
            if self.calls[-1] == "edit":
                path = self.root / "edit.blend"
                meshes = json.loads(path.read_bytes())
                meshes["shape-2"]["vertices"][3][0] -= 1
                path.write_text(json.dumps(meshes))
            return response

        self.assert_failed_at("reopen", corrupt)

    def test_reopen_must_not_mutate_document(self):
        def mutate(*args, **kwargs):
            response = self.simulate(*args, **kwargs)
            if self.calls[-1] == "reopen":
                (self.root / "edit.blend").write_bytes(b"changed")
            return response

        self.assert_failed_at("reopen", mutate)

    def test_reject_stale_input_before_edit(self):
        adapter = documents._Documents(self.root, Path("inkscape"), Path("blender"),
                                       self.scene, self.edited, "shape-3")
        steps = documents.EXPORT.steps
        with patch.object(documents.subprocess, "run", side_effect=self.simulate):
            self.assertFalse(adapter.execute(steps[1])[0])
            self.assertTrue(adapter.execute(steps[0])[0])
            self.assertTrue(adapter.execute(steps[1])[0])
            (self.root / "create.blend").write_bytes(b"changed")
            self.assertFalse(adapter.execute(steps[2])[0])
        self.assertNotIn("edit", self.calls)

    def test_flattened_missing_or_recolored_svg_rejected(self):
        data = self.scene.svg()
        for invalid in (data.replace(b"<rect", b"<image"), data.replace(b'fill=', b'style='),
                        data.replace(b"<svg ", b'<svg opacity="0" ')):
            with self.assertRaises(ValueError):
                documents._read_svg(invalid)

        def wrong(*args, **kwargs):
            response = self.simulate(*args, **kwargs)
            if self.calls[-1] == "--export-plain-svg":
                (self.root / "vectorize.svg").write_bytes(data.replace(b"#188070", b"#ffffff"))
            return response

        self.assert_failed_at("vectorize", wrong)

    def test_missing_object_on_final_reopen_suppresses_both_exports(self):
        def missing(*args, **kwargs):
            response = self.simulate(*args, **kwargs)
            if len(self.calls) == 7:
                response.stdout = response.stdout.splitlines()[0]
            return response

        self.assert_failed_at("export", missing)

    def test_timeout_no_retry_or_leaked_file(self):
        def timeout(*args, **kwargs):
            self.simulate(*args, **kwargs)
            raise subprocess.TimeoutExpired(args, 90)

        self.assert_failed_at("vectorize", timeout)
        self.assertEqual(len(self.calls), 1)
