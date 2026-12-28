"""Offline procedure-to-planning integration boundary tests (Sections 4, 5, 7, 9, 10).

Offline synthetic fixtures only: no real apps, live capture, private data,
credentials, recordings, network I/O, new execution authority, automatic
writes, server wiring, or procedure storage.

Real boundary vs. missing bridge on main + #312 (procedure_proposal.py):
  1. REAL PROPOSAL LIFECYCLE (#312, canopy_brain.procedure_proposal):
     - Consented synthetic weekly-report demonstrations -> propose() -> Review ->
       approve() -> begin_validation(week_start=..., chart=...) ->
       Permissions.check(token) -> validate() -> advisory Review only.
     - Stale permissions, permission revisions, consent revocation, edit/delete,
       unapproved reviews, parameter drift/ambiguity, replay, and 30s expiry all
       block with fixed InvalidProposal diagnostics.
  2. REAL PLANNING & CAPABILITY CHECKS WHERE SUPPORTED (merged main APIs):
     - TaskPlan.parse / observe / project, capability_registry.describe /
       discover / validate_parameters / validate_plan, task_preparation.Preparation,
       task_correction.reconcile, task_references.TaskReferences, ActionJournal,
       and BrainSession.run_task (recovery.py) are exercised directly.
     - A synthetic user goal carrying validated weekly-report parameters
       (e.g. week_start "2026-01-19" and chart "line") can be checked through
       TaskPlan + capability_registry ONLY for genuinely supported core actions
       on known launcher apps (e.g. open/inspect/focus/type/verify on Safari or
       TextEdit), and remains strictly advisory.
  3. PRECISE MISSING BRIDGE & UNSUPPORTED NATIVE BOUNDARIES (never faked):
     - NO production bridge exists between procedure_proposal (#312) and
       TaskPlan, capability_registry, task_preparation, task_correction,
       task_references, recovery.py, or server.py.
     - None of the 6 weekly-report procedure_proposal.Action values
       (open_dashboard, select_week, download_csv, open_csv_in_numbers,
       create_chart, export_pdf) exist in capability_registry or CommandKind.
     - Neither "Dashboard" nor "Numbers" is in goal_check.APP_NAMES /
       capability_registry._APPS, and new_document is restricted to TextEdit.
     - No proposal or validated Review confers dispatch, permit issuance,
       journal writes, TaskPlan progress, or completion authority.
"""
from __future__ import annotations

import ast
from dataclasses import replace
from datetime import date, datetime
import json
from pathlib import Path
import pickle
import sys
import tempfile
import unittest
from unittest.mock import patch
from uuid import UUID

_TESTS_DIR = Path(__file__).resolve().parent
_SRC_DIR = _TESTS_DIR.parent / "src"
if str(_SRC_DIR) not in sys.path:
    sys.path.insert(0, str(_SRC_DIR))

from canopy_brain import (
    capability_registry,
    procedure_proposal,
    recovery,
    server,
    task_correction,
    task_plan,
    task_preparation as prep,
    task_references,
)
from canopy_brain.capability_registry import (
    InvalidPlan,
    describe,
    discover,
    validate_parameters,
    validate_plan,
)
from canopy_brain.commands import CommandKind, CommandParseError, parse_command
from canopy_brain.goal_check import APP_NAMES, normalize_app
from canopy_brain.procedure_proposal import (
    Action,
    Chart,
    Consent,
    Evidence,
    Event,
    InvalidProposal,
    Permissions,
    Proposal,
    Review,
    Slot,
    propose,
)
from canopy_brain.realtime.live_contract import LiveScope
from canopy_brain.recovery import _LiveTurn
from canopy_brain.storage.journal import ActionJournal
from canopy_brain.task_correction import (
    Correction,
    Decision,
    Edit,
    Outstanding,
    reconcile,
)
from canopy_brain.task_plan import (
    ConstraintKind,
    ResultKind,
    TaskPlan,
)
from canopy_brain.task_references import ReferenceEvidence, TaskReferences

if __package__:
    from .test_general_act import GeneralActFixture, button, refused, sent, verified
else:
    if str(_TESTS_DIR) not in sys.path:
        sys.path.insert(0, str(_TESTS_DIR))
    from test_general_act import GeneralActFixture, button, refused, sent, verified


# Explicit, machine-readable inventory of missing bridges and unsupported native steps.
PROCEDURE_PLANNING_GAPS: dict[str, str] = {
    "no_proposal_to_task_plan_bridge": (
        "GAP: No production function converts a validated procedure_proposal.Review "
        "plus (week_start, chart) into a TaskPlan, RegistryStep sequence, or Command stream."
    ),
    "unsupported_weekly_report_actions": (
        "GAP: All 6 procedure_proposal.Action values (open_dashboard, select_week, "
        "download_csv, open_csv_in_numbers, create_chart, export_pdf) are absent from "
        "capability_registry and commands.CommandKind."
    ),
    "unsupported_weekly_report_apps": (
        "GAP: Neither 'Dashboard' nor 'Numbers' is in goal_check.APP_NAMES / "
        "capability_registry._APPS, so open/inspect/normalize_app refuse both."
    ),
    "unsupported_csv_chart_pdf_native_ops": (
        "GAP: No native or registry capability covers CSV downloads, Numbers import, "
        "chart creation, or PDF export; new_document is restricted to TextEdit, and "
        "generic UI controls (ax_press, click) remain outside capability_registry."
    ),
    "no_procedure_storage_or_runtime_owner": (
        "GAP: Proposal is strictly ephemeral (__reduce__ raises TypeError) with no "
        "redacted local storage, ActionJournal binding, or server.py/recovery.py owner."
    ),
}

EXPECTED_REGISTERED_CAPABILITIES = frozenset({
    "open", "inspect", "focus", "type", "ax_set",
    "maximize", "scroll", "new_document", "verify",
})

GRANTS = dict(dashboard=True, numbers=True, export=True)
WEEK_1 = date(2026, 1, 5)   # Monday
WEEK_2 = date(2026, 1, 12)  # Monday
TARGET_WEEK = date(2026, 1, 19)  # Monday
REVISED_WEEK = date(2026, 1, 26)  # Monday

SAFARI_SCOPE = LiveScope("com.apple.Safari", 401, "proc-plan-task", "consent-1", 1, "local:fixture")
TEXTEDIT_SCOPE = replace(SAFARI_SCOPE, app_id="com.apple.TextEdit", window_id=402)
HANDLE_1 = UUID(int=101)


def _demo(consent: Consent, week_start: date, chart: Chart) -> tuple[Event, ...]:
    return (
        Event(consent, Action.DASHBOARD),
        Event(consent, Action.WEEK, week_start),
        Event(consent, Action.CSV),
        Event(consent, Action.NUMBERS),
        Event(consent, Action.CHART, chart),
        Event(consent, Action.PDF),
    )


def _encode(steps: list, constraints: list | None = None) -> str:
    return json.dumps([constraints or [], steps], ensure_ascii=False, separators=(",", ":"))


def _imported_modules(path: Path) -> set[str]:
    tree = ast.parse(path.read_text(encoding="utf-8"))
    found: set[str] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                found.add(alias.name)
        elif isinstance(node, ast.ImportFrom):
            prefix = "." * node.level
            mod = node.module or ""
            found.add(f"{prefix}{mod}")
            for alias in node.names:
                found.add(f"{prefix}{mod}:{alias.name}")
    return found


class TestExactBridgeAbsenceAndBoundaryInventory(unittest.TestCase):
    """Pin the real architectural boundary: zero production bridge and zero invented support."""

    def test_no_production_bridge_exists_between_procedure_proposal_and_planning_modules(self):
        # procedure_proposal (#312) has zero internal canopy_brain imports.
        proposal_imports = _imported_modules(Path(procedure_proposal.__file__))
        internal_imports = {
            name for name in proposal_imports
            if name.startswith(".") or "canopy_brain" in name
        }
        self.assertEqual(internal_imports, set())

        # None of the merged planning/runtime modules import procedure_proposal.
        for mod in (
            capability_registry,
            task_plan,
            prep,
            task_correction,
            task_references,
            recovery,
            server,
        ):
            mod_imports = _imported_modules(Path(mod.__file__))
            with self.subTest(module=mod.__name__):
                self.assertFalse(
                    any("procedure_proposal" in item for item in mod_imports),
                    f"Unexpected production bridge from {mod.__name__} to procedure_proposal",
                )

    def test_capability_registry_and_command_grammar_have_no_weekly_report_support(self):
        self.assertEqual({d.capability.value for d in discover()}, EXPECTED_REGISTERED_CAPABILITIES)

        command_kinds = {kind.value for kind in CommandKind}
        for action in Action:
            with self.subTest(action=action.value):
                self.assertNotIn(action.value, EXPECTED_REGISTERED_CAPABILITIES)
                self.assertNotIn(action.value, command_kinds)
                with self.assertRaises(InvalidPlan):
                    describe(action.value)
                with self.assertRaises(InvalidPlan):
                    validate_parameters(action.value, {})
                with self.assertRaises(InvalidPlan):
                    validate_plan([{
                        "cmd_id": "s1",
                        "capability": action.value,
                        "parameters": {},
                        "depends_on": [],
                    }])
                with self.assertRaises(CommandParseError):
                    parse_command(action.value)

        # Unregistered procedure runner names also fail closed.
        for invented in ("procedure.run", "procedure.execute", "weekly_report", "numbers.export_pdf"):
            with self.subTest(invented=invented):
                with self.assertRaises(InvalidPlan):
                    describe(invented)
                with self.assertRaises(CommandParseError):
                    parse_command(invented)

    def test_weekly_report_apps_and_result_kinds_are_refused(self):
        known_apps = {name.casefold() for name in APP_NAMES.values()}
        for app_name in ("Dashboard", "Numbers"):
            with self.subTest(app=app_name):
                self.assertNotIn(app_name.casefold(), known_apps)
                self.assertIsNone(normalize_app(parse_command(f"open {app_name}")))
                self.assertIsNone(normalize_app(parse_command(f"inspect {app_name}")))
                with self.assertRaises(InvalidPlan):
                    validate_parameters("open", {"target": app_name})
                with self.assertRaises(InvalidPlan):
                    validate_parameters("inspect", {"app": app_name})
                with self.assertRaises(InvalidPlan):
                    validate_plan([{
                        "cmd_id": "s1",
                        "capability": "open",
                        "parameters": {"target": app_name},
                        "depends_on": [],
                    }])

        # TaskPlan does not accept procedure or report-artifact ResultKinds.
        valid_result_kinds = {kind.value for kind in ResultKind}
        for bad_kind in (
            "procedure", "csv", "chart", "pdf", "export", *(a.value for a in Action)
        ):
            with self.subTest(result_kind=bad_kind):
                self.assertNotIn(bad_kind, valid_result_kinds)
                with self.assertRaises(ValueError):
                    TaskPlan.parse("Weekly report", _encode([[bad_kind, "Weekly report", []]]))


class TestWeeklyReportProposalReviewAndValidation(unittest.TestCase):
    """Exercise the real #312 synthetic weekly report proposal, review, and validation lifecycle."""

    def setUp(self):
        self.consent = Consent(authorized=True)
        self.demo_bar = _demo(self.consent, WEEK_1, Chart.BAR)
        self.demo_line = _demo(self.consent, WEEK_2, Chart.LINE)
        self.proposal = propose((self.demo_bar, self.demo_line), self.consent)
        self.permissions = Permissions(**GRANTS)

    def test_review_approval_parameter_validation_and_advisory_output(self):
        review = self.proposal.review
        self.assertIsInstance(review, Review)
        self.assertEqual(review.intent, "Weekly report")
        self.assertEqual(review.slots, (Slot("week_start", date), Slot("chart", Chart)))
        self.assertIsNone(review.fixed_chart)
        self.assertEqual(tuple(step.action for step in review.steps), tuple(Action))
        self.assertEqual(
            tuple(step.app for step in review.steps),
            ("Dashboard", "Dashboard", "Dashboard", "Numbers", "Numbers", "Numbers"),
        )
        self.assertTrue(all(step.verification and step.recovery for step in review.steps))
        # No concrete demonstration dates survive into the abstract Review.
        self.assertNotIn("2026", repr(review))

        self.proposal.approve(review)
        token = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        evidence = self.permissions.check(token)
        validated = self.proposal.validate(
            token, evidence, week_start=TARGET_WEEK, chart=Chart.LINE
        )
        self.assertIs(validated, review)

    def test_fixed_chart_preference_requires_matching_param_or_explicit_edit_and_reapproval(self):
        fixed_proposal = propose(
            (self.demo_bar, _demo(self.consent, WEEK_2, Chart.BAR)),
            self.consent,
        )
        initial = fixed_proposal.review
        self.assertEqual(initial.slots, (Slot("week_start", date),))
        self.assertIs(initial.fixed_chart, Chart.BAR)

        fixed_proposal.approve(initial)
        with self.assertRaises(InvalidProposal):
            fixed_proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)

        bar_token = fixed_proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.BAR)
        self.assertIs(
            fixed_proposal.validate(
                bar_token, self.permissions.check(bar_token),
                week_start=TARGET_WEEK, chart=Chart.BAR,
            ),
            initial,
        )

        # Editing the fixed preference creates a new Review and clears approval.
        edited = fixed_proposal.edit(initial, chart=Chart.LINE)
        self.assertIsNot(edited, initial)
        self.assertIs(edited.fixed_chart, Chart.LINE)
        with self.assertRaises(InvalidProposal):
            fixed_proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            fixed_proposal.approve(initial)

        fixed_proposal.approve(edited)
        with self.assertRaises(InvalidProposal):
            fixed_proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.BAR)
        line_token = fixed_proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        self.assertIs(
            fixed_proposal.validate(
                line_token, self.permissions.check(line_token),
                week_start=TARGET_WEEK, chart=Chart.LINE,
            ),
            edited,
        )

    def test_sensitive_events_redacted_and_proposal_cannot_be_serialized_to_storage(self):
        secret_marker = "synthetic-credential-token-do-not-leak"
        bad_event = Event(self.consent, Action.DASHBOARD, value=secret_marker, sensitive=True)
        self.assertNotIn(secret_marker, repr(bad_event))
        with self.assertRaises(InvalidProposal) as err:
            propose(((bad_event, *self.demo_bar[1:]), self.demo_line), self.consent)
        self.assertNotIn(secret_marker, str(err.exception))

        # Proposal is strictly ephemeral (no storage/pickling).
        with self.assertRaises(TypeError):
            pickle.dumps(self.proposal)


class TestStalePermissionsAndChangedProposalBlock(unittest.TestCase):
    """Verify every stale permission, changed proposal, revocation, drift, replay, and expiry blocks."""

    def setUp(self):
        self.consent = Consent(authorized=True)
        self.proposal = propose(
            (_demo(self.consent, WEEK_1, Chart.BAR), _demo(self.consent, WEEK_2, Chart.LINE)),
            self.consent,
        )
        self.permissions = Permissions(**GRANTS)

    def _begin(self, *, week_start: date = TARGET_WEEK, chart: Chart = Chart.LINE):
        self.proposal.approve(self.proposal.review)
        token = self.proposal.begin_validation(week_start=week_start, chart=chart)
        return token, self.permissions.check(token)

    def test_unapproved_proposal_cannot_validate(self):
        with self.assertRaises(InvalidProposal):
            self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        forged_token = object()
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(
                forged_token, self.permissions.check(forged_token),
                week_start=TARGET_WEEK, chart=Chart.LINE,
            )

    def test_stale_permissions_and_denied_grants_block_validation(self):
        # 1. Toggling any grant off and back on invalidates prior Evidence via revision change.
        token, stale_evidence = self._begin()
        self.permissions.update(dashboard=False, numbers=True, export=True)
        self.permissions.update(**GRANTS)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(token, stale_evidence, week_start=TARGET_WEEK, chart=Chart.LINE)

        # 2. Even an all-True update bumps revision and invalidates prior Evidence.
        token2, stale_evidence2 = self._begin()
        self.permissions.update(**GRANTS)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(token2, stale_evidence2, week_start=TARGET_WEEK, chart=Chart.LINE)

        # 3. Any missing or non-boolean permission grant fails closed.
        for key in GRANTS:
            for denied in (False, 1, "true", None):
                with self.subTest(key=key, denied=denied):
                    self.permissions.update(**{**GRANTS, key: denied})
                    tok, ev = self._begin()
                    with self.assertRaises(InvalidProposal):
                        self.proposal.validate(tok, ev, week_start=TARGET_WEEK, chart=Chart.LINE)

        # 4. Evidence bound to a different token or forged non-Permissions source fails closed.
        self.permissions.update(**GRANTS)
        first_token, first_evidence = self._begin()
        second_token = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        # First token was superseded by second begin_validation.
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(
                first_token, first_evidence, week_start=TARGET_WEEK, chart=Chart.LINE
            )
        # Consumed attempt also blocks reusing second_token with fresh evidence.
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(
                second_token, self.permissions.check(second_token),
                week_start=TARGET_WEEK, chart=Chart.LINE,
            )
        tok3 = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(
                tok3, Evidence(tok3, object(), object()),  # type: ignore[arg-type]
                week_start=TARGET_WEEK, chart=Chart.LINE,
            )

    def test_changed_deleted_and_consent_revoked_proposal_blocks(self):
        # 1. Editing the proposal invalidates pending validation even if re-approved with same chart.
        token, evidence = self._begin(chart=Chart.LINE)
        edited = self.proposal.edit(self.proposal.review, chart=Chart.LINE)
        self.proposal.approve(edited)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(token, evidence, week_start=TARGET_WEEK, chart=Chart.LINE)

        # 2. Consent revocation blocks in-flight validation, review, begin_validation, and propose.
        token2, evidence2 = self._begin(chart=Chart.LINE)
        self.consent.revoke()
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(token2, evidence2, week_start=TARGET_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            _ = self.proposal.review
        with self.assertRaises(InvalidProposal):
            self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            propose(
                (_demo(self.consent, WEEK_1, Chart.BAR), _demo(self.consent, WEEK_2, Chart.LINE)),
                self.consent,
            )

        # 3. Deleting a proposal permanently blocks all operations.
        fresh_consent = Consent(authorized=True)
        p2 = propose(
            (_demo(fresh_consent, WEEK_1, Chart.BAR), _demo(fresh_consent, WEEK_2, Chart.LINE)),
            fresh_consent,
        )
        saved = p2.review
        p2.approve(saved)
        tok3 = p2.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        ev3 = self.permissions.check(tok3)
        p2.delete()
        for op in (
            lambda: p2.review,
            lambda: p2.approve(saved),
            lambda: p2.edit(saved, chart=Chart.BAR),
            lambda: p2.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE),
            lambda: p2.validate(tok3, ev3, week_start=TARGET_WEEK, chart=Chart.LINE),
        ):
            with self.assertRaises(InvalidProposal):
                op()

    def test_parameter_drift_ambiguity_replay_and_expiry_block(self):
        self.proposal.approve(self.proposal.review)

        # Ambiguous / non-Monday / datetime / out-of-range parameters fail begin_validation.
        for bad_week in (
            None, "this week", "2026-01-19", datetime(2026, 1, 19),
            date(2026, 1, 20),  # Tuesday
            date(9999, 12, 27),  # Cannot hold Monday..Sunday
        ):
            with self.subTest(bad_week=bad_week), self.assertRaises(InvalidProposal):
                self.proposal.begin_validation(week_start=bad_week, chart=Chart.LINE)  # type: ignore[arg-type]

        for bad_chart in (None, "line", "pie", 1):
            with self.subTest(bad_chart=bad_chart), self.assertRaises(InvalidProposal):
                self.proposal.begin_validation(week_start=TARGET_WEEK, chart=bad_chart)  # type: ignore[arg-type]

        # Parameter substitution at validate() fails AND consumes the pending token.
        token, evidence = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(token, evidence, week_start=REVISED_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(token, evidence, week_start=TARGET_WEEK, chart=Chart.LINE)

        # Successful validation cannot be replayed.
        ok_token, ok_evidence = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
        self.assertIs(
            self.proposal.validate(ok_token, ok_evidence, week_start=TARGET_WEEK, chart=Chart.LINE),
            self.proposal.review,
        )
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(ok_token, ok_evidence, week_start=TARGET_WEEK, chart=Chart.LINE)

        # Expiry (>= 30s) and backward clock delta fail closed.
        for ticks in ([100.0, 130.0], [100.0, 99.0]):
            with self.subTest(ticks=ticks), patch(
                "canopy_brain.procedure_proposal.monotonic", side_effect=ticks
            ):
                tok, ev = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
                with self.assertRaises(InvalidProposal):
                    self.proposal.validate(tok, ev, week_start=TARGET_WEEK, chart=Chart.LINE)


class TestSupportedPlanningChecksAndUnsupportedStepRefusals(unittest.TestCase):
    """Run real TaskPlan, capability_registry, Preparation, reconcile, and TaskReferences checks
    on validated weekly-report parameters, pinning both supported checks and explicit refusals."""

    def setUp(self):
        self.consent = Consent(authorized=True)
        self.proposal = propose(
            (_demo(self.consent, WEEK_1, Chart.BAR), _demo(self.consent, WEEK_2, Chart.LINE)),
            self.consent,
        )
        self.permissions = Permissions(**GRANTS)
        self.proposal.approve(self.proposal.review)
        token = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        self.validated_review = self.proposal.validate(
            token, self.permissions.check(token), week_start=TARGET_WEEK, chart=Chart.LINE
        )

    def test_every_step_in_validated_review_is_explicitly_refused_by_capability_registry(self):
        # None of the 6 validated Review steps has a registered capability or known launcher app.
        self.assertEqual(len(self.validated_review.steps), 6)
        for index, step in enumerate(self.validated_review.steps, 1):
            with self.subTest(step=step.action.value, app=step.app):
                with self.assertRaises(InvalidPlan):
                    describe(step.action.value)
                with self.assertRaises(InvalidPlan):
                    validate_plan([{
                        "cmd_id": f"proc-{index}",
                        "capability": step.action.value,
                        "parameters": {},
                        "depends_on": [],
                    }])
                with self.assertRaises(InvalidPlan):
                    validate_parameters("open", {"target": step.app})

        # Even inside a parsed TaskPlan mentioning Dashboard and Numbers, TaskPlan.project refuses.
        goal = "Open Dashboard for 2026-01-19 then open Numbers for line chart"
        plan = TaskPlan.parse(
            goal,
            _encode(
                [["app", "Dashboard", []], ["app", "Numbers", [1]]],
                [["date", "2026-01-19"], ["preference", "line"]],
            ),
        )
        self.assertIsNone(plan.project([(1, "s1", parse_command("open Dashboard"))]))
        self.assertIsNone(plan.project([
            (1, "s1", parse_command("open Dashboard")),
            (2, "s2", parse_command("open Numbers")),
        ]))

    def test_supported_browser_subset_projects_cleanly_while_unsupported_report_steps_refuse(self):
        # Use ONLY genuinely supported capabilities & launcher app (Safari) with the
        # validated parameters (2026-01-19, line). No invented Dashboard/Numbers support.
        week_text = TARGET_WEEK.isoformat()
        chart_text = Chart.LINE.value
        goal = (
            f"Open Safari, inspect Safari, focus Week, type {week_text}, "
            f"re-inspect Safari, verify {week_text} ({chart_text})"
        )
        plan = TaskPlan.parse(
            goal,
            _encode(
                [
                    ["app", "Safari", []],
                    ["observation", "inspect Safari", [1]],
                    ["control", "Week", [2]],
                    ["text", f"type {week_text}", [3]],
                    ["observation", "re-inspect Safari", [4]],
                    ["observation", f"verify {week_text}", [5]],
                ],
                [
                    ["source", "Safari"],
                    ["date", week_text],
                    ["preference", chart_text],
                ],
            ),
        )
        self.assertEqual(len(plan.steps), 6)

        supported_bindings = [
            (1, "r1", parse_command("open Safari")),
            (2, "r2", parse_command("inspect Safari")),
            (3, "r3", parse_command("focus #1")),
            (4, "r4", parse_command(f'type "{week_text}"')),
            (5, "r5", parse_command("inspect Safari")),
            (6, "r6", parse_command(f'verify "{week_text}"')),
        ]
        projected = plan.project(supported_bindings)
        self.assertIsNotNone(projected)
        assert projected is not None
        descriptors = validate_plan([step.as_step() for step in projected])
        self.assertEqual(
            [d.capability for d in descriptors],
            [
                CommandKind.OPEN,
                CommandKind.INSPECT,
                CommandKind.FOCUS,
                CommandKind.TYPE,
                CommandKind.INSPECT,
                CommandKind.VERIFY,
            ],
        )
        # Projection is strictly advisory: zero receipts, zero TaskPlan progress.
        self.assertTrue(all(step.receipt is None for step in projected))
        self.assertEqual(plan.results, ())
        self.assertEqual(plan.ready, (1,))
        self.assertEqual(plan.sent, ())

        # Skipping fresh inspect after type refuses because observed_window is stale.
        stale_verify_plan = TaskPlan.parse(
            f"Open Safari, inspect Safari, focus Week, type {week_text}, verify {week_text}",
            _encode(
                [
                    ["app", "Safari", []],
                    ["observation", "inspect Safari", [1]],
                    ["control", "Week", [2]],
                    ["text", f"type {week_text}", [3]],
                    ["observation", f"verify {week_text}", [4]],
                ],
                [["date", week_text]],
            ),
        )
        self.assertIsNone(stale_verify_plan.project([
            (1, "r1", parse_command("open Safari")),
            (2, "r2", parse_command("inspect Safari")),
            (3, "r3", parse_command("focus #1")),
            (4, "r4", parse_command(f'type "{week_text}"')),
            (5, "r5", parse_command(f'verify "{week_text}"')),
        ]))

        # Appending an unsupported app ("open Numbers") after a valid Safari prefix refuses!
        numbers_plan = TaskPlan.parse(
            f"Open Safari, inspect Safari, focus Week, type {week_text}, open Numbers for {chart_text}",
            _encode(
                [
                    ["app", "Safari", []],
                    ["observation", "inspect Safari", [1]],
                    ["control", "Week", [2]],
                    ["text", f"type {week_text}", [3]],
                    ["app", "Numbers", [4]],
                ],
                [["source", "Safari"], ["date", week_text], ["preference", chart_text]],
            ),
        )
        valid_prefix = [
            (1, "n1", parse_command("open Safari")),
            (2, "n2", parse_command("inspect Safari")),
            (3, "n3", parse_command("focus #1")),
            (4, "n4", parse_command(f'type "{week_text}"')),
        ]
        self.assertIsNotNone(numbers_plan.project(valid_prefix))
        self.assertIsNone(numbers_plan.project([
            *valid_prefix,
            (5, "n5", parse_command("open Numbers")),
        ]))

        # Off-registry UI actions (ax_press / click for "Download CSV") also refuse projection.
        csv_goal = f"Open Safari, inspect Safari, click Download CSV for {week_text}"
        csv_plan = TaskPlan.parse(
            csv_goal,
            _encode(
                [
                    ["app", "Safari", []],
                    ["observation", "inspect Safari", [1]],
                    ["control", "Download CSV", [2]],
                ],
                [["date", week_text]],
            ),
        )
        for off_registry_cmd in ("ax_press #4", "click 120 240"):
            with self.subTest(command=off_registry_cmd):
                self.assertIsNone(csv_plan.project([
                    (1, "c1", parse_command("open Safari")),
                    (2, "c2", parse_command("inspect Safari")),
                    (3, "c3", parse_command(off_registry_cmd)),
                ]))

        # new_document is TextEdit-only; Safari/Notes cannot fabricate a Numbers spreadsheet.
        doc_goal = f"Open Safari, new document for {week_text}"
        doc_plan = TaskPlan.parse(
            doc_goal,
            _encode([["app", "Safari", []], ["document", "new document", [1]]], [["date", week_text]]),
        )
        self.assertIsNone(doc_plan.project([
            (1, "d1", parse_command("open Safari")),
            (2, "d2", parse_command("new_document")),
        ]))
        with self.assertRaisesRegex(InvalidPlan, "TextEdit"):
            validate_plan([
                {"cmd_id": "d1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                {"cmd_id": "d2", "capability": "new_document", "parameters": {}, "depends_on": ["d1"]},
            ])

    def test_preparation_yields_only_registered_hints_and_invalidates_on_change(self):
        week_text = TARGET_WEEK.isoformat()
        goal = f"Open Safari, inspect Safari, focus Week, type {week_text}"
        plan = TaskPlan.parse(
            goal,
            _encode(
                [
                    ["app", "Safari", []],
                    ["observation", "inspect Safari", [1]],
                    ["control", "Week", [2]],
                    ["text", f"type {week_text}", [3]],
                ],
                [["date", week_text]],
            ),
        )
        owner = prep.Preparation()
        ticket = owner.begin(plan, 1, scope=1, provider=1)
        self.assertIsNotNone(ticket)
        assert ticket is not None
        owner.prepare(ticket)
        hints = owner.take(ticket, plan, scope=1, provider=1)
        self.assertEqual(hints, (prep.Hint(2, (describe("inspect"), describe("verify"))),))
        # Returned candidates are strictly registered capabilities (never weekly-report actions).
        for hint in hints:
            for candidate in hint.candidates:
                self.assertIn(candidate.capability.value, EXPECTED_REGISTERED_CAPABILITIES)
                self.assertNotIn(candidate.capability.value, {a.value for a in Action})

        # Any plan edit or interruption invalidates lookahead hints.
        ticket2 = owner.begin(plan, 1, scope=1, provider=1)
        assert ticket2 is not None
        owner.prepare(ticket2)
        owner.invalidate(prep.Change.EDIT)
        self.assertEqual(owner.take(ticket2, plan, scope=1, provider=1), ())

    def test_task_correction_on_report_params_never_auto_validates_proposal(self):
        # Section 5 + Section 9 boundary: amending a TaskPlan's week_start or chart constraint
        # requires recheck on the plan AND cannot bypass fresh Proposal validation.
        goal = f"Open Safari, type {TARGET_WEEK.isoformat()} and select {Chart.LINE.value}"
        plan = TaskPlan.parse(
            goal,
            _encode(
                [
                    ["app", "Safari", []],
                    ["text", f"type {TARGET_WEEK.isoformat()}", [1]],
                    ["control", f"select {Chart.LINE.value}", [2]],
                ],
                [["date", TARGET_WEEK.isoformat()], ["preference", Chart.LINE.value]],
            ),
        )
        # 1. Before execution, amending the week constraint yields RECHECK + revised TaskPlan.
        advice = reconcile(
            "proc-plan-task",
            plan,
            Correction(
                "proc-plan-task",
                1,
                f"Use {REVISED_WEEK.isoformat()} instead",
                (Edit(ConstraintKind.DATE, TARGET_WEEK.isoformat(), REVISED_WEEK.isoformat()),),
            ),
            outstanding=(),
            receipt_count=0,
        )
        self.assertEqual(advice.decision, Decision.RECHECK)
        self.assertTrue(advice.invalidate_approvals)
        self.assertEqual(advice.affected, (2, 3))
        self.assertIsNotNone(advice.proposal)
        assert advice.proposal is not None
        self.assertEqual(advice.proposal.plan_revision, 2)
        self.assertIn((ConstraintKind.DATE, REVISED_WEEK.isoformat()), advice.proposal.constraints)

        # Crucial boundary: TaskPlan amendment does NOT validate the Proposal for REVISED_WEEK.
        old_token = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        old_evidence = self.permissions.check(old_token)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(
                old_token, old_evidence, week_start=REVISED_WEEK, chart=Chart.LINE
            )

        # 2. If step 2 is already sent or outstanding, reconcile freezes with RECONCILE.
        sent_plan = plan.observe(
            1, [{"action": "open", "evidence": "Foreground app verified", "activated": "Safari"}]
        ).mark_sent(2)
        frozen = reconcile(
            "proc-plan-task",
            sent_plan,
            Correction(
                "proc-plan-task",
                1,
                f"Use {Chart.BAR.value} instead",
                (Edit(ConstraintKind.PREFERENCE, Chart.LINE.value, Chart.BAR.value),),
            ),
            outstanding=(Outstanding("cmd-2", 2, 1),),
            receipt_count=1,
        )
        self.assertEqual(frozen.decision, Decision.RECONCILE)
        self.assertIsNone(frozen.proposal)
        self.assertTrue(frozen.invalidate_approvals)

    def test_task_references_rejects_unverified_proposal_or_speculative_projection(self):
        # Section 4 + Section 9 boundary: validated Review or speculative RegistryStep
        # cannot enter TaskReferences; only a verified TaskPlan Result can.
        goal = f"Open Safari, inspect Safari for {TARGET_WEEK.isoformat()}"
        plan = TaskPlan.parse(
            goal,
            _encode([["app", "Safari", []], ["observation", "inspect Safari", [1]]], [["date", TARGET_WEEK.isoformat()]]),
        )
        projected = plan.project([(1, "spec-1", parse_command("open Safari"))])
        self.assertIsNotNone(projected)
        assert projected is not None
        self.assertIsNone(projected[0].receipt)

        revalidate_calls: list[tuple[str, UUID, LiveScope, LiveScope]] = []

        def fake_revalidate(cmd_id: str, handle: UUID, src: LiveScope, cur: LiveScope) -> ReferenceEvidence:
            revalidate_calls.append((cmd_id, handle, src, cur))
            return ReferenceEvidence((handle,), True, True)

        current_plan = plan
        refs = TaskReferences(
            SAFARI_SCOPE,
            1,
            current_plan=lambda tid: current_plan if tid == SAFARI_SCOPE.task_id else None,
            revalidate=fake_revalidate,
            clock=lambda: 0.0,
        )
        # Speculative projected cmd_id has no verified Result -> refused before revalidate.
        self.assertFalse(refs.remember("spec-1", HANDLE_1, scope=SAFARI_SCOPE, plan_revision=1))
        self.assertEqual(revalidate_calls, [])

        # Even after a real verified Result is observed, cross-app resolve requires fresh revalidate.
        receipts = [{"action": "open", "evidence": "Foreground app verified", "activated": "Safari"}]
        current_plan = plan.observe(1, receipts, "Safari", cmd_id="ver-1")
        self.assertTrue(refs.remember("ver-1", HANDLE_1, scope=SAFARI_SCOPE, plan_revision=1))
        self.assertEqual(len(revalidate_calls), 1)
        self.assertEqual(refs.resolve("ver-1", scope=TEXTEDIT_SCOPE, plan_revision=1), HANDLE_1)
        self.assertEqual(len(revalidate_calls), 2)
        self.assertEqual(revalidate_calls[-1][2], SAFARI_SCOPE)
        self.assertEqual(revalidate_calls[-1][3], TEXTEDIT_SCOPE)


class TestProposalConfersNoDispatchOrExecutionAuthority(GeneralActFixture):
    """Verify against real ActionJournal and BrainSession.run_task that no proposal confers dispatch."""

    def _validated_weekly_proposal(self) -> tuple[Consent, Proposal, Permissions, Review]:
        consent = Consent(authorized=True)
        proposal = propose(
            (_demo(consent, WEEK_1, Chart.BAR), _demo(consent, WEEK_2, Chart.LINE)),
            consent,
        )
        permissions = Permissions(**GRANTS)
        proposal.approve(proposal.review)
        token = proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        review = proposal.validate(
            token, permissions.check(token), week_start=TARGET_WEEK, chart=Chart.LINE
        )
        return consent, proposal, permissions, review

    def test_proposal_validation_has_no_dispatch_api_and_writes_zero_journal_rows(self):
        with tempfile.TemporaryDirectory(prefix="canopy-proc-plan-") as tmp:
            journal = ActionJournal(Path(tmp) / "journal.db")
            try:
                _, proposal, _, review = self._validated_weekly_proposal()
                self.assertIsInstance(review, Review)
                # Neither Proposal nor Review exposes any dispatch/execute/command/permit/storage surface.
                forbidden_attrs = (
                    "dispatch", "execute", "run", "send", "commands", "to_commands",
                    "to_task_plan", "permit", "permits", "save", "store", "write",
                )
                for obj in (proposal, review):
                    for attr in forbidden_attrs:
                        self.assertFalse(hasattr(obj, attr), f"{type(obj).__name__} must not expose {attr}")
                self.assertEqual(journal.unresolved_count(), 0)
                self.assertEqual(journal.unresolved(), [])
            finally:
                journal.close()

    async def test_validated_proposal_cannot_bypass_refusal_or_dispatch_unsupported_actions(self):
        # Validate a weekly report proposal first — it MUST confer zero authority in BrainSession.
        _, _, _, review = self._validated_weekly_proposal()
        self.assertEqual(review.intent, "Weekly report")

        # 1. Planner emitting raw weekly-report Action names is refused with zero dispatch.
        for action in Action:
            with self.subTest(raw_action=action.value):
                turn = _LiveTurn(self.s, 0, "Prepare weekly report for 2026-01-19")
                with self.assertRaises(CommandParseError):
                    turn.parse(action.value)
        self.assertEqual(self.commands, [])
        self.assertEqual(self.permits, [])

        # 2. In a real BrainSession.run_task loop with validated parameters, a supported
        #    "open Safari" runs ONLY via normal permit + verification, while a non-retryable
        #    user refusal on step 2 (ax_press #2) immediately fails closed without bypassing
        #    approval or dispatching further steps.
        week_text = TARGET_WEEK.isoformat()
        goal = f"Open Safari then press Download CSV for {week_text}"
        payload = _encode(
            [["app", "Safari", []], ["control", "Download CSV", [1]]],
            [["source", "Safari"], ["date", week_text]],
        )
        task = await self.run_goal(
            [
                f"plan 1 {payload} :: open Safari",
                "node 2 :: ax_press #2",
                'say "Should never run after non-retryable user refusal"',
            ],
            [
                (
                    verified("Foreground app verified"),
                    [button(2, "Download CSV")],
                    "com.apple.Safari",
                    81,
                ),
                (
                    refused("You did not approve this step.", retryable=False),
                    [button(2, "Download CSV")],
                    "com.apple.Safari",
                    81,
                ),
            ],
            goal,
        )
        self.assertEqual(task["status"], "failed", task)
        self.assertEqual(task["commands_blocked"], 1)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "ax_press"])
        self.assertEqual(len(self.permits), 2)
        self.assertEqual(len(self.prompts), 2)
        self.assertEqual(self.prompts[1]["task_plan"]["registry_actions"], [[1, "open"]])

        # 3. On a retryable pre-dispatch refusal, BrainSession surfaces replan="not_sent",
        #    drops registry_actions, and hands off without completing.
        self.setUp()
        retry_task = await self.run_goal(
            [
                f"plan 1 {payload} :: open Safari",
                "node 2 :: ax_press #2",
                'say "Need fresh control check for Download CSV"',
            ],
            [
                (
                    verified("Foreground app verified"),
                    [button(2, "Download CSV")],
                    "com.apple.Safari",
                    81,
                ),
                (
                    refused("Moved", retryable=True),
                    [button(3, "Download CSV")],
                    "com.apple.Safari",
                    81,
                ),
            ],
            goal,
        )
        self.assertEqual(retry_task["status"], "handoff", retry_task)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "ax_press"])
        self.assertEqual(self.prompts[1]["task_plan"]["registry_actions"], [[1, "open"]])
        self.assertEqual(self.prompts[2]["task_plan"]["replan"], "not_sent")
        self.assertEqual(self.prompts[2]["task_plan"]["effects"], [[1, "app", 1]])
        self.assertEqual(self.prompts[2]["task_plan"]["ready"], [2])
        self.assertEqual(self.prompts[2]["task_plan"]["sent"], [])
        self.assertEqual(self.prompts[2]["task_plan"]["registry_actions"], [[1, "open"]])

    async def test_unverified_step_freezes_plan_even_after_validated_weekly_report_proposal(self):
        self._validated_weekly_proposal()
        week_text = TARGET_WEEK.isoformat()
        goal = f"Open Safari then press Select Week then inspect Safari for {week_text}"
        payload = _encode(
            [
                ["app", "Safari", []],
                ["control", "Select Week", [1]],
                ["observation", "inspect Safari", [2]],
            ],
            [["source", "Safari"], ["date", week_text]],
        )
        task = await self.run_goal(
            [
                f"plan 1 {payload} :: open Safari",
                "node 2 :: ax_press #5",
                'done "Checked"',
            ],
            [
                (
                    verified("Foreground app verified"),
                    [button(5, "Select Week")],
                    "com.apple.Safari",
                    82,
                ),
                (
                    sent(),
                    [button(5, "Select Week")],
                    "com.apple.Safari",
                    82,
                ),
            ],
            goal,
        )
        self.assertEqual(task["status"], "dispatched", task)
        self.assertEqual(self.prompts[1]["task_plan"]["registry_actions"], [[1, "open"]])
        self.assertEqual(self.prompts[2]["task_plan"]["sent"], [2])
        self.assertEqual(self.prompts[2]["task_plan"]["ready"], [])
        self.assertNotIn("registry_actions", self.prompts[2]["task_plan"])


if __name__ == "__main__":
    unittest.main()
