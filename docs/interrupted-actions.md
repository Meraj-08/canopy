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

Update the live client and Brain together. They negotiate `task.started`,
`task.settled` and `task.ready`. The Brain rejects the intermediate client
that requests settlement without readiness. Legacy clients that never
requested settlement keep their earlier message sequence.

Every worker has a fresh `turn_id`, including Undo. Speech uses its AX query
ID because capture may end before a task starts. If cancellation beats a
queued typed or Undo worker, the reader publishes its start before the stopped
outcome. An ambiguous start send closes the session. The client checks session
and turn before changing UI or dismissing a review.

1. The Brain emits `task.updated`, then a budget update for a normal task.
   Budget messages only account for spend. An interrupted mutation retires
   the session immediately.
2. The client treats `task.settled` as provisional. The send may still fail
   after delivery. Both sides retain the mutation evidence and block admission.
3. After that send returns, the Brain clears the matching marker and releases
   the worker before publishing `task.ready`. The client unlocks only after
   both events arrive in order for the same turn. Failure of the final
   notification closes the connection and can retire a newer pending mutation.
   It cannot retroactively interrupt the committed turn.

Terminal delivery and readiness publication each have a five-second send
deadline. The client stops after seven seconds from the outcome without
matching readiness. A missing notification therefore errs toward recovery.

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
  Disconnect before readiness requires observation if a desktop action
  was pending. Later AX presses and
  attribute writes check cancellation. A local stop conservatively treats any
  outstanding desktop action as uncertain. The session and command ticket
  blocks local workflows and guidance until native work returns.
* Check the app. After native work returns, submit a typed Drive or Background
  request to refresh AX in a new session. Canopy discards that instruction.
  The local send must return and the Brain must accept the observation via
  `ax.recovered` for the current session, recovery ID and bundle. Either can
  arrive first. Errors, disconnect or a seven-second timeout retain the target.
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


For the cross-language regressions, use the installed Brain Python
environment. The first trace covers signed placement and Undo. The second
delivers settlement, blocks the send, checks admission and fails the send.
Swift replays both traces, including stale events and a disconnect.

```sh
export CANOPY_TEST_TURNS=$(mktemp)
export CANOPY_TEST_FAILURE=$(mktemp)
PYTHONPATH=brain/src:brain/tests python -B brain/tests/test_turn_settlement.py > "$CANOPY_TEST_TURNS" &&
PYTHONPATH=brain/src:brain/tests python -B brain/tests/test_turn_settlement.py --failed > "$CANOPY_TEST_FAILURE" &&
swift test --disable-automatic-resolution --filter 'TurnSettlementTests|DeliveryFailureTests'
```

Each trace test is skipped when its environment variable is absent.
The Python tests use an in-memory socket. To check smoke signatures without
running a smoke scenario, type-check the same source set.

```sh
swiftc -swift-version 6 -parse-as-library -typecheck -whole-module-optimization Sources/CanopyBrainClient/*.swift Sources/Canopy/EditReviewPanel.swift scripts/*Smoke.swift
```
