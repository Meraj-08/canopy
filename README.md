# Canopy v2.0

Canopy is a macOS desktop agent with a Swift client, a Python decision service and an MCP interface. It supports local English and Hindi text shortcuts, optional speech recognition and a bounded execution loop.

[Live execution and test results](docs/live-execution.md) · [Freefall engineering review](docs/freefall.md) · [Skydive benchmark plan](docs/benchmark.md)

## Current status

The local Mac client can open and verify named applications, issue signed Accessibility actions and report missing evidence. A general planner can choose a fresh action after each verified result. The default demo provider cannot mutate the desktop through model-generated plans.

GPT-4.1 mini completed two-app activation from text and from a randomized image on the development Mac. A separate native test verified TextEdit window placement, undo, English and Hindi insertion and selection while Calculator was frontmost. A later helper rebuild could not revalidate the draft in the interactive approval test. [P0 results and reproduction steps](docs/live-execution.md#p0-test-results) distinguish the passing runs from the remaining gaps. A matched Freefall comparison is still pending.

## Quick Start

```sh
# From the repository root with Python 3.11 or newer
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install httpx websockets

# 1. Run the offline demo
make demo

# 2. Run all Canopy Brain unit & WebSocket integration tests
make test-brain

# 3. Build & test the native Swift 6 macOS app (macOS 14+, Swift 6)
./scripts/bundle.sh
make test-swift
open dist/Canopy.app
```

### Use the floating assistant

Canopy opens as a peach cloud at the top center of the display under the pointer. Click the cloud or press **Control–Space** to expand it. If macOS reserves that combination, check **Shortcut** in the leaf menu for the active shortcut. You can select another combination or turn it off.

1. Leave **Dry run** selected. Type `scroll down` in **Describe a goal** and choose **Preview goal**. The panel collapses while the request runs. A preview leaves the desktop unchanged.
2. For voice input, choose **Voice input** and **Record**. Say “Canopy” followed by your request, then choose **Review transcript**. Check the text and submit it yourself. Opening the assistant does not start recording.
3. **Stop** interrupts a run. Check the target if an action was already underway. Escape collapses the editor. **Hide Assistant** in the leaf menu also stops activity and clears the draft. Click Canopy in the Dock to bring it back. Choose **Open Workspace** from the Dock menu for saved prompts and history.

**Guide** can point out controls without operating them. Guide, Background and Drive need an accessible window in a foreground app outside Canopy. Bring that window forward first, expand the cloud and check the mode before submitting. **Background** stays with the selected app. **Drive** can change focus and requires consent in Settings and a working input monitor. Both modes use **Run goal** and can change the desktop. macOS Accessibility access is needed for controls such as scrollbars. A rebuild signed ad hoc can require renewed permission.

The default `fake:demo` planner cannot operate the desktop through generated plans. Built-in commands such as `scroll down` can still perform real actions in Background or Drive when a supported control is available. Free-form planning needs a configured provider. Keep **Start local Canopy Brain automatically** enabled and the app in this checkout's `dist` directory so it can find `brain/src` and `.venv`.

To check local dispatch without controlling another app, run the following from the repository root. The test uses an authenticated loopback connection to the Python brain and a windowless AppKit scrollbar. It checks both preview and signed Background dispatch without using desktop permissions, audio, or an account.

```sh
CANOPY_TEST_BRAIN_PYTHON="$PWD/.venv/bin/python3" swift test --jobs 1 --filter AssistantDispatchTests
```

### Use Canopy from Claude Code, Codex, or Cursor (MCP)

```sh
# Start Canopy MCP server over stdio
PYTHONPATH=brain/src python3 -m canopy_brain.cli mcp
```

Without pairing, `canopy_run_task` is a local simulation. `canopy_observe` and `canopy_budget` describe that simulation only.

For local pairing, generate a distinct random token for each host (for example, 32 random bytes encoded as hex). Give only that host the token via its stdio server’s `CANOPY_MCP_TOKEN` environment variable. Launch the Mac app with `CANOPY_MCP_PAIRS` set to the comma-separated lowercase SHA-256 hex digests of the exact token strings, excluding any trailing newline. Remove a digest and restart the app to revoke access. Keep tokens out of tool arguments and logs.

Paired hosts submit `text` and a stable `request_id` through `canopy_run_task`. Canopy asks locally before running in the selected mode. Retry with identical text and ID to recover the same opaque `task_id`. Changing the text conflicts. Use `canopy_task_status` or `canopy_stop` with that task ID. Only the originating host can look up or cancel the task. Busy requests are never queued. After a restart, inspect unresolved work manually before requesting another occurrence.

### Pair standalone Claude Code with Canopy over stdio

Use this path when you run Claude Code yourself. It requires a trusted Canopy checkout, the virtual environment and the built app from Quick Start. It does not start an ACP session, sign in, or access a hosted Claude service. No Canopy external-agent opt-in is needed.

Quit any running Canopy instance. From the Canopy repository root, start the native owner with the digest printed by the launcher. Keep the terminal open.

```sh
root="$PWD"
digest="$("$root/.venv/bin/python3" -I "$root/scripts/claude-mcp.py" --init)" &&
  CANOPY_MCP_PAIRS="$digest" "$root/dist/Canopy.app/Contents/MacOS/Canopy"
```

In a second terminal at the same repository root, check for `"native": "available"`. Then register the server in the trusted project where you use Claude Code. Change directory after setting `root` if that is a different project.

```sh
root="$PWD"
"$root/.venv/bin/python3" -I "$root/scripts/claude-mcp.py" --status
claude mcp add --scope local --transport stdio canopy -- "$root/.venv/bin/python3" -I "$root/scripts/claude-mcp.py"
```

Verify the server and its three paired tools in Claude Code with `/mcp`. A healthy native status only confirms the socket and token. Managed policy can still block [local MCP registration](https://code.claude.com/docs/en/mcp). Keep Canopy in dry-run mode for initial checks. Every new desktop goal requires native review.

The launcher stores a reusable token at `~/.config/canopy/claude-mcp.token` with mode 600. Only the launcher and its MCP process need the token. Do not put it in Claude settings, prompts or source control. Local registration limits where Claude loads the server. Other processes running as your macOS user may still be able to read that file. To revoke, quit Canopy and relaunch without that digest, then run `claude mcp remove --scope local canopy` in the registered project. To rotate, retire the old token file before running `--init` again.

### Run Claude Code as an external agent

Install your own [Claude Code CLI](https://code.claude.com/docs/en/cli-reference) and [claude-agent-acp](https://github.com/agentclientprotocol/claude-agent-acp). Use a compatible CLI (2.1.327 or later for current adapters). Canopy launches the adapter with `CLAUDE_CODE_EXECUTABLE` set to the local CLI. To select specific executables, set `CANOPY_CLAUDE_EXECUTABLE` and `CANOPY_CLAUDE_ACP_COMMAND` to absolute paths in the app's environment.

1. Open **Claude Code…** in the workspace or **Open Claude Code External Agent…** in Settings. Enable the local integration. It starts disabled.
2. Choose your sign-in method and click **Sign in via official Claude CLI**. Complete the official flow in your browser. If your organization requires a terminal, run `claude auth login` there and click **Refresh**. Never paste credentials into Canopy. Console uses API billing. Claude Code follows its own account billing and permissions outside Canopy's spend cap.
3. Choose a trusted workspace. Optionally enable **Attach scoped paired Canopy MCP** before starting. **Start Session** opens an ACP conversation. Review permission requests individually. Canopy issues a temporary pairing token only for the MCP server. Native pairing, managed policy and tool discovery are separate checks. An attached server remains unverified until a matching tool appears. Desktop requests still require local Canopy review.
4. To continue a typed Canopy task, finish or stop it and turn off Live. Keep the same goal or clear the draft to use the last goal. Expand **Review shared progress**, then choose **Hand off to Claude Code…** and **Send Handoff**. A different draft starts without the earlier action history. The transfer shares the goal, mode, target, summary and action evidence. Review these for private information before sending.
5. **Cancel Turn** interrupts a response. **Hide Session** leaves the agent running. **Stop Session** ends the bridge and revokes its scoped pairing. Use Canopy's native stop for desktop work.

The handoff records verified actions as complete and asks Claude to inspect uncertain effects before acting. Canopy blocks duplicate handoff IDs in memory. These instructions cannot guarantee what an external agent does with its own tools. Check uncertain changes before approving more work. The integration does not turn a consumer subscription into a planner route. Review [Anthropic's terms](https://code.claude.com/docs/en/legal-and-compliance) before distribution or hosting.

For a local readiness check from the project root, run the following with the virtual environment active. The first command checks installation without invoking Claude. The second checks native MCP pairing using any configured host token.

```sh
PYTHONPATH=brain/src python3 -m canopy_brain.cli external-agent status --skip-auth-check
PYTHONPATH=brain/src python3 -m canopy_brain.cli mcp --status
```

Disabled or unpaired checks return a nonzero exit status. Add `--enable-external-agent` to `external-agent status` and omit `--skip-auth-check` to query the CLI's sign-in status. The same opt-in flag applies to `external-agent login` and `external-agent run --cwd /path/to/workspace`. The run command accepts newline-delimited JSON on stdin, including `{"type":"cancel"}` and `{"type":"close"}`. For manually paired hosts, `--require-mcp` refuses startup if Canopy cannot attach the server.

### Start the Multi-Model Brain Server with Failover & Spend Cap

```sh
PYTHONPATH=brain/src python3 -m canopy_brain.cli serve --provider gemini:gemini-2.5-flash,openrouter:anthropic/claude-sonnet-4,ollama:qwen2.5
```

## Architecture

- **`protocol/canopy-protocol.v2.json`** — Formal JSON Schema for bidirectional WebSocket envelopes + 13-byte big-endian binary media frames (`screen_frame`, `audio_in`, `voice_out`), HMAC permits, undo, privacy audit, and budget reports.
- **`brain/src/canopy_brain/`** — Model-agnostic streaming brain (`protocol.py`, `commands.py`, `instant.py`, `safety.py`, `providers.py`, `decider.py`, `routines.py`, `live.py`, `telemetry.py`, `server.py`, `mcp_server.py`, `cli.py`).
- **`Sources/CanopyBrainClient/`** — Native Swift 6 WebSocket client (`BrainConnection`), perceptual `FrameGate`, `LocalPermitGuard`, `KillSwitchMonitor` (Esc×2), and `WindowUndoStack`.
- **`Sources/CanopyOverlay/`** — Click-through SwiftUI visual annotation engine (`AnnotationStore`, `AnnotationOverlayView`, `ConfirmationPillView`) with secure-field exclusion and auto-fade caps.
- **`Sources/Canopy*`** — Original verified `CanopyEngine`, `CanopyCore` SQLite journal, `CanopyDesktop`, `CanopyAX`, `CanopySpeech` (Apple Speech + offline Hindi Whisper GBNF), `CanopyBrowser`, `CanopyCamera`, and `CanopyPoster`.
