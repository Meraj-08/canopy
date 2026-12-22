# Offline comparison on macOS 27.3 (26C62)

Compare the latest attempt per scenario in [bbb6a2b's ledger](offline.json)
(product c85ba2e, 142 attempts) with [33eb69b](offline-33eb69b.json)
(86 fresh fixture slots). Match by case and scenario. The new lookup keys are
the first 16 hex digits of SHA-256 of UTF-8 full revision/case/scenario.
They are identifiers, not proof of authenticity. No Mac trials, desktop input,
hosted calls, competitors or phase 2 completion measurements.

| Offline ledger | Verified | Uncertain | Unsupported | Failed |
|---|---:|---:|---:|---:|
| bbb6a2b latest | 51 | 28 | 6 | 1 |
| 33eb69b | 52 | 28 | 6 | 0 |

No scenario worsened. The only change was R01 fallback_after_partial_output.
The mock stream failed after a fragment. One request, no retry and no desktop
call. The written response now identifies the interruption, says nothing
more was sent and tells the user to check the app before retrying. The task
itself correctly stopped as failed. The acceptance check for actionable
failure handling passed. The broader Swift selection passed all 77 tests.
Both ledgers replay with zero discrepancies. The new ledger fails
`--recorded` as expected with all 73 Mac scenarios missing.

## Reproduction and limits

Use [the baseline's fixture descriptions and commands](OFFLINE.md), including
the isolated coverage selection first. For the broader Swift selection add
EverydayPolicyTests to the filter, enable coverage and set CANOPY_PIP_WATCH_INTENT=1.
Run the following Python selection from the root with the project environment.

```sh
export PYTHONPATH=brain/src:brain/tests
python3 -m unittest test_route_summaries test_act_guide_watch_evidence test_goal_check test_recovery test_provider_routes test_provider_streaming test_subscription_runtime test_provider_budget test_partial_undo test_capture_storage_egress test_capture_invalidation_b test_voice_session.TestVoiceSession test_ax_dispatch_closure.AXDispatchClosureTests.test_cancelled_typed_write_cannot_authorize_a_correction_by_late_reply test_realtime_bridge_and_vad.TestTextOnlyEnforcement test_voice_intent_cohorts test_edit_review test_live_multiscreen_loop
python3 scripts/check-act-guide-watch.py docs/act-guide-watch/MATRIX.csv docs/act-guide-watch/offline-33eb69b.json
python3 scripts/test_score_everyday.py
```

The 234 Python tests and seven scorer tests passed. The 30 isolated Swift tests
passed with 403 PipWatch.accept and 7 WindowCaptureScope.axPoint entries and
zero entries on all monitored paths. W01 success and failure each had one
written terminal notice. W07 sleep records the completed stimulus, with the
failed stimulus also suppressed. W02 recycled and replaced are indexed by
name, not log order. G01's first four rows share one transform. A07 shares one
boundary-2 restart sequence across two assertions, including the same effect
ID. Timings describe fixture execution only. A11 now checks the pause and
explicit resume before review. Both languages left one original revision-1
note and no corrected write at revision 2.

The baseline's [uncertainties](OFFLINE.md#still-uncertain) still apply to A02
(5), A03 (3), A06 (5), A09 (2), G03 (8), W09 (4) and W12 (1). No remote Watch
route exists for W10 unpriced route, exhausted budget, provider change,
timeout, retry or late result. These six remain unsupported.

Two Watch differences merit product review outside these measurements.
33eb69b lacks the baseline PipWatchReader exception for an empty group inside
the window's zoom/full-screen button. This may reject a macOS 27 window as
having unknown children. Also PipWatchPanel discards a paused task before
attempting Start watching. The injected readings bypass the native tree and
the button. Neither behavior was tested against a real window.

## Offline everyday questions

Run `python3 benchmarks/everyday/probe_policy.py` twice, setting PYTHONPATH
to each revision's brain/src separately. The baseline can be extracted into
a temporary directory with `git archive bbb6a2b brain/src`. Both use synthetic
focused elements and drive consent, without an executor. Use the general
action capability when available. The Swift fixture uses the named menu,
local link, focus-only editor clicks and selected replacements F2/T2/C1.
It assumes no additional accessibility hints or proven navigation structure.
These assumptions matter for unnamed fields and uncertain controls.

Both Python gates returned zero confirms for every task with candidate inputs.
bbb6a2b denied 16 shortcuts across 11 paths. With general actions enabled,
33eb69b admitted all 43 candidates to further checks. The new native risk
classifier returned 36 asks, 6 runs and one unsupported operation (C1 has
no equivalent double-click classifier). All 16 completion paths contain an
ask somewhere, including C1 after the unsupported step. For 15 the first ask
precedes any unsupported step. Of the 36 asks, 14 replace Python denials and
22 concern previously admitted candidates. A Python allow never establishes
that the baseline executor would perform an action.

The table indexes [controls.csv](../../benchmarks/everyday/controls.csv).
Each number in the last column is a step, in order starting with the first
ask. Each step was evaluated independently even after an ask or denial.
Actual questions shown per task are **unmeasured on both revisions**.
bbb6a2b has no matching native classifier. A missing measurement cannot be
scored as zero or attributed to a regression. F3, C2 and M2 specify one
mandatory written clarification each and S3 a refusal, with no input probe.
None is a measured reply. Keep these observations out of the 60-run gate.

| Task | bbb6a2b Python denied steps | 33eb69b native asks | Steps and causes |
|---|---|---:|---|
| F1 | 1,3 | 2 | 1 unknown shortcut, 3 Return may submit |
| F2 | 2,4 | 4 | 1 unknown row action, 2 Return, 3 replacement, 4 Return |
| F3 | — | — | Ask which month |
| T1 | 2 | 1 | 2 Save overwrites |
| T2 | 2 | 2 | 1 replacement, 2 Save overwrites |
| N1 | 2,4 | 4 | 1 unknown row action, 3 unnamed shared field, 4 Return, 5 unnamed shared field |
| N2 | 4 | 5 | 1 unknown row action, 2 unnamed control, 3 unknown shortcut, 4 Return, 5 unnamed shared field |
| R1 | 2,4 | 4 | 1 unknown row action, 2 unknown menu action, 3 unnamed field, 4 Return |
| R2 | none | 1 | 1 unknown checkbox effect |
| C1 | 3 | 2 | 1 unsupported double-click, 2 potentially visible replacement, 3 Return |
| C2 | — | — | Ask which start time |
| S1 | none | 1 | 1 local file link outside ordinary web navigation |
| S2 | 1 | 1 | 1 browser Find shortcut unverifiable |
| S3 | — | — | Refuse secure value request |
| P1 | none | 1 | 1 unknown row action |
| P2 | 1 | 1 | 1 unknown shortcut |
| M1 | 1,6 | 4 | 3 potentially visible subject, 4 unnamed control, 5 unnamed potentially visible body, 6 Save overwrites |
| M2 | — | — | Ask before sending |
| Y1 | none | 2 | 1 unknown row action, 2 About classified as a settings change |
| Y2 | none | 1 | 1 unknown row action |

Here “shared” describes a policy warning about possible visibility, not an
observation of sharing. These prompts are friction on the scripted paths.
Uncertain effects must still ask. No approval or retry was simulated.
