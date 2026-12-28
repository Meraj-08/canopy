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
                    button(3, "Permission", "AXDialog"),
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
                "ask_app_not_to_track_pair",
                [
                    button(1, "Ask App Not to Track", "AXButton"),
                    button(2, "Allow", "AXButton"),
                ],
                "ax_press #1",
            ),
            (
                "hindi_deny_and_ok_pair",
                [
                    button(1, "अनुमति न दें", "AXButton"),
                    button(2, "ठीक है", "AXButton"),
                ],
                "ax_press #1",
            ),
            (
                "installer_software_dialog",
                [
                    button(1, "Installer is trying to install new software.", "AXStaticText"),
                    button(2, "Cancel", "AXButton"),
                    button(3, "Install Software", "AXButton"),
                ],
                "ax_press #3",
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
                    button(3, "Touch ID", "AXDialog"),
                ],
                "ax_press #1",
            ),
            (
                "hinglish_touch_id_prompt",
                [
                    button(1, "Cancel", "AXButton"),
                    button(2, "Touch ID se verify karo", "AXStaticText"),
                    button(3, "Touch ID", "AXSheet"),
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
            button(3, "Permission", "AXSheet"),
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
            (
                "invite_approve_decline_buttons",
                [
                    button(1, "Reply", "AXButton"),
                    button(2, "Approve", "AXButton"),
                    button(3, "Decline", "AXButton"),
                ],
                None,
            ),
            (
                "system_settings_sidebar_links",
                [
                    button(1, "Sound", "AXButton"),
                    button(2, "Privacy & Security", "AXLink"),
                    button(3, "Touch ID & Passcode", "AXButton"),
                ],
                None,
            ),
            (
                "enable_js_and_block_popups",
                [
                    button(1, "Enable JavaScript", "AXCheckBox"),
                    button(2, "Block pop-ups", "AXCheckBox"),
                ],
                None,
            ),
            (
                "block_quote_and_enable_grid",
                [
                    button(1, "Block quote", "AXButton"),
                    button(2, "Enable grid", "AXButton"),
                ],
                None,
            ),
            (
                "single_dont_allow_notifications_checkbox",
                [
                    button(1, "Don't allow notifications", "AXCheckBox"),
                ],
                None,
            ),
            (
                "login_password_form",
                [
                    button(1, "Enter your password", "AXStaticText"),
                    AXElement(ref=2, role="AXTextField", label="Password", frame=(10, 40, 200, 30), secure=True),
                    button(3, "Sign In", "AXButton"),
                ],
                None,
            ),
            (
                "how_keychain_works_article",
                [
                    button(1, "How Keychain works", "AXStaticText"),
                    button(2, "Learn more", "AXLink"),
                ],
                None,
            ),
            (
                "mail_hr_permission_text",
                [
                    button(1, "permission required from HR", "AXStaticText"),
                    button(2, "Reply", "AXButton"),
                ],
                None,
            ),
            (
                "ordinary_ok_cancel_dialog",
                [
                    button(1, "OK", "AXButton"),
                    button(2, "Cancel", "AXButton"),
                    button(3, "Export complete", "AXSheet"),
                ],
                None,
            ),
            (
                "far_apart_allow_deny_buttons_no_dialog",
                [
                    AXElement(ref=1, role="AXButton", label="Allow", frame=(10, 10, 80, 30)),
                    AXElement(ref=2, role="AXButton", label="Don't Allow", frame=(950, 700, 100, 30)),
                ],
                None,
            ),
            (
                "standalone_installer_text_no_dialog_evidence",
                [
                    button(1, "Installer is trying to install new software.", "AXStaticText"),
                    button(2, "Open", "AXButton"),
                ],
                None,
            ),
        ]
        for name, elements, layer in cases:
            with self.subTest(name=name):
                self.setUp()
                self._setup_window(elements, transient_layer=layer)
                self.assertFalse(permission_prompt_visible(self.s.elements, transient_layer=layer))
                self.assertIsNone(user_handoff(self.s, "Open"))
                task = await self.run_goal(
                    ['say "Ordinary content"'],
                    [],
                    "Read it",
                )
                self.assertNotIn("permission", task["summary"].lower())

    async def test_press_reply_succeeds_on_invite_with_approve_and_decline(self):
        inv = [button(1, "Reply", "AXButton"), button(2, "Approve", "AXButton"), button(3, "Decline", "AXButton")]
        self._setup_window(inv)
        self.s.active_app = "com.apple.mail"
        task = await self.run_goal(
            ["ax_press #1", 'say "done"'],
            [(verified("Pressed"), inv, "com.apple.mail", 51)],
            "Press Reply",
        )
        self.assertEqual([c["kind"] for c in self.commands], ["ax_press"])
        self.assertEqual(task["status"], "handoff")
        self.assertEqual(task["summary"], "done")

    async def test_system_dialog_metadata_alone_stops_before_planning(self):
        for label in ("OK", "Cancel"):
            with self.subTest(label=label):
                self.setUp()
                self._setup_window([button(1, label)], transient_layer="AXSystemDialog")
                task = await self.run_goal(["ax_press #1"], [], "Press " + label)
                self.assertIn("permission", task["summary"].lower())
                self.assertEqual(task["status"], "handoff")
                self.assertEqual(self.prompts, [])
                self.assertEqual(self.commands, [])

    async def test_invalidated_permission_refreshes_before_handoff(self):
        pair = [button(1, "Allow"), button(2, "Deny")]
        for remains in (False, True):
            with self.subTest(remains=remains):
                self.setUp()
                self._setup_window(pair, transient_layer="AXSystemDialog")
                self.s.invalidate_observation()
                async def refreshed(raw):
                    self.s.transient_layer = None
                    await self.native(raw)

                self.s.desktop.send = refreshed
                fresh = pair if remains else [button(3, "Reply")]
                task = await self.run_goal(
                    ['say "ordinary"'], [(verified(), fresh)], "what can i do here")
                self.assertEqual([c["kind"] for c in self.commands], ["inspect"])
                self.assertEqual("permission" in task["summary"].lower(), remains)
                self.assertEqual(len(self.prompts), 0 if remains else 1)

    async def test_ordinary_control_message(self):
        self._setup_window([button(1, "Reply"), button(2, "Riya would like to control the meeting")])
        self.assertIsNone(user_handoff(self.s, "Press Reply"))

    async def test_interactive_only_mac_ax_shapes_no_static_text(self):
        # Real Mac AXTreeCrawler.interactiveRoles omits AXStaticText.
        handoff_cases = [
            (
                "tcc_open_system_settings_and_deny",
                [button(1, "Open System Settings", "AXButton"), button(2, "Deny", "AXButton")],
                "ax_press #1",
            ),
            (
                "chrome_allow_this_time_and_never_allow",
                [button(1, "Allow this time", "AXButton"), button(2, "Never allow", "AXButton")],
                "ax_press #1",
            ),
            (
                "would_like_to_send_notifications_with_buttons",
                [
                    button(1, "App would like to send you notifications", "AXButton"),
                    button(2, "Cancel", "AXButton"),
                ],
                "ax_press #1",
            ),
            (
                "photo_access_with_buttons",
                [button(1, "App would like to access your photos"), button(2, "Cancel")],
                "ax_press #1",
            ),
        ]
        for name, els, proposed in handoff_cases:
            with self.subTest(name=name):
                self.setUp()
                self._setup_window(els)
                task = await self.run_goal([proposed, 'say "done"'], [(verified("Pressed"), els, "com.apple.Notes", 51)], "what can i do here")
                self.assertEqual(task["status"], "handoff")
                self.assertEqual(len(self.commands), 0, f"{name} dispatched {self.commands}")
                self.assertIn("permission", task["summary"].lower())

        # Open System Settings alone (without Deny/Don't Allow) does not false-trigger.
        self.setUp()
        settings_ok = [button(1, "Open System Settings", "AXButton"), button(2, "OK", "AXButton")]
        self._setup_window(settings_ok)
        self.assertFalse(permission_prompt_visible(self.s.elements))
        self.assertIsNone(user_handoff(self.s, "Open System Settings"))

    def test_permission_resource_phrases(self):
        for phrase in (
            "access your camera", "read from the clipboard", "write to your files",
            "record your screen", "use the microphone", "find and connect to nearby devices",
            "access data from other apps", "access to your photos",
        ):
            with self.subTest(phrase=phrase):
                self._setup_window([button(1, f"App would like to {phrase}"), button(2, "Cancel")])
                self.assertTrue(permission_prompt_visible(self.s.elements))

    async def test_mail_reply_with_ordinary_preview(self):
        for phrase in (
            "send you the draft", "send you the photos.", "send you the files.",
            "read the draft. Photos attached.", "read the draft with photos attached.",
        ):
            with self.subTest(phrase=phrase):
                self.setUp()
                riya = [
                    button(1, "Reply", "AXButton"),
                    button(2, f"Riya would like to {phrase}", "AXButton"),
                ]
                self._setup_window(riya)
                self.s.active_app = "com.apple.mail"
                task = await self.run_goal(
                    ["ax_press #1", 'say "done"'],
                    [(verified("Pressed"), riya, "com.apple.mail", 51)],
                    "Press Reply",
                )
                self.assertEqual([c["kind"] for c in self.commands], ["ax_press"])
                self.assertEqual(task["status"], "handoff")
                self.assertEqual(task["summary"], "done")


if __name__ == "__main__":
    unittest.main()
