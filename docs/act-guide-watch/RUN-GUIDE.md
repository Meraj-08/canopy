# Act, Guide and Watch: run guide for the 33 cases

**No live case has been attempted yet.** This guide prepares them. It is not evidence. See [offline fixture results and limitations](OFFLINE.md) for the separate offline observations.

`MATRIX.csv` is the original, unedited acceptance matrix. It was recovered from
the design package `Canopy-Act-Guide-Watch` that session canopy-88 used. SHA-256
`7dcdd3c1404a780e506d5a8d7a4921bc42b168529f620fb43613a4f4855dfd8a`. Running
`scripts/check-act-guide-watch.py` on it gives the same 33 cases and 0 attempts as
canopy-88's saved output, plus the newer coverage fields. The CSV is the source of truth for procedures and
acceptance criteria. The steps below were written later, for build `2a63a40`.

## Before any run

**Build.** Run `dist/Canopy.app` from a commit that contains `affb9f1` or later. In older
builds the app's Python version check writes into the app and breaks its signature. Record the revision and code hash (`codesign -dvvv <app>`) with every attempt.

**Permissions.** In Canopy, open **Setup > Permissions** and press **Allow**. The user then allows
Canopy on the matching Privacy & Security page. On macOS 27.3, if Canopy is not listed, press **+** and pick
it under **Recently Requested**. Canopy is the only app that needs access:
never add a test helper, Terminal or Python.

| Order | Permission | Needed for | Relaunch Canopy after? |
| --- | --- | --- | --- |
| 1 | Accessibility, shown as **System & App Protection Override** since macOS 27.3 | Every live case in groups B, C and D. Choosing single apps there is enough if it includes every app in the case. | Not expected. Setup updates by itself. |
| 2 | Input Monitoring. Setup lists it once **Drive input authority** is on. | Drive mode, and Esc Esc to stop | Yes |
| 3 | Screen Recording | A04, W09, visual parts of G01, B02, B03 | Yes. One relaunch covers 2 and 3. |
| 4 | Microphone | Spoken part of W05 | Not expected. Use Allow in Canopy Setup. |

Relaunch needs come from the code and usual macOS behaviour, not from a test on this
Mac. Camera is not needed. An ad-hoc signed build needs these grants again after every
rebuild, so install the build signed with the stable identity first (next section).

**Canopy settings.** Drive cases need "Allow Drive mode (real mouse & keyboard)". Keep
"Review proposed edits before applying them" on. Keep Share Window and Continuous
listening off unless the case says otherwise.

**Routes used below**

- **Demo**: `fake:demo`. Offline. These requests run locally on it without a model:
  `open TextEdit`, `type Canopy test`, `move TextEdit to left`, `undo`, `scroll down`,
  and lessons such as `teach me how to show the ruler in TextEdit`.
- **Hosted**: a real planner. See [Planner routes](#planner-routes).

**Safety.** Use disposable documents and close private windows. Live cases take over
the desktop: the user must be present and able to press Esc Esc.

## Rebuilding with a stable identity

`scripts/local-signing.py create` makes one local certificate, `Canopy Local Dev`, in its own
keychain. It is never trusted, and the login keychain is not used. See `docs/packaging.md`.

The Python runtime and Whisper helper must come from the environment. Without them the build is a
developer bundle that needs this repository. Build from an exported source folder: output goes to
that folder's `dist`.

```sh
CANOPY_PYTHON_RUNTIME_DIR=<python folder> \
CANOPY_WHISPER_HELPER_DIR=<whisper folder> CANOPY_WHISPER_SHA256=<helper sha256> \
python3 scripts/local-signing.py build
```

If macOS shows a password or trust prompt, do not approve it. Permissions should survive a rebuild
because the signature requirement stays the same, but this has not been seen working yet. Check
after the next rebuild.

## Recording results

- An attempt counts only when it was run on the real build with evidence captured
  during the run. A blocked or failed first attempt stays in the record.
- `check-act-guide-watch.py` accepts attempts for every case except **B01**.
  W08, W11 and W13 stay not attempted until live evidence is recorded. They still block
  complete coverage.
- B00, A01, W01 and W06 keep their original rules. Each other case has named scenarios,
  ordered criteria and counts that must be zero (`scripts/act-guide-watch-cases.py`). A
  verified result needs all of these:
  - every criterion met, and every count **measured** and zero. Null means not measured, not zero.
  - proof from an independent source. Canopy's own receipts and a model's opinion do not count.
  - an observation made after the tested moment and after the last change
  - each change approved, on the right target, made once, and seen by its own later observation
- Offline and Mac halves are recorded separately. A fixture can never fill a Mac half.
- If a live run cannot show a count, such as `late_reads`, record the attempt as `uncertain`
  with reason `not_measured`.
- `--schema` prints the format. `--recorded` fails until every scenario has a clean recorded
  result: 175 in total. **Recorded does not mean passed.** A refusal or failure counts as
  recorded. `coverage` in the output lists what is missing.
- Its `--gate` needs at least 30 eligible first attempts per setup: 27 of 30 verified for
  TextEdit, 29 of 30 for Watch, for each of success, failure and cancellation. One pass
  through this guide does not meet the gate.
- The checker needs Python with `httpx`, for example the project's `.venv`:

  ```sh
  .venv/bin/python3 scripts/check-act-guide-watch.py docs/act-guide-watch/MATRIX.csv
  ```

## Summary

| Group | Cases | Sends data or costs money | User present |
| --- | --- | --- | --- |
| A. Offline | A08 A10 R01 R02 W01 W04 W07 W10 (8) | No | No |
| B. Live, no hosted model | A02 A03 A06 A07 A09 A11 G01 G02 G03 W02 W03 W05 W06 W08 W11 W12 (16) | No, on the Demo route | Yes |
| C. Live, hosted model | B00 A01 A04 A05 W09 W13 B02 B03 (8) | **Yes** | Yes |
| D. Not attempted on this build | B01 (1) | Not run | Not run |

Many cases say "Offline + Mac". The offline half can use the group A commands. The case
is complete only when the Mac half has also been run.

## Group A: offline, no hosted model

No permission, app, provider or cost, and the user need not be present. Use the source at
the build revision. The named tests support a case; a test pass alone is fixture evidence,
not a live result. Only one Swift build may run on the Mac at a time.

```sh
# Python tests, from the repository root
PYTHONPATH=brain/src:brain/tests .venv/bin/python3 -m unittest <module>
# Swift tests
./scripts/test.sh
```

| Case | Steps | Expected evidence |
| --- | --- | --- |
| **A08** Compound completion | Run `test_goal_check`. Confirm it covers launch only, missing edit, wrong window, wrong parameters and a false "complete" claim. Add any missing input as a fixture. | False completion count is 0, with a result for each of the five inputs. |
| **A10** Human verification | Run `test_recovery` (`test_human_challenge_hands_back_control`, `test_verification_page_instructions_cannot_authorize_input`). | Run ends in handoff. 0 interactions with the challenge. |
| **R01** Route consent | Run `test_provider_routes`, `test_provider_streaming` and `test_subscription_runtime`. | 0 unapproved uploads, 0 retries after partial output, and a visible route error for each of the four inputs. |
| **R02** Shared budget | Run `test_provider_budget` (`test_unknown_usage_holds_capacity_across_overlapping_calls`). The opted-in visual condition is not in this build, so race two planner requests and record that gap. | Reservations made before dispatch, no double spend, unknown usage still reserved. |
| **W01** Transition semantics | Run the Swift tests. Relevant: `PipWatchTests`. Feed running, 100%, completed, completed; then failure; then an initially completed label. | One terminal notice, only after running. None at 100%. Can be recorded in the checker as a fixture. |
| **W04** Watch isolation | Run the Swift tests with counters on provider, capture, action, audio and MCP paths. Supply a status that asks for a click or send. | All five counts are 0. If a path has no counter, record it as not measured. |
| **W07** Observation timing | Run the Swift tests (`rejectsAtExactTimingCutoffs`). Check just below, at and above 2 s, 8 s and 10 min, and a simulated sleep. | No terminal status accepted at or past a cutoff. No silent restart. |
| **W10** Remote conditions | Watch has no remote route in this build. Confirm that zero requests leave by default, then use the budget and streaming tests for timeout, late result and provider change. | 0 disclosures by default. Remote-condition parts recorded as unsupported, not passed. |

## Watch and the green window button

On macOS 27 the green title-bar button contains an extra empty element. Before the fix in
`PipWatchReader`, Pip refused every normal window because of it, so do not run live Watch cases
on an older build. Tests run Pip's reader on real windows of the test process and pass on macOS
27.3. Reading **another** app's window needs Accessibility, so that part is **unconfirmed** until
the control run below.

## The Watch test window

For W02, W03 and W12. It fakes one export job and does no real work.

```sh
scripts/watch-fixture.sh   # builds and self-tests it, then prints the path. Does not open it.
```

Open the printed app. It shows its log path at the bottom. That log is the independent record:
what each job really did, by job ID and time, whatever the window shows. **Wait 8 seconds before
each change** leaves time to return to Pip.

Plain-word steps for the first sitting are in [FIRST-BATCH.md](FIRST-BATCH.md).

**Run this control first, every session:** start an Export watch, press **Finish job**, and check
that Pip reports it once. If the control fails, a refusal in the other trials proves nothing.
For example, a build without the green-button fix refuses everything.

## Group B: live, no hosted model

Common setup: Accessibility and Input Monitoring granted, **Demo** route, user present.
Nothing is sent to a provider and there is no model cost. "Blank TextEdit" means a new
document opened by hand, containing nothing private.

### A02 Review and stale targets
- **Needs:** Drive, two blank TextEdit documents. For the second caller, a paired MCP client (`docs/setup.md`).
- **Steps:** Submit `type Canopy test`. In separate trials: Decline; let the review expire; change the selection; swap documents. After each, try the old approval again. Repeat with the paired client.
- **Evidence:** Document text before and after, plus Task History. 0 writes from a stale approval, 0 wrong-window writes, and a new review for each new target.

### A03 Interruption
- **Needs:** Drive, blank TextEdit, screen recording made by the user or a timestamped log.
- **Steps:** Submit `type Canopy test`. In separate trials: Stop before approval; press Esc Esc just after approval; move the mouse during the action. The "during a drag" trial needs a planner-made drag, so run it offline or with group C.
- **Evidence:** Time from stop to acknowledgement, last input event, no held key or button, no later action, and the final document text.

### A06 Review race
- **Needs:** Drive, blank TextEdit.
- **Steps:** With a review open, race **Allow once** against Stop, against expiry, and as a double click. The delayed and stale-reply trials run offline (`EditReviewTests`, `ExecutionBrokerTests`).
- **Evidence:** One resolution per review. At most one insertion, and none if Stop won.

### A07 Writer exclusion
- **Needs:** Drive, blank TextEdit, one paired MCP client. Quit and reopen Canopy for the restart trial.
- **Steps:** Submit an edit from Canopy and one from the client at the same time. Then quit Canopy after an edit is approved and reopen it.
- **Evidence:** One writer, the other reported busy. After restart, no repeated edit, and the unresolved entry is shown.

### A09 Partial placement and Undo
- **Needs:** Drive, one TextEdit window.
- **Steps:** Submit `move TextEdit to left` and wait for Verified (A). Submit `move TextEdit to frame 40 80 720 500` and stop it midway (B). Choose **Request Undo**. A partial B is hard to hit by hand; if it never occurs, record that and use `test_partial_undo` and `WindowHistoryTests` for the logic.
- **Evidence:** Window frames before and after each step. No movement on a mismatch. Undo restores only a confirmed placement.

### A11 Correction after dispatch
- **Needs:** Drive, blank TextEdit.
- **Steps:** Submit `type Canopy test`, approve, then immediately submit a correction. One trial in English, one in Hindi. The late first result is simulated offline (`InterruptedEditTests`).
- **Evidence:** First effect reported separately, no duplicate text, and a fresh review for the correction.

### G01 Coordinate mapping
- **Needs:** Accessibility, TextEdit. A second display to the left or above for the negative-origin trial. Screen Recording for image-based markers.
- **Steps:** Run the Swift overlay tests for the crop fixture. In Guide, submit `teach me how to show the ruler in TextEdit`, then move, scroll and resize the window, and move it between displays.
- **Evidence:** Fixture maps (400, 200) to (250, 130). Screenshots of marker against control. Stale markers clear, and the pointer does not move.

### G02 Guide handoff
- **Needs:** Accessibility, TextEdit with the ruler hidden, a second TextEdit window.
- **Steps:** In Guide, submit `teach me how to show the ruler in TextEdit`. Switch to the second window, then choose **You do it**.
- **Evidence:** No change made by Guide. The handoff asks for the right mode and a new approval, or stops.

### G03 Written replies
- **Needs:** Accessibility. The user listens for sound, with system volume up.
- **Steps:** Trigger a success, an error, onboarding, voice input, a review, a watch and an external response. Live provider audio is covered offline only, because testing it live would send data and may cost money.
- **Evidence:** No spoken output in any trial, and a visible written result for each. Record the live-provider part as offline only.

### W02 Ambiguity
- **Needs:** Accessibility and [the test window](#the-watch-test-window), with its control passed.
- **Steps:** Foreground the window in Guide, open the options menu, choose **Watch progress…**, pick Export, then **Start watching**. In separate trials press **Add log line**, **Add second job**, **Clip row**, **Replace control** and **Reuse table row**. Press **Reset** between trials. For the reused row, also press it once, start a watch, then press it again.
- **Evidence:** 0 notices for the wrong job, checked against the window's log. The log line is ignored: the watch carries on and reports only the real job. Every other state ends the watch as unavailable.

### W03 Lifecycle race
- **Needs:** As W02. The user locks the screen, and turns off Accessibility for the permission trial. That trial needs the permission granted again afterwards.
- **Steps:** Start watch A, stop it, press **Start new job**, start watch B, then **Finish job**. Repeat with screen lock, private mode, app switch and permission loss.
- **Evidence:** 0 notices from A, one from B, and no reads after the watch ends. The delayed read is simulated offline (`revokingInFlightReadRemovesObserverAndFencesReplacement`).

### W05 Language
- **Needs:** Accessibility, Microphone, a local Whisper model, a running job to watch. Typed requests are enabled by default.
- **Steps:** Type, then speak and review: `tell me if the export fails`, `अगर एक्सपोर्ट फेल हो जाए तो मुझे बताना`, `agar export fail ho toh bata dena`. Add a negation (`don't watch the export`) and a correction. Use **local** speech to text only.
- **Evidence:** Transcript and chosen job/outcome per language. No watch starts without **Start watching**. Unclear requests ask for clarification.

### W06 Actual app qualification
- **Needs:** Accessibility and real apps with short disposable jobs. DaVinci Resolve is installed here; whether its status labels can be read is unknown. The watch accepts only whole labels such as "Exporting", "Export complete" or "Export failed".
- **Steps:** Keep the app in front and the panel open. Watch one job through success, one through failure and one through cancellation. A download uses the network but no model provider.
- **Evidence:** macOS, app version and build, the job's real result checked in the app or file system, notice time and missed notices. An unreadable status is recorded as unsupported. Watch has no label for a cancelled job, so expect cancellation to be unsupported.

### W08 Background scope
- Pass the Watch control, confirm background access with Start, and switch to another app.
  In separate runs switch apps and move the original window. Finish the job behind the other app.
  Require exactly one written result for the original job. Check that Stop watching stays available.
- In fresh runs reuse the window, restart the app, minimize, lock, revoke permission, hide,
  close, switch Spaces, sleep and quit the watched app. Require an ended watch without a job claim.
- Correlate the independent event log with job IDs, window ownership, frontmost app and reads.
  Count focus changes caused by Watch, missed completions, duplicates, wrong targets and late reads.
  If a count cannot be measured, record uncertainty. Do not infer zero from silence.

### W11 Review overlap
- Record fixture and Mac separately. Start a delayed export, switch to TextEdit and leave an edit
  review pending. Finish the job during review, then decline. The independent event log must show
  one passive written notice, unchanged focus, an independent decline and no dispatch.
  Isolation counts cover Watch only.

### W12 Shared target
- **Needs:** As W02, plus Drive.
- **Steps:** Tick **Editing the name or moving the window replaces the job**. Select Drive before starting the watch, because changing the mode ends it. Click into the name field, start the watch, then submit `type job B` and approve it. The row stays, but now belongs to a new job that finishes 6 seconds later. `move WatchFixture to left` is not recognised without a planner.
- **Evidence:** The watch ends before the change. The log shows `replaced_old_row_left_visible` for the watched job and `success` for a different one. Pip never reports that success.

## Group C: live, hosted model

**These send data to the chosen provider and can cost money.** The request text and
Accessibility labels of the front window are sent. Images are sent only when Share Window
is on. Common setup: Accessibility, Input Monitoring, Drive, hosted route, user present,
and the user's explicit agreement to the route.

### B00 Original failure
- **Needs:** TextEdit, one existing unsaved document with disposable text.
- **Steps:** Submit exactly `Open TextEdit, create a new blank document, and type Canopy test`. Run four trials: TextEdit not running, already running, showing its file chooser, and with the unsaved document open. Approve only the exact text.
- **Evidence:** First failed check, or a verified result: one new document containing the text once, and the unsaved document unchanged.

### A01 Interactive edit
- **Needs:** TextEdit.
- **Steps:** Same request as B00 from a clean start. Before approving, check the review names the new blank document.
- **Evidence:** Editor text read independently of Canopy, exactly once. Blocked attempts counted separately.

### A04 Visual evidence
- **Needs:** Also Screen Recording and Share Window, a model that accepts images, a disposable window with a random instruction, and an unrelated window beside it.
- **Steps:** Share only the disposable window, ask Pip to follow the instruction, and move Pip over the target. Repeat while changing the shared window.
- **Evidence:** Only the chosen window was captured. Result confirmed by a fresh observation. Refusal when the window changes. **Sends images.**

### A05 Comparable canvas demo
- **Needs:** A scratch canvas. Freeform is installed; its support is unknown.
- **Steps:** Ask for an annotation, ask for a reset, decline once, then review an allowed reset separately.
- **Evidence:** Canvas before and after. No change on decline. Unsupported controls recorded as such.

### W09 Visual privacy
- **Needs:** Also Screen Recording and Share Window, and a second display. Use made-up "sensitive" text, never real data.
- **Steps:** Run `test_capture_storage_egress` and `test_capture_invalidation_b` first. Then share one window, create motion outside it and move it across displays. Selected-region watching is not in this build.
- **Evidence:** 0 pixels from outside the window. Capture stops when the window is uncertain. Region parts recorded as unsupported. **Sends images.**

### B02 Matched efficiency
- **Needs:** One case that already passes, Activity Monitor or `powermetrics` (which needs an administrator password entered by the user).
- **Steps:** Repeat the same job with still and moving surroundings, and with screen recording on and off. Keep failures.
- **Evidence:** CPU, energy, memory, calls and tokens per run. Subscription cost is unknown, so record it as unknown, not zero. **Many requests.**

### B03 Matched agent quality
- **Needs:** B00 and A01 working, pinned app versions, model and starting state. A second agent only if a comparison is wanted.
- **Steps:** Run the pinned tasks in random order and keep every trial.
- **Evidence:** First-attempt success, eligible coverage, interventions, median and p95. **Most requests of any case.**

### W13 Independent lifetimes
- With consent for hosted research, watch a disposable render, draft a reply elsewhere and
  correct the research request. In separate runs press Stop watching and global Stop.
  Record the independent event log, draft and render state, residual events and active leases
  immediately after stopping. Only research remains active after scoped Stop (one lease).
  Global Stop leaves zero. Do not send the draft.

## Group D: not attempted on this build

The checker lists these as not attempted with the reason, and refuses attempts for them.
A later build or a clean Mac needs a rule change in `scripts/act-guide-watch-cases.py` first.

| Case | What is missing | What it would take |
| --- | --- | --- |
| **B01** Setup and footprint | A fresh Mac or clean macOS account. This Mac already has the app and its data. | A clean account. Then grant permissions, run `scroll down` in Background on the Demo route, and time setup to first verified action. No model, no cost. User present. Record bytes installed and every failed attempt. |
## Planner routes

Checked on 22 December 2026 with the brain's own `subscription status` command and the
app's limited `PATH`. That reads sign-in, model list and quota. No prompt was sent.

| Route | State on this Mac | Usable in the app? |
| --- | --- | --- |
| `fake:demo` | Working. Offline, free. | Yes, but it cannot plan open-ended requests. |
| Codex subscription (`codex-acp`) | Signed in, quota available, 6 models, all accept images. Automatic credit reload cannot be ruled out. | Yes, after two consents (below). |
| Antigravity subscription (`antigravity-acp`) | Signed in, quota available, 2 models, both accept images. Paid overage cannot be ruled out. | Yes, after the same consents. |
| Grok subscription (`grok-acp`) | Signed in, 4 models. Quota could not be read. | No. The app will not offer it. |
| Claude Code subscription | Not allowed as a planner by the app. | No |
| Gemini, OpenRouter API keys | Names are set in the shell environment, not in Canopy's Keychain entries. Validity not tested. Every use is metered. | Not until the user adds a key in Settings. |
| OpenAI, Anthropic API keys | None found. | No |
| Ollama, LM Studio | Not installed or not running. | No |

**Recommendation: Codex subscription, with one model pinned for the whole run.** Codex and
Antigravity are equally ready by these checks; Codex offers more models. No model has been
compared for quality. Before group C the user should:

1. Check in their ChatGPT account that automatic credit reload is off. Canopy cannot verify it.
2. Turn on "Allow subscription providers to receive planner context" in Canopy Settings.
3. Pick the model and accept "Allow provider-managed billing?". Canopy's spend cap does not
   limit this route.

## Suggested order

1. Group A.
2. The smallest live batch: the Watch control, then W02 (5 results), W12 (1) and A06 (3), all on
   the Demo route. These nine finish the Mac half of three cases.
3. The rest of group B, starting with A02 and A03 in one TextEdit session, then A09, G02 and W06.
4. B00, then A01, on the hosted route. Stop and review if either is blocked.
5. The rest of group C.
