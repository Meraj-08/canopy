# Continuous voice v1

On an authenticated loopback connection request `task.started`, `voice.observe`
and `voice.route.v1`. Require all three in `session.created`. Send one
`live.start` per connection. Its data looks like this.

```json
{
  "language_hint": "auto",
  "voice_route": {
    "version": 1,
    "provider": "whisper",
    "model_id": "whisper-base",
    "revision": "5359861c739e955e79d9a303bcbc70fb988958b1",
    "selection_version": "6A959DE7-102A-42A5-90BF-471F91D49085",
    "recording_id": "581794DE-7518-4999-97EA-64D32DC63900",
    "destination": "local",
    "language_hint": "auto"
  }
}
```

Both language hints must match and be `auto`, `hi` or `en`. Generate a new
recording UUID on each attempt. The selection UUID belongs to the saved
choice. Start hardware only after `live.state` reports `listening`, provider
`whisper.cpp` and the identical nested route for this attempt. Reject old
acks. On device or selection change, stop and disconnect before restarting.

The only accepted model IDs share revision `5359861c739e955e79d9a303bcbc70fb988958b1`.
The Brain resolves the ID locally and checks the byte count and SHA-256
against its pinned catalog. The wire accepts neither file paths nor hashes.

| Model ID | Managed file | Bytes | Multilingual CLI type |
| --- | --- | ---: | --- |
| `whisper-base` | `ggml-base.bin` | 147951465 | `base` |
| `whisper-small` | `ggml-small.bin` | 487601967 | `small` |
| `whisper-large-v3-turbo` | `ggml-large-v3-turbo.bin` | 1624555275 | `large` |

Turbo also requires 32 audio layers, 4 text layers, 128 mel bins and a
vocabulary of 51866. The helper reports the same type for other Large models.

Leave `CANOPY_WHISPER_MODEL` unset for per-recording managed selection.
A conflicting override blocks readiness. Base retains the shared directory
lock. Small and Turbo use `.<filename>.lock` in the same private
`SpeechModels` directory. Verification and transcription take shared locks.
Installation and removal require the corresponding exclusive lock.

| Speech configuration | v1 result |
| --- | --- |
| Local CLI, verified managed Base, Small or Turbo, matching bundled fixture | Ready after the fixture transcript and CLI model metadata match |
| Legacy bundled Base with no fixture | Ready after pinned file verification and a silent CLI load with matching metadata |
| Apple, remote STT, loopback server, conflicting override or missing identity | Blocked, including when remote planning is allowed |
| Missing route after negotiating v1 | Blocked |

Failure returns `voice_unavailable` and leaves typing available. A v1 client
must reconnect before another attempt, even if preparation failed or was cancelled.

Legacy clients on authenticated loopback connections omit both `voice.route.v1`
and `voice_route`. The Brain verifies the local `whisper-base` model before
authorizing audio, even when remote planning is allowed. If verification fails,
the Brain leaves the microphone unauthorized and never falls back to a remote
transcription service. After a failed or cancelled load finishes, a legacy
client can retry on the same connection. Wait for `live.state` to report
`listening` with provider `whisper.cpp` before starting capture. This reply
omits the nested route and cannot establish v1 readiness.

Audio goes to the local helper. A local speech choice alone allows a separate
planner to receive the command and permitted screen context. Use session
`local_only` to block remote planning as well. Replies are written. Binary
kind 3 is reserved. Temporary clips and JSON outputs share a private directory
removed on completion, cancellation or failure.

The socket binds PCM packets to one recording. Each short utterance gets one
final recognition result. A gap stops v1 capture. Long commands are rejected
without splitting or joining recognizer results. Native Stop remains necessary
while recognition is busy.

A replacement request gets a fresh correlated observation. A challenge pauses
execution. Review binds one decision to one editor, payload and target.

## Consecutive requests

Turn on **Live microphone** to keep listening between tasks. Reviewed speech
still uses its own recording and review flow. Sharing a window is a separate
choice. Start each request with “Canopy”. Say “Stop” or turn off the mic to
end the recording.

A completed task can return to listening on the same verified route. The
client keeps the PCM sequence and audio deadline running. It does not send
another `live.start`. A follow-up arriving during the final budget report
waits for that report. Speech during ongoing work still uses the interruption
and correction checks.

When a recording has an outstanding paid reservation, Brain sends
`budget.update` before `task.updated`. This lets the Mac stop capture on
a failed task with the settled cost already recorded. Unknown usage still
counts against the allowance at the reserved amount.

Each new task needs a fresh `ax.query`, target check, observation and any
required permits and approvals. The Mac keeps the screen-read restrictions
for the recording and stores only generic voice request and outcome labels
for the conversation. Private conversation entries stay in memory.
An observation can revoke mic access. Only a verified start can grant it.
After Stop, revocation or audio expiry, start a new recording to continue.

## Revising a drawing in Drive

A client that can handle in-flight changes sets both `live_corrections` and
`stroke_revisions` to true in `live.start`. During a pending `canvas` draw or
handwriting command, the helper sends a `live.stroke` event with `cmd_id` and
a positive, increasing utterance `seq` when speech starts. The Mac records the
current drawing revision and keeps drawing. Ordinary `live.transcript` events
remain display-only.

For an addressed final that passes the existing speech and privacy checks,
the helper sends `live.stroke` with the same fields plus `text` (up to 200
UTF-8 bytes). The socket reader delivers it while the action is running.
The Mac requires a matching session, command, utterance and unchanged
revision. An utterance that outlasts its drawing expires.

“Canopy, a little higher” and “Canopy, make it smaller” shift or scale only
the undrawn path. The pen lifts before repositioning. Up to eight geometric
changes can fit within the canvas and the original permit. “Canopy, pen up”
ends the drawing and “Canopy, skip the rest” finishes the current stroke.
Stop still interrupts the task. Other addressed changes use the ordinary
correction controls. Older clients retain the pause-on-speech behavior.

## Interrupted edits

The ordinary command-tagged AX snapshot and verified `action.result` can
arrive late if the Mac sent them before processing an interruption. Stop can
revoke native authority before either message is sent. A missing receipt
does not establish whether the edit landed.

A Mac with read-only reconciliation support can instead check the original
field and expected edit locally after revocation. On a match, send one
`action.readback` on the same authenticated socket. Its data contains only
`cmd_id`, `editor_ref` (integer), `target_app`, `scope_id`, `verified` (true)
and `window_id` (integer, only when bound). Never send field contents.
Brain accepts a matching receipt only for an interrupted v1 edit. It records
the evidence and shuts down capture, pending work and all permits. It
immediately echoes the same fields as `action.readback.ack` on the same
session, even if no replacement utterance was completed. The Mac checks the
echo and rechecks the original field locally before marking only that edit
verified. The task remains interrupted. A stale target, missing acknowledgement
or timeout requires manual inspection. No subsequent utterance, extra AX
upload, write retry or renewed execution authority is involved.

A disconnected client cannot deliver this receipt. Clients without the
read-only sender can reconcile only ordinary receipts already sent.
Uncertainty is session-local. Missing or ambiguous evidence requires manual
inspection. Never automatically retry a write on reconnect. A correlated
partial window placement retains its checked inverse for explicit Undo.
