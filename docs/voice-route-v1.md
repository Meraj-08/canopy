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

| Speech configuration | v1 result |
| --- | --- |
| Local CLI, verified managed Base, matching bundled fixture | Ready after the fixture transcript and CLI model metadata match |
| Legacy bundled Base with no fixture | Ready after pinned file verification and a silent CLI load with matching metadata |
| Apple, remote STT, loopback server, conflicting override or missing identity | Blocked, including when remote planning is allowed |
| Missing route after negotiating v1 | Blocked |

Failure returns `voice_unavailable` and leaves typing available. Clients
without the v1 capability retain their legacy route and receive no verified
identity. Never treat a legacy response as v1 readiness.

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
After an interrupted edit, Brain checks the command-tagged AX snapshot and
native verified readback receipt against the pending edit. A fresh voice
observation must still match the same app, scope, editor and any bound window.
Editor contents stay on the Mac. That request performs no action. Missing or
ambiguous evidence requires manual inspection. A correlated partial window
placement retains its checked inverse for explicit Undo. Stop sends no new
desktop action. The uncertainty record is session-local and does not survive
disconnect. Never automatically retry a write on reconnect.
