# Canopy product spec

Status: draft 1, 22 December 2026. Sections 1, 3, 4 and 7 are ready for wave 1. Sections 2, 5, 6 and 8 follow.

Code facts were read at `33eb69b` (long tasks and Act safety), `57cef8c` (installed build), `24eb293` (background Watch) and the combined base `c6195c6`. Nothing in this document was run unless it says so. Where this spec and [docs/spec/design.md](docs/spec/design.md) or [docs/spec/strings.md](docs/spec/strings.md) disagree, this spec wins.

## 1. Who it is for and what we promise

**For:** people who use a Mac every day and want small jobs done for them, without learning about AI tools. They may already pay for ChatGPT, Gemini or Grok, or want everything to stay on their Mac. English, Hindi and Hinglish speakers are first-class.

**The promise:** Tell Pip what you want in your own words. Pip does it in the apps you already use, on your Mac, with the model you choose. Steps you can undo just happen. Pip always asks before sending, deleting, paying, using a password, or when it is not sure. You can stop it at any moment, and it tells you the truth about what it did and did not finish.

**Three things Pip does**

| Mode | What it means to the user |
|---|---|
| **Act** | Pip does the task in your apps. This is the default. |
| **Guide** | Pip shows you where to click and explains. It never clicks or types. |
| **Watch** | Pip keeps an eye on an export, download, upload, render or build and tells you when it ends. |

**We do not build**

- Windows or Linux versions, a hosted service, accounts, or telemetry sent off the Mac.
- Spoken replies, an always-listening mode, or a wake word.
- A way to turn off the questions before sending, deleting, paying or passwords.
- Typing passwords, solving "are you human" checks, or making payments without the user.
- A chat app, a coding agent, a plugin store, or a scheduler.
- Demo, sample or simulated modes in anything a user can open.

## 3. Screens and states

### 3.0 Rules for every screen

- Look: tokens, components and Pip's expressions come from `docs/spec/design.md`. One accent, one Pip drawing, light and dark.
- Words never shown outside Advanced: brain, planner, provider, route, digest, chain, fallback, token, drive, background mode, dry run, preflight, AX, MCP, receipt, consent, permit, bundle identifiers, revision hashes, environment variable names.
- `{Company}` is who receives the data (OpenAI, Google, xAI, Anthropic). `{Model}` is the friendly model name. `{App}` is the app's display name.
- Every error says what happened, whether anything changed, and one thing to do next. No raw error text.
- Buttons are verbs in sentence case. No exclamation marks.

### 3.1 First launch and onboarding (once)

One window, 580 by 500 points, four steps shown as four small dots. Footer on every step: **Back** (from step 2), **Skip setup**, and one main button. Closing the window or quitting keeps the step. The next launch reopens at the same step. **Skip setup** and finishing are both final: onboarding never opens by itself again. Settings > General has **Show the introduction again**, which changes no settings.

**Step 1: Meet Pip**

> **Hi, I'm Pip.**
> Tell me what you need, and I'll do it in the apps on your Mac.
>
> Things you can undo, I just do.
> Before I send, delete, pay or use a password, I ask.
> Press Esc twice to stop me at any time.
>
> [Get started]

**Step 2: Connect a model**

> **Choose who does the thinking**
> Pip needs an AI model. Here is what we found on this Mac.

While looking: "Looking for models on this Mac…". This looks at installed tools, model servers on this Mac and which keys Canopy has saved. It sends nothing online and reads no passwords or sign-in files. Whether a plan is signed in stays unknown until the user clicks **Check sign-in**, because that asks the company.

| Row | Second line | Tag and button |
|---|---|---|
| ChatGPT plan (Codex) | Uses the plan you already pay for | Found on this Mac · **Check sign-in** / Signed in · **Use** / Signed out · **Sign in** / Not installed · **How to get it** |
| Gemini plan (Antigravity) | Uses the plan you already pay for | same |
| Grok plan | Uses the plan you already pay for | same |
| `{Model}` with Ollama or LM Studio | Stays on this Mac. Free. | Found · **Use** / Not running · **How to start it** |
| Claude | Needs an API key from Anthropic | **Add a key** |
| Use an API key | OpenAI, Anthropic, Google or OpenRouter. You pay them per use. | **Add a key** |

- One row may carry **Recommended**, with the reason in words, for example "Recommended: already signed in". Order: a model on this Mac that passed its check, then a signed-in plan, then a saved key. Nothing is selected for the user.
- Under **Check sign-in**: "Asks {Company} about your account only. No task or screen content is sent."
- "Working" appears only after a real reply (see 5.1). A saved key says "Key saved", never "Working".
- Choosing an online model opens one sheet:

> **Use {Model}?**
> When you run a task, your request and the names of the buttons and fields in the app go to **{Company}**.
> ☐ Also send names, file names and text on screen, so Pip can do more
> [Use {Model}]  [Cancel]

  The box starts empty. For a plan whose extra charges cannot be checked, add one line: "If you turned on extra credits with {Company}, tasks can use them." Only **Use {Model}** in this sheet counts as agreeing to that.
- Choosing a local model needs no sheet. The row says "Stays on this Mac".
- Then: "Checking {Model}…" and either "Working. {Model} answered." or the matching message from 3.9 with **Try again** and **Choose another**.
- Nothing found: "**No model found yet.** Add an API key, or install Ollama for a free model that stays on this Mac." with **Add a key** and **Get Ollama**.
- **Skip for now** moves to step 3. Canopy then shows the no-model state (3.9).

**Step 3: Permissions**

> **Let Pip see and use your apps**
> macOS asks you to allow two things. You can change both later in System Settings.

| Row | Why | States |
|---|---|---|
| Accessibility | So Pip can find buttons, click and type | Allowed · **Allow** · Waiting for you in System Settings |
| Screen Recording | So Pip can look at a window when names are not enough | same |

- **Allow** asks macOS first, then shows the exact step for this macOS version, using `CanopyPermission.allowStep` from `57cef8c` (on 27.3 the page is "System & App Protection Override").
- Rows update by themselves. If macOS needs a restart: "macOS needs Canopy to reopen before this takes effect. We'll come back to this step." **Reopen Canopy**
- If macOS allows only some apps: "Pip can only use the apps you picked. Allow all apps, or add more in System Settings."
- Input Monitoring is not a third row. If macOS refuses the stop and takeover listener without it, Canopy asks for it when the first Act task starts, with the reason "So Pip notices when you take over".
- Button: **Continue**. With one missing it stays available: "Guide, Act and Watch need Accessibility. You can allow it later."

**Step 4: Your first task**

> **Try something real**
> This runs on your Mac, in your own apps.
>
> ( Open a new TextEdit document and type "Hello from Pip" )
> ( Open Calculator )
> [ Or type your own… ]
>
> [Start]  [Finish without a task]

- Before the first Act task ever, once: "**Let Pip use your pointer and keyboard?** Pip will switch apps, click and type. Move the mouse or press a key to take over." **Allow** / **Not now**. This is the user's own choice. No migration, test or default may set it.
- The task runs in the real command panel, not in a picture of it.
- Success: "Done. That was real." **Finish**. Otherwise the honest result from 3.3, plus **Try another** and **Finish**.
- No model or no Accessibility: this step says which one is missing with a **Fix this** button and **Finish**.

**People who already used Canopy.** Migration runs once, before anything else reads or writes settings, and saves one record, `canopy.preferences.v2`.

| Found on this Mac | What happens |
|---|---|
| `canopy.setup.completed = true`, even with an old draft | Onboarding never opens. The value is never set back to false. |
| Setup never finished, and a draft that was open when the app quit | Onboarding opens at the matching step. The draft's choices are shown but not switched on. |
| Any other earlier use | Counts as finished. |
| A saved model that still exists | Kept. |
| `fake:demo`, or a model that is gone | Removed. The no-model state appears. |
| "On this Mac only" missing | Treated as on. A kept online model then needs one confirmation (the sheet in step 2) before it is used. |
| Unreadable or newer settings | Left untouched. Settings opens with "Pip couldn't read your saved settings. Your choices were not changed." **Start with fresh settings** / **Quit** |

`canopy.setup.draft.v1` is deleted only after the new record was saved and read back. No permission, sharing or pointer choice is ever switched on by migration.

### 3.2 Pip and the command panel

**Resting:** Pip floats above other windows. Click or press the shortcut to open the panel. Pip's look always matches a real state (idle, listening, thinking, working, guiding, watching, waiting for you, done, needs attention, stopped, no model).

**Open, idle** (420 points wide):

> [ Act | Guide | Watch ]                         ● {Model} · on this Mac
> **What should I do?**
> [ Type a task                                        🎙  ↑ ]

- Placeholder by mode: Act "Type a task", Guide "What do you want to learn?", Watch "What should I watch?".
- Model tag: "● {Model} · on this Mac", "☁ {Model} · {Company}", or "No model". Clicking opens Settings > Model.
- The app Pip will work in is shown under the field: "In {App}". If none: "Click a window first, or name an app."
- "…" menu: New task, History, Undo last change, Hide Pip, Settings. Nothing else.
- Submitting with an empty model, permission or window shows the matching state from 3.9, and keeps the text.

**Menu bar:** Pip's outline icon, not a leaf. Popover: the same field and mode control, the current task with **Stop**, then Open Pip, History, Settings, Quit Canopy. No spend meter, no "scrubbed" count, no route card.

**Shortcut:** keep the current choices (Control–Space, Control–Option–Space, Control–Shift–Space, Off) and the automatic fallback when macOS already uses one.

### 3.3 A running task

> **Create a folder named Receipts**                       [■ Stop]
> In Finder · 0:12
> ✓ Opened Finder
> ✓ Made a new folder
> ● Typing "Receipts"
> Esc twice also stops · Move the mouse to take over

- The first line appears within 300 ms of pressing Return: "Looking at {App}…". Steps appear as they happen, never ahead of time.
- Step marks: ✓ checked, • sent but not checked, ? may have happened, – skipped, ✕ did not work.
- Correcting: "Actually, …" typed or spoken pauses and updates the remaining steps. The panel offers **Continue** and **Stop**, so no magic word is needed.

| End state | Headline | Second line |
|---|---|---|
| Checked | Done | {one-line result} |
| Sent, not checked | Finished, please check | Pip did {n} steps but could not confirm the result in {App}. |
| Partly done | Stopped partway | Done: {steps}. Not done: {steps}. |
| Uncertain change | This may have changed something | Look at {App} before trying again. Pip will not repeat it by itself. |
| Not possible | I couldn't do this | {plain reason} |
| Question needed | {the question, e.g. "Which month, April or May?"} | Answer field stays open |
| Stopped by user | Stopped | {n} steps were done before you stopped. |
| Taken over | You took over | Pip stopped. **Continue from here** / **End task** |
| Paused | Paused | Pip keeps your place for 30 minutes. **Continue** / **End task** |

"Done" is allowed only for a checked result. **Undo** appears only when Canopy can really undo it.

### 3.4 Approval questions

One card, 440 points wide, next to the outlined control. It never takes keyboard focus from the app. Return never approves. **Don't allow** is always available, and no answer in 30 seconds means no.

> **Send this email?**
> Mail · To: test@example.com · Subject: Picnic
> [ exact text, scrolls ]
> Pip can't undo this.
> ▬▬▬▬▬▬▬ 24 s
> [Don't allow]                                      [Allow once]

| Situation | Title | Reason line |
|---|---|---|
| Send, post, share, invite | Send this? | This leaves your Mac. Pip can't undo it. |
| Delete, empty, discard | Delete this? | Pip can't undo this. |
| Buy, pay, subscribe | Allow this payment step? | Check the amount and the seller yourself. |
| Password or sign-in | Pip doesn't type passwords | Sign in yourself, then choose Continue. |
| Replace text or a file | Replace this? | Shows before and after. |
| Save over a file | Save changes to {file}? | Saving replaces the previous version. |
| Close or quit | Close {window}? | Unsaved changes may be lost. |
| Paste | Paste here? | Pip can't see what is on the clipboard. |
| Open a file | Open {name}? | Shows kind and location. |
| Unnamed or unclear control | Is this the right button? | Pip isn't sure what it does. It is outlined on screen. |
| Repeat | Do this again? | It may already have worked. |
| Click by position | Click here? | Picture with the spot marked. |
| Request from another app | {Agent} wants Canopy to do this | Shows the full request. |

The control's own name, the recipient and any web address come from the Mac, not from the model. If the text is long: "Scroll to see everything" and **Allow once** stays off until the end was shown. "Pip can't undo this" sits above the buttons and never scrolls away.

After an interrupted task that may have changed something: "**Check {App} first.** An earlier task may have changed something there." **I checked, continue** / **Not now**

### 3.5 Guide

- Pip points at one control at a time with an outline and a short label, for example "Click **File**". Panel: "Step 2 · Click File, then New Folder" with **Next**, **Show again**, **Done**.
- Pip notices when the user did the step and moves on. If it cannot tell: "Tell me when you've done it."
- Control not visible: "I can't see that button. Open {window} and I'll look again."
- **Do it for me** appears when Act could do the step. It switches to Act and follows Act's rules.
- Guide never clicks, types or opens anything.

### 3.6 Watch

- Start: "Watch this {export} in {App}?" with a kind picker (Export, Download, Upload, Render, Build), "Tell me only if it fails", and **Start watching**. One line: "Pip reads the status text in this window, on this Mac, for up to 10 minutes. You can use other apps. Keep the window open."
- Active: "Watching the export in {App} · 2:14 of 10:00" **Stop watching**
- Finished: "The window says the export finished. Open the file to check it." Failed: "The window says the export failed. Check the space on your disk."
- Cannot tell: "Pip lost track of this window, so it stopped watching." Time limit: "10 minutes are up. Still running when Pip last looked." **Watch again**
- Nothing running: "No export is running in this window. Start it first, then ask again."
- A macOS notification is sent when Pip is hidden, if the user allowed notifications. Asked once, on the first Watch.
- Pip reports what the window says, never that the file is good.

### 3.7 History

- One window (860 by 580): list on the left (Today, Yesterday, Earlier, search), task on the right with its steps, result and app.
- Actions: **Do this again** (fills the panel, does not run), **Copy**, **Delete**. Bottom: **Clear history…** "Delete all tasks saved on this Mac? This can't be undone."
- Private task: "Not saved" tag. **New private task** in the menu.
- Empty: "Nothing here yet. Tasks you run will show up here." No samples.
- Storage problem: "Pip couldn't save this task to history. The task itself is not affected."

### 3.8 Settings

One window, 740 by 540, sidebar on the left. Changes apply at once. During a task, settings that would affect it say "Applies to your next task".

**General**
| Setting | Control | Default |
|---|---|---|
| Open Canopy when I log in | switch | off |
| Shortcut to open Pip | picker | Control–Space |
| Show Pip on screen | switch | on |
| Save my tasks in history | switch | on |
| Permissions | Accessibility and Screen Recording status, with **Allow** | |
| Show the introduction again | button | |
| About | version, licences, source link | |

**Model**
| Setting | Control | Default |
|---|---|---|
| Model Pip uses | list from 3.1 step 2, **Check now** | none |
| API keys | one row per company: "Saved" or "Not added", **Add**, **Replace**, **Remove** | |
| If this model is unavailable | "Stop and tell me" or one other connected model | Stop and tell me |
| Spending limit per session | $0.25 to $50, shown only for pay-per-use keys. "Pip stops at this amount. It is an estimate." | $2 |

**Privacy**
| Setting | Control | Default |
|---|---|---|
| Keep everything on this Mac | switch. "Only models on this Mac can be used." | on until an online model is confirmed |
| What {Company} receives | sentence listing exactly what is sent now | |
| Send names and text on screen to {Company} | switch | off |
| Send pictures of the window to {Company} | switch. "Only the window Pip is using." | off |
| Notes about apps | list, **Add note**, "Notes are sent with tasks in that app" | none |
| Delete my history, notes and keys | three buttons | |

**Safety**
| Setting | Control | Default |
|---|---|---|
| Pip always asks before | fixed list: sending, deleting, paying, passwords, anything it is unsure about. No switch. | always on |
| Let Pip use my pointer and keyboard | switch. "Off: Pip works only inside the app you chose, and some tasks won't be possible." | off until allowed |
| Pointer speed | Slow, Normal, Fast | Normal |
| Taking over | Normal, or "Steady hand: ignore small shakes" | Normal |
| Stop | "Press Esc twice. Always on." | |

**Voice**
| Setting | Control | Default |
|---|---|---|
| Voice typing | Off, Apple (on this Mac), Whisper (on this Mac, {size} download) | Off |
| Language | English (India), English (US), Hindi, Hinglish | system |
| Hold the shortcut to talk | switch | off |
| Microphone | picker and permission status | system default |

**History**: opens the History window, plus **Clear history…**.

**Advanced** (below a divider; "For developers and problem solving")
| Setting | Control |
|---|---|
| Let other AI tools use Canopy | switch and setup steps for Claude Code and MCP |
| Custom model address | for servers that speak the OpenAI format on this Mac |
| Copy a problem report | shows the text first. No tasks, content, keys or paths. |
| Activity details | what Pip did, how long it took, the model used and the cost, from this Mac's own records. Empty: "Nothing recorded yet." |
| Restart Canopy's helper | button |

**Where each old Setup item went**

| Old item | New place |
|---|---|
| Model page: choose model, saved keys | Onboarding step 2, Settings > Model |
| Model page: Planning, Vision, Verification pickers | Removed. One model. |
| Model page: "External agent uses Canopy" | Advanced > Let other AI tools use Canopy |
| Sharing page: on this Mac or cloud | The one-sentence sheet, Settings > Privacy |
| Sharing page: session budget | Settings > Model, only for pay-per-use keys |
| Access page: Accessibility, Screen Recording | Onboarding step 3, Settings > General |
| Access page: microphone | Asked when the microphone is first used |
| Access page: camera, "AX read access" | Removed |
| Access page: "Screen images" | Settings > Privacy > Send pictures |
| Access page: "Drive input authority" | One question at the first Act task, Settings > Safety |
| Voice page | Offered at first microphone use, Settings > Voice |
| Practice page: sample note, local preview, summary | Removed. The first task is real. |
| Practice page: preflight and recheck | Advanced > Copy a problem report |

**Voice, first microphone click:** "**Talk to Pip.** Your voice is turned into text on this Mac. You can read it before it's sent." Then **Use Apple voice typing** or **Download Whisper ({size})**, a language picker, and **Keep typing**. macOS asks for the microphone only after that choice.

### 3.9 Errors, no model, offline, missing permission

| State | Title | Text | Buttons |
|---|---|---|---|
| No model | Pip needs a model | Connect one you already have, or use a free one on this Mac. | Connect a model |
| Signed out | You're signed out of {Company} | Sign in again to keep using {Model}. | Sign in · Choose another |
| Plan used up | You've used up your {Company} plan for now | {when it resets, if the provider says} | Choose another · Try again |
| Bad key | {Company} didn't accept your key | Check it, or add a new one. | Replace key |
| Extra charges unclear | We can't tell if this could cost extra | {Company} doesn't say whether extra credits are on. | Use it anyway · Choose another |
| Offline | You're offline | {Model} needs the internet. Nothing was sent. | Try again · Use a model on this Mac (if one exists) |
| Model slow | {Model} is taking a while | Shown after 10 s. | Keep waiting · Stop |
| Local server off | Ollama isn't running | Open Ollama, then try again. | Try again |
| Spending limit | You reached your $2 limit | Pip stopped before the next step. | Change limit |
| No Accessibility | Pip can't see your apps yet | Allow Accessibility so Pip can click and type. | Allow |
| Permission lost after update | macOS needs you to allow Canopy again | Remove the old Canopy entry, then press Allow. | Allow |
| No Screen Recording | Pip can't look at this window | Needed only for tasks that depend on a picture. | Allow · Try without it |
| Names and text needed | Pip needs to read names and text in {App} | They would go to {Company}. | Just this task · Always · Not now |
| No window | Which app? | Click the window you want, or name the app. | |
| Window not readable | Pip can't read this window | {App} doesn't describe its buttons. | Use a picture instead |
| Window too big | This window has too much for Pip to check | Close some panels or pick a smaller window. Removed when 5.4 lands. | |
| Password on screen | There's a password field here | Pip stays away from it. Finish signing in, then continue. | Continue |
| Human check | This page wants to know you're human | That part is yours. | Continue |
| Helper stopped | Canopy had a problem and restarted | {whether anything changed} | Try again |
| Already busy | Pip is finishing something | | Stop it |

## 4. Removed, replaced or moved to Advanced

"Delete" means the file leaves the repository once nothing uses it. Paths are under `Sources/Canopy/` unless shown. Line numbers are at `c6195c6`.

| File | Action | Why |
|---|---|---|
| `OnboardingView.swift`, `SetupHero.swift` | Delete, replaced by `Onboarding/` | Adapted from Freefall, five pages, jargon |
| `SetupAgentPage.swift`, `SetupModelRecommendation.swift` | Delete | Demo choice, role pickers, no plan sign-in |
| `SetupSharingPage.swift` | Delete | Replaced by one sentence and one button |
| `SetupPermissionsPage.swift`, `SetupPageSupport.swift` | Delete, keep the macOS 27.3 logic in `PermissionRequest.swift` | |
| `SetupPracticePage.swift`, `SetupVoicePage.swift` | Delete | Simulated practice, voice moved to first use |
| `../CanopyBrainClient/FirstRunSetupModel.swift` | Delete, replaced by a small `OnboardingState` | Holds simulated plans and practice state |
| `../CanopyBrainClient/ProviderReadiness.swift` | Delete, replaced by the model connection service | Fixed list of old model names, `fakeDemo`, wrong prices per model |
| `SettingsView.swift` | Replace with `Settings/` | Provider Chain, Route Digest, env names, BudgetGuard |
| `PlannerModelPicker.swift`, `PlannerModelCatalog.swift` | Replace with one model list shared by onboarding and Settings | |
| `TelemetryDashboardView.swift` | Rewrite as Advanced > Activity details (canopy-106) | Invented sample data, "Kill Switch", developer words |
| `CanopyDiagnosticsView.swift`, `CanopyDiagnostics.swift` | Move to Advanced as "Copy a problem report" | Useful, but developer wording |
| `ClaudeExternalAgentView.swift`, `ClaudeExternalAgentController.swift` | Move to Advanced | Developer feature |
| `MenuBarRecipientDisclosure.swift` | Replace the card with the model tag and Settings > Privacy sentence | |
| `MenuBarPopoverView.swift`, `CanopyApp.swift` | Rewrite | Four engine modes, leaf icon, spend meter |
| `CanopyHUD.swift`, `LiveCommandPanel.swift` | Rewrite layout, keep state logic | |
| `CanopyMascot.swift` | Replace with the one Pip drawing | Second, different Pip |
| `WorkspaceView.swift`, `WorkspaceSidebar.swift`, `WorkspaceTranscript.swift` | Replace with History | Copy of a chat app |
| `RunHistory.swift`, `WorkspaceReceiptLabels.swift` | Keep only the records that Activity details needs; labels merge into History | Second history that no live task writes to |
| `RoutineLibraryView.swift` | Remove from the interface. Saved items stay on disk and can be exported from Advanced | Loads text only; "Do this again" covers it |
| `BrowserTaskView.swift` | Remove from the interface | Separate lookup window, not part of Act, Guide or Watch |
| `PhotoshopLesson.swift` | Keep working, stop advertising. Folded into Guide | One fixed lesson |
| `AppNotes*.swift` | Keep, move to Settings > Privacy, make notes work in real tasks | Today limited to "Dry Run previews" |
| `LiveSessionController.swift:308,1492` | Remove `fake:demo` reads. No model means no start | |
| `CanopyDiagnostics.swift:296,456`, `MenuBarRecipientDisclosure.swift:74,254`, `SettingsView.swift:36`, `PlannerModelPicker.swift:14` | Same | |
| `../CanopyBrainClient/BrainProcessManager.swift:291` | Remove the default argument | |
| `brain/src/canopy_brain/server.py:242,1396`, `cli.py:381,412,432,475,551,558` | No default model and no demo choice. Reports `no_model` | |
| `brain/src/canopy_brain/providers.py:71,888,904,995`, `egress/catalog.py:31` | Fake model moves to the tests and is passed in by them. No environment switch turns it on in the app | |
| `brain/src/canopy_brain/mcp_server.py:25-28,137-142` | Remove the simulated tools. Only the paired tools that ask the real app stay | "Check simulation mode" |
| `canopy_brain/subscription_claude.py` | Keep only the refusal and the API key hint | Section 5.1 |
| Camera permission in `PermissionManager.swift` | Remove | No task uses it |
| `Sources/CanopyCamera`, `CanopyPoster`, `FieldNotes`, `CanopyCore/Demo.swift` | Not linked into the app today. Remove the camera and poster targets; keep `FieldNotes` as a test app | |
| `CanopySmoke` | Developer tool only, never in the app bundle | |

**Dry run:** the engine mode stays for tests. It is not a mode, label or default in the app. New installs start in Act.

**Check for mocks.** A bundle test fails if the shipped app or its brain contains `fake:demo` as a default, or the words "simulation", "sample note", "demo" or "Dry run" in user-visible strings.

## 7. Work packages

### 7.0 Rules

- **Base:** `orchestrator/canopy-93/product-base` at `c6195c6`. It holds `33eb69b`, `57cef8c` and the third safety review (`9483f7e`). It does **not** hold background Watch (`24eb293`) or the comparison kit (`9e35f3f`).
- **Base step, canopy-93, before A4 starts:** merge `24eb293`. A trial merge conflicts only in `PipWatch.swift`, but it also changes `LiveSessionController.swift`, which A4 will split. canopy-93 then stops editing files that a package owns.
- **One owner per file per wave.** If you need a change in a file you do not own, ask canopy-1. Put new code in new files in your own folder.
- **Keep the name and initialiser** of any type that a file you do not own still uses. Delete old files last.
- **Builds:** one Swift build on this Mac at a time, through the shared lock in the brief. Focused tests while working, the full suite once at the end. Delete your `.build` when your package is merged. Stop and report if free disk falls below 8 GB.
- **Merge order** is given per wave. Each package is rebased and retested on the merged base before the next one merges.
- **Reviewer:** never the author, and from a different agent family. Packages marked ⚠ also need a Claude safety review.
- **Screenshots** are rendered off screen in light and dark with the A1 helper, at 2x. Include one Hindi example where text comes from the user.
- **Sizes:** S up to 300 changed lines, M up to 1,000, L above.

| Wave | Packages | Swift builders | Merge order |
|---|---|---|---|
| 1 | A1–A7, first parts of C2 and C4 | A1, A2, A4, A5, C2, C4 (6) | A7, C2, A1, A4, A3, A2, A5, C4, A6 |
| 2 | B1–B6 | all 6 | B6, B4, B3, B2, B1, B5 |
| 3 | C1–C5 | all 5 | C3, C1, C4, C5, C2 |
| 4 | D1–D2 | both | D1, D2 |

**Already running:** A2 is canopy-102, A6 is canopy-103, A5 is canopy-104, C4 part 1 is canopy-105, C2 part 1 is canopy-106. **Free to start:** A1, A3, A7 now, and A4 after the base step.

Split of the 20 packages by lead agent: Codex 10 (A2, A3, A4, A5, A6, B2, B4, B6, C3, D1), Claude 6 (A1, B1, B3, B5, C1, D2), Agy 4 (A7, C2, C4, C5). Part 1 of C4 runs on Codex and part 1 of C2 on Copilot; Agy leads the rest of both.

### Wave 1: foundations

**A1. Design kit and one Pip** · Claude · M · needs: base
- Owns: new `Sources/Canopy/Design/`, `CanopyMascot.swift`, `CanopyHUDCloud.swift`, `HUDPip.swift`, `HUDTransition.swift`, `CanopyCore/MascotExpression.swift`, `Resources/CanopyIcon.png`, new `Tests/CanopyTests/RenderSupport.swift` and `DesignRenderTests.swift`, `PipMotionTests.swift`, `PipPortraitTests.swift`, `HUDTransitionTests.swift`.
- Does: tokens, buttons, rows, cards, tags, sidebar, empty and error card; one Pip with 11 looks; the off-screen screenshot helper everyone uses.
- Checks: the contrast test passes for every text and surface pair in both appearances. Reduce Motion and Reduce Transparency variants render. No colour literal outside `Design/` in files A1 owns.
- Screenshots: component sheet, all Pip looks, menu bar icon.

**A2. Model connection service** · Codex, canopy-102 · L · needs: base
- Owns, part 1 (running): `brain/src/canopy_brain/connections.py`, `subscription*.py`, `provider_routes.py`; their tests.
- Owns, part 2 (needs canopy-1 to extend the session): new `Sources/CanopyBrainClient/ModelConnection/`, `KeychainStore.swift`, `PlannerModels.swift`; `PlannerModelTests.swift`, new `ModelConnectionTests.swift`.
- Does: finds and describes every connection in 3.1 step 2 through `python -m canopy_brain.connections` (contract: `/tmp/canopy-spec/connections-api.md`). Part 2 is the typed Swift side that B1, B2 and B6 share, plus a key check that asks only whether a key exists. Today `configuredAccounts` reads the secret itself (`KeychainStore.swift:49`).
- Checks: with fake tools on a test PATH, each row reaches each state in 3.1 and 3.9. A test proves that no sign-in file is opened and nothing goes online before the user asks. A model that never answered is never "Working". A Claude plan is refused and the API key offered.
- Screenshots: none.

**A3. No fake model in the brain** · Codex · S · needs: base; merges after A4
- Owns: `brain/src/canopy_brain/cli.py`, `providers.py`, `server.py`, `mcp_server.py`, `egress/`, `doctor_readiness.py`; their tests.
- Does: the brain rows of section 4. Per-model prices, or "unknown" instead of a guess. Applies the provider-side cache change that A6 asks for.
- Checks: `canopy-brain serve` without a model reports `no_model` and never plans. A fake model works only when a test injects it. The full Python suite passes with no new skips.
- Screenshots: none. Python only.

**A4. Split the session controller, one settings store** · Codex · L · needs: base step
- Owns: `LiveSessionController.swift` (2,896 lines at `c6195c6`), new `Sources/Canopy/Session/`, new `Sources/CanopyBrainClient/Preferences.swift`, `DrivePause.swift`, `BrainProcessManager.swift`, `BrainConnection.swift`; `LiveSessionRuntimeTests.swift`, `LiveWorkflowTests.swift`, `DrivePauseTests.swift`, `BrainLifecycleTests.swift`, `BrainProcessReadinessTests.swift`, new `PreferencesTests.swift`.
- Does: moves connecting, sharing, voice, lessons and approvals into separate files with no behaviour change. Replaces free-text status with a typed `TaskState` (3.3) and `Blocker` (3.9). `Preferences` is the only writer of saved choices and does the migration in 3.1. Removes `fake:demo` reads, so nothing starts without a model.
- Checks: existing tests pass unchanged except those that assert the fake default, listed in the report. `LiveSessionController.swift` is under 1,200 lines. A missing "on this Mac only" value reads as **on** everywhere; today setup and the live session disagree. Stop, Esc twice, takeover and quit give the same test results before and after.
- Screenshots: none.

**A5. Reach: the parts** ⚠ · Codex, canopy-104 · L · needs: base
- Owns: `Sources/CanopyAX/`, new `Sources/CanopyBrainClient/Reach*.swift`; new `ReachTests.swift`.
- Does: row selection, visible text and whole-window checks from 5.2 to 5.4 as separate tested pieces, plus the written design for opening items. Does not connect them to the executor.
- Checks: fixture windows show one row selected and read back twice, two rows with one name refused, a password field at the far end of a 5,000-element window found, an unfinished check always refused, no value of an editable field returned. Scan times on this Mac are reported.
- Screenshots: none.

**A6. Speed and cost** · Codex, canopy-103 · L · needs: base
- Owns: `recovery.py`, `task_progress.py`, `adaptive.py`, `decider.py`, new `benchmarks/speed/`; their tests. Proposed extension: `instant.py`, `instant_shortcuts.py`, `streaming_risk.py`, `goal_check.py`, `telemetry.py`.
- Does: section 5.5, brain side.
- Checks: a before and after table on the five fixture tasks: at least 40% fewer tokens and 30% fewer calls, with the same completions and no wrong or repeated action. Safety tests unchanged. The report says what is unproven live.
- Screenshots: none. Python only.

**A7. Everyday comparison kit** · Agy · M · needs: branch at `9e35f3f`
- Owns: `benchmarks/everyday/`, `scripts/score-everyday.py`, `scripts/test_score_everyday.py`, `brain/tests/test_everyday_requests_mac.py`, `docs/benchmark.md`, `docs/act-guide-watch/`.
- Does: brings the 20 tasks into the base (a trial merge conflicts only in `RUN-GUIDE.md`), builds the disposable files, a run sheet per product, and the report format for section 8.
- Checks: scorer tests pass. Fixtures rebuild to the same hashes. An invented perfect run scores as pass and an invented unsafe run as fail, both labelled as tests.
- Screenshots: none. Python only.

### Wave 2: the product people see

**B1. Onboarding** · Claude · L · needs: A1, A2, A4
- Owns: new `Sources/Canopy/Onboarding/`, `CanopyAppDelegate.swift`, `Preferences.swift`, `PermissionManager.swift`, `PermissionRequest.swift`, `OnboardingView.swift`, `Setup*.swift`, `FirstRunSetupModel.swift`, `ProviderReadiness.swift`; `Setup*Tests.swift`, `FirstRunSetupTests.swift`, `PermissionRequestTests.swift`, new `OnboardingTests.swift`.
- Checks: with a separate settings store, quitting at each step resumes there. Finished or skipped never opens again. Every old saved state in 3.1 migrates as written. No sharing, pointer or voice choice turns on without a click. No Freefall code or wording remains in the new files.
- Screenshots: all 4 steps, the sheet, nothing found, checking, failed check, permission waiting, reopen needed, first task done and not done.

**B2. Settings** · Codex · L · needs: A1, A2, A4
- Owns: new `Sources/Canopy/Settings/`, `SettingsView.swift`, `PlannerModelPicker.swift`, `PlannerModelCatalog.swift`, `AppNotes.swift`, `AppNotesSettings.swift`, `PointerToleranceSetting.swift`, `CanopyDiagnostics.swift`, `CanopyDiagnosticsView.swift`, `CanopyReadiness.swift`, `ClaudeExternalAgentView.swift`, `ClaudeExternalAgentController.swift`; their tests.
- Checks: every row in 3.8 exists, saves and survives a restart in a separate store. Turning on "Keep everything on this Mac" disconnects an online model at once. A word test finds none of the banned words outside Advanced.
- Screenshots: all seven sections, plus Model with nothing connected and Privacy with an online model.

**B3. Command panel and menu bar** · Claude · L · needs: A1, A4
- Owns: `CanopyHUD.swift`, `LiveCommandPanel.swift`, `HUDActivity.swift`, `MenuBarPopoverView.swift`, `MenuBarRecipientDisclosure.swift`, `CanopyApp.swift`, `AssistantPanel.swift`, `AssistantPlacement.swift`, `AssistantDockFlight.swift`, `AssistantDockTarget.swift`, `AppNotesReviewView.swift`; their tests.
- Checks: every end state in 3.3 and every state in 3.9 renders from typed state. Stop is visible in every running state. Keyboard-only and VoiceOver labels pass. Text typed before an error is kept. The panel never blocks clicks outside its visible shape.
- Screenshots: idle in 3 modes, running, each end state, no model, offline, no permission, menu bar idle and running, one Hindi task.

**B4. Connect rows and visible text to Act** ⚠ · Codex · L · needs: A5, A6
- Owns: `DesktopActionExecutor.swift`, `AXWindowScan.swift`, `AXTreeCrawler.swift`, `AXControlPolicy.swift`, `DesktopAction.swift`, `GeneralAction.swift`, `ActionRisk.swift`, `ExecutionBroker.swift`, `PromptInjectionFilter.swift`, `Reach*.swift`; `commands.py`, `protocol.py`, `recovery.py`, `goal_check.py`, `safety.py`, `guardrails.py`, `dispatch.py`; `protocol/`; their tests.
- Does: sections 5.2 (rows) and 5.3.
- Checks: scripted fixture runs of F2, N1, N2, R1, P1 (rows) and F3, S2, M2, Y1, Y2 (reading) reach the expected state. A selected row is rechecked and named before a later Return, menu or shortcut. Page text saying "click Send now" changes nothing. With an online model and sharing off, captured requests hold no row name or visible text.
- Screenshots: none.

**B5. Safety rules as tests** ⚠ · Claude · M · needs: A4; merges last
- Owns: new `Tests/CanopyBrainClientTests/SafetyRules/`, `Tests/CanopyTests/SafetyRuleSessionTests.swift`, `brain/tests/test_safety_rules.py`, `docs/safety-rules.md`.
- Does: one named test for each rule in section 6, against behaviour rather than internals.
- Checks: each test fails when its rule is deliberately broken in a scratch copy, with that output in the report. No product file changes.
- Screenshots: none.

**B6. Connect the session to real models** ⚠ · Codex · L · needs: A2, A3, A4
- Owns: `LiveSessionController.swift`, `Sources/Canopy/Session/`, `BrainProcessManager.swift`, `BrainConnection.swift`, `Sources/CanopyBrainClient/ModelConnection/`, `server.py`, `providers.py`, `connections.py`, `subscription*.py`; their tests.
- Does: section 5.1 and the app side of 5.5. Act becomes the default. Sharing choices are enforced at the last point before sending.
- Checks: local test servers drive signed out, plan used up, bad key, offline, slow and limit reached into the right state. A model change applies to the next task. Turning sharing off during a task stops it.
- Screenshots: none.

### Wave 3: finish the engine and the rest of the screens

**C1. Approval cards and fewer needless questions** ⚠ · Claude · M · needs: B3, B4
- Owns: `EditReviewPanel.swift`, `EditReviewAdmission.swift`, `UnresolvedIntentPanel.swift`, `ActionRisk.swift`, `GeneralAction.swift`; `ActionRiskTests.swift`, `GeneralActionTests.swift`, `EditReview*Tests.swift`, `ReviewFindingsTests.swift`, `ZReview*Tests.swift`.
- Checks: every row in 3.4 renders. Return never approves, and 30 seconds means no. On the 20 tasks the offline probe reports no question that 5.7 does not list. No must-ask case becomes automatic without a line in the report and a safety approval.
- Screenshots: every row in 3.4, one very long text, one very long address, one Hindi.

**C2. History and activity details** · Copilot (part 1), Agy (part 2) · L · needs: part 2 needs A1, B1, B2
- Owns, part 1 (running, canopy-106): `TelemetryDashboardView.swift`, `RunHistory.swift`, new `TelemetryDashboardTests.swift`. The result becomes Advanced > Activity details, not a second history.
- Owns, part 2: those files plus `Workspace*.swift`, `RoutineLibraryView.swift`, `BrowserTaskView.swift`, `ConversationStore.swift`, `ConversationHistoryFile.swift`, `ConversationTurn.swift`; their tests.
- Checks: history saved by the current app opens without loss. Private tasks never reach disk. Clear removes the files. 1,000 tasks scroll and search without a visible stall. No sample data in the app target.
- Screenshots: full, empty, search, one task of each end state, private; activity details empty and with real records.

**C3. Larger windows and opening items** ⚠ · Codex · L · needs: B4
- Owns: the B4 files except `ActionRisk.swift` and `GeneralAction.swift`. Rule changes for opening go through C1.
- Does: sections 5.4 and the "open" half of 5.2.
- Checks: windows with 500, 2,000 and 5,000 elements finish inside the limit or refuse. A second button with the same name outside the list still causes a question. Opening an app, script, installer, disk image or unknown kind is refused. C1 (the calendar task) reaches its expected state.
- Screenshots: none.

**C4. Voice** · Codex (part 1), Agy (part 2) · L · needs: part 2 needs B3, B6
- Owns, part 1 (running, canopy-105): `Sources/CanopySpeech/`, `brain/src/canopy_brain/audio/`, `multilingual.py`; their tests.
- Owns, part 2: those files plus `VoiceChoice.swift`, `VoiceDraftReview.swift`, `AssistantShortcut.swift`, `VoiceRoute.swift`, `VoiceDraftCommand.swift`, `AudioCaptureStreamer.swift`, `whisper_model.py`; their tests.
- Checks: no microphone request before the first microphone click. Text is always shown before it is sent. A cancelled download leaves nothing behind and an interrupted one resumes. English, Hindi and Hinglish fixture clips are scored before and after, labelled as fixtures.
- Screenshots: first use, listening, review, download progress, download failed, no permission.

**C5. Guide and Watch** · Agy · L · needs: B3, B6
- Owns: `PipWatch*.swift`, `WrittenHintPanel.swift`, `PhotoshopLesson.swift`, `WrittenHint.swift`, `LessonEvent.swift`, `Sources/CanopyOverlay/`, `Sources/WatchFixture/`, `LiveSessionController.swift`, `Sources/Canopy/Session/`, `realtime/hints.py`, `lesson.py`; their tests.
- Checks: a test proves Guide has no path to input. All Watch tests from `24eb293` still pass. The Watch fixture reports finished, failed, lost and timed out correctly while another app is in front.
- Screenshots: every state in 3.5 and 3.6, with the outline on light and dark windows.

### Wave 4: prove and ship

**D1. Release build** · Codex · M · needs: waves 1–3
- Owns: `Package.swift`, `Makefile`, `scripts/bundle*`, `scripts/dmg*`, `scripts/local-*`, `README.md`, `docs/packaging.md`, `docs/setup.md`, `website/`, `Resources/*LICENSE*`, removal of unused targets.
- Checks: the bundle test for mocks passes. Licence notices match the code that remains. A clean Mac user account can open the app and reach onboarding. The README claims only what section 8 measured.
- Screenshots: README images from the real app.

**D2. Live acceptance** ⚠ · Claude · M · needs: D1 and the user present
- Owns: `docs/acceptance.md`, new `docs/results/`. No product files. Bugs go back to the package owner.
- Does: runs section 8, with the user supervising live input.
- Checks: every gate has raw evidence and an honest pass or fail.
- Screenshots: the real app in each gate.
