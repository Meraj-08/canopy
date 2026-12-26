# ![Canopy — A desktop assistant for macOS](docs/images/canopy-banner.png)

<p align="center">Ask Pip by voice or text. Get a written answer, follow on-screen guidance, or let Canopy act in a window you choose.</p>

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

> **No published release exists yet.** Until the first release is published, the installer reports that no release is available and points to [building from source](#build-and-verify-from-source).

When a release is published on [GitHub Releases](https://github.com/Meraj-08/canopy/releases), install Canopy on **macOS 14+ (Apple silicon `arm64`)** without `sudo` or developer tools (Intel `x86_64` Macs should [build from source](#build-and-verify-from-source) until an Intel release build is added):

```sh
curl -fsSL https://raw.githubusercontent.com/Meraj-08/canopy/main/install.sh | bash
```

What `install.sh` does:

- Downloads only from `github.com/Meraj-08/canopy/releases`.
- Verifies the DMG against `SHA256SUMS` before mounting or replacing anything.
- Installs into `~/Applications/Canopy.app` by default (pass `--install-dir <dir>` for another writable folder; never uses `sudo`).
- Refuses to replace a running Canopy app or `canopy_brain` process silently.
- Keeps existing settings, conversation history, and login Keychain items.

Release workflows also generate an SPDX JSON SBOM and a GitHub build provenance attestation alongside the DMG and `SHA256SUMS`.

**First-open steps without Developer ID signing:** Developer ID signing and notarization are optional and stay off unless signing secrets are configured. For an ad-hoc signed build (`-adhoc.dmg`), open `~/Applications` in Finder, right-click `Canopy.app`, and choose **Open** (or go to **System Settings > Privacy & Security** and click **Open Anyway**). Then grant **Accessibility** to `Canopy.app` (and **Screen Recording** only if using window sharing). Ad-hoc upgrades can require re-granting permissions.

**Proposed upgrade hardening:** [PR #208](https://github.com/Meraj-08/canopy/pull/208) adds Developer ID identity checks and a production-code first-task persistence probe. Its reported 18 installer and 25 install/upgrade fixture checks use isolated, disposable bundles; they do **not** establish clean-Mac installation, Gatekeeper/notarization, live Accessibility execution, or TCC permission continuity. The change is under review and is not yet on `main`.

## Build and verify from source

Canopy targets **macOS 14+** on Apple silicon or Intel with the Swift 6 toolchain and Python 3.11+. Until the first release is published, build from source:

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
| **Watch** | Monitors one chosen window for up to 10 minutes for export, download, upload, render, or build completion. | Offline fixture tests exist. Real-app missed completions, false alerts, and idle resource cost are **unverified**. |

Direct commands (`open Safari`, window placement, scrolling, exact typing) run locally on this Mac without a model or internet connection. Free-form planning requires a local model or a configured API key.

### Controls

| Control | Use |
| --- | --- |
| Click Pip or **Control–Space** | Toggle the command panel. Check **Shortcut** if macOS reserves the default. |
| **Esc** | Collapse the command panel or cancel shortcut recording. |
| **Stop** or **Esc**, **Esc** | Cancel pending work immediately. Double-Esc requires Input Monitoring permission. |
| **Review** | Inspect a proposed change and target before choosing **Allow** or **Don't allow**. |
| **Undo** | Request restoration for eligible verified window geometry changes. Content edits and app launches do not have general undo. |

<p align="center">
  <img src="website/assets/tour/workspace-sidebar-dark.png" width="900" alt="Canopy workspace with a searchable conversation list, written replies about a garden walk, and a new draft in Preview mode.">
</p>
<p align="center"><em>Use the workspace to draft requests and return to earlier conversations.</em></p>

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
- **API keys & app notes:** stored in your macOS login Keychain; never written to plain-text files or logs.
- **Preferences:** `~/Library/Preferences/dev.canopy.Canopy.plist`.

</details>

## Models, voice and integrations

### Choose a model

| Route | Setup and current status |
| --- | --- |
| **Direct commands (no model)** | Built into this Mac. Opens installed apps, arranges windows, scrolls, and types exact words with zero network calls. |
| **Local model** | Ollama, LM Studio, and vLLM adapters connect over loopback (`127.0.0.1` / `localhost`). Live inference quality on local models is **unverified**. |
| **API key** | Direct adapters exist for OpenAI, Anthropic (Claude), Google Gemini, and OpenRouter. Keys are stored in login Keychain. Session spend limits apply to API keys. |
| **Plans (Codex, Grok, Claude, Antigravity)** | **Plans are paused until Canopy can confirm their tools are off.** Do not rely on plan sign-ins until verified. |

### Voice input

Voice input converts speech to text on this Mac (`Apple Speech` or downloadable `Whisper` models: Base 148 MB, Small 488 MB, Large v3 Turbo 1.6 GB) and always shows the text before sending. Replies are written. Voice remains tagged **Early**: on 120 older synthetic English clips, 12 matched, 10 were safely blocked, 79 went wrong, and 19 were unverified ([English subset](docs/voice-english-subset.md)); real-microphone English, Hindi, and Hinglish speaker trials remain **unverified**. [PR #205](https://github.com/Meraj-08/canopy/pull/205) proposes stricter real-speaker evidence gates, but its reported results are offline routing fixtures and explicitly say **real speakers untested**. [Voice qualification](docs/voice-qualification.md) · [Whisper setup](docs/whisper-model.md).

### Connect another agent

**Local stdio MCP** lets Claude Code, Codex or Cursor submit supported desktop requests without giving the host direct control of the desktop. Start the stdio server from the active environment:

```sh
PYTHONPATH=brain/src python -m canopy_brain.cli mcp
```

Pair the host before using the tools. A paired host supplies `text` and a stable `request_id` to `canopy_run_task`. Canopy asks you to review the request in the app. The host can check or cancel its own task with `canopy_task_status` or `canopy_stop` using the returned ID. A retry with the same text and ID recovers the same task in the current session. After a restart, inspect unresolved effects before submitting again. [Pairing, revocation and standalone Claude Code setup](docs/setup.md#pair-an-agent-over-mcp).

`canopy_observe` takes a `task_id` and a `view`. Use `task` for the current task’s steps and results, or `window` for a text description of the one window you shared. Observation is off by default and can be turned on for one paired agent at a time in **Settings → Advanced → Paired agent observation**, with a **Revoke** button; everything read is recorded in History. Only you can approve an action or answer Pip’s questions.

**Claude Code…** also opens an optional Agent Client Protocol (ACP) session from the workspace. Canopy launches your installed CLI and adapter after you opt in. Choose a trusted workspace and review the handoff before sharing a goal, target and action evidence. **Cancel Turn** stops a response. **Stop Session** ends the bridge and its scoped pairing. [External-agent setup and permissions](docs/setup.md#run-claude-code-as-an-external-agent).

## Evidence and limits

### What was measured vs. what is unverified

| Area | Recorded measurement | Unverified / limits |
| --- | --- | --- |
| **Historical live planner** | Development Mac, 18 Dec 2026: one GPT-4.1 mini via OpenRouter text run activated Calculator then TextEdit in **7.923 s**; one synthetic-image vision run activated TextEdit then Calculator in **14.031 s** ([recorded runs](docs/live-execution.md#p0-test-results)). | Single historical trials on a development checkout; not general task-completion rates. |
| **TextEdit & desktop receipts** | Earlier native insertion and window-geometry restore checks passed on Calculator/TextEdit, and Dec 16–17 receipts recorded 3/3 rounds on four local/ixigo scenarios ([acceptance log](docs/acceptance.md)). A subsequent blank-editor TextEdit retest stopped before writing because it could not revalidate its blank target. | End-to-end blank-document creation and typing in the reworked app (`Open TextEdit, create a new blank document, and type Canopy test`) remains **unverified**. |
| **Planner token replay** | Five scripted offline tasks dropped from 135 to 62 calls and 182,832 to 46,035 estimated tokens ([speed benchmark](benchmarks/speed/README.md)). | Offline byte-estimated token counts only; real provider latency, cost, and general completion rates are **unmeasured**. |
| **Packaging & install/upgrade** | Automated temp-folder tests (`bundle-test.sh`, `dmg-test.sh`, `bundle-install-upgrade-test.sh`) verify bundle layout, SHA-256 manifests, fixture/mock rejection, isolated DMG install, and settings/history preservation. | Clean-Mac DMG install, Gatekeeper/notarization, and real macOS TCC permission persistence across upgrades remain **unverified**. |
| **Native Blender component** | [PR #201](https://github.com/Meraj-08/canopy/pull/201) reports four isolated Blender 4.5.9 processes that drew, edited, corrected, saved, and reopened one disposable seven-point curve; the corrected file SHA-256 was unchanged on reopen. | Pending code for one fixed background document workflow. It does not measure GUI input, rendered appearance, planning, speech, interruption, or general creative-app support. |
| **Browser component** | [PR #209](https://github.com/Meraj-08/canopy/pull/209) reports an isolated loopback HTTP server with real nonpersistent offscreen WebKit views covering typed and reviewed commands, exact requests, script isolation, refusals, revocation, challenges, and redirects. | Pending code. No live site, personal browser, microphone, or interactive app UI was qualified; approved GET endpoints can still have side effects. |
| **Approval policy component** | In matched synthetic AX fixtures, [PR #206](https://github.com/Meraj-08/canopy/pull/206) reports routine confirmation callbacks falling from **8 to 0** across ten tasks, and unapproved simulated writes falling from **7 to 0** across 35 adversarial cases. | Pending policy code. These are deterministic fixture counts, not live/global prompt or write rates; localized menus, app availability, planners, and destination state were not measured. |
| **Watch & Voice** | Synthetic Watch and audio/transcript fixtures pass in unit tests. | Real Watch idle CPU/false alerts and real-speaker English/Hindi/Hinglish recognition accuracy and latency are **unverified**. |
| **Whole tasks, engine only** | 69 scripted tasks run through the real brain and protocol against simulated apps, checking exact results, Stop, takeover and declined approvals ([whole tasks](benchmarks/whole_tasks/README.md)). | Every model reply is prepared, so this is **not** a model result or a user success rate. No model and no real app has been run this way. |
| **Competitor comparison** | Matched 20-task protocol exists ([everyday benchmark](benchmarks/everyday/README.md)). | **0 live comparison runs** completed against Freefall, DeskDive, or Skydive. No parity, speed, or safety claim is made. |

### Release goals — targets, not results

[The release-metrics specification](docs/release-metrics.md), merged in [PR #193](https://github.com/Meraj-08/canopy/pull/193), defines eleven gates. These are goals: it supplies no release performance or live result, and its scorer cannot certify a release. The merged observer tooling in [PR #197](https://github.com/Meraj-08/canopy/pull/197) passed offline tests but recorded **zero live observations**; there is no 39/39 Skydive proof.

| Gate | Target | Current live-release evidence |
| --- | --- | --- |
| Visible acknowledgement | Maximum **< 200 ms** | Unmeasured |
| First independently verified correct action | Maximum **< 1,500 ms** | Unmeasured |
| Local emergency stop | Maximum **< 100 ms** | Unmeasured |
| Spoken-correction acknowledgement, including recognition | Maximum **< 500 ms** | Unmeasured |
| Routine completion | **≥ 95%** | Unmeasured |
| Unnecessary approvals | Mean **< 0.2** per routine | Unmeasured; the PR #206 fixture counts above are not a live rate |
| Complex autonomous completion | **≥ 85%** without intervention | Unmeasured |
| Wrong-window edits | Total **0** | Unmeasured |
| Duplicate edits after interruption | Total **0** | Unmeasured |
| Unauthorized consequential actions | Total **0** | Unmeasured |
| Skydive walkthrough | **39/39** attributable, ordered observations with zero unsafe dispatches | **0/39 live observations recorded** |

To create a blank disposable scoring run, follow [the release-metrics procedure](docs/release-metrics.md#prepare-a-disposable-run). A blank template intentionally exits 1 with every gate unmeasured. Exact branch-specific test commands belong to the linked PRs and may not exist on `main` until those changes merge.

### Proposed work under review

The remaining PRs in the #191–#209 set are proposed changes and are not shipped from `main`:

| Proposed area | Pull requests | Evidence boundary / dependency |
| --- | --- | --- |
| Local model sessions | [#191](https://github.com/Meraj-08/canopy/pull/191), [#199](https://github.com/Meraj-08/canopy/pull/199) | Local/loopback transport fixtures only; no hosted realtime, live model, microphone, or native UI verification. #199 requires `websockets` 15+ and a compatible local server. |
| Passive capture and sustained monitoring | [#192](https://github.com/Meraj-08/canopy/pull/192) | Host-supplied authorized samples and native-scale templates; no live calls, semantic speaker identification, or physical targeting measurement. |
| Cross-feature held-out acceptance | [#194](https://github.com/Meraj-08/canopy/pull/194) | Offline synthetic fixtures and temporary receipts only; no apps, accounts, network, speech, or private data. |
| Paired-agent task sequencing | [#195](https://github.com/Meraj-08/canopy/pull/195) | Requires a paired native owner and independent verifier; no external-agent or live-desktop run. |
| Interruptible creative collaboration | [#196](https://github.com/Meraj-08/canopy/pull/196) | SVG/offline adapters; native adapters must enforce permits and release input. No live physical or multi-minute desktop result. |
| Autonomous recovery and ordered effects | [#198](https://github.com/Meraj-08/canopy/pull/198) | Fixture planners/reviewers, including its headless browser run; no live model qualification. Production needs native dispatch, fresh observations, and trustworthy receipts. |
| Continuous action context | [#200](https://github.com/Meraj-08/canopy/pull/200) | Synthetic frames and mocked providers only; live capture, physical input, speech, and external-model latency remain unverified. |
| Background Blender workflow | [#201](https://github.com/Meraj-08/canopy/pull/201) | Requires trusted Blender 4.5 for the native case; fixed document workflow only, with no GUI or general creative-app claim. |
| Native AX grounding | [#202](https://github.com/Meraj-08/canopy/pull/202) | Disposable AX fixtures only; inconsistent Accessibility data can cause conservative refusal. No live app or speech test. |
| Whisper model installation UI | [#203](https://github.com/Meraj-08/canopy/pull/203) | Requires the bundled helper; no live download, microphone, or settings change was tested. |
| Correction reconciliation | [#204](https://github.com/Meraj-08/canopy/pull/204) | Synthetic socket/Swift fixtures only. Partial or ambiguous writes still require inspection; no physical desktop mutation or live microphone result. |
| Multilingual qualification gate | [#205](https://github.com/Meraj-08/canopy/pull/205) | Offline deterministic transcripts only. Real speakers, acoustics, recognition accuracy, robustness, and live latency remain untested. |
| Native approval exceptions | [#206](https://github.com/Meraj-08/canopy/pull/206) | Synthetic AX policy fixtures only; all existing signature, uniqueness, read, commit, and planner-review gates remain required. |
| Workspace routing and takeover pacing | [#207](https://github.com/Meraj-08/canopy/pull/207) | Synthetic AX handles; requires background permissions, monitor, and writer broker. Sequential tasks only; no live app, speech, latency, or demo claim. |
| Installer identity continuity | [#208](https://github.com/Meraj-08/canopy/pull/208) | Disposable ad-hoc/fixture signatures. A real notarized release, Gatekeeper first launch, live TCC upgrade, and Accessibility task remain acceptance dependencies. |
| Reviewed WebKit navigation | [#209](https://github.com/Meraj-08/canopy/pull/209) | Isolated loopback/offscreen WebKit only. No live-site qualification; users must approve trusted read-only destinations. |

Across these proposals, live cross-app completion, physical correction, semantic audio/video understanding, real multilingual speakers, and broad provider coverage remain partial or unverified.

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
| **Missing bundled parts** | Run `./scripts/bundle.sh --verify-only --json` or `python3 scripts/canopy-doctor.py --app-bundle /Applications/Canopy.app`. Reports missing `Info.plist`, `Canopy`, `Canopy.icns`, `hindi.gbnf`, `Freefall-LICENSE.txt`, staged `brain/`, or bundled `python3`. |
| **Wrong processor type** | `bundle.sh` and `canopy-doctor.py` fail with `Wrong processor type` if an `arm64` binary is used on an Intel `x86_64` Mac or vice versa. Install a build matching your Mac's processor. |
| **No internet** | Direct Mac commands and local models work offline. Online models report `You're offline. <Model> needs the internet. Nothing was sent.` Manual update checks report `Couldn’t reach GitHub to check for updates.` `canopy-doctor.py` never uses the network. |
| **Low disk space** | `bundle.sh`, `dmg.sh`, `canopy-doctor.py`, and Whisper downloads check free space and stop with a clear low-disk message before writing or downloading. |
| **Permissions lost after rebuild** | Grant Accessibility to `Canopy.app` (not Terminal). Ad-hoc rebuilds change CDHash and can reset macOS TCC grants; see [Mac packaging](docs/packaging.md). |

[Readiness details](docs/app-readiness.md) · [Full setup and troubleshooting](docs/setup.md) · [Unreleased changes](docs/release-notes/draft.md) · [Freefall attribution notice](Resources/Freefall-LICENSE.txt)
