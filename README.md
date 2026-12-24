# ![Canopy — A desktop assistant for macOS](docs/images/canopy-banner.png)

<p align="center">Ask Pip by voice or text. Get a written answer, follow on-screen guidance, or let Canopy act in a window you choose.</p>

<p align="center">
  <a href="#run-the-offline-demo">Offline demo</a> ·
  <a href="#build-and-open-the-mac-app">Build for Mac</a> ·
  <a href="#features">Features</a> ·
  <a href="#use-canopy">Controls</a> ·
  <a href="#privacy-and-storage">Privacy</a> ·
  <a href="#development">Development</a>
</p>

## Features

- **Preview before acting.** Try a request without sending desktop input. Switch to Guide for help finding a control.
- **Work in the background.** Ask Pip to scroll a supported document while you keep control of the pointer.
- **Review proposed edits.** Inspect the target and text, then approve once or decline.
- **Check the result.** Open Task history to see what Canopy verified and return to the conversation.

[Example requests](#example-requests) · [Models and tools](#models-voice-and-integrations) · [Evidence and limits](#evidence-and-limits)

## Quick start

Build the native app from source on macOS 14+ or try the offline terminal demo without an account, API key or desktop access.

### Run the offline demo

Use Python 3.11 or later. Cloning and fetching dependencies can require network access. The demo itself runs offline once the dependencies are present.

```sh
git clone https://github.com/Meraj-08/canopy.git
cd canopy
python3 -m venv .venv
source .venv/bin/activate
python -m pip install httpx websockets
make demo
```

Look for two preview lines with `route=instant` and `route=planner`. The demo simulates a Calculator shortcut and a scripted guide without using the microphone, capturing the screen or controlling your desktop.

<details>
<summary>Expected terminal output</summary>

The `0ms` prefix is a printed label. Measured timings appear in the table that follows and vary by machine.

```text
[1] 0ms Hindi Instant Path: Preview only: 2 command(s) (route=instant)
[2] Streaming Planner + Overlay: Preview only: 4 command(s) (route=planner)
```

</details>

### Build and open the Mac app

On macOS 14+ with the Swift 6 toolchain, complete the Python setup above, then run from the same checkout:

```sh
./scripts/bundle.sh
open dist/Canopy.app
```

Keep the developer bundle under `dist/` in the checkout so Canopy can find its Python environment and brain. Keep **Start local Canopy Brain automatically** enabled for this setup. The default developer signature can require renewed permissions after a rebuild. For runtime staging, verification, stable local identity or manual upgrades, see [Mac packaging](docs/packaging.md).

In Setup, use **More practice tools and troubleshooting → Preview a request locally → Preview locally** for a simulation. For the regular assistant, click Pip, keep **Preview** selected, type `scroll down` and submit. Use the demo route with microphone and window sharing off for the offline path.

## Pricing

![Canopy costs $0 per month. No Canopy subscription. No mandatory cloud account. Bring your own subscription or model. Run a model locally, use a supported subscription, or connect your own API key. Provider limits and charges may apply.](docs/images/canopy-pricing.png)

## Use Canopy

### Choose how much it can do

Bring the intended app and window forward before opening the panel for an app-specific task. A supported Accessibility (AX) control and the appropriate macOS grants are needed for real actions.

| Mode | Behavior | Try it |
| --- | --- | --- |
| **Preview** (Dry run) | Shows the proposed effect without posting desktop input. A configured planner can still receive context. | Type `scroll down`. The target document should stay unchanged. |
| **Guide** | Points out a supported control or gives written directions for you to follow. | With an accessible scrollable document in front, ask for guidance on scrolling. If the control cannot be located, expect a refusal or written guidance. |
| **Background** | Uses qualified Accessibility actions in the observed app without taking over your pointer. | Type `scroll down` in a disposable document with a supported scrollbar. Check the scroll position changed in that document. |
| **Drive** | Can change focus or use approved input. Enable it in Settings and ensure the input monitor works. Your input can interrupt it. | Try `open Calculator`. Check that Calculator becomes the frontmost app. |

The examples use recognized commands and need no model key. The demo planner cannot authorize desktop actions from generated plans. Free-form planning needs a configured provider. Supported desktop operations include named app launches, window placement, vertical scrolling, qualified text editing and selected presentation controls. Availability depends on what the target exposes. [Action inventory and recorded Mac checks](docs/live-execution.md#supported-actions).

### Move between Pip, the panel and the workspace

| Control | Use |
| --- | --- |
| Click Pip or **Control–Space** | Toggle the command panel. Check **Shortcut** in the leaf menu if macOS reserves the default. |
| **Open Workspace** | Open the larger editor from the panel or Dock menu. The Dock menu also offers **Open Command Panel**. |
| **⌘ Return** in the workspace | Submit the current draft in the selected mode. |
| **Esc** | Collapse the floating editor or cancel an active shortcut recording. |
| **Stop** or **Esc**, **Esc** | Cancel pending work. The global double-Esc requires a working input monitor. |
| **Review** | Open the native review window when a task is waiting. Inspect the proposed change and target before choosing **Approve once**, **Run once**, or **Decline**, as offered. |
| **Request Undo** | Request restoration for eligible verified window geometry changes. Content edits and app launches do not have a general undo. |

Choose **New Chat** or **Search conversations** in the sidebar. Type into **Send a message**. The mode menu travels with the draft, so check it before submitting. **Saved prompts…** loads reusable text for review. A history follow-up also returns to the draft for review.

**Task history** links work back to the conversation. A **Verified** step has evidence for the observed effect. **Preview complete** describes a preview. **Uncertain** means check the app before retrying. On reopening history, a previously running task is marked **Interrupted**. Stop cancels pending work and cannot recall input that already took effect. Handle sending, deletion and payment yourself.

<details>
<summary>See Task history</summary>

<p align="center">
  <img src="website/assets/tour/history-light.png" width="680" alt="Task history showing three requests from a conversation, each with a completion label, Dry run mode, and an Open conversation link.">
</p>
<p align="center"><em>Open the original conversation to read the request and inspect its outcome.</em></p>

</details>

### Try a bounded browser lookup

In the workspace, open **Add tools → Browser lookup…**. Enter search terms and the exact YouTube title. **Search YouTube** sends the terms to YouTube in an embedded, nonpersistent WebKit view. A single matching visible title yields a source and destination for review. Choose **Open reviewed result** to make a separate navigation and verify both the video ID and title. **Stop** or close the sheet to discard its state. Canopy refuses ambiguous or stale results and does not retry an uncertain open automatically. The exact-title and destination checks have offline fixture coverage. [Browser behavior and live qualification limits](docs/browser-qualification.md).

## Privacy and storage

Check **Diagnostics…** from the workspace or leaf menu, or **Settings → Diagnostics & data recipients…**. It reports known grants, route and sharing state. **Copy support report** copies allowlisted diagnostic fields without goals, replies, Accessibility content, private paths, credentials or media.

| Data or permission | When it is used | Where it can go |
| --- | --- | --- |
| Goal and Accessibility labels | Typed or transcribed requests, plus eligible target context. Accessibility grants Canopy inspection and supported control operations. | Local brain, then the selected planner when needed. Hosted routes can receive the goal and the names of buttons and fields. Other names and text on screen need **Share Window** and that company’s saved choice, which is off by default. |
| Window pixels | Enable **Share Window** and grant Screen Recording. Canopy attempts to capture one eligible matching window. | Local brain and the selected image-capable model, only if you also turned on pictures for its company. A backup model never gets them. Capture can be held when identity, geometry or secure focus is uncertain. Keep sharing off around secrets visible only as pixels. |
| Microphone audio | Explicit reviewed recording or separate **Voice (Mic)** opt-in. Apple recognition can also require Speech Recognition permission. | Configured speech-to-text (STT) backend. Local Whisper keeps transcription local. Explicit cloud STT can receive detected audio before wake-word filtering on the live path. |
| Input Monitoring | Global emergency stop and Drive takeover monitoring. | Local input and stop handling. Drive also requires its own opt-in. |
| Selected app notes | You choose notes for a single Dry Run after reviewing the target context. | The planner and any authorized cloud fallback. |
| Browser search or external-agent handoff | Explicit **Search YouTube** or a reviewed handoff. | The selected site or external agent. They have separate network and billing boundaries. |

Grant permissions to **Canopy.app** itself in macOS Privacy & Security. Terminal grants apply to Terminal. **Local-only privacy mode** blocks hosted planning fallback and remote STT on the Canopy planner path. **Preview** controls desktop input. **Private mode** controls conversation persistence. Check both storage and route settings before sharing sensitive material. [Recipient disclosure](docs/recipient-disclosure.md) · [Window capture](docs/mac-window-capture.md).

<details>
<summary>Conversation retention, saved receipts and app notes</summary>

- **Conversations** stay in `~/Library/Application Support/Canopy/Conversations/history.json` with restricted permissions. The store retains up to 30 conversations with entries, 100 entries across conversations and 24 steps per entry. Goals, written replies, task status and step summaries may appear there. **Clear saved conversations…** removes that local history. **Private mode** uses memory for the current chat and discards it when you leave. Planner and transcription settings still apply.
- **Saved receipts…** opens the separate timing and unresolved-effect archive. It has its own export and clear controls. Clearing a local store cannot recall material already sent to a provider.
- **Settings → App Notes → Manage notes for one app** keeps up to five notes for one eligible app in Keychain. Enable **Allow selection in Dry Run previews**, focus the intended app, then use **Review app notes…** in the panel. Choose the notes and **Send preview with selected notes**. Notes are unavailable in private mode. Canopy keeps the goal in ordinary history and shows the note-assisted reply without saving that reply. Use **Clear App Notes…** to delete the notes.

</details>

## Models, voice and integrations

### Choose a planner route

Open **Planner model…** in the workspace or open Settings. Model availability varies with the account, adapter and installed runtime. Start with one known route, review the recipients, then add fallbacks only if you need them.

| Route | Setup and boundaries |
| --- | --- |
| **Demo** | `fake:demo` runs scripted planning locally. Use it for your first preview. |
| **Local model** | Ollama, LM Studio and vLLM adapters use loopback endpoints. Serve a downloaded model locally and check the model can return the required plan format. A loopback URL alone does not establish that the server runs inference locally. |
| **Hosted API** | OpenAI, Anthropic, Gemini and OpenRouter have direct planner adapters. OpenRouter can also send data downstream to the selected model host. Save keys via Settings or configure the brain environment. App-saved provider keys go to Keychain. The route catalog also defines DeepSeek API metadata. Treat catalog entries as candidates until readiness and inference are established. |
| **Subscription-backed planner** | Source adapters include Codex App Server, Antigravity ACP, Grok ACP and Claude Code. Each depends on the installed CLI, official sign-in and available route evidence. A signed-in CLI does not establish included usage, model access or a working planner. Claude Code’s external-agent session is a separate setup. |

Use **Advanced route configuration → Provider Chain** to inspect or configure a comma-separated `vendor:model` chain. Cloud recipients and paid fallback require the appropriate approval. Canopy will not change providers after a stream has returned text. The session spend cap uses cost estimates and can keep a reservation when final usage is unknown. It covers Canopy’s planner path and opted-in decision calls. External-agent billing remains separate. [Planner configuration](docs/setup.md#configure-a-planner-chain) · [Route definitions](brain/src/canopy_brain/provider_routes.py) · [Optional typed decisions](docs/typed-decisions.md).

### Speak and review

- **Voice input → Record → Review transcript** gives you an editable draft. Try “Canopy, scroll down”. Check the recognized text before submitting. Replies and recognition feedback are written.
- **Hold to talk and review** is opt-in under **Shortcut**. Hold the active shortcut until **Listening**, speak, then release Space while still holding the modifiers. Check the draft and submit it yourself. Keep tapping the shortcut for the ordinary toggle. [Hold-to-talk controls](docs/hold-to-talk.md).
- **Voice (Mic)** is a separate live session control. A recognized command can enter the active mode. A standalone “Stop” can cancel after recognition. Use **Stop** or double-Esc if the microphone or recognizer is unreliable. Continuous dictation requires additional opt-in and an eligible editor.
- Apple Speech and local Whisper are supported for reviewed input, subject to the selected route and installed resources. Explicit cloud transcription is a different configuration. Validate real microphone behavior for your device and language. [Voice qualification](docs/voice-qualification.md) · [Local model setup](docs/whisper-model.md) · [Live STT settings](brain/src/canopy_brain/audio/README.md).

### Connect another agent

**Local stdio MCP** lets Claude Code, Codex or Cursor submit supported desktop requests without giving the host direct control of the desktop. Start the stdio server from the active environment:

```sh
PYTHONPATH=brain/src python -m canopy_brain.cli mcp
```

Pair the host before using the tools. A paired host supplies `text` and a stable `request_id` to `canopy_run_task`. Canopy asks you to review the request in the app. The host can check or cancel its own task with `canopy_task_status` or `canopy_stop` using the returned ID. A retry with the same text and ID recovers the same task in the current session. After a restart, inspect unresolved effects before submitting again. [Pairing, revocation and standalone Claude Code setup](docs/setup.md#pair-an-agent-over-mcp).

`canopy_observe` takes a `task_id` and a `view`. Use `task` for the current task’s steps and results, or `window` for a text description of the one window you shared. Observation requires separate permission for that agent. Until Canopy adds that permission control in the app, both views return `not_allowed` for paired agents. Only you can approve an action or answer Pip’s questions.

**Claude Code…** also opens an optional Agent Client Protocol (ACP) session from the workspace. Canopy launches your installed CLI and adapter after you opt in. Choose a trusted workspace and review the handoff before sharing a goal, target and action evidence. **Cancel Turn** stops a response. **Stop Session** ends the bridge and its scoped pairing. [External-agent setup and permissions](docs/setup.md#run-claude-code-as-an-external-agent).

## Example requests

### Scrolling a document

In **Background** mode, `scroll down` skips the planner. Canopy checks that the same scrollbar moved down before marking the step **Verified**. [Try this example](#follow-one-request-from-intent-to-result).

![How Canopy works. Pip matches “scroll down” to a local shortcut. The Mac checks the mode, risk and target window before allowing one scroll.](docs/images/canopy-scroll.png)

### Editing a note

Ask Pip to **“Add the rain plan below the meeting point.”** When a supported edit needs approval, choose **Review** to inspect the change. Canopy rechecks the editor after approval. Switching windows while review is pending invalidates the request.

![A planner proposes adding a rain plan to Weekend notes. Canopy pauses for review and leaves the note unchanged.](docs/images/canopy-edit.png)

To cancel pending work, choose **Stop** or press **Esc twice** with the input monitor enabled. Stopping cannot undo an action that already took effect.

<p align="center">
  <img src="website/assets/tour/panel-review-waiting-dark.png" width="640" alt="Pip above the command panel, which is waiting for approval to add a rain plan to a document. Review and Stop are available.">
</p>
<p align="center"><em>The live command panel pauses a proposed edit so you can review it or stop.</em></p>

## Evidence and limits

### Follow one request from intent to result

In a disposable, scrollable document, choose **Background**, enter exactly `scroll down`, and submit with **Run goal**. Keep the demo planner selected and media off. Grant Accessibility to Canopy and start with the scrollbar above its lower limit. Expect the same document to scroll and the task to record a verified step once Canopy observes the changed scroll position. Run the same text in **Preview** first if you want to see the plan without changing the document.

| Stage | What happens |
| --- | --- |
| **Intent** | Pip submits the typed goal with the selected mode and bound app window. The brain recognizes a built-in scroll command and can skip a hosted model. |
| **Authority** | Canopy checks the current target and mode. The native executor uses a single-use permit for the eligible scrollbar operation. |
| **Observed result** | The executor reads the control again and returns evidence tied to that command. A position that did not change cannot prove that the document scrolled. |
| **Changed window or Stop** | If the target changes before dispatch or you stop before input, Canopy invalidates pending work. If input already landed, inspect the document for the effect. A lost acknowledgement or an uncertain effect does not trigger a repeat. |

For the [note edit](#editing-a-note), Canopy rechecks the process, window, editor, selection and original text before writing. The screenshot shows the review pause. The [recorded interactive TextEdit retest](docs/live-execution.md#p0-test-results) stopped before the write because it could not revalidate its blank target.

### Where planning and execution happen

```mermaid
flowchart LR
    A["Pip, workspace or paired MCP"] --> B["Local brain: recognize or plan"]
    B -. "Approved context" .-> C["Optional model"]
    C --> B
    B --> D["Mac: mode, permit and review"]
    D --> E["One supported app action"]
    E --> F["Fresh readback or stop"]
    F --> A
    F -. "Verified evidence for next step" .-> B
```

The local brain recognizes shortcuts or consults an approved planner. The Mac owns the target, authorization and execution. It returns fresh evidence to the task and the UI, or stops the run when that evidence is missing.

[Architecture](docs/architecture.md) · [Protocol](protocol/canopy-protocol.v2.json) · [Execution and readback](docs/live-execution.md#what-counts-as-success) · [Website source and product tour](website/).

### How Canopy reduces waiting

| Path | What Canopy does |
| --- | --- |
| **Keep the latest authorized window frame** | With **Share Window** enabled, a single-window ScreenCaptureKit stream (`SCStream`) keeps only the newest eligible JPEG in memory and suppresses unchanged samples. A warm hit avoids a fresh screenshot. An empty, expired or unavailable cache can fall back to a freshly reviewed screenshot of the same window. The stream makes no provider calls. Canopy sends only a frame selected for an authorized observation, after rechecking the window, secure state and fresh Accessibility context. Unsafe or stale frames are withheld. [Window capture and qualification](docs/mac-window-capture.md#what-reaches-the-planner) |
| **Use the first complete planner line** | Eligible streaming routes can present the first complete line for authorization while the provider is still generating. A disconnect cannot complete a partial line. Batch routes validate the response before considering its first command. Either path must verify the effect with fresh evidence tied to the command ID before planning another step. Approved failover is limited to eligible failures before any planner text arrives. A failed stream with a text prefix or ambiguous response failure stops without replay. [Streaming and batch behavior](docs/live-execution.md#live-planner-timing-and-privacy) |
| **Overlap the local risk check with generation** | The risk check runs while the stream is open. Canopy may inspect one extra line locally and discard it. That speculative line gets no provider call, permit or dispatch authority. The first eligible action still needs its own safety decision, native permit and any required review. [Local risk and speculation](docs/live-execution.md#live-planner-timing-and-privacy) |
| **Use local rules by default** | `--decider local` uses in-process rules. Explicit launch-time opt-ins can add structured action-risk checks through local vLLM or OpenAI Decisions. Local rules run first. An eligible action can share its verb and element label, with command arguments kept local. OpenAI also requires paid consent and uses the session budget. A separate `serve --decider-allow-plan-age` enables an elapsed-time veto. It sees only planning milliseconds and can stop an action. It cannot grant authority or measure frame drift. [Decision settings, inputs and cost](docs/typed-decisions.md) |

**Repeat a verified scroll without another planner call.** In the disposable document used above, submit `scroll down a bit` and wait for the verified result. Within 15 seconds, keep the same session, mode and window, then submit `again` to repeat the last scroll amount. Submit `a little more` within 15 seconds of that verified repeat to request half the last amount in the same direction. Allow enough room for each scroll. If the receipt is missing, expired or from another scope, Canopy responds in writing without sending input.

Reproduce the repeat logic offline with the authenticated in-memory fixture:

```sh
PYTHONPATH=brain/src python -m unittest discover -s brain/tests -p 'test_incremental_execution.py' -k TestVerifiedFollowup
```

The fixture verifies equal then half-sized scroll requests and no input on a scope change or without qualifying readback. It does not control a live Mac. [Verified repeat tests](brain/tests/test_incremental_execution.py).

### Reproduce the offline evidence

```sh
PYTHONPATH=brain/src python scripts/latency-replay.py bench --rounds 2
PYTHONPATH=brain/src python scripts/latency-replay.py replay brain/tests/fixtures/latency/valid_run.jsonl
python scripts/run-qualification.py --sample-schema
```

The first command exercises scripted Dry Run paths and prints sample counts, missing milestones and monotonic latency summaries. Native commit and acknowledged input have no samples in that offline run. The second reads recorded **fixture** values and exercises replay. Neither measures real app response, speech latency or a hosted model. For qualification, keep fixture and human-app trials separate and record verified outcomes and wrong-target effects before comparing time or cost. See [measurement instructions](docs/connected-canopy.md#measure-a-qualification-run) and [replay methodology](docs/benchmark.md#latency-replay-and-boundary-telemetry-six-clocks-comparison).

| Recorded evidence | What it establishes |
| --- | --- |
| **Development Mac, 18 December 2026** | One GPT-4.1 mini via OpenRouter text run activated Calculator and TextEdit in sequence in **7.923 s**, with both foreground identities checked. A separate **14.031 s** run used a synthetic image and activated the apps in reverse order. These are individual request-to-result timings, excluding startup. |
| **Native edit and placement checks** | Earlier TextEdit insertion and window restoration checks used native readback. A later interactive review run stopped before writing because it could not revalidate the blank target. Automated policy and review tests do not close that Mac acceptance gap. |
| **Web and speech fixtures** | Offline WebKit fixtures check exact-title selection and safe refusal cases. Synthetic audio and transcript fixtures check recognition routing and cancellation. Live site compatibility, real microphone accuracy and end-to-end stop latency need separate checks. |

[Recorded Mac results and reproduction steps](docs/live-execution.md#p0-test-results) · [Browser qualification](docs/browser-qualification.md) · [Human voice checks](docs/voice-qualification.md#human-mac-sign-off).

### Compare desktop assistants

This table describes documented features. It provides no parity, speed or safety ranking. “Unverified” means the cited sources did not establish an account-free demo.

| Product | Desktop scope | Interaction | Account-free demo |
| --- | --- | --- | --- |
| **Canopy** | macOS 14+ source build. Windows and Linux preview clients have separate readiness and fixture checks. | Written replies, voice and text input, Preview, Guide, Background and Drive. | Scripted terminal demo and local Setup preview. |
| [Freefall v0.3.0](https://github.com/walidboulanouar/freefall/releases/tag/v0.3.0) | Apple-silicon Mac package, Windows and Linux preview packages. | Four modes, spoken replies and opt-in Live voice preview. | Scripted offline demo. [Freefall README](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/README.md) |
| [OpenAI Skydive](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows) | ChatGPT desktop on macOS 26+ and Windows, subject to plan and region. | Typed or spoken requests, on-screen guidance and permissioned actions. | Unverified. |
| [HeyClicky](https://www.heyclicky.com/for-mac) | macOS 14.2+ and Windows 10+. | Desktop guidance and dictation. See the vendor for current features and access. | Unverified. |

Canopy does not implement unrestricted desktop control, arbitrary coordinate clicks on the native planner path, or arbitrary browser and app integrations. Windows and Linux preview clients do not currently connect to the brain or stream frames. Bundled runtime staging is available, with clean-Mac install and upgrade still needing qualification. Updates are manual. [Preview client scope](docs/frame-recipients.md) · [Packaging and upgrade gates](docs/packaging.md).

## Development

[Find reusable code, focused tests and upstream license checks](docs/developer-guide.md).

With the project environment active, run the suites you need from the repository root. Swift tests require macOS and the Swift 6 toolchain. Rust client tests require Cargo.

```sh
make test-brain
make test-swift
make test-clients
```

For a focused Mac dispatch test with an authenticated loopback brain and a windowless scrollbar fixture:

```sh
CANOPY_TEST_BRAIN_PYTHON="$PWD/.venv/bin/python3" swift test --jobs 1 --filter AssistantDispatchTests
```

| Location | What to look for |
| --- | --- |
| [Sources/Canopy](Sources/Canopy) | Pip, command panel, workspace, setup and diagnostics |
| [CanopyBrainClient](Sources/CanopyBrainClient), [CanopyAX](Sources/CanopyAX) | Native transport, target observations, permits, input and capture |
| [CanopySpeech](Sources/CanopySpeech), [CanopyBrowser](Sources/CanopyBrowser) | Reviewed speech and bounded embedded browser workflows |
| [CanopyDesktop](Sources/CanopyDesktop), [CanopyEngine](Sources/CanopyEngine), [CanopySmoke](Sources/CanopySmoke) | Structured workflows, evidence, receipts and opt-in smoke paths |
| [brain](brain), [protocol](protocol) | Provider routing, commands, policy, speech, MCP and wire contract |
| [Tests](Tests), [brain/tests](brain/tests), [clients](clients) | Swift and Python fixtures, Rust preview clients and backend tests |
| [scripts](scripts), [docs](docs), [website](website) | Developer and packaging tools, runbooks and product tour |

### Troubleshooting

| Symptom | Check |
| --- | --- |
| Pip does not open | Click it or choose **Open Command Panel** from the Dock menu. Check **Shortcut** in the leaf menu for conflicts or a disabled binding. |
| No target or no effect | Focus the intended non-Canopy window, check the mode and grant Accessibility to Canopy itself. Try a known supported control. Preview leaves the target unchanged. |
| A run stops after permission changes | Confirm access for the current app build. A new development signature can require renewed grants. Inspect the target for partial effects before retrying. |
| The brain does not start | Confirm Python 3.11+, the checkout’s `.venv`, the development bundle under `dist/` and brain auto-start. Use the combined doctor below. |
| Model or microphone unavailable | Check **Diagnostics…** for the active route and permissions. Verify the account or local model on its own terms. Use typed offline preview to check Canopy without either. |
| An external host reports only simulation | Check native MCP pairing and the host’s actual tool list. A healthy socket does not establish that the host loaded the tools. |
| Browser result is ambiguous or blocked | Inspect the title and search terms. Canopy will not pick between equal matches or bypass a site challenge. |

```sh
python scripts/canopy-doctor.py
```

The doctor reads the app’s allowlisted readiness snapshot separately from terminal checks. It can report a missing or stale snapshot when Canopy is closed. [Readiness details](docs/app-readiness.md) · [Full setup and troubleshooting](docs/setup.md).

[Unreleased changes](docs/release-notes/draft.md) · [Freefall attribution notice](Resources/Freefall-LICENSE.txt)
