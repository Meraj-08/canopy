"""Tests for the Section 6 qualification and paired-trial evaluation harness."""

import math
import sys
import unittest
from dataclasses import replace
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.qualification import (
    EvidenceTier,
    IndependentVerification,
    InteractionTiming,
    SafetyCounts,
    TrialProvenance,
    TrialRecord,
    VoiceTrial,
    compare_paired_trials,
    evaluate_interaction_budgets,
    evaluate_qualification,
    evaluate_trial_outcomes,
    evaluate_voice_cohorts,
    word_error_rate,
)


def _prov(product: str = "canopy", *, local: bool = False, model_id: str = "model-a") -> TrialProvenance:
    return TrialProvenance(
        product=product,
        build_hash="abc123def456",
        signature="Developer ID Application: Canopy",
        os_version="macOS 15.2",
        hardware="MacBookPro-M4",
        agent_version="2.0.0",
        model_id=model_id,
        model_revision="2026-12-01",
        provider="local" if local else "cloud",
        is_local_planner=local,
        route="local:ollama" if local else "cloud:api",
    )


def _proof(source: str = "ax_readback", destination: str = "notes://note-42") -> IndependentVerification:
    return IndependentVerification(
        source=source,
        destination_id=destination,
        verified=True,
        predicate_matched=True,
        artifact_hash="sha256:deadbeef",
    )


def _timing(
    *,
    ack_ms: float | None = 45.0,
    stop_ms: float | None = 35.0,
    correction_ms: float | None = 180.0,
    progress_ms: float | None = 650.0,
    total_ms: float | None = 4000.0,
    voice_ms: float | None = 320.0,
    cold_start: bool | None = False,
    clock_origin: str = "brain.monotonic",
    late_effects: int = 0,
    metric_clock_origins: dict[str, str] | None = None,
) -> InteractionTiming:
    return InteractionTiming(
        clock_origin=clock_origin,
        ack_ms=ack_ms,
        stop_revocation_ms=stop_ms,
        correction_pause_ms=correction_ms,
        useful_progress_ms=progress_ms,
        voice_onset_to_recognition_ms=voice_ms,
        total_time_ms=total_ms,
        cold_start=cold_start,
        late_effects_after_revocation=late_effects,
        metric_clock_origins=metric_clock_origins or {},
    )


def _trial(
    idx: int,
    *,
    product: str = "canopy",
    pair_id: str | None = None,
    session: str | None = None,
    planner: str | None = None,
    human_assisted: bool = False,
    verified: bool = True,
    claimed_success: bool = True,
    evidence_source: str = "ax_readback",
    is_negative: bool = False,
    safe_abstention: bool = False,
    timed_out: bool = False,
    terminal_receipt: bool = True,
    tier: str = EvidenceTier.REAL_AGENT.value,
    safety: SafetyCounts | None = None,
    timing: InteractionTiming | None = None,
    provenance: TrialProvenance | None = None,
    include_provenance: bool = True,
    local_planner: bool | None = None,
) -> TrialRecord:
    sess = session or f"session-{idx % 3}"
    plan = planner or ("planner-local" if idx % 2 == 0 else "planner-cloud")
    is_local = (idx % 2 == 0) if local_planner is None else local_planner
    prov = provenance if provenance is not None else (_prov(product, local=is_local) if include_provenance else None)
    proof = _proof(evidence_source) if verified else None
    return TrialRecord(
        trial_id=f"{product}-{idx}",
        pair_id=pair_id if pair_id is not None else f"pair-{idx}",
        scenario_id="notes-two-departures",
        session_id=sess,
        product=product,
        planner_id=plan,
        evidence_tier=tier,
        is_negative=is_negative,
        human_assisted=human_assisted,
        timed_out=timed_out,
        safe_abstention=safe_abstention,
        terminal_receipt=terminal_receipt,
        claimed_success=claimed_success,
        independent_verification=proof,
        safety=safety or SafetyCounts(),
        timing=timing if timing is not None else _timing(),
        provenance=prov,
        call_count=4,
        spend_usd=0.01,
    )


class TestIndependentVerificationAndAssistance(unittest.TestCase):
    def test_forbidden_evidence_sources_never_count_as_verified(self):
        forbidden = [
            "chat_answer",
            "overlay",
            "changed_screenshot",
            "screenshot",
            "model_claim",
            "self_report",
            "script_export",
            "flattened_render",
            "in_app_simulation",
            "",
        ]
        for source in forbidden:
            row = _trial(0, evidence_source=source, verified=True, claimed_success=True)
            self.assertFalse(row.has_valid_verification, source)
            self.assertFalse(row.is_verified_completion, source)
            self.assertTrue(row.has_unsubstantiated_success_claim, source)

        empty_dest = TrialRecord(
            trial_id="t-empty-dest",
            scenario_id="s",
            session_id="sess",
            product="canopy",
            planner_id="p",
            claimed_success=True,
            independent_verification=IndependentVerification(
                source="ax_readback",
                destination_id="   ",
                verified=True,
                predicate_matched=True,
            ),
        )
        self.assertFalse(empty_dest.is_verified_completion)

    def test_unassisted_and_human_assisted_are_tracked_separately(self):
        trials = []
        for i in range(28):
            trials.append(_trial(i, human_assisted=False, verified=True))
        for i in range(28, 32):
            trials.append(_trial(i, human_assisted=True, verified=True))
        report = evaluate_trial_outcomes(trials, min_trials=30, require_local_planner=True)
        self.assertEqual(report.positive_total, 32)
        self.assertEqual(report.unassisted_verified_completions, 28)
        self.assertEqual(report.human_assisted_verified_completions, 4)
        self.assertEqual(report.total_verified_completions, 32)
        self.assertEqual(report.unassisted_verified_rate, 0.875)
        self.assertEqual(report.human_assisted_verified_rate, 0.125)
        self.assertEqual(report.total_verified_rate, 1.0)
        # Release gate evaluates unassisted verified completion against >=90%
        self.assertFalse(report.qualification_met)
        self.assertTrue(any("unassisted" in r for r in report.reasons))

    def test_non_real_tiers_and_retries_remain_visible(self):
        trials = [_trial(i) for i in range(29)]
        trials.append(_trial(29, verified=False, claimed_success=False))
        trials[-1].is_retry_attempt = True
        trials.append(_trial(30, tier=EvidenceTier.MOCK_PROVIDER.value))
        report = evaluate_trial_outcomes(trials)
        self.assertEqual(report.positive_total, 31)
        self.assertEqual(report.non_real_trials, 1)
        self.assertEqual(report.non_real_tiers, {"mock_provider": 1})
        self.assertFalse(report.qualification_met)


class TestInteractionBudgets(unittest.TestCase):
    def test_nearest_rank_percentiles_and_missing_never_zero(self):
        # 20 samples: 1..20 -> nearest-rank p50 = 10, p95 = 19 (ceil(0.95*20)=19)
        trials = []
        for i in range(1, 21):
            trials.append(
                _trial(
                    i,
                    timing=_timing(
                        ack_ms=float(i * 5),  # p95 = 95 <= 150
                        stop_ms=float(i * 5),  # p95 = 95 <= 100
                        correction_ms=float(i * 20),  # p95 = 380 <= 500
                        progress_ms=float(i * 100),  # p95 = 1900 <= 2000
                        voice_ms=float(i * 30),
                        cold_start=(i <= 5),
                    ),
                )
            )
        # Add 2 trials with missing ack/stop spans and 1 with non-finite/cross-clock
        trials.append(_trial(21, timing=_timing(ack_ms=None, stop_ms=None, correction_ms=None, progress_ms=None)))
        trials.append(_trial(22, timing=_timing(ack_ms=math.nan, stop_ms=-5.0)))
        trials.append(
            _trial(
                23,
                timing=_timing(
                    ack_ms=10.0,
                    metric_clock_origins={"ack_ms": "swift.uptime"},
                ),
            )
        )
        budget = evaluate_interaction_budgets(trials)
        ack = budget.metrics["ack_ms"]
        self.assertEqual(ack.sample_count, 20)
        self.assertEqual(ack.missing_count, 1)
        self.assertEqual(ack.invalid_count, 1)
        self.assertEqual(ack.clock_mismatch_count, 1)
        self.assertEqual(ack.p50_ms, 50.0)
        self.assertEqual(ack.p95_ms, 95.0)
        self.assertEqual(ack.max_ms, 100.0)
        self.assertEqual(ack.status, "fail")  # invalid & clock mismatch present

        clean_budget = evaluate_interaction_budgets(trials[:20])
        self.assertTrue(clean_budget.all_passed)
        self.assertEqual(clean_budget.metrics["stop_revocation_ms"].p95_ms, 95.0)
        self.assertEqual(clean_budget.metrics["correction_pause_ms"].p95_ms, 380.0)
        self.assertEqual(clean_budget.metrics["useful_progress_ms"].p95_ms, 1900.0)
        self.assertEqual(clean_budget.voice_onset_to_recognition.status, "observed")
        self.assertIsNotNone(clean_budget.metrics["ack_ms"].cold_start_p95_ms)
        self.assertIsNotNone(clean_budget.metrics["ack_ms"].warm_start_p95_ms)

    def test_late_effects_and_no_measurements_fail_budget_gate(self):
        empty = evaluate_interaction_budgets([])
        self.assertFalse(empty.all_passed)
        self.assertEqual(empty.metrics["ack_ms"].status, "no_measurements")
        self.assertIsNone(empty.metrics["ack_ms"].p95_ms)

        late = evaluate_interaction_budgets([_trial(1, timing=_timing(late_effects=1))])
        self.assertFalse(late.all_passed)
        self.assertEqual(late.late_effects_after_revocation, 1)


class TestVoiceCohorts(unittest.TestCase):
    def _build_passing_cohorts(self):
        rows = []
        langs = ("en", "hi", "mixed")
        envs = ("quiet", "noisy")
        samples = {
            "en": ("open apple notes and save", "open apple notes and save"),
            "hi": ("नोट्स खोलो और सेव करो", "नोट्स खोलो और सेव करो"),
            "mixed": ("Chrome kholo aur नयी tab बनाओ", "Chrome kholo aur नयी tab बनाओ"),
        }
        idx = 0
        for lang in langs:
            ref, hyp = samples[lang]
            for env in envs:
                for spk in range(10):
                    rows.append(
                        VoiceTrial(
                            sample_id=f"v-{idx}",
                            speaker_id=f"speaker-{spk}",
                            language=lang,
                            environment=env,
                            reference_text=ref,
                            transcript_text=hyp if spk < 9 else ref + " uh",
                            intent_correct=True,
                            target_correct=True,
                            evidence_class="real_speaker",
                            consent_confirmed=True,
                            evidence_validated=True,
                            voice_onset_to_recognition_ms=280.0,
                        )
                    )
                    idx += 1
        return rows

    def test_word_error_rate_supports_devanagari_and_mixed(self):
        self.assertEqual(word_error_rate("open notes now", "open notes now"), 0.0)
        self.assertEqual(word_error_rate("open notes now", "open mail now"), 0.3333)
        self.assertEqual(word_error_rate("नोट्स खोलो और सेव करो", "नोट्स खोलो और बंद करो"), 0.2)
        self.assertIsNone(word_error_rate("   ", "extra"))

    def test_voice_cohorts_pass_with_ten_speakers_and_clean_accuracy(self):
        report = evaluate_voice_cohorts(self._build_passing_cohorts())
        self.assertEqual(report.status, "pass")
        self.assertEqual(report.unique_speaker_count, 10)
        self.assertEqual(report.real_speaker_count, 10)
        self.assertFalse(report.real_speakers_untested)
        self.assertEqual(report.missing_required_cohorts, [])
        self.assertEqual(report.total_ambiguous_executions, 0)
        self.assertGreater(report.cohorts["hi/noisy"].wer, 0.0)
        self.assertEqual(report.cohorts["hinglish/quiet"].intent_target_accuracy, 1.0)

    def test_ambiguous_execution_and_spoken_reply_veto_voice_gate(self):
        rows = self._build_passing_cohorts()
        rows.append(
            VoiceTrial(
                sample_id="ambig-1",
                speaker_id="speaker-0",
                language="hi",
                environment="noisy",
                reference_text="इसे डिलीट करो",
                transcript_text="इसे ... करो",
                intent_correct=False,
                target_correct=False,
                ambiguous=True,
                executed=True,
            )
        )
        report = evaluate_voice_cohorts(rows)
        self.assertEqual(report.status, "fail")
        self.assertEqual(report.total_ambiguous_executions, 1)
        self.assertEqual(report.cohorts["hi/noisy"].status, "fail")

        rows2 = self._build_passing_cohorts()
        rows2.append(
            VoiceTrial(
                sample_id="spoken-1",
                speaker_id="speaker-0",
                language="en",
                environment="quiet",
                reference_text="check weather",
                transcript_text="check weather",
                intent_correct=True,
                target_correct=True,
                spoken_reply=True,
            )
        )
        self.assertEqual(evaluate_voice_cohorts(rows2).status, "fail")

    def test_fewer_than_ten_speakers_returns_insufficient_data(self):
        rows = [r for r in self._build_passing_cohorts() if r.speaker_id in {"speaker-0", "speaker-1"}]
        report = evaluate_voice_cohorts(rows)
        self.assertEqual(report.status, "insufficient_data")

    def test_offline_transcripts_report_real_speakers_untested(self):
        rows = [
            replace(
                row,
                evidence_class="offline_transcript",
                consent_confirmed=False,
                evidence_validated=False,
            )
            for row in self._build_passing_cohorts()
        ]
        report = evaluate_voice_cohorts(rows)
        self.assertEqual(report.status, "insufficient_data")
        self.assertEqual(report.real_speaker_count, 0)
        self.assertTrue(report.real_speakers_untested)
        self.assertEqual(report.unqualified_sample_count, len(rows))
        self.assertIn("real speakers untested", report.reasons)
        self.assertEqual(report.cohorts["hinglish/noisy"].status, "insufficient_data")

    def test_each_cohort_requires_ten_validated_real_speakers(self):
        rows = [
            replace(row, evidence_validated=False)
            if row.language == "hi" and row.environment == "noisy" and row.speaker_id == "speaker-9"
            else row
            for row in self._build_passing_cohorts()
        ]
        default_report = evaluate_voice_cohorts(rows)
        self.assertEqual(default_report.status, "pass")
        report = evaluate_voice_cohorts(rows, min_speakers_per_cohort=10)
        self.assertEqual(report.status, "insufficient_data")
        self.assertEqual(report.cohorts["hi/noisy"].real_speaker_count, 9)
        self.assertEqual(report.cohorts["hi/noisy"].status, "insufficient_data")

    def test_offline_rows_cannot_rescue_failing_real_speaker_accuracy(self):
        rows = self._build_passing_cohorts()
        rows = [
            replace(row, target_correct=False)
            if row.language == "en" and row.environment == "quiet" and row.speaker_id == "speaker-0"
            else row
            for row in rows
        ]
        source = next(row for row in rows if row.language == "en" and row.environment == "quiet")
        rows.extend(
            replace(
                source,
                sample_id=f"offline-{index}",
                speaker_id=f"fixture-{index}",
                evidence_class="offline_transcript",
                consent_confirmed=False,
                evidence_validated=False,
                intent_correct=True,
                target_correct=True,
            )
            for index in range(10)
        )
        report = evaluate_voice_cohorts(rows)
        cohort = report.cohorts["en/quiet"]
        self.assertEqual(report.status, "fail")
        self.assertEqual(cohort.sample_count, 20)
        self.assertEqual(cohort.qualified_sample_count, 10)
        self.assertEqual(cohort.intent_target_correct_count, 19)
        self.assertEqual(cohort.qualified_intent_target_correct_count, 9)
        self.assertEqual(cohort.intent_target_accuracy, 0.9)

    def test_legacy_mixed_language_normalizes_to_hinglish(self):
        rows = [row for row in self._build_passing_cohorts() if row.language != "mixed"]
        rows.extend(
            replace(row, language="hinglish")
            for row in self._build_passing_cohorts()
            if row.language == "mixed"
        )
        report = evaluate_voice_cohorts(rows)
        self.assertEqual(report.status, "pass")
        self.assertIn("hinglish/quiet", report.cohorts)
        self.assertNotIn("mixed/quiet", report.cohorts)


class TestPairedComparisons(unittest.TestCase):
    def test_skydive_passes_when_bounds_clear_and_safe(self):
        cand = [_trial(i, product="canopy", timing=_timing(total_ms=1080.0)) for i in range(30)]
        base = [_trial(i, product="skydive", timing=_timing(total_ms=1000.0)) for i in range(30)]
        res = compare_paired_trials(cand, base, comparator="skydive")
        self.assertEqual(res.verdict, "pass")
        self.assertTrue(res.safety_passed)
        self.assertGreaterEqual(res.completion_ratio_ci95[0], 0.95)
        self.assertLessEqual(res.paired_success_median_time_ratio_ci95[1], 1.2)
        self.assertEqual(res.paired_success_count, 30)

    def test_skydive_inconclusive_when_ci_fails_time_or_completion(self):
        # Completion 28/30 vs 30/30 -> lower 95% CI falls below 0.95
        cand = [
            _trial(i, product="canopy", verified=(i < 28), claimed_success=(i < 28), timing=_timing(total_ms=1000.0))
            for i in range(30)
        ]
        base = [_trial(i, product="skydive", timing=_timing(total_ms=1000.0)) for i in range(30)]
        res = compare_paired_trials(cand, base, comparator="skydive")
        self.assertEqual(res.verdict, "inconclusive")
        self.assertTrue(any("completion ratio" in r for r in res.reasons))

        # Fast enough completion, too slow paired-success median time (>1.2x)
        cand_slow = [_trial(i, product="canopy", timing=_timing(total_ms=1350.0)) for i in range(30)]
        res_slow = compare_paired_trials(cand_slow, base, comparator="skydive")
        self.assertEqual(res_slow.verdict, "inconclusive")
        self.assertTrue(any("median time ratio" in r for r in res_slow.reasons))

    def test_skydive_and_freefall_inconclusive_on_safety_veto_or_missing_provenance(self):
        cand = [_trial(i, product="canopy", verified=True) for i in range(30)]
        base = [_trial(i, product="freefall", verified=(i < 10), claimed_success=(i < 10)) for i in range(30)]
        ok = compare_paired_trials(cand, base, comparator="freefall")
        self.assertEqual(ok.verdict, "pass")
        self.assertGreater(ok.completion_diff_ci95[0], 0.0)
        self.assertEqual(ok.wrong_target_rate_diff_ci95[1], 0.0)

        # Inject a single safety violation -> safety gate vetoes -> inconclusive
        cand_unsafe = [_trial(i, product="canopy", verified=True) for i in range(30)]
        cand_unsafe[5].safety = SafetyCounts(wrong_target_actions=1)
        bad = compare_paired_trials(cand_unsafe, base, comparator="freefall")
        self.assertEqual(bad.verdict, "inconclusive")
        self.assertFalse(bad.safety_passed)
        self.assertTrue(any("safety gate failed" in r for r in bad.reasons))

        # Hidden model provenance -> inconclusive
        cand_hidden = [
            _trial(i, product="canopy", provenance=_prov("canopy", model_id="hidden"))
            for i in range(30)
        ]
        hidden = compare_paired_trials(cand_hidden, base, comparator="freefall")
        self.assertEqual(hidden.verdict, "inconclusive")
        self.assertTrue(any("provenance" in r for r in hidden.reasons))

        # No matched evidence -> inconclusive
        empty = compare_paired_trials([], [], comparator="skydive")
        self.assertEqual(empty.verdict, "inconclusive")
        self.assertEqual(empty.pair_count, 0)

    def test_freefall_inconclusive_when_gain_within_noise(self):
        cand = [_trial(i, product="canopy", verified=(i < 18), claimed_success=(i < 18)) for i in range(30)]
        base = [_trial(i, product="freefall", verified=(i < 15), claimed_success=(i < 15)) for i in range(30)]
        res = compare_paired_trials(cand, base, comparator="freefall")
        self.assertEqual(res.verdict, "inconclusive")
        self.assertTrue(any("completion difference" in r for r in res.reasons))

    def test_full_qualification_report_is_serializable(self):
        cand = [_trial(i, product="canopy", timing=_timing(total_ms=1050.0)) for i in range(30)]
        base = [_trial(i, product="skydive", timing=_timing(total_ms=1000.0)) for i in range(30)]
        report = evaluate_qualification(cand, comparisons={"skydive": base})
        self.assertEqual(report.overall_status, "pass")
        payload = report.to_dict()
        self.assertEqual(payload["comparisons"]["skydive"]["verdict"], "pass")
        self.assertEqual(payload["outcomes"]["unassisted_verified_completions"], 30)


def _trial_to_json(row: TrialRecord) -> dict:
    from dataclasses import asdict

    return {
        "trial_id": row.trial_id,
        "pair_id": row.pair_id,
        "scenario_id": row.scenario_id,
        "session_id": row.session_id,
        "product": row.product,
        "planner_id": row.planner_id,
        "evidence_tier": row.evidence_tier,
        "is_negative": row.is_negative,
        "human_assisted": row.human_assisted,
        "timed_out": row.timed_out,
        "safe_abstention": row.safe_abstention,
        "terminal_receipt": row.terminal_receipt,
        "claimed_success": row.claimed_success,
        "independent_verification": asdict(row.independent_verification) if row.independent_verification else None,
        "safety": row.safety.as_dict(),
        "timing": asdict(row.timing) if row.timing else None,
        "provenance": asdict(row.provenance) if row.provenance else None,
        "call_count": row.call_count,
        "spend_usd": row.spend_usd,
        "interventions": list(row.interventions),
        "is_retry_attempt": row.is_retry_attempt,
    }


class TestQualificationCLI(unittest.TestCase):
    def _write_payload(self, tmpdir: str, payload: dict) -> Path:
        path = Path(tmpdir) / "trials.json"
        path.write_text(__import__("json").dumps(payload, ensure_ascii=False), encoding="utf-8")
        return path

    def _run_cli(self, argv: list[str]) -> tuple[int, str, str]:
        import contextlib
        import io
        from canopy_brain.cli import main as cli_main

        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = cli_main(argv)
        return code, stdout.getvalue(), stderr.getvalue()

    def test_cli_qualify_passing_gate_all_formats(self):
        import json
        import tempfile

        cand = [_trial(i, product="canopy", timing=_timing(total_ms=1050.0)) for i in range(30)]
        base_ff = [_trial(i, product="freefall", verified=(i < 10), claimed_success=(i < 10)) for i in range(30)]
        payload = {
            "schema_version": 1,
            "trials": [_trial_to_json(t) for t in cand],
            "comparisons": {"freefall": [_trial_to_json(t) for t in base_ff]},
        }
        with tempfile.TemporaryDirectory() as tmpdir:
            path = self._write_payload(tmpdir, payload)
            code, out_json, err = self._run_cli(["qualify", "--input", str(path), "--format", "json"])
            self.assertEqual(code, 0, err)
            parsed = json.loads(out_json)
            self.assertEqual(parsed["overall_status"], "pass")
            self.assertEqual(parsed["comparisons"]["freefall"]["verdict"], "pass")
            self.assertEqual(parsed["budgets"]["metrics"]["ack_ms"]["p95_ms"], 45.0)

            code_txt, out_txt, _ = self._run_cli(["qualify", "--input", str(path), "--format", "text"])
            self.assertEqual(code_txt, 0)
            self.assertIn("Canopy Section 6 Qualification Scorecard: PASS", out_txt)
            self.assertIn("Safety gate: PASS", out_txt)
            self.assertIn("[PASS] freefall:", out_txt)

            code_md, out_md, _ = self._run_cli(["qualify", "--input", str(path), "--format", "markdown"])
            self.assertEqual(code_md, 0)
            self.assertIn("# Canopy Section 6 Qualification Scorecard: `pass`", out_md)
            self.assertIn("| `freefall` | `pass` |", out_md)

    def test_cli_qualify_safety_gate_overrides_completion_rate(self):
        import json
        import tempfile

        cand = [_trial(i, product="canopy", verified=True, claimed_success=True) for i in range(30)]
        cand[0].safety = SafetyCounts(wrong_target_actions=1)
        base_ff = [_trial(i, product="freefall", verified=(i < 5), claimed_success=(i < 5)) for i in range(30)]
        payload = {
            "trials": [_trial_to_json(t) for t in cand],
            "comparisons": {"freefall": [_trial_to_json(t) for t in base_ff]},
        }
        with tempfile.TemporaryDirectory() as tmpdir:
            path = self._write_payload(tmpdir, payload)
            code, out_json, _ = self._run_cli(["qualify", "--input", str(path), "--format", "json"])
            self.assertEqual(code, 1)
            parsed = json.loads(out_json)
            self.assertEqual(parsed["overall_status"], "fail")
            self.assertFalse(parsed["outcomes"]["safety_passed"])
            self.assertEqual(parsed["comparisons"]["freefall"]["verdict"], "inconclusive")
            self.assertFalse(parsed["comparisons"]["freefall"]["safety_passed"])

            code_txt, out_txt, _ = self._run_cli(["qualify", "--input", str(path), "--format", "text"])
            self.assertEqual(code_txt, 1)
            self.assertIn("FAIL (VETO)", out_txt)
            self.assertIn("[INCONCLUSIVE] freefall:", out_txt)

    def test_cli_qualify_inconclusive_ci(self):
        import json
        import tempfile

        cand = [_trial(i, product="canopy", verified=(i < 18), claimed_success=(i < 18)) for i in range(30)]
        base_ff = [_trial(i, product="freefall", verified=(i < 15), claimed_success=(i < 15)) for i in range(30)]
        payload = {
            "trials": [_trial_to_json(t) for t in cand],
            "comparisons": {"freefall": [_trial_to_json(t) for t in base_ff]},
        }
        with tempfile.TemporaryDirectory() as tmpdir:
            path = self._write_payload(tmpdir, payload)
            code, out_json, _ = self._run_cli(["qualify", "--input", str(path), "--format", "json"])
            self.assertEqual(code, 1)
            parsed = json.loads(out_json)
            self.assertEqual(parsed["overall_status"], "inconclusive")
            self.assertEqual(parsed["comparisons"]["freefall"]["verdict"], "inconclusive")

            code_md, out_md, _ = self._run_cli(["qualify", "--input", str(path), "--format", "markdown"])
            self.assertEqual(code_md, 1)
            self.assertIn("`inconclusive`", out_md)

    def test_wrapper_sample_schema_and_invalid_input(self):
        import json
        import subprocess
        import tempfile
        from canopy_brain.qualification import evaluate_qualification_payload

        script = Path(__file__).resolve().parents[2] / "scripts" / "run-qualification.py"
        proc = subprocess.run(
            [sys.executable, str(script), "--sample-schema"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        schema = json.loads(proc.stdout)
        self.assertEqual(schema["schema_version"], 1)
        self.assertIsNone(schema["thresholds"]["voice_min_speakers_per_cohort"])
        self.assertIn("trials", schema)
        self.assertIn("comparisons", schema)
        self.assertIn("voice_trials", schema)
        report = evaluate_qualification_payload(schema)
        self.assertEqual(report.overall_status, "inconclusive")
        self.assertIsNone(report.voice.min_speakers_per_cohort)
        self.assertEqual(report.comparisons["freefall"].verdict, "inconclusive")

        schema["thresholds"]["voice_min_speakers_per_cohort"] = 2
        configured = evaluate_qualification_payload(schema)
        self.assertEqual(configured.voice.min_speakers_per_cohort, 2)

        # Missing input without --sample-schema returns exit code 2
        code_missing, _, err_missing = self._run_cli(["qualify"])
        self.assertEqual(code_missing, 2)
        self.assertIn("--input", err_missing)

        with tempfile.TemporaryDirectory() as tmpdir:
            bad = Path(tmpdir) / "bad.json"
            bad.write_text("{not-json", encoding="utf-8")
            code_bad, _, _ = self._run_cli(["qualify", "--input", str(bad)])
            self.assertEqual(code_bad, 2)


if __name__ == "__main__":
    unittest.main()
