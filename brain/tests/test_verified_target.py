"""Offline grammar, safety, and dispatch fixtures for image-bound input."""
from dataclasses import replace
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock

from canopy_brain.commands import CommandParseError, parse_command
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.safety import SafetyDecision, SafetyGate
from canopy_brain.server import BrainSession

APP = "com.apple.TextEdit"
BUTTON = AXElement(1, "AXButton", "Show Sidebar", (20, 40, 100, 24))
EDITOR = AXElement(2, "AXTextArea", "Document", (20, 80, 400, 400), focused=True)
CLICK = 'visual_click 80 100 "Show Sidebar" "Hide Sidebar"'


class VerifiedTargetTests(unittest.IsolatedAsyncioTestCase):
    def test_schema(self):
        command = parse_command(CLICK)
        self.assertEqual(command.to_wire("1")["args"],
                         dict(x=80, y=100, target="Show Sidebar", expect="Hide Sidebar"))
        self.assertFalse(command.is_read_only)
        for bad in [CLICK.replace("80", "-1"), CLICK + " right", "press #2 cmd+w", "press #2 shift+left x21"]:
            with self.assertRaises(CommandParseError):
                parse_command(bad)

    def test_gate(self):
        gate = SafetyGate(target_app=APP, drive_consent=True)

        def allowed(line, controls=(BUTTON, EDITOR), mode=ExecutionMode.DRIVE):
            return gate.evaluate(parse_command(line), mode=mode, active_app=APP,
                                 elements={e.ref: e for e in controls}).decision == SafetyDecision.ALLOW

        self.assertTrue(allowed(CLICK))
        self.assertFalse(allowed(CLICK, mode=ExecutionMode.BACKGROUND))
        self.assertFalse(allowed(CLICK, mode=ExecutionMode.GUIDE))
        self.assertFalse(allowed(CLICK, (BUTTON, replace(BUTTON, ref=3))))
        self.assertFalse(allowed(CLICK, (replace(BUTTON, secure=True),)))
        self.assertFalse(allowed(CLICK.replace("Hide Sidebar", "Hide Toolbar")))
        self.assertFalse(allowed("click 80 100"))
        self.assertTrue(allowed("press #2 shift+left x2"))
        self.assertFalse(allowed("press #1 shift+left"))
        self.assertFalse(allowed("press #2 cmd+a", (replace(EDITOR, focused=False),)))

    async def test_permit_and_stale_capture(self):
        session = BrainSession(mode=ExecutionMode.DRIVE, target_app=APP)
        session.safety.drive_consent = True
        session.active_app = APP
        session.screen_authorized = True
        session.update_elements([BUTTON], capture_generation=7, window_id=42, display_id=3,
                                display_scale=2, media_requirement="image_required")
        session.desktop = SimpleNamespace(execute=AsyncMock(return_value=dict(
            ok=False, status="unverified", dispatch_certainty="possibly_sent")))
        session.decider = SimpleNamespace(decide=AsyncMock(return_value=SimpleNamespace(answer=False)))
        for observation in (-1, session.observation_id):
            session.frame_observation = observation
            session.latest_frame_seq = 23
            session.latest_frame_jpeg = b"offline-frame"
            outcome = await session.process_command(parse_command(CLICK))
            self.assertFalse(outcome["ok"])
            if observation == -1:
                session.desktop.execute.assert_not_called()
        session.desktop.execute.assert_awaited_once()
        wire, permit = session.desktop.execute.await_args.args
        self.assertEqual(wire["kind"], "visual_click")
        self.assertTrue(wire["action_proof"])
        self.assertEqual([permit[k] for k in ("frame_seq", "capture_generation", "window_id",
                                              "display_id", "display_scale")], [23, 7, 42, 3, 2])
