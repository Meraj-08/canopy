<p align="center">
  <img src="Resources/CanopyIcon.png" width="174" height="174" alt="Pip, Canopy’s peach cloud companion, on the blue macOS app icon">
</p>

<h1 align="center">Canopy</h1>

<p align="center"><strong>A little cloud for getting things done on your Mac.</strong></p>
<p align="center">Type or speak to Pip. Get a written reply, see where to click, or let Canopy take a supported step you authorize.</p>
<p align="center">
  <a href="#try-it-offline">Try it offline</a> ·
  <a href="#how-canopy-helps">Modes &amp; Workspace</a> ·
  <a href="#privacy-and-control">Privacy &amp; control</a> ·
  <a href="#connect-an-agent">Agent setup</a>
</p>

## Try it offline

With Python 3.11+ and `httpx` and `websockets` already installed, run this from the checkout:

```sh
make demo
```

The terminal demo previews a Hindi Calculator request and runs a scripted guide example. It uses no account, API key, network, microphone, screen capture, or desktop input. [Set up Python dependencies and build from source](docs/setup.md#quick-start).

**Your first minute in the Mac app.** After building on macOS 14+ with Swift 6, open `dist/Canopy.app`. In Setup, try **Practice with Pip** on the sample note or open **More practice tools and troubleshooting → Preview a request locally** for a simulation. Then click Pip or press **Control–Space**, select **Dry run**, type `scroll down`, and choose **Preview goal**. Keep the demo route and media sharing off for the offline trial. If macOS uses the shortcut, check **Shortcut** in the leaf menu.

## How Canopy helps

| Mode | What Pip does |
| --- | --- |
| **Dry run** | Previews a goal without posting desktop input. |
| **Guide** | Points out supported controls so you can operate them yourself. |
| **Background** | Acts on supported controls in the selected app through macOS Accessibility. |
| **Drive** | Can change focus and use mouse and keyboard input. Requires explicit opt-in and a working input monitor. |

**Voice in, written replies out.** Use **Voice input → Record**, address Canopy in English or Hindi, then choose **Review transcript**. Edit the draft before submitting it. Continuous listening is a separate opt-in. Speech availability depends on the configured recognizer. [Voice setup and qualification](docs/voice-qualification.md).

**Open Workspace** from the panel or Dock menu for conversations, saved prompts, task history, and saved receipts. Step outcomes show what Canopy verified and where you need to inspect the target. Private mode keeps the chat in memory. [Workspace and storage controls](docs/connected-canopy.md#continue-in-the-workspace).

## Privacy and control

- **Choose what to share.** Microphone capture and **Share Window** are separate opt-ins. Grant only the macOS permissions you need to Canopy itself. Accessibility enables supported app controls, Screen Recording enables window capture, and Input Monitoring supports interruption. See the active target, grants and recipients in **Settings → Diagnostics & data recipients**.
- **Choose where it goes.** A hosted planner may receive your request, sanitized Accessibility labels and a shared window image. Cloud speech recognition can send audio to its provider. **Local-only** blocks cloud routing and remote speech recognition. Dry run controls desktop input, and Workspace private mode controls conversation storage. [Data and retention details](docs/connected-canopy.md#know-what-is-saved-and-shared).
- **Review before changes.** Canopy rechecks the authorized target before acting. Supported proposed edits wait for approval and stop on decline, expiry or a changed target. Handle sends, payments and deletions yourself. **Stop** cancels pending work. **Esc twice** also stops it when the input monitor is available. Inspect the target if input was already dispatched. [Execution and review details](docs/live-execution.md).
- **Control planner spend.** Settings exposes the session BudgetGuard cap, cloud consent and provider chain. Provider API keys saved in the app go to macOS Keychain. External agents have their own billing and tool permissions.

## Connect an agent

- [Claude Code, Codex or Cursor via local stdio MCP](docs/setup.md#pair-an-agent-over-mcp). Unpaired requests simulate. Paired desktop requests require local Canopy approval.
- [Standalone Claude Code pairing walkthrough](docs/setup.md#pair-standalone-claude-code-over-stdio).
- [Optional Claude Code session and reviewed handoff](docs/setup.md#run-claude-code-as-an-external-agent). Enable it explicitly, choose a trusted workspace, and review what you share.
- [Planner chain and failover setup](docs/setup.md#configure-a-planner-chain).

## Compare desktop assistants

Public documentation checked **20 December 2026**. “Unverified” means the cited material did not establish the feature.

| Product | Desktop | Guidance and actions | Demo without an account |
| --- | --- | --- | --- |
| **Canopy** | macOS 14+, source build | English and Hindi input with written replies, Guide, and scoped desktop actions | Offline terminal demo and local Setup preview |
| **[OpenAI Skydive](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows)** | ChatGPT on macOS 26+ and Windows | Voice or typed requests, on-screen pointers and text, and desktop actions with permission | Unverified |
| **[HeyClicky](https://www.heyclicky.com/for-mac)** | macOS 14.2+ and Windows | Voice or typed chat, on-screen drawings, dictation, and agents with app integrations | Unverified |
| **[Freefall](https://github.com/walidboulanouar/freefall/releases/tag/v0.3.0)** | macOS 14+ on Apple silicon, Windows and Linux previews | Guide overlays, Background and Drive, and optional Live voice | Scripted offline demo |

[OpenAI launch announcement](https://openai.com/index/meet-skydive/) · [HeyClicky changelog](https://www.heyclicky.com/changelog) · [Freefall project docs](https://github.com/walidboulanouar/freefall/blob/main/README.md)

## Status and limits

This README describes the Mac app on `main`. The default demo planner cannot turn a generated plan into real desktop input. Supported built-in commands can act in Background or Drive when the target and permissions allow it. Free-form planning needs a configured provider. App support depends on the controls Canopy can observe and verify.

Real-device voice acceptance, clean-Mac distribution, and broad cross-app coverage are still qualification work. The [voice-gap handling](https://github.com/Meraj-08/canopy/pull/7) and [reply protocol cleanup](https://github.com/Meraj-08/canopy/pull/8) drafts are tracked separately from the current app behavior.

[Build and test](docs/setup.md#quick-start) · [Architecture](docs/architecture.md) · [Packaging](docs/packaging.md) · [Live execution evidence](docs/live-execution.md) · [Comparison methodology](docs/benchmark.md)
