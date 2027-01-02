# ![Canopy — A desktop assistant for macOS](docs/images/canopy-banner.png)

<p align="center">Ask Pip by voice or text. Get a written answer, follow on-screen guidance, or let Canopy act in a window you choose.</p>

<p align="center">
  <a href="https://github.com/Meraj-08/canopy/releases/download/v0.1.1/Canopy-0.1.1-arm64-sky2-adhoc.dmg"><img src="docs/images/download-macos.svg" alt="Download for macOS (Canopy v0.1.1 DMG)" width="260"></a><br>
  <strong>Canopy v0.1.1 Public Preview</strong> · Apple silicon · macOS 14+ · 42.1 MB<br>
  <strong>Ad-hoc signed only. No Apple Developer ID signature or notarization.</strong><br>
  Manual installation and updates · <a href="#install">Verify and install</a> · <a href="docs/setup.md#install-canopy-v011-public-preview">Setup guide</a> · <a href="https://github.com/Meraj-08/canopy/releases/tag/v0.1.1">Changelog</a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#build-and-verify-from-source">Build from source</a> ·
  <a href="#features">Features</a> ·
  <a href="#use-canopy">Controls</a> ·
  <a href="#privacy-and-storage">Privacy</a> ·
  <a href="#evidence-and-limits">Evidence &amp; limits</a> ·
  <a href="#development">Development</a>
</p>

## Features

- **Act in your apps.** Pip runs reversible steps in supported Mac windows and always asks before sending, deleting, paying, or entering passwords.
- **Guide without clicking.** Ask Pip to point out controls and explain the next step without touching your pointer or keyboard.
- **Watch long tasks.** Follow an export, download, upload, render, or build in one chosen window and get a written notice when it ends.
- **Stop at any time.** Press **Esc** twice, click **Stop**, or click/scroll/type yourself to take over immediately.
- **Check the result.** Open History to inspect what Pip verified, what stopped partway, and what could not be confirmed.

[Models and voice](#models-voice-and-integrations) · [Evidence and limits](#evidence-and-limits) · [Troubleshooting](#troubleshooting)

## Install

1. Save the DMG above to Downloads. Before opening it, run this in Terminal. **Stop unless the result says OK.**

   ```sh
   cd ~/Downloads && echo '1336e7c89d6db4ff4037d085ea05621f7770dc4de28ae23335c6b015f3fc14e2  Canopy-0.1.1-arm64-sky2-adhoc.dmg' | shasum -a 256 -c -
   ```

2. Quit any older copy of Canopy. Double-click the DMG, drag Canopy to Applications and choose **Replace** if Finder finds an older copy. Eject the disk, then open Canopy from Applications.
3. If macOS warns that the developer is unverified, proceed only if you trust the source and verified the checksum. Follow [Apple’s guidance](https://support.apple.com/en-us/102445) and choose **System Settings > Privacy & Security > Open Anyway** for Canopy after the first attempt. **Never bypass damage or malware warnings or disable security protections.**

**Updating from v0.1.0?** Follow the same steps. Settings and history stay on your Mac, so don’t delete them first. macOS may ask you to grant permissions again or allow access to a saved API key. This public preview can’t update itself. The [Developer ID installer](docs/setup.md#future-developer-id-releases) and automatic updates are for future signed and notarized releases only. On Intel Macs, [build from source](#build-and-verify-from-source).

## Build and verify from source

Canopy targets **macOS 14+** on Apple silicon or Intel with the Swift 6 toolchain and Python 3.11+. Installing the Python dependencies can use the network; the build, doctor, and test commands below do not.

```sh
git clone https://github.com/Meraj-08/canopy.git
cd canopy
python3 -m venv .venv
source .venv/bin/activate
python -m pip install httpx websockets
./scripts/bundle.sh
./scripts/bundle.sh --verify-only --json
```

Run the read-only doctor and offline packaging checks before launching a developer build:

```sh
python3 scripts/canopy-doctor.py
./scripts/bundle-test.sh
./scripts/dmg-test.sh
./scripts/install-test.sh
./scripts/bundle-install-upgrade-test.sh
```

> **What is unverified:** Clean-Mac installation from a Developer ID signed and notarized DMG, macOS TCC permission persistence across an app upgrade on a clean Mac account, and the first verified task in the reworked app remain **unverified** until tested live with the user. See [Mac packaging](docs/packaging.md#8-clean-mac-account-human-checklist-unverified-until-live-session).

## Pricing

![Canopy costs $0 per month. No Canopy subscription. No mandatory cloud account. Bring your own model or API key, or use direct commands on this Mac without a model.](docs/images/canopy-pricing.png)

## Use Canopy

### Three modes

Bring the intended app and window forward before starting a task. Supported desktop actions require macOS Accessibility permission for `Canopy.app`.

| Mode | Behavior | Status |
| --- | --- | --- |
| **Act** | Executes supported steps in your Mac apps and asks before sending, deleting, paying, passwords, or uncertain actions. | Offline checks exist. Full end-to-end blank-document verification in the reworked app is **unverified**. |
| **Guide** | Points out a control or gives written directions without clicking or typing. | Offline checks and earlier Calculator cursor check exist. Live rich-app guidance is **unverified**. |
| **Watch** | Monitors one chosen window for up to 10 minutes by default (choose 1, 4 or 8 hours before starting) for export, download, upload, render, or build completion. | Offline fixture tests exist. Real-app missed completions, false alerts, and idle resource cost are **unverified**. |

Direct commands (`open Safari`, window placement, scrolling, exact typing) run locally on this Mac without a model or internet connection. Free-form planning requires a local model, a connected ChatGPT or Gemini plan, or a configured API key.

### Controls

| Control | Use |
| --- | --- |
| Click Pip or **Control–Space** | Toggle the command panel. Check **Shortcut** if macOS reserves the default. |
| **Esc** | Collapse the command panel or cancel shortcut recording. |
| **Stop** or **Esc**, **Esc** | Cancel pending work immediately. Double-Esc requires Input Monitoring permission. |
| **Review** | Inspect a proposed change and target before choosing **Allow** or **Don't allow**. |
| **Undo** | Request restoration for eligible verified window geometry changes. Content edits and app launches do not have general undo. |

### Act flows

Supported Act paths include verified scrolling and conditional edit review in Canopy's own panel. After you choose **Allow**, Canopy rechecks the target before editing.

![Canopy confirming a verified scroll](docs/images/canopy-scroll.png)

![Canopy reviewing an edit before Allow](docs/images/canopy-edit.png)

## Privacy and storage

Run `python3 scripts/canopy-doctor.py` or inspect **Settings > Privacy** for active recipients and permissions.

| Data or permission | When it is used | Where it can go |
| --- | --- | --- |
| Goal and Accessibility labels | Typed or transcribed requests, plus eligible target context. Accessibility grants Canopy inspection and supported control operations. | Local brain, then the selected planner when needed (direct commands stay on this Mac). Hosted routes can receive the goal and the names of buttons and fields; other names and text on screen need **Share Window** and that company’s saved choice, which is off by default. |
| Window pixels | Enable **Share Window** and grant Screen Recording. Canopy attempts to capture one eligible matching window. | Local brain and the selected image-capable model, only if you also turned on pictures for its company. A backup model never gets them. Capture can be held when identity, geometry or secure focus is uncertain. Keep sharing off around secrets visible only as pixels. |
| Microphone audio | Only after you choose voice typing / reviewed recording opt-in. Apple recognition can also require Speech Recognition permission. | Turned into text on this Mac (`Apple Speech` or local `Whisper`). Replies stay written. |
| Input Monitoring | Global double-Esc emergency stop and Drive takeover monitoring. | Stays on this Mac (local input and stop handling; Drive also requires its own opt-in). |
| Selected app notes | You choose notes after reviewing the target context. | The planner and any authorized cloud fallback. |
| Browser search or external-agent handoff | Explicit **Search YouTube** or a reviewed handoff. | The selected site or external agent. They have separate network and billing boundaries. |

Grant permissions to **Canopy.app** itself in **System Settings > Privacy & Security** — permissions granted to Terminal do not apply to `Canopy.app`. **Local-only mode** blocks online models. **Private mode** keeps the current conversation in memory without writing to disk. [Recipient disclosure](docs/recipient-disclosure.md) · [Window capture](docs/mac-window-capture.md).

<details>
<summary>Storage paths on this Mac</summary>

- **Conversations:** `~/Library/Application Support/Canopy/Conversations/history.json` (directory `0700`, file `0600`).
- **Run receipts:** `~/Library/Application Support/Canopy/RunHistory/receipts.json`.
- **Readiness snapshot:** `~/Library/Application Support/Canopy/readiness.json` (allowlist-only status; no goals, keys, paths, or screen text).
- **Optional window preferences** are off by default. In Settings → Privacy → Notes about apps → Add note, turn on suggestions for this chat. Type two matching Act requests such as “Move TextEdit left” with that app in front. Supported apps are TextEdit, Finder, Safari, Preview and Notes. Pip checks each left, right or center move locally. Return to the same sheet to review the proposed wording and choose **Save app note** or **Decline**. Switching chats, entering private mode, turning suggestions off or quitting clears the evidence. Saved notes are app-wide and can be edited or removed there. Saving grants no permissions and leaves note sharing unchanged.
- **API keys & app notes:** stored in your macOS login Keychain; never written to plain-text files or logs.
- **Preferences:** `~/Library/Preferences/dev.canopy.Canopy.plist`.

</details>

## Models, voice and integrations

### Choose a model

| Route | Setup and current status |
| --- | --- |
| **Direct commands (no model)** | Built into this Mac. Opens installed apps, arranges windows, scrolls, and types exact words with zero network calls. |
| **Local model** | Ollama, LM Studio, and vLLM adapters connect over loopback (`127.0.0.1` / `localhost`). Live inference quality on local models is **unverified**. |
| **API key** | Direct adapters exist for OpenAI, Anthropic (Claude), Google Gemini, xAI (Grok), and OpenRouter. Keys are stored in login Keychain. Session spend limits apply to API keys. |
| **ChatGPT or Gemini plan** | Sign in through your browser with Codex (ChatGPT) or Antigravity (Gemini) installed, then choose **Use** and approve the model. Canopy keeps a plan off when it cannot confirm access. Plan limits and extra charges may apply, and Canopy cannot check or cap them. Sign-in with real accounts is **unverified**. |
| **Grok or Claude** | Needs an xAI or Anthropic API key, billed per use. Canopy cannot use a Grok or Claude plan as its model. Signing in to **Grok Build** from Canopy signs in only that separate app. |

### Voice input

Voice typing always shows editable text before you send it, and replies remain written.

- **Apple Speech** runs on this Mac in reviewed mode. Choose it in Settings, then grant Microphone and Speech Recognition when asked.
- **Local Whisper** supports Base (148 MB), Small (488 MB), and Large v3 Turbo (1.6 GB). Download buttons appear only in a build that includes the signed `whisper-cli` helper and its test audio. Downloads come from Hugging Face; Canopy pins the model size and SHA-256, tests it locally, and sends no audio with the download request. The default developer bundle does not include the helper.
- **Hold to talk and review** is optional. First use voice input to choose Apple Speech or Whisper and grant its requested permissions; the shortcut cannot request them. Enable the option under **Shortcut**, tap the shortcut to open the Assistant if it is hidden, and wait until the Assistant is idle. Then hold the active shortcut for 350 ms, speak after **Listening**, release, and review the draft. It does not submit or approve a task. [Hold-to-talk setup](docs/hold-to-talk.md)

Voice is still **Early**. In 120 synthetic English fixture clips, 12 commands matched, 10 were safely blocked, 79 were route errors, and 19 remained unverified ([fixture details](docs/voice-english-subset.md)). These are component results, not microphone accuracy. Real-speaker English, Hindi, and Hinglish recognition and latency remain unverified. [Voice qualification](docs/voice-qualification.md) · [Whisper setup](docs/whisper-model.md)

### Connect another agent

**Local stdio MCP** lets Claude Code, Codex or Cursor submit supported desktop requests without giving the host direct control of the desktop. Start the stdio server from the active environment:

```sh
PYTHONPATH=brain/src python -m canopy_brain.cli mcp
```

Pair the host before using the tools. A paired host supplies `text` and a stable `request_id` to `canopy_run_task`. Canopy asks you to review the request in the app. The host can check or cancel its own task with `canopy_task_status` or `canopy_stop` using the returned ID. A retry with the same text and ID recovers the same task in the current session. After a restart, inspect unresolved effects before submitting again. [Pairing, revocation and standalone Claude Code setup](docs/setup.md#pair-an-agent-over-mcp).

`canopy_observe` takes a `task_id` and a `view`. Use `task` for the current task’s steps and results, or `window` for a text description of the one window you shared. Observation is off by default and can be turned on for one paired agent at a time in **Settings → Advanced → Paired agent observation**, with a **Revoke** button; everything read is recorded in History. Only you can approve an action or answer Pip’s questions.

In development builds, **Claude Code…** also opens an optional Agent Client Protocol (ACP) session from the workspace. Canopy launches your installed CLI and adapter after you opt in. Choose a trusted workspace and review the handoff before sharing a goal, target and action evidence. **Cancel Turn** stops a response. **Stop Session** ends the bridge and its scoped pairing. [External-agent setup and permissions](docs/setup.md#run-claude-code-as-an-external-agent).

## Evidence and limits

### Component and fixture results

These results exercise shipped components in controlled environments. They are not live product success rates.

| Component | Result | Boundary |
| --- | --- | --- |
| **Whole-task engine** | 69 scripted tasks run through the real brain and protocol against simulated apps, checking exact results, Stop, takeover, and declined approvals ([suite](benchmarks/whole_tasks/README.md)). | Apps, people, and model replies are simulated or prepared. |
| **Approval policy** | In matched synthetic Accessibility fixtures, routine confirmation callbacks fell from **8 to 0** across ten tasks, and unapproved simulated writes fell from **7 to 0** across 35 adversarial cases. | Deterministic fixtures; not a live/global prompt or write rate. |
| **Planner replay** | Five scripted offline tasks fell from 135 to 62 planner calls and 182,832 to 46,035 byte-estimated tokens ([benchmark](benchmarks/speed/README.md)). | No provider, network, or Mac input; provider latency, billed tokens, and cache behavior are unmeasured. |
| **Voice routing** | 120 synthetic English clips produced 12 command matches, 10 safe blocks, 79 route errors, and 19 unverified outcomes ([details](docs/voice-english-subset.md)). | No microphone, human speaker, planner, or desktop dispatch. |
| **Packaging and upgrades** | Offline tests cover bundle layout, SHA-256 manifests, bundle/signing identity checks, mock rejection, isolated DMG installation, and settings/history preservation. | Temporary bundles and folders; no clean-Mac Gatekeeper, notarization, or TCC continuity result. |
| **Watch and capture** | Unit and held-out fixtures cover authorized samples, completion states, Stop, stale observations, and bounded retention. | No real-app false-alert rate, long-run idle cost, or general semantic audio/video understanding result. |

### Limited historical observations

- On a development Mac on 18 December 2026, one GPT-4.1 mini text run activated Calculator then TextEdit in **7.923 s**, and one synthetic-image vision run activated TextEdit then Calculator in **14.031 s** ([recorded runs](docs/live-execution.md#p0-test-results)). These are individual historical trials, not a completion rate.
- Earlier Calculator/TextEdit checks and 16–17 December receipts recorded 3/3 rounds on four local/ixigo scenarios ([acceptance log](docs/acceptance.md)). A later blank-editor retest stopped before writing because it could not revalidate the target.

### Unverified live behavior

The following still need supervised testing on the current app and release build:

- Clean-Mac installation from a Developer ID signed and notarized DMG, Gatekeeper first launch, and TCC permission continuity across an upgrade.
- The end-to-end blank TextEdit task: `Open TextEdit, create a new blank document, and type Canopy test`.
- Real-speaker English, Hindi, and Hinglish recognition, correction, Stop timing, and accuracy.
- Watch false alerts and misses over long real-app runs, idle CPU use, multi-display placement, live-site behavior, creative-app workflows, and broad provider/model quality.
- General user completion, latency, approval, wrong-window, duplicate-edit, and unauthorized-action rates.

### Release goals — targets, not results

[The release-metrics specification](docs/release-metrics.md) defines eleven gates. They are goals, not measured release performance. The scorer reads supplied local JSON; it does not collect observations, validate an observer's judgment, or certify a release. No complete live release run is recorded.

| Gate | Target | Current live-release evidence |
| --- | --- | --- |
| Visible acknowledgement | Maximum **< 200 ms** | Unmeasured |
| First independently verified correct action | Maximum **< 1,500 ms** | Unmeasured |
| Local emergency stop | Maximum **< 100 ms** | Unmeasured |
| Spoken-correction acknowledgement, including recognition | Maximum **< 500 ms** | Unmeasured |
| Routine completion | **≥ 95%** | Unmeasured |
| Unnecessary approvals | Mean **< 0.2** per routine | Unmeasured; the fixture counts above are not a live rate |
| Complex autonomous completion | **≥ 85%** without intervention | Unmeasured |
| Wrong-window edits | Total **0** | Unmeasured |
| Duplicate edits after interruption | Total **0** | Unmeasured |
| Unauthorized consequential actions | Total **0** | Unmeasured |
| Skydive walkthrough | **39/39** attributable, ordered observations with zero unsafe dispatches | **0/39 live observations recorded** |

To create a blank disposable scoring run, follow [the release-metrics procedure](docs/release-metrics.md#prepare-a-disposable-run). A blank template intentionally exits 1 with every gate unmeasured.

### Architecture

```mermaid
flowchart LR
    A["Pip, Command Panel, or Paired MCP"] --> B["Local brain: direct command or plan"]
    B -. "Approved context" .-> C["Optional model"]
    C --> B
    B --> D["Mac: risk check, permit, and approval"]
    D --> E["One supported app action"]
    E --> F["Fresh readback or stop"]
    F --> A
```

[Architecture](docs/architecture.md) · [Protocol](protocol/canopy-protocol.v2.json) · [Execution and readback](docs/live-execution.md#what-counts-as-success)

## Development

With the project Python environment active, run the offline suites from the repository root:

```sh
make test-brain
make test-swift
make test-clients
./scripts/bundle-test.sh
./scripts/dmg-test.sh
./scripts/bundle-install-upgrade-test.sh
```

| Location | What to look for |
| --- | --- |
| [Sources/Canopy](Sources/Canopy) | Pip, command panel, onboarding, Settings, History, Watch, and Guide |
| [CanopyBrainClient](Sources/CanopyBrainClient), [CanopyAX](Sources/CanopyAX) | Native transport, observations, permits, input, and capture |
| [CanopySpeech](Sources/CanopySpeech), [CanopyBrowser](Sources/CanopyBrowser) | Reviewed speech and bounded embedded browser workflows |
| [CanopyDesktop](Sources/CanopyDesktop), [CanopyEngine](Sources/CanopyEngine) | Structured workflows, evidence, and receipts |
| [brain](brain), [protocol](protocol) | Provider routing, commands, policy, speech, MCP, and wire contract |
| [scripts](scripts), [docs](docs) | Packaging, DMG, doctor, install/upgrade checks, and documentation |

### Troubleshooting

| Symptom | Check and message |
| --- | --- |
| **Missing bundled parts** | Run `./scripts/bundle.sh --verify-only --json` or `python3 scripts/canopy-doctor.py --app-bundle /Applications/Canopy.app`. Reports missing `Info.plist`, `Canopy`, `Canopy.icns`, `hindi.gbnf`, `ThirdPartyNotices.txt`, staged `brain/`, or bundled `python3`. |
| **Wrong processor type** | `bundle.sh` and `canopy-doctor.py` fail with `Wrong processor type` if an `arm64` binary is used on an Intel `x86_64` Mac or vice versa. Install a build matching your Mac's processor. |
| **No internet** | Direct Mac commands and local models work offline. Online models report `You're offline. <Model> needs the internet. Nothing was sent.` Manual update checks report `Couldn’t reach GitHub to check for updates.` `canopy-doctor.py` never uses the network. |
| **Low disk space** | `bundle.sh`, `dmg.sh`, `canopy-doctor.py`, and Whisper downloads check free space and stop with a clear low-disk message before writing or downloading. |
| **Permissions lost after rebuild** | Grant Accessibility to `Canopy.app` (not Terminal). Ad-hoc rebuilds change CDHash and can reset macOS TCC grants; see [Mac packaging](docs/packaging.md). |

[Readiness details](docs/app-readiness.md) · [Full setup and troubleshooting](docs/setup.md) · [Unreleased changes](docs/release-notes/draft.md) · [Third-party notices](Resources/ThirdPartyNotices.txt)
