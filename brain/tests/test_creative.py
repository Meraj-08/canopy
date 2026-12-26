"""Offline workflow tests. No Blender or user files required."""

import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from canopy_brain import creative
from canopy_brain.workflows import WorkflowRunner


class CreativeTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.calls = []
        self.adapter = creative._Blender(creative.BLENDER, self.root)
        self.runner = WorkflowRunner(self.adapter.execute)

    def simulate(self, args, *, cwd, env, **kwargs):
        stage = args[-1]
        self.calls.append(stage)
        self.assertEqual(cwd, self.root)
        self.assertEqual(env["HOME"], str(cwd))
        self.assertEqual(env["BLENDER_USER_RESOURCES"], str(cwd))
        self.assertEqual(set(env.values()), {str(cwd), "/usr/bin:/bin"})
        for flag in ("--background", "--factory-startup", "--offline-mode", "--disable-autoexec"):
            self.assertIn(flag, args)
        previous = {"edit": "draw", "correct": "edit", "reopen": "correct"}.get(stage)
        before = json.loads((cwd / f"{previous}.blend").read_text()) if previous else None
        after = before if stage == "reopen" else creative.expected(stage)
        if stage != "reopen":
            (cwd / f"{stage}.blend").write_text(json.dumps(after))
        line = json.dumps({"before": before, "after": after})
        return subprocess.CompletedProcess(args, 0, stdout=f"RIDGE {line}\n".encode())

    def run_fixture(self, effect):
        with patch.object(creative.subprocess, "run", side_effect=effect):
            return self.runner.run(creative.RIDGE, dry_run=False)

    def test_dry_run_and_success(self):
        self.assertTrue(self.runner.run(creative.RIDGE).succeeded)
        self.assertEqual(self.adapter.index, 0)
        report = self.run_fixture(self.simulate)
        self.assertTrue(report.succeeded)
        self.assertEqual(self.calls, ["draw", "edit", "correct", "reopen"])
        self.assertEqual(report.records[-1].message.split("=")[1],
                         report.records[-2].message.split("=")[1])
        self.assertFalse(self.adapter.execute(creative.RIDGE.steps[0])[0])

    def test_stale_revision_stops_before_dispatch(self):
        with patch.object(creative.subprocess, "run", side_effect=self.simulate):
            self.assertTrue(self.adapter.execute(creative.RIDGE.steps[0])[0])
            (self.root / "draw.blend").write_bytes(b"replaced")
            self.assertFalse(self.adapter.execute(creative.RIDGE.steps[1])[0])
        self.assertEqual(self.calls, ["draw"])

    def test_wrong_summit_on_disk_despite_successful_save(self):
        def wrong(*args, **kwargs):
            result = self.simulate(*args, **kwargs)
            if self.calls[-1] == "correct":
                (self.root / "correct.blend").write_bytes((self.root / "edit.blend").read_bytes())
            return result

        report = self.run_fixture(wrong)
        self.assertFalse(report.succeeded)
        self.assertEqual(report.records[-1].step_id, "reopen")

    def test_mutating_reopen_is_rejected(self):
        def mutate(*args, **kwargs):
            result = self.simulate(*args, **kwargs)
            if self.calls[-1] == "reopen":
                with (self.root / "correct.blend").open("ab") as file:
                    file.write(b" ")
            return result

        self.assertFalse(self.run_fixture(mutate).succeeded)

    def test_out_of_order_refused_before_launch(self):
        with patch.object(creative.subprocess, "run") as launch:
            self.assertFalse(self.adapter.execute(creative.RIDGE.steps[2])[0])
            launch.assert_not_called()

    def test_duplicate_observation_is_ambiguous(self):
        def duplicate(*args, **kwargs):
            result = self.simulate(*args, **kwargs)
            result.stdout *= 2
            return result

        self.assertFalse(self.run_fixture(duplicate).succeeded)
        self.assertEqual(self.calls, ["draw"])

    def test_missing_file_stops_after_draw(self):
        def missing(*args, **kwargs):
            result = self.simulate(*args, **kwargs)
            (self.root / "draw.blend").unlink()
            return result

        self.assertFalse(self.run_fixture(missing).succeeded)
        self.assertEqual(self.calls, ["draw"])

    def test_timeout_does_not_retry_and_cleans_up(self):
        directories = []

        def timeout(args, *, cwd, **kwargs):
            directories.append(cwd)
            (cwd / "partial.blend").touch()
            raise subprocess.TimeoutExpired(args, 90)

        factory = tempfile.TemporaryDirectory
        with patch.object(creative.sys, "platform", "darwin"), \
                patch.object(creative.tempfile, "TemporaryDirectory", return_value=factory()), \
                patch.object(creative.subprocess, "run", side_effect=timeout):
            self.assertFalse(creative.run_creative(Path(__file__).resolve()).succeeded)
        self.assertEqual(len(directories), 1)
        self.assertFalse(directories[0].exists())
