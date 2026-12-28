"""Synthetic planning only. No desktop, network, provider or dispatch.

Run with --catalog to emit the deterministic JSON descriptor array for Swift parity.
"""
import json
from pathlib import Path
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.capability_registry import (
    CompositionContext, ExecutionMode, Fact, InvalidPlan, Risk,
    describe, discover, validate_parameters, validate_plan,
)
from canopy_brain.commands import parse_command
from canopy_brain.goal_check import APP_NAMES


def step(key, capability, *deps, **params):
    return dict(cmd_id=key, capability=capability, depends_on=list(deps), parameters=params)


OPEN = step("a", "open", target="TextEdit")
INSPECT = step("b", "inspect", "a", app="TextEdit")
FOCUS = step("c", "focus", "b", element_ref=1)
TYPE = step("d", "type", "c", text="Sample")
SCROLL = step("s", "scroll", "b", x=10, y=50, dx=0, dy=-4000)


class CapabilityTests(unittest.TestCase):
    def test_server_imports_in_fresh_interpreter(self):
        subprocess.run(
            [sys.executable, "-c", "import canopy_brain.server"],
            cwd=Path(__file__).resolve().parents[1] / "src",
            check=True,
            timeout=30,
        )

    def test_catalog_covers_existing_command_shapes(self):
        examples = [
            "open TextEdit", "inspect TextEdit", "focus #1", 'type "Sample"',
            'ax_set #1 "Sample"', 'move_window TextEdit "left half"',
            "maximize TextEdit", "minimize TextEdit", "scroll 10 50 0 -4000",
            "new_document", 'verify "Document"', "everyday new_note",
            'cross_drag 120 200 920 260 "Finder" "Preview" expect="chart.png"',
            'display_focus "secondary" "TextEdit"',
        ]
        kinds = []
        for line in examples:
            command = parse_command(line)
            params = command.args.copy()
            if command.element_ref is not None:
                params["element_ref"] = command.element_ref
            descriptor = validate_parameters(command.kind.value, params)
            kinds.append(descriptor.capability)
            wire = json.loads(json.dumps(descriptor.to_dict()))
            self.assertEqual(set(wire), {
                "capability", "parameters", "requires", "produces", "risk",
                "undo_supported", "verification", "recovery", "alternatives",
            })
            self.assertTrue(wire["verification"] and wire["recovery"] and wire["produces"])
            self.assertIs(type(wire["undo_supported"]), bool)
            for alternative in wire["alternatives"]:
                alt_desc = describe(alternative)
                self.assertNotEqual(alt_desc.capability, descriptor.capability)
        self.assertCountEqual(kinds, [d.capability for d in discover()])

    def test_typed_discovery_and_independent_alternatives(self):
        self.assertEqual(discover(available=set()), (describe("open"), describe("display_focus")))
        self.assertEqual(discover(available=set(), general_actions=False), (describe("open"),))
        self.assertEqual(discover(available={Fact.WINDOW}, risk=Risk.READ),
                         (describe("verify"),))
        self.assertEqual(discover(produces=Fact.EDITED, available={Fact.FOCUSED}),
                         ())
        self.assertEqual(discover(produces=Fact.EDITED, available={Fact.WINDOW, Fact.FOCUSED}),
                         (describe("type"), describe("ax_set")))
        self.assertEqual(describe("type").alternatives, ("ax_set",))
        with self.assertRaises(InvalidPlan):
            validate_parameters("ax_set", {"text": "Sample"})
        with self.assertRaises(TypeError):
            describe("type").parameters["approval"] = True
        with self.assertRaises(TypeError):
            describe("type").optional_parameters["approval"] = True
        with self.assertRaises(TypeError):
            describe("move_window").optional_parameters["approval"] = True
        describe("type").to_dict()["parameters"].clear()
        self.assertEqual(list(describe("type").parameters), ["text"])

    def test_recovery_contracts_are_conditional(self):
        self.assertEqual([d.capability for d in discover() if d.undo_supported],
                         ["move_window", "maximize"])
        self.assertEqual(describe("move_window").recovery, "undo_if_recorded")
        self.assertEqual(describe("maximize").recovery, "undo_if_recorded")
        self.assertFalse(describe("minimize").undo_supported)
        for edit in (*discover(risk=Risk.EDIT), *discover(risk=Risk.APPROVAL)):
            self.assertFalse(edit.undo_supported)
            self.assertEqual(edit.recovery, "stop_and_review")

    def test_compose_unseen_sequences_from_discovery(self):
        # Cross product of independently discovered edits and window operations.
        for window in [SCROLL, step("s", "maximize", "b", target="TextEdit")]:
            for edit in discover(produces=Fact.EDITED):
                steps = [OPEN, INSPECT, window, step("fresh", "inspect", "s", app="TextEdit")]
                if Fact.FOCUSED in edit.requires:
                    steps.extend([step("f", "focus", "fresh", element_ref=3),
                                  step("e", edit.capability.value, "f", text="Sample")])
                else:
                    steps.append(step("e", edit.capability.value, "fresh",
                                      element_ref=3, value="Sample"))
                steps.extend([step("again", "inspect", "e", app="TextEdit"),
                              step("v", "verify", "again", expect="Document")])
                self.assertEqual([d.capability for d in validate_plan(steps)],
                                 [s["capability"] for s in steps])

    def test_multiple_apps_and_transitive_dependencies(self):
        steps = [OPEN, step("c", "new_document", "a"), TYPE,
                 step("x", "open", "d", target="Finder"),
                 step("y", "inspect", "x", app="Finder"),
                 step("z", "verify", "y", "d", expect="Downloads")]
        self.assertEqual(validate_plan(steps)[-1].produces, (Fact.VERIFIED,))

    def test_cross_app_window_and_focus_scope(self):
        steps = [OPEN, step("b", "new_document", "a"), step("c", "type", "b", text="Sample"),
                 step("d", "open", "c", target="Finder")]
        inspect = step("e", "inspect", "d", app="Finder")
        maximize = step("f", "maximize", "e", target="Finder")
        self.assertEqual(validate_plan(steps + [inspect, maximize])[-1].produces,
                         (Fact.MAXIMIZED,))
        with self.assertRaisesRegex(InvalidPlan, "observed_window"):
            validate_plan(steps + [maximize | {"depends_on": ["d"]}])
        with self.assertRaisesRegex(InvalidPlan, "observed_window"):
            validate_plan(steps + [step("e", "type", "b", "d", text="Sample")])
        with self.assertRaisesRegex(InvalidPlan, "focused_field"):
            validate_plan(steps + [inspect, step("f", "type", "e", text="Sample")])

    def test_launcher_names_and_unsupported_variants(self):
        for name in APP_NAMES.values():
            validate_parameters("open", {"target": name})
        for target in ("Keynote", "Pages", "Terminal", "com.apple.TextEdit"):
            with self.assertRaises(InvalidPlan):
                validate_parameters("open", {"target": target})
        for line in ("inspect 0 0 10 10", "scroll 0 0 0 10 mod=shift"):
            command = parse_command(line)
            with self.assertRaises(InvalidPlan):
                validate_parameters(command.kind.value, command.args)

    def test_rejects_missing_mismatched_and_stale_inputs(self):
        for steps in [
            [INSPECT], [OPEN, INSPECT, TYPE | {"depends_on": ["b"]}],
            [OPEN, INSPECT, FOCUS | {"depends_on": ["a"]}],
            [OPEN, step("b", "inspect", "a", app="Notes")],
            [OPEN, step("b", "maximize", "a", target="Notes")],
            [step("a", "open", target="Finder"), step("b", "new_document", "a")],
            [OPEN, INSPECT, step("x", "open", "b", target="Finder"), FOCUS],
            [OPEN, INSPECT, SCROLL, FOCUS],
            [OPEN, INSPECT, step("v", "verify", "b", expect="Document"),
             FOCUS | {"depends_on": ["v"]}],
            [OPEN, INSPECT, SCROLL, step("x", "inspect", "a", app="TextEdit")],
            [OPEN, INSPECT, SCROLL, FOCUS | {"depends_on": ["s"]}],
            [OPEN, INSPECT, FOCUS, TYPE, TYPE | {"cmd_id": "e"}],
            [OPEN, INSPECT, step("x", "inspect", "b", app="TextEdit"), FOCUS],
            [OPEN, INSPECT, step("x", "document.insert_image", "b")],
        ]:
            with self.subTest(steps=steps), self.assertRaises(InvalidPlan):
                validate_plan(steps)

    def test_rejects_malformed_graph_and_authority_fields(self):
        for steps in [
            None, [], [None], [OPEN, OPEN], [OPEN | {"cmd_id": ""}],
            [OPEN | {"depends_on": ["b"]}, INSPECT],
            [OPEN, INSPECT | {"depends_on": ["a", "a"]}],
            [OPEN, INSPECT | {"depends_on": "a"}],
            [OPEN, INSPECT | {"depends_on": [[]]}],
            [OPEN | {"approved": True}], [OPEN | {"risk": "read_only"}],
            [OPEN | {"capability": []}], [OPEN | {"parameters": None}],
            [step(str(i), "open", target="Notes") for i in range(129)],
        ]:
            with self.subTest(steps=steps), self.assertRaises(InvalidPlan):
                validate_plan(steps)

    def test_edit_literals_preserve_multiline_and_joined_text(self):
        for text in ("milk\neggs", "a\rb", "a\tb", "क्\u200cष", "क्\u200dष", "👩‍💻"):
            with self.subTest(text=text):
                literal = text.replace("\n", r"\n")
                typed = parse_command(f'type "{literal}"')
                assigned = parse_command(f'ax_set #1 "{literal}"')
                self.assertEqual(typed.args["text"], text)
                self.assertEqual(assigned.args["value"], text)
                validate_plan([OPEN, INSPECT, FOCUS, step("d", "type", "c", **typed.args)])
                validate_plan([OPEN, INSPECT, step("d", "ax_set", "b",
                                                  element_ref=assigned.element_ref, **assigned.args)])
                with self.assertRaises(InvalidPlan):
                    validate_parameters("verify", {"expect": text})

    def test_edits_reject_other_controls_and_direction_overrides(self):
        for char in ("\0", "\x1b", "\x7f", "\x85", "\u202a", "\u202e", "\u2066", "\u2069"):
            text = f"a{char}b"
            with self.subTest(char=char):
                with self.assertRaises(InvalidPlan):
                    validate_parameters("type", {"text": text})
                with self.assertRaises(InvalidPlan):
                    validate_parameters("ax_set", {"element_ref": 1, "value": text})

    def test_unpaired_surrogates_raise_invalid_plan(self):
        for payload in (r'"a\ud800b"', r'"a\udfffb"'):
            text = json.loads(payload)
            with self.subTest(text=text), self.assertRaises(InvalidPlan):
                validate_parameters("type", {"text": text})

    def test_strict_parameter_shapes_and_native_bounds(self):
        for name, params in [
            ("focus", {"element_ref": True}), ("focus", {"element_ref": 0}),
            ("focus", {"element_ref": 1.0}), ("type", {"text": " "}),
            ("verify", {"expect": 1}),
            ("open", {"target": "https://example.invalid"}),
            ("open", {"target": "unknown"}), ("inspect", {}),
            ("new_document", {"approved": True}),
            ("ax_set", {"element_ref": 1, "text": "Sample"}),
            *[("scroll", SCROLL["parameters"] | change)
              for change in ({"dx": 1}, {"dy": 0}, {"dy": 4001}, {"x": False})],
        ]:
            with self.subTest(name=name, params=params), self.assertRaises(InvalidPlan):
                validate_parameters(name, params)


if __name__ == "__main__":
    if sys.argv[1:] == ["--catalog"]:
        catalog = sorted(discover(), key=lambda d: d.capability.value)
        print(json.dumps([d.to_dict() for d in catalog], sort_keys=True, indent=2))
    else:
        unittest.main()
