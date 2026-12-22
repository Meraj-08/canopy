if __package__:
    from .test_general_act import GeneralActFixture, button, verified
else:
    from test_general_act import GeneralActFixture, button, verified

from canopy_brain.routines import Routine, RoutineStep


class RoutineScope(GeneralActFixture):
    async def test_routine_requires_its_own_app(self):
        for target, expected in (("com.apple.Notes", 0), ("", 0), ("com.apple.finder", 1)):
            self.setUp()
            self.s.scan_status = "complete"
            self.s.routines.register(Routine("review draft", target, "review draft",
                                             [RoutineStep("press", "AXButton", "Next")]))
            self.outcomes = [(verified(), [button(1)])]
            await self.s.run_task("review draft")
            self.assertEqual(len(self.commands), expected)

    async def test_rebind_only_in_original_window(self):
        for window, controls, expected in (
            (1, [button(8, "Other"), button(9, "Next")], [7, 9]),
            (2, [button(8, "Next")], [7]),
            (1, [button(8, "Other")], [7]),
            (1, [button(8), button(9)], [7]),
            (1, [button(8, "Next", "AXTab")], [7]),
        ):
            with self.subTest(window=window, controls=controls):
                self.setUp()
                self.s.scan_status = "complete"
                self.s.update_elements([button(7, "First"), button(8)], window_id=1)
                app = self.s.active_app
                self.s.routines.register(Routine("review draft", app, "review draft",
                    [RoutineStep("press", "AXButton", name) for name in ("First", "Next")]))
                self.outcomes = [(verified(), controls, app, window), (verified(), [], app, window)]
                result = await self.s.run_task("review draft")
                self.assertEqual([cmd["element"] for cmd in self.commands], expected)
                if len(expected) == 1:
                    self.assertNotEqual(result["task"]["status"], "completed")
