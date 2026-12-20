"""Offline scheduling and safety contracts for streaming prechecks."""
import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.commands import CommandParseError, parse_command
from canopy_brain.decider import Decision, DecisionKind
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.safety import SafetyDecision as D
from canopy_brain.server import BrainSession
from canopy_brain.streaming_risk import StreamingRiskPipeline


def answer(risky=False):
    return Decision(DecisionKind.IS_RISKY, risky, 0.9, "fixture", 0)


class StreamingRiskTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.s = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        self.s.active_app = "com.apple.TextEdit"
        self.s.update_elements([AXElement(1, "AXButton", "Next", (0, 0, 2, 3),
                                          value_preview="private")])
        self.s.decider.decide = AsyncMock(return_value=answer())
        self.s.desktop = AsyncMock()
        self.cmd = parse_command("click #1")

    async def test_overlap_order_dedupe_and_no_effects(self):
        first_started, second_done, release = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def decide(kind, context):
            self.assertEqual(kind, DecisionKind.IS_RISKY)
            if context["line"] == "click #1":
                self.assertEqual(context, {"line": "click #1", "element_label": "Next"})
                first_started.set()
                await release.wait()
                return answer(True)
            second_done.set()
            return answer()

        self.s.decider.decide.side_effect = decide
        async with asyncio.timeout(2), StreamingRiskPipeline(self.s) as pipeline:
            pipeline._local.decide = AsyncMock(side_effect=decide)

            async def chunks():
                yield "click #1"
                await first_started.wait()
                yield "type hello"
                await second_done.wait()
                yield "click #1"
                release.set()

            async for line in chunks():
                await pipeline.submit(parse_command(line))
            results = await pipeline.finish()
            self.assertEqual([r.decision for r in results], [D.CONFIRM, D.ALLOW, D.CONFIRM])
            self.s.decider.decide.assert_awaited_once()
            pipeline._local.decide.assert_awaited_once()
            self.assertEqual(pipeline.final_check(self.cmd).decision, D.CONFIRM)
            self.assertEqual(pipeline.final_check(self.cmd, 1).decision, D.DENY)
            self.assertIsNone(self.s.review)
            self.assertFalse(self.s.desktop.mock_calls)

    async def test_backpressure_and_stop(self):
        release = asyncio.Event()
        async def decide(*args):
            await release.wait()
            return answer()

        self.s.decider.decide.side_effect = decide
        async with asyncio.timeout(2), StreamingRiskPipeline(self.s, capacity=1) as pipeline:
            await pipeline.submit(self.cmd)
            blocked = asyncio.create_task(pipeline.submit(parse_command("type hello")))
            await asyncio.sleep(0)
            self.assertFalse(blocked.done())
            self.s.stop_all()
            await blocked
            self.assertEqual(self.s.decider.decide.await_count, 1)
            self.assertEqual([r.decision for r in await pipeline.finish()], [D.DENY, D.DENY])

    async def test_cancel_on_error_or_target_change(self):
        for change in ("error", "active_app", "observation_id", "scope_id", "invalidated"):
            self.setUp()
            cancelled = asyncio.Event()
            async def decide(kind, context):
                if context["line"] == "type hello":
                    raise RuntimeError("fixture")
                try:
                    await asyncio.Event().wait()
                finally:
                    cancelled.set()

            self.s.decider.decide.side_effect = decide
            async with asyncio.timeout(2), StreamingRiskPipeline(self.s) as pipeline:
                pipeline._local.decide = AsyncMock(side_effect=decide)
                await pipeline.submit(self.cmd)
                if change == "error":
                    await pipeline.submit(parse_command("type hello"))
                elif change == "invalidated":
                    self.s.observation_invalidated.set()
                else:
                    setattr(self.s, change, 22 if change == "observation_id" else "another")
                await cancelled.wait()
                self.assertEqual((await pipeline.finish())[0].decision, D.DENY)

    async def test_final_recheck_and_detached_command(self):
        async with StreamingRiskPipeline(self.s) as pipeline:
            await pipeline.submit(self.cmd)
            self.cmd.args["count"] = 3
            await pipeline.finish()
            self.assertEqual(pipeline.final_check(self.cmd).decision, D.DENY)
            original = parse_command("click #1")
            self.assertEqual(pipeline.final_check(original).decision, D.ALLOW)
            self.s.elements[1].secure = True
            self.assertEqual(pipeline.final_check(original).decision, D.DENY)

    async def test_malformed_suffix_aborts_plan(self):
        async with StreamingRiskPipeline(self.s) as pipeline:
            await pipeline.submit(self.cmd)
            bad = parse_command("type hello")
            bad.raw = "type hello\nclick #1"
            with self.assertRaises(CommandParseError):
                await pipeline.submit(bad)
            self.assertEqual((await pipeline.finish())[0].decision, D.DENY)

    async def test_local_policy_floor_and_invalid_result(self):
        async with StreamingRiskPipeline(self.s) as pipeline:
            pipeline._local.decide = AsyncMock(side_effect=[answer(), None])
            commands = [parse_command(line) for line in
                        ("type 'sudo bad'", "type 'send email'", "click #1", "say hello")]
            for cmd in commands:
                await pipeline.submit(cmd)
            await pipeline.finish()
            self.assertEqual([pipeline.final_check(c, i).decision for i, c in enumerate(commands)],
                             [D.DENY, D.CONFIRM, D.DENY, D.ALLOW])
            self.s.decider.decide.assert_not_awaited()
            self.assertEqual(pipeline._local.decide.await_count, 2)

    async def test_provider_failure_or_caller_cancellation_joins_pending_work(self):
        for failure in (RuntimeError, asyncio.CancelledError):
            cancelled = asyncio.Event()

            async def decide(*args):
                try:
                    await asyncio.Event().wait()
                finally:
                    cancelled.set()

            self.s.decider.decide.side_effect = decide
            with self.assertRaises(failure):
                async with StreamingRiskPipeline(self.s) as pipeline:
                    await pipeline.submit(self.cmd)
                    raise failure()
            self.assertTrue(cancelled.is_set())
            self.assertEqual(pipeline.final_check(self.cmd).decision, D.DENY)

    async def test_first_check_before_eof_and_cancel_pending_suffix(self):
        async def decide(kind, context):
            if context["line"] != "click #1":
                await asyncio.Event().wait()
            return answer()

        self.s.decider.decide.side_effect = decide
        async with asyncio.timeout(2), StreamingRiskPipeline(self.s) as pipeline:
            pipeline._local.decide = AsyncMock(side_effect=decide)
            await pipeline.submit(self.cmd)
            suffix = parse_command("type hello")
            await pipeline.submit(suffix)
            self.assertEqual((await pipeline.wait_for_check(0)).decision, D.ALLOW)
            self.assertEqual(pipeline.final_check(self.cmd).decision, D.ALLOW)
            self.assertEqual(pipeline.final_check(suffix, 1).decision, D.DENY)
            waiter = asyncio.create_task(pipeline.wait_for_check(1))
            await asyncio.sleep(0)
            pipeline.cancel()
            self.assertEqual((await waiter).decision, D.DENY)
            self.assertEqual(pipeline.final_check(self.cmd).decision, D.DENY)

    async def test_backpressured_command_is_detached_before_wait(self):
        release = asyncio.Event()

        async def decide(kind, context):
            await release.wait()
            return answer()

        self.s.decider.decide.side_effect = decide
        async with asyncio.timeout(2), StreamingRiskPipeline(self.s, capacity=1) as pipeline:
            await pipeline.submit(self.cmd)
            suffix = parse_command("type hello")
            blocked = asyncio.create_task(pipeline.submit(suffix))
            await asyncio.sleep(0)
            suffix.raw = "click #1"
            release.set()
            await blocked
            self.assertEqual(len(await pipeline.finish()), 2)
            self.assertEqual(pipeline.final_check(suffix, 1).decision, D.DENY)
            self.assertEqual(pipeline.final_check(parse_command("type hello"), 1).decision, D.ALLOW)

    async def test_suffix_uses_real_local_policy_without_session_egress(self):
        with patch("asyncio.wait_for", side_effect=AssertionError("unexpected wait_for")):
            async with StreamingRiskPipeline(self.s) as pipeline:
                await pipeline.submit(self.cmd)
                await pipeline.submit(parse_command("type 'send email'"))
                self.assertEqual((await pipeline.wait_for_check()).decision, D.ALLOW)
                self.assertEqual((await pipeline.wait_for_check(1)).decision, D.CONFIRM)
                self.s.decider.decide.assert_awaited_once_with(
                    DecisionKind.IS_RISKY, {"line": "click #1", "element_label": "Next"})
                self.assertFalse(pipeline._watcher.done())
