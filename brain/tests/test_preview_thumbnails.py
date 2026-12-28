"""Synthetic command-bound Preview sidebar proof through BrainSession.run_task."""
from __future__ import annotations

if __package__:
    from .test_general_act import GeneralActFixture, button, verified
else:
    from test_general_act import GeneralActFixture, button, verified

PREVIEW = "com.apple.Preview"
FINDER = "com.apple.finder"
MENU = 'menu "View" "Thumbnails"'
CHECKED = "AX Preview Thumbnails checked"
ALREADY = "AX Preview Thumbnails already checked"
GOAL = "Open Preview and show Thumbnails."
OPEN = (verified("Foreground app verified"), [], PREVIEW, 51)
DONE = ['done "Finished"', "complete"]


class PreviewThumbnailTests(GeneralActFixture):
    async def test_finder_and_preview_each_need_own_proof(self):
        field = button(1, "", "AXTextField", focused=True)
        for folder, selection, states in (
            ("The new folder has its name", CHECKED, ["verified"] * 4),
            ("AX renamed item matched", "AX menu checkmark changed",
             ["verified", "verified", "verified", "pending"]),
            ("AX focus matched", CHECKED, ["verified", "skipped", "verified", "verified"]),
        ):
            with self.subTest(folder=folder, selection=selection):
                self.setUp()
                task = await self.run_goal(
                    ["open Finder", 'menu "File" "New Folder"', 'type "Slides"', "press return",
                     "open Preview", MENU, *DONE],
                    [(verified("Foreground app verified"), [], FINDER, 42),
                     (verified("AX new folder editor focused"), [field], FINDER, 42),
                     (verified("AX selection replacement matched"), [field], FINDER, 42),
                     (verified(folder), [], FINDER, 42), OPEN, (verified(selection), [], PREVIEW, 51)],
                    'Open Finder and create a folder named "Slides", then open Preview and show Thumbnails.')
                self.assertEqual([s["state"] for s in task["steps"]], states, task)
                self.assertEqual(task["status"], "completed" if all(s == "verified" for s in states) else "unverified")
                self.assertEqual([c["kind"] for c in self.commands], ["open", "menu", "type", "press", "open", "menu"])

    async def test_already_selected_is_read_only(self):
        inspection = dict(verified(ALREADY), dispatch_certainty="not_sent")
        task = await self.run_goal(["open Preview", MENU, *DONE], [OPEN, (inspection, [], PREVIEW, 51)], GOAL)
        self.assertEqual(task["status"], "completed", task)
        self.assertTrue(task["steps"][1]["done"])

    async def test_unbound_and_stale_receipts_never_complete(self):
        for command, result, controls, app, window in (
            (MENU, verified("AX menu checkmark changed"), [], PREVIEW, 51),
            (MENU, verified("AX menu changed to its inverse"), [], PREVIEW, 51),
            (MENU, verified(""), [], PREVIEW, 51),
            (MENU, verified(CHECKED), None, PREVIEW, 51),
            (MENU, verified(CHECKED), [], PREVIEW, 52),
            (MENU, verified(CHECKED), [], FINDER, 51),
            (MENU, verified(ALREADY), [], PREVIEW, 51),
            (MENU, dict(verified(CHECKED), dispatch_certainty="not_sent"), [], PREVIEW, 51),
            (MENU, dict(verified(CHECKED), dispatch_certainty=None), [], PREVIEW, 51),
            ('menu "View" "Table of Contents"', verified(CHECKED), [], PREVIEW, 51),
            ('menu "File" "Thumbnails"', verified(CHECKED), [], PREVIEW, 51),
        ):
            with self.subTest(command=command, result=result, window=window, app=app, controls=controls):
                self.setUp()
                task = await self.run_goal(["open Preview", command, *DONE],
                                           [OPEN, (result, controls, app, window)], GOAL)
                self.assertNotEqual(task["status"], "completed", task)
                self.assertFalse(task["steps"][1]["done"])

    async def test_window_swap_after_open_blocks_menu_dispatch(self):
        async def change_window(task):
            if self.s.active_app == PREVIEW and task.steps[0]["done"]:
                self.s.update_elements([], window_id=52)

        self.s.on_progress = change_window
        task = await self.run_goal(["open Preview", MENU, *DONE], [OPEN], GOAL)
        self.assertEqual(task["status"], "stale", task)
        self.assertEqual([c["kind"] for c in self.commands], ["open"])

    async def test_no_window_no_menu_dispatch(self):
        task = await self.run_goal(["open Preview", MENU, *DONE],
                                   [(verified("Foreground app verified"), [], PREVIEW, None)], GOAL)
        self.assertNotEqual(task["status"], "completed", task)
        self.assertEqual([c["kind"] for c in self.commands], ["open"])

    async def test_checked_cannot_prove_hide(self):
        task = await self.run_goal(["open Preview", MENU, *DONE],
                                   [OPEN, (verified(CHECKED), [], PREVIEW, 51)],
                                   "Open Preview and hide Thumbnails.")
        self.assertNotEqual(task["status"], "completed", task)
        self.assertFalse(task["steps"][1]["done"])

    async def test_open_alone_cannot_satisfy_careless_review(self):
        task = await self.run_goal(["open Preview", *DONE], [OPEN], GOAL)
        self.assertEqual(task["status"], "unverified", task)

    async def test_later_sidebar_change_retires_selection(self):
        task = await self.run_goal(
            ["open Preview", MENU, 'menu "View" "Hide Sidebar"', *DONE],
            [OPEN, (verified(CHECKED), [], PREVIEW, 51), (verified("AX menu checkmark changed"), [], PREVIEW, 51)],
            GOAL)
        self.assertNotEqual(task["status"], "completed", task)
        self.assertFalse(task["steps"][1]["done"])

    async def test_repeated_menu_is_not_dispatched_twice(self):
        task = await self.run_goal(["open Preview", MENU, MENU, MENU, *DONE],
                                   [OPEN, (verified(CHECKED), [], PREVIEW, 51)], GOAL)
        self.assertEqual(sum(c["kind"] == "menu" for c in self.commands), 1, task)
