# Live Mac window capture

Screen sharing is off by default. Enable it with the intended window focused. Microphone access is separate. Canopy pins the app, process and Accessibility (AX) window selected at opt-in, then resolves a unique on-screen window ID. It never captures a display. A different target requires fresh consent. Avoid sharing secrets that are only visible in pixels. AX checks cannot detect all of them.

## What reaches the planner

`WindowFrameStream` uses a desktop-independent single-window ScreenCaptureKit filter. It excludes the cursor, shadows and audio, and explicitly disables child windows on macOS 14.2 and later. Output dimensions use the display scale and cap the long side at 1,440 pixels. The minimum frame interval is 350 ms. The system queue holds three surfaces. A serial output queue feeds one pending image to the JPEG encoder, replacing older pending work. Only the newest eligible JPEG is cached in memory. Image data is never written to the session history.

A complete sample carries a presentation timestamp converted to wall time. Identical 16×16 luma samples are suppressed while the cached frame is fresh. A change retires the previous selection before compression finishes. The local stream creates no planner calls. Existing provider permissions, spending limits, written replies and approval requirements still apply.

For typed, voice and post-action visual observations, the controller selects a frame **before** reading fresh AX controls. It rechecks the original window, secure content, generation and selection before sending the JPEG alongside that AX observation. Voice advertises the same sequence the binary packet carries. A warm hit skips screenshot capture. An empty or expired cache (1.5 seconds), or an unavailable stream, permits only a freshly reviewed screenshot of the same window. A cold start gives the stream up to 200 ms to supply its first sample. A blocked visual request cannot silently become an AX-only request.

While planning, a persistent patch change invalidates the observation locally and on the brain. Local frames never replace the image under an existing AX binding. Dispatch checks the latest admitted sample even while JPEG encoding is pending. Verification excludes frames from before the final native write and starts a new baseline. Without a write it requires a frame from after execution returned. Edit review pauses capture and clears the cache. Stop, disconnect and revocation retire the stream and its callbacks. After a stream error, the next observation or active plan check attempts to reopen only the same window.

## Qualification

Offline checks use synthetic pixel buffers, timestamps and window identities. Run `swift test -j 1 --filter 'WindowFrameStreamTests|CaptureInvalidationTests|WindowCaptureScopeTests|LiveSessionRuntimeTests'`.

Real ScreenCaptureKit behavior remains unqualified. On a dedicated test Mac with explicit permission and a non-sensitive fixture, check the following before relying on live sharing.

- Confirm only the selected window appears when another window overlaps it. Check shadows, child windows, Retina scaling and a move between displays.
- Confirm a changed frame reaches a typed and a voice observation without a new screenshot on a cache hit. Check idle expiry, beginning and ending a stream, and CPU and memory under rapid changes.
- Change the target during planning, then verify a native action's own update does not cancel its verification. Verify approval pauses capture and cannot reuse pre-review pixels.
- Exercise secure fields, minimize, hide, close, permission loss, disconnect, Stop and reconnect. Check for zero late frames and no silent switch to another window.
