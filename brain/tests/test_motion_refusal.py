"""Ordinary scripted planner, real signed dispatch, no live input."""
if __package__:
    from .test_general_act import GeneralActFixture, MediaRequirement, refused
else:
    from test_general_act import GeneralActFixture, MediaRequirement, refused


class MotionRefusalTests(GeneralActFixture):
    async def move(self, *, window=51, certainty="not_sent", retryable=False):
        self.s.media_requirement = MediaRequirement.IMAGE_REQUIRED
        self.s.screen_authorized = True
        self.s.observed_window_id = window
        self.s.bound_window_id = 51
        self.s.bound_display_id = 101
        self.s.bound_display_scale = 2.0
        self.s.capture_generation = self.s.latest_frame_seq = 1
        self.s.latest_frame_jpeg = b"fixture"
        self.s.frame_observation = self.s.observation_id

        async def plan(**kwargs):
            self.prompts.append(kwargs)
            return "local:fixture", ['visual_act move 80 100 "Custom swatch"'], 1.0

        self.s.router.stream_plan = plan
        native = dict(refused("Stopped", retryable), approved=True, partial_change=False, evidence="",
                      dispatch_certainty=certainty)
        self.outcomes = [(native, None)]
        outcome = await self.s.run_task("Move the pointer to the custom swatch")
        task = outcome["task"]
        self.assertEqual(len(self.prompts), 1)
        self.assertEqual(len(self.commands), 1)
        command, = self.commands
        self.assertEqual(command["cmd_id"], command["permit"]["cmd_id"])
        self.assertTrue(command["cmd_id"].startswith(f"move-{task['task_id']}-"), command["cmd_id"])
        self.assertFalse(self.s.tasks[task["task_id"]].resumable)
        return outcome

    async def test_unsent_move_is_terminal_and_bound_to_the_task(self):
        outcome = await self.move()
        self.assertEqual((outcome["route"], outcome["task"]["status"]), ("planner", "failed"))
        receipt, = outcome["results"]
        self.assertEqual(receipt, dict(cmd_id=self.commands[0]["cmd_id"], dispatched=True, status="failed",
                                      ok=False, retryable=False, dispatch_certainty="not_sent", reason="Stopped"))
        self.assertIsNone(self.s.pending_effect)

    async def test_changed_window_stays_stale(self):
        self.assertEqual((await self.move(window=52))["task"]["status"], "stale")

    async def test_uncertain_move_keeps_write_fence(self):
        receipt, = (await self.move(certainty="possibly_sent"))["results"]
        self.assertEqual(receipt["dispatch_certainty"], "possibly_sent")
        self.assertIsNotNone(self.s.pending_effect)

    async def test_retry_flag_cannot_reopen_move_or_become_clean_receipt(self):
        receipt, = (await self.move(retryable=True))["results"]
        self.assertTrue(receipt["retryable"])
