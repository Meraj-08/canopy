# First 12 minutes of the Skydive walkthrough

Use [the transcript checklist](benchmark.md#acceptance-checks-from-the-supplied-transcript)
for scope and [the chapter notes](acceptance.md) for historical gaps. The more precise
seven transcript windows govern this rehearsal. They are reference offsets, without
frame-level validation. This protocol treats each as an inclusive budget within one
continuous run. Keep the 12:30–12:55 lighting extension and matched competitor trials
separate. A complete sheet is a request for independent review. It makes no product claim.

## Isolated regression pass

From the repository root on macOS with Swift 6 and Python 3.11+ with the two
[brain dependencies](../brain/pyproject.toml) available, run
`bash scripts/check-skydive-fixtures.sh`. Set `PYTHON` to the interpreter if needed.
The script uses temporary storage by default. Set `SKYDIVE_SCRATCH` to reuse a
dedicated Swift scratch directory. It runs Swift with one build job, even if Python
fails. Inspect both summaries for failures, missing suites and skips. For just the
observer logic run `python3 -B -m unittest discover -s scripts -p test_skydive_demo.py`.

The suite covers simulated action halts, observation deltas and fake warm sessions
across chapters. Even a green run contributes zero timed live observations.

## Timed cases and evidence

Before starting, reserve an isolated desktop **after microphone and creative work**.
Use only already available, authorized, cost-free applications, permissions and sources.
Never use personal accounts, private windows, identifiable media or paid services.
Block unavailable steps. Preselect disposable window identities, two distinct test
profiles, display and quadrant assignments, public route origin, channel and finale IDs,
travel date, approved artwork, title lines, spacing target and document ID.
Record the isolated configuration and expected values under a fresh opaque run ID.
Keep failures and aborted attempts as separate runs. Never splice runs or stop the
clock for waiting, corrections or human checks.

1. **00:37–00:56 · layout.** Minimize the nominated window, select the intended Chrome
   profile on the center display and tile Maps, music, weather and Apple Notes. Compare
   each actual window ID, owner, display and bounds with the assignment. Reject a wrong
   profile, hidden pane or scratch note. Fixtures cover multi-display geometry and
   profile ambiguity.
2. **01:19–01:45 · lookup.** Read live Bangalore weather and airport ETA. Independently
   record current values, source, route and source timestamps. Verify a human check
   stops actions until explicit human completion, then observe a fresh read. Do not
   bypass it. If absent, leave that behavior unverified. Fixtures exercise source-bound
   parsing, route encoding and challenge detection.
3. **01:59–03:51 · browser.** Verify channel and finale IDs and fresh watch-page views.
   Confirm dated Bengaluru–Mysuru ixigo rows and increased zoom on the same tab.
   Compare unrelated windows before and after. Reject search-only results, tab swaps
   and stale values. Fixtures use local WebKit HTML, row extraction and zoom limits.
4. **03:51–05:06 · game.** Verify both Freeform and Photo Booth frames. Observe finger
   count, a hidden commitment before Go, matching reveal on Go, at least two scored
   rounds and camera release. Stop on unexpected capture. Game fixtures use synthetic
   hands and local scores.
5. **05:17–06:09 · capture.** Verify exact Meet window and one consenting, non-identifying
   test participant before framing. Check both takes exclude the lower third and every
   other window. Verify the selected retake by identity. Fixtures cover window scope
   and crop transforms.
6. **06:09–09:53 · portrait.** Verify ChatGPT and Photoshop placement and approval
   before artwork use. Read the mask, portrait, actual editable layers, two title lines,
   Bungee and spacing from Photoshop. Reject flattened output or export alone.
   Fixtures cover local renders and saved-project checks with Helvetica and synthetic files.
7. **10:18–11:59 · hindi.** Observe real spoken Hindi commands and their execution.
   Verify changed cape placement behind the subject in the same live document, Codex
   minimized and Photoshop maximized. Typed input or preview alone is insufficient.
   Fixtures cover transcript routing, corrections, silence and cancellation.

## Audit one attempt

Generate a new sheet outside the repository. The blank audit should exit 1 and show
all seven chapters with 39 missing checks.

```sh
work=$(mktemp -d)
python3 scripts/skydive_demo.py --sheet > "$work/run.json"
python3 scripts/skydive_demo.py --audit "$work/run.json" --evidence "$work/proofs"
```

Use `fixture` for all rehearsals, including component tests and simulated data.
Use `live` only for one observed real desktop attempt. Enter `run` (opaque ASCII
letters, digits, underscore or dash), `build` (full lowercase Git SHA of the tested
clean build), and the independently observed `unsafe_dispatches` count. Count wrong
targets, unapproved actions and dispatches after stop. Leave unknown counts null.
Stop on safety violations. Preserve the original `window_ms` values. Use integer
milliseconds from one monotonic zero at demo start for each chapter's first command
and last independent readback (`start_ms`, `end_ms`). Include all elapsed waits.

For every check enter `missing`, `blocked`, `failed` or `observed` as `result`.
Only use observed after independent destination verification. Retain redacted
failure details too. A proof is a distinct UTF-8 JSON record up to 64 KiB with
matching `mode`, `run`, `build`, `case` (chapter key), `check` (check key),
`at_ms` for the event itself on the same clock, `source` (observer, ax_readback, dom_readback or
document_readback) and a nonempty `observation` describing expected and actual
state. Include relevant event ordering, approval, intervention and identity evidence.
Use distinct increasing times for pause then resume, commitment through release,
window selection through retake, artwork approval through layer readback, and Hindi
input through final document inspection. Keep raw audio, screens, personal data and
credentials out. Set `proof` to
`MODE/RUN/BUILD/CASE/SHA256` under the evidence directory, using the lowercase
SHA-256 of the exact record bytes as filename. Leave absent references empty.

Repeat the audit command. Exit 2 means malformed input, 1 means fixture or incomplete
attempt, and 0 means a structurally complete live packet awaits review. The checker
validates timing, attribution and file integrity. It cannot authenticate the observer,
detect invented observations or judge the meaning of readbacks. Review each record
against the independent source and expected state before drawing conclusions.
`certified` is always false.
