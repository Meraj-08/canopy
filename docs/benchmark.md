# Canopy, Skydive and Freefall

## What the comparison establishes

The primary benchmark is the [Skydive walkthrough](https://youtu.be/nZ7w6HxRoNU). The original target ends at 12 minutes. The supplied summary extends through 12:55, so lighting and gradient mapping are tracked as additional work. Hindi replaces Kannada for Canopy. The [competitor video](https://youtu.be/NjYIQEp_hS8) covers **several products**. Its published chapters explicitly attribute YouTube-to-Sheets and iPhone control to Skydive. Those examples do not establish Freefall support. Only public chapter information was available for that video.

Freefall is the engineering baseline. Inspecting its source establishes implemented interfaces, not completion rates or reliability on this Mac. No head-to-head run has been completed.

## Source audit before the transcript follow-up

| Tracked physical lines | [Canopy at a5d632f](https://github.com/Meraj-08/canopy/tree/a5d632f) | [Freefall at 9f629e4](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91) |
| --- | ---: | ---: |
| Swift source | 2,312 | 22,245 |
| Python source | 0 | 26,260 |
| Rust source | 0 | 19,857 |
| Total source | 2,312 | 68,362 |
| Swift tests | 414 | 10,045 |
| Python tests | 0 | 34,737 |
| Rust tests | 0 | 4,349 |
| Total test files by line count | 414 | 49,131 |

Run `python3 scripts/count-source.py /path/to/canopy /path/to/freefall` on the two checked-out revisions. The script reads committed files at HEAD, counts physical lines including blanks and comments under Sources, src and Tests, and reports other paths separately. Mixed platform code and fixture apps count as source. Tests embedded inside source files count as source. These totals measure implementation size only.

The [follow-up implementation](https://github.com/Meraj-08/canopy/tree/1d937c0) has 3,392 Swift source lines and 665 test lines. Local model adapters now produce proposals for reviewed commands. The web workspace, poster editor and hand game add task-specific capabilities. They do not establish general control of other apps.

## Engine milestone

Canopy now has 5,141 Swift implementation lines and 1,246 test lines by the same measure. The requested minimum of 300,000 implementation lines leaves 294,859 to go. Reports and fixtures are excluded.

A structural scan read all 677 tracked files in Freefall at 9f629e4, including 640 text files. It parsed all 294 Python files and covered 166 Swift files and 77 Rust files. Focused review covered selected execution paths. The [Python review](freefall-python.md), [macOS review](freefall-mac.md) and [client review](freefall-clients.md) record methods and limits. The benchmark scripts use simulated clients for several latency comparisons. See [Canopy live results](acceptance.md#desktop-workflow-benchmark) for the distinct measurement boundaries.

## Functional differences to close

| Freefall evidence | Canopy gap to close | Evidence required to claim improvement |
| --- | --- | --- |
| [Brain and task loop](https://github.com/walidboulanouar/freefall/tree/9f629e4/src/freefall/brain) | Canopy observes app state and selects actions within a reviewed plan. Open-ended visual replanning remains outstanding. | Unscripted requests succeed after layout changes, including interrupted and ambiguous runs. |
| [Capture and native execution](https://github.com/walidboulanouar/freefall/tree/9f629e4/app/Sources/FreefallClient) | Native controls have target checks and cursor previews. Window inspection can read visible geometry when AX is unavailable. General cross-app action coverage remains limited. | Scope, cursor, stop and receipts work consistently across applications. No writing into the wrong window. |
| [Planner adapters](https://github.com/walidboulanouar/freefall/tree/9f629e4/src/freefall/providers) | Ollama and LM Studio adapters accept text only. No real model has been qualified. | Equivalent typed and visual tasks run on at least two planners with identical safety checks. |
| [Speech and live sessions](https://github.com/walidboulanouar/freefall/tree/9f629e4/src/freefall/live) | Manual recording and review lack live correction, spoken replies and hands-free interruption. | Measure first correct feedback, correction latency, stop latency and transcript error by language. |
| [MCP](https://github.com/walidboulanouar/freefall/tree/9f629e4/src/freefall/mcp) and [CLI](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/cli.py) | No external job API or provider onboarding. | A registered client can preview and cancel its own job. No permission escalation or access to other jobs. |
| [Benchmark methodology](https://github.com/walidboulanouar/freefall/blob/9f629e4/BENCHMARKS.md) | Canopy has unit and smoke tests but no paired workload runner. | Publish successes, abstentions, unsafe actions and latency distributions on identical hardware and app states. Separate simulations from actual apps. |

## Acceptance checks from the supplied transcript

1. **00:37–00:56** Minimize a specified window, select the intended Chrome profile and move it to the center display. Split the selected display into Maps, music, weather and Apple Notes. Verify all four frames and identities. A web pane with scratch notes does not meet this check.
2. **01:19–01:45** Read current Bangalore weather and airport ETA from live sources, citing timestamps and route. Never hard-code the values spoken in the video. Pause at a human check and resume only after the user finishes.
3. **01:59–03:51** Preserve unrelated windows, find the correct channel and finale, read its current view count, search Bengaluru–Mysuru trains on ixigo and enlarge the results. Navigating to a search page is partial completion.
4. **03:51–05:06** Verify side-by-side Freeform and Photo Booth, count fingers and reveal a committed hand on Go. Score repeated rounds and release the camera. Distinguish an in-app game from controlling those two apps.
5. **05:17–06:09** Select the intended Meet window, frame one consenting participant, exclude the lower third, retake and verify the selected image. No other window should be captured.
6. **06:09–09:53** Arrange ChatGPT and Photoshop, obtain user-approved artwork, mask the subject, compose a portrait, and verify the actual Photoshop layers, two-line title, Bungee font and spacing. A local image or script export alone does not pass.
7. **10:18–11:59** Use Hindi to adjust the cape behind the subject, minimize Codex and maximize Photoshop. Verify the result in the live document.
8. **12:30–12:55 extension** Apply a directional lighting mask and gradient map. Confirm the layers remain editable in Photoshop.

## Release decision

No parity claim until both products run matched, repeatable workflows. Compare verified completion first, then latency on paired successes. Log every unsafe dispatch separately. Unsupported tasks stay visible in coverage. For Skydive, provisional targets remain 95% of its verified completion rate and at most 1.2 times its median completion time. Freefall must be beaten on matched tasks without increasing wrong-target actions.

## Source accounting for future pull requests

Run `python3 scripts/source-progress.py origin/main --require-minimum` on the candidate branch before opening a PR. The report compares committed Swift implementation lines against the merge base. It reports net growth per module, remaining lines to 20,000 for the change and remaining lines to 300,000 overall. Passing the flag exits with status 1 below the PR target. Without the flag, the command is informational. A direct milestone commit on main is already part of the base and cannot count toward a future PR.

This measure uses physical Swift lines including comments and whitespace. It excludes tests outside Sources, documentation, reports and directories named vendor, generated, fixtures or third_party. Check provenance during review. The counter cannot identify copied files placed in an ordinary source directory. Keep the feature benchmark independent from the size report.
