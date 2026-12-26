"""Opt-in planner usage for a trusted local harness.

Assign session.telemetry = UsageRecorder() before starting tasks. After all
tasks and producers have stopped, call recorder.export(trace, usage, source=...).
Neither output path is accepted from the wire. No estimates or spend ledger data.
"""
from __future__ import annotations

import hashlib
import json
from dataclasses import dataclass, field
from pathlib import Path
from uuid import uuid4

from .telemetry import BOUNDARY_NAMES, TelemetryRecorder


@dataclass
class PlanUsage:
    calls: list[dict] = field(default_factory=list)
    complete: bool = True
    pending: int = 0
    attempts: list[str] = field(default_factory=list)

    def sent(self, model: str) -> dict:
        call = dict(call_id=uuid4().hex, model=model, usage=None)
        self.calls.append(call)
        return call


class UsageRecorder(TelemetryRecorder):
    def __init__(self):
        super().__init__()
        self._plans: list[PlanUsage] = []

    def begin(self, session, attempt_id: str | None = None) -> PlanUsage:
        # Hosted turns and decision providers can make calls outside the planner.
        plan = PlanUsage(complete=session.decider.backend == "local"
                         and getattr(session, "live_bridge", None) is None)
        self._plans.append(plan)
        if attempt_id:
            plan.attempts.append(attempt_id)
        session.router.usage_plan.set(plan)
        return plan

    def export(self, trace: Path, usage: Path, *, source: str) -> None:
        """Serialize one finalized snapshot. Refuse overwrites and ambiguous IDs."""
        ids = {sample.attempt_id for sample in self.samples}
        if (source not in ("fixture", "real") or not ids or len(ids) != len(self.samples)
                or not all(isinstance(key, str) and key for key in ids)):
            raise ValueError("Expected a labeled trace with unique attempt IDs")
        # Preserve equality for grouping and mixed-clock checks without exporting
        # arbitrary identifiers, commands, diagnostics or external interval details.
        aliases = {}

        def alias(value):
            if not value:
                return None
            return aliases.setdefault(value, str(len(aliases) + 1))

        rows = []
        for sample in self.samples:
            if type(sample.ok) is not bool:
                raise ValueError("Missing attempt outcome")
            rows.append(dict(
                cmd_id=alias(sample.cmd_id), command="redacted", mode="redacted",
                provider="redacted", ok=sample.ok, goal_id=alias(sample.goal_id),
                attempt_id=alias(sample.attempt_id), clock_origin=alias(sample.clock_origin),
                boundaries_ns={name: sample.boundaries_ns[name] for name in BOUNDARY_NAMES
                               if type(sample.boundaries_ns.get(name)) is int},
            ))
        attempts = {}
        for plan in self._plans:
            if not plan.complete or plan.pending or not plan.calls:
                continue
            calls = plan.calls
            for key in plan.attempts:
                if key in ids:
                    attempt = alias(key)
                    if attempt in attempts:
                        raise ValueError("Ambiguous planner attempt")
                    attempts[attempt] = calls
                    # Later commands in the same batch used this one reply.
                    calls = []
        payload = b"".join((json.dumps(row, separators=(",", ":")) + "\n").encode()
                           for row in rows)
        evidence = dict(trace_sha256=hashlib.sha256(payload).hexdigest(), source=source,
                        basis="provider_reported", attempts=attempts)
        with trace.open("xb") as stream:
            stream.write(payload)
        with usage.open("x", encoding="utf8") as stream:
            json.dump(evidence, stream, separators=(",", ":"))
