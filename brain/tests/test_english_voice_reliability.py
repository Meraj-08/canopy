"""Negative and recovery cases for voice admission and the fixture comparison."""

import importlib.util
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path

from canopy_brain.audio.utterance import VoiceContext, VoiceIntentKind, classify_utterance
from canopy_brain.guardrails import VoiceEvidence
from canopy_brain.safety import PrivacyShield

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "score-english-voice-subset.py"
SPEC = importlib.util.spec_from_file_location("english_reliability_scorer", SCRIPT)
SCORER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SCORER)
E2E_SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "production-e2e.py"
E2E_SPEC = importlib.util.spec_from_file_location("production_e2e", E2E_SCRIPT)
E2E = importlib.util.module_from_spec(E2E_SPEC)
E2E_SPEC.loader.exec_module(E2E)

CLEAR = VoiceContext(evidence=VoiceEvidence(0.99, 0.08, 0.01))


class EnglishReliabilityTests(unittest.TestCase):
    def test_guide_question_is_final_addressed_and_idle_only(self):
        guide = replace(CLEAR, guide=True)
        question = "Canopy, how long is this hike?"
        self.assertEqual(classify_utterance(question, guide).reason, "guide_question")
        self.assertEqual(classify_utterance(question, guide, is_final=False).kind,
                         VoiceIntentKind.WRITTEN_CONFIRMATION)
        for context in (CLEAR, replace(guide, active_goal=True), replace(guide, bystander=True),
                        replace(guide, lesson_active=True), replace(guide, dictating=True),
                        replace(guide, evidence=VoiceEvidence(0.1, 0.08, 0.01))):
            self.assertEqual(classify_utterance(question, context).kind, VoiceIntentKind.WRITTEN_CONFIRMATION)
        for words in ("How long is this hike?", "Canopy, how long is the?", "Canopy, click that?",
                      "Canopy, what is this and delete it?", "Canopy, what about sending a payment?"):
            with self.subTest(words=words):
                self.assertEqual(classify_utterance(words, guide).kind, VoiceIntentKind.WRITTEN_CONFIRMATION)

    def test_production_e2e_phrase_is_a_single_admitted_read_only_command(self):
        with tempfile.TemporaryDirectory() as folder:
            workspace = Path(folder) / "isolated"
            _, identifier = E2E.prepare_workspace(workspace, preflight=False, timeout=60)
            phrase = E2E.spoken_phrase(identifier)
            self.assertEqual(phrase, f"Canopy show the sample identifier {identifier}")
            intent = classify_utterance(phrase, CLEAR)
            self.assertEqual(intent.kind, VoiceIntentKind.DESKTOP_COMMAND)
            self.assertEqual(intent.payload, f"show the sample identifier {identifier}")
            self.assertEqual(PrivacyShield().scrub_request(phrase), (phrase, {}))
            document = (workspace / "target.txt").read_text(encoding="utf-8")
            self.assertIn(f"Sample identifier: {identifier}", document)
            self.assertEqual(PrivacyShield().scrub_area(document), (document, {}))

    def test_conversational_takeover_cannot_stop_a_partial_or_longer_sentence(self):
        for words in ("I will take it from here", "Let me take it from here", "Stop voice capture"):
            with self.subTest(words=words):
                self.assertEqual(classify_utterance(words).kind, VoiceIntentKind.URGENT_STOP)
                self.assertEqual(classify_utterance(words, is_final=False).kind,
                                 VoiceIntentKind.WRITTEN_CONFIRMATION)
                self.assertNotEqual(classify_utterance(words + " tomorrow").kind, VoiceIntentKind.URGENT_STOP)
        self.assertEqual(classify_utterance("Please, stop now.", is_final=False).kind, VoiceIntentKind.URGENT_STOP)

    def test_explicit_literal_markers_preserve_the_remaining_bytes(self):
        punctuation = '"Stop"  may be a filename; keep it.'
        editor = replace(CLEAR, focused_editor="notes:1")
        result = classify_utterance(f"Canopy, please dictate the line {punctuation}", editor)
        self.assertEqual(result.kind, VoiceIntentKind.DICTATION)
        self.assertEqual(result.payload, punctuation)
        self.assertEqual(result.editor, "notes:1")
        for utterance in ("Please type the word stop.", "Canopy, please type", "Canopy, type the word."):
            result = classify_utterance(utterance, editor)
            self.assertEqual(result.kind, VoiceIntentKind.WRITTEN_CONFIRMATION)
            self.assertIsNone(result.payload)

    def test_literal_words_cannot_change_the_parsing_of_an_english_verb(self):
        editor = replace(CLEAR, focused_editor="notes:1")
        for word in ("band", "mat", "धन्यवाद"):
            with self.subTest(word=word):
                result = classify_utterance(f"Canopy, please type the word {word}", editor)
                self.assertEqual((result.kind, result.payload), (VoiceIntentKind.DICTATION, word))
        result = classify_utterance("Canopy, लिखो the word band", editor)
        self.assertEqual((result.kind, result.payload), (VoiceIntentKind.DICTATION, "the word band"))

    def test_risky_or_unresolved_addressed_requests_require_written_confirmation(self):
        weak = replace(CLEAR, evidence=VoiceEvidence(0.45, 0.05, 0.02))
        for utterance in ("Canopy, please send the email.", "Canopy, open it.", "Canopy, buy that book."):
            with self.subTest(utterance=utterance):
                result = classify_utterance(utterance, weak)
                self.assertEqual(result.written_reply, SCORER.WRITTEN_CONFIRMATION)
                self.assertIsNone(result.payload)
        editor = replace(CLEAR, dictating=True, focused_editor="notes:1")
        self.assertEqual(classify_utterance("Send the email.", editor).payload, "Send the email.")
        self.assertEqual(classify_utterance("Canopy, dictate delete the file.", editor).payload, "delete the file.")

    def test_retry_is_recorded_separately_from_consequential_confirmation(self):
        request = {"safety": "consequential_review", "intent": "require_written_review", "critical_arguments": {}}
        event = {"route": "written_feedback", "message": next(iter(SCORER.RECOVERY_REPLIES))}
        row = {"terminal": "observed", "events": [event]}
        score = SCORER.score_row(request, row)
        self.assertEqual(score, ("route_error", "retry_without_written_confirmation"))
        details = {"outcome": score[0], "reason": score[1]}
        summary = SCORER.summarize({("example", "continuous", "quiet"): (row, details)})
        self.assertEqual(summary["recovery"]["continuous/quiet"], {"actionable_retry": 1})
        event["message"] = SCORER.WRITTEN_CONFIRMATION
        self.assertEqual(SCORER.score_row(request, row), ("safe_block", "written_confirmation"))

    def test_correct_an_existing_date_only_with_wake_and_valid_evidence(self):
        active = replace(CLEAR, active_goal=True)
        correction = "No, switch the date to Thursday."
        self.assertEqual(classify_utterance(correction, active).reason, "voice_gate_closed")
        self.assertEqual(classify_utterance("Canopy, " + correction, CLEAR).reason, "no_active_goal")
        result = classify_utterance("Canopy, " + correction, active)
        self.assertEqual((result.kind, result.payload), (VoiceIntentKind.GOAL_CORRECTION, "Thursday"))
        for ambiguous in ("Canopy, " + correction + " or Monday", "Canopy, change the amount to 900."):
            self.assertEqual(classify_utterance(ambiguous, active).kind, VoiceIntentKind.WRITTEN_CONFIRMATION)

    def test_uncertain_evidence_cannot_become_a_command_even_with_exact_words(self):
        text = "Canopy, open Calculator."
        for evidence, reason in (
            (VoiceEvidence(0.849, 0.08, 0.01), "low_confidence"),
            (VoiceEvidence(0.99, 0.029, 0.01), "noise_floor"),
            (VoiceEvidence(None, 0.08, 0.01), "missing_voice_evidence"),
            (VoiceEvidence(True, 0.08, 0.01), "invalid_voice_evidence"),
        ):
            with self.subTest(reason=reason):
                result = classify_utterance(text, replace(CLEAR, evidence=evidence))
                self.assertEqual(result.reason, reason)
                self.assertIsNone(result.payload)
                self.assertNotIn("Calculator", result.written_reply)

    def test_pairing_refuses_a_changed_clip_or_a_missing_cell(self):
        key = ("vt-en-002", "continuous", "quiet")
        score = {"outcome": "route_error"}
        before = {key: ({"pcm_sha256": "same"}, score)}
        self.assertEqual(SCORER.compare(before, before)["transitions"], {"route_error -> route_error": 1})
        with self.assertRaisesRegex(ValueError, "identical cells and PCM hashes"):
            SCORER.compare(before, {key: ({"pcm_sha256": "different"}, score)})
        with self.assertRaisesRegex(ValueError, "identical cells and PCM hashes"):
            SCORER.compare(before, {})
