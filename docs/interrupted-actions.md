# Interrupted desktop actions

## Why a stopped task can still change the app

The Brain socket reader owns one worker per connection. Typed requests, speech
and Undo share that worker. `BrainSession.process_command` signs the command
and a session-scoped permit before `DesktopDispatch.execute` sends it and waits
for a result. A cancelled wait clears the pending future. An already delivered
permit can still pass native verification.

On macOS, `BrainConnection` receives events independently of the serial
`LiveSessionController` consumer. That consumer may be awaiting
`DesktopActionExecutor.execute` when an interruption arrives. Local emergency
stop increments the controller generation and cancels the consumer. An AX
write already handed to an app may still take effect.

## Recovery contract

* Brain tracks the last mutation attempt through the terminal task receipt.
  Speech interruption, background target loss, stop, timeout or lost delivery
  during that interval retires the connection's execution state. The task
  reports `interrupted_cmd_id` in its session. Late snapshots and results cannot
  authorize work, verify success or restore Undo history.
* A received negative result has different semantics from a missing reply.
  A correlated partial placement can still support explicit Undo if the turn
  finishes normally. An interrupted session drops its entire inverse history.
* The Swift receiver stops admitting buffered actions on a retirement event.
  A local stop conservatively treats any outstanding desktop action as uncertain.
  A ticket identifies native work by session and command until its await returns.
* Check the app. After native work returns, submit a typed Drive or Background
  request to refresh AX in a new session. Canopy discards that instruction.
  A failed refresh leaves execution blocked. Decide what remains, then issue
  a new instruction. Voice and Undo stay blocked through this refresh.

The boundary is per connection and controller instance. It does not prove that
the previous effect occurred or that an app finished processing posted events.
There is no automatic rollback, durable cross-process lock or physical input
takeover monitor in this change.

## Offline regressions

`brain/tests/test_interrupted_actions.py` uses authenticated envelopes and a
delayed, serialized scroll counter. The repeat test submits the same request
again before the first result arrives. At `5c3e379` the counter records both
`0001` and `0002`. The fixed path records only `0001` and rejects the late
result. `ActionInterruptionTests` exercises the Swift receipt gap, session
identity, observation-only recovery and stale completions. These tests do not
operate real applications.
