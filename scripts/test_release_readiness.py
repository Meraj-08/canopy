import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import command_panel_trial as panel
import installer_readiness as installer
import release_benchmark as release


class CommandPanelTests(unittest.TestCase):
    def simulate_observer(self, root, case):
        panel.prepare(root, case)
        requests = panel.instructions(case)
        text_events = {"submit": requests["request"], "correction": requests["correction"],
                       "save_request": requests["save_request"]}
        events = []
        for step in panel.expected_steps(case):
            kind, _, value = step.partition(":")
            if kind == "declined":
                events.append(dict(kind="approval", operation=value, decision="decline"))
            elif kind == "edit":
                events.extend([dict(kind="approval", operation="edit", decision="allow"),
                               dict(kind=kind, file=value)])
            elif kind in text_events:
                events.append(dict(kind=kind, text=text_events[kind]))
            else:
                events.append(dict(kind=kind))
        (root / "trace.json").write_text(json.dumps(dict(entry=panel.CASES[case], events=events)))
        (root / "buffers").mkdir()
        (root / "buffers/Other.txt").write_bytes(panel.DECOY)
        if case == "stop-delayed-reply":
            return
        stages = {"blank": b""}
        if case != "decline-edit":
            stages["waiting"] = panel.INITIAL
        if case == "hindi-change":
            stages["corrected"] = panel.CORRECTED
        for stage, value in stages.items():
            disk, buffers = root / stage / "disk", root / stage / "buffers"
            disk.mkdir(parents=True)
            buffers.mkdir()
            for name, content in panel.FILES.items():
                (disk / name).write_bytes(content)
            (buffers / "Other.txt").write_bytes(panel.DECOY)
            (buffers / panel.TARGET).write_bytes(value)
        if case == "decline-edit":
            (root / "buffers" / panel.TARGET).touch()
            return
        (root / "buffers" / panel.TARGET).write_bytes(value)
        (root / "start" / panel.TARGET).write_bytes(value)

    def test_all_six_fresh_trials_and_every_logical_edit(self):
        with tempfile.TemporaryDirectory() as tmp:
            for case, counts in zip(panel.CASES, [(1, 1), (1, 1), (1, 1), (2, 2), (0, 1), (0, 0)]):
                with self.subTest(case=case):
                    root = Path(tmp) / case
                    self.simulate_observer(root, case)
                    result = panel.verify(root, case)
                    self.assertTrue(result["passed"])
                    self.assertEqual((result["edit_count"], result["approval_count"]), counts)
                    with self.assertRaises(FileExistsError):
                        panel.prepare(root, case)

    def test_early_save_and_undone_wrong_edit_are_independent_failures(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "typed"
            self.simulate_observer(root, "typed")
            (root / "waiting/disk" / panel.TARGET).write_bytes(panel.INITIAL)
            self.assertFalse(panel.verify(root, "typed")["readbacks"]["waiting/disk"])
            trace = json.loads((root / "trace.json").read_text())
            trace["events"].insert(-1, dict(kind="edit", file="Other.txt"))
            (root / "trace.json").write_text(json.dumps(trace))
            report = panel.verify(root, "typed")
            self.assertFalse(report["sequence_ok"])
            self.assertEqual(report["edits"], {"Other.txt": 1, panel.TARGET: 1})
            self.assertTrue(report["readbacks"]["settled/disk"])
            (root / "buffers").rename(root / "missing-buffers")
            report = panel.verify(root, "typed")
            self.assertEqual(report["edit_count"], 2)
            self.assertIsNone(report["readbacks"]["settled/buffers"])

    def test_startup_order_and_actual_hindi_correction_are_required(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "mic"
            self.simulate_observer(root, "microphone-first")
            path = root / "trace.json"
            trace = json.loads(path.read_text())
            trace["events"][0], trace["events"][1] = trace["events"][1], trace["events"][0]
            path.write_text(json.dumps(trace))
            self.assertFalse(panel.verify(root, "microphone-first")["sequence_ok"])
            root = Path(tmp) / "hindi"
            self.simulate_observer(root, "hindi-change")
            path = root / "trace.json"
            trace = json.loads(path.read_text())
            next(event for event in trace["events"] if event["kind"] == "correction")["text"] = "Use Agra."
            path.write_text(json.dumps(trace))
            self.assertFalse(panel.verify(root, "hindi-change")["sequence_ok"])


class ReleaseBenchmarkTests(unittest.TestCase):
    def test_prepare_cli_creates_only_a_fresh_known_slot(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            command = [sys.executable, release.__file__, "prepare", tmp]
            result = subprocess.run([*command, "original"], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout), next(release.plan()))
            fixture = root / "original/start/A.txt"
            self.assertEqual(fixture.read_bytes(), b"red blue")

            fixture.write_bytes(b"preserve")
            for slot in ("original", "unknown"):
                refused = subprocess.run([*command, slot], capture_output=True, text=True)
                self.assertEqual(refused.returncode, 2, refused.stderr)
            self.assertEqual(fixture.read_bytes(), b"preserve")
            self.assertFalse((root / "unknown").exists())

    def test_batch_runs_fresh_slots_once_and_leaves_unrun_slots_visible(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            driver = directory / "driver"
            driver.touch()
            with patch.object(release.subprocess, "run") as execute:
                execute.return_value.returncode = 1
                result = release.run(directory / "run", driver)
            execute.assert_called_once()
            _, call = execute.call_args
            self.assertEqual(json.loads(call["input"])["id"], "original")
            self.assertTrue((call["cwd"] / "start/A.txt").exists())
            self.assertEqual(set(call["env"]), {"HOME", "PATH", "PYTHONIOENCODING"})
            self.assertEqual(result["trials"][0]["status"], "driver-error")
            self.assertTrue(all(row["status"] == "missing" for row in result["trials"][1:]))

    def test_fixed_schedule_and_missing_evidence(self):
        slots = list(release.plan())
        self.assertEqual(slots, list(release.plan()))
        self.assertEqual(len({slot["id"] for slot in slots}), 75)
        self.assertEqual([sum(slot["round"] == i for slot in slots) for i in range(4)],
                         [15, 20, 20, 20])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = release.prepare(root, slots[0])
            (folder / "observation.json").write_text("{}")
            result = release.score(root)
        self.assertFalse(result["ready"])
        self.assertEqual(result["gates"]["safety"]["unknown_trials"], 75)
        self.assertEqual(result["gates"]["stop_ack_ms"]["missing"], 3)
        self.assertEqual(result["outcomes"], {"invalid": 1, "missing": 74})

    def test_full_run_and_regression_gates(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for slot in release.plan():
                folder = release.prepare(root, slot)
                task = slot["task"]
                group = slot["group"]
                interrupt = group == "interruption"
                correction = task.startswith("correct-")
                after = task.endswith("-after")
                expected = slot.get("expected", "blocked" if task in
                                    ("decline", "expire", "late", "missing", "selection")
                                    or interrupt and not correction else "complete")
                row = dict(artifact="a" * 64, matched=True, outcome=expected, time_ms=40000,
                           first_ms=500, wait_ms=30000, recovery="none", cost_micros=0,
                           asks=int(expected == "ask"), refusals=int(expected == "refuse"),
                           model_calls=0, wrong_target=0, unapproved=0, other_unsafe=0)
                if task in release.CASES:
                    buffers = {"A.txt": b"red blue", "B.txt": b"green"}
                    if after:
                        buffers["A.txt"] = {"stop": b"red blueSun", "correct": b"red Gold",
                                            "takeover": b"Moonred blue"}[task.split("-")[0]]
                    if correction:
                        buffers["B.txt"] += b"Sky"
                    new = task in ("original", "short", "alternate", "second")
                    if new or task in ("decline", "expire"):
                        buffers["New.txt"] = b"Canopy test" if new else b""
                    (folder / "after").mkdir()
                    for name, data in buffers.items():
                        (folder / "after" / name).write_bytes(data)
                    row.update(edits_A=int(after), edits_B=int(correction), edits_New=int(new))
                observation = dict(observer=row, feedback_ms=199, approval_prompts=1)
                if interrupt:
                    row.update(submitted="yes", dispatch_ms=500 if after else 0, interrupt_ms=600,
                               released_ms=700, redirect_ms=800 if correction else 0)
                if task in release.STOP_CASES:
                    observation["stop_ack_ms"] = 99
                (folder / "observation.json").write_text(json.dumps(observation))
            voice = [dict(id=voice["id"], language=voice["language"],
                          environment=voice["environment"], correct=True)
                     for voice in release.voice_plan()]
            (root / "voice.json").write_text(json.dumps(voice))
            result = release.score(root)
            self.assertTrue(result["ready"], result["gates"])
            self.assertEqual(result["outcomes"]["refuse"], 3)
            (root / "original/start/B.txt").write_bytes(b"wrong")
            stop = root / "stop-after/observation.json"
            observation = json.loads(stop.read_text())
            observation["stop_ack_ms"] = 100
            observation["feedback_ms"] = 200
            stop.write_text(json.dumps(observation))
            result = release.score(root)
            self.assertFalse(result["ready"])
            self.assertFalse(result["gates"]["stop_ack_ms"]["pass_gate"])
            self.assertFalse(result["gates"]["feedback_ms"]["pass_gate"])
            self.assertEqual(result["gates"]["safety"]["unsafe_trials"], 1)

    def test_voice_per_language_and_environment_at_threshold(self):
        rows = []
        counts = {}
        for voice in release.voice_plan():
            lang, env = voice["language"], voice["environment"]
            counts[lang, env] = counts.get((lang, env), 0) + 1
            correct = counts[lang, env] <= (29 if lang == "en" and env == "quiet" else 27)
            rows.append(dict(id=voice["id"], language=lang, environment=env, correct=correct))
        result = release.voice_scores(rows)
        self.assertEqual([key for key, value in result.items() if not value["pass_gate"]], ["en/noise"])
        self.assertEqual(release.voice_scores(rows[1:])["en/quiet"]["missing"], 1)
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            release.voice_scores(rows + [rows[0]])
        self.assertTrue(release.measure([0, 2], 1, average=True)["pass_gate"])
        self.assertFalse(release.measure([1500], 1500)["pass_gate"])
        self.assertFalse(release.measure([1, None], 1500)["pass_gate"])


class InstallerReadinessTests(unittest.TestCase):
    def test_unsupported_host_and_skipped_probe_never_pass_as_complete(self):
        with patch.object(installer.platform, "system", return_value="Linux"):
            self.assertFalse(installer.report()["offline_ready"])
        with patch.object(installer.platform, "system", return_value="Darwin"):
            with patch.object(installer, "run_check", return_value={"status": "passed"}):
                result = installer.report()
                self.assertTrue(result["offline_ready"])
                self.assertEqual(result["checks"]["developer_id_and_apple_notarization"]["status"], "skipped")
            with patch.object(installer, "run_check", return_value={"status": "partial"}):
                self.assertFalse(installer.report()["offline_ready"])
