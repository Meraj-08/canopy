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
import re
import time
from dataclasses import asdict, dataclass, field, fields
from pathlib import Path
from typing import Any

DEFAULT_CLOCK_ORIGIN = "brain.monotonic"

BOUNDARY_NAMES: tuple[str, ...] = (
    "speech_start",
    "admission",
    "snapshot_readiness",
    "first_model_output",
    "proposal_completion",
    "local_authorization",
    "native_commit",
    "observed_effect",
    "first_reversible_action",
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

# Canonical end-to-end latency milestones measured from `admission` on a single clock.
# Note: `native_commit` is dispatch only; `observed_effect` is the first acknowledged action.
MILESTONE_DEFINITIONS: dict[str, tuple[str, str]] = {
    "time_to_first_model_output_ms": ("admission", "first_model_output"),
    "time_to_native_commit_ms": ("admission", "native_commit"),
    "time_to_first_ack_action_ms": ("admission", "observed_effect"),
    "time_to_first_reversible_action_ms": ("speech_start", "first_reversible_action"),
    "time_to_visible_response_ms": ("admission", "visible_response"),
}

# Targets the brain can check on its own clock. First visible feedback (200 ms) and
# takeover happen on the Mac and are measured there, in ResponseTiming.swift.
MILESTONE_BUDGETS_MS: dict[str, float] = {"time_to_first_ack_action_ms": 1500.0}

LEGACY_CLOCK_FIELDS: tuple[str, ...] = (
    "observation_ms",
    "transport_ms",
    "inference_ms",
    "dispatch_ms",
    "app_response_ms",
    "feedback_ms",
    "verification_ms",
)

_SECRET_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"\bsk-[A-Za-z0-9_-]{12,}\b"),
    re.compile(r"\bgh[pousr]_[A-Za-z0-9]{16,}\b"),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    re.compile(r"\bAIza[0-9A-Za-z_-]{20,}\b"),
    re.compile(r"(?i)(bearer\s+)[^\s\"',;]+"),
    re.compile(
        r"""(?i)\b([A-Z_]*(?:API_KEY|TOKEN|SECRET|PASSWORD)[A-Z_]*\s*[=:]\s*)(?:"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|[^\s"',;]+)"""
    ),
)


class ComparabilityError(ValueError):
    """Raised when telemetry samples mix clock origins or are otherwise incomparable."""


def redact_text(text: str) -> str:
    """Mask common API keys, bearer tokens, and credential assignments in output text."""
    if not text:
        return text
    redacted = text
    for pattern in _SECRET_PATTERNS:
        if pattern.groups == 2:
            redacted = pattern.sub(r"\1[REDACTED]", redacted)
        elif pattern.groups == 1:
            redacted = pattern.sub(r"\1[REDACTED]", redacted)
        else:
            redacted = pattern.sub("[REDACTED]", redacted)
    return redacted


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
        # Set only from a real measurement. Both lie inside a boundary span, so never add them to a total.
        self.transport_ms: float | None = None
        self.app_response_ms: float | None = None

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
            # Exclude speech_start/first_reversible_action so end_to_end_ms always measures from admission.
            ordered = [
                self.events[b]
                for b in BOUNDARY_NAMES
                if b not in ("speech_start", "first_reversible_action") and b in self.events
            ]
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
            transport_ms=_normalize_non_negative_ms(self.transport_ms),
            inference_ms=inference_ms,
            dispatch_ms=spans.get("commit_ms"),
            app_response_ms=_normalize_non_negative_ms(self.app_response_ms),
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


def compute_milestone_ms(sample: ClockSample, milestone: str) -> float | None:
    """Compute a milestone duration from `boundaries_ns` on a single clock origin.

    Returns `None` when either endpoint is missing, inverted, or not on a valid integer ns clock.
    Never coerces missing measurements to `0.0`.
    """
    pair = MILESTONE_DEFINITIONS.get(milestone)
    if pair is None or not sample.boundaries_ns:
        return None
    start_b, end_b = pair
    start_ns = sample.boundaries_ns.get(start_b)
    end_ns = sample.boundaries_ns.get(end_b)
    if start_ns is None or end_ns is None:
        return None
    if not (_is_valid_number(start_ns) and _is_valid_number(end_ns)):
        return None
    if end_ns < start_ns:
        return None
    return round((float(end_ns) - float(start_ns)) / 1_000_000.0, 2)


def validate_comparability(
    samples: list[ClockSample],
    *,
    require_clock_origin: bool = False,
    allow_mixed_modes: bool = True,
    allow_mixed_routes: bool = True,
    allow_mixed_providers: bool = True,
    reject_anomalies: bool = False,
) -> list[str]:
    """Check whether telemetry samples share a comparable clock origin and axes."""
    issues: list[str] = []
    if not samples:
        return issues

    origins = sorted({s.clock_origin for s in samples if s.clock_origin})
    missing_origin = sum(1 for s in samples if not s.clock_origin)
    if len(origins) > 1:
        issues.append(f"mixed_clock_origins: {', '.join(origins)}")
    if require_clock_origin and missing_origin:
        issues.append(f"missing_clock_origin: {missing_origin} sample(s)")

    if not allow_mixed_modes:
        modes = sorted({s.mode for s in samples if s.mode})
        if len(modes) > 1:
            issues.append(f"mixed_modes: {', '.join(modes)}")
    if not allow_mixed_routes:
        routes = sorted({s.route for s in samples if s.route})
        if len(routes) > 1:
            issues.append(f"mixed_routes: {', '.join(routes)}")
    if not allow_mixed_providers:
        providers = sorted({s.provider for s in samples if s.provider})
        if len(providers) > 1:
            issues.append(f"mixed_providers: {', '.join(providers)}")
    if reject_anomalies:
        anomaly_samples = sum(1 for s in samples if s.anomalies)
        if anomaly_samples:
            issues.append(f"timing_anomalies: {anomaly_samples} sample(s)")
    return issues


def _normalize_non_negative_ms(value: Any) -> float | None:
    """Return float ms for finite non-negative numbers, else `None` (never keep negative durations)."""
    if not _is_valid_number(value):
        return None
    f = float(value)
    return None if f < 0 else f


def _milestone_stats(samples: list[ClockSample], milestone: str) -> dict[str, Any]:
    """Aggregate milestone stats once per `(goal_id, admission_ns)` when provenance exists.

    Multi-step plans copy the same `goal_id` and `admission` timestamp onto every step trace
    while advancing `revision` per observation; grouping by `(goal_id, admission_ns)` and
    taking the earliest valid value prevents counting later steps as separate "first actions".
    Samples without `goal_id` or `admission` remain independent.
    """
    groups: dict[tuple[str, int] | tuple[str, int, str], list[ClockSample]] = {}
    for idx, sample in enumerate(samples):
        speech_start = sample.boundaries_ns.get("speech_start") if milestone == "time_to_first_reversible_action_ms" else None
        adm = sample.boundaries_ns.get("admission")
        if speech_start is not None and _is_valid_number(speech_start):
            key: tuple[str, int] | tuple[str, int, str] = ("__speech__", int(speech_start))
        elif sample.goal_id and adm is not None and _is_valid_number(adm):
            key = (sample.goal_id, int(adm))
        else:
            key = ("__independent__", idx, "")
        groups.setdefault(key, []).append(sample)

    all_values: list[float | None] = []
    cold_values: list[float] = []
    warm_values: list[float] = []
    routes_set: set[str] = set()
    for group in groups.values():
        measured_in_group = [
            float(v)
            for s in group
            if _is_valid_number(v := compute_milestone_ms(s, milestone))
        ]
        value: float | None = min(measured_in_group) if measured_in_group else None
        all_values.append(value)
        for s in group:
            if s.route:
                routes_set.add(s.route)
        if value is not None:
            cold_flags = [s.cold_start for s in group if s.cold_start is not None]
            if any(cold_flags):
                cold_values.append(value)
            elif cold_flags and all(f is False for f in cold_flags):
                warm_values.append(value)

    measured = [float(v) for v in all_values if _is_valid_number(v)]
    missing_count = len(all_values) - len(measured)
    budget = MILESTONE_BUDGETS_MS.get(milestone)
    return {
        "budget_ms": budget,
        # None without a target or a measurement. Missing samples never count as met.
        "within_budget_count": None if budget is None or not measured else sum(v <= budget for v in measured),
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
        "routes": sorted(routes_set),
    }


def _sample_from_dict(obj: dict[str, Any]) -> ClockSample:
    """Build a `ClockSample` from a parsed JSONL object, preserving `None` vs `0.0`."""
    known = {f.name for f in fields(ClockSample)}
    filtered = {k: v for k, v in obj.items() if k in known}
    for mapping_field in ("boundaries_ns", "spans_ms", "external_intervals_ms"):
        if mapping_field in filtered and not isinstance(filtered[mapping_field], dict):
            raise ValueError(f"field '{mapping_field}' must be an object/dict")
    for list_field in ("anomalies", "intervals_ms"):
        if list_field in filtered and not isinstance(filtered[list_field], list):
            raise ValueError(f"field '{list_field}' must be a list")
    if "spans_ms" in filtered:
        filtered["spans_ms"] = {
            k: _normalize_non_negative_ms(v)
            for k, v in filtered["spans_ms"].items()
        }
    for legacy_field in LEGACY_CLOCK_FIELDS:
        if legacy_field in filtered:
            filtered[legacy_field] = _normalize_non_negative_ms(filtered[legacy_field])
    if "end_to_end_ms" in filtered:
        filtered["end_to_end_ms"] = _normalize_non_negative_ms(filtered["end_to_end_ms"])
    if "intervals_ms" in filtered:
        parsed_intervals: list[tuple[float, float]] = []
        for pair in filtered["intervals_ms"]:
            if not (isinstance(pair, (list, tuple)) and len(pair) == 2):
                raise ValueError("each entry in 'intervals_ms' must be a 2-element array")
            parsed_intervals.append((float(pair[0]), float(pair[1])))
        filtered["intervals_ms"] = parsed_intervals
    return ClockSample(**filtered)


def compare_reports(
    baseline: dict[str, Any],
    candidate: dict[str, Any],
    *,
    require_same_mode: bool = False,
) -> dict[str, Any]:
    """Compare two replay reports produced by `TelemetryRecorder.replay_report()`.

    Raises `ComparabilityError` when clock origins differ, are missing on non-empty inputs,
    or (when `require_same_mode=True`) execution modes do not match.
    """
    base_comp = baseline.get("comparability", {})
    cand_comp = candidate.get("comparability", {})
    base_count = baseline.get("summary", {}).get("count", 0)
    cand_count = candidate.get("summary", {}).get("count", 0)

    issues: list[str] = []
    base_origin = baseline.get("clock_origin")
    cand_origin = candidate.get("clock_origin")
    if base_count and not base_origin:
        issues.append("missing_clock_origin: baseline")
    if cand_count and not cand_origin:
        issues.append("missing_clock_origin: candidate")
    if base_origin and cand_origin and base_origin != cand_origin:
        issues.append(f"mixed_clock_origins: baseline={base_origin}, candidate={cand_origin}")

    if require_same_mode and base_count and cand_count:
        base_modes = sorted(base_comp.get("modes", []))
        cand_modes = sorted(cand_comp.get("modes", []))
        if base_modes != cand_modes:
            issues.append(f"mixed_modes: baseline={base_modes}, candidate={cand_modes}")

    if issues:
        raise ComparabilityError("; ".join(issues))

    def _diff_section(key: str) -> dict[str, dict[str, Any]]:
        b_sec = baseline.get(key, {})
        c_sec = candidate.get(key, {})
        out: dict[str, dict[str, Any]] = {}
        for metric in sorted(set(b_sec) | set(c_sec)):
            b = b_sec.get(metric, {})
            c = c_sec.get(metric, {})
            bp50, cp50 = b.get("p50_ms"), c.get("p50_ms")
            bp95, cp95 = b.get("p95_ms"), c.get("p95_ms")
            out[metric] = {
                "baseline_sample_count": b.get("sample_count", 0),
                "baseline_missing_count": b.get("missing_count", 0),
                "baseline_p50_ms": bp50,
                "baseline_p95_ms": bp95,
                "candidate_sample_count": c.get("sample_count", 0),
                "candidate_missing_count": c.get("missing_count", 0),
                "candidate_p50_ms": cp50,
                "candidate_p95_ms": cp95,
                "delta_p50_ms": round(cp50 - bp50, 2) if (_is_valid_number(bp50) and _is_valid_number(cp50)) else None,
                "delta_p95_ms": round(cp95 - bp95, 2) if (_is_valid_number(bp95) and _is_valid_number(cp95)) else None,
            }
        return out

    return {
        "schema_version": 1,
        "clock_origin": base_origin or cand_origin,
        "baseline_count": base_count,
        "candidate_count": cand_count,
        "milestones": _diff_section("milestones"),
        "spans": _diff_section("spans"),
    }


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
            rec.samples.append(_sample_from_dict(json.loads(line)))
            s = rec.samples[-1]
            rec._seen_routes.add((s.route, s.provider))
        return rec

    @classmethod
    def load_path(cls, path: Path, *, strict: bool = False) -> TelemetryRecorder:
        """Load telemetry samples from a single JSONL file or a directory of `*.jsonl` files."""
        if not path.exists():
            if strict:
                raise FileNotFoundError(f"Telemetry path not found: {path}")
            return cls(jsonl_path=path)
        files = sorted(path.glob("*.jsonl")) if path.is_dir() else [path]
        if strict and not files:
            raise FileNotFoundError(f"No .jsonl telemetry files found in: {path}")
        rec = cls(jsonl_path=path)
        for fp in files:
            for lineno, line in enumerate(fp.read_text(encoding="utf-8").splitlines(), start=1):
                if not line.strip():
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError as exc:
                    raise ValueError(f"Invalid JSON in {fp}:{lineno}: {exc}") from exc
                if not isinstance(obj, dict):
                    raise ValueError(f"Expected JSON object in {fp}:{lineno}")
                try:
                    sample = _sample_from_dict(obj)
                except (TypeError, ValueError) as exc:
                    raise ValueError(f"Malformed telemetry sample in {fp}:{lineno}: {exc}") from exc
                rec.samples.append(sample)
                rec._seen_routes.add((sample.route, sample.provider))
        return rec

    def replay_report(
        self,
        *,
        strict_clocks: bool = True,
        allow_mixed_modes: bool = True,
        allow_mixed_routes: bool = True,
        allow_mixed_providers: bool = True,
        reject_anomalies: bool = False,
        redact_secrets: bool = True,
        include_raw_text: bool = False,
    ) -> dict[str, Any]:
        """Build a comparability-checked replay report with milestones, stages, and p50/p95."""
        issues = validate_comparability(
            self.samples,
            require_clock_origin=strict_clocks,
            allow_mixed_modes=allow_mixed_modes,
            allow_mixed_routes=allow_mixed_routes,
            allow_mixed_providers=allow_mixed_providers,
            reject_anomalies=reject_anomalies,
        )
        if issues:
            raise ComparabilityError("; ".join(issues))

        origins = sorted({s.clock_origin for s in self.samples if s.clock_origin})
        effective_origin = origins[0] if len(origins) == 1 else (self.clock_origin if not self.samples else None)

        milestones = {
            name: _milestone_stats(self.samples, name)
            for name in MILESTONE_DEFINITIONS
        }
        spans = {
            span_name: _metric_stats(self.samples, lambda s, name=span_name: s.spans_ms.get(name))
            for span_name in SPAN_DEFINITIONS
        }
        spans["total_ms"] = _metric_stats(self.samples, lambda s: s.total_ms)

        routes = sorted({s.route for s in self.samples if s.route})
        by_route: dict[str, dict[str, Any]] = {}
        for route in routes:
            rs = [s for s in self.samples if s.route == route]
            by_route[route] = {
                "count": len(rs),
                "milestones": {
                    name: _milestone_stats(rs, name)
                    for name in MILESTONE_DEFINITIONS
                },
                "spans": {
                    **{
                        span_name: _metric_stats(rs, lambda s, name=span_name: s.spans_ms.get(name))
                        for span_name in SPAN_DEFINITIONS
                    },
                    "total_ms": _metric_stats(rs, lambda s: s.total_ms),
                },
            }

        samples_out: list[dict[str, Any]] = []
        for s in self.samples:
            row = asdict(s)
            if not include_raw_text:
                row["command"] = "[omitted]" if row.get("command") else ""
                if row.get("failed_reason"):
                    row["failed_reason"] = "[omitted]"
                if isinstance(row.get("external_intervals_ms"), dict):
                    row["external_intervals_ms"] = {
                        k: (
                            {**v, "detail": "[omitted]" if v.get("detail") else ""}
                            if isinstance(v, dict)
                            else v
                        )
                        for k, v in row["external_intervals_ms"].items()
                    }
            elif redact_secrets:
                row["command"] = redact_text(row.get("command", ""))
                if row.get("failed_reason"):
                    row["failed_reason"] = redact_text(row["failed_reason"])
                if isinstance(row.get("external_intervals_ms"), dict):
                    row["external_intervals_ms"] = {
                        k: (
                            {**v, "detail": redact_text(str(v.get("detail", "")))}
                            if isinstance(v, dict) and v.get("detail")
                            else v
                        )
                        for k, v in row["external_intervals_ms"].items()
                    }
            row["milestones_ms"] = {
                name: compute_milestone_ms(s, name) for name in MILESTONE_DEFINITIONS
            }
            row["total_ms"] = s.total_ms
            samples_out.append(row)

        summary = self.summary()
        summary["clock_origin"] = effective_origin

        return {
            "schema_version": 3,
            "clock_origin": effective_origin,
            "comparability": {
                "ok": not issues,
                "issues": issues,
                "clock_origins": origins,
                "modes": sorted({s.mode for s in self.samples if s.mode}),
                "routes": routes,
                "providers": sorted({s.provider for s in self.samples if s.provider}),
            },
            "summary": summary,
            "milestones": milestones,
            "spans": spans,
            # Parts of the spans above, measured on their own. Never add them to a total.
            "measured_clocks": {
                name: _metric_stats(self.samples, lambda s, name=name: getattr(s, name))
                for name in ("transport_ms", "app_response_ms")
            },
            "by_route": by_route,
            "samples": samples_out,
        }

    def format_latency_report(
        self,
        *,
        strict_clocks: bool = True,
        allow_mixed_modes: bool = True,
        allow_mixed_routes: bool = True,
        allow_mixed_providers: bool = True,
        reject_anomalies: bool = False,
        redact_secrets: bool = True,
        include_raw_text: bool = False,
    ) -> str:
        """Format milestones (first model output vs ack action vs visible response), stages, and p50/p95."""
        if not self.samples:
            return "No measurements"
        report = self.replay_report(
            strict_clocks=strict_clocks,
            allow_mixed_modes=allow_mixed_modes,
            allow_mixed_routes=allow_mixed_routes,
            allow_mixed_providers=allow_mixed_providers,
            reject_anomalies=reject_anomalies,
            redact_secrets=redact_secrets,
            include_raw_text=include_raw_text,
        )
        summ = report["summary"]
        lines = [
            f"Clock origin: {report['clock_origin'] or '-'} | "
            f"Samples: {summ['count']} ({summ['passed']} ok, {summ['failed_count']} failed, "
            f"wrong_target={summ['wrong_target_count']}, missing_total={summ['missing_count']}, "
            f"anomalies={summ['anomalies_count']})",
            "",
            f"{'MILESTONE (from admission)':<32} {'N':>4} {'MISS':>5} {'P50':>8} {'P95':>8}",
            "-" * 61,
        ]
        for name, stats in report["milestones"].items():
            lines.append(
                f"{name:<32} {stats['sample_count']:>4} {stats['missing_count']:>5} "
                f"{_fmt_cell(stats['p50_ms'], 8)} {_fmt_cell(stats['p95_ms'], 8)}"
            )
        lines.extend([
            "",
            f"{'STAGE SPAN':<32} {'N':>4} {'MISS':>5} {'P50':>8} {'P95':>8}",
            "-" * 61,
        ])
        for name, stats in report["spans"].items():
            lines.append(
                f"{name:<32} {stats['sample_count']:>4} {stats['missing_count']:>5} "
                f"{_fmt_cell(stats['p50_ms'], 8)} {_fmt_cell(stats['p95_ms'], 8)}"
            )
        lines.extend([
            "",
            f"{'CMD':<10} {'OK':<4} {'ROUTE':<20} {'MODEL':>7} {'ACK':>7} {'VIS':>7} {'TOTAL':>7}  COMMAND",
            "-" * 88,
        ])
        for row in report["samples"]:
            ms = row["milestones_ms"]
            cmd_text = (row.get("command") or "")[:36]
            lines.append(
                f"{row['cmd_id']:<10} {'yes' if row['ok'] else 'NO':<4} {(row.get('route') or '-')[:20]:<20} "
                f"{_fmt_cell(ms.get('time_to_first_model_output_ms'), 7)} "
                f"{_fmt_cell(ms.get('time_to_first_ack_action_ms'), 7)} "
                f"{_fmt_cell(ms.get('time_to_visible_response_ms'), 7)} "
                f"{_fmt_cell(row.get('total_ms'), 7)}  {cmd_text}"
            )
        return "\n".join(lines)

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
