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
