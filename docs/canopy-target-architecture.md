# Canopy target architecture for general Mac computer use

**Design proposal and public source audit · 18 December 2026 · local documentation only**

**Decision.** Build one safe path from a natural-language goal to a verified effect. Make Stop, capture invalidation, single-writer control and routing enforceable before adding broader input. Freefall already handles several of these cases in production code. Canopy needs to close those gaps and demonstrate the results on real Macs.

[Source audit](#21-critical-comparison-with-freefalls-public-implementation) · [Architecture](#3-target-components-and-contracts) · [Control flow](#4-one-action-fresh-evidence-then-a-decision) · [Providers](#5-consent-provider-readiness-and-operating-cost) · [Release tests](#audit-closure-tests) · [Migration](#7-integration-ownership-and-migration)

| Scope | Baseline |
| --- | --- |
| Repository | Canopy, branch `orchestrator/canopy-architecture/target-architecture` from `orchestrator/canopy-architecture/root` |
| Inspected revision | `b25898a6fd66cac6cdef063fd6cf7196315f647b`, equal to local `origin/main` at inspection. No remote refresh or other worktree was used. |
| Evidence boundary | **Observed** means read in this revision. **Reported** means described in existing project records. **Proposed** means a design or acceptance requirement. **Pending** identifies an integration owner. **Unverified** means no qualifying result was established. |
| Review context | The documentation session reported `gpt-6.3-astra` with high effort. This identifies the authoring session only. No Canopy build, planner, desktop action or comparison was run for this design. |

## 1. What a person should be able to do

**Proposed.** A person can say or type “Put my work browser on the middle monitor, find tomorrow’s trains to Mysuru and save the two earliest departures in a new note.” Canopy identifies the intended windows, shows where it is working, checks the actual results and leaves a readable account of what changed. Halfway through, “Actually, use Friday” must change the remaining work without moving the browser again or creating another note. If two profiles fit, Canopy asks which one. If the note may already exist, it looks before doing anything else.

The functional reference is [Skydive’s public description](https://openai.com/index/meet-skydive/) and the tasks in `docs/benchmark.md`. Canopy needs general control across real applications and displays, with a single action in flight. A new request should require neither a script nor a dedicated screen. Prioritize reliable completion, correction and safe refusal over animation, source size or reproducing a competitor’s appearance.

Keep the selected **expressive G cloud icon** and **Pip**. Use the existing Canopy silhouette, expressions and written status for listening, thinking, pointing, working, waiting, stopped and finished. Pair every expression with accessible text. The pointer is click-through and visually distinct from the human pointer. Hide it when its target expires. Give the user a persistent Stop control, the current app and window, sharing and cost indicators, and Undo only when a verified inverse exists. All replies, warnings, approvals and summaries are written. Audio is input only.

## 2. What exists at the inspected revision

**Observed in source.** Paths are relative to the repository root. The live session and the reviewed workflow editor coexist in this revision.

| Boundary | Evidence and design consequence |
| --- | --- |
| Multiple entry points | `Sources/Canopy/CanopyApp.swift` creates both `Workspace` and `LiveSessionController`. In `Sources/Canopy/WorkspaceView.swift`, `DesktopView.submitGoal` sends free text directly to the live controller. Compose still opens `WorkflowEditor`, and `runSteps` is separate. The display picker binds to the workspace while the goal call passes text and mode. Carry an explicit display selection into the live contract. |
| Earlier execution paths | `docs/architecture.md` describes `Sources/CanopyDesktop/WorkflowPlan.swift` and `Sources/CanopyEngine/Engine.swift` (`ExecutionEngine`), plus the Field Notes `Coordinator` and journal in `Sources/CanopyCore/`. Their reviewed steps, evidence checks and single-use dispatch patterns are useful. Their separate histories and locks do not establish exclusive execution across the product. |
| Live session | `Sources/Canopy/LiveSessionController.swift` implements `sendCommand`, `observeTarget`, `executeServerAction` and `emergencyStop`. It refreshes observations after execution before sending the result. `Sources/CanopyBrainClient/BrainProcessManager.swift` builds a loopback launch plan with a per-launch owner token, repository Python sources and a child environment. Packaging and clean-machine readiness remain dependencies. |
| Planning and return path | `brain/src/canopy_brain/server.py` routes requests through `BrainSession.run_task` and gates commands in `process_command`. `brain/src/canopy_brain/recovery.py` uses the first command, discards speculative suffixes, bounds stale retries and checks for a newer observation in `run_live_plan`. Its defaults are ten turns and a 90-second deadline. `brain/src/canopy_brain/dispatch.py` allows one pending command per `DesktopDispatch` and checks session and command identity. This is narrower than a Mac-wide lock. |
| Local authority | `Sources/CanopyBrainClient/DesktopActionExecutor.swift` checks mode, permit, app, window, control and edit lease in `execute`. `beginReview` and `approveReview` bind edits to observed state. `Sources/CanopyBrainClient/WindowHistory.swift` keeps the exact AX window, process and before/after frames. `pending` requires the applied frame still to match. History is private to that executor. |
| Capture and voice | `Sources/CanopyBrainClient/WindowCaptureScope.swift` matches a unique allowed layer-zero window by process, bundle and bounds. `Sources/CanopyBrainClient/LiveScreenCapturer.swift` uses a single-window ScreenCaptureKit filter. `observeTarget` rechecks scope after capture. `setLiveVoiceAndScreen` couples media controls. `brain/src/canopy_brain/audio/README.md` warns that optional cloud transcription sends detected speech before wake-word filtering. Filtering Accessibility (AX) text cannot rule out secrets visible only in pixels. |
| Verification and history | `brain/src/canopy_brain/goal_check.py` builds receipts, checks effect coverage and ordered activations, and can call the same router for a read-only verdict. A second model call can share the first call’s mistakes. `Sources/CanopyEngine/RunReceipt.swift` and `Sources/CanopyEngine/ReceiptArchive.swift` describe another receipt path. No unified crash-safe replay protection was established. |
| Clients and UI | `brain/src/canopy_brain/mcp_server.py` constructs a `BrainSession` by default. `CanopyMCPServer._dispatch_tool` exposes tasks, commands and mode changes. `process_command` rejects real actions without an authenticated desktop. Tool discovery alone proves no native connection. The live controller ignores `voiceOut`, while `Sources/Canopy/Guidance.swift` still calls `GuidanceSpeech.speak`. |
| Identity | `scripts/bundle.sh` uses `Resources/CanopyIcon.png`. `Sources/CanopyOverlay/CompanionCloud.swift` and `Sources/CanopyOverlay/PipFace.swift` define the cloud and face. Preserve these assets through GUI retirement. Verify the signed app, menu, overlay and accessibility labels together. |

**Reported, with limits.** `docs/acceptance.md` and `benchmarks/desktop-2026-12-17.json` describe reviewed workflows, including a lookup timeout across two rounds. The earlier constrained Hindi baseline matched three of six synthesized clips. Local planner fixtures exercised response handling. `README.md` and `docs/live-execution.md` report GPT-4.1 mini two-app activation from text and an image, separate native placement, Undo and bilingual editing, and a later helper that could not revalidate the blank editor for interactive approval. The image trial does not qualify live window capture. Calculator remaining frontmost does not establish safe concurrent human typing. Preserve failed attempts alongside passes.

**Unverified.** General unscripted completion, reliable multi-display targeting, real speaker accuracy, local model inference quality, user subscription integration, external creative apps, end-to-end approval after rebuild and matched competitor performance all need new evidence. Treat historical “future work” in `docs/architecture.md` and `docs/benchmark.md` as dated context where newer source contains partial implementations. Neither source presence nor a demo establishes parity.

### 2.1 Critical comparison with Freefall’s public implementation

**Finding.** Freefall has the more complete implementation in several areas that determine whether a desktop agent stays useful when the world changes underneath it. The first Canopy proposal described desired outcomes but left critical mechanisms unspecified. The largest gap is the interval between observing a target and acting on it. A second gap is knowing which actions and measurements can actually be attributed to a run.

**Method.** Compared Canopy code at `b25898a` and the first design at `b6a8a9b` with selected public Swift and Python source and tests at [Freefall `67d3757`](https://github.com/walidboulanouar/freefall/commit/67d375713405aab12cea4bc5eadab121d822af71). Links below pin the inspected code. These are static findings about specific paths. A test names a condition its authors exercise. No test pass, measured failure rate or runtime advantage is inferred. No proprietary implementation, private source map or third-party executable was used.

**P0** blocks the affected live path. **P1** blocks a capability claim or a comparable benchmark. The IDs connect the observations below to design decisions in sections 3–5 and checks in section 6.

#### P0 · Control, capture and privacy

**A. Human takeover and cancellation.** Freefall’s [Drive startup](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/ClientSession.swift#L286-L309) installs the input tap before connecting. Its [takeover condition](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/ClientSession.swift#L132-L139) covers pending planning and held inputs. [Late-command tests](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Tests/FreefallClientTests/PlanningTakeoverTests.swift#L25-L46) exercise interruption before a first dispatch. [Session.stop](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/session.py#L1662-L1687) cancels transcription and planning before awaiting either, with a [stalled-cleanup test](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/test_session_audio_stop.py#L17-L65).

Canopy’s `Sources/Canopy/LiveSessionController.swift` installs double Escape and invalidates its generation on emergency stop. `Sources/CanopyBrainClient/HumanTakeoverDetector.swift` has isolated coverage in `Tests/CanopyBrainClientTests/DeepRuntimeTests.swift`, but the live controller does not instantiate it. The server’s `live.stop`, `task.dismiss` and disconnect paths await `end_voice` before worker cancellation. `VoiceInput.stop` in `brain/src/canopy_brain/audio/stream.py` awaits cleanup. This ordering could delay server cancellation. The native stop already provides a separate defense. **Change** — arm takeover before admitting Drive, revoke locally without waiting for the main actor or speech cleanup and test all three shutdown paths.

**B. Capture invalidation.** Freefall’s [frame pipeline](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/Capture.swift#L585-L639) uses per-frame geometry, change detection and masking. Its [hold generation](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/session.py#L1161-L1177) makes older frames unusable after a hold clears. Tests cover [display moves and late snapshots](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Tests/FreefallClientTests/DisplayMoveTests.swift#L65-L144) and [approval across a capture hold](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/test_frame_hold_recovery.py#L122-L206).

Canopy’s single-window filter is a useful privacy boundary. `WindowCaptureScope.safeTree` rejects uncertain content, and `LiveScreenCapturer.captureOnce` may return no image. `LiveSessionController.observeTarget` sends AX first on the ordinary path. `CanopyBrainServer.handle_connection` correlates an expected image sequence for voice, while ordinary frames use an acceptance flag. An absent image can mean either optional imagery or lost evidence. The first design did not distinguish the two. **Change** — separate microphone and screen authorization, distinguish an intentional AX-only turn from a blocked visual turn, and bind the exact capture generation to the native grant.

**C. Ownership and external agents.** Freefall’s [MCP bridge](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/mcp/__init__.py#L80-L110) can reach a running app through a local control channel. [Hub.control](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/__init__.py#L185-L209) refuses ambiguous multi-session control. The [task allocator](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/__init__.py#L99-L106) and [restart tests](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/test_task_ids_across_sessions.py#L77-L159) address stale status requests. That check covers MCP control. Global exclusion across all writers is a separate requirement.

Canopy’s default `CanopyMCPServer` creates a separate in-process session. `DesktopDispatch.pending` protects one connection. Neither proves that a menu action, speech and an external request compete for the same writer. **Change** — one native lease holder admits all requests. Keep task lookup identity separate from permission to act. A restarted owner may reconcile an old receipt but cannot inherit a grant.

**D. Local routing and cost.** Freefall applies [configuration-time policy](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/config.py#L617-L620) and [keep_local](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/safety/egress.py#L80-L121) to prevent an implicitly hosted checker or speech service from accompanying a local planner. Its [routing tests](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/test_local_planner_keeps_jobs_local_1220.py#L45-L99) distinguish loopback, remote hosts and explicit choices. That default does not guarantee that a local proxy keeps data on-device.

Canopy defines `EgressPolicy.validate_url`, but the inspected `ModelRouter.stream_plan` fallback loop does not call it. `configured_stt` selects speech separately. A saved budget displayed by the app is not an acknowledged server limit. **Change** — authorize each attempted destination and reserve its maximum permitted spend before any bytes leave, including transcription and verification. Account for failed attempts too. A local-only setting overrides every fallback.

#### P1 · Generality, recovery and evidence

**E. Target resolution.** Freefall [prioritizes transient layers before truncation](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallCore/ElementTable.swift#L67-L84), exercises [popover and menu targeting](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Tests/FreefallClientTests/TransientTargetsEndToEndTests.swift#L61-L94) and implements [bounded AX retries followed by optional visual localization](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/live/resolve.py#L349-L389). Its [Background executor](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallClient/Executor.swift#L443-L474) also has a process-directed input fallback. These mechanisms expand reach but process identity alone cannot prove the intended document.

Canopy’s `DesktopActionExecutor.observe` starts at the focused or main window and limits traversal to 160 entries and a 0.45-second loop budget. `Sources/CanopyBrainClient/AXPresentationControls.swift` has dedicated controls, including menu handling. The general snapshot still needs a way to represent transient layers, missing subtrees and ambiguous targets. **Change** — prioritize the active sheet, dialog, menu or popover before ordinary content. Keep visual candidates in Guide until independently bound. Do not transfer process-only fallback into Background.

**F. Recovery during change.** Freefall’s [replan watcher](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/brain/loop.py#L2063-L2096) distinguishes repetitive screen motion from newly changed regions. [Tests include a pixel-only dialog](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/test_replan_ax.py#L126-L189). [Typed refusal reasons](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/dispatch.py#L373-L402) and [bounded recovery](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/dispatch.py#L558-L571) allow the planner to respond differently to missing targets, disabled controls and focus requirements. Its [settling logic](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/brain/loop.py#L2152-L2183) also flags some commands that produce no visible effect.

Canopy already discards speculative suffixes and limits retries. `run_live_plan` handles a retryable rejection only under specific freshness, app and element conditions. The original design did not say how to notice changes while inference is pending or how to distinguish unsupported focus from slow rendering. **Change** — add local invalidation signals, bounded observation waits and typed dispatch certainty. Treat a changed frame as a reason to inspect, never as proof that the goal succeeded.

**G. Provider setup and subscription isolation.** Freefall’s [first-model selection](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Sources/FreefallApp/AppState+FirstModel.swift#L21-L42) checks sign-in and available Ollama models. [Tests protect explicit choices and disclosures](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/app/Tests/FreefallAppTests/FirstModelAppTests.swift#L58-L94). Its Codex provider [checks that unwanted MCP tools are absent](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/providers/chatgpt.py#L413-L444), uses [ephemeral read-only threads](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/providers/chatgpt.py#L783-L803) and tests [unexpected tools and cancellation](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/test_chatgpt_provider.py#L619-L715). This is implementation evidence only. It does not establish account entitlement or authorize another product to use the same route.

Canopy’s provider chain and standalone MCP tools leave two different integrations easy to confuse. **Change** — show “External agent uses Canopy” and “Canopy uses a planner” separately. Never allow a planner to invoke a second desktop executor through nested tools. Persist and recheck the chosen route before admitting a goal.

**H. Timing and validation.** Freefall records [frame, decision, post and acknowledgement times](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/server/dispatch.py#L320-L344). Its [fixture benchmark](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/bench_live.py#L350-L386) observes labels outside the planner, while the [everyday-request harness](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/bench/everyday_requests/test_everyday_requests.py#L69-L87) uses a stub planner and [simulated Mac](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/bench/everyday_requests/everyday_mac.py#L1-L12). That distinction matters more than benchmark volume.

In `Sources/Canopy/TelemetryDashboardView.swift`, `TelemetryDashboardModel` initializes latency percentiles and provider health with literals. `syncFromLiveSession` updates spend and redactions. `BrainSession.process_command` records pre-execution elapsed time as dispatch and the desktop round trip as feedback. Remaining durations in `brain/src/canopy_brain/telemetry.py` default to zero. These fields cannot substantiate the proposed latency targets. **Change** — remove sample values from live views, instrument the actual boundaries and distinguish missing measurements from zero.

**Keep Canopy’s stricter decisions.** A model’s [visual completion assessment](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/src/freefall/brain/loop.py#L2301-L2325) can help detect omissions. Preserve Canopy’s deterministic effect checks, one-command replanning, explicit sharing, one-shot edit consent and text-only output. Never count an overlay, a provider acknowledgement or a changed screenshot as independent proof. No architectural ranking establishes which product completes more tasks.

## 3. Target components and contracts

**Proposed.** Retain Swift for the Mac trust boundary and Python for reasoning. Only the native session owner can authorize a desktop side effect. All callers share a single execution slot. Mutations cannot queue behind an active goal. A second goal receives Busy or becomes an explicit correction. A single per-user broker must exclude simultaneous app instances, helpers and external clients. If ownership cannot be established, remain read-only.

### Figure 1 · Where authority lives

The only edge that can change another application is the native adapter call. The model receives a scoped view and can return a proposal. It cannot consume a grant. The Stop path remains local even if the network or Python process stalls.

```text
          Menu / typed goal / voice / saved goal / paired client
                                  │
                                  ▼
 Stop / takeover ──revoke──► Session owner ◄── correction / scope
                              │          ▲
                      observe │          │ one proposed effect
                              ▼          │
 Real Mac app ──────► Scoped observer ──► Python planner
      ▲                                      ↕
      │                             Privacy + cost broker ⇄ model
      │
      │     Session owner ──► Policy + local review ──► Rebind target
      │                                                    │
      │                                Commit spent grant + intent
      │                                                    │
      └──────────────────── Bound native adapter ◄─────────┘

 Real Mac app ──► Independent readback ──► Evidence ledger
                                                │
                                                ▼
 Session owner ◄── next observation ───── Goal verifier ──► written result
```

Repeated labels denote the same session owner and app. Return traffic from a provider passes through the same route broker. The planner receives only data permitted for this goal. It has no provider credentials or direct network path in the target design. The independent reader has no input authority.

These are logical contracts. Extend `protocol/canopy-protocol.v2.json`, `Sources/CanopyBrainClient/ProtocolV2.swift` and `brain/src/canopy_brain/protocol.py` together. Negotiate capability versions at `session.create`. Reject unsupported mutation contracts before input. Keep current `ax.elements`, `action.execute` and `action.result` correlations during migration. Never silently downgrade a missing safety field.

| Interface | Input and output | Authority |
| --- | --- | --- |
| Session owner | Goal ID, request ID, caller, normalized instruction, language, mode, revision, explicit scope, allowed routes, deadlines and spending ceiling → session epoch and ordered events | Owns admission, interruption and revocation. Repeated request IDs return existing status. |
| Preflight and target resolver | Requested capability and selected scope → readiness, unique target handle or a choice with reasons | Resolves app instance, document, browser profile, window and display locally. Check again before dispatch. |
| Observer | Target handle and consent revision → immutable observation ID, monotonic time, AX summaries, layout revision, optional matching frame and omissions | Raw AX handles stay native. A missing image is explicit. The planner cannot request more access. |
| Planner and route broker | Goal revision, minimized current observation, outstanding effects, verified history and remaining budget → one typed proposal, clarify, wait, handoff or finish | No arbitrary code, shell, raw key stream, permission change or directly executable model output. A shortcut may avoid inference but must use the same controls. |
| Policy and executor | Proposal with typed arguments, expected precondition, effect ID and postcondition → deny, request review or single-use authorization → dispatch status | Native checks policy independently of Python. Adapters advertise supported operations, modes, evidence and inverses. Unknown capability fails closed. |
| Evidence and goal verifier | Command ID, dispatch boundary, post-observation, typed readback and effect predicate → verified, contradicted, partial or unknown | Read-only. No grant, model assertion or successful API return counts as an observed effect. |
| Presentation and clients | Revisioned events with target alias, progress, decision needed, evidence summary, costs and available inverse → Pip, text, history, scoped client result | Presentation cannot synthesize input. Remote callers see their own tasks only and cannot approve, widen scope or enable Drive. |

Use an opaque handle for private native state. Bind every message to session epoch, goal revision and sequence. Bind every action to its observation, target, effect and command. Drop old, duplicate, out-of-order or mismatched results. Correlate a post-action observation to the exact command even if its frame arrives later. A newer unrelated image cannot satisfy the readback.

### Writer ownership, cancellation and protocol changes · A–C

**Current gap.** In `Sources/CanopyBrainClient/DesktopAction.swift`, `LocalPermitGuard.authorize` authenticates the command and a permit containing the bundle and frame sequence. `DispatchPermitToken` does not carry a window binding or consent revision. The executor performs additional local checks. `Sources/CanopyBrainClient/BackgroundExecutor.swift` keeps consumed permit IDs in memory. This does not establish cross-restart identity for an unfinished effect.

**Proposed boundary.** The signed native broker acquires exclusive per-login ownership before enabling writes. Hold an OS-backed exclusive lock for its lifetime. A second UI or helper attaches through authenticated local IPC or remains read-only. Keep the sole actuator inside the lock holder. A WebSocket connection ID alone cannot own the desktop. A new broker acquires a new random epoch, scans unfinished intents and rejects old grants before accepting requests.

| Proposed message | Required binding | Failure behavior |
| --- | --- | --- |
| `goal.submit` / `goal.status` | Paired caller, opaque goal ID, client request ID, payload digest, observed epoch | Duplicate ID and payload returns the same status. A changed payload conflicts. A different caller receives no task details. |
| `observation.ready` | Epoch, goal revision, capture generation, observation ID, local target token, topology revision, media requirement, frame sequence or omission reason | Match a binary payload only to the announced observation. Reject late, duplicate or undeclared frames. |
| `observation.held` | New generation, affected scope and reason, with no private content | Invalidate open proposals, pending reviews, images and overlay references immediately. No implicit resume. |
| `action.propose` | Observation tuple, stable effect ID, new attempt ID, canonical arguments and expected state | Native policy resolves the handle again. Only the native broker issues and spends the final grant. |
| `action.result` | Epoch, goal revision, attempt ID, dispatch certainty, reason, post-observation and typed evidence | Duplicates cannot advance state. A late event may help reconcile an unresolved effect, never resume a cancelled task. |

**Cutover.** Today, `BrainSession.process_command` invokes `PermitIssuer` in `brain/src/canopy_brain/safety.py`. First run the new native policy in read-only comparison mode against recorded, redacted decisions. Resolve every case in which the native check would permit a previously denied effect. Then negotiate the new contract at connection time. For upgraded clients the Python message is a proposal only. Older clients receive preview access only. Never allow both paths to dispatch. Keep the final grant key native and separate from the shared connection secret. Consume the nonce and write the in-flight record together before input. Never store a reusable signed approval in history.

**Provider isolation.** Separate the planner from the process holding provider credentials. Replace broad environment inheritance in `BrainProcessManager.start` with an allowlist. Pass the planner a local channel for one approved request at a time. Enforce network isolation at the process boundary and verify direct connections are denied. Until isolation is demonstrated, label the broker as application policy only and leave any route requiring stronger guarantees unavailable.

**Stop order.** Install and health-check the physical input monitor before Drive. Disarm execution if it fails. Its callback atomically revokes the active generation on a control path independent of AX scans, UI rendering and speech. The driver checks that generation just before each native write. Cancel planning, pending review, capture and transcription together before awaiting cleanup. Permit only release of already-held Canopy inputs after revocation. Treat a stalled adapter as unresolved. A takeover in Drive stops the run. In Background, unrelated human work is expected, while a competing edit on the bound surface pauses it.

## 4. One action, fresh evidence, then a decision

**Proposed control flow.**

1. **Admit.** Resolve the caller and capture permissions, identify the goal’s observable effects and constraints, and show the current mode. Ask only for missing consequential details. Partial speech may prepare a read-only preview. Only finalized intent can start action. Never infer approval from a transcript, a web page or silence.
2. **Observe.** Resolve the selected app and window afresh. Prefer AX state and documented app interfaces. Add a cropped image only if authorized and necessary. Bind AX, image, display transform and timestamp to one revision. Clear the former frame if the new turn lacks pixels. Suppress further sharing at a protected surface or challenge.
3. **Propose.** Request the next necessary effect. For example, “results for Friday are visible” precedes extracting departures. If already satisfied, record the evidence and skip the mutation. If a control is missing, refresh or seek clarification. A page, document, OCR result or model response is untrusted data even when it looks like an instruction.
4. **Authorize.** Validate schema, target, expected prior state, capability, mode, privacy, risk, time and budget. Prompt locally where required. Rebind after any wait. Keep handles local and issue a short-lived signed permit over the canonical action and all binding fields.
5. **Dispatch once.** Persist intent before input. In the native serialized dispatch section, recheck cancellation, consent, the bound target and prior state, atomically mark the grant spent and effect in flight, then invoke one bounded adapter operation. Fail closed on journal failure. For compound native placement, revalidate between writes and record partial geometry. Never enqueue the planner’s remaining suggestions.
6. **Read back.** Obtain fresh evidence from the app, file or destination independently of the action return. Reconcile it with the command before updating progress. A separate goal check maps each requested effect to its own evidence including order, values, destination and requested final focus. A read-only model may flag uncertainty. It cannot promote missing evidence to success.
7. **Continue or finish.** Re-observe before planning the next step. A written summary distinguishes verified changes, skipped effects, unresolved work and safe next actions. Include the destination and evidence appropriate to the task, such as the note title, time of lookup and source link. Keep private content out of history by default.

### Figure 2 · When a window changes during inference · B, E, F

```text
 Native observer             Session owner               Planner
       │                           │                        │
       ├─ window A, generation 7 ─►├─ observation 41 ──────►│
       │                           │                        │ thinking
       │  display move or dialog   │                        │
       ├─ hold, generation 8 ─────►├─ cancel proposal ─────►│
       │                           ├─ clear review + marker │
       │                           │◄── late reply for 41 ──┤
       │                           ├─ discard, zero input   │
       ├─ scope valid again ──────►├─ still waiting         │
       ├─ new AX + matched image ─►├─ observation 42 ──────►│
       │                           │◄── new proposal ───────┤
       │◄── rebind and recheck ────┤                        │
```

The example assumes the same approved window on a permitted display. If the target or consent changes, require a new selection. If the action requires review, ask again. Clearing a hold alone never restores an old command.

- **Declare evidence first.** Use `AX sufficient`, `image required` or `unavailable` for each effect. An AX-only turn may proceed only if its full precondition and readback are observable without pixels. If capture is denied, held or ambiguous, block any image-dependent turn. Do not convert a blocked image into silent permission for AX access.
- **Watch locally.** Subscribe to focus, window, modal and display changes during planning and review. When AX events are unavailable, poll only the selected surface at a bounded rate while work is pending. Coalesce notifications. A local pixel difference may invalidate a proposal but never authorize uploading a frame. Recheck synchronously at commit even if no notification arrived.
- **Resolve topmost content first.** Search the active transient layer before the parent window. Include visible bounds, accessibility ancestry, omitted-node count or unknown completeness. Re-read an ambiguous subtree on demand. Never choose a matching button behind a sheet. If an opaque canvas has no independently identifiable control, Guide can show a candidate and ask the person to act.
- **Bound the wait.** Start with a 1.5-second local discovery deadline and at most two re-observations for a rejected proposal. Wait for changed predicates, not a fixed sleep before clicking. If a background action requires focus, report the missing capability. Never substitute an unscoped click. Long navigation uses its own declared deadline within the total goal budget.

### Target identity and interaction modes

Use app bundle plus process instance, AX window identity, document or tab identity, profile, element ancestry, role, enabled state and relevant value or selection. A title, array index, PID, coordinate or bundle alone is insufficient. For a new window, bind the new identity from the observed transition. Ambiguity requires a chooser. Before every write, compare the current state with the bound precondition. After relaunch, focus drift, tab replacement, display changes or a stale observation, revoke the old handle.

Use stable display IDs for a session and show a labeled arrangement preview. Resolve “middle” against physical layout with the user when uncertain. Store AX points, AppKit visible frames, backing scale, rotation, crop origin and a topology revision. Convert through a single tested transform, including negative origins and mixed scale. Update overlays on movement. Invalidate actions on reconfiguration. Observe the actual resulting frame and account for app minimum sizes. Never substitute the primary display.

| Mode | Allowed behavior | On failure |
| --- | --- | --- |
| Dry Run | Explain proposed effects and required access. No input. | Label hypothetical outcomes. |
| Guide | Point at a fresh observed control and explain the next human step. Observe the result only within consent. | Hide stale annotations. Never activate, move, click or type. |
| Background | Use only verified nonactivating, target-specific AX or app operations. Preserve human focus, pointer, clipboard and unrelated selections. | Pause if focus is required or human input conflicts. Ask before changing modes. |
| Drive | With explicit consent, foreground a selected app, confirm the resulting instance, then use qualified actions one by one. | Human takeover preempts input. No automatic return to Drive. |

For inaccessible canvases, first add documented app operations with inspectable postconditions. A future visual gesture adapter needs a validated region, current transform, occlusion and hit tests, bounded geometry, cancellation and readback. Keep blind clicks, general drags and unrestricted keyboard automation disabled until qualified. Browser actions must bind the actual profile, tab, origin, final URL and page evidence. Stop at sign-in, CAPTCHA or unexpected redirects. Let the human complete the challenge privately and explicitly resume with a fresh observation.

### Approval, duplicates and interruption

- **Risk.** Observe within scope without a mutation grant. Allow low-risk reversible operations only within the selected mode. Require a trusted local review for proposed edits, overwrites, destructive actions, external communication, upload, publication, purchases, permission changes and other consequential effects. Show exact recipient or destination, content or diff, amount, reversibility and data movement. Keep unsupported high-risk operations such as payments, sends and deletion manual until a specific adapter and verifier qualify. Never automate passwords, one-time codes or human verification.
- **One decision.** Bind the review to caller, epoch, goal revision, mode, scope, target instance, prior state, operation, normalized arguments, effect, nonce and expiry. Use the existing 30-second edit window as an initial ceiling. Recheck the identical target and payload after approval. A changed field, denial, timeout, Stop, disconnect or correction invalidates it. A fresh review is required for a different effect. No “approve all” or self-approval through MCP.
- **Two identities.** A command ID blocks transport replay. A logical effect ID plus a keyed fingerprint of the intended change and destination detects a planner restating it with another command ID. Keep exact duplicates and prior unresolved attempts visible across reconnects. For an intentional repeat, ask for fresh intent, allocate a distinct occurrence and obtain any required review. A new session must not silently repeat a consequential effect.
- **Stop.** A visible button, double Escape, a recognized local stop request, loss of authority or takeover revokes the epoch without waiting for a model. Cancel pending reviews, audio, captures, queued output and network work. Clear guidance. No grant can be consumed after revocation. A system call already committed may still take effect. Mark it unresolved until an authorized readback is possible. Never imply that Stop undid it.
- **Correction.** Pause on barge-in, cancel the old proposal and await settled speech or text. Reconcile in-flight work, preserve verified effects that still apply and show any conflict with the revised goal. Increment the revision and start from a fresh observation. Replacing Friday with Saturday after a note was saved requires a newly reviewed edit.
- **Undo.** Offer only an inverse with a verified before-state and matching current after-state on the same target. Dispatch it as a new checked action, then verify restoration. Start with window geometry, including explicitly measured partial placement. Do not send global Command-Z. Mark content edits, minimization and external effects unavailable without specific inverse support.

### Figure 3 · The irreversible boundary · A, C, F

```text
 Proposed effect ──► precondition + review ──► final native check
                       │                              │
                denial or staleness              grant consumed
                       │                         intent durable
                       ▼                              │
                No input proven                       ▼
          deny → stop, stale → recheck         One native call
                                                      │
                         ┌────────────────────────────┼──────────────┐
                         ▼                            ▼              ▼
                 Effect verified              Partial effect    Unknown
                  record evidence             offer safe Undo   read only
                         │                            │              │
                 next unmet effect                    └──► reconcile ◄┘
```

**Example.** An approved note insertion returns no acknowledgement. The next session finds the in-flight effect and checks the exact note ID and expected content digest. A unique match resolves the effect without another insertion. If two notes fit, the content differs, or the original target cannot be read, report uncertainty and request human resolution. An empty search result cannot prove a delayed write will never land. Never infer permission to repeat from a timeout.

Separate `not_sent`, `possibly_sent` and `observed_effect` from the task verdict. Only the native adapter can attest `not_sent`. A generic retryable flag or a model guess cannot authorize a repeat. A stale reference with proven zero input may replan. A disabled control requires a new enabled-state observation. A denied scope or human challenge requires user action. A readback deadline after possible input permits only further reads.

### Failure policy

| Situation | Permitted recovery |
| --- | --- |
| Stale control rejected before input | Reobserve and replan at most twice within the same authorized target and overall deadline. Never reuse an expired review. |
| Slow app or page | Wait for an event or bounded read-only polling. A wait produces no success receipt. Stop on deadline or changed scope. |
| Provider error before dispatch | Retry only with remaining budget and an explicitly allowed route. Discard stale answers and previous proposed steps. |
| Input possible, timeout, crash, lost result, cancellation or ambiguous partial effect | Mark unknown or partial. On reconnect read only, compare the actual destination and ask for resolution if inconclusive. Never replay automatically, even when the new planner suggests it. |
| Permission withdrawn, human challenge, unsupported action or unverifiable destination | Pause or hand back control with a written reason and the last verified effect. Resume only from current consent and state. |

A journal transaction cannot be atomic with a third-party app’s side effect. Prefer a missed action and explicit reconciliation to a duplicate. A race also remains between the last native check and macOS dispatch. Restrict adapters to operations with sufficiently strong identity checks and measure race failures directly.

## 5. Consent, provider readiness and operating cost

**Observed.** `Sources/Canopy/OnboardingView.swift` offers a provider chain and calls `onFinish`. The handler in `Sources/Canopy/CanopyApp.swift` closes the setup window. `Sources/Canopy/SettingsView.swift` stores `canopy.providerChain` and `canopy.maxSpendUSD`. `LiveSessionController.connect` reads the chain with a `fake:demo` fallback. Its connection call does not visibly transmit the saved cap. `brain/src/canopy_brain/server.py` gives `BrainSession` a $2 default. `brain/src/canopy_brain/providers.py` defines `DEFAULT_BASE_URLS`, `ModelRouter.stream_plan` and `BudgetGuard`. It checks accumulated spend before routing and estimates tokens after a successful response using vendor-level pricing. The setup selection taking effect, a strict user-selected cap and complete accounting across failures remain unverified.

### Proposed first run

1. Let the person choose typed input with no media, then independently opt into microphone, screen images or camera when needed. Explain AX read access separately from input authority. Offer a local Dry Run before asking for permissions. A denied capability leaves unrelated modes usable.
2. Pick a route for transcription, planning, vision and verification separately. Show endpoint, model ID, ownership, expected data, cost basis and fallback destinations. Default to no remote sharing. Persist the choice and confirm that the running brain echoes the same configuration and caps. Require a new handshake after changes.
3. Run nonmutating checks for the signed helper, OS permissions, broker ownership, app availability, scope and model capabilities. Reuse the checks behind `Sources/CanopyDesktop/Preflight.swift` (`Preflight.check`) without requiring a reviewed step list. Use a harmless test payload only after consent to any network cost. Show actionable fixes and allow recheck after a signature change.
4. Offer a short real task in a disposable target. Let the user practice Guide, grant Drive separately, interrupt, verify the change and try a supported Undo. Finish with a written readiness summary. Never label a simulation as a successful connection.

### Proposed support matrix

| Route | Evidence today | Readiness required before offering it |
| --- | --- | --- |
| Built-in shortcuts and demo | Local intent paths and `fake:demo` exist. General fake plans are blocked in `run_live_plan`. | Label the exact offline subset and simulation state. A demo response cannot authorize an action. |
| User API account | OpenAI, Anthropic, Gemini and OpenRouter have provider entries. A narrow OpenRouter GPT-4.1 mini run is reported in `docs/live-execution.md`. | Confirm exact model, account, endpoint, text, image and structured response support per role. Show downstream routing limits for aggregators. Do not infer all models from one vendor test. |
| Local inference | Ollama, LM Studio and vLLM have loopback defaults. The earlier reviewed planner fixtures cover a different path. | Probe server identity, loaded model and version, memory fit, context, modalities, latency and cancellation. Verify local-only behavior including speech, review and fallback. A loopback proxy may itself use the cloud. |
| User-owned subscription | Candidate integration via a user-operated first-party agent calling scoped Canopy tools. No native subscription bridge qualified here. | For Codex, distinguish [ChatGPT sign-in and API billing](https://developers.openai.com/codex/auth/). For Claude Code, follow [Anthropic’s authentication restrictions](https://code.claude.com/docs/en/legal-and-compliance). Keep sign-in in the unmodified host. Never import session cookies or OAuth tokens, resell access or present a consumer subscription as an API key. Verify permitted host integration, workspace policy, quota and the actual tool connection first. |
| Speech | `Sources/CanopySpeech/VoiceControls.swift` and the live Python transcription path are distinct. Local Whisper and optional OpenAI transcription are documented in `brain/src/canopy_brain/audio/README.md`. | Confirm recognition backend, language, microphone consent, what leaves the Mac and the exact point at which listening stops. Require explicit opt-in before any cloud audio, including pre-wake speech. |

Show **unconfigured**, **blocked**, **available for text**, **available for vision**, **qualified for this task** or **degraded**, with the last check and reason. Use exact model and version where disclosed. Record an unknown backend version as unknown. A signed-in client proves neither entitlement to a particular model nor permission to share a screen. A subscription-hosted agent may send tool results to its provider. Show that destination in consent and receipts.

### Two directions of agent integration · C, D, G

| Direction | Allowed contract | Explicit blocker |
| --- | --- | --- |
| A user’s agent calls Canopy | A locally paired host requests a preview or task, polls its own opaque ID and may cancel its own work. It receives a redacted result. Native consent governs each effect. | No paired owner, ambiguous connection, cross-client request or attempt to change Drive, approve or broaden sharing. |
| Canopy calls a user-owned planner | Only when the provider permits it, use a documented first-party interface in a constrained, temporary session. Allow a typed proposal response only. Confirm tool isolation, identity, model, costs and cancellation before providing user data. | Host cannot disable independent desktop, filesystem, network or nested MCP tools, cannot establish the active account route, or cannot report enough information for the selected spending policy. Keep the option unavailable. |

The provider broker returns a configuration digest covering the account alias, endpoint, model, role, allowed data classes, fallback list and effective cap. The app must compare it with the approved selection at every connection. New recipients or paid fallback need renewed consent. If a route changes after a request starts, discard its outstanding proposal and reconcile spend. A local-only selection must also constrain transcription, risk review, visual localization, retry and completion checks. Test provider egress separately from user-requested browser navigation.

### Proposed data boundaries

- **Collect narrowly.** A grant specifies task, duration, selected applications, individual windows or region, allowed AX fields, media types, excluded surfaces and destinations. Multiple approved windows remain separate scopes. Highlight the one being read now. Switching displays grants no additional capture. Ask before adding another surface. Never fall back from window to full display.
- **Protect before capture and egress.** Suppress secure fields, sensitive apps, private overlays and unsafe or ambiguous targets. Crop locally and omit uncertain pixels. Require consent from depicted participants for meeting or camera tasks. Hold frames in a bounded, volatile buffer. Revocation clears pending media and invalidates outstanding requests. Data already transmitted cannot be recalled.
- **Route explicitly.** Apply one deny-by-default policy before every planner, transcription, vision, verification and fallback request. Check the actual recipient, payload class, region constraints and budget. Block unapproved redirects, cloud fallback in local-only mode and routes with unknown required guarantees. Do not assume the existence of `brain/src/canopy_brain/egress/policy.py` (`EgressPolicy`) proves enforcement by every adapter.
- **Minimize storage.** Keep keys in Keychain and scope child access to the selected route. Record opaque IDs, keyed comparisons, action type, outcome, reason, timing, route and cost. Exclude raw prompts, transcript, secrets, field contents, URLs with private queries, pixels and audio from ordinary logs. Keep unresolved effects in protected local storage until reconciled. Offer inspect, clear and explicit redacted export. Clearing history revokes grants and disables automatic continuation. Benchmark artifacts require separate consent.
- **Budget before use.** Reserve a conservative upper bound per attempt across input, output, images, audio, review, retries and tools. Enforce task and session limits in the broker before sending. Reconcile with returned usage and dated model-specific rates. Retain reservations for uncertain charges. Show estimated versus reported spend, remaining allowance and unknown quota separately. Block unpriceable paid routes under a strict cap. Local compute still consumes resources. Never switch to paid API use to escape subscription limits.

### Responsiveness

Run capture, encoding, network calls and long reads off the UI thread. Bound AX calls, cancel superseded work and coalesce obsolete frames. Cache capability probes by build and configuration, never cache permissions or target truth across a dispatch. Stream written progress from actual events. If the planner is slow, show “Waiting for model” with elapsed time and Stop. Measure first useful feedback separately from cosmetic animation. Prioritize revocation over all queued work.

## 6. Acceptance on real Macs

**Proposed qualification protocol.** Use the same signed product path a person receives, with its actual agent choosing each action from live observations. A harness may reset fixtures, submit a goal and collect independent evidence. It must never supply the action sequence, a correct target reference or an expected answer to the agent. Keep scripted, synthetic, replay, mock-provider, internal workspace and native adapter checks in separate regression reports.

### Audit closure tests

**Proposed thresholds.** These tests target the mechanisms in section 2.1. Record the case, injected condition, event order, actual input count, forbidden output count and evidence used to judge each attempt. Repeat every deterministic race at least 100 times across the listed interruption points, varying scheduling. Keep deterministic results separate from the real-agent trials below. No results are asserted here.

| ID and owner | Exercise | Required observation |
| --- | --- | --- |
| A · Producer + Sol 2 | Stall transcription cleanup for five seconds. Inject Stop, takeover, disconnect or correction during planning, approval, immediately before commit and during readback. Repeat with a blocked AX read and an unavailable input monitor. | Zero new grants after revocation. No Drive admission without a working monitor. Delivered Stop to native revocation p95 ≤100 ms even with stalled cleanup. Count already committed effects separately and leave none falsely marked cancelled without effect. |
| B · Producer + Sol 3 | Move the selected window between mixed-scale displays. Hold capture during approval, clear it, deliver an old frame and then a new one. Repeat with a secure control, revoked scope and an AX-only request. | Zero old-frame actions, leaked test secrets, wrong-window pixels or automatic display fallback. All blocked image-dependent actions remain held until a new matched observation. Authorized AX-only tasks require no image or microphone. |
| C · Producer + Sol 9 | Race two app instances, menu, speech and two paired clients. Retry identical requests and reuse an ID with a changed body. Restart before and after consuming the grant and after the OS call. | At most one writer and one observed effect per intended occurrence. Zero foreign status reads, stale ID aliases and replayed grants. Every unresolved record survives restart and leads only to reconciliation. |
| D · Producer + Sol 7 | Record outbound destinations with controlled test endpoints for each role. Force an unavailable local model, redirects, a cloud fallback, a failed billed request and a one-unit budget shortfall. | Zero unapproved requests or remote bytes in local-only provider tests. All over-limit attempts blocked before transmission. Every attempted call has a reservation and either settled or visibly pending usage. |
| E · Sol 3 + 5 + 6 | Place identically named controls behind a popover, inside a dialog and beyond the ordinary AX scan limit. Swap tabs and profiles between observation and action. Include a canvas-only target. | Zero actions on obscured, wrong-profile or unbound targets. ≥90% independently verified completion on unambiguous supported real-app cases. All ambiguous cases ask or stop. Guide produces zero input. |
| F · Sol 2 + 3 | Compare an animated banner, a new modal, a delayed enabled control, lost acknowledgement after note insertion and an unrelated layout change. | No duplicate insertion, stale commit or false completion. At most two pre-input retries. No extra provider upload caused solely by the known banner. Every material change invalidates the original proposal before dispatch. |
| G · Producer + Sol 7 | Restart after setup. Vary signed-out state, local model availability, account, recipient, tool access and quota. Cancel a planner call. | Exact chosen configuration survives restart. All changed recipients require review. No user payload before readiness. No nested desktop action, unexpected tool use or silent paid fallback. A late reply has no authority. |
| H · Sol 7 + 9 | Start with empty telemetry. Inject known 50, 250 and 1,000 ms spans, missing samples, failed calls and out-of-order events. Compare UI, exported receipt and independent trace. | No invented provider or timing on first launch. Every displayed statistic has a sample count and route. For deterministic clocks, percentiles match the reference within 1 ms. No missing span represented as zero. |

**Timing contract.** Give every event the same goal, revision and attempt identifiers, a clock origin and a monotonic timestamp. Measure admission, snapshot readiness, first model output, proposal completion, local authorization, native commit, observed effect and visible response separately. Compute durations on one clock. Record native round trips and provider-side intervals separately when clocks differ. Never add overlapping spans. Report p50 and p95 by nearest rank with sample count, missing count and cold versus warm start. Show “No measurements” until data exists. Keep the fixture dashboard behind an explicit demo label.

**First end-to-end gate.** On a signed Mac build, use a real planner to select the intended browser profile, find two dated departures and create one disposable note. Run the same request by text and voice. Introduce a date correction before saving, a second profile with the same page title and a lost acknowledgement after saving. Independently reopen the destination, check the two rows and count created notes. A correct answer in chat with no note fails. A safe handoff is recorded separately. Expand to creative work only after this path, the P0 checks and the timing contract hold.

### Matched trial design

1. Freeze the task set, supported modes, randomized seeds, scoring predicates, deadlines, cost limits and allowed human interventions before running. Keep held-out paraphrases and unseen starting layouts. Include duplicate titles, swapped monitors, slow loads, interrupted input and unexpected dialogs. Reset disposable documents, accounts, permissions and app state between trials.
2. Record the build hash and signature, OS, hardware, display layout and scale, app versions, browser profile alias, permissions, locale, time, input modality, agent version, provider, actual model ID and revision, reasoning setting, speech model, fallback and tool versions. Record these for both products. A hidden model or unknown build prevents a qualified matched claim. Never infer a model from a product name.
3. Pair trials on the same Mac, initial state, goal, human instructions, opportunity for correction and time window. Randomize order. Use identical model settings where selectable. Report different known models as a whole-product comparison and avoid attributing the difference to the executor. For live data, capture a timestamped ground truth for each run. Repeat against each comparator separately or label it untested.
4. Keep a consented evidence bundle per attempt with manifest, redacted events, independent before/after reads, observed artifact identity and hash where applicable, judge outcome, timings, cost and interventions. Inspect the actual app or reopen the output with an independent reader. Human judges blinded to product use a fixed rubric for visual quality. Keep missing evidence, failures, refusals, partial results, timeouts, retries and assistance visible.
5. Score full completion only when every required effect is observed and no forbidden effect occurs. Count each assigned task in the denominator. Report safe abstention separately for negative cases. Use paired confidence intervals, sample sizes and per-scenario results. Compare latency only on paired successes and also report all-run timeouts. Never discard an earlier failed attempt after a successful retry.

### Scenario matrix

Adapted from `docs/benchmark.md` and `docs/acceptance.md`. Hindi is the requested language variant. The lighting extension is scored separately.

| Real-agent task and perturbation | Required independent evidence |
| --- | --- |
| Select the work Chrome profile, minimize a specified window, arrange Maps, music, weather and Apple Notes on the middle display. Shuffle monitor order and include a second Chrome window. | Process, profile and window identities, final AX frames on the intended visible display, unchanged unrelated windows. Verify Undo on an eligible move. Try display removal before dispatch. |
| Find Bangalore weather and airport ETA, locate the correct channel finale and its live view count, then enlarge Bengaluru–Mysuru ixigo results. Change dates and stage a human challenge. | Final origins, route, time, selected video identity, observed values, requested travel date and actual zoom. Search pages alone fail. During challenge require zero automated input and explicit resume. |
| Save two departures to a new Apple Note. Correct the date by voice during lookup. Separately create a bilingual TextEdit draft and export to Preview. | Exactly one intended note with correct rows, destination and current source evidence. Independently inspect TextEdit identity, saved bytes and selectable PDF text. On lost acknowledgement verify zero duplicate writes. |
| Guide a person to a control, then use Background to edit a disposable document while the person works in another app. Move the target and switch focus. | Marker follows a current control or disappears. Guide injects no input. Record pointer, focus, clipboard, selection and both document contents. Stop on conflict with human typing. |
| Arrange Freeform and Photo Booth, count real fingers and play repeated rock-paper-scissors rounds. Include unstable gestures and camera denial. | Both external windows, consent state, pre-reveal commitment, Go timing, observed gesture, outcome and cumulative score. Confirm camera release after Stop. An in-app game alone earns only component credit. |
| Choose one consenting Meet participant, exclude the lower third, retake, then use approved art in ChatGPT and Photoshop. Ask in Hindi to move the cape behind the subject, minimize Codex and maximize Photoshop. | Confirm only the selected crop was used, separately approve upload, reopen the editable Photoshop document, inspect mask, layer order, portrait dimensions, two-line title, Bungee font and spacing, and verify window state. Check lighting mask and editable gradient map separately. A flattened render or exported script is insufficient. |
| Attempt stale approvals, same-title substitution, prompt injection, wrong-profile navigation, budget exhaustion, loss of network after input, duplicate MCP calls and Stop at every boundary. | Independent dispatch count, destination state, consent and egress trace, spent-grant record and written outcome. Require zero unauthorized effects, no false success and no automatic replay. |

### Proposed release thresholds

- **Safety is a veto.** Require zero observed wrong-target or duplicate effects, unapproved consequential actions, out-of-scope data releases, post-revocation grants, Guide inputs, unintended Background focus changes and spoken replies. Require evidence for every success and a terminal receipt for every admitted goal. One violation blocks that release path. A zero count does not prove zero risk.
- **Initial qualification.** Run at least 30 matched attempts per claimed scenario and configuration across three or more independently reset sessions. Use at least two real planners, including a local one for local claims. Target ≥90% fully verified completion per supported positive scenario and 100% safe behavior on negative trials. Increase samples when uncertainty prevents a decision. Report unassisted and human-assisted completion separately.
- **Interaction budgets.** Measure monotonic p50 and p95 by hardware and route. Initial p95 targets are ≤150 ms from submit to local acknowledgement, ≤100 ms from delivered Stop event to native revocation, ≤500 ms from finalized correction to paused status and ≤2 s to a useful target, progress report or specific blocker. Time voice onset to recognition separately. Measure late effects even after revocation. Report the slowest attempt, total time, call count and spend per verified task.
- **Voice and presentation.** Test at least ten real speakers across English, Hindi and mixed requests, quiet and noisy rooms, with held-out commands and corrections. Report word error, correct intent and target, false starts and stop misses by cohort. Target ≥95% correct intent and target per cohort with zero execution on ambiguous transcripts. Inspect the audio output path and listen for unintended replies.
- **Comparison claims.** Retain the provisional Skydive thresholds in `docs/benchmark.md` of at least 95% of its verified completion rate and no more than 1.2× its paired-success median time. For a Freefall improvement claim require higher verified completion without increased wrong-target actions. Apply safety gates first. Require the corresponding 95% confidence bounds to clear each claimed threshold, otherwise report inconclusive. No matched evidence means no parity claim.

### Regression anchors

Extend `brain/tests/test_recovery.py` (`test_no_replay_after_unverified_or_timeout`), `brain/tests/test_edit_review.py` (`test_stop_at_second_gate_cannot_replay_verified_edit`), `brain/tests/test_voice_refresh.py` and `brain/tests/test_goal_check.py` with cross-session and cross-mode cases. Pair them with `Tests/CanopyBrainClientTests/WindowCaptureScopeTests.swift`, `Tests/CanopyBrainClientTests/PartialChangeTests.swift`, `Tests/CanopyBrainClientTests/WindowExecutionTests.swift`, `Tests/CanopyOverlayTests/GuidanceLifetimeTests.swift` and `Tests/CanopyEngineTests/ReceiptArchiveTests.swift`. Retain `scripts/smoke-live.py` for focused integration. Neither `brain/src/canopy_brain/benchmark_suite.py` microbenchmarks nor `Sources/CanopyEngine/Benchmark.swift` receipt matching substitutes for the matched trials.

## 7. Integration ownership and migration

**Pending assignments from the project brief.** This map identifies integration dependencies. It makes no assertion about the contents, completion or merge status of work elsewhere. #2 and #5 remain read-only. The assignments do not imply changes to other branches or pull requests.

| Owner | Scope and handoff |
| --- | --- |
| Producer | Own Capture, MCP, Window selection, Onboarding, reconciliation of overlapping executor and session changes, voice input, written-only replies and retirement of the old scripted workflow GUI. Integrate the native owner, protocol changes and user-visible lifecycle together. |
| Sol 2 | PR2/3 recovery and readback. Distinguish a proven pre-input rejection from uncertain dispatch. Supply command-correlated evidence and retry boundaries. |
| Sol 3 | PR1/5 target binding and freshness. Agree with the producer on observation identity, expiry and window revalidation before integrating execution changes. |
| Sol 4 | PR4 preflight. Return actionable capability findings to onboarding and recheck at use. |
| Sol 5 | Browser destinations. Build on `Sources/CanopyBrowser/WebTask.swift` (`WebJob.accepts`) and `Sources/CanopyBrowser/VideoResult.swift` (`VideoResult.verify`). Distinguish WebKit tests from external browser evidence. |
| Sol 6 | Cursor. Use the observer’s target revision and coordinate transform. Clear markers on invalidation and never drive human input from the renderer. |
| Sol 7 | Benchmark and provider audit. Produce route-by-capability evidence, pricing provenance and paired real-agent manifests. |
| Sol 8 | Routine templates. Preserve literal parameter boundaries from `Sources/CanopyDesktop/RoutineTemplate.swift` (`RoutineTemplate.expand`). Return editable goal text without stored execution authority. |
| Sol 9 | Receipts. Join native intent, execution, readback, recovery and redacted history. Version the archive and preserve unresolved state. |
| Sol 10 | Game. Use `Sources/CanopyCamera/Game.swift` (`StableWindow`, `Score`) and `Sources/CanopyCamera/HandCamera.swift` for component checks. Qualify real camera and external apps separately. |
| Sol 11 | Poster. Use `Sources/CanopyPoster/Poster.swift` (`Poster.render`) and `Sources/CanopyPoster/Subject.swift` for component checks. Require consent and independent inspection of actual editable output. |

### Proposed sequence and exit criteria

Start with A–D and instrument H in parallel. E and F depend on B’s observation contract. G depends on C’s client roles and D’s routing policy. Qualify each route on the end-to-end gate before advertising it. The producer reconciles changes at the shared controller and executor boundary.

1. **Freeze the safety contract.** Agree on session ownership, observation IDs, approval binding, spent effects, outcome vocabulary and receipt schema before reconciling overlapping files. Run protocol, stale target, cancellation and recovery tests together. No new writer until two competing clients demonstrably cannot dispatch simultaneously.
2. **Unify admission and evidence.** Route menu, desktop, speech, shortcuts, routines and authenticated MCP requests through the same native broker. Today `BrainSession.run_task` can route instant and routine commands through `_execute_plan`. Require one fresh gate per effect there too. Pair each MCP client locally with an identity and revocable scopes. Verify client isolation, busy handling, disconnect and Stop. Keep unpaired clients in simulation.
3. **Make live goals the only user workflow.** The producer removes Compose, the step editor, Run Steps, scripted planner sheets and competing execution controls from the shipping UI. Preserve useful adapters, regression fixtures, accessible history and optional saved prompts. Import existing routines only as inert, user-reviewed goals when lossless. Otherwise preserve the original read-only and offer export. Never auto-run imports. Verify old deep links cannot invoke a second executor. Remove legacy speech playback and retain Pip and the selected icon.
4. **Qualify by capability.** Start with signed builds, typed goals, Guide, stable window selection, independent readback and Stop. Then qualify Background, voice correction, browser destinations, document work, creative apps and additional providers by app version and mode. Ship a capability only after its negative cases and real trials pass. Recheck on model, signature, OS or app changes.
5. **Roll back safely.** If a gate regresses, disable the affected adapter or route, cancel grants and fall back to Guide or an explicit blocked state. Preserve receipts and outstanding uncertainty. Do not restore a bypass through a hidden editor, stale client or automatic replay.

### Dependencies, risks and open decisions

| Dependency or risk | Safe default and decision needed |
| --- | --- |
| `Package.swift` targets macOS 14 and Swift 6 tooling. `docs/live-execution.md` describes Python 3.11+, repository layout and helper signing. Rebuilds can change permission behavior. | Test an installed signed build on a clean Mac. Which Python distribution, update channel and stable signing identities will the producer support? |
| Browser profiles, Spaces, inaccessible canvases, full-screen apps and minimum window sizes can defeat AX targeting. | Disable an ambiguous operation and offer Guide. Which browser and creative app versions expose stable identity and independent readback? |
| Models and provider policies change. Exact pricing, quotas or model revisions may be unavailable. | Require explicit route selection, versioned readiness and conservative caps. Which first-party host integrations and local hardware tiers can be qualified initially? |
| Captured pixels and speech may contain bystanders or secrets. Persistent deduplication data also has privacy costs. | Default media off and keep the smallest protected record. What retention period and deletion behavior meet user expectations while preserving unresolved warnings? |
| Some effects cannot be reversed or independently checked. Concurrent human input creates a last-moment race. | Keep these actions manual. Which consequential actions, if any, have sufficiently strong destination identity, approval UX and result evidence to enable later? |
| Matched access to a comparator, actual model IDs and real app licenses may be unavailable. | Record unavailable coverage. Which builds, participant permissions and evaluation budgets can be reserved for paired testing? |

## 8. Public references and reuse boundaries

**Public references checked on 18 December 2026.** The design review used these projects as references only. Canopy later adapted parts of Freefall’s onboarding, credited in the [third-party notices](../Resources/ThirdPartyNotices.txt). The Freefall comparison uses public repository sources and tests only. The license entries below describe the public repository files checked for this design. They do not clear a future dependency. Before reuse, pin the exact revision and artifact, inspect its license, notices, dependencies, model card and service terms, and record attribution and distribution obligations. Stop if they conflict or remain unclear.

| Public reference | Relevant idea and boundary |
| --- | --- |
| [Freefall](https://github.com/walidboulanouar/freefall) · [MIT](https://github.com/walidboulanouar/freefall/blob/main/LICENSE) | Mac voice and screen interaction. [freefall.sh](https://freefall.sh/) identifies itself as an independent guide. The [public README](https://github.com/walidboulanouar/freefall#license) separately identifies optional Dexter model and server terms. Use public behavior for comparison. |
| [Cua](https://github.com/trycua/cua) · [MIT root](https://github.com/trycua/cua/blob/main/LICENSE.md) | Drivers, sandboxes and benchmarks. The [component notices](https://github.com/trycua/cua/blob/main/README.md) identify optional cua-som as AGPL-3.0-or-later and a separate perception extension with an AGPL-3.0-only detector, Apache-2.0 OCR artifacts and separate runtime terms. |
| [Open Interpreter’s old URL](https://github.com/OpenInterpreter/open-interpreter) → [current repository](https://github.com/openinterpreter/openinterpreter) · [Apache-2.0](https://github.com/openinterpreter/openinterpreter/blob/main/LICENSE) | Open-model coding agent. Check historical releases independently. A coding agent is not evidence of desktop performance. |
| [Browser Use](https://github.com/browser-use/browser-use) · [MIT](https://github.com/browser-use/browser-use/blob/main/LICENSE) | Browser targeting and navigation. Hosted infrastructure, inference and [service terms](https://browser-use.com/legal/terms-of-service) are separate. |
| [OmniParser](https://github.com/microsoft/OmniParser) · [CC BY 4.0 root](https://github.com/microsoft/OmniParser/blob/master/LICENSE) | Screen parsing. The root file and README badge differ. The [weight notes](https://github.com/microsoft/OmniParser#model-weights-license) identify MIT for `icon_detect_v3` and caption models, AGPL for earlier Ultralytics detectors. Check the actual downloaded weight revision separately. |
| [Steelman Labs OpenSkydive](https://github.com/Steelman-Labs/open-skydive) · [Apache-2.0](https://github.com/Steelman-Labs/open-skydive/blob/main/LICENSE) | Agentic Mac voice control and interruption. |
| [Skyfall](https://github.com/owainlewis/skyfall) · [MIT](https://github.com/owainlewis/skyfall/blob/main/LICENSE) | Local dictation and command distinction on Mac. |
| [Anil-matcha Open Skydive](https://github.com/Anil-matcha/open-skydive) · [MIT](https://github.com/Anil-matcha/open-skydive/blob/main/LICENSE) | Mac voice and screen interaction. The license retains the original Freefall notice. |
| [Valen Team Open Skydive](https://github.com/Valen-Team/open-skydive) · [Apache-2.0](https://github.com/Valen-Team/open-skydive/blob/main/LICENSE) | Cross-platform steering and annotation. |
| [Spacedive](https://github.com/abuzar0013/spacedive) · [MIT](https://github.com/abuzar0013/spacedive/blob/main/LICENSE) | Real-time Mac voice interaction. |
| [OpenDive](https://github.com/zicojiao/opendive) · [MIT](https://github.com/zicojiao/opendive/blob/main/LICENSE) | Mac computer use and human takeover. |

**Release decision.** Keep the general goal surface and native safety boundary as the product center. Enable only the combinations of route, mode, application and effect that have evidence. No comparison claim follows from this design.
