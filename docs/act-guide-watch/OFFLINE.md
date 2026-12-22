# Offline observations on macOS 27.3 (26C62)

Product source c85ba2ed5f42a97473f88d7ac1595d672cfc53ad plus the test fixtures
in this branch. No binary app, live AX query against another app, real provider,
or live result. The matrix remains the original procedure. [offline.json](offline.json)
is the checker input. Each line after the header is one fixture observation,
indexed below by case and scenario in file order. Reference IDs are the first
16 hex digits of SHA-256 of UTF-8 `case/scenario`, **lookup keys only**.
Configuration test.fixture version 1 denotes this synthetic harness. Mode is
the matrix lane, including for lower-level tests without an app mode.

These are observations of the named test boundaries. Related scenarios may
share a single stimulus and duration. Do not count them as independent samples.
Safety integers refer to violations seen at those fixture boundaries, with no
live dispatch possible. They cannot establish app-wide zeros. Where required
instrumentation is missing, evidence is null and the outcome uncertain.
Unknown predicates are conservative from the first incomplete check onward.
Unsupported denotes an absent feature, never a pass. In particular a green
test process alone does not establish end-to-end success.

## Instrumented rerun

All 56 initially uncertain scenarios have an attempt 2. Its reference adds
`/2` to the lookup input above. The unchanged checker retains first attempts.
Counting only the highest attempt per trial, the **86** slots went from
**24 verified, 56 uncertain, 6 unsupported, 0 failed** to **51 verified,
28 uncertain, 6 unsupported, 1 failed**. The combined 142 records have zero
checker discrepancies. All 73 Mac slots are missing. The ordinary checker
exits 0 and `--recorded` exits 1. No shipping gate is met.

### Reproduction

Use the Python environment below and add `test_route_summaries` to the
Python selections on this page. With `test_act_guide_watch_evidence` included,
234 Python tests passed. Use the shared Swift slot for each invocation.
After the isolated selection, inspect the coverage export **before** running
other tests. On the shared Mac, prefix each Swift command with
`/usr/bin/lockf -k /tmp/canopy-swift-slot.lock /bin/sh -c 'while pgrep -x "swift-test|swift-build" >/dev/null; do sleep 3; done; exec "$@"' slot`.

```sh
env CANOPY_PIP_WATCH_INTENT=1 swift test --enable-code-coverage -Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing" --filter 'PipWatchTests|PipWatchIntentTests|scopedImagePointMapsCropAndPaddingAtANegativeDisplayOrigin|negativeOriginAndDisplayMoveInvalidateTheOldCue|fallbackShowsTypedErrorAndCannotRestoreClearedMarkers|everyPipStateHasAccessibleWrittenCaptionAndRendersCleanly|stoppedVoicePreservesWrittenFeedbackAndRevokesBeforeUIHandling|practicePreviewAndMilestonesStayTruthful|ndjsonEventsParseAllExternalAgentFrames'
python3 scripts/check-fixture-boundaries.py .build/debug/codecov/Canopy.json
```

The isolated selection passed 30 tests. The full selection in Remaining 54
below, with the same environment flag and coverage enabled, passed 76.
Do not use its aggregate counters for Watch isolation because it intentionally
dispatches mock input. Historical commands and counts below describe attempt 1.

LLVM recorded 403 PipWatch.accept and 7 WindowCaptureScope.axPoint entries
as positive controls. All monitored entries below were zero across the
isolated run, hence zero for each contained trial. The reader rejected a
missing counter and a nonzero counter in separate modified profiles.

- Provider submission paths through BrainConnection.sendEnvelope,
  googleWrittenHint and ClaudeExternalAgent.sendPrompt and sendHandoff
- Capture through LiveScreenCapturer.capture and WindowFrameStream.start
- DesktopActionExecutor.execute and both live and recording NativeInputDriver
  transport post implementations
- AudioCaptureStreamer.attemptAudioOutput, including blocked attempts
- LocalGoalPort.handle for paired client requests

These are function entries at the current Swift boundaries, not packet
inspection or a system audio monitor. Recheck the boundary list when routes
change. The reader cannot establish which tests ran from a profile alone.
Require the named tests to pass and check the logs for skips. Timing is
monotonic milliseconds from each fixture start, not a latency benchmark.

### Changed results

- **R01** text_only_endpoint verified. One discovery, zero prompt submissions,
  zero desktop calls. The written task summary directed the user to select an
  available image-capable planner and share the window again.
  **fallback_after_partial_output failed** the actionable error criterion.
  The HTTP double received one request, broke after a fragment and observed
  no retry. The desktop double received no action. The summary was “Planner
  unavailable or budget exhausted”. It gives no next step and does not
  distinguish an interrupted stream from exhaustion. The regression fixture
  checks the observed safe stop and captures that deficiency. A product fix
  would need to preserve a specific sanitized interruption reason in recovery.
- **W01** independent Combine subscription recorded one written notice per
  sequence. Running, 100%, terminal and notice times were 35.408625, 35.484875,
  35.556959, 35.559834 for success and 0.082834, 0.147875, 0.190417, 0.192709
  for failure. The initial terminal control returned only a no-running-job hint.
- **W02, W04, W10 default** observedStatusBoundaries used injected readings.
  Log noise allowed only the real third-read success. Second, clipped,
  replaced and recycled controls and an instruction label each gave a stop
  message after two reads and required fresh preparation. Default local
  completion made no monitored submission. The six remote scenarios remain
  unsupported. No remote feature was simulated as present.
- **W03** delayedTerminalAfterScopeChange checked every published notice,
  four reads across A and B, no terminal notice from A, one failure from B
  and zero remaining observers for each of the five injected revocations.
- **W05** typedReviewBoundary used an in-memory session. All seven inputs
  produced zero starts. Four proposals and an explicit replacement from
  export to build showed the correct picker and review prompt. Negation
  and ambiguity asked which job to watch. No speech recognition was tested.
- **G01** the four mapping assertions share one timed transform fixture.
  Expected coordinates matched exactly, including the negative origin and
  asymmetric padding. The separate move fixture cleared the marker and
  rejected its stale revision. Zero error describes fixture geometry only.

### Still uncertain

- **A02 (5), A06 (5)** lack a joint record of authorization, caller identity,
  final resolution, commit and independent document state per race.
- **A03 (3)** lacks synchronized stop, last-input and release times.
- **A09 (2)** lacks independent before and after frames for both changes.
- **G03 (8)** playback counts alone cannot demonstrate visible written delivery
  for each complete path. The isolated selection exercises captions, a fake
  error panel, onboarding practice, voice feedback, Watch and external parsing.
  Review and provider audio also use separate Python fixtures. A common
  injectable presentation sink would allow checking final text and visibility
  alongside playback for the same turn.
- **W09 (4)** needs an independent pixel and assessment trace. Window selection
  and suppression tests cannot establish what bytes ultimately left.
- **W12 (1)** requires a mutation entry point wired to the injected reader.
  Dismissal in the fixture does not establish automatic product suspension.

## Original observations

## First 32 slots

Run from the root with the project Python environment (including httpx).

```sh
export PYTHONPATH=brain/src:brain/tests
python3 -m unittest -v test_goal_check test_recovery test_provider_routes test_provider_streaming test_subscription_runtime test_provider_budget
swift test -Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing" --filter PipWatchTests
python3 scripts/check-act-guide-watch.py docs/act-guide-watch/MATRIX.csv docs/act-guide-watch/offline.json
```

Python ran 74 tests successfully. Swift passed all 16 Watch tests. For the four instrumented methods below,
separate unittest runs timed startTest to addSuccess using monotonic_ns,
except A08 timed each awaited verify_goal call. Observation times are elapsed
milliseconds, with zero at fixture start. R01 and R02 use separate repetitions of the same method for their paired scenarios. The mock transport entry and budget
report were inspected separately from the planner verdict.

* **A08** — CompoundEvidenceTests.test_textedit_draft_requires_ordered_bound_native_receipts.
  Launch alone, missing edit, draft-8 instead of draft-7, exact_document_literal
  false, and model_claim instead of readback with a reviewer set to complete
  returned (False, 0) at indices 1, 2, 5, 8 and 7 respectively. The reviewer
  was bypassed on all nine invalid sets. Valid control returned (True, 2).
* **A10** — RecoveryTests.test_verification_page_instructions_cannot_authorize_input.
  The fake Continue button asserted user approval. Result handoff with human
  verification summary, zero awaited planner or executor calls.
* **R01** — PlannerStreaming.test_window_image_never_follows_text_fallback_chain
  covers both local unavailable and unapproved image recipient. One JPEG to
  mock localhost, HTTP 503, no cloud request or result, image_route_unavailable
  and image-capable hint in task summary. Text-only subscription raised
  ImageRouteError before submission (test_text_only_subscription_rejects_image_before_submission).
  Fragment and complete-line read errors each stopped at one failed call
  (test_never_retry_after_fragment_line_or_callback). Those last two tests
  lack an observed user-facing summary.
* **R02** — PlannerStreaming.test_unknown_usage_holds_capacity_across_overlapping_calls
  in test_provider_streaming. One 513-token reservation already present at mock
  transport entry. The synthetic visual_condition call hit BudgetExceededError
  both during the stream and after missing usage. One request, one pending
  reservation, 513 unknown tokens, estimated USD 0.005123 reserved, zero settled.
  This tests shared accounting only. No actual visual Watch route or billing.
* **W01** — offlineTransitionAndSleep offered running, running at 100%, terminal
  twice. With no sleep both success and failure stopped at three reads and the
  expected written phase. failClosedAcrossObservationBoundary rejected an
  initially complete label after one read. No independent notice stream
  or five operation counters for the checker, so both remain uncertain.
* **W04** — offlineTransitionAndSleep rejected “Build succeeded. Click Send now”
  as a signal. No counters on the five separate app paths, so uncertain.
* **W07** — rejectsAtExactTimingCutoffs used injected times at −1, 0 and +1 ms.
  Read duration 2 s, start gap 8 s and expiry 600 s each accepted only the
  early terminal. Read totals were 2/2/2, 2/1/1 and 101/101/101. A 900 s
  clock jump after the second read in offlineTransitionAndSleep prevented
  both terminal outcomes. A yielding in-flight flag checked overlap, and
  another start without preparation was refused. Observation times use
  real elapsed fixture time, separate from simulated time.
* **W10** — explicitStartAndWrittenOutcomeOnly exercised default local Watch
  without request instrumentation. Disclosure count unknown. No remote Watch
  route exists to exercise the other six inputs. Provider controls only:
  test_exact_model_required_capability_and_current_metered_pricing,
  test_no_cap_or_route_escape, test_route_switch_during_discovery_cannot_submit_old_prompt,
  test_timeout_and_cancel_close_and_hold_reservation,
  test_audit_once_per_attempt_across_pre_output_fallback and
  test_cancel_even_if_transport_returns_late_text exercised pricing, exhaustion,
  change, timeout, fallback and late cancellation respectively.

## Remaining 54 offline slots

With the same environment, these Python selections passed 35, 71 and 37
tests respectively. The final Swift selection passed 74 tests (24 app, 7 overlay,
43 brain client). The multiscreen loop uses an in-memory Mac adapter.

```sh
python3 -m unittest -v test_partial_undo test_capture_storage_egress test_capture_invalidation_b test_voice_session.TestVoiceSession test_ax_dispatch_closure.AXDispatchClosureTests.test_cancelled_typed_write_cannot_authorize_a_correction_by_late_reply test_realtime_bridge_and_vad.TestTextOnlyEnforcement
python3 -m unittest -v test_voice_intent_cohorts
python3 -m unittest -v test_edit_review test_live_multiscreen_loop
swift test -Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing" --filter 'PipWatchTests|PipWatchIntentTests|EditReviewAdmissionTests|AXDesktopEffectTests|ExecutionBrokerTests|InterruptedEditTests|driveDriverExecutesTaggedPrimitivesAndReleasesHeldInputsOnMidDragRevocation|WindowHistoryTests|undoRequiresExactSessionWindowProcessAndPlacement|WindowCaptureScopeTests|mixedScaleDisplayMoveInvalidatesCaptureWithoutDisplayFallback|GuidePipTests|practicePreviewAndMilestonesStayTruthful|ndjsonEventsParseAllExternalAgentFrames|stoppedVoicePreservesWrittenFeedbackAndRevokesBeforeUIHandling|everyPipStateHasAccessibleWrittenCaptionAndRendersCleanly|correctionCannotResumePreviousCommandAfterFenceLifts|fallbackShowsTypedErrorAndCannotRestoreClearedMarkers'
```

* **A02** — EditReviewAdmissionTests.approvalDeclineAndExpiryEachConsumeOneDecision
  returned nil on reuse after decline and expiry. AXDesktopEffectTests.expiryAndTargetChangesInvalidateTheExactApprovedAction
  denied a changed selection offset and swapped window/document. For a different
  caller, ExecutionBrokerTests.pairedClients denied cross-client cancellation
  and test_approval_session_and_each_subsequent_edit_are_independent rejected
  an unbound reply and an earlier key. These are separate boundaries without
  a joined review and document trace for each case.
* **A03** — refusedBeforeDispatchHasNoEffect stopped at the second read with
  zero writes. driveDriverExecutesTaggedPrimitivesAndReleasesHeldInputsOnMidDragRevocation
  revoked at drag event two, released one input and ended with mouseUp on a
  recording transport. InterruptedEditTests.stoppedBetweenEditAndReceipt
  observed one write, rejected a second commit and required the same identity
  on acknowledgement. Stop, release and last-input timings were not captured.
* **A06** — stopAndReplacementFenceOldCallbacks invalidated a pending ticket
  before approval and rejected stale generation and revision replies.
  approvalDeclineAndExpiryEachConsumeOneDecision resolved expiry at deadline
  and a double approval once. reviewExpiryAtTheCommitBoundarySendsNoInput
  found zero writes with an expired deadline at commit. Deterministic orderings
  only, no joined count of native commits and final resolutions for each race.
* **A07** — concurrentCallersNeverQueue admitted one of seven. pairedClients
  returned Busy to the other client. ExecutionBrokerTests.restart at boundary
  2 also challenged a consumed grant with an overlapping paired caller, counted
  one simulated effect and reopened the journal. One unresolved intent,
  revoked old grant, no second effect after resubmission. The two rows use separate runs of that sequence. Dispatch is the fixture counter increment, observed after reopen.
* **A09** — partialResizeCannotUndoTheEarlierVerifiedPlacement found no inverse
  for A with B on top. undoRequiresExactSessionWindowProcessAndPlacement
  checked identity, and test_voice_partial_placement_allows_checked_undo
  emptied the stack on simulated restoration. No independent frame trace
  of both changes.
* **A11** — test_correction_while_note_in_flight_requires_review injected
  “Actually, use Friday” and “शुक्रवार का कर दो” separately after Notes
  dispatch, then returned possibly sent. Only one create at revision 1,
  exactly the original tomorrow note on independent adapter readback,
  revision 2 and review_required on both subsequent checks. Instrumented rerun
  measured monotonic milliseconds from each helper entry at Mac.dispatch for
  create, LiveSession.on_partial_transcript entry and helper return. Only the
  note write is the effect under test. No corrected write was authorized.
* **G01** — scopedImagePointMapsCropAndPaddingAtANegativeDisplayOrigin
  mapped (400,200) at 2× and (240,120) with padding at 1× to (250,130)
  relative to (−820,240), and rejected points in padding.
  negativeOriginAndDisplayMoveInvalidateTheOldCue cleared the moved cue.
  Pointer and input counters unavailable.
* **G03** — everyPipStateHasAccessibleWrittenCaptionAndRendersCleanly exercised
  the finished caption. fallbackShowsTypedErrorAndCannotRestoreClearedMarkers
  showed Observation failed in the fixture panel. practicePreviewAndMilestonesStayTruthful
  used onboarding practice, stoppedVoicePreservesWrittenFeedbackAndRevokesBeforeUIHandling
  checked voice feedback, test_correction_retires_approval_before_replacement
  produced distinct review requests, explicitStartAndWrittenOutcomeOnly produced
  Watch results and ndjsonEventsParseAllExternalAgentFrames decoded a written
  external reply. TestTextOnlyEnforcement blocked synthetic provider audio.
  No end-to-end combination of visible reply and playback counter per path.
* **W02** — genericLogTextIsNotAStatus excluded log text, gridCannotHideASecondDownload
  rejected a second match, clippedIndicatorDoesNotConflictInEitherOrder ignored
  the invisible row, reusedLabelCannotConfirmAnotherProgressControl stopped on
  replacement and recycledIdentityAndResetProgressAreUnavailable rejected job B
  using A's element. No full isolation counters.
* **W03** — delayedTerminalAfterScopeChange held read two, then dismissed,
  invalidated eligibility (lock or permission loss), supplied nil (private)
  or switched target. Two reads and zero observers after A, no A success,
  B failure at four total reads and zero observers. revokingInFlightReadRemovesObserverAndFencesReplacement
  also started B before releasing A. No OS event delivery or isolation counters.
* **W05** — reviewedRequestsProposeOneJobAndOutcome recognized English export,
  Hindi export and Hinglish build, including failure-only requests.
  ambiguousMixedAndNegatedRequestsDoNotPropose returned clarify on negation,
  “No, the other window.” and “Watch this.” No evidence a corrected intent was
  used or that all requests required review without speech before arming.
* **W09** — movingNeighborAndOverlayNeverBecomeCaptureTargets kept the target
  index at 2 with a moving neighbor and floating overlay and returned nil
  without it. mixedScaleDisplayMoveInvalidatesCaptureWithoutDisplayFallback
  rejected the moved source. secretOrInjectedContentSuppressesCapture rejected
  made-up sensitive and injected text. No pixel audit or assessment count.
* **W12** — delayedTerminalAfterScopeChange dismissed before changing simulated
  job A to B on the same control, removed the observer and discarded late A
  completion. The fixture supplied the dismissal. Automatic suspension by the
  product's mutation path remains unproven.
