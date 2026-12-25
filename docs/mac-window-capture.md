# Live Mac window capture

Screen sharing is off by default. Enable it with the intended window focused. Microphone access is separate. Canopy pins the app, process and Accessibility (AX) window selected at opt-in, then resolves a unique on-screen window ID. It never captures a display. A different target requires fresh consent. Avoid sharing secrets that are only visible in pixels. AX checks cannot detect all of them.

## What reaches the planner

`WindowFrameStream` uses a desktop-independent single-window ScreenCaptureKit filter. It excludes the cursor, shadows and audio, and explicitly disables child windows on macOS 14.2 and later. Output dimensions use the display scale and cap the long side at 1,440 pixels. The minimum frame interval is 350 ms. The system queue holds three surfaces. A serial output queue feeds one pending image to the JPEG encoder, replacing older pending work. Only the newest eligible JPEG is cached in memory. Image data is never written to the session history.

A complete sample carries a presentation timestamp converted to wall time. Identical 16×16 luma samples are suppressed while the cached frame is fresh. A change retires the previous selection before compression finishes. The local stream alone creates no planner calls. While a task runs, continuous vision can use a changed frame for its next planner call, as described below. Existing provider permissions, spending limits, written replies and approval requirements still apply.

For typed, voice and post-action visual observations, the controller selects a frame **before** reading fresh AX controls. It rechecks the original window, secure content, generation and selection before sending the JPEG alongside that AX observation. Voice advertises the same sequence the binary packet carries. A warm hit skips screenshot capture. An empty or expired cache (1.5 seconds), or an unavailable stream, permits only a freshly reviewed screenshot of the same window. A cold start gives the stream up to 200 ms to supply its first sample. A blocked visual request cannot silently become an AX-only request.

While planning, a persistent patch change invalidates the observation locally and on the brain. A later frame replaces the image under an existing AX binding only through continuous vision, described below. Dispatch checks the latest admitted sample even while JPEG encoding is pending. Verification excludes frames from before the final native write and starts a new baseline. Without a write it requires a frame from after execution returned. Edit review pauses capture and clears the cache. Stop, disconnect and revocation retire the stream and its callbacks. After a stream error, the next observation or active plan check attempts to reopen only the same window.

## Continuous vision

While a task runs, `VisionFramePump` subscribes to `WindowFrameStream.observationUpdates()` and offers changed frames to the Brain without a new AX observation. Both sides must negotiate `vision.continuous.v1`, which needs an authenticated local helper and a session where Canopy uses its own planner. An older helper, an external agent or a lesson keeps one image per observation.

1. The Mac takes the newest frame that differs from the bound one. It checks consent, window, source and generation, then reads the AX controls again. The controls must be the same and complete, with nothing private.
2. It sends `media.frame.meta` (`seq`, `base_seq`, `scope_id`, `capture_generation`, `window_id`, `display_id`), then the binary frame with the same `seq`.
3. The Brain answers with `media.frame.ack` (`seq`, `accepted`, `reason`). The Mac binds the frame only when it is accepted. Acks and actions share one ordered socket, so the frame is bound before an action decided from it arrives.
4. The Brain retires a decision made from an older frame before signing it, and plans again. A `wait` ends early when a new frame arrives.

| Limit | Value |
| --- | --- |
| Frames in flight | 1. The newest frame replaces any that were not sent |
| Rate | Mac: 1 second after the last reply. Brain: 0.5 seconds |
| Attempts and reply time | 4 attempts, 3 seconds each |
| Frame age and size at the Brain | 2.5 seconds, 1 MiB |
| Frames kept by the Brain | 3 and 2 MiB, in memory, for one window and one task |
| Plans retired in a row | 4, then the task stops |

OpenAI, Anthropic, Gemini and subscription models get the kept frames in time order, each with the kind of decision made from it. Other models get only the current one. Every later frame can cause another model call, within the task's existing turn, time and spending limits.

If the controls changed, or the Brain refuses the frame or does not answer, the Mac invalidates the observation. The next one includes a new image, and the Brain keeps the earlier images of the same window. If the pixels change after an action was signed, the Mac sends no input and answers with a new observation. A hold, secure or private content, revocation, withdrawn sharing or Stop erases every kept frame.

## Qualification

Offline checks use synthetic pixel buffers, timestamps and window identities. Run `swift test -j 1 --filter 'ContinuousVisionTests|WindowFrameStreamTests|CaptureInvalidationTests|WindowCaptureScopeTests|LiveSessionRuntimeTests'`.

Real ScreenCaptureKit behavior remains unqualified. On a dedicated test Mac with explicit permission and a non-sensitive fixture, check the following before relying on live sharing.

- Confirm only the selected window appears when another window overlaps it. Check shadows, child windows, Retina scaling and a move between displays.
- Confirm a changed frame reaches a typed and a voice observation without a new screenshot on a cache hit. Check idle expiry, beginning and ending a stream, and CPU and memory under rapid changes.
- Change the target during planning, then verify a native action's own update does not cancel its verification. Verify approval pauses capture and cannot reuse pre-review pixels.
- Exercise secure fields, minimize, hide, close, permission loss, disconnect, Stop and reconnect. Check for zero late frames and no silent switch to another window.
