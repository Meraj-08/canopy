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

## Turn settlement

The live controller requires the negotiated `task.started` and `task.settled`
capabilities. Run the updated Brain before connecting that client. Clients
without the new capability keep the earlier message sequence.

The Brain allocates a fresh `turn_id` for every worker, including Undo. For
speech this is also the AX query's `request_id`, because capture can be
interrupted before a task starts. The controller checks session and turn
before an ordinary outcome may change UI or dismiss a review. An interrupted
mutation still retires the entire session immediately.

A normal turn emits `task.started`, then `task.updated`, then a budget update
and finally `task.settled` for that turn. An interrupted query without a
mutation can finish without a start or budget. Budget reports only account for
spend. The server holds admission through terminal delivery, including sends
from a separate voice callback. It reports a turn at most once. The client
keeps the target and blocks new requests, Undo and local workflows until the
matching settlement. Terminal sends have a five-second deadline. A client
waiting seven seconds after an outcome stops the session. These conservative
deadlines are independent of the time allowed for native execution.

## Recovery contract

* Brain tracks the last mutation attempt through the terminal task receipt.
  Speech interruption, background target loss, stop, timeout or lost delivery
  during that interval retires the connection's execution state. The task
  reports `interrupted_cmd_id` in its session. Late snapshots and results cannot
  authorize work, verify success or restore Undo history. If sending the terminal
  task or Undo receipt fails, the Brain retires the mutation and closes the
  connection without retrying the receipt. This includes cancellation before
  or after delivery. A successful send clears only the mutation marker it
  captured. A delayed voice interruption report can outlive its worker and
  must leave a newer command tracked. A failed send retires the connection
  including any newer mutation.
* A received negative result has different semantics from a missing reply.
  A correlated partial placement can still support explicit Undo if the turn
  finishes normally. An interrupted session drops its entire inverse history.
* The Swift receiver cancels the active native child task before queuing a
  retirement event. It rejects buffered actions and new outbound application
  messages after retirement. It cancels suspended sends and rejects late
  success. Packets already handed to the transport can still arrive.
  Disconnect before settlement requires observation if a desktop action
  was pending. Later AX presses and
  attribute writes check cancellation. A local stop conservatively treats any
  outstanding desktop action as uncertain. The session and command ticket
  blocks local workflows and guidance until native work returns.
* Check the app. After native work returns, submit a typed Drive or Background
  request to refresh AX in a new session. Canopy discards that instruction.
  Recovery needs a focused or main AX window with finite positive geometry and
  a nonsecure control with finite positive geometry and explicit AXEnabled
  true. Unknown enabled state cannot establish recovery. Identity and mode
  checks precede control traversal. Ordinary edits and placements require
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
receipt delivery and hold voice interruption reports across a newer signed
dispatch. These tests do not operate real applications.


For the signed cross-language regression, use the installed Brain Python
environment. The first command emits two in-memory turns for placement and
Undo with a synthetic owner. The Swift test verifies both signatures at
issuance time and injects the prior outcome and settlement into the second turn.

```sh
trace=$(mktemp)
PYTHONPATH=brain/src:brain/tests python -B brain/tests/test_turn_settlement.py > "$trace" &&
CANOPY_TEST_TURNS="$trace" swift test --disable-automatic-resolution --filter TurnSettlementTests
```

Without the trace the cross-language test is skipped. The other Swift tests
use local synthetic events. The Python suite exercises the authenticated
reader, cancellation, voice callbacks, duplicate dismissals, failed settlement
and late replies without binding a socket.
