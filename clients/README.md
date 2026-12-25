# Canopy Cross-Platform Rust Workspace (`clients/`)

This workspace implements Canopy's native **Windows**, **Linux**, and **Rust Brain** safety/runtime crates with zero external C-library dependencies at compile time. Linux and Windows builds use a few pure Rust crates to reach the desktop.

## Workspace Crates (8 Crates)

| Crate | Purpose |
| --- | --- |
| `canopy-protocol` | Canopy Protocol v2 JSON envelopes, `>BdI` 13-byte binary media framing, and HMAC-SHA256 `DispatchPermit` verification |
| `canopy-core` | FrameGate perceptual-hash deduplication, session state machine, and deterministic client core |
| `canopy-overlay` | Native click-through transparent `draw` overlay (`highlight`, `arrow`, `step_badge`, `callout`, `clear`) for Guide & Preview modes |
| `canopy-brain-gate` | Unicode zero-width & Cyrillic/Greek homoglyph normalizer, 56 linear-time Deny/Confirm safety rules, and indirect prompt-injection quarantine |
| `canopy-brain-lines` | Bounds-checked 21-verb Canopy action DSL parser and canonical round-trip serializer |
| `canopy-brain-runtime` | Multi-provider `BudgetLedger`, 6-clock latency telemetry with NDJSON export, cloud-to-local `ProviderRouter` with circuit breakers, and `SessionEngine` |
| `canopy-windows` | Windows DXGI BGRA→RGB capture with hard privacy blackout masking, `WH_KEYBOARD_LL`/`WH_MOUSE_LL` takeover & `Esc×2` hooks, z-order password-manager blackout, and `user32.dll` FFI bindings |
| `canopy-linux` | Wayland `org.freedesktop.portal.ScreenCast`/`RemoteDesktop` D-Bus state machine, XRandR multi-monitor parser, AT-SPI2 password-box pixel blackout, and AppImage/Desktop packaging |

## Local brain connection

With `CANOPY_OWNER_TOKEN` set, `canopy-windows` and `canopy-linux` connect to a loopback brain, send one `--text` request, print written replies and status, and disconnect. `--stop` wins over a late reply. While a reply is still waited, Enter or Ctrl-C sends Stop on that open connection and then closes it. A password, code or card number in the request is refused before anything is sent. The screen is not shared. Actions that cannot be checked are refused in plain words. On Wayland the client says that keyboard and mouse control is not available. `--self-test` still sends nothing.

## Desktop execution

`canopy_client_core::executor` runs the brain's `action.execute` commands for both systems. It is not connected to the shipped clients yet: `canopy-windows` and `canopy-linux` still refuse Background and Drive, because the native bindings have only been compiled and never tried on a real desktop.

| Part | Where | Tested by |
| --- | --- | --- |
| Permits, target checks, risk policy, Stop, one write, readback | `core/src/executor/` | `core/tests/executor.rs`, including commands signed by the Python brain |
| Linux: AT-SPI roles and actions, key order, release after a failure | `linux/src/executor.rs` | `linux/tests/desktop_executor.rs` with a fake bus and X server |
| Windows: UI Automation patterns, typing in pieces, partial `SendInput` | `windows/src/executor.rs` | `windows/tests/desktop_executor.rs` with fake automation and input |
| System calls (`zbus`, `x11rb`, `windows`) | `linux/src/native.rs`, `windows/src/native.rs` | Compiled only. **Needs a live trial** |

Rules that hold on both systems:

- The window and the control are read again right before the input. Any difference sends nothing.
- One command sends one input. If it may have arrived without proof of its effect, nothing else is sent until the person has checked.
- Stop, double Esc and the person's own mouse or keyboard end the session. Long typing stops after the current piece.
- Only exact names of reversible controls run without a question. A password box anywhere in the window blocks it.
- Background uses accessibility only. Drive needs the takeover monitor.

Known limits: keys and clicks do not work on Wayland. Programs that share one file name with others, such as Store apps in `ApplicationFrameHost.exe` and Python scripts, are refused. On Linux, a click is refused when the program reports positions in another scale than X11.

## Quick Verification

```bash
cd clients
cargo test --workspace
```

All 8 crates compile with zero warnings and run cross-platform conformance tests on Linux, macOS, and Windows.
