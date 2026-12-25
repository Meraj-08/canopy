"""Tests for unified microphone-first, screen-sharing-first, and Drive sessions
with Hindi/Hinglish mid-task corrections and changed-target re-approval.
"""

from __future__ import annotations

import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio.utterance import VoiceContext, VoiceIntentKind, classify_utterance
from canopy_brain.dispatch import DispatchCertainty
from canopy_brain.guardrails import VoiceEvidence
from canopy_brain.live import (
    DispatchResult,
    LiveConfig,
    LiveSession,
    Observation,
    Subgoal,
    Target,
)
if __package__:
    from .test_general_act import GeneralActFixture, verified
else:
    from test_general_act import GeneralActFixture, verified


class _FakeAdapter:
    def __init__(self, targets_by_step: dict[str, str], *, frame_seq: int | None = None, capture_gen: int = 0):
        self.targets_by_step = targets_by_step
        self.frame_seq = frame_seq
        self.capture_gen = capture_gen
        self.seq = 0
        self.dispatched: list[str] = []
        self.values: dict[str, tuple[str, ...]] = {}

    async def observe(self, step: Subgoal, after) -> Observation:
        self.seq += 1
        identity = self.targets_by_step[step.effect_id]
        vals = self.values.get(identity, ())
        return Observation(
            seq=self.seq,
            targets=(Target(identity=identity, values=vals, enabled=True),),
            attempt_id=after.id if after else None,
            frame_seq=self.frame_seq,
            capture_generation=self.capture_gen,
        )

    async def prepare(self, attempt, frame) -> bool:
        return True

    async def dispatch(self, attempt) -> DispatchResult:
        self.dispatched.append(f"{attempt.step.effect_id}:{attempt.step.expected}")
        self.values[attempt.target] = (attempt.step.expected,)
        return DispatchResult(DispatchCertainty.OBSERVED_EFFECT)


class UnifiedMediaDriveTests(GeneralActFixture):
    async def _pause_notes_task(self):
        self.setUp()
        notes = "com.apple.Notes"
        self.s.active_app = notes
        self.s.scope_id = "old"
        self.s.scan_status = "complete"
        self.s.update_elements([], window_id=42)
        self.outcomes = [(verified("AX window frame matched"), [], notes, 42)]
        waiting = asyncio.Event()

        async def plan(**kw):
            if self.commands:
                waiting.set()
                await asyncio.Future()
            return "local:fixture", ['move_window "Notes" left'], 1

        self.s.router.stream_plan = plan
        worker = asyncio.create_task(self.s.run_task('move Notes left then type "Thursday"'))
        try:
            await asyncio.wait_for(waiting.wait(), 1)
            task = next(iter(self.s.tasks.values()))
        finally:
            self.s.stop_all()
            worker.cancel()
            await asyncio.gather(worker, return_exceptions=True)

        saved = self.s.checkpoint(task)
        self.setUp()
        self.s.active_app = notes
        self.s.scope_id = "new"
        self.s.scan_status = "complete"
        self.s.update_elements([], window_id=42)
        self.outcomes = [(verified("Inspected"), [], notes, 42)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Done"'], 1))
        return task, saved, self.s

    async def test_resume_accepts_hindi_and_hinglish_corrections_without_replaying_done_steps(self):
        cases = [
            ("Darasal, Friday wala kar do", "Friday"),
            ("Nahi, Friday kar do", "Friday"),
            ("Nahi, Friday use karo", "Friday"),
            ("Darasal, Friday use kar do", "Friday"),
            ("दरअसल, शुक्रवार वाला कर दो", "Friday"),
            ("नहीं, शुक्रवार कर दो", "Friday"),
            ("instead, use Monday", "Monday"),
            ("Darasal, beete kal wala kar do", "Yesterday"),
        ]
        for correction, expected in cases:
            with self.subTest(correction=correction):
                task, saved, s = await self._pause_notes_task()
                result = await s.resume_task(saved, correction)
                self.assertNotEqual(result["task"]["status"], "blocked", correction)
                self.assertEqual(task.text, f'move Notes left then type "{expected}"')
                self.assertNotIn("Thursday", task.text)
                # Verified first step must not be re-dispatched.
                self.assertEqual([c["kind"] for c in self.commands], ["inspect"])

    async def test_resume_blocks_ambiguous_relative_dates(self):
        for correction in ("nahi, kal wala kar do", "Nahi, kal use karo", "नहीं, परसों कर दो"):
            with self.subTest(correction=correction):
                _, saved, s = await self._pause_notes_task()
                result = await s.resume_task(saved, correction)
                self.assertEqual(result["task"]["status"], "blocked")
                s.router.stream_plan.assert_not_called()

    async def test_resume_blocks_when_target_changed_or_consent_withdrawn(self):
        _, saved, s = await self._pause_notes_task()
        s.observed_window_id = 99
        self.assertEqual((await s.resume_task(saved, "Darasal, Friday wala kar do"))["task"]["status"], "blocked")
        s.router.stream_plan.assert_not_called()

        _, saved, s = await self._pause_notes_task()
        s.safety.drive_consent = False
        self.assertEqual((await s.resume_task(saved, "Darasal, Friday wala kar do"))["task"]["status"], "blocked")
        s.router.stream_plan.assert_not_called()

    async def test_mic_first_goal_accepts_hinglish_correction_and_replies_in_writing(self):
        session = LiveSession(LiveConfig(live_provider="whisper.cpp"))
        session.start()
        goal = session.begin_goal(
            [
                Subgoal("open", "open", "app", "Notes"),
                Subgoal("pick_date", "set_date", "calendar", "Meeting {date}"),
            ],
            date="Thursday",
        )
        # Complete first step via mic-first session.
        adapter = _FakeAdapter({"open": "win:1", "pick_date": "win:1"})
        ev = await session.on_partial_transcript("Canopy, darasal Friday wala kar do", is_final=True)
        self.assertEqual(ev.kind, "corrected")
        self.assertEqual(goal.date, "Friday")

        # Written reply stays in Hinglish when the user spoke Hinglish.
        intent = classify_utterance(
            "Canopy, darasal Friday wala kar do",
            VoiceContext(evidence=VoiceEvidence(0.95, 0.2, 0.01), active_goal=True),
            is_final=True,
        )
        self.assertEqual(intent.kind, VoiceIntentKind.GOAL_CORRECTION)
        self.assertEqual(intent.language, "hinglish")
        self.assertEqual(intent.payload, "Friday")
        self.assertTrue(intent.written_reply)

        # Barge-in pauses the goal; explicit resume completes with the corrected date.
        result = await goal.resume(adapter)
        self.assertEqual(result.kind, "completed")
        self.assertEqual(adapter.dispatched, ["open:Notes", "pick_date:Meeting Friday"])

    async def test_screen_first_goal_requires_reapproval_after_created_date_changes(self):
        session = LiveSession(LiveConfig(live_provider="whisper.cpp"))
        session.start()
        session.observe_frame(seq=1, jpeg=b"frame-1")
        goal = session.begin_goal(
            [Subgoal("create_event", "create", "calendar", "Event {date}", creates=True)],
            date="Thursday",
        )
        adapter = _FakeAdapter({"create_event": "win:42"}, frame_seq=1, capture_gen=session.frames.generation)
        first = await goal.run(adapter)
        self.assertEqual(first.kind, "completed")

        # Changing the date after a creates=True effect forces review_required.
        corrected = goal.correct_date("Friday")
        self.assertEqual(corrected.kind, "review_required")

        # Target binding cannot be replaced mid-goal.
        with self.assertRaises(RuntimeError):
            goal.choose("calendar", "win:99")


    async def test_media_first_drive_negotiates_both_general_and_lessons(self):
        from canopy_brain.protocol import make_owner_proof
        from canopy_brain.server import CanopyBrainServer

        token = "t" * 40
        server = CanopyBrainServer(host="127.0.0.1", port=0, owner_token=token)
        nonce = "n" * 32
        _, reply = server._create(
            {
                "mode": "drive",
                "drive_consent": True,
                "confirmations": True,
                "local_only": True,
                "integration_mode": "canopy_uses_planner",
                "owner_nonce": nonce,
                "owner_proof": make_owner_proof(token, nonce),
                "capabilities": [
                    "task.started",
                    "voice.observe",
                    "voice.route.v1",
                    "lesson.v1",
                    "capture.invalidation",
                    "act.general.v1",
                    "task.progress",
                ],
            },
            websocket=AsyncMock(),
        )
        caps = set(reply["capabilities"])
        self.assertIn("lesson.v1", caps)
        self.assertIn("act.general.v1", caps)


if __name__ == "__main__":
    unittest.main()
