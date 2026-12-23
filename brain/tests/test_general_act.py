"""Offline general action policy and wire format checks."""
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import CommandParseError, CommandStreamGuard, parse_command
from canopy_brain.protocol import AXElement, ExecutionMode, SameLabel
from canopy_brain.safety import PermitIssuer, SafetyDecision, SafetyGate
APP = "com.apple.finder"


def button(ref=1, label="Next", role="AXButton", **extra):
    return AXElement(ref, role, label, (1, 2, 3, 4), **extra)

class GeneralPolicyTests(unittest.TestCase):
    def assess(self, line, *, general=True, mode=ExecutionMode.DRIVE, elements=()):
        gate = SafetyGate(drive_consent=True, general=general)
        return gate.evaluate(parse_command(line), mode=mode, active_app=APP,
                             elements={e.ref: e for e in elements}).decision

    def test_menus(self):
        line = 'menu "File" "New Folder"'
        self.assertEqual(self.assess(line, general=False), SafetyDecision.DENY)
        self.assertEqual(self.assess(line), SafetyDecision.ALLOW)
        self.assertEqual(self.assess('menu "File" "Delete"'), SafetyDecision.CONFIRM)
        self.assertEqual(self.assess(line, mode=ExecutionMode.GUIDE), SafetyDecision.DENY)

    def test_shortcuts(self):
        for line, mode, expected in (
                ("press cmd+f", ExecutionMode.DRIVE, SafetyDecision.ALLOW),
                ("press return", ExecutionMode.DRIVE, SafetyDecision.ALLOW),  # The Mac decides and asks.
                ("press cmd+q", ExecutionMode.DRIVE, SafetyDecision.CONFIRM),
                ("press cmd+f", ExecutionMode.BACKGROUND, SafetyDecision.DENY),
                ("press cmd+a", ExecutionMode.BACKGROUND, SafetyDecision.ALLOW)):
            with self.subTest(line=line, mode=mode):
                self.assertEqual(self.assess(line, mode=mode), expected)
        self.assertEqual(self.assess("press cmd+f", general=False), SafetyDecision.DENY)
        secure = AXElement(1, "AXTextField", "Password", (0, 0, 9, 9), focused=True, secure=True)
        self.assertEqual(self.assess("press return", elements=[secure]), SafetyDecision.DENY)

    def test_pixel_click_is_drive_only_and_always_asked(self):
        line = 'pixel_click 30 40 "Back"'
        self.assertEqual(self.assess(line), SafetyDecision.CONFIRM)
        self.assertEqual(self.assess(line, general=False), SafetyDecision.DENY)
        self.assertEqual(self.assess(line, mode=ExecutionMode.BACKGROUND), SafetyDecision.DENY)
        self.assertEqual(self.assess(line, elements=[button(secure=True)]), SafetyDecision.DENY)
        for bad in ("pixel_click 30 40", "pixel_click -1 40 x", 'pixel_click 1 2 ""', "pixel_click 1 2 x right"):
            with self.subTest(line=bad), self.assertRaises(CommandParseError):
                parse_command(bad)

    def test_same_label_controls_allow_only_a_press_and_ask_when_indistinct(self):
        def twin(distinct, **extra):
            return [button(label="Open", ambiguous=True, same_label=SameLabel(2, 3, "Invoice B", distinct), **extra)]
        self.assertEqual(self.assess("ax_press #1", elements=twin(True)), SafetyDecision.ALLOW)
        self.assertEqual(self.assess("ax_press #1", elements=twin(False)), SafetyDecision.CONFIRM)
        self.assertEqual(self.assess("ax_press #1", elements=twin(True), general=False), SafetyDecision.DENY)
        self.assertEqual(self.assess("ax_press #1", elements=[button(ambiguous=True)]), SafetyDecision.DENY)
        for bad in (dict(secure=True), dict(enabled=False)):
            self.assertEqual(self.assess("ax_press #1", elements=twin(True, **bad)), SafetyDecision.DENY)
        for line in ('ax_set #1 "x"', 'select #1 "x"', "focus #1"):
            with self.subTest(line=line):
                self.assertEqual(self.assess(line, elements=twin(True)), SafetyDecision.DENY)
        # Friendly context never lowers what the label asks for.
        delete = [button(label="Delete", ambiguous=True, same_label=SameLabel(1, 2, "safe, approved", True))]
        self.assertEqual(self.assess("ax_press #1", elements=delete), SafetyDecision.CONFIRM)

    def test_same_label_wire_is_strict(self):
        good = dict(position=1, count=2, context="Row", distinct=True)
        self.assertEqual(SameLabel.from_wire(good), SameLabel(1, 2, "Row", True))
        self.assertEqual(SameLabel.from_wire(dict(count=2, distinct=False)), SameLabel(None, 2, None, False))
        for change in (dict(position=3), dict(position=True), dict(count=1), dict(context="x" * 161),
                       dict(context=4), dict(distinct="true"), dict(distinct=None)):
            with self.subTest(change=change):
                self.assertIsNone(SameLabel.from_wire({**good, **change}))
        self.assertIsNone(SameLabel.from_wire("Row"))

    def test_release_only_forgets_the_same_line(self):
        guard = CommandStreamGuard()
        one, two = parse_command("ax_press #1"), parse_command("ax_press #2")
        self.assertTrue(guard.check(one, 1)[0] and guard.check(two, 1)[0])
        guard.release(one)
        self.assertTrue(guard.check(one, 1.1)[0])
        self.assertFalse(guard.check(two, 1.1)[0])

    def test_proof_without_review_matches_the_older_format(self):
        issuer = PermitIssuer(secret=b"k" * 32)
        permit = issuer.issue(session_id="s", cmd_id="c", target_app=APP, frame_seq=0)
        plain = parse_command("ax_press #1").to_wire("c")
        self.assertNotEqual(issuer.action_proof(plain, permit),
                            issuer.action_proof({**plain, "args": {"review": "required"}}, permit))


if __name__ == "__main__":
    unittest.main()
