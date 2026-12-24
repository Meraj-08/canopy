"""Deterministic offline tests for Gap H (Audit Closure Test H + Timing Contract)."""

from __future__ import annotations

import math
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.commands import Command, CommandKind
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.providers import parse_provider_spec
from canopy_brain.server import BrainSession
from canopy_brain.telemetry import (
    DEFAULT_CLOCK_ORIGIN,
    AttemptTrace,
    ClockSample,
    TelemetryRecorder,
    TimingEvent,
    non_overlapping_total_ms,
    percentile,
    span_duration_ms,
)


def _ref_nearest_rank(values: list[float], pct: float) -> float:
    ordered = sorted(values)
    rank = max(1, min(len(ordered), math.ceil((pct / 100.0) * len(ordered))))
    return ordered[rank - 1]


class TestAuditClosureH(unittest.TestCase):
    def test_empty_initial_telemetry_invents_nothing(self) -> None:
        rec = TelemetryRecorder()
        summ = rec.summary()
        self.assertEqual(summ["count"], 0)
        self.assertEqual(summ["passed"], 0)
        self.assertEqual(summ["failed_count"], 0)
        self.assertEqual(summ["missing_count"], 0)
        self.assertIsNone(summ["pass_rate"])
        self.assertEqual(summ["providers"], [])
        self.assertEqual(summ["routes"], [])
        self.assertIsNone(summ["p50_total_ms"])
        self.assertIsNone(summ["p95_total_ms"])
        self.assertIsNone(summ["p99_total_ms"])
        self.assertIsNone(summ["p50_inference_ms"])
        self.assertIsNone(summ["p50_verification_ms"])
        self.assertEqual(summ["spans"]["total_ms"]["sample_count"], 0)
        self.assertIsNone(summ["spans"]["total_ms"]["p50_ms"])
        self.assertEqual(rec.format_table(), "No measurements")

    def test_deterministic_50_250_1000_ms_nearest_rank_percentiles(self) -> None:
        rec = TelemetryRecorder()
        durations = [50.0, 250.0, 1000.0]
        for idx, dur in enumerate(durations, start=1):
            trace = AttemptTrace(
                goal_id=f"goal_{idx}",
                revision=1,
                attempt_id=f"att_{idx}",
                route="planner:test",
                clock_origin=DEFAULT_CLOCK_ORIGIN,
            )
            trace.mark("admission", monotonic_ns=0)
            trace.mark("snapshot_readiness", monotonic_ns=0)
            trace.mark("native_commit", monotonic_ns=0)
            trace.mark("observed_effect", monotonic_ns=round(dur * 1_000_000))
            trace.mark("visible_response", monotonic_ns=round(dur * 1_000_000))
            rec.finalize_trace(
                trace,
                cmd_id=f"{idx:04d}",
                command="click",
                mode="drive",
                provider="test:fixture",
                ok=True,
            )

        receipt = rec.export_receipt()
        summ = receipt["summary"]
        ref_p50 = _ref_nearest_rank(durations, 50)
        ref_p95 = _ref_nearest_rank(durations, 95)

        self.assertLessEqual(abs(summ["p50_total_ms"] - ref_p50), 1.0)
        self.assertLessEqual(abs(summ["p95_total_ms"] - ref_p95), 1.0)
        self.assertEqual(summ["spans"]["observed_effect_ms"]["sample_count"], 3)
        self.assertEqual(summ["spans"]["observed_effect_ms"]["missing_count"], 0)
        self.assertEqual(summ["spans"]["observed_effect_ms"]["routes"], ["planner:test"])
        # Cold vs warm: first call cold (50 ms), next two warm (250, 1000 ms)
        total_stats = summ["spans"]["total_ms"]
        self.assertEqual(total_stats["cold_count"], 1)
        self.assertEqual(total_stats["warm_count"], 2)
        self.assertEqual(total_stats["cold_p50_ms"], 50.0)
        self.assertEqual(total_stats["warm_p50_ms"], 250.0)
        self.assertEqual(total_stats["warm_p95_ms"], 1000.0)

        # Receipt samples match summary within 1 ms
        sample_totals = [s["total_ms"] for s in receipt["samples"]]
        self.assertLessEqual(abs(percentile(sample_totals, 50) - ref_p50), 1.0)
        self.assertLessEqual(abs(percentile(sample_totals, 95) - ref_p95), 1.0)

    def test_nearest_rank_20_samples_matches_reference(self) -> None:
        values = [float(i * 10) for i in range(1, 21)]
        self.assertEqual(percentile(values, 50), _ref_nearest_rank(values, 50))
        self.assertEqual(percentile(values, 95), _ref_nearest_rank(values, 95))
        self.assertEqual(percentile(values, 99), _ref_nearest_rank(values, 99))

    def test_missing_none_distinct_from_measured_zero(self) -> None:
        self.assertIsNone(percentile([None, None], 50))
        self.assertEqual(percentile([None, 0.0], 50), 0.0)
        self.assertEqual(percentile([None, 50.0, 250.0], 50), 50.0)

        rec = TelemetryRecorder()
        # Sample 1: measured 0.0 ms snapshot span
        t0 = AttemptTrace(goal_id="g0", revision=1, attempt_id="a0", route="instant")
        t0.mark("admission", monotonic_ns=1_000_000)
        t0.mark("snapshot_readiness", monotonic_ns=1_000_000)
        s0 = rec.finalize_trace(t0, cmd_id="0001", command="open", mode="drive", provider="instant:local", ok=True)
        self.assertEqual(s0.spans_ms["snapshot_ms"], 0.0)

        # Sample 2: missing snapshot_readiness (never coerced to 0.0)
        t1 = AttemptTrace(goal_id="g1", revision=1, attempt_id="a1", route="instant")
        t1.mark("admission", monotonic_ns=2_000_000)
        s1 = rec.finalize_trace(t1, cmd_id="0002", command="open", mode="drive", provider="instant:local", ok=False, failed_reason="unavailable")
        self.assertIsNone(s1.spans_ms["snapshot_ms"])
        self.assertIsNone(s1.total_ms)

        summ = rec.summary()
        snap_stats = summ["spans"]["snapshot_ms"]
        self.assertEqual(snap_stats["sample_count"], 1)
        self.assertEqual(snap_stats["missing_count"], 1)
        self.assertEqual(snap_stats["p50_ms"], 0.0)
        self.assertEqual(summ["missing_count"], 1)
        self.assertEqual(summ["failed_count"], 1)
        self.assertIn("-", rec.format_table())

    def test_overlapping_spans_never_double_counted(self) -> None:
        # [0, 100] and [50, 250] overlap by 50 ms -> union is 250 ms, NOT 300 ms.
        # [300, 400] is disjoint -> union is 250 + 100 = 350 ms.
        total = non_overlapping_total_ms([(0.0, 100.0), (50.0, 250.0), (300.0, 400.0)])
        self.assertEqual(total, 350.0)
        # Inverted interval ignored
        self.assertIsNone(non_overlapping_total_ms([(200.0, 100.0)]))

    def test_out_of_order_delivery_and_inverted_timestamps_and_cross_clock(self) -> None:
        rec = TelemetryRecorder(clock_origin="brain.monotonic")
        # Delivered out of order: observed_effect arrives before native_commit.
        rec.record_event(TimingEvent.from_ms(
            goal_id="g_ooo", revision=3, attempt_id="a1",
            boundary="observed_effect", clock_origin="brain.monotonic",
            monotonic_ms=300.0, route="planner:local",
        ))
        rec.record_event(TimingEvent.from_ms(
            goal_id="g_ooo", revision=3, attempt_id="a1",
            boundary="native_commit", clock_origin="brain.monotonic",
            monotonic_ms=50.0, route="planner:local",
        ))
        # Inverted timestamps on a second attempt: observed_effect < native_commit.
        rec.record_event(TimingEvent.from_ms(
            goal_id="g_inv", revision=4, attempt_id="a1",
            boundary="native_commit", clock_origin="brain.monotonic",
            monotonic_ms=400.0, route="planner:local",
        ))
        rec.record_event(TimingEvent.from_ms(
            goal_id="g_inv", revision=4, attempt_id="a1",
            boundary="observed_effect", clock_origin="brain.monotonic",
            monotonic_ms=350.0, route="planner:local",
        ))
        # Cross-clock origin event must NOT be subtracted from brain.monotonic.
        rec.record_event(TimingEvent.from_ms(
            goal_id="g_clk", revision=5, attempt_id="a1",
            boundary="admission", clock_origin="brain.monotonic",
            monotonic_ms=10.0, route="planner:cloud",
        ))
        rec.record_event(TimingEvent.from_ms(
            goal_id="g_clk", revision=5, attempt_id="a1",
            boundary="first_model_output", clock_origin="provider.remote",
            monotonic_ms=999.0, route="planner:cloud",
        ))

        samples = {s.goal_id: s for s in rec.materialize_events()}
        self.assertEqual(samples["g_ooo"].spans_ms["observed_effect_ms"], 250.0)
        self.assertEqual(samples["g_ooo"].anomalies, [])

        self.assertIsNone(samples["g_inv"].spans_ms["observed_effect_ms"])
        self.assertTrue(any("out_of_order" in a for a in samples["g_inv"].anomalies))

        self.assertIsNone(samples["g_clk"].spans_ms["first_output_ms"])
        self.assertTrue(any("clock_origin_mismatch" in a for a in samples["g_clk"].anomalies))
        self.assertIn("boundary:first_model_output", samples["g_clk"].external_intervals_ms)

        # Direct span_duration_ms checks
        start_ev = TimingEvent.from_ms(goal_id="g", revision=1, attempt_id="a", boundary="native_commit", clock_origin="a", monotonic_ms=100)
        end_ev = TimingEvent.from_ms(goal_id="g", revision=1, attempt_id="a", boundary="observed_effect", clock_origin="b", monotonic_ms=200)
        self.assertEqual(span_duration_ms(start_ev, end_ev), (None, "clock_origin_mismatch"))
        self.assertEqual(span_duration_ms(None, end_ev), (None, "missing"))

    def test_jsonl_roundtrip_preserves_none_vs_zero_and_provenance(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "gap_h.jsonl"
            rec = TelemetryRecorder(jsonl_path=path)
            rec.record(ClockSample(
                cmd_id="0001", command="scroll", mode="drive", provider="instant:local",
                ok=True, goal_id="g1", revision=2, attempt_id="a1",
                clock_origin="brain.monotonic", route="instant", cold_start=True,
                observation_ms=0.0, dispatch_ms=None,
                spans_ms={"snapshot_ms": 0.0, "commit_ms": None},
                intervals_ms=[(10.0, 60.0)],
            ))
            loaded = TelemetryRecorder.load_jsonl(path)
            self.assertEqual(len(loaded.samples), 1)
            s = loaded.samples[0]
            self.assertEqual(s.goal_id, "g1")
            self.assertEqual(s.revision, 2)
            self.assertEqual(s.attempt_id, "a1")
            self.assertEqual(s.clock_origin, "brain.monotonic")
            self.assertEqual(s.observation_ms, 0.0)
            self.assertIsNone(s.dispatch_ms)
            self.assertEqual(s.spans_ms["snapshot_ms"], 0.0)
            self.assertIsNone(s.spans_ms["commit_ms"])
            self.assertEqual(s.total_ms, 50.0)


class TestBrainSessionInstrumentation(unittest.IsolatedAsyncioTestCase):
    async def test_session_starts_empty_and_records_real_boundaries_and_failures(self) -> None:
        session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        # Empty initial state: zero invented providers or timings
        self.assertEqual(session.telemetry.summary()["count"], 0)
        self.assertEqual(session.telemetry.summary()["providers"], [])

        session.active_app = "com.apple.TextEdit"
        session.update_elements([AXElement(1, "AXButton", "Save", (10, 10, 80, 30), enabled=True)])
        session.desktop = AsyncMock()

        async def fake_execute(command, permit):
            session.update_elements([AXElement(1, "AXButton", "Saved", (10, 10, 80, 30), enabled=True)])
            return {"ok": True, "status": "verified", "evidence": "button updated"}

        session.desktop.execute.side_effect = fake_execute

        # 1. Successful instant command
        res = await session.process_command(Command(CommandKind.SCROLL, "scroll", {"x": 100, "y": 100, "dx": 0, "dy": -50}), provider_name="instant:local")
        self.assertTrue(res["ok"])
        self.assertEqual(len(session.telemetry.samples), 1)
        s0 = session.telemetry.samples[0]
        self.assertEqual(s0.clock_origin, DEFAULT_CLOCK_ORIGIN)
        self.assertIsNotNone(s0.goal_id)
        self.assertIsNotNone(s0.attempt_id)
        self.assertIn("admission", s0.boundaries_ns)
        self.assertIn("local_authorization", s0.boundaries_ns)
        self.assertIn("native_commit", s0.boundaries_ns)
        self.assertIn("observed_effect", s0.boundaries_ns)
        self.assertIn("visible_response", s0.boundaries_ns)
        # Instant command never invents model output timestamps
        self.assertIsNone(s0.spans_ms.get("first_output_ms"))
        self.assertIsNone(s0.spans_ms.get("proposal_ms"))
        self.assertIsNotNone(s0.spans_ms.get("commit_ms"))
        self.assertIsNotNone(s0.spans_ms.get("observed_effect_ms"))
        self.assertTrue(s0.cold_start)

        # 2. Failed/denied call is recorded with ok=False and missing commit/effect spans
        denied = await session.process_command(Command(CommandKind.CLICK, "click", {"element": 999}), provider_name="instant:local")
        self.assertFalse(denied["ok"])
        self.assertEqual(len(session.telemetry.samples), 2)
        s1 = session.telemetry.samples[1]
        self.assertFalse(s1.ok)
        self.assertEqual(s1.failed_reason, denied["status"])
        self.assertIn(s1.failed_reason, {"denied", "blocked"})
        self.assertIsNone(s1.spans_ms.get("observed_effect_ms"))
        self.assertIsNone(s1.spans_ms.get("commit_ms"))
        self.assertFalse(s1.cold_start)

    async def test_dry_run_planner_records_first_model_output(self) -> None:
        session = BrainSession(providers=[parse_provider_spec("ollama:fixture")], mode=ExecutionMode.DRY_RUN)
        from planner_fixture import FakeAdapter
        session.router.adapters[0] = FakeAdapter(session.router.specs[0])
        outcome = await session.run_task("Highlight the search bar and guide me")
        self.assertEqual(outcome["route"], "planner")
        self.assertGreaterEqual(len(session.telemetry.samples), 1)
        s = session.telemetry.samples[0]
        self.assertEqual(s.route, "planner:ollama:fixture")
        self.assertIn("first_model_output", s.boundaries_ns)
        self.assertIn("proposal_completion", s.boundaries_ns)
        self.assertIsNone(s.spans_ms.get("observed_effect_ms"))


if __name__ == "__main__":
    unittest.main()
