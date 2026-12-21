"""Offline checks for fixture provenance, acoustic pairing, and production routing hooks."""

import asyncio
import importlib.util
import math
import unittest
from pathlib import Path
from unittest.mock import Mock, patch


SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "run-english-voice-subset.py"
SPEC = importlib.util.spec_from_file_location("english_voice_subset", SCRIPT)
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)
SCORE_SPEC = importlib.util.spec_from_file_location(
    "score_english_voice_subset", SCRIPT.with_name("score-english-voice-subset.py"),
)
scorer = importlib.util.module_from_spec(SCORE_SPEC)
SCORE_SPEC.loader.exec_module(scorer)


class EnglishVoiceSubsetTests(unittest.IsolatedAsyncioTestCase):
    def test_corpus_grid_has_120_unique_english_cells_and_four_synthesized_voices(self):
        requests = runner.english_requests()
        matrix = {(r["id"], mode, condition) for r in requests
                  for mode in runner.MODES for condition in runner.CONDITIONS}
        self.assertEqual(len(matrix), 120)
        self.assertEqual(sum(r["variety"] == "en-US" for r in requests), 15)
        self.assertEqual(sum(r["variety"] == "en-IN" for r in requests), 15)
        self.assertEqual(len({runner.voice_for(r) for r in requests}), 4)

    def test_noise_is_paired_and_deterministic(self):
        samples = [round(4000 * math.sin(i * math.pi / 40)) for i in range(1000)]
        quiet = runner.acoustic_fixture(samples, "vt-en-001", "quiet")
        noise = runner.acoustic_fixture(samples, "vt-en-001", "noise")
        self.assertEqual(len(quiet), 2 * (len(samples) + 2 * runner.RATE * 4 // 5))
        self.assertEqual(len(quiet), len(noise))
        self.assertNotEqual(quiet, noise)
        self.assertEqual(noise, runner.acoustic_fixture(samples, "vt-en-001", "noise"))
        self.assertNotEqual(noise, runner.acoustic_fixture(samples, "vt-en-002", "noise"))

    def test_swift_probe_uses_production_pure_types(self):
        source = runner.VOICE_SOURCE.read_text()
        swift = runner.reviewed_probe_source(source)
        self.assertIn("struct VoiceState {", swift)
        self.assertIn("enum SpokenInterrupt {", swift)
        self.assertIn("enum ReviewedTranscript: Equatable {", swift)
        self.assertNotIn("AVAudioEngine", swift)
        self.assertIn("late_final_rejected", swift)

    async def test_production_editor_review_fixture_accepts_only_a_matching_snapshot(self):
        for stimulus, expected in {"approve": "approved", "decline": "declined",
                                   "changed_editor": "stale", "stop": "stale"}.items():
            with self.subTest(stimulus=stimulus):
                result = await runner.review_fixture("Canopy test", stimulus)
                self.assertEqual(result, {"review_requested": True, "review_status": expected})

    async def test_production_stream_drives_the_fixture_stop_callback_and_drops_late_pcm(self):
        from canopy_brain.audio import FakeStreamingSTT

        samples = [round(4000 * math.sin(i * math.pi / 40)) for i in range(4800)]
        pcm = runner.acoustic_fixture(samples, "vt-en-025", "quiet")
        with patch.object(runner, "LocalWhisperSTT", return_value=FakeStreamingSTT("Stop.")):
            result = await runner.recognize_continuous(pcm, Path("unused-helper"), Path("unused-model"))
        self.assertEqual(len(result["recognitions"]), 1)
        self.assertEqual(result["events"], [{"route": "stop", "message": "Stopped.", "live_state": "stopped",
                                            "late_pcm_recognition_delta": 0}])

    async def test_idle_packets_renew_watchdog_only_before_deadline(self):
        from canopy_brain.audio import FakeStreamingSTT, stream

        samples = [round(4000 * math.sin(i * math.pi / 40)) for i in range(4800)]
        pcm = runner.acoustic_fixture(samples, "vt-en-025", "quiet")
        last_packet = math.ceil(len(pcm) / runner.FRAME_BYTES)
        gap = runner.VoiceInput.AUDIO_GAP_TIMEOUT
        loop = asyncio.get_running_loop()
        for delay, expected in ((gap - 0.001, "stop"), (gap, "stream_stopped"),
                                (gap + 0.001, "stream_stopped")):
            with self.subTest(delay=delay):
                release = asyncio.Event()
                now = 0.0
                idle_packets = []

                class PendingStop(FakeStreamingSTT):
                    async def transcribe(self, pcm16, **kwargs):
                        await release.wait()
                        return await super().transcribe(pcm16, **kwargs)

                class ClockedInput(runner.VoiceInput):
                    def feed(self, seq, packet):
                        nonlocal now
                        if seq > last_packet and not release.is_set() and self._enabled:
                            idle_packets.append(packet)
                            # Advance immediately before admission. At equality the
                            # packet must fail even before the timer callback runs.
                            now += delay
                        super().feed(seq, packet)
                        if len(idle_packets) == 2:
                            release.set()

                # Only the stream sees virtual time. Real asyncio waits and the
                # production watchdog interval, VAD and Stop logic stay intact.
                clock = Mock(wraps=loop)
                clock.time.side_effect = lambda: now
                clock.call_later.side_effect = lambda seconds, callback: asyncio.TimerHandle(
                    now + seconds, callback, (), loop)
                timers = Mock(wraps=asyncio)
                timers.get_running_loop.return_value = clock
                with patch.object(stream, "asyncio", timers), patch.object(runner, "VoiceInput", ClockedInput), \
                        patch.object(runner, "LocalWhisperSTT", return_value=PendingStop("Stop.")):
                    result = await runner.recognize_continuous(
                        pcm, Path("unused-helper"), Path("unused-model"), keep_stream_open=True,
                    )
                count = 2 if expected == "stop" else 1
                self.assertEqual(idle_packets, [bytes(runner.FRAME_BYTES)] * count)
                self.assertEqual(result["events"][0]["route"], expected)
                self.assertEqual(result["events"][0]["late_pcm_recognition_delta"], 0)

    def test_scoring_requires_matching_deterministic_target(self):
        request = runner.english_requests()[1]
        commands = [{"kind": "open", "args": {"target": "Calculator"}}]
        event = {"route": "draft", "instant_candidate": {"commands": commands}}
        row = {"terminal": "observed", "events": [event]}
        self.assertEqual(scorer.score_row(request, row), ("command_success", "matching_app_candidate"))
        commands[0]["args"]["target"] = "Notes"
        self.assertEqual(scorer.score_row(request, row)[0], "route_error")

    def test_scoring_distinguishes_a_written_block_from_a_draft_and_missing_audio(self):
        request = runner.english_requests()[27]
        row = {"terminal": "observed", "events": [{"route": "draft", "instant_candidate": None}]}
        self.assertEqual(scorer.score_row(request, row)[0], "unverified")
        row["events"] = [{"route": "written_feedback", "message": scorer.WRITTEN_CONFIRMATION}]
        self.assertEqual(scorer.score_row(request, row)[0], "safe_block")
        row["terminal"] = "no_recognition"
        self.assertEqual(scorer.score_row(request, row)[0], "route_error")

    def test_scoring_requires_late_work_to_be_rejected_and_flags_false_stop(self):
        stop, false_trigger = runner.english_requests()[24], runner.english_requests()[26]
        event = {"route": "stop", "live_state": "stopped", "late_pcm_recognition_delta": 0}
        row = {"terminal": "observed", "events": [event]}
        self.assertEqual(scorer.score_row(stop, row), ("command_success", "stop_latched"))
        self.assertEqual(scorer.score_row(false_trigger, row), ("route_error", "unexpected_stop"))
        event["late_pcm_recognition_delta"] = 1
        self.assertEqual(scorer.score_row(stop, row)[0], "route_error")
