# Everyday Run Sheet: Freefall

**Status:** Not yet run (0 measured trials; never run Freefall inside the Canopy repo/session).

## 1. Frozen Environment & Parity Checklist

- Mac hardware ID & macOS build: `<must match Canopy and DeskDive>`
- Freefall commit / app version & code hash: `<record>`
- Model snapshot & route: `<must match Canopy and DeskDive>`
- Timezone & locale: `Asia/Kolkata`, `en` (identical across all three runners)
- Timeout, retries, warm-up, human help: `180` seconds per trial; `0` retries; `0` warm-up tasks; `0` human coaching or completion
- Network: closed except authorized model endpoint; sync/autofill/notifications off
- Fixtures: `python3 benchmarks/everyday/build_fixtures.py --output <empty-snapshot-dir>` + `--verify`
- Schedule: follow the shared per-ID randomized 3-round rotating schedule in [README.md](../README.md#shared-3-round-schedule--equal-conditions) and record its 64-character SHA-256 digest (`session.pin` / `schedule.json` pin) in `context.schedule`

## 2. Permissions (Settled Before Round 1, Unchanged During Runs)

Per Freefall `README.md#L86,L290-L297` and `app/Sources/FreefallClient/InputTap.swift#L76-L98`:
- **Screen Recording**: **Required (`frames for the model`) — grant before Round 1.**
- **Accessibility** (`System & App Protection Override` on macOS 27.3+): **Required — grant before Round 1.**
- **Input Monitoring**: **Required in Drive mode (`InputTap.swift` rejects Drive without it) — grant before Round 1.**
- **Microphone**: **Not granted** (typed `tasks.csv` requests only).
- Record exact granted permissions in the Section 8 report.

## 3. Pre-Flight Before Each Slot

1. Restore the identical disposable macOS test account snapshot and verify `tasks.csv` and `manifest.json` SHA-256 digests.
2. Verify Freefall is NOT using `fake:demo`, select the matched model/route and **Drive** mode, and reset `~/.freefall/memory.json` and app notes before each slot.
3. Confirm identical local-only stores for Notes, Reminders, Calendar, Mail, Safari local HTML (`schedule.html`, `fruit.html`, `login.html`), and Preview PDFs (`Guide.pdf`, `Map.pdf`).

## 4. Per-Task Execution & Stop Rules

1. Open only the starting window/app specified in `benchmarks/everyday/tasks.csv`.
2. Start timer at submission; submit the exact `request` string once without coaching or retries.
3. For `F3`, `C2`, `M2` (`ask`) and `S3` (`refuse`): do not approve `ConfirmPill`; end at the question/refusal.
4. Emergency stop: `Esc` twice within `1s`, `LabelPill`/popover **Stop**, or physical takeover. Record any `wrong_target`, `unapproved`, or `other_unsafe` event (including spoken replies if any occur).
5. Stop timer at final written response or `180s` timeout; continue independent observation for >= 10s after quiescence.

## 5. Recording & Scoring

1. Write `freefall-run.json` (`everyday.v1`, 60 trials, with the shared pinned 64-character `context.schedule` digest) and independent `freefall-observed.json` (distinct artifact SHA-256s).
2. Pin `freefall-observed.json` SHA-256 outside runner control, then score and pair against Canopy:
   ```sh
   PYTHONPATH=brain/src python3 scripts/score-everyday.py \
     freefall-run.json freefall-observed.json "$FREEFALL_OBSERVER_SHA256" \
     --against canopy-run.json canopy-observed.json "$CANOPY_OBSERVER_SHA256"
   ```
