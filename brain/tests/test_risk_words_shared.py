"""Shared Swift/Python risk-word parity, multilingual Stop/corrections, and partial preview tests."""

from __future__ import annotations

import asyncio
import json
import math
import struct
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "brain" / "src"))

from canopy_brain.audio import STTResult
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.audio.utterance import VoiceContext, VoiceIntentKind, classify_utterance
from canopy_brain.commands import Command, CommandKind
from canopy_brain.decider import HIGH_RISK_TEXT_RE
from canopy_brain.guardrails import VoiceEvidence
from canopy_brain.live import LiveSession
from canopy_brain.multilingual import ambiguous_relative_date, correction_date, is_urgent_stop
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.risk_words import is_consequential_request, matches_confirm_label, risk_category
from canopy_brain.safety import CONFIRM_ELEMENT_LABELS, SafetyDecision, SafetyGate

FIXTURE_PATH = REPO_ROOT / "protocol" / "risk-words-v1.json"
QUIET = VoiceEvidence(confidence=0.99, speech_rms=0.15, noise_floor_rms=0.008)
WAKE = VoiceContext(evidence=QUIET)
EDIT = VoiceContext(evidence=QUIET, dictating=True, focused_editor="notes:document:body")
ACTIVE = VoiceContext(evidence=QUIET, push_to_talk=True, active_goal=True)
NOTE = struct.pack("<480h", *(int(14000 * math.sin(i * math.pi / 40)) for i in range(480)))
SENTENCE = NOTE * 10 + bytes(960) * 26


class TestSharedRiskWords(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.fixture = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))

    def test_every_ask_case_triggers_python_risk_and_safety_gate(self) -> None:
        gate = SafetyGate(confirmations_enabled=True, drive_consent=True,
                          target_app="com.example.app", general=True)
        for case in self.fixture["ask_cases"]:
            text = case["text"]
            with self.subTest(id=case["id"], text=text):
                self.assertIsNotNone(risk_category(text))
                self.assertTrue(matches_confirm_label(text))
                self.assertTrue(is_consequential_request(text))
                self.assertTrue(CONFIRM_ELEMENT_LABELS.search(text))
                self.assertTrue(HIGH_RISK_TEXT_RE.search(text))
                el = AXElement(1, "AXButton", text, (0, 0, 80, 32), True, False, False)
                cmd = Command(CommandKind.AX_PRESS, raw="ax_press 1", args={"target": text}, element_ref=1)
                assessment = gate.evaluate(cmd, mode=ExecutionMode.DRIVE, elements={1: el},
                                           active_app="com.example.app")
                self.assertEqual(assessment.decision, SafetyDecision.CONFIRM)

    def test_every_ask_case_asks_in_writing_for_voice_commands(self) -> None:
        for case in self.fixture["ask_cases"]:
            text = case["text"]
            with self.subTest(id=case["id"], text=text):
                intent = classify_utterance(f"Canopy, {text}", WAKE)
                # Standalone stop-like labels (e.g. "bandh karo") interrupt instead of acting.
                self.assertIn(intent.kind, (VoiceIntentKind.WRITTEN_CONFIRMATION, VoiceIntentKind.URGENT_STOP))
                self.assertIsNone(intent.payload)

    def test_safe_labels_do_not_match_risk_words(self) -> None:
        for label in self.fixture["safe_labels"]:
            with self.subTest(label=label):
                self.assertFalse(matches_confirm_label(label))
                self.assertIsNone(risk_category(label))

    def test_supported_clear_overlay_close_app_and_lesson_turns_route(self) -> None:
        for utterance, expected_reason in (
            ("Canopy, clear overlay", "desktop_command"),
            ("Canopy, close Safari", "desktop_command"),
            ("Canopy, Safari band karo", "desktop_command"),
            ("कैनोपी, सफारी बंद करो", "desktop_command"),
            ("Canopy, find my train booking", "desktop_command"),
            ("Canopy, search for order status", "desktop_command"),
            ("Canopy, read the payment receipt", "desktop_command"),
            ("Canopy, teach me how to remove the background in Photoshop", "lesson"),
        ):
            with self.subTest(utterance=utterance):
                intent = classify_utterance(utterance, WAKE)
                self.assertEqual(intent.kind, VoiceIntentKind.DESKTOP_COMMAND)
                self.assertEqual(intent.reason, expected_reason)

        # Harmless + risky combined, credential reads, risky targets, and unsure phrases all ask in writing.
        for blocked in (
            "Canopy, find my train booking and delete it",
            "Canopy, find my password",
            "Canopy, show OTP",
            "Canopy, read my UPI PIN",
            "Canopy, close Safari and delete everything",
            "Canopy, Safari band karo aur sab delete karo",
            "कैनोपी, सफारी बंद करो और सब हटा दो",
            "Canopy, maybe close Safari",
            "Canopy, shayad Safari band karo",
            "कैनोपी, शायद सफारी बंद करो",
            "Canopy, account band karo",
            "Canopy, my account band karo",
            "Canopy, payment band karo",
            "कैनोपी, खाता बंद करो",
            "Canopy, clear all files",
            "Canopy, clear trash",
        ):
            with self.subTest(blocked=blocked):
                intent = classify_utterance(blocked, WAKE)
                self.assertEqual(intent.kind, VoiceIntentKind.WRITTEN_CONFIRMATION)
                self.assertIsNone(intent.payload)


class TestReadOnlyRequestsWithRiskSubjects(unittest.TestCase):
    def assert_routes(self, utterances: tuple[str, ...]) -> None:
        for utterance in utterances:
            with self.subTest(utterance=utterance):
                intent = classify_utterance(utterance, WAKE)
                self.assertEqual(intent.kind, VoiceIntentKind.DESKTOP_COMMAND)
                self.assertEqual(intent.reason, "desktop_command")

    def assert_asks(self, utterances: tuple[str, ...]) -> None:
        for utterance in utterances:
            with self.subTest(utterance=utterance):
                intent = classify_utterance(utterance, WAKE)
                self.assertEqual(intent.kind, VoiceIntentKind.WRITTEN_CONFIRMATION)
                self.assertEqual(intent.reason, "requires_written_confirmation")
                self.assertIsNone(intent.payload)

    def test_english_read_requests_run(self) -> None:
        self.assert_routes((
            "Canopy, show my order status",
            "Canopy, read the payment receipt",
            "Canopy, open the payment receipt",
        ))

    def test_hindi_read_requests_run_in_either_word_order(self) -> None:
        self.assert_routes((
            "कैनोपी, ऑर्डर स्टेटस दिखाओ",
            "कैनोपी, पेमेंट रसीद खोलो",
            "कैनोपी, पेमेंट रसीद खोल दो",
            "कैनोपी, ट्रेन बुकिंग खोजो",
            "कैनोपी, ट्रेन बुकिंग ढूँढो",
            "कैनोपी, ट्रेन बुकिंग ढूंढो",
            "कैनोपी, पेमेंट हिस्ट्री स्क्रॉल करो",
            "कैनोपी, दिखाओ ऑर्डर स्टेटस",
        ))

    def test_hinglish_read_requests_run_in_either_word_order(self) -> None:
        self.assert_routes((
            "Canopy, order status dikhao",
            "Canopy, payment receipt खोलो",
            "Canopy, payment receipt kholo",
            "Canopy, payment receipt khol do",
            "Canopy, train booking khojo",
            "Canopy, train booking dhundho",
            "Canopy, payment history Scroll Karo",
            "Canopy, dikhao order status",
        ))

    def test_guards_still_ask_in_all_three_languages(self) -> None:
        self.assert_asks((
            # Send or delete carried by the object, including behind an earlier pay word.
            "Canopy, show the delete payment button",
            "Canopy, open send money",
            "Canopy, payment karke receipt bhejne wala button dikhao",
            "Canopy, order delete karke status dikhao",
            "Canopy, paise bhej ke receipt dikhao",
            "कैनोपी, ऑर्डर हटाकर स्टेटस दिखाओ",
            "कैनोपी, पैसे भेज के रसीद दिखाओ",
            # Chained actions without a conjunction.
            "Canopy, payment karke receipt dikhao",
            "Canopy, payment karke scroll karo",
            "कैनोपी, पेमेंट करके रसीद दिखाओ",
            # Compound.
            "Canopy, order status dikhao aur payment karo",
            "कैनोपी, ऑर्डर स्टेटस दिखाओ और पेमेंट करो",
            # Negation anywhere before the closing verb.
            "Canopy, order status mat dikhao",
            "Canopy, payment receipt nahi kholo",
            "कैनोपी, ऑर्डर स्टेटस मत दिखाओ",
            # Credentials.
            "Canopy, UPI PIN dikhao",
            "Canopy, password kholo",
            "कैनोपी, ओटीपी दिखाओ",
        ))


class TestMultilingualStopsAndCorrections(unittest.TestCase):
    def test_expanded_stop_variants_match_in_all_three_scripts(self) -> None:
        for phrase in (
            "stop it", "stop that", "stop karo", "abort karo",
            "bandh karo", "bandh kar do", "ruk ja", "ruk jaa", "roko roko", "rokiye",
            "mat karo", "mat kar", "nahi, band karo", "nahi, bandh karo", "nahi, ruko",
            "bas kar", "chhod",
            "स्टॉप", "कैंसल", "कैंसल करो", "बन्द करो", "बन्द कर दो", "बंद कीजिए",
            "बन्द कीजिए", "रोक दीजिए", "रोको रोको", "रुक जा", "रद करो", "छोड़ो",
            "मत करो", "बस कर", "नहीं, बंद करो", "नहीं, बन्द करो", "सुनना बन्द करो",
        ):
            with self.subTest(phrase=phrase):
                self.assertTrue(is_urgent_stop(phrase))

    def test_false_triggers_inside_dictation_and_negations_do_not_stop(self) -> None:
        for phrase in (
            "Dictate stop", "Type ruko", "Type band karo", "Type nahi, kal wala",
            "लिखो बंद करो", "लिखो रुको", "लिखो नहीं, कल वाला",
            "Likho band karo aur ruko", "Likho nahi, kal wala",
            "She said ruko", "He wrote band karo", "Don't stop",
            "Ruko mat", "रुको मत", "Band mat karo", "बंद मत करो",
            "Actually I like band karo", "Bus stop pe milna",
        ):
            with self.subTest(phrase=phrase):
                self.assertFalse(is_urgent_stop(phrase))

    def test_dictation_preserves_risky_and_stop_words_without_triggering(self) -> None:
        for text, expected in (
            ("Canopy, dictate stop and band karo", "stop and band karo"),
            ("Canopy, likho nahi, kal wala", "nahi, kal wala"),
            ("कैनोपी, लिखो बंद करो और रुको", "बंद करो और रुको"),
            ("Canopy, dictate actually, yesterday", "actually, yesterday"),
        ):
            with self.subTest(text=text):
                intent = classify_utterance(text, EDIT)
                self.assertEqual(intent.kind, VoiceIntentKind.DICTATION)
                self.assertEqual(intent.payload, expected)

    def test_relative_date_corrections_in_english_hindi_and_hinglish(self) -> None:
        expected_cases = [
            ("actually, yesterday", "Yesterday"),
            ("actually, yesterday's", "Yesterday"),
            ("actually, tomorrow", "Tomorrow"),
            ("make it tomorrow instead", "Tomorrow"),
            ("actually, today", "Today"),
            ("use today instead", "Today"),
            ("nahi, aaj wala", "Today"),
            ("aaj ka kar do", "Today"),
            ("नहीं, आज वाला", "Today"),
            ("nahi, beete kal wala", "Yesterday"),
            ("नहीं, बीते कल वाला", "Yesterday"),
            ("nahi, aane wale kal ka", "Tomorrow"),
            ("नहीं, आने वाले कल का", "Tomorrow"),
            ("nahi, beete parso wala", "Day before yesterday"),
            ("नहीं, बीते परसों वाला", "Day before yesterday"),
            ("nahi, aane wale parso ka", "Day after tomorrow"),
            ("नहीं, आने वाले परसों का", "Day after tomorrow"),
        ]
        for text, expected_date in expected_cases:
            with self.subTest(text=text):
                self.assertEqual(correction_date(text), expected_date)
                intent = classify_utterance(text, ACTIVE)
                self.assertEqual(intent.kind, VoiceIntentKind.GOAL_CORRECTION)
                self.assertEqual(intent.payload, expected_date)

        # Unsettled 'kal' / 'parso' must never insert the literal word as a date — ask instead.
        for ambiguous, expected_word in (
            ("nahi, kal wala", "kal"),
            ("nahin, kal wala", "kal"),
            ("nahi, kal ka", "kal"),
            ("kal wala kar do", "kal"),
            ("darasal, kal wala", "kal"),
            ("नहीं, कल वाला", "kal"),
            ("नहीं, कल का", "kal"),
            ("कल वाला कर दो", "kal"),
            ("दरअसल, कल वाला", "kal"),
            ("parso wala kar do", "parso"),
            ("परसों का कर दो", "parso"),
        ):
            with self.subTest(ambiguous=ambiguous):
                self.assertIsNone(correction_date(ambiguous))
                self.assertEqual(ambiguous_relative_date(ambiguous), expected_word)
                intent = classify_utterance(ambiguous, ACTIVE)
                self.assertEqual(intent.kind, VoiceIntentKind.WRITTEN_CONFIRMATION)
                self.assertEqual(intent.reason, "ambiguous_relative_date")
                self.assertIsNone(intent.payload)
                self.assertTrue(intent.written_reply)

    def test_dictated_or_casual_date_words_do_not_trigger_correction(self) -> None:
        for text in (
            "kal", "today", "tomorrow", "yesterday", "कल",
            "I will visit tomorrow", "meeting kal hai", "actually I am fine",
            "nahi, theek hai", "नहीं, ठीक है।",
            "Canopy, nahi, kal file delete karo",
        ):
            with self.subTest(text=text):
                self.assertIsNone(correction_date(text))


class TestVoicePartialPreview(unittest.IsolatedAsyncioTestCase):
    async def test_partial_text_calls_preview_only_and_clears_on_final_stop_and_error(self) -> None:
        live = LiveSession()
        partials = asyncio.Queue()
        clears = asyncio.Queue()
        commands = asyncio.Queue()
        errors = asyncio.Queue()
        dictations = asyncio.Queue()
        results = iter([
            STTResult("  Canopy, open   Safari  ", "en", 1.0, "fake", partial=True, confidence=0.99),
            STTResult("Canopy, open Safari", "en", 1.0, "fake", partial=False, confidence=0.99),
            STTResult("Canopy, open", "en", 1.0, "fake", partial=True, confidence=0.99),
            STTResult("Stop", "en", 1.0, "fake", partial=True, confidence=None),
        ])

        class PartialSTT:
            async def transcribe(self, pcm16: bytes, *, sample_rate: int, language_hint: str) -> STTResult:
                return next(results)

        voice = VoiceInput(
            live,
            stt=PartialSTT(),
            on_command=commands.put,
            on_error=errors.put,
            on_interrupt=AsyncMock(),
            on_dictation=lambda t, c: dictations.put((t, c)),
            on_partial=partials.put,
            on_partial_clear=lambda: clears.put(True),
        )
        self.addAsyncCleanup(voice.stop)
        live.start()
        self.assertTrue(voice.start("en"))
        voice.feed(1, SENTENCE)
        preview = await asyncio.wait_for(partials.get(), 1.0)
        self.assertEqual(preview, "Canopy, open Safari")
        self.assertTrue(commands.empty())
        self.assertTrue(dictations.empty())
        self.assertTrue(errors.empty())
        # Final clears preview and dispatches command.
        voice.feed(2, SENTENCE)
        self.assertTrue(await asyncio.wait_for(clears.get(), 1.0))
        self.assertEqual(await asyncio.wait_for(commands.get(), 1.0), "open Safari")
        # Stop after a partial also clears preview.
        voice.feed(3, SENTENCE)
        self.assertEqual(await asyncio.wait_for(partials.get(), 1.0), "Canopy, open")
        voice.feed(4, SENTENCE)
        self.assertTrue(await asyncio.wait_for(clears.get(), 1.0))

    async def test_partial_clears_on_recognition_error(self) -> None:
        live = LiveSession()
        partials = asyncio.Queue()
        clears = asyncio.Queue()
        calls = 0

        class FailingSTT:
            async def transcribe(self, pcm16: bytes, *, sample_rate: int, language_hint: str) -> STTResult:
                nonlocal calls
                calls += 1
                if calls == 1:
                    return STTResult("Canopy, open", "en", 1.0, "fake", partial=True, confidence=0.99)
                raise RuntimeError("boom")

        voice = VoiceInput(
            live,
            stt=FailingSTT(),
            on_command=AsyncMock(),
            on_error=AsyncMock(),
            on_interrupt=AsyncMock(),
            on_partial=partials.put,
            on_partial_clear=lambda: clears.put(True),
        )
        self.addAsyncCleanup(voice.stop)
        live.start()
        self.assertTrue(voice.start("en"))
        voice.feed(1, SENTENCE)
        self.assertEqual(await asyncio.wait_for(partials.get(), 1.0), "Canopy, open")
        voice.feed(2, SENTENCE)
        self.assertTrue(await asyncio.wait_for(clears.get(), 1.0))


if __name__ == "__main__":
    unittest.main()
