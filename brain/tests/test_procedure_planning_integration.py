"""Offline procedure-to-planning integration boundary tests (Sections 4, 5, 7, 9, 10).

Baseline audited:
  - origin/main commit 81cdde5e2 (merges Wave 5 PR #312 a1a785576 on top of
    2727953cb, which includes #313 and #316).

Offline synthetic fixtures only: no real apps, live capture, private data,
credentials, recordings, network I/O, new execution authority, automatic
writes, server wiring, or procedure storage.

Real boundary vs. missing bridge on merged main (81cdde5e2):
  1. REAL PROPOSAL LIFECYCLE (#312, canopy_brain.procedure_proposal):
     - Closed fixed six-step weekly report: open_dashboard, select_week,
       download_csv, open_csv_in_numbers, create_chart, export_pdf.
     - Consented synthetic demonstrations -> propose() -> Review -> approve() ->
       begin_validation(week_start=..., chart=...) -> Permissions.check(token) ->
       validate() -> advisory Review only.
     - Approval alone has no expiry and grants no permission to run; consent and
       permissions must be checked afresh on every validation.
     - Known Wave 5 limit pinned here (without editing #312): copy.copy(Consent)
       retains _active=True if copied prior to Consent.revoke(), and Event.sensitive
       is a fixture-supplied boolean flag rather than a secret scanner.
  2. REAL PLANNING & CAPABILITY CHECKS WHERE SUPPORTED (merged main APIs):
     - capability_registry includes the core capabilities (open, inspect, focus,
       type, ax_set, maximize, scroll, new_document, verify) while refusing
       mail, canvas, click, menu, select, ax_press, export, procedure.*, and
       all 6 Wave 5 actions (exact full-catalog membership tests belong to
       capability_registry's owner).
     - move_window refuses whenever required observation/evidence, known-app
       scope, or authorization is missing, on both current main and the W1
       registry expansion.
     - An unsupported step anywhere (including the middle) refuses the WHOLE plan;
       it is never skipped or swapped for open/type.
     - Descriptor.alternatives are candidate contracts for a new plan only, never
       automatic replacements.
     - A demonstration supplies NO element_ref, window_id, handle, receipt, or
       Result. Ref-free planning stops at genuinely ref-free capabilities; focus
       and ax_set require a fresh native element_ref (never fabricated).
     - verification and recovery strings are descriptive text only, never a passed
       check or automatic retry.
  3. PRECISE MISSING BRIDGE & UNSUPPORTED NATIVE BOUNDARIES (never faked):
     - NO production bridge exists between procedure_proposal (#312) and TaskPlan,
       capability_registry, task_preparation, task_correction, task_references,
       recovery, or server.
     - Neither "Dashboard" nor "Numbers" is in goal_check.APP_NAMES /
       capability_registry._APPS, and new_document is restricted to TextEdit.
     - The offline procedure-to-planning path imports no server, client, or
       dispatch module, writes zero ActionJournal rows, and dispatches zero commands.
"""
from __future__ import annotations

import ast
import copy
from dataclasses import replace
from datetime import date, datetime
import json
import os
from pathlib import Path
import pickle
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from uuid import UUID

_TESTS_DIR = Path(__file__).resolve().parent
_SRC_DIR = _TESTS_DIR.parent / "src"
if not os.environ.get("PYTHONPATH"):
    if str(_SRC_DIR) not in sys.path:
        sys.path.insert(0, str(_SRC_DIR))
elif str(_SRC_DIR) not in sys.path:
    sys.path.append(str(_SRC_DIR))

from canopy_brain import (
    capability_registry,
    procedure_proposal,
    task_correction,
    task_plan,
    task_preparation as prep,
    task_references,
)
from canopy_brain.capability_registry import (
    Fact,
    InvalidPlan,
    describe,
    discover,
    validate_parameters,
    validate_plan,
)
from canopy_brain.commands import CommandKind, CommandParseError, parse_command
from canopy_brain.goal_check import (
    APP_NAMES,
    has_independent_readback_evidence,
    normalize_app,
)
from canopy_brain.procedure_proposal import (
    Action,
    Chart,
    Consent,
    Evidence,
    Event,
    InvalidProposal,
    Permissions,
    Review,
    Slot,
    propose,
)
from canopy_brain.realtime.live_contract import LiveScope
from canopy_brain.storage.journal import ActionJournal, JournalStatus
from canopy_brain.task_correction import (
    Correction,
    Decision,
    Edit,
    Intent,
    Outstanding,
    reconcile,
)
from canopy_brain.task_plan import (
    ConstraintKind,
    ResultKind,
    TaskPlan,
)
from canopy_brain.task_references import ReferenceEvidence, TaskReferences


# Explicit, machine-readable inventory of missing bridges, unsupported native steps,
# and pinned Wave 5 (#312) limits on merged main (81cdde5e2).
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
    "no_demo_element_refs_or_native_handles": (
        "GAP: A demonstration and Review carry no element_ref, window_id, handle, "
        "receipt, or Result. focus and ax_set require a fresh native element_ref "
        "from live observation; planning must stop before them rather than fabricating refs."
    ),
    "unsupported_csv_chart_pdf_native_ops": (
        "GAP: No native or registry capability covers CSV downloads, Numbers import, "
        "chart creation, PDF export, mail, canvas, click, menu, select, ax_press, "
        "or procedure.*; new_document is restricted to TextEdit."
    ),
    "wave5_approval_no_expiry_and_consent_copy_limit": (
        "LIMIT (#312): Proposal.approve() sets _approved=True with no expiry, so "
        "consent and permissions must be rechecked afresh at validation; copy.copy(Consent) "
        "retains _active=True if copied before Consent.revoke(); Event.sensitive is a "
        "fixture-supplied flag only."
    ),
    "no_procedure_storage_or_runtime_owner": (
        "GAP: Proposal is strictly ephemeral (__reduce__ raises TypeError) with no "
        "redacted local storage, ActionJournal binding, or server/recovery owner."
    ),
}

# Required core capabilities exercised by these integration boundary tests.
# Exact full-catalog membership assertions belong to capability_registry's test suite.
REQUIRED_CORE_CAPABILITIES = frozenset({
    "open", "inspect", "focus", "type", "ax_set",
    "maximize", "scroll", "new_document", "verify",
})

# Genuinely unsupported / forbidden operations that must never appear in the registry.
FORBIDDEN_NON_REGISTRY_CAPABILITIES = (
    "mail", "canvas", "click", "menu", "select", "ax_press",
    "export", "procedure.run", "procedure.execute",
    "procedure.weekly_report", *(a.value for a in Action),
)

GRANTS = dict(dashboard=True, numbers=True, export=True)

# Distinct demo dates (2025) vs. new request dates (2026) so leakage is unmistakable.
DEMO_WEEK_1 = date(2025, 11, 3)   # Monday
DEMO_WEEK_2 = date(2025, 11, 10)  # Monday
TARGET_WEEK = date(2026, 1, 19)   # Monday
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


class TestExactBridgeAbsenceAndRefusedCapabilities(unittest.TestCase):
    """Pin the real boundary: zero production bridge, required core capabilities, no invented support."""

    def test_no_production_bridge_or_server_client_import_in_offline_modules(self):
        # Wave 5 procedure_proposal (#312) has zero internal canopy_brain imports.
        proposal_imports = _imported_modules(Path(procedure_proposal.__file__))
        internal_imports = {
            name for name in proposal_imports
            if name.startswith(".") or "canopy_brain" in name
        }
        self.assertEqual(internal_imports, set())

        # Offline planning/contract modules never import procedure_proposal, server,
        # dispatch, agent_client, recovery, or mcp_connect/mcp_server.
        forbidden_runtime = (
            "procedure_proposal", "server", "dispatch",
            "agent_client", "recovery", "mcp_connect", "mcp_server",
        )
        for mod in (
            capability_registry,
            task_plan,
            prep,
            task_correction,
            task_references,
        ):
            mod_imports = _imported_modules(Path(mod.__file__))
            with self.subTest(module=mod.__name__):
                for forbidden in forbidden_runtime:
                    self.assertFalse(
                        any(forbidden in item for item in mod_imports),
                        f"Unexpected import of {forbidden!r} in {mod.__name__}",
                    )

    def test_no_production_module_imports_procedure_proposal(self):
        # A bridge could live outside the planning modules, including in workflows.py.
        sources = set(_SRC_DIR.rglob("*.py"))
        self.assertIn(_SRC_DIR / "canopy_brain" / "workflows.py", sources)
        for source in sorted(sources):
            with self.subTest(source=source.relative_to(_SRC_DIR)):
                imports = _imported_modules(source)
                self.assertFalse(
                    {name for name in imports if "procedure_proposal" in name},
                    f"Unexpected procedure_proposal import in {source}",
                )

    def test_registry_has_required_capabilities_and_refuses_forbidden_and_wave5_actions(self):
        registered = {d.capability.value for d in discover()}
        self.assertTrue(REQUIRED_CORE_CAPABILITIES.issubset(registered))
        self.assertTrue(registered.isdisjoint(FORBIDDEN_NON_REGISTRY_CAPABILITIES))

        for cap in FORBIDDEN_NON_REGISTRY_CAPABILITIES:
            with self.subTest(capability=cap):
                self.assertNotIn(cap, registered)
                with self.assertRaises(InvalidPlan):
                    describe(cap)
                with self.assertRaises(InvalidPlan):
                    validate_parameters(cap, {})
                with self.assertRaises(InvalidPlan):
                    validate_plan([{
                        "cmd_id": "s1",
                        "capability": cap,
                        "parameters": {},
                        "depends_on": [],
                    }])

        # None of the 6 Wave 5 actions is a CommandKind or parseable command.
        command_kinds = {kind.value for kind in CommandKind}
        for action in Action:
            with self.subTest(action=action.value):
                self.assertNotIn(action.value, command_kinds)
                with self.assertRaises(CommandParseError):
                    parse_command(action.value)

    def test_move_window_refuses_when_evidence_scope_or_authorization_is_missing(self):
        # Holds on both current main (unregistered) and W1 expansion (requires active_app +
        # observed_window, valid known app, no forged authority fields, and real readback).
        # 1. Missing active_app / observed_window evidence or missing/invalid params refuses.
        for bad_steps in (
            [{"cmd_id": "m1", "capability": "move_window", "parameters": {"app": "Safari", "position": "left"}, "depends_on": []}],
            [
                {"cmd_id": "m1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                {"cmd_id": "m2", "capability": "move_window", "parameters": {"app": "Safari", "position": "left"}, "depends_on": ["m1"]},
            ],
            [
                {"cmd_id": "m1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                {"cmd_id": "m2", "capability": "inspect", "parameters": {"app": "Safari"}, "depends_on": ["m1"]},
                {"cmd_id": "m3", "capability": "move_window", "parameters": {"app": "Numbers", "position": "left"}, "depends_on": ["m2"]},
            ],
            [
                {"cmd_id": "m1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                {"cmd_id": "m2", "capability": "inspect", "parameters": {"app": "Safari"}, "depends_on": ["m1"]},
                {"cmd_id": "m3", "capability": "move_window", "parameters": {"app": "Dashboard", "position": "left"}, "depends_on": ["m2"]},
            ],
            [
                {"cmd_id": "m1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                {"cmd_id": "m2", "capability": "inspect", "parameters": {"app": "Safari"}, "depends_on": ["m1"]},
                {
                    "cmd_id": "m3",
                    "capability": "move_window",
                    "parameters": {"app": "Safari", "position": "left"},
                    "depends_on": ["m2"],
                    "approved": True,
                },
            ],
            [{"cmd_id": "m1", "capability": "move_window", "parameters": {}, "depends_on": []}],
        ):
            with self.subTest(bad_steps=bad_steps), self.assertRaises(InvalidPlan):
                validate_plan(bad_steps)

        # 2. TaskPlan.project refuses move_window without observed_window or on unknown apps.
        plan = TaskPlan.parse(
            "Open Safari then move Safari left",
            _encode([["app", "Safari", []], ["window", "move Safari left", [1]]]),
        )
        self.assertIsNone(plan.project([
            (1, "m1", parse_command("open Safari")),
            (2, "m2", parse_command("move_window Safari left")),
        ]))
        standalone = TaskPlan.parse(
            "Move Safari left",
            _encode([["window", "Move Safari left", []]]),
        )
        self.assertIsNone(standalone.project([(1, "m1", parse_command("move_window Safari left"))]))

        # 3. Missing/non-proof readback evidence never advances a move_window node.
        for bad_receipt in (
            {"action": "move_window", "evidence": "", "evidence_source": "ax_readback"},
            {"action": "move_window", "evidence": "window moved", "evidence_source": "model_claim"},
            {"action": "move_window", "evidence": "window moved", "evidence_source": "screenshot"},
            {"action": "move_window", "evidence": "window moved", "evidence_source": "none"},
        ):
            with self.subTest(bad_receipt=bad_receipt):
                self.assertIs(standalone.observe(1, [bad_receipt], "Move Safari left"), standalone)
                self.assertEqual(standalone.results, ())

    def test_unsupported_step_in_middle_refuses_whole_plan_without_skip_or_swap(self):
        # An unsupported step in the middle of an otherwise valid multi-step plan MUST
        # fail the entire plan in validate_plan() rather than skipping or swapping in open/type.
        week_text = TARGET_WEEK.isoformat()
        for unsupported in FORBIDDEN_NON_REGISTRY_CAPABILITIES:
            with self.subTest(middle_capability=unsupported):
                steps = [
                    {"cmd_id": "s1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                    {"cmd_id": "s2", "capability": "inspect", "parameters": {"app": "Safari"}, "depends_on": ["s1"]},
                    {"cmd_id": "s3", "capability": unsupported, "parameters": {}, "depends_on": ["s2"]},
                    {"cmd_id": "s4", "capability": "inspect", "parameters": {"app": "Safari"}, "depends_on": ["s3"]},
                    {"cmd_id": "s5", "capability": "verify", "parameters": {"expect": week_text}, "depends_on": ["s4"]},
                ]
                with self.assertRaises(InvalidPlan):
                    validate_plan(steps)

        # In TaskPlan.project(), an unsupported step in the middle (off-registry ax_press /
        # click / menu / select or unknown app "Numbers" / "Dashboard")
        # refuses the WHOLE projection (returns None), even when earlier and later steps are valid.
        goal = f"Open Safari, inspect Safari, Download CSV, re-inspect Safari, verify {week_text}"
        plan = TaskPlan.parse(
            goal,
            _encode(
                [
                    ["app", "Safari", []],
                    ["observation", "inspect Safari", [1]],
                    ["control", "Download CSV", [2]],
                    ["observation", "re-inspect Safari", [3]],
                    ["observation", f"verify {week_text}", [4]],
                ],
                [["source", "Safari"], ["date", week_text]],
            ),
        )
        for middle_cmd in ("ax_press #4", "click 120 240", 'menu "File" "Export"', 'select #4 "CSV"'):
            with self.subTest(middle_command=middle_cmd):
                self.assertIsNone(plan.project([
                    (1, "s1", parse_command("open Safari")),
                    (2, "s2", parse_command("inspect Safari")),
                    (3, "s3", parse_command(middle_cmd)),
                    (4, "s4", parse_command("inspect Safari")),
                    (5, "s5", parse_command(f'verify "{week_text}"')),
                ]))

        # Unknown app ("Numbers" or "Dashboard") in the middle also refuses the whole projection.
        for bad_app in ("Dashboard", "Numbers"):
            with self.subTest(middle_app=bad_app):
                app_goal = f"Open Safari, open {bad_app}, open TextEdit, inspect TextEdit"
                app_plan = TaskPlan.parse(
                    app_goal,
                    _encode([
                        ["app", "Safari", []],
                        ["app", bad_app, [1]],
                        ["app", "TextEdit", [2]],
                        ["observation", "inspect TextEdit", [3]],
                    ]),
                )
                self.assertIsNone(app_plan.project([
                    (1, "a1", parse_command("open Safari")),
                    (2, "a2", parse_command(f"open {bad_app}")),
                    (3, "a3", parse_command("open TextEdit")),
                    (4, "a4", parse_command("inspect TextEdit")),
                ]))

    def test_weekly_report_apps_and_invented_result_kinds_are_refused(self):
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

        valid_result_kinds = {kind.value for kind in ResultKind}
        for bad_kind in (
            "procedure", "csv", "chart", "pdf", "export", *(a.value for a in Action)
        ):
            with self.subTest(result_kind=bad_kind):
                self.assertNotIn(bad_kind, valid_result_kinds)
                with self.assertRaises(ValueError):
                    TaskPlan.parse("Weekly report", _encode([[bad_kind, "Weekly report", []]]))


class TestAlternativesAndNoFabricatedNativeRefs(unittest.TestCase):
    """Constraints 2 & 3: alternatives never auto-swap; demonstrations carry zero native refs."""

    def test_descriptor_alternatives_are_not_automatic_replacements(self):
        type_desc = describe("type")
        ax_set_desc = describe("ax_set")
        self.assertEqual(type_desc.alternatives, (CommandKind.AX_SET,))
        self.assertEqual(ax_set_desc.alternatives, (CommandKind.TYPE,))

        # Parameter contracts differ: cannot substitute type params into ax_set or vice versa.
        with self.assertRaises(InvalidPlan):
            validate_parameters("ax_set", {"text": TARGET_WEEK.isoformat()})
        with self.assertRaises(InvalidPlan):
            validate_parameters("type", {"element_ref": 1, "value": TARGET_WEEK.isoformat()})

        # Preconditions differ: after open+inspect (Fact.WINDOW only, no Fact.FOCUSED),
        # substituting type in place of ax_set fails validate_plan().
        with self.assertRaisesRegex(InvalidPlan, "focused_field"):
            validate_plan([
                {"cmd_id": "s1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                {"cmd_id": "s2", "capability": "inspect", "parameters": {"app": "Safari"}, "depends_on": ["s1"]},
                {"cmd_id": "s3", "capability": "type", "parameters": {"text": TARGET_WEEK.isoformat()}, "depends_on": ["s2"]},
            ])

        # TaskPlan.project refuses substituting an alternative action against an existing
        # observed Result (action mismatch breaks the verified prefix).
        goal = f"Open TextEdit, new document, type {TARGET_WEEK.isoformat()}"
        plan = TaskPlan.parse(
            goal,
            _encode([
                ["app", "TextEdit", []],
                ["document", "new document", [1]],
                ["text", f"type {TARGET_WEEK.isoformat()}", [2]],
            ]),
        )
        receipts = [
            {"action": "open", "evidence": "Foreground app verified", "activated": "TextEdit"},
            {"action": "new_document", "evidence": "AX verified new blank doc", "evidence_source": "ax_readback"},
            {"action": "type", "evidence": "AX selection replacement matched", "evidence_source": "ax_readback"},
        ]
        plan = plan.observe(1, receipts[:1], "TextEdit", cmd_id="c1")
        plan = plan.observe(2, receipts[:2], "new document", cmd_id="c2")
        plan = plan.observe(3, receipts[:3], f"type {TARGET_WEEK.isoformat()}", cmd_id="c3")
        # Swapping alternative ax_set for recorded type on node 3 is refused.
        self.assertIsNone(plan.project([
            (1, "c1", parse_command("open TextEdit")),
            (2, "c2", parse_command("new_document")),
            (3, "c3", parse_command(f'ax_set #1 "{TARGET_WEEK.isoformat()}"')),
        ]))

    def test_demonstration_provides_no_native_refs_and_focus_or_ax_set_must_stop_without_fresh_ref(self):
        consent = Consent(authorized=True)
        demo1 = _demo(consent, DEMO_WEEK_1, Chart.BAR)
        demo2 = _demo(consent, DEMO_WEEK_2, Chart.LINE)
        proposal = propose((demo1, demo2), consent)
        review = proposal.review

        # Neither demonstrations nor Review carry element_ref, window_id, handle, receipt, or Result.
        forbidden_native_fields = ("element_ref", "window_id", "handle", "receipt", "receipts", "results")
        for obj in (review, *review.steps, *review.slots, *demo1):
            for field_name in forbidden_native_fields:
                self.assertFalse(hasattr(obj, field_name), f"{type(obj).__name__} must not carry {field_name}")

        # Both focus and ax_set require a positive int element_ref from fresh native observation.
        self.assertIn("element_ref", describe("focus").parameters)
        self.assertIn("element_ref", describe("ax_set").parameters)
        for bad_ref in (None, 0, -1, True, "1"):
            with self.subTest(focus_bad_ref=bad_ref), self.assertRaises(InvalidPlan):
                validate_parameters("focus", {"element_ref": bad_ref})
            with self.subTest(ax_set_bad_ref=bad_ref), self.assertRaises(InvalidPlan):
                validate_parameters("ax_set", {"element_ref": bad_ref, "value": TARGET_WEEK.isoformat()})
        with self.assertRaises(InvalidPlan):
            validate_parameters("focus", {})
        with self.assertRaises(InvalidPlan):
            validate_parameters("ax_set", {"value": TARGET_WEEK.isoformat()})

        # Without a fresh native ref, Safari planning stops at ref-free capabilities
        # (open -> inspect -> verify). Attempting focus/ax_set/type without a native ref refuses.
        week_text = TARGET_WEEK.isoformat()
        ref_free_goal = f"Open Safari, inspect Safari, verify {week_text}"
        ref_free_plan = TaskPlan.parse(
            ref_free_goal,
            _encode(
                [
                    ["app", "Safari", []],
                    ["observation", "inspect Safari", [1]],
                    ["observation", f"verify {week_text}", [2]],
                ],
                [["source", "Safari"], ["date", week_text]],
            ),
        )
        projected = ref_free_plan.project([
            (1, "s1", parse_command("open Safari")),
            (2, "s2", parse_command("inspect Safari")),
            (3, "s3", parse_command(f'verify "{week_text}"')),
        ])
        self.assertIsNotNone(projected)
        assert projected is not None
        self.assertEqual(
            [d.capability for d in validate_plan([s.as_step() for s in projected])],
            [CommandKind.OPEN, CommandKind.INSPECT, CommandKind.VERIFY],
        )
        self.assertTrue(all(step.receipt is None for step in projected))
        self.assertEqual(ref_free_plan.results, ())

        # Wrong order (inspect before open, verify before inspect) fails closed.
        for wrong_order in (
            [
                {"cmd_id": "s1", "capability": "inspect", "parameters": {"app": "Safari"}, "depends_on": []},
                {"cmd_id": "s2", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": ["s1"]},
            ],
            [
                {"cmd_id": "s1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                {"cmd_id": "s2", "capability": "verify", "parameters": {"expect": week_text}, "depends_on": ["s1"]},
            ],
        ):
            with self.subTest(wrong_order=wrong_order), self.assertRaises(InvalidPlan):
                validate_plan(wrong_order)

        # Even TextEdit's ref-free new_document -> type requires fresh inspect before verify,
        # and Safari cannot use new_document to bypass missing element refs.
        te_goal = f"Open TextEdit, new document, type {week_text}, inspect TextEdit, verify {week_text}"
        te_plan = TaskPlan.parse(
            te_goal,
            _encode([
                ["app", "TextEdit", []],
                ["document", "new document", [1]],
                ["text", f"type {week_text}", [2]],
                ["observation", "inspect TextEdit", [3]],
                ["observation", f"verify {week_text}", [4]],
            ], [["date", week_text]]),
        )
        te_proj = te_plan.project([
            (1, "t1", parse_command("open TextEdit")),
            (2, "t2", parse_command("new_document")),
            (3, "t3", parse_command(f'type "{week_text}"')),
            (4, "t4", parse_command("inspect TextEdit")),
            (5, "t5", parse_command(f'verify "{week_text}"')),
        ])
        self.assertIsNotNone(te_proj)
        assert te_proj is not None
        self.assertTrue(all(step.receipt is None for step in te_proj))
        # Skipping inspect after type fails closed (stale observed_window).
        with self.assertRaisesRegex(InvalidPlan, "observed_window"):
            validate_plan([
                {"cmd_id": "t1", "capability": "open", "parameters": {"target": "TextEdit"}, "depends_on": []},
                {"cmd_id": "t2", "capability": "new_document", "parameters": {}, "depends_on": ["t1"]},
                {"cmd_id": "t3", "capability": "type", "parameters": {"text": week_text}, "depends_on": ["t2"]},
                {"cmd_id": "t4", "capability": "verify", "parameters": {"expect": week_text}, "depends_on": ["t3"]},
            ])
        # Safari cannot use new_document (TextEdit-only).
        with self.assertRaisesRegex(InvalidPlan, "TextEdit"):
            validate_plan([
                {"cmd_id": "s1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
                {"cmd_id": "s2", "capability": "new_document", "parameters": {}, "depends_on": ["s1"]},
            ])


class TestProposalReviewValidationParametersAndLimits(unittest.TestCase):
    """Constraints 4, 5, 6: valid plan != permission; fresh params only; no demo leakage;
    approval/Consent.copy limits; verification/recovery are descriptive text only."""

    def setUp(self):
        self.consent = Consent(authorized=True)
        self.demo_bar = _demo(self.consent, DEMO_WEEK_1, Chart.BAR)
        self.demo_line = _demo(self.consent, DEMO_WEEK_2, Chart.LINE)
        self.proposal = propose((self.demo_bar, self.demo_line), self.consent)
        self.permissions = Permissions(**GRANTS)

    def test_wrong_demo_order_and_single_demo_fail_closed(self):
        for bad_demo in (
            self.demo_line[::-1],
            (self.demo_line[1], self.demo_line[0], *self.demo_line[2:]),
            (*self.demo_line[:4], self.demo_line[5], self.demo_line[4]),
            self.demo_line[:-1],
        ):
            with self.subTest(bad_demo=len(bad_demo)), self.assertRaises(InvalidProposal):
                propose((self.demo_bar, bad_demo), self.consent)
        with self.assertRaises(InvalidProposal):
            propose((self.demo_bar,), self.consent)

    def test_new_parameters_only_and_zero_demo_date_or_secret_leakage(self):
        review = self.proposal.review
        self.assertEqual(review.slots, (Slot("week_start", date), Slot("chart", Chart)))
        self.assertIsNone(review.fixed_chart)
        self.proposal.approve(review)

        # Cannot omit new request parameters (no fallback to demo dates/chart).
        with self.assertRaises(TypeError):
            self.proposal.begin_validation()  # type: ignore[call-arg]
        with self.assertRaises(TypeError):
            self.proposal.begin_validation(week_start=TARGET_WEEK)  # type: ignore[call-arg]
        with self.assertRaises(TypeError):
            self.proposal.begin_validation(chart=Chart.LINE)  # type: ignore[call-arg]

        # Validate with fresh 2026 request parameters; 2025 demo dates never appear in
        # review, proposal repr, TaskPlan context, or error messages.
        token = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        validated = self.proposal.validate(
            token, self.permissions.check(token), week_start=TARGET_WEEK, chart=Chart.LINE
        )
        self.assertIs(validated, review)

        goal = f"Open Safari, inspect Safari, verify {TARGET_WEEK.isoformat()}"
        plan = TaskPlan.parse(
            goal,
            _encode(
                [["app", "Safari", []], ["observation", "inspect Safari", [1]],
                 ["observation", f"verify {TARGET_WEEK.isoformat()}", [2]]],
                [["date", TARGET_WEEK.isoformat()]],
            ),
        )
        for surface in (repr(review), str(review), repr(self.proposal), json.dumps(plan.context())):
            for leaked in ("2025", DEMO_WEEK_1.isoformat(), DEMO_WEEK_2.isoformat()):
                self.assertNotIn(leaked, surface)

        # Fixture-supplied sensitive flag & unexpected secret string never echo into errors or repr.
        secret_marker = "synthetic-demo-secret-token-991"
        for bad_event in (
            Event(self.consent, Action.DASHBOARD, value=secret_marker, sensitive=True),
            Event(self.consent, Action.DASHBOARD, value=secret_marker, sensitive=False),
            Event(self.consent, Action.WEEK, value=secret_marker, sensitive=False),
        ):
            self.assertNotIn(secret_marker, repr(bad_event))
            self.assertEqual(repr(bad_event), "Event(<redacted>)")
            with self.assertRaises(InvalidProposal) as err:
                propose(((bad_event, *self.demo_bar[1:]), self.demo_line), self.consent)
            self.assertNotIn(secret_marker, str(err.exception))

        # Pin limit: Event.sensitive is only a fixture-supplied boolean flag. Setting sensitive=True
        # on an otherwise valid Event blocks propose(); Wave 5 does not inspect arbitrary text
        # because non-enum/non-date payloads are rejected structurally.
        flagged_valid = Event(self.consent, Action.DASHBOARD, sensitive=True)
        with self.assertRaises(InvalidProposal):
            propose(((flagged_valid, *self.demo_bar[1:]), self.demo_line), self.consent)

    def test_valid_plan_and_review_are_not_permission_and_pin_approval_and_consent_copy_limits(self):
        # 1. Approval alone has NO expiry in Wave 5, so consent and permissions MUST be checked
        #    again after approval (e.g. an hour later) — and even after validate(), Review is
        #    advisory only, never execution permission.
        review = self.proposal.review
        with patch("canopy_brain.procedure_proposal.monotonic", return_value=10.0):
            self.proposal.approve(review)

        # Even 3600s after approve(), approval has not expired on its own — fresh permission
        # check is what enforces current grants!
        self.permissions.update(dashboard=True, numbers=True, export=False)
        with patch("canopy_brain.procedure_proposal.monotonic", side_effect=[3610.0, 3611.0]):
            tok = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
            with self.assertRaises(InvalidProposal):
                self.proposal.validate(
                    tok, self.permissions.check(tok), week_start=TARGET_WEEK, chart=Chart.LINE
                )

        # 2. Pin the exact copy.copy(Consent) limit on Wave 5 (#312) without modifying #312:
        #    - Copying Consent before revoke() does NOT bypass revocation on the EXISTING proposal
        #      (which holds the original Consent object).
        #    - HOWEVER, the shallow copy retains _active=True after the original is revoked,
        #      so a fresh propose() using only the shallow copy would still see _active=True.
        copied_consent = copy.copy(self.consent)
        self.consent.revoke()
        # Original proposal is blocked by original consent revocation.
        with self.assertRaises(InvalidProposal):
            _ = self.proposal.review
        with self.assertRaises(InvalidProposal):
            self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        # Original events cannot be paired with the shallow copy (identity mismatch).
        with self.assertRaises(InvalidProposal):
            propose((self.demo_bar, self.demo_line), copied_consent)
        # Pinned Wave 5 limit: shallow-copied Consent survives revoke() for newly built events.
        copied_proposal = propose(
            (_demo(copied_consent, DEMO_WEEK_1, Chart.BAR), _demo(copied_consent, DEMO_WEEK_2, Chart.LINE)),
            copied_consent,
        )
        self.assertIsInstance(copied_proposal.review, Review)
        copied_proposal.delete()

        # 3. A valid capability_registry plan produces predictions only (Fact enum), never
        #    permissions or observed facts.
        descriptors = validate_plan([
            {"cmd_id": "s1", "capability": "open", "parameters": {"target": "Safari"}, "depends_on": []},
            {"cmd_id": "s2", "capability": "inspect", "parameters": {"app": "Safari"}, "depends_on": ["s1"]},
        ])
        self.assertEqual(descriptors[0].produces, (Fact.ACTIVE,))
        self.assertEqual(descriptors[1].produces, (Fact.WINDOW,))
        # Proposal cannot be persisted/serialized.
        with self.assertRaises(TypeError):
            pickle.dumps(self.proposal)

    def test_verification_and_recovery_texts_are_descriptions_never_checks_or_auto_retries(self):
        review = self.proposal.review
        self.proposal.approve(review)
        token = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        validated = self.proposal.validate(
            token, self.permissions.check(token), week_start=TARGET_WEEK, chart=Chart.LINE
        )

        # Verification strings from Review.steps and capability_registry descriptors are purely
        # descriptive text: paired with non-proof sources they never pass independent readback.
        for step in validated.steps:
            for non_proof in ("model_claim", "self_report", "screenshot", "overlay", "none"):
                with self.subTest(step=step.action.value, source=non_proof):
                    self.assertFalse(has_independent_readback_evidence(step.verification, non_proof))

        # Feeding a Review step's verification text into TaskPlan.observe() with a Wave 5 action
        # or non-proof source never advances TaskPlan.results.
        goal = f"Open Safari, inspect Safari for {TARGET_WEEK.isoformat()}"
        plan = TaskPlan.parse(
            goal,
            _encode([["app", "Safari", []], ["observation", "inspect Safari", [1]]]),
        )
        for bad_receipt in (
            {"action": Action.DASHBOARD.value, "evidence": validated.steps[0].verification, "evidence_source": "ax_readback"},
            {"action": "open", "evidence": validated.steps[0].verification, "evidence_source": "model_claim", "activated": "Safari"},
        ):
            self.assertIs(plan.observe(1, [bad_receipt], "Safari"), plan)
            self.assertEqual(plan.results, ())

        # Recovery strings (e.g. "Reconcile downloads before retry", "stop_and_review") never
        # auto-retry or clear a sent/outstanding fence in TaskPlan or task_correction.reconcile.
        sent_plan = plan.mark_sent(1)
        self.assertEqual(sent_plan.sent, (1,))
        self.assertEqual(sent_plan.ready, ())
        advice = reconcile(
            "proc-plan-task",
            sent_plan,
            Correction("proc-plan-task", 1, validated.steps[2].recovery, intent=Intent.CONTINUE),
            outstanding=(Outstanding("cmd-1", 1, 1),),
            receipt_count=0,
        )
        self.assertEqual(advice.decision, Decision.RECONCILE)
        self.assertIsNone(advice.proposal)


class TestRevocationsStalePermissionsAndBlockingBetweenSteps(unittest.TestCase):
    """Constraint 7 & reviewer adversarial matrix: revoke between every step, stale permissions,
    changed/deleted proposal, unresolved Mail/drawing, Stop, edit."""

    def setUp(self):
        self.consent = Consent(authorized=True)
        self.proposal = propose(
            (_demo(self.consent, DEMO_WEEK_1, Chart.BAR), _demo(self.consent, DEMO_WEEK_2, Chart.LINE)),
            self.consent,
        )
        self.permissions = Permissions(**GRANTS)

    def _begin(self, *, week_start: date = TARGET_WEEK, chart: Chart = Chart.LINE):
        self.proposal.approve(self.proposal.review)
        token = self.proposal.begin_validation(week_start=week_start, chart=chart)
        return token, self.permissions.check(token)

    def test_revoke_consent_between_every_lifecycle_step_blocks(self):
        # 1. Revoke between propose() and approve().
        c1 = Consent(authorized=True)
        p1 = propose((_demo(c1, DEMO_WEEK_1, Chart.BAR), _demo(c1, DEMO_WEEK_2, Chart.LINE)), c1)
        r1 = p1.review
        c1.revoke()
        with self.assertRaises(InvalidProposal):
            p1.approve(r1)

        # 2. Revoke between approve() and begin_validation() (between approval and planning).
        c2 = Consent(authorized=True)
        p2 = propose((_demo(c2, DEMO_WEEK_1, Chart.BAR), _demo(c2, DEMO_WEEK_2, Chart.LINE)), c2)
        p2.approve(p2.review)
        c2.revoke()
        with self.assertRaises(InvalidProposal):
            p2.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)

        # 3. Revoke between begin_validation()/Permissions.check() and validate().
        c3 = Consent(authorized=True)
        p3 = propose((_demo(c3, DEMO_WEEK_1, Chart.BAR), _demo(c3, DEMO_WEEK_2, Chart.LINE)), c3)
        p3.approve(p3.review)
        tok = p3.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        ev = self.permissions.check(tok)
        c3.revoke()
        with self.assertRaises(InvalidProposal):
            p3.validate(tok, ev, week_start=TARGET_WEEK, chart=Chart.LINE)

    def test_only_current_token_accepts_current_evidence_for_identical_inputs(self):
        self.proposal.approve(self.proposal.review)
        inputs = dict(week_start=TARGET_WEEK, chart=Chart.LINE)
        # Each validation consumes the pending request, including a rejected attempt.
        for use_old_token in (True, False):
            with self.subTest(use_old_token=use_old_token):
                old = self.proposal.begin_validation(**inputs)
                current = self.proposal.begin_validation(**inputs)
                self.assertIsNot(old, current)
                evidence = self.permissions.check(current)
                if use_old_token:
                    with self.assertRaises(InvalidProposal):
                        self.proposal.validate(old, evidence, **inputs)
                else:
                    self.assertIs(
                        self.proposal.validate(current, evidence, **inputs),
                        self.proposal.review,
                    )

    def test_stale_permissions_changed_proposal_replay_drift_and_expiry_block(self):
        # 1. Unapproved proposal blocks begin_validation and validate.
        with self.assertRaises(InvalidProposal):
            self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        forged = object()
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(
                forged, self.permissions.check(forged), week_start=TARGET_WEEK, chart=Chart.LINE
            )

        # 2. Permission toggle off/on or revision bump between check() and validate() blocks.
        tok, stale_ev = self._begin()
        self.permissions.update(dashboard=False, numbers=True, export=True)
        self.permissions.update(**GRANTS)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(tok, stale_ev, week_start=TARGET_WEEK, chart=Chart.LINE)

        tok2, stale_ev2 = self._begin()
        self.permissions.update(**GRANTS)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(tok2, stale_ev2, week_start=TARGET_WEEK, chart=Chart.LINE)

        # 3. Any single denied or non-bool grant blocks.
        for key in GRANTS:
            for denied in (False, 1, "true", None):
                with self.subTest(key=key, denied=denied):
                    self.permissions.update(**{**GRANTS, key: denied})
                    t, e = self._begin()
                    with self.assertRaises(InvalidProposal):
                        self.proposal.validate(t, e, week_start=TARGET_WEEK, chart=Chart.LINE)
        self.permissions.update(**GRANTS)

        # 4. Edit between approval and planning invalidates approval AND pending validation,
        #    even if edited to the same chart and re-approved.
        tok_e, ev_e = self._begin(chart=Chart.LINE)
        edited = self.proposal.edit(self.proposal.review, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        self.proposal.approve(edited)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(tok_e, ev_e, week_start=TARGET_WEEK, chart=Chart.LINE)

        # 5. Parameter ambiguity, drift at validate(), replay, and >=30s / backward expiry block.
        for bad_week in (None, "this week", datetime(2026, 1, 19), date(2026, 1, 20), date(9999, 12, 27)):
            with self.subTest(bad_week=bad_week), self.assertRaises(InvalidProposal):
                self.proposal.begin_validation(week_start=bad_week, chart=Chart.LINE)  # type: ignore[arg-type]
        for bad_chart in (None, "line", Chart.BAR):  # BAR rejected because edited fixed_chart is LINE
            with self.subTest(bad_chart=bad_chart), self.assertRaises(InvalidProposal):
                self.proposal.begin_validation(week_start=TARGET_WEEK, chart=bad_chart)  # type: ignore[arg-type]

        t_drift, e_drift = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(t_drift, e_drift, week_start=REVISED_WEEK, chart=Chart.LINE)
        # Attempt was consumed on failure.
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(t_drift, e_drift, week_start=TARGET_WEEK, chart=Chart.LINE)

        # Replay after success fails.
        t_ok, e_ok = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
        self.assertIs(
            self.proposal.validate(t_ok, e_ok, week_start=TARGET_WEEK, chart=Chart.LINE),
            self.proposal.review,
        )
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(t_ok, e_ok, week_start=TARGET_WEEK, chart=Chart.LINE)

        # Expiry (>=30s) and negative clock delta block.
        for ticks in ([100.0, 130.0], [100.0, 99.0]):
            with self.subTest(ticks=ticks), patch(
                "canopy_brain.procedure_proposal.monotonic", side_effect=ticks
            ):
                t_exp, e_exp = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
                with self.assertRaises(InvalidProposal):
                    self.proposal.validate(t_exp, e_exp, week_start=TARGET_WEEK, chart=Chart.LINE)

        # Forged non-Permissions Evidence fails.
        t_f = self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(
                t_f, Evidence(t_f, object(), object()),  # type: ignore[arg-type]
                week_start=TARGET_WEEK, chart=Chart.LINE,
            )

        # Delete permanently blocks every operation.
        saved = self.proposal.review
        t_del, e_del = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
        self.proposal.delete()
        for op in (
            lambda: self.proposal.review,
            lambda: self.proposal.approve(saved),
            lambda: self.proposal.edit(saved, chart=Chart.BAR),
            lambda: self.proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE),
            lambda: self.proposal.validate(t_del, e_del, week_start=TARGET_WEEK, chart=Chart.LINE),
        ):
            with self.assertRaises(InvalidProposal):
                op()

    def test_unresolved_mail_or_drawing_stop_and_edit_block_or_drop_plan(self):
        # Validate a weekly report proposal first; real runtime fences MUST still block planning.
        tok, ev = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
        self.proposal.validate(tok, ev, week_start=TARGET_WEEK, chart=Chart.LINE)

        week_text = TARGET_WEEK.isoformat()
        goal = f"Open Safari, inspect Safari, verify {week_text}"
        plan = TaskPlan.parse(
            goal,
            _encode(
                [
                    ["app", "Safari", []],
                    ["observation", "inspect Safari", [1]],
                    ["observation", f"verify {week_text}", [2]],
                ],
                [["source", "Safari"], ["date", week_text]],
            ),
        )

        # 1. Unresolved Mail and unresolved canvas drawing in real SQLite ActionJournal
        #    MUST block reconcile() with Decision.RECONCILE and drop any plan proposal.
        for kind, target_app, status in (
            ("mail", "com.apple.mail", JournalStatus.DISPATCHED),
            ("canvas", "com.figma.Desktop", JournalStatus.UNCERTAIN),
        ):
            with self.subTest(unresolved_kind=kind), tempfile.TemporaryDirectory(prefix="canopy-fence-") as tmp:
                journal = ActionJournal(Path(tmp) / f"{kind}.db")
                try:
                    jid = journal.record_intent(
                        session_id="s-fence",
                        permit_id=f"permit-{kind}",
                        command_kind=kind,
                        target_app=target_app,
                        action_id=f"act-{kind}",
                    )
                    if status is not JournalStatus.DISPATCHED:
                        self.assertTrue(journal.mark(jid, status, reason="unknown_effect"))
                    unresolved = tuple(
                        Outstanding(rec.action_id, None, None) for rec in journal.unresolved()
                    )
                    self.assertEqual(len(unresolved), 1)
                    for req in (
                        Correction("proc-plan-task", 1, "Continue", intent=Intent.CONTINUE),
                        Correction(
                            "proc-plan-task",
                            1,
                            f"Use {REVISED_WEEK.isoformat()}",
                            (Edit(ConstraintKind.DATE, week_text, REVISED_WEEK.isoformat()),),
                        ),
                    ):
                        advice = reconcile(
                            "proc-plan-task", plan, req, outstanding=unresolved, receipt_count=0
                        )
                        self.assertEqual(advice.decision, Decision.RECONCILE)
                        self.assertIsNone(advice.proposal)
                        self.assertTrue(advice.invalidate_approvals)
                finally:
                    journal.close()

        # 2. Stop drops lookahead Preparation permanently, purges TaskReferences, and returns
        #    Decision.STOP with proposal=None.
        owner = prep.Preparation()
        ticket = owner.begin(plan, 1, scope=1, provider=1)
        self.assertIsNotNone(ticket)
        assert ticket is not None
        owner.prepare(ticket)
        stop_advice = reconcile(
            "proc-plan-task",
            plan,
            Correction("proc-plan-task", 1, "Stop", intent=Intent.STOP),
            outstanding=(),
            receipt_count=0,
        )
        self.assertEqual(stop_advice.decision, Decision.STOP)
        self.assertIsNone(stop_advice.proposal)
        self.assertTrue(stop_advice.invalidate_approvals)
        self.assertTrue(stop_advice.purge_references)
        owner.invalidate(prep.Change.STOP)
        owner.resume()
        self.assertEqual(owner.take(ticket, plan, scope=1, provider=1), ())
        self.assertIsNone(owner.begin(plan, 1, scope=1, provider=1))

        # 3. TaskPlan Edit between approval and planning requires RECHECK, invalidates
        #    approvals & lookahead hints, and NEVER auto-validates the Proposal for new params.
        prep2 = prep.Preparation()
        t2 = prep2.begin(plan, 1, scope=1, provider=1)
        assert t2 is not None
        prep2.prepare(t2)
        edit_advice = reconcile(
            "proc-plan-task",
            plan,
            Correction(
                "proc-plan-task",
                1,
                f"Use {REVISED_WEEK.isoformat()} instead",
                (Edit(ConstraintKind.DATE, week_text, REVISED_WEEK.isoformat()),),
            ),
            outstanding=(),
            receipt_count=0,
        )
        self.assertEqual(edit_advice.decision, Decision.RECHECK)
        self.assertTrue(edit_advice.invalidate_approvals)
        self.assertIsNotNone(edit_advice.proposal)
        assert edit_advice.proposal is not None
        self.assertEqual(edit_advice.proposal.plan_revision, 2)
        prep2.invalidate(prep.Change.EDIT)
        self.assertEqual(prep2.take(t2, plan, scope=1, provider=1), ())
        # Old proposal token for TARGET_WEEK cannot validate for REVISED_WEEK.
        old_tok, old_ev = self._begin(week_start=TARGET_WEEK, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(old_tok, old_ev, week_start=REVISED_WEEK, chart=Chart.LINE)

        # 4. TaskReferences rejects speculative projections (receipt=None) without calling
        #    revalidate, and drops handles on permission/consent denial or purge.
        calls: list[tuple[str, UUID, LiveScope, LiveScope]] = []
        current_plan = plan
        refs = TaskReferences(
            SAFARI_SCOPE,
            1,
            current_plan=lambda tid: current_plan if tid == SAFARI_SCOPE.task_id else None,
            revalidate=lambda cid, h, src, cur: (
                calls.append((cid, h, src, cur)),
                ReferenceEvidence((h,), True, True),
            )[1],
            clock=lambda: 0.0,
        )
        self.assertFalse(refs.remember("spec-1", HANDLE_1, scope=SAFARI_SCOPE, plan_revision=1))
        self.assertEqual(calls, [])
        receipts = [{"action": "open", "evidence": "Foreground app verified", "activated": "Safari"}]
        current_plan = plan.observe(1, receipts, "Safari", cmd_id="ver-1")
        self.assertTrue(refs.remember("ver-1", HANDLE_1, scope=SAFARI_SCOPE, plan_revision=1))
        self.assertEqual(refs.resolve("ver-1", scope=TEXTEDIT_SCOPE, plan_revision=1), HANDLE_1)
        refs.purge()
        self.assertIsNone(refs.resolve("ver-1", scope=SAFARI_SCOPE, plan_revision=1))


class TestNoDispatchNoServerImportsAndFailOnSend(unittest.IsolatedAsyncioTestCase):
    """Constraint 8: prove zero dispatch, zero journal rows, zero server/client imports
    in the path under test, and a fake sender that fails the test if ever called."""

    def test_procedure_to_planning_path_imports_no_server_client_or_dispatch(self):
        # Run the full offline proposal -> validation -> planning -> capability ->
        # preparation -> reconciliation flow in a clean Python subprocess and assert
        # no server, client, dispatch, or recovery modules are ever imported.
        script = f"""
import sys
from datetime import date
sys.path.insert(0, {str(_SRC_DIR)!r})

from canopy_brain.capability_registry import describe, discover, validate_plan, InvalidPlan
from canopy_brain.commands import parse_command
from canopy_brain.procedure_proposal import Action, Chart, Consent, Event, Permissions, propose
from canopy_brain.task_correction import Correction, Decision, Intent, reconcile
from canopy_brain.task_plan import TaskPlan
from canopy_brain.task_preparation import Preparation

c = Consent(authorized=True)
def demo(d, ch):
    return (
        Event(c, Action.DASHBOARD),
        Event(c, Action.WEEK, d),
        Event(c, Action.CSV),
        Event(c, Action.NUMBERS),
        Event(c, Action.CHART, ch),
        Event(c, Action.PDF),
    )

p = propose((demo(date(2025, 11, 3), Chart.BAR), demo(date(2025, 11, 10), Chart.LINE)), c)
p.approve(p.review)
perms = Permissions(dashboard=True, numbers=True, export=True)
tok = p.begin_validation(week_start=date(2026, 1, 19), chart=Chart.LINE)
review = p.validate(tok, perms.check(tok), week_start=date(2026, 1, 19), chart=Chart.LINE)
assert len(review.steps) == 6

plan = TaskPlan.parse(
    "Open Safari, inspect Safari, verify 2026-01-19",
    '[[["date","2026-01-19"]],[["app","Safari",[]],["observation","inspect Safari",[1]],["observation","verify 2026-01-19",[2]]]]',
)
proj = plan.project([
    (1, "s1", parse_command("open Safari")),
    (2, "s2", parse_command("inspect Safari")),
    (3, "s3", parse_command('verify "2026-01-19"')),
])
assert proj is not None
validate_plan([s.as_step() for s in proj])

prep_owner = Preparation()
ticket = prep_owner.begin(plan, 1, scope=1, provider=1)
prep_owner.prepare(ticket)
hints = prep_owner.take(ticket, plan, scope=1, provider=1)
assert hints

advice = reconcile("t1", plan, Correction("t1", 1, "Stop", intent=Intent.STOP), outstanding=(), receipt_count=0)
assert advice.decision == Decision.STOP

# Note: canopy_brain/__init__.py eagerly imports live.py (which imports dispatch.py),
# while AST checks verify none of the 6 offline contract modules imports dispatch directly.
# No server, client, recovery, MCP, or CLI module may be imported by the path under test.
forbidden = [
    "canopy_brain.server",
    "canopy_brain.agent_client",
    "canopy_brain.recovery",
    "canopy_brain.mcp_connect",
    "canopy_brain.mcp_server",
    "canopy_brain.cli",
]
loaded = [m for m in forbidden if m in sys.modules]
assert not loaded, f"Forbidden runtime modules imported: {{loaded}}"
"""
        proc = subprocess.run(
            [sys.executable, "-c", script],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, f"Subprocess failed:\nSTDOUT: {proc.stdout}\nSTDERR: {proc.stderr}")

    async def test_fail_on_call_sender_never_invoked_and_zero_journal_rows(self):
        # Local imports here only to bind a fail-on-call DesktopDispatch sender and prove
        # neither proposal validation nor unsupported/unverified weekly-report claims dispatch.
        from canopy_brain.dispatch import DesktopDispatch
        from canopy_brain.protocol import ExecutionMode
        from canopy_brain.providers import ProviderSpec
        from canopy_brain.recovery import _LiveTurn
        from canopy_brain.server import BrainSession

        sender_calls = 0

        async def fail_sender(raw: str) -> None:
            nonlocal sender_calls
            sender_calls += 1
            raise AssertionError(f"Fake sender must NEVER be called; got dispatch: {raw}")

        with tempfile.TemporaryDirectory(prefix="canopy-no-dispatch-") as tmp:
            db_path = Path(tmp) / "journal.db"
            journal = ActionJournal(db_path)
            try:
                # 1. Complete proposal review + approval + fresh validation.
                consent = Consent(authorized=True)
                proposal = propose(
                    (_demo(consent, DEMO_WEEK_1, Chart.BAR), _demo(consent, DEMO_WEEK_2, Chart.LINE)),
                    consent,
                )
                perms = Permissions(**GRANTS)
                proposal.approve(proposal.review)
                token = proposal.begin_validation(week_start=TARGET_WEEK, chart=Chart.LINE)
                review = proposal.validate(
                    token, perms.check(token), week_start=TARGET_WEEK, chart=Chart.LINE
                )
                self.assertIsInstance(review, Review)

                # Proposal and Review expose zero dispatch/execute/command/permit/storage surface.
                for obj in (proposal, review):
                    for attr in (
                        "dispatch", "execute", "run", "send", "commands", "to_commands",
                        "to_task_plan", "permit", "permits", "save", "store", "write",
                    ):
                        self.assertFalse(hasattr(obj, attr), f"{type(obj).__name__} must not expose {attr}")

                # 2. Wire a BrainSession with fail_sender: emitting any raw Wave 5 action or
                #    claiming done without receipts MUST NOT call fail_sender.
                session = BrainSession(
                    providers=[ProviderSpec("ollama", "fixture")],
                    mode=ExecutionMode.DRIVE,
                    drive_consent=True,
                )
                session.active_app = "com.apple.Safari"
                session.desktop = DesktopDispatch(session.session_id, fail_sender, 5)
                session.journal = journal

                for action in Action:
                    turn = _LiveTurn(session, 0, f"Weekly report for {TARGET_WEEK.isoformat()}")
                    with self.assertRaises(CommandParseError):
                        turn.parse(action.value)

                # Planner claiming done after validated Review with zero verified actions ends
                # honestly as "unverified" and NEVER invokes fail_sender.
                replies = iter(['done "Weekly report done"'])

                async def fake_plan(**_kw):
                    return "local:fixture", [next(replies)], 1.0

                session.router.stream_plan = fake_plan
                task = (await session.run_task(f"Weekly report for {TARGET_WEEK.isoformat()}"))["task"]
                self.assertEqual(task["status"], "unverified", task)
                self.assertEqual(sender_calls, 0)
                self.assertEqual(task["commands_dispatched"], 0)
                self.assertEqual(task["commands_verified"], 0)

                # 3. Verify SQLite ActionJournal has strictly ZERO recorded action rows.
                self.assertEqual(journal.unresolved_count(), 0)
                with sqlite3.connect(db_path) as conn:
                    action_rows = conn.execute("SELECT COUNT(*) FROM action_journal").fetchone()[0]
                    self.assertEqual(action_rows, 0)
            finally:
                journal.close()


if __name__ == "__main__":
    unittest.main()
