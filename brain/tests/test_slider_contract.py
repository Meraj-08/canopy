"""Offline slider contract across the planner, signer and desktop transport."""
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import SLIDER_GUIDANCE, parse_command
from canopy_brain.providers import CANOPY_PLANNER_SYSTEM_PROMPT
from canopy_brain.recovery import SYSTEM
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.goal_check import receipt, _evidence_covers_goal
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode
from canopy_brain.routines import Routine, RoutineStep
from canopy_brain.safety import PermitIssuer, SafetyDecision, SafetyGate
from canopy_brain.server import BrainSession

APP = "com.apple.TextEdit"
ZOOM = AXElement(7, "AXSlider", "Zoom", (1, 2, 30, 10))
GOAL = "Set the Zoom slider to 50% of its range"
PROOF = "AX slider Zoom at 50% of range"


class SliderContract(unittest.IsolatedAsyncioTestCase):
    def test_prompt_parity(self):
        for prompt in (SYSTEM, CANOPY_PLANNER_SYSTEM_PROMPT):
            self.assertIn(SLIDER_GUIDANCE, prompt)

    def test_unsigned_metadata(self):
        cmd = parse_command("drag #7 50")
        gate = SafetyGate(drive_consent=True)
        cmd.options["display"] = 2
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            self.assertEqual(gate.evaluate(cmd, mode=mode, elements={7: ZOOM},
                                           active_app=APP).decision, SafetyDecision.DENY)

    def test_proof_rejects_mixed_fields(self):
        issuer = PermitIssuer(b"token")
        permit = issuer.issue(session_id="ss", cmd_id="c", target_app=APP, frame_seq=1)
        wire = parse_command("drag #7 50").to_wire("c")
        for extra in (dict(x1=0), dict(display=1), dict(options={"display": 2}),
                      dict(args={"value": "50", "x2": 4}), dict(line="drag 0 0 1 1")):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                issuer.action_proof({**wire, **extra}, permit)

    def test_goal_requires_named_range_readback(self):
        for goal, evidence, expected in [(GOAL, PROOF, True), (GOAL + " and open Safari", PROOF, False), (GOAL, "AX slider Icon Size at 50% of range", False),
                                         (GOAL, "AX readback matched", False), ("Set zoom to 50%", PROOF, False)]:
            row = receipt(parse_command("drag #7 50"), APP, APP, evidence, goal, controls={7: ZOOM})
            self.assertEqual(_evidence_covers_goal(goal, [row], APP), expected, (goal, evidence))

    async def test_no_reinterpretation(self):
        for goal in ("drag 0 1 2 3", "drag #7 50 on display 2", "Set zoom to 50%",
                     "Set the Icon Size slider to 50% of its range", "Set the Zoom slider to 80% of its range"):
            session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
            session.active_app = APP
            session.update_elements([ZOOM])
            session.desktop = AsyncMock()
            session.desktop.execute.return_value = dict(ok=False, status="failed")
            session.router.stream_plan = AsyncMock(return_value=("test:fixture", ["drag #7 50"], 0))
            result = await session.run_task(goal)
            self.assertEqual(result["task"]["commands_dispatched"], 0, goal)
            session.desktop.execute.assert_not_awaited()

    async def test_slider_goal_rejects_other_mutations(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for after in (False, True):
                with self.subTest(mode=mode, after=after):
                    session = BrainSession(mode=mode, target_app=APP, drive_consent=True)
                    session.update_elements([ZOOM])
                    steps = ["drag #7 50"] if after else []
                    session.router.stream_plan = AsyncMock(side_effect=[
                        ("test:fixture", [line], 0) for line in [*steps, "move_window TextEdit left"]
                    ])
                    sent = []

                    async def send(raw):
                        event = Envelope.from_json(raw)
                        sent.append(event.data["line"])
                        moved_slider = event.data["kind"] == "drag"
                        session.update_elements([AXElement(8, "AXSlider", "Zoom", ZOOM.frame)])
                        self.assertTrue(session.desktop.receive(Envelope("action.result", dict(
                            cmd_id=event.data["cmd_id"], ok=moved_slider, verified=moved_slider,
                            evidence=PROOF if moved_slider else ""), session=session.session_id)))

                    session.desktop = DesktopDispatch(session.session_id, send, 1)
                    task = (await session.run_task(GOAL))["task"]
                    self.assertEqual(sent, steps)
                    self.assertEqual(task["commands_dispatched"], len(steps))
                    self.assertEqual(task["commands_verified"], len(steps))
                    self.assertEqual(task["status"], "blocked")

    async def test_slider_goal_cannot_run_unrelated_routine(self):
        session = BrainSession(mode=ExecutionMode.DRIVE, target_app=APP, drive_consent=True)
        session.update_elements([ZOOM, AXElement(8, "AXButton", "Show Grid", ZOOM.frame)])
        session.routines.register(Routine(GOAL, APP, GOAL, [RoutineStep("press", "AXButton", "Show Grid")]))
        session.desktop = AsyncMock()
        session.desktop.execute.return_value = dict(ok=False, status="failed")
        session.router.stream_plan = AsyncMock()
        task = (await session.run_task(GOAL))["task"]
        session.router.stream_plan.assert_not_awaited()
        session.desktop.execute.assert_not_awaited()
        self.assertEqual(task["status"], "blocked")

    async def test_signed_transport_and_verified_receipt(self):
        session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        session.active_app = APP
        session.update_elements([ZOOM])
        session.permits = PermitIssuer(b"token")
        session.router.stream_plan = AsyncMock(side_effect=[
            ("test:fixture", ["drag #7 50"], 0), ("test:fixture", ["done ok"], 0),
            ("test:review", ["complete"], 0)])
        events = []

        async def send(raw):
            event = Envelope.from_json(raw)
            events.append(event)
            session.update_elements([AXElement(8, "AXSlider", "Zoom", ZOOM.frame)])
            self.assertTrue(session.desktop.receive(Envelope("action.result", dict(
                cmd_id=event.data["cmd_id"], ok=True, verified=True, evidence=PROOF), session="ss")))

        session.session_id = "ss"
        session.desktop = DesktopDispatch("ss", send, 1)
        result = await session.run_task(GOAL)
        self.assertEqual(result["task"]["status"], "completed", result)
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0].data["line"], "drag #7 50")
        self.assertEqual(events[0].data["element"], 7)
        self.assertTrue(events[0].data["action_proof"])
        review = json.loads(session.router.stream_plan.call_args.kwargs["prompt"])
        row, = review["receipts"]
        self.assertEqual((row["slider"], row["range_percent"], row["ref"]), ("Zoom", 50, 7))

        # Same fixed permit as the Swift BrainServerEvent fixture.
        issuer = PermitIssuer(b"token", ttl_s=10.25)
        with patch("canopy_brain.safety.secrets.token_hex", return_value="a"):
            permit = issuer.issue(session_id="ss", cmd_id="c", target_app=APP, frame_seq=1, now=1990)
        self.assertEqual(issuer.action_proof(parse_command("drag #7 50").to_wire("c"), permit),
                         "ee9b4b93fd207c59fb5e754dfc2a432573c9a9b47fb5cf7604def125573987ed")

    async def test_refresh_during_decision_blocks_reused_ref(self):
        session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        session.active_app = APP
        session.update_elements([ZOOM])
        session.desktop = AsyncMock()
        decide = session.decider.decide

        async def refresh(*args):
            session.update_elements([ZOOM])
            return await decide(*args)

        session.decider.decide = refresh
        result = await session.process_command(parse_command("drag #7 50"))
        self.assertEqual(result["status"], "stale")
        session.desktop.execute.assert_not_awaited()

    async def test_uncertain_write_never_retried_or_advertised_as_undoable(self):
        async def send(raw):
            event = Envelope.from_json(raw)
            dispatch.receive(Envelope("action.result", dict(
                cmd_id=event.data["cmd_id"], ok=False, verified=False, partial_change=False,
                retryable=False, message="Slider may have changed"), session="ss"))

        dispatch = DesktopDispatch("ss", send, 1)
        result = await dispatch.execute(parse_command("drag #7 50").to_wire("c"), {})
        self.assertFalse(result["retryable"])
        self.assertFalse(result.get("partial_change"))
        self.assertIn("may have changed", result["reason"])

    async def test_instant_requires_matching_readback_and_fresh_observation(self):
        for evidence, refresh in [(PROOF, False), ("AX slider Icon Size at 50% of range", True),
                                  ("AX slider Zoom at 25% of range", True), (PROOF, True)]:
            session = BrainSession(mode=ExecutionMode.BACKGROUND, target_app=APP)
            session.active_app = APP
            session.update_elements([ZOOM])

            async def execute(command, permit):
                if refresh:
                    session.update_elements([])
                return dict(ok=True, status="verified", evidence=evidence)

            session.desktop = AsyncMock()
            session.desktop.execute.side_effect = execute
            result = await session.run_task("drag #7 50%")
            self.assertEqual(result["task"]["status"], "completed" if refresh and evidence == PROOF else "unverified")
            session.desktop.execute.assert_awaited_once()
