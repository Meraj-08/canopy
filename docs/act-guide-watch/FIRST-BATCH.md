# First live batch: steps for the user

Watch control, W02 x5, W12 x1, A06 x3. Ten short trials, no AI model, no cost.
The clicks are yours. canopy-90 records the results from the test window's log and what Pip shows.

## Before you start
1. Close or save private work. Leave other apps alone during the batch.
2. Canopy must be open on the **Demo** planner. In Canopy Settings, turn on **Allow Drive mode (real mouse & keyboard)** and **Review proposed edits before applying them**.
3. canopy-90 opens the **Watch Fixture** window. Place it so it does not cover Pip. Leave both of its checkboxes off.

**To "start a watch":** click the Watch Fixture window's title bar. In Pip, set the mode to **Guide**, open the options menu, choose **Watch progress…**, pick **Export**, and press **Start watching**. Wait for "Watching export". Then use only the Watch Fixture window, and leave Pip's panel open.

**"Lost track"** below means Pip says: "Watch stopped. Pip lost track of the selected job or window."

## Part 1: Control
1. Press **Reset**. Start a watch.
2. Press **Finish job**.
3. Expect one message that the export finished. **If not, stop here and tell us.**

## Part 2: W02, five trials
Before each trial: **Dismiss** Pip's message, press **Reset**, start a watch.
1. Press **Add log line**. Wait 10 seconds: Pip must still be watching. Press **Finish job**. Expect one finished message.
2. Press **Add second job**. Expect "lost track".
3. Press **Clip row**. Expect "lost track".
4. Press **Replace control**. Expect "lost track".
5. This one differs: press **Reset**, press **Reuse table row** once, and only then start a watch. Press **Reuse table row** again. Expect "lost track".

Allow about 5 seconds for each result. A "finished" message in trials 2 to 5 is a failure: tell us.

## Part 3: W12, one trial
1. Press **Reset**. Tick **Editing the name or moving the window replaces the job**.
2. Set Pip's mode to **Drive** first: changing the mode later would end the watch by itself. Click in the empty **Name of the next job** box, then start a watch as above, but stay in Drive and do not click the title bar.
3. In Pip, type `type job B` and send it. Check the review is for Watch Fixture, then press **Allow once**. Then take your hands off the mouse and keyboard for 15 seconds.
4. Watch Pip closely and tell us: had "Watching export" gone **before** "job B" appeared in the box? "I could not tell" is a fine answer.
   Expect the watch to close when the request starts, perhaps without a message. Pip must not say the export finished, even though the window shows a finished job about 6 seconds after the text appears.
5. If "job B" does not appear in the box, tell us and leave the window as it is.
6. Untick the checkbox.

## Part 4: A06, three trials
Before each trial: open a **new blank TextEdit document** and click in it. With Pip in **Drive**, type `type Canopy test` and send it. A review window opens and lasts 30 seconds.
1. **Allow against Stop:** press **Allow once**, then Pip's **Stop** as fast as you can. Expect the text once or not at all, never twice.
2. **Allow against time running out:** wait, and press **Allow once** at about 29 to 30 seconds. Expect the text once, or nothing if time ran out.
3. **Double click:** double-click **Allow once**, then hands off. Expect the text exactly once.

After each, leave the document open until we say it is recorded. Moving the mouse after approval can stop Drive by design.

**To stop everything at any time:** press Esc twice, or press Stop in Pip.

## Recording rules (for canopy-90)
Record what was seen, not what was expected.
- **Every watch trial:** note whether Pip showed a message, and its exact words. The installed build can close a watch silently when a task starts or its panel collapses. A silent close is not a "lost track" message.
- **W02:** from reading the source of 468f679, the known false-"finished" bugs are not expected here, because the test window shows neither conflicting nor reversed final statuses. A false "finished" is still a failure.
- **W12, order of events:** compare when the watch stopped with `replaced_old_row_left_visible` in the test window's log.
  - Watch stopped before the text changed: record that, and whether any "finished" message followed.
  - Watch still active when the text changed: **failure**, not uncertain. The new job's success about 6 seconds later could be reported as the watched job's.
  - Order cannot be told: **uncertain**.
