"""7-Clock Telemetry Recorder, JSONL replay table, and paired benchmark runner.

Tracks all 6 Freefall clocks (observation, transport, inference, dispatch, app_response,
feedback) PLUS Canopy's 7th clock: post-action evidence verification (`verification_ms`),
alongside wrong-target counters and session cost.
"""

from __future__ import annotations

import json
import math
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any


@dataclass(slots=True)
class ClockSample:
    cmd_id: str
    command: str
    mode: str
    provider: str
    ok: bool
    wrong_target: bool = False
    observation_ms: float = 0.0
    transport_ms: float = 0.0
    inference_ms: float = 0.0
    dispatch_ms: float = 0.0
    app_response_ms: float = 0.0
    feedback_ms: float = 0.0
    verification_ms: float = 0.0
    ts: float = field(default_factory=time.time)

    @property
    def total_ms(self) -> float:
        return round(
            self.observation_ms
            + self.transport_ms
            + self.inference_ms
            + self.dispatch_ms
            + self.app_response_ms
            + self.feedback_ms
            + self.verification_ms,
            2,
        )


def percentile(values: list[float], pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = max(0, min(len(ordered) - 1, math.ceil((pct / 100.0) * len(ordered)) - 1))
    return round(ordered[idx], 2)


class TelemetryRecorder:
    """In-memory + optional JSONL 7-clock telemetry recorder."""

    def __init__(self, jsonl_path: Path | None = None) -> None:
        self.jsonl_path = jsonl_path
        self.samples: list[ClockSample] = []

    def record(self, sample: ClockSample) -> None:
        self.samples.append(sample)
        if self.jsonl_path is not None:
            self.jsonl_path.parent.mkdir(parents=True, exist_ok=True)
            with self.jsonl_path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(asdict(sample), separators=(",", ":")) + "\n")

    @classmethod
    def load_jsonl(cls, path: Path) -> TelemetryRecorder:
        rec = cls(jsonl_path=path)
        if not path.exists():
            return rec
        for line in path.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            obj = json.loads(line)
            rec.samples.append(ClockSample(**obj))
        return rec

    def summary(self) -> dict[str, Any]:
        totals = [s.total_ms for s in self.samples]
        passed = sum(1 for s in self.samples if s.ok)
        wrong = sum(1 for s in self.samples if s.wrong_target)
        return {
            "count": len(self.samples),
            "passed": passed,
            "pass_rate": round(passed / len(self.samples), 4) if self.samples else 0.0,
            "wrong_target_count": wrong,
            "p50_total_ms": percentile(totals, 50),
            "p95_total_ms": percentile(totals, 95),
            "p99_total_ms": percentile(totals, 99),
            "p50_inference_ms": percentile([s.inference_ms for s in self.samples], 50),
            "p50_verification_ms": percentile([s.verification_ms for s in self.samples], 50),
        }

    def format_table(self) -> str:
        header = (
            f"{'CMD':<8} {'OK':<4} {'OBS':>6} {'NET':>6} {'LLM':>7} {'DSP':>6} "
            f"{'APP':>6} {'FBK':>6} {'VER':>6} {'TOTAL':>7}  COMMAND"
        )
        rows = [header, "-" * len(header)]
        for s in self.samples:
            rows.append(
                f"{s.cmd_id:<8} {'yes' if s.ok else 'NO':<4} "
                f"{s.observation_ms:>6.1f} {s.transport_ms:>6.1f} {s.inference_ms:>7.1f} "
                f"{s.dispatch_ms:>6.1f} {s.app_response_ms:>6.1f} {s.feedback_ms:>6.1f} "
                f"{s.verification_ms:>6.1f} {s.total_ms:>7.1f}  {s.command[:40]}"
            )
        summ = self.summary()
        rows.append(
            f"\nSummary: {summ['passed']}/{summ['count']} ok | wrong_target={summ['wrong_target_count']} | "
            f"p50={summ['p50_total_ms']}ms p95={summ['p95_total_ms']}ms"
        )
        return "\n".join(rows)
