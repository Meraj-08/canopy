# Canopy Cross-Platform Rust Clients (Windows & Linux)

Zero-dependency Rust 2021 workspace implementing native Windows and Linux clients for Canopy Protocol v2 — including full click-through on-screen `draw` overlay support on Windows (Win32 `UpdateLayeredWindow` + `WDA_EXCLUDEFROMCAPTURE`) and Linux (X11 `XShape` + Wayland `zwlr_layer_shell_v1`).

## Workspace Crates
- `protocol` (`canopy-protocol`) — Protocol v2 types, 13-byte `>BdI` binary media framing, pure-Rust FIPS 180-4 SHA-256 / RFC 2104 HMAC-SHA256 dispatch permit & owner-proof verification, and strict JSON envelopes.
- `overlay` (`canopy-overlay`) — Normalized `[0.0, 1.0]` annotation engine (`Circle`, `Arrow`, `BoundingBox`, `Highlight`, `Label`), TTL auto-fade, secure-field overlap suppression, and premultiplied RGBA8888/BGRA8888 software rasterizer.
- `core` (`canopy-client-core`) — 16×16 luma `FrameGate`, `DoubleEscKillSwitch`, single-use `PermitReplayGuard`, `PrivacyFilter` (password manager blocker + target-app scoping), `BudgetEnforcer`, `UndoStack`, loopback-only RFC 6455 WebSocket client, and `SessionRunner`.
- `windows` (`canopy-windows`) — Win32 Virtual-Key chord mapper + emergency held-key tracker, UI Automation (`IUIAutomation`) normalizer with `IsPassword` scrubbing, and Win32 click-through layered overlay presenter.
- `linux` (`canopy-linux`) — X11 keysym + Linux `evdev` dual mapper, AT-SPI2 D-Bus normalizer with `ROLE_PASSWORD_TEXT` scrubbing, and X11/Wayland click-through overlay presenter.

## Build & Test
```bash
cd clients
cargo test --workspace
cargo run --bin canopy-windows -- --self-test --mode drive
cargo run --bin canopy-linux -- --self-test --session wayland --mode background
```
