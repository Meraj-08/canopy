"""Protocol coverage for native controls. No desktop driver or provider calls."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import CommandKind, CommandParseError, SELECTION_KEYS, parse_command
from canopy_brain.instant import match_instant_command
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.providers import CANOPY_PLANNER_SYSTEM_PROMPT
from canopy_brain.recovery import SYSTEM
from canopy_brain.safety import SafetyDecision, SafetyGate
from canopy_brain.server import BrainSession


APP = "com.apple.TextEdit"
ELEMENTS = {
    1: AXElement(1, "AXSlider", "Icon Size", (1, 2, 3, 4)),
    2: AXElement(2, "AXPopUpButton", "Appearance", (1, 2, 3, 4)),
    3: AXElement(3, "AXButton", "Show Sidebar", (1, 2, 3, 4)),
    4: AXElement(4, "AXTextArea", "Document", (1, 2, 3, 4), focused=True),
}


class PresentationGrammarTests(unittest.TestCase):
    def test_control_wire_format(self):
        for line, kind, ref, args in [
            ('menu View "Hide Toolbar"', "menu", None, {"target": "View", "value": "Hide Toolbar"}),
            ('select #2 "Light"', "select", 2, {"value": "Light"}),
            ('drag #1 75%', "drag", 1, {"value": "75"}),
            ('drag #1 0', "drag", 1, {"value": "0"}),
            ('drag #1 100', "drag", 1, {"value": "100"}),
        ]:
            with self.subTest(line=line):
                match = match_instant_command(line)
                self.assertEqual(len(match.commands), 1)
                wire = match.commands[0].to_wire("c")
                self.assertEqual((wire["kind"], wire.get("element"), wire["args"]), (kind, ref, args))

    def test_reject_invalid_control_syntax(self):
        for line in ['drag #1 000', 'drag #1 110', 'drag #1 -1', 'drag #1 50%%', 'drag #1 NaN',
                     'menu View', 'menu View "Show Grid" extra', 'menu "" ""', 'select Label Dark',
                     'select #2 ""', 'press cmd++a', 'press "cmd+a cmd+w"', 'scroll 0 0 inf 100']:
            with self.subTest(line=line), self.assertRaises(CommandParseError):
                parse_command(line)

    def test_shortcuts_and_literal_isolation(self):
        for keys in SELECTION_KEYS:
            match = match_instant_command("press " + keys.upper())
            self.assertEqual(match.commands[0].args["keys"], keys)
        for phrase in ["सब चुनो", "select all", "cmd+a दबाओ"]:
            self.assertEqual(match_instant_command(phrase).commands[0].args["keys"], "cmd+a")
        for line in ["press cmd+w", "press return", "press cmd+a then open Notes",
                     "menu View 'Hide Toolbar'\nopen Calculator", "drag 10 20 30 40"]:
            self.assertIsNone(match_instant_command(line))
        self.assertEqual(match_instant_command("type press cmd+a").commands[0].args["text"], "press cmd+a")

    def test_repeated_selection_is_one_signed_chord(self):
        for phrase, expected in [
            ("press option+shift+right x3", "option+shift+right x3"),
            ("press shift+ALT+left X20", "shift+alt+left x20"),
            ("press down x2", "down x2"),
            ("option+up x2 दबाओ", "option+up x2"),
            ("select the previous word", "option+shift+left"),
            ("select next 3 paragraphs", "option+shift+down x3"),
            ("पिछले 2 अक्षर चुनो", "shift+left x2"),
            ("अगले 4 शब्द चुनें", "option+shift+right x4"),
            ("पिछला अनुच्छेद चुनो", "option+shift+up"),
        ]:
            with self.subTest(phrase=phrase):
                match = match_instant_command(phrase)
                self.assertEqual(len(match.commands), 1)
                self.assertEqual(match.commands[0].kind, CommandKind.PRESS)
                self.assertEqual(match.commands[0].to_wire("c")["args"], {"keys": expected})

    def test_repeats_cannot_escape_selection_grammar(self):
        for invalid in ["right x0", "up x1", "up x01", "down x21", "cmd+a x2",
                        "cmd+right x2", "return x2", "cmd+v x2", "left x2 x3",
                        "shift+shift+right x2", "option+cmd+left x5", "option+left x2;"]:
            with self.subTest(invalid=invalid):
                with self.assertRaises(CommandParseError):
                    parse_command("press " + invalid)
                self.assertIsNone(match_instant_command("press " + invalid))
        self.assertIsNone(match_instant_command("select previous 500 words"))
        self.assertIsNone(match_instant_command("press shift+left x2\nopen Safari"))

    def test_display_and_frame_placement(self):
        for position in ["left on display 2", "top right on display 1", "frame -1250 45 950 620"]:
            first = match_instant_command("move TextEdit to " + position).commands[0]
            self.assertEqual(first.kind, CommandKind.MOVE_WINDOW)
            self.assertEqual(first.args, {"app": "TextEdit", "position": position})
        for position in ["left on display 0", "right on display -2", "frame 0 0 40 100",
                         "frame 0 0 800 0", "frame 10.1 0 800 700", "frame 0 0 800 700 extra"]:
            self.assertIsNone(match_instant_command("move TextEdit to " + position))


class PresentationScopeTests(unittest.TestCase):
    def setUp(self):
        self.gate = SafetyGate(target_app=APP, drive_consent=True)

    def evaluate(self, line, app=APP, mode=ExecutionMode.BACKGROUND, elements=None):
        return self.gate.evaluate(parse_command(line), mode=mode,
                                  elements=ELEMENTS if elements is None else elements, active_app=app).decision

    def test_planners_only_advertise_slider_drag(self):
        for prompt in (CANOPY_PLANNER_SYSTEM_PROMPT, SYSTEM):
            self.assertIn("drag #N", prompt)
            self.assertNotIn("drag X1", prompt)
            self.assertIn("slider", prompt.lower())

    def test_coordinate_drag_never_reaches_live_input(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for line in ("drag 0 0 100 100", "drag -1920 20 200 30", "drag 1 2 999999 999999"):
                self.assertEqual(self.evaluate(line, mode=mode), SafetyDecision.DENY)
            for extra in ({"display": 2}, {"x1": 1, "y1": 2, "x2": 3, "y2": 4},
                          {"button": "left"}, {"value": 50}):
                cmd = parse_command("drag #1 50")
                cmd.args.update(extra)
                result = self.gate.evaluate(cmd, mode=mode, elements=ELEMENTS, active_app=APP)
                self.assertEqual(result.decision, SafetyDecision.DENY)
        for line in ("drag NaN 0 1 2", "drag 0 0 1 inf", "drag 1 2 3 4 on display 2"):
            with self.assertRaises(CommandParseError):
                parse_command(line)

    def test_requires_current_unique_presentation_slider(self):
        frame = (1, 2, 3, 4)
        for elements in ({}, {1: ELEMENTS[3]}, {1: AXElement(1, "AXSlider", "Volume", frame)},
                         {1: AXElement(1, "AXSlider", "Zoom", frame, enabled=False)},
                         {1: AXElement(1, "AXSlider", "Zoom", frame, secure=True)},
                         {1: ELEMENTS[1], 2: AXElement(2, "AXSlider", "Icon Size", frame)}):
            self.assertEqual(self.evaluate("drag #1 50", elements=elements), SafetyDecision.DENY)

    def test_authorized_controls(self):
        for command in ['menu View "Show Grid"', "press cmd+a", "select #2 Light", "drag #1 50",
                        "move_window TextEdit left", "ax_press #3"]:
            self.assertEqual(self.evaluate(command), SafetyDecision.ALLOW, command)

    def test_only_single_safe_selection_sequences_can_reach_the_driver(self):
        for keys in ["option+left x2", "shift+alt+down x20", "command+shift+left", "up"]:
            self.assertEqual(self.evaluate("press " + keys), SafetyDecision.ALLOW)
        for args in [{"keys": "option+left x21"}, {"keys": "right x2", "count": 2},
                     {"keys": "cmd+ v"}, {"keys": "shift+right x2\npress return"}]:
            cmd = parse_command("press right")
            cmd.args = args
            result = self.gate.evaluate(cmd, mode=ExecutionMode.DRIVE, elements=ELEMENTS, active_app=APP)
            self.assertEqual(result.decision, SafetyDecision.DENY)

    def test_cross_app_references_and_mutations_are_blocked(self):
        for mode in [ExecutionMode.DRIVE, ExecutionMode.BACKGROUND]:
            for command in ["click #3", "focus #4", "type example", "ax_set #4 x", "ax_press #3",
                            "drag #1 50", "select #2 Dark", 'menu View "Show Toolbar"',
                            "press cmd+a", "scroll 10 20 30 40", "move_window TextEdit right"]:
                with self.subTest(command=command, mode=mode):
                    self.assertEqual(self.evaluate(command, "com.apple.Safari", mode), SafetyDecision.DENY)
            for command in ["open Safari", "minimize Safari", "move_window Safari left"]:
                self.assertEqual(self.evaluate(command, mode=mode), SafetyDecision.DENY)
        self.assertEqual(self.evaluate("open TextEdit"), SafetyDecision.DENY)

    def test_exclusions_and_focused_secrets(self):
        self.gate = SafetyGate(drive_consent=True)
        for app in ["com.apple.keychainaccess", "com.1password.1password", "com.apple.Passwords"]:
            self.assertEqual(self.evaluate('menu View "Show Toolbar"', app), SafetyDecision.DENY)
            self.assertEqual(self.evaluate("open TextEdit", app, ExecutionMode.DRIVE), SafetyDecision.DENY)
        secure = {1: AXElement(1, "AXTextField", "Protected", (1, 2, 3, 4), secure=True, focused=True)}
        for cmd in ["type text", "press cmd+a", "ax_set #1 text", "click #1"]:
            self.assertEqual(self.evaluate(cmd, elements=secure), SafetyDecision.DENY)

    def test_missing_and_mismatched_control_types(self):
        for command in ["select #1 Light", "drag #2 60", "drag 10 20 30 40", "click 30 40",
                        "select #42 Dark", "ax_press #17", 'menu File "Show Toolbar"', "menu View Delete"]:
            self.assertEqual(self.evaluate(command), SafetyDecision.DENY, command)
        self.assertEqual(self.evaluate("press cmd+a", app=None), SafetyDecision.DENY)

    def test_disabling_prompts_does_not_authorize_unsafe_shortcuts(self):
        self.gate = SafetyGate(drive_consent=True, confirmations_enabled=False)
        danger = {1: AXElement(1, "AXButton", "Send", (0, 0, 10, 10))}
        for line in ["press cmd+q", "press return", "press cmd+v", "ax_press #1"]:
            self.assertEqual(self.evaluate(line, elements=danger), SafetyDecision.DENY)


class PresentationDispatchTests(unittest.IsolatedAsyncioTestCase):
    async def test_no_dispatch_for_wrong_scope(self):
        session = BrainSession(mode=ExecutionMode.BACKGROUND, target_app=APP)
        session.active_app = "com.apple.Safari"
        session.update_elements(list(ELEMENTS.values()))
        for line in ["drag #1 50", "select #2 Light", 'menu View "Show Toolbar"', "press cmd+a"]:
            task = (await session.run_task(line))["task"]
            self.assertEqual(task["status"], "denied")
            self.assertEqual(task["commands_dispatched"], 0)
