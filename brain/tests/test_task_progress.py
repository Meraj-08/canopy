"""Offline checks for task evidence and repeat identity."""
from dataclasses import replace
import unittest

from canopy_brain.commands import parse_command
from canopy_brain.goal_check import advance_step, task_steps
from canopy_brain.protocol import AXElement
from canopy_brain.task_progress import account, input_identity, matching_inputs, repeats, target_changed


class TaskProgressTests(unittest.TestCase):
    def test_skipped_step_is_not_proof(self):
        steps = task_steps('open Notes then press "Next" then open Safari')
        row = dict(action="open", after="com.apple.Safari", evidence="Foreground app verified")
        self.assertEqual(account(steps, 0, row), 3)
        self.assertEqual([s["state"] for s in steps], ["skipped", "skipped", "verified"])
        self.assertEqual([s["done"] for s in steps], [False, False, True])

    def test_edit_requires_app_text_and_readback(self):
        steps = task_steps('open Notes then type "Monday then Tuesday"')
        command = parse_command('type "Monday then Tuesday"')
        matches = matching_inputs(steps, command, None)
        self.assertEqual(matches, [1])
        self.assertFalse(matching_inputs(steps, parse_command('type "Monday"'), None))
        row = dict(action="type", after="com.apple.Safari", matched_steps=matches,
                   evidence="AX selection replacement matched")
        self.assertEqual(account(steps, 1, row), 1)
        row["after"] = "com.apple.Notes"
        self.assertFalse(advance_step(steps, dict(row, evidence_source="chat_answer"), 1))
        self.assertEqual(account(steps, 1, row, sent=True), 2)
        self.assertFalse(steps[1]["done"])
        self.assertEqual(steps[1]["state"], "sent")
        self.assertTrue(advance_step(steps, row, 1))

    def test_renumbering_does_not_create_a_new_target(self):
        first = AXElement(1, "AXButton", "Next", (0, 0, 20, 20))
        second = replace(first, ref=2, frame=(0, 40, 20, 20))

        def identity(control, *peers):
            return input_identity("com.apple.Notes", 7, parse_command(f"ax_press #{control.ref}"),
                                  control, {e.ref: e for e in (control, *peers)})

        prior = [identity(first, second)]
        self.assertFalse(repeats(identity(second, first), prior))
        self.assertTrue(repeats(identity(replace(first, ref=3)), prior))
        self.assertTrue(repeats(identity(second), prior))
        self.assertFalse(target_changed(first, {1: first, 2: replace(second, focused=True)}))
        self.assertTrue(target_changed(first, {1: replace(first, focused=True)}))
