"""Closed-loop Brain tests with disposable observations and no external provider."""
import json
import os
from pathlib import Path
import sys
import unittest
import uuid
from unittest.mock import AsyncMock

from canopy_brain.protocol import AXElement, Envelope
from canopy_brain.goal_check import ReviewGap, explicit_presses, field_assignments, task_steps, verify_goal

if __package__:
    from .test_general_act import GeneralActFixture, button, refused, verified
else:
    from test_general_act import GeneralActFixture, button, refused, verified


class AutonomousPlanningTests(GeneralActFixture):
    async def test_reviewer_refocuses_crowded_screen_then_replans_after_pre_dispatch_failure(self):
        goal = 'Visit "Caraway" then leave "Marjoram" in view without editing anything'
        first = button(1, "Caraway", "AXTab")
        self.s.update_elements([first])
        crowded = [button(i, "Caraway", "AXTab") for i in range(2, 175)]
        crowded.append(button(198, "Marjoram", "AXTab"))
        task = await self.run_goal(
            ["ax_press #1", 'done "finished"', "incomplete 2", "ax_press #198",
             "ax_press #204", 'done "finished"', "complete"],
            [(verified(), crowded), (refused("Moved", retryable=True), [button(204, "Marjoram", "AXTab")]),
             (verified(), [])], goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["element"] for c in self.commands], [1, 198, 204])
        self.assertEqual(len(set(p["permit_id"] for p in self.permits)), 3)
        self.assertNotIn(198, [c["ref"] for c in self.prompts[1]["controls"]])
        self.assertIn(198, [c["ref"] for c in self.prompts[3]["controls"]])
        self.assertEqual(self.prompts[3]["review_gap"], 2)
        self.assertEqual(self.prompts[4]["goal"], goal)
        self.assertNotIn("review_gap", self.prompts[5])
        self.assertEqual([r["control_literal_ids"] for r in self.prompts[-1]["receipts"]], [[0], [1]])

    async def test_reviewer_cannot_inject_a_plan_or_choose_nonexistent_clause(self):
        rows = [dict(action="focus", before=self.s.active_app, after=self.s.active_app,
                     evidence="AX focus matched")]
        gap = ReviewGap()
        for answer in (["incomplete 1", "open Safari"], ["incomplete 2"], ["incomplete 0"],
                       ["incomplete 1 open Safari"], ["complete now"]):
            gap.clause = 1
            self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", answer, 0))
            self.assertEqual(await verify_goal(self.s, "Find the next excerpt", rows, {}, gap=gap), (False, 0))
            self.assertIsNone(gap.clause)
        self.assertFalse(self.commands)

    async def test_field_click_and_press_advance_on_exact_native_focus(self):
        search = button(1, "Search", "AXTextField")
        city = button(2, "City", "AXTextField")
        self.s.update_elements([search, city])
        task = await self.run_goal(
            ["click #1", "ax_press #2", 'done "checked"', "complete"],
            [(verified("AX focus matched"), [button(1, "Search", "AXTextField", focused=True), city]),
             (verified("AX focus matched"), [search, button(2, "City", "AXTextField", focused=True)])],
            'Click "Search" then press "City"')
        self.assertEqual(self.prompts[1]["verified_goal_steps_1_based"], [1])
        self.assertEqual(self.prompts[2]["verified_goal_steps_1_based"], [1, 2])
        self.assertEqual(task["status"], "completed", task)

    async def test_field_focus_cannot_verify_tab_or_unmatched_press(self):
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        for action in ("click", "ax_press"):
            row = dict(action=action, before=self.s.active_app, after=self.s.active_app,
                       evidence="AX focus matched", matched_steps=[0])
            self.assertFalse((await verify_goal(self.s, 'Select tab "Search"', [row], {}))[0])
            self.assertFalse((await verify_goal(self.s, 'Click "Search"', [dict(row, matched_steps=[])], {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    async def test_wrong_control_fails_before_reviewer(self):
        self.s.update_elements([button(7, "Birch", "AXTab")])
        task = await self.run_goal(["ax_press #7"] * 3, [], 'Select tab "Larch"')
        self.assertEqual(task["status"], "blocked")
        self.assertFalse(self.commands)
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        row = dict(action="ax_press", before=self.s.active_app, after=self.s.active_app,
                   evidence="AX tab selected", matched_steps=[])
        ok, _ = await verify_goal(self.s, 'Select tab "Larch"', [row], {})
        self.assertFalse(ok)
        self.s.router.stream_plan.assert_not_awaited()

    async def test_effects_survive_compaction_without_stale_refs_or_screen_text(self):
        names = ["Indigo", "Scarlet", "Ochre", "Unmentioned fixture title"]
        tabs = [button(i + 1, name, "AXTab") for i, name in enumerate(names)]
        self.s.update_elements(tabs)
        await self.run_goal([f"ax_press #{i}" for i in range(1, 5)] + ['say "Check"'],
                            [(verified(), tabs)] * 4, 'Compare "Indigo", "Scarlet", "Ochre" and the last tab')
        effects = self.prompts[-1]["recent_effects"]
        self.assertEqual([r["control_literal_ids"] for r in effects], [[0], [1], [2], []])
        self.assertNotIn(names[-1], json.dumps(effects))
        self.assertTrue(all("ref" not in row for row in effects))

    async def test_explicit_field_order_and_wrong_target_replan(self):
        fields = [button(i, label, "AXTextField") for i, label in enumerate(["Bay", "Spare", "Dock"], 1)]
        self.s.update_elements(fields)
        task = await self.run_goal(
            ['ax_set #1 "Merlin"', 'ax_set #2 "Oriole"', 'ax_set #3 "Oriole"',
             'ax_set #1 "Merlin"', 'done "checked"', "complete"],
            [(verified("AX field value matched"), fields)] * 2,
            'Put "Oriole" into "Dock" then fill "Bay" with "Merlin" and leave Spare untouched')
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["element"] for c in self.commands], [3, 1])
        self.assertEqual([r["control_literal_ids"] for r in self.prompts[-1]["receipts"]], [[1], [2]])

    async def test_premature_done_and_unrelated_edit_are_replanned_before_dispatch(self):
        fields = [button(1, "Ledger", "AXTextField"), button(2, "Account", "AXTextField")]
        self.s.update_elements(fields)
        task = await self.run_goal(
            ['done "finished"', 'ax_set #2 "wrong"', 'ax_set #1 "Willow"', 'done "ok"', "complete"],
            [(verified("AX field value matched"), fields)], 'Enter "Willow" into "Ledger"')
        self.assertEqual(task["status"], "completed")
        self.assertEqual([c["element"] for c in self.commands], [1])
        self.assertEqual(self.prompts[1]["feedback"][-1]["status"], "incomplete")

    async def test_assignment_replans_insertion_and_rejects_partial_receipt(self):
        fields = [button(1, "Ledger", "AXTextField", focused=True, value_preview="Old")]
        self.s.update_elements(fields)
        goal = 'Set "Ledger" to "Willow"'
        task = await self.run_goal(
            ['type "Willow"', 'ax_set #1 "Willow"', 'done "checked"', "complete"],
            [(verified("AX field value matched"), fields)], goal)
        self.assertEqual(task["status"], "completed")
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["ax_set"])
        self.assertIn("ax_set", self.prompts[1]["feedback"][-1]["evidence"])
        insertion = dict(self.prompts[-1]["receipts"][0], action="type",
                         evidence="AX selection replacement matched")
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        self.assertFalse((await verify_goal(self.s, goal, [insertion], {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    async def test_insert_requires_focused_target_and_selection_replacement(self):
        fields = [button(1, "Memo", "AXTextField", focused=True, value_preview="Old text")]
        self.s.update_elements(fields)
        goal = 'Insert "X" into "Memo"'
        task = await self.run_goal(
            ['ax_set #1 "X"', 'type "X"', 'done "checked"', "complete"],
            [(verified("AX selection replacement matched"), fields)], goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["type"])
        self.assertIn("use type", self.prompts[1]["feedback"][-1]["evidence"])
        row = self.prompts[-1]["receipts"][0]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        for invalid in (dict(row, action="ax_set", evidence="AX field value matched"),
                        dict(row, evidence="AX field value matched"), dict(row, control_literal_ids=[])):
            self.assertFalse((await verify_goal(self.s, goal, [invalid], {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    async def test_insertion_into_another_focused_field_is_blocked(self):
        self.s.update_elements([button(1, "Memo", "AXTextField"),
                                button(2, "Search", "AXTextField", focused=True)])
        task = await self.run_goal(['type "X"'] * 3, [], 'Insert "X" into "Memo"')
        self.assertEqual(task["status"], "blocked")
        self.assertFalse(self.commands)

    async def test_adjacent_dictation_stays_in_preceding_field(self):
        memo = [button(1, "Memo", "AXTextField", focused=True)]
        self.s.update_elements(memo)
        goal = 'Insert "A" into "Memo" then type "B"'
        task = await self.run_goal(
            ['type "A"', 'type "B"', 'done "checked"', "complete"],
            [(verified("AX selection replacement matched"), memo)] * 2, goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["args"]["text"] for c in self.commands], ["A", "B"])
        self.assertEqual(self.prompts[2]["verified_goal_steps_1_based"], [1, 2])
        first, second = self.prompts[-1]["receipts"]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        wrong = dict(second, control_literal_ids=[])
        self.assertFalse((await verify_goal(self.s, goal, [first, wrong], {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    async def test_followup_dictation_rejects_unexpected_focus_change(self):
        self.s.update_elements([button(1, "Memo", "AXTextField", focused=True)])
        moved = [button(1, "Memo", "AXTextField"), button(2, "Other", "AXTextField", focused=True)]
        task = await self.run_goal(
            ['type "A"'] + ['type "B"'] * 3,
            [(verified("AX selection replacement matched"), moved)], 'Insert "A" into "Memo" then type "B"')
        self.assertEqual(task["status"], "blocked")
        self.assertEqual(len(self.commands), 1)

    async def test_named_focus_protects_destination_in_mixed_goal(self):
        tab = button(2, "Profile", "AXTab")
        self.s.update_elements([button(1, "Memo", "AXTextField"), tab])
        focused = [button(1, "Memo", "AXTextField", focused=True), tab]
        goal = 'Focus "Memo" then type "A" then select tab "Profile"'
        task = await self.run_goal(
            ['focus #1', 'type "Wrong"', 'type "A"', 'ax_press #2', 'done "checked"', "complete"],
            [(verified("AX focus matched"), focused), (verified("AX selection replacement matched"), focused),
             (verified("AX tab selected"), focused)], goal)
        self.assertEqual([c["kind"] for c in self.commands], ["focus", "type", "ax_press"])
        self.assertEqual(self.commands[1]["args"]["text"], "A")
        self.assertEqual(task["status"], "completed", task)
        focus, typed, selected = self.prompts[-1]["receipts"]
        wrong = dict(typed, matching_literal_ids=[], matched_steps=[])
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        self.assertFalse((await verify_goal(self.s, goal, [focus, wrong, typed, selected], {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    async def test_named_focus_continues_across_adjacent_dictation(self):
        self.s.update_elements([button(1, "Memo", "AXTextField")])
        focused = [button(1, "Memo", "AXTextField", focused=True)]
        moved = [button(2, "Other", "AXTextField", focused=True)]
        task = await self.run_goal(
            ['focus #1', 'type "A"'] + ['type "B"'] * 3,
            [(verified("AX focus matched"), focused), (verified("AX selection replacement matched"), moved)],
            'Focus "Memo" then type "A" then type "B"')
        self.assertIn(task["status"], ("stale", "blocked"))
        self.assertEqual([c["kind"] for c in self.commands], ["focus", "type"])

    async def test_adjacent_dictation_rejects_same_label_different_editor(self):
        self.s.update_elements([button(1, "Memo", "AXTextField")])
        focused = [button(1, "Memo", "AXTextField", focused=True)]
        moved = [AXElement(2, "AXTextField", "Memo", (50, 60, 30, 40), focused=True)]
        task = await self.run_goal(
            ['focus #1', 'type "A"'] + ['type "B"'] * 3,
            [(verified("AX focus matched"), focused), (verified("AX selection replacement matched"), moved)],
            'Focus "Memo" then type "A" then type "B"')
        self.assertEqual(task["status"], "blocked")
        self.assertEqual([c["kind"] for c in self.commands], ["focus", "type"])

    async def test_adjacent_dictation_verifies_both_focused_writes(self):
        self.s.update_elements([button(1, "Memo", "AXTextField")])
        focused = [button(1, "Memo", "AXTextField", focused=True)]
        goal = 'Focus "Memo" then type "A" then type "B"'
        task = await self.run_goal(
            ['focus #1', 'type "A"', 'type "B"', 'done "checked"', "complete"],
            [(verified("AX focus matched"), focused)] + [(verified("AX selection replacement matched"), focused)] * 2,
            goal)
        self.assertEqual(task["status"], "completed", task)
        focus, first, second = self.prompts[-1]["receipts"]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        wrong = dict(second, control_literal_ids=[], focus_literal_ids=[])
        self.assertFalse((await verify_goal(self.s, goal, [focus, first, wrong], {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    def test_adjacent_dictation_inherits_only_current_focus(self):
        edits, _ = field_assignments(
            'Focus "Memo" then type "A" then insert "B" then focus "Note" then type "C" then type "D"')
        self.assertEqual([e.focus_id for e in edits], [0, 0, 3, 3])

    async def test_named_focus_binds_following_dictation_before_assignment(self):
        fields = [button(1, "Search", "AXTextField"), button(2, "City", "AXTextField")]
        focused = [button(7, "Search", "AXTextField", focused=True), fields[1]]
        self.s.update_elements(fields)
        goal = 'Focus "Search" then type "Ada" then set "City" to "Paris"'
        task = await self.run_goal(
            ['focus #1', 'type "Ada"', 'ax_set #2 "Paris"', 'done "checked"', "complete"],
            [(verified("AX focus matched"), focused), (verified("AX selection replacement matched"), focused),
             (verified("AX field value matched"), focused)], goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(self.prompts[1]["verified_goal_steps_1_based"], [1])
        focus, typed, assigned = self.prompts[-1]["receipts"]
        self.assertEqual(typed["focus_literal_ids"], [0])
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        for rows in ([typed, assigned], [dict(focus, evidence="AX tab selected"), typed, assigned],
                     [dict(focus, control_literal_ids=[]), typed, assigned],
                     [focus, dict(typed, control_literal_ids=[], focus_literal_ids=[]), assigned]):
            self.assertFalse((await verify_goal(self.s, goal, rows, {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    async def test_named_focus_requires_matching_observation(self):
        self.s.update_elements([button(1, "Search", "AXTextField")])
        other = [button(2, "Other", "AXTextField", focused=True)]
        task = await self.run_goal(
            ['focus #1'], [(verified("AX focus matched"), other)],
            'Focus "Search" then type "Ada" then set "City" to "Paris"')
        self.assertEqual(task["status"], "unverified")
        self.assertEqual([c["kind"] for c in self.commands], ["focus"])

    async def test_resumed_dictation_checks_previous_focus_before_planning(self):
        from canopy_brain.recovery import run_live_plan
        from canopy_brain.server import TaskRecord

        goal = 'Focus "Search" then type "Ada"'
        app = self.s.active_app
        row = dict(action="focus", before=app, after=app, evidence="AX focus matched",
                   matched_steps=[0], control_literal_ids=[0])
        task = TaskRecord("resume-focus", goal, verified_prefix=[row], checkpoint_target=(app, 41))
        self.s.scan_status = "complete"
        self.outcomes = [(verified("Inspected"), [button(2, "Other", "AXTextField", focused=True)], app, 41)]
        self.s.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))
        result = await run_live_plan(self.s, task, goal, {}, resuming=True)
        self.assertEqual(result["task"]["status"], "stale")
        self.assertEqual([c["kind"] for c in self.commands], ["inspect"])
        self.s.router.stream_plan.assert_not_awaited()

    async def test_named_focus_retry_cannot_redirect_dictation(self):
        self.s.update_elements([button(1, "Search", "AXTextField")])
        focused = [button(1, "Search", "AXTextField", focused=True)]
        moved = [button(2, "Other", "AXTextField", focused=True)]
        task = await self.run_goal(
            ['focus #1'] + ['type "Ada"'] * 3,
            [(verified("AX focus matched"), focused), (refused("Moved", retryable=True), moved)],
            'Focus "Search" then type "Ada" then set "City" to "Paris"')
        self.assertEqual(task["status"], "blocked")
        self.assertEqual([c["kind"] for c in self.commands], ["focus", "type"])

    async def test_unlabeled_focused_editor_retains_empty_literal_ids(self):
        fields = [button(1, "", "AXTextField", focused=True), button(2, "City", "AXTextField")]
        self.s.update_elements(fields)
        task = await self.run_goal(
            ['type "Ada"', 'ax_set #2 "Paris"', 'done "checked"', "complete"],
            [(verified("AX selection replacement matched"), fields),
             (verified("AX field value matched"), fields)], 'Type "Ada" then set "City" to "Paris"')
        self.assertEqual(task["status"], "completed", task)
        typed = self.prompts[-1]["receipts"][0]
        self.assertEqual(typed["control_literal_ids"], [])
        self.assertEqual(typed["focus_literal_ids"], [])
        self.assertNotIn("control_in_goal", typed)

    async def test_retry_cannot_redirect_first_dictation(self):
        self.s.update_elements([button(1, "Search", "AXTextField", focused=True)])
        moved = [button(2, "Other", "AXTextField", focused=True)]
        task = await self.run_goal(
            ['type "Paris"'] * 3, [(refused("Moved", retryable=True), moved)],
            'Type "Paris" then set "City" to "Paris"')
        self.assertEqual(task["status"], "blocked")
        self.assertEqual(len(self.commands), 1)

    async def test_wrong_field_evidence_cannot_advance_checklist(self):
        fields = [button(1, "City", "AXTextField")]
        self.s.update_elements(fields)
        task = await self.run_goal(
            ['ax_set #1 "Paris"'], [(verified("AX focus matched"), fields)],
            'Set "City" to "Paris" then set "Country" to "France"')
        self.assertEqual(task["status"], "unverified")
        self.assertEqual([step["state"] for step in task["steps"]], ["pending", "pending"])

    async def test_verified_assignment_ranks_next_field_on_crowded_form(self):
        self.s.update_elements([button(1, "Profile", "AXTab")])
        form = [button(2, "City", "AXTextField")]
        form.extend(button(i, f"City code {i}", "AXTextField") for i in range(3, 180))
        form.append(button(200, "Country", "AXTextField"))
        task = await self.run_goal(
            ['ax_press #1', 'ax_set #2 "Paris"', 'ax_set #200 "France"', 'done "checked"', "complete"],
            [(verified(), form)] + [(verified("AX field value matched"), form)] * 2,
            'Select tab "Profile" then set "City" to "Paris" then set "Country" to "France"')
        self.assertEqual(task["status"], "completed", task)
        self.assertNotIn(200, [c["ref"] for c in self.prompts[1]["controls"]])
        self.assertIn(200, [c["ref"] for c in self.prompts[2]["controls"]])
        self.assertEqual([item[0] for item in self.prompts[2]["checklist"]], [3])
        self.assertEqual(self.prompts[3]["verified_goal_steps_1_based"], [1, 2, 3])

    def test_command_like_text_inside_dictation_stays_literal(self):
        text = '"Paris then set ‘City’ to ‘Paris’"'
        instant = self.s.local_command("Type " + text)
        self.assertEqual([cmd.args["text"] for cmd in instant.commands], [text])

    async def test_same_literal_in_separate_dictation_and_assignment(self):
        fields = [button(1, "Search", "AXTextField", focused=True), button(2, "City", "AXTextField"),
                  button(3, "Country", "AXTextField")]
        self.s.update_elements(fields)
        goal = 'Type "Paris" then set "City" to "Paris"'
        task = await self.run_goal(
            ['ax_set #2 "Paris"', 'type "Paris"', 'ax_set #3 "Paris"', 'ax_set #2 "Paris"',
             'done "checked"', "complete"],
            [(verified("AX selection replacement matched"), fields),
             (verified("AX field value matched"), fields)], goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([cmd["kind"] for cmd in self.commands], ["type", "ax_set"])
        self.assertEqual(self.commands[-1]["element"], 2)
        search, city = self.prompts[-1]["receipts"]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        for rows in ([city], [city, search], [search, city, city], [search, dict(city, control_literal_ids=[])],
                     [dict(search, control_literal_ids=city["control_literal_ids"]), city]):
            self.assertFalse((await verify_goal(self.s, goal, rows, {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    async def test_search_prerequisite_skipped_but_conflicting_writes_veto_completion(self):
        fields = [button(1, "Search", "AXTextField", focused=True), button(2, "City", "AXTextField"),
                  button(3, "Team", "AXTextField")]
        self.s.update_elements(fields)
        goal = 'Find "Ada" then set "City" to "Paris" then fill "Team" with "West"'
        task = await self.run_goal(
            ['type "Ada"', 'ax_set #2 "Paris"', 'ax_set #3 "West"', 'done "checked"', "complete"],
            [(verified("AX selection replacement matched"), fields),
             (verified("AX field value matched"), fields), (verified("AX field value matched"), fields)], goal)
        self.assertEqual(task["status"], "completed", task)
        search, city, team = self.prompts[-1]["receipts"]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        for rows in ([search, team, city], [search, dict(city, matching_literal_ids=[]), city, team],
                     [search, city, team, dict(city, control_literal_ids=[])], [search, team]):
            self.assertFalse((await verify_goal(self.s, goal, rows, {}))[0])
        self.s.router.stream_plan.assert_not_awaited()

    def test_digit_adjacent_literals_preserve_suffix_and_cannot_alias_indices(self):
        for digit in ("0", "2", "123456789"):
            edit = f'Set "City" to "Paris"{digit}'
            press = f'Click "Tab"{digit}'
            self.assertEqual(field_assignments(edit)[0], [])
            self.assertEqual(explicit_presses(press), [])
            for goal in (edit, press):
                self.assertEqual(task_steps(goal)[0]["request"], goal)

    async def test_wrong_destination_readback_vetoes_exact_value(self):
        row = dict(action="ax_set", before=self.s.active_app, after=self.s.active_app,
                   evidence="AX field value matched", matching_literal_ids=[1], control_literal_ids=[])
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["complete"], 0))
        ok, _ = await verify_goal(self.s, 'Set "Harbour" to "Beryl"', [row], {})
        self.assertFalse(ok)
        self.s.router.stream_plan.assert_not_awaited()

    async def test_unquoted_controls_keep_only_the_users_spelling(self):
        self.s.update_elements([button(1, "WILLOW", "AXTab")])
        await self.run_goal(["ax_press #1", 'say "Check"'], [(verified(), [])],
                            "Could you bring Willow into view without changing the draft?")
        effect = self.prompts[-1]["recent_effects"][0]
        self.assertEqual(effect["control_in_goal"], "Willow")
        self.assertNotIn("WILLOW", json.dumps(effect))


@unittest.skipUnless(os.getenv("CANOPY_REAL_APPS") == "1", "Opt in to disposable headless Chrome")
class BrowserFormTests(GeneralActFixture):
    async def test_disposable_form_with_fixture_planner_and_independent_dom_readback(self):
        from unittest.mock import patch
        with patch.object(sys, "path", [str(Path(__file__).resolve().parents[2] / "benchmarks/whole_tasks"), *sys.path]):
            from real_apps import Browser, CHROME, PAGE, Reader, RealWorld

        browser = self.enterContext(Browser(CHROME))
        page = PAGE % dict(title="Atlas", script="", body=(
            '<input aria-label="Parcel"><input aria-label="Memo"><input aria-label="Route">'))
        targets = {CHROME: browser.page(page)}
        world = RealWorld(targets, CHROME)
        self.addCleanup(world.close)
        reader = Reader(targets)
        self.addCleanup(reader.close)
        self.s.active_app = CHROME

        def observe():
            self.s.update_elements([
                AXElement(e["ref"], e["role"], e["label"], tuple(e["frame"]), focused=e["focused"])
                for e in world.observe()["elements"]
            ])

        async def dispatch(raw):
            cmd = Envelope.from_json(raw).data
            self.assertEqual(cmd["permit"]["target_app"], CHROME)
            self.assertEqual(cmd["kind"], "ax_set")
            effect = world.apply(cmd)
            self.assertTrue(effect.verified)
            observe()
            data = dict(cmd_id=cmd["cmd_id"], **verified(effect.evidence))
            self.assertTrue(self.s.desktop.receive(Envelope("action.result", data, session=self.s.session_id)))

        from canopy_brain.dispatch import DesktopDispatch
        self.s.desktop = DesktopDispatch(self.s.session_id, dispatch, 5)
        self.s.enable_general_act()
        observe()
        route, parcel = ("sample-" + uuid.uuid4().hex[:6] for _ in range(2))
        task = await self.run_goal(
            [f'ax_set #2 "{route}"', f'ax_set #3 "{route}"', f'ax_set #1 "{parcel}"', 'done "checked"', "complete"],
            [], f'Put "{route}" into "Route" then set "Parcel" to "{parcel}" and leave Memo untouched')
        state = reader.read()[CHROME]
        self.assertEqual(state["fields"], dict(Route=route, Parcel=parcel, Memo=""))
        self.assertEqual(state["trusted"], [["edit", "Route"], ["edit", "Parcel"]])
        self.assertEqual(task["status"], "completed")
