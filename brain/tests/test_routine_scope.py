"""Offline local plans with one scripted desktop observation per action."""
import unittest

from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode
from canopy_brain.routines import Routine, RoutineStep
from canopy_brain.server import BrainSession


def button(ref=1, label="Next", role="AXButton", **extra):
    return AXElement(ref, role, label, (1, 2, 3, 4), **extra)


def verified(evidence="AX tab selected"):
    return dict(ok=True, verified=True, evidence=evidence, dispatch_certainty="observed_effect")


class LocalPlanFixture(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.s = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        self.s.active_app = "com.apple.finder"
        self.s.update_elements([button()])
        self.commands = []
        self.s.desktop = DesktopDispatch(self.s.session_id, self.native, 5)

    async def native(self, raw):
        """Plays the Mac: a fresh observation, then one result."""
        event = Envelope.from_json(raw)
        self.assertEqual(event.type, "action.execute")
        self.commands.append(event.data)
        result, controls, *app = self.outcomes.pop(0)
        if app:
            self.s.active_app = app[0]
        if controls is not None:
            self.s.update_elements(controls, window_id=app[1] if len(app) > 1 else None)
        data = {"cmd_id": event.data["cmd_id"], **result}
        self.assertTrue(self.s.desktop.receive(Envelope("action.result", data, session=self.s.session_id)))


class RoutineScope(LocalPlanFixture):
    async def test_routine_requires_its_own_app(self):
        for target, expected in (("com.apple.Notes", 0), ("", 0), ("com.apple.finder", 1)):
            self.setUp()
            self.s.scan_status = "complete"
            self.s.routines.register(Routine("review draft", target, "review draft",
                                             [RoutineStep("press", "AXButton", "Next")]))
            self.outcomes = [(verified(), [button(1)])]
            await self.s.run_task("review draft")
            self.assertEqual(len(self.commands), expected)

    async def test_rebind_only_in_original_window(self):
        for window, controls, expected in (
            (1, [button(8, "Other"), button(9, "Next")], [7, 9]),
            (2, [button(8, "Next")], [7]),
            (1, [button(8, "Other")], [7]),
            (1, [button(8), button(9)], [7]),
            (1, [button(8, "Next", "AXTab")], [7]),
        ):
            with self.subTest(window=window, controls=controls):
                self.setUp()
                self.s.scan_status = "complete"
                self.s.update_elements([button(7, "First"), button(8)], window_id=1)
                app = self.s.active_app
                self.s.routines.register(Routine("review draft", app, "review draft",
                    [RoutineStep("press", "AXButton", name) for name in ("First", "Next")]))
                self.outcomes = [(verified(), controls, app, window), (verified(), [], app, window)]
                result = await self.s.run_task("review draft")
                self.assertEqual([cmd["element"] for cmd in self.commands], expected)
                if len(expected) == 1:
                    self.assertNotEqual(result["task"]["status"], "completed")


class LocalChain(LocalPlanFixture):
    async def test_app_sequence_rechecks_after_each_step(self):
        for case in ("dialog", "password", "challenge", "missing", "invalidated", "clear"):
            with self.subTest(case=case):
                self.setUp()
                self.s.scan_status = "complete"
                native = self.native

                async def send(raw):
                    await native(raw)
                    if case == "dialog":
                        self.s.transient_layer = "AXDialog"
                    if case == "invalidated":
                        self.s.invalidate_observation()

                self.s.desktop.send = send
                controls = {"password": [button(1, secure=True)], "challenge": [button(2, "captcha")],
                            "missing": None}.get(case, [])
                self.outcomes = [(verified("Foreground app verified"), controls, "com.apple.Notes"),
                                 (verified("Foreground app verified"), [], "com.apple.iCal")]
                task = (await self.s.run_task("open Notes then open Calendar"))["task"]
                self.assertEqual(len(self.commands), 2 if case == "clear" else 1)
                if case == "clear":
                    self.assertEqual(task["status"], "completed")
                else:
                    self.assertNotEqual(task["status"], "completed")
                    if case not in ("missing", "invalidated"):
                        self.assertIn("1", task["summary"])


class GeneralActIntegration(LocalPlanFixture):
    def setUp(self):
        super().setUp()
        self.s.enable_general_act()
        self.s.scan_status = "complete"
        self.s.update_elements([button(7, "First"), button(8)], window_id=1)

    async def test_refusal_then_direct_press_stays_local(self):
        from unittest.mock import AsyncMock

        self.s.router.stream_plan = AsyncMock(side_effect=AssertionError("unexpected planner"))
        refused = await self.s.run_task("never open Notes")
        self.assertEqual(refused["task"]["status"], "blocked")
        self.assertFalse(self.commands)
        self.outcomes = [(verified(), [], self.s.active_app, 1)]
        pressed = await self.s.run_task('press "Next"')
        self.assertEqual(pressed["route"], "instant")
        self.assertEqual([c["element"] for c in self.commands], [8])
        self.s.router.stream_plan.assert_not_called()

    async def test_freshness_after_verified_and_dispatched_steps(self):
        sent = dict(ok=True, verified=False, evidence="Pressed once.", dispatch_certainty="dispatched",
                    change_observed=True)
        for status, first in (("verified", verified()), ("dispatched", sent)):
            for case in ("extra_scan", "dialog", "clear"):
                with self.subTest(status=status, case=case):
                    self.setUp()
                    app = self.s.active_app
                    self.s.routines.register(Routine("review draft", app, "review draft",
                        [RoutineStep("press", "AXButton", name) for name in ("First", "Next")]))
                    self.outcomes = [(first, [button(9)], app, 1), (verified(), [], app, 1)]

                    async def send(raw):
                        await self.native(raw)
                        if case == "extra_scan":
                            self.s.update_elements([button(9)], window_id=1)
                        elif case == "dialog":
                            self.s.transient_layer = "AXDialog"

                    self.s.desktop.send = send
                    result = await self.s.run_task("review draft")
                    self.assertEqual(result["results"][0]["status"], status)
                    expected = [7, 9] if case == "clear" else [7]
                    self.assertEqual([c["element"] for c in self.commands], expected)
                    final = "completed" if status == "verified" else "dispatched"
                    self.assertEqual(result["task"]["status"], final if case == "clear" else "stale")
