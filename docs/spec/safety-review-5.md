# Fifth safety review: A6 speed changes

Reviewer: canopy-92. Scope: only repeats, counted presses, continued scrolling and several steps per call.

**What I reviewed.** `4f8f899` against `7e32afe` contains only the several-steps-per-call change. The counted press and continued scroll
are in the next commit, `be25b7a`, so I reviewed that too, and ran the tests at the branch tip `7e197f8`.
These commits change the Brain only. No Swift file is touched.

**Verdict: SAFE. No must-fix items.**

## Can a batched or repeated step run without its own native check? NO
- **Several steps per call** (`advance 1` or `advance 2`). Only the first planner line can be sent; later lines are parsed and dropped. The
  extra steps are not taken from the model. Canopy derives them from the user's own numbered steps, and only two kinds exist: opening an
  app the user named, or pressing one uniquely named tab in the app just opened.
- Each extra step goes through the normal path: fresh observation, own command, own permit, own native decision (tested).
- It continues only if the last step was verified and finished exactly the next user step, the window has not changed, the scan is
  complete, and there is no dialog, secure field or resumed task. Otherwise the planner is asked again.
- It needs general actions, so it never runs on the legacy path.
- A tab named "Send" still carries `review: required` (tested), and the Mac judges it again itself.
- **Counted press and scroll.** One command per loop, each found again in a new observation, each with its own permit (tested).

## Can it repeat a send, a delete or an unproven action? NOT SILENTLY
| Case | Result (tested) |
|---|---|
| "Send" 3 times, each approved and changed | 3 presses, **each one asked** |
| First Send uncertain | Stops after 1 |
| First Send with no visible change | Stops after 1 |
| Question declined | Stops |
| Button gone, renamed, or a second one with that name | Stops |
| App, window or dialog change, or Stop | Stops |
| Verified scroll, then a press, then the same scroll | Second scroll blocked |
| Uncertain scroll | Stops |

- A counted press **can** repeat an action that was sent but not proven. That is the user's own explicit request, needs visible change at
  the button, and asks every time from the second press on. That fits the user's rule.
- The count comes only from the user's sentence, 1 to 20. "Press Send 3 times then press Pay" does not use this path.
- Continued scrolling needs directional proof from the Mac and new content, and stops after 30.
- The final summary never calls an unproven press verified.

## Can wait
- **The question should say "2 of 5".** Up to 19 near-identical questions invite approving without reading. Show the count, and let
  Decline end the rest, which it already does.
- **Trial steps 13 and 15 still cannot run as written.** On the trial page new items appear after the button, so "Press Load more 5 times"
  stops after one press (tested with a fixture of that layout). Use several different steps, as in review 4.
- A counted request has no overall time limit, only the count and the question timeouts. Stop works between presses.
- An on-page change just before the button can be unrelated, such as an advert. It only leads to another question, never a silent press.

## Checks
- Brain at `7e197f8`: test_recovery_direct, test_recovery_navigation, test_general_act, test_long_tasks and test_literal_typing passed
  (72 tests), plus temporary probes, since deleted. test_recovery (12) passed at `4f8f899`.
- No Swift tests were run. Not checked: a real planner, real apps, a live Stop, the speed numbers (canopy-95 has those).
- canopy-93's one-gate commit had not arrived. `act-safety` had only new tests after `ac67c42`. The legacy path is still open there.
- Nothing committed or pushed.

# Addendum: `git diff a691453 7e197f8` and three extra questions
The diff contains the code reviewed above. The only later change in `recovery.py` is the approved-Return rule from `ac67c42`, already
reviewed. Extra probes ran at `7e197f8` and were deleted. **Verdict unchanged: SAFE, no must-fix items.**

1. **Can a counted press hit a different control after the window changes?**
   - Another app, window or dialog: no, it stops (tested).
   - **Same window, same name, different place: yes, but only after asking** (tested). "Press Delete 3 times": after the first press the
     list changed and "Delete" sat somewhere else as a new element. The second press was proposed for it, with `review: required`.
     The Mac's question shows the row and the outline only when several controls share the name (`DesktopActionExecutor.swift`,
     `pressGeneral`: `place: twin?.place`, `mark: twin == nil ? nil : ...`). With one "Delete" left, the user cannot see that it now
     belongs to another item.
   - **Fix before real apps, not before merging:** always outline the control for a repeated press, and show its row when known.
     Also show "2 of 3". Do not stop on movement alone: "Load more" moves down normally.
2. **Can it continue after an unproven press?** Yes, by design, since an accepted press is never proof. It needs visible change at the button
   and asks again. After an uncertain result or no visible change it stops (tested).
3. **Can Send, Delete or Pay be counted without asking each time?** No.
   - Second press onwards: every name carries `review: required` (tested with 12 names in English, Hindi and Hinglish).
   - First press: Send, Delete, Pay, Pay now and Buy carry it from the Brain too. Confirm, Proceed, OK, भेजें, हटाएं and Bhejo do not, so
     there the Mac's own word list asks (by reading `ActionRisk.swift`). That is the intended design, but it depends on the native gate.
     A counted press needs general actions, so it cannot run on the legacy path.

One-gate commit: still not on `act-safety` or `product-base` at 20:15 IST.
