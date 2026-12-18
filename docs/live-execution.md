# Verified desktop execution on macOS

Canopy treats a plan, a dispatched action and an observed outcome as separate stages. The goal is to track actual effects even when the user changes windows or interrupts a task.

## Try the local path

Build with Swift 6 and Python 3.11 or newer. The current Mac app starts Python from the repository, so keep the app under `dist` and the Python environment in `.venv`. From the repository root run

```sh
python3 -m venv .venv
.venv/bin/python -m pip install httpx websockets
./scripts/bundle.sh
open dist/Canopy.app
```

Use the leaf menu. Start with Dry Run. To test real foreground activation, enable Drive in Settings and select Drive in the menu. Try `open Calculator फिर टेक्स्ट एडिट खोलो`. This local request requires no model key. It activates Calculator and then TextEdit, checking the frontmost process each time. Escape twice stops the current session. Background actions use accessibility handles without synthesizing mouse movement. Editing, scrolling and window controls require macOS Accessibility permission.

For general planning, configure a provider in Settings before starting a session. The demo provider cannot issue real desktop commands. The live planner can send accessibility labels, the request, and a current image when live sharing is enabled to the configured provider. Review the provider and visible information before enabling capture. [Speech configuration](../brain/src/canopy_brain/audio/README.md) describes the separate transcription backend.

## What counts as success

1. The client and brain authenticate using a per-launch owner token. Only one task runs per connection. A second request receives a busy error.
2. The Mac sends the observed bundle and accessibility references. The planner receives sanitized labels without field values. The server drops speculative commands after the next step and requests a new observation through the client's post-action refresh.
3. The native executor checks the application, session, command ID, action arguments, expiry and single-use permit. Supported actions include named launches, placement, accessible text updates, vertical scrolling, focus and a small set of presentation controls. Arbitrary coordinate clicks are disabled.
4. The client returns `action.result` with the same session and command ID. A positive acknowledgement needs both `verified` and evidence. A detached client, preview, denial, unsupported action or unverified mutation cannot establish success.
5. The planner can reassess at most two stale reference failures explicitly rejected before input. A timeout, ambiguous effect or unexpected application switch ends the attempt. The general planner has a ten-turn, 90-second limit and a 12-second action timeout.

A completed planner task means the client verified individual actions and the planner declared the goal complete. This does not independently establish every possible natural-language goal. Confirmation-required actions stop for review. Live window undo requires a verified inverse and is currently unavailable.

## Reproduce the checks

Run from the repository root. The live scenarios change the foreground application. The protocol-only scenario requires no desktop input.

```sh
.venv/bin/python -m unittest discover -s brain/tests
./scripts/test.sh
.venv/bin/python scripts/smoke-live.py --protocol-only
.venv/bin/python scripts/smoke-live.py --local-loop
.venv/bin/python scripts/smoke-live.py --loop
.venv/bin/python scripts/smoke-live.py --delivery-only
.venv/bin/python scripts/smoke-live.py --voice-only en
```

The speech scenario requires macOS speech synthesis, FFmpeg and a local Whisper binary and multilingual model. Without flags the smoke script tests English and Hindi insertion into a disposable TextEdit document. It checks Accessibility, process, document URL and actual text before proceeding. A blocked check counts as a failure.

When the test executable is packaged as `dist/CanopyLiveSmoke.app` and enabled in macOS Accessibility, run `.venv/bin/python scripts/smoke-live.py --textedit-app`. This launches the approved bundle through Launch Services. Keep the disposable document untouched during the test. If it changes unexpectedly, the runner leaves it available for inspection.

## Development Mac evidence · 17 December 2026

| Check | Outcome |
| --- | --- |
| Local bilingual request | Calculator and TextEdit both became frontmost in order. |
| Scripted planner with native applications | Open, verify, open, verify passed in one task. This used a deterministic planner fixture. |
| Missing evidence | Swift and Python returned unverified for both English and Hindi text actions. |
| Local speech | Synthesized English opened Calculator through Whisper. The base model missed Hindi samples. No microphone was used. |
| TextEdit draft | Disk contents, URL delivery and foreground application passed. On 18 December the approved test app verified English and Hindi insertion by AX readback. The first draft changed after readback and was retained. A second run passed both checks and cleaned up its draft. Window placement remains unverified. |
| Browser | Live ixigo navigation passed. YouTube exact-title selection and destination verification used local WebKit fixtures. |
| Canopy app | Cursor visibility, preview, success, no-effect and cancellation checks passed. |
| Recovery | Controlled observations covered stale references, replay, ambiguity, human checks and timeout. No live cloud planner was used. |

[Benchmark plan](benchmark.md) covers the remaining matched-task comparison against Freefall and the Skydive walkthrough.
