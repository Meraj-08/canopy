"""Synthetic command-bound Preview sidebar proof through BrainSession.run_task."""
from __future__ import annotations

from unittest.mock import patch

from canopy_brain.commands import Command, CommandKind
from canopy_brain.dispatch import DispatchCertainty
from canopy_brain.recovery import _preserves_preview_sidebar, _same_preview_target

if __package__:
    from .test_general_act import GeneralActFixture, button, refused, verified
else:
    from test_general_act import GeneralActFixture, button, refused, verified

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

    def test_page_typing_requires_digits_and_observed_replacement(self):
        matched = "AX selection replacement matched"
        observed = DispatchCertainty.OBSERVED_EFFECT
        for text, evidence, certainty, expected in (
            ("42", matched, observed, True),
            ("4x", matched, observed, False),
            ("42", "AX focus matched", observed, False),
            ("42", matched, DispatchCertainty.DISPATCHED, False),
        ):
            with self.subTest(text=text, evidence=evidence, certainty=certainty):
                command = Command(CommandKind.TYPE, f'type "{text}"', {"text": text})
                result = dict(ok=True, status="verified", evidence=evidence, dispatch_certainty=certainty)
                self.assertEqual(_preserves_preview_sidebar(command, result, page_focused=True), expected)

    async def test_verified_tab_cannot_rebind_after_unrelated_target_change(self):
        for window, scope in ((52, "1"), (51, "2")):
            with self.subTest(window=window, scope=scope):
                self.setUp()
                tab = button(1, "Slides.pdf", "AXTab")
                self.s.scope_id = "1" * 36

                async def rotate(raw):
                    if len(self.commands) == 1:
                        self.s.scope_id = "3" * 36
                    await self.native(raw)

                # Simulate stale saved identity only at rebind. A real target
                # switch during progress would stop before the tab command.
                def compare(saved, observed):
                    if len(self.commands) == 2 and observed == (51, "1" * 36):
                        saved = (window, scope * 36)
                    return _same_preview_target(saved, observed)

                self.s.desktop.send = rotate
                with patch("canopy_brain.recovery._same_preview_target", side_effect=compare):
                    task = await self.run_goal(
                        ["open Preview", "ax_press #1", MENU, *DONE],
                        [(verified("Foreground app verified"), [tab], PREVIEW, 51),
                         (verified("AX tab selected"), [], PREVIEW, 51)],
                        'Open Preview, select tab "Slides.pdf", then show Thumbnails.')
                self.assertEqual(task["status"], "stale", task)
                self.assertEqual([c["kind"] for c in self.commands], ["open", "ax_press"])

    async def test_verified_tab_rotates_scope_before_thumbnails(self):
        tab = button(1, "Slides.pdf", "AXTab")
        self.s.scope_id = "1" * 36

        async def rotate(raw):
            if len(self.commands) == 1:
                self.s.scope_id = "2" * 36
            await self.native(raw)

        self.s.desktop.send = rotate
        task = await self.run_goal(
            ["open Preview", "ax_press #1", MENU, *DONE],
            [(verified("Foreground app verified"), [tab], PREVIEW, 51),
             (verified("AX tab selected"), [], PREVIEW, 51), (verified(CHECKED), [], PREVIEW, 51)],
            'Open Preview, select tab "Slides.pdf", then show Thumbnails.')
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "ax_press", "menu"])
        self.assertEqual(self.s.scope_id, "2" * 36)
        self.assertEqual(self.permits[-1]["window_id"], 51)

    async def test_unverified_scope_rotation_cannot_rebind_thumbnails(self):
        self.s.scope_id = "1" * 36

        async def change_scope(task):
            if self.s.active_app == PREVIEW and task.steps[0]["done"]:
                self.s.scope_id = "2" * 36

        self.s.on_progress = change_scope
        task = await self.run_goal(["open Preview", MENU, *DONE], [OPEN], GOAL)
        self.assertEqual(task["status"], "stale", task)
        self.assertEqual([c["kind"] for c in self.commands], ["open"])

    async def test_later_tab_undo_and_unrelated_input_retire_thumbnails(self):
        for command, evidence in (("ax_press #1", "AX tab selected"), ("press cmd+z", "AX undo matched"),
                                  ("press return", "AX page navigation matched")):
            with self.subTest(command=command):
                self.setUp()
                tab = button(1, "Other.pdf", "AXTab")
                task = await self.run_goal(
                    ["open Preview", MENU, command, *DONE],
                    [OPEN, (verified(CHECKED), [tab], PREVIEW, 51), (verified(evidence), [], PREVIEW, 51)],
                    GOAL)
                self.assertEqual(task["status"], "unverified", task)
                self.assertEqual(task["steps"][1]["state"], "skipped")
                self.assertEqual(len(self.commands), 3)

    async def test_maximize_preserves_thumbnails(self):
        task = await self.run_goal(
            ["open Preview", MENU, "maximize Preview", *DONE],
            [OPEN, (verified(CHECKED), [], PREVIEW, 51),
             (verified("AX position and size matched"), [], PREVIEW, 51)],
            "Open Preview, show Thumbnails, then maximize Preview.")
        self.assertEqual(task["status"], "completed", task)
        self.assertTrue(task["steps"][1]["done"])

    async def test_maximize_on_changed_document_cannot_preserve_thumbnails(self):
        async def switch_document(task):
            if task.steps[1]["done"]:
                self.s.scope_id = "2" * 36

        self.s.scope_id = "1" * 36
        self.s.on_progress = switch_document
        task = await self.run_goal(
            ["open Preview", MENU, "maximize Preview", *DONE],
            [OPEN, (verified(CHECKED), [], PREVIEW, 51),
             (verified("AX position and size matched"), [], PREVIEW, 51)],
            "Open Preview, show Thumbnails, then maximize Preview.")
        self.assertEqual(task["status"], "stale", task)

    async def test_go_to_page_preserves_thumbnails(self):
        page = button(1, "Page", "AXTextField", focused=True)
        task = await self.run_goal(
            ["open Preview", MENU, 'menu "Go" "Go to Page…"', 'type "4"', "press return", *DONE],
            [OPEN, (verified(CHECKED), [], PREVIEW, 51),
             (verified("AX page dialog focused"), [page], PREVIEW, 51),
             (verified("AX selection replacement matched"), [page], PREVIEW, 51),
             (verified("AX page navigation matched"), [], PREVIEW, 51)],
            "Open Preview, show Thumbnails, then go to page 4.")
        self.assertEqual(task["status"], "completed", task)
        self.assertTrue(task["steps"][1]["done"])
        self.assertEqual([c["kind"] for c in self.commands], ["open", "menu", "menu", "type", "press"])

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

    async def test_wording_needs_directional_proof(self):
        for noun in ("the thumbnails", '"Thumbnails"', "'Thumbnails'", "the “Thumbnails”", "‘Thumbnails’"):
            for verb, menu, completed in (("show", False, False), ("show", True, True), ("hide", True, False)):
                with self.subTest(noun=noun, verb=verb, menu=menu):
                    self.setUp()
                    task = await self.run_goal(
                        ["open Preview", *([MENU] if menu else []), *DONE],
                        [OPEN, (verified(CHECKED), [], PREVIEW, 51)], f"Open Preview and {verb} {noun}.")
                    self.assertEqual(task["status"], "completed" if completed else "unverified", task)
                    self.assertEqual(task["steps"][1]["done"], completed, task)

    async def test_retry_requires_fresh_approval_and_never_replays_uncertain_delivery(self):
        stale = refused("Stale control", retryable=True)
        for first, second, count, completed in (
            (stale, dict(verified(CHECKED), approved=True), 2, True),
            (stale, refused(), 2, False),
            (stale, stale, 2, False),
            (refused(), None, 1, False),
            (dict(stale, dispatch_certainty="possibly_sent"), None, 1, False),
        ):
            with self.subTest(first=first, second=second):
                self.setUp()
                plans = ["open Preview", MENU, MENU] + ([] if completed else [MENU]) + DONE
                task = await self.run_goal(plans, [OPEN, (first, [], PREVIEW, 51), (second, [], PREVIEW, 51)], GOAL)
                menus = [c for c in self.commands if c["kind"] == "menu"]
                self.assertEqual(len(menus), count, task)
                if count == 2:
                    self.assertEqual(menus[1]["args"]["review"], "required")
                    self.assertNotEqual(menus[0]["cmd_id"], menus[1]["cmd_id"])
                self.assertEqual(task["status"] == "completed", completed, task)

    async def test_dispatch_binds_reserved_proof_before_recovery(self):
        for app, window, kind, section, item, valid in (
            (PREVIEW, 51, "menu", "View", "Thumbnails", True),
            (PREVIEW, None, "menu", "View", "Thumbnails", False),
            (PREVIEW, 0, "menu", "View", "Thumbnails", False),
            (FINDER, 51, "menu", "View", "Thumbnails", False),
            (PREVIEW, 51, "inspect", "View", "Thumbnails", False),
            (PREVIEW, 51, "menu", "File", "Thumbnails", False),
            (PREVIEW, 51, "menu", "View", "Table of Contents", False),
        ):
            for mark, certainty in ((CHECKED, "observed_effect"), (ALREADY, "not_sent")):
                with self.subTest(window=window, app=app, kind=kind, section=section, item=item, mark=mark):
                    self.setUp()
                    self.outcomes = [(dict(verified(mark), dispatch_certainty=certainty), [], app, window)]
                    result = await self.s.desktop.execute(
                        {"cmd_id": "menu1", "kind": kind, "args": {"target": section, "value": item}},
                        {"target_app": app, "window_id": window})
                    self.assertEqual(result["ok"], valid, result)
                    self.assertEqual(result["status"], "verified" if valid else "unverified")

    def test_preview_binding_requires_same_nonzero_window_and_scope(self):
        from canopy_brain.recovery import _same_preview_target

        self.assertTrue(_same_preview_target((51, "doc"), (51, "doc")))
        for other in ((52, "doc"), (None, "doc"), (51, None), (51, "other")):
            self.assertFalse(_same_preview_target((51, "doc"), other))
        self.assertFalse(_same_preview_target((None, None), (None, None)))

    async def test_scope_change_on_same_window_rejects_checked_receipt(self):
        original = self.s.desktop.send

        async def switch_scope(raw):
            await original(raw)
            if self.commands[-1]["kind"] == "menu":
                self.s.scope_id = "22222222-2222-2222-2222-222222222222"

        self.s.desktop.send = switch_scope
        task = await self.run_goal(["open Preview", MENU, *DONE], [OPEN, (verified(CHECKED), [], PREVIEW, 51)], GOAL)
        self.assertEqual(task["status"], "stale", task)
        self.assertFalse(task["steps"][1]["done"])

    async def test_retry_does_not_survive_another_command(self):
        task = await self.run_goal(
            ["open Preview", MENU, 'menu "View" "Table of Contents"', MENU, *DONE],
            [OPEN, (refused("Stale control", retryable=True), [], PREVIEW, 51),
             (verified("AX menu checkmark changed"), [], PREVIEW, 51)], GOAL)
        self.assertEqual(task["status"], "unverified", task)
        self.assertEqual([c["args"]["value"] for c in self.commands if c["kind"] == "menu"],
                         ["Thumbnails", "Table of Contents"])
