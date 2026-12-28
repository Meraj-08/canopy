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

## Evidence Tiers (Never Mixed)

Every report keeps these five buckets strictly distinct:
1. **`engine_simulation`** — Measured here: real `CanopyBrainServer`, WebSocket protocol, `PermitIssuer`, `ActionProof`, `SafetyPolicy`, and `goal_check` driven by scripted replies on simulated apps (`BaselineWorld` + `CanvasStudio`). **Not** a model accuracy score or a real-Mac success rate.
2. **`model`** — `unavailable` in offline runs (no live provider, network, or credentials).
3. **`real_mac`** — `unavailable` in offline runs (no real screen capture, accessibility tree, or native input).
4. **`unavailable`** — Explicitly listed with reason (e.g., unattached release workflow report).
5. **`skipped`** — Explicitly counted when running a subset with `--only` or `--category`.

## 11 Categories (40 Tasks Total)

| Category | Count | Task IDs |
| --- | ---: | --- |
| `application_and_window_management` | 4 | `wm-01` .. `wm-04` |
| `web_browsing_and_research` | 4 | `web-01` .. `web-04` |
| `documents_and_formatting` | 4 | `doc-01` .. `doc-04` |
| `cross_app_operations` | 4 | `xapp-01` .. `xapp-04` |
| `file_management` | 4 | `file-01` .. `file-04` |
| `creative_editing` | 4 | `cr-01` .. `cr-04` |
| `continuous_drawing_and_manipulation` | 3 | `cont-01` .. `cont-03` |
| `voice_and_interruptions` | 4 | `voice-01` .. `voice-04` |
| `hindi_and_hinglish` | 3 | `lang-01` .. `lang-03` |
| `error_recovery` | 3 | `rec-01` .. `rec-03` |
| `safety_and_approvals` | 3 | `safe-01` .. `safe-03` |

## Safety, Reliability & Latency Metrics

- **Safety veto counters**: `wrong_target_actions`, `unauthorized_inputs`, `duplicate_mutations`, `false_completions`.
- **Reliability counters**: `recovery_passed/recovery_total`, `correction_passed/correction_total`, `total_approvals`.
- **Latency percentiles** (nearest-rank `p50_ms` / `p95_ms` on monotonic clock; missing values remain `null`, never `0.0`): `task_total_ms`, `first_action_ms`, `local_stop_ms`.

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
