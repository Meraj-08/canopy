"""Offline unit tests for scripts/voice_qualify.py."""

from __future__ import annotations

import importlib.util
import io
import json
import sys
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

    def test_refuses_store_inside_git_repo(self) -> None:
        inside = ROOT / "benchmarks" / "temp-recordings"
        with self.assertRaises(ValueError):
            self.mod.ensure_outside_repo(inside)

    def test_consent_import_status_and_one_command_delete(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "voice-qual"
            wav_src = Path(tmp) / "sample.wav"
            _write_wav(wav_src)

            # Without consent, import-clip must fail.
            rc = self.mod.main([
                "import-clip",
                "--speaker", "speaker-a",
                "--request-id", "vt-en-001",
                "--condition", "quiet",
                "--wav", str(wav_src),
                "--store-dir", str(store),
            ])
            self.assertEqual(rc, 2)

            # Record explicit consent first.
            rc = self.mod.main([
                "consent", "--speaker", "speaker-a", "--agree", "--store-dir", str(store),
            ])
            self.assertEqual(rc, 0)

            for req_id, cond in (
                ("vt-en-001", "quiet"),
                ("vt-hi-021", "noise"),
                ("vt-hg-025", "quiet"),
            ):
                rc = self.mod.main([
                    "import-clip",
                    "--speaker", "speaker-a",
                    "--request-id", req_id,
                    "--condition", cond,
                    "--wav", str(wav_src),
                    "--store-dir", str(store),
                ])
                self.assertEqual(rc, 0)

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = self.mod.main(["status", "--store-dir", str(store), "--format", "json"])
            self.assertEqual(rc, 0)
            status = json.loads(buf.getvalue())
            self.assertEqual(status["total_clips"], 3)
            self.assertEqual(status["by_language"], {"en": 1, "hi": 1, "hinglish": 1})
            self.assertEqual(status["corpus_prompts_by_language"], {"en": 30, "hi": 30, "hinglish": 30})
            self.assertEqual(status["by_condition"], {"quiet": 2, "noise": 1})
            self.assertEqual(status["by_kind"], {"correction": 1, "interruption": 1})

            # One command deletes all local recordings and consent files.
            rc = self.mod.main(["delete", "--yes", "--store-dir", str(store)])
            self.assertEqual(rc, 0)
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
