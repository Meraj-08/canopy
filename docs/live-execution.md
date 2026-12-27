# Verified desktop execution on macOS

Canopy treats a plan, a dispatched action and an observed outcome as separate stages. The goal is to track actual effects even when the user changes windows or interrupts a task.

## Try the local path

Build with Swift 6 and Python 3.11 or newer. The current Mac app starts Python from the repository, so keep the app under `dist` and the Python environment in `.venv`. From the repository root run

```sh
python3 -m venv .venv
.venv/bin/python -m pip install httpx websockets
./scripts/bundle.sh
open dist/Canopy.app
```

Use the leaf menu. Start with Dry Run. To test real foreground activation, enable Drive in Settings and select Drive in the menu. Try `open Calculator फिर टेक्स्ट एडिट खोलो`. This local request requires no model key. It activates Calculator and then TextEdit, checking the frontmost process each time. Escape twice stops the current session. Background actions use accessibility handles without synthesizing mouse movement. Editing, scrolling and window controls require macOS Accessibility permission.

For general planning, configure a provider in Settings before starting a session. The demo provider cannot issue real desktop commands. The live planner can send accessibility labels, the request, and a current image when live sharing is enabled to the configured provider. Review the provider and visible information before enabling capture. [Speech configuration](../brain/src/canopy_brain/audio/README.md) describes the separate transcription backend.

## Live planner timing and privacy

In Drive and Background, supported providers stream one command per line. Canopy can dispatch the first complete, approved command while the provider is still generating text. A partial line waits for a newline or a valid provider completion event. A disconnect cannot complete a partial command. Subscription planners return a batch, which is validated before the first command is considered. Guide and Dry Run remain previews.

The risk check runs while the provider continues streaming. Canopy may check one extra line locally, then discards it. Only the first command can reach the safety gate and a single-use permit. An edit still requires its own review. Canopy must verify the effect against a fresh observation tagged with the dispatched command ID before planning another step. This also applies to batch planners and clients without task lifecycle events. A malformed stream after dispatch stops further planning, even if the first action took effect.

A failed stream cannot switch providers after any text arrives. Stop cancels pending reads and checks. An interrupted request can leave its reservation against the session cap when final usage is unknown. Deliberately closing a stream after a prefix can charge the full output allowance against that cap. [Typed decisions](typed-decisions.md) are optional and share the session budget. A separate `serve --decider-allow-plan-age` opt-in allows a yes/no staleness veto using only elapsed planner milliseconds. Speculative lines never trigger a model request.

After a verified vertical scroll, “again” and “a little more” can repeat or halve that scroll for 15 seconds in the same session, mode and window scope. Without a matching receipt Canopy replies in writing and sends no input.

## Recovering a paused Drive task

The Python server keeps paused tasks in memory by default. A launcher can opt into durable pauses by installing the brain's `checkpoints` extra and adding `--checkpoint-db /path/to/private/drive.sqlite` to the existing authenticated loopback `serve` command. Use a dedicated database in an owner-only directory. The Mac launcher and release bundle do not enable this option yet.

A pause or detected disconnect can save a verified prefix and remaining request once the planner has stopped. A possible write blocks recovery. Only a matching native `task.unsent` during pause can resolve an interrupted command as unsent. A hard crash before the database commits the pause leaves no recoverable grant. Inspect the destination before starting a new task.

- Keep the original client-held resume ID and the same per-launch owner identity across a brain restart. Losing either ends recovery. The database stores up to 16 AES-GCM encrypted pauses, including the screened goal, progress, effect fingerprints, route, app-notes company restriction and budget. It contains no permits, approvals, screenshots or app notes.
- Reconnect with current Drive consent, confirmations and the offline revocation list. An explicit `task.resume` consumes one grant atomically. After five minutes the client must also confirm the remaining steps. Grants expire after 30 minutes. Expired rows are removed on startup, on the next save or on attempted use.
- If a checkpoint read fails, the server sends `checkpoint_unavailable` and disconnects before starting the task. The Mac queues the pending ID for revocation on reconnect.
- If a stop or private correction returns `bad_revocations`, input has stopped but the grant may still exist on disk. Retain the ID for revocation, include it in `revoked_tasks` on reconnect and wait for `revocations_processed` before dropping it. Never resume that ID.
- Recheck the app, window and focused or selected controls before and after a fresh inspection. The planner compares the observable editor state independently of AX reference numbers. It cannot distinguish two documents that expose identical state in the same window. The Mac must still recheck the destination, contents and selection and review each resumed text edit. A correction can change only the unfinished suffix.
- No learning or approval protocol change is required. Tasks with attached app notes stay ineligible for resume. The router retains any existing company restriction. A checkpoint never supplies a new grant to use notes or send information to another provider.

For an offline timing drill, run the following from the repository root with the extra installed. Each segment starts a new Python process. The transport, planner responses, approval decisions and desktop effects are simulated. Real elapsed time includes injected planner delays. No microphone, desktop access or provider is needed.

```sh
python brain/tests/checkpoint_scenario.py --seed 20675 --seconds 150 --ending finish
python brain/tests/checkpoint_scenario.py --seed 20674 --seconds 150 --ending redirect
python brain/tests/checkpoint_scenario.py --seed 20673 --seconds 150 --ending duplicate
```

## Live view

Live view is off by default. **Settings → Privacy** offers it only when your main model is an OpenAI API model and you allow window pictures for OpenAI. During an Act task, the helper then keeps one text and picture conversation open with `gpt-realtime-2.1`. It receives the pictures the task already shares, and it does two things:

- It judges changes in the window while an action runs. A verdict can only pause the action. If it is late, refused or about a replaced picture, your own model judges instead, as without live view.
- It answers questions you type while Pip works, such as “What is happening?”. The answer appears in the panel, even while an action is running.

Nothing it says can propose, approve or start an action. Stop comes first, then corrections such as “Actually, …”. Words that could be a new instruction, including any that name an app to open, are never treated as a question.

The conversation belongs to one task and one fully identified window. Stop, a pause, a private field, withdrawn sharing or a different window ends it, and the next one starts empty. If it cannot connect, your main model answers questions.

Every live request is reserved against your spending limit before it is sent. Live view can use at most half of that limit, so the task keeps the rest. It needs a new connection, so a change to this setting while Pip works applies to the next task, except that turning it off stops Pip at once.

Limits: questions must be typed, because speaking during a task still pauses it. The hosted route has been tested against a scripted server only. No paid run against OpenAI has measured its speed, cost or answers.

## Acting while you speak

A spoken request normally waits for 500 ms of silence. During continuous listening in Drive or Background, a request that is exactly “scroll down” or “scroll up”, in English, Hindi or Hinglish, can start 200 ms into that pause. It takes the same path as any spoken command: a fresh observation, a single-use permit, the native checks and a readback. If you keep talking and ask for something else, Canopy first scrolls back, but only when the early scroll was verified. At the very end of a page that can go slightly past where you started. Stop still ends everything at once. Only one early step is possible per utterance. It is off for dictation, lessons, remote speech recognition, and while a review or another task is open. Transcribing in the pause also lets every other request reuse the words, so it is not transcribed twice.

## Response times

**Settings → Advanced → View activity** shows how quickly Pip has answered since the app opened: request to first visible feedback (target 200 ms), request to the first verified reversible step (target 1.5 s), the whole response, and your input to a visible stop when you take over. They are measured on this Mac, kept in memory and hold no task content. A spoken request is timed from when its words reach the app, so speech and recognition are not included. A moment that was not measured is counted as missing, never as zero. The targets are goals, not results: no live timing run has been made for them yet. The same page lists how watches ended and how much checking they did, also in memory only.

## Reading a window

One look at a window reads up to 400 elements and lists up to 160 controls, within 0.7 seconds. If a limit is reached, the look counts as incomplete: nothing is pressed or selected, and the planner is told that what is missing is unknown, not absent.

When text sharing is on for the model, or everything stays on this Mac, the look also reads the rows of native lists and the visible text. In a list too long for one look, the rows in view are read for their names and the others are counted. Those rows cannot be selected, because the rest of the window was not checked.

The planner gets at most 160 controls and rows, chosen by how well their names fit the request, and about 2 KB of this text. It also gets the number left out. When the fuller text of a supported app is in the same prompt, the 2 KB excerpt is left out.

`select #N "exact row name"` replaces the selection in a native list and reads it back twice. It runs without asking only in Finder, Notes, Reminders, Preview and System Settings. Other apps can open or mark an item when it is selected, so there Pip asks first. Rows inside web pages are read as text and cannot be selected.

Before a menu command, shortcut or text edit that depends on the selection, Pip checks the lists in the active window or dialog again. If a list disappears, a new one appears, or the app cannot report what is selected, Pip stops and requests a fresh observation, even after approval. An explicit empty selection is valid. Pip can still compare private or unnamed items by their local Accessibility handles, including items beyond the first 16.

When you approve a press, a choice or an edit on a named control, Canopy reads the window again right before the question and again after your answer. It stops if the control, its neighbours, its window or display changed, or if another name looks the same. If the plan used a picture, a new picture is needed too.

## Mail in Drive

“Open Mail” launches Apple Mail. For message work, show a single account’s
mailbox in the foreground with text sharing, general actions and approvals
enabled. For example, ask “In Mail, search for "failed PR" in "Inbox" of
account "Work"” or “In Mail, archive messages matching "failed PR" in "Inbox"
of account "Work", keeping the newest 5”. To limit the read to a selection, ask
“In Mail, read selected headers matching "failed PR" in "Inbox" of account "Work"”.
Give the action and the quoted query, mailbox and account in the same clause.
A generic question or an earlier conversation cannot supply this scope.

* Search matches a literal substring, ignoring case, in the current message
  list’s Subject and optional From columns. Read restricts results to selected
  rows. Use “read selected headers matching” for a selection. Adding extra
  filters to a search or read stops the request before preview.
  The local review shows up to 16 matching header previews. The action
  result carries a count. Normal observation and text-sharing controls still apply.
* An archive plan lists the scope, number of matches, newest count and row
  positions. Selection may mark messages as read. Selection and Archive each
  require one approval and a fresh check of the entire selection. Mail must
  expose received dates with times, ungrouped messages and a focused list.
  A tie at the cutoff, incomplete list, changed rows or extra selection stops
  the action. Limits are 128 rows and 16 moves. A keep count of zero means all
  matches. “Archive all” requires zero unless you explicitly ask to keep the
  newest matches. Other restrictions, such as skipping flagged messages,
  stop the request before preview or selection. A new request cannot reuse
  an approval.
* Verification requires two matching observations of every remaining row
  and a newly enabled archive-specific Undo entry. Disappearance alone cannot
  prove archive. This checks the current view, without confirming server sync
  or the destination folder. Check Mail manually after an uncertain result.
* Supported organization actions switch a category, open an existing named
  Smart Mailbox or add the selected Smart Mailbox to an expanded Favorites
  section. Quote names containing spaces, as in “Open the "CI Builds" Smart
  Mailbox”. Each needs a unique target and matching readback. A Smart Mailbox
  can span accounts. It cannot be used as an archive source.

The adapter requires a complete English Accessibility layout with recognizable
native controls. Unsupported paths include other layouts, hidden or combined
accounts, message bodies, attachments, provider-wide search, creating or editing
Smart Mailbox rules, removing favorites, sending and deleting. No scripted or
keyboard fallback is used. Tests use synthetic handles and messages. Actual Mail
layouts and behavior remain unverified.

## What counts as success

1. The client and brain authenticate using a per-launch owner token. Only one task runs per connection. A second request receives a busy error.
2. The Mac sends the observed bundle and accessibility references. The planner receives sanitized labels without field values. The server drops speculative commands after the next step and requests a new observation through the client's post-action refresh.
3. The native executor checks the application, session, command ID, action arguments, expiry and single-use permit. Supported actions include named launches, placement, accessible text updates, vertical scrolling, focus and allowlisted presentation controls, slider changes, and text navigation shortcuts. Arbitrary coordinate clicks are disabled.
4. The client returns `action.result` with the same session and command ID. A positive acknowledgement needs both `verified` and evidence. A detached client, preview, denial, unsupported action or unverified mutation cannot establish success.
5. The planner can reassess at most two stale reference failures explicitly rejected before input. A timeout, ambiguous effect or unexpected application switch ends the attempt. The general planner has a ten-turn, 90-second limit and a 12-second action timeout.

The macOS app negotiates `task.started` and tags each updated Accessibility snapshot with the pending command ID. A mismatched success cannot count as a verified action. Changing modes invalidates the active session. Background actions stay on the observed bundle. With Live enabled, the client requests one matching window by process, bundle and bounds. It skips ambiguous or sensitive captures. A fresh Accessibility update discards the old image. Accessibility checks cannot identify secrets visible only as pixels. Keep Live off around sensitive material.

For explicit app-switch sequences, Canopy checks the requested order before dispatch and compares the observed bundle IDs after each activation. For other goals, a separate model request assesses the verified receipts. Only a single `complete` verdict is accepted. The reviewer cannot issue actions. The same provider can handle both calls, so this verdict can still be wrong.

Proposed text mutations pause for a single review. The client checks the same editor, selection, prior contents, window and process again before applying an approved edit. Approval expires after 30 seconds. Decline, expiry or target changes stop the task. Payments, sends and deletions still require manual handling.

Approving a live edit continues the same task. Emergency stop ends the session and invalidates pending reviews. Submitting the same request in a new session starts a new task and can repeat earlier work. Check the desktop before restarting.

In macOS Settings, **Safety, Speed & Spend Cap → Pointer Tolerance** applies the next time you start Drive. **Standard** keeps the default 24-point per-move cutoff. **Assistive** allows small oscillations from a head pointer or similar device within 24 logical points of the pointer's starting position or latest tagged Canopy move. Reaching 24 points from that position or moving 24 points in one sample stops Drive. Clicks and keyboard input still yield immediately under the existing Drive rules, and pressing Escape twice still stops the session.

While Drive is paused for an edit review, the per-move cutoff still applies and gradual pointer movement can reach the review controls. The Assistive drift check starts from the latest pointer position when the review closes.

The separate Python `WorkflowRunner` holds one paused run in memory. Pass the returned report and pending step ID to `runner.approve_and_resume(report, step_id)` for one attempt, or call `runner.cancel(report)` to abandon it. Keep the new report if another step needs approval. Cancellation leaves completed steps in place. A new runner has no record of them.

### Reviewing visual actions in Drive

Choose **Drive**, enable confirmations, and share the foreground window with the planner. Keep the whole window on one display. Ask for a single visible change, such as selecting a short phrase in the focused TextEdit document. The local panel shows the window, marked points, full-size crops, and the proposed effect. Check them before choosing **Allow once**. Decline if the location or result is wrong. Reviews expire after 30 seconds. The bridge adds 30 seconds to the ordinary action timeout for this review.

The following commands describe planner proposals in top-left JPEG pixels. The second point is an absolute endpoint. Each proposal requires an authenticated local session with `visual.review.v1`, a signed single-use permit and a fresh image matching the preview before and after approval.

- `reviewed_click X Y "7" "17"` requires a visible Calculator keypad digit and an initial display of 1. Local text recognition must see 17 after the click. Only simple integer displays qualify.
- `reviewed_click X Y "Show Sidebar" "Hide Sidebar"` requires a unique, visible reversible view control in Finder, TextEdit or Preview. The hit must resolve to an enabled Accessibility button with that exact title outside file rows and document content. The inverse title must appear at the target.
- `reviewed_drag X Y END_X END_Y "selection" "sample"` selects text in a focused TextEdit text area. Aim at the first and last characters, inclusively. Canopy checks the exact range and confirms the document text stayed unchanged.
- `reviewed_drag X Y END_X END_Y "Zoom" "75"` adjusts an accessible horizontal presentation slider from its current position to the marked percentage. Canopy reads the value back.

- `reviewed_drag X Y END_X END_Y "report.pdf" "Archive"` in Finder moves one visible file or folder into another visible folder of the same window. Canopy asks Finder which file is under each point, shows both full locations in the review, checks them again after you allow it, then does one rename and reads both locations back. It never overwrites, copies to another disk, follows a link, or moves anything outside your home folder. Library, Public, Applications, hidden items, app contents and the main folders such as Desktop stay where they are. macOS may ask you to give Canopy access to a folder. Finder's Undo does not know about the move, so drag the item back to reverse it.

Selection and slider changes use one Accessibility write, and a file move uses one rename, all with no held mouse button. Dragging between windows or apps and arbitrary pointer paths remain unsupported. The file move depends on Finder publishing the item's address through Accessibility. It has been tested with disposable folders, not yet with a live Finder window, and refuses if the address is missing. Changed pixels, including a blinking caret, may invalidate a preview. A covered target, unavailable OCR, ambiguous evidence or Stop can also interrupt a request. If Canopy cannot verify a sent action, inspect the window before starting another task. The offline fixtures do not establish live compatibility with every macOS version or layout.

### Supported actions

| Request or planner command | Scope |
| --- | --- |
| `move TextEdit to left on display 2` | Displays follow AppKit order, starting at 1. Halves and quadrants use the visible work area. |
| `move TextEdit to frame 40 80 720 500` | Absolute Accessibility points. The requested rectangle must fit a single display. |
| `undo` | Restore verified move, resize or maximize geometry for the same unchanged window. No inverse for minimization or content edits. |
| `press cmd+a`, `press right`, `press shift+left` | Change the selected UTF-16 range without posting global keys or modifying the text. |
| `menu "View" "Show Toolbar"` | Requires a unique enabled item and a readable inverse title. |
| `press ctrl+cmd+s`, `press shift+cmd+n` | Unpaired Drive sessions. Any Command chord is looked up in the app's own menu bar with its exact Shift, Option and Control keys, and gets the same answer as that menu item, including the submenus above it. Known reversible items run. Unknown, sending, deleting, saving, pasting, closing and undo keys ask. App switching, screenshots, lock, Mission Control and Spaces keys are refused. |
| `press option+right`, `press shift+cmd+down` | Arrow keys with Option, Shift or Command run in a TextEdit or Notes text area, where they move only the caret or selection. Elsewhere they ask. |
| `menu "Format" "Font > Bold"` | Unpaired Drive sessions. Names an item inside a submenu, up to four levels, without opening it. Only display and text style submenus can run without a question. |
| `select #4 "Large"`, `drag #7 75` | Known dropdown choices or a size/zoom slider percentage. Element IDs must come from the current observation. |
| `ax_press #8` | Verified view toggles, approved tabs, disclosure triangles and binary appearance settings. |

## P0 test results

Development Mac, 18 December 2026. The timings below are individual runs from request submission to final task result. They exclude boot and setup time.

| Scenario | Result and scope |
| --- | --- |
| Live text planner | GPT-4.1 mini via OpenRouter activated Calculator then TextEdit in 7.923 s. The runner checked both foreground identities. |
| Live vision planner | A randomized synthetic AppKit card showed TextEdit then Calculator. The model read the JPEG and activated the two real apps in order in 14.031 s. No private desktop image was sent. Real ScreenCaptureKit capture remains unqualified. |
| Background input | The first approved native runner inserted English and Hindi into a temporary TextEdit document, checked selection shortcuts, and compared pointer position before and after each action with Calculator frontmost. It did not simulate concurrent human typing. |
| Placement and undo | The earlier helper changed a disposable TextEdit window’s position and size, then verified restoration with an independent AX read. This used the native placement API directly. The socket path and additional displays have automated test coverage. |
| Interactive review | The initial panel exited early. Its replacement passed a standalone display check. The rebuilt helper passed the permission check but could not validate the blank TextEdit target on retry, so the write did not run. A later native retest stopped on the same precondition. Approval, denial, expiry, target changes and replay passed automated tests. |
| Other checks | 121 Python tests and 210 Swift tests passed with all optional flags enabled, including live ixigo navigation, Vision and TextEdit delivery. The new menu, dropdown, disclosure, tab and slider policies have automated tests only. |

Early model runs proposed a missing control, used bundle IDs, repeated an activation or lost foreground focus. These attempts did not establish success. The runner rejects actions outside the test's expected scope. The final successful runs do not establish a completion rate or a lead over Freefall. General drag-and-drop, unrestricted keyboard workflows, real multi-display validation and the full Skydive walkthrough remain open.

## Reproduce the checks

Run the offline protocol check on a Mac with the Swift toolchain and the brain's
Python dependencies. The script requires an explicit mode.

```sh
.venv/bin/python scripts/smoke-live.py --protocol-only
```

The Swift client sends English and Hindi requests to a loopback server in separate
sessions. It checks the signed action against a synthetic field and deliberately
withholds evidence of execution. Each session must report an unverified outcome.
The fixture sends no desktop input and opens no app.

Use Canopy.app for live desktop checks and grant desktop permissions only to
Canopy.app. The separate `--delivery-only` option opens a disposable TextEdit
draft to check file delivery. It does not verify Accessibility input.

### Installed app and local text planner

Use Python 3.11+ to check an existing installation without launching Canopy,
opening a window, requesting permissions or sending an inference request.

```sh
python3 -I -B scripts/installed-model.py preflight
python3 -I -B scripts/installed-model.py preflight --planner ollama:qwen3:8b
```

The script looks in `~/Applications` then `/Applications`. Use `--app` for a
specific trusted installation. The JSON report identifies a custom location
separately. It checks the bundle identity, code signature, headless entry point,
bundled Python, dependencies and brain trial module. Older installations without
that entry point cannot run this trial. Use a build packaged with the staged
brain and relocatable Python runtime as described in [packaging](packaging.md).

Discovery only reads `GET /v1/models` on `127.0.0.1` at ports 11434 (Ollama),
1234 (LM Studio) and 8000 (vLLM). Selecting a planner checks only that route.
A ready result means the static checks passed and a candidate was advertised.
Loopback alone cannot prove where inference happens. Only run with a trusted
server, downloaded weights, cloud features disabled and no forwarding. Replace
the example with the exact model ID served locally.

```sh
python3 -I -B scripts/installed-model.py run --planner ollama:qwen3:8b --confirm-local-only
```

The installed executable enters the trial before SwiftUI starts. Its bundled
planner receives two fresh codes and must reverse their order in one text
command. The parser extracts the text without dispatching any desktop action.
The harness checks the result in its own temporary file and removes the
workspace. A missing or mismatched stream model ID, incomplete turn, wrong
value or timeout blocks the run. Exit 2 means blocked. Exit 0 means ready for
preflight or passed for a run.

A pass covers this one headless text task. Report the executable hash, signing
class, location, planner and elapsed time with the result. An ad-hoc build
cannot establish Developer ID release qualification. The check supplies no
evidence for voice, screen capture, live session routing or native app control.

### Real microphone, window and configured-model check

The production E2E harness is fail-closed and uses the bundled `Canopy.app` with
its ordinary `LiveSessionController`. It never grants permissions or changes
settings, and it accepts only a configured local planner because that is the
only route whose no-cost status can be established without a billing request.
It creates a new TextEdit process containing only a random disposable token,
and refuses to start if Canopy, TextEdit, or a non-empty workspace already
exists.

First build locally and run the non-capturing preflight:

```sh
./scripts/bundle.sh
python3 scripts/production-e2e.py preflight \
  --workspace /tmp/canopy-production-e2e-preflight
```

Preflight requires existing Canopy microphone, Screen Recording,
Accessibility, and Input Monitoring grants, a verified local Whisper route, a
configured local-only planner, and the isolated TextEdit window. It does not
start microphone or screen capture. A full run requires one operator with no
bystanders to speak the printed one-time phrase after Canopy says it is
listening:

```sh
python3 scripts/production-e2e.py run \
  --workspace /tmp/canopy-production-e2e-live
python3 scripts/production-e2e.py check \
  /tmp/canopy-production-e2e-live/evidence.json \
  --config /tmp/canopy-production-e2e-live/config.json
```

The evidence contains no audio, pixels, transcript, prompt, or secret. It
records allowlisted permission/provenance booleans, runtime driver IDs, bundle
and local route IDs,
timestamps, and whether independent production microphone, ScreenCaptureKit,
disposable-token, configured-planner, and model-turn signals were observed.
The checker binds evidence to the adjacent configuration, workspace marker,
run ID, and target bundle. It rejects fixture or unknown drivers,
simulated-input signals, missing permissions or signals, and blocked or
incomplete outcomes. Preflight is explicitly labeled `preflight-no-capture`
and cannot be mistaken for real end-to-end evidence.

The earlier live helper, planner, voice and visual scenarios have been retired.
The results below describe historical runs.

## Development Mac evidence · 17 December 2026

| Check | Outcome |
| --- | --- |
| Local bilingual request | Calculator and TextEdit both became frontmost in order. |
| Scripted planner with native applications | Open, verify, open, verify passed in one task. This used a deterministic planner fixture. |
| Missing evidence | Swift and Python returned unverified for both English and Hindi text actions. |
| Local speech | Synthesized English opened Calculator through Whisper. The base model missed Hindi samples. No microphone was used. |
| TextEdit draft | Disk contents, URL delivery and foreground application passed. On 18 December the approved test app verified English and Hindi insertion by AX readback. The first draft changed after readback and was retained. A second run passed both checks and cleaned up its draft. See the later P0 placement check above. |
| Browser | Live ixigo navigation passed. YouTube exact-title selection and destination verification used local WebKit fixtures. |
| Canopy app | Cursor visibility, preview, success, no-effect and cancellation checks passed. |
| Recovery | Controlled observations covered stale references, replay, ambiguity, human checks and timeout. This earlier check used no live cloud planner. |

[Benchmark plan](benchmark.md) covers the remaining matched-task comparison against Freefall and the Skydive walkthrough.
