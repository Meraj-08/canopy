import pytest

from canopy_brain.commands import CommandParseError, GENERAL_STEPS, parse_command
from canopy_brain.safety import ExecutionMode, SafetyDecision, SafetyGate


def test_planner_cannot_supply_arguments():
    cmd = parse_command("everyday")
    assert cmd.kind in GENERAL_STEPS and not cmd.args
    with pytest.raises(CommandParseError):
        parse_command('everyday trash "Report"')
    gate = SafetyGate(general=True, drive_consent=True)
    for app in ("com.apple.finder", "com.apple.Notes"):
        assert gate.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app=app).decision == SafetyDecision.CONFIRM
        assert gate.evaluate(cmd, mode=ExecutionMode.BACKGROUND, active_app=app).decision == SafetyDecision.DENY
    assert gate.evaluate(cmd, mode=ExecutionMode.DRIVE, active_app="com.apple.mail").decision == SafetyDecision.DENY


if __package__:
    from .test_general_act import GeneralActFixture, button, verified, sent
else:
    from test_general_act import GeneralActFixture, button, verified, sent


class EverydayTests(GeneralActFixture):
    def setUp(self):
        super().setUp()
        self.s.scan_status = "complete"

    async def test_partial_scan(self):
        self.s.scan_status = "partial"
        task = await self.run_goal(["everyday"], [], "trash Trip")
        self.assertNotEqual(task["status"], "completed")
        self.assertFalse(self.commands)

    async def test_verified(self):
        receipt = dict(verified("Finder result verified."), approved=True)
        task = await self.run_goal(["everyday"], [(receipt, [button()])], "rename Trip to Plan")
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(len(self.commands), 1)

        self.assertEqual(self.commands[0]["args"]["text"], "rename Trip to Plan")

    async def test_no_substitute(self):
        task = await self.run_goal(["everyday", "ax_press #1"], [(sent(), [button()])], "trash Trip")
        self.assertNotEqual(task["status"], "completed")
        self.assertEqual(len(self.commands), 1)

    async def test_missing_review(self):
        task = await self.run_goal(["everyday"], [(verified("Finder result verified."), [button()])], "trash Trip")
        self.assertNotEqual(task["status"], "completed")

    async def test_wrong_app_receipt(self):
        receipt = dict(verified("Notes result verified."), approved=True)
        task = await self.run_goal(["everyday"], [(receipt, [button()])], "trash Trip")
        self.assertNotEqual(task["status"], "completed")

    async def test_one_request_only(self):
        task = await self.run_goal(["everyday"], [], "rename Trip to Plan then open Mail")
        self.assertNotEqual(task["status"], "completed")
        self.assertFalse(self.commands)

    async def test_window_changed(self):
        self.s.update_elements([button()], window_id=21)
        receipt = dict(verified("Finder result verified."), approved=True)
        task = await self.run_goal(["everyday"], [(receipt, [button()], "com.apple.finder", 22)], "trash Trip")
        self.assertNotEqual(task["status"], "completed")

    async def test_notes_receipt(self):
        self.s.active_app = "com.apple.Notes"
        receipt = dict(verified("Notes result verified."), approved=True)
        task = await self.run_goal(["everyday"], [(receipt, [button()])], "Trip नोट खोलो")
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(self.commands[0]["args"]["text"], "Trip नोट खोलो")
        self.assertTrue(task["steps"][0]["done"])
        self.assertEqual([c["kind"] for c in self.commands], ["everyday"])
