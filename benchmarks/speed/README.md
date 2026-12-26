# Speed checks

Two offline runners. Neither uses a real model, network or Mac input.

## Submit to first verified step (simulated)

`python benchmarks/speed/first_step.py --runs 20 --output /tmp/speed.jsonl`

The brain, router, HTTP client, safety gate, permits and telemetry are the real
ones. The model is a loopback server with **fixed delays** and the Mac is a
scripted peer. To compare revisions, copy the runner into the other checkout
and alternate the runs. `scripts/latency-replay.py compare` reads the output.

Measured 25 December 2026, 774dbbcc against this branch. Three alternating
rounds of 20 runs each, on a busy shared Mac. Delays: new connection 120 ms,
first token 400 ms, chunk 10 ms, app 20 ms. Each run has three steps and five
model calls. The ranges cover the three rounds.

| Simulated | Before p50 | After p50 | Before p95 | After p95 |
| --- | ---: | ---: | ---: | ---: |
| Submit to first verified step | 606–608 ms | 583–585 ms | 609–636 ms | 590–617 ms |
| Submit to finished task | 3,029–3,031 ms | 2,526–2,535 ms | 3,034–3,067 ms | 2,533–2,570 ms |
| Connections per task | 5 | 1 | | |

Where the first step goes, as the range of the three p50 values:

| Stage | Before | After | Set by |
| --- | ---: | ---: | --- |
| Open the connection | 122 ms | 122 ms | stub |
| First token | 401 ms | 401 ms | stub |
| Text of the reply | 35–36 ms | 35 ms | stub |
| App | 21–22 ms | 21–22 ms | stub |
| Waiting after the text was confirmed complete | 24 ms | 1 ms | Canopy |
| Everything else in the brain | about 3 ms | about 3 ms | Canopy |

The floor with these delays is 570 ms, or about 580 ms as the timers really ran.
Canopy's own share fell from about 27 ms to about 4 ms, so little is left to
remove here. The saving is the time a provider takes to send its token count
after the text. With a real provider that time is **unmeasured**.

A first line that ends in a newline was already sent before the reply ended. The
last line has no newline, so it now goes once the provider confirms the end of
the text. Unconfirmed text is never sent, because the line could still grow.
Every step passes the same checks. A later error or Stop blocks the next step.

The first call still opens its connection, because Canopy contacts no provider
before a request needs a model. Building the HTTPS client is not in these
figures. It took about 6 ms p50 and 11 ms p95 on this Mac.

On the Mac, a press with no readable proof still waits the full 1,200 ms after
it is sent. Ending that wait early on a still window was tried and dropped: an
app that reacts after 600 ms would be read too soon. An app slower than 1,200 ms
can still be read before it reacts. Such a press is recorded as sent, not
checked, and is not repeated on its own.

A stream that closes before its end cannot be reused, so a model that keeps
writing after its first command still costs a new connection on the next call.
Plan routes, local servers and a user's own compatible server are unchanged.

## Offline planner replay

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
The replay checks exact actions, absence of duplicates, step states, outcome,
three waits in slow and three invalid proposals in layout. Send stays dispatched
without proof. All four completed cases still require independent goal review.

| Case | Calls before → after | Estimated tokens before → after | Local ms/step before → after |
| --- | ---: | ---: | ---: |
| Mixed | 20 → 8 | 26,106 → 5,702 | 2.288 → 3.233 |
| Slow | 26 → 15 | 34,371 → 10,689 | 1.934 → 1.91 |
| Layout | 29 → 16 | 39,170 → 11,883 | 3.459 → 2.365 |
| Send | 28 → 11 | 38,484 → 8,087 | 23.121 → 1.75 |
| Hinglish | 32 → 12 | 44,701 → 9,674 | 17.434 → 2.929 |
| Total | 135 → 62 | 182,832 → 46,035 | |

Baseline d63c3e3, compared with the bounded navigation change in this branch. Each system message,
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
