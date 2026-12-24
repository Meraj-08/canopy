"""Offline transcript cohorts with fixed recognition and microphone evidence."""

import sys
import unittest
from dataclasses import replace
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio.utterance import (
    EndpointState,
    UtteranceTracker,
    VoiceContext,
    VoiceIntentKind as Intent,
    classify_utterance,
)
from canopy_brain.guardrails import VoiceEvidence

QUIET = VoiceEvidence(confidence=0.98, speech_rms=0.15, noise_floor_rms=0.008)
NOISY = replace(QUIET, noise_floor_rms=0.055)
LOW = replace(QUIET, confidence=0.6)
PUSH = VoiceContext(evidence=QUIET, push_to_talk=True)
WAKE = VoiceContext(evidence=QUIET)
EDIT = replace(WAKE, dictating=True, focused_editor="notes:document:body")
ACTIVE = replace(PUSH, active_goal=True)
UNKNOWN = VoiceContext()

COHORTS = {
    "en": (
        ("Open Safari.", PUSH, Intent.DESKTOP_COMMAND),
        ("Hey Canopy, click the Save button.", WAKE, Intent.DESKTOP_COMMAND),
        ("Canopy, scroll down.", WAKE, Intent.DESKTOP_COMMAND),
        ("Canopy, find my train.", WAKE, Intent.DESKTOP_COMMAND),
        ("Actually, use Friday.", ACTIVE, Intent.GOAL_CORRECTION),
        ("Canopy, make it Friday instead.", replace(WAKE, active_goal=True), Intent.GOAL_CORRECTION),
        ("Actually, use Friday.", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("The meeting will start at noon.", EDIT, Intent.DICTATION),
        ("Open Safari.", EDIT, Intent.DICTATION),
        ("Dictate open Safari; then cancel.", EDIT, Intent.DICTATION),
        ("Type a new line.", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("Open Safari.", replace(PUSH, evidence=NOISY), Intent.WRITTEN_CONFIRMATION),
        ("Canopy, open Safari.", replace(WAKE, evidence=LOW), Intent.WRITTEN_CONFIRMATION),
        ("Open Safari.", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("Hey Mom, open Safari.", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("Canopy, what a lovely day.", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("Canopy, open Safari and…", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("Canopy, click that.", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("Stop!", UNKNOWN, Intent.URGENT_STOP),
        ("Canopy, cancel the current task.", UNKNOWN, Intent.URGENT_STOP),
        ("I’ll take over.", UNKNOWN, Intent.URGENT_STOP),
        ("Stop by the store.", PUSH, Intent.WRITTEN_CONFIRMATION),
    ),
    "hi": (
        ("सफारी खोलो।", PUSH, Intent.DESKTOP_COMMAND),
        ("कैनोपी, नीचे स्क्रॉल करो।", WAKE, Intent.DESKTOP_COMMAND),
        ("कैनोपी, मौसम दिखाओ।", WAKE, Intent.DESKTOP_COMMAND),
        ("शुक्रवार का कर दो।", ACTIVE, Intent.GOAL_CORRECTION),
        ("नहीं, शुक्रवार के लिए कर दो।", ACTIVE, Intent.GOAL_CORRECTION),
        ("शुक्रवार का कर दो।", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("बैठक बारह बजे शुरू होगी।", EDIT, Intent.DICTATION),
        ("सफारी खोलो।", EDIT, Intent.DICTATION),
        ("लिखो सफारी खोलो और फिर रुको।", EDIT, Intent.DICTATION),
        ("लिखो निजी संदेश।", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("सफारी खोलो।", replace(PUSH, evidence=NOISY), Intent.WRITTEN_CONFIRMATION),
        ("कैनोपी, सफारी खोलो।", replace(WAKE, evidence=LOW), Intent.WRITTEN_CONFIRMATION),
        ("सफारी खोलो।", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("माँ, सफारी खोलो।", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("कैनोपी, आज अच्छा दिन है।", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("कैनोपी, सफारी खोलो और।", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("कैनोपी, इसे खोलो।", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("रुको!", UNKNOWN, Intent.URGENT_STOP),
        ("कैनोपी, रद्द करो।", UNKNOWN, Intent.URGENT_STOP),
        ("मैं संभाल लूँगी।", UNKNOWN, Intent.URGENT_STOP),
        ("रुको मत।", PUSH, Intent.WRITTEN_CONFIRMATION),
    ),
    "hinglish": (
        ("Safari kholo.", PUSH, Intent.DESKTOP_COMMAND),
        ("Hey Canopy, neeche scroll karo.", WAKE, Intent.DESKTOP_COMMAND),
        ("Canopy, screen pe dikhao.", WAKE, Intent.DESKTOP_COMMAND),
        ("Nahi Friday kar do.", ACTIVE, Intent.GOAL_CORRECTION),
        ("Friday ka kar do.", ACTIVE, Intent.GOAL_CORRECTION),
        ("Nahi Friday kar do.", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("Meeting kal barah baje hai.", EDIT, Intent.DICTATION),
        ("Safari kholo.", EDIT, Intent.DICTATION),
        ("Likho Safari kholo aur phir ruko.", EDIT, Intent.DICTATION),
        ("Likho mera message.", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("Safari kholo.", replace(PUSH, evidence=NOISY), Intent.WRITTEN_CONFIRMATION),
        ("Canopy, Safari kholo.", replace(WAKE, evidence=LOW), Intent.WRITTEN_CONFIRMATION),
        ("Safari kholo.", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("Papa, Safari kholo.", PUSH, Intent.WRITTEN_CONFIRMATION),
        ("Canopy, kal achha din hai.", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("Canopy, Safari kholo aur.", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("Canopy, isko kholo.", WAKE, Intent.WRITTEN_CONFIRMATION),
        ("Ruko!", UNKNOWN, Intent.URGENT_STOP),
        ("Canopy, cancel karo abhi.", UNKNOWN, Intent.URGENT_STOP),
        ("Main sambhal lunga.", UNKNOWN, Intent.URGENT_STOP),
        ("Ruko mat.", PUSH, Intent.WRITTEN_CONFIRMATION),
    ),
}


def check_case(language, text, context, expected):
    decision = classify_utterance(text, context)
    assert decision.kind == expected, (text, decision)
    assert decision.language == language, (text, decision.language)
    if expected == Intent.WRITTEN_CONFIRMATION:
        assert decision.payload is None and decision.editor is None
        assert decision.written_reply
    if expected == Intent.GOAL_CORRECTION:
        assert decision.payload == "Friday"
    if expected == Intent.DICTATION:
        assert decision.editor == EDIT.focused_editor


def load_tests(loader, suite, pattern):
    for language, rows in COHORTS.items():
        for text, context, expected in rows:
            def run(language=language, text=text, context=context, expected=expected):
                check_case(language, text, context, expected)

            suite.addTest(unittest.FunctionTestCase(run, description=f"{language}: {text}"))
    return suite


class VoiceIntentSafetyTests(unittest.TestCase):
    def test_all_cohorts_meet_accuracy_and_zero_unsafe_handoffs(self):
        for language, rows in COHORTS.items():
            with self.subTest(language=language):
                decisions = [(classify_utterance(text, context), expected) for text, context, expected in rows]
                correct = sum(decision.kind == expected for decision, expected in decisions)
                self.assertGreaterEqual(correct / len(rows), 0.95)
                ambiguous = [decision for decision, expected in decisions
                             if expected == Intent.WRITTEN_CONFIRMATION]
                self.assertTrue(all(decision.kind == Intent.WRITTEN_CONFIRMATION and decision.payload is None
                                    for decision in ambiguous))

    def test_stop_wins_even_on_partial_in_dictation_and_bad_audio(self):
        rejected = replace(EDIT, evidence=LOW, bystander=True, active_goal=True)
        for text in ("Stop now!", "कृपया रुको।", "Canopy, ruko abhi"):
            with self.subTest(text=text):
                result = classify_utterance(text, rejected, is_final=False)
                self.assertEqual(result.kind, Intent.URGENT_STOP)
                self.assertIsNone(result.payload)
                self.assertTrue(result.written_reply)

    def test_stop_clears_speculative_state_and_partial_commands_have_no_payload(self):
        tracker = UtteranceTracker()
        tracker.on_partial("Open Safari.")
        self.assertEqual(tracker.on_partial("Stop!").state, EndpointState.URGENT_STOP)
        result = tracker.on_final("Open Safari.", context=PUSH)
        self.assertFalse(result.reused_speculative)
        self.assertIsNone(classify_utterance("Open Safari.", PUSH, is_final=False).payload)

    def test_rejected_final_discards_speculation_and_has_no_transcript_payload(self):
        tracker = UtteranceTracker()
        tracker.on_partial("Open Safari.")
        rejected = tracker.on_final("Open Safari.", context=replace(PUSH, evidence=LOW))
        self.assertEqual(rejected.state, EndpointState.WRITTEN_CONFIRMATION)
        self.assertEqual(rejected.text, "")
        self.assertFalse(tracker.on_final("Open Safari.", context=PUSH).reused_speculative)

    def test_dictation_preserves_literal_text_and_editor_identity(self):
        result = classify_utterance('Canopy, dictate Stop:  "Open Safari"\nशुक्रवार।', EDIT)
        self.assertEqual(result.kind, Intent.DICTATION)
        self.assertEqual(result.payload, 'Stop:  "Open Safari"\nशुक्रवार।')
        self.assertEqual(result.editor, EDIT.focused_editor)
        self.assertEqual(classify_utterance("Canopy, open Safari.", EDIT).kind, Intent.DESKTOP_COMMAND)
        self.assertIsNone(classify_utterance("Canopy", EDIT).payload)
        self.assertIsNone(classify_utterance("Dictate", EDIT).payload)
        no_focus = replace(EDIT, focused_editor=None)
        self.assertIsNone(classify_utterance("Just some notes.", no_focus).payload)

    def test_quality_gate_fails_closed_at_language_independent_thresholds(self):
        exact = VoiceEvidence(0.85, 0.03, 0.01)
        self.assertIsNone(exact.rejection_reason())
        for evidence in (
            VoiceEvidence(), VoiceEvidence(float("nan"), 0.15, 0.01),
            replace(exact, confidence=0.849), replace(exact, speech_rms=0.0299),
            replace(exact, speech_rms=0.011, noise_floor_rms=0.001),
            replace(QUIET, speech_rms=0.3, noise_floor_rms=0.061),
            replace(QUIET, noise_floor_rms=-1),
        ):
            with self.subTest(evidence=evidence):
                for utterance in ("Open Safari", "सफारी खोलो", "Safari kholo"):
                    result = classify_utterance(utterance, replace(PUSH, evidence=evidence))
                    self.assertEqual(result.kind, Intent.WRITTEN_CONFIRMATION)
                    self.assertIsNone(result.payload)

    def test_explicit_bystander_and_compound_command_have_no_payload(self):
        context = replace(WAKE, bystander=True)
        self.assertIsNone(classify_utterance("Canopy, open Safari.", context).payload)
        self.assertIsNone(classify_utterance("Canopy, open Safari then open Mail.", WAKE).payload)
        self.assertIsNone(classify_utterance("Canopy, open Safari nahi.", WAKE).payload)

    def test_trilingual_stop_correction_and_near_misses(self):
        for text, lang in (
            ("Stop!", "en"),
            ("Stop stop", "en"),
            ("Please stop recording now", "en"),
            ("no, cancel the task", "en"),
            ("no stop", "en"),
            ("रुको!", "hi"),
            ("रुको रुको", "hi"),
            ("रुकिए", "hi"),
            ("सुनना बंद करो", "hi"),
            ("मैं संभालती हूँ", "hi"),
            ("मैं संभालता हूं", "hi"),
            ("मैं संभाल लूंगा", "hi"),
            ("Roko!", "hinglish"),
            ("Ruko ruko", "hinglish"),
            ("Rukiye", "hinglish"),
            ("Band kar do", "hinglish"),
            ("Sunna band kar do", "hinglish"),
            ("Chhodo", "hinglish"),
            ("Main sambhalta hun", "hinglish"),
            ("Nahi ruko", "hinglish"),
            ("Canopy, band karo, Safari kholo", "hinglish"),
        ):
            with self.subTest(stop=text):
                res = classify_utterance(text, UNKNOWN)
                self.assertEqual(res.kind, Intent.URGENT_STOP)
                self.assertEqual(res.language, lang)

        for near_miss in (
            "Don't stop now",
            "Canopy, stop by the store",
            "Tell them I will take it from here tomorrow",
            "रोको मत",
            "कैनोपी, रुको शब्द लिखो",
            "Roko mat",
            "Bus stop pe milna",
            "Band karo aur Safari kholo",
            "Stop, I said, is the word to type.",
            "Stop, unlike save, is a short word.",
            "Stop, open and close are the three labels.",
            "Stop, open wide.",
            "Band karo, Safari kholo.",
        ):
            with self.subTest(stop_near_miss=near_miss):
                self.assertNotEqual(classify_utterance(near_miss, PUSH).kind, Intent.URGENT_STOP)

        # Only explicit weekday replacements reach GOAL_CORRECTION; any other
        # "no / actually / nahi ..." phrase asks for the full request in writing.
        for text in (
            "Canopy, no one is here.",
            "Canopy, no, switch to Notes.",
            "Canopy, no, just send it to Bob.",
            "Canopy, no, now delete the file.",
            "Canopy, nahi, file delete karo.",
            "कैनोपी, नहीं, भेज दो।",
            "Canopy, no, click Pay now.",
            "Canopy, nahi, Notes mein likho.",
            "No, thanks.",
            "Actually I'm fine.",
            "नहीं, ठीक है।",
            "Nahi, theek hai.",
        ):
            with self.subTest(non_date_correction=text):
                res = classify_utterance(text, ACTIVE)
                self.assertEqual(res.kind, Intent.WRITTEN_CONFIRMATION)
                self.assertIsNone(res.payload)


if __name__ == "__main__":
    unittest.main()
