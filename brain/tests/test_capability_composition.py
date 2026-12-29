"""Focused offline tests for verified cross-app capability composition and controls.

Synthetic offline only: no real apps, no user data, no live capture, no network,
and no dispatch authority. Covers:
1. Verified multi-app compositions using Swift-implemented native operations
   (move_window + undo, minimize, everyday, cross_drag, display_focus) and
   TaskPlan.project / task_preparation compatibility without runtime edits.
2. Incompatible app controls (wrong active app, unallowlisted Dashboard/Numbers/etc.).
3. Invalid parameter controls (window placement, undo origin/replay, cross_drag,
   everyday op-field shapes, display selectors, modifiers, bool coercion).
4. Missing evidence and staleness controls (observed_window, focused_field,
   text_sharing, ambient fact invalidation, non-proof TaskPlan.observe rejection).
5. Permission and mode controls (ExecutionMode, general_actions, reviewed_edit_lease,
   background general-mode refusal, advisory approval_required risk).
6. Refusal and zero-authority-from-prediction controls (protected apps, single-clause
   Mail safety, off-registry canvas/procedure/Wave 5 actions, injected authority fields,
   Swift wire-descriptor parity, and zero runtime imports).
"""
from __future__ import annotations

import ast
import json
from pathlib import Path
import re
import sys
import unittest

_TESTS_DIR = Path(__file__).resolve().parent
_SRC_DIR = _TESTS_DIR.parent / "src"
_REPO_ROOT = _TESTS_DIR.parents[1]
if str(_SRC_DIR) not in sys.path:
    sys.path.insert(0, str(_SRC_DIR))

from canopy_brain import capability_registry as registry
from canopy_brain import mail_workflow as mail
from canopy_brain import task_preparation as prep
from canopy_brain.capability_registry import (
    CompositionContext,
    ExecutionMode,
    Fact,
    InvalidPlan,
    Risk,
    describe,
    discover,
    validate_parameters,
    validate_plan,
)
from canopy_brain.commands import CommandKind, parse_command
from canopy_brain.goal_check import APP_NAMES
from canopy_brain.procedure_proposal import Action as ProposalAction
from canopy_brain.task_plan import ResultKind, TaskPlan, _EFFECTS


def step(cmd_id: str, capability: str, *deps: str, **params) -> dict:
    return {
        "cmd_id": cmd_id,
        "capability": capability,
        "depends_on": list(deps),
        "parameters": params,
    }


def encode_plan(steps: list, constraints: list | None = None) -> str:
    return json.dumps([constraints or [], steps], ensure_ascii=False, separators=(",", ":"))


TEXT_SHARING_CTX = CompositionContext(
    mode=ExecutionMode.DRIVE,
    general_actions=True,
    initial_facts=frozenset({Fact.TEXT_SHARING}),
)


# Ten representative offline cross-app compositions (2 baseline + 8 newly unlocked in W1 M1).
CROSS_APP_COMPOSITIONS: dict[str, tuple[list[dict], CompositionContext]] = {
    "xapp-01-textedit-to-finder-maximize": (
        [
            step("a", "open", target="TextEdit"),
            step("b", "new_document", "a"),
            step("c", "type", "b", text="Summary"),
            step("d", "open", "c", target="Finder"),
            step("e", "inspect", "d", app="Finder"),
            step("f", "maximize", "e", target="Finder"),
        ],
        CompositionContext(),
    ),
    "xapp-02-safari-scroll-to-textedit-verify": (
        [
            step("a", "open", target="Safari"),
            step("b", "inspect", "a", app="Safari"),
            step("c", "scroll", "b", x=400, y=300, dx=0, dy=-600),
            step("d", "open", "c", target="TextEdit"),
            step("e", "new_document", "d"),
            step("f", "type", "e", text="Top 3 flights"),
            step("g", "inspect", "f", app="TextEdit"),
            step("h", "verify", "g", expect="Top 3 flights"),
        ],
        CompositionContext(),
    ),
    "xapp-03-notes-minimize-textedit-move-safari-maximize": (
        [
            step("a", "open", target="Notes"),
            step("b", "inspect", "a", app="Notes"),
            step("c", "minimize", "b", target="Notes"),
            step("d", "open", "c", target="TextEdit"),
            step("e", "inspect", "d", app="TextEdit"),
            step("f", "move_window", "e", app="TextEdit", position="left half"),
            step("g", "new_document", "f"),
            step("h", "type", "g", text="Summary"),
            step("i", "open", "h", target="Safari"),
            step("j", "inspect", "i", app="Safari"),
            step("k", "maximize", "j", target="Safari"),
        ],
        CompositionContext(),
    ),
    "xapp-04-finder-move-cross-drag-preview-undo": (
        [
            step("s1", "open", target="Finder"),
            step("s2", "inspect", "s1", app="Finder"),
            step("s3", "move_window", "s2", app="Finder", position="left half"),
            step("s4", "inspect", "s3", app="Finder"),
            step(
                "s5", "cross_drag", "s4",
                x=120, y=200, dx=920, dy=260,
                app="Finder", dest_app="Preview", expect="chart.png",
            ),
            step("s6", "inspect", "s5", app="Finder"),
            step("s7", "move_window", "s6", app="Finder", position="undo", value="s3"),
        ],
        CompositionContext(),
    ),
    "xapp-05-notes-everyday-to-textedit-verify": (
        [
            step("a", "open", target="Notes"),
            step("b", "inspect", "a", app="Notes"),
            step("c", "everyday", "b", operation="new_note"),
            step("d", "inspect", "c", app="Notes"),
            step("e", "everyday", "d", operation="append", payload="Train 07:15"),
            step("f", "open", "e", target="TextEdit"),
            step("g", "new_document", "f"),
            step("h", "type", "g", text="Train 07:15"),
            step("i", "inspect", "h", app="TextEdit"),
            step("j", "verify", "i", expect="Train 07:15"),
        ],
        TEXT_SHARING_CTX,
    ),
    "xapp-06-finder-everyday-to-textedit-replace": (
        [
            step("a", "open", target="Finder"),
            step("b", "inspect", "a", app="Finder"),
            step("c", "everyday", "b", operation="new_folder", new_name="Archive"),
            step("d", "inspect", "c", app="Finder"),
            step("e", "everyday", "d", operation="move", item="draft.txt", destination="Archive"),
            step("f", "open", "e", target="TextEdit"),
            step("g", "inspect", "f", app="TextEdit"),
            step("h", "everyday", "g", operation="replace_selection", item="old", payload="new"),
        ],
        TEXT_SHARING_CTX,
    ),
    "xapp-07-multidisplay-safari-to-textedit": (
        [
            step("a", "open", target="Safari"),
            step("b", "inspect", "a", app="Safari"),
            step("c", "move_window", "b", app="Safari", position="left half"),
            step("d", "display_focus", "c", display="secondary", app="TextEdit"),
            step("e", "new_document", "d"),
            step("f", "type", "e", text="Notes"),
        ],
        CompositionContext(),
    ),
    "xapp-08-finder-rename-cross-drag-preview-verify": (
        [
            step("a", "open", target="Finder"),
            step("b", "inspect", "a", app="Finder"),
            step("c", "everyday", "b", operation="rename", item="a.png", new_name="chart.png"),
            step("d", "inspect", "c", app="Finder"),
            step(
                "e", "cross_drag", "d",
                x=-400, y=150, dx=850, dy=220,
                app="Finder", dest_app="Preview", expect="chart.png",
                modifiers="alt", display="left", dest_display="primary",
            ),
            step("f", "open", "e", target="Preview"),
            step("g", "inspect", "f", app="Preview"),
            step("h", "verify", "g", expect="chart.png"),
        ],
        TEXT_SHARING_CTX,
    ),
    "xapp-09-textedit-maximize-undo-notes-minimize-safari": (
        [
            step("a", "open", target="TextEdit"),
            step("b", "inspect", "a", app="TextEdit"),
            step("c", "maximize", "b", target="TextEdit"),
            step("d", "inspect", "c", app="TextEdit"),
            step("e", "move_window", "d", app="TextEdit", position="undo", value="c"),
            step("f", "open", "e", target="Notes"),
            step("g", "inspect", "f", app="Notes"),
            step("h", "minimize", "g", target="Notes"),
            step("i", "open", "h", target="Safari"),
            step("j", "inspect", "i", app="Safari"),
            step("k", "scroll", "j", x=100, y=200, dx=0, dy=-300),
        ],
        CompositionContext(),
    ),
    "xapp-10-notes-checklist-display-focus-finder-maximize": (
        [
            step("a", "open", target="Notes"),
            step("b", "inspect", "a", app="Notes"),
            step("c", "everyday", "b", operation="checklist"),
            step("d", "inspect", "c", app="Notes"),
            step("e", "everyday", "d", operation="tick", item="Pack"),
            step("f", "display_focus", "e", display="primary", app="Finder"),
            step("g", "maximize", "f", target="Finder"),
        ],
        TEXT_SHARING_CTX,
    ),
}


class VerifiedCrossAppCompositionTests(unittest.TestCase):
    def test_all_ten_verified_cross_app_compositions_validate(self):
        self.assertEqual(len(discover()), 14)
        for name, (steps, ctx) in CROSS_APP_COMPOSITIONS.items():
            with self.subTest(composition=name):
                descriptors = validate_plan(steps, context=ctx)
                self.assertEqual([d.capability.value for d in descriptors], [s["capability"] for s in steps])

    def test_task_plan_projects_cross_app_window_workflow_without_runtime_edits(self):
        # TaskPlan._EFFECTS[ResultKind.WINDOW] already lists move_window, maximize, minimize.
        # Expanding capability_registry unlocks TaskPlan.project() for all 3/3 window actions.
        goal = "Open Notes, inspect Notes, minimize Notes, open TextEdit, inspect TextEdit, place left"
        nodes = [
            ["app", "Notes", []],
            ["observation", "inspect Notes", [1]],
            ["window", "minimize Notes", [2]],
            ["app", "TextEdit", [3]],
            ["observation", "inspect TextEdit", [4]],
            ["window", "place left", [5]],
        ]
        plan = TaskPlan.parse(goal, encode_plan(nodes, [["destination", "TextEdit"]]))
        lines = [
            "open Notes",
            "inspect Notes",
            "minimize Notes",
            "open TextEdit",
            "inspect TextEdit",
            'move_window TextEdit "left half"',
        ]
        bindings = [
            (idx, f"c{idx}", parse_command(line))
            for idx, line in enumerate(lines, 1)
        ]

        # Predictive lookahead surfaces all 3 window descriptors for ResultKind.WINDOW.
        owner = prep.Preparation()
        plan_after_open = plan.observe(
            1,
            [{"action": "open", "activated": "Notes", "evidence": "Foreground app verified"}],
            "Notes",
            cmd_id="c1",
        )
        ticket = owner.begin(plan_after_open, 2, scope=1, provider=1)
        self.assertIsNotNone(ticket)
        owner.prepare(ticket)
        hints = owner.take(ticket, plan_after_open, scope=1, provider=1)
        self.assertEqual(
            hints,
            (prep.Hint(3, (describe("move_window"), describe("maximize"), describe("minimize"))),),
        )

        # Full 6-step cross-app projection validates through capability_registry.
        projected = plan.project(bindings)
        self.assertIsNotNone(projected)
        self.assertEqual(len(projected), 6)
        self.assertEqual(
            [s.capability for s in projected],
            ["open", "inspect", "minimize", "open", "inspect", "move_window"],
        )
        # Prediction never mutates TaskPlan.results.
        self.assertEqual(plan.results, ())

        # Unreferenced move_window undo fails closed in TaskPlan.project().
        bad_undo = bindings[:5] + [(6, "c6", parse_command("move_window TextEdit undo"))]
        self.assertIsNone(plan.project(bad_undo))

        # All 14 registered capabilities now route cleanly through TaskPlan._EFFECTS
        # (including display_focus, everyday, and cross_drag aligned with W13.5/W13.6).
        routed = set().union(*_EFFECTS.values()) - {"ax_read"}
        registered = {d.capability.value for d in discover()}
        self.assertEqual(len(registered & routed), len(registered))
        self.assertTrue(_EFFECTS[ResultKind.WINDOW].issubset(registered))


class IncompatibleAppControlsTests(unittest.TestCase):
    def test_incompatible_active_app_rejected_for_window_everyday_and_cross_drag(self):
        cases = [
            # move_window target differs from active app
            (
                [
                    step("a", "open", target="TextEdit"),
                    step("b", "inspect", "a", app="TextEdit"),
                    step("c", "move_window", "b", app="Finder", position="left half"),
                ],
                CompositionContext(),
                "active app",
            ),
            # minimize target differs from active app
            (
                [
                    step("a", "open", target="Notes"),
                    step("b", "inspect", "a", app="Notes"),
                    step("c", "minimize", "b", target="Safari"),
                ],
                CompositionContext(),
                "active app",
            ),
            # Notes everyday op while Finder active
            (
                [
                    step("a", "open", target="Finder"),
                    step("b", "inspect", "a", app="Finder"),
                    step("c", "everyday", "b", operation="new_note"),
                ],
                TEXT_SHARING_CTX,
                "requires Notes",
            ),
            # Finder everyday op while Notes active
            (
                [
                    step("a", "open", target="Notes"),
                    step("b", "inspect", "a", app="Notes"),
                    step("c", "everyday", "b", operation="new_folder", new_name="Work"),
                ],
                TEXT_SHARING_CTX,
                "requires Finder",
            ),
            # TextEdit everyday op while Notes active
            (
                [
                    step("a", "open", target="Notes"),
                    step("b", "inspect", "a", app="Notes"),
                    step("c", "everyday", "b", operation="italic"),
                ],
                TEXT_SHARING_CTX,
                "requires TextEdit",
            ),
            # cross_drag source app differs from active app
            (
                [
                    step("a", "open", target="TextEdit"),
                    step("b", "inspect", "a", app="TextEdit"),
                    step(
                        "c", "cross_drag", "b",
                        x=10, y=20, dx=300, dy=400,
                        app="Finder", dest_app="Preview", expect="chart.png",
                    ),
                ],
                CompositionContext(),
                "active app",
            ),
            # new_document after display_focus switches to Finder
            (
                [
                    step("a", "display_focus", display="secondary", app="Finder"),
                    step("b", "new_document", "a"),
                ],
                CompositionContext(),
                "TextEdit",
            ),
        ]
        for steps, ctx, pattern in cases:
            with self.subTest(pattern=pattern, last=steps[-1]["capability"]):
                with self.assertRaisesRegex(InvalidPlan, pattern):
                    validate_plan(steps, context=ctx)

    def test_unallowlisted_apps_including_dashboard_and_numbers_always_refused(self):
        disallowed = ("Dashboard", "Numbers", "Keynote", "Pages", "Terminal", "Reminders", "com.apple.TextEdit")
        known_lower = {name.lower() for name in APP_NAMES.values()}
        for app_name in disallowed:
            self.assertNotIn(app_name.lower(), known_lower)
            with self.subTest(app=app_name):
                for cap, params in (
                    ("open", {"target": app_name}),
                    ("inspect", {"app": app_name}),
                    ("move_window", {"app": app_name, "position": "left half"}),
                    ("minimize", {"target": app_name}),
                    ("display_focus", {"display": "primary", "app": app_name}),
                    (
                        "cross_drag",
                        {"x": 10, "y": 20, "dx": 50, "dy": 60, "app": app_name, "dest_app": "Preview", "expect": "a.png"},
                    ),
                    (
                        "cross_drag",
                        {"x": 10, "y": 20, "dx": 50, "dy": 60, "app": "Finder", "dest_app": app_name, "expect": "a.png"},
                    ),
                ):
                    with self.assertRaises(InvalidPlan):
                        validate_parameters(cap, params)
                self.assertEqual(discover(app=app_name), ())
                with self.assertRaises(InvalidPlan):
                    CompositionContext(initial_app=app_name)


class InvalidParameterControlsTests(unittest.TestCase):
    def test_undo_requires_unpadded_keyword_but_placements_allow_spaces(self):
        prefix = [
            step("a", "open", target="TextEdit"),
            step("b", "inspect", "a", app="TextEdit"),
            step("c", "move_window", "b", app="TextEdit", position=" Left  Half "),
            step("d", "inspect", "c", app="TextEdit"),
        ]
        undo = step("e", "move_window", "d", app="TextEdit", position="UnDo", value="c")
        self.assertEqual(len(validate_plan([*prefix, undo])), 5)
        for position in (" undo ", " Undo", "UNDO "):
            params = {"app": "TextEdit", "position": position, "value": "c"}
            with self.subTest(position=position), self.assertRaises(InvalidPlan):
                validate_parameters("move_window", params)
            with self.subTest(position=position), self.assertRaises(InvalidPlan):
                validate_plan([*prefix, step("e", "move_window", "d", **params)])

    def test_move_window_parameter_and_undo_origin_controls(self):
        for bad_params in (
            {"app": "TextEdit", "position": "top third"},
            {"app": "TextEdit", "position": "left\nhalf"},
            {"app": "TextEdit", "position": ""},
            {"app": "TextEdit", "position": "left half", "value": "s1"},
            {"app": "TextEdit", "position": "undo"},
            {"app": "TextEdit", "position": "undo", "value": ""},
            {"app": "TextEdit", "position": "undo", "value": "bad id!"},
            {"app": "TextEdit", "position": "left half", "approved": True},
        ):
            with self.subTest(bad_params=bad_params):
                with self.assertRaises(InvalidPlan):
                    validate_parameters("move_window", bad_params)

        # Undo referencing non-placement (inspect or minimize) fails.
        for bad_undo_plan in (
            [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "move_window", "b", app="TextEdit", position="undo", value="b"),
            ],
            [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "minimize", "b", target="TextEdit"),
                step("d", "inspect", "c", app="TextEdit"),
                step("e", "move_window", "d", app="TextEdit", position="undo", value="c"),
            ],
            # Double-undo of the same move fails (one-use inverse).
            [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "move_window", "b", app="TextEdit", position="left half"),
                step("d", "inspect", "c", app="TextEdit"),
                step("e", "move_window", "d", app="TextEdit", position="undo", value="c"),
                step("f", "inspect", "e", app="TextEdit"),
                step("g", "move_window", "f", app="TextEdit", position="undo", value="c"),
            ],
            # Undo across app switch (open or display_focus) fails.
            [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "move_window", "b", app="TextEdit", position="left half"),
                step("d", "open", "c", target="Finder"),
                step("e", "open", "d", target="TextEdit"),
                step("f", "inspect", "e", app="TextEdit"),
                step("g", "move_window", "f", app="TextEdit", position="undo", value="c"),
            ],
            [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "move_window", "b", app="TextEdit", position="left half"),
                step("d", "display_focus", "c", display="secondary", app="TextEdit"),
                step("e", "move_window", "d", app="TextEdit", position="undo", value="c"),
            ],
        ):
            with self.subTest(last=bad_undo_plan[-1]):
                with self.assertRaisesRegex(InvalidPlan, "undo"):
                    validate_plan(bad_undo_plan)

    def test_cross_drag_everyday_and_display_focus_parameter_controls(self):
        valid_drag = {
            "x": 10, "y": 20, "dx": 300, "dy": 400,
            "app": "Finder", "dest_app": "Preview", "expect": "chart.png",
        }
        validate_parameters("cross_drag", valid_drag)
        for mutation in (
            {"dx": 10, "dy": 20},  # identical start and end
            {"x": True},  # bool coercion
            {"expect": ""},
            {"expect": " chart.png "},
            {"expect": "x" * 97},
            {"expect": "Verify you are human"},
            {"expect": "reCAPTCHA challenge"},
            {"expect": "api_key"},
            {"expect": "password"},
            {"expect": "OTP 123456"},
            {"modifiers": ""},
            {"modifiers": "cmd+cmd"},
            {"modifiers": "bogus"},
            {"display": " "},
            {"display": "a" * 65},
            {"dest_display": "a\nb"},
            {"approved": True},
        ):
            with self.subTest(cross_drag_bad=mutation):
                with self.assertRaises(InvalidPlan):
                    validate_parameters("cross_drag", valid_drag | mutation)

        for bad_everyday in (
            {},
            {"operation": "delete", "item": "x"},
            {"operation": "new_note", "item": "unexpected"},
            {"operation": "append"},
            {"operation": "append", "payload": ""},
            {"operation": "append", "payload": " trimmed "},
            {"operation": "append", "payload": "a" * 1025},
            {"operation": "rename", "item": "old", "new_name": "a" * 256},
            {"operation": "replace_selection", "item": "old", "payload": "a\nb"},
            {"operation": "new_note", "review": "required"},
        ):
            with self.subTest(everyday_bad=bad_everyday):
                with self.assertRaises(InvalidPlan):
                    validate_parameters("everyday", bad_everyday)

        for bad_focus in (
            {"display": "", "app": "TextEdit"},
            {"display": "   ", "app": "TextEdit"},
            {"display": "a" * 65, "app": "TextEdit"},
            {"display": "primary\n", "app": "TextEdit"},
            {"display": 1, "app": "TextEdit"},
            {"display": "primary", "app": "Numbers"},
        ):
            with self.subTest(display_focus_bad=bad_focus):
                with self.assertRaises(InvalidPlan):
                    validate_parameters("display_focus", bad_focus)


class MissingEvidenceAndStalenessControlsTests(unittest.TestCase):
    def test_missing_window_focus_or_text_sharing_evidence_fails_closed(self):
        # Missing observed_window before move_window, minimize, cross_drag, everyday
        for steps, ctx, expected_fact in (
            (
                [step("a", "open", target="TextEdit"), step("b", "move_window", "a", app="TextEdit", position="left")],
                CompositionContext(),
                "observed_window",
            ),
            (
                [step("a", "open", target="Notes"), step("b", "minimize", "a", target="Notes")],
                CompositionContext(),
                "observed_window",
            ),
            (
                [
                    step("a", "open", target="Finder"),
                    step("b", "cross_drag", "a", x=10, y=20, dx=80, dy=90, app="Finder", dest_app="Preview", expect="a.png"),
                ],
                CompositionContext(),
                "observed_window",
            ),
            # Missing text_sharing for everyday even when observed_window exists
            (
                [
                    step("a", "open", target="Notes"),
                    step("b", "inspect", "a", app="Notes"),
                    step("c", "everyday", "b", operation="new_note"),
                ],
                CompositionContext(),
                "text_sharing",
            ),
            # Missing focused_field after display_focus (produces ACTIVE+WINDOW only, never FOCUSED)
            (
                [
                    step("a", "display_focus", display="secondary", app="TextEdit"),
                    step("b", "type", "a", text="Hello"),
                ],
                CompositionContext(),
                "focused_field",
            ),
        ):
            with self.subTest(expected_fact=expected_fact):
                with self.assertRaisesRegex(InvalidPlan, expected_fact):
                    validate_plan(steps, context=ctx)

    def test_mutations_invalidate_produced_and_ambient_window_evidence(self):
        # Produced observed_window is invalidated by move_window, maximize, minimize, cross_drag, everyday.
        stale_plans = [
            (
                [
                    step("a", "open", target="TextEdit"),
                    step("b", "inspect", "a", app="TextEdit"),
                    step("c", "move_window", "b", app="TextEdit", position="left half"),
                    step("d", "focus", "c", element_ref=1),
                ],
                CompositionContext(),
            ),
            (
                [
                    step("a", "open", target="Finder"),
                    step("b", "inspect", "a", app="Finder"),
                    step("c", "move_window", "b", app="Finder", position="left half"),
                    step("d", "cross_drag", "c", x=10, y=20, dx=300, dy=400, app="Finder", dest_app="Preview", expect="a.png"),
                ],
                CompositionContext(),
            ),
            (
                [
                    step("a", "open", target="Notes"),
                    step("b", "inspect", "a", app="Notes"),
                    step("c", "minimize", "b", target="Notes"),
                    step("d", "verify", "c", expect="Notes"),
                ],
                CompositionContext(),
            ),
            (
                [
                    step("a", "open", target="Notes"),
                    step("b", "inspect", "a", app="Notes"),
                    step("c", "everyday", "b", operation="new_note"),
                    step("d", "everyday", "c", operation="append", payload="Hi"),
                ],
                TEXT_SHARING_CTX,
            ),
            # Ambient initial_facts={Fact.WINDOW} is also invalidated after one mutation.
            (
                [
                    step("a", "everyday", operation="new_note"),
                    step("b", "everyday", "a", operation="append", payload="Hi"),
                ],
                CompositionContext(
                    initial_app="Notes",
                    initial_facts=frozenset({Fact.WINDOW, Fact.TEXT_SHARING}),
                ),
            ),
            # Missing dependency link on a read-only inspect producer fails closed.
            (
                [
                    step("a", "open", target="TextEdit"),
                    step("b", "inspect", "a", app="TextEdit"),
                    step("c", "move_window", "a", app="TextEdit", position="left"),
                ],
                CompositionContext(),
            ),
        ]
        for steps, ctx in stale_plans:
            with self.subTest(last=steps[-1]):
                with self.assertRaisesRegex(InvalidPlan, "observed_window"):
                    validate_plan(steps, context=ctx)

        # App-scoped ambient facts without initial_app fail closed.
        for bad_fact in (Fact.ACTIVE, Fact.WINDOW, Fact.FOCUSED):
            with self.assertRaises(InvalidPlan):
                CompositionContext(initial_facts=frozenset({bad_fact}))

    def test_non_proof_evidence_cannot_advance_task_plan_window_steps(self):
        plan = TaskPlan.parse(
            "Open TextEdit, place left",
            encode_plan([["app", "TextEdit", []], ["window", "place left", [1]]]),
        )
        plan = plan.observe(
            1,
            [{"action": "open", "activated": "TextEdit", "evidence": "Foreground app verified"}],
            "TextEdit",
            cmd_id="c1",
        )
        for bad_receipt in (
            {"action": "move_window", "evidence": "changed screenshot", "evidence_source": "screenshot"},
            {"action": "move_window", "evidence": "model says done", "evidence_source": "model_claim"},
            {"action": "move_window", "evidence": "", "evidence_source": "ax_readback"},
        ):
            self.assertIs(plan.observe(2, [{}, bad_receipt], "place left", cmd_id="c2"), plan)


class PermissionAndModeControlsTests(unittest.TestCase):
    def test_execution_mode_and_general_actions_gating_match_swift(self):
        # guide and dry_run reject execution steps.
        for mode in (ExecutionMode.GUIDE, ExecutionMode.DRY_RUN):
            self.assertEqual(discover(mode=mode), ())
            with self.assertRaisesRegex(InvalidPlan, "mode"):
                validate_plan(
                    [step("a", "open", target="TextEdit")],
                    context=CompositionContext(mode=mode, general_actions=False),
                )

        # Background + general_actions=True refuses ALL capabilities (Swift DesktopActionExecutor:2473).
        self.assertEqual(discover(mode=ExecutionMode.BACKGROUND, general_actions=True), ())
        with self.assertRaisesRegex(InvalidPlan, "drive mode"):
            validate_plan(
                [step("a", "inspect", app="TextEdit")],
                context=CompositionContext(
                    mode=ExecutionMode.BACKGROUND,
                    general_actions=True,
                    initial_app="TextEdit",
                ),
            )

        # Background + general_actions=False admits window placement/minimize/inspect/verify,
        # refuses open/new_document/cross_drag/everyday/display_focus.
        bg_ctx = CompositionContext(
            mode=ExecutionMode.BACKGROUND,
            general_actions=False,
            initial_app="TextEdit",
            initial_facts=frozenset({Fact.WINDOW}),
        )
        self.assertEqual(
            len(validate_plan([step("a", "move_window", app="TextEdit", position="left half")], context=bg_ctx)),
            1,
        )
        self.assertEqual(
            len(validate_plan([step("a", "minimize", target="TextEdit")], context=bg_ctx)),
            1,
        )
        for disallowed_bg in (
            [step("a", "open", target="Finder")],
            [step("a", "new_document")],
            [step("a", "display_focus", display="primary", app="Finder")],
            [step("a", "cross_drag", x=10, y=20, dx=80, dy=90, app="TextEdit", dest_app="Preview", expect="doc")],
            [step("a", "everyday", operation="italic")],
        ):
            with self.subTest(bg_disallowed=disallowed_bg[0]["capability"]):
                with self.assertRaises(InvalidPlan):
                    validate_plan(disallowed_bg, context=bg_ctx)

        # Drive + general_actions=False refuses general-only ops; reviewed_edit_lease unlocks type/ax_set ONLY.
        edit_plan = [
            step("a", "open", target="TextEdit"),
            step("b", "new_document", "a"),
            step("c", "type", "b", text="Sample"),
        ]
        with self.assertRaisesRegex(InvalidPlan, "general_actions"):
            validate_plan(edit_plan, context=CompositionContext(general_actions=False, reviewed_edit_lease=False))
        self.assertEqual(
            len(validate_plan(edit_plan, context=CompositionContext(general_actions=False, reviewed_edit_lease=True))),
            3,
        )
        lease_ctx = CompositionContext(
            general_actions=False,
            reviewed_edit_lease=True,
            initial_facts=frozenset({Fact.TEXT_SHARING}),
        )
        for general_only in (
            [step("a", "display_focus", display="primary", app="Finder")],
            [
                step("a", "open", target="Notes"),
                step("b", "inspect", "a", app="Notes"),
                step("c", "everyday", "b", operation="new_note"),
            ],
            [
                step("a", "open", target="Finder"),
                step("b", "inspect", "a", app="Finder"),
                step("c", "cross_drag", "b", x=10, y=20, dx=80, dy=90, app="Finder", dest_app="Preview", expect="a.png"),
            ],
        ):
            with self.subTest(general_only=general_only[-1]["capability"]):
                with self.assertRaisesRegex(InvalidPlan, "general_actions"):
                    validate_plan(general_only, context=lease_ctx)

        # Advisory approval_required metadata for everyday & cross_drag.
        self.assertEqual(
            {d.capability.value for d in discover(risk=Risk.APPROVAL)},
            {"everyday", "cross_drag"},
        )
        self.assertEqual(discover(app="Notes", produces=Fact.EVERYDAY_COMPLETED), (describe("everyday"),))
        self.assertEqual(discover(app="Safari", produces=Fact.EVERYDAY_COMPLETED), ())


class RefusalAndZeroAuthorityControlsTests(unittest.TestCase):
    def test_protected_apps_single_clause_mail_and_off_registry_actions_refused(self):
        # Protected apps fail closed everywhere.
        for protected in (
            "com.apple.securityagent", "1Password", "Keychain Access",
            "Passwords", "com.apple.loginwindow", "Bitwarden",
        ):
            with self.subTest(protected=protected):
                with self.assertRaises(InvalidPlan):
                    validate_parameters("open", {"target": protected})
                with self.assertRaises(InvalidPlan):
                    validate_parameters("display_focus", {"display": "primary", "app": protected})
                with self.assertRaises(InvalidPlan):
                    CompositionContext(initial_app=protected)
                self.assertEqual(discover(app=protected), ())

        # Single-clause Mail safety: mail is NEVER admitted into multi-app registry composition,
        # and mail_workflow.matches_scope refuses multi-clause goals combining Mail with Notes.
        with self.assertRaises(InvalidPlan):
            describe("mail")
        with self.assertRaises(InvalidPlan):
            validate_plan([
                step("a", "open", target="Mail"),
                step("b", "inspect", "a", app="Mail"),
                step("c", "mail", "b", operation="search", target="Work", value="Inbox", text="PR"),
                step("d", "open", "c", target="Notes"),
            ])
        self.assertFalse(
            mail.matches_scope(
                ['search for \ufffc0\ufffc in \ufffc1\ufffc of account \ufffc2\ufffc', "open Notes"],
                ["PR", "Inbox", "Work"],
                {"operation": "search", "target": "Work", "value": "Inbox", "text": "PR"},
            )
        )

        # Off-registry capabilities (canvas, procedures, Wave 5 actions, unexpanded controls) remain refused.
        for refused in (
            "mail", "canvas", "ax_press", "click", "menu", "select",
            "procedure.run", "procedure.execute", "document.insert_image",
            *(a.value for a in ProposalAction),
        ):
            with self.subTest(refused=refused):
                with self.assertRaises(InvalidPlan):
                    describe(refused)

    def test_prediction_cannot_inject_authority_or_bypass_schema(self):
        base = step("a", "open", target="TextEdit")
        for extra_key, extra_val in (
            ("approved", True),
            ("verified", True),
            ("permission", "allow"),
            ("risk", "read_only"),
            ("evidence", "Foreground app verified"),
            ("handle", "00000000-0000-0000-0000-000000000001"),
            ("review", "required"),
        ):
            with self.subTest(injected=extra_key):
                with self.assertRaises(InvalidPlan):
                    validate_plan([base | {extra_key: extra_val}])

        # Non-CompositionContext objects cannot smuggle flags into validate_plan.
        with self.assertRaises(InvalidPlan):
            validate_plan([base], context={"mode": "drive", "approved": True})  # type: ignore[arg-type]
        with self.assertRaises(InvalidPlan):
            CompositionContext(mode="drive")  # type: ignore[arg-type]
        with self.assertRaises(InvalidPlan):
            CompositionContext(general_actions=1)  # type: ignore[arg-type]

    def test_swift_wire_descriptor_parity_and_zero_runtime_imports(self):
        # Verify capability_registry.py never imports runtime or procedure modules.
        tree = ast.parse(Path(registry.__file__).read_text(encoding="utf-8"))
        imported: set[str] = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                imported.update(alias.name for alias in node.names)
            elif isinstance(node, ast.ImportFrom) and node.module:
                imported.add(node.module)
        for forbidden in (
            "procedure_proposal", "server", "dispatch",
            "agent_client", "recovery", "mcp_connect", "mcp_server", "safety",
        ):
            self.assertFalse(any(forbidden in mod for mod in imported), f"Forbidden import {forbidden}")

        # Verify every registered Python capability exists in Swift NativeCapabilityRegistry.swift
        # with matching capability name, verification string, and undo_supported contract.
        swift_src = (_REPO_ROOT / "Sources/CanopyBrainClient/NativeCapabilityRegistry.swift").read_text(
            encoding="utf-8"
        )
        for desc in discover():
            cap = desc.capability.value
            pattern = re.compile(
                rf'NativeCapabilityDescriptor\(\s*capability:\s*"{re.escape(cap)}"(.*?)\n\s*\),',
                re.S,
            )
            match = pattern.search(swift_src)
            self.assertIsNotNone(match, f"Missing Swift NativeCapabilityDescriptor for {cap}")
            block = match.group(1)
            self.assertIn(f'verification: "{desc.verification}"', block, f"Verification drift for {cap}")
            swift_undo = "true" if desc.undo_supported else "false"
            self.assertIn(f"undoSupported: {swift_undo}", block, f"undoSupported drift for {cap}")
            # Verify 9-key wire JSON contract.
            wire = desc.to_dict()
            self.assertEqual(
                set(wire.keys()),
                {
                    "capability", "parameters", "requires", "produces",
                    "verification", "risk", "undo_supported", "recovery", "alternatives",
                },
            )
            self.assertIn(desc.capability, CommandKind)


if __name__ == "__main__":
    unittest.main()
