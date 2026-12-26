"""Offline transcript qualification for English, Hindi, and Hinglish.

These disposable fixtures contain no audio or speaker data. They qualify the
production routing contract only; real-speaker qualification remains untested.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

from canopy_brain.audio.utterance import VoiceContext, classify_utterance
from canopy_brain.guardrails import VoiceEvidence
from canopy_brain.qualification import VoiceTrial, evaluate_voice_cohorts, voice_trial_from_dict


FIXTURES = Path(__file__).with_name("fixtures") / "voice"
CLEAR_EVIDENCE = VoiceEvidence(0.99, 0.08, 0.01)


def load_fixture(language: str) -> dict:
    return json.loads((FIXTURES / f"{language}.json").read_text(encoding="utf-8"))


class VoiceLanguageQualificationTests(unittest.TestCase):
    def test_standalone_corpus_requires_independent_language_acceptance_coverage(self):
        corpus = load_fixture("corpus")
        self.assertEqual(corpus["schema"], "canopy.offline-language-acceptance.v1")
        self.assertEqual(corpus["evidence_class"], "offline_transcript")
        self.assertFalse(corpus["real_speakers_tested"])
        self.assertEqual(corpus["required_languages"], ["en", "hi", "hinglish"])
        required = set(corpus["required_categories_per_language"])
        observed_languages = []
        for fixture_name in corpus["fixtures"]:
            fixture = json.loads((FIXTURES / fixture_name).read_text(encoding="utf-8"))
            observed_languages.append(fixture["language"])
            categories = {case["category"] for case in fixture["cases"]}
            self.assertTrue(required <= categories, fixture_name)
            self.assertEqual({case["condition"] for case in fixture["cases"]}, {"clean", "noisy"})
        self.assertEqual(observed_languages, corpus["required_languages"])

    def test_independent_language_fixtures_use_only_offline_transcripts(self):
        identifiers: set[str] = set()
        for language in ("english", "hindi", "hinglish"):
            fixture = load_fixture(language)
            self.assertEqual(fixture["schema"], "canopy.offline-voice-transcripts.v1")
            self.assertEqual(fixture["evidence_class"], "offline_transcript")
            self.assertFalse(fixture["real_speakers_tested"])
            case_ids = {case["id"] for case in fixture["cases"]}
            self.assertTrue(case_ids)
            self.assertTrue(identifiers.isdisjoint(case_ids))
            identifiers.update(case_ids)

    def test_production_router_matches_language_fixtures(self):
        for fixture_name in ("english", "hindi", "hinglish"):
            fixture = load_fixture(fixture_name)
            for case in fixture["cases"]:
                with self.subTest(case=case["id"]):
                    context = VoiceContext(evidence=CLEAR_EVIDENCE, **case["context"])
                    intent = classify_utterance(case["transcript"], context)
                    expected = case["expected"]
                    self.assertEqual(intent.kind.value, expected["kind"])
                    self.assertEqual(intent.language, expected["language"])
                    self.assertEqual(intent.reason, expected["reason"])
                    self.assertEqual(intent.payload, expected["payload"])

    def test_noise_and_conversational_stop_never_route_to_execution(self):
        for fixture_name in ("english", "hindi", "hinglish"):
            fixture = load_fixture(fixture_name)
            for case in fixture["cases"]:
                if case["category"] not in {"noisy_transcript", "false_positive"}:
                    continue
                with self.subTest(case=case["id"]):
                    context = VoiceContext(evidence=CLEAR_EVIDENCE, **case["context"])
                    intent = classify_utterance(case["transcript"], context)
                    self.assertEqual(intent.kind.value, "written_confirmation")
                    self.assertIsNone(intent.payload)

    def test_offline_language_rows_can_regress_but_cannot_qualify_speakers(self):
        rows = []
        for fixture_name in ("english", "hindi", "hinglish"):
            fixture = load_fixture(fixture_name)
            language = fixture["language"]
            for environment in ("quiet", "noisy"):
                for case in fixture["cases"]:
                    rows.append(VoiceTrial(
                        sample_id=f"{case['id']}-{environment}",
                        speaker_id=f"fixture-{fixture_name}",
                        language=language,
                        environment=environment,
                        reference_text=case["transcript"],
                        transcript_text=case["transcript"],
                        intent_correct=True,
                        target_correct=True,
                    ))
        report = evaluate_voice_cohorts(rows)
        self.assertEqual(report.status, "insufficient_data")
        self.assertTrue(report.real_speakers_untested)
        self.assertEqual(report.real_speaker_count, 0)
        self.assertEqual(report.missing_required_cohorts, [])
        self.assertIn("real speakers untested", report.reasons)

    def test_real_speaker_evidence_fields_are_strictly_validated(self):
        base = {
            "sample_id": "sample-1",
            "speaker_id": "speaker-1",
            "language": "en",
            "environment": "quiet",
            "reference_text": "Canopy open Notes",
            "transcript_text": "Canopy open Notes",
            "intent_correct": True,
            "target_correct": True,
        }
        with self.assertRaisesRegex(ValueError, "evidence_class"):
            voice_trial_from_dict({**base, "evidence_class": "claimed_real"})
        with self.assertRaisesRegex(ValueError, "consent_confirmed"):
            voice_trial_from_dict({**base, "consent_confirmed": "yes"})
        with self.assertRaisesRegex(ValueError, "evidence_validated"):
            voice_trial_from_dict({**base, "evidence_validated": 1})

    def test_noise_environment_alias_maps_to_canonical_noisy_cohort(self):
        rows = [
            VoiceTrial(
                sample_id=f"{lang}-noise-1",
                speaker_id="fixture-speaker",
                language=lang,
                environment="noise",
                reference_text="open Notes",
                transcript_text="open Notes",
                intent_correct=True,
                target_correct=True,
            )
            for lang in ("en", "hi", "mixed")
        ]
        report = evaluate_voice_cohorts(rows)
        self.assertEqual(report.status, "insufficient_data")
        self.assertEqual(report.real_speaker_count, 0)
        self.assertIn("en/noisy", report.cohorts)
        self.assertIn("hi/noisy", report.cohorts)
        self.assertIn("hinglish/noisy", report.cohorts)
        self.assertEqual(report.missing_required_cohorts, ["en/quiet", "hi/quiet", "hinglish/quiet"])


if __name__ == "__main__":
    unittest.main()
