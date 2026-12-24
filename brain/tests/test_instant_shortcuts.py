"""Offline instant shortcuts. No planner, desktop, network, or microphone."""

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.commands import CommandKind, parse_command
from canopy_brain.instant import match_instant_command
from canopy_brain.instant_shortcuts import (
    FOLLOWUP_WINDOW_S,
    ScrollFollowupContext,
    ScrollFollowupMemory,
    VerifiedScrollReceipt,
)
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.safety import SafetyDecision, SafetyGate


def _context(now, **overrides):
    fields = {"session_id": "sess-a", "mode": "background", "target": "com.apple.TextEdit", "now_s": now}
    fields.update(overrides)
    return ScrollFollowupContext(**fields)


def _element(ref, role, label, *, value=None, x=0.0, enabled=True, ambiguous=False, secure=False):
    return AXElement(ref, role, label, (x, 0.0, 40.0, 20.0), enabled=enabled, secure=secure,
                     value_preview=value, ambiguous=ambiguous)


class ScrollFollowupTests(unittest.TestCase):
    def setUp(self):
        self.memory = ScrollFollowupMemory()
        self.scroll = parse_command("scroll 640 400 0 -420")
        self.memory.note(
            self.scroll, session_id="sess-a", mode="background", target="com.apple.TextEdit",
            status="verified", now_s=10,
        )

    def match(self, text, now=20, **overrides):
        return match_instant_command(
            text, followup=self.memory.receipt, followup_context=_context(now, **overrides),
        )

    def test_again_and_a_little_more_repeat_only_inside_the_window(self):
        for phrase, dy, intent in (
            ("again", -420, "scroll_again"),
            ("Again.", -420, "scroll_again"),
            ("फिर से", -420, "scroll_again"),
            ("dobara", -420, "scroll_again"),
            ("a little more", -210, "scroll_a_little_more"),
            ("थोड़ा और।", -210, "scroll_a_little_more"),
            ("thoda aur", -210, "scroll_a_little_more"),
            ("aur thoda", -210, "scroll_a_little_more"),
        ):
            with self.subTest(phrase=phrase):
                match = self.match(phrase)
                self.assertEqual(match.intent, intent)
                self.assertEqual(match.commands[0].args, {"x": 640, "y": 400, "dx": 0, "dy": dy})
        edge = self.match("phir se", now=10 + FOLLOWUP_WINDOW_S)
        self.assertEqual(edge.commands[0].args["dy"], -420)
        self.assertEqual(self.match("again", now=10 + FOLLOWUP_WINDOW_S + 0.001).intent,
                         "scroll_followup_unavailable")

    def test_window_is_the_same_session_mode_and_target(self):
        for overrides in (
            {"session_id": "sess-b"},
            {"mode": "drive"},
            {"target": "com.apple.Safari"},
            {"scope_id": "11111111-1111-1111-1111-111111111111"},
        ):
            with self.subTest(overrides=overrides):
                match = self.match("a little more", **overrides)
                self.assertEqual(match.intent, "scroll_followup_unavailable")
                self.assertEqual(match.commands[0].kind, CommandKind.DONE)
                self.assertNotEqual(match.commands[0].kind, CommandKind.SCROLL)

    def test_only_a_verified_eligible_scroll_arms_a_repeat(self):
        cases = (
            ("preview", "scroll 640 400 0 -420"),
            ("verified", "scroll 640 400 3 -420"),
            ("verified", "scroll 640 400 0 0"),
            ("verified", "scroll 10 10 0 4001"),
            ("stale", "scroll 10 10 0 -20"),
        )
        for status, line in cases:
            with self.subTest(line=line, status=status):
                memory = ScrollFollowupMemory()
                memory.note(self.scroll, session_id="sess-a", mode="background",
                            target="com.apple.TextEdit", status="verified", now_s=1)
                memory.note(parse_command(line), session_id="sess-a", mode="background",
                            target="com.apple.TextEdit", status=status, now_s=2)
                self.assertIsNone(memory.receipt)
        kept = ScrollFollowupMemory()
        kept.note(self.scroll, session_id="sess-a", mode="background", target="com.apple.TextEdit",
                  status="verified", now_s=1)
        kept.note(parse_command('open "TextEdit"'), session_id="sess-a", mode="background",
                  target="com.apple.TextEdit", status="verified", now_s=2)
        self.assertEqual(kept.receipt.dy, -420)
        scoped = ScrollFollowupMemory()
        scope = "22222222-2222-2222-2222-222222222222"
        scoped.note(self.scroll, session_id="sess-a", mode="background", target="com.apple.TextEdit",
                    status="verified", now_s=1, scope_id=scope)
        self.assertEqual(scoped.receipt.scope_id, scope)
        scoped.note(self.scroll, session_id="sess-a", mode="background", target="com.apple.TextEdit",
                    status="verified", now_s=2, scope_id="")
        self.assertIsNone(scoped.receipt)
        odd = parse_command("scroll 1 2 0 -1")
        memory = ScrollFollowupMemory()
        memory.note(odd, session_id="sess-a", mode="background", target="com.apple.TextEdit",
                    status="verified", now_s=5)
        match = match_instant_command(
            "a little more", followup=memory.receipt, followup_context=_context(6),
        )
        self.assertEqual(match.intent, "scroll_followup_unavailable")

    def test_followup_without_a_receipt_is_a_written_reply(self):
        for phrase, language, reply in (
            ("again", "en", "No recent scroll to repeat."),
            ("दोबारा", "hi", "दोहराने के लिए हाल का स्क्रॉल नहीं है।"),
        ):
            match = match_instant_command(phrase)
            self.assertEqual((match.language, match.commands[0].args["text"]), (language, reply))
            self.assertEqual(len(match.commands), 1)
        self.assertIsNone(match_instant_command("do it again"))
        self.assertIsNone(match_instant_command("a little more please"))
        typed = match_instant_command("type again")
        self.assertEqual(typed.commands[0].args["text"], "again")

    def test_followup_scroll_uses_the_existing_gate(self):
        gate = SafetyGate(drive_consent=True, target_app="com.apple.TextEdit")
        command = self.match("again").commands[0]
        for mode in (ExecutionMode.BACKGROUND, ExecutionMode.DRIVE):
            decision = gate.evaluate(command, mode=mode, active_app="com.apple.TextEdit")
            self.assertEqual(decision.decision, SafetyDecision.ALLOW)
        guide = gate.evaluate(command, mode=ExecutionMode.GUIDE, active_app="com.apple.TextEdit")
        self.assertEqual(guide.decision, SafetyDecision.DENY)


class SupportedShortcutTests(unittest.TestCase):
    def test_small_scrolls_and_view_chrome_are_exact(self):
        down = match_instant_command("scroll down a bit")
        self.assertEqual(down.commands[0].args["dy"], -210)
        up = match_instant_command("ऊपर थोड़ा स्क्रॉल करो")
        self.assertEqual(up.commands[0].args, {"x": 640, "y": 400, "dx": 0, "dy": 210})
        original = match_instant_command("scroll down")
        self.assertEqual(original.commands[0].args["dy"], -420)
        shown = match_instant_command("show tab bar")
        self.assertEqual(shown.commands[0].to_wire("c")["args"], {"target": "View", "value": "Show Tab Bar"})
        hidden = match_instant_command("Hide Bookmarks Sidebar.")
        self.assertEqual(hidden.commands[0].args["value"], "Hide Bookmarks Sidebar")
        self.assertIsNone(match_instant_command("show the sidebar"))
        self.assertIsNone(match_instant_command("hide sidebar please"))
        gate = SafetyGate(drive_consent=True, target_app="com.apple.Finder")
        for noun in ("toolbar", "sidebar", "status bar", "path bar", "tab bar", "ruler", "grid",
                     "invisibles", "line numbers", "preview", "bookmarks bar", "favorites bar",
                     "formatting bar", "bookmarks sidebar", "navigator"):
            match = match_instant_command("show " + noun)
            decision = gate.evaluate(match.commands[0], mode=ExecutionMode.BACKGROUND,
                                     active_app="com.apple.Finder")
            self.assertEqual(decision.decision, SafetyDecision.ALLOW, noun)

    def test_zoom_steps_only_a_unique_observed_popup(self):
        elements = {7: _element(7, "AXPopUpButton", "Zoom", value="100%")}
        match = match_instant_command("zoom in", elements=elements)
        self.assertEqual(match.commands[0].to_wire("c")["args"], {"value": "125%"})
        self.assertEqual(match.commands[0].element_ref, 7)
        for phrase in ("enlarge results", "make the results bigger", "नतीजे बड़े करो", "results bade karo"):
            self.assertEqual(match_instant_command(phrase, elements=elements).commands[0].args["value"], "125%")
            self.assertIsNone(match_instant_command(phrase, elements={}))
        hindi = match_instant_command("ज़ूम आउट", elements=elements)
        self.assertEqual(hindi.commands[0].args["value"], "75%")
        self.assertIsNone(match_instant_command("zoom in", elements={
            7: _element(7, "AXPopUpButton", "Zoom", value="200%"),
        }))
        self.assertIsNone(match_instant_command("zoom out", elements={
            7: _element(7, "AXPopUpButton", "Zoom", value="Fit"),
        }))
        self.assertIsNone(match_instant_command("zoom in", elements={
            7: _element(7, "AXPopUpButton", "Zoom", value="100%", ambiguous=True),
        }))
        self.assertIsNone(match_instant_command("zoom in on the photo", elements=elements))
        gate = SafetyGate(drive_consent=True, target_app="com.apple.Preview")
        decision = gate.evaluate(match.commands[0], mode=ExecutionMode.BACKGROUND, elements=elements,
                                 active_app="com.apple.Preview")
        self.assertEqual(decision.decision, SafetyDecision.ALLOW)

    def test_tabs_require_one_observed_selection_in_the_closed_set(self):
        elements = {
            1: _element(1, "AXTab", "General", value="1", x=0),
            2: _element(2, "AXTab", "Appearance", value="0", x=80),
            3: _element(3, "AXRadioButton", "View", value="0", x=160),
            4: _element(4, "AXTab", "Inbox", value="0", x=240),
        }
        match = match_instant_command("next tab", elements=elements)
        self.assertEqual((match.commands[0].kind, match.commands[0].element_ref), (CommandKind.AX_PRESS, 2))
        previous = match_instant_command("पिछला टैब", elements={
            1: _element(1, "AXTab", "General", value="false", x=0),
            2: _element(2, "AXTab", "Appearance", value="true", x=10),
        })
        self.assertEqual(previous.commands[0].element_ref, 1)
        self.assertIsNone(match_instant_command("previous tab", elements={
            1: _element(1, "AXTab", "General", value="1", x=0),
            2: _element(2, "AXTab", "Appearance", value="0", x=10),
        }))
        self.assertIsNone(match_instant_command("next tab"))
        self.assertIsNone(match_instant_command("next tab please", elements=elements))
        gate = SafetyGate(drive_consent=True, target_app="com.apple.TextEdit")
        decision = gate.evaluate(match.commands[0], mode=ExecutionMode.DRIVE, elements=elements,
                                 active_app="com.apple.TextEdit")
        self.assertEqual(decision.decision, SafetyDecision.ALLOW)

    def test_tab_adjacency_never_skips_a_hidden_or_ineligible_neighbor(self):
        for neighbor in (
            _element(2, "AXTab", "Privacy", x=80),
            _element(2, "AXTab", "Appearance", value="false", enabled=False, x=80),
            _element(2, "AXTab", "Appearance", value="false", ambiguous=True, x=80),
            _element(2, "AXTab", "Appearance", value="false", x=0),
            _element(2, "AXTab", "Appearance", value="unknown", x=80),
        ):
            for phrase, selected in (("next tab", 1), ("previous tab", 3)):
                tabs = {1: _element(1, "AXTab", "General", value=str(selected == 1), x=0),
                        2: neighbor,
                        3: _element(3, "AXTab", "Advanced", value=str(selected == 3), x=160)}
                self.assertIsNone(match_instant_command(phrase, elements=tabs))

    def test_unsupported_chords_and_urls_stay_unmatched(self):
        for phrase in (
            "press cmd+t", "press return", "press control+tab", "press cmd+=",
            "press cmd+-", "next tab", "previous tab", "zoom in", "zoom out",
            "open example.com", "open https://example.com", "open http://example.com",
            "open mailto:hello@example.com", "click", "double click", "right click",
            "open example.com/trending",
        ):
            with self.subTest(phrase=phrase):
                self.assertIsNone(match_instant_command(phrase), phrase)


if __name__ == "__main__":
    unittest.main()
