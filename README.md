# Canopy v2.0

Canopy is a macOS desktop agent with a Swift client, a Python decision service and an MCP interface. It supports local English and Hindi text shortcuts, optional speech recognition and a bounded execution loop.

[Live execution and test results](docs/live-execution.md) · [Freefall engineering review](docs/freefall.md) · [Skydive benchmark plan](docs/benchmark.md)

## Written replies

Speak or type a request and read the reply on screen. Guide → **Write guidance in Hindi** changes the caption language independently of microphone input. Canopy never reads its replies aloud. The legacy `say` command means display text. The client ignores incoming audio, and realtime adapters request text output only. If a provider only supports audio replies, use speech recognition with a text planner instead.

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

### Use Canopy from Claude Code, Codex, or Cursor (MCP)

```sh
# Start Canopy MCP server over stdio
PYTHONPATH=brain/src python3 -m canopy_brain.cli mcp
```

Exposed tools: `canopy_observe`, `canopy_run_task`, `canopy_act`, `canopy_decide`, `canopy_draw`, `canopy_undo`, `canopy_privacy_audit`, `canopy_budget`, `canopy_set_mode`, `canopy_stop`.

### Start the Multi-Model Brain Server with Failover & Spend Cap

```sh
PYTHONPATH=brain/src python3 -m canopy_brain.cli serve --provider gemini:gemini-2.5-flash,openrouter:anthropic/claude-sonnet-4,ollama:qwen2.5
```

## Architecture

- **`protocol/canopy-protocol.v2.json`** — Formal JSON Schema for bidirectional WebSocket envelopes + 13-byte big-endian binary media frames (`screen_frame` and `audio_in` only, with written replies), HMAC permits, undo, privacy audit, and budget reports.
- **`brain/src/canopy_brain/`** — Model-agnostic streaming brain (`protocol.py`, `commands.py`, `instant.py`, `safety.py`, `providers.py`, `decider.py`, `routines.py`, `live.py`, `telemetry.py`, `server.py`, `mcp_server.py`, `cli.py`).
- **`Sources/CanopyBrainClient/`** — Native Swift 6 WebSocket client (`BrainConnection`), perceptual `FrameGate`, `LocalPermitGuard`, `KillSwitchMonitor` (Esc×2), and `WindowUndoStack`.
- **`Sources/CanopyOverlay/`** — Click-through SwiftUI visual annotation engine (`AnnotationStore`, `AnnotationOverlayView`, `ConfirmationPillView`) with secure-field exclusion and auto-fade caps.
- **`Sources/Canopy*`** — Original verified `CanopyEngine`, `CanopyCore` SQLite journal, `CanopyDesktop`, `CanopyAX`, `CanopySpeech` (Apple Speech + offline Hindi Whisper GBNF), `CanopyBrowser`, `CanopyCamera`, and `CanopyPoster`.
