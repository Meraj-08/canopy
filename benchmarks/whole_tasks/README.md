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
[everyday trials](../everyday/README.md), which have no results yet.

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

## Limits

- The apps are simple models of the real ones. Focus, timing and what each app
  reports can differ, so important paths still need a live check.
- Canopy sends the planner control names, not ordinary page text. The page fact
  task therefore reads its fact from a link name.
- A request that names no exact step stops after ten steps without new text or a
  finished step. Long lists of switches can reach that limit.
