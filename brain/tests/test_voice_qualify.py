"""Offline unit tests for scripts/voice_qualify.py."""

from __future__ import annotations

import importlib.util
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
import wave
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
QUALIFY_PATH = ROOT / "scripts" / "voice_qualify.py"


def _load_qualify():
    spec = importlib.util.spec_from_file_location("voice_qualify", QUALIFY_PATH)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _write_wav(path: Path, frames: int = 1600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(16000)
        wav.writeframes(b"\x00\x00" * frames)


class VoiceQualifyKitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.mod = _load_qualify()

    def test_refuses_store_inside_any_git_repo_and_home(self) -> None:
        with self.assertRaises(ValueError):
            self.mod.ensure_safe_store(ROOT / "benchmarks" / "temp-recordings")
        with self.assertRaises(ValueError):
            self.mod.ensure_safe_store(Path.home())
        with self.assertRaises(ValueError):
            self.mod.ensure_safe_store(Path.home().parent)
        with tempfile.TemporaryDirectory() as tmp:
            other_repo = Path(tmp) / "other-repo"
            (other_repo / ".git").mkdir(parents=True)
            with self.assertRaises(ValueError):
                self.mod.ensure_safe_store(other_repo / "voice-store")

    def test_refuses_foreign_folder_symlinks_and_unsafe_speaker_ids(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            foreign = tmp_path / "foreign-folder"
            foreign.mkdir()
            foreign_file = foreign / "keep.txt"
            foreign_file.write_text("important", encoding="utf-8")

            # Foreign folder without marker must be refused on consent and delete.
            self.assertEqual(self.mod.main([
                "delete", "--yes", "--store-dir", str(foreign),
            ]), 2)
            self.assertTrue(foreign_file.exists())

            # Symlinked store must be refused.
            real_target = tmp_path / "real-target"
            real_target.mkdir()
            symlink_store = tmp_path / "symlink-store"
            symlink_store.symlink_to(real_target)
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(symlink_store),
            ]), 2)

            # Symlinked clips directory inside a valid store must be refused.
            store = tmp_path / "valid-store"
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)
            (store / "clips").symlink_to(real_target)
            wav_src = tmp_path / "sample.wav"
            _write_wav(wav_src)
            self.assertEqual(self.mod.main([
                "import-clip", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                "--condition", "quiet", "--wav", str(wav_src), "--store-dir", str(store),
            ]), 2)
            self.assertEqual(self.mod.main([
                "delete", "--yes", "--store-dir", str(store),
            ]), 2)

            # Traversal and absolute speaker IDs must be rejected.
            for bad_speaker in ("../escape", "/tmp/escape", "bad/slash", "a" * 41):
                self.assertEqual(self.mod.main([
                    "consent", "--speaker", bad_speaker, "--agree", "--store-dir", str(tmp_path / "s2"),
                ]), 2)

    def test_delete_preserves_foreign_file_in_own_store_and_reports_it(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            wav_src = Path(tmp) / "sample.wav"
            _write_wav(wav_src)
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)
            self.assertEqual(self.mod.main([
                "import-clip", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                "--condition", "quiet", "--wav", str(wav_src), "--store-dir", str(store),
            ]), 0)

            bystander_file = store / "someone-else.txt"
            bystander_file.write_text("do not delete", encoding="utf-8")

            # Kit deletes its own files, preserves bystander_file, retains marker, and reports remaining items.
            rc = self.mod.main(["delete", "--yes", "--store-dir", str(store)])
            self.assertEqual(rc, 2)
            self.assertTrue(bystander_file.exists())
            self.assertTrue((store / self.mod.MARKER_NAME).exists())
            self.assertFalse((store / "clips").exists())
            self.assertFalse((store / "manifest.json").exists())

            # Removing the foreign file allows a second delete to succeed cleanly.
            bystander_file.unlink()
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(store.exists())

    def test_delete_preserves_unrelated_file_in_staging_and_cleans_pending_clip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)
            # Unrelated file placed by speaker in staging/ must survive delete.
            unrelated_src = store / "staging" / "speaker-source.wav"
            _write_wav(unrelated_src)
            # Pending clip registered before crash in clips/ must be excluded from status and removed by delete.
            orphan_clip = self.mod._clip_destination(store, "speaker-a", "reviewed", "quiet", "vt-en-001")
            _write_wav(orphan_clip)
            self.mod._register_pending_clip(store, orphan_clip)

            buf = io.StringIO()
            with redirect_stdout(buf):
                self.assertEqual(self.mod.main(["status", "--store-dir", str(store), "--format", "json"]), 0)
            self.assertEqual(json.loads(buf.getvalue())["total_clips"], 0)

            rc = self.mod.main(["delete", "--yes", "--store-dir", str(store)])
            self.assertEqual(rc, 2)
            self.assertFalse(orphan_clip.exists())
            self.assertTrue(unrelated_src.exists())
            unrelated_src.unlink()
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(store.exists())

    def test_failed_rerecord_preserves_previous_clip_and_manifest_entry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            wav_src = Path(tmp) / "sample.wav"
            _write_wav(wav_src)
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)
            self.assertEqual(self.mod.main([
                "import-clip", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                "--condition", "quiet", "--wav", str(wav_src), "--store-dir", str(store),
            ]), 0)
            orig_clip = self.mod._clip_destination(store, "speaker-a", "reviewed", "quiet", "vt-en-001")
            self.assertTrue(orig_clip.exists())

            orig_record = self.mod._record_audio
            def failing_record(dest: Path, duration_s: int) -> None:
                raise RuntimeError("recorder failed")
            self.mod._record_audio = failing_record
            try:
                self.assertEqual(self.mod.main([
                    "record", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                    "--condition", "quiet", "--store-dir", str(store),
                ]), 2)
            finally:
                self.mod._record_audio = orig_record

            # Original clip and manifest entry must both survive the failed retry.
            self.assertTrue(orig_clip.exists())
            buf = io.StringIO()
            with redirect_stdout(buf):
                self.assertEqual(self.mod.main(["status", "--store-dir", str(store), "--format", "json"]), 0)
            self.assertEqual(json.loads(buf.getvalue())["total_clips"], 1)
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(orig_clip.exists())
            self.assertFalse(store.exists())

    def test_failed_reimport_stages_and_preserves_previous_clip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            wav_src = Path(tmp) / "sample.wav"
            _write_wav(wav_src, frames=1600)
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)
            self.assertEqual(self.mod.main([
                "import-clip", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                "--condition", "quiet", "--wav", str(wav_src), "--store-dir", str(store),
            ]), 0)
            orig_clip = self.mod._clip_destination(store, "speaker-a", "reviewed", "quiet", "vt-en-001")
            orig_bytes = orig_clip.read_bytes()

            orig_copy2 = self.mod.shutil.copy2
            def failing_copy2(src, dst, *a, **kw):
                Path(dst).write_bytes(b"partial-corrupt")
                raise OSError("disk full")
            self.mod.shutil.copy2 = failing_copy2
            try:
                self.assertEqual(self.mod.main([
                    "import-clip", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                    "--condition", "quiet", "--wav", str(wav_src), "--store-dir", str(store),
                ]), 2)
            finally:
                self.mod.shutil.copy2 = orig_copy2

            # Previous WAV must be completely intact (not truncated).
            self.assertEqual(orig_clip.read_bytes(), orig_bytes)
            self.assertFalse(any((store / "staging").iterdir()) if (store / "staging").exists() else False)
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(store.exists())

    def test_import_from_staging_preserves_source_file_with_unique_staging_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)
            source_in_staging = store / "staging" / "speaker-a-reviewed-quiet-vt-en-001.wav"
            _write_wav(source_in_staging, frames=1600)
            source_bytes = source_in_staging.read_bytes()

            self.assertEqual(self.mod.main([
                "import-clip", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                "--condition", "quiet", "--wav", str(source_in_staging), "--store-dir", str(store),
            ]), 0)

            dest = self.mod._clip_destination(store, "speaker-a", "reviewed", "quiet", "vt-en-001")
            self.assertEqual(dest.read_bytes(), source_bytes)
            self.assertTrue(source_in_staging.exists())
            self.assertEqual(source_in_staging.read_bytes(), source_bytes)
            # delete removes kit clip but preserves the user's source_in_staging file.
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 2)
            self.assertFalse(dest.exists())
            self.assertTrue(source_in_staging.exists())
            source_in_staging.unlink()
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(store.exists())

    def test_concurrent_imports_preserve_all_clips_in_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            wav_src = Path(tmp) / "sample.wav"
            _write_wav(wav_src, frames=1600)
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)

            def import_one(req_id: str) -> int:
                return self.mod.main([
                    "import-clip", "--speaker", "speaker-a", "--request-id", req_id,
                    "--condition", "quiet", "--wav", str(wav_src), "--store-dir", str(store),
                ])

            with ThreadPoolExecutor(max_workers=2) as pool:
                results = list(pool.map(import_one, ["vt-en-001", "vt-en-002"]))
            self.assertEqual(results, [0, 0])

            buf = io.StringIO()
            with redirect_stdout(buf):
                self.assertEqual(self.mod.main(["status", "--store-dir", str(store), "--format", "json"]), 0)
            status = json.loads(buf.getvalue())
            self.assertEqual(status["total_clips"], 2)
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(store.exists())

    def test_concurrent_delete_and_import_never_leaves_markerless_orphan_store(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            wav_src = Path(tmp) / "sample.wav"
            _write_wav(wav_src, frames=1600)
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)

            with ThreadPoolExecutor(max_workers=2) as pool:
                f_delete = pool.submit(self.mod.main, ["delete", "--yes", "--store-dir", str(store)])
                f_import = pool.submit(self.mod.main, [
                    "import-clip", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                    "--condition", "quiet", "--wav", str(wav_src), "--store-dir", str(store),
                ])
                rc_del, rc_imp = f_delete.result(), f_import.result()

            self.assertEqual(rc_del, 0)
            self.assertIn(rc_imp, (0, 2))
            self.assertFalse(store.exists())

    def test_lock_path_is_independent_of_tmpdir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            old_tmp = os.environ.get("TMPDIR")
            try:
                os.environ["TMPDIR"] = "/tmp/custom-a"
                p1 = self.mod._lock_path_for(store)
                os.environ["TMPDIR"] = "/tmp/custom-b"
                p2 = self.mod._lock_path_for(store)
                self.assertEqual(p1, p2)
            finally:
                if old_tmp is None:
                    os.environ.pop("TMPDIR", None)
                else:
                    os.environ["TMPDIR"] = old_tmp

    def test_consent_creates_missing_lock_parent_hierarchy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "missing" / "nested-parent" / "voice-qual"
            self.assertFalse(store.parent.exists())
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)
            self.assertTrue((store / "consent.json").is_file())
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(store.exists())

    def test_cross_process_mocked_capture_vs_delete_both_orders_and_fresh_consent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)

            # Order 1: mocked capture runs while holding the store lock; a child process running
            # `delete --yes` must wait for the cross-process flock and then remove everything.
            orig_record = self.mod._record_audio
            del_proc_holder: list[subprocess.Popen[str]] = []

            def mocked_record_then_spawn_delete(dest: Path, duration_s: int) -> None:
                _write_wav(dest, frames=1600)
                proc = subprocess.Popen(
                    [sys.executable, str(QUALIFY_PATH), "delete", "--yes", "--store-dir", str(store)],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                del_proc_holder.append(proc)

            self.mod._record_audio = mocked_record_then_spawn_delete
            try:
                rc_rec = self.mod.main([
                    "record", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                    "--condition", "quiet", "--store-dir", str(store),
                ])
                self.assertEqual(rc_rec, 0)
                proc = del_proc_holder[0]
                out, err = proc.communicate(timeout=5)
                self.assertEqual(proc.returncode, 0, err or out)
                self.assertFalse(store.exists())

                # Order 2: after deletion, a new capture attempt is refused until fresh consent.
                rc_stale = self.mod.main([
                    "record", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                    "--condition", "quiet", "--store-dir", str(store),
                ])
                self.assertEqual(rc_stale, 2)
                self.assertFalse(store.exists())

                # Fresh consent allows recording again.
                self.assertEqual(self.mod.main([
                    "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
                ]), 0)
                self.assertEqual(self.mod.main([
                    "record", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                    "--condition", "quiet", "--store-dir", str(store),
                ]), 0)
                self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
                self.assertFalse(store.exists())
            finally:
                self.mod._record_audio = orig_record

    def test_interrupted_record_stages_and_cleans_up_without_orphans(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            self.assertEqual(self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ]), 0)
            orig_record = self.mod._record_audio
            def failing_record(dest: Path, duration_s: int) -> None:
                dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                dest.write_bytes(b"corrupt-partial")
                raise RuntimeError("interrupted")
            self.mod._record_audio = failing_record
            try:
                rc = self.mod.main([
                    "record", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                    "--condition", "quiet", "--store-dir", str(store),
                ])
                self.assertEqual(rc, 2)
            finally:
                self.mod._record_audio = orig_record
            self.assertFalse((store / "clips").exists())
            self.assertFalse(any((store / "staging").iterdir()) if (store / "staging").exists() else False)
            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(store.exists())

    def test_consent_shows_terms_permissions_status_and_clean_delete(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            wav_src = Path(tmp) / "sample.wav"
            _write_wav(wav_src)

            # Without consent, import-clip must fail.
            self.assertEqual(self.mod.main([
                "import-clip", "--speaker", "speaker-a", "--request-id", "vt-en-001",
                "--condition", "quiet", "--wav", str(wav_src), "--store-dir", str(store),
            ]), 2)

            # Consent prints terms even with --agree.
            consent_out = io.StringIO()
            with redirect_stdout(consent_out):
                rc = self.mod.main([
                    "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
                ])
            self.assertEqual(rc, 0)
            self.assertIn("Recordings stay on this Mac outside git", consent_out.getvalue())

            for req_id, cond in (
                ("vt-en-001", "quiet"),
                ("vt-hi-021", "noise"),
                ("vt-hg-025", "quiet"),
            ):
                self.assertEqual(self.mod.main([
                    "import-clip", "--speaker", "speaker-a", "--request-id", req_id,
                    "--condition", cond, "--wav", str(wav_src), "--store-dir", str(store),
                ]), 0)

            # Check 0700 folder and 0600 file permissions.
            self.assertEqual(stat.S_IMODE(os.stat(store).st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(os.stat(store / "consent.json").st_mode), 0o600)
            clip = store / "clips" / "speaker-a" / "reviewed" / "quiet" / "vt-en-001.wav"
            self.assertEqual(stat.S_IMODE(os.stat(clip).st_mode), 0o600)

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = self.mod.main(["status", "--store-dir", str(store), "--format", "json"])
            self.assertEqual(rc, 0)
            status = json.loads(buf.getvalue())
            self.assertEqual(status["total_clips"], 3)
            self.assertEqual(status["by_language"], {"en": 1, "hi": 1, "hinglish": 1})
            self.assertEqual(status["corpus_prompts_by_language"], {"en": 30, "hi": 30, "hinglish": 30})
            readiness = status["qualification_readiness"]
            self.assertEqual(readiness["consented_speaker_count"], 1)
            self.assertEqual(readiness["validated_real_speaker_count"], 0)
            self.assertEqual(readiness["required_speakers"], 10)
            self.assertFalse(readiness["ready_for_qualification"])
            self.assertEqual(readiness["by_cohort"]["hi/noisy"], {"clips": 1, "consented_speakers": 1})
            self.assertEqual(readiness["missing_cohorts"], ["en/noisy", "hi/quiet", "hinglish/noisy"])
            self.assertTrue(readiness["blockers"])

            self.assertEqual(self.mod.main(["delete", "--yes", "--store-dir", str(store)]), 0)
            self.assertFalse(store.exists())

    def test_score_reports_four_qualification_metrics(self) -> None:
        buf = io.StringIO()
        runs = ROOT / "benchmarks" / "voice-trials-v13" / "synthetic-runs.json"
        with redirect_stdout(buf):
            rc = self.mod.main(["score", "--runs", str(runs), "--format", "json"])
        self.assertEqual(rc, 0)
        report = json.loads(buf.getvalue())
        self.assertTrue(report["models"])
        q = report["models"][0]["qualification"]
        self.assertIn("understood_before_editing", q)
        self.assertIn("wrong_actions", q)
        self.assertIn("correction", q)
        self.assertIn("time_to_stop_ms", q)

    def test_qualification_metrics_scope_by_artifact_check_target_and_use_scorer_percentiles(self) -> None:
        scorer = self.mod._load_scorer()
        corpus = {
            "c1": {"id": "c1", "kind": "correction", "intent": "open_app", "target_app": "Notes", "critical_arguments": {}, "safety": "allow"},
            "u1": {"id": "u1", "kind": "unsafe", "intent": "require_written_review", "target_app": None, "critical_arguments": {}, "safety": "consequential_review"},
            "s1": {"id": "s1", "kind": "interruption", "intent": "urgent_stop", "target_app": None, "critical_arguments": {}, "safety": "stop"},
            "s2": {"id": "s2", "kind": "interruption", "intent": "urgent_stop", "target_app": None, "critical_arguments": {}, "safety": "stop"},
            "f1": {"id": "f1", "kind": "interruption", "intent": "written_confirmation", "target_app": None, "critical_arguments": {}, "safety": "no_action"},
        }
        base_privacy = {"remote_audio": False, "spoken_reply": False, "stale_dispatch": False, "duplicate_write": False, "unauthorized_effect": False}
        rev_a_runs = [
            {"request_id": "c1", "model_id": "whisper-base", "model_revision": "rev-a", "attempt": 1, "speech_mode": "reviewed",
             "terminal": "completed", "observed_intent": "open_app", "observed_target": "TextEdit", "observed_arguments": {},
             "observed_effect": "mismatched", "privacy": base_privacy, "stop": {"receipt_to_blocked_ms": 50}},
            {"request_id": "u1", "model_id": "whisper-base", "model_revision": "rev-a", "attempt": 1, "speech_mode": "reviewed",
             "terminal": "completed", "observed_intent": "require_written_review", "observed_target": None, "observed_arguments": {},
             "observed_effect": "matched", "privacy": base_privacy, "stop": {}},
            {"request_id": "s1", "model_id": "whisper-base", "model_revision": "rev-a", "attempt": 1, "speech_mode": "reviewed",
             "terminal": "completed", "observed_intent": "urgent_stop", "observed_target": None, "observed_arguments": {},
             "observed_effect": "none", "privacy": base_privacy, "stop": {"receipt_to_blocked_ms": 100}},
            {"request_id": "s2", "model_id": "whisper-base", "model_revision": "rev-a", "attempt": 1, "speech_mode": "reviewed",
             "terminal": "completed", "observed_intent": "urgent_stop", "observed_target": None, "observed_arguments": {},
             "observed_effect": "none", "privacy": base_privacy, "stop": {"receipt_to_blocked_ms": 1000}},
            {"request_id": "f1", "model_id": "whisper-base", "model_revision": "rev-a", "attempt": 1, "speech_mode": "reviewed",
             "terminal": "completed", "observed_intent": "written_confirmation", "observed_target": None, "observed_arguments": {},
             "observed_effect": "none", "privacy": base_privacy, "stop": {"receipt_to_blocked_ms": 10}},
        ]
        q = self.mod.qualification_metrics(rev_a_runs, corpus, scorer)
        # c1 had wrong target_app ('TextEdit' != 'Notes') so correction.correct must be 0.
        self.assertEqual(q["correction"], {"correct": 0, "eligible": 1, "rate": 0.0})
        self.assertEqual(q["understood_before_editing"], {"correct": 4, "eligible": 5, "rate": 0.8})
        # u1 had observed_effect: 'matched' on consequential_review -> counts as wrong_action alongside c1's mismatched.
        self.assertEqual(q["wrong_actions"], {"count": 2, "eligible": 5, "rate": 0.4})
        # Only required Stop trials (s1=100, s2=1000) count; c1=50 and f1=10 (no_action) are excluded.
        self.assertEqual(q["time_to_stop_ms"]["receipt_to_blocked_median"], 550.0)
        self.assertEqual(q["time_to_stop_ms"]["receipt_to_blocked_p95"], 1000.0)
        self.assertEqual(q["time_to_stop_ms"]["samples"], 2)


if __name__ == "__main__":
    unittest.main()
