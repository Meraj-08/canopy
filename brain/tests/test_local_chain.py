"""Local plans must stop at an unsafe observation."""
if __package__:
    from .test_general_act import GeneralActFixture, button, verified
else:
    from test_general_act import GeneralActFixture, button, verified


class LocalChain(GeneralActFixture):
    async def test_app_sequence_rechecks_after_each_step(self):
        for case in ("dialog", "password", "challenge", "missing", "invalidated", "clear"):
            with self.subTest(case=case):
                self.setUp()
                self.s.scan_status = "complete"
                native = self.native

                async def send(raw):
                    await native(raw)
                    if case == "dialog":
                        self.s.transient_layer = "AXDialog"
                    if case == "invalidated":
                        self.s.invalidate_observation()

                self.s.desktop.send = send
                controls = {"password": [button(1, secure=True)], "challenge": [button(2, "captcha")],
                            "missing": None}.get(case, [])
                self.outcomes = [(verified("Foreground app verified"), controls, "com.apple.Notes"),
                                 (verified("Foreground app verified"), [], "com.apple.iCal")]
                task = (await self.s.run_task("open Notes then Calendar"))["task"]
                self.assertEqual(len(self.commands), 2 if case == "clear" else 1)
                if case == "clear":
                    self.assertEqual(task["status"], "completed")
                else:
                    self.assertNotEqual(task["status"], "completed")
                    if case not in ("missing", "invalidated"):
                        self.assertIn("1", task["summary"])
