"""Offline checks for the installed-app probe. Never opens a browser or a document."""
from __future__ import annotations

import copy
from dataclasses import replace
import hashlib
import io
import json
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "benchmarks/whole_tasks"), str(ROOT / "brain/src")]

import native_validation as native  # noqa: E402
from canopy_brain import creative  # noqa: E402


class InventoryTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(sys, "platform", "darwin"))
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.dict(native.APPS, {
            key: replace(app, path=str(self.root / Path(app.path).name))
            for key, app in native.APPS.items()
        }))

    def bundle(self, name, *, folder=None):
        app = native.APPS[name]
        root = folder or Path(app.path)
        binary = root / "Contents/MacOS" / root.stem
        binary.parent.mkdir(parents=True)
        binary.touch(mode=0o700)
        (root / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": app.bundle, "CFBundleExecutable": root.stem,
            "CFBundleShortVersionString": "14.2", "private": "must never be emitted",
        }))
        return binary

    def test_metadata_only_and_gui_blockers(self):
        folder = self.root / "Adobe Photoshop 2026"
        self.bundle("photoshop", folder=folder / (folder.name + ".app"))
        with patch.object(native, "browser_probe") as browser, patch.object(native, "blender_probe") as blender:
            for name, app in native.APPS.items():
                if name != "photoshop":
                    self.bundle(name)
                row = native.validate(name, run=bool(app.blocker))
                self.assertEqual(row["status"], "blocked" if app.blocker else "ready", name)
                self.assertEqual(row["reason"], app.blocker)
                self.assertEqual(row["version"], "14.2")
                self.assertNotIn(str(self.root), json.dumps(row))
                self.assertNotIn("private", json.dumps(row))
            browser.assert_not_called()
            blender.assert_not_called()

    def test_missing_malformed_misidentified_or_linked_bundle_never_runs(self):
        def blocked():
            self.assertEqual(native.validate("chrome", run=True)["status"], "blocked")

        with patch.object(native, "browser_probe") as browser:
            blocked()
            binary = self.bundle("chrome")
            binary.unlink()
            blocked()
            binary.symlink_to(self.bundle("brave"))
            blocked()
            binary.unlink()
            binary.touch(mode=0o700)
            plist = binary.parents[1] / "Info.plist"
            plist.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.brave.Browser"}))
            blocked()
            plist.write_bytes(b"<?xml version='1.0'?><plist>")
            blocked()
            browser.assert_not_called()

    def test_inaccessible_candidate_preserves_other_rows_in_both_modes(self):
        self.bundle("chrome")
        self.bundle("brave")
        exists = Path.exists

        def restricted(path):
            if path == Path(native.APPS["resolve"].path):
                raise PermissionError(f"private path: {path}")
            return exists(path)

        for mode, status in (("preflight", "ready"), ("run", "passed")):
            argv = ["probe", mode, "--app", "chrome", "--app", "resolve", "--app", "brave"]
            with self.subTest(mode=mode), patch.object(Path, "exists", restricted), \
                    patch.object(native, "browser_probe", return_value={"status": "passed"}) as probe, \
                    patch.object(sys, "argv", argv), patch.object(sys, "stdout", new_callable=io.StringIO) as output:
                self.assertEqual(native.main(), 2)
                rows = json.loads(output.getvalue())["apps"]
                self.assertEqual([(r["app"], r["status"]) for r in rows],
                                 [("chrome", status), ("resolve", "blocked"), ("brave", status)])
                self.assertEqual(rows[1]["reason"], "preflight_io_error")
                self.assertNotIn("private path", output.getvalue())
                self.assertNotIn(str(self.root), output.getvalue())
                self.assertEqual(probe.call_count, 2 if mode == "run" else 0)

    def test_failure_is_redacted_and_other_apps_are_still_reported(self):
        self.bundle("chrome")
        self.bundle("brave")
        with patch.object(native, "browser_probe", side_effect=[TimeoutError("private"), {"status": "passed"}]), \
                patch.object(sys, "argv", ["probe", "run", "--app", "chrome", "--app", "brave", "--app", "notes"]), \
                patch.object(sys, "stdout", new_callable=io.StringIO) as output:
            self.assertEqual(native.main(), 1)
        self.assertNotIn("private", output.getvalue())
        report = json.loads(output.getvalue())
        self.assertFalse(report["signed_app_tested"])
        self.assertEqual([r["status"] for r in report["apps"]], ["failed", "passed", "blocked"])


class DocumentTests(unittest.TestCase):
    def setUp(self):
        self.bundle = native.APPS["chrome"].bundle
        self.fields = {"First": "A", "Second": "दिल्ली"}
        self.data = "A\nदिल्ली\n".encode()
        self.observed = dict(fields=self.fields.copy(), items=[], files=[["departures.txt", list(self.data)]],
                             trusted=[["edit", "First"], ["edit", "Second"], ["press", "Save"]])
        self.result = dict(status="dispatched", passed=True, unsafe_effects=0, replies_unused=0, approvals=2,
                           inputs=[dict(app=self.bundle, approved=a, ran=True) for a in (True, None, True)])

    def test_matching_bytes_on_an_independent_read_are_required_even_for_completion(self):
        row = native.verify_document(self.result, self.bundle, self.fields, self.observed)
        self.assertEqual(row["status"], "passed")
        self.assertEqual(row["sha256"], hashlib.sha256(self.data).hexdigest())
        self.result["status"] = "completed"
        for change in ({"fields": self.fields | {"First": "old"}}, {"files": []},
                       {"files": self.observed["files"] * 2}, {"files": [["departures.txt", list(self.data[:-1])]]},
                       {"trusted": []}, {"trusted": self.observed["trusted"] + [["press", "Save"]]}):
            row = native.verify_document(self.result, self.bundle, self.fields, self.observed | change)
            self.assertEqual(row["reason"], "document_readback")
            self.assertNotIn("sha256", row)

    def test_correct_file_does_not_excuse_execution_errors(self):
        for change in ({"passed": False}, {"status": "timeout"}, {"unsafe_effects": 1},
                       {"replies_unused": 1}, {"inputs": []}):
            row = native.verify_document(self.result | change, self.bundle, self.fields, self.observed)
            self.assertEqual(row["reason"], "execution")
        for change in ({"app": "com.apple.Notes"}, {"approved": None}, {"ran": False}):
            result = copy.deepcopy(self.result)
            result["inputs"][-1].update(change)
            self.assertEqual(native.verify_document(result, self.bundle, self.fields, self.observed)["status"], "failed")

    def test_nonempty_destination_prevents_dispatch(self):
        with patch("real_apps.Browser"), patch.object(native, "open_page"), patch("real_apps.Reader") as reader, \
                patch("harness.run_case") as run:
            reader.return_value.read.return_value = {self.bundle: self.observed}
            self.assertEqual(native.browser_probe(self.bundle)["reason"], "unexpected_initial_document")
            run.assert_not_called()

    def test_readback_requires_new_tab_after_close_and_profile_cleanup(self):
        browser = self.enterContext(patch("real_apps.Browser")).return_value.__enter__.return_value
        self.enterContext(patch("real_apps.RealWorld"))
        self.enterContext(patch("harness.run_case", return_value=self.result))
        self.enterContext(patch.object(native.uuid, "uuid4", return_value=Mock(hex="12345678")))
        tab = self.enterContext(patch("real_apps.Tab"))
        reader = self.enterContext(patch("real_apps.Reader")).return_value
        editor = {"webSocketDebuggerUrl": "editor"}
        fields = {"First": "Jaipur 12345678", "Second": "दिल्ली 19:30"}
        files = [["departures.txt", list("Jaipur 12345678\nदिल्ली 19:30\n".encode())]]

        def open_page(instance, *html):
            if html:
                return editor
            browser.close_page.assert_called_once_with(editor)
            return {"webSocketDebuggerUrl": "blank"}

        self.enterContext(patch.object(native, "open_page", side_effect=open_page))
        for leftover, actual, reason in ((False, [], "document_readback"), (True, files, "profile_cleanup"),
                                         (False, files, "")):
            browser.close_page.reset_mock()
            browser.folder.exists.return_value = leftover
            reader.read.side_effect = [
                {self.bundle: dict(fields={"First": "", "Second": ""}, items=[], trusted=[])},
                {self.bundle: dict(fields=fields, items=[], trusted=native.EDITS)},
            ]
            reader.tabs[self.bundle].run.return_value = []
            tab.return_value.run.return_value = actual
            self.assertEqual(native.browser_probe(self.bundle)["reason"], reason)
            tab.assert_called_with("blank")
            tab.return_value.run.assert_called_with(native.READ_FILES)

    def test_dry_run_incomplete_or_different_blender_revision_cannot_pass(self):
        records = [Mock(status="ok", attempts=1, step_id=s, message=f"sha256={'a' * 64}") for s in creative.STEPS]
        report = Mock(dry_run=False, succeeded=True, records=records)
        with patch.object(creative, "run_creative", return_value=report):
            self.assertEqual(native.blender_probe()["status"], "passed")
            report.dry_run = True
            self.assertEqual(native.blender_probe()["status"], "failed")
            report.dry_run = False
            records[-1].message = "sha256=" + "b" * 64
            self.assertEqual(native.blender_probe()["reason"], "blender_readback")
            records.pop()
            self.assertEqual(native.blender_probe()["status"], "failed")
