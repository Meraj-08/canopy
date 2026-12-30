"""Offline regression tests for W13.5 registered capability validation and dispatch.

Offline synthetic fixtures only: no real apps, no live desktop input, no network,
no credentials, and no private data. Exercises both direct DesktopDispatch
integration and full BrainSession (SafetyGate + PermitIssuer + ActionJournal +
Undo stack + review_edit) integration.
"""
from __future__ import annotations

import asyncio
import json
import secrets
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import websockets
from websockets.exceptions import ConnectionClosedError
from websockets.frames import Close

_TESTS_DIR = Path(__file__).resolve().parent
_SRC_DIR = _TESTS_DIR.parent / "src"
if str(_SRC_DIR) not in sys.path:
    sys.path.insert(0, str(_SRC_DIR))

from canopy_brain.capability_registry import (
    ExecutionMode as RegistryMode,
    Fact,
    discover,
)
from canopy_brain.commands import parse_command
from canopy_brain.dispatch import (
    CapabilityExecutionContext,
    CapabilityRejection,
    DesktopDispatch,
    DispatchCertainty,
    execute_capability_plan,
    validate_registered_command,
)
from canopy_brain.goal_check import APP_NAMES
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode as ProtocolMode, make_owner_proof
from canopy_brain.safety import PermitIssuer
from canopy_brain.server import BrainSession, CanopyBrainServer, TaskRecord
from canopy_brain.storage.journal import ActionJournal, JournalStatus
from canopy_brain.task_plan import TaskPlan


def step(cmd_id: str, capability: str, *deps: str, **params) -> dict:
    return {
        "cmd_id": cmd_id,
        "capability": capability,
        "depends_on": list(deps),
        "parameters": params,
    }


def _bundle(app_name: str) -> str:
    for bundle, name in APP_NAMES.items():
        if name.lower() == app_name.lower():
            return bundle
    return app_name


class _OfflineDesktopRig:
    """Deterministic offline native responder for DesktopDispatch tests."""

    def __init__(
        self,
        *,
        session_id: str = "sess-w135",
        mode: RegistryMode = RegistryMode.DRIVE,
        drive_consent: bool = True,
        general_actions: bool = True,
        reviewed_edit_lease: bool = False,
        text_sharing: bool = False,
        active_app: str | None = None,
        observed_facts: frozenset[Fact] = frozenset(),
        known_elements: frozenset[int] | None = None,
        timeout: float = 0.5,
    ) -> None:
        self.session_id = session_id
        self.permits = PermitIssuer()
        self.sent: list[dict] = []
        self.outcomes: list[dict | BaseException] = []
        self.post_hooks: list = []

        self.mode = mode
        self.drive_consent = drive_consent
        self.general_actions = general_actions
        self.reviewed_edit_lease = reviewed_edit_lease
        self.text_sharing = text_sharing
        self.active_app = active_app
        self.observed_facts = set(observed_facts)
        self.observation_id = 1
        self.scope_id: str | None = "scope-1"
        self.window_id: int | None = 42
        self.capture_generation = 1
        self.stopped = False
        self.observation_invalidated = False
        self.capture_held = False
        self.scope_revoked = False
        self.has_secure_control = False
        self.has_unresolved_effect = False
        self.known_elements = set(known_elements) if known_elements is not None else None
        self.undoable_origins: dict[str, str] = {}

        self.desktop = DesktopDispatch(session_id, self._send, timeout=timeout)
        self.desktop.general = general_actions

    def context(self) -> CapabilityExecutionContext:
        return CapabilityExecutionContext(
            mode=self.mode,
            drive_consent=self.drive_consent,
            general_actions=self.general_actions,
            reviewed_edit_lease=self.reviewed_edit_lease,
            text_sharing=self.text_sharing,
            active_app=self.active_app,
            observed_facts=frozenset(self.observed_facts),
            observation_id=self.observation_id,
            scope_id=self.scope_id,
            window_id=self.window_id,
            capture_generation=self.capture_generation,
            stopped=self.stopped,
            observation_invalidated=self.observation_invalidated,
            capture_held=self.capture_held,
            scope_revoked=self.scope_revoked,
            has_secure_control=self.has_secure_control,
            has_unresolved_effect=self.has_unresolved_effect,
            known_elements=frozenset(self.known_elements) if self.known_elements is not None else None,
            undoable_origins=self.undoable_origins,
        )

    def issue_permit(self, wire: dict, _descriptor, ctx: CapabilityExecutionContext) -> dict:
        kind = wire["kind"]
        args = wire["args"]
        if kind == "open":
            target = ctx.active_bundle or _bundle(args["target"])
        elif kind == "display_focus":
            target = ctx.active_bundle or _bundle(args["app"])
        else:
            target = ctx.active_bundle or "com.apple.TextEdit"
        return self.permits.issue(
            session_id=self.session_id,
            cmd_id=wire["cmd_id"],
            target_app=target,
            frame_seq=self.observation_id,
            window_id=self.window_id,
            capture_generation=self.capture_generation,
        ).to_dict()

    async def _send(self, raw: str) -> None:
        envelope = Envelope.from_json(raw)
        assert envelope.type == "action.execute"
        self.sent.append(envelope.data)
        action = envelope.data
        outcome = self.outcomes.pop(0) if self.outcomes else self._default_outcome(action)
        hook = self.post_hooks.pop(0) if self.post_hooks else None
        if isinstance(outcome, BaseException):
            raise outcome
        if outcome is None:
            # Simulate lost reply (timeout).
            return
        if hook is not None:
            hook(action)
        elif outcome.get("ok") is True and outcome.get("verified") is True:
            self._apply_verified_observation(action, outcome)
        self.desktop.receive(
            Envelope("action.result", {"cmd_id": action["cmd_id"], **outcome}, session=self.session_id)
        )

    def _default_outcome(self, action: dict) -> dict:
        kind = action["kind"]
        if kind in ("inspect", "verify"):
            return {
                "ok": True,
                "verified": True,
                "evidence": f"AX {kind} verified",
                "dispatch_certainty": DispatchCertainty.NOT_SENT,
            }
        if kind == "everyday":
            app = action["permit"]["target_app"]
            proof = {
                "com.apple.finder": "Finder result verified.",
                "com.apple.Notes": "Notes result verified.",
                "com.apple.TextEdit": "TextEdit result verified.",
            }[app]
            return {
                "ok": True,
                "verified": True,
                "approved": True,
                "evidence": proof,
                "dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT,
            }
        if kind == "move_window" and action["args"].get("position") == "undo":
            return {
                "ok": True,
                "verified": True,
                "retryable": False,
                "evidence": "AX original window position and size restored",
                "dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT,
            }
        return {
            "ok": True,
            "verified": True,
            "evidence": f"AX {kind} verified",
            "dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT,
        }

    def _apply_verified_observation(self, action: dict, outcome: dict) -> None:
        kind = action["kind"]
        args = action["args"]
        certainty = outcome.get("dispatch_certainty")
        if kind == "open":
            self.active_app = _bundle(args["target"])
            self.observed_facts.difference_update({Fact.WINDOW, Fact.FOCUSED})
            self.observation_id += 1
        elif kind == "display_focus":
            self.active_app = _bundle(args["app"])
            self.observed_facts.discard(Fact.FOCUSED)
            self.observed_facts.add(Fact.WINDOW)
            self.observation_id += 1
        elif kind == "inspect":
            self.observed_facts.add(Fact.WINDOW)
            self.observation_id += 1
        elif kind == "focus":
            self.observed_facts.update({Fact.WINDOW, Fact.FOCUSED})
            self.observation_id += 1
        elif kind == "new_document":
            self.active_app = "com.apple.TextEdit"
            self.observed_facts.update({Fact.WINDOW, Fact.FOCUSED})
            self.observation_id += 1
        elif kind != "verify" and certainty != DispatchCertainty.NOT_SENT:
            self.observation_id += 1


class SupportedMultiStepCapabilityDispatchTests(unittest.IsolatedAsyncioTestCase):
    async def test_six_step_textedit_plan_verifies_ordering_preconditions_and_element_wire_shape(self):
        rig = _OfflineDesktopRig(known_elements=frozenset({1}))
        plan = [
            step("s1", "open", target="TextEdit"),
            step("s2", "inspect", "s1", app="TextEdit"),
            step("s3", "focus", "s2", element_ref=1),
            step("s4", "type", "s3", text="Sample"),
            step("s5", "inspect", "s4", app="TextEdit"),
            step("s6", "verify", "s5", expect="Sample"),
        ]

        outcome = await rig.desktop.execute_capability_plan(
            plan,
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )

        self.assertTrue(outcome.ok, outcome)
        self.assertEqual(outcome.status, "completed")
        self.assertEqual((outcome.dispatched_count, outcome.verified_count), (6, 6))
        self.assertIsNone(outcome.unresolved_effect)
        self.assertIn(Fact.VERIFIED, outcome.verified_facts)
        self.assertEqual([msg["kind"] for msg in rig.sent], ["open", "inspect", "focus", "type", "inspect", "verify"])
        # element_ref maps strictly to top-level wire `element`, never inside `args`.
        self.assertEqual(rig.sent[2]["element"], 1)
        self.assertEqual(rig.sent[2]["args"], {})
        self.assertEqual(rig.sent[3]["args"], {"text": "Sample"})
        self.assertEqual(rig.sent[3]["permit"]["target_app"], "com.apple.TextEdit")

    async def test_all_fourteen_registered_capabilities_execute_end_to_end(self):
        rig = _OfflineDesktopRig(text_sharing=True, known_elements=frozenset({1, 2}))
        plan = [
            step("c01", "open", target="TextEdit"),
            step("c02", "inspect", "c01", app="TextEdit"),
            step("c03", "move_window", "c02", app="TextEdit", position="left half"),
            step("c04", "inspect", "c03", app="TextEdit"),
            step("c05", "move_window", "c04", app="TextEdit", position="undo", value="c03"),
            step("c06", "inspect", "c05", app="TextEdit"),
            step("c07", "maximize", "c06", target="TextEdit"),
            step("c08", "inspect", "c07", app="TextEdit"),
            step("c09", "scroll", "c08", x=120, y=240, dx=0, dy=-300),
            step("c10", "inspect", "c09", app="TextEdit"),
            step("c11", "ax_set", "c10", element_ref=2, value="Hello"),
            step("c12", "inspect", "c11", app="TextEdit"),
            step("c13", "minimize", "c12", target="TextEdit"),
            step("c14", "display_focus", "c13", display="secondary", app="Notes"),
            step("c15", "everyday", "c14", operation="new_note"),
            step("c16", "open", "c15", target="Finder"),
            step("c17", "inspect", "c16", app="Finder"),
            step("c18", "cross_drag", "c17", x=50, y=60, dx=500, dy=300,
                 app="Finder", dest_app="Preview", expect="chart.png"),
            step("c19", "open", "c18", target="TextEdit"),
            step("c20", "new_document", "c19"),
            step("c21", "type", "c20", text="Done"),
            step("c22", "inspect", "c21", app="TextEdit"),
            step("c23", "focus", "c22", element_ref=1),
            step("c24", "verify", "c23", expect="Done"),
        ]

        outcome = await rig.desktop.execute_capability_plan(
            plan,
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )

        self.assertTrue(outcome.ok, outcome)
        self.assertEqual(outcome.verified_count, len(plan))
        covered = {msg["kind"] for msg in rig.sent}
        self.assertEqual(covered, {d.capability.value for d in discover()})

    async def test_executes_task_plan_registry_step_projections_directly(self):
        goal = "Open Notes, inspect Notes, minimize Notes, open TextEdit, inspect TextEdit, place left"
        nodes = [
            ["app", "Notes", []],
            ["observation", "inspect Notes", [1]],
            ["window", "minimize Notes", [2]],
            ["app", "TextEdit", [3]],
            ["observation", "inspect TextEdit", [4]],
            ["window", "place left", [5]],
        ]
        plan = TaskPlan.parse(goal, json.dumps([[], nodes]))
        lines = [
            "open Notes",
            "inspect Notes",
            "minimize Notes",
            "open TextEdit",
            "inspect TextEdit",
            'move_window TextEdit "left half"',
        ]
        projected = plan.project([(i, f"p{i}", parse_command(line)) for i, line in enumerate(lines, 1)])
        self.assertIsNotNone(projected)

        rig = _OfflineDesktopRig()
        outcome = await rig.desktop.execute_capability_plan(
            projected,
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )
        self.assertTrue(outcome.ok, outcome)
        self.assertEqual(outcome.verified_count, 6)
        self.assertEqual([s.capability for s in outcome.steps], [s.capability for s in projected])

    async def test_background_mode_allows_scoped_window_ops_and_blocks_drive_only_ops(self):
        rig = _OfflineDesktopRig(
            mode=RegistryMode.BACKGROUND,
            drive_consent=False,
            general_actions=False,
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW}),
        )
        allowed_plan = [
            step("b1", "move_window", app="TextEdit", position="left half"),
            step("b2", "inspect", "b1", app="TextEdit"),
            step("b3", "verify", "b2", expect="Document"),
        ]
        outcome = await rig.desktop.execute_capability_plan(
            allowed_plan,
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )
        self.assertTrue(outcome.ok, outcome)
        self.assertEqual(outcome.verified_count, 3)

        for disallowed in (
            [step("x1", "open", target="Finder")],
            [step("x1", "new_document")],
            [step("x1", "display_focus", display="primary", app="Finder")],
        ):
            with self.subTest(disallowed=disallowed[0]["capability"]):
                rig.sent.clear()
                rejected = await rig.desktop.execute_capability_plan(
                    disallowed,
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(rejected.ok)
                self.assertEqual(rejected.status, "blocked")
                self.assertEqual(rejected.dispatched_count, 0)
                self.assertEqual(rig.sent, [])


class RejectedUnknownStaleAndAuthorityTests(unittest.IsolatedAsyncioTestCase):
    async def test_unknown_and_off_registry_capabilities_fail_closed_with_zero_fallback(self):
        rig = _OfflineDesktopRig(
            text_sharing=True,
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW, Fact.FOCUSED}),
            known_elements=frozenset({1}),
        )
        for bad_step in (
            step("u1", "document.insert_image", path="a.png"),
            step("u2", "procedure.run", name="demo"),
            step("u3", "mail", operation="search", target="Work", value="Inbox", text="PR"),
            step("u4", "canvas", canvas_op="draw", x=10, y=20, dx=30, dy=40),
            step("u5", "ax_press", element_ref=1),
            step("u6", "click", element_ref=1),
            step("u7", "shell.exec", cmd="ls"),
        ):
            with self.subTest(capability=bad_step["capability"]):
                outcome = await rig.desktop.execute_capability_plan(
                    [bad_step],
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.status, "rejected")
                self.assertEqual(outcome.dispatch_certainty, DispatchCertainty.NOT_SENT)
                self.assertEqual(outcome.dispatched_count, 0)
                self.assertEqual(rig.sent, [])

                single = await rig.desktop.execute_capability_step(
                    bad_step,
                    context=rig.context(),
                    permit={"session_id": rig.session_id, "cmd_id": bad_step["cmd_id"], "target_app": "com.apple.TextEdit"},
                )
                self.assertFalse(single.ok)
                self.assertFalse(single.dispatched)
                self.assertEqual(single.dispatch_certainty, DispatchCertainty.NOT_SENT)
                self.assertEqual(rig.sent, [])

    async def test_authority_injection_bad_parameters_and_protected_apps_rejected_before_send(self):
        rig = _OfflineDesktopRig(
            text_sharing=True,
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW, Fact.FOCUSED}),
            known_elements=frozenset({1}),
        )
        rejected_plans = [
            [step("a", "open", target="TextEdit") | {"approved": True}],
            [step("a", "open", target="TextEdit") | {"verified": True}],
            [step("a", "open", target="1Password")],
            [step("a", "open", target="com.apple.securityagent")],
            [step("a", "open", target="Numbers")],
            [step("a", "focus", element_ref=True)],
            [step("a", "scroll", x=10, y=10, dx=5, dy=-100)],
            [step("a", "move_window", app="TextEdit", position=" undo ", value="m1")],
            [step("a", "type", text="Hello", review="required")],
            [step("a", "cross_drag", x=10, y=20, dx=80, dy=90,
                  app="TextEdit", dest_app="Preview", expect="Verify you are human")],
            [step("a", "cross_drag", x=10, y=20, dx=80, dy=90,
                  app="TextEdit", dest_app="Preview", expect="password")],
        ]
        for bad_plan in rejected_plans:
            with self.subTest(bad_plan=bad_plan):
                outcome = await rig.desktop.execute_capability_plan(
                    bad_plan,
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.dispatch_certainty, DispatchCertainty.NOT_SENT)
                self.assertEqual(outcome.dispatched_count, 0)
                self.assertEqual(rig.sent, [])

        # Smuggling Fact.TEXT_SHARING while text_sharing=False fails closed at context creation.
        with self.assertRaises(CapabilityRejection):
            CapabilityExecutionContext(
                text_sharing=False,
                observed_facts=frozenset({Fact.TEXT_SHARING}),
            )

    async def test_permissions_modes_ordering_and_preconditions_enforced(self):
        # 1. DRY_RUN, GUIDE, missing drive_consent, BACKGROUND+general_actions, missing text_sharing.
        for label, kwargs, plan in (
            ("dry_run", dict(mode=RegistryMode.DRY_RUN, general_actions=False), [step("a", "open", target="TextEdit")]),
            ("guide", dict(mode=RegistryMode.GUIDE, general_actions=False), [step("a", "open", target="TextEdit")]),
            ("no_drive_consent", dict(mode=RegistryMode.DRIVE, drive_consent=False), [step("a", "open", target="TextEdit")]),
            (
                "background_general",
                dict(mode=RegistryMode.BACKGROUND, general_actions=True, active_app="com.apple.TextEdit"),
                [step("a", "inspect", app="TextEdit")],
            ),
            (
                "missing_general_for_type",
                dict(general_actions=False, reviewed_edit_lease=False),
                [step("a", "open", target="TextEdit"), step("b", "new_document", "a"), step("c", "type", "b", text="Hi")],
            ),
            (
                "missing_text_sharing_for_everyday",
                dict(text_sharing=False),
                [step("a", "open", target="Notes"), step("b", "inspect", "a", app="Notes"),
                 step("c", "everyday", "b", operation="new_note")],
            ),
        ):
            with self.subTest(case=label):
                rig = _OfflineDesktopRig(**kwargs)
                outcome = await rig.desktop.execute_capability_plan(
                    plan,
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.status, "blocked")
                self.assertEqual(outcome.dispatched_count, 0)
                self.assertEqual(rig.sent, [])

        # 2. Ordering / precondition violations rejected up front.
        rig = _OfflineDesktopRig()
        for label, bad_plan in (
            ("missing_mutation_order", [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "scroll", "b", x=10, y=10, dx=0, dy=-100),
                step("d", "inspect", "a", app="TextEdit"),  # misses dependency on mutation c
            ]),
            ("stale_window_after_mutation", [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "move_window", "b", app="TextEdit", position="left half"),
                step("d", "focus", "c", element_ref=1),  # missing fresh inspect after move_window
            ]),
            ("missing_focus_before_type", [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "type", "b", text="Hi"),
            ]),
            ("double_undo", [
                step("a", "open", target="TextEdit"),
                step("b", "inspect", "a", app="TextEdit"),
                step("c", "move_window", "b", app="TextEdit", position="left half"),
                step("d", "inspect", "c", app="TextEdit"),
                step("e", "move_window", "d", app="TextEdit", position="undo", value="c"),
                step("f", "inspect", "e", app="TextEdit"),
                step("g", "move_window", "f", app="TextEdit", position="undo", value="c"),
            ]),
        ):
            with self.subTest(ordering_case=label):
                outcome = await rig.desktop.execute_capability_plan(
                    bad_plan,
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.dispatched_count, 0)
                self.assertEqual(rig.sent, [])

    async def test_mid_plan_revocation_drift_stale_ref_and_missing_observation_advance_halt_immediately(self):
        # 1. Mid-plan drive_consent revocation after step 1 blocks step 2 before send.
        rig = _OfflineDesktopRig()
        rig.outcomes = [
            {"ok": True, "verified": True, "evidence": "Foreground app verified",
             "dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT},
        ]

        def revoke_after_open(action):
            rig._apply_verified_observation(action, rig.outcomes[0] if rig.outcomes else {"dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT})
            rig.drive_consent = False

        rig.post_hooks = [revoke_after_open]
        outcome = await rig.desktop.execute_capability_plan(
            [step("s1", "open", target="TextEdit"), step("s2", "inspect", "s1", app="TextEdit")],
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )
        self.assertFalse(outcome.ok)
        self.assertEqual(outcome.status, "blocked")
        self.assertEqual(outcome.failed_step_id, "s2")
        self.assertEqual((outcome.dispatched_count, outcome.verified_count), (1, 1))
        self.assertEqual(len(rig.sent), 1)

        # 2. Active app drifts to Safari between step 1 and step 2 -> step 2 rejected as stale.
        rig = _OfflineDesktopRig()

        def drift_to_safari(action):
            rig.active_app = "com.apple.TextEdit"
            rig.observation_id += 1
            # Simulate user switching to Safari right after open verified.
            rig.post_drift = True

        orig_context = rig.context
        reads = 0

        def drifting_context():
            nonlocal reads
            reads += 1
            ctx = orig_context()
            # Read 1: plan check; Read 2: pre-s1; Read 3: live pre-send s1;
            # Read 4: post-s1 verify; Read 5: pre-s2 -> drifted!
            if reads >= 5:
                rig.active_app = "com.apple.Safari"
                return orig_context()
            return ctx

        outcome = await rig.desktop.execute_capability_plan(
            [step("s1", "open", target="TextEdit"), step("s2", "inspect", "s1", app="TextEdit")],
            context_provider=drifting_context,
            issue_permit=rig.issue_permit,
        )
        self.assertFalse(outcome.ok)
        self.assertEqual(outcome.status, "stale")
        self.assertEqual(outcome.failed_step_id, "s2")
        self.assertEqual(outcome.dispatched_count, 1)

        # 3. Stale element_ref (#1 vanishes before focus #1) -> rejected before send.
        rig = _OfflineDesktopRig(known_elements=frozenset({2}))
        outcome = await rig.desktop.execute_capability_plan(
            [
                step("s1", "open", target="TextEdit"),
                step("s2", "inspect", "s1", app="TextEdit"),
                step("s3", "focus", "s2", element_ref=1),
            ],
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )
        self.assertFalse(outcome.ok)
        self.assertEqual(outcome.status, "stale")
        self.assertEqual(outcome.failed_step_id, "s3")
        self.assertEqual((outcome.dispatched_count, outcome.verified_count), (2, 2))

        # 4. Native returns verified WITHOUT advancing observation_id -> step fails as stale, next step not sent.
        rig = _OfflineDesktopRig()
        rig.outcomes = [
            {"ok": True, "verified": True, "evidence": "Foreground app verified",
             "dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT},
        ]
        rig.post_hooks = [lambda _action: setattr(rig, "active_app", "com.apple.TextEdit")]  # no observation_id bump
        outcome = await rig.desktop.execute_capability_plan(
            [step("s1", "open", target="TextEdit"), step("s2", "inspect", "s1", app="TextEdit")],
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )
        self.assertFalse(outcome.ok)
        self.assertEqual(outcome.status, "stale")
        self.assertEqual(outcome.failed_step_id, "s1")
        self.assertEqual(outcome.dispatched_count, 1)
        self.assertEqual(outcome.verified_count, 0)
        self.assertEqual(outcome.unresolved_effect, "s1")

        # 5. Already-matched placement (NOT_SENT) does not record an undo origin.
        rig = _OfflineDesktopRig(
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW}),
        )
        rig.outcomes = [
            {"ok": True, "verified": True, "evidence": "AX placement already matched",
             "dispatch_certainty": DispatchCertainty.NOT_SENT},
            {"ok": True, "verified": True, "evidence": "AX inspect verified",
             "dispatch_certainty": DispatchCertainty.NOT_SENT},
        ]
        outcome = await rig.desktop.execute_capability_plan(
            [
                step("m1", "move_window", app="TextEdit", position="left half"),
                step("i2", "inspect", "m1", app="TextEdit"),
                step("u3", "move_window", "i2", app="TextEdit", position="undo", value="m1"),
            ],
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )
        self.assertFalse(outcome.ok)
        self.assertEqual(outcome.status, "stale")
        self.assertEqual(outcome.failed_step_id, "u3")
        self.assertEqual(outcome.dispatched_count, 2)

    async def test_permit_mismatch_and_bound_direct_execute_fail_closed_before_send(self):
        rig = _OfflineDesktopRig(
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW}),
            known_elements=frozenset({1}),
        )
        rig.desktop.bind_capability_context(rig.context, require_registered=True, allow_server_tags=False)

        # Wrong session_id / cmd_id / target_app / unknown capability all rejected with zero wire traffic.
        for wire, permit in (
            ({"cmd_id": "k1", "kind": "focus", "args": {}, "element": 1},
             {"session_id": "other-session", "cmd_id": "k1", "target_app": "com.apple.TextEdit"}),
            ({"cmd_id": "k2", "kind": "focus", "args": {}, "element": 1},
             {"session_id": rig.session_id, "cmd_id": "wrong-id", "target_app": "com.apple.TextEdit"}),
            ({"cmd_id": "k3", "kind": "focus", "args": {}, "element": 1},
             {"session_id": rig.session_id, "cmd_id": "k3", "target_app": "com.apple.Safari"}),
            ({"cmd_id": "k4", "kind": "focus", "args": {}, "element": 1},
             {"session_id": rig.session_id, "cmd_id": "k4", "target_app": "com.apple.securityagent"}),
            ({"cmd_id": "k5", "kind": "unknown.cap", "args": {}},
             {"session_id": rig.session_id, "cmd_id": "k5", "target_app": "com.apple.TextEdit"}),
        ):
            res = await rig.desktop.execute(wire, permit)
            self.assertFalse(res["ok"])
            self.assertEqual(res["dispatch_certainty"], DispatchCertainty.NOT_SENT)
            self.assertEqual(rig.sent, [])


class VerificationAndUnresolvedEffectsTests(unittest.IsolatedAsyncioTestCase):
    async def test_missing_dispatch_flag_does_not_override_delivery_evidence(self):
        for reply, expected in (
            (dict(status="blocked"), "not_sent"),
            (dict(status="failed", retryable=True, dispatch_certainty="not_sent"), "not_sent"),
            (dict(status="failed"), "possibly_sent"),
            (dict(status="timeout", _delivery_unknown=True), "possibly_sent"),
            (dict(status="failed", dispatch_certainty="possibly_sent"), "possibly_sent"),
        ):
            with self.subTest(reply=reply):
                rig = _OfflineDesktopRig()

                async def dispatch(*args):
                    return dict(reply, ok=False)

                outcome = await execute_capability_plan(
                    [step("p1", "open", target="TextEdit")],
                    context_provider=rig.context, dispatch_step=dispatch,
                )
                self.assertEqual(outcome.dispatch_certainty, expected)
                self.assertEqual(outcome.steps[0].unresolved_effect, expected == "possibly_sent")
                self.assertEqual(outcome.steps[0].retryable, reply.get("retryable", False))

    async def test_dispatched_without_verification_halts_plan_without_advancing_facts(self):
        # 1. General-step capability (`display_focus`) returning `dispatched` halts without advancing.
        rig = _OfflineDesktopRig()
        rig.outcomes = [
            {
                "ok": True,
                "verified": False,
                "evidence": "Focused display once; result not verified",
                "change_observed": True,
                "dispatch_certainty": DispatchCertainty.DISPATCHED,
            },
        ]
        outcome = await rig.desktop.execute_capability_plan(
            [
                step("s1", "display_focus", display="secondary", app="TextEdit"),
                step("s2", "new_document", "s1"),
            ],
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )
        self.assertFalse(outcome.ok)
        self.assertEqual(outcome.status, "dispatched")
        self.assertEqual(outcome.failed_step_id, "s1")
        self.assertEqual((outcome.dispatched_count, outcome.verified_count), (1, 0))
        self.assertEqual(outcome.dispatch_certainty, DispatchCertainty.DISPATCHED)
        self.assertIsNone(outcome.unresolved_effect)
        self.assertEqual(len(rig.sent), 1)

        # 2. Non-general capability (`focus`) returning `dispatched` is downgraded to `unverified` + fenced.
        rig2 = _OfflineDesktopRig(
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW}),
            known_elements=frozenset({1}),
        )
        rig2.outcomes = [
            {
                "ok": True,
                "verified": False,
                "evidence": "Focused once; result not verified",
                "change_observed": True,
                "dispatch_certainty": DispatchCertainty.DISPATCHED,
            },
        ]
        rejected = await rig2.desktop.execute_capability_plan(
            [
                step("f1", "focus", element_ref=1),
                step("f2", "type", "f1", text="Never sent"),
            ],
            context_provider=rig2.context,
            issue_permit=rig2.issue_permit,
        )
        self.assertFalse(rejected.ok)
        self.assertEqual(rejected.status, "unverified")
        self.assertEqual(rejected.unresolved_effect, "f1")
        self.assertEqual(len(rig2.sent), 1)

    async def test_non_proof_evidence_rejected_as_unverified_and_sets_unresolved_fence(self):
        for bad_evidence in ("screenshot changed", "model says done", " "):
            with self.subTest(evidence=bad_evidence):
                rig = _OfflineDesktopRig()
                rig.outcomes = [
                    {
                        "ok": True,
                        "verified": True,
                        "evidence": bad_evidence,
                        "dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT,
                    },
                ]
                outcome = await rig.desktop.execute_capability_plan(
                    [step("s1", "open", target="TextEdit"), step("s2", "inspect", "s1", app="TextEdit")],
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.status, "unverified")
                self.assertEqual(outcome.unresolved_effect, "s1")
                self.assertEqual(rig.desktop.unresolved_command, "s1")
                self.assertEqual(len(rig.sent), 1)

    async def test_timeout_and_transport_drop_fence_all_subsequent_dispatch_until_reconciled(self):
        for label, failure in (
            ("timeout", None),
            ("disconnect", ConnectionClosedError(Close(1006, "dropped"), None)),
        ):
            with self.subTest(failure=label):
                rig = _OfflineDesktopRig(timeout=0.05)
                rig.outcomes = [failure]
                outcome = await rig.desktop.execute_capability_plan(
                    [step("s1", "open", target="TextEdit"), step("s2", "inspect", "s1", app="TextEdit")],
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.unresolved_effect, "s1")
                self.assertEqual(outcome.dispatch_certainty, DispatchCertainty.POSSIBLY_SENT)
                self.assertEqual(rig.desktop.unresolved_command, "s1")
                self.assertEqual(len(rig.sent), 1)

                # Subsequent plan attempt is blocked with handoff and zero wire traffic.
                blocked = await rig.desktop.execute_capability_plan(
                    [step("s3", "open", target="Notes")],
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(blocked.ok)
                self.assertEqual(blocked.status, "handoff")
                self.assertEqual(blocked.unresolved_effect, "s1")
                self.assertEqual(blocked.dispatched_count, 0)
                self.assertEqual(len(rig.sent), 1)

                # Wrong cmd_id cannot clear the fence; exact reconciliation clears it.
                self.assertFalse(rig.desktop.reconcile_unresolved("wrong-id"))
                self.assertTrue(rig.desktop.reconcile_unresolved("s1"))
                self.assertIsNone(rig.desktop.unresolved_command)

                resumed = await rig.desktop.execute_capability_plan(
                    [step("s4", "open", target="Notes")],
                    context_provider=rig.context,
                    issue_permit=rig.issue_permit,
                )
                self.assertTrue(resumed.ok, resumed)
                self.assertEqual(resumed.verified_count, 1)

    async def test_partial_cross_drag_sets_unresolved_fence_while_not_sent_refusal_never_auto_substitutes(self):
        # Partial cross_drag keeps an unresolved fence.
        rig = _OfflineDesktopRig(
            active_app="com.apple.finder",
            observed_facts=frozenset({Fact.WINDOW}),
        )
        rig.outcomes = [
            {
                "ok": False,
                "verified": False,
                "retryable": False,
                "partial_change": True,
                "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                "message": "Stopped partway during drag.",
            },
        ]
        outcome = await rig.desktop.execute_capability_plan(
            [
                step("d1", "cross_drag", x=10, y=20, dx=500, dy=200,
                     app="Finder", dest_app="Preview", expect="chart.png"),
                step("d2", "open", "d1", target="Preview"),
            ],
            context_provider=rig.context,
            issue_permit=rig.issue_permit,
        )
        self.assertFalse(outcome.ok)
        self.assertTrue(outcome.steps[0].partial_change)
        self.assertEqual(outcome.unresolved_effect, "d1")
        self.assertEqual(rig.desktop.unresolved_command, "d1")
        self.assertEqual(len(rig.sent), 1)

        # Definite NOT_SENT rejection on `type` never retries and never auto-substitutes `ax_set`.
        rig2 = _OfflineDesktopRig(
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW, Fact.FOCUSED}),
            known_elements=frozenset({1}),
        )
        rig2.outcomes = [
            {
                "ok": False,
                "verified": False,
                "retryable": True,
                "message": "Field unfocused before input",
                "dispatch_certainty": DispatchCertainty.NOT_SENT,
            },
        ]
        rejected = await rig2.desktop.execute_capability_plan(
            [
                step("t1", "type", text="Hello"),
                step("t2", "inspect", "t1", app="TextEdit"),
            ],
            context_provider=rig2.context,
            issue_permit=rig2.issue_permit,
        )
        self.assertFalse(rejected.ok)
        self.assertEqual(rejected.status, "failed")
        self.assertEqual(rejected.dispatch_certainty, DispatchCertainty.NOT_SENT)
        self.assertTrue(rejected.steps[0].retryable)
        self.assertIsNone(rejected.unresolved_effect)
        self.assertIsNone(rig2.desktop.unresolved_command)
        self.assertEqual([m["kind"] for m in rig2.sent], ["type"])


class BrainSessionCapabilityIntegrationTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="canopy-w135-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.journal = ActionJournal(self.tmp / "journal.db")
        self.addCleanup(self.journal.close)

        self.session = BrainSession(mode=ProtocolMode.DRIVE, drive_consent=True, local_only=True)
        self.session.journal = self.journal
        self.session.active_app = "com.apple.Notes"
        self.session.scope_id = "scope-notes"
        self.session.scan_status = "complete"
        self.session.update_elements([
            AXElement(1, "AXTextArea", "Body", (0, 0, 500, 400), enabled=True, focused=False),
        ], window_id=10)
        self.sent: list[dict] = []
        self.outcomes: list[tuple[dict, list[AXElement] | None, str | None, int | None]] = []
        self.session.desktop = DesktopDispatch(self.session.session_id, self._native, timeout=1.0)
        self.session.enable_general_act()

    async def _native(self, raw: str) -> None:
        event = Envelope.from_json(raw)
        if event.type == "confirm.request":
            editor = next(e for e in self.session.elements.values() if e.focused).safe_summary()
            approved = getattr(self, "approve_review", True)
            payload = {
                "review_id": event.data["review_id"],
                "approved": approved,
                "elements": [editor],
                "target_app": self.session.active_app,
            }
            if self.session.bound_window_id is not None:
                payload["window_id"] = self.session.bound_window_id
            self.session.review.resolve(Envelope("confirm.reply", payload, session=self.session.session_id))
            return
        self.assertEqual(event.type, "action.execute")
        self.sent.append(event.data)
        result, elements, new_app, new_window = self.outcomes.pop(0)
        if new_app is not None:
            self.session.active_app = new_app
        if elements is not None:
            self.session.update_elements(elements, window_id=new_window)
        self.session.desktop.receive(
            Envelope("action.result", {"cmd_id": event.data["cmd_id"], **result}, session=self.session.session_id)
        )

    async def test_session_executes_cross_app_move_undo_and_edit_with_permits_and_journal(self):
        editor_unfocused = AXElement(1, "AXTextArea", "Document", (0, 0, 600, 400), enabled=True, focused=False)
        editor_focused = AXElement(1, "AXTextArea", "Document", (0, 0, 600, 400), enabled=True, focused=True)
        self.outcomes = [
            (
                {"ok": True, "verified": True, "evidence": "Foreground app verified",
                 "dispatch_certainty": "observed_effect"},
                [editor_unfocused], "com.apple.TextEdit", 20,
            ),
            (
                {"ok": True, "verified": True, "evidence": "AX window observed",
                 "dispatch_certainty": "not_sent"},
                [editor_unfocused], "com.apple.TextEdit", 20,
            ),
            (
                {"ok": True, "verified": True, "evidence": "AX position and size matched",
                 "dispatch_certainty": "observed_effect"},
                [editor_unfocused], "com.apple.TextEdit", 20,
            ),
            (
                {"ok": True, "verified": True, "evidence": "AX window observed",
                 "dispatch_certainty": "not_sent"},
                [editor_unfocused], "com.apple.TextEdit", 20,
            ),
            (
                {"ok": True, "verified": True, "retryable": False,
                 "evidence": "AX original window position and size restored",
                 "dispatch_certainty": "observed_effect"},
                [editor_unfocused], "com.apple.TextEdit", 20,
            ),
            (
                {"ok": True, "verified": True, "evidence": "AX blank document created",
                 "dispatch_certainty": "observed_effect"},
                [editor_focused], "com.apple.TextEdit", 21,
            ),
            (
                {"ok": True, "verified": True, "evidence": "AX selection replacement matched",
                 "dispatch_certainty": "observed_effect"},
                [editor_focused], "com.apple.TextEdit", 21,
            ),
        ]

        plan = [
            step("s1", "open", target="TextEdit"),
            step("s2", "inspect", "s1", app="TextEdit"),
            step("s3", "move_window", "s2", app="TextEdit", position="left half"),
            step("s4", "inspect", "s3", app="TextEdit"),
            step("s5", "move_window", "s4", app="TextEdit", position="undo", value="s3"),
            step("s6", "new_document", "s5"),
            step("s7", "type", "s6", text="Quarterly summary"),
        ]
        task = TaskRecord("t-w135", "Move TextEdit, undo, create document, type summary")
        outcome = await self.session.execute_capability_plan(plan, task=task)

        self.assertTrue(outcome.ok, outcome)
        self.assertEqual((outcome.dispatched_count, outcome.verified_count), (7, 7))
        self.assertEqual(task.status, "completed")
        self.assertEqual(self.journal.unresolved_count(), 0)
        self.assertIsNone(self.session.pending_effect)
        self.assertEqual(self.session.undo_stack, [])
        # Undo step carried the exact wire cmd_id of step s3 and the extended native-question permit TTL.
        move_wire_id = outcome.steps[2].wire_cmd_id
        self.assertEqual(self.sent[4]["kind"], "move_window")
        self.assertEqual(self.sent[4]["args"]["position"], "undo")
        self.assertEqual(self.sent[4]["args"]["value"], move_wire_id)
        self.assertGreaterEqual(self.sent[4]["permit"]["expires_at"] - self.sent[4]["permit"]["issued_at"], 34.0)

    async def test_session_preserves_safety_gate_target_scope_and_journal_unresolved_fence(self):
        # SafetyGate target_app scope blocks opening another app even if registry plan is syntactically valid.
        self.session.target_app = "com.apple.Notes"
        self.session.safety.target_app = "com.apple.Notes"
        outcome = await self.session.execute_capability_plan([step("s1", "open", target="TextEdit")])
        self.assertFalse(outcome.ok)
        self.assertEqual(outcome.status, "denied")
        self.assertEqual(outcome.dispatched_count, 0)
        self.assertEqual(self.sent, [])

        # Unresolved SQLite journal entry blocks any new capability plan with handoff and zero wire send.
        self.session.target_app = None
        self.session.safety.target_app = None
        jid = self.journal.record_intent(
            session_id="prior-sess",
            permit_id="prior-permit",
            command_kind="type",
            target_app="com.apple.Notes",
            action_id="prior-cmd",
        )
        self.assertTrue(self.journal.mark(jid, JournalStatus.UNCERTAIN, reason="unknown_effect"))
        blocked = await self.session.execute_capability_plan([step("s2", "open", target="TextEdit")])
        self.assertFalse(blocked.ok)
        self.assertEqual(blocked.status, "handoff")
        self.assertEqual(blocked.dispatched_count, 0)
        self.assertEqual(self.sent, [])

    async def test_session_reviewed_edit_lease_requires_native_review_and_blocks_denial(self):
        # Disable general_act: type requires interactive edit review.
        self.session.general_act = False
        self.session.safety.general = False
        self.session.desktop.general = False
        self.session.active_app = "com.apple.TextEdit"
        editor = AXElement(1, "AXTextArea", "Document", (0, 0, 600, 400), enabled=True, focused=True)
        self.session.update_elements([editor], window_id=30)

        plan = [step("t1", "type", text="Reviewed draft")]
        task = TaskRecord("t-review", "Type Reviewed draft")

        # Declined review -> zero action.execute sent.
        self.approve_review = False
        denied = await self.session.execute_capability_plan(plan, task=task, reviewed_edit_lease=True)
        self.assertFalse(denied.ok)
        self.assertEqual(denied.status, "declined")
        self.assertEqual(denied.dispatch_certainty, DispatchCertainty.NOT_SENT)
        self.assertEqual(denied.dispatched_count, 0)
        self.assertEqual(self.sent, [])

        # Expiry before permit issuance must not fence a later, freshly approved edit.
        with patch.object(self.session, "review_timeout", 0):
            expired = await self.session.execute_capability_plan(plan, task=task, reviewed_edit_lease=True)
        self.assertEqual(expired.status, "expired")
        self.assertEqual(expired.dispatch_certainty, DispatchCertainty.NOT_SENT)
        self.assertEqual(expired.dispatched_count, 0)
        self.assertIsNone(expired.unresolved_effect)
        self.assertIsNone(self.session.desktop.unresolved_command)
        self.assertEqual(self.sent, [])

        # Approved review -> native review-... cmd_id + observed_effect succeeds.
        self.approve_review = True
        self.outcomes = [
            (
                {"ok": True, "verified": True, "evidence": "AX selection replacement matched",
                 "dispatch_certainty": "observed_effect"},
                [editor], "com.apple.TextEdit", 30,
            ),
        ]
        approved = await self.session.execute_capability_plan(plan, task=task, reviewed_edit_lease=True)
        self.assertTrue(approved.ok, approved)
        self.assertEqual(approved.verified_count, 1)
        self.assertTrue(approved.steps[0].wire_cmd_id.startswith("review-"))

    async def test_mid_plan_fences_stop_invalidation_hold_revoke_secure_and_lost_focus(self):
        # Verify every live fence halts between step 1 and step 2 before any wire send for step 2.
        for fence_name, mutator, expected_status in (
            ("stopped", lambda r: setattr(r, "stopped", True), "stopped"),
            ("invalidated", lambda r: setattr(r, "observation_invalidated", True), "stale"),
            ("capture_held", lambda r: setattr(r, "capture_held", True), "stale"),
            ("scope_revoked", lambda r: setattr(r, "scope_revoked", True), "stale"),
            ("secure_control", lambda r: setattr(r, "has_secure_control", True), "blocked"),
            ("lost_focus", lambda r: r.observed_facts.discard(Fact.FOCUSED), "stale"),
        ):
            with self.subTest(fence=fence_name):
                rig = _OfflineDesktopRig(
                    active_app="com.apple.TextEdit",
                    observed_facts=frozenset({Fact.WINDOW}),
                    known_elements=frozenset({1}),
                )
                orig_ctx = rig.context
                reads = 0

                def fenced_ctx():
                    nonlocal reads
                    reads += 1
                    # Read 1: plan check; Read 2: pre-f1; Read 3: live pre-send f1;
                    # Read 4: post-f1 verify; Read 5: pre-t2 -> trigger fence!
                    if reads == 5:
                        mutator(rig)
                    return orig_ctx()

                outcome = await rig.desktop.execute_capability_plan(
                    [step("f1", "focus", element_ref=1), step("t2", "type", "f1", text="Never sent")],
                    context_provider=fenced_ctx,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.status, expected_status)
                self.assertEqual(outcome.failed_step_id, "t2")
                self.assertEqual((outcome.dispatched_count, outcome.verified_count), (1, 1))
                self.assertEqual(len(rig.sent), 1)

    async def test_websocket_server_session_dispatch_multi_step_and_rejects_unknown_zero_frames(self):
        token = secrets.token_hex()
        server = CanopyBrainServer(owner_token=token, action_timeout=1.0)
        listener = await self.enterAsyncContext(websockets.serve(server.handle_connection, "127.0.0.1", 0))
        url = f"ws://127.0.0.1:{listener.sockets[0].getsockname()[1]}/v1/session"
        ws = await self.enterAsyncContext(websockets.connect(url))

        nonce = secrets.token_hex()
        await ws.send(Envelope("session.create", {
            "mode": "drive",
            "drive_consent": True,
            "owner_nonce": nonce,
            "owner_proof": make_owner_proof(token, nonce),
            "capabilities": ["task.started", "capture.invalidation", "act.general.v1"],
        }).to_json())
        created = Envelope.from_json(await asyncio.wait_for(ws.recv(), 2))
        self.assertEqual(created.type, "session.created")
        sid = created.session
        session = server.sessions[sid]

        await ws.send(Envelope("ax.elements", {
            "active_app": "com.apple.TextEdit",
            "scope_id": "00000000-0000-0000-0000-000000000001",
            "window_id": 77,
            "scan_status": "complete",
            "elements": [
                {"ref": 1, "role": "AXTextArea", "label": "Body", "frame": [0, 0, 400, 300],
                 "enabled": True, "focused": False, "secure": False},
            ],
        }, session=sid).to_json())
        for _ in range(50):
            if session.active_app == "com.apple.TextEdit" and 1 in session.elements:
                break
            await asyncio.sleep(0.01)

        # 1. Unknown capability rejected before touching the WebSocket.
        unknown = await session.execute_capability_plan([step("bad1", "document.insert_image", path="x.png")])
        self.assertFalse(unknown.ok)
        self.assertEqual(unknown.status, "rejected")
        self.assertEqual(unknown.dispatched_count, 0)
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(ws.recv(), 0.05)

        # 2. Supported 3-step plan executes over the real WebSocket _SessionDispatch.
        async def mac_peer():
            received_kinds = []
            # Step 1: focus #1
            ev1 = Envelope.from_json(await asyncio.wait_for(ws.recv(), 2))
            self.assertEqual(ev1.type, "action.execute")
            received_kinds.append(ev1.data["kind"])
            self.assertEqual(ev1.data["element"], 1)
            await ws.send(Envelope("ax.elements", {
                "cmd_id": ev1.data["cmd_id"],
                "active_app": "com.apple.TextEdit",
                "scope_id": "00000000-0000-0000-0000-000000000001",
                "window_id": 77,
                "scan_status": "complete",
                "elements": [
                    {"ref": 1, "role": "AXTextArea", "label": "Body", "frame": [0, 0, 400, 300],
                     "enabled": True, "focused": True, "secure": False},
                ],
            }, session=sid).to_json())
            await ws.send(Envelope("action.result", {
                "cmd_id": ev1.data["cmd_id"],
                "ok": True,
                "verified": True,
                "evidence": "AX focus matched",
                "dispatch_certainty": "observed_effect",
            }, session=sid).to_json())

            # Step 2: type "Socket ok"
            ev2 = Envelope.from_json(await asyncio.wait_for(ws.recv(), 2))
            self.assertEqual(ev2.type, "action.execute")
            received_kinds.append(ev2.data["kind"])
            self.assertEqual(ev2.data["args"]["text"], "Socket ok")
            await ws.send(Envelope("ax.elements", {
                "cmd_id": ev2.data["cmd_id"],
                "active_app": "com.apple.TextEdit",
                "scope_id": "00000000-0000-0000-0000-000000000001",
                "window_id": 77,
                "scan_status": "complete",
                "elements": [
                    {"ref": 1, "role": "AXTextArea", "label": "Body", "frame": [0, 0, 400, 300],
                     "enabled": True, "focused": True, "secure": False},
                ],
            }, session=sid).to_json())
            await ws.send(Envelope("action.result", {
                "cmd_id": ev2.data["cmd_id"],
                "ok": True,
                "verified": True,
                "evidence": "AX selection replacement matched",
                "dispatch_certainty": "observed_effect",
            }, session=sid).to_json())

            # Step 3: inspect TextEdit
            ev3 = Envelope.from_json(await asyncio.wait_for(ws.recv(), 2))
            self.assertEqual(ev3.type, "action.execute")
            received_kinds.append(ev3.data["kind"])
            await ws.send(Envelope("ax.elements", {
                "cmd_id": ev3.data["cmd_id"],
                "active_app": "com.apple.TextEdit",
                "scope_id": "00000000-0000-0000-0000-000000000001",
                "window_id": 77,
                "scan_status": "complete",
                "elements": [
                    {"ref": 1, "role": "AXTextArea", "label": "Body", "frame": [0, 0, 400, 300],
                     "enabled": True, "focused": True, "secure": False},
                ],
            }, session=sid).to_json())
            await ws.send(Envelope("action.result", {
                "cmd_id": ev3.data["cmd_id"],
                "ok": True,
                "verified": True,
                "evidence": "AX window scanned",
                "dispatch_certainty": "not_sent",
            }, session=sid).to_json())
            return received_kinds

        plan = [
            step("w1", "focus", element_ref=1),
            step("w2", "type", "w1", text="Socket ok"),
            step("w3", "inspect", "w2", app="TextEdit"),
        ]
        outcome, kinds = await asyncio.gather(session.execute_capability_plan(plan), mac_peer())
        self.assertTrue(outcome.ok, outcome)
        self.assertEqual((outcome.dispatched_count, outcome.verified_count), (3, 3))
        self.assertEqual(kinds, ["focus", "type", "inspect"])


class CanopyServerEntryPointTests(unittest.IsolatedAsyncioTestCase):
    """Real CanopyBrainServer WebSocket entry point (`capability.plan.execute`) offline proofs."""

    async def _connect(self, *, action_timeout: float = 1.0):
        token = secrets.token_hex()
        tmp = Path(tempfile.mkdtemp(prefix="canopy-w135-ws-"))
        self.addCleanup(lambda: shutil.rmtree(tmp, ignore_errors=True))
        journal = ActionJournal(tmp / "journal.db")
        self.addCleanup(journal.close)
        server = CanopyBrainServer(owner_token=token, action_timeout=action_timeout)
        listener = await self.enterAsyncContext(websockets.serve(server.handle_connection, "127.0.0.1", 0))
        url = f"ws://127.0.0.1:{listener.sockets[0].getsockname()[1]}/v1/session"
        ws = await self.enterAsyncContext(websockets.connect(url))

        nonce = secrets.token_hex()
        await ws.send(Envelope("session.create", {
            "mode": "drive",
            "drive_consent": True,
            "owner_nonce": nonce,
            "owner_proof": make_owner_proof(token, nonce),
            "capabilities": ["task.started", "capture.invalidation", "act.general.v1"],
        }).to_json())
        created = Envelope.from_json(await asyncio.wait_for(ws.recv(), 2))
        self.assertEqual(created.type, "session.created")
        sid = created.session
        session = server.sessions[sid]
        session.journal = journal
        scope = "00000000-0000-0000-0000-000000000002"
        await ws.send(Envelope("ax.elements", {
            "active_app": "com.apple.TextEdit",
            "scope_id": scope,
            "window_id": 88,
            "scan_status": "complete",
            "elements": [
                {"ref": 1, "role": "AXTextArea", "label": "Body", "frame": [0, 0, 400, 300],
                 "enabled": True, "focused": False, "secure": False},
            ],
        }, session=sid).to_json())
        for _ in range(50):
            if session.active_app == "com.apple.TextEdit" and 1 in session.elements:
                break
            await asyncio.sleep(0.01)
        return server, session, ws, sid, scope, journal

    async def _recv(self, ws, expected_type: str) -> Envelope:
        ev = Envelope.from_json(await asyncio.wait_for(ws.recv(), 2))
        self.assertEqual(ev.type, expected_type, ev.data)
        return ev

    async def _ax_snapshot(self, ws, sid: str, scope: str, *, cmd_id: str, focused: bool = True) -> None:
        await ws.send(Envelope("ax.elements", {
            "cmd_id": cmd_id,
            "active_app": "com.apple.TextEdit",
            "scope_id": scope,
            "window_id": 88,
            "scan_status": "complete",
            "elements": [
                {"ref": 1, "role": "AXTextArea", "label": "Body", "frame": [0, 0, 400, 300],
                 "enabled": True, "focused": focused, "secure": False},
            ],
        }, session=sid).to_json())

    async def test_private_contradictory_refusal_keeps_write_fenced(self):
        _, session, ws, sid, scope, journal = await self._connect()
        plan = [step("p1", "focus", element_ref=1), step("p2", "type", "p1", text="Fixture")]
        request = Envelope("capability.plan.execute", {"steps": plan}, session=sid).to_json()
        await ws.send(request)
        await self._recv(ws, "task.started")
        for kind, reply in (
            ("focus", dict(ok=True, verified=True, dispatch_certainty="observed_effect",
                           evidence="AX focus matched")),
            ("type", dict(ok=False, verified=False, retryable=True, partial_change=False,
                          dispatch_certainty="not_sent", evidence="PIN 4821")),
        ):
            action = await self._recv(ws, "action.execute")
            self.assertEqual(action.data["kind"], kind)
            cmd_id = action.data["cmd_id"]
            await self._ax_snapshot(ws, sid, scope, cmd_id=cmd_id, focused=True)
            await ws.send(Envelope("action.result", dict(reply, cmd_id=cmd_id), session=sid).to_json())
        updated = await self._recv(ws, "task.updated")
        await self._recv(ws, "budget.update")
        self.assertNotIn("4821", str(updated.data))
        outcome = updated.data["capability_plan"]
        self.assertEqual(outcome["dispatch_certainty"], "possibly_sent")
        self.assertFalse(outcome["steps"][-1]["retryable"])
        self.assertEqual(outcome["unresolved_effect"], cmd_id)
        self.assertEqual(journal.unresolved_count(), 1)
        self.assertEqual(session.pending_effect.command_id, cmd_id)
        await ws.send(request)
        await self._recv(ws, "task.started")
        replay = await self._recv(ws, "task.updated")
        self.assertEqual(replay.data["task"]["commands_dispatched"], 0)

    async def test_server_entry_point_multi_step_success_and_ordinary_command_preserved(self):
        _, session, ws, sid, scope, journal = await self._connect()
        plan = [
            step("p1", "focus", element_ref=1),
            step("p2", "type", "p1", text="Server entry ok"),
            step("p3", "inspect", "p2", app="TextEdit"),
            step("p4", "verify", "p3", expect="Server entry ok"),
        ]
        await ws.send(Envelope("capability.plan.execute", {"steps": plan, "text": "Focus, type, verify"}, session=sid).to_json())
        await self._recv(ws, "task.started")

        # Step 1: focus #1
        a1 = await self._recv(ws, "action.execute")
        self.assertEqual((a1.data["kind"], a1.data["element"]), ("focus", 1))
        await self._ax_snapshot(ws, sid, scope, cmd_id=a1.data["cmd_id"], focused=True)
        await ws.send(Envelope("action.result", {
            "cmd_id": a1.data["cmd_id"], "ok": True, "verified": True,
            "evidence": "AX focus matched", "dispatch_certainty": "observed_effect",
        }, session=sid).to_json())

        # Step 2: type
        a2 = await self._recv(ws, "action.execute")
        self.assertEqual((a2.data["kind"], a2.data["args"]["text"]), ("type", "Server entry ok"))
        await self._ax_snapshot(ws, sid, scope, cmd_id=a2.data["cmd_id"], focused=True)
        await ws.send(Envelope("action.result", {
            "cmd_id": a2.data["cmd_id"], "ok": True, "verified": True,
            "evidence": "AX selection replacement matched", "dispatch_certainty": "observed_effect",
        }, session=sid).to_json())

        # Step 3: inspect
        a3 = await self._recv(ws, "action.execute")
        self.assertEqual(a3.data["kind"], "inspect")
        await self._ax_snapshot(ws, sid, scope, cmd_id=a3.data["cmd_id"], focused=True)
        await ws.send(Envelope("action.result", {
            "cmd_id": a3.data["cmd_id"], "ok": True, "verified": True,
            "evidence": "AX window scanned", "dispatch_certainty": "not_sent",
        }, session=sid).to_json())

        # Step 4: verify
        a4 = await self._recv(ws, "action.execute")
        self.assertEqual((a4.data["kind"], a4.data["args"]["expect"]), ("verify", "Server entry ok"))
        await self._ax_snapshot(ws, sid, scope, cmd_id=a4.data["cmd_id"], focused=True)
        await ws.send(Envelope("action.result", {
            "cmd_id": a4.data["cmd_id"], "ok": True, "verified": True,
            "evidence": "AX label verified", "dispatch_certainty": "not_sent",
        }, session=sid).to_json())

        updated = await self._recv(ws, "task.updated")
        await self._recv(ws, "budget.update")
        self.assertTrue(updated.data["capability_plan"]["ok"])
        self.assertEqual(updated.data["capability_plan"]["verified_count"], 4)
        self.assertEqual(updated.data["task"]["status"], "completed")
        self.assertEqual(journal.unresolved_count(), 0)

        # Ordinary unrelated command path (`input.text.append`) remains preserved on the same server.
        await ws.send(Envelope("input.text.append", {"text": "scroll down"}, session=sid).to_json())
        await self._recv(ws, "task.started")
        scroll_act = await self._recv(ws, "action.execute")
        self.assertEqual(scroll_act.data["kind"], "scroll")
        await self._ax_snapshot(ws, sid, scope, cmd_id=scroll_act.data["cmd_id"], focused=True)
        await ws.send(Envelope("action.result", {
            "cmd_id": scroll_act.data["cmd_id"], "ok": True, "verified": True,
            "evidence": "AX scrollbar value changed", "dispatch_certainty": "observed_effect",
        }, session=sid).to_json())
        scroll_done = await self._recv(ws, "task.updated")
        await self._recv(ws, "budget.update")
        self.assertEqual(scroll_done.data["task"]["status"], "completed")
        self.assertIsNone(session.pending_effect)

    async def test_server_entry_point_denial_stale_uncertain_and_stop_prevent_subsequent_sends(self):
        # 1. Unknown capability + authority-key injection rejected with zero action.execute frames.
        _, session, ws, sid, scope, journal = await self._connect()
        await ws.send(Envelope("capability.plan.execute", {
            "steps": [step("u1", "open", target="TextEdit")],
            "text_sharing": True,  # forbidden authority override key
        }, session=sid).to_json())
        err = await self._recv(ws, "error")
        self.assertEqual(err.data["code"], "invalid_plan")

        await ws.send(Envelope("capability.plan.execute", {
            "steps": [step("u2", "document.insert_image", path="x.png")],
        }, session=sid).to_json())
        await self._recv(ws, "task.started")
        upd = await self._recv(ws, "task.updated")
        await self._recv(ws, "budget.update")
        self.assertFalse(upd.data["capability_plan"]["ok"])
        self.assertEqual(upd.data["capability_plan"]["status"], "rejected")
        self.assertEqual(upd.data["capability_plan"]["dispatched_count"], 0)

        # 2. Stale mid-plan invalidation (`ax.invalidated`) after step 1 prevents step 2 from sending.
        await ws.send(Envelope("capability.plan.execute", {
            "steps": [
                step("s1", "focus", element_ref=1),
                step("s2", "type", "s1", text="Must not send"),
            ],
        }, session=sid).to_json())
        await self._recv(ws, "task.started")
        a1 = await self._recv(ws, "action.execute")
        await self._ax_snapshot(ws, sid, scope, cmd_id=a1.data["cmd_id"], focused=True)
        await ws.send(Envelope("ax.invalidated", {}, session=sid).to_json())
        await ws.send(Envelope("action.result", {
            "cmd_id": a1.data["cmd_id"], "ok": True, "verified": True,
            "evidence": "AX focus matched", "dispatch_certainty": "observed_effect",
        }, session=sid).to_json())
        stale_upd = await self._recv(ws, "task.updated")
        await self._recv(ws, "budget.update")
        self.assertFalse(stale_upd.data["capability_plan"]["ok"])
        self.assertEqual(stale_upd.data["capability_plan"]["status"], "stale")
        self.assertEqual(stale_upd.data["capability_plan"]["dispatched_count"], 1)

        # 3. Uncertain timeout sets unresolved journal + dispatch fence, blocking subsequent plans & commands.
        _, session2, ws2, sid2, _scope2, journal2 = await self._connect(action_timeout=0.06)
        await ws2.send(Envelope("capability.plan.execute", {
            "steps": [
                step("t1", "focus", element_ref=1),
                step("t2", "type", "t1", text="Blocked by timeout"),
            ],
        }, session=sid2).to_json())
        await self._recv(ws2, "task.started")
        act_t1 = await self._recv(ws2, "action.execute")
        self.assertEqual(act_t1.data["kind"], "focus")
        # Deliberately omit action.result -> timeout!
        timeout_upd = await self._recv(ws2, "task.updated")
        await self._recv(ws2, "budget.update")
        self.assertFalse(timeout_upd.data["capability_plan"]["ok"])
        self.assertEqual(timeout_upd.data["capability_plan"]["status"], "timeout")
        self.assertEqual(timeout_upd.data["capability_plan"]["dispatched_count"], 1)
        self.assertIsNotNone(timeout_upd.data["capability_plan"]["unresolved_effect"])
        self.assertEqual(journal2.unresolved_count(), 1)

        # Follow-on capability plan is blocked with handoff and zero action.execute sent.
        await ws2.send(Envelope("capability.plan.execute", {
            "steps": [step("t3", "open", target="Notes")],
        }, session=sid2).to_json())
        await self._recv(ws2, "task.started")
        handoff_upd = await self._recv(ws2, "task.updated")
        await self._recv(ws2, "budget.update")
        self.assertEqual(handoff_upd.data["capability_plan"]["status"], "handoff")
        self.assertEqual(handoff_upd.data["capability_plan"]["dispatched_count"], 0)

        # Ordinary follow-on command is also fenced by pending_effect / journal.
        await ws2.send(Envelope("input.text.append", {"text": "scroll down"}, session=sid2).to_json())
        await self._recv(ws2, "task.started")
        ord_handoff = await self._recv(ws2, "task.updated")
        await self._recv(ws2, "budget.update")
        self.assertEqual(ord_handoff.data["task"]["status"], "handoff")
        self.assertEqual(ord_handoff.data["task"]["commands_dispatched"], 0)

        # 4. Stop (`task.dismiss`) mid-plan cancels worker and prevents step 2 from ever sending.
        _, session3, ws3, sid3, _scope3, _journal3 = await self._connect(action_timeout=1.0)
        await ws3.send(Envelope("capability.plan.execute", {
            "steps": [
                step("k1", "focus", element_ref=1),
                step("k2", "type", "k1", text="Must never send after Stop"),
            ],
        }, session=sid3).to_json())
        await self._recv(ws3, "task.started")
        await self._recv(ws3, "action.execute")
        await ws3.send(Envelope("task.dismiss", {}, session=sid3).to_json())
        stopped = await self._recv(ws3, "task.updated")
        self.assertEqual(stopped.data["task"]["status"], "stopped")
        self.assertTrue(session3.stopped)
        self.assertIsNone(session3.desktop.pending)
        await ws3.send(Envelope("capability.plan.execute", {
            "steps": [step("k3", "open", target="Notes")],
        }, session=sid3).to_json())
        inactive = await self._recv(ws3, "error")
        self.assertEqual(inactive.data["code"], "inactive")

    async def test_async_permit_invalidation_stop_consent_and_observation_drift_send_zero_frames(self):
        """PR #345 Finding 1: changes while async issue_permit awaits must prevent wire send."""
        cases = (
            ("stopped", lambda r: setattr(r, "stopped", True), "stopped"),
            ("drive_consent_revoked", lambda r: setattr(r, "drive_consent", False), "blocked"),
            ("general_actions_revoked", lambda r: setattr(r, "general_actions", False), "blocked"),
            ("observation_advanced", lambda r: setattr(r, "observation_id", r.observation_id + 1), "stale"),
            ("window_changed", lambda r: setattr(r, "window_id", 99), "stale"),
            ("scope_changed", lambda r: setattr(r, "scope_id", "scope-changed"), "stale"),
            ("capture_gen_changed", lambda r: setattr(r, "capture_generation", r.capture_generation + 1), "stale"),
            ("app_drifted", lambda r: setattr(r, "active_app", "com.apple.Notes"), "stale"),
            ("invalidated", lambda r: setattr(r, "observation_invalidated", True), "stale"),
        )
        for name, mutate, expected_status in cases:
            with self.subTest(case=name):
                rig = _OfflineDesktopRig(
                    active_app="com.apple.TextEdit",
                    observed_facts=frozenset({Fact.WINDOW, Fact.FOCUSED}),
                    known_elements=frozenset({1}),
                )

                async def slow_permit(wire, descriptor, ctx):
                    await asyncio.sleep(0)
                    mutate(rig)
                    return rig.issue_permit(wire, descriptor, ctx)

                outcome = await rig.desktop.execute_capability_plan(
                    [step("t1", "type", text="Must never send")],
                    context_provider=rig.context,
                    issue_permit=slow_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.status, expected_status)
                self.assertEqual(outcome.dispatch_certainty, DispatchCertainty.NOT_SENT)
                self.assertEqual(outcome.dispatched_count, 0)
                self.assertEqual(rig.sent, [])

    async def test_verified_window_and_focus_facts_bind_app_scope_window_and_block_drift(self):
        """PR #345 Finding 2: TextEdit -> focused Notes (or window/scope) drift blocks TYPE."""
        drift_cases = (
            ("textedit_to_focused_notes", "com.apple.Notes", "scope-notes", 99),
            ("same_app_other_window", "com.apple.TextEdit", "scope-1", 43),
            ("same_app_other_scope", "com.apple.TextEdit", "scope-2", 42),
        )
        for label, new_app, new_scope, new_win in drift_cases:
            with self.subTest(drift=label):
                rig = _OfflineDesktopRig(
                    active_app="com.apple.TextEdit",
                    observed_facts=frozenset({Fact.WINDOW}),
                    known_elements=frozenset({1}),
                )
                orig_ctx = rig.context
                reads = 0

                def drifting_ctx():
                    nonlocal reads
                    reads += 1
                    # Read 1: plan check; Read 2: pre-f1; Read 3: live pre-send f1;
                    # Read 4: post-f1 verify (still TextEdit); Read 5: pre-t2 -> drifted!
                    if reads >= 5:
                        rig.active_app = new_app
                        rig.scope_id = new_scope
                        rig.window_id = new_win
                        rig.observed_facts = {Fact.WINDOW, Fact.FOCUSED}
                    return orig_ctx()

                outcome = await rig.desktop.execute_capability_plan(
                    [
                        step("f1", "focus", element_ref=1),
                        step("t2", "type", "f1", text="TextEdit-only text"),
                    ],
                    context_provider=drifting_ctx,
                    issue_permit=rig.issue_permit,
                )
                self.assertFalse(outcome.ok)
                self.assertEqual(outcome.status, "stale")
                self.assertEqual(outcome.failed_step_id, "t2")
                self.assertEqual((outcome.dispatched_count, outcome.verified_count), (1, 1))
                self.assertEqual([m["kind"] for m in rig.sent], ["focus"])

    async def test_server_owner_reconciliation_clears_only_matching_dispatch_id_and_recovers(self):
        """PR #345 Finding 3: mismatched receipts stay blocked; exact owner reconciliation recovers."""
        from canopy_brain.commands import CommandKind
        from canopy_brain.server import PendingEffect

        # 1. settle_document_effect & _settle_mail (VERIFIED and NOT_SENT) clear only matching ID.
        _, session, ws, sid, scope, journal = await self._connect()
        editor = AXElement(1, "AXTextArea", "Body", (0, 0, 400, 300), enabled=True, focused=True)
        session.update_elements([editor], window_id=88)

        # Simulate timed-out document edit leaving unresolved_command + journal + pending_effect.
        jid = journal.record_intent(
            session_id=sid, permit_id="p-doc", command_kind="type",
            target_app="com.apple.TextEdit", action_id="cmd-doc-timeout",
        )
        self.assertTrue(journal.mark(jid, JournalStatus.UNCERTAIN, reason="unknown_effect"))
        session.desktop.unresolved_command = "cmd-doc-timeout"
        session.pending_effect = PendingEffect(
            "cmd-doc-timeout", session.observation_id, "com.apple.TextEdit", 88, scope,
            editor, CommandKind.TYPE, journal_id=jid, timed_out=True,
        )

        # Mismatched settlement fails and keeps the fence active.
        session.update_elements([editor], window_id=88)
        self.assertFalse(session.settle_document_effect("wrong-cmd-id"))
        self.assertEqual(session.desktop.unresolved_command, "cmd-doc-timeout")
        blocked = await session.execute_capability_plan([step("c1", "verify", expect="Body")])
        self.assertFalse(blocked.ok)
        self.assertEqual(blocked.status, "handoff")
        self.assertEqual(blocked.dispatched_count, 0)

        # Exact owner reconciliation clears BOTH pending_effect AND DesktopDispatch.unresolved_command.
        self.assertTrue(session.settle_document_effect("cmd-doc-timeout"))
        self.assertIsNone(session.pending_effect)
        self.assertIsNone(session.desktop.unresolved_command)
        self.assertEqual(journal.unresolved_count(), 0)

        # Confirmed non-delivery via _settle_mail(NOT_SENT) also clears matching unresolved_command.
        jid2 = journal.record_intent(
            session_id=sid, permit_id="p-mail", command_kind="mail",
            target_app="com.apple.mail", action_id="cmd-mail-timeout",
        )
        self.assertTrue(journal.mark(jid2, JournalStatus.UNCERTAIN, reason="unknown_effect"))
        session.desktop.unresolved_command = "cmd-mail-timeout"
        session.pending_effect = PendingEffect(
            "cmd-mail-timeout", session.observation_id, "com.apple.mail", 88, scope,
            None, CommandKind.MAIL, journal_id=jid2, timed_out=True, mail_operation="archive",
        )
        self.assertTrue(await session._settle_mail(JournalStatus.NOT_SENT))
        self.assertIsNone(session.pending_effect)
        self.assertIsNone(session.desktop.unresolved_command)
        self.assertEqual(journal.unresolved_count(), 0)

        # 2. Subsequent capability plan over the live WebSocket recovers cleanly after reconciliation!
        await ws.send(Envelope("capability.plan.execute", {
            "steps": [step("r1", "verify", expect="Body")],
        }, session=sid).to_json())
        await self._recv(ws, "task.started")
        act = await self._recv(ws, "action.execute")
        self.assertEqual(act.data["kind"], "verify")
        await self._ax_snapshot(ws, sid, scope, cmd_id=act.data["cmd_id"], focused=True)
        await ws.send(Envelope("action.result", {
            "cmd_id": act.data["cmd_id"], "ok": True, "verified": True,
            "evidence": "AX label verified", "dispatch_certainty": "not_sent",
        }, session=sid).to_json())
        recovered = await self._recv(ws, "task.updated")
        await self._recv(ws, "budget.update")
        self.assertTrue(recovered.data["capability_plan"]["ok"])
        self.assertEqual(recovered.data["capability_plan"]["verified_count"], 1)

        # 3. Mismatched action.readback keeps unresolved_command blocked; matching readback clears it.
        _, session2, ws2, sid2, scope2, journal2 = await self._connect()
        editor2 = AXElement(1, "AXTextArea", "Body", (0, 0, 400, 300), enabled=True, focused=True)
        session2.update_elements([editor2], window_id=88)
        jid3 = journal2.record_intent(
            session_id=sid2, permit_id="p-rb", command_kind="type",
            target_app="com.apple.TextEdit", action_id="cmd-rb-1",
            window=(scope2, "88:1"),
        )
        self.assertTrue(journal2.mark(jid3, JournalStatus.UNCERTAIN, reason="unknown_effect"))
        session2.desktop.unresolved_command = "cmd-rb-1"

        # Mismatched readback cmd_id -> error, fence stays intact.
        await ws2.send(Envelope("action.readback", {
            "cmd_id": "cmd-wrong", "target_app": "com.apple.TextEdit",
            "scope_id": scope2, "window_id": 88, "editor_ref": 1, "verified": True,
        }, session=sid2).to_json())
        rb_err = await self._recv(ws2, "error")
        self.assertEqual(rb_err.data["code"], "unexpected_readback")
        self.assertEqual(session2.desktop.unresolved_command, "cmd-rb-1")

        # Matching readback cmd_id -> reconciles journal AND clears DesktopDispatch.unresolved_command.
        await ws2.send(Envelope("action.readback", {
            "cmd_id": "cmd-rb-1", "target_app": "com.apple.TextEdit",
            "scope_id": scope2, "window_id": 88, "editor_ref": 1, "verified": True,
        }, session=sid2).to_json())
        ack = await self._recv(ws2, "action.readback.ack")
        self.assertEqual(ack.data["cmd_id"], "cmd-rb-1")
        self.assertIsNone(session2.desktop.unresolved_command)
        self.assertEqual(journal2.unresolved_count(), 0)

    async def test_execute_capability_step_requires_post_action_context_for_focus_and_mutations(self):
        """PR #345 comment PRRT_kwDOWVtd9s7J2iov: missing after_context must fail closed."""
        from canopy_brain.capability_registry import describe as describe_cap
        from canopy_brain.dispatch import _verify_capability_outcome

        rig = _OfflineDesktopRig(
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW}),
            known_elements=frozenset({1}),
        )
        focus_step = step("f1", "focus", element_ref=1)
        permit = {"session_id": rig.session_id, "cmd_id": "f1", "target_app": "com.apple.TextEdit"}

        # 1. Default after_context=None with require_observation_advance=True (and even False for FOCUS)
        # refuses before sending any frame and produces no facts.
        for require_adv in (True, False):
            with self.subTest(require_observation_advance=require_adv):
                rejected = await rig.desktop.execute_capability_step(
                    focus_step,
                    context=rig.context(),
                    permit=permit,
                    require_observation_advance=require_adv,
                )
                self.assertFalse(rejected.ok)
                self.assertFalse(rejected.verified)
                self.assertFalse(rejected.dispatched)
                self.assertEqual(rejected.status, "blocked")
                self.assertEqual(rejected.dispatch_certainty, DispatchCertainty.NOT_SENT)
                self.assertEqual(rejected.produced_facts, frozenset())
                self.assertEqual(rig.sent, [])

        # 2. Defense-in-depth: _verify_capability_outcome with after_ctx=None also refuses FOCUS.
        verified, status, certainty, unresolved, _reason = _verify_capability_outcome(
            describe_cap("focus"),
            {"element_ref": 1},
            {"ok": True, "status": "verified", "evidence": "AX focus matched",
             "dispatch_certainty": DispatchCertainty.OBSERVED_EFFECT},
            before_ctx=rig.context(),
            after_ctx=None,
            require_observation_advance=True,
        )
        self.assertFalse(verified)
        self.assertEqual(status, "stale")
        self.assertEqual(certainty, DispatchCertainty.POSSIBLY_SENT)
        self.assertTrue(unresolved)

        # 3. Invalid, stale (unadvanced observation_id), and unfocused post-action contexts
        # all fail closed, produce no facts, and block downstream TYPE (zero TYPE sends).
        for label, make_after in (
            ("none_after", lambda _r: None),
            (
                "stale_unadvanced_obs",
                lambda r: CapabilityExecutionContext(
                    mode=RegistryMode.DRIVE, drive_consent=True, general_actions=True,
                    active_app="com.apple.TextEdit",
                    observed_facts=frozenset({Fact.WINDOW, Fact.FOCUSED}),
                    observation_id=1, scope_id="scope-1", window_id=42,
                    known_elements=frozenset({1}),
                ),
            ),
            (
                "unfocused_after",
                lambda r: CapabilityExecutionContext(
                    mode=RegistryMode.DRIVE, drive_consent=True, general_actions=True,
                    active_app="com.apple.TextEdit",
                    observed_facts=frozenset({Fact.WINDOW}),
                    observation_id=2, scope_id="scope-1", window_id=42,
                    known_elements=frozenset({1}),
                ),
            ),
        ):
            with self.subTest(post_context=label):
                bad_rig = _OfflineDesktopRig(
                    active_app="com.apple.TextEdit",
                    observed_facts=frozenset({Fact.WINDOW}),
                    known_elements=frozenset({1}),
                )
                bad_focus = await bad_rig.desktop.execute_capability_step(
                    focus_step,
                    context=bad_rig.context(),
                    permit={"session_id": bad_rig.session_id, "cmd_id": "f1", "target_app": "com.apple.TextEdit"},
                    after_context=lambda r=bad_rig: make_after(r),  # type: ignore[arg-type]
                )
                self.assertFalse(bad_focus.ok)
                self.assertFalse(bad_focus.verified)
                self.assertEqual(bad_focus.status, "stale")
                self.assertTrue(bad_focus.unresolved_effect)
                self.assertEqual(bad_focus.produced_facts, frozenset())

                # Downstream TYPE must not send (blocked by unresolved fence AND missing FOCUSED).
                type_step = step("t2", "type", "f1", text="Never sent")
                downstream = await bad_rig.desktop.execute_capability_step(
                    type_step,
                    context=CapabilityExecutionContext(
                        mode=RegistryMode.DRIVE, drive_consent=True, general_actions=True,
                        active_app="com.apple.TextEdit",
                        observed_facts=bad_focus.produced_facts,
                        observation_id=2, scope_id="scope-1", window_id=42,
                    ),
                    permit={"session_id": bad_rig.session_id, "cmd_id": "t2", "target_app": "com.apple.TextEdit"},
                    after_context=bad_rig.context,
                )
                self.assertFalse(downstream.ok)
                self.assertFalse(downstream.dispatched)
                self.assertEqual(downstream.dispatch_certainty, DispatchCertainty.NOT_SENT)
                self.assertEqual([m["kind"] for m in bad_rig.sent], ["focus"])

        # 4. Providing a real fresh after_context callback verifies observation advance + FOCUSED
        # and allows a verified downstream TYPE step.
        rig2 = _OfflineDesktopRig(
            active_app="com.apple.TextEdit",
            observed_facts=frozenset({Fact.WINDOW}),
            known_elements=frozenset({1}),
        )
        ok_step = await rig2.desktop.execute_capability_step(
            focus_step,
            context=rig2.context(),
            permit={"session_id": rig2.session_id, "cmd_id": "f1", "target_app": "com.apple.TextEdit"},
            after_context=rig2.context,
        )
        self.assertTrue(ok_step.ok, ok_step)
        self.assertTrue(ok_step.verified)
        self.assertEqual(ok_step.produced_facts, frozenset({Fact.WINDOW, Fact.FOCUSED}))

        ok_type = await rig2.desktop.execute_capability_step(
            step("t2", "type", "f1", text="Verified downstream"),
            context=rig2.context(),
            permit={"session_id": rig2.session_id, "cmd_id": "t2", "target_app": "com.apple.TextEdit"},
            after_context=rig2.context,
        )
        self.assertTrue(ok_type.ok, ok_type)
        self.assertTrue(ok_type.verified)
        self.assertEqual([m["kind"] for m in rig2.sent], ["focus", "type"])


if __name__ == "__main__":
    unittest.main()
