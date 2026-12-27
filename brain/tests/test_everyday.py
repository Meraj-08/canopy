import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from canopy_brain.commands import CommandParseError, GENERAL_STEPS, parse_command
from canopy_brain.safety import ExecutionMode, PermitIssuer, SafetyDecision, SafetyGate
from canopy_brain.storage.journal import ActionJournal, JournalStatus, UnresolvedWrite


class EverydayCommandTests(unittest.TestCase):
    def test_invalid(self):
        for line in ("everyday", "everyday replace_selection Tea", "everyday italic extra",
                     'everyday replace_selection "Tea" ""', "everyday replace_selection Tea Coffee extra",
                     "everyday copy_other Trip Work", "everyday move_other",
                     "everyday delete Trip", "everyday rename Trip",
                     "everyday trash Trip extra", 'everyday append ""', "everyday new_note extra",
                     "everyday append " + "a" * 1025, "everyday select " + "a" * 256):
            with self.subTest(line=line), self.assertRaises(CommandParseError):
                parse_command(line)

    def test_fields(self):
        operations = {
            "com.apple.TextEdit": ("heading_size", "italic", "underline", "replace_selection Tea चाय"),
            "com.apple.Notes": ("new_note", "open Trip", "append Tea", "insert Tea", "heading",
                                "bold", "checklist", "tick Tea"),
            "com.apple.finder": ("select Trip", "rename Trip Plan", "new_folder Trip",
                                 "move Trip Work", "copy Trip Work", "move_other Trip", "copy_other Trip", "trash Trip"),
        }
        gate = SafetyGate(general=True, drive_consent=True)
        issuer = PermitIssuer(secret=b"k" * 32)
        for app, lines in operations.items():
            other = "com.apple.Notes" if app == "com.apple.finder" else "com.apple.finder"
            for op in lines:
                with self.subTest(op=op):
                    cmd = parse_command("everyday " + op)
                    self.assertIn(cmd.kind, GENERAL_STEPS)
                    self.assertEqual(cmd.args["operation"], op.split()[0])

                    def decision(bundle, mode=ExecutionMode.DRIVE):
                        return gate.evaluate(cmd, mode=mode, active_app=bundle).decision

                    self.assertEqual(decision(app), SafetyDecision.CONFIRM)
                    self.assertEqual(decision(other), SafetyDecision.DENY)
                    self.assertEqual(decision(app, ExecutionMode.BACKGROUND), SafetyDecision.DENY)
                    permit = issuer.issue(session_id="s", cmd_id="c", target_app=app, frame_seq=0)
                    wire = cmd.to_wire("c")
                    proof = issuer.action_proof(wire, permit)
                    for key in list(cmd.args):
                        changed = dict(wire, args={**cmd.args, key: "different"})
                        self.assertNotEqual(issuer.action_proof(changed, permit), proof)
                        value = cmd.args.pop(key)
                        self.assertEqual(decision(app), SafetyDecision.DENY)
                        cmd.args[key] = value
                    cmd.args["target"] = "unexpected"
                    self.assertEqual(decision(app), SafetyDecision.DENY)

    def test_separator_in_name_cannot_change_field_boundaries(self):
        first = parse_command('everyday rename "a|new_name=b" "c"')
        second = parse_command('everyday rename "a" "b|new_name=c"')
        self.assertNotEqual(first.fingerprint, second.fingerprint)

    def test_overlap(self):
        for app, op in (("com.apple.finder", "move_other"), ("com.apple.finder", "copy_other"),
                        ("com.apple.finder", "trash"), ("com.apple.Notes", "append"),
                        ("com.apple.TextEdit", "replace_selection Day")):
            with self.subTest(app=app), TemporaryDirectory() as directory:
                first = parse_command(f'everyday {op} "Trip"').fingerprint
                self.assertEqual(first, parse_command(f"everyday {op} Trip").fingerprint)
                different = parse_command(f"everyday {op} Plan").fingerprint
                self.assertNotEqual(first, different)
                journal = ActionJournal(Path(directory) / "journal.sqlite")
                try:
                    key = journal.record_intent(session_id="one", permit_id="p", command_kind="everyday",
                                                target_app=app, surface=1, live_task="first", live_input=first)
                    self.assertTrue(journal.mark(key, JournalStatus.DISPATCHED, reason="accepted"))
                    journal.check_overlap("two", app, "everyday", 1, "second", different)
                    with self.assertRaises(UnresolvedWrite):
                        journal.check_overlap("two", app, "everyday", 2, "reworded", first)
                finally:
                    journal.close()


if __package__:
    from .test_general_act import GeneralActFixture, button, verified, sent
else:
    from test_general_act import GeneralActFixture, button, verified, sent


class EverydayTests(GeneralActFixture):
    def setUp(self):
        super().setUp()
        self.s.scan_status = "complete"

    async def test_textedit_selection(self):
        self.s.active_app = "com.apple.TextEdit"
        receipt = dict(verified("TextEdit result verified."), approved=True)
        task = await self.run_goal(['everyday replace_selection "Tea" "चाय"'], [(receipt, [button()])],
                                   "selection mein Tea ko चाय se badlo")
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(self.commands[0]["args"], dict(operation="replace_selection", item="Tea",
                                                        payload="चाय", review="required"))

    async def test_partial_scan(self):
        self.s.scan_status = "partial"
        task = await self.run_goal(["everyday trash Trip"], [], "trash Trip")
        self.assertNotEqual(task["status"], "completed")
        self.assertFalse(self.commands)

    async def test_verified(self):
        receipt = dict(verified("Finder result verified."), approved=True)
        task = await self.run_goal(["everyday rename Trip Plan"], [(receipt, [button()])], "rename Trip to Plan")
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(self.commands[0]["args"], dict(operation="rename", item="Trip", new_name="Plan", review="required"))

    async def test_no_substitute(self):
        task = await self.run_goal(["everyday trash Trip", "ax_press #1"], [(sent(), [button()])], "trash Trip")
        self.assertNotEqual(task["status"], "completed")
        self.assertEqual(len(self.commands), 1)

    async def test_missing_review(self):
        task = await self.run_goal(["everyday trash Trip"], [(verified("Finder result verified."), [button()])], "trash Trip")
        self.assertNotEqual(task["status"], "completed")

    async def test_wrong_app_receipt(self):
        receipt = dict(verified("Notes result verified."), approved=True)
        task = await self.run_goal(["everyday trash Trip"], [(receipt, [button()])], "trash Trip")
        self.assertNotEqual(task["status"], "completed")

    async def test_one_request_only(self):
        task = await self.run_goal(["everyday rename Trip Plan"], [], "rename Trip to Plan then open Mail")
        self.assertNotEqual(task["status"], "completed")
        self.assertFalse(self.commands)

    async def test_window_changed(self):
        self.s.update_elements([button()], window_id=21)
        receipt = dict(verified("Finder result verified."), approved=True)
        task = await self.run_goal(["everyday trash Trip"], [(receipt, [button()], "com.apple.finder", 22)], "trash Trip")
        self.assertNotEqual(task["status"], "completed")

    async def test_notes_receipt(self):
        self.s.active_app = "com.apple.Notes"
        receipt = dict(verified("Notes result verified."), approved=True)
        task = await self.run_goal(["everyday open Trip"], [(receipt, [button()])], "Trip नोट खोलो")
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(self.commands[0]["args"], dict(operation="open", item="Trip", review="required"))
        self.assertTrue(task["steps"][0]["done"])
        self.assertEqual([c["kind"] for c in self.commands], ["everyday"])

    async def test_other_window(self):
        receipt = dict(verified("Finder result verified."), approved=True)
        task = await self.run_goal(["everyday move_other Report"], [(receipt, [button()])],
                                   "Report को दूसरी विंडो में ले जाओ")
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["args"] for c in self.commands],
                         [dict(operation="move_other", item="Report", review="required")])
