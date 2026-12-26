"""Held-out offline acceptance across routines, dispatch, workflows, and receipts.

The examples in this module are fixed synthetic cases that do not appear in the
feature-specific suites.  They exercise public boundaries with an in-memory
desktop and temporary receipt databases; no application, account, or network is
used.
"""

from __future__ import annotations

import json
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import AsyncMock

from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode
from canopy_brain.routines import Routine, RoutineEngine, RoutineStep
from canopy_brain.server import BrainSession
from canopy_brain.storage.journal import ActionJournal, JournalStatus
from canopy_brain.workflows import WorkflowRunner, builtin_workflows


def _button(ref: int, label: str) -> AXElement:
    return AXElement(ref, "AXButton", label, (10, 20, 120, 32))


class HeldOutRoutineAcceptance(unittest.IsolatedAsyncioTestCase):
    async def _run_routine(self, *, expected_label: str, observed_label: str) -> tuple[dict, list[dict]]:
        session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        session.active_app = "com.apple.TextEdit"
        session.scan_status = "complete"
        session.update_elements([_button(41, observed_label)], window_id=701)
        session.router.stream_plan = AsyncMock(side_effect=AssertionError("routine used a model"))
        calls: list[dict] = []

        async def native(message: str) -> None:
            request = Envelope.from_json(message)
            calls.append(request.data)
            session.update_elements([], window_id=701)
            reply = Envelope(
                "action.result",
                {
                    "cmd_id": request.data["cmd_id"],
                    "ok": True,
                    "verified": True,
                    "evidence": "AX navigation state matched",
                    "dispatch_certainty": "observed_effect",
                },
                session=session.session_id,
            )
            self.assertTrue(session.desktop.receive(reply))

        session.desktop = DesktopDispatch(session.session_id, native, 2)
        session.routines.register(
            Routine(
                "review held-out digest",
                session.active_app,
                "review held-out digest",
                [RoutineStep("press", "AXButton", expected_label)],
            )
        )

        result = await session.run_task("review held-out digest")
        session.router.stream_plan.assert_not_awaited()
        return result, calls

    async def test_exact_and_self_healed_routines_dispatch_locally_with_readback(self) -> None:
        for observed, expected_healing in (("Next", []), ("Next Step", ["Next -> #41 (Next Step)"])):
            with self.subTest(observed=observed):
                result, calls = await self._run_routine(expected_label="Next", observed_label=observed)

                self.assertEqual(result["route"], "routine")
                self.assertEqual(result["task"]["status"], "completed")
                self.assertEqual(result["task"]["commands_verified"], 1)
                self.assertEqual(result["healed_bindings"], expected_healing)
                self.assertEqual(result["budget"]["calls"], 0)
                self.assertEqual([(call["kind"], call["element"]) for call in calls], [("ax_press", 41)])
                self.assertEqual(calls[0]["permit"]["window_id"], 701)

    def test_parameterized_routine_preserves_literal_text_and_refuses_ambiguous_controls(self) -> None:
        engine = RoutineEngine()
        field = AXElement(8, "AXTextField", "Digest Topic", (1, 2, 300, 40), focused=True)
        routine = Routine(
            "draft held-out digest",
            "com.apple.TextEdit",
            "draft held-out digest",
            [RoutineStep("type", "AXTextField", "Digest Topic", 'Release "A" at C:\\new\\{{input}}')],
        )

        resolved = engine.resolve(routine, elements=[field], param="week-12")
        self.assertFalse(resolved.needs_planner_handoff)
        self.assertEqual(resolved.commands[0].args["value"], 'Release "A" at C:\\new\\week-12')

        ambiguous = engine.resolve(
            Routine(
                "advance digest",
                "com.apple.TextEdit",
                "advance digest",
                [RoutineStep("press", "AXButton", "Continue")],
            ),
            elements=[_button(2, "Continue One"), _button(3, "Continue Two")],
        )
        self.assertTrue(ambiguous.needs_planner_handoff)
        self.assertEqual(ambiguous.commands, [])
        self.assertEqual(ambiguous.handoff_reason, "control_not_found:AXButton:Continue")

        with self.assertRaisesRegex(ValueError, "newlines"):
            engine.resolve(routine, elements=[field], param="week-12\npress return")


SYNTHETIC_DATE_REFERENCE = {
    "title": "Held-out planning review",
    "start": "2027-03-09T10:00:00+05:30",
    "end": "2027-03-09T10:30:00+05:30",
    "zone": "Asia/Kolkata",
    "recipient": "reviewer@example.test",
}


class _ComplexWorkflowFixture:
    def __init__(self) -> None:
        self.results: dict[str, dict] = {}
        self.effects: list[tuple[str, str]] = []
        self.calls: list[tuple[str, str]] = []

    def execute(self, step) -> tuple[bool, str]:
        app = step.params["app"]
        self.calls.append((app, step.action_kind))
        source = self.results.get(step.params.get("source", ""))

        if step.action_kind == "schedule.read_dates":
            result = SYNTHETIC_DATE_REFERENCE.copy()
        elif step.action_kind == "calendar.check_availability":
            result = source | {"available": True}
        elif step.action_kind == "calendar.preview_event":
            result = {key: source[key] for key in ("title", "start", "end", "zone", "recipient")}
        elif step.action_kind == "calendar.save":
            result = source | {"notify": step.params["notify"]}
            self.effects.append((app, step.action_kind))
        elif step.action_kind == "mail.preview_reply":
            result = {key: source[key] for key in ("recipient", "title", "start", "zone")}
        elif step.action_kind == "mail.send":
            result = source
            self.effects.append((app, step.action_kind))
        else:  # pragma: no cover - makes fixture drift fail loudly
            raise AssertionError(step.action_kind)

        self.results[step.step_id] = result
        return True, "Synthetic readback matched"


class HeldOutComplexAcceptance(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory(prefix="canopy-heldout-")
        self.addCleanup(self.directory.cleanup)
        self.journal = ActionJournal(Path(self.directory.name) / "receipts.sqlite")
        self.addCleanup(self.journal.close)

    def test_cross_app_schedule_keeps_save_and_send_as_separate_decisions(self) -> None:
        fixture = _ComplexWorkflowFixture()
        runner = WorkflowRunner(
            fixture.execute,
            auto_approve_confirm=True,
            journal=self.journal,
        )
        original = builtin_workflows()["gmail-calendar-schedule"]
        workflow = replace(
            original,
            steps=tuple(
                replace(
                    step,
                    params=step.params
                    | {
                        "reviewed_title": SYNTHETIC_DATE_REFERENCE["title"],
                        "reviewed_recipient": SYNTHETIC_DATE_REFERENCE["recipient"],
                    },
                )
                if step.step_id == "save"
                else step
                for step in original.steps
            ),
        )

        save_gate = runner.run(workflow, dry_run=False)
        self.assertEqual(save_gate.records[-1].step_id, "save")
        self.assertEqual(save_gate.records[-1].status, "awaiting_confirm")
        self.assertEqual(fixture.effects, [])
        self.assertEqual([row.status for row in self.journal.recent()], [JournalStatus.VERIFIED] * 3)

        send_gate = runner.approve_and_resume(save_gate, "save")
        self.assertEqual(send_gate.records[-1].step_id, "send")
        self.assertEqual(send_gate.records[-1].status, "awaiting_confirm")
        self.assertEqual(fixture.effects, [("Calendar", "calendar.save")])
        self.assertEqual([row.status for row in self.journal.recent()], [JournalStatus.VERIFIED] * 5)
        self.assertEqual(fixture.results["save"]["notify"], False)

        runner.cancel(send_gate)
        self.assertNotIn(("Gmail", "mail.send"), fixture.effects)
        with self.assertRaisesRegex(ValueError, "No matching pending workflow"):
            runner.approve_and_resume(send_gate, "send")

        exported = self.journal.export_redacted()
        self.assertTrue(
            any(receipt["command_kind"] == "calendar.save" for receipt in exported["receipts"])
        )
        serialized = json.dumps(exported, sort_keys=True)
        self.assertNotIn(SYNTHETIC_DATE_REFERENCE["recipient"], serialized)
        self.assertNotIn(SYNTHETIC_DATE_REFERENCE["title"], serialized)

    def test_clearing_history_invalidates_a_paused_complex_workflow(self) -> None:
        fixture = _ComplexWorkflowFixture()
        runner = WorkflowRunner(fixture.execute, journal=self.journal)
        gate = runner.run(builtin_workflows()["notes-calendar-schedule"], dry_run=False)
        calls_before_clear = list(fixture.calls)

        self.assertEqual(gate.records[-1].step_id, "save")
        self.assertEqual(self.journal.clear_history(), 3)
        with self.assertRaisesRegex(ValueError, "History grants have been revoked"):
            runner.approve_and_resume(gate, "save")

        self.assertEqual(fixture.calls, calls_before_clear)
        self.assertEqual(fixture.effects, [])
        self.assertEqual(self.journal.recent(), [])


if __name__ == "__main__":
    unittest.main()
