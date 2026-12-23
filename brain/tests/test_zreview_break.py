import sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_general_act import GeneralActFixture, button, sent, refused, verified
from canopy_brain.protocol import AXElement

F = AXElement(1, "AXTextField", "Note", (0, 0, 9, 9), focused=True)
class T(GeneralActFixture):
    async def test_refusal_reopens_silent_press(self):
        c = [button(), button(2, "Bold")]
        self.s.update_elements(c); self.s.stream_guard.dedupe_window_s = 0  # planner took over 2 s
        await self.run_goal(["ax_press #1", "ax_press #2", "ax_press #1", 'done "x"'],
            [(sent(changed=False), c), (refused("moved", True), c), (sent(changed=False), c)])
        self.assertEqual([x["element"] for x in self.commands], [1, 2])
    async def test_refusal_reopens_same_text(self):
        c = [F, button(2, "Bold")]
        self.s.update_elements(c)
        await self.run_goal(['type "hello"', "ax_press #2", 'type "hello"', 'done "x"'],
            [(sent(), c), (refused("moved", True), c), (sent(), c)])
        self.assertEqual([x["kind"] for x in self.commands], ["type", "ax_press"])
    async def test_unproven_step_then_verified_step_is_completed(self):
        c = [button(1, "Send"), button(2, "Tab", role="AXTab")]
        self.s.update_elements(c)
        task = await self.run_goal(["ax_press #1", "ax_press #2", 'done "x"', "complete"],
            [(sent(), c), (verified(), c)], goal="Follow this account")
        self.assertEqual([s["action"] for s in self.prompts[-1]["unproven_steps"]], ["ax_press"])
        self.assertEqual(len(self.prompts), 3)  # No reviewer call can establish the missing proof.
        self.assertIn("could not prove", task["summary"])
        self.assertNotEqual(task["status"], "completed")
    async def test_brain_gate_for_leaky_labels(self):
        for l in ["Make public", "Close account", "Deactivate account", "Unmute", "Opt out", "Follow"]:
            self.s.update_elements([button(1, l, role="AXCheckBox")])
            from canopy_brain.commands import parse_command
            self.s.stream_guard.release(parse_command("ax_press #1"))
            self.outcomes = [(sent(), None)]
            await self.s.process_command(parse_command("ax_press #1"), provider_name="local:fixture")
            # The Mac decides these. The Brain may add a question and can send nothing else about risk.
            self.assertIn(self.commands[-1]["args"], ({}, {"review": "required"}), l)
