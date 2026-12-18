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
  authorize work, verify success or restore Undo history. If sending the terminal
  task or Undo receipt fails, the Brain retires the mutation and closes the
  connection without retrying the receipt.
* A received negative result has different semantics from a missing reply.
  A correlated partial placement can still support explicit Undo if the turn
  finishes normally. An interrupted session drops its entire inverse history.
* The Swift receiver cancels the active native child task before queuing a
  retirement event. It also rejects buffered actions. Later AX presses and
  attribute writes check cancellation. A local stop conservatively treats any
  outstanding desktop action as uncertain. The session and command ticket
  blocks local workflows and guidance until native work returns.
* Check the app. After native work returns, submit a typed Drive or Background
  request to refresh AX in a new session. Canopy discards that instruction.
  Recovery needs a focused or main AX window with readable geometry and an
  enabled, nonsecure control. For ordinary edits and placements it must be
  the same process and window. Creating a document or minimizing can change
  the window within the process. Launching can create a process, so recovery
  checks the requested destination bundle. Drive requires the app to be active.
  If the target is unavailable, the live agent remains blocked. Decide what
  remains, then issue a new instruction. Voice and Undo stay blocked through
  this refresh. Independent local workflows can run once native work returns.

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
identity, observation-only recovery and stale completions. `InterruptionGuardTests`
suspends a synthetic write across retirement and tests workflow admission and
target matching. The Python fixtures also inject failures before and after
receipt delivery. These tests do not operate real applications.

## Signed window Undo

A completed or explicitly reported partial placement can be undone only on
the same session and native window. The Brain signs `undo:<placement ID>`
for the top entry. A correlated partial restoration preserves that ID and
the original frame for another explicit Undo. Losing the receipt during
placement or restoration retires the session, including older entries.

Run `python scripts/test-window-undo.py -v` with the installed Brain environment
and Swift compiler. The harness passes signed actions and retirement events
from the in-memory Brain to a synthetic Swift window. Reconnecting preserves
the synthetic frame while replacing the session, permit cache and history.
The first new placement can restore only the frame observed after interruption.
The test uses no desktop input or real display changes.
