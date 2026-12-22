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

The risk check runs while the provider continues streaming. Canopy may check one extra line locally, then discards it. Only the first command can reach the safety gate and a single-use permit. Canopy needs a fresh observation tagged with the dispatched command ID before planning another step. This also applies to batch planners and clients without task lifecycle events. A malformed stream after dispatch stops further planning, even if the first action took effect.

A failed stream cannot switch providers after any text arrives. Stop cancels pending reads and checks. An interrupted request can leave its reservation against the session cap when final usage is unknown. Deliberately closing a stream after a prefix can charge the full output allowance against that cap. [Typed decisions](typed-decisions.md) are optional and share the session budget. A separate `serve --decider-allow-plan-age` opt-in allows a yes/no staleness veto using only elapsed planner milliseconds. Speculative lines never trigger a model request.

After a verified vertical scroll, “again” and “a little more” can repeat or halve that scroll for 15 seconds in the same session, mode and window scope. Without a matching receipt Canopy replies in writing and sends no input.

## What counts as success

1. The client and brain authenticate using a per-launch owner token. Only one task runs per connection. A second request receives a busy error.
2. The Mac sends the observed bundle and accessibility references. The planner receives sanitized labels without field values. The server drops speculative commands after the next step and requests a new observation through the client's post-action refresh.
3. The native executor checks the application, session, command ID, action arguments, expiry and single-use permit. Supported actions include named launches, placement, accessible text updates, vertical scrolling, focus and allowlisted presentation controls, slider changes, and text navigation shortcuts. Sessions with general actions add the steps described in [Which steps ask first](#which-steps-ask-first).
4. The client returns `action.result` with the same session and command ID. A positive acknowledgement needs both `verified` and evidence. A detached client, preview, denial, unsupported action or unverified mutation cannot establish success.
5. The planner can reassess at most two stale reference failures explicitly rejected before input. A timeout, ambiguous effect or unexpected application switch ends the attempt. The general planner has a ten-turn, 90-second limit and a 12-second action timeout.

The macOS app negotiates `task.started` and tags each updated Accessibility snapshot with the pending command ID. A mismatched success cannot count as a verified action. Changing modes invalidates the active session. Background actions stay on the observed bundle. With Live enabled, the client requests one matching window by process, bundle and bounds. It skips ambiguous or sensitive captures. A fresh Accessibility update discards the old image. Accessibility checks cannot identify secrets visible only as pixels. Keep Live off around sensitive material.

For explicit app-switch sequences, Canopy checks the requested order before dispatch and compares the observed bundle IDs after each activation. For other goals, a separate model request assesses the verified receipts. Only a single `complete` verdict is accepted. The reviewer cannot issue actions. The same provider can handle both calls, so this verdict can still be wrong.

## Which steps ask first

The Mac app and the brain agree on general actions with the `act.general.v1` capability. The Mac app classifies every general step just before input. The brain can raise a step to a question. Nothing from the brain, the model or the page can lower the result.

| Result | Examples |
| --- | --- |
| Runs | A short list of exact names, such as Back, Zoom In and Show Sidebar. Tabs and disclosure triangles that the Mac can prove are native. Plain links to another page of the same site. Reversible text in a named, ordinary field. Shortcuts such as copy and undo. |
| Asks | Everything else, whatever role a control claims. That includes anything that may send, delete, pay, sign in, share or change permissions, in English, Hindi or Hinglish. Checkboxes, menus and tabs inside a web page. Links to another site or with instructions in the address. Codes and other credentials. Text in editors that may show it to others as you type, such as Notes, Slack and Google Docs. Return where it may submit. Every pixel click. |
| Refused | Password and other secure fields, human-verification challenges, system-wide shortcuts, windows that could not be read completely, and targets that changed since they were observed. |

Buttons in a web page run only with an exact name such as "Load more", outside a dialog, and with no form or input control found nearby. If that cannot be read, Canopy asks. **A page can still lie about a name.** If a page makes a plain "Read more" button send something, Canopy cannot tell and may press it.

The same input on the same control repeats without a question only if something changed right after it and no other input came in between. Otherwise Canopy asks and says it may already have been sent. Typed text never repeats without a question.

A question covers one step on one target. For a link it shows the address. Canopy checks the app, window, target and address again after approval. Decline, expiry, Stop, double Esc or taking over sends no input.

Many presses have no known end state. When the app accepted the input and the window changed, the receipt says **Sent, not verified** and the planner continues from a fresh observation. If the app never confirmed the input, only proof of its own effect counts, not a change elsewhere. If a question was asked and no change was seen, or the input was never confirmed, the effect is uncertain and the task ends. Canopy does not repeat it. A task with an unproven step is never reported as plainly completed.

Shortcuts, pop-up choices and pixel clicks need Drive. A pixel click also needs a current shared window image, a point that is not a listed control, and unchanged pixels. The question shows the image with the point marked.

When several controls in an app share a label, Canopy tells them apart by role or by the row or section that holds each one. Position alone is never enough. If they cannot be told apart, or they are in a web page, Canopy always asks. The question says which one is meant, such as number 2 of 5, and outlines it on screen. It looks at the whole group again right before the press and refuses if the number, order, place or surroundings changed. The row or section name is page text and never lowers a risk.

A word such as "password" on a link or button makes that control ask, and the window stays usable. This applies only if the control cannot take the keyboard focus or a value. Otherwise the window is blocked, which may include links in some browsers. No image of that window is shared. If Share Window is on, the session stops, as before. A secure field, a field with a credential hint, or such a word on a heading, group or window title still blocks the whole window. So does "private" or "incognito" on a browser control.

Current limits: scrolling needs one writable vertical scrollbar, controls that share a label can be pressed but not typed into, menu items that open submenus are refused, and a window showing a secure field is blocked. These paths are tested with fixtures, not in real third-party apps.

Sessions without general actions keep the older policy: each text change pauses for one review, approval expires after 30 seconds, and payments, sends and deletions are left to you.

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

Selection and slider changes use one Accessibility write with no held mouse button. File dragging and arbitrary pointer paths remain unsupported. Changed pixels, including a blinking caret, may invalidate a preview. A covered target, unavailable OCR, ambiguous evidence or Stop can also interrupt a request. If Canopy cannot verify a sent action, inspect the window before starting another task. The offline fixtures do not establish live compatibility with every macOS version or layout.

### Supported actions

| Request or planner command | Scope |
| --- | --- |
| `move TextEdit to left on display 2` | Displays follow AppKit order, starting at 1. Halves and quadrants use the visible work area. |
| `move TextEdit to frame 40 80 720 500` | Absolute Accessibility points. The requested rectangle must fit a single display. |
| `undo` | Restore verified move, resize or maximize geometry for the same unchanged window. No inverse for minimization or content edits. |
| `press cmd+a`, `press right`, `press shift+left` | Change the selected UTF-16 range without posting global keys or modifying the text. |
| `menu "View" "Show Toolbar"` | Requires a unique enabled item and a readable inverse title. |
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

Run from the repository root. The live scenarios change the foreground application. The protocol-only scenario requires no desktop input.

```sh
.venv/bin/python -m unittest discover -s brain/tests
CANOPY_WEB_SMOKE=1 CANOPY_DOCUMENT_TEST=1 CANOPY_VISION_TEST=1 ./scripts/test.sh
.venv/bin/python scripts/smoke-live.py --protocol-only
.venv/bin/python scripts/smoke-live.py --local-loop
.venv/bin/python scripts/smoke-live.py --loop
.venv/bin/python scripts/smoke-live.py --delivery-only
.venv/bin/python scripts/smoke-live.py --voice-only en
```

Live model tests use the configured provider key and can incur charges. The visual scenario also requires the local Whisper runtime to start a Live session. It sends no microphone audio.

```sh
.venv/bin/python scripts/smoke-live.py --model openrouter:openai/gpt-4.1-mini
.venv/bin/python scripts/smoke-live.py --visual-model openrouter:openai/gpt-4.1-mini
./scripts/build-smoke.sh
# Approve dist/CanopyLiveSmoke.app in macOS Accessibility after building.
.venv/bin/python scripts/smoke-live.py --native-app
.venv/bin/python scripts/smoke-live.py --review-app
```

The ad-hoc helper signature can change on rebuild. If macOS still associates the enabled row with the old build, remove that helper row and add the new app again. The review test only proposes inserting the literal words “send email” in a disposable file. It waits for two matching observations of the focused blank editor with an empty selection, then checks task start and command-specific readback. Only the initial observation is retried.

The speech scenario requires macOS speech synthesis, FFmpeg and a local Whisper binary and multilingual model. Without flags the smoke script tests English and Hindi insertion into a disposable TextEdit document. It checks Accessibility, process, document URL and actual text before proceeding. A blocked check counts as a failure.

When the test executable is packaged as `dist/CanopyLiveSmoke.app` and enabled in macOS Accessibility, run `.venv/bin/python scripts/smoke-live.py --textedit-app`. This launches the approved bundle through Launch Services. Keep the disposable document untouched during the test. If it changes unexpectedly, the runner leaves it available for inspection.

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
