"""Boundary-based Timing Telemetry Recorder, JSONL replay table, and receipt exporter.

Implements the Canopy Gap H timing contract:
- Shared `goal_id`, `revision`, `attempt_id`, `clock_origin`, and monotonic timestamps.
- Measures the 8 distinct boundaries: admission, snapshot_readiness, first_model_output,
  proposal_completion, local_authorization, native_commit, observed_effect, visible_response.
- Distinguishes missing measurements (`None`) from measured zero (`0.0`).
- Computes durations on a single clock origin; records cross-clock intervals separately.
- Never adds overlapping spans when computing end-to-end totals.
- Reports nearest-rank p50/p95 with sample count, missing count, route, and cold vs warm start.
"""

from __future__ import annotations

import json
import math
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

DEFAULT_CLOCK_ORIGIN = "brain.monotonic"

BOUNDARY_NAMES: tuple[str, ...] = (
    "admission",
    "snapshot_readiness",
    "first_model_output",
    "proposal_completion",
    "local_authorization",
    "native_commit",
    "observed_effect",
    "visible_response",
)

# Canonical sequential boundary spans derived from monotonic timestamps on one clock.
SPAN_DEFINITIONS: dict[str, tuple[str, str]] = {
    "snapshot_ms": ("admission", "snapshot_readiness"),
    "first_output_ms": ("snapshot_readiness", "first_model_output"),
    "proposal_ms": ("first_model_output", "proposal_completion"),
    "authorization_ms": ("proposal_completion", "local_authorization"),
    "commit_ms": ("local_authorization", "native_commit"),
    "observed_effect_ms": ("native_commit", "observed_effect"),
    "visible_response_ms": ("observed_effect", "visible_response"),
}

LEGACY_CLOCK_FIELDS: tuple[str, ...] = (
    "observation_ms",
    "transport_ms",
    "inference_ms",
    "dispatch_ms",
    "app_response_ms",
    "feedback_ms",
    "verification_ms",
)


def _is_valid_number(value: Any) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(float(value))
    )


def now_monotonic_ns() -> int:
    """Monotonic clock timestamp in integer nanoseconds for `brain.monotonic`."""
    return time.monotonic_ns()


def percentile(values: list[float | None] | tuple[float | None, ...], pct: float) -> float | None:
    """Nearest-rank percentile over measured finite values only.

    Missing (`None`) and non-finite entries are excluded rather than treated as 0.0.
    Returns `None` when no valid measurements exist.
    """
    valid = sorted(float(v) for v in values if _is_valid_number(v))
    if not valid:
        return None
    if pct <= 0:
        return round(valid[0], 2)
    if pct >= 100:
        return round(valid[-1], 2)
    rank = max(1, min(len(valid), math.ceil((pct / 100.0) * len(valid))))
    return round(valid[rank - 1], 2)


def non_overlapping_total_ms(intervals: list[tuple[float, float]] | tuple[tuple[float, float], ...]) -> float | None:
    """Merge overlapping `(start_ms, end_ms)` intervals and sum their union length.

    Inverted (`end_ms < start_ms`) or non-finite intervals are ignored so out-of-order
    data never produces negative totals. Returns `None` when no valid interval exists.
    """
    valid: list[tuple[float, float]] = []
    for start, end in intervals:
        if not (_is_valid_number(start) and _is_valid_number(end)):
            continue
        s, e = float(start), float(end)
        if e < s:
            continue
        valid.append((s, e))
    if not valid:
        return None
    valid.sort(key=lambda pair: (pair[0], pair[1]))
    merged_start, merged_end = valid[0]
    total = 0.0
    for s, e in valid[1:]:
        if s <= merged_end:
            if e > merged_end:
                merged_end = e
        else:
            total += merged_end - merged_start
            merged_start, merged_end = s, e
    total += merged_end - merged_start
    return round(total, 2)


@dataclass(slots=True)
class TimingEvent:
    """Single monotonic boundary timestamp linked to a goal revision and attempt."""

    goal_id: str
    revision: int
    attempt_id: str
    boundary: str
    clock_origin: str
    monotonic_ns: int
    route: str = "unknown"
    cold_start: bool | None = None
    ok: bool | None = None
    detail: str = ""

    @property
    def monotonic_ms(self) -> float:
        return self.monotonic_ns / 1_000_000.0

    @classmethod
    def from_ms(
        cls,
        *,
        goal_id: str,
        revision: int,
        attempt_id: str,
        boundary: str,
        clock_origin: str = DEFAULT_CLOCK_ORIGIN,
        monotonic_ms: float,
        route: str = "unknown",
        cold_start: bool | None = None,
        ok: bool | None = None,
        detail: str = "",
    ) -> TimingEvent:
        return cls(
            goal_id=goal_id,
            revision=revision,
            attempt_id=attempt_id,
            boundary=boundary,
            clock_origin=clock_origin,
            monotonic_ns=round(monotonic_ms * 1_000_000),
            route=route,
            cold_start=cold_start,
            ok=ok,
            detail=detail,
        )


def span_duration_ms(
    start: TimingEvent | None,
    end: TimingEvent | None,
) -> tuple[float | None, str | None]:
    """Compute a duration between two boundary events on the same clock origin.

    Returns `(duration_ms, issue)` where `issue` is `None` on success, or one of:
    `"missing"`, `"clock_origin_mismatch"`, `"out_of_order"`.
    """
    if start is None or end is None:
        return None, "missing"
    if start.clock_origin != end.clock_origin:
        return None, "clock_origin_mismatch"
    if end.monotonic_ns < start.monotonic_ns:
        return None, "out_of_order"
    return round((end.monotonic_ns - start.monotonic_ns) / 1_000_000.0, 2), None


@dataclass(slots=True)
class ClockSample:
    """Recorded telemetry sample for a single command/attempt.

    Every duration field defaults to `None` (unmeasured / missing), never `0.0`.
    """

    cmd_id: str
    command: str
    mode: str
    provider: str
    ok: bool
    wrong_target: bool = False
    observation_ms: float | None = None
    transport_ms: float | None = None
    inference_ms: float | None = None
    dispatch_ms: float | None = None
    app_response_ms: float | None = None
    feedback_ms: float | None = None
    verification_ms: float | None = None
    # Gap H provenance and boundary instrumentation
    goal_id: str | None = None
    revision: int | None = None
    attempt_id: str | None = None
    clock_origin: str | None = None
    route: str = "unknown"
    cold_start: bool | None = None
    failed_reason: str | None = None
    boundaries_ns: dict[str, int] = field(default_factory=dict)
    spans_ms: dict[str, float | None] = field(default_factory=dict)
    external_intervals_ms: dict[str, dict[str, Any]] = field(default_factory=dict)
    anomalies: list[str] = field(default_factory=list)
    end_to_end_ms: float | None = None
    intervals_ms: list[tuple[float, float]] = field(default_factory=list)
    ts: float = field(default_factory=time.time)

    @property
    def total_ms(self) -> float | None:
        """Non-overlapping total duration in ms, or `None` if unmeasured."""
        if _is_valid_number(self.end_to_end_ms):
            return round(float(self.end_to_end_ms), 2)
        if self.intervals_ms:
            return non_overlapping_total_ms(self.intervals_ms)
        if self.boundaries_ns:
            intervals: list[tuple[float, float]] = []
            for start_b, end_b in SPAN_DEFINITIONS.values():
                s = self.boundaries_ns.get(start_b)
                e = self.boundaries_ns.get(end_b)
                if s is not None and e is not None and e >= s:
                    intervals.append((s / 1_000_000.0, e / 1_000_000.0))
            if intervals:
                return non_overlapping_total_ms(intervals)
        measured_legacy = [
            float(getattr(self, name))
            for name in LEGACY_CLOCK_FIELDS
            if _is_valid_number(getattr(self, name))
        ]
        if measured_legacy:
            return round(sum(measured_legacy), 2)
        return None


class AttemptTrace:
    """Collects boundary timestamps for one `(goal_id, revision, attempt_id)` attempt."""

    def __init__(
        self,
        *,
        goal_id: str,
        revision: int,
        attempt_id: str,
        route: str,
        clock_origin: str = DEFAULT_CLOCK_ORIGIN,
        cold_start: bool | None = None,
    ) -> None:
        self.goal_id = goal_id
        self.revision = revision
        self.attempt_id = attempt_id
        self.route = route
        self.clock_origin = clock_origin
        self.cold_start = cold_start
        self.events: dict[str, TimingEvent] = {}
        self.external_intervals: dict[str, dict[str, Any]] = {}
        self.anomalies: list[str] = []

    def _add_anomaly(self, tag: str) -> None:
        if tag not in self.anomalies:
            self.anomalies.append(tag)

    def mark(
        self,
        boundary: str,
        *,
        monotonic_ns: int | None = None,
        clock_origin: str | None = None,
        detail: str = "",
    ) -> TimingEvent:
        origin = clock_origin or self.clock_origin
        ts_ns = now_monotonic_ns() if monotonic_ns is None else monotonic_ns
        event = TimingEvent(
            goal_id=self.goal_id,
            revision=self.revision,
            attempt_id=self.attempt_id,
            boundary=boundary,
            clock_origin=origin,
            monotonic_ns=ts_ns,
            route=self.route,
            cold_start=self.cold_start,
            detail=detail,
        )
        self.ingest_event(event)
        return event

    def ingest_event(self, event: TimingEvent) -> None:
        """Accept a timing event even if it arrives out of chronological order."""
        if event.clock_origin != self.clock_origin:
            self._add_anomaly(f"clock_origin_mismatch:{event.boundary}:{event.clock_origin}")
            self.external_intervals[f"boundary:{event.boundary}"] = {
                "clock_origin": event.clock_origin,
                "monotonic_ms": round(event.monotonic_ns / 1_000_000.0, 2),
                "duration_ms": None,
                "detail": event.detail or "different_clock_origin",
            }
            return
        if event.boundary in self.events:
            existing = self.events[event.boundary]
            if event.monotonic_ns < existing.monotonic_ns:
                self._add_anomaly(f"out_of_order_duplicate:{event.boundary}")
            return
        self.events[event.boundary] = event

    def record_external_interval(
        self,
        name: str,
        duration_ms: float | None,
        *,
        clock_origin: str,
        detail: str = "",
    ) -> None:
        """Record a provider-side or native interval on a different clock without mixing."""
        self.external_intervals[name] = {
            "clock_origin": clock_origin,
            "duration_ms": round(float(duration_ms), 2) if _is_valid_number(duration_ms) else None,
            "detail": detail,
        }

    def span_ms(self, start_boundary: str, end_boundary: str, *, label: str | None = None) -> float | None:
        start = self.events.get(start_boundary)
        end = self.events.get(end_boundary)
        duration, issue = span_duration_ms(start, end)
        if issue in ("out_of_order", "clock_origin_mismatch"):
            self._add_anomaly(f"{issue}:{label or f'{start_boundary}->{end_boundary}'}")
        return duration

    def compute_spans(self) -> dict[str, float | None]:
        spans: dict[str, float | None] = {}
        for name, (start_b, end_b) in SPAN_DEFINITIONS.items():
            spans[name] = self.span_ms(start_b, end_b, label=name)
        return spans

    def compute_intervals_ms(self) -> list[tuple[float, float]]:
        """Collect all valid non-inverted boundary intervals on the primary clock origin."""
        intervals: list[tuple[float, float]] = []
        for name, (start_b, end_b) in SPAN_DEFINITIONS.items():
            s = self.events.get(start_b)
            e = self.events.get(end_b)
            if s is None or e is None or s.clock_origin != e.clock_origin:
                continue
            if e.monotonic_ns < s.monotonic_ns:
                self._add_anomaly(f"out_of_order:{name}")
                continue
            intervals.append((s.monotonic_ns / 1_000_000.0, e.monotonic_ns / 1_000_000.0))
        if not intervals and len(self.events) >= 2:
            # Fallback for sparse boundary sets (e.g. admission -> visible_response on one clock):
            # only pair monotonically ordered endpoints that exist in BOUNDARY_NAMES order.
            ordered = [self.events[b] for b in BOUNDARY_NAMES if b in self.events]
            if len(ordered) >= 2:
                for prev, curr in zip(ordered, ordered[1:]):
                    if curr.monotonic_ns < prev.monotonic_ns:
                        self._add_anomaly(f"out_of_order:{prev.boundary}->{curr.boundary}")
                        continue
                    intervals.append((prev.monotonic_ns / 1_000_000.0, curr.monotonic_ns / 1_000_000.0))
        return intervals

    def detect_sequence_anomalies(self) -> None:
        """Flag any later boundary whose monotonic timestamp precedes an earlier one."""
        seen: list[TimingEvent] = [self.events[b] for b in BOUNDARY_NAMES if b in self.events]
        for prev, curr in zip(seen, seen[1:]):
            if curr.monotonic_ns < prev.monotonic_ns:
                self._add_anomaly(f"out_of_order:{prev.boundary}->{curr.boundary}")

    def to_sample(
        self,
        *,
        cmd_id: str,
        command: str,
        mode: str,
        provider: str,
        ok: bool,
        wrong_target: bool = False,
        failed_reason: str | None = None,
        cold_start: bool | None = None,
    ) -> ClockSample:
        self.detect_sequence_anomalies()
        spans = self.compute_spans()
        intervals = self.compute_intervals_ms()
        total = non_overlapping_total_ms(intervals)

        # Compute direct, non-overlapping values for legacy columns only when measured.
        inference_ms: float | None = None
        if "first_model_output" in self.events and "proposal_completion" in self.events:
            inference_ms = self.span_ms("first_model_output", "proposal_completion", label="inference_ms")
            if "snapshot_readiness" in self.events:
                full_model = self.span_ms("snapshot_readiness", "proposal_completion", label="model_total_ms")
                if full_model is not None:
                    inference_ms = full_model
        elif "snapshot_readiness" in self.events and "proposal_completion" in self.events:
            inference_ms = self.span_ms("snapshot_readiness", "proposal_completion", label="inference_ms")

        effective_cold = self.cold_start if cold_start is None else cold_start
        return ClockSample(
            cmd_id=cmd_id,
            command=command,
            mode=mode,
            provider=provider,
            ok=ok,
            wrong_target=wrong_target,
            observation_ms=spans.get("snapshot_ms"),
            transport_ms=None,
            inference_ms=inference_ms,
            dispatch_ms=spans.get("commit_ms"),
            app_response_ms=None,
            feedback_ms=spans.get("observed_effect_ms"),
            verification_ms=None,
            goal_id=self.goal_id,
            revision=self.revision,
            attempt_id=self.attempt_id,
            clock_origin=self.clock_origin,
            route=self.route,
            cold_start=effective_cold,
            failed_reason=failed_reason,
            boundaries_ns={name: ev.monotonic_ns for name, ev in self.events.items()},
            spans_ms=spans,
            external_intervals_ms=dict(self.external_intervals),
            anomalies=list(self.anomalies),
            end_to_end_ms=total,
            intervals_ms=intervals,
        )


def _metric_stats(samples: list[ClockSample], extractor) -> dict[str, Any]:
    """Compute nearest-rank p50/p95, sample count, missing count, and cold/warm breakdown."""
    all_values: list[float | None] = [extractor(s) for s in samples]
    measured = [float(v) for v in all_values if _is_valid_number(v)]
    missing_count = len(all_values) - len(measured)

    cold_values = [
        float(v) for s, v in zip(samples, all_values)
        if s.cold_start is True and _is_valid_number(v)
    ]
    warm_values = [
        float(v) for s, v in zip(samples, all_values)
        if s.cold_start is False and _is_valid_number(v)
    ]
    routes = sorted({s.route for s in samples if s.route})
    return {
        "sample_count": len(measured),
        "missing_count": missing_count,
        "p50_ms": percentile(measured, 50),
        "p95_ms": percentile(measured, 95),
        "cold_count": len(cold_values),
        "warm_count": len(warm_values),
        "cold_p50_ms": percentile(cold_values, 50),
        "cold_p95_ms": percentile(cold_values, 95),
        "warm_p50_ms": percentile(warm_values, 50),
        "warm_p95_ms": percentile(warm_values, 95),
        "routes": routes,
    }


def _fmt_cell(value: float | None, width: int = 6) -> str:
    if value is None or not _is_valid_number(value):
        return f"{'-':>{width}}"
    return f"{float(value):>{width}.1f}"


class TelemetryRecorder:
    """In-memory + optional JSONL boundary telemetry recorder."""

    def __init__(self, jsonl_path: Path | None = None, *, clock_origin: str = DEFAULT_CLOCK_ORIGIN) -> None:
        self.jsonl_path = jsonl_path
        self.clock_origin = clock_origin
        self.samples: list[ClockSample] = []
        self.events: list[TimingEvent] = []
        self._seen_routes: set[tuple[str, str]] = set()

    def classify_cold_start(self, route: str, provider: str) -> bool:
        """Mark the first observed call for a `(route, provider)` pair as cold start."""
        key = (route, provider)
        if key in self._seen_routes:
            return False
        self._seen_routes.add(key)
        return True

    def record(self, sample: ClockSample) -> None:
        if sample.cold_start is None and sample.provider:
            sample.cold_start = self.classify_cold_start(sample.route, sample.provider)
        else:
            self._seen_routes.add((sample.route, sample.provider))
        self.samples.append(sample)
        if self.jsonl_path is not None:
            self.jsonl_path.parent.mkdir(parents=True, exist_ok=True)
            payload = asdict(sample)
            with self.jsonl_path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(payload, separators=(",", ":")) + "\n")

    def record_event(self, event: TimingEvent) -> None:
        """Append an individual timing event (may arrive out of chronological order)."""
        self.events.append(event)

    def materialize_events(
        self,
        *,
        clock_origin: str | None = None,
        cmd_id_prefix: str = "ev",
    ) -> list[ClockSample]:
        """Group ingested `TimingEvent`s by `(goal_id, revision, attempt_id)` into samples."""
        origin = clock_origin or self.clock_origin
        grouped: dict[tuple[str, int, str], list[TimingEvent]] = {}
        for ev in self.events:
            grouped.setdefault((ev.goal_id, ev.revision, ev.attempt_id), []).append(ev)
        built: list[ClockSample] = []
        for idx, ((goal_id, revision, attempt_id), evs) in enumerate(grouped.items(), start=1):
            route = next((e.route for e in evs if e.route and e.route != "unknown"), "unknown")
            trace = AttemptTrace(
                goal_id=goal_id,
                revision=revision,
                attempt_id=attempt_id,
                route=route,
                clock_origin=origin,
            )
            ok_flags = [e.ok for e in evs if e.ok is not None]
            ok = all(ok_flags) if ok_flags else True
            cold_flags = [e.cold_start for e in evs if e.cold_start is not None]
            cold = cold_flags[0] if cold_flags else None
            for ev in evs:
                trace.ingest_event(ev)
            built.append(
                trace.to_sample(
                    cmd_id=f"{cmd_id_prefix}_{idx:04d}",
                    command=route,
                    mode="trace",
                    provider=route,
                    ok=ok,
                    cold_start=cold,
                )
            )
        return built

    def finalize_trace(
        self,
        trace: AttemptTrace,
        *,
        cmd_id: str,
        command: str,
        mode: str,
        provider: str,
        ok: bool,
        wrong_target: bool = False,
        failed_reason: str | None = None,
    ) -> ClockSample:
        cold_start = (
            trace.cold_start
            if trace.cold_start is not None
            else self.classify_cold_start(trace.route, provider)
        )
        sample = trace.to_sample(
            cmd_id=cmd_id,
            command=command,
            mode=mode,
            provider=provider,
            ok=ok,
            wrong_target=wrong_target,
            failed_reason=failed_reason,
            cold_start=cold_start,
        )
        self.record(sample)
        return sample

    @classmethod
    def load_jsonl(cls, path: Path) -> TelemetryRecorder:
        rec = cls(jsonl_path=path)
        if not path.exists():
            return rec
        for line in path.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            obj = json.loads(line)
            if "intervals_ms" in obj and isinstance(obj["intervals_ms"], list):
                obj["intervals_ms"] = [
                    (float(pair[0]), float(pair[1]))
                    for pair in obj["intervals_ms"]
                    if isinstance(pair, (list, tuple)) and len(pair) == 2
                ]
            sample = ClockSample(**obj)
            rec.samples.append(sample)
            rec._seen_routes.add((sample.route, sample.provider))
        return rec

    def summary(self) -> dict[str, Any]:
        totals = [s.total_ms for s in self.samples]
        measured_totals = [v for v in totals if v is not None]
        passed = sum(1 for s in self.samples if s.ok)
        failed = len(self.samples) - passed
        wrong = sum(1 for s in self.samples if s.wrong_target)
        missing_count = len(self.samples) - len(measured_totals)
        anomalies_count = sum(len(s.anomalies) for s in self.samples)
        routes = sorted({s.route for s in self.samples if s.route})
        providers = sorted({s.provider for s in self.samples if s.provider})

        spans_summary: dict[str, dict[str, Any]] = {}
        for span_name in SPAN_DEFINITIONS:
            spans_summary[span_name] = _metric_stats(
                self.samples,
                lambda s, name=span_name: s.spans_ms.get(name),
            )
        spans_summary["total_ms"] = _metric_stats(self.samples, lambda s: s.total_ms)

        by_route: dict[str, dict[str, Any]] = {}
        for route in routes:
            route_samples = [s for s in self.samples if s.route == route]
            route_metrics: dict[str, Any] = {
                span_name: _metric_stats(
                    route_samples,
                    lambda s, name=span_name: s.spans_ms.get(name),
                )
                for span_name in SPAN_DEFINITIONS
            }
            route_metrics["total_ms"] = _metric_stats(route_samples, lambda s: s.total_ms)
            by_route[route] = route_metrics

        return {
            "count": len(self.samples),
            "passed": passed,
            "failed_count": failed,
            "pass_rate": round(passed / len(self.samples), 4) if self.samples else None,
            "wrong_target_count": wrong,
            "missing_count": missing_count,
            "anomalies_count": anomalies_count,
            "clock_origin": self.clock_origin,
            "routes": routes,
            "providers": providers,
            "p50_total_ms": percentile(totals, 50),
            "p95_total_ms": percentile(totals, 95),
            "p99_total_ms": percentile(totals, 99),
            "p50_inference_ms": percentile([s.inference_ms for s in self.samples], 50),
            "p50_verification_ms": percentile([s.verification_ms for s in self.samples], 50),
            "spans": spans_summary,
            "by_route": by_route,
        }

    def export_receipt(self) -> dict[str, Any]:
        """Export full provenance receipt comparing UI, receipt, and independent trace."""
        return {
            "schema_version": 2,
            "clock_origin": self.clock_origin,
            "summary": self.summary(),
            "samples": [
                {
                    **asdict(s),
                    "total_ms": s.total_ms,
                }
                for s in self.samples
            ],
        }

    def format_table(self) -> str:
        if not self.samples:
            return "No measurements"
        header = (
            f"{'CMD':<8} {'OK':<4} {'OBS':>6} {'NET':>6} {'LLM':>7} {'DSP':>6} "
            f"{'APP':>6} {'FBK':>6} {'VER':>6} {'TOTAL':>7}  COMMAND"
        )
        rows = [header, "-" * len(header)]
        for s in self.samples:
            rows.append(
                f"{s.cmd_id:<8} {'yes' if s.ok else 'NO':<4} "
                f"{_fmt_cell(s.observation_ms)} {_fmt_cell(s.transport_ms)} {_fmt_cell(s.inference_ms, 7)} "
                f"{_fmt_cell(s.dispatch_ms)} {_fmt_cell(s.app_response_ms)} {_fmt_cell(s.feedback_ms)} "
                f"{_fmt_cell(s.verification_ms)} {_fmt_cell(s.total_ms, 7)}  {s.command[:40]}"
            )
        summ = self.summary()
        p50 = f"{summ['p50_total_ms']}ms" if summ["p50_total_ms"] is not None else "No measurements"
        p95 = f"{summ['p95_total_ms']}ms" if summ["p95_total_ms"] is not None else "No measurements"
        rows.append(
            f"\nSummary: {summ['passed']}/{summ['count']} ok | wrong_target={summ['wrong_target_count']} | "
            f"missing={summ['missing_count']} | p50={p50} p95={p95}"
        )
        return "\n".join(rows)
