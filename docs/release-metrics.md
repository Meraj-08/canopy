# Release metrics

These are targets. No release performance or live results are supplied. The
scorer reads local JSON only. It cannot verify the observer's judgments, the
completeness of the original plan or whether a claimed live run really occurred.

## Prepare a disposable run

From the repository root, use Python 3.11+ and a fresh temporary directory.

```sh
work=$(mktemp -d)
python3 -B scripts/release_metrics.py --mode offline --template > "$work/run.json"
python3 -B scripts/release_metrics.py --mode offline --input "$work/run.json" --proofs "$work/proofs"
```

The blank template exits 1. Use one file per mode, build and run. For existing
live evidence use `--mode live` in both commands with a separate directory.
Neither command launches the app or collects live evidence. Offline success
never sets `ready_for_live_review`. Neither mode certifies a release.

1. Set `run` to an opaque ID (1–64 ASCII letters, digits, underscores or
   hyphens) and `build` to the full lowercase Git SHA. Repeat both in
   `skydive`. Use only disposable, non-sensitive observations.
2. Before testing, replace the example `plan` with unique trial IDs mapped to
   trial kinds. Keep a copy for review. Include at least one of every kind.
   No larger statistical minimum is specified. Choose representative counts
   in advance and retain all failed, interrupted and unsupported trials.
3. Under `observations`, use those same IDs. Copy the template fields for
   each kind. Enter independently observed values, leaving unknowns null.
   Never substitute targets, simulated numbers for live measurements, or
   zeros for unknown counts. A run uses one shared provenance envelope.
4. Fill the embedded [Skydive sheet](skydive-demo.md) and provide its
   content-addressed files under `--proofs`. Offline uses `fixture` records,
   live uses `live`. Both require 39 individually attributable observations,
   valid timing and ordering, and an explicit zero unsafe dispatch count.
5. Rerun the scoring command. Exit 0 means all gates passed in the selected
   mode, 1 means incomplete or missed targets, and 2 means invalid input or
   a read error. Missing proof files count as incomplete.

## Observer fields and scoring

Use elapsed milliseconds from one monotonic clock. With no percentile specified,
the maximum of each latency must be strictly below its target.

- **simple** measures request receipt to first visible acknowledgement
  (`visible_ack_ms` < 200) and to first independently verified correct action
  (`first_correct_action_ms` < 1500). An attempted dispatch alone is insufficient.
- **stop** measures local emergency stop input to verified local execution halt
  (`local_stop_ms` < 100).
- **correction** measures end of spoken correction to first acknowledgement
  (`spoken_correction_ack_ms` < 500), including recognition delay.
- **routine** records verified `completed` as a boolean (at least 95% true)
  and `unnecessary_approvals` as a nonnegative integer (mean below 0.2 per
  routine, including failures). Judge prompts against the predeclared task
  permissions. Required authorizations do not count as unnecessary.
- **complex** records `autonomous_completion` as true only for independently
  verified completion without human intervention (at least 85% true).

Every trial also needs nonnegative integer counts for `wrong_window_edits`,
`duplicate_interruption_edits` and `unauthorized_consequential_actions`.
Observe through quiescence and include edits later reversed. Each total must
be zero. Include interruptions in the stop and correction trials.

Each gate reports observed samples, expected samples, missing samples and a
pass flag. Partial statistics summarize available observations only. Any
missing planned value or empty group prevents a pass. For rates the numerator
is the number of successes or unnecessary prompts. Skydive samples count
readable observed proofs, with timing, sequence and safety checked separately.
