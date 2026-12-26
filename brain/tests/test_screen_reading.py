"""Rows and visible text from the Mac: what is kept, ranked, sent and refused."""
import json
import unittest
from dataclasses import replace

from test_general_act import GeneralActFixture, button, verified

from canopy_brain import screen_reading
from canopy_brain.ax_delta import AXDeltaEncoder
from canopy_brain.commands import parse_command
from canopy_brain.protocol import ExecutionMode, SameLabel
from canopy_brain.recovery import challenge_visible, describe, describe_with_delta, private_window
from canopy_brain.safety import SafetyDecision, SafetyGate
from canopy_brain.sharing import SharingChoices, prompt_for


def row(ref, label, **extra):
    return button(ref, label, "AXRow", **extra)


class ScreenReadingTests(GeneralActFixture):
    def look(self, elements, lines=(), status="complete", more_rows=0):
        self.s.update_elements(elements)
        self.s.scan_status = "complete"
        screen_reading.receive(self.s, {"status": status, "lines": list(lines), "more_rows": more_rows})

    def prompt(self, goal):
        self.s.local_only = True
        return json.loads(describe(self.s, [], goal))

    def test_the_named_row_is_sent_from_a_long_list(self):
        self.look([button(1, "Open"), *(row(i + 2, f"Invoice {i}") for i in range(900))], more_rows=4100)
        prompt = self.prompt("Select the row Invoice 787")
        names = [r["label"] for r in prompt["rows"]]
        self.assertIn("Invoice 787", names)
        self.assertLessEqual(len(names), screen_reading.PROMPT_ROWS)
        self.assertEqual(names, sorted(names, key=lambda n: int(n.split()[1])))
        # What is missing is counted, so it cannot be mistaken for "not there".
        self.assertEqual(prompt["rows_left_out"], 900 - len(names))
        self.assertEqual(prompt["rows_not_read"], 4100)
        self.assertLess(len(json.dumps(prompt)), 8000)

    def test_a_late_control_is_sent_and_small_windows_are_untouched(self):
        self.look([button(i, f"Tool {i}") for i in range(1, 400)] + [button(400, "Export report")])
        prompt = self.prompt("Press Export report")
        self.assertIn("Export report", [c["label"] for c in prompt["controls"]])
        self.assertEqual(len(prompt["controls"]) + prompt["controls_left_out"], 400)
        self.look([button(i, f"Tool {i}") for i in range(1, 30)])
        prompt = self.prompt("Press Export report")
        self.assertEqual(len(prompt["controls"]), 29)
        self.assertNotIn("controls_left_out", prompt)

    def test_hindi_words_match_whole(self):
        self.look([row(i, f"फ़ाइल {i}") for i in range(1, 200)] + [row(200, "बिजली का बिल")])
        self.assertIn("बिजली का बिल", [r["label"] for r in self.prompt("बिजली का बिल चुनो")["rows"]])

    def test_text_is_ranked_in_reading_order_and_bounded(self):
        lines = [f"Paragraph {i} about nothing in particular" for i in range(300)] + ["Total due 41.50 euros"]
        self.look([button()], lines)
        text = self.prompt("What is the total due?")["visible_text"]
        self.assertEqual(text["lines"][0], lines[0])
        self.assertEqual(text["lines"][-1], lines[-1])
        self.assertEqual(text["lines_left_out"], 301 - len(text["lines"]))
        self.assertLessEqual(len("".join(text["lines"]).encode()), screen_reading.TEXT_BYTES)

    def test_rows_and_text_reach_only_a_company_the_user_chose(self):
        self.look([button(1, "Open"), row(2, "Salary letter", detail="From Asha", selected=True)], ["Dear Asha"])
        self.s.screen_authorized = self.s.window_shared = True
        for choices in ({}, {"openai": {"text": False}}, {"openai": {"text": True}}):
            self.s.sharing = SharingChoices.from_wire(choices)
            prompt = describe(self.s, [], "Open the letter")
            basic, shared = prompt_for(prompt, False), prompt_for(prompt, True)
            for secret in ("Salary", "Asha"):
                self.assertNotIn(secret, basic)
                self.assertIn(secret, shared)
            self.assertEqual(json.loads(basic)["visible_text"], {"status": "not_shared"})
            self.assertNotIn("rows", json.loads(basic))
            self.assertEqual(self.s.allowed_to_receive("openai")[0], choices.get("openai", {}).get("text", False))
            self.assertFalse(self.s.allowed_to_receive("anthropic")[0])

    def test_a_code_in_the_content_hides_rows_and_text_but_not_the_controls(self):
        for rows, lines in (([row(2, "Your code is 482913")], []), ([row(2, "Mail", detail="PIN 4821")], []),
                            ([row(2, "Mail")], ["Your code is", "482913"]), ([], ["password: example"])):
            self.look([button(1, "Open"), *rows], lines, more_rows=7)
            self.assertEqual(self.s.screen_text.status, "withheld")
            self.assertEqual([e.ref for e in self.s.elements.values()], [1])
            self.assertFalse(private_window(self.s))
            sent = self.prompt("Read it")
            self.assertEqual((sent["visible_text"], sent["rows_not_read"]), ({"status": "withheld"}, 7))
        # The window's own controls still decide for the whole window.
        self.look([button(1, "PIN 4821"), row(2, "Mail")], ["Hello"])
        self.assertIsNone(describe(self.s, [], "Read it"))

    def test_a_held_or_protected_window_keeps_no_rows_or_text(self):
        for block in (lambda: self.s.hold_capture("capture_held"), lambda: self.s.revoke_capture_scope(),
                      lambda: self.s.elements.update({3: button(3, "Password", secure=True)})):
            self.s.capture_held = self.s.scope_revoked = False
            self.s.update_elements([button(1, "Open"), row(2, "Mail", detail="From Asha")])
            block()
            screen_reading.receive(self.s, {"status": "complete", "lines": ["Dear Asha"], "more_rows": 0})
            self.assertEqual(self.s.screen_text, screen_reading.ScreenText("withheld", (), 0))
            self.assertNotIn(2, self.s.elements)
        # A hold that starts later drops the text too.
        self.look([button(1, "Open")], ["Dear Asha"])
        self.s.hold_capture()
        self.assertIsNone(self.s.screen_text)

    def test_dense_window_text_replaces_the_lines_and_keeps_the_rows(self):
        self.look([button(1, "Open"), row(2, "Mail")], ["Dear Asha"])
        self.s.screen_authorized = self.s.window_shared = True
        self.s.sharing = SharingChoices.from_wire({"openai": {"text": True}})
        self.s.window_text = "[Body]\nDear Asha"
        prompt = describe(self.s, [], "Read it")
        basic, shared = json.loads(str(prompt)), json.loads(prompt.shared)
        self.assertEqual(json.dumps(shared).count("Dear Asha"), 1)
        self.assertNotIn("visible_text", shared)
        self.assertEqual([r["label"] for r in shared["rows"]], ["Mail"])
        self.assertNotIn("untrusted_window_text", basic)
        self.assertNotIn("Asha", json.dumps(basic))

    def test_the_delta_prompt_follows_the_same_choice(self):
        self.look([button(1, "Open"), row(2, "Salary letter")], ["Dear Asha"])
        self.s.screen_authorized = self.s.window_shared = True
        self.s.sharing = SharingChoices.from_wire({"openai": {"text": True}})
        prompt = describe_with_delta(self.s, AXDeltaEncoder(), AXDeltaEncoder(), [], "Read it")
        for private in ("Salary letter", "Dear Asha"):
            self.assertNotIn(private, str(prompt))
            self.assertIn(private, prompt.shared)

    def test_damaged_or_missing_reading_is_never_complete(self):
        for raw in (None, [], {"status": "done"}):
            self.assertIsNone(screen_reading.ScreenText.from_wire(raw))
        for raw in ({"lines": "x"}, {"lines": [1]}, {"more_rows": -1}, {"more_rows": True}, {"lines": ["x" * 2000]}):
            self.assertEqual(screen_reading.ScreenText.from_wire({"status": "complete", **raw}).status, "partial")
        self.look([button()], ["Hello"])
        self.s.update_elements([button()])
        self.assertIsNone(self.s.screen_text)

    def test_a_row_is_content_and_not_a_human_check(self):
        self.assertFalse(challenge_visible({1: row(1, "Verify you are human")}))
        self.assertTrue(challenge_visible({1: button(1, "Verify you are human")}))

    def test_selecting_a_row_needs_its_exact_name_and_a_general_mac(self):
        twin = SameLabel(1, 2, "March", False)
        elements = {1: row(1, "Delete old photos"), 2: row(2, "Notes", ambiguous=True, same_label=twin),
                    3: row(3, "Notes", ambiguous=True)}

        def verdict(line, general=True, mode=ExecutionMode.DRIVE):
            gate = SafetyGate(drive_consent=True, general=general)
            return gate.evaluate(parse_command(line), mode=mode, elements=elements,
                                 active_app="com.apple.finder").decision

        self.assertEqual(verdict('select #1 "Delete old photos"'), SafetyDecision.ALLOW)
        self.assertEqual(verdict('select #1 "Delete"'), SafetyDecision.DENY)
        self.assertEqual(verdict('select #1 "Delete old photos"', general=False), SafetyDecision.DENY)
        self.assertEqual(verdict('select #2 "Notes"'), SafetyDecision.CONFIRM)
        self.assertEqual(verdict('select #3 "Notes"'), SafetyDecision.DENY)
        # Pressing something with that name still asks.
        self.assertEqual(verdict("ax_press #1"), SafetyDecision.CONFIRM)

    async def test_blank_or_unexplained_rows_are_never_sent_to_the_mac(self):
        self.s.local_only = True
        for rows, command in (([row(1, "")], 'select #1 ""'), ([row(1, "")], 'select #1 "Notes"'),
                              ([row(1, "Notes", ambiguous=True), row(2, "Notes", ambiguous=True)], 'select #1 "Notes"')):
            with self.subTest(command=command):
                self.commands.clear()
                self.look(rows)
                await self.run_goal([command] * 3, [], "Select Notes")
                self.assertFalse(self.commands)

    async def test_a_row_is_selected_through_the_normal_loop(self):
        self.s.local_only = True
        self.look([row(1, "Alpha"), row(2, "Beta")])
        after = [row(1, "Alpha"), row(2, "Beta", selected=True)]
        task = await self.run_goal(['select #2 "Beta"', 'say "Selected"'],
                                   [(verified("Selected the row Beta"), after)], "Select Beta in the list")
        self.assertEqual([(c["kind"], c["element"]) for c in self.commands], [("select", 2)])
        self.assertTrue(self.prompts[1]["rows"][1]["selected"], task)

    async def test_a_row_that_was_not_sent_cannot_be_named(self):
        self.look([row(i, f"Item {i}") for i in range(1, 500)])
        task = await self.run_goal(['select #400 "Item 400"'] * 3, [], "Select Item 7")
        self.assertFalse(self.commands)
        self.assertEqual(task["status"], "stale")

    def test_wire_limit_matches_the_mac(self):
        from canopy_brain.server import CanopyBrainServer
        wire = [dict(ref=i + 1, role="AXRow", label="x") for i in range(screen_reading.MAX_ELEMENTS + 1)]
        self.assertTrue(CanopyBrainServer._valid_voice_controls(wire[:-1]))
        self.assertFalse(CanopyBrainServer._valid_voice_controls(wire))


if __name__ == "__main__":
    unittest.main()
