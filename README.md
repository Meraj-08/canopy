# Canopy v2.0

**The open-source, safety-verified, multilingual voice & screen agent for macOS (with a model-agnostic Python Brain + MCP server).**

Canopy combines a **native Swift 6 macOS client** (Accessibility-first Background mode, visual teaching overlay, double-Esc kill-switch, offline Hindi + English speech, single-use dispatch permits, window undo stack) with **`canopy-brain`** — a streaming, multi-model Python brain that works with **OpenAI, Anthropic, Google Gemini, OpenRouter, Ollama, LM Studio, vLLM, or offline `fake:demo`** with hard USD spend caps and live PII redaction.

## Why Canopy v2.0 Beats OpenAI Skydive & Freefall

| Capability | Canopy v2.0 | Freefall | OpenAI Skydive |
| --- | --- | --- | --- |
| **Open Source & Price** | MIT · Free (BYO key or 100% local) | MIT · Free | Closed · ChatGPT Pro ($100–$500/mo) |
| **Models & Auto-Failover** | Any model + circuit-breaker fallback chain | Any single model | OpenAI only |
| **Live Spend Cap (`BudgetGuard`)** | Hard per-session USD & token caps | No | Quota burn only |
| **0ms Multilingual Instant Path** | English, Hindi (Devanagari) & Hinglish (<0.5ms) | English shortcuts | Cloud roundtrip |
| **Cryptographic Single-Use Permits** | HMAC-SHA256 permits + instant Esc×2 revocation | No | No |
| **Privacy & PII Redaction Shield** | Scrubs API keys, Luhn cards, OTPs, PAN/SSN + live audit | Password field mask | Cloud-side |
| **Self-Healing Routines** | `{{input}}` routines + fuzzy AX binding + planner handoff | Exact AX binding + handoff | No |
| **Window Undo Stack** | Instant reversible `undo` for window placement | No | No |
| **Screen Annotations & Guide Mode** | `box`, `circle`, `arrow`, `step`, `card`, `answer` + secure-field block | Yes (macOS) | Yes |
| **Telemetry & MCP Server** | 7-clock telemetry (incl. `verification_ms`) + 10 MCP tools | 6-clock + MCP | Closed |

## Quick Start (60 Seconds)

```sh
# 1. Run the zero-key offline demo + 7-clock telemetry table
make demo

# 2. Run all Canopy Brain unit & WebSocket integration tests
make test-brain

# 3. Build & test the native Swift 6 macOS app (macOS 14+, Swift 6)
make app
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

- **`protocol/canopy-protocol.v2.json`** — Formal JSON Schema for bidirectional WebSocket envelopes + 13-byte big-endian binary media frames (`screen_frame`, `audio_in`, `voice_out`), HMAC permits, undo, privacy audit, and budget reports.
- **`brain/src/canopy_brain/`** — Model-agnostic streaming brain (`protocol.py`, `commands.py`, `instant.py`, `safety.py`, `providers.py`, `decider.py`, `routines.py`, `live.py`, `telemetry.py`, `server.py`, `mcp_server.py`, `cli.py`).
- **`Sources/CanopyBrainClient/`** — Native Swift 6 WebSocket client (`BrainConnection`), perceptual `FrameGate`, `LocalPermitGuard`, `KillSwitchMonitor` (Esc×2), and `WindowUndoStack`.
- **`Sources/CanopyOverlay/`** — Click-through SwiftUI visual annotation engine (`AnnotationStore`, `AnnotationOverlayView`, `ConfirmationPillView`) with secure-field exclusion and auto-fade caps.
- **`Sources/Canopy*`** — Original verified `CanopyEngine`, `CanopyCore` SQLite journal, `CanopyDesktop`, `CanopyAX`, `CanopySpeech` (Apple Speech + offline Hindi Whisper GBNF), `CanopyBrowser`, `CanopyCamera`, and `CanopyPoster`.
