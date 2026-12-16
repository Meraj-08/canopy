# Alpha execution path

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

## Beyond this slice

The deterministic command grammar is the only planner. Future milestones include a provider adapter contract, voice, scoped CLI and MCP clients, durable receipt review, duplicate disambiguation, separate approval flows and qualified background profiles. Live cross-process testing, multi-display hardware tests and matched benchmarks against Skydive and Freefall remain outstanding.
