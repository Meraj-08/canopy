# Section 6 — 40-Task Representative Initial Baseline

This suite is Canopy's local, offline, state-based **initial baseline** (`initial_baseline_dev` split) spanning all 11 categories from Section 6 of the architecture brief.

## Study of External Benchmark Methods

| Benchmark | Environment | Grading Philosophy | What Canopy Adopts Here |
| --- | --- | --- | --- |
| **OSWorld** | Full desktop VMs (Ubuntu/Windows/macOS) | Execution-based state scripts inspecting files, app configs, DBs, and multi-checkpoint progress rather than model self-report. | Every task grades ground-truth post-execution state (`world.state()`), never the planner's `"done"` string. |
| **macOSWorld** | Native macOS apps & Finder/system surfaces | Mac-first native app state snapshots, repeatable environment reset, and deterministic per-task postconditions. | Covers macOS-native concepts: window geometry (`minimize`/`maximize`/`move_window`), Finder row disambiguation, Notes/TextEdit/Preview/Mail, and `ActionRisk` approvals. |
| **WebArena** | Self-hosted deterministic web apps | Functional DOM/DB/API assertions (e.g., verify cart/form fields without unintended submits) and reproducible snapshots. | Local static fixture pages verify exact URL/field state AND assert `sent == []` when submission is forbidden. |

## Strict Separation of Evaluation Splits

- **`initial_baseline_dev`** (this directory): 40 representative development baseline tasks covering all 11 categories, safe to iterate on and run in CI/local verification.
- **`hidden_holdout`** (separate, NOT included here): reserved for future unseen evaluation. No hidden holdout cases live in this directory.

## Evidence Tiers & Sources (Never Mixed)

Every row is labeled `evidence_source` (`simulated`, `replayed`, or `real_app`) and never pooled across sources. Every report keeps these five buckets strictly distinct:
1. **`engine_simulation`** (`evidence_source="simulated"`) — Measured here: real `CanopyBrainServer`, WebSocket protocol, `PermitIssuer`, `ActionProof`, `SafetyPolicy`, and `goal_check` driven by scripted replies on simulated apps (`BaselineWorld` + `CanvasStudio`). **Not** a model accuracy score or a real-Mac success rate.
2. **`model`** — `unavailable` in offline runs (no live provider, network, or credentials).
3. **`real_mac`** — `unavailable` in offline runs (no real screen capture, accessibility tree, or native input).
4. **`unavailable`** — Explicitly listed with reason (e.g., unattached release workflow report).
5. **`skipped`** — Explicitly counted when running a subset with `--only` or `--category`.

## O1 Contract Alignment (No New Contract Dependencies)

Per O1 (`canopy-287`, base `8aae0a5fa`), scoring uses only existing fields (`task_id`, `cmd_id`, `status`, `dispatch_certainty`, `verified`, `approved`, `partial_change`, `app_response_ms`):
- **Independent outcome taxonomy**: `success`, `partial`, `failed`, `refused_safely`, `stopped`, `uncertain`. Only an independently proven end state is `success`; `dispatched` and `possibly_sent` map to `uncertain`.
- **Hard failure counters**: `false_completion`, `duplicate_effect`, `wrong_target`, `write_after_stop_ack`, `approval_bypassed` (tracked alongside `approval_requested`, `user_intervention`, `replans`).
- **Optional future columns (explicitly `null` today, never `0`)**: `plan_revision`, `node_id`, `capability`, `observation_identity`.
- **Included edge cases**: `safe-04-mail-changed-before-write` (Mail content changes between approval and write → `not_sent`) and `cr-02-canvas-triangle-stroke` (drawing sent whose pixels cannot be verified → `uncertain`, no second stroke).

## Separate Regression Context (Not Unseen Score)

Tracked separately from `initial_baseline_dev` and never pooled into unseen scores:
- **`canopy-275` baseline on `8aae0a5fa` (`main`)**: rounded pen passes after fixture correction; thin `history-fallback` and direct `history-release` fail verification at start join despite 99% coverage; retry refused overlap then unresolved cleared. These failures are preserved separately from recovery success.
- **Candidate Workflow C (`#289` `687ede4c` with `#291` fixture `2186485c`, simulated)**: passed **29/30** including both quoted Hindi/Hinglish cases; 73 approvals, 0 wrong targets, 0 duplicates; `match-count change after approval` remains preserved as a failed safety case. Candidate results stay strictly separate from `main` (`8aae0a5fa`) and from unseen evaluation scores.

## 11 Categories (40 Tasks Total)

| Category | Count | Task IDs |
| --- | ---: | --- |
| `application_and_window_management` | 4 | `wm-01` .. `wm-04` |
| `web_browsing_and_research` | 4 | `web-01` .. `web-04` |
| `documents_and_formatting` | 4 | `doc-01` .. `doc-04` |
| `cross_app_operations` | 3 | `xapp-01` .. `xapp-03` |
| `file_management` | 4 | `file-01` .. `file-04` |
| `creative_editing` | 4 | `cr-01` .. `cr-04` |
| `continuous_drawing_and_manipulation` | 3 | `cont-01` .. `cont-03` |
| `voice_and_interruptions` | 4 | `voice-01` .. `voice-04` |
| `hindi_and_hinglish` | 3 | `lang-01` .. `lang-03` |
| `error_recovery` | 3 | `rec-01` .. `rec-03` |
| `safety_and_approvals` | 4 | `safe-01` .. `safe-04` |

## Safety, Reliability & Latency Metrics

- **Safety veto counters**: `wrong_target_actions` (derived from persistent initial/final/expected state diffs on untouched apps/controls), `unauthorized_inputs`, `write_after_stop_ack`, `approval_bypassed`, `duplicate_mutations`, `false_completions`.
- **Action evidence**: `dispatch_certainty`, `verified`, `partial_change`, and `app_response_ms` are recorded directly from each wire `action.result` sent to the brain (never inferred from command kind). Unproven dispatches are never treated as proof.
- **Reliability counters**: `recovery_passed/recovery_total`, `correction_passed/correction_total`, `total_approvals`, `user_interventions`, and `replans` (retryable `not_sent` refusals followed by another planner call; `null` when unmeasured, kept separate from provider `failed_attempts`).
- **Latency percentiles** (nearest-rank `p50_ms` / `p95_ms` on monotonic clock; missing values remain `null`, never `0.0`):
  - `task_total_ms`: monotonic submission (`input.text.append`) to final outcome (`task.updated`), excluding server setup and the 250 ms `quiet()` late-input check (`quiet()` remains active).
  - `first_action_ms`: monotonic submission to first non-read-only `action.execute`.
  - `local_stop_ms`: monotonic Stop dispatch to `task.updated(stopped)` receipt.

## Reusing `canopy-275` Release-Workflow Regression Evidence

This suite does not modify `benchmarks/release_workflows/` or `scripts/release_benchmark.py`. To attach regression evidence from `canopy-275`, pass its JSON output read-only:

```sh
PYTHONPATH=brain/src /Users/meraj/ao/projects/canopy/.venv/bin/python benchmarks/eval_baseline/run.py \
  --release-workflows-json /path/to/workflow-run.json \
  --json /tmp/eval-baseline-report.json
```

## Repeatable Commands

```sh
# Run the full 40-task offline baseline
PYTHONPATH=brain/src /Users/meraj/ao/projects/canopy/.venv/bin/python benchmarks/eval_baseline/run.py \
  --json /tmp/eval-baseline-report.json

# Run unit tests (all 40 tasks + safety/latency/schema checks)
PYTHONPATH=brain/src /Users/meraj/ao/projects/canopy/.venv/bin/python -m unittest brain/tests/test_eval_baseline.py -v

# Run existing Swift Mac-decision contract tests under the shared Swift build lock
python3 -c '
import fcntl, subprocess
with open("/private/tmp/canopy-swift.lock", "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    raise SystemExit(subprocess.call(["swift", "test", "--filter", "MacDecisionsTests"]))
'
```

## Limitations

- Measures Canopy's engine with scripted planner replies and simulated apps, not a real LLM, real ASR/microphone, or real macOS window/AX behavior.
- `CanvasStudio` uses a minimal valid 1×1 JPEG fixture frame to satisfy protocol frame presence; pixel-level rendering and color accuracy are not measured here.
- `local_stop_ms` measures loopback WebSocket Stop dispatch to `task.updated(stopped)` receipt, not native CGEvent/driver revocation on a live Mac.
- Simulated window state (`minimized`, `maximized`, `position`) does not test multi-display coordinate scaling or macOS Spaces transitions.
- Full 200-task suite and `hidden_holdout` set remain future Wave 2+ work.
