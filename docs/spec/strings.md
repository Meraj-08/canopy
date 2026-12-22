# User-visible strings at 33eb69b

Source: `git grep` / `git show` of `Sources/Canopy` and `Sources/CanopyBrainClient` at `33eb69b`. No code changed. Strings only a developer sees (logs, protocol keys, comments, test fixtures that never render) are omitted. Dynamic user content (goals, note text, app names) is omitted.

Columns: location, current text, problem, suggested plain replacement.

## Menu bar and menus

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/CanopyApp.swift:32 | Open Command Panel | Jargon; same surface is also “live command panel” and the assistant. | Open the assistant |
| Sources/Canopy/CanopyApp.swift:35 | Open Telemetry & Safety | Developer dashboard name. | Activity and safety |
| Sources/Canopy/CanopyApp.swift:104 | Listening · Confirmed local … · {8-char revision} · {language} | Revision hash is an internal build id. | Listening · {model} on this Mac · {language} |
| Sources/Canopy/CanopyApp.swift:106 | Waiting for Brain confirmation · Microphone off | “Brain” is an internal process name. | Waiting to confirm voice is off |
| Sources/Canopy/CanopyApp.swift:108 | Stop reviewed input | Unclear what is being stopped. | Stop voice input |
| Sources/Canopy/MenuBarPopoverView.swift:77 | Dry run | Internal mode name. The assistant calls the same mode Preview. | Preview |
| Sources/Canopy/MenuBarPopoverView.swift:79 | Background | Too vague next to Guide and Drive. | Act in this app |
| Sources/Canopy/MenuBarPopoverView.swift:80 | Drive | Internal mode name. | Take over |
| Sources/Canopy/MenuBarPopoverView.swift:99 | Share Window | Unclear who receives the window. | Share this window with the model |
| Sources/Canopy/MenuBarPopoverView.swift:105 | {n} scrubbed | Jargon for redaction. | {n} hidden |
| Sources/Canopy/MenuBarPopoverView.swift:125 | Stop (Esc×2) | Keyboard chord as the label. | Stop |
| Sources/Canopy/MenuBarRecipientDisclosure.swift:234 | Offline simulation (no network) | Demo wording for the fake planner. | Practice only (nothing is sent) |
| Sources/Canopy/MenuBarRecipientDisclosure.swift:237 | This Mac (whisper-cli) | Tool name. | This Mac (speech model) |
| Sources/Canopy/MenuBarRecipientDisclosure.swift:241 | OpenRouter (downstream host) | Infra jargon. | OpenRouter, then the model’s host |
| Sources/Canopy/MenuBarRecipientDisclosure.swift:243 | Antigravity (local client) | Product code name, not a plain model name. | Gemini app on this Mac |
| Sources/Canopy/MenuBarRecipientDisclosure.swift:166 | Planner: … | “Planner” is internal. | Model: … |

## Assistant (HUD)

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/CanopyHUD.swift:423 | Type Actually, you do it and press Return to request handoff | Instruction stuffed into an accessibility label; “handoff” is jargon. | Ask Pip to take over |
| Sources/Canopy/CanopyHUD.swift:427 | You do it | Unclear who “you” is. | Pip, you do it |
| Sources/Canopy/CanopyHUD.swift:439 | Open the native approval window | “Native” is implementation. | Open the approval window |
| Sources/Canopy/CanopyHUD.swift:451 | Watch progress… | Overlaps the Watch mode name. | Show progress… |
| Sources/Canopy/CanopyHUD.swift:455 | Task History | Capitalization disagrees with “Task history” in the workspace. | Task history |
| Sources/Canopy/CanopyHUD.swift:462 | Request Undo | Capitalization disagrees with “Request undo” and “Undo”. | Undo |
| Sources/Canopy/CanopyHUD.swift:468 | Routing & Settings… | “Routing” is provider-chain jargon. | Settings… |
| Sources/Canopy/CanopyHUD.swift:502 | Preview | Same mode as menu “Dry run” and workspace “Preview · Dry run”. | Preview |
| Sources/Canopy/CanopyHUD.swift:504 | Background · Act in target | “Target” is unspecified. | Act in the front app |
| Sources/Canopy/CanopyHUD.swift:505 | Drive · Allow focus changes | Two names for one mode. | Take over (can switch apps) |
| Sources/Canopy/CanopyHUD.swift:536 | Transcript | Speech jargon for dictated text. | What you said |
| Sources/Canopy/CanopyHUD.swift:337 | Enable Drive in Settings | Mode jargon. | Allow Canopy to use the pointer and keyboard |

## Workspace

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/WorkspaceView.swift:193 | Older run receipts are managed in Saved receipts. | “Receipts” is an internal audit term. | Older task records are in Saved activity. |
| Sources/Canopy/WorkspaceView.swift:275 | Open live command panel | Second name for the assistant. | Open the assistant |
| Sources/Canopy/WorkspaceView.swift:296 | Saved receipts… | Same jargon. | Saved activity… |
| Sources/Canopy/WorkspaceView.swift:503 | Sent, unverified | Disagrees with “Sent, not verified” on the receipt label. | Sent, not checked |
| Sources/Canopy/WorkspaceView.swift:505 | Skipped, no proof | “Proof” is verifier jargon. | Skipped, not checked |
| Sources/Canopy/WorkspaceView.swift:522 | Type “Actually, …” to change remaining steps or Resume to continue. | Magic words, and “Resume” is not a visible button. | Edit the remaining steps, or choose Continue. |
| Sources/Canopy/WorkspaceView.swift:559 | Open the native approval window | Same as the HUD help. | Open the approval window |
| Sources/Canopy/WorkspaceView.swift:583 | Enable Drive in Settings… | Mode jargon. | Allow pointer and keyboard in Settings… |
| Sources/Canopy/WorkspaceView.swift:598 | Planner model… | “Planner” is internal. | Model… |
| Sources/Canopy/WorkspaceView.swift:618 | Preview · Dry run | Two names, and “Dry run” is developer wording. | Preview |
| Sources/Canopy/WorkspaceView.swift:619 | Guide · No edits | Fine idea, but “Guide” is unexplained on first sight. | Guide (no clicks or typing) |
| Sources/Canopy/WorkspaceView.swift:620 | Background · Act in target | Same as the HUD, still unclear. | Act in the front app |
| Sources/Canopy/WorkspaceView.swift:621 | Drive · Allow focus changes | Same dual name. | Take over (can switch apps) |
| Sources/Canopy/WorkspaceTranscript.swift:331 | Receipt {id} | Audit id shown as the label. | Record {short id} |
| Sources/Canopy/WorkspaceReceiptLabels.swift:46 | Dry run / raw mode string | Falls back to capitalizing an internal mode id. | Preview, Guide, Act, or Take over |
| Sources/Canopy/LiveSessionController.swift:181 | Could not acknowledge these receipts. Start a new review. | “Receipts” plus a vague “review”. | Could not record that you checked. Look again before a new task. |
| Sources/Canopy/LiveSessionController.swift:373 | Drive consent is required in Settings | Mode jargon. | Turn on pointer and keyboard in Settings |
| Sources/Canopy/LiveSessionController.swift:505 | Paired clients unavailable | “Paired clients” is MCP jargon. | Connected apps are unavailable |
| Sources/Canopy/LiveSessionController.swift:748 | Review paired client request | Same. | Review a request from a connected app |
| Sources/Canopy/LiveSessionController.swift:814 | Read-only • writer unavailable | Internal broker state. | Canopy can look, but it cannot type right now |
| Sources/Canopy/LiveSessionController.swift:887 | Change staged. Type Resume to continue. | “Staged” plus a magic word. | Change saved. Choose Continue when you are ready. |

## Model picker

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/PlannerModelPicker.swift:57 | Planner model | Internal role name. | Model |
| Sources/Canopy/PlannerModelPicker.swift:139 | Use provider billing for {model}… | “Provider billing” is account jargon. | Pay {provider} directly for {model}… |
| Sources/Canopy/PlannerModelPicker.swift:158 | Use configured route | “Route” is the provider chain. | Use the model in Settings |
| Sources/Canopy/PlannerModelPicker.swift:173 | Fallback model for included quota exhaustion | Long and technical. | Backup model when the plan’s included use runs out |
| Sources/Canopy/PlannerModelPicker.swift:178 | Enable subscription planner access in Settings to use signed-in models. | “Subscription planner access” is unclear. | Turn on signed-in models in Settings. |
| Sources/Canopy/PlannerModelPicker.swift:194 | Credits or automatic reload may cost money beyond Canopy’s spend cap. This choice applies only when you select this model as the primary. | Long, and “primary” / “spend cap” are internal. | This can cost money outside Canopy’s limit. It applies only when this is the model you use. |

## Setup (onboarding)

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/OnboardingView.swift:76 | Choose how Pip helps. You can practice a guided edit without giving access to your Mac. | Practice wizard is demo framing, and it does not say you are connecting a model. | Pick a model. You can change it later in Settings. |
| Sources/Canopy/OnboardingView.swift:77 | What gets shared | Page is named Sharing in the stepper; two labels for one step. | Who can see your task |
| Sources/Canopy/OnboardingView.swift:80 | Practice with Pip | Demo wizard step the product no longer wants as onboarding. | Try one real task |
| Sources/Canopy/OnboardingView.swift:157 | Save applies your model and fallback choices to the next task. | “Fallback” is chain jargon. | Save applies your model to the next task. |
| Sources/Canopy/OnboardingView.swift:158 | Stop the active task or stream before saving. | “Stream” is capture jargon. | Stop the current task before saving. |
| Sources/Canopy/OnboardingView.swift:167 | Close without applying this draft. Resume from Setup. | “Draft” is internal setup state. | Close without saving. You can reopen Setup. |
| Sources/Canopy/OnboardingView.swift:171 | Review sharing next / Go to optional practice | Accessibility hints name the unwanted Sharing and Practice pages. | Continue / You can skip this |
| Sources/Canopy/OnboardingView.swift:208 | Sharing | Step name the product decision drops. | Privacy |
| Sources/Canopy/OnboardingView.swift:211 | Practice | Demo step name. | First task |
| Sources/Canopy/SetupAgentPage.swift:208 | Provider and model | “Provider” is developer vocabulary. | Model |
| Sources/Canopy/SetupAgentPage.swift:274 | The managed brain builds its fallback order from Planning, Vision and Verification, skipping duplicates. | Brain, roles, and fallback chain in one sentence. | Canopy uses your model for planning, looking, and checking, and skips repeats. |
| Sources/Canopy/SetupAgentPage.swift:285 | Keychain account | Storage jargon. | Saved key |
| Sources/Canopy/SetupAgentPage.swift:324 | {endpoint} · {cost basis} | Raw endpoint and cost enum shown as the row. | Where it runs · included in your plan, or you pay the provider |
| Sources/Canopy/SetupSharingPage.swift:89 | Sharing | Same unwanted page title inside the picker. | Where tasks go |
| Sources/Canopy/SetupSharingPage.swift:143 | An externally started brain and a planner override in the app can use different routes. | Entire sentence is internal architecture. | A model started outside Canopy can differ from the one you pick here. |
| Sources/Canopy/SetupSharingPage.swift:151 | Session budget | Incomplete next to “BudgetGuard” elsewhere. | Spending limit for this session |
| Sources/Canopy/SetupPermissionsPage.swift:168 | AX read access | Accessibility API acronym. | Read on-screen controls |
| Sources/Canopy/SetupPermissionsPage.swift:168 | Reads controls only. Separate from Drive. | “Drive” is unexplained here. | Reads controls only. This does not move the pointer. |
| Sources/Canopy/SetupPermissionsPage.swift:171 | Drive input authority | Two jargon words. | Pointer and keyboard |
| Sources/Canopy/SetupPermissionsPage.swift:171 | Saved preference for real pointer and keyboard control. Practice does not change this switch. | Points at the practice wizard. | Lets Canopy move the pointer and type when you allow a step. |
| Sources/Canopy/SetupPermissionsPage.swift:47 | {n} of 3 allowed | The page also lists camera and input monitoring, so “3” is unexplained. | {n} allowed |
| Sources/Canopy/SetupPracticePage.swift:45 | Preflight and troubleshooting | “Preflight” is engineering. | Check this Mac |
| Sources/Canopy/SetupPracticePage.swift:66 | Used only for a simulated plan. It does not click or type in another app. | Simulated plan is a mock. | Used only inside this window. |
| Sources/Canopy/SetupPracticePage.swift:70 | Runs a local Dry Run. Nothing is granted, sent, or clicked. | Dry run. | Shows a preview in this window. Nothing is sent or clicked. |
| Sources/Canopy/SetupPracticePage.swift:82 | Simulation only. The practice note is unchanged. | Demo copy. | Preview only. The sample note is unchanged. |
| Sources/Canopy/SetupPracticePage.swift:99 | Sample note | Explicit sample fixture in the UI. | Practice note |
| Sources/Canopy/SetupPracticePage.swift:101 | Local simulation | Demo badge. | On this Mac |
| Sources/Canopy/SetupPracticePage.swift:122 | Practice needs a simulation. Reopen Setup to start a new sample. | Demo and “sample”. | This preview cannot run. Reopen Setup to try again. |
| Sources/Canopy/SetupPracticePage.swift:185 | Recheck reads the helper, permissions, broker, apps, and routes. It does not grant access, send a payload, or change another app. If a permission resets after a rebuild, re-sign Canopy and recheck. | Helper, broker, payload, routes, re-sign. | Recheck looks at permissions and apps. It does not grant access or change another app. After you rebuild Canopy, allow the permissions again. |
| Sources/Canopy/SetupPracticePage.swift:194 | Allow a later harmless remote test to count network cost | Test wording. | Include a small online check in the cost |
| Sources/Canopy/SetupPracticePage.swift:197 | Stores the choice for the next recheck. Recheck still does not send the payload. | “Payload”. | Saves this choice. Recheck still sends nothing until you run it. |
| Sources/Canopy/SetupModelRecommendation.swift:515 | Local evidence: {measured} | “Evidence” is benchmark jargon. | Checked on this Mac: {measured} |
| Sources/Canopy/SetupModelRecommendation.swift:555 | {model} · {status.badge} | “Badge” leaks a UI token if the status string is a code. | {model} · {ready or not ready} |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:12 | Input, Media & Dry Run | Shown if this step title is bound; demo and mode jargon. | How you talk to Canopy |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:13 | Per-Role Routes & Readiness | Role/route jargon. | Choose a model |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:14 | Nonmutating Preflight Checks | Engineering. | Check this Mac |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:15 | Disposable-Target Practice | Demo target. | Try one task |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:23 | Start with typed input and zero media. Opt in per capability and try a local Dry Run first. | “Zero media”, “capability”, “Dry Run”. | Start by typing. Turn on the microphone or screen only if you want them. |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:25 | Choose routes independently for transcription, planning, vision, and verification. | Four internal roles. | Pick the model that plans, looks, and checks. |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:104 | Accessibility (AX read) | Acronym in a denied-capability list. | Read on-screen controls |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:114 | Input Monitoring (Drive authority) | Two permission names. | Pointer and keyboard |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:123 | Local Dry Run | Mode jargon in the usable-modes list. | Preview |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:125 | AX Read | Acronym. | Read controls |
| Sources/CanopyBrainClient/FirstRunSetupModel.swift:130 | Drive Authority | Jargon. | Pointer and keyboard |

## Voice

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/VoiceChoice.swift:219 | Speech launch overrides conflict with this choice. Voice is blocked. | “Launch overrides” is a developer flag. | Voice is turned off by a launch setting. You can keep typing. |
| Sources/Canopy/VoiceChoice.swift:222 | {model} · Local · {revision} · {language} | Revision hash. | {model} on this Mac · {language} |
| Sources/Canopy/VoiceChoice.swift:249 | Cancel preparation | Unclear. | Cancel download |
| Sources/Canopy/VoiceChoice.swift:260 | {bytes} bytes · MIT · Multilingual whisper.cpp · {revision} | License, engine, and hash in the chooser. | About {size} · speech model · on this Mac |
| Sources/Canopy/VoiceChoice.swift:272 | The bundled Whisper helper or test audio is missing. You can keep typing. | “Test audio” and the helper name. | Speech on this Mac is unavailable. You can keep typing. |
| Sources/Canopy/VoiceChoice.swift:285 | Audio stays on this Mac. Your planner can receive submitted text and separately shared screen context. Replies are written. | “Planner” and “screen context”. | Audio stays on this Mac. The model can receive the text you send, and the screen only if you share it. Replies are written. |
| Sources/Canopy/SetupVoicePage.swift:190 | listed by Apple Speech / not listed by Apple Speech | Fine fact, but “Apple Speech” vs “Apple Speech · On device · Reviewed only” is inconsistent. | Available in Apple Speech / Not available in Apple Speech |

## Settings

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/SettingsView.swift:51 | Integration Direction | Unclear section title. | How Canopy is used |
| Sources/Canopy/SettingsView.swift:66 | Canopy uses a planner | Internal role. | Canopy uses a model |
| Sources/Canopy/SettingsView.swift:72 | Allow subscription providers to receive planner context | Provider, planner, context. | Allow a signed-in model to receive the task |
| Sources/Canopy/SettingsView.swift:78 | Local-only privacy mode (block cloud fallbacks & remote STT) | Fallbacks and STT. | Keep tasks on this Mac |
| Sources/Canopy/SettingsView.swift:83 | Start local Canopy Brain automatically | Process name. | Start Canopy’s helper automatically |
| Sources/Canopy/SettingsView.swift:86 | Approved Route Digest | Explicitly called out as jargon to remove. | Saved model choice |
| Sources/Canopy/SettingsView.swift:95 | Expose Canopy only through its local stdio MCP server (`canopy-brain mcp`). Native permissions, single-use permits, and Esc×2 Stop still govern every desktop action. | CLI, MCP, and permit jargon in the main section. | Other apps on this Mac can ask Canopy to act. Each action still needs your permission, and Stop still works. |
| Sources/Canopy/SettingsView.swift:97 | Run `canopy-brain mcp --status` to check native pairing. Check the external agent’s MCP tools separately. Managed settings can block client-provided MCP servers. | Shell command in the main settings body. | Move under Advanced: check pairing from the Canopy helper. |
| Sources/Canopy/SettingsView.swift:99 | Uses your own unmodified local `claude` CLI and `claude-agent-acp` with zero credential capture and no hidden planner routing. | CLI package names and “planner routing”. | Uses the Claude app you already installed. Canopy does not see your Claude password, and it does not pick a hidden model. |
| Sources/Canopy/SettingsView.swift:108 | API Keys (macOS Keychain) | Keychain is accurate but the next control says Variable. | API keys |
| Sources/Canopy/SettingsView.swift:109 | Variable | Environment-variable jargon. | Key name |
| Sources/Canopy/SettingsView.swift:114 | Save Key | Inconsistent with “Add Note” title case elsewhere. | Save key |
| Sources/Canopy/SettingsView.swift:125 | See current capture, permissions, recipients, and fixed recovery steps. Copy an allowlisted report without goals, content, paths, credentials, audio, or images. | “Allowlisted” and a long exclusion list. | See what is shared and how to fix common problems. The copied report leaves out your tasks, files, and passwords. |
| Sources/Canopy/SettingsView.swift:131 | Safety, Speed & Spend Cap | “Spend cap” is BudgetGuard’s public alias, used once. | Safety, speed, and spending limit |
| Sources/Canopy/SettingsView.swift:133 | Allow Drive mode (real mouse & keyboard) | Drive. | Allow Canopy to move the pointer and type |
| Sources/Canopy/SettingsView.swift:137 | Cursor Speed | “Cursor” vs “pointer” used elsewhere. | Pointer speed |
| Sources/Canopy/SettingsView.swift:143 | Session BudgetGuard Cap | Type name. | Spending limit for this session |
| Sources/Canopy/PointerToleranceSetting.swift:8 | Pointer Tolerance | Unclear control. | Pointer steadiness |
| Sources/Canopy/PointerToleranceSetting.swift:13 | Assistive | Vague. | Steady (for a shaky pointer) |
| Sources/Canopy/PointerToleranceSetting.swift:15 | Assistive allows small pointer jitter while watching for gradual drift. Applies the next time you start Drive. | Jitter, drift, Drive. | Allows a slightly shaky pointer. Applies the next time Canopy takes over. |
| Sources/Canopy/AppNotesSettings.swift:26 | Notes are stored in this Mac’s Keychain. You can opt in to selecting notes for a Dry Run preview from the assistant panel. | Keychain, Dry Run, “assistant panel”. | Notes stay on this Mac. You can choose which notes to include in a preview. |
| Sources/Canopy/AppNotesSettings.swift:30 | Allow selection in Dry Run previews | Dry run. | Allow these notes in previews |
| Sources/Canopy/AppNotesReviewView.swift:52 | Select notes to include with the goal shown below. Your planner, including any allowed cloud fallback, can receive them. Canopy keeps the goal in history and shows the preview reply here without saving it. | Planner, cloud fallback, and three behaviors in one sentence. | Choose notes to send with this task. An online model receives them only if you allowed that. The preview reply is not saved. |

## Approval, watch, and hints

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/EditReviewPanel.swift:140 | Shared window. Target at pixel {x}, {y} | Pixel coordinates. | Shared window. The mark is on the control. |
| Sources/Canopy/EditReviewPanel.swift:204 | Run this request in {mode.rawValue} mode? | Raw mode id such as dryRun. | Run this request in Preview? |
| Sources/Canopy/UnresolvedIntentPanel.swift:66 | Switch to the affected apps and inspect them yourself before acknowledging. These receipts contain only IDs and command counts. | Receipts and command counts. | Switch to those apps and look yourself. Canopy only kept an id and how many actions ran. |
| Sources/Canopy/UnresolvedIntentPanel.swift:74 | Journaled commands: {n} | “Journaled”. | Actions recorded: {n} |
| Sources/Canopy/UnresolvedIntentPanel.swift:80 | I manually inspected the affected apps and acknowledge the effects are uncertain. | Long legal tone. | I looked at those apps. The result may still be wrong. |
| Sources/Canopy/PipWatch.swift:296 | Watch the focused window · {bundle} | Shows a bundle id. | Watch the front window · {app name} |
| Sources/Canopy/PipWatch.swift:297 | Pip reads accessible status labels locally for up to 10 minutes. | “Accessible status labels”. | Pip reads on-screen status text on this Mac for up to 10 minutes. |
| Sources/Canopy/WrittenHintPanel.swift:47 | Ask Google Gemini 3.5 Flash-Lite for a hint… | Model id is the whole button, three times on the sheet. | Ask for a written hint… |
| Sources/Canopy/WrittenHintPanel.swift:55 | Send only this question once for a written suggestion. No microphone, screen, files or chat history. Google API charges may apply. Budget up to US$0.25. | “Budget” and a byte-level follow-up. | Sends this question once. No microphone, screen, files, or chat. Google may charge up to US$0.25. |
| Sources/Canopy/WrittenHintPanel.swift:62 | {n} / 512 bytes | Bytes, not characters. | {n} / 512 characters |
| Sources/Canopy/WrittenHintPanel.swift:64 | Enter one line of up to 512 bytes without control or invisible formatting characters. | Byte and control-character wording. | One line, up to 512 characters. |
| New: request stopped because it contains a secret (SPEC 3.9, S24) | None. Today the request goes on with redacted text. | It can type "[REDACTED_CARD]" into an app. | Your request seems to contain a password, code or card number, so Canopy stopped. Please type it into the app yourself. |

## Diagnostics, activity, and saved history

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/CanopyDiagnosticsView.swift:77 | Diagnostics & data recipients | “Diagnostics” is support jargon; ok under Advanced, heavy as a primary title. | What is shared |
| Sources/Canopy/CanopyDiagnosticsView.swift:79 | Current local state, fixed remedies, and a content-free support report. | “Content-free”. | What Canopy is doing, how to fix common problems, and a report that leaves out your tasks. |
| Sources/Canopy/CanopyDiagnosticsView.swift:136 | Local-only privacy mode blocks cloud planner fallbacks and remote transcription in the planner path. | Planner, fallbacks, path. | Tasks stay on this Mac. No online model and no online speech. |
| Sources/Canopy/CanopyDiagnosticsView.swift:149 | Not granted can include not yet requested or restricted. Use the named macOS Privacy & Security pane yourself; this sheet has no grant or settings-launch controls. | Explains the missing button instead of the state. | Not allowed yet, or blocked by macOS. Change it in System Settings > Privacy & Security. |
| Sources/Canopy/CanopyDiagnosticsView.swift:159 | Unknown route, target, or last-frame details remain unknown; Canopy does not fill those gaps with a probe. | Route, frame, probe. | Canopy does not guess the model, the app, or the last screen. |
| Sources/Canopy/CanopyDiagnosticsView.swift:178 | Allowlisted state only. Goals, replies, free-form failures, Accessibility content, paths, endpoints, app identifiers, credentials, audio, and images are never included. | Allowlist plus a developer exclusion list. | The report includes status only. It leaves out your tasks, replies, files, passwords, audio, and images. |
| Sources/Canopy/TelemetryDashboardView.swift:149 | DEMO FIXTURE — Synthetic sample data only. Not live measurements. | Ships a demo banner. | Remove the sample. If there is no data, say “No activity yet.” |
| Sources/Canopy/TelemetryDashboardView.swift:160 | Canopy Telemetry & Safety | Telemetry. | Activity and safety |
| Sources/Canopy/TelemetryDashboardView.swift:162 | Monotonic boundary timing · HMAC Policy Gate · Local Privacy Shield | Three internal subsystem names. | Timing, safety checks, and hidden secrets |
| Sources/Canopy/TelemetryDashboardView.swift:167 | 100% Local Only | Percent is marketing, and the toggle is the privacy mode. | On this Mac only |
| Sources/Canopy/TelemetryDashboardView.swift:170 | Kill Switch | Different word from Stop everywhere else. | Stop everything |
| Sources/Canopy/TelemetryDashboardView.swift:179 | Session BudgetGuard | Type name. | Spending limit |
| Sources/Canopy/TelemetryDashboardView.swift:193 | Esc×2 Armed | “Armed” is alarm jargon. | Press Esc twice to stop |
| Sources/Canopy/TelemetryDashboardView.swift:282 | {tier} · route: {route} · n={n} · missing={n} | Stats notation. | {where it ran} · {n} samples · {n} missing |
| Sources/Canopy/TelemetryDashboardView.swift:307 | No secrets leaked. Privacy Shield is actively scanning frames and AX fields. | “Privacy Shield”, frames, AX. | No passwords were found in the screen or the controls. |
| Sources/Canopy/RunHistory.swift:64 | {n} actions · {n} observations | “Observations” is the protocol term. | {n} actions · {n} looks |
| Sources/Canopy/RunHistory.swift:67 | Dispatch · {certainty} | Dispatch and a raw certainty enum. | How sure: {plain certainty} |
| Sources/Canopy/RunHistory.swift:70 | Route · {role} {id} | Route, role, and id. | Model: {name} |
| Sources/Canopy/RunHistory.swift:73 | Cost · {n} microUSD | Micro-dollars. | Cost · ${dollars} |
| Sources/Canopy/RunHistory.swift:91 | {n} ms | Milliseconds in a history table a person opens. | {duration} |
| Sources/Canopy/RunHistory.swift:104 | {effectID} · {certainty} · {reason} | Raw ids. | {what happened} · {how sure} |

## Claude Code sheet (opened from Settings and the workspace)

| file:line | current text | problem | suggested plain replacement |
|---|---|---|---|
| Sources/Canopy/ClaudeExternalAgentView.swift:41 | Claude Code External Agent | “External agent” is a role name. | Claude Code |
| Sources/Canopy/ClaudeExternalAgentView.swift:55 | Enable local Claude Code external agent (opt-in, disabled by default) | Parenthetical implementation note on the toggle. | Use Claude Code on this Mac |
| Sources/Canopy/ClaudeExternalAgentView.swift:59 | Local development uses your own unmodified `claude` CLI and `claude-agent-acp`. Canopy does not bundle or host Claude Code. Distributing or hosting a third-party product with Claude Code consumer subscriptions requires an applicable Anthropic commercial agreement. | License paragraph in the product UI. | Uses the Claude Code you installed. Canopy does not include it. |
| Sources/Canopy/ClaudeExternalAgentView.swift:90 | Attach scoped paired Canopy MCP | MCP and pairing. | Let Claude use Canopy on this Mac |
| Sources/Canopy/ClaudeExternalAgentView.swift:114 | Mode: {mode} · {n} verified completed action(s) marked DO NOT REPLAY · {n} unresolved | Shouted protocol flag. | {n} finished actions will not be repeated. {n} still need a look. |
| Sources/Canopy/ClaudeExternalAgentView.swift:117 | Enter a goal, then finish or stop the current task and turn off Live before handing off. | “Live” and “handing off” are undefined here. | Finish or stop the current task before sending it to Claude. |
| Sources/Canopy/ClaudeExternalAgentView.swift:144 | Cancel / Deny | Two words for one button. | Don’t allow |
| Sources/Canopy/ClaudeExternalAgentView.swift:226 | Send the goal, target app, summary and action evidence to Claude Code? {n} completed actions are marked against replay. {n} uncertain actions require inspection. Claude Code usage may incur charges outside Canopy’s budget. | Evidence, replay, inspection, budget. | Send this task and a short summary to Claude Code? {n} finished actions will not be repeated. {n} still need a look. Claude may charge you separately. |

## Inconsistent names for the same thing

Use one word in every screen:

| Thing | Strings in the tree | Use |
|---|---|---|
| Preview mode | Dry run, Preview, Preview · Dry run, Local Dry Run | Preview |
| Take-over mode | Drive, Drive · Allow focus changes, Drive mode, Drive authority | Take over |
| Act-without-focus mode | Background, Background · Act in target | Act in this app |
| The assistant window | Assistant, Command Panel, live command panel | Assistant |
| Spending limit | Session budget, Session BudgetGuard, Session BudgetGuard Cap, spend cap | Spending limit |
| Task record | Receipt, Saved receipts, run receipts | Activity record |
| Stop | Stop, Stop (Esc×2), Kill Switch, Esc×2 Armed | Stop |
| Undo | Undo, Request Undo, Request undo | Undo |
| History | Task History, Task history | Task history |
| Online speech | remote STT, remote transcription | online speech |
| Model role | planner, route, provider | model |
