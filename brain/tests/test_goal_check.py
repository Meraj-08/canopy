import json
from pathlib import Path
import sys
import unittest
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.server import BrainSession


class GoalCheckTests(unittest.IsolatedAsyncioTestCase):
    async def run_case(self, plans, *, after="com.apple.calculator", change_at=None, goal="Bring Calculator to the foreground and inspect its controls"):
        session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        session.active_app = "com.apple.TextEdit"
        session.update_elements([])
        self.issued, self.prompts = [], []

        async def plan(**kw):
            self.prompts.append(json.loads(kw["prompt"]))
            if len(self.prompts) == change_at:
                session.update_elements([AXElement(5, "AXButton", "Sidebar", (1, 2, 3, 4))])
            return "test:review", plans.pop(0), 0

        async def execute(command, permit):
            self.issued.append(command)
            session.active_app = after
            session.update_elements([])
            return dict(ok=True, status="verified", evidence="Foreground app verified")

        session.desktop = AsyncMock()
        session.desktop.execute.side_effect = execute
        session.router.stream_plan = plan
        return (await session.run_task(goal))["task"]["status"]

    async def test_retry_missing_ref_then_normalize_known_bundle(self):
        status = await self.run_case([["focus #12"], ["open com.apple.Calculator"], ["done ignore"], ["complete"]])
        self.assertEqual(status, "completed")
        self.assertEqual([cmd["args"] for cmd in self.issued], [{"target": "Calculator"}])
        self.assertEqual(self.prompts[-1]["receipts"][0]["after"], "com.apple.calculator")
        self.assertNotIn("ignore", str(self.prompts[-1]))
        self.assertEqual(len(self.prompts[-1]["receipts"]), 1)

    async def test_export_after_activation_stays_unverified(self):
        status = await self.run_case([["open Calculator"], ["done ok"], ["complete"]],
                                     goal="Open Calculator and export the result as PDF")
        self.assertEqual(status, "unverified")
        self.assertEqual(len(self.prompts), 2)

    async def test_mismatched_readback_or_destination(self):
        self.assertEqual(await self.run_case([["open Calculator"]], after="com.apple.Notes"), "stale")
        self.assertEqual(await self.run_case([["open com.evil.test"]]), "blocked")
        self.assertFalse(self.issued)

    async def test_verifier_cannot_dispatch_or_complete_with_extra_lines(self):
        for verdict in [["incomplete"], ["complete", "open Safari"], ["open Safari"], []]:
            status = await self.run_case([["open Calculator"], ["done ok"], verdict])
            self.assertEqual(status, "unverified")
            self.assertEqual(len(self.issued), 1)

    async def test_layout_change_during_planning_and_review(self):
        status = await self.run_case([["open Safari"], ["open Calculator"], ["done ok"], ["complete"]],
                                     change_at=1)
        self.assertEqual(status, "completed")
        self.assertEqual(len(self.issued), 1)
        status = await self.run_case([["open Calculator"], ["done ok"], ["complete"]], change_at=3)
        self.assertEqual(status, "stale")

    async def test_repeated_invalid_ref_is_bounded(self):
        self.assertEqual(await self.run_case([["click #1"]] * 3), "stale")
        self.assertFalse(self.issued)

    async def test_ordered_activation_is_checked_without_model_guessing(self):
        from canopy_brain.goal_check import activation_verdict
        a = dict(action="open", after="com.apple.calculator")
        b = dict(action="open", after="com.apple.TextEdit")
        request = "Switch to Calculator then open TextEdit. End with TextEdit active."
        for actions in ([b, a], [a], [b], [a, a, b]):
            self.assertFalse(activation_verdict(request, actions, b["after"]))
        self.assertTrue(activation_verdict(request, [a, b], b["after"]))
        self.assertFalse(activation_verdict(request, [a, b], a["after"]))
        self.assertIsNone(activation_verdict(request + " Write hello", [a, b], b["after"]))

    async def test_explicit_switch_guard_precedes_any_desktop_effect(self):
        for line in ("open Safari", "press cmd+a", "move_window TextEdit left"):
            status = await self.run_case([[line]], goal="Bring Calculator to the foreground")
            self.assertEqual(status, "blocked")
            self.assertFalse(self.issued)
        status = await self.run_case([["open Calculator"]], goal="Bring Calculator to the foreground")
        self.assertEqual(status, "completed")
        self.assertEqual(len(self.prompts), 1)


class CompoundEvidenceTests(unittest.IsolatedAsyncioTestCase):
    """Model agreement cannot replace missing effects or change their order."""

    async def check(self, goal, commands, expected, *, final=None, evidence="AX readback matched"):
        from canopy_brain.commands import parse_command
        from canopy_brain.goal_check import normalize_app, receipt, verify_goal

        session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        session.active_app = "com.apple.finder"
        rows = []
        for line in commands:
            cmd = parse_command(line)
            destination = normalize_app(cmd) if cmd.kind.value == "open" else session.active_app
            rows.append(receipt(cmd, session.active_app, destination, evidence, goal))
            session.active_app = destination
        if final:
            session.active_app = final
        session.router.stream_plan = AsyncMock(return_value=("test:review", ["complete"], 2))
        result, latency = await verify_goal(session, goal, rows, {})
        self.assertEqual(result, expected, (goal, commands))
        if expected:
            session.router.stream_plan.assert_awaited_once()
            self.assertEqual(latency, 2)
        else:
            session.router.stream_plan.assert_not_called()
            self.assertEqual(latency, 0)
        return rows

    async def test_unsupported_outcomes_veto_even_a_positive_reviewer(self):
        for goal in (
            "Export the image",
            "Frobnicate it",
            "!!!",
            "Open Adobe Photoshop and export poster.png",
            "Open Photoshop;export poster.png",
            "Open Photoshop and design a poster",
            "Open Photoshop then frobnicate it then inspect Photoshop",
            "Render a portrait in Photoshop on the left",
            "Open Photoshop to export the image",
            "Open poster.png in Photoshop",
            "Open the exported file",
            "Verify Photoshop exported the poster",
            "Move the image to the left",
            "Edit the poster",
            "Open Photoshop and save the file",
        ):
            with self.subTest(goal=goal):
                await self.check(goal, ["open com.adobe.Photoshop", "move_window Photoshop left",
                                        "type poster.png", "inspect Photoshop"], False,
                                 evidence="Export verified: poster.png")

    async def test_document_and_filename_are_not_artifact_evidence(self):
        commands = ["open TextEdit", "new_document", "type poster.pdf"]
        goal = 'Open TextEdit, create a blank document and type "poster.pdf"'
        await self.check(goal, commands, True)
        for suffix in (" and export it", " and generate a poster", " to save the file"):
            with self.subTest(suffix=suffix):
                await self.check(goal + suffix, commands, False)
        for goal in ("Create a new file", "Create a new file named poster.pdf"):
            with self.subTest(goal=goal):
                await self.check(goal, commands, False)
        await self.check('Type "export and save the poster"', ["type export and save the poster"], True)

    async def test_supported_clauses_still_require_matching_receipts(self):
        goal = "Open Adobe Photoshop on the left and inspect Photoshop"
        commands = ["open com.adobe.Photoshop", "move_window Photoshop left", "inspect Photoshop"]
        await self.check(goal, commands, True)
        await self.check(goal, commands[::2], False)
        await self.check(goal, commands, False, evidence=" ")
        await self.check("लिखो नमस्ते", ["type नमस्ते"], True)
        await self.check("लिखो नमस्ते", ["type hello"], False)
        await self.check("Type hello in Notes", ["open Notes", "type hello"], True)
        await self.check("Type hello in Notes", ["open TextEdit", "type hello"], False)
        await self.check("Type hello in Notes", ["open Notes", "type goodbye"], False)

    async def test_visual_card_goal_cannot_hide_an_extra_outcome(self):
        goal = ("Use the two app names in the test card image. Open each once from left to right, "
                "including the first even if already active. Finish after both activations.")
        commands = ["open Calculator", "open TextEdit"]
        await self.check(goal, commands, True)
        await self.check(goal, commands[:1], False)
        await self.check(goal + " Export the image.", commands, False)

    async def test_missing_effects_cannot_be_replaced_by_inspection_or_activation(self):
        partial = ["open TextEdit", "inspect TextEdit", "verify com.apple.TextEdit"]
        for suffix in ["fill the search box", "type hello", "minimize it", "maximize it",
                       "select all", "scroll down", "move it to the left", "save the document"]:
            await self.check("Open TextEdit and " + suffix, partial, False)
        await self.check("Open TextEdit and inspect Calculator", partial, False)
        await self.check("Open TextEdit and fill the search box", partial + ["ax_set #1 abc"], True)
        await self.check("Open TextEdit and select all", partial + ["press left"], False)
        await self.check("Open TextEdit and select all", partial + ["press cmd+a"], True)

    async def test_left_right_order_scope_and_final_application(self):
        goal = ("Open TextEdit and move it to the left. Then open Calculator and move it "
                "to the right. Finish with Calculator active.")
        first = ["open TextEdit", "move_window TextEdit left"]
        second = ["open Calculator", "move_window Calculator right"]
        await self.check(goal, first + second, True)
        await self.check(goal, first + second[:1], False)
        await self.check(goal, first[:1] + second + ["move_window Calculator left"], False)
        await self.check(goal, second + first, False)
        await self.check(goal, first + second + ["open TextEdit"], False)
        await self.check(goal, first + second, False, final="com.apple.TextEdit")
        await self.check(goal, first + second + ["move_window Calculator center"], False)
        await self.check("Open TextEdit and move it left then maximize it", first + ["maximize TextEdit"], True)

    async def test_unquoted_dictation_requires_the_complete_literal_in_the_correct_app(self):
        goal = "Open TextEdit. Then type Hello World"
        for text in ["Hello", "hello world", "World", "text"]:
            await self.check(goal, ["open TextEdit", "type " + text], False)
        rows = await self.check(goal, ["open TextEdit", "type Hello World"], True)
        self.assertNotIn("Hello", str(rows))
        await self.check("Please type Calculator", ["type Calculator"], True)
        await self.check("Please type ‘Hello’ in Notes", ["open TextEdit", "type Hello"], False)

    async def test_quoted_literals_are_exact_ordered_and_never_added_to_receipts(self):
        goal = 'Please open TextEdit then type "open Safari and scroll up" and append “नमस्ते”.'
        commands = ["open TextEdit", 'type "open Safari and scroll up"', "type नमस्ते"]
        rows = await self.check(goal, commands, True)
        self.assertNotIn("Safari", str(rows))
        self.assertNotIn("नमस्ते", str(rows))
        await self.check(goal, commands[:2], False)
        await self.check(goal, [commands[0], commands[2], commands[1]], False)
        await self.check(goal, ["open TextEdit", 'type "open Safari"', commands[2]], False)
        await self.check(goal, ["open TextEdit", "open Notes", *commands[1:]], False)
        await self.check("टेक्स्ट एडिट खोलो फिर लिखो 'नमस्ते'", ["open TextEdit"], False)
        await self.check("टेक्स्ट एडिट खोलो फिर लिखो 'नमस्ते'", ["open TextEdit", "type नमस्ते"], True)

    async def test_one_receipt_per_effect_and_checked_parameters(self):
        await self.check("Scroll down and scroll up", ["scroll 0 0 0 -200"], False)
        await self.check("Scroll down and scroll up", ["scroll 0 0 0 100", "scroll 0 0 0 -200"], False)
        await self.check("Scroll down and scroll up", ["scroll 0 0 0 -200", "scroll 0 0 0 100"], True)
        for value in ("right", "top left", "left on display 1", "left", "left on display 2"):
            await self.check("Please move Finder left on display 2", ["move_window Finder " + value],
                             value == "left on display 2")
        await self.check("Set the zoom to 75%", ["drag #1 25"], False)
        await self.check("Set the zoom to 75%", ["drag #1 75"], True)
        await self.check("Maximize Finder", ["move_window Finder center"], False)
        await self.check("Maximize Finder", ["move_window Finder maximize"], True)

    async def test_review_fallback_for_fixture_and_partial_natural_language(self):
        await self.check("Check Calculator and then verify TextEdit",
                         ["open Calculator", "verify com.apple.calculator",
                          "open TextEdit", "verify com.apple.TextEdit"], True)
        await self.check("Check Calculator and then verify TextEdit", ["open Calculator", "open TextEdit"], False)
        await self.check("Look at the active window", [], False)
        await self.check("Look at the active window", ["inspect Finder"], True)

    async def test_visual_app_count_does_not_let_one_verified_activation_stand_for_two(self):
        goal = "Read the two app names in the image. Open each once from left to right."
        await self.check(goal, ["open Calculator"], False)
        await self.check(goal, ["open Calculator", "open Calculator"], False)
        await self.check(goal, ["open Calculator", "open TextEdit", "open Calculator"], False)
        await self.check(goal, ["open Calculator", "open TextEdit"], True)
