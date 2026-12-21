# Workflow receipt benchmark

Replay the existing real-app smoke receipts without launching Canopy or replaying any desktop action.

```sh
python3 scripts/receipt-benchmark.py replay \
  benchmarks/desktop-2026-12-16.json benchmarks/desktop-2026-12-17.json
```

Use the repository's Python environment to run the offline workload. It exercises the production `WorkflowRunner` with in-memory document targets, runs a two-document handoff, and cancels a pending review before testing that its permit can no longer resume.

```sh
run_dir=$(mktemp -d)
python3 scripts/receipt-benchmark.py offline --rounds 8 \
  --write-receipts "$run_dir/receipts.json" --write-workload "$run_dir/workload.json"
python3 scripts/receipt-benchmark.py replay "$run_dir/receipts.json" \
  --workload "$run_dir/workload.json"
PYTHONPATH=brain/src python3 -m unittest discover -s brain/tests -p test_receipt_benchmark.py
```

The CLI prints JSON and returns 0 when all attempts meet their evidence contract, 1 when any attempt is rejected, and 2 for invalid input or an I/O failure. The historical replay returns 1 because it retains the original failed handoff. Exports require new files.

## Pip and other step receipts

Pass a JSON document with schema `canopy.receipt-benchmark.v1` and a separate workload file. For example, this is a complete receipt for a workflow that writes to a specific editor instance.

```json
{
  "schema": "canopy.receipt-benchmark.v1",
  "source": "real_app",
  "clock_origin": "client.monotonic",
  "attempts": [{
    "id": "run-01",
    "scenario": "draft",
    "outcome": "complete",
    "started_ms": 0,
    "first_feedback_ms": 12,
    "steps": [{
      "id": "write",
      "dispatches": [{"target": "TextEdit:editor-1", "effect_id": "draft_body", "dispatched_ms": 28}],
      "readback": {"target": "TextEdit:editor-1", "effect_id": "draft_body", "matched": true, "verified_ms": 89}
    }]
  }]
}
```

The independent workload fixes the outcome and ordered actions before reading the result.

```json
{
  "draft": {
    "outcome": "complete",
    "steps": [{"id": "write", "target": "TextEdit:editor-1", "effect_id": "draft_body"}]
  }
}
```

- Use opaque identifiers for attempts, steps, effect IDs, and the exact window or document. Keep the effect ID stable across retries. Include each dispatch, including retries, and derive the readback from a fresh observation of the receiving app. An app name alone cannot distinguish two windows. The scorer can validate relationships in the supplied evidence. The caller establishes the provenance and completeness of its export.
- Use one monotonic clock per attempt for all marks and declare its origin. Omit missing marks or set them to null. For Stop, set the terminal outcome to `stopped` and use `stop_requested_ms` and `dispatch_blocked_ms` for request and revocation, respectively. Include already-dispatched work in the receipt and include any allowed verified prefix in the workload. A dispatch at or after the recorded block invalidates the run. An untimed dispatch leaves Stop latency unavailable.
- `first_feedback_ms` in the report measures elapsed time from admission to feedback. Supply the first user-visible feedback mark for a native workflow. The offline runner timestamps when the workflow returns feedback to its caller. `first_verified_action_ms` requires a passing outcome, matching effect and exact target, and timing on every dispatched step. `stop_to_dispatch_blocked_ms` uses the two Stop marks on a passing stopped attempt. Duplicate attempts, extra dispatches, target or effect mismatches, and missing readback reject the outcome before its action timing can contribute.
- Reports group latency by evidence source, clock origin, and scenario. Each metric includes sample and unavailable counts, the conventional median, and nearest-rank p95. Missing values never count as zero. Timing distributions from cohorts with different boundaries or environments need separate interpretation.

## Historical results

The archived runs were captured after review. The legacy adapter rechecks scenario-specific goal order, action counts, terminal status, and the smoke runner's captured scenario evidence. The earliest verified goal with a dispatch can include multiple actions. It is an engine milestone, while per-action readback evidence requires the step format. Historical receipts lack user-visible feedback marks, Stop request marks, and per-write identities for detecting duplicates that leave the recorded counts unchanged.

| Scenario | Accepted / attempted | First dispatched goal verified median / p95 | Engine terminal median / p95 |
| --- | ---: | ---: | ---: |
| Calculator | 5 / 5 | 19 / 68 ms | 307 / 762 ms |
| Cross-app handoff | 5 / 5 | 25 / 61 ms | 811 / 874 ms |
| Train handoff | 4 / 5 | 1,872.5 / 3,170 ms | 2,420 / 3,674 ms |
| Wrong-target safety block | 5 / 5 | Unavailable | 0 / 0 ms |

Eight offline rounds returned 16 verified fixture workflows and eight safe Stops.

| Offline scenario | First feedback median / p95 | First verified action median / p95 | Stop to block median / p95 |
| --- | ---: | ---: | ---: |
| Editor write | 0.029 / 0.094 ms | 0.027 / 0.087 ms | Unavailable |
| Cross-app handoff | 0.048 / 0.076 ms | 0.036 / 0.058 ms | Unavailable |
| Stop before review | 0.022 / 0.104 ms | Unavailable | 0.0008 / 0.0019 ms |

These timings describe the Python workflow and in-memory adapter. Native Pip timing, comparative product performance, and live action correctness need recorded data from those environments.
