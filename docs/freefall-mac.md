# Freefall macOS review

Reviewed [Freefall at 9f629e4](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91/app) on December 16, 2026. This is a source review. No Freefall tests or binaries were run.

## Coverage

A script enumerated every tracked Swift file under `app/`, read its entire text and counted lines and declarations. It searched for Accessibility, Core Graphics window metadata, ScreenCaptureKit, event injection and actor annotations. Focused manual reading followed those references through the execution path and selected tests. The scan covered 166 files. Manual review covered selected passages only.

| Target | Files | Physical lines |
| --- | ---: | ---: |
| FreefallApp | 21 | 6,053 |
| FreefallClient | 34 | 8,509 |
| FreefallCore | 31 | 6,561 |
| freefall-client | 6 | 814 |
| FixtureApp | 1 | 308 |
| FreefallAppTests | 13 | 1,003 |
| FreefallClientTests | 27 | 4,991 |
| FreefallCoreTests | 31 | 4,051 |
| Package manifest and icon script | 2 | 285 |

The implementation subtotal is 22,245 lines. The test subtotal is 10,045. The count includes comments and blank lines. Use `scripts/count-source.py` on that checkout to compare the aggregate Swift totals.

## Findings for Canopy

The paths below are relative to Freefall's `app/` directory.

| Reviewed code | Behavior | Canopy check |
| --- | --- | --- |
| `Sources/FreefallClient/AX.swift`, `Capture.swift` | Uses on-screen window ordering, process ownership, layer and geometry to identify a window. Capture also tracks transitions between regions and checks pixel dimensions. | Window inspection reads the active process twice. The fallback labels a visible window separately from confirmed focus. No pixel capture is needed. |
| `Sources/FreefallClient/Executor.swift`, `Tests/FreefallClientTests/AXSearchTests.swift` | Looks up the target process and compares a live node with an expected element before dispatch. Tests cover missing and exited targets and secure fields. | Keep inspection read-only. Any later operation must resolve a fresh target. Test process changes between preview and dispatch with distinct documents. |
| `Sources/FreefallClient/ClientSession.swift`, `Sources/FreefallCore/SeenCommands.swift`, `Tests/FreefallCoreTests/SeenCommandsTests.swift` | A bounded command history suppresses duplicate deliveries within a session and resets with session identity. | Canopy guards action IDs per goal. If remote control is added, test reconnects and ambiguous writes across sessions before enabling replay. |
| `Sources/FreefallClient/FrameGate.swift`, `Tests/FreefallClientTests/FrameGateDriftTests.swift` | Compares luminance samples with the last accepted frame. Gradual changes eventually cross the threshold. | A changed screen can trigger a fresh observation. Only a task-specific condition should establish success. |
| `Sources/FreefallClient/SecureFieldMask.swift` | The focused field check can withhold frames when focus or field geometry cannot be resolved. Other fields use a bounded scan. | Canopy inspection reports only the reviewed app and window geometry. Evaluate separate privacy protections before adding screen-derived observations. |
| `Sources/FreefallApp/AppState.swift` | Task history associates steps with sessions and command identifiers. | Keep progress and completion tied to run identity so a late callback cannot complete a later goal. |

## Real-app acceptance

Run **Open Calculator** followed by **Inspect Calculator**. Confirm that the receipt gives a size in points and an origin. With Accessibility off, expect the visible-window label. With access enabled, expect the focused-window label. Switch to another app before inspection to verify refusal. These are acceptance criteria, independent of the source review.

## Feature walkthrough

The paths below are relative to `app/` at the audited revision. Read each source name under its directory key. Test names use the corresponding test directory and omit the `.swift` extension. The defaults describe this revision. No provider availability or accuracy is implied.

| Directory key | Source | Tests |
| --- | --- | --- |
| App | [Sources/FreefallApp](https://github.com/walidboulanouar/freefall/tree/9f629e4/app/Sources/FreefallApp) | `Tests/FreefallAppTests` |
| Client | [Sources/FreefallClient](https://github.com/walidboulanouar/freefall/tree/9f629e4/app/Sources/FreefallClient) | `Tests/FreefallClientTests` |
| UI | [Sources/FreefallClient/UI](https://github.com/walidboulanouar/freefall/tree/9f629e4/app/Sources/FreefallClient/UI) | `Tests/FreefallClientTests` |
| Core | [Sources/FreefallCore](https://github.com/walidboulanouar/freefall/tree/9f629e4/app/Sources/FreefallCore) | `Tests/FreefallCoreTests` |
| CLI | [Sources/freefall-client](https://github.com/walidboulanouar/freefall/tree/9f629e4/app/Sources/freefall-client) | Shell scripts and client tests |

### 1. Launch and first use

`Package.swift` targets macOS 14 in Swift 5 language mode under Swift tools 6. Core models the protocol and command language. Client owns OS access. App presents controls. A separate brain decides what to request. The CLI reuses the client stack. `Sources/FixtureApp/main.swift` supplies a known test surface.

| Feature | How it works and where to look | Related tests |
| --- | --- | --- |
| Command box | App `main.swift` coordinates `AppDelegate`, `AppWindows`, `StatusIcon` and `Hotkey`. Core `CommandBox.swift` checks display and notch geometry. A hidden or obstructed icon switches the popover to a floating window. Reopening the app provides another entry point. | Core `CommandBoxTests`, App `MenuBarActivityTests`, `PopoverLayoutTests` |
| Onboarding | Core `Onboarding.swift` models Agent, Share, Permissions, Voice and optional Practice. App `OnboardingView.swift` groups these under three numbered tabs. `OnboardingFlow.maySend` requires disclosure and consent covering current recipients. `canFinish` requires covering the permissions page. Completion alone does not establish every OS grant. | Core `OnboardingFlowTests`, App `OnboardingAccessibilityTests` |
| Practice | App `OnboardingAgentStep.swift` handles model and key selection. `OnboardingVoiceStep.swift` covers recognition. `OnboardingArt.swift` supplies `PracticeStage`. `OnboardingStyle.swift` defines accessible controls. `AppState.runDemo` requests a dry run. `OnboardingRender.swift` supports visual checks. | App `OnboardingManualProvidersTests`, `OnboardingModelChangeTests`, `ShotsSettingsTests` |
| Permissions and disclosure | App `AppState.swift` defines `PermissionsModel.poll` and `refresh` for Accessibility, Screen Recording and Microphone. Client `PermissionAdvance.swift` binds delayed transitions to their original page. Core `Disclosure.swift` resolves provider and routed-model recipients. App `ShareView.swift` presents consent. | Client `PermissionAdvanceTests`, Core `OnboardingFlowTests` |
| Settings | App `SettingsView.swift` offers General, Voice, Models, Safety, Shortcuts, Privacy and About. `Components.swift` supplies controls. App and UI `ViewState.swift` support Command Line Tools builds. Client `Companion.swift` wraps login items and audio inputs. | App `ShotsSettingsTests`, Client `CompanionClientTests` |
| Shortcuts | Core `Shortcuts.swift` defines Control-Space for talk and Shift-Command-Space for the command box. `SystemShortcuts` detects input-source conflicts and can choose a fallback. App `ShortcutRecorder.swift` captures replacements. `PopoverView.swift` offers settings for conflicts. | Core `SystemShortcutsTests`, `CommandBoxTests` |

### 2. Providers, accounts and reconnection

* **Choose a planner.** Core `BrainLaunch.swift` lists OpenRouter, OpenAI, Anthropic, Gemini, DeepSeek, local Ollama, ChatGPT through Codex and Demo. `ModelChoice.swift` detects a scripted provider or missing key and offers an eligible ChatGPT account, then a saved provider, then Settings. App `ChatGPTPlanOption.swift` handles switching. See Core `ModelChoiceTests`, `BrainLaunchTests`.
* **Discover an account.** Core `AgentAccounts.swift` uses `CLIProbe` and `AgentCLI.classify` to categorize CLI status responses under deadlines. Core `ChatGPTPlan.swift` distinguishes plan login from API key login. Codex can provide plan access. Claude and Antigravity cards direct users to manual Anthropic and Gemini setup. See `AgentAccountsTests`, `ChatGPTPlanTests`.
* **Save keys.** Core `KeyCheck.swift` checks a provider or configured gateway with a metadata request. Keys may remain marked unverified. Client `KeychainDraft.swift` holds replacement state. `KeychainWrite.swift` implements `KeychainStore`. A saved key does not prove inference succeeded. See Core `KeyCheckTests`, Client `KeychainDraftTests`.
* **Launch.** Client `BrainProcess.swift` manages a child. Core `BrainLaunch.settingsChange` restarts a managed brain or reconnects an existing external session. `BrainLaunch.ownerProof` and Client `ClientSession.created` check the expected child before sending data. External brains control their own configuration. App `AppState.connect` handles startup while `pendingText` holds queued requests. See Client `BrainProcessTests`, `BrainProofTests`, Core `BrainURLTests`, App `ForeignBrainTests`.
* **Reconnect.** Core `CompanionNotice.swift` builds a short overlay message and a detailed explanation. `ReconnectPolicy` spaces and bounds retries. App `AppState.recover` and `endLiveWithoutSession` handle disconnects. See App `CompanionRecoveryTests`, `LiveReconnectFailureTests`.

### 3. Execution modes

Mode, capture scope, conversation style and model are independent settings. Private capture controls which app is observed. Guide controls whether the agent can act.

| Mode | Behavior and enforcement |
| --- | --- |
| Guide | Core `Commands.swift` defines `Command.isGuideSafe` for speech, notes, task updates, waits, inspection, points and drawings. Client `Executor.executeElement` checks again. Opening apps, clipboard writes and input delivery are excluded. |
| Dry-run | Client `EventPoster.swift` supplies `RecordingPoster` for planned events. Core `BrainLaunch.effectiveMode` forces scripted Demo into dry-run unless Guide was selected. |
| Background | Client `Executor.background`, `axClick`, `axType` and `axPress` use target-process capabilities. The user can keep working. Some operations still need focus or may fail. |
| Drive | Core `BrainLaunch.effectiveMode` falls back to Background without Drive consent. Client `SessionConfig` and `UserInputTap` govern interruption. Private app targeting adds restrictions on clicks and insertion. |

See Core `GuideParserTests`, Client `GuideTests`, `GuideEndToEndTests`, `BackgroundSelectAllTests` and `PlanningTakeoverTests`.

### 4. Speech and continuous conversation

1. **Choose a device.** Core `Companion.swift` resolves the saved microphone UID. Client `Companion.swift` enumerates inputs. Client `Audio.swift` checks permission, streams with `MicStreamer`, converts to mono 24 kHz signed 16-bit PCM, chunks audio and measures level. A discrete multichannel microphone uses channel one to avoid a silent downmix. See Client `DiscreteMicrophoneTests`, `CompanionClientTests`.
2. **Speak a request.** App `AppState.startListening` and `stopListening` coordinate push-to-talk. Client `ClientSession.sendAudio` streams chunks. `endAudio` ends the utterance. Core `BrainLaunch.Voice` includes language detection and Hindi. The menu establishes availability of the option only.
3. **Choose transcription.** Core `Protocol.swift` lists Parakeet v3, Canary 180M Flash, Whisper Small and Whisper Turbo in `LocalSpeechModel.all`. App `SpeechModel.swift` handles installation and removal. Core `SpeechInstall.swift` tracks download progress and readiness. An explicit local model takes precedence over the loopback Whisper server option in `BrainLaunch.Voice`. See Core `SpeechInstallTests`, App `SpeechModelsTests`.
4. **Go live.** App `AppState.setLive` starts continuous audio and screen sharing. Core `LiveProviders` recognizes Gemini Live and OpenAI Realtime names. Client `ClientSession.startLive`, `stopLive` and `SessionEvents` carry transcript, activity and interruptions. Client `LiveSupport.swift` handles playback and accessibility queries. See Core `LiveProtocolTests`, App `LiveReconnectFailureTests`.
5. **Hear a reply.** Client `Speech.swift` routes spoken lines through `SystemSpeech` or optional `OpenAISpeech`. Cloud voice streams PCM and can fall back to system speech without a key. Live audio and ordinary spoken replies use distinct controls. See Client `SpokenReplyTests`.

### 5. What the model can observe

**Capture scope.** Core `CapturePlan.swift` defaults to whole-display capture. Private mode requires a named capturable app. `CaptureSource.choose` refuses absent targets. Client `ProcessIdentity+Darwin.swift` binds identity to PID and process start time. Client `OwnWindows.swift` distinguishes the assistant's windows. Full-screen drawing visibility is configurable. Private frames exclude the drawing layer.

**Geometry.** Client `Capture.swift` uses ScreenCaptureKit. `CaptureOptions` defaults to four frames per second and a maximum edge of 1,280 pixels. `CapturedFrame.meta` associates a JPEG with sequence, display, scale, changed region and optional crop, window count and capture timestamp. Client `Displays.swift` and Core `Mapping.swift` translate screenshot pixels to Quartz points, allowing negative display origins. A region switch can hold back frames with inconsistent pixel dimensions.

**Privacy.** Client `SecureFieldMask.swift` checks focused fields before encoding. Unknown focus safety can suppress a frame. Other password fields receive a bounded scan. `ClientSession.heldFrames` reports the hold. A shared app can still contain sensitive information that the OS has not classified as a password. See Client `MaskTests`, `SecureFieldMaskTests`, `SecureFieldMaskLiveTests`, `SecureFieldWebFocusTests`.

**Change detection.** Client `FrameGate.swift` samples a 256 × 160 luminance grid with a default threshold of six. Comparing against the last accepted frame lets small changes accumulate. Core `Safety.swift` retains 64 frames by default. `FrameHistory.isStale` considers a known frame older than 1,500 ms and newer changes near the intended point, with a default 48-pixel radius. Missing base sequences return false in this check. This heuristic alone cannot establish target identity. See Client `FrameGateDriftTests`, `CaptureStartTests`, `ProcessIdentityTests`, Core `CapturePlanTests`, `MappingAndPlanTests`, `SafetyTests`.

**Accessibility.** Client `AX.swift` wraps application, focus and window queries. Client `LiveSupport.swift` supplies `AXSearch` for on-demand queries. Client `Elements.swift` builds numbered tables scoped to a process, excluding secure subtrees and filtering by visible geometry. Core `ElementContext.swift` adds nearby dialog text or a named ancestor. Core `ElementTable.swift` prioritizes menus, sheets and popovers before applying a default 150-entry limit. `ElementTableStore` retains references. `ClientSession.publishTable` and `answerAX` serve ongoing and on-demand observations. See Client `AXSearchTests`, `TransientTargetsEndToEndTests`, Core `ElementContextTests`, `ElementTableTests`, `TransientTargetsTests`.

### 6. From one user request to an action

1. App `AppState.ask` trims input and sends it when connected and consented. Client `BrainConnection.swift` exchanges JSON envelopes and binary media on a WebSocket at `/v1/session`. Core `Protocol.swift` and `JSONValue.swift` represent session capabilities, requests, tasks, safety decisions and results. Core `MediaFrame.swift` prepends a 13-byte header containing kind, timestamp and sequence. See Core `ProtocolTests`, `ProtocolSpecTests`.
2. Client `ClientSession.handle` filters duplicate command IDs with Core `SeenCommands.swift`. The default session cache holds 512 IDs and evicts the oldest. `pump` takes one command at a time, binds it to a backend, associates its frame mapping and calls `CommandParser.parse`. Malformed lines produce a failed result. Waits run on delayed callbacks with a generation check so Stop can invalidate them. See Core `SeenCommandsTests`, `ParserTests`, Client `ClientTests`.
3. Core `Commands.swift` models mouse motion, left/right/middle clicks, repeat counts, double-click, drag, scroll, Unicode typing, chords, held keys and mouse buttons, release, wait, inspect, say, done, task operations, notes, point, ink, open and copy-region. The parser accepts common formatting variations. A successfully parsed command still faces mode and target checks.
4. For a numbered element, `ClientSession.runElement` retrieves the saved node. Client `Executor.swift` checks the expected and actual process and re-reads the node. Core `ElementCheck.changed` compares PID, role, name and frame with one point of rounding tolerance. Enabled state and available actions govern press, focus and typing. A point command can preview a node without operating it. See Client `AXSearchTests`, `TransientTargetsEndToEndTests`.
5. For pointer or keyboard actions, Core `EventPlan.swift` defines `OSEvent`, `HeldState` and `EventPlanner`. Core `Keys.swift` resolves key names. Client `KeyboardLayout.swift` maps a character to the active layout and refreshes on input-source changes. Client `EventPoster.swift` records or posts tagged events. `Executor.releaseAll` handles held inputs. See Client `KeysEndToEndTests`, `BackgroundSelectAllTests`, Core `MappingAndPlanTests`.
6. Core `OpenTarget.swift` resolves installed apps, plain folders and validated HTTP, HTTPS or mail draft links. It rejects URL credentials and other schemes. Client `ApplicationNames.swift` checks bundle and localized names exactly. `Executor.open` further limits targeted sessions. `copyPicture` receives an image selected from a frame for clipboard use. Inspect reads a selected frame region. Neither inspecting a region nor copying its pixels establishes current screen state. See Core `OpenCommandTests`, Client `ApplicationNamesTests`.
7. `ClientSession.finish` sends a command result including observed details. An event delivery acknowledgment alone does not establish that an external app reached the user's intended state. For example, typing in a search field and receiving a result list are separate checkpoints.

### 7. Confirmation, takeover and stopping

| Mechanism | Implementation and limitation |
| --- | --- |
| Review a risky action | Core `Protocol.swift` defines `SafetyEvent`, `ConfirmRequest` and `ConfirmReply`. Client `ClientSession.preview` shows a possible destination. `confirm` presents the request summary through the overlay with a bounded countdown, default ten seconds in `SessionConfig`. Without an overlay the default reply is denial. Users can configure confirmations. See Client `ConfirmPillTests`. |
| Distinguish user activity | Client `InjectedInput.swift` tracks agent activity and a short grace interval. Client `InputTap.swift` listens for physical events. Core `Safety.swift` supplies `InputArbiter` and `PointerTolerance` with Sensitive, Standard and Assistive options. Drive and Dry-run normally yield to user input. Background and Guide ordinarily allow unrelated interaction. See Core `PointerToleranceTests`, `SafetyTests`, Client `PlanningTakeoverTests`. |
| Cancel work | Core `KillSwitch` handles two Escape presses within one second. Client `ClientSession.userStop` and `halt` invalidate work, coordinate held-input release and report interruption via `InputNack`. Already delivered input can have persistent effects. |
| Protect a private target | Core `CapturePlan.swift` models target windows and overlap. Client `Executor.swift` checks target ownership and the destination of key input. `ClientSession.insertRefusal` requires the intended app to be frontmost for private Drive insertion. See Core `CapturePlanTests`, Client `ProcessIdentityTests`, `CompanionClientTests`. |

### 8. Pointer, drawings and answers

* **Pointer.** UI `Overlay.swift` presents the panel. `BuddyModel.swift` coordinates idle following, previews, flight, pointing, trace paths, landing ripples and announcements. `Flight.plan` in `Flight.swift` computes an upward quadratic Bézier in Quartz coordinates. `Theme.swift` supplies speed and styling. `BuddyViews.swift` renders the glyph, status, question and confirmation controls. The animation can run alongside action delivery. See Client `FlightDispatchTests`, `GuideEndToEndTests`.
* **Annotations.** Core `Draw.swift` parses boxes, highlights, circles, ellipses, lines, arrows, strokes, step numbers, labels, cards, text, pen and marker paths, erase and answers. `DrawLimits` caps stroke points at 48, text labels at 120 characters, cards at 600 and answers at 4,000. Core `DrawGeometry.swift` handles placement, smoothing and retained items. UI `DrawLayer.swift` renders them. `DrawOverlay.swift` manages panels, hit testing and interactions. See Core `DrawTests`, Client `DrawClientTests`.
* **Answers.** App `PopoverView.swift` offers copy, insert or dismiss. App `AppState.insertAnswer` delays insertion to let the destination regain focus. Client `Companion.swift` abstracts pasteboard actions. Core `Companion.swift` bounds text with `AnswerText` and `WireLimits`. Client `ClientSession.insertAnswer` sends a request through the session and rechecks the destination before typing. See Core `CompanionTests`, Client `CompanionClientTests`.

### 9. Observability and persistence

* **Running tasks.** Core `Protocol.swift` carries `TaskUpdated`, `AgentLabel`, `ClockReport`, `RoutinePlan` and `NamedRoutine`. The presence of a wire type alone is insufficient evidence for a user-facing routine editor. App `AppState.swift` joins updates by session and task. `TaskBook` associates command IDs with steps. `MenuBarActivity` and App `PopoverView.swift` show current progress and recent tasks. See App `TaskBookTests`, `MenuBarActivityTests`.
* **History.** App `HistoryView.swift` filters tasks, displays notes and step timings, and copies a command log. Replay switches to dry-run and submits the title again. This asks for a fresh plan using the task title. `HistoryStore` in App `AppState.swift` writes retained records atomically. See App `HistoryViewTests`.
* **Optional memory.** Core `Memory.swift` stores up to 12 tasks and 12 preferences, limits each entry to 200 characters and caps planner context at 1,500. `MemoryPolicy.remembers` requires an active user-started task, memory enabled and first-run practice finished. Replayed titles do not qualify. App `AppState.clearMemory` clears stored context. See Core `CompanionTests` and Client `CompanionClientTests`.
* **App-specific notes.** App `AppNotesModel.swift` drives Core `AppNotes.swift`. It enumerates localized running app names and invokes the brain's JSON notes command to list, add or remove instructions. These belong to the selected app and have a separate enable state. See Core `AppNotesTests`.

### 10. Distribution, diagnosis and reproducibility

App `UpdateController.swift` handles manual or optional daily checks, download prompts, restart, failure and rollback. Core `UpdateCheck.swift` invokes the Python updater for signed manifest and digest checks. Core `UpdateInstall.swift` stages the app, evaluates its signature, keeps the previous bundle and tracks launch health. The failure threshold for rollback is two. An ad hoc build has different trust properties from a Developer ID build. See App `UpdateSettingsTests`, Core `UpdateCheckTests`, `UpdateInstallTests`.

| Tool | What it establishes |
| --- | --- |
| CLI `main.swift`, `Connect.swift`, `Probe.swift` | Connect to a brain, run local action lines, print permission and display diagnostics, inspect a target AX tree, locate or read an element, and exercise numbered actions. A local probe isolates the client from planning. |
| CLI `OverlayDemo.swift`, `DrawShotsCommand.swift`, UI `DemoStage.swift`, `DrawShots.swift`, App `Shots.swift` | Render overlay states and fixture-based drawings. `scripts/ui-shots.sh`, `draw-shots.sh` and `compare_ui.py` support visual comparison. A rendered screenshot cannot prove input delivery. |
| App `SelfTest.swift`, `scripts/test.sh` and `Sources/FixtureApp/main.swift` | Exercise a scripted session with placeholder frames or a known native fixture. `scripts/e2e_background.sh` searches the fixture and reads the result back. `scripts/e2e_guide.sh` checks pointing and refusal of acting input. |
| `scripts/bench_pointer.py`, `brain_ctl.py`, `frame_guard.py` | Compare pointing paths, drive a controlled brain session and inspect frame boundaries. These support narrower diagnostics than a full voice-to-result task. |
| CLI `Update.swift`, `scripts/e2e_update.sh` | Exercise update commands and a local simulated release using stub bundles and a disk image. |
| `scripts/bundle.sh`, `local-identity.sh`, `make_icon.swift`, `Resources/` | Package applications with icons, property lists, entitlements and signing settings. Stable identity matters when measuring OS grants across rebuilds. |

### What to measure next in Canopy

For one reviewed search request, record the selected app instance, context age, control resolution, action count, first visible feedback, first result and verified completion. Repeat with a moved window, a second matching field, an app relaunch, a stalled page and user interruption. Count wrong-target dispatches separately from incomplete runs. Keep Guide, background interaction and foreground driving separate in the comparison. A fixture result should be reported alongside a real application result with the OS permission state recorded for each.
