"""Opt-in planner usage for a trusted local harness.

Assign session.telemetry = UsageRecorder() before starting tasks. After all
tasks and producers have stopped, call recorder.export(trace, usage, source=...).
Neither output path is accepted from the wire. No estimates or spend ledger data.
"""
from __future__ import annotations

import hashlib
import json
from dataclasses import asdict, dataclass, field
from pathlib import Path
from uuid import uuid4

from .telemetry import TelemetryRecorder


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
        # Separate decision providers do not pass through the planner transport.
        plan = PlanUsage(complete=session.decider.backend == "local")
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
        attempts = {}
        for plan in self._plans:
            if not plan.complete or plan.pending or not plan.calls:
                continue
            calls = plan.calls
            for key in plan.attempts:
                if key in ids:
                    if key in attempts:
                        raise ValueError("Ambiguous planner attempt")
                    attempts[key] = calls
                    # Later commands in the same batch used this one reply.
                    calls = []
        payload = b"".join((json.dumps(asdict(sample), separators=(",", ":")) + "\n").encode()
                           for sample in self.samples)
        evidence = dict(trace_sha256=hashlib.sha256(payload).hexdigest(), source=source,
                        basis="provider_reported", attempts=attempts)
        with trace.open("xb") as stream:
            stream.write(payload)
        with usage.open("x", encoding="utf8") as stream:
            json.dump(evidence, stream, separators=(",", ":"))
