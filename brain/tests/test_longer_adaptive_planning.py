"""Durable offline regression coverage for bounded longer adaptive planning.

Synthetic goals, scripted replies and disposable observations only.
No live actions, credentials, private data, or network access.
"""
from __future__ import annotations

from dataclasses import replace
import json
import unittest
from unittest.mock import patch

import httpx

from canopy_brain import capability_registry as registry
from canopy_brain.commands import parse_command
from canopy_brain.providers import ModelRouter, ProviderSpec, _MAX_OUTPUT_CHARS, _MAX_OUTPUT_TOKENS
from canopy_brain.realtime.live_contract import LiveScope
from canopy_brain import recovery
from canopy_brain.recovery import GENERAL_SYSTEM, _LiveTurn
from canopy_brain.task_correction import Correction, Decision, Edit, Intent, Outstanding, reconcile
from canopy_brain.task_lifecycle import Evidence, OwnerSnapshot, TaskLifecycle
from canopy_brain.task_plan import (
    ConstraintKind,
    MAX_CONSTRAINTS,
    MAX_PLAN_BYTES,
    MAX_REVISIONS,
    MAX_STEPS,
    MAX_TOTAL_CONSTRAINTS,
    MAX_TOTAL_STEPS,
    Obstacle,
    PLAN_INSTRUCTIONS,
    ResultKind,
    TaskPlan,
    proposal,
)
from canopy_brain.task_preparation import VerifiedPreparation


if __package__:
    from .test_general_act import GeneralActFixture, button, refused, sent, verified
    from .test_provider_streaming import Body, DONE, delta
else:
    from test_general_act import GeneralActFixture, button, refused, sent, verified
    from test_provider_streaming import Body, DONE, delta


def compact(obj) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


class BoundedLongerPlanTests(unittest.TestCase):
    def test_single_wire_eleven_step_cross_app_plan_fits_within_byte_cap(self):
        goal = (
            "Open Notes, inspect Notes, minimize Notes, open TextEdit, inspect TextEdit, "
            "move TextEdit to left half, create new document, type \"Summary\", "
            "open Safari, inspect Safari, maximize Safari"
        )
        steps = [
            ["app", "Notes", []],
            ["observation", "inspect", [1]],
            ["window", "minimize", [2]],
            ["app", "TextEdit", [3]],
            ["observation", "inspect", [4]],
            ["window", "left half", [5]],
            ["document", "new", [6]],
            ["text", "Summary", [7]],
            ["app", "Safari", [8]],
            ["observation", "inspect", [9]],
            ["window", "maximize", [10]],
        ]
        payload = compact([[], steps])
        self.assertLessEqual(len(payload.encode("utf-8")), MAX_PLAN_BYTES)
        self.assertLess(len(f'plan 1 {payload} :: open "Notes"'.encode("utf-8")), _MAX_OUTPUT_TOKENS)
        plan = TaskPlan.parse(goal, payload)
        self.assertEqual(len(plan.steps), 11)
        self.assertEqual(plan.ready, (1,))
        self.assertEqual(plan.progress, {"verified": 0, "sent": 0, "ready": 1, "blocked": 0, "total": 11})

    def test_incremental_extensions_reach_max_total_steps_and_constraints_within_wire_cap(self):
        parts = [f"s{i}" for i in range(1, MAX_TOTAL_STEPS + 1)]
        cparts = [f"c{i}" for i in range(1, MAX_TOTAL_CONSTRAINTS + 1)]
        goal = " ".join(parts + cparts)

        # Phase 1: 6 steps + 4 constraints
        p1_steps = [["app", "s1", []]] + [["observation", f"s{i}", [i - 1]] for i in range(2, 7)]
        p1_bounds = [["preference", f"c{i}"] for i in range(1, 5)]
        p1_wire = compact([p1_bounds, p1_steps])
        self.assertLessEqual(len(p1_wire.encode("utf-8")), MAX_PLAN_BYTES)
        plan = TaskPlan.parse(goal, p1_wire)
        receipts = []
        for idx in range(1, 7):
            action = "open" if idx == 1 else "inspect"
            row = (
                dict(action="open", activated="s1", evidence="Foreground app verified")
                if idx == 1
                else dict(action="inspect", after="com.apple.TextEdit", evidence="AX window observed",
                          evidence_source="ax_readback")
            )
            receipts.append(row)
            plan = plan.observe(idx, receipts, f"s{idx}", cmd_id=f"c{idx}")
        self.assertEqual(plan.progress, {"verified": 6, "sent": 0, "ready": 0, "blocked": 0, "total": 6})

        # Phase 2: extend 6 -> 12 steps (+4 constraints)
        p2_steps = [["observation", f"s{i}", [i - 1]] for i in range(7, 13)]
        p2_bounds = [["preference", f"c{i}"] for i in range(5, 9)]
        p2_wire = compact([6, p2_bounds, p2_steps])
        self.assertLessEqual(len(p2_wire.encode("utf-8")), MAX_PLAN_BYTES)
        plan = plan.revise(p2_wire)
        self.assertEqual(plan.plan_revision, 2)
        self.assertEqual(len(plan.steps), 12)
        self.assertEqual(len(plan.constraints), 8)
        self.assertEqual(plan.ready, (7,))

        # Verify steps 7..12, then Phase 3: extend 12 -> 18 steps (+4 constraints = 12)
        for idx in range(7, 13):
            receipts.append(dict(action="inspect", after="com.apple.TextEdit", evidence="AX window observed",
                                 evidence_source="ax_readback"))
            plan = plan.observe(idx, receipts, f"s{idx}", cmd_id=f"c{idx}")
        p3_steps = [["observation", f"s{i}", [i - 1]] for i in range(13, MAX_TOTAL_STEPS + 1)]
        p3_bounds = [["preference", f"c{i}"] for i in range(9, MAX_TOTAL_CONSTRAINTS + 1)]
        p3_wire = compact([12, p3_bounds, p3_steps])
        self.assertLessEqual(len(p3_wire.encode("utf-8")), MAX_PLAN_BYTES)
        plan = plan.revise(p3_wire)
        self.assertEqual(plan.plan_revision, 3)
        self.assertEqual(len(plan.steps), MAX_TOTAL_STEPS)
        self.assertEqual(len(plan.constraints), MAX_TOTAL_CONSTRAINTS)
        self.assertEqual(plan.ready, (13,))
        self.assertEqual(plan.revisions_remaining, MAX_REVISIONS - 3)

        # Exceeding MAX_TOTAL_STEPS or MAX_TOTAL_CONSTRAINTS is rejected.
        with self.assertRaises(ValueError):
            plan.revise(compact([MAX_TOTAL_STEPS, [], [["observation", "s1", [18]]]]))
        with self.assertRaises(ValueError):
            plan.revise(compact([MAX_TOTAL_STEPS, [["date", "s1"]], []]))

    def test_revision_budget_and_incremental_validation_boundaries(self):
        goal = "Open TextEdit then open Finder then inspect"
        base_payload = compact([[], [["app", "TextEdit", []], ["app", "Finder", [1]]]])
        plan = TaskPlan.parse(goal, base_payload)

        # Bad incremental shapes fail closed.
        for bad in (
            compact([True, [], [["observation", "inspect", [1]]]]),
            compact([-1, [], [["observation", "inspect", [1]]]]),
            compact([3, [], [["observation", "inspect", [1]]]]),
            compact([0, [], []]),
            compact([2, [["preference", "TextEdit"], ["preference", "TextEdit"]], []]),
            compact([2, [], [["observation", "inspect", [3]]]]),  # self-edge
            compact([2, [], [["observation", "inspect", [2, 2]]]]),  # duplicate dep
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                plan.revise(bad)

        # Verified step 1 cannot be dropped by keep_count=0.
        obs = plan.observe(1, [dict(action="open", activated="TextEdit", evidence="Foreground app verified")])
        with self.assertRaises(ValueError):
            obs.revise(compact([0, [], [["app", "Finder", []]]]))

        # Revision cap stops runaway loops at MAX_REVISIONS.
        current = obs
        for rev in range(2, MAX_REVISIONS + 1):
            current = current.revise(compact([1, [], [["app", "Finder", [1]]]]))
            self.assertEqual(current.plan_revision, rev)
            self.assertEqual(current.revisions_remaining, MAX_REVISIONS - rev)
        with self.assertRaisesRegex(ValueError, "Revision limit"):
            current.revise(compact([1, [], [["app", "Finder", [1]]]]))

    def test_progress_tracking_and_fail_closed_observation_matching(self):
        goal = (
            'Open Safari, inspect Safari, scroll down, open TextEdit, create a new blank document, '
            'put "23 amber tiles" in Body, move TextEdit left half, minimize TextEdit, open Finder, maximize Finder'
        )
        steps = [
            ["app", "Safari", []],
            ["observation", "inspect Safari", [1]],
            ["scroll", "scroll down", [2]],
            ["app", "TextEdit", [3]],
            ["document", "new blank document", [4]],
            ["text", "23 amber tiles", [5]],
            ["window", "left half", [6]],
            ["window", "minimize TextEdit", [7]],
            ["app", "Finder", [8]],
            ["window", "maximize Finder", [9]],
        ]
        plan = TaskPlan.parse(goal, compact([[], steps]))

        # Step 1: open Safari
        receipts = [dict(action="open", activated="Safari", evidence="Foreground app verified")]
        plan = plan.observe(1, receipts)
        self.assertEqual(plan.ready, (2,))

        # Wrong-app inspect freezes as sent instead of verifying "inspect Safari"!
        wrong_inspect = plan.observe(
            2,
            receipts + [dict(action="inspect", after="com.apple.finder", evidence="AX window observed",
                             evidence_source="ax_readback")],
        )
        self.assertEqual(wrong_inspect.sent, (2,))
        self.assertEqual(wrong_inspect.blocked, (3, 4, 5, 6, 7, 8, 9, 10))
        self.assertEqual(wrong_inspect.ready, ())

        # Correct-app inspect advances without needing verified_clause.
        receipts.append(dict(action="inspect", after="com.apple.Safari", evidence="AX window observed",
                             evidence_source="ax_readback"))
        plan = plan.observe(2, receipts)
        self.assertEqual(plan.ready, (3,))

        # Inverted scroll direction (+400 for "scroll down") freezes as sent!
        wrong_scroll = plan.observe(
            3,
            receipts + [dict(action="scroll", dy=400, evidence="AX scroll matched", evidence_source="ax_readback")],
        )
        self.assertEqual(wrong_scroll.sent, (3,))
        self.assertEqual(wrong_scroll.ready, ())

        # Correct downward scroll advances.
        receipts.append(dict(action="scroll", dy=-420, evidence="AX scroll matched", evidence_source="ax_readback"))
        plan = plan.observe(3, receipts)
        self.assertEqual(plan.ready, (4,))

        # Open TextEdit
        receipts.append(dict(action="open", activated="TextEdit", evidence="Foreground app verified"))
        plan = plan.observe(4, receipts)
        self.assertEqual(plan.ready, (5,))

        # new_document requires readback_matched + document_id
        unproven_doc = plan.observe(
            5,
            receipts + [dict(action="new_document", after="com.apple.TextEdit", evidence="AX created",
                             evidence_source="ax_readback")],
        )
        self.assertEqual(unproven_doc.sent, (5,))
        receipts.append(dict(
            action="new_document", after="com.apple.TextEdit", document_id="draft-5",
            readback_matched=True, evidence="AX verified a new focused blank unsaved TextEdit document",
            evidence_source="ax_readback",
        ))
        plan = plan.observe(5, receipts)
        self.assertEqual(plan.ready, (6,))

        # Text step matches exact quoted literal via matching_literal_ids, never a partial substring.
        partial_plan = TaskPlan.parse(goal, compact([[], [["text", "23", []]]]))
        partial_obs = partial_plan.observe(
            1,
            [dict(action="type", evidence="AX selection replacement matched", evidence_source="ax_readback",
                  literal_in_goal=True, matching_literal_ids=[0])],
            verified_clause='put "23 amber tiles" in Body',
        )
        self.assertEqual(partial_obs.sent, (1,))
        self.assertEqual(partial_obs.results, ())

        # Unquoted dictation matches exact dictated text only (English, Hindi, Hinglish).
        for dict_goal, clause, exact, partial in (
            ("Open TextEdit then type hello world", "type hello world", "hello world", "hello"),
            ("TextEdit खोलो फिर लिखो नमस्ते दुनिया", "लिखो नमस्ते दुनिया", "नमस्ते दुनिया", "नमस्ते"),
            ("TextEdit kholo phir likho namaste duniya", "likho namaste duniya", "namaste duniya", "namaste"),
        ):
            row = dict(action="type", evidence="AX selection replacement matched", evidence_source="ax_readback",
                       literal_in_goal=True, dictation_clauses=[1])
            ok_plan = TaskPlan.parse(dict_goal, compact([[], [["text", exact, []]]])).observe(1, [row], clause)
            bad_plan = TaskPlan.parse(dict_goal, compact([[], [["text", partial, []]]])).observe(1, [row], clause)
            self.assertEqual(len(ok_plan.results), 1)
            self.assertEqual(bad_plan.sent, (1,))
            self.assertEqual(bad_plan.results, ())

        receipts.append(dict(
            action="type", evidence="AX selection replacement matched", evidence_source="ax_readback",
            literal_in_goal=True, matching_literal_ids=[0],
        ))
        plan = plan.observe(6, receipts, verified_clause='put "23 amber tiles" in Body')
        self.assertEqual(plan.ready, (7,))

        # move_window left half + minimize TextEdit + open Finder + maximize Finder
        receipts.append(dict(action="move_window", after="com.apple.TextEdit", position="left half",
                             evidence="AX window geometry matched", evidence_source="ax_window_geometry"))
        plan = plan.observe(7, receipts)
        self.assertEqual(plan.ready, (8,))

        # Wrong-app minimize freezes as sent.
        wrong_min = plan.observe(
            8,
            receipts + [dict(action="minimize", after="com.apple.finder", evidence="AX minimized state matched",
                             evidence_source="ax_readback")],
        )
        self.assertEqual(wrong_min.sent, (8,))
        receipts.append(dict(action="minimize", after="com.apple.TextEdit", evidence="AX minimized state matched",
                             evidence_source="ax_readback"))
        plan = plan.observe(8, receipts)
        self.assertEqual(plan.ready, (9,))

        receipts.append(dict(action="open", activated="Finder", evidence="Foreground app verified"))
        plan = plan.observe(9, receipts)
        self.assertEqual(plan.ready, (10,))

        receipts.append(dict(action="maximize", after="com.apple.finder", position="maximize",
                             evidence="AX window geometry matched", evidence_source="ax_window_geometry"))
        plan = plan.observe(10, receipts)
        self.assertEqual(plan.ready, ())
        self.assertEqual(plan.progress, {"verified": 10, "sent": 0, "ready": 0, "blocked": 0, "total": 10})
        ctx = plan.context()
        self.assertNotIn("completed", ctx)
        self.assertEqual(ctx["progress"], plan.progress)
        self.assertEqual(ctx["blocked"], ())
        self.assertEqual(ctx["revisions_remaining"], MAX_REVISIONS - 1)

    def test_no_replay_or_bypass_of_verified_or_uncertain_writes_during_replan(self):
        goal = (
            'Open TextEdit, create a new blank document, type "23 amber tiles", '
            'open Notes, inspect Notes, open Finder, maximize Finder'
        )
        steps = [
            ["app", "TextEdit", []],
            ["document", "new blank document", [1]],
            ["text", "23 amber tiles", [2]],
            ["app", "Notes", []],
            ["observation", "inspect Notes", [4]],
            ["app", "Finder", [3]],
            ["window", "maximize Finder", [6]],
        ]
        plan = TaskPlan.parse(goal, compact([[], steps]))
        receipts = [dict(action="open", activated="TextEdit", evidence="Foreground app verified")]
        plan = plan.observe(1, receipts, cmd_id="c1")
        receipts.append(dict(
            action="new_document", after="com.apple.TextEdit", document_id="draft-1",
            readback_matched=True, evidence="AX verified a new focused blank unsaved TextEdit document",
            evidence_source="ax_readback",
        ))
        plan = plan.observe(2, receipts, cmd_id="c2")

        # Cannot add a duplicate verified single-shot write (new_document).
        with self.assertRaisesRegex(ValueError, "verified write"):
            plan.revise(compact([7, [], [["document", "new blank document", [1]]]]))

        # Step 3 becomes uncertain (sent). Independent branch (step 4: open Notes) stays ready;
        # steps 6 and 7 are transitively blocked behind step 3!
        uncertain = plan.mark_sent(3)
        self.assertEqual(uncertain.sent, (3,))
        self.assertEqual(uncertain.blocked, (6, 7))
        self.assertEqual(uncertain.ready, (4,))

        # Cannot drop/overwrite uncertain step 3.
        with self.assertRaisesRegex(ValueError, "Changed prior work"):
            uncertain.revise(compact([2, [], [["app", "Finder", [1]]]]))

        # Cannot duplicate uncertain step 3 as a new node.
        with self.assertRaisesRegex(ValueError, "uncertain step"):
            uncertain.revise(compact([7, [], [["text", "23 amber tiles", [2]]]]))

        # Cannot directly strip dependency on uncertain step 3 for step 6.
        with self.assertRaisesRegex(ValueError, "uncertain dependency"):
            uncertain.revise(compact([5, [], [["app", "Finder", [1]], ["window", "maximize Finder", [6]]]]))

        # Cannot transitively bypass uncertain step 3 by rewriting step 6 and keeping step 7!
        with self.assertRaisesRegex(ValueError, "uncertain dependency"):
            uncertain.revise(compact([5, [], [["observation", "inspect Notes", [4]], ["window", "maximize Finder", [6]]]]))

        # Cannot index-shift Finder past step 6 to escape dependency on step 3!
        with self.assertRaisesRegex(ValueError, "uncertain dependency"):
            uncertain.revise(compact([5, [], [
                ["observation", "inspect Notes", [4]],
                ["app", "Finder", [4]],
            ]]))

        # CAN still legitimately revise the independent unblocked branch (step 4 -> 5 -> extra observation)
        # while keeping step 3 frozen and steps 6..7 blocked!
        ok = uncertain.revise(compact([7, [], [["observation", "inspect Notes", [5]]]]))
        self.assertEqual(ok.sent, (3,))
        self.assertEqual(ok.blocked, (6, 7))
        self.assertEqual(ok.ready, (4,))

    def test_uncertain_dependencies_survive_successive_revisions_with_independent_progress(self):
        """Repro for PR #346 P2: dropping blocked nodes in rev 1 then appending them in rev 2 must fail."""
        goal = (
            'Open TextEdit, create a new blank document, type "23 amber tiles", '
            'open Notes, inspect Notes, open Finder, maximize Finder'
        )
        steps = [
            ["app", "TextEdit", []],
            ["document", "new blank document", [1]],
            ["text", "23 amber tiles", [2]],
            ["app", "Notes", []],
            ["observation", "inspect Notes", [4]],
            ["app", "Finder", [3]],
            ["window", "maximize Finder", [6]],
        ]
        plan = TaskPlan.parse(goal, compact([[], steps]))
        receipts = [dict(action="open", activated="TextEdit", evidence="Foreground app verified")]
        plan = plan.observe(1, receipts, cmd_id="c1")
        receipts.append(dict(
            action="new_document", after="com.apple.TextEdit", document_id="draft-1",
            readback_matched=True, evidence="AX verified a new focused blank unsaved TextEdit document",
            evidence_source="ax_readback",
        ))
        plan = plan.observe(2, receipts, cmd_id="c2")
        uncertain = plan.mark_sent(3)
        self.assertEqual(uncertain.blocked, (6, 7))
        self.assertEqual(uncertain.ready, (4,))

        # Rev 1: drop blocked tail [6, 7] via [5, [], []] while pursuing independent Notes branch.
        rev1 = uncertain.revise(compact([5, [], []]))
        self.assertEqual(rev1.sent, (3,))
        self.assertEqual(rev1.ready, (4,))

        # Rev 2 immediately after rev 1: appending Finder with [1] only must FAIL.
        with self.assertRaisesRegex(ValueError, "uncertain dependency"):
            rev1.revise(compact([5, [], [["app", "Finder", [1]]]]))
        with self.assertRaisesRegex(ValueError, "uncertain dependency"):
            rev1.revise(compact([5, [], [["window", "maximize Finder", [1]]]]))
        # Same attack via full 2-element payload must also FAIL.
        with self.assertRaisesRegex(ValueError, "uncertain dependency"):
            rev1.revise(compact([[], steps[:5] + [["app", "Finder", [1]]]]))

        # Valid independent progress & resolution on Notes (nodes 4 -> 5) still succeeds!
        receipts.append(dict(action="open", activated="Notes", evidence="Foreground app verified"))
        prog1 = rev1.observe(4, receipts, cmd_id="c4")
        self.assertEqual(prog1.ready, (5,))
        receipts.append(dict(action="inspect", after="com.apple.Notes", evidence="AX window observed",
                             evidence_source="ax_readback"))
        prog2 = prog1.observe(5, receipts, cmd_id="c5")
        self.assertEqual(prog2.progress["verified"], 4)
        self.assertEqual(prog2.sent, (3,))
        self.assertEqual(prog2.ready, ())

        # Even after independent branch finishes, appending Finder without sent ancestor 3 still FAILS.
        with self.assertRaisesRegex(ValueError, "uncertain dependency"):
            prog2.revise(compact([5, [], [["app", "Finder", [4]]]]))

        # Re-appending Finder WITH its required sent ancestor [3] is allowed and stays strictly blocked.
        kept_blocked = prog2.revise(compact([5, [], [["app", "Finder", [3]]]]))
        self.assertEqual(kept_blocked.blocked, (6,))
        self.assertEqual(kept_blocked.ready, ())

        # Two-step replace-then-append attack (replace node 6 in rev 1, append Finder in rev 2) also FAILS.
        replaced = uncertain.revise(compact([5, [], [["observation", "inspect Notes", [5]]]]))
        with self.assertRaisesRegex(ValueError, "uncertain dependency"):
            replaced.revise(compact([6, [], [["app", "Finder", [1]]]]))

    def test_placement_and_scroll_require_matching_receipts(self):
        def check(kind, objective, row, matches):
            plan = TaskPlan.parse(objective + ", open Notes", compact([[], [
                [kind, objective, []], ["app", "Notes", [1]],
            ]]))
            observed = plan.observe(1, [row], verified_clause=None, cmd_id="c1")
            self.assertEqual(observed.progress["verified"], int(matches))
            self.assertEqual(observed.ready, (2,) if matches else ())
            self.assertEqual(observed.blocked, () if matches else (2,))

        for objective, position, display, matches in [
            ("move Finder left on display 2", "left", 1, False),
            ("move Finder left on display 2", "left", None, False),
            ("move Finder left on display 2", "left on display 2", 1, False),
            ("move Finder left on display 2", "left on display 2", 2, True),
            ("move Finder top left", "left", 1, False),
            ("move Finder left", "top left", 1, False),
            ("move Finder top-left", "top left", 1, True),
        ]:
            with self.subTest(objective=objective, position=position, display=display):
                check("window", objective, dict(action="move_window", after="com.apple.finder",
                      position=position, display_id=display, evidence="AX window geometry matched",
                      evidence_source="ax_window_geometry"), matches)
        for app in ("Notes", "Safari"):
            with self.subTest(app=app):
                check("scroll", "scroll down in Safari", dict(action="scroll", after="com.apple." + app,
                      dy=-400, evidence="AX scroll matched", evidence_source="ax_readback"), app == "Safari")

    def test_window_minimize_cannot_satisfy_maximize_and_positive_minimize_advances(self):
        """Repro for PR #346 P2: minimize receipt must require minimization objective."""
        goal = "Open Finder, maximize Finder, minimize Finder, open Notes"
        plan_max = TaskPlan.parse(goal, compact([[], [
            ["app", "Finder", []],
            ["window", "maximize Finder", [1]],
            ["app", "Notes", [2]],
        ]]))
        r = [dict(action="open", activated="Finder", evidence="Foreground app verified")]
        plan_max = plan_max.observe(1, r, cmd_id="f1")

        # Opposite action: verified minimize Finder MUST NOT satisfy "maximize Finder" or unlock Notes!
        min_row = dict(action="minimize", after="com.apple.finder",
                       evidence="AX minimized state matched", evidence_source="ax_readback")
        after_opposite = plan_max.observe(2, r + [min_row], verified_clause=None, cmd_id="f2")
        self.assertEqual(len(after_opposite.results), 1)
        self.assertEqual(after_opposite.sent, (2,))
        self.assertEqual(after_opposite.blocked, (3,))
        self.assertEqual(after_opposite.ready, ())

        # Matching positive control: verified minimize Finder DOES satisfy "minimize Finder" and unlocks Notes.
        plan_min = TaskPlan.parse(goal, compact([[], [
            ["app", "Finder", []],
            ["window", "minimize Finder", [1]],
            ["app", "Notes", [2]],
        ]])).observe(1, r, cmd_id="f1")
        after_positive = plan_min.observe(2, r + [min_row], verified_clause=None, cmd_id="f2")
        self.assertEqual(len(after_positive.results), 2)
        self.assertEqual(after_positive.sent, ())
        self.assertEqual(after_positive.ready, (3,))

        # Opposite direction: verified maximize Finder MUST NOT satisfy "minimize Finder".
        max_row = dict(action="maximize", after="com.apple.finder", position="maximize",
                       evidence="AX window geometry matched", evidence_source="ax_window_geometry")
        after_max_on_min = plan_min.observe(2, r + [max_row], verified_clause=None, cmd_id="f2")
        self.assertEqual(len(after_max_on_min.results), 1)
        self.assertEqual(after_max_on_min.sent, (2,))
        self.assertEqual(after_max_on_min.ready, ())

    def test_verified_preparation_across_extended_twelve_step_projection(self):
        goal = (
            "Open Notes, inspect, minimize, open TextEdit, inspect, left half, "
            "new document, type Sample, open Safari, inspect, scroll, maximize"
        )
        p1 = [
            ["app", "Notes", []], ["observation", "inspect", [1]], ["window", "minimize", [2]],
            ["app", "TextEdit", [3]], ["observation", "inspect", [4]], ["window", "left half", [5]],
        ]
        p2 = [
            ["document", "new document", [6]], ["text", "Sample", [7]],
            ["app", "Safari", [8]], ["observation", "inspect", [9]],
            ["scroll", "scroll", [10]], ["window", "maximize", [11]],
        ]
        lines = [
            "open Notes", "inspect Notes", "minimize Notes",
            "open TextEdit", "inspect TextEdit", 'move_window TextEdit "left half"',
            "new_document", 'type "Sample"',
            "open Safari", "inspect Safari", "scroll 400 300 0 -400", "maximize Safari",
        ]
        plan = TaskPlan.parse(goal, compact([[], p1]))
        prep = VerifiedPreparation()
        prefix = ()
        receipts = []
        for idx, line in enumerate(lines, 1):
            if idx == 7:
                plan = plan.revise(compact([6, [], p2]))
            cmd = parse_command(line)
            receipts.append(dict(action=cmd.kind.value, evidence="synthetic readback",
                                 evidence_source="ax_readback"))
            plan = plan.observe(idx, receipts, plan.steps[idx - 1].objective, cmd_id=f"k{idx}")
            # Note: after scroll (step 11), maximize (step 12) needs inspect for Fact.WINDOW in registry;
            # verify projection succeeds cleanly through step 11 and fails closed on step 12 without inspect!
            if idx <= 11:
                prefix = plan.project([(idx, f"k{idx}", cmd)], prefix=prefix, preparation=prep)
                self.assertIsNotNone(prefix)
                self.assertEqual(len(prefix), idx)
            else:
                self.assertIsNone(plan.project([(idx, f"k{idx}", cmd)], prefix=prefix, preparation=prep))
        self.assertEqual(len(plan.results), 12)
        self.assertEqual([s.plan_revision for s in prefix], [1] * 6 + [2] * 5)

    def test_plan_instructions_document_bounded_extensions_and_replay_safety(self):
        self.assertIs(recovery.PLAN_INSTRUCTIONS, PLAN_INSTRUCTIONS)
        self.assertIn(PLAN_INSTRUCTIONS, GENERAL_SYSTEM)
        self.assertIn(str(MAX_TOTAL_STEPS), PLAN_INSTRUCTIONS)
        self.assertIn(str(MAX_TOTAL_CONSTRAINTS), PLAN_INSTRUCTIONS)
        self.assertIn(str(MAX_REVISIONS), PLAN_INSTRUCTIONS)
        self.assertIn("keep_count", PLAN_INSTRUCTIONS)
        self.assertIn("blocked", PLAN_INSTRUCTIONS)
        self.assertNotIn("send/delete content", PLAN_INSTRUCTIONS)
        # Confirm RegistryStep.as_step() keeps exact 4-key W13.5 dispatch contract on extended plans
        # across all 14/14 registered capabilities (including display_focus, everyday, cross_drag).
        goal = "Focus Finder, inspect, new_folder Archive, inspect, drag chart.png to Preview"
        plan = TaskPlan.parse(goal, compact([[], [
            ["app", "Finder", []],
            ["observation", "inspect", [1]],
            ["everyday", "new_folder", [2]],
        ]]))
        plan = plan.revise(compact([3, [], [
            ["observation", "inspect", [3]],
            ["transfer", "chart.png", [4]],
        ]]))
        ctx = registry.CompositionContext(initial_facts=frozenset({registry.Fact.TEXT_SHARING}))
        proj = plan.project([
            (1, "c1", parse_command('display_focus "display 2" "Finder"')),
            (2, "c2", parse_command("inspect Finder")),
            (3, "c3", parse_command('everyday new_folder "Archive"')),
            (4, "c4", parse_command("inspect Finder")),
            (5, "c5", parse_command('cross_drag 120 200 920 260 "Finder" "Preview" expect="chart.png"')),
        ], context=ctx)
        self.assertIsNotNone(proj)
        self.assertEqual(
            [step.capability for step in proj],
            ["display_focus", "inspect", "everyday", "inspect", "cross_drag"],
        )
        for step in proj:
            self.assertEqual(set(step.as_step().keys()), {"cmd_id", "capability", "parameters", "depends_on"})
        # Verified everyday/transfer single-shot writes cannot be duplicated by a later revision.
        r1 = [dict(action="display_focus", after="com.apple.finder", evidence="AX display window focused",
                   evidence_source="ax_readback")]
        obs = plan.observe(1, r1, cmd_id="c1")
        self.assertEqual(obs.ready, (2,))
        r2 = r1 + [dict(action="inspect", after="com.apple.finder", evidence="AX window observed",
                        evidence_source="ax_readback")]
        obs = obs.observe(2, r2, cmd_id="c2")
        r3 = r2 + [dict(action="everyday", after="com.apple.finder", evidence="AX folder created",
                        evidence_source="ax_readback")]
        obs = obs.observe(3, r3, "new_folder", cmd_id="c3")
        with self.assertRaisesRegex(ValueError, "verified write"):
            obs.revise(compact([5, [], [["everyday", "new_folder", [2]]]]))
        r4 = r3 + [dict(action="inspect", after="com.apple.finder", evidence="AX window observed",
                        evidence_source="ax_readback")]
        obs = obs.observe(4, r4, cmd_id="c4")
        r5 = r4 + [dict(action="cross_drag", after="com.apple.Preview",
                        evidence="The expected new label appeared in the destination window.",
                        evidence_source="ax_readback")]
        obs = obs.observe(5, r5, "drag chart.png to Preview", cmd_id="c5")
        self.assertEqual(obs.progress["verified"], 5)
        with self.assertRaisesRegex(ValueError, "verified write"):
            obs.revise(compact([5, [], [["transfer", "chart.png", [4]]]]))


class LongUnseenTaskAndInterruptionLoopTests(GeneralActFixture):
    async def test_unseen_ten_step_multiphase_task_with_refusal_replan_and_zero_replay(self):
        """10-step unseen cross-app task across 2 bounded phases + mid-task refusal replan."""
        goal = (
            'Open Safari then press "Flights" then open TextEdit then create a new blank document then '
            'type "Kyoto 23" then move TextEdit left then open Finder then '
            'press "Archive" then maximize Finder, without sending'
        )
        p1 = compact([
            [["quantity", "23"], ["restriction", "without sending"]],
            [
                ["app", "Safari", []],
                ["observation", "Safari", [1]],
                ["scroll", "Flights", [2]],
                ["control", "Flights", [3]],
                ["app", "TextEdit", [4]],
                ["document", "new blank document", [5]],
            ],
        ])
        # Phase 2 extends 6 -> 11 steps in <= 320 bytes!
        p2 = compact([
            6,
            [["destination", "Archive"]],
            [
                ["text", "Kyoto 23", [6]],
                ["window", "left", [7]],
                ["app", "Finder", [8]],
                ["control", "Archive", [9]],
                ["window", "maximize Finder", [10]],
            ],
        ])
        # Replan after pre-dispatch refusal on node 10 (stale ref) -> fresh ref on node 10!
        p3 = compact([
            9,
            [],
            [
                ["control", "Archive", [9]],
                ["window", "maximize Finder", [10]],
            ],
        ])
        self.assertLessEqual(len(p1.encode("utf-8")), MAX_PLAN_BYTES)
        self.assertLessEqual(len(p2.encode("utf-8")), MAX_PLAN_BYTES)
        self.assertLessEqual(len(p3.encode("utf-8")), MAX_PLAN_BYTES)

        flights = button(1, "Flights", "AXTab")
        editor = button(42, "Body", "AXTextArea", focused=True)
        archive_old = button(10, "Archive", "AXTab")
        archive_new = button(11, "Archive", "AXTab")

        replies = [
            f"plan 1 {p1} :: open Safari",
            "node 2 :: inspect Safari",
            "node 3 :: scroll 400 300 0 -420",
            "node 4 :: ax_press #1",
            "node 5 :: open TextEdit",
            "node 6 :: new_document",
            f'plan 7 {p2} :: type "Kyoto 23"',
            "node 8 :: move_window TextEdit left",
            "node 9 :: open Finder",
            "node 10 :: ax_press #10",
            f"plan 10 {p3} :: ax_press #11",
            "node 11 :: maximize Finder",
            'done "All eleven steps verified"',
            "complete",
        ]
        outcomes = [
            (verified("Foreground app verified"), [flights], "com.apple.Safari", 10),
            (verified("AX window observed"), [flights], "com.apple.Safari", 10),
            (verified("AX scroll matched"), [flights], "com.apple.Safari", 10),
            (verified("AX tab selected"), [flights], "com.apple.Safari", 10),
            (verified("Foreground app verified"), [button(2, "Window")], "com.apple.TextEdit", 20),
            (verified("AX verified a new focused blank unsaved TextEdit document"), [editor], "com.apple.TextEdit", 21),
            (verified("AX selection replacement matched"), [editor], "com.apple.TextEdit", 21),
            (verified("AX window geometry matched"), [editor], "com.apple.TextEdit", 21),
            (verified("Foreground app verified"), [archive_old], "com.apple.finder", 30),
            (refused("Control moved", retryable=True), [archive_new], "com.apple.finder", 30),
            (verified("AX tab selected"), [archive_new], "com.apple.finder", 30),
            (verified("AX window geometry matched"), [archive_new], "com.apple.finder", 30),
        ]

        # Need local_only=True or fixed readback strings so verify_goal can inspect readbacks cleanly.
        self.s.local_only = True
        task = await self.run_goal(replies, outcomes, goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(task["commands_verified"], 11)
        # Exactly 12 dispatches: 11 verified + 1 pre-dispatch refusal on #10; zero replays of steps 1..9!
        self.assertEqual(len(self.commands), 12)
        self.assertEqual([c["kind"] for c in self.commands], [
            "open", "inspect", "scroll", "ax_press", "open", "new_document", "type",
            "move_window", "open", "ax_press", "ax_press", "maximize",
        ])
        self.assertEqual([c["element"] for c in self.commands if c["kind"] == "ax_press"], [1, 10, 11])
        # Verify progress tracking & revision count evolved cleanly across prompts.
        self.assertEqual(self.prompts[6]["task_plan"]["progress"],
                         {"verified": 6, "sent": 0, "ready": 0, "blocked": 0, "total": 6})
        self.assertEqual(self.prompts[7]["task_plan"]["plan_revision"], 2)
        self.assertEqual(len(self.prompts[7]["task_plan"]["steps"]), 11)
        self.assertEqual(self.prompts[10]["task_plan"]["replan"], "not_sent")
        self.assertEqual(self.prompts[11]["task_plan"]["plan_revision"], 3)
        self.assertEqual(self.prompts[12]["task_plan"]["progress"],
                         {"verified": 11, "sent": 0, "ready": 0, "blocked": 0, "total": 11})
        self.assertEqual(len(self.prompts[12]["task_plan"]["constraints"]), 3)

    async def test_incomplete_review_extends_plan_without_replaying_verified_prefix(self):
        goal = 'Open Notes then press "Inbox" then open Finder then press "Archive"'
        p1 = compact([[], [["app", "Notes", []], ["control", "Inbox", [1]]]])
        ext = compact([2, [], [["app", "Finder", [2]], ["control", "Archive", [3]]]])
        task = await self.run_goal(
            [
                f"plan 1 {p1} :: open Notes",
                "node 2 :: ax_press #1",
                'done "finished early"',
                "incomplete 3",
                f"plan 3 {ext} :: open Finder",
                "node 4 :: ax_press #2",
                'done "all four done"',
                "complete",
            ],
            [
                (verified("Foreground app verified"), [button(1, "Inbox", "AXTab")], "com.apple.Notes", 10),
                (verified("AX tab selected"), [button(1, "Inbox", "AXTab")], "com.apple.Notes", 10),
                (verified("Foreground app verified"), [button(2, "Archive", "AXTab")], "com.apple.finder", 20),
                (verified("AX tab selected"), [button(2, "Archive", "AXTab")], "com.apple.finder", 20),
            ],
            goal,
        )
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "ax_press", "open", "ax_press"])
        # The review reminder prompt carried replan="missing_proof", then extension added nodes 3..4 at rev 2.
        review_prompt = next(p["task_plan"] for p in self.prompts if p.get("task_plan", {}).get("replan") == "missing_proof")
        self.assertEqual(review_prompt["progress"]["verified"], 2)
        self.assertEqual(self.prompts[-2]["task_plan"]["plan_revision"], 2)
        self.assertEqual(self.prompts[-2]["task_plan"]["progress"]["verified"], 4)

    async def test_uncertain_write_blocks_bypass_and_replay_in_live_loop(self):
        goal = 'Open TextEdit then type "Draft 7" then open Finder'
        p1 = compact([[], [["app", "TextEdit", []], ["text", "Draft 7", [1]], ["app", "Finder", [2]]]])
        bypass = compact([[], [["app", "TextEdit", []], ["text", "Draft 7", [1]], ["app", "Finder", [1]]]])
        duplicate = compact([3, [], [["text", "Draft 7", [1]]]])
        field = button(42, "Body", "AXTextArea", focused=True)

        task = await self.run_goal(
            [
                f"plan 1 {p1} :: open TextEdit",
                'node 2 :: type "Draft 7"',
                # Both malicious/confused revisions attempt to bypass or replay uncertain node 2!
                f"plan 3 {bypass} :: open Finder",
                f'plan 4 {duplicate} :: type "Draft 7"',
                'say "Please check whether Draft 7 was typed"',
            ],
            [
                (verified("Foreground app verified"), [field], "com.apple.TextEdit", 20),
                (sent(), [field], "com.apple.TextEdit", 20),
                (verified("Foreground app verified"), [button()], "com.apple.finder", 30),
            ],
            goal,
        )
        # Never replayed type "Draft 7": second text attempt was stopped by pending_proof handoff!
        self.assertEqual([c["kind"] for c in self.commands if c["kind"] == "type"], ["type"])
        self.assertNotEqual(task["status"], "completed")
        # Prompt after uncertain write explicitly marks node 2 sent and node 3 blocked.
        after_sent = self.prompts[2]["task_plan"]
        self.assertEqual(after_sent["sent"], [2])
        self.assertEqual(after_sent["blocked"], [3])
        self.assertEqual(after_sent["ready"], [])
        self.assertEqual(after_sent["plan_revision"], 1)

    async def test_streaming_incremental_extension_stays_under_token_budget(self):
        goal = (
            "Open TextEdit then inspect TextEdit then open Notes then inspect Notes then "
            "open Safari then inspect Safari then open Finder then maximize Finder"
        )
        p1 = compact([[], [
            ["app", "TextEdit", []], ["observation", "inspect TextEdit", [1]],
            ["app", "Notes", [2]], ["observation", "inspect Notes", [3]],
        ]])
        p2 = compact([4, [], [
            ["app", "Safari", [4]], ["observation", "inspect Safari", [5]],
            ["app", "Finder", [6]], ["window", "maximize Finder", [7]],
        ]])
        for wire, cmd in ((p1, 'open "TextEdit"'), (p2, 'open "Safari"')):
            line = f"plan 1 {wire} :: {cmd}"
            self.assertLess(len(line), _MAX_OUTPUT_CHARS)
            self.assertLess(len(line.encode("utf-8")), _MAX_OUTPUT_TOKENS)

        replies = iter([
            Body(delta(f'plan 1 {p1} :: open "TextEdit"'), DONE),
            Body(delta("node 2 :: inspect TextEdit"), DONE),
            Body(delta('node 3 :: open "Notes"'), DONE),
            Body(delta("node 4 :: inspect Notes"), DONE),
            Body(delta(f'plan 5 {p2} :: open "Safari"'), DONE),
            Body(delta('say "Check Safari"'), DONE),
        ])
        requests = []

        def respond(request):
            requests.append(json.loads(request.content))
            return httpx.Response(200, stream=next(replies), headers={"Content-Type": "text/event-stream"})

        self.outcomes = [
            (verified("Foreground app verified"), [], "com.apple.TextEdit"),
            (verified("AX window observed"), [], "com.apple.TextEdit"),
            (verified("Foreground app verified"), [], "com.apple.Notes"),
            (verified("AX window observed"), [], "com.apple.Notes"),
            (verified("Foreground app verified"), [], "com.apple.Safari"),
        ]
        spec = ProviderSpec("openai", "fixture", "https://api.openai.com/v1")
        with patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {spec.full_name: (2.5, 10)}):
            self.s.router = ModelRouter([spec], budget=self.s.budget, transport=httpx.MockTransport(respond))
            task = (await self.s.run_task(goal))["task"]
        self.assertEqual(task["status"], "handoff", task)
        self.assertEqual(task["commands_verified"], 5)
        last_prompt = json.loads(requests[-1]["messages"][-1]["content"])
        self.assertEqual(last_prompt["task_plan"]["plan_revision"], 2)
        self.assertEqual(len(last_prompt["task_plan"]["steps"]), 8)
        self.assertEqual(last_prompt["task_plan"]["progress"]["verified"], 5)
        self.assertEqual(last_prompt["task_plan"]["ready"], [6])

    async def test_long_unseen_single_clause_task_exceeds_ten_steps_without_false_stall(self):
        """An unseen 12-step goal without 'then' separators must not abort at stalled>=10."""
        goal = (
            "Review Kyoto flights in Safari before switching to Notes to check Inbox "
            "followed by TextEdit to inspect draft Notes again for Archive to maximize Finder"
        )
        p1 = compact([
            [["source", "Kyoto"]],
            [
                ["app", "Safari", []],
                ["observation", "Safari", [1]],
                ["scroll", "flights", [2]],
                ["app", "Notes", [3]],
                ["observation", "Notes", [4]],
                ["control", "Inbox", [5]],
            ],
        ])
        p2 = compact([
            6,
            [["destination", "Archive"]],
            [
                ["app", "TextEdit", [6]],
                ["observation", "TextEdit", [7]],
                ["app", "Notes", [8]],
                ["control", "Archive", [9]],
                ["app", "Finder", [10]],
                ["window", "maximize Finder", [11]],
            ],
        ])
        self.assertLessEqual(len(p1.encode("utf-8")), MAX_PLAN_BYTES)
        self.assertLessEqual(len(p2.encode("utf-8")), MAX_PLAN_BYTES)

        inbox = button(1, "Inbox", "AXTab")
        archive = button(2, "Archive", "AXTab")
        replies = [
            f"plan 1 {p1} :: open Safari",
            "node 2 :: inspect Safari",
            "node 3 :: scroll 400 300 0 -400",
            "node 4 :: open Notes",
            "node 5 :: inspect Notes",
            "node 6 :: ax_press #1",
            f"plan 7 {p2} :: open TextEdit",
            "node 8 :: inspect TextEdit",
            "node 9 :: open Notes",
            "node 10 :: ax_press #2",
            "node 11 :: open Finder",
            "node 12 :: maximize Finder",
            'done "All 12 verified steps complete"',
            "complete",
        ]
        outcomes = [
            (verified("Foreground app verified"), [], "com.apple.Safari", 10),
            (verified("AX window observed"), [], "com.apple.Safari", 10),
            (verified("AX scroll matched"), [], "com.apple.Safari", 10),
            (verified("Foreground app verified"), [inbox], "com.apple.Notes", 20),
            (verified("AX window observed"), [inbox], "com.apple.Notes", 20),
            (verified("AX tab selected"), [inbox], "com.apple.Notes", 20),
            (verified("Foreground app verified"), [], "com.apple.TextEdit", 30),
            (verified("AX window observed"), [], "com.apple.TextEdit", 30),
            (verified("Foreground app verified"), [archive], "com.apple.Notes", 20),
            (verified("AX tab selected"), [archive], "com.apple.Notes", 20),
            (verified("Foreground app verified"), [], "com.apple.finder", 40),
            (verified("AX window geometry matched"), [], "com.apple.finder", 40),
        ]
        self.s.local_only = True
        task = await self.run_goal(replies, outcomes, goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(task["commands_verified"], 12)
        self.assertEqual(len(self.commands), 12)
        self.assertEqual(self.prompts[12]["task_plan"]["progress"],
                         {"verified": 12, "sent": 0, "ready": 0, "blocked": 0, "total": 12})

    async def test_login_wall_mid_long_task_replans_incrementally_without_replaying_writes(self):
        """Mid-task secure login wall triggers replan='login' and switches pending tail safely."""
        goal = (
            'Open TextEdit then create a new blank document then type "Kyoto 23" '
            'then open Safari then press "Public" without sending'
        )
        p1 = compact([
            [["quantity", "23"], ["restriction", "without sending"]],
            [
                ["app", "TextEdit", []],
                ["document", "new blank document", [1]],
                ["text", "Kyoto 23", [2]],
                ["app", "Safari", [3]],
                ["observation", "Safari", [4]],
            ],
        ])
        # Login wall appears after open Safari -> incrementally replace pending node 5 with public tab.
        p2 = compact([
            4,
            [],
            [["control", "Public", [4]]],
        ])
        editor = button(42, "Body", "AXTextArea", focused=True)
        secure_login = button(99, "", "AXTextField", secure=True)
        public_tab = button(5, "Public", "AXTab")

        self.s.local_only = True
        task = await self.run_goal(
            [
                f"plan 1 {p1} :: open TextEdit",
                "node 2 :: new_document",
                'node 3 :: type "Kyoto 23"',
                "node 4 :: open Safari",
                f"plan 5 {p2} :: ax_press #5",
                'done "Public source checked after draft"',
                "complete",
            ],
            [
                (verified("Foreground app verified"), [button(1, "Window")], "com.apple.TextEdit", 20),
                (verified("AX verified a new focused blank unsaved TextEdit document"), [editor], "com.apple.TextEdit", 21),
                (verified("AX selection replacement matched"), [editor], "com.apple.TextEdit", 21),
                (verified("Foreground app verified"), [secure_login, public_tab], "com.apple.Safari", 30),
                (verified("AX tab selected"), [public_tab], "com.apple.Safari", 30),
            ],
            goal,
        )
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "new_document", "type", "open", "ax_press"])
        self.assertEqual(self.prompts[4]["task_plan"]["replan"], "login")
        self.assertEqual(self.prompts[4]["task_plan"]["progress"]["verified"], 4)
        self.assertEqual(self.prompts[5]["task_plan"]["plan_revision"], 2)
        self.assertEqual(self.prompts[5]["task_plan"]["progress"]["verified"], 5)
        self.assertEqual(self.prompts[5]["task_plan"]["constraints"],
                         [["quantity", "23"], ["restriction", "without sending"]])

    async def test_mismatched_placement_and_scroll_do_not_reset_stall(self):
        for app, kind, objective, command, evidence in [
            ("Finder", "window", "move Finder left on display 2", "move_window Finder left",
             "AX position and size matched"),
            ("Notes", "scroll", "scroll down in Safari", "scroll 400 300 0 -400", "AX scroll matched"),
        ]:
            with self.subTest(objective=objective):
                self.setUp()
                self.s.local_only = True
                bundle = "com.apple.finder" if app == "Finder" else "com.apple.Notes"
                plan = compact([[], [["app", app, []], [kind, objective, [1]], ["app", "Preview", [2]]]])
                task = await self.run_goal(
                    [f"plan 1 {plan} :: open {app}", f"node 2 :: {command}",
                     *(f"scroll 400 300 0 -{100+i}" for i in range(10))],
                    [(verified("Foreground app verified"), [button(1, "Start")], bundle, 10),
                     (verified(evidence), [button(1, "After")], bundle, 10),
                     *((verified("AX scroll matched"), [button(1, f"View {i}")], bundle, 10) for i in range(10))],
                    f"Review {app} to {objective} before opening Preview",
                )
                self.assertEqual(task["summary"], "No task progress in ten attempts")
                self.assertEqual(len(self.commands), 11)
                state = self.prompts[2]["task_plan"]
                self.assertEqual(state["progress"]["verified"], 1)
                self.assertEqual(state["ready"], [])
                self.assertEqual(state["blocked"], [3])

    async def test_live_minimize_on_maximize_node_does_not_release_dependents_or_reset_stalled(self):
        """Opposite-action minimize in recovery loop freezes node, keeps dependents blocked, and does not reset stalled."""
        goal = "Review Finder to maximize Finder before opening Notes"
        p1 = compact([[], [
            ["app", "Finder", []],
            ["window", "maximize Finder", [1]],
            ["app", "Notes", [2]],
        ]])
        self.s.local_only = True
        # Turn 1: open Finder (verified -> stalled=0).
        # Turn 2: minimize Finder on "maximize Finder" node -> must NOT verify or reset stalled (stalled=1).
        # Turns 3..11: 9 distinct plain scroll turns (non-plan-advancing) -> reaches stalled==10 on turn 12
        # ONLY because turn 2 did NOT reset stalled!
        replies = [
            f"plan 1 {p1} :: open Finder",
            "node 2 :: minimize Finder",
            *(f"scroll 400 300 0 -{100 + i}" for i in range(10)),
        ]
        # Vary a benign control label across turns (same window_id) so visits[state] does not fire before stalled>=10.
        outcomes = [
            (verified("Foreground app verified"), [button(1, "Start")], "com.apple.finder", 10),
            (verified("AX minimized state matched"), [button(1, "AfterMin")], "com.apple.finder", 11),
            *((verified("AX scroll matched"), [button(1, f"View {i}")], "com.apple.finder", 11) for i in range(10)),
        ]
        task = await self.run_goal(replies, outcomes, goal)
        self.assertEqual(task["status"], "blocked", task)
        self.assertEqual(task["summary"], "No task progress in ten attempts")
        # Exactly 11 dispatches before stall cutoff (1 open + 1 opposite minimize + 9 inspects = 10 stalled turns).
        self.assertEqual(len(self.commands), 11)
        after_min = self.prompts[2]["task_plan"]
        self.assertEqual(after_min["progress"]["verified"], 1)
        self.assertEqual(after_min["sent"], [2])
        self.assertEqual(after_min["blocked"], [3])
        self.assertEqual(after_min["ready"], [])

        # Matching positive control: minimize Finder on "minimize Finder" node DOES verify, release Notes, and complete.
        self.setUp()
        self.s.local_only = True
        pos_goal = "Review Finder to minimize Finder before opening Notes"
        p_pos = compact([[], [
            ["app", "Finder", []],
            ["window", "minimize Finder", [1]],
            ["app", "Notes", [2]],
        ]])
        pos_task = await self.run_goal(
            [
                f"plan 1 {p_pos} :: open Finder",
                "node 2 :: minimize Finder",
                "node 3 :: open Notes",
                'done "Minimized Finder and opened Notes"',
                "complete",
            ],
            [
                (verified("Foreground app verified"), [], "com.apple.finder", 10),
                (verified("AX minimized state matched"), [], "com.apple.finder", 11),
                (verified("Foreground app verified"), [], "com.apple.Notes", 20),
            ],
            pos_goal,
        )
        self.assertEqual(pos_task["status"], "completed", pos_task)
        self.assertEqual(self.prompts[2]["task_plan"]["progress"]["verified"], 2)
        self.assertEqual(self.prompts[2]["task_plan"]["ready"], [3])


class LongPlanInterruptionReconciliationTests(unittest.TestCase):
    def test_unseen_multilingual_long_tasks_and_interruptions_vs_legacy_baseline(self):
        """Compare legacy 6-step/exact-clause/unguarded baseline against adaptive longer planning."""
        cases = [
            (
                'Open Safari, inspect, scroll down, open Notes, inspect, open TextEdit, '
                'new document, type "14 cedar boards", open Finder, maximize Finder',
                "14 cedar boards", "14", "Use 19 instead", "19",
                [["app", "Safari", []], ["observation", "inspect", [1]], ["scroll", "scroll down", [2]],
                 ["app", "Notes", [3]], ["observation", "inspect", [4]],
                 ["app", "TextEdit", [5]], ["document", "new document", [6]],
                 ["text", "14 cedar boards", [7]], ["app", "Finder", [8]], ["window", "maximize Finder", [9]]],
                [["quantity", "14"]],
            ),
            (
                'Safari खोलो, जाँचो, नीचे स्क्रॉल करो, Notes खोलो, जाँचो, TextEdit खोलो, '
                'नया पन्ना बनाओ, "१४ देवदार" लिखो, Finder खोलो, maximize करो',
                "१४ देवदार", "१४", "नहीं, १९ रखो", "१९",
                [["app", "Safari", []], ["observation", "जाँचो", [1]], ["scroll", "नीचे", [2]],
                 ["app", "Notes", [3]], ["observation", "जाँचो", [4]],
                 ["app", "TextEdit", [5]], ["document", "नया पन्ना", [6]],
                 ["text", "१४ देवदार", [7]], ["app", "Finder", [8]], ["window", "maximize", [9]]],
                [["quantity", "१४"]],
            ),
            (
                'Safari kholo, check karo, neeche scroll karo, Notes kholo, check karo, TextEdit kholo, '
                'fresh page banao, "14 cedar" likho, Finder kholo, maximize karo',
                "14 cedar", "14", "Nahi, 19 kar do", "19",
                [["app", "Safari", []], ["observation", "check karo", [1]], ["scroll", "neeche", [2]],
                 ["app", "Notes", [3]], ["observation", "check karo", [4]],
                 ["app", "TextEdit", [5]], ["document", "fresh page", [6]],
                 ["text", "14 cedar", [7]], ["app", "Finder", [8]], ["window", "maximize", [9]]],
                [["quantity", "14"]],
            ),
        ]

        # Track [long_plans_built, inspect_steps_advanced, interruptions_reconciled, uncertain_bypasses_blocked].
        legacy_baseline = [0, 0, 0, 0]
        adaptive_after = [0, 0, 0, 0]

        for goal, literal, old_qty, corr_text, new_qty, steps, bounds in cases:
            with self.subTest(goal=goal[:40]):
                # Legacy 6-step / 320B limit cannot represent all 10 steps in one plan or extend past 6.
                full_wire = compact([bounds, steps])
                legacy_baseline[0] += int(len(steps) <= 6 and len(full_wire.encode("utf-8")) <= 320)

                # Adaptive: phase 1 (6 steps) -> verify steps 1..4 -> interrupt (Pause + Edit correction on pending step 8)
                # OR extend 6 -> 10 steps cleanly within MAX_PLAN_BYTES per message.
                p1_wire = compact([bounds, steps[:6]])
                self.assertLessEqual(len(p1_wire.encode("utf-8")), MAX_PLAN_BYTES)
                plan = TaskPlan.parse(goal, p1_wire)
                receipts = [
                    dict(action="open", activated="Safari", evidence="Foreground app verified"),
                ]
                plan = plan.observe(1, receipts, cmd_id="c1")
                # Step 2 is inspect with verified_clause=None: legacy froze as sent; adaptive advances.
                receipts.append(dict(action="inspect", after="com.apple.Safari", evidence="AX window observed",
                                     evidence_source="ax_readback"))
                plan = plan.observe(2, receipts, cmd_id="c2")
                if len(plan.results) == 2 and not plan.sent:
                    adaptive_after[1] += 1

                # Verify steps 3..6, then extend to 10 steps.
                receipts.append(dict(action="scroll", dy=-400, evidence="AX scroll matched", evidence_source="ax_readback"))
                plan = plan.observe(3, receipts, cmd_id="c3")
                receipts.append(dict(action="open", activated="Notes", evidence="Foreground app verified"))
                plan = plan.observe(4, receipts, cmd_id="c4")
                receipts.append(dict(action="inspect", after="com.apple.Notes", evidence="AX window observed",
                                     evidence_source="ax_readback"))
                plan = plan.observe(5, receipts, cmd_id="c5")
                receipts.append(dict(action="open", activated="TextEdit", evidence="Foreground app verified"))
                plan = plan.observe(6, receipts, cmd_id="c6")

                ext_wire = compact([6, [], steps[6:]])
                self.assertLessEqual(len(ext_wire.encode("utf-8")), MAX_PLAN_BYTES)
                extended = plan.revise(ext_wire)
                if len(extended.steps) == 10 and extended.ready == (7,):
                    adaptive_after[0] += 1

                # Interruption on compact 5-step plan with TaskLifecycle + Correction (Pause -> Continue -> Edit).
                compact_sub_steps = [
                    steps[0],
                    ["app", steps[5][1], [1]],
                    ["document", steps[6][1], [2]],
                    ["text", steps[7][1], [3]],
                    ["app", steps[8][1], [4]],
                ]
                p_sub = TaskPlan.parse(goal, compact([bounds, compact_sub_steps]))
                p_sub = p_sub.observe(1, receipts[:1], cmd_id="c1")
                scope = LiveScope("com.apple.Safari", 1, "t-long", "local", 1, "offline")
                state = OwnerSnapshot(p_sub, scope, 1, (), 1)
                life = TaskLifecycle(scope, p_sub, snapshot=lambda: state,
                                     retire_approvals=lambda: None, revalidate=lambda *_: None)
                pause_adv, _ = life.interrupt(Correction("t-long", 1, "Wait", intent=Intent.PAUSE))
                self.assertEqual(pause_adv.decision, Decision.PAUSE)
                cont_adv, insp = life.interrupt(Correction("t-long", 1, "Continue", intent=Intent.CONTINUE))
                self.assertEqual(cont_adv.decision, Decision.RECHECK)
                self.assertTrue(life.checked(Evidence(insp, True, True, True)))
                edit_adv, _ = life.interrupt(Correction(
                    "t-long", 1, corr_text, (Edit(ConstraintKind.QUANTITY, old_qty, new_qty),),
                ))
                if (edit_adv.decision == Decision.RECHECK and edit_adv.proposal is not None
                        and edit_adv.proposal.results == p_sub.results
                        and new_qty in edit_adv.proposal.steps[3].objective):
                    adaptive_after[2] += 1

                # Uncertain write bypass guard: mark step 7 (new document) as sent, verify bypass fails.
                uncertain = extended.mark_sent(7)
                self.assertEqual(uncertain.blocked, (8, 9, 10))
                try:
                    uncertain.revise(compact([7, [], [["text", literal, [6]]]]))
                except ValueError:
                    adaptive_after[3] += 1
                # Uncertain fence also blocks reconcile() from advancing past sent step!
                fence = reconcile("t-long", uncertain, Correction("t-long", uncertain.plan_revision, "Continue", intent=Intent.CONTINUE),
                                  outstanding=(), receipt_count=6)
                self.assertEqual(fence.decision, Decision.RECONCILE)

        self.assertEqual(legacy_baseline, [0, 0, 0, 0])
        self.assertEqual(adaptive_after, [3, 3, 3, 3])


if __name__ == "__main__":
    unittest.main()
