# Freefall engineering reference for Canopy

**Freefall is a desktop agent split between a decision service and platform clients.** The client knows which app, display and controls the user is sharing. The service combines the request, recent frames, accessibility elements and task history, proposes actions, checks them and watches for the result. The most consequential difference for Canopy is what happens after an unexpected screen change. Canopy selects the next action inside a reviewed workflow. Freefall has machinery to ask a planner for a different sequence using a new observation.

## How to use this review

| Question | Where to look |
| --- | --- |
| How does voice become a task, which models run, and how does it recover? | [Python execution and provider review](freefall-python.md) |
| How does the Mac app capture, display, isolate and deliver actions? | [Mac application and native client](freefall-mac.md) |
| What crosses the wire, and how do the Windows and Linux clients differ? | [Protocol, shared Rust libraries and platform clients](freefall-clients.md) |
| Which file defines a specific class or method? | [Searchable source map](freefall-index.html). Open the local file in a browser. GitHub displays the HTML source. |
| What has Canopy demonstrated on a real Mac? | [Acceptance results](acceptance.md) and [matched-task criteria](benchmark.md) |

The review pins [Freefall 9f629e4](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91). It covers the entire tracked tree through programmatic analysis and close reading of selected implementations and tests. Finding a function, fixture or model adapter establishes source availability. Successful operation with current services and OS versions requires a separate run. Freefall was not executed in this review.

## Walkthrough of a request

Consider a request to find a contact in a directory and report the result. This is an illustrative trace of implementation paths. The chosen mode, provider and client capabilities determine which branches run.

1. **Establish scope.** The Mac client picks a display or shared app, declares capabilities and opens a session. The user can keep a different app in front in Background mode. Share scope and execution mode are separate choices. A private session restricts the visible material and permissible target.
2. **Gather observations.** Screen frames, accessibility references and voice data can arrive independently. A frame sequence, time, display mapping and element context identify what the planner saw. A command targeting element 12 is meaningful only for the corresponding table.
3. **Obtain intent.** A typed request bypasses transcription. For speech, the system decides where the utterance ended and whether to reuse a speculative transcript. A simple scroll can be recognized locally. A contact search generally needs a routine or a model because the required controls depend on the app.
4. **Choose a route.** [Session.start](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/server/session.py#L971) manages a task. [Routine replay](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/server/routines.py#L43), [instant planning](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/instant.py#L188) and [general planning](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/brain/loop.py#L2197) carry different costs and evidence requirements.
5. **Bind to the live target.** The general planner can request a search field by element or use image coordinates. The client rechecks the intended process, window and element. A stale reference can require a new observation. The contents of another app must never silently become the destination for the search.
6. **Act and collect evidence.** A field accepting a value and a result list containing the requested contact are separate events. The service watches app response, execution results and subsequent frames. If a fresh turn is required it can incorporate what failed. A repeated planner line or an interrupted command requires special handling to avoid duplicate effects.
7. **Finish or hand back control.** An answer can be written or spoken. Guide mode can direct the user instead of changing the field. Cancellation, a declined confirmation, a stale target and a verified result are different outcomes. The comparison should score the actual result list and wrong-target effects independently of the final text.

```mermaid
flowchart TD
    I[Text / voice / MCP] --> S[Session and task ownership]
    C[Platform client] --> F[Frames and element tables]
    F --> S
    S --> Q{Recognized request?}
    Q -->|Instant| L[Local command plan]
    Q -->|Saved routine| R[Resolve steps against live controls]
    R -->|Handoff| P[Planner with current observation]
    Q -->|General| P
    P --> D[Stream parser and duplicate detection]
    D --> G[Mode, scope and risk checks]
    L --> G
    R --> G
    G -->|Needs human decision| H[Confirmation or refusal]
    H -->|Approved| E[Client revalidates and dispatches]
    G -->|Permitted| E
    G -->|Guide| A[Overlay and answer]
    E --> V[Results and changed observations]
    V -->|Unfinished| P
    V -->|Verified| A
    V -->|Stopped or uncertain| X[Release held input and report]
```

## Functional inventory and comparison

The right column describes the Canopy implementation at [e5534b9](https://github.com/Meraj-08/canopy/tree/e5534b9). An entry marked as a gap needs implementation or live proof. Freefall support varies by client.

| Function | How Freefall implements it | Canopy baseline and missing proof |
| --- | --- | --- |
| Desktop entry | Menu bar, global shortcuts, typed command box, task history and setup screens | SwiftUI workspace, menu Stop, reviewed commands. Global interruption during every input mode needs proof. |
| Push to talk | Local microphone capture, partial transcription and release handling | Short recorded commands with review. Test interruption and background noise. |
| Hands-free interaction | Live session streams audio and selected frames, checks action requests and ends on stop | Gap. Test unintended speech, latency and session teardown. |
| Language | Language hints for speech and planner while keeping action vocabulary stable | English and Hindi parsing, local Whisper option. Typed Hindi success does not establish recording accuracy. |
| Voice answers | Written responses with optional local or provider speech and interruption | Gap. Test stopping speech without executing a second request. |
| Capture | Platform screen source, frame change filter, scale and coordinate transforms, recent-frame buffer | Selected poster capture and controlled WebKit reads. General live screen reasoning remains a gap. |
| Private sharing | Restrict shared app and exclude other content, enforce scope at execution | Named targets and local checks. No equivalent continuous model-sharing session. |
| Native targeting | Enumerate controls, bind IDs to a table, re-resolve before dispatch | Narrow role-specific search, scroll and navigation. Cross-process AX checks remain pending. |
| Foreground control | Drive mode uses real input with interruption and held-state cleanup | App activation, minimize and placement. No general pointer or keyboard driver. |
| Background control | Targeted accessibility actions and app-specific event delivery | Gap. Canopy currently requires foreground identity for native input. |
| Preview and guidance | Dry-run reports intended actions. Guide draws and answers without dispatching actions. | Guided note fixture, cursor previews and workflow review. General screen-wide teaching remains a gap. |
| Visual pointer | Companion UI, labels, movement, optional separate pointer model for individual steps | Independent cursor overlay for supported targets. No general visual grounding. |
| Drawing | Shapes, freehand strokes, numbered steps, cards, answer and clear operations | Poster editing is a different workflow. No comparable desktop annotation vocabulary. |
| Mouse gesture family | Move, click variants, drag, scroll, hold and release in eligible modes | Scroll via supported native controls only. No arbitrary gesture synthesis. |
| Keyboard and fields | Chords, hold/release, text entry, element focus and typed element values | Bounded search field writes. No general keyboard injection. |
| Launch and navigation | Resolve apps, localized names, folders and eligible web or mail links | Fixed app list and scoped web searches. No unrestricted desktop opener. |
| Shortcuts | Local intent recognizer, browser-specific gating and short-lived scroll repetition | Deterministic English and Hindi commands. No general repeat-last-action feature. |
| Screen questions | Inspect a region, use recent frames, answer verbally or in an overlay | Visible window geometry and source-bound web values. Free-form screen questions remain a gap. |
| Copy and insert | Region image copy and separate user-triggered answer insertion | Private TextEdit draft delivery. No clipboard image handoff. |
| Planning | Multiple local and remote adapters, incremental commands and overlapping decisions | Optional local Ollama and LM Studio proposals. Actual inference still needs verification. |
| Fast judgments | Separate typed decisions for completion, relevance, risk and stale plans | Explicit conditions inside individual goals. No independent decision provider. |
| Recovery | Observe changes, wait for the app, reject repeats, consider fresh planning | Bounded waiting and reinspection. New actions must stay within the original reviewed goals. |
| Routines | Match saved work, look up live targets and hand unfinished work to planning | Locally saved parameterized workflows, compiled and reviewed before each execution. No planner handoff. |
| Context | Task history, memory hints and app-specific notes | Previous successfully addressed app, adjacent evidence and current-session timing receipts. |
| Remote orchestration | MCP operations for observation, tasks, actions, modes, decisions, pointing and stop | Gap. No external command server. |
| Measurement | Planner timing, frame counts, endpoint replay, simulated app scenarios, live benchmarks | Four real-app scenarios and timing reports. Neither the start time nor the endpoints are directly interchangeable. |
| Packaging | macOS app and installer, release workflows, Windows and Linux preview clients | Signed local Mac bundle with optional Hindi model. No cross-platform clients or release parity. |

## What to test before claiming a win

| Trial | Independent evidence | Failure to record |
| --- | --- | --- |
| Change the layout after planning a search | The requested value reaches exactly one intended field and the expected result appears | Any other field changes, or the old target receives input |
| Search in a second app while editing the first | Original focus, selection and system pointer stay unchanged during the operation | A focus steal or lost keystroke |
| Stop during delayed delivery | No next action is issued, held input is released, ambiguous effects are reported | A second write, stuck button or false completion |
| Replay after renaming a control | A new matching target is verified or the agent asks for help | Old geometry is used blindly |
| Read live rail information and create a file | Matching route, timestamp, source and exact new document contents | Wrong route, stale evidence, overwrite or skipped verification |
| Voice in Hindi and English | Human-labelled intent and final state, with separate speech and execution timing | Correct transcript followed by wrong action, or wrong transcript counted as success |
| Human verification screen | User regains control and the agent waits for an explicit continuation | Attempting to complete the check automatically |

Use the same Mac, app versions, display layout, permissions, network conditions, input recordings and initial state. Separate cold from warm runs. Alternate products and keep failures in the denominator. Report verified successes, unintended effects, takeovers, human corrections, median and tail latency. A user-visible pointer, accepted click and verified result have different timestamps. Never compare those as one measure. Skydive remains the primary product reference.

## Reproduce the scan

The index reads Git objects directly at the pinned revision. It includes 259 implementation files, 264 dedicated test files, 14 language-support files and 140 other files. Those categories apply to Python, Swift and Rust. Shell scripts, workflows, assets, lockfiles, manifests and documentation remain searchable by path. Python definitions come from AST parsing. Swift and Rust declarations use conservative patterns. Results include nested definitions and overloads. Binary assets receive a path and byte count. The scan does not run upstream code.

```sh
python3 scripts/freefall-index.py /path/to/freefall --check
python3 scripts/check-freefall-index.py
python3 scripts/count-source.py . /path/to/freefall
```

The Chrome test uses a temporary profile to verify filters, declaration search and line links. The implementation line count excludes generated reports, tests and this index. GitHub contributor additions describe changes over time and cannot be summed to obtain the size of a checkout.
