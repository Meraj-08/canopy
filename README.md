# Canopy

A macOS Alpha prototype for opening a note in a controlled fixture. It accepts three typed commands and runs entirely offline. No API key, account, model download or screen capture is required.

## Build and test

Use macOS 14 or later with a Swift 6 toolchain. Run these commands from the repository root in a logged-in Mac desktop session.

```sh
./scripts/test.sh
./scripts/bundle.sh
./scripts/smoke.sh
open dist/Canopy.app
```

The build creates two locally ad hoc signed apps. Keep them together. The smoke test launches native UI and exits on its own. It uses an in-memory coordinator and does not grant Accessibility access.

## Try it

1. Leave **Local demo** selected. Run **Open Atlas** in Guide. The cursor points to Atlas and Birch remains selected.
2. Switch to Preview to see the proposed control and verification check.
3. Choose Foreground Assist and Run. The selection should change to Atlas and the receipt should show its ID.
4. Try **Open Harbor** with the no-effect toggle enabled. The verifier should report an incomplete action without retrying. Disable the toggle and press Stop during the cursor preview to cancel.
5. Use **Open Birch** to return to the original note.

## Native fixture

Select **Field Notes app** for a separate AppKit process. This path needs macOS Accessibility permission for Canopy. Grant it only if you want to test this path. Rebuilds may require reauthorizing an ad hoc signature. Field Notes becomes the foreground app. The leaf menu offers Stop and Show Canopy.

- Switch apps during the targeting interval. No new press should occur after cancellation. An already dispatched call can still complete.
- Enable duplicate titles in Field Notes and request Atlas. Canopy should report ambiguity without pressing either button.
- Reset, enable no-op, and request Atlas. The old selection should remain. Verify that Canopy reports incomplete.
- Move the physical pointer during a run. The overlay should neither move the pointer nor intercept clicks. Repeat on a second display and with Reduce Motion.

These are manual acceptance checks. The native fixture self-test invokes AppKit controls inside Field Notes. It does not validate cross-process AX access.

## Scope and data

Only the three fixture notes are supported. Foreground Assist requests a single semantic press. There is no global mouse or keyboard fallback. The demo updates an in-memory selection. The native adapter checks the sibling app URL, bundle ID, process, focused window and current control. This is a development fixture, not a production code-signing trust policy.

The app records action UUIDs, creation times and outcome codes in `~/Library/Application Support/Canopy/actions.sqlite`. Unresolved writes are counted on launch and never replayed. No transcript, note contents or screenshots are stored in the journal. Quit Canopy before deleting its local data.

See [implementation notes](docs/architecture.md) for boundaries and remaining qualification work.
