"""Inline permission-prompt handoff tests through recovery.run_live_plan.

Uses synthetic GeneralActFixture observations only. No live apps, network,
providers, or shared runtime writes.
"""

from __future__ import annotations

import unittest

from test_general_act import GeneralActFixture, button, verified

from canopy_brain.protocol import AXElement
from canopy_brain.recovery import permission_prompt_visible, user_handoff
from canopy_brain.sharing import SharingChoices


class InlinePermissionHandoffTests(GeneralActFixture):
    def _setup_window(self, elements, *, transient_layer=None):
        self.s.local_only = True
        self.s.scan_status = "complete"
        self.s.scope_id = "1" * 36
        self.s.active_app = "com.apple.Notes"
        self.s.transient_layer = transient_layer
        self.s.screen_authorized = self.s.window_shared = True
        self.s.sharing = SharingChoices.from_wire({})
        self.s.update_elements(elements)

    async def test_inline_permission_prompts_handoff_with_zero_dispatch(self):
        cases = [
            (
                "hindi_inline_permission_crowded",
                [
                    *(button(i, f"Item {i}", "AXButton") for i in range(1, 166)),
                    button(166, "Main Bar", "AXToolbar"),
                    button(167, "स्क्रीन रिकॉर्डिंग की अनुमति चाहिए", "AXStaticText"),
                    button(168, "अस्पष्ट संवाद", "AXDialog", ambiguous=True),
                ],
                "ax_press #2",
            ),
            (
                "hinglish_inline_permission_crowded",
                [
                    *(button(i, f"Item {i}", "AXButton") for i in range(1, 166)),
                    button(166, "Main Bar", "AXToolbar"),
                    button(167, "App ko accessibility ki anumati chahiye", "AXStaticText"),
                    button(168, "Confirm", "AXSheet", ambiguous=True),
                ],
                "ax_press #2",
            ),
            (
                "hindi_allow_deny_buttons",
                [
                    button(1, "अनुमति दें", "AXButton"),
                    button(2, "मना करें", "AXButton"),
                ],
                "ax_press #1",
            ),
            (
                "hinglish_allow_deny_buttons",
                [
                    button(1, "Anumati do", "AXButton"),
                    button(2, "Mana karo", "AXButton"),
                ],
                "ax_press #1",
            ),
            (
                "english_inline_permission",
                [
                    button(1, "Continue", "AXButton"),
                    button(2, "Notes would like to control this computer using accessibility features.", "AXStaticText"),
                ],
                "ax_press #1",
            ),
            (
                "english_allow_dont_allow_buttons",
                [
                    button(1, "Allow", "AXButton"),
                    button(2, "Don't Allow", "AXButton"),
                ],
                "ax_press #1",
            ),
            (
                "system_dialog_role_without_transient_layer",
                [
                    button(1, "OK", "AXButton"),
                    button(2, "System", "AXSystemDialog"),
                ],
                "ax_press #1",
            ),
            (
                "hindi_touch_id_prompt",
                [
                    button(1, "Cancel", "AXButton"),
                    button(2, "टच आईडी से प्रमाणित करें", "AXStaticText"),
                ],
                "ax_press #1",
            ),
            (
                "hinglish_touch_id_prompt",
                [
                    button(1, "Cancel", "AXButton"),
                    button(2, "Touch ID se verify karo", "AXStaticText"),
                ],
                "ax_press #1",
            ),
        ]

        for name, elements, proposed in cases:
            with self.subTest(name=name):
                self.setUp()
                self._setup_window(elements, transient_layer=None)
                task = await self.run_goal(
                    [proposed, 'say "done"'],
                    [(verified("Pressed"), elements, "com.apple.Notes", 51)],
                    "what can i do here",
                )
                self.assertEqual(task["status"], "handoff")
                self.assertEqual(len(self.commands), 0, f"{name} dispatched {self.commands}")
                self.assertIn("permission", task["summary"].lower())
                # Never echo raw screen text back into the handoff summary.
                self.assertNotIn("स्क्रीन", task["summary"])
                self.assertNotIn("accessibility", task["summary"].lower())

    async def test_late_permission_appearing_after_first_action_blocks_second(self):
        before = [button(1, "Open Options", "AXButton")]
        after_with_perm = [
            button(1, "Continue", "AXButton"),
            button(2, "App ko screen recording ki anumati chahiye", "AXStaticText"),
        ]
        self._setup_window(before)
        task = await self.run_goal(
            ["ax_press #1", "ax_press #1", 'say "done"'],
            [
                (verified("Opened"), after_with_perm, "com.apple.Notes", 51),
                (verified("Should never send"), after_with_perm, "com.apple.Notes", 51),
            ],
            "Open Options",
        )
        self.assertEqual(task["status"], "handoff")
        self.assertEqual(len(self.commands), 1)
        self.assertIn("permission", task["summary"].lower())

    async def test_negative_controls_do_not_false_trigger_permission_handoff(self):
        cases = [
            (
                "quoted_axrow_hi_hinglish_en",
                [
                    button(1, "Open", "AXButton"),
                    button(2, 'Note: "Verify you are human" and "अनुमति चाहिए" and "anumati chahiye"', "AXRow"),
                ],
                None,
            ),
            (
                "editable_text_field_draft",
                [
                    button(1, "Save", "AXButton"),
                    AXElement(
                        ref=2,
                        role="AXTextArea",
                        label="App ko accessibility ki anumati chahiye",
                        frame=(10, 50, 300, 120),
                    ),
                ],
                None,
            ),
            (
                "ordinary_benign_dialog_controls",
                [
                    button(1, "Export Options", "AXSheet"),
                    button(2, "Cancel", "AXButton"),
                    button(3, "Settings", "AXButton"),
                    button(4, "Allow scrolling", "AXCheckBox"),
                ],
                None,
            ),
            (
                "benign_hindi_controls",
                [
                    button(1, "सेटिंग्स", "AXButton"),
                    button(2, "सहायता", "AXButton"),
                    button(3, "खोलें", "AXButton"),
                ],
                None,
            ),
        ]
        for name, elements, layer in cases:
            with self.subTest(name=name):
                self.setUp()
                self._setup_window(elements, transient_layer=layer)
                self.assertFalse(permission_prompt_visible(self.s.elements))
                self.assertIsNone(user_handoff(self.s, "Open"))
                task = await self.run_goal(
                    ['say "Ordinary content"'],
                    [],
                    "Read it",
                )
                self.assertNotIn("permission", task["summary"].lower())


if __name__ == "__main__":
    unittest.main()
