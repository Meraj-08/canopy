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
