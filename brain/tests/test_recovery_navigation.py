"""Offline checks for bounded, receipt-driven Drive navigation."""
if __package__:
    from .test_general_act import GeneralActFixture, button, sent, verified
else:
    from test_general_act import GeneralActFixture, button, sent, verified


class NavigationTests(GeneralActFixture):
    def setUp(self):
        super().setUp()
        self.s.scan_status = "complete"
        self.tab = button(7, "Draft", "AXTab")
        self.opened = (verified("Foreground app verified"), [self.tab], "com.apple.Notes")
        self.goal = 'open Notes then press "Draft"'

    async def test_stream_uses_fresh_ref_and_separate_permits(self):
        async def stream(**kw):
            yield "local:fixture", 'advance 1 open "Notes"', 0

        self.s.router.stream_plan_lines = stream
        task = await self.run_goal(["incomplete"] * 2, [self.opened, (verified(), [])], self.goal)
        self.assertEqual([c["kind"] for c in self.commands], ["open", "ax_press"])
        self.assertEqual(self.commands[1]["element"], 7)
        self.assertEqual(len({p["permit_id"] for p in self.permits}), 2)
        self.assertEqual(task["status"], "unverified")
        self.assertIn("receipts", self.prompts[0])

    async def test_only_the_first_line_can_opt_in(self):
        sent_lines = iter((['open "Notes"', 'advance 2 open "Notes"'], ['say "Check target"']))

        async def stream(**kw):
            for line in next(sent_lines):
                yield "local:fixture", line, 0

        self.s.router.stream_plan_lines = stream
        task = await self.run_goal([], [self.opened], self.goal)
        self.assertEqual([c["kind"] for c in self.commands], ["open"])
        self.assertEqual(task["status"], "handoff")

    async def test_private_window_stops_local_continuation(self):
        self.opened[1].append(button(8, "PIN 4821", "AXStaticText"))
        task = await self.run_goal(['advance 1 open "Notes"'], [self.opened], self.goal)
        self.assertEqual(task["status"], "blocked")
        self.assertEqual([c["kind"] for c in self.commands], ["open"])
        self.assertEqual(len(self.prompts), 1)
        self.assertNotIn("4821", str(task))

    async def test_unresolved_tab_replans(self):
        for scan, controls in [
            ("truncated", [self.tab]),
            ("complete", [self.tab, button(8, "Draft", "AXTab")]),
            ("complete", [button(7, "Draft", "AXTab", enabled=False)]),
            ("complete", [button(7, "Draft", "AXTab", ambiguous=True)]),
            ("complete", [button(7, "Draft", "AXButton")]),
            ("complete", [button(7, "Other", "AXTab")]),
        ]:
            with self.subTest(scan=scan, controls=controls):
                self.setUp()
                self.s.scan_status = scan
                opened = (self.opened[0], controls, self.opened[2])
                task = await self.run_goal(['advance 2 open "Notes"', 'say "Check target"'], [opened], self.goal)
                self.assertEqual(task["status"], "handoff")
                self.assertEqual(len(self.commands), 1)

    async def test_send_is_never_inferred_or_verified(self):
        opened = (self.opened[0], [button(8, "Send")], self.opened[2])
        task = await self.run_goal(['advance 2 open "Notes"', 'ax_press #8', 'done "ok"'],
                                   [opened, (sent(), [])], 'open Notes then press "Send"')
        self.assertEqual(len(self.prompts), 3)
        self.assertEqual(task["status"], "dispatched")
        self.assertFalse(task["steps"][1]["done"])

    async def test_unverified_type_cannot_advance(self):
        self.s.update_elements([button(1, "Draft", "AXTextField", focused=True)])
        task = await self.run_goal(['advance 2 type "Hello"', 'done "ok"'], [(sent(), [])],
                                   'type "Hello" then open Notes')
        self.assertEqual(task["status"], "dispatched")
        self.assertEqual(len(self.commands), 1)

    async def test_no_extra_action_for_constrained_sequences(self):
        for first, second, join, clause in (
            ("open Notes", 'press "Draft"', " then ", "but only if Online is visible"),
            ("open Notes", 'press "Draft"', " then ", "wait for my confirmation first"),
            ("Notes खोलो", '"Draft" दबाओ', " फिर ", "लेकिन पहले मुझसे पूछो"),
            ("Notes kholo", '"Draft" dabao', " phir ", "pehle mujhse pucho"),
        ):
            for sep in (", ", " — ", " (", "\n", " "):
                constraint = sep + clause + (")" if sep == " (" else "")
                for goal in (constraint.strip() + " " + first + join + second,
                             first + constraint + join + second, first + join + second + constraint):
                    with self.subTest(goal=goal):
                        self.setUp()
                        self.opened[1].append(button(8, "Offline", "AXStaticText"))
                        await self.run_goal(['advance 1 open "Notes"', 'say "Check first"', "incomplete"],
                                            [self.opened, (verified(), [])], goal)
                        self.assertEqual([c["kind"] for c in self.commands], ["open"])
