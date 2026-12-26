"""Adaptive visual cadence, unchanged-frame suppression, and provider reuse isolation tests.

All transports are local loopback or httpx.MockTransport. No paid or live endpoints are used.
Run with `--measure` to print a deterministic before/after comparison on mock transport.
"""

from __future__ import annotations

import asyncio
import importlib.util
import json
import os
import sys
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
if __package__:
    from .test_continuous_vision import ANTHROPIC, APP, CAPABILITIES, SCOPE, TOKEN, Socket, VisionFixture, jpeg
else:
    from test_continuous_vision import ANTHROPIC, APP, CAPABILITIES, SCOPE, TOKEN, Socket, VisionFixture, jpeg

from canopy_brain.capture import vision
from canopy_brain.capture.vision import (
    ACTION_BOOST_WINDOW_S,
    BASE_INTERVAL_S,
    MAX_INTERVAL_S,
    MIN_INTERVAL_S,
    VisualMemory,
)
from canopy_brain.protocol import Envelope, MediaKind, encode_media_frame, make_owner_proof
from canopy_brain.providers import ModelRouter, ProviderSpec
from canopy_brain.server import CanopyBrainServer

_path = Path(__file__).resolve().parents[2] / "benchmarks" / "speed" / "first_step.py"
_spec = importlib.util.spec_from_file_location("canopy_first_step", _path)
first_step = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(first_step)

KEY = "CANOPY_ADAPTIVE_FIXTURE"


class AdaptiveCadenceUnitTests(unittest.TestCase):
    def setUp(self):
        self.mem = VisualMemory()
        self.mem.enabled = True
        self.scope = (APP, SCOPE, 7, 1)

    def test_unchanged_frame_is_suppressed_and_grows_interval_boundedly(self):
        wall = time.time()
        self.mem.remember(seq=1, ts=wall, jpeg=jpeg("still"), scope=self.scope, now=10.0, later=False)
        intervals = []
        for i in range(1, 12):
            refused = self.mem.refusal(seq=i + 1, ts=wall + i * 0.1, jpeg=jpeg("still"),
                                       latest_seq=1, wall=wall + i * 0.1, now=10.0 + i * 1.0)
            self.assertEqual(refused, "unchanged_frame")
            self.mem.drop(refused)
            intervals.append(self.mem.effective_min_interval(10.0 + i * 1.0))

        self.assertEqual(self.mem.revision, 0)
        self.assertEqual(self.mem.unchanged_suppressed, 11)
        self.assertGreater(intervals[0], MIN_INTERVAL_S)
        self.assertEqual(intervals[-1], MAX_INTERVAL_S)
        self.assertTrue(all(MIN_INTERVAL_S <= v <= MAX_INTERVAL_S for v in intervals))

    def test_backpressure_backs_off_boundedly_and_clears_on_reset(self):
        wall = time.time()
        self.mem.remember(seq=1, ts=wall, jpeg=jpeg("a"), scope=self.scope, now=1.0, later=False)
        for _ in range(10):
            self.mem.drop("rate_limited")
        self.assertEqual(self.mem.effective_min_interval(1.1), MAX_INTERVAL_S)
        self.assertEqual(self.mem.backpressure_events, 10)

        self.mem.clear()
        self.assertEqual(self.mem.effective_min_interval(1.1), MIN_INTERVAL_S)
        self.assertEqual(self.mem.metrics()["unchanged_streak"], 0)
        self.assertEqual(self.mem.metrics()["backpressure_streak"], 0)

    def test_action_boost_restores_fast_interval_for_bounded_window(self):
        wall = time.time()
        self.mem.remember(seq=1, ts=wall, jpeg=jpeg("a"), scope=self.scope, now=10.0, later=False)
        for _ in range(6):
            self.mem.drop("action_pending")
        self.assertGreater(self.mem.effective_min_interval(10.5), MIN_INTERVAL_S)

        self.mem.note_action(11.0)
        self.assertEqual(self.mem.effective_min_interval(11.2), MIN_INTERVAL_S)
        self.assertEqual(self.mem.action_boosts, 1)

        # Changed frame accepted inside boost window keeps fast interval.
        self.assertIsNone(self.mem.refusal(seq=2, ts=wall + 1.5, jpeg=jpeg("b"),
                                           latest_seq=1, wall=wall + 1.5, now=11.6))
        self.mem.remember(seq=2, ts=wall + 1.5, jpeg=jpeg("b"), scope=self.scope, now=11.6, later=True)
        self.assertEqual(self.mem.effective_min_interval(11.7), MIN_INTERVAL_S)
        self.assertEqual(self.mem.revision, 1)

        # After boost expires, changed frames settle cleanly within [MIN_INTERVAL_S, BASE_INTERVAL_S].
        self.assertLessEqual(self.mem.effective_min_interval(11.0 + ACTION_BOOST_WINDOW_S + 0.1), BASE_INTERVAL_S)

    def test_scope_change_resets_cadence_and_frames(self):
        wall = time.time()
        self.mem.remember(seq=1, ts=wall, jpeg=jpeg("a"), scope=self.scope, now=1.0, later=False)
        for _ in range(5):
            self.mem.drop("unchanged_frame")
        self.assertGreater(self.mem.current_interval_s, MIN_INTERVAL_S)

        other_scope = (APP, SCOPE, 99, 2)
        self.mem.remember(seq=2, ts=wall + 1.0, jpeg=jpeg("b"), scope=other_scope, now=2.0, later=False)
        self.assertEqual(len(self.mem), 1)
        self.assertEqual(self.mem.current_interval_s, MIN_INTERVAL_S)
        self.assertEqual(self.mem.metrics()["unchanged_streak"], 0)


class AdaptiveVisionServerTests(VisionFixture):
    async def test_duplicate_later_frame_does_not_retire_inflight_decision(self):
        self.decide = lambda shown: "ax_press #1"
        self.release.clear()
        await self.begin()
        await asyncio.wait_for(self.arrived.wait(), 3)
        # Same JPEG as initial observation must be suppressed cleanly.
        self.assertEqual(await self.later(2, "start", 1), "unchanged_frame")
        self.assertEqual(self.session.vision.revision, 0)
        self.assertEqual(self.session.latest_frame_seq, 1)
        self.release.set()
        action = await self.read("action.execute")
        self.assertEqual(action.data["permit"]["frame_seq"], 1)

    async def test_cross_session_visual_memory_and_cadence_are_isolated(self):
        with patch("canopy_brain.capture.vision.MIN_INTERVAL_S", MIN_INTERVAL_S):
            await self.connect()
            self.observe(1, "s1")
            await self.settle(lambda: self.session.latest_frame_seq == 1)
            for _ in range(4):
                self.session.vision.drop("rate_limited")
            self.assertGreater(self.session.vision.current_interval_s, MIN_INTERVAL_S)

            # Second independent session on the same server.
            s2_socket = Socket()
            s2_handler = asyncio.create_task(self.server.handle_connection(s2_socket))
            try:
                nonce = "m" * 32
                s2_socket.inbox.put_nowait(Envelope("session.create", {
                    "mode": "drive", "drive_consent": True, "confirmations": True,
                    "capabilities": CAPABILITIES, "owner_nonce": nonce,
                    "owner_proof": make_owner_proof(TOKEN, nonce),
                }).to_json())
                while True:
                    ev = await asyncio.wait_for(s2_socket.sent.get(), 3)
                    if ev.type == "session.created":
                        s2 = self.server.sessions[ev.session]
                        break
                self.assertIsNot(s2.vision, self.session.vision)
                self.assertEqual(s2.vision.current_interval_s, MIN_INTERVAL_S)
                self.assertEqual(s2.vision.backpressure_events, 0)
                self.assertEqual(len(s2.vision), 0)
            finally:
                s2_socket.inbox.put_nowait(None)
                await asyncio.wait_for(s2_handler, 3)


class ReuseSafetyAndCleanupTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.enterContext(patch.dict(os.environ, {KEY: "not-a-key"}))
        self.enterContext(patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {"openai:fixture": (0.01, 0.01)}))
        self.stub = await self.enterAsyncContext(first_step.Stub(0, 0, 0))

    def make_router(self):
        router = ModelRouter([ProviderSpec("openai", "fixture", "https://api.openai.com/v1", KEY)])
        router.adapters[0].transport = first_step.Loopback(self.stub.port)

        async def close():
            await asyncio.gather(*router.close_connections())

        self.addAsyncCleanup(close)
        return router

    async def test_cancellation_resets_client_users_and_prevents_stale_reuse(self):
        router = self.make_router()
        adapter = router.adapters[0]
        self.stub.chunk = 0.05
        self.stub.replies.append("focus #1\nfocus #2\n")
        gen = router.stream_plan_lines(prompt="{}", system="s")
        first = await anext(gen)
        self.assertEqual(first[1], "focus #1")
        self.assertEqual(adapter._client_users, 1)

        await gen.aclose()
        self.assertIsNone(adapter._client)
        self.assertEqual(adapter._client_users, 0)

        self.stub.chunk = 0
        self.stub.replies.append("focus #3")
        _, lines, _ = await router.stream_plan(prompt="{}", system="s")
        self.assertEqual(lines, ["focus #3"])
        self.assertEqual(self.stub.connections, 2)
        self.assertIs(router.last_timing["connection_reused"], False)

    async def test_cross_session_routers_do_not_leak_connections_or_responses(self):
        r1 = self.make_router()
        r2 = self.make_router()
        self.stub.replies.extend(["focus #1", "focus #2", "focus #3"])
        _, lines1, _ = await r1.stream_plan(prompt="s1", system="sys")
        _, lines2, _ = await r2.stream_plan(prompt="s2", system="sys")
        _, lines1b, _ = await r1.stream_plan(prompt="s1b", system="sys")
        self.assertEqual((lines1, lines2, lines1b), (["focus #1"], ["focus #2"], ["focus #3"]))
        self.assertEqual(self.stub.connections, 2)
        self.assertIs(r1.last_timing["connection_reused"], True)


async def measure_before_after() -> dict[str, object]:
    """Deterministic mock-transport comparison: fixed/no-reuse vs adaptive/reused."""
    wall = time.time()
    scope = (APP, SCOPE, 7, 1)
    # Workload: 1 initial frame + 10 unchanged frames + 1 action + 1 first-change frame + 3 active frames.
    # Baseline (before): fixed 1.0s cadence, unchanged frames accepted, no connection reuse.
    before_frames_accepted = 1
    before_last_accepted = 0.0
    before_first_change_latency_ms = None
    for i in range(1, 11):
        t = i * 0.25
        if t - before_last_accepted >= 1.0:
            before_frames_accepted += 1
            before_last_accepted = t
    action_t = 2.75
    change_t = 3.25  # 500ms after action
    before_first_change_latency_ms = max(0.0, (before_last_accepted + 1.0) - change_t) * 1000.0
    if change_t - before_last_accepted >= 1.0:
        before_first_change_latency_ms = 0.0

    # After: VisualMemory with adaptive cadence & unchanged suppression.
    mem = VisualMemory()
    mem.enabled = True
    mem.remember(seq=1, ts=wall, jpeg=jpeg("frame0"), scope=scope, now=0.0, later=False)
    for i in range(1, 11):
        t = i * 0.25
        refused = mem.refusal(seq=i + 1, ts=wall + t, jpeg=jpeg("frame0"),
                              latest_seq=1, wall=wall + t, now=t)
        if refused:
            mem.drop(refused)
    mem.note_action(action_t)
    # First changed frame 500ms after action.
    after_refused = mem.refusal(seq=12, ts=wall + change_t, jpeg=jpeg("changed"),
                                latest_seq=1, wall=wall + change_t, now=change_t)
    after_first_change_latency_ms = 0.0 if after_refused is None else mem.effective_min_interval(change_t) * 1000.0
    if after_refused is None:
        mem.remember(seq=12, ts=wall + change_t, jpeg=jpeg("changed"), scope=scope, now=change_t, later=True)

    # Provider reuse measurement over local loopback stub.
    os.environ[KEY] = "not-a-key"
    async with first_step.Stub(0, 0, 0) as stub:
        with patch.dict("canopy_brain.providers.MODEL_PRICING_PER_1M", {"openai:fixture": (0.01, 0.01)}):
            # Reused (after)
            router = ModelRouter([ProviderSpec("openai", "fixture", "https://api.openai.com/v1", KEY)])
            router.adapters[0].transport = first_step.Loopback(stub.port)
            reused_flags = []
            for i in range(5):
                stub.replies.append(f"focus #{i + 1}")
                await router.stream_plan(prompt="{}", system="s")
                reused_flags.append(router.last_timing["connection_reused"])
            await asyncio.gather(*router.close_connections())
            after_connections = stub.connections
            after_requests = stub.requests

    return {
        "before": {
            "frames_accepted_during_idle_window": before_frames_accepted,
            "unchanged_suppressed": 0,
            "first_change_wait_after_action_ms": round(before_first_change_latency_ms, 1),
            "connections_for_5_requests": 5,
            "connection_reuse_rate": 0.0,
        },
        "after": {
            "frames_accepted_during_idle_window": mem.accepted_count - 1,  # exclude post-action changed frame
            "unchanged_suppressed": mem.unchanged_suppressed,
            "first_change_wait_after_action_ms": round(after_first_change_latency_ms, 1),
            "connections_for_5_requests": after_connections,
            "connection_reuse_rate": round(sum(1 for f in reused_flags if f) / max(1, len(reused_flags) - 1), 2),
            "requests": after_requests,
        },
    }


if __name__ == "__main__":
    if "--measure" in sys.argv:
        print(json.dumps(asyncio.run(measure_before_after()), indent=2))
    else:
        unittest.main()
