# Freefall Python review

Revision [9f629e4](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91). A Python AST walk parsed every tracked Python file under `src` and `tests` without importing the project. It found 101 implementation files, 181 test files and 1,635 functions whose names start with `test_`. That last number is a definition count. Parameterization, skips and fixtures affect actual test totals. The scan did not execute Freefall. Close reading focused on the sources and tests linked below.

| Source area | Files | Functions including methods and nested definitions |
| --- | ---: | ---: |
| Top-level modules | 22 | 297 |
| act | 12 | 75 |
| audio | 8 | 81 |
| brain | 4 | 103 |
| capture | 7 | 48 |
| decide | 8 | 40 |
| live | 8 | 96 |
| mcp | 1 | 20 |
| point | 4 | 46 |
| providers | 15 | 155 |
| safety | 6 | 68 |
| server | 4 | 123 |
| tasks | 2 | 28 |

## What matters for Canopy

- [Routine recording and resolution](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/tasks/routines.py#L51-L194) uses semantic labels and roles. [Replay tests](https://github.com/walidboulanouar/freefall/blob/9f629e4/tests/test_routines.py#L107-L153) change control IDs between observations and hand unfinished work to planning on a label change. Canopy compiles a reviewed sequence of intents, then looks up native controls during execution. Saved routines and model-based recovery on label changes remain open.
- [Repeat detection](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/brain/loop.py#L1912-L1948) uses screen changes to distinguish progress from a loop. [Replay with missing acknowledgement](https://github.com/walidboulanouar/freefall/blob/9f629e4/tests/test_routines.py#L200-L209) stops. Canopy uses single-use action IDs within each goal and stops on uncertain delivery. A new explicitly reviewed goal has a new action scope.
- [Replanning](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/brain/loop.py#L1949-L1983) considers changed image regions and Accessibility state together. [Tests](https://github.com/walidboulanouar/freefall/blob/9f629e4/tests/test_replan_ax.py#L126-L147) distinguish an animated banner from a new canvas dialog. Canopy checks task-specific evidence. It cannot yet distinguish those visual cases.
- [Safety decisions](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/safety/gate.py#L1175-L1206) separate concurrent assessment from [ordered confirmation](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/safety/gate.py#L1331-L1355). Canopy validates all lines before dispatch. Only a web goal immediately followed by a save can supply evidence to a file. Page text cannot introduce commands.

## Acceptance sequence

In the multiline editor review the following together. The intended result is a Calculator activation followed by a live route-specific train count in a new TextEdit draft, then a window observation.

```text
कैलकुलेटर खोलो
Find trains from Bengaluru to Mysore
Save result to TextEdit
Inspect TextEdit
```

To verify failure before any action, insert `Open Safari` between the train lookup and save. A stale web result must never be saved after the intervening goal. Check [workflow tests](../Tests/CanopyDesktopTests/WorkflowPlanTests.swift) for invalid boundaries, Hindi handoffs, maximum expanded length and context changes.
