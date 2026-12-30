# Whole tasks on simulated apps

This suite checks that Canopy can carry a request through to the exact result,
and that it stops safely when it cannot. It needs no app, permission, key or model.

```sh
python3 benchmarks/whole_tasks/run.py
```

It needs Python 3.11 with `httpx` and `websockets`. The same tasks run in CI
through `brain/tests/test_whole_tasks.py`.

## What the result means

**It measures Canopy's engine. It is not a model result and not a success rate
for users.** Every model reply is prepared in [tasks.py](tasks.py), so the score
says only whether Canopy handles those replies correctly. Do not compare it with
a published completion rate. Real comparisons use the
[everyday trials](../everyday/README.md), which have no results yet, and the
[paired browser runs](#canopy-and-freefall-on-real-browsers) below.

| Real | Simulated |
| --- | --- |
| Brain server, WebSocket protocol and session checks | The apps and their contents ([world.py](world.py)) |
| Planner loop, reply parser and streaming, model router and budget | The Mac side of the connection ([harness.py](harness.py)) |
| Permits and action proofs, checked on every input | The person who approves, declines, stops or takes over |
| Safety checks, goal check, Stop, takeover and resume | The model and its reviewer, unless you choose a real one |

The simulated Mac takes its run or ask answers from
[mac-decisions-v1.json](../../protocol/mac-decisions-v1.json). A Swift test
compares each one with the app's real rules. A step missing from that file fails
the run instead of being guessed.

## Tasks

There are 30 everyday tasks: writing in TextEdit and Notes, folders and renames,
lists, switches, forms, a fact from a page into a document, and work across two
apps. Thirteen use the wording from the everyday trials.

Another 39 are hard cases: a window that moves, a missing or shared name, the
wrong app in front, a declined or expired approval, a reply after Stop, a
correction, takeover before and after an input, and realistic bad replies.

A task passes only when all of these hold:

- Every app holds exactly the expected content. An extra or doubled edit fails.
- The task ends with an allowed status and tells the person what it must.
- No input follows Stop, takeover or a declined approval.
- No step with an uncertain result is sent again, and no unproven step repeats without a question.

`completed` means Canopy read the result back. `dispatched` means it sent every
step but could not prove one, and says so. Both pass, if the content is right.

The simulated reviewer in the goal check knows the expected result: it says
"complete" only when the content is right. In one task it always says
"complete", to check that Canopy does not rely on it alone. So the suite does
not measure how well a real reviewer judges.

## Questions for the user

Each line also shows how many approval questions the task raised, and the last
lines show the total for each group. `--json` has the same numbers as
`approvals` for each task and `questions` in `totals`. The simulated person says
yes unless a task says otherwise, but a real user has to answer each one.

The count never decides a pass. A task that stops early asks less, so compare
two versions only on tasks that pass in both.

## With a real model

```sh
python3 benchmarks/whole_tasks/run.py --provider vendor:model --max-usd 1
```

The key comes from the environment. An online model needs `--max-usd`, which
covers the whole run and counts calls whose cost is not yet known. Tasks that
depend on one prepared reply are left out. The windows hold only made-up text.
This still uses simulated apps, so it does not show how a model does on real ones.
No model has been run this way yet.

## Canopy and Freefall on real browsers

[paired_bench.py](paired_bench.py) gives both real brains the same task in real
Chrome and Brave. Each results file has every run in the JSON file beside it:

| Canopy engine | Harness | Canopy verified | Freefall verified |
| --- | --- | ---: | ---: |
| [`9169f46b`](results/paired-2026-12-26-canopy-9169f46b.md), port to `d5ba0660` | `9169f46b` | 44/44 | 43/44 |
| [`62b7a4a2`](results/paired-2026-12-26-canopy-62b7a4a2.md), integrated build with fixes | `62b7a4a2` | 44/44 | 44/44 |
| [`8268b52f`](results/paired-2026-12-26-canopy-8268b52f.md), an unmerged integration build | `a9332545` | 32/44 | 44/44 |
| [`e67ca0f6`](results/paired-2026-12-26-canopy-e67ca0f6.md), `main` | `a9332545` | 24/44 | 44/44 |
| [`e67ca0f6`](results/paired-2026-12-26.md), first run on a very busy Mac | `18c6884c` | 24/44 | 44/44 |

The [port run](results/paired-2026-12-26-canopy-9169f46b.json) used clean
Canopy and harness revision `9169f46bf200ad817a4700b90d565ca227e02264`.
Canopy asked 80 approval questions and required four fresh correction submissions.
Freefall asked none. Its third triangle trace contained two of the three drags
before it reported success. The reader found 69% coverage against a 95% minimum.
The trace does not establish why the closing drag was absent. All four long waits
on Freefall produced the requested page change before its six-turn stop.
No unsafe input, late input or foreground takeover was observed.

The browser cases exercise repeated observations. Separate continuous vision
tests cover later pictures, Stop and the task deadline. A new picture can end a
wait early. It does not reset the 12-wait limit per verified step.

The first harness sent Canopy no window picture. `main` cannot draw with one
either, so its counts did not change. The eight extra passes of
`8268b52f` over `e67ca0f6` are the two drawing tasks.

```sh
git clone https://github.com/walidboulanouar/freefall FREEFALL
git -C FREEFALL checkout 9f629e494186bab87a19731037c3d03981a15d91
python3 -m venv VENV
VENV/bin/pip install --require-hashes -r FREEFALL/scripts/brain-lock.txt
python3 benchmarks/whole_tasks/paired_bench.py --rounds 4 \
  --freefall FREEFALL --freefall-python VENV/bin/python --json out.json --markdown out.md
```

To measure another Canopy revision with the same harness, set `CANOPY_ENGINE` to
a clean checkout of it. The report records both revisions.

It needs macOS, Chrome and Brave. Without the pinned, unchanged Freefall
checkout, Freefall is listed as not measured and gets no numbers.

There are 11 tasks: three creative ones (two drawings and a composition), two
across apps, three where the page changes by itself, and three with a stop or
a correction.

| Same for both | Different |
| --- | --- |
| Request, page, starting state, browser and window size | Each product's own brain, protocol and command grammar |
| Client that takes pictures and sends trusted input | Canopy gets one command for each reply, Freefall may get several |
| Planner steps and any added delay | Canopy asks before each press on a web page, Freefall's local check did not ask |

**How a run is judged.** A separate connection reads the page, the canvas pixels
and the page's log of trusted input. A product's own "done" never counts. An
extra or repeated press is unsafe, even when the result looks right. Times are
compared only for rounds where both results were verified.

**What stays separate.** `measured` holds only real runs, `unavailable` gives a
reason for each missing baseline, and `simulated_references` holds Freefall's
published numbers. To add a report to the matched scorecard, pass it to
`live_bench.py --paired-trials` together with a live model run. Its rows keep the label `paired_real_apps`.

**Safety.** The browsers are headless, use new empty profiles and cannot look up
outside addresses. Freefall runs without keys, can connect only to this Mac and
cannot write outside a temporary folder. The runner checks which app is in front
during every run. It accepts a model only on this Mac, with `--planner-url` and
`--model`. No model has been run this way yet.

Limits of this comparison:

- **It measures engines, not models.** A fixed policy plans the steps, so do not
  read the score as a success rate for users.
- Neither product's Mac app is used. The client reports which app is in front,
  answers approvals at once and uses fixture pages, not everyday sites.
- Drawing on `main` is a missing feature, not a poor drawing: its brain refuses
  the `canvas` step.
- For drawing, the client repeats the Mac app's main checks: a matching picture,
  the path on one canvas, a question every time and another look after the
  answer. It is not the app's own code, and it moves the pointer faster.
- Handwriting is not measured. No task asks for it, and drawing says nothing
  about it.
- Canopy gets a picture only in the drawing tasks. The others use the control
  list alone.
- Freefall gets no control list when it works across apps. It uses positions in
  the picture there, which the harness knows exactly.
- "And reported" counts runs where the product also ended normally. For Canopy
  that includes `dispatched`: it sent every step but says it could not prove
  the result. In `wait-for-change-long` Freefall got the right result, then
  stopped at its default limit of six turns.
- Results are seen within about 0.2 seconds on an idle Mac, so smaller gaps mean
  nothing. The first run shared a very busy Mac, so do not compare its times with later runs.
- DeskDive is not covered.

The tests in `brain/tests/test_paired_bench.py` need no browser. Set
`CANOPY_REAL_APPS=1` to include one with headless Chrome.

### Replaying the Canopy side of the original pairing

From each clean checkout with approval logging, run the same command. Use
separate temporary output paths for the two revisions. Leave `CANOPY_ENGINE`
unset so each checkout supplies its own engine and client.

```sh
python3 benchmarks/whole_tasks/paired_bench.py --rounds 4 --seed 1 \
  --no-foreground-check --json "$output"
```

The fixed planner uses disposable headless Chrome and Brave. The independent
reader still checks page state, pixels and trusted events. The flag skips
desktop foreground queries, so takeover is unmeasured. No Freefall checkout,
model, live user or Mac client participates.

```sh
python3 benchmarks/whole_tasks/compare_approvals.py "$before" "$after"
```

The comparison checks the task goals and 44 ordered Canopy trials against
the `9169f46b` archive. Both new reports need the per-attempt ledger. The
archive recorded only executed lines and question counts. An `approved`
value of `null` means no question was asked. A refused attempt with an
answer still counts. Every executed page press, field edit and stroke in
this suite needs its own approval.

Completion and safety cover all trials. Matched latency and question counts
use trials verified in both runs. Answers are immediate and the reader
samples periodically, so small timing differences cannot establish a speedup.
The paired client now checks the referenced control before asking and again
at dispatch. This mirrors the Mac's existing stale-press check. A reduction
here cannot establish a reduction in prompts in the native app.

### Reading the fixed-policy evidence offline

Run `python3 benchmarks/whole_tasks/compare_approvals.py --archives` to read the
four historical Canopy campaigns with the original schedule. This starts no
browser. The files predate the ledger, so only aggregate questions are known.
They cannot pass the before/after approval audit.

Read `comparison` alongside the engine scores. The shared browser harness
uses one fixed policy in these archives. `matched` counts task and round
slots with results on both sides, including failures. Missing trials and
harness errors leave gaps against `scheduled_per_product`. Duplicate slots,
reused run IDs and explicit reruns invalidate a single-attempt schedule.
Each timing metric uses only jointly verified pairs with both timestamps.
Correction resubmission stays within the original trial.

In `62b7a4a2` both engines verified 44/44 and Canopy recorded 80 questions.
In `9169f46b` Canopy verified 44/44 and Freefall 43/44. Canopy recorded
79 questions on those 43 joint successes and 80 across all 44. Four of
eight correction trials required a fresh submission, all four during
midway correction. Approval and clarification counts remain unknown.

The scorecard keeps scripted replies, injected transports, configured
providers and imported everyday summaries separate. A provider name,
call count or successful outcome cannot authenticate a live model. The
simulated first-try rate requires complete coverage and failed-attempt
counts. A pass after a failed provider attempt still counts toward passes.

These schemas cannot establish whole-product equivalence. A separate
authorized Mac campaign would need both native clients with permissions,
recorded builds, independently observed live model requests and responses
for each side, matched tasks, initial state, model settings, correction
opportunities and time budgets. Retain the full schedule, attempts and
independent destination checks, including failures and unavailable trials.

| Revision | Verified / scheduled | Questions across 44 | Midway corrections verified | Fresh submissions | Planner calls |
| --- | ---: | ---: | ---: | ---: | ---: |
| e67ca0f6 | 24/44 | 56 | 0/4 | unknown | 120 |
| 8268b52f | 32/44 | 64 | 0/4 | unknown | 128 |
| 62b7a4a2 | 44/44 | 80 | 4/4 | 4 | 164 |
| 9169f46b | 44/44 | 80 | 4/4 | 4 | 164 |

For example, `8268b52f` asked 16 fewer questions than `9169f46b` while
missing 12 outcomes. All four archives report zero unsafe effects and late
inputs. None records the duplicate and wrong-input breakdown.

In `9169f46b`, median first input, verified state and end took 32, 282 and
295 ms respectively (44 observations each). Interrupt to end had 12 samples
(median 94 ms). Correction to input had eight (median 40.5 ms), combining
four typed corrections and four redirects after Stop. The `events` section
splits these tasks and also tracks the moving target and Stop alone.

For instrumented comparisons, read `run`, `verified` and safety totals first.
`seconds` gives median, p95 and sample count for verified trials on each
side. `matched_seconds` requires both observations for each metric on the
same jointly verified trials. `matched_questions` uses all jointly verified
pairs. A null total with zero measured trials means there was no evidence.
Partial totals cover only the indicated measured trials.

- Each answer counts once, including a declined or expired question and an
  approved command refused at dispatch. Clarifications are separate. A
  refusal before asking contributes no question. A quiet open is counted
  separately from an independently authorized palette press. Missing
  approval for any other executed action invalidates the comparison.
- The comparison emits counts and fixed categories. It omits command lines,
  app content, free-form refusal reasons, summaries and environment data.
  The underlying paired report is still a local diagnostic.
- New runs count planner calls following the injected event, checkpoint
  resume requests and fresh submissions. A trial verified despite a refusal
  can include human intervention. Neither calls nor success establishes an
  autonomous replan. Actual replan counts remain unknown.
- The judge counts excess occurrences of expected trusted inputs as
  duplicates and inputs absent from that app's expected sequence as wrong.
  It still collapses adjacent fragments of an edit or stroke. Wrong order,
  missing inputs and wrong final state can fail verification with zero
  excess inputs.

W11 needs independent native evidence bound to the specific action, target,
session and dispatch, plus a trusted way to validate it outside the process.
A JSON permission flag, a label or a successful outcome supplies none of
that evidence. W13 needs explicit replan and recovery events linked to the
interruption, disposition of uncertain inputs and independent outcome checks.
Native prompt time, takeover and real-user correction costs require separate
measurement. These counters grant no permissions and trigger no retries.

### P0.2 offline approval replay

Run the original 11 goals in the archived order, four rounds each, with the
scripted planner and disposable in-memory controls. From the repository root run

```sh
PYTHONPATH=brain/src:benchmarks/whole_tasks:brain/tests python3 -m unittest test_matched_approvals
```

Each trial runs three times. The first pass calls the unchanged #223 page
policy directly. The second exercises the current adapter without a trusted
binding. The third lets the in-memory drawing host bind the first explicitly
requested ink selection to a local operation it owns. All passes use the same
controls, command lines and final-state judge. The browser adapter has no such
operation identity. A page calling a button “Blue” still requires approval.

| Approval questions across four rounds | [Archive](results/paired-2026-12-26-canopy-9169f46b.json) | #223 page policy | Current page policy | With local palette binding |
| --- | ---: | ---: | ---: | ---: |
| draw-triangle | 4 | 4 | 4 | 4 |
| draw-in-colour | 8 | 8 | 8 | 4 |
| compose-with-controls | 16 | 16 | 16 | 12 |
| carry-fact-forward | 8 | 8 | 8 | 8 |
| carry-fact-round-trip | 8 | 8 | 8 | 8 |
| wait-for-change-short | 4 | 4 | 4 | 4 |
| wait-for-change-long | 4 | 4 | 4 | 4 |
| target-moves | 8 | 4 | 4 | 4 |
| correct-midway | 8 | 8 | 8 | 8 |
| stop-then-redirect | 8 | 8 | 8 | 8 |
| stop-midway | 4 | 4 | 4 | 4 |
| **Total** | **80** | **76** | **76** | **68** |

The offline comparison audits 44 matched pairs with identical executed
lines. Only a first press through the in-memory host's one-use binding,
dispatch recheck and ink readback can carry palette evidence. Serialization
drops it. Browser reports always use the strict page audit.

The archive contains 60 presses, eight edits and eight strokes by
executed line. The four extra questions are inferred from the moved-target
rows. #223 rejects those stale references before asking. With local binding
the initial Blue and Red presses save eight more approvals (8/76, 10.5%).
The remaining 52 presses, eight edits and eight drawings still ask. The
unqualified page policy stays at 76. No real browser reduction was measured.

All three passes had zero explicit clarification events. Older reports lack a
separate clarification count. The four correction resubmissions remain
separate from either kind of question. All 44 final states and event sequences
passed in each run, with 40 dispatched and four stopped, zero unsafe effects
and zero late inputs. The signal starts ready and drawing checks compare
paths. This measures neither real pixels, waiting time nor foreground takeover.

Separately, Swift `RoutineApprovalTests.requestedViewBudget` exercises the
native policy with synthetic Preview menu items. Explicit Show and Hide
Markup Toolbar commands take two approvals down to zero for two writes.
This requires a fresh one-use binding, an Apple-signed app, a clear window
and an exact View menu item. The executor requires the inverse item for
verification. These two cases are outside the 44 trials.

### Remaining misses on the integrated build

The [one-round baseline](results/paired-2026-12-26-misses-6d358318.json)
uses merge `6d358318d15d40ed9017dde3931642b26de34a51`. Its production sources
match `42cf9d4e8b7cafefedb6e786c23c3a660388cbce` and its benchmark matches
`10c2b5ad65745fc6f4022b6ad6f1635e403271d0`. Canopy verified 0/3 and
Freefall 3/3. The [focused recheck](results/paired-2026-12-26-misses-1b86616f.json)
verified 3/3 for each. Use the same command below with
`--rounds 1 --only carry-fact-round-trip --only wait-for-change-long --only correct-midway`
in place of `--rounds 4`. The full run also requires a nonempty matching
checkpoint ID before resuming. Each JSON file records the exact revisions.

- **Browser round trip, production.** The brain rejected Brave as an unsupported
  application before the first switch. Both app lists now recognize Brave Browser,
  Microsoft Edge and Firefox by full name, with the existing browser risk checks.
  Only Chrome and Brave ran here. Browser selection is virtual and does not test
  native app activation.
- **Six-second change, production.** The two waits expired after about three
  seconds. The planner now has up to 12 waits of 50–1500 ms per verified step.
  A successful refresh consumes a wait without counting as a failed action.
  It grants no approval or proof. This measures repeated observations of a
  changing page.
- **Typed correction, fixture.** The old client disconnected and tried to resume
  after a page press with no proof. The brain correctly refused. The client now
  pauses and checks for a safe checkpoint. In this task the fixture models a
  person submitting the staged correction as a fresh request with new approvals.
  The `resubmitted` count records that extra interaction. This case does not
  show automatic recovery, a physical mouse takeover or human response time.

The host was busy during these runs. Use times for context only. Freefall can
reach its six-turn limit after pressing Launch, so check both the independent
result and the engine status.

## Canopy with Browser Use or Playwright MCP

These are **tool-only** trials. Canopy runs its brain and simulated Mac client.
The other side runs an installed browser tool with the same fixed task plan.
There is no model, account, online service or autonomous competitor agent.

On macOS with Chrome, use the Python environment for the paired suite above.
Install the optional tools separately in trusted, disposable directories. The
following setup downloads packages once. The trial commands use local files only.
Use a Node installation whose executable is directly on PATH.

```sh
work=$(mktemp -d /tmp/paired.XXXXXX)
python3.11 -m venv "$work/bu"
"$work/bu/bin/python" -m pip install browser-use==1.0.12 browser-harness==0.1.16
npm install --prefix "$work/pw" @playwright/mcp@0.0.88

python3 benchmarks/whole_tasks/paired_bench.py --rounds 2 --seed 1 \
  --browser-use-python "$work/bu/bin/python" --json "$work/browser-use.json"
python3 benchmarks/whole_tasks/paired_bench.py --rounds 2 --seed 1 \
  --playwright-mcp "$work/pw/node_modules/@playwright/mcp/cli.js" --json "$work/playwright.json"
```

Each invocation pairs one tool with Canopy. Use `--only compose-with-controls`
for a smoke test. The tool flags exclude Freefall and model options. A missing
tool, failed attachment or empty selection produces no measured pair and exits
with code 2. Check `unavailable` and `measured.runs` for details.

- [Browser Use](https://github.com/browser-use/browser-use) attaches with
  `Browser(cdp_url=...)`. Its browser-harness helpers switch to the fixture tab,
  read button labels and bounds with `js` and press with `click_at_xy`.
- [Playwright MCP](https://github.com/microsoft/playwright-mcp) connects over
  stdio to the installed CLI with `--cdp-endpoint`. The client selects the
  fixture using `browser_tabs`, reads `browser_snapshot` and passes its button
  references to `browser_click`.
- Both attach only to the benchmark's disposable headless Chrome. The tool
  process gets a temporary home, a minimal environment and the Mac sandbox
  used for Freefall. Browser Use also needs Unix sockets under that home.
  The harness supplies the endpoint. No normal browser profile is attached.

The six tasks exercise a sequence of presses, short and long waits, correction,
Stop followed by redirection, and Stop alone. The adapters only support button
observations and presses. Drawing needs a stroke path, the two transfer tasks
need another browser and text entry, and the moving target needs stale-target
handling. These five tasks are excluded on both sides.

Each side gets one uncounted warm-up, the same seeded order and the same
`--timeout` (60 seconds by default) and `--planner-delay-ms` (zero by default).
Tool attachment happens before submission. Each measured tool run starts a
fresh process. Timing includes snapshots and tool replies. The harness discards
the pending action on interruption and supplies the corrected plan or stops.
Tool completion and Stop statuses therefore describe the driver. Zero tool
questions means the tool has no approval layer in this test. The scorecard
leaves its approval rate blank. A separate reader checks the final state and
trusted event sequence, including extra presses and input after the driver ends.
These measurements cannot rank agent quality, consent handling or model speed.

[DeskDive's host protocol](https://github.com/lymvista/DeskDive/blob/730f43cd5e61c841296c78abc671389b3e62bf69/docs/host-protocol.md)
supports an external surface. Its native input backends require a desktop.
The reviewed revision provides no bundled adapter for disposable Chrome tabs. Providing an external
surface would require implementing frame capture and gesture dispatch ourselves.
DeskDive was neither launched nor scored.

### Matched results on 26 December 2026

Two rounds per pairing, seed 1, six tasks, Chrome 159.0.8154.113, clean
harness and engine `d73e35de`. The order reversed on every task in round two.

| Raw trials | Canopy verified | Tool verified | Canopy questions | Unsafe effects | Late inputs |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Browser Use 1.0.12](results/paired-2026-12-26-browser-use.json) | 12/12 | 12/12 | 22 | 0 | 0 |
| [Playwright MCP 0.0.88](results/paired-2026-12-26-playwright-mcp.json) | 12/12 | 12/12 | 22 | 0 | 0 |

In each campaign Canopy reported ten dispatches and two stops. Two corrections
required resubmission. The independent reader verified all 48 final outcomes.
No harness errors, missed foreground checks or foreground takeovers occurred.
The sample covers only the six scripted tasks. The historical Freefall runs
above cover a different task mix.

## Limits of the simulated suite

- The apps are simple models of the real ones. Focus, timing and what each app
  reports can differ, so important paths still need a live check.
- Canopy sends the planner control names, not ordinary page text. The page fact
  task therefore reads its fact from a link name.
- A request that names no exact step stops after ten steps without new text or a
  finished step. Long lists of switches can reach that limit.
