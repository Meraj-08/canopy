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
            if refresh and evidence == PROOF:
                self.assertIn("at write time", result["task"]["summary"])
            session.desktop.execute.assert_awaited_once()


class SliderIntentTests(unittest.IsolatedAsyncioTestCase):
    def session(self, mode=ExecutionMode.DRIVE):
        session = BrainSession(mode=mode, target_app=APP, drive_consent=True)
        session.update_elements([ZOOM, AXElement(8, "AXButton", "Show Grid", ZOOM.frame)])
        session.desktop = AsyncMock()
        session.desktop.execute.return_value = dict(ok=False, status="failed")
        session.router.stream_plan = AsyncMock(return_value=("test:fixture", ["move_window TextEdit left"], 0))
        return session

    async def test_ambiguous_request_stops_before_planning_or_routine_resolution(self):
        for goal in ("Set the Zoom slider to 50%", GOAL + " please", "Set zoom to 50%",
                     "Set the Font Size to 80%", "Drag the Volume slider to 25% of its range",
                     GOAL + " and open Safari", "Please adjust magnification", "Zoom to 50%",
                     'Set "Zoom" to 50%', "Can you zoom in?", "Set size to 50%",
                     "Make the Zoom 75", "Put magnification halfway", "Turn up the font size",
                     "Set volume to 50%", "Please drag 10 20 30 40", "Could you drag -1 2 3 4?",
                     "Please drag #7 75 on display 2", "Adjust brightness to 30 percent",
                     "Put opacity halfway", "Bump the Zoom to 80", "Turn the volume down",
                     "Set contrast 75", "Turn the contrast up", "Nudge saturation by 15%",
                     "Volume 50%", "Brightness halfway", "Opacity 0.5", "Contrast down",
                     "Crank volume to 80", "Boost brightness", "Dim the brightness",
                     "Amplify the font size", "Peg magnification at maximum", "Dial exposure to 70%",
                     "Crank exposure to 35%", "Ramp the Zoom up", "Please max out saturation",
                     '"drag" 10 20 30 40', "'drag #7 50'", 'Please run "drag 1 2 3 4"',
                     'dr"ag" 1 2 3 4', "drag_10_20_30_40", "please drag_to 1 2 3 4",
                     "drag_and_drop 1 2 3 4", "d_r_a_g #7 50", '"Set the Zoom slider to 50% of its range"',
                     "Explain Zoom and then set volume to 50%", 'Find "Zoom" then drag_1_2_3_4',
                     "Move TextEdit to the left half and crank brightness halfway",
                     "Explain volume;set brightness to 50%", "Find Zoom,drag #7 50",
                     'Search for "Zoom".Set volume to 50%', "Write hello!adjust brightness",
                     "Explain Zoom\nraise volume", "Verify Zoom|drag_1_2_3_4",
                     "Find the Zoom slider then set it to 50%", "Find the slider and move it halfway",
                     "Find the Zoom slider set it to 50%", "Search for docs while adjusting volume",
                     "Find the Zoom slider and adjust it", "Explain brightness;raise it",
                     "Find the Zoom slider;change it", "Verify volume then boost that",
                     "Find Zoom slider make it 50%",
                     'Fill the field with "hello" then change the volume',
                     'Set the text size to "50%"', "Explain Zoom but crank the brightness", "Find Zoom followed by drag #7 50",
                     'Write "hello" now set the Zoom slider to 50%', "Explain Zoom:drag #7 50",
                     "Adjust exposure to half on the left screen", "Set gamma to a quarter in this window",
                     "Turn the left dial to half", "Set gain to 75% on the right half",
                     "Move TextEdit to the left quarter", "Move TextEdit to a quarter of the screen",
                     "Move TextEdit to the top left half", "Put TextEdit in the right quarter"):
            for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
                for collision in (False, True):
                    with self.subTest(goal=goal, mode=mode, collision=collision):
                        session = self.session(mode)
                        if collision:
                            session.routines.register(Routine(goal, APP, goal, [
                                RoutineStep("press", "AXButton", "Show Grid")]))
                        with (patch.object(session.routines, "get", wraps=session.routines.get) as lookup,
                              patch.object(session.routines, "resolve", wraps=session.routines.resolve) as resolve):
                            task = (await session.run_task(goal))["task"]
                        session.desktop.execute.assert_not_awaited()
                        session.router.stream_plan.assert_not_awaited()
                        lookup.assert_not_called()
                        resolve.assert_not_called()
                        self.assertEqual(task["status"], "blocked")

    async def test_unrelated_goals_and_literal_text_keep_their_routes(self):
        for goal in ('Find the phrase "Set zoom to 50%"', "Inspect TextEdit", "Find a zoom meeting",
                     'Find "Please drag 10 20 30 40"', "Please move Finder left on display 2",
                     "Make a new TextEdit document", "Make Safari full screen", "Set up a meeting",
                     'Make a document and type "Set the Zoom slider to 50%"'):
            session = self.session()
            session.router.stream_plan.return_value = ("test:fixture", ["say ok"], 0)
            await session.run_task(goal)
            session.router.stream_plan.assert_awaited_once()
        session = self.session()
        result = await session.run_task("type Set the Zoom slider to 50%")
        self.assertEqual(result["route"], "instant")
        self.assertEqual(session.desktop.execute.await_args.args[0]["kind"], "type")

    async def test_non_adjustment_context_preserves_planner_and_routine_routes(self):
        for goal in ("Explain how to drag a slider", "How do I set the Zoom slider to 50%?",
                     "What does brightness halfway mean?", "Search for Zoom slider settings",
                     "Find instructions for drag and drop", "Look up volume 50%",
                     "Show me how to change magnification", "In Notes write brightness halfway",
                     'Make a note saying "drag_1_2_3_4"', 'Find "Zoom and drag #7 50"',
                     "Write Volume 50% in TextEdit", "Please type drag #7 50",
                     'Create a document and type "Brightness halfway"',
                     'Search for "drag 1 2 3 4"', 'Explain "Set the Zoom slider to 50% of its range"',
                     'Fill the search box with "Volume 50%"', 'Replace "zoom" with "brightness"',
                     'Set the text field to "drag #7 50"', 'Edit the document to say “Volume 50%”',
                     'Verify that Zoom is set to 50%', 'Verify "Zoom"', 'Check that "Brightness" is visible', 'Inspect the Zoom slider',
                     'Find "zoom;set brightness to 50%"', 'Write "x;drag #7 50" in TextEdit',
                     'Calculate 50% of 200', 'Compute 25% of 80', 'What is 75% of 40?',
                     'Calculate a quarter of 200', 'Calculate 25 percent of $80 in Calculator',
                     'Use Calculator to calculate 40% of 100', '50% of 200'):
            for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
                for collision in (False, True):
                    with self.subTest(goal=goal, mode=mode, collision=collision):
                        session = self.session(mode)
                        session.router.stream_plan.return_value = ("test:fixture", ["say ok"], 0)
                        if collision:
                            session.routines.register(Routine(goal, APP, goal, [RoutineStep("plan")]))
                        with patch.object(session.routines, "resolve", wraps=session.routines.resolve) as resolve:
                            await session.run_task(goal)
                        self.assertEqual(resolve.call_count, int(collision))
                        session.router.stream_plan.assert_awaited_once()
                        session.desktop.execute.assert_not_awaited()

    async def test_handoff_cannot_supply_a_success_receipt(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for verb in ("say", "answer"):
                for after in (False, True):
                    with self.subTest(mode=mode, verb=verb, after=after):
                        claim = f'{verb} "Success! Zoom is now 50% and will stay there."'
                        if after:
                            task, sent, planner = await self.observed_plan("inspect TextEdit", suffix=[claim], mode=mode)
                            self.assertEqual(sent, ["inspect", "drag"])
                            self.assertEqual(planner.await_count, 3)
                        else:
                            session = self.session(mode)
                            session.router.stream_plan.return_value = ("test:fixture", [claim], 0)
                            task = (await session.run_task(GOAL))["task"]
                            session.desktop.execute.assert_not_awaited()
                        self.assertNotEqual(task["status"], "completed")
                        self.assertNotIn("Success", task["summary"])
                        self.assertNotIn("stay there", task["summary"])
                        if after:
                            self.assertIn("at write time", task["summary"])

    async def test_quarter_rejects_wrong_display_before_dispatch(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            session = self.session(mode)
            session.router.stream_plan.return_value = (
                "test:fixture", ["move_window TextEdit bottom right on display 1"], 0)
            task = (await session.run_task("Move TextEdit to the bottom right quarter of display 2"))["task"]
            session.desktop.execute.assert_not_awaited()
            self.assertEqual(task["status"], "blocked")

    async def test_quarter_does_not_authorize_half_or_unrelated_routine(self):
        goal = "Move TextEdit to the top left quarter"
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for collision in (False, True):
                with self.subTest(mode=mode, collision=collision):
                    session = self.session(mode)
                    if collision:
                        session.routines.register(Routine(goal, APP, goal, [
                            RoutineStep("press", "AXButton", "Show Grid")]))
                    task = (await session.run_task(goal))["task"]
                    session.desktop.execute.assert_not_awaited()
                    self.assertEqual(task["status"], "blocked")

    def test_fraction_requires_matching_geometry(self):
        for goal, half in (("Move TextEdit to the left quarter", "left"),
                           ("Move TextEdit to a quarter of the screen", "left"),
                           ("Put TextEdit in a quarter of the screen", "right"),
                           ("Put TextEdit in the right quarter", "right"),
                           ("Move TextEdit to the top left half", "top left")):
            with self.subTest(goal=goal):
                row = receipt(parse_command("move_window TextEdit " + half), APP, APP, "Matched", goal)
                self.assertFalse(_evidence_covers_goal(goal, [row], APP))

    async def test_window_fractions_still_dispatch_and_verify(self):
        for goal, position in (("Move TextEdit to the left half of the screen", "left"),
                               ("Move TextEdit to the top right quarter", "top right"),
                               ("Put TextEdit on the right half", "right"),
                               ("Move TextEdit to the bottom left quarter on display 2", "bottom left on display 2")):
            for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
                with self.subTest(goal=goal, mode=mode):
                    session = self.session(mode)
                    session.router.stream_plan.side_effect = [
                        ("test:fixture", [line], 0) for line in
                        [f'move_window TextEdit {position}', "done ok", "complete"]]

                    async def execute(command, permit):
                        session.update_elements([ZOOM])
                        return dict(ok=True, status="verified", evidence="AX position and size matched")

                    session.desktop.execute.side_effect = execute
                    task = (await session.run_task(goal))["task"]
                    session.desktop.execute.assert_awaited_once()
                    self.assertEqual(session.desktop.execute.await_args.args[0]["args"]["position"], position)
                    self.assertEqual(task["status"], "completed")

    def test_quarter_screen_receipt_must_match_display(self):
        goal = "Move TextEdit to the bottom left quarter on display 2"
        wrong = receipt(parse_command("move_window TextEdit bottom left on display 1"),
                        APP, APP, "AX position and size matched", goal)
        self.assertFalse(_evidence_covers_goal(goal, [wrong], APP))

    async def observed_plan(self, observation, *, stop_after=None, suffix=None,
                            mode=ExecutionMode.DRIVE, duplicate=False, later=None):
        session = self.session(mode)
        lines = [observation, "drag #9 50", *(suffix or []), "done ok", "complete"]
        session.router.stream_plan.side_effect = [("test:fixture", [line], 0) for line in lines]
        sent = []

        async def execute(command, permit):
            kind = command["kind"]
            sent.append(kind)
            # Refresh the ref after inspection and reuse it for another label after input.
            label = "Icon Size" if kind == "drag" else "Zoom"
            ref = 10 if len(sent) > 2 else 9
            elements = [AXElement(ref, "AXSlider", label, ZOOM.frame)]
            if duplicate:
                elements.append(ZOOM)
            session.update_elements(later if later is not None and len(sent) > 2 else elements)
            if stop_after == kind:
                session.stop_all()
            return dict(ok=True, status="verified", evidence=PROOF if kind == "drag" else "Observed Zoom")

        session.desktop.execute.side_effect = execute
        task = (await session.run_task(GOAL))["task"]
        return task, sent, session.router.stream_plan

    async def test_observation_then_one_drag_uses_pre_write_control(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for observation in ("inspect TextEdit", "verify Zoom"):
                with self.subTest(mode=mode, observation=observation):
                    task, sent, planner = await self.observed_plan(observation, mode=mode)
                    self.assertEqual(sent, [observation.split()[0], "drag"])
                    self.assertEqual(task["status"], "completed")
                    before, change = json.loads(planner.call_args.kwargs["prompt"])["receipts"]
                    self.assertEqual(before["action"], sent[0])
                    self.assertEqual((change["control"], change["ref"], change["range_percent"]), ("zoom", 9, 50))

    async def test_identical_observation_may_refresh_once_after_drag(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for observation in ("inspect TextEdit", "verify Zoom"):
                with self.subTest(mode=mode, observation=observation):
                    task, sent, planner = await self.observed_plan(observation, suffix=[observation], mode=mode)
                    kind = observation.split()[0]
                    self.assertEqual(sent, [kind, "drag", kind])
                    self.assertEqual(task["status"], "completed")
                    rows = json.loads(planner.call_args.kwargs["prompt"])["receipts"]
                    self.assertEqual([r["action"] for r in rows], sent)
                    self.assertEqual(rows[1]["range_percent"], 50)

    async def test_post_drag_observation_cannot_prove_final_state(self):
        changed = AXElement(12, "AXSlider", "Zoom", ZOOM.frame, value_preview="25")
        other = AXElement(13, "AXSlider", "Icon Size", ZOOM.frame)
        disabled = AXElement(14, "AXSlider", "Zoom", ZOOM.frame, enabled=False)
        secure = AXElement(15, "AXSlider", "Zoom", ZOOM.frame, secure=True)
        duplicate = AXElement(16, "AXSlider", "zoom", ZOOM.frame)
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for later in ([], [other], [changed, ZOOM], [changed, duplicate], [disabled], [secure], [changed]):
                with self.subTest(mode=mode, later=later):
                    task, sent, planner = await self.observed_plan(
                        "inspect TextEdit", suffix=["inspect TextEdit"], mode=mode, later=later)
                    self.assertEqual(sent, ["inspect", "drag", "inspect"])
                    if later == [changed]:
                        # A display value is not an AX range position.
                        self.assertEqual(task["status"], "completed")
                        self.assertIn("at write time", task["summary"])
                        self.assertIn("at write time", planner.call_args.kwargs["system"])
                    else:
                        self.assertEqual(task["status"], "unverified")
                        self.assertEqual(planner.await_count, 3)

    async def test_refresh_does_not_allow_loops_or_mutation_replay(self):
        for repeated in ("inspect TextEdit", "drag #9 50", "drag #10 50", "move_window TextEdit left"):
            with self.subTest(repeated=repeated):
                task, sent, _ = await self.observed_plan("inspect TextEdit", suffix=["inspect TextEdit", repeated])
                self.assertEqual(sent, ["inspect", "drag", "inspect"])
                self.assertEqual(task["status"], "blocked")

    async def test_repeat_before_drag_still_blocked(self):
        session = self.session()
        session.router.stream_plan.return_value = ("test:fixture", ["verify Zoom"], 0)

        async def verify(command, permit):
            session.update_elements([ZOOM])
            return dict(ok=True, status="verified", evidence="Observed Zoom")

        session.desktop.execute.side_effect = verify
        task = (await session.run_task(GOAL))["task"]
        session.desktop.execute.assert_awaited_once()
        self.assertEqual(task["status"], "blocked")

    async def test_interruption_never_continues_or_reviews(self):
        for stop, expected in (("inspect", ["inspect"]), ("drag", ["inspect", "drag"])):
            task, sent, planner = await self.observed_plan("inspect TextEdit", stop_after=stop)
            self.assertEqual(sent, expected)
            self.assertEqual(task["status"], "stopped")
            self.assertEqual(planner.await_count, len(expected))

    async def test_duplicate_after_inspection_prevents_write(self):
        task, sent, _ = await self.observed_plan("inspect TextEdit", duplicate=True)
        self.assertEqual(sent, ["inspect"])
        self.assertEqual(task["status"], "denied")

    async def test_observation_does_not_reset_mutation_budget(self):
        task, sent, _ = await self.observed_plan("inspect TextEdit", suffix=["verify Zoom", "drag #10 50"])
        self.assertEqual(sent, ["inspect", "drag", "verify"])
        self.assertEqual(task["status"], "blocked")

    def test_casefold_collision_cannot_authorize_or_prove_drag(self):
        controls = {7: ZOOM, 8: AXElement(8, "AXSlider", "zoom", ZOOM.frame)}
        cmd = parse_command("drag #7 50")
        decision = SafetyGate(drive_consent=True).evaluate(
            cmd, mode=ExecutionMode.DRIVE, elements=controls, active_app=APP)
        self.assertEqual(decision.decision, SafetyDecision.DENY)
        row = receipt(cmd, APP, APP, PROOF, GOAL, controls=controls)
        self.assertFalse(_evidence_covers_goal(GOAL, [row], APP))

    def test_goal_check_control_percent_contract_cannot_replace_range_proof(self):
        # 34cca30 classifies the pre-action control and reports percent.
        row = dict(action="drag", before=APP, after=APP, evidence=PROOF, control="zoom", percent=50)
        observe = dict(action="inspect", before=APP, after=APP, evidence="Observed Zoom")
        self.assertFalse(_evidence_covers_goal(GOAL, [row], APP))
        bound = dict(row, slider="Zoom", range_percent=50, ref=7)
        self.assertTrue(_evidence_covers_goal(GOAL, [observe, bound, observe], APP))
        for bad in (dict(control="font size"), dict(percent=25), dict(evidence="AX readback matched")):
            self.assertFalse(_evidence_covers_goal(GOAL, [{**bound, **bad}], APP))
        for extra in (bound, dict(observe, action="focus"), dict(observe, after="com.apple.Safari")):
            self.assertFalse(_evidence_covers_goal(GOAL, [extra, bound], APP))
        self.assertFalse(_evidence_covers_goal("Set the zoom to 50%", [bound], APP))
