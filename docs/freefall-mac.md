# Freefall macOS review

Reviewed [Freefall at 9f629e4](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91/app) on December 16, 2026. This is a source review. No Freefall tests or binaries were run.

## Coverage

A script enumerated every tracked Swift file under `app/`, read its entire text and counted lines and declarations. It searched for Accessibility, Core Graphics window metadata, ScreenCaptureKit, event injection and actor annotations. Focused manual reading followed those references through the execution path and selected tests. The scan covered 166 files. Manual review covered selected passages only.

| Target | Files | Physical lines |
| --- | ---: | ---: |
| FreefallApp | 21 | 6,053 |
| FreefallClient | 34 | 8,509 |
| FreefallCore | 31 | 6,561 |
| freefall-client | 6 | 814 |
| FixtureApp | 1 | 308 |
| FreefallAppTests | 13 | 1,003 |
| FreefallClientTests | 27 | 4,991 |
| FreefallCoreTests | 31 | 4,051 |
| Package manifest and icon script | 2 | 285 |

The implementation subtotal is 22,245 lines. The test subtotal is 10,045. The count includes comments and blank lines. Use `scripts/count-source.py` on that checkout to compare the aggregate Swift totals.

## Findings for Canopy

The paths below are relative to Freefall's `app/` directory.

| Reviewed code | Behavior | Canopy check |
| --- | --- | --- |
| `Sources/FreefallClient/AX.swift`, `Capture.swift` | Uses on-screen window ordering, process ownership, layer and geometry to identify a window. Capture also tracks transitions between regions and checks pixel dimensions. | Window inspection reads the active process twice. The fallback labels a visible window separately from confirmed focus. No pixel capture is needed. |
| `Sources/FreefallClient/Executor.swift`, `Tests/FreefallClientTests/AXSearchTests.swift` | Looks up the target process and compares a live node with an expected element before dispatch. Tests cover missing and exited targets and secure fields. | Keep inspection read-only. Any later operation must resolve a fresh target. Test process changes between preview and dispatch with distinct documents. |
| `Sources/FreefallClient/ClientSession.swift`, `Sources/FreefallCore/SeenCommands.swift`, `Tests/FreefallCoreTests/SeenCommandsTests.swift` | A bounded command history suppresses duplicate deliveries within a session and resets with session identity. | Canopy guards action IDs per goal. If remote control is added, test reconnects and ambiguous writes across sessions before enabling replay. |
| `Sources/FreefallClient/FrameGate.swift`, `Tests/FreefallClientTests/FrameGateDriftTests.swift` | Compares luminance samples with the last accepted frame. Gradual changes eventually cross the threshold. | A changed screen can trigger a fresh observation. Only a task-specific condition should establish success. |
| `Sources/FreefallClient/SecureFieldMask.swift` | The focused field check can withhold frames when focus or field geometry cannot be resolved. Other fields use a bounded scan. | Canopy inspection reports only the reviewed app and window geometry. Evaluate separate privacy protections before adding screen-derived observations. |
| `Sources/FreefallApp/AppState.swift` | Task history associates steps with sessions and command identifiers. | Keep progress and completion tied to run identity so a late callback cannot complete a later goal. |

## Real-app acceptance

Run **Open Calculator** followed by **Inspect Calculator**. Confirm that the receipt gives a size in points and an origin. With Accessibility off, expect the visible-window label. With access enabled, expect the focused-window label. Switch to another app before inspection to verify refusal. These are acceptance criteria, independent of the source review.
