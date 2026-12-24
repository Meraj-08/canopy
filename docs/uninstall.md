# Removing Canopy

Moving `Canopy.app` to the Trash removes the application binary, but macOS keeps your saved history, preferences, Keychain items, and privacy permissions until you remove them.

You can delete **task history**, **notes about apps**, and **saved API keys** separately inside **Settings > Privacy** (each asks for its own confirmation), or remove everything manually using the exact list below.

## 1. Application bundles

- `/Applications/Canopy.app` (or wherever you placed `Canopy.app`; bundle ID `dev.canopy.Canopy`)
- `/Applications/FieldNotes.app` (optional local test app bundle ID `dev.canopy.FieldNotes`, if installed)

Quit Canopy before deleting the app or its support files. If Open at login was enabled, turn it off in **Settings > General** or in **System Settings > General > Login Items & Extensions** first.

## 2. Files and folders on disk

All Canopy support files live under `~/Library/Application Support/Canopy/`, `~/Library/Logs/Canopy/`, and `~/Library/Preferences/`:

| Path | What it stores | Code reference |
| --- | --- | --- |
| `~/Library/Application Support/Canopy/Conversations/history.json` | Saved task and conversation history (plus temporary `.history.*` staging files) | `Sources/Canopy/ConversationHistoryFile.swift:7-9, 51` |
| `~/Library/Application Support/Canopy/RunHistory/receipts.json` | Saved run timings, unresolved effect records, `receipts.quarantine`, and `.lock` | `Sources/CanopyEngine/ReceiptArchive.swift:54-60` |
| `~/Library/Application Support/Canopy/Writer/` | Execution lock (`owner.lock`), `receipts.json`, `comparison.key`, and `goals.sock` | `Sources/CanopyBrainClient/ExecutionBroker.swift:35, 65-72`, `brain/src/canopy_brain/mcp_server.py:44` |
| `~/Library/Application Support/Canopy/Drafts/` | Temporary TextEdit drafts (`Draft-*.txt`) | `Sources/CanopyDesktop/DocumentSession.swift:66-70` |
| `~/Library/Application Support/Canopy/Exports/` | Temporary PDF exports | `Sources/CanopyDesktop/PDFSession.swift:73-77` |
| `~/Library/Application Support/Canopy/Routines/routines.json` | Saved routines | `Sources/CanopyDesktop/RoutineLibrary.swift:59-63` |
| `~/Library/Application Support/Canopy/Prompts/prompts.json` | Saved prompt entries | `Sources/CanopyDesktop/RoutineLibrary.swift:59-63` |
| `~/Library/Application Support/Canopy/SpeechModels/` | Downloaded local Whisper speech models (`ggml-*.bin`, `.*.partial`, `.*.lock`) | `Sources/CanopySpeech/WhisperBaseStore.swift:281`, `brain/src/canopy_brain/whisper_model.py:64-65` |
| `~/Library/Application Support/Canopy/readiness.json` | Redacted app readiness snapshot (no prompts, paths, keys, or screen content) | `Sources/Canopy/CanopyReadiness.swift:169-174` |
| `~/Library/Application Support/Canopy/local-route-measurements.json` | Local model speed measurements | `Sources/Canopy/SetupModelRecommendation.swift:130-131` |
| `~/Library/Logs/Canopy/brain.log` | Local helper process log | `Sources/CanopyBrainClient/BrainProcessManager.swift:298-300` |
| `~/Library/Preferences/dev.canopy.Canopy.plist` | macOS `UserDefaults` preferences file for `dev.canopy.Canopy` | `UserDefaults.standard` |

To remove all Canopy files and logs after quitting Canopy:

```sh
rm -rf ~/Library/Application\ Support/Canopy
rm -rf ~/Library/Logs/Canopy
defaults delete dev.canopy.Canopy
```

## 3. Settings (`UserDefaults` keys)

If you want to inspect or clear preferences individually instead of deleting `dev.canopy.Canopy.plist`, these `canopy.*` keys exist in the codebase:

- **Onboarding and setup:** `canopy.onboarding.v1`, `canopy.setup.completed`, `canopy.setup.draft.v1`, `canopy.roleRoutesJSON`, `canopy.inputPreferencesJSON`
- **Model and privacy choices:** `canopy.providerChain`, `canopy.preferredPlannerModel`, `canopy.plannerFallback`, `canopy.providerManagedPlannerModel`, `canopy.savedRouteDigest`, `canopy.integrationMode`, `canopy.localOnly`, `canopy.subscriptionAllowCloud`, `canopy.maxSpendUSD`, `canopy.autoStartBrain`
- **Safety and input:** `canopy.driveConsent`, `canopy.confirmations`, `canopy.cursorSpeed`, `canopy.pointerTolerance`, `canopy.permissionSignatures`
- **Voice, shortcut, Watch, and Advanced:** `canopy.voice.selection.v1`, `canopy.assistantGlobalShortcut`, `canopy.holdToTalk`, `canopy.claudeExternalAgentEnabled`, `canopy.pip.watchHints`

## 4. Keychain items

Canopy stores secrets only in your macOS login Keychain under two service names (`Sources/CanopyBrainClient/KeychainStore.swift:27`, `Sources/Canopy/LiveSessionController.swift:447`, `Sources/Canopy/AppNotes.swift:44`):

| Keychain service | Accounts | What it stores |
| --- | --- | --- |
| `com.canopy.brain.apikeys` | `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, `OPENROUTER_API_KEY`, `CANOPY_DEXTER_KEY` | Saved model provider API keys |
| `com.canopy.app-notes` | `app-notes-v1` | Optional per-app notes |

You can delete these from **Settings > Privacy** (separate buttons for notes and API keys) or in the **Keychain Access** app by searching for `com.canopy.brain.apikeys` and `com.canopy.app-notes`.

## 5. macOS permissions and login items

macOS manages privacy permissions outside the app bundle. To revoke them:

1. **Open at login:** **System Settings > General > Login Items & Extensions** — remove Canopy if listed.
2. **Accessibility:** **System Settings > Privacy & Security > Accessibility** (or **System & App Protection Override** on macOS 27.3+) — remove or switch off Canopy.
3. **Screen Recording:** **System Settings > Privacy & Security > Screen Recording** (or **Screen & System Audio Recording** on macOS 15+) — remove or switch off Canopy.
4. **Microphone:** **System Settings > Privacy & Security > Microphone** — switch off Canopy.
5. **Speech Recognition:** **System Settings > Privacy & Security > Speech Recognition** — switch off Canopy (only present if Apple voice typing was used).
6. **Input Monitoring:** **System Settings > Privacy & Security > Input Monitoring** — switch off Canopy (only present if requested for takeover/stop monitoring).
7. **Camera:** **System Settings > Privacy & Security > Camera** — switch off Canopy if listed (`PermissionManager.swift` / `Info.plist` declare it on `main`, though Pip tasks do not request it).

You can also reset all TCC privacy grants for the app bundle identifier via Terminal:

```sh
tccutil reset All dev.canopy.Canopy
```
