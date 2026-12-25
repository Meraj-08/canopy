# Removing Canopy

Moving `Canopy.app` to the Trash removes the application bundle, but macOS keeps your saved history, preferences, Keychain items, and privacy permissions until you remove them.

You can delete **task history**, **notes about apps**, and **saved API keys** separately inside **Settings > Privacy** (each asks for its own confirmation), or remove everything manually using the list below.

## 1. Application bundles

- `/Applications/Canopy.app` (or wherever you placed `Canopy.app`)
- `/Applications/FieldNotes.app` (optional local test app, if installed)

Quit Canopy before deleting the app or its support files. If Open at login was enabled, turn it off in **Settings > General** or in **System Settings > General > Login Items & Extensions** first.

## 2. Files and folders on disk

All Canopy support files live under `~/Library/Application Support/Canopy/`, `~/Library/Logs/Canopy/`, and `~/Library/Preferences/`:

| Path | What it stores |
| --- | --- |
| `~/Library/Application Support/Canopy/Conversations/history.json` | Saved task and conversation history (plus temporary `.history.*` staging files) |
| `~/Library/Application Support/Canopy/RunHistory/receipts.json` | Saved run timings, unresolved effect records, `receipts.quarantine`, `.lock`, `.owner` (stays while Canopy is installed), and `.clear-original` |
| `~/Library/Application Support/Canopy/RunHistory/Previous History/` | Older history files that Canopy set aside. Only you can read them |
| `~/Library/Application Support/Canopy/Writer/` | Action lock (`owner.lock`), `receipts.json`, `comparison.key`, and `goals.sock` |
| `~/Library/Application Support/Canopy/Drafts/` | Temporary TextEdit drafts (`Draft-*.txt`) |
| `~/Library/Application Support/Canopy/Exports/` | Temporary PDF exports |
| `~/Library/Application Support/Canopy/Routines/routines.json` | Saved routines |
| `~/Library/Application Support/Canopy/Prompts/prompts.json` | Saved prompt entries |
| `~/Library/Application Support/Canopy/SpeechModels/` | Downloaded local Whisper speech models (`ggml-*.bin`, `.*.partial`, `.*.lock`) |
| `~/Library/Application Support/Canopy/readiness.json` | Redacted app readiness snapshot (no prompts, paths, keys, or screen content) |
| `~/Library/Application Support/Canopy/local-route-measurements.json` | Local model speed measurements |
| `~/Library/Logs/Canopy/brain.log` | Local helper process log |
| `~/Library/Preferences/dev.canopy.Canopy.plist` | macOS `UserDefaults` preferences file for `dev.canopy.Canopy` |

To remove all Canopy files, logs, and preferences after quitting Canopy:

```sh
rm -rf ~/Library/Application\ Support/Canopy
rm -rf ~/Library/Logs/Canopy
defaults delete dev.canopy.Canopy
```

> **Warning:** These `rm` and `defaults` commands **delete all saved history, notes, and settings for good** and cannot be undone. **Keychain items remain** in your login Keychain (`com.canopy.brain.apikeys` and `com.canopy.app-notes`) until you delete them separately in **Settings > Privacy** or in **Keychain Access**.

## 3. Settings (`UserDefaults` keys)

If you want to inspect or clear preferences individually instead of deleting `dev.canopy.Canopy.plist`, these `canopy.*` keys exist:

- **Onboarding and setup:** `canopy.preferences.v2`, `canopy.showPip`, `canopy.saveHistory`, `canopy.onboarding.v1`, `canopy.setup.completed`, `canopy.setup.draft.v1`, `canopy.roleRoutesJSON`, `canopy.inputPreferencesJSON`
- **Model and privacy choices:** `canopy.providerChain`, `canopy.preferredPlannerModel`, `canopy.plannerFallback`, `canopy.providerManagedPlannerModel`, `canopy.savedRouteDigest`, `canopy.integrationMode`, `canopy.localOnly`, `canopy.subscriptionAllowCloud`, `canopy.maxSpendUSD`, `canopy.autoStartBrain`
- **Safety and input:** `canopy.driveConsent`, `canopy.confirmations`, `canopy.cursorSpeed` (action pace: `Quick`, `Standard`, `Calm`; migrates legacy `Fast`, `Normal`, `Slow`), `canopy.pointerTolerance`, `canopy.permissionSignatures`
- **Voice, shortcut, Watch, and Advanced:** `canopy.voice.selection.v1`, `canopy.assistantGlobalShortcut`, `canopy.holdToTalk`, `canopy.claudeExternalAgentEnabled`, `canopy.pip.watchHints`

## 4. Keychain items

Canopy stores secrets in your macOS login Keychain under two service names:

| Keychain service | Accounts | What it stores |
| --- | --- | --- |
| `com.canopy.brain.apikeys` | `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, `OPENROUTER_API_KEY`, `CANOPY_DEXTER_KEY` | Saved model provider API keys |
| `com.canopy.app-notes` | `app-notes-v1` | Optional notes about apps |

You can delete these from **Settings > Privacy** (separate buttons for notes and API keys) or in the **Keychain Access** app by searching for `com.canopy.brain.apikeys` and `com.canopy.app-notes`.

## 5. macOS permissions and login items

macOS manages privacy permissions outside the app bundle. To revoke them:

1. **Open at login:** **System Settings > General > Login Items & Extensions** — remove Canopy if listed.
2. **Accessibility:** **System Settings > Privacy & Security > Accessibility** (or **System & App Protection Override** on macOS 27.3+) — remove or switch off Canopy.
3. **Screen Recording:** **System Settings > Privacy & Security > Screen Recording** (or **Screen & System Audio Recording** on macOS 15+) — remove or switch off Canopy.
4. **Microphone:** **System Settings > Privacy & Security > Microphone** — switch off Canopy.
5. **Speech Recognition:** **System Settings > Privacy & Security > Speech Recognition** — switch off Canopy (only present if Apple voice typing was used).
6. **Input Monitoring:** **System Settings > Privacy & Security > Input Monitoring** — switch off Canopy (only present if requested for takeover/stop monitoring).
7. **Camera:** **System Settings > Privacy & Security > Camera** — switch off Canopy if listed.

You can also reset all privacy grants for Canopy via Terminal:

```sh
tccutil reset All dev.canopy.Canopy
```
