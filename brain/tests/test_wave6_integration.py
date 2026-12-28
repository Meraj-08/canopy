"""Wave 6 offline end-to-end integration tests across merged Sections 1-10 contracts.

Offline synthetic fixtures only: no real apps, live capture, private data, live model
calls, Keychain access, network I/O, or runtime production wiring.

Actual tested paths vs. unwired boundaries / gaps on origin/main:
  1. ACTUAL MERGED RUNTIME PATHS (tested directly through CanopyBrainServer / recovery.py
     / ActionJournal / TaskPlan / capability_registry via existing harnesses):
     - TaskPlan parsing, verified receipt observation, and capability_registry projection
       inside BrainSession.run_task (recovery.py).
     - Changed Mail matches invalidating prepared approval (not_sent pre-commit refusal
       and mismatched archive receipt counts) and Wait/Continue count-correction redirects.
     - Wait (task.pause / task.unsent / task.resume) and Stop (task.dismiss / history.check
       / history.checked) fencing in CanopyBrainServer + SQLite ActionJournal.
     - Uncertain canvas draw / handwriting and timed-out drawing write fences preventing
       follow-on writes across same session, peer sessions, and server restart.
  2. MERGED STANDALONE CONTRACTS COMPOSED VIA TEST-ONLY OWNER BRIDGE (_Wave6OwnerBridge):
     - TaskReferences (task_references.py), task_correction.reconcile (task_correction.py),
       and task_preparation.Preparation (task_preparation.py) are merged on origin/main
       but NOT YET wired into server.py or recovery.py. Tests compose them against real
       ActionJournal / receipt / TaskPlan state using an explicit test-only bridge (which
       clears references_suspended manually on Continue) without claiming runtime owner
       integration exists. Stop tests pass preclassified intent=Intent.STOP (testing Stop
       contract behavior, not Hindi/Hinglish intent parsing).
  3. EXPLICIT MISSING BOUNDARIES & GAPS (never faked, no dependency on unmerged PRs):
     - Section 9 future demonstration-learned reusable procedure entry point (gap only).
     - Runtime owner wiring for TaskReferences, task_correction, and task_preparation.
     - Python wire bridge for Swift LocalObservationTracker (PR #298).
     - Capability registry descriptors for mail, canvas, and Section 8 creative adapters.
     - Multi-step Intent.UNDO (currently Decision.UNSUPPORTED in task_correction).
"""
from __future__ import annotations

import gc
import json
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from uuid import UUID
from weakref import ref

_TESTS_DIR = Path(__file__).resolve().parent
_SRC_DIR = _TESTS_DIR.parent / "src"
if str(_SRC_DIR) not in sys.path:
    sys.path.insert(0, str(_SRC_DIR))

from canopy_brain import task_preparation as prep
from canopy_brain.capability_registry import (
    InvalidPlan,
    describe,
    discover,
    validate_plan,
)
from canopy_brain.commands import parse_command
from canopy_brain.realtime.live_contract import LiveScope
from canopy_brain.redirect import ArchiveRevision
from canopy_brain.storage.journal import ActionJournal, JournalStatus
from canopy_brain.task_correction import (
    Advice,
    Correction,
    Decision,
    Edit,
    Intent,
    Outstanding,
    reconcile,
)
from canopy_brain.task_plan import (
    ConstraintKind,
    Obstacle,
    RegistryStep,
    ResultKind,
    TaskPlan,
)
from canopy_brain.task_references import ReferenceEvidence, TaskReferences

if __package__:
    from .test_g3_receipt_reconciliation import (
        FIGMA,
        HANDWRITING_1,
        MAIL,
        MAIL_GOAL,
        MAIL_SCOPE,
        STROKE_1,
        STROKE_2,
        _OfflineHarness,
    )
    from .test_general_act import GeneralActFixture, button, sent, verified
else:
    if str(_TESTS_DIR) not in sys.path:
        sys.path.insert(0, str(_TESTS_DIR))
    from test_g3_receipt_reconciliation import (
        FIGMA,
        HANDWRITING_1,
        MAIL,
        MAIL_GOAL,
        MAIL_SCOPE,
        STROKE_1,
        STROKE_2,
        _OfflineHarness,
    )
    from test_general_act import GeneralActFixture, button, sent, verified


# Explicit inventory of missing boundaries on origin/main for owner visibility.
WAVE6_MISSING_BOUNDARIES: dict[str, str] = {
    "section9_demonstration_procedures": (
        "GAP ONLY: No demonstration-learned reusable procedure proposal, review/approval, "
        "redacted local store, or capability_registry procedure entry point is merged on origin/main."
    ),
    "runtime_task_references_owner": (
        "TaskReferences is merged standalone; server.py/recovery.py do not yet own a "
        "TaskReferences instance or expose a Swift handle-revalidation transport."
    ),
    "runtime_task_correction_owner": (
        "task_correction.reconcile is merged standalone; server.py task.pause/task.resume/"
        "task.dismiss do not yet pass (TaskPlan, journal Outstanding, receipt_count) to it."
    ),
    "runtime_task_preparation_owner": (
        "task_preparation.Preparation is merged standalone; recovery.py does not yet overlap "
        "advisory capability hint preparation or invalidate on Change events."
    ),
    "registry_mail_canvas_creative": (
        "capability_registry covers 14 verified native actions (open, inspect, focus, type, "
        "ax_set, move_window, maximize, minimize, scroll, new_document, verify, everyday, "
        "cross_drag, display_focus); mail, canvas, and Section 8 creative adapters remain "
        "outside the registry."
    ),
    "continuous_perception_python_bridge": (
        "Swift LocalObservationTracker (PR #298) is isolated in CanopyBrainClient with no "
        "Python wire consumer in canopy_brain yet."
    ),
    "multi_step_undo": (
        "task_correction.reconcile returns Decision.UNSUPPORTED for Intent.UNDO; server.py "
        "only supports single-step move_window/maximize undo."
    ),
}

TEXTEDIT_SCOPE = LiveScope("com.apple.TextEdit", 101, "wave6-task", "consent-1", 1, "local:fixture")
FINDER_SCOPE = replace(TEXTEDIT_SCOPE, app_id="com.apple.finder", window_id=102)
NOTES_SCOPE = replace(TEXTEDIT_SCOPE, app_id="com.apple.Notes", window_id=103)
MAIL_SCOPE_LIVE = replace(TEXTEDIT_SCOPE, app_id=MAIL, window_id=700)

H1, H2, H3, H4 = (UUID(int=i) for i in range(1, 5))


def _encode(steps: list, constraints: list | None = None) -> str:
    return json.dumps([constraints or [], steps], ensure_ascii=False, separators=(",", ":"))


class _Wave6OwnerBridge:
    """Test-only local owner coordinator bridging merged standalone Wave 1-5 contracts.

    This bridge exists strictly inside tests to compose real merged APIs (TaskPlan,
    capability_registry, TaskReferences, task_correction, task_preparation) with real
    ActionJournal / receipt outputs. Production server.py/recovery.py do NOT wire
    TaskReferences, task_correction, or task_preparation yet.
    """

    def __init__(self, task_id: str, plan: TaskPlan, journal: ActionJournal, scope: LiveScope) -> None:
        self.task_id = task_id
        self.plan: TaskPlan | None = plan
        self.journal = journal
        self.scope = scope
        self.now: float = 0.0
        self.scope_epoch: int = 1
        self.provider_epoch: int = 1
        self.approval_epoch: int = 1
        self.references_suspended: bool = False
        self.receipts: list[dict] = []
        self.prefix: tuple[RegistryStep, ...] = ()
        self.revalidate_calls: list[tuple[str, UUID, LiveScope, LiveScope]] = []
        self.evidence: dict[UUID, ReferenceEvidence | None] = {}
        self.prep = prep.Preparation()
        self.refs = self._new_refs(scope, plan.plan_revision)

    def _new_refs(self, scope: LiveScope, revision: int) -> TaskReferences:
        return TaskReferences(
            scope,
            revision,
            current_plan=lambda tid: self.plan if tid == self.task_id else None,
            revalidate=self._revalidate,
            clock=lambda: self.now,
        )

    def _revalidate(
        self, cmd_id: str, handle: UUID, source: LiveScope, current: LiveScope
    ) -> ReferenceEvidence | None:
        self.revalidate_calls.append((cmd_id, handle, source, current))
        if handle in self.evidence:
            return self.evidence[handle]
        return ReferenceEvidence((handle,), True, True)

    def begin_lookahead(self, current_node: int) -> prep.Ticket | None:
        assert self.plan is not None
        ticket = self.prep.begin(
            self.plan, current_node, scope=self.scope_epoch, provider=self.provider_epoch
        )
        if ticket is not None:
            self.prep.prepare(ticket)
        return ticket

    def take_lookahead(self, ticket: prep.Ticket, plan: TaskPlan | None = None) -> tuple[prep.Hint, ...]:
        target = self.plan if plan is None else plan
        if target is None:
            return ()
        return self.prep.take(ticket, target, scope=self.scope_epoch, provider=self.provider_epoch)

    def commit_verified_step(
        self,
        node: int,
        cmd_id: str,
        line: str,
        *,
        target_app: str,
        evidence_text: str,
        handle: UUID | None = None,
        parent_cmd_id: str | None = None,
        handle_scope: LiveScope | None = None,
        verified_clause: str | None = None,
        activated: str | None = None,
    ) -> tuple[RegistryStep, ...]:
        assert self.plan is not None
        cmd = parse_command(line)
        jid = self.journal.record_intent(
            session_id="wave6-session",
            permit_id=f"permit-{cmd_id}",
            command_kind=cmd.kind.value,
            target_app=target_app,
            action_id=cmd_id,
        )
        assert self.journal.mark(jid, JournalStatus.VERIFIED, reason="verified")
        row: dict = {
            "action": cmd.kind.value,
            "evidence": evidence_text,
            "evidence_source": "ax_readback",
        }
        if activated is not None:
            row["activated"] = activated
        self.receipts.append(row)
        clause = verified_clause if verified_clause is not None else self.plan.steps[node - 1].objective
        self.plan = self.plan.observe(node, self.receipts, clause, cmd_id=cmd_id)
        projected = self.plan.project([(node, cmd_id, cmd)], prefix=self.prefix)
        assert projected is not None, f"Expected valid registry projection for {line!r}"
        validate_plan([step.as_step() for step in projected])
        self.prefix = projected
        if handle is not None:
            ok = self.refs.remember(
                cmd_id,
                handle,
                scope=handle_scope or self.scope,
                plan_revision=self.plan.plan_revision,
                parent=parent_cmd_id,
            )
            assert ok, f"Expected verified handle {cmd_id!r} to register"
        return projected

    def journal_outstanding(self, extra: tuple[Outstanding, ...] = ()) -> tuple[Outstanding, ...]:
        # Real unresolved ActionJournal entries become Outstanding fences for reconcile().
        rows = tuple(
            Outstanding(rec.action_id, None, None) for rec in self.journal.unresolved()
        )
        return rows + extra

    def apply_correction(
        self,
        request: Correction,
        *,
        extra_outstanding: tuple[Outstanding, ...] = (),
        extra_receipts: int = 0,
    ) -> Advice:
        assert self.plan is not None
        advice = reconcile(
            self.task_id,
            self.plan,
            request,
            outstanding=self.journal_outstanding(extra_outstanding),
            receipt_count=len(self.receipts) + extra_receipts,
        )
        if advice.invalidate_approvals:
            self.approval_epoch += 1
            if advice.decision == Decision.STOP:
                self.prep.invalidate(prep.Change.STOP)
            elif advice.decision == Decision.PAUSE:
                self.prep.invalidate(prep.Change.WAIT)
            else:
                self.prep.invalidate(prep.Change.EDIT)
        if advice.purge_references:
            self.refs.purge()
            self.references_suspended = False
        elif advice.suspend_references:
            self.references_suspended = True
        if advice.decision == Decision.STOP:
            self.plan = None
            self.prefix = ()
        elif advice.decision == Decision.RECHECK and advice.proposal is not None and advice.proposal is not self.plan:
            self.plan = advice.proposal
        return advice

    def resolve_if_allowed(
        self, cmd_id: str, *, scope: LiveScope | None = None, original: bool = False
    ) -> UUID | None:
        if self.references_suspended or self.plan is None:
            return None
        return self.refs.resolve(
            cmd_id,
            scope=scope or self.scope,
            plan_revision=self.plan.plan_revision,
            original=original,
        )


# =============================================================================
# PART A — ACTUAL MERGED RUNTIME PATHS (TaskPlan + capability_registry in recovery.py)
# =============================================================================


class TestRuntimePlanningAndCapabilityProjection(GeneralActFixture):
    """Tests the real merged TaskPlan + capability_registry wiring in recovery.py."""

    async def test_runtime_plan_projection_grows_on_verified_steps_and_drops_on_unproven_step(self):
        # 1. Verified multi-step plan projects through capability_registry inside recovery.py.
        goal = 'Open TextEdit, create a new document, and type "Sample"'
        steps = [
            ["app", "TextEdit", []],
            ["document", "create a new document", [1]],
            ["text", 'type "Sample"', [2]],
        ]
        payload = _encode(steps)
        old_field = button(2, "Old", "AXTextArea")
        new_editor = button(4, "Untitled", "AXTextArea", focused=True)

        task = await self.run_goal(
            [
                f"plan 1 {payload} :: open TextEdit",
                "node 2 :: new_document",
                'node 3 :: type "Sample"',
                'done "Completed"',
                "complete",
            ],
            [
                (verified("Foreground app verified"), [old_field], "com.apple.TextEdit", 71),
                (
                    verified("AX verified a new focused blank unsaved TextEdit document"),
                    [new_editor],
                    "com.apple.TextEdit",
                    72,
                ),
                (
                    verified("AX selection replacement matched"),
                    [new_editor],
                    "com.apple.TextEdit",
                    72,
                ),
            ],
            goal,
        )
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "new_document", "type"])
        # Prompts after steps 1, 2, 3 carry bounded registry_actions without leaking cmd_id/params.
        self.assertEqual(self.prompts[1]["task_plan"]["registry_actions"], [[1, "open"]])
        self.assertEqual(
            self.prompts[2]["task_plan"]["registry_actions"],
            [[1, "open"], [2, "new_document"]],
        )
        self.assertEqual(
            self.prompts[3]["task_plan"]["registry_actions"],
            [[1, "open"], [2, "new_document"], [3, "type"]],
        )
        for cmd in self.commands:
            self.assertNotIn(cmd["cmd_id"], json.dumps(self.prompts[3]["task_plan"]))
        self.assertNotIn("parameters", self.prompts[3]["task_plan"])

        # 2. Dispatched-only (unproven) step freezes sent node, drops projection, blocks child.
        self.setUp()
        unproven_goal = "Open TextEdit then press Export then inspect TextEdit"
        unproven_steps = [
            ["app", "TextEdit", []],
            ["control", "Export", [1]],
            ["observation", "inspect TextEdit", [2]],
        ]
        unproven_payload = _encode(unproven_steps)
        task2 = await self.run_goal(
            [
                f"plan 1 {unproven_payload} :: open TextEdit",
                "node 2 :: ax_press #7",
                'done "Checked"',
            ],
            [
                (verified("Foreground app verified"), [button(7, "Export")], "com.apple.TextEdit", 72),
                (sent(), [button(7, "Export")], "com.apple.TextEdit", 72),
            ],
            unproven_goal,
        )
        self.assertEqual(task2["status"], "dispatched", task2)
        self.assertEqual(self.prompts[1]["task_plan"]["registry_actions"], [[1, "open"]])
        self.assertEqual(self.prompts[2]["task_plan"]["sent"], [2])
        self.assertEqual(self.prompts[2]["task_plan"]["ready"], [])
        self.assertNotIn("registry_actions", self.prompts[2]["task_plan"])


# =============================================================================
# PART B — END-TO-END CROSS-CONTRACT INTEGRATION (via test-only owner bridge)
# =============================================================================


class TestEndToEndWaveContractsWithOwnerBridge(unittest.TestCase):
    """Composes real TaskPlan, capability_registry, TaskReferences, task_correction,
    task_preparation, and SQLite ActionJournal end-to-end via _Wave6OwnerBridge."""

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.journal = ActionJournal(self.root / "wave6.db")
        self.addCleanup(self.journal.close)

    def _six_step_bridge(self) -> tuple[_Wave6OwnerBridge, str]:
        goal = "Open TextEdit, new document, type Draft, then open Finder, inspect and maximize"
        bounds = [["destination", "Finder"], ["restriction", "Draft"]]
        steps = [
            ["app", "TextEdit", []],
            ["document", "new document", [1]],
            ["text", "Draft", [2]],
            ["app", "Finder", [3]],
            ["observation", "inspect", [4]],
            ["window", "maximize", [5]],
        ]
        plan = TaskPlan.parse(goal, _encode(steps, bounds))
        return _Wave6OwnerBridge("wave6-task", plan, self.journal, TEXTEDIT_SCOPE), goal

    def test_e2e_plan_project_prepare_reference_and_mid_task_correction(self):
        bridge, _ = self._six_step_bridge()
        initial_plan = bridge.plan
        assert initial_plan is not None

        # 1. Predictive lookahead prepares one-use capability hints without retaining goal text.
        t1 = bridge.begin_lookahead(1)
        self.assertIsNotNone(t1)
        hints1 = bridge.take_lookahead(t1)
        self.assertEqual(hints1, (prep.Hint(2, (describe("new_document"),)),))
        # One-use: second take returns empty even on identical plan/epochs.
        self.assertEqual(bridge.take_lookahead(t1), ())
        self.assertNotIn("Draft", repr((t1, vars(bridge.prep))))
        self.assertEqual(bridge.plan, initial_plan)

        # 2. Execute and journal steps 1-3 with verified receipts, projections, and handle lineage.
        bridge.commit_verified_step(
            1, "c1", "open TextEdit", target_app="com.apple.TextEdit",
            evidence_text="Foreground app verified", activated="TextEdit",
            handle=H1, handle_scope=TEXTEDIT_SCOPE,
        )
        bridge.commit_verified_step(
            2, "c2", "new_document", target_app="com.apple.TextEdit",
            evidence_text="Blank document focused",
            handle=H2, parent_cmd_id="c1", handle_scope=TEXTEDIT_SCOPE,
        )
        bridge.commit_verified_step(
            3, "c3", 'type "Draft"', target_app="com.apple.TextEdit",
            evidence_text="AX field value matched",
            handle=H3, parent_cmd_id="c2", handle_scope=TEXTEDIT_SCOPE,
        )
        self.assertEqual(self.journal.unresolved_count(), 0)
        self.assertEqual(len(self.journal.recent()), 3)
        self.assertEqual(bridge.resolve_if_allowed("c3", scope=FINDER_SCOPE, original=True), H1)
        self.assertEqual(bridge.resolve_if_allowed("c3", scope=FINDER_SCOPE, original=False), H3)
        self.assertEqual(bridge.revalidate_calls[-1], ("c3", H3, TEXTEDIT_SCOPE, FINDER_SCOPE))

        # 3. Build a speculative step-4 projection (Finder) and an in-flight Preparation ticket.
        assert bridge.plan is not None
        speculative_finder = bridge.plan.project(
            [(4, "c4-finder", parse_command("open Finder"))], prefix=bridge.prefix
        )
        self.assertIsNotNone(speculative_finder)
        self.assertIsNone(speculative_finder[-1].receipt)
        pre_edit_plan = bridge.plan
        pending_ticket = bridge.begin_lookahead(4)
        self.assertIsNotNone(pending_ticket)
        pre_edit_approval_epoch = bridge.approval_epoch

        # 4. Mid-task correction changes unexecuted destination Finder -> Notes.
        edit_req = Correction(
            "wave6-task",
            1,
            "Actually open Notes instead",
            (Edit(ConstraintKind.DESTINATION, "Finder", "Notes"),),
        )
        advice = bridge.apply_correction(edit_req)
        self.assertEqual(advice.decision, Decision.RECHECK)
        self.assertEqual(advice.affected, (4, 5, 6))
        self.assertTrue(advice.invalidate_approvals)
        self.assertTrue(advice.purge_references)
        self.assertGreater(bridge.approval_epoch, pre_edit_approval_epoch)
        revised = bridge.plan
        assert revised is not None
        self.assertEqual(revised.plan_revision, 2)
        self.assertIn("open Notes", revised.goal)
        self.assertEqual(revised.ready, (4,))

        # 5. Stale artifacts fail closed after correction:
        #    (a) old Preparation ticket discarded even against the exact plan that created it,
        self.assertEqual(bridge.take_lookahead(pending_ticket, plan=pre_edit_plan), ())
        self.assertEqual(bridge.take_lookahead(pending_ticket, plan=revised), ())
        #    (b) old speculative Finder projection rejected; ONLY proven 3-step prefix survives,
        self.assertIsNone(revised.project([], prefix=speculative_finder))
        rebound = revised.project([(4, "c4-notes", parse_command("open Notes"))], prefix=bridge.prefix)
        self.assertIsNotNone(rebound)
        self.assertEqual([(s.cmd_id, s.plan_revision, s.receipt) for s in rebound], [
            ("c1", 1, 1), ("c2", 1, 2), ("c3", 1, 3), ("c4-notes", 2, None),
        ])
        self.assertEqual(rebound[-1].depends_on, ("c3",))
        self.assertEqual(len(validate_plan([s.as_step() for s in rebound])), 4)
        #    (c) old TaskReferences purged (zero revalidate calls after purge),
        calls_before = len(bridge.revalidate_calls)
        self.assertIsNone(bridge.refs.resolve("c2", scope=TEXTEDIT_SCOPE, plan_revision=1))
        self.assertIsNone(bridge.refs.resolve("c2", scope=NOTES_SCOPE, plan_revision=2))
        self.assertEqual(len(bridge.revalidate_calls), calls_before)
        #    (d) replaying rev-1 correction is STALE and does not bump approval epoch.
        epoch_after = bridge.approval_epoch
        stale = bridge.apply_correction(edit_req)
        self.assertEqual(stale.decision, Decision.STALE)
        self.assertFalse(stale.invalidate_approvals)
        self.assertFalse(stale.purge_references)
        self.assertEqual(bridge.approval_epoch, epoch_after)

    def test_e2e_completed_affected_step_requires_inspection_and_rejects_auto_undo(self):
        bridge, _ = self._six_step_bridge()
        bridge.commit_verified_step(
            1, "c1", "open TextEdit", target_app="com.apple.TextEdit",
            evidence_text="Foreground app verified", activated="TextEdit",
            handle=H1, handle_scope=TEXTEDIT_SCOPE,
        )
        bridge.commit_verified_step(
            2, "c2", "new_document", target_app="com.apple.TextEdit",
            evidence_text="Blank document focused",
            handle=H2, parent_cmd_id="c1", handle_scope=TEXTEDIT_SCOPE,
        )
        bridge.commit_verified_step(
            3, "c3", 'type "Draft"', target_app="com.apple.TextEdit",
            evidence_text="AX field value matched",
            handle=H3, parent_cmd_id="c2", handle_scope=TEXTEDIT_SCOPE,
        )
        # Editing constraint "Draft" owned by already-completed step 3 must require inspection.
        edit_done = Correction(
            "wave6-task",
            1,
            "Actually write Final instead",
            (Edit(ConstraintKind.RESTRICTION, "Draft", "Final"),),
        )
        advice = bridge.apply_correction(edit_done)
        self.assertEqual(advice.decision, Decision.INSPECT)
        self.assertEqual(advice.affected, (3, 4, 5, 6))
        self.assertIsNone(advice.proposal)
        self.assertTrue(advice.invalidate_approvals)
        self.assertTrue(advice.purge_references)
        self.assertIsNone(bridge.refs.resolve("c3", scope=TEXTEDIT_SCOPE, plan_revision=1))

        # Multi-step Undo is explicitly unsupported (never silently guessed).
        undo = bridge.apply_correction(
            Correction("wave6-task", 1, "Undo the last two changes", intent=Intent.UNDO)
        )
        self.assertEqual(undo.decision, Decision.UNSUPPORTED)
        self.assertIsNone(undo.proposal)
        self.assertTrue(undo.invalidate_approvals)


# =============================================================================
# PART C — CHANGED MAIL MATCHES INVALIDATING APPROVAL (Real Server + Contracts)
# =============================================================================


class TestChangedMailMatchesInvalidateApproval(_OfflineHarness):
    """End-to-end offline scenarios where changed Mail matches invalidate prior approval."""

    async def test_changed_mail_matches_before_commit_invalidates_approval_and_blocks_direct_archive(self):
        """Pre-commit not_sent due to changed Mail matches must invalidate prepared_mail
        and block a direct archive retry until a fresh verified mail prepare runs."""
        client = await self.open_client(app=MAIL)
        # Planner naively attempts mail archive again without a fresh mail prepare.
        client.install_script([
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            'done "Finished"',
        ])
        client.send("input.text.append", {"text": MAIL_GOAL})

        prepare = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(prepare["args"]["operation"], "prepare")
        client.send_observation(MAIL, cmd_id=prepare["cmd_id"])
        client.send("action.result", {
            "cmd_id": prepare["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })

        first_archive = (await client.read("action.execute", skip={"task.progress"})).data
        self.assertEqual(first_archive["args"]["operation"], "archive")
        # Verified mail prepare pinned the expected archive proof onto the in-flight effect.
        self.assertIsNotNone(client.session.pending_effect)
        self.assertEqual(
            client.session.pending_effect.expected_archive_proof,
            "Mail archive verified 3, kept 5",
        )
        client.send_observation(MAIL, cmd_id=first_archive["cmd_id"])
        client.send("action.result", {
            "cmd_id": first_archive["cmd_id"], "ok": False, "verified": False,
            "retryable": True, "partial_change": False, "dispatch_certainty": "not_sent",
            "message": "Mail changed. Nothing was sent. Review the message list again.",
            "evidence": "",
        })

        # Real server must NOT dispatch the second mail archive on stale approval.
        events = await client.drain_until("task.updated")
        self.assertFalse(any(e.type == "action.execute" for e in events))
        self.assertEqual(len(client.dispatched), 2)
        self.assertIsNone(client.session.mail_selection)
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.NOT_SENT)
        await client.close()

        # Recovery requires a fresh verified mail prepare reflecting the new match count (4).
        fresh = await self.open_client(app=MAIL)
        fresh.install_script([
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            'done "Finished"',
            "complete",
        ])
        fresh.send("input.text.append", {"text": MAIL_GOAL})
        p2 = (await fresh.read("action.execute", skip={"task.started", "task.progress"})).data
        fresh.send_observation(MAIL, cmd_id=p2["cmd_id"])
        fresh.send("action.result", {
            "cmd_id": p2["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 4, kept 5",
        })
        a2 = (await fresh.read("action.execute", skip={"task.progress"})).data
        self.assertNotEqual(a2["cmd_id"], first_archive["cmd_id"])
        self.assertNotEqual(a2["permit"]["permit_id"], first_archive["permit"]["permit_id"])
        fresh.send_observation(MAIL, cmd_id=a2["cmd_id"])
        fresh.send("action.result", {
            "cmd_id": a2["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 4, kept 5",
        })
        done = (await fresh.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(done["status"], "completed")
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.VERIFIED)

        # Cross-contract boundary: off-plan Mail is outside capability_registry (project -> None)
        # and an extra settled Mail receipt forces Decision.INSPECT in task_correction.reconcile.
        plan = TaskPlan.parse("Open Mail then inspect Mail", _encode(
            [["app", "Mail", []], ["observation", "inspect Mail", [1]]],
            [["source", "Mail"]],
        ))
        self.assertIsNone(plan.project([(1, "m1", parse_command(f"mail archive {MAIL_SCOPE} 5"))]))
        obs_plan = plan.observe(
            1, [{"action": "open", "activated": "Mail", "evidence": "Foreground app verified"}],
            cmd_id="open-mail",
        )
        # receipt_count=2 reflects the settled off-plan Mail archive beyond len(obs_plan.results)==1.
        advice = reconcile(
            "mail-task",
            obs_plan,
            Correction("mail-task", 1, "Continue", intent=Intent.CONTINUE),
            outstanding=(),
            receipt_count=2,
        )
        self.assertEqual(advice.decision, Decision.INSPECT)
        self.assertIsNone(advice.proposal)
        self.assertTrue(advice.invalidate_approvals)

    async def test_changed_mail_archive_count_in_receipt_retains_fence_and_freezes_contracts(self):
        """If Mail archive reports a different count than the reviewed selection (2 vs 3),
        server.py must reject the receipt, retain ActionJournal UNCERTAIN fence, block peer
        writes, and freeze task_correction & TaskReferences."""
        client = await self.open_client(app=MAIL)
        client.install_script([
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            'done "Finished"',
        ])
        client.send("input.text.append", {"text": MAIL_GOAL})

        prepare = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        client.send_observation(MAIL, cmd_id=prepare["cmd_id"])
        client.send("action.result", {
            "cmd_id": prepare["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })
        archive = (await client.read("action.execute", skip={"task.progress"})).data
        client.send_observation(MAIL, cmd_id=archive["cmd_id"])
        # Changed match count (2 instead of reviewed 3) invalidates the archive proof.
        client.send("action.result", {
            "cmd_id": archive["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 2, kept 5",
        })
        events = await client.drain_until("task.updated")
        self.assertNotEqual(events[-1].data["task"]["status"], "completed")
        self.assertIsNotNone(client.session.pending_effect)
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.UNCERTAIN)

        # Peer session attempting another Mail write is blocked by the persisted fence.
        peer = await self.open_client(app=MAIL)
        peer.install_script([f"mail archive {MAIL_SCOPE} 5"])
        peer.send("input.text.append", {"text": MAIL_GOAL})
        peer_events = await peer.drain_until("task.updated")
        self.assertEqual(peer_events[-1].data["task"]["status"], "handoff")
        self.assertEqual(peer.dispatched, [])

        # Bridge the actual unresolved ActionJournal entry into Wave 3/4 contracts.
        plan = TaskPlan.parse("Open Mail then inspect Mail", _encode(
            [["app", "Mail", []], ["observation", "inspect Mail", [1]]],
            [["source", "Mail"]],
        ))
        bridge = _Wave6OwnerBridge("wave6-task", plan, self.server.journal, MAIL_SCOPE_LIVE)
        bridge.plan = plan.observe(
            1, [{"action": "open", "activated": "Mail", "evidence": "Foreground app verified"}],
            cmd_id="open-mail",
        )
        bridge.receipts.append({"action": "open", "activated": "Mail", "evidence": "Foreground app verified"})

        # Unresolved Mail journal entry forces RECONCILE for both EDIT and CONTINUE.
        for req in (
            Correction("wave6-task", 1, "Continue", intent=Intent.CONTINUE),
            Correction("wave6-task", 1, "Use Notes", (Edit(ConstraintKind.SOURCE, "Mail", "Notes"),)),
        ):
            advice = bridge.apply_correction(req)
            self.assertEqual(advice.decision, Decision.RECONCILE)
            self.assertEqual(len(advice.outstanding), 1)
            self.assertIsNone(advice.proposal)
            self.assertTrue(advice.invalidate_approvals)

        # Unverified Mail archive cmd_id can never enter TaskReferences or call revalidate.
        calls_before = len(bridge.revalidate_calls)
        self.assertFalse(
            bridge.refs.remember(archive["cmd_id"], H1, scope=MAIL_SCOPE_LIVE, plan_revision=1)
        )
        self.assertEqual(len(bridge.revalidate_calls), calls_before)

    async def test_mail_pause_with_count_correction_invalidates_prior_approval_and_forces_fresh_review(self):
        """Pausing an in-flight Mail archive with task.unsent and resuming with a count
        correction must invalidate the prior keep-0 scope, force inspect + fresh prepare +
        fresh archive with review='required', and reject replay of the old resume_id."""
        c1 = await self.open_client(app=MAIL)
        c1.install_script([
            f"mail prepare {MAIL_SCOPE} 0",
            f"mail archive {MAIL_SCOPE} 0",
        ])
        archive_all_goal = MAIL_GOAL.replace("archive messages", "archive all messages").replace(
            ", keeping the newest 5", ""
        )
        c1.send("input.text.append", {"text": archive_all_goal})
        progress = (await c1.read("task.progress", skip={"task.started"})).data
        token = progress["id"]

        p1 = (await c1.read("action.execute", skip={"task.progress"})).data
        self.assertEqual(p1["args"]["operation"], "prepare")
        self.assertEqual(p1["args"]["count"], 0)
        c1.send_observation(MAIL, cmd_id=p1["cmd_id"])
        c1.send("action.result", {
            "cmd_id": p1["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 8, kept 0",
        })

        a1 = (await c1.read("action.execute", skip={"task.progress"})).data
        self.assertEqual(a1["args"]["operation"], "archive")
        c1.send("task.pause")
        await c1.read("task.pausing")
        c1.send("task.unsent", {"cmd_id": a1["cmd_id"]})
        paused = (await c1.read("task.paused", skip={"task.updated", "budget.update"})).data
        self.assertEqual(paused, {"resume_id": token, "uncertain": False})
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        await c1.close()

        # Verify ArchiveRevision contract rejects stale keep=0 and direct archive without prepare.
        revised_scope = ArchiveRevision("Work", "Inbox", "failed PR", 5)
        self.assertFalse(revised_scope.permits(parse_command(f"mail prepare {MAIL_SCOPE} 0"), MAIL))
        self.assertFalse(revised_scope.permits(parse_command(f"mail archive {MAIL_SCOPE} 5"), MAIL))
        self.assertTrue(revised_scope.permits(parse_command(f"mail prepare {MAIL_SCOPE} 5"), MAIL))

        # Resume on a fresh session with count correction -> inspect -> fresh prepare -> fresh archive.
        c2 = await self.open_client(app=MAIL)
        c2.install_script([
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            'done "Finished"',
            "complete",
        ])
        c2.send("task.resume", {
            "resume_id": token,
            "text": "resume",
            "correction": "Actually keep the newest 5",
        })
        inspect_cmd = (await c2.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(inspect_cmd["kind"], "inspect")
        c2.send_observation(MAIL, cmd_id=inspect_cmd["cmd_id"])
        c2.send("action.result", {
            "cmd_id": inspect_cmd["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Inspected",
        })

        for op, proof in (("prepare", "selection"), ("archive", "archive")):
            cmd = (await c2.read("action.execute", skip={"task.progress"})).data
            self.assertEqual(cmd["kind"], "mail")
            self.assertEqual(cmd["args"]["operation"], op)
            self.assertEqual(cmd["args"]["count"], 5)
            self.assertEqual(cmd["args"]["review"], "required")
            self.assertNotEqual(cmd["permit"]["session_id"], a1["permit"]["session_id"])
            c2.send_observation(MAIL, cmd_id=cmd["cmd_id"])
            c2.send("action.result", {
                "cmd_id": cmd["cmd_id"], "ok": True, "verified": True, "approved": True,
                "partial_change": False, "dispatch_certainty": "observed_effect",
                "evidence": f"Mail {proof} verified 3, kept 5",
            })

        done = (await c2.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(done["status"], "completed")
        await c2.close()

        # Replaying the consumed resume_id must fail closed with zero dispatches.
        c3 = await self.open_client(app=MAIL)
        c3.send("task.resume", {"resume_id": token, "text": "resume"})
        replayed = (await c3.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(replayed["status"], "blocked")
        self.assertEqual(c3.dispatched, [])


# =============================================================================
# PART D — WAIT / CONTINUE AND STOP END-TO-END (Real Server + Contracts)
# =============================================================================


class TestWaitContinueAndStopEndToEnd(_OfflineHarness):
    """End-to-end Wait/Continue and Stop across CanopyBrainServer, ActionJournal,
    TaskPlan, TaskReferences, task_correction, and task_preparation."""

    async def test_wait_and_continue_preserve_fences_suspend_references_and_invalidate_lookahead(self):
        # 1. Real server: Pause without task.unsent -> uncertain=True, resume_id=None, fence kept.
        c1 = await self.open_client(app=MAIL)
        c1.install_script([f"mail prepare {MAIL_SCOPE} 5", f"mail archive {MAIL_SCOPE} 5"])
        c1.send("input.text.append", {"text": MAIL_GOAL})
        p1 = (await c1.read("action.execute", skip={"task.started", "task.progress"})).data
        c1.send_observation(MAIL, cmd_id=p1["cmd_id"])
        c1.send("action.result", {
            "cmd_id": p1["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })
        a1 = (await c1.read("action.execute", skip={"task.progress"})).data
        c1.send("task.pause")
        await c1.read("task.pausing")
        paused = (await c1.read("task.paused", skip={"task.updated", "history.check", "budget.update"})).data
        self.assertIsNone(paused["resume_id"])
        self.assertTrue(paused["uncertain"])
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        await c1.close()

        # 2. Cross-contract Wait while ActionJournal has an unresolved write:
        plan = TaskPlan.parse(
            "Open TextEdit, new document, type Draft",
            _encode(
                [["app", "TextEdit", []], ["document", "new document", [1]], ["text", "Draft", [2]]],
                [["restriction", "Draft"]],
            ),
        )
        bridge = _Wave6OwnerBridge("wave6-task", plan, self.server.journal, TEXTEDIT_SCOPE)
        bridge.commit_verified_step(
            1, "c1", "open TextEdit", target_app="com.apple.TextEdit",
            evidence_text="Foreground app verified", activated="TextEdit",
            handle=H1, handle_scope=TEXTEDIT_SCOPE,
        )
        pre_wait_ticket = bridge.begin_lookahead(2)
        self.assertIsNotNone(pre_wait_ticket)

        # Wait (PAUSE): invalidates approvals, suspends (does not purge) references, pauses Preparation.
        wait_advice = bridge.apply_correction(Correction("wave6-task", 1, "Wait", intent=Intent.PAUSE))
        self.assertEqual(wait_advice.decision, Decision.PAUSE)
        self.assertTrue(wait_advice.invalidate_approvals)
        self.assertTrue(wait_advice.suspend_references)
        self.assertFalse(wait_advice.purge_references)
        self.assertEqual(len(wait_advice.outstanding), 1)
        self.assertTrue(bridge.references_suspended)
        self.assertIsNone(bridge.resolve_if_allowed("c1"))
        self.assertEqual(bridge.take_lookahead(pre_wait_ticket), ())
        self.assertIsNone(bridge.begin_lookahead(2))

        # Continue while journal fence is STILL unresolved -> RECONCILE (never RECHECK!).
        blocked_continue = bridge.apply_correction(
            Correction("wave6-task", 1, "Continue from there", intent=Intent.CONTINUE)
        )
        self.assertEqual(blocked_continue.decision, Decision.RECONCILE)
        self.assertIsNone(blocked_continue.proposal)
        self.assertTrue(blocked_continue.suspend_references)
        self.assertFalse(blocked_continue.purge_references)
        self.assertTrue(bridge.references_suspended)

        # 3. Once the unresolved Mail entry is settled (e.g., via task.unsent / history.checked),
        #    Continue returns RECHECK with the unchanged plan, still invalidating old approvals.
        unresolved = self.server.journal.unresolved()
        self.assertEqual(len(unresolved), 1)
        self.assertTrue(self.server.journal.release_checked(unresolved[0].action_id))
        self.assertEqual(self.server.journal.unresolved_count(), 0)

        epoch_before = bridge.approval_epoch
        cont_advice = bridge.apply_correction(
            Correction("wave6-task", 1, "Continue from there", intent=Intent.CONTINUE)
        )
        self.assertEqual(cont_advice.decision, Decision.RECHECK)
        self.assertIs(cont_advice.proposal, bridge.plan)
        self.assertTrue(cont_advice.invalidate_approvals)
        self.assertGreater(bridge.approval_epoch, epoch_before)
        self.assertTrue(cont_advice.suspend_references)
        self.assertFalse(cont_advice.purge_references)

        # Fresh validation + Preparation.resume(): old ticket stays dead, fresh ticket works,
        # and dormant TaskReferences resolves ONLY via fresh revalidate inside original 120s TTL.
        bridge.prep.resume()
        self.assertEqual(bridge.take_lookahead(pre_wait_ticket), ())
        fresh_ticket = bridge.begin_lookahead(2)
        self.assertIsNotNone(fresh_ticket)
        self.assertEqual(
            bridge.take_lookahead(fresh_ticket),
            (prep.Hint(3, (describe("type"), describe("ax_set"))),),
        )
        bridge.now = 50.0  # Clock still ticking across Wait.
        bridge.references_suspended = False
        calls_before = len(bridge.revalidate_calls)
        self.assertEqual(bridge.resolve_if_allowed("c1"), H1)
        self.assertEqual(len(bridge.revalidate_calls), calls_before + 1)

        # 4. Real server clean Wait (with task.unsent) -> plain Continue (task.resume)
        #    requires fresh inspect + fresh permit and rejects replay of the consumed token.
        w_client = await self.open_client(app=MAIL)
        w_client.install_script([f"mail prepare {MAIL_SCOPE} 5", f"mail archive {MAIL_SCOPE} 5"])
        w_client.send("input.text.append", {"text": MAIL_GOAL})
        p_w = (await w_client.read("action.execute", skip={"task.started", "task.progress"})).data
        w_client.send_observation(MAIL, cmd_id=p_w["cmd_id"])
        w_client.send("action.result", {
            "cmd_id": p_w["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })
        a_w = (await w_client.read("action.execute", skip={"task.progress"})).data
        w_client.send("task.pause")
        await w_client.read("task.pausing")
        w_client.send("task.unsent", {"cmd_id": a_w["cmd_id"]})
        w_paused = (await w_client.read("task.paused", skip={"task.updated", "budget.update"})).data
        self.assertFalse(w_paused["uncertain"])
        resume_token = w_paused["resume_id"]
        self.assertIsInstance(resume_token, str)
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        await w_client.close()

        r_client = await self.open_client(app=MAIL)
        r_client.install_script([f"mail prepare {MAIL_SCOPE} 5", f"mail archive {MAIL_SCOPE} 5", 'done "Finished"', "complete"])
        r_client.send("task.resume", {"resume_id": resume_token, "text": "resume"})
        first_resumed = (await r_client.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(first_resumed["kind"], "inspect")
        self.assertNotIn(resume_token, self.server.paused)
        self.assertNotEqual(first_resumed["cmd_id"], a_w["cmd_id"])
        self.assertNotEqual(first_resumed["permit"]["permit_id"], a_w["permit"]["permit_id"])
        r_client.send("task.dismiss")
        await r_client.drain_until("task.updated")
        await r_client.close()
        for row in self.server.journal.unresolved():
            self.server.journal.release_checked(row.action_id)

        # Replaying the consumed resume_token on another session must fail closed.
        replay_client = await self.open_client(app=MAIL)
        replay_client.send("task.resume", {"resume_id": resume_token, "text": "resume"})
        replay_done = (await replay_client.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(replay_done["status"], "blocked")
        self.assertEqual(replay_client.dispatched, [])
        await replay_client.close()

        # 5. Wait followed by TTL expiry (120s) retires dormant references even without purge,
        #    and Wait followed by an ambiguous correction ("Use the other window") purges them.
        bridge.now = 120.0
        self.assertIsNone(bridge.resolve_if_allowed("c1"))
        # Fresh bridge for Wait -> ambiguous correction purge check.
        bridge2 = _Wave6OwnerBridge("wave6-task", plan, self.server.journal, TEXTEDIT_SCOPE)
        bridge2.commit_verified_step(
            1, "c1-wait-ambig", "open TextEdit", target_app="com.apple.TextEdit",
            evidence_text="Foreground app verified", activated="TextEdit",
            handle=H1, handle_scope=TEXTEDIT_SCOPE,
        )
        wait2 = bridge2.apply_correction(Correction("wave6-task", 1, "Wait", intent=Intent.PAUSE))
        self.assertEqual(wait2.decision, Decision.PAUSE)
        self.assertFalse(wait2.purge_references)
        ambiguous = bridge2.apply_correction(Correction("wave6-task", 1, "Use the other window"))
        self.assertEqual(ambiguous.decision, Decision.CLARIFY)
        self.assertTrue(ambiguous.purge_references)
        self.assertIsNone(ambiguous.proposal)
        self.assertIsNone(bridge2.refs.resolve("c1-wait-ambig", scope=TEXTEDIT_SCOPE, plan_revision=1))

    async def test_stop_halts_runtime_retains_fence_purges_references_and_closes_preparation(self):
        # 1. Real server: Stop (task.dismiss) during in-flight Mail archive.
        client = await self.open_client(app=MAIL)
        client.install_script([f"mail prepare {MAIL_SCOPE} 5", f"mail archive {MAIL_SCOPE} 5"])
        client.send("input.text.append", {"text": MAIL_GOAL})
        p1 = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        client.send_observation(MAIL, cmd_id=p1["cmd_id"])
        client.send("action.result", {
            "cmd_id": p1["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })
        a1 = (await client.read("action.execute", skip={"task.progress"})).data

        client.send("task.dismiss")
        notice = (await client.read("history.check")).data
        self.assertEqual(notice["kind"], "mail")
        self.assertEqual(notice["cmd_id"], a1["cmd_id"])
        stopped_task = (await client.read("task.updated")).data["task"]
        self.assertEqual(stopped_task["status"], "stopped")
        self.assertTrue(client.session.stopped)
        self.assertFalse(client.session.mic_authorized)
        self.assertFalse(client.session.screen_authorized)
        self.assertEqual(self.server.journal.unresolved_count(), 1)

        # Post-Stop inputs and late receipts fail closed with zero new dispatches.
        for kind, payload in (
            ("input.text.append", {"text": "Continue"}),
            ("task.resume", {"resume_id": "stale"}),
            ("confirm.reply", {"approved": True}),
            ("action.result", {
                "cmd_id": a1["cmd_id"], "ok": True, "verified": True, "approved": True,
                "partial_change": False, "dispatch_certainty": "observed_effect",
                "evidence": "Mail archive verified 3, kept 5",
            }),
        ):
            client.send(kind, payload)
            self.assertEqual((await client.next_event()).type, "error")
        self.assertEqual(len(client.dispatched), 2)

        # Peer session is fenced until exact one-use history.checked token is acknowledged.
        peer = await self.open_client(app=MAIL)
        peer.install_script([f"mail archive {MAIL_SCOPE} 5"])
        peer.send("input.text.append", {"text": MAIL_GOAL})
        self.assertEqual((await peer.drain_until("task.updated"))[-1].data["task"]["status"], "handoff")
        self.assertEqual(peer.dispatched, [])

        # 2. Cross-contract Stop (English, Hindi, Hinglish): terminal at owner, purges refs,
        #    and permanently closes Preparation even if resume() is called afterwards.
        for idx, utterance in enumerate(("Stop", "रुको", "ruk jao"), 1):
            with self.subTest(utterance=utterance):
                plan = TaskPlan.parse(
                    "Open TextEdit, new document, type Draft",
                    _encode([["app", "TextEdit", []], ["document", "new document", [1]], ["text", "Draft", [2]]]),
                )
                bridge = _Wave6OwnerBridge("wave6-task", plan, self.server.journal, TEXTEDIT_SCOPE)
                cmd_key = f"c1-stop-{idx}"
                bridge.commit_verified_step(
                    1, cmd_key, "open TextEdit", target_app="com.apple.TextEdit",
                    evidence_text="Foreground app verified", activated="TextEdit",
                    handle=H1, handle_scope=TEXTEDIT_SCOPE,
                )
                pre_stop_plan = bridge.plan
                ticket = bridge.begin_lookahead(2)
                self.assertIsNotNone(ticket)
                bridge.plan = bridge.plan.mark_sent(2)

                stop_advice = bridge.apply_correction(
                    Correction("wave6-task", 1, utterance, intent=Intent.STOP)
                )
                self.assertEqual(stop_advice.decision, Decision.STOP)
                self.assertEqual(stop_advice.sent, (2,))
                self.assertEqual(len(stop_advice.outstanding), 1)
                self.assertIsNone(stop_advice.proposal)
                self.assertTrue(stop_advice.invalidate_approvals)
                self.assertTrue(stop_advice.purge_references)
                self.assertIsNone(bridge.plan)

                # References permanently purged; zero revalidate calls.
                calls_before = len(bridge.revalidate_calls)
                self.assertIsNone(bridge.refs.resolve(cmd_key, scope=TEXTEDIT_SCOPE, plan_revision=1))
                self.assertFalse(bridge.refs.remember(cmd_key, H2, scope=TEXTEDIT_SCOPE, plan_revision=1))
                self.assertEqual(len(bridge.revalidate_calls), calls_before)

                # Preparation permanently closed by Change.STOP even after mistaken resume().
                bridge.prep.resume()
                self.assertEqual(bridge.take_lookahead(ticket, plan=pre_stop_plan), ())
                self.assertIsNone(bridge.prep.begin(plan, 1, scope=1, provider=1))

        # Exact history.checked releases the server Stop fence once; replay returns False.
        client.send("history.checked", {"token": notice["token"]})
        self.assertTrue((await client.read("history.result")).data["released"])
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        client.send("history.checked", {"token": notice["token"]})
        self.assertFalse((await client.read("history.result")).data["released"])


# =============================================================================
# PART E — STALE REFERENCES END-TO-END
# =============================================================================


class TestStaleReferencesEndToEnd(unittest.TestCase):
    """End-to-end verification that every stale-reference vector fails closed and purges."""

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self._db_seq = 0

    def _ready_bridge(self) -> _Wave6OwnerBridge:
        self._db_seq += 1
        journal = ActionJournal(self.root / f"refs-{self._db_seq}.db")
        self.addCleanup(journal.close)
        goal = "Open TextEdit, inspect TextEdit, focus Editor"
        steps = [
            ["app", "TextEdit", []],
            ["observation", "inspect TextEdit", [1]],
            ["control", "Editor", [2]],
        ]
        plan = TaskPlan.parse(goal, _encode(steps, [["source", "TextEdit"]]))
        bridge = _Wave6OwnerBridge("wave6-task", plan, journal, TEXTEDIT_SCOPE)
        bridge.commit_verified_step(
            1, "r1", "open TextEdit", target_app="com.apple.TextEdit",
            evidence_text="Foreground app verified", activated="TextEdit",
            handle=H1, handle_scope=TEXTEDIT_SCOPE,
        )
        bridge.commit_verified_step(
            2, "r2", "inspect TextEdit", target_app="com.apple.TextEdit",
            evidence_text="Window observed",
            handle=H2, parent_cmd_id="r1", handle_scope=FINDER_SCOPE,
        )
        return bridge

    def test_stale_references_fail_closed_across_all_invalidation_vectors(self):
        # 1. Layer/element reorder producing 0 or >1 matches purges permanently.
        for bad_matches in ((), (H3,), (H2, H3)):
            with self.subTest(bad_matches=bad_matches):
                bridge = self._ready_bridge()
                bridge.evidence[H2] = ReferenceEvidence(bad_matches, True, True)
                self.assertIsNone(bridge.resolve_if_allowed("r2", scope=NOTES_SCOPE))
                # Restoring unique match afterwards cannot revive the purged map.
                bridge.evidence.clear()
                self.assertIsNone(bridge.resolve_if_allowed("r2", scope=NOTES_SCOPE))

        # 2. App permission or provider consent revocation purges permanently.
        for denied in (
            ReferenceEvidence((H2,), False, True),
            ReferenceEvidence((H2,), True, False),
            None,
        ):
            with self.subTest(denied=denied):
                bridge = self._ready_bridge()
                bridge.evidence[H2] = denied
                self.assertIsNone(bridge.resolve_if_allowed("r2", scope=FINDER_SCOPE))
                bridge.evidence.clear()
                self.assertIsNone(bridge.resolve_if_allowed("r2", scope=FINDER_SCOPE))

        # 3. Scope, provider, task, or window drift purges BEFORE calling revalidate,
        #    and Change.SCOPE / Change.PROVIDER invalidates pending Preparation hints.
        for change, drift in (
            (prep.Change.SCOPE, dict(scope_id="consent-2")),
            (prep.Change.PROVIDER, dict(provider="remote:other")),
            (prep.Change.SCOPE, dict(task_id="other-task")),
            (prep.Change.SCOPE, dict(window_id=None)),
        ):
            with self.subTest(drift=drift):
                bridge = self._ready_bridge()
                p2 = TaskPlan.parse(
                    "Open TextEdit, new document",
                    _encode([["app", "TextEdit", []], ["document", "new document", [1]]]),
                )
                ticket = bridge.prep.begin(p2, 1, scope=1, provider=1)
                self.assertIsNotNone(ticket)
                bridge.prep.prepare(ticket)
                bridge.prep.invalidate(change)
                self.assertEqual(bridge.prep.take(ticket, p2, scope=1, provider=1), ())

                bridge.revalidate_calls.clear()
                self.assertIsNone(bridge.resolve_if_allowed("r2", scope=replace(FINDER_SCOPE, **drift)))
                self.assertEqual(bridge.revalidate_calls, [])
                # Map is permanently purged even back on original scope.
                self.assertIsNone(bridge.resolve_if_allowed("r2", scope=FINDER_SCOPE))

        # 4. Monotonic 120s TTL: derivation at t=119 does not extend; t=120 fails closed,
        #    and expiry/stop occurring mid-revalidation discards the response.
        bridge = self._ready_bridge()
        bridge.now = 119.0
        bridge.commit_verified_step(
            3, "r3", "focus #7", target_app="com.apple.TextEdit",
            evidence_text="AX focus matched",
            handle=H3, parent_cmd_id="r2", handle_scope=NOTES_SCOPE,
        )
        self.assertEqual(bridge.resolve_if_allowed("r3", scope=NOTES_SCOPE, original=True), H1)
        bridge.now = 120.0
        self.assertIsNone(bridge.resolve_if_allowed("r3", scope=NOTES_SCOPE))
        self.assertIsNone(bridge.resolve_if_allowed("r1", scope=TEXTEDIT_SCOPE))

        # Mid-revalidation expiry fails closed.
        bridge_race = self._ready_bridge()
        clock_now = [0.0]

        def expire_during_check(cmd_id, handle, source, current):
            clock_now[0] = 120.0
            return ReferenceEvidence((handle,), True, True)

        race_refs = TaskReferences(
            TEXTEDIT_SCOPE,
            1,
            current_plan=lambda tid: bridge_race.plan if tid == "wave6-task" else None,
            revalidate=expire_during_check,
            clock=lambda: clock_now[0],
        )
        self.assertFalse(race_refs.remember("r1", H1, scope=TEXTEDIT_SCOPE, plan_revision=1))

        # 5. Replan (revise) cannot rebind rev-1 Results into rev-2, and a reconstructed
        #    equal-by-value TaskPlan (simulating checkpoint resume) purges pre-pause handles.
        bridge_rev = self._ready_bridge()
        assert bridge_rev.plan is not None
        revised_plan = bridge_rev.plan.revise(
            _encode([
                ["app", "TextEdit", []],
                ["observation", "inspect TextEdit", [1]],
                ["control", "Editor", [2]],
            ], [["source", "TextEdit"]])
        )
        self.assertEqual(revised_plan.plan_revision, 2)
        self.assertEqual(revised_plan.results[0].plan_revision, 1)
        bridge_rev.plan = revised_plan
        self.assertIsNone(bridge_rev.refs.resolve("r1", scope=TEXTEDIT_SCOPE, plan_revision=1))
        rev2_refs = bridge_rev._new_refs(TEXTEDIT_SCOPE, 2)
        self.assertFalse(rev2_refs.remember("r1", H1, scope=TEXTEDIT_SCOPE, plan_revision=2))

        bridge = self._ready_bridge()
        assert bridge.plan is not None
        reconstructed = replace(
            bridge.plan,
            results=tuple(replace(r) for r in bridge.plan.results),
        )
        self.assertEqual(reconstructed.results, bridge.plan.results)
        self.assertIsNot(reconstructed.results[0], bridge.plan.results[0])
        bridge.plan = reconstructed
        bridge.revalidate_calls.clear()
        self.assertIsNone(bridge.resolve_if_allowed("r2", scope=FINDER_SCOPE))
        self.assertEqual(bridge.revalidate_calls, [])

        # 6. Speculative projected cmd_id (receipt=None) and sent-only cmd_id never enter
        #    TaskReferences and never reach Swift revalidate.
        bridge = self._ready_bridge()
        assert bridge.plan is not None
        speculative = bridge.plan.project([(3, "guess-focus", parse_command("focus #9"))], prefix=bridge.prefix)
        self.assertIsNotNone(speculative)
        self.assertIsNone(speculative[-1].receipt)
        bridge.revalidate_calls.clear()
        self.assertFalse(bridge.refs.remember("guess-focus", H4, scope=TEXTEDIT_SCOPE, plan_revision=1))
        bridge.plan = bridge.plan.mark_sent(3)
        self.assertFalse(bridge.refs.remember("guess-focus", H4, scope=TEXTEDIT_SCOPE, plan_revision=1))
        self.assertEqual(bridge.revalidate_calls, [])

        # 7. Preparation weakref + epoch drift: plan replacement or epoch bump discards hints.
        goal = "Open TextEdit, new document"
        p = TaskPlan.parse(goal, _encode([["app", "TextEdit", []], ["document", "new document", [1]]]))
        owner = prep.Preparation()
        t = owner.begin(p, 1, scope=1, provider=1)
        owner.prepare(t)
        self.assertEqual(owner.take(t, p, scope=2, provider=1), ())
        self.assertEqual(owner.take(t, p, scope=1, provider=1), ())
        weak_p = ref(p)
        t2 = owner.begin(p, 1, scope=2, provider=1)
        del p
        gc.collect()
        self.assertIsNone(weak_p())
        owner.prepare(t2)
        recreated = TaskPlan.parse(goal, _encode([["app", "TextEdit", []], ["document", "new document", [1]]]))
        self.assertEqual(owner.take(t2, recreated, scope=2, provider=1), ())


# =============================================================================
# PART F — UNCERTAIN DRAWING PREVENTING FOLLOW-ON WRITE (Real Server + Contracts)
# =============================================================================


class TestUncertainDrawingPreventsFollowOnWrite(_OfflineHarness):
    """End-to-end verification that an unverified or timed-out drawing retains the
    ActionJournal write fence, blocks follow-on writes across sessions/restart, and
    freezes correction/reference/preparation contracts until explicit history.checked."""

    UNVERIFIED_DRAW_RESULT = {
        "ok": True,
        "verified": False,
        "partial_change": False,
        "dispatch_certainty": "dispatched",
        "change_observed": False,
        "approved": True,
        "evidence": "I sent the gesture but couldn’t verify the change on the canvas.",
    }

    async def test_uncertain_draw_fences_follow_on_writes_across_restart_and_freezes_contracts(self):
        secret_note = "synthetic-canvas-secret-phrase"
        s1 = await self.open_client(app=FIGMA, with_frame=True)
        s1.install_script([STROKE_1, STROKE_2, 'done "Finished"'])
        s1.send("input.text.append", {"text": f"Draw two strokes for {secret_note}"})

        first = (await s1.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(first["kind"], "canvas")
        self.assertEqual(first["args"]["canvas_op"], "draw")
        s1.send_observation(FIGMA, cmd_id=first["cmd_id"], with_frame=True)
        s1.send("action.result", {"cmd_id": first["cmd_id"], **self.UNVERIFIED_DRAW_RESULT})

        events = await s1.drain_until("task.updated")
        # Follow-on changed stroke MUST NOT dispatch in the same session.
        self.assertFalse(any(e.type == "action.execute" for e in events))
        self.assertEqual(len(s1.dispatched), 1)
        self.assertIsNotNone(s1.session.pending_effect)
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        unresolved_row = self.server.journal.unresolved()[0]
        self.assertEqual(unresolved_row.status, JournalStatus.UNCERTAIN)
        self.assertEqual(unresolved_row.reason, "unknown_effect")
        await s1.close()

        # Verify no synthetic private goal text leaked into on-disk SQLite journal files.
        for db_file in self.root.iterdir():
            if db_file.is_file():
                self.assertNotIn(secret_note.encode(), db_file.read_bytes())

        # Restart server on the SAME SQLite journal DB; follow-on write must stay blocked.
        self.start_server(action_timeout=6.0)
        s2 = await self.open_client(app=FIGMA, with_frame=True)
        s2.install_script([STROKE_2, 'done "Finished"'])
        s2.send("input.text.append", {"text": "Draw a different second stroke on the canvas"})
        notice = (await s2.read("history.check", skip={"task.started", "task.progress"})).data
        self.assertEqual((notice["kind"], notice["app"]), ("canvas", FIGMA))
        done2 = (await s2.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(done2["status"], "handoff")
        self.assertEqual(s2.dispatched, [])

        # Cross-contract bridge with the real persisted unresolved drawing entry:
        plan = TaskPlan.parse(
            "Open TextEdit, new document",
            _encode([["app", "TextEdit", []], ["document", "new document", [1]]], [["source", "TextEdit"]]),
        )
        bridge = _Wave6OwnerBridge("wave6-task", plan, self.server.journal, TEXTEDIT_SCOPE)
        # (a) capability_registry / TaskPlan.project rejects canvas as off-registry.
        self.assertIsNone(plan.project([(1, first["cmd_id"], parse_command(STROKE_1))]))
        # (b) task_correction freezes on the persisted unresolved drawing entry.
        for req in (
            Correction("wave6-task", 1, "Continue", intent=Intent.CONTINUE),
            Correction("wave6-task", 1, "Use Notes", (Edit(ConstraintKind.SOURCE, "TextEdit", "Notes"),)),
        ):
            advice = bridge.apply_correction(req)
            self.assertEqual(advice.decision, Decision.RECONCILE)
            self.assertEqual(len(advice.outstanding), 1)
            self.assertIsNone(advice.proposal)
            self.assertTrue(advice.invalidate_approvals)
        # (c) TaskReferences refuses unverified drawing cmd_id without calling revalidate.
        calls_before = len(bridge.revalidate_calls)
        self.assertFalse(bridge.refs.remember(first["cmd_id"], H1, scope=TEXTEDIT_SCOPE, plan_revision=1))
        self.assertEqual(len(bridge.revalidate_calls), calls_before)
        # (d) Preparation refuses to look ahead on an Obstacle.REVIEW or sent plan.
        self.assertIsNone(
            bridge.prep.begin(replace(plan, obstacle=Obstacle.REVIEW), 1, scope=1, provider=1)
        )

        # Explicit one-use history.checked clears the fence once; replay returns False.
        s2.send("history.checked", {"token": notice["token"]})
        self.assertTrue((await s2.read("history.result", skip={"budget.update"})).data["released"])
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        s2.send("history.checked", {"token": notice["token"]})
        self.assertFalse((await s2.read("history.result", skip={"budget.update"})).data["released"])
        await s2.close()

        # Only after explicit reconciliation can a fresh session dispatch STROKE_2 and complete.
        s3 = await self.open_client(app=FIGMA, with_frame=True)
        s3.install_script([STROKE_2, 'done "Finished"', "complete"])
        s3.send("input.text.append", {"text": "Draw the second stroke now"})
        second = (await s3.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertNotEqual(second["cmd_id"], first["cmd_id"])
        self.assertNotEqual(second["permit"]["permit_id"], first["permit"]["permit_id"])
        s3.send_observation(FIGMA, cmd_id=second["cmd_id"], with_frame=True)
        s3.send("action.result", {
            "cmd_id": second["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "I saw the drawing along the sent path.",
        })
        done3 = (await s3.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(done3["status"], "completed")
        self.assertEqual(self.server.journal.unresolved_count(), 0)

    async def test_uncertain_handwriting_and_timed_out_drawing_prevent_follow_on_writes(self):
        # 1. Unverified canvas handwriting fences a follow-on stroke in the same session.
        c1 = await self.open_client(app=FIGMA, with_frame=True)
        c1.install_script([HANDWRITING_1, STROKE_2, 'done "Finished"'])
        c1.send("input.text.append", {"text": "Write Hello then draw a stroke"})
        hw = (await c1.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(hw["args"]["canvas_op"], "handwriting")
        c1.send_observation(FIGMA, cmd_id=hw["cmd_id"], with_frame=True)
        c1.send("action.result", {"cmd_id": hw["cmd_id"], **self.UNVERIFIED_DRAW_RESULT})
        events = await c1.drain_until("task.updated")
        self.assertFalse(any(e.type == "action.execute" for e in events))
        self.assertEqual(len(c1.dispatched), 1)
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        await c1.close()

        # 2. Timed-out drawing rejects foreign/unverified receipts and blocks follow-on write.
        self.start_server(action_timeout=6.0, journal_db=self.root / "draw-timeout.db")
        c2 = await self.open_client(app=FIGMA, with_frame=True)
        c2.install_script([STROKE_1, STROKE_2, 'done "Finished"'])
        c2.send("input.text.append", {"text": "Draw on the canvas"})
        first = (await c2.read("action.execute", skip={"task.started", "task.progress"})).data
        await self.clock.advance(c2.session.desktop.gesture_timeout)
        timed_out = (await c2.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(timed_out["status"], "timeout")
        while not c2.socket.sent.empty():
            c2.socket.sent.get_nowait()

        # Late unverified receipt cannot clear the timeout fence.
        c2.send("action.result", {"cmd_id": first["cmd_id"], **self.UNVERIFIED_DRAW_RESULT})
        self.assertEqual((await c2.next_event()).type, "error")
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        await c2.close()

        self.start_server(action_timeout=6.0, journal_db=self.root / "draw-timeout.db")
        c3 = await self.open_client(app=FIGMA, with_frame=True)
        c3.install_script([STROKE_2, 'done "Finished"'])
        c3.send("input.text.append", {"text": "Draw another stroke"})
        self.assertEqual((await c3.drain_until("task.updated"))[-1].data["task"]["status"], "handoff")
        self.assertEqual(c3.dispatched, [])


# =============================================================================
# PART G — EXPLICIT SECTION 9 & 10 GAPS AND FAIL-CLOSED BOUNDARIES
# =============================================================================


class TestSection9And10BoundariesAndGaps(unittest.TestCase):
    """Distinguishes current fail-closed boundaries from unmerged Section 9/10 gaps."""

    def test_off_registry_and_unregistered_procedure_capabilities_fail_closed(self):
        # capability_registry exposes strictly the 14 merged offline native capabilities.
        registered = {d.capability.value for d in discover()}
        self.assertEqual(
            registered,
            {
                "open", "inspect", "focus", "type", "ax_set",
                "move_window", "maximize", "minimize", "scroll",
                "new_document", "verify", "everyday", "cross_drag", "display_focus",
            },
        )
        # Unregistered procedure entry points and off-registry actions fail closed.
        for missing_cap in ("procedure.run", "procedure.execute", "mail", "canvas", "document.insert_image"):
            with self.subTest(capability=missing_cap), self.assertRaises(InvalidPlan):
                describe(missing_cap)
            with self.subTest(validate_plan=missing_cap), self.assertRaises(InvalidPlan):
                validate_plan([{
                    "cmd_id": "step1",
                    "capability": missing_cap,
                    "parameters": {},
                    "depends_on": [],
                }])
        # TaskPlan does not accept an unregistered "procedure" ResultKind.
        with self.assertRaises(ValueError):
            TaskPlan.parse("Run weekly report", _encode([["procedure", "weekly report", []]]))
        self.assertNotIn("procedure", {k.value for k in ResultKind})
        # General multi-step Undo remains unsupported at the correction contract boundary.
        plan = TaskPlan.parse("Open TextEdit", _encode([["app", "TextEdit", []]]))
        undo = reconcile(
            "wave6-task",
            plan,
            Correction("wave6-task", 1, "Undo last step", intent=Intent.UNDO),
            outstanding=(),
            receipt_count=0,
        )
        self.assertEqual(undo.decision, Decision.UNSUPPORTED)
        self.assertIsNone(undo.proposal)

    @unittest.skip(
        "GAP ONLY (Section 9): Future demonstration-learned reusable procedure entry point "
        "(observe authorized demonstration -> extract parameters -> user review & approval -> "
        "redacted local storage without passwords/tokens/raw recordings -> execute with fresh "
        "per-step validation and permissions) is not merged on origin/main. Kept as a skipped "
        "gap entry point without depending on unmerged PRs or faking a procedure implementation."
    )
    def test_gap_section9_future_demonstration_procedure_entry_point(self):
        raise AssertionError("Placeholder gap entry point; must remain skipped until Section 9 lands")


if __name__ == "__main__":
    unittest.main()
