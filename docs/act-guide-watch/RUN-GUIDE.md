# Act, Guide and Watch: run guide for the 33 cases

**No live case has been attempted yet.** This guide prepares them. It is not evidence.

`MATRIX.csv` is the original, unedited acceptance matrix. It was recovered from
the design package `Canopy-Act-Guide-Watch` that session canopy-88 used. SHA-256
`7dcdd3c1404a780e506d5a8d7a4921bc42b168529f620fb43613a4f4855dfd8a`. Running
`scripts/check-act-guide-watch.py` on it reproduces canopy-88's saved output byte
for byte (33 cases, 0 attempts). The CSV is the source of truth for procedures and
acceptance criteria. The steps below were written later, for build `2a63a40`.

## Before any run

**Build.** Run `dist/Canopy.app` built from `2a63a40a1b9f78a8e00654af819ae271beedfbee`.
Record the revision and code hash (`codesign -dvvv <app>`) with every attempt.

**Permissions**, in System Settings > Privacy & Security, granted by the user to Canopy itself:

| Order | Permission | Needed for | Relaunch Canopy after? |
| --- | --- | --- | --- |
| 1 | Accessibility | Every live case in groups B, C and D | Not expected. Click back into Canopy to refresh. |
| 2 | Input Monitoring | Drive mode, and Esc Esc to stop | Yes |
| 3 | Screen Recording | A04, W09, visual parts of G01, B02, B03 | Yes. One relaunch covers 2 and 3. |
| 4 | Microphone | Spoken part of W05 | Not expected. Use Allow in Canopy Setup. |

Relaunch needs come from the code and usual macOS behaviour, not from a test on this
Mac. Camera is not needed. The build is ad-hoc signed, so a rebuild will need these
grants again. Choose the signing identity before granting.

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

## Recording results

- An attempt counts only when it was run on the real build with evidence captured
  during the run. A blocked or failed first attempt stays in the record.
- `check-act-guide-watch.py` accepts attempts only for **B00, A01, W01 and W06**. Print
  the format with `--schema`. For the other 29 cases, record the result in a copy of
  the CSV (Status, Build, Evidence reference, Observed result).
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
| B. Live, no hosted model | A02 A03 A06 A07 A09 A11 G01 G02 G03 W02 W03 W05 W06 W12 (14) | No, on the Demo route | Yes |
| C. Live, hosted model | B00 A01 A04 A05 W09 B02 B03 (7) | **Yes** | Yes |
| D. Cannot pass here yet | B01 W08 W11 W13 (4) | W13 only | Yes |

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
- **Needs:** Accessibility and a disposable test window that can show chosen status labels. **The repository has no such window yet**; build one or use a real app from W06.
- **Steps:** Foreground the window in Guide, open the options menu, choose **Watch progress…**, pick the job type, then **Start watching**. Show unrelated log text, a second job, a clipped row, a replaced control and a reused row.
- **Evidence:** 0 notices for the wrong job. Each ambiguous state ends the watch as unavailable.

### W03 Lifecycle race
- **Needs:** As W02. The user locks the screen, and turns off Accessibility for the permission trial. That trial needs the permission granted again afterwards.
- **Steps:** Start watch A, stop it, start B, and let A finish. Repeat with screen lock, private mode, app switch and permission loss.
- **Evidence:** 0 notices from A, and no reads after the watch ends. The delayed read is simulated offline (`revokingInFlightReadRemovesObserverAndFencesReplacement`).

### W05 Language
- **Needs:** Accessibility, Microphone, a local Whisper model, a running job to watch. Start the app with `CANOPY_PIP_WATCH_INTENT=1`, otherwise typed watch requests are not recognised:
  `CANOPY_PIP_WATCH_INTENT=1 dist/Canopy.app/Contents/MacOS/Canopy`
- **Steps:** Type, then speak and review: `tell me if the export fails`, `अगर एक्सपोर्ट फेल हो जाए तो मुझे बताना`, `agar export fail ho toh bata dena`. Add a negation (`don't watch the export`) and a correction. Use **local** speech to text only.
- **Evidence:** Transcript and chosen job/outcome per language. No watch starts without **Start watching**. Unclear requests ask for clarification.

### W06 Actual app qualification
- **Needs:** Accessibility and real apps with short disposable jobs. DaVinci Resolve is installed here; whether its status labels can be read is unknown. The watch accepts only whole labels such as "Exporting", "Export complete" or "Export failed".
- **Steps:** Keep the app in front and the panel open. Watch one job through success, one through failure and one through cancellation. A download uses the network but no model provider.
- **Evidence:** macOS, app version and build, the job's real result checked in the app or file system, notice time and missed notices. An unreadable status is recorded as unsupported.

### W12 Shared target
- **Needs:** As W02, plus Drive.
- **Steps:** Start a watch, then ask Canopy for a change that replaces that job, leaving the old row visible.
- **Evidence:** The watch ends before the change. The old row is never reported as the result.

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

## Group D: cannot pass here yet

Attempts can still be recorded, but the expected result is blocked or unsupported.

| Case | What is missing | What can be done now |
| --- | --- | --- |
| **B01** Setup and footprint | A fresh Mac or clean macOS account. This Mac already has the app and its data. | In a clean account: grant permissions, run `scroll down` in Background on the Demo route, and time setup to first verified action. No model, no cost. User present. Record bytes installed and every failed attempt. |
| **W08** Background scope | Background Watch is not in this build. The watch ends when another app comes forward. | Accessibility, Demo route, user present. Start a watch, switch apps, and record the written ending as unsupported. Nothing is sent. |
| **W11** Review overlap | The same. Other work closes the watch, so a job cannot finish during an edit review. | As W08, with an open edit review. Confirm the watch closes and the review is unaffected. Nothing is sent. |
| **W13** Independent lifetimes | The same, and the research part needs a hosted model. | Record as unsupported. The research part sends data and may cost money. |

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
2. Group B, starting with A02, A06 and A03 in one TextEdit session, then A09, G02 and W06.
3. B00, then A01, on the hosted route. Stop and review if either is blocked.
4. The rest of group C.
