"""Offline unit tests for scripts/voice_qualify.py."""

from __future__ import annotations

import importlib.util
import io
import json
import os
import stat
import tempfile
import unittest
import wave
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

            # Kit deletes its own files, preserves bystander_file, and reports remaining items.
            rc = self.mod.main(["delete", "--yes", "--store-dir", str(store)])
            self.assertEqual(rc, 2)
            self.assertTrue(bystander_file.exists())
            self.assertFalse((store / "clips").exists())
            self.assertFalse((store / "manifest.json").exists())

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


if __name__ == "__main__":
    unittest.main()
