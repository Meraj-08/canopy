# Reviewed desktop workflows

```mermaid
flowchart TD
    E[Desktop editor or reviewed suggestion] --> P[WorkflowPlan.parse]
    P -->|invalid line or missing evidence source| H[Keep editor open]
    P -->|up to five expanded goals| R[Review and Run steps]
    R --> X[ExecutionEngine]
    X --> O[Observe current goal]
    O -->|satisfied| V[Record verified evidence]
    O -->|waiting| T[Wait within deadline]
    T --> O
    O -->|ready| G{Fresh action ID and budget?}
    G -->|yes| A[Dispatch once]
    A --> O
    G -->|no| B[Stop and show status]
    O -->|blocked or cancelled| B
    V -->|next reviewed goal| O
    V -->|last goal| D[Complete]
    B --> M[Redacted RunReceipt]
    D --> M
    M --> S[Recent runs in memory]
    M -->|opt-in benchmark| J[Validate scenario and emit JSON]
```

Desktop commands use goal-specific observations. A new run gets a fresh engine and goal instances. The workspace prevents simultaneous runs. A verified result is available only to the next goal. A save consumes it as text and cannot turn a page into another command. There is no automatic replay of an uncertain action. The Field Notes coordinator below uses a separate journal.

| Adapter | Evidence | Stop conditions |
| --- | --- | --- |
| Desktop | Bundle and foreground process, AX window geometry or minimized state | Focus drift, missing permission, unverified placement |
| WindowInspection | AX focused frame or repeated matching visible geometry for a single process | Inactive app, changed process or unstable window |
| AccessibleSession | Rebound element, verified field value, scroll direction or document identity | Ambiguous match, changed control or unexpected value |
| WebTask | Current pane and navigation, expected URL and matching page evidence | Human challenge, changed page or timeout |
| DocumentSession | New private file, identity and bytes, TextEdit delivery and foreground, AX document identity when available | Replacement, repeated delivery or missing evidence |

# Field Notes execution path

```mermaid
flowchart TD
    UI[SwiftUI command and mode] --> W[Workspace on MainActor]
    W -->|Local demo| D[Locked in-memory Demo]
    W -->|Native fixture| A[AXWindow bound to Field Notes]
    W --> C[Coordinator actor]
    C -->|observe| I{WindowDriver}
    I --> D
    I --> A
    D --> S[Snapshot of targets and selection]
    A --> S
    S --> P[Allowlisted command and unique target]
    P -->|Frame and label only| O[Click-through AppKit cursor]
    P --> R[Compare a fresh snapshot]
    R -->|Changed| X[Stop or ask for a new request]
    R -->|Guide or Preview| H[Read-only result]
    R -->|Already selected| V[Check title and ID]
    R -->|Assist| J[(SQLite intent)]
    J --> B[Driver revalidation]
    B --> T{Single-use dispatch permit}
    M[Menu or window Stop] -->|Cancel| T
    M -->|Hide| O
    F[Native app activation change] -->|Cancel| T
    T -->|Denied| X
    T -->|Granted| E[AXPress or local demo transition]
    E --> N[Read selection again]
    N --> V
    V -->|Mismatch within deadline| N
    V -->|Match or timeout| L[Verified or incomplete]
    E -->|Observation lost| U[Unknown]
    L --> Q[(Update journal if intent exists)]
    U --> Q
    Q --> H2[Show receipt]
    H --> H2
    X --> H2
```

## Invariants

- The coordinator holds one action lane per app instance across suspension points. Each run receives a new permit. Stop can revoke it without waiting for the actor. The successful locked consume defines the dispatch boundary.
- Snapshot equality includes the selected note, target list and frames. The native driver rechecks app identity, window identity, frontmost state and control before pressing. A final macOS race remains between validation and dispatch.
- The overlay has no access to the driver. Its tip is computed in logical screen points, using the primary screen to convert Accessibility coordinates into AppKit coordinates.
- Each action gets at most one press. Verification may read again. A different window after dispatch yields an unknown result. A timeout without a matching title and ID is incomplete.
- Journal recovery is review-only. The prototype displays a count of unresolved records. It does not reconstruct a task or issue input on startup.

## Desktop workspace

The Desktop tab has a separate, bounded execution path. Apple Speech or the optional Hindi Whisper subprocess produces editable text. A deterministic parser builds a reviewed list of up to five intents. The app performs these in order, checking for cancellation and evidence between steps. No arbitrary shell command is accepted. Activation uses NSWorkspace, and placement reads the focused Accessibility window and verifies a frame within two points of the goal. Switching to a built-in tool opens its workspace. It never starts a recording or exports a file by itself.

The desktop path shares the cursor renderer for destination feedback. It does not yet share the Field Notes journal or single-use grant implementation. It keeps only the most recent successful app for follow-up requests. Separate app instances have separate execution lanes.

## Optional services

The planner sends a user-selected request to a fixed loopback endpoint. Redirects are declined and responses are bounded. The returned text must parse into supported intents before review. No inference service is required for built-in commands. Browser text extraction stays inside the web workspace. Page values never become executable commands.

Desktop placement uses the selected display’s visible work area in Accessibility coordinates. It shrinks the window if necessary, moves it to the destination and only then grows it. Each write rechecks focus and the exact window. Success requires an observed frame within two points of the request.

## Remaining qualification

Live camera and microphone trials, Photoshop execution, broad speech recognition and matched video benchmarks are separate from fixture and unit tests. An open-ended planner, duplicate selection, CLI and MCP clients, durable receipt review and qualified background actions remain future work.
