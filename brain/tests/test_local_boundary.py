if __package__:
    from .test_general_act import GeneralActFixture, button, refused, sent
else:
    from test_general_act import GeneralActFixture, button, refused, sent


class LocalBoundary(GeneralActFixture):
    async def test_boundary_requires_safe_fresh_scan(self):
        for case in ("missing", "dialog", "password", "challenge", "incomplete"):
            with self.subTest(case=case):
                self.setUp()
                self.s.scan_status = "complete"
                native = self.native

                async def send(raw):
                    await native(raw)
                    if case == "dialog":
                        self.s.transient_layer = "AXDialog"
                    if case == "incomplete":
                        self.s.scan_status = "truncated"

                self.s.desktop.send = send
                controls = {"password": [button(1, secure=True)], "challenge": [button(2, "captcha")],
                            "missing": None}.get(case, [])
                self.outcomes = [(refused("Already at the scroll boundary"), controls)]
                task = (await self.s.run_task("keep scrolling"))["task"]
                self.assertNotEqual(task["status"], "completed")
                self.assertNotIn("Reached the end", task["summary"])

    async def test_new_clock_is_not_button_progress(self):
        self.s.scan_status = "complete"
        self.outcomes = [(sent(), [button(8, "clock"), button(1)]), (refused(), [])]
        await self.s.run_task('Press "Next" 2 times')
        self.assertEqual(len(self.commands), 1)
