# Offline planner replay

Run `python benchmarks/speed/run.py` with the brain dependencies available. To
compare revisions, copy the same runner into the corresponding path in each
checkout. It imports the checkout's source and scripted desktop. No model,
network or Mac input is needed. For a single-command planner, also run
`PYTHONPATH=brain/src python brain/tests/test_planner_workloads.py`.

The runner mirrors the five tasks in test_planner_workloads.py. It explicitly
marks the synthetic scans complete on **both** revisions so a unique tab can
be resolved locally. This adds 28–43 estimated tokens per baseline task.
The fake planner indexes its script by observed desktop actions and rejected
refs. When offered advance, it opts in for open and type. It limits the prefix
before deliberately injected stale refs so they still reach the planner.
The test checks exact actions, absence of duplicates, step states, outcome,
three waits in slow and three invalid proposals in layout. Send stays dispatched
without proof. All four completed cases still require independent goal review.

| Case | Calls before → after | Estimated tokens before → after | Local ms/step before → after |
| --- | ---: | ---: | ---: |
| Mixed | 20 → 8 | 26,106 → 5,702 | 0.751 → 0.547 |
| Slow | 26 → 15 | 34,371 → 10,689 | 0.729 → 1.378 |
| Layout | 29 → 16 | 39,170 → 11,883 | 0.691 → 1.359 |
| Send | 28 → 11 | 38,484 → 8,087 | 0.810 → 0.941 |
| Hinglish | 32 → 12 | 44,701 → 9,674 | 0.705 → 1.163 |
| Total | 135 → 62 | 182,832 → 46,035 | |

Baseline 33eb69b, updated code on product base 7e32afe. Each system message,
serialized prompt and output is charged ceil(UTF-8 bytes / 4), without cache
discounts. The runner splits prompt costs by JSON field, assigning rounding
to context. Timing is median wall time over five runs divided by expected
actions, excluding fake planner time and requested sleep (150 ms in slow).
It includes scheduling, fake desktop and permit overhead. On this shared
machine timing varied substantially. No local latency improvement is established.

DeskDive's src/models/brain/anthropic.rs puts a cache boundary on stable tool
definitions. Its history.rs also accounts for stateless requests needing fresh
images. Here instructions and goal form a stable prefix and verified history
is compacted. Each stateless request retains current controls and any eligible
current image. Live cache hits, provider token counts, planner adoption, native
reliability and end-to-end latency remain unmeasured.
