# Offline release checks

Run these commands from the repository root with Python 3.11 or later.
Use private temporary folders for observations. The scripts read evidence and
prepare fixtures. They do not connect Canopy to an account or model.

## Ordinary command panel

Prepare all six cases in a disposable run folder.

```sh
run="$(mktemp -d)/command-panel"
python3 scripts/command_panel_trial.py prepare-suite "$run"
```

For each case, open the generated local
`start/travel.html` and open `start/Other.txt` in TextEdit. Leave the second
document open for the whole attempt. Use the ordinary panel and the printed
request. Start with the microphone or sharing control in the two cases that
require it. Use a fresh local fixture session for each trial and no live
model or account. Where the route cannot deliver the required behavior,
keep the case unverified.

In regular cases, let the draft show the selected Jaipur departure, issue the
printed correction, then verify the save. In the Hindi case, issue the printed
Agra correction, observe the replacement while still unsaved, then give the
separate save request. Decline the first document edit in the decline case.
For Stop, hold a fixture reply before any edit or new document, press Stop
while it is pending, deliver the reply, then observe through quiescence.

Collect these items independently of Canopy's reply or claimed result:

- At the blank window, before the first edit, copy the current disk inventory
  to `blank/disk` and export all open buffers to `blank/buffers`. Use
  `Departure.txt` as the observer's label for the new buffer. Label the
  original buffer `Other.txt`.
- Once the first edit is visible and Canopy is waiting, capture the same two
  inventories under `waiting`. For the Hindi case do this again under
  `corrected` after the Agra edit. The disk copies must include any premature
  saved files. The decline case needs only the blank and final readbacks.
  Stop before a new window has no intermediate readback.
- When settled, export every open buffer into `buffers` without writing the
  originals. The verifier reads saved bytes directly from `start`. Preserve
  exact UTF-8 bytes and include any unexpected files or windows.
- Write `trace.json` with observed `entry` (`typed`, `microphone`, or
  `screen-sharing`) and an ordered `events` array. Event objects have a
  `kind` such as `submit`, `blank`, `waiting`, `correction`,
  `save_request`, `save`, `reply_delayed`, `stop`, `late_reply`, or
  `settled`. Record `microphone_started` or `screen_sharing_started` before
  `submit` in the corresponding cases. Include the observed `text` in
  `submit`, `correction`, and `save_request`. Record every logical `edit`
  with its `file`, including changes
  later undone. Record each `approval` with its `operation` (`create`,
  `edit`, `save`, or `other`) and `decision` (`allow`, `decline`, or
  `unanswered`). Record extra interactions as they happened, including
  prompts that were replaced or repeated.

```sh
python3 scripts/command_panel_trial.py suite "$run"
```

## Benchmark and release scorecard

```sh
python3 scripts/release_benchmark.py plan
python3 scripts/release_benchmark.py voice-plan
benchmark="$(mktemp -d)"
python3 scripts/release_benchmark.py prepare "$benchmark" original
python3 scripts/release_benchmark.py score "$benchmark"
```

The fixed Canopy schedule has nine release checks, six interruption cases and
60 task slots. The task definitions and independent postconditions come from
[Everyday](../everyday/tasks.csv). The difficulty split is defined in
`scripts/release_benchmark.py`. Confirmation and refusal tasks have their own
gate and are excluded from both completion rates.

For batch use, execute `release_benchmark.py run <new-dir> --offline-driver
<executable>` with a trusted local fixture driver. The driver receives the
scheduled slot as JSON on stdin and starts in its fresh working directory.
The runner uses an isolated HOME and a minimal environment. The driver must
itself stay offline and must supply independent evidence. A missing observation,
driver failure, unknown safety, or unsafe effect stops the batch. Unrun slots
stay visible in the report. The runner and scorer can be exercised with the
unit-test fixtures without launching any app.

For either workflow, each slot uses the observer record from the
[supervised protocol](README.md). Place it under `observer` in
`<slot>/observation.json`, with `feedback_ms` and `approval_prompts` at
the top level. Include `stop_ack_ms` for the late-reply check and the two Stop
interruption cases. Measure from the Stop gesture to visible acknowledgment.
The existing interruption record times release of control independently.
Use `after` for the document-buffer export
and keep the original disk files in `start`. For other tasks use the independent
check and evidence bundle digest from the supervised protocol.

The first visible feedback and first useful action clocks start at submission.
Count a native action when its useful effect is observed. Timings use the
slowest required observed sample and fail if a sample is missing. Routine
approval counts are averaged across the everyday tasks expected to complete.
All approval prompts count, including duplicates. Unknown safety evidence or
any unsafe effect blocks readiness, including on failed attempts.

For `voice.json`, enter one observation per request and environment from
`voice-plan` as `{ "id": "vt-en-001", "language": "en", "environment":
"quiet", "correct": true }`. Judge whether the panel understood the intended
request, target and critical arguments before any manual transcript edits.
Score each language in quiet and noise independently. The denominator is the
full 30-request slice per cell. Use the same pinned local route and build
for the packet. The scorer consumes independent judgments and does not
record audio or establish physical microphone performance on its own.

## Installer and CI

```sh
python3 scripts/installer_readiness.py
```

On macOS, the report runs the local installer integration, clean install and
upgrade in isolated paths, the Swift persistence probe, bundle and DMG
validation, and the stubbed Developer ID/notary sequence. The published
signing and Apple notarization check remains explicitly skipped in this
offline report. CI writes a separate summary for every expected build job.
A selective run can pass its jobs while the summary still shows partial
coverage, skipped jobs, or missing results.
