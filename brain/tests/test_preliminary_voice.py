"""Deterministic offline tests for P0.3: preliminary reversible actions while speaking."""

from __future__ import annotations

import asyncio
import importlib.util
import json
import math
import struct
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from canopy_brain.audio import LocalWhisperSTT, STTResult
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.commands import Command, CommandKind, MANIPULATION_STEPS, parse_command
from canopy_brain.live import LiveConfig, LiveSession, LiveState
from canopy_brain.preliminary import (
    PreliminaryKind,
    PreliminaryStatus,
    PreliminaryTracker,
    extract_preliminary_action,
    is_reversible_command,
)
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode, MediaKind, encode_media_frame, make_owner_proof
from canopy_brain.storage.checkpoints import CheckpointStore
from canopy_brain.task_progress import fingerprint, input_identity
from canopy_brain.providers import ProviderSpec, parse_provider_spec
from canopy_brain.app_notes import AppNotesRouter
from canopy_brain.recovery import run_live_plan
from canopy_brain.server import BrainSession, TaskRecord
from canopy_brain.telemetry import TelemetryRecorder, compute_milestone_ms
from test_voice_session import Socket, VoiceSessionFixture
from test_provider_streaming import Body, DONE, delta

NOTE = struct.pack("<480h", *(int(14000 * math.sin(i * math.pi / 40)) for i in range(480)))
SPEECH, QUIET = NOTE * 10, bytes(960)
PAUSE, END = QUIET * 14, QUIET * 20


class Script:
    def __init__(self, *items):
        self.items = list(items)
        self.calls = 0

    async def transcribe(self, pcm16, *, sample_rate, language_hint):
        self.calls += 1
        item = self.items.pop(0) if len(self.items) > 1 else self.items[0]
        if isinstance(item, Exception):
            raise item
        if isinstance(item, STTResult):
            return item
        return STTResult(item, "en", 1.0, "fake", confidence=0.99)


class LocalScript(Script, LocalWhisperSTT):
    def __init__(self, *items):
        Script.__init__(self, *items)

    transcribe = Script.transcribe


class TestPreliminaryExtractionAndSafety(unittest.TestCase):
    def test_extracts_safe_reversible_preliminary_actions_multilingual(self) -> None:
        cases = [
            ("Canopy, open Safari and search for flights", PreliminaryKind.OPEN_APP, "open_app", 'open "Safari"'),
            ("Canopy, सफारी खोलो और मौसम देखो", PreliminaryKind.OPEN_APP, "open_app", 'open "Safari"'),
            ("Canopy, Safari kholo aur flights dekho", PreliminaryKind.OPEN_APP, "open_app", 'open "Safari"'),
            ("Canopy, scroll down and check the third row", PreliminaryKind.SCROLL, "scroll_down", "scroll 640 400 0 -420"),
            ("Canopy, नीचे स्क्रॉल करो और पढ़ो", PreliminaryKind.SCROLL, "scroll_down", "scroll 640 400 0 -420"),
            ("Canopy, show sidebar and find notes", PreliminaryKind.VIEW_NAV, "view_chrome", "menu View 'Show Sidebar'"),
        ]
        for text, kind, intent, raw in cases:
            with self.subTest(text=text):
                res = extract_preliminary_action(text, mode=ExecutionMode.DRIVE, active_app="com.apple.TextEdit")
                self.assertEqual(res.status, PreliminaryStatus.READY)
                assert res.action is not None
                self.assertEqual(res.action.kind, kind)
                self.assertEqual(res.action.intent, intent)
                self.assertEqual(res.action.command.raw, raw)

    def test_focus_waits_and_prescan_is_offered(self) -> None:
        elements = {
            1: AXElement(1, "AXTextField", "Search", (10, 10, 200, 30), enabled=True, focused=False, secure=False),
            2: AXElement(2, "AXTextField", "Password", (10, 50, 200, 30), enabled=True, focused=False, secure=True),
        }
        focus = extract_preliminary_action(
            "Canopy, focus Search and type mysuru",
            mode=ExecutionMode.DRIVE,
            active_app="com.apple.Safari",
            elements=elements,
        )
        # Focusing has no local command, so a partial would need a planner. It waits for the whole request.
        self.assertNotEqual(focus.status, PreliminaryStatus.READY)
        self.assertIsNone(focus.action)

        # Focusing a secure field or password label is strictly refused.
        refused_focus = extract_preliminary_action(
            "Canopy, focus Password and",
            mode=ExecutionMode.DRIVE,
            active_app="com.apple.Safari",
            elements=elements,
        )
        self.assertNotEqual(refused_focus.status, PreliminaryStatus.READY)

        # Read-only lookup on an active app triggers read-only pre-scan.
        prescan = extract_preliminary_action(
            "Canopy, find the total in this window and",
            mode=ExecutionMode.DRIVE,
            active_app="com.apple.Notes",
        )
        self.assertEqual(prescan.status, PreliminaryStatus.READY)
        assert prescan.action is not None
        self.assertEqual(prescan.action.kind, PreliminaryKind.PRE_SCAN)
        self.assertTrue(prescan.action.read_only)
        self.assertEqual(prescan.action.command.kind.value, "inspect")

    def test_refuses_irreversible_destructive_text_modifying_and_approval_intents(self) -> None:
        blocked = [
            "Canopy, delete all my notes",
            "Canopy, remove the selected file",
            "Canopy, send an email to Bob",
            "Canopy, pay 500 rupees on UPI",
            "Canopy, type hello world",
            "Canopy, dictate my address",
            "Canopy, लिखो मेरा नाम",
            "Canopy, create a new blank document",
            "Canopy, save this file",
            "Canopy, click Send",
            "Canopy, press cmd+q",
            "Canopy, open 1Password and",
            "Canopy, open Keychain Access and",
            "Canopy, open Terminal and",
            "Canopy, open it and",
            "Canopy, rm -rf /tmp/test",
        ]
        for text in blocked:
            with self.subTest(text=text):
                res = extract_preliminary_action(text, mode=ExecutionMode.DRIVE, active_app="com.apple.TextEdit")
                self.assertIn(res.status, (PreliminaryStatus.REFUSED, PreliminaryStatus.INCOMPLETE), text)
                self.assertIsNone(res.action, text)

        # Read-only modes and background foreground-activation are also refused.
        for mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE):
            res = extract_preliminary_action("Canopy, open Safari and", mode=mode)
            self.assertEqual(res.status, PreliminaryStatus.REFUSED)
        bg = extract_preliminary_action("Canopy, open Safari and", mode=ExecutionMode.BACKGROUND, active_app="com.apple.TextEdit")
        self.assertEqual(bg.status, PreliminaryStatus.REFUSED)

    def test_stabilization_deduplication_correction_and_speech_timing(self) -> None:
        tracker = PreliminaryTracker(stabilize_count=2, stabilize_ms=200.0)
        tracker.mark_speech_start(1_000_000_000)

        # First un-delimited partial waits to stabilize.
        r1 = tracker.on_partial("Canopy, open Safari", now=1.0)
        self.assertEqual(r1.status, PreliminaryStatus.INCOMPLETE)
        # Second identical prefix stabilizes and dispatches once.
        r2 = tracker.on_partial("Canopy, open Safari", now=1.05)
        self.assertEqual(r2.status, PreliminaryStatus.READY)
        assert r2.action is not None
        tracker.record_receipt(r2.action, verified=True, target_bundle="com.apple.Safari", first_action_ns=1_220_000_000)
        self.assertEqual(tracker.time_to_first_reversible_action_ms(), 220.0)

        # Exact final transcript deduplicates completely.
        exact = tracker.reconcile_final("Canopy, open Safari")
        self.assertTrue(exact.already_satisfied)
        self.assertEqual(exact.remaining_text, "")

        # Multi-step final transcript deduplicates the opening step and preserves remainder.
        multi = tracker.reconcile_final("Canopy, open Safari and search for Mysuru weather")
        self.assertFalse(multi.already_satisfied)
        self.assertEqual(len(multi.deduplicated_actions), 1)
        self.assertEqual(multi.remaining_text, "search for Mysuru weather")

        # Mid-utterance multilingual / English correction cancels & prevents new dispatch.
        for correction in ("Canopy, open Safari, actually open Notes", "Canopy, open Safari, दरअसल Notes खोलो", "Canopy, Safari nahi Chrome kholo"):
            with self.subTest(correction=correction):
                t = PreliminaryTracker(stabilize_count=1)
                first = t.on_partial("Canopy, scroll down and", now=1.0)
                self.assertEqual(first.status, PreliminaryStatus.READY)
                assert first.action is not None
                t.record_receipt(first.action, verified=True, first_action_ns=1_100_000_000)
                corr = t.on_partial(correction, now=1.2)
                self.assertEqual(corr.status, PreliminaryStatus.CORRECTION)
                self.assertTrue(t.cancelled)
                handoff = t.reconcile_final(correction)
                self.assertTrue(handoff.retract_previous)
                self.assertEqual(handoff.opposite_command, "scroll up")


class TestLiveSessionPreliminary(unittest.IsolatedAsyncioTestCase):
    async def test_live_session_partial_dispatch_dedupe_correction_and_stop(self) -> None:
        live = LiveSession(LiveConfig(early_start_min_words=3, preliminary_stabilize_count=2))
        live.start()

        # Unsafe partial refused.
        refused = await live.on_partial_transcript("Canopy, delete all my notes", is_final=False)
        self.assertEqual(refused.kind, "preliminary_refused")

        # Stabilized safe partial dispatches open_app once and records speech-start timing.
        live.preliminary.reset()
        ev1 = await live.on_partial_transcript("Canopy, open Safari", is_final=False)
        self.assertEqual(ev1.kind, "transcript")
        ev2 = await live.on_partial_transcript("Canopy, open Safari and search", is_final=False)
        self.assertEqual(ev2.kind, "early_action")
        self.assertTrue(ev2.data["preliminary"])
        self.assertEqual(ev2.data["commands"], ['open "Safari"'])
        self.assertIsNotNone(ev2.data["speech_to_first_action_ms"])

        # Final transcript hands off remainder with preliminary step deduplicated.
        final_ev = await live.on_partial_transcript("Canopy, open Safari and search for Mysuru", is_final=True)
        self.assertEqual(final_ev.kind, "state")
        self.assertEqual(final_ev.data["deduplicated_preliminary"], ['open "Safari"'])
        self.assertEqual(final_ev.data["remaining_request"], "search for Mysuru")

        # Mid-utterance correction emits preliminary_cancelled and suppresses further partials.
        await live.on_partial_transcript("Canopy, scroll down and", is_final=False)
        corr_ev = await live.on_partial_transcript("Canopy, scroll down, actually scroll up", is_final=False)
        self.assertEqual(corr_ev.kind, "preliminary_cancelled")
        self.assertEqual(corr_ev.data["retract_command"], "scroll up")

        # Mid-utterance Stop cancels preliminary work and halts.
        live.preliminary.reset()
        await live.on_partial_transcript("Canopy, scroll down and", is_final=False)
        stop_ev = await live.on_partial_transcript("Canopy, scroll down, रुक जाओ", is_final=False)
        self.assertEqual(stop_ev.kind, "state")
        self.assertEqual(stop_ev.data["state"], "stopped")
        self.assertEqual(live.state, LiveState.STOPPED)
        self.assertIsNone(live.preliminary.dispatched)


class TestVoiceInputPreliminary(unittest.IsolatedAsyncioTestCase):
    async def test_voice_input_streaming_partial_dispatch_and_final_dedupe(self) -> None:
        live = LiveSession()
        live.start()
        log: list[tuple[str, object]] = []
        speech_starts: list[int] = []

        async def on_prelim(action):
            log.append(("prelim", action.command.raw))
            return True

        async def on_cancel(reason, opposite):
            log.append(("cancel", (reason, opposite)))

        async def on_cmd(text):
            log.append(("command", text))

        async def on_err(msg):
            log.append(("error", msg))

        async def on_stop(msg):
            log.append(("stop", msg))

        voice = VoiceInput(
            live,
            on_command=on_cmd,
            on_interrupt=AsyncMock(),
            on_error=on_err,
            on_stop=on_stop,
            on_early_retract=lambda opp: asyncio.sleep(0),
            on_preliminary=on_prelim,
            on_preliminary_cancel=on_cancel,
            on_speech_start=speech_starts.append,
            preliminary_context=lambda: (ExecutionMode.DRIVE, "com.apple.TextEdit", {}),
            stt=Script("Canopy, open Safari"),
        )
        self.addAsyncCleanup(voice.stop)
        self.assertTrue(voice.start("en"))

        await voice.handle_partial_text("Canopy, delete all files", is_final=False)
        self.assertEqual(log, [])  # Irreversible partial never dispatches.

        await voice.handle_partial_text("Canopy, open Safari and find weather", is_final=False)
        self.assertEqual(log, [("prelim", 'open "Safari"')])
        self.assertEqual(len(speech_starts), 1)

        # Mid-utterance correction cancels preliminary state cleanly.
        await voice.handle_partial_text("Canopy, open Safari, actually open Notes", is_final=False)
        self.assertEqual(log[-1][0], "cancel")

        # Urgent stop during partials halts immediately.
        await voice.handle_partial_text("Canopy, stop", is_final=False)
        self.assertEqual(log[-1][0], "stop")

    async def test_whisper_transcribe_partial_audio_stream_dispatches_and_dedupes(self) -> None:
        class _StreamingSTT:
            def __init__(self) -> None:
                self._partials = [
                    STTResult("Canopy, open", "en", 1.0, "whisper.cpp", partial=True, confidence=0.95),
                    STTResult("Canopy, open Safari", "en", 1.0, "whisper.cpp", partial=True, confidence=0.95),
                    STTResult("Canopy, open Safari and", "en", 1.0, "whisper.cpp", partial=True, confidence=0.95),
                ]

            async def transcribe_partial(self, pcm16, *, sample_rate, language_hint):
                return self._partials.pop(0) if self._partials else None

            async def transcribe(self, pcm16, *, sample_rate, language_hint):
                return STTResult("Canopy, open Safari", "en", 1.0, "whisper.cpp", partial=False, confidence=0.98)

        live = LiveSession()
        live.start()
        prelim_log: list[str] = []
        commands: list[str] = []
        partials: list[str] = []

        async def on_prelim(action):
            prelim_log.append(action.command.raw)
            return True

        voice = VoiceInput(
            live,
            on_command=lambda text: asyncio.sleep(0, result=commands.append(text)),
            on_interrupt=AsyncMock(),
            on_error=lambda _m: asyncio.sleep(0),
            on_partial=lambda t: asyncio.sleep(0, result=partials.append(t)),
            on_early_retract=lambda _o: asyncio.sleep(0),
            on_preliminary=on_prelim,
            on_preliminary_cancel=lambda _r, _o: asyncio.sleep(0),
            preliminary_context=lambda: (ExecutionMode.DRIVE, "com.apple.TextEdit", {}),
            stt=_StreamingSTT(),
            partial_min_ms=60.0,
            partial_interval_ms=80.0,
        )
        self.addAsyncCleanup(voice.stop)
        self.assertTrue(voice.start("en"))

        for seq in range(1, 4):
            voice.feed(seq, NOTE * 4)
            await asyncio.sleep(0.01)

        self.assertEqual(prelim_log, ['open "Safari"'])
        self.assertGreaterEqual(len(partials), 2)

        # Final transcript matches preliminary open Safari -> zero duplicate commands.
        voice.feed(4, QUIET * 26)
        await asyncio.sleep(0.03)
        self.assertEqual(commands, [])


class TestPreliminaryServerAndPlannerDedupe(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started", "voice.observe"]}

    async def ready(self, *items):
        self.stt = LocalScript(*items)
        self.enterContext(patch("canopy_brain.server.route.prepare", return_value=self.stt))
        made = []

        def build(*args, **kwargs):
            made.append(VoiceInput(*args, **kwargs))
            return made[-1]

        with patch("canopy_brain.server.VoiceInput", side_effect=build):
            await self.listen()
        self.voice = made[-1]

    async def settle(self):
        for _ in range(25):
            await asyncio.sleep(0)

    async def test_preliminary_open_app_executes_before_end_and_deduplicates_on_final(self):
        await self.ready("Canopy, open Safari")
        self.feed(1, SPEECH + PAUSE)
        query = await self.read("ax.query")
        self.submit("ax.result", request_id=query.data["request_id"], active_app="com.apple.TextEdit", elements=[])
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual((action["kind"], action["args"]["target"]), ("open", "Safari"))
        self.submit("ax.elements", active_app="com.apple.Safari", elements=[], cmd_id=action["cmd_id"])
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Safari frontmost")
        updated = (await self.read("task.updated")).data
        self.assertEqual(updated["task"]["status"], "completed")
        await self.read("budget.update")

        # End of speech matches preliminary open Safari -> zero duplicate actions.
        self.feed(2, END)
        await self.settle()
        self.assertTrue(self.socket.sent.empty())

        # Verify speech_start -> first_reversible_action milestone was recorded on brain.monotonic.
        samples = self.session.telemetry.samples
        self.assertEqual([s.command for s in samples], ["open", "done"])
        ms = compute_milestone_ms(samples[0], "time_to_first_reversible_action_ms")
        self.assertIsNotNone(ms)
        self.assertGreaterEqual(ms, 0.0)

    async def test_refuses_manipulation_and_drawing_partials_and_commands(self):
        for phrase in (
            "Canopy, draw a circle on the canvas",
            "Canopy, handwrite hello world",
            "Canopy, sketch a diagram",
            "Canopy, cross_drag the note to Finder",
            "Canopy, visual_act click Save",
            "Canopy, right click the file",
            "Canopy, double click the attachment",
            "Canopy, triple click the paragraph",
        ):
            res = extract_preliminary_action(phrase, mode=ExecutionMode.DRIVE, active_app="com.apple.Notes")
            self.assertEqual(res.status, PreliminaryStatus.REFUSED, msg=phrase)
            self.assertIsNone(res.action, msg=phrase)

        for kind in MANIPULATION_STEPS | {CommandKind.TYPE, CommandKind.AX_PRESS, CommandKind.CLICK, CommandKind.DRAG}:
            self.assertFalse(is_reversible_command(Command(kind, kind.value, {})))
        self.assertTrue(is_reversible_command(parse_command('open "Safari"')))
        self.assertTrue(is_reversible_command(parse_command("scroll 640 400 0 -420")))

    async def test_vision_revision_advance_invalidates_prescan_reuse(self):
        self.session.active_app = "com.apple.Notes"
        await self.ready("Canopy, find the total in this window", "Canopy, find the total in this window")
        self.feed(1, SPEECH + PAUSE)
        first_query = await self.read("ax.query")
        self.submit(
            "ax.result",
            request_id=first_query.data["request_id"],
            active_app="com.apple.Notes",
            scope_id="11111111-1111-1111-1111-111111111111",
            scan_status="complete",
            elements=[],
        )
        await self.settle()

        # Simulate continuous vision advancing the picture revision before speech completes.
        # Continue the same utterance (SPEECH + QUIET*26 clears _early_task and exceeds hangover=25).
        async def fake_stream_plan(**kwargs):
            return "ollama:fixture", ['say "42"'], 2.0

        self.session.router.stream_plan = fake_stream_plan  # type: ignore[method-assign]
        self.session.vision.revision += 1
        self.feed(2, SPEECH + QUIET * 26)
        second_query = await self.read("ax.query")
        self.assertNotEqual(second_query.data["request_id"], first_query.data["request_id"])
        self.submit("ax.result", request_id=second_query.data["request_id"], active_app="com.apple.Notes", elements=[])
        await self.read("task.started")
        updated = (await self.read("task.updated")).data
        self.assertEqual(updated["task"]["status"], "handoff")
        await self.read("budget.update")

    async def test_correction_pause_suppresses_preliminary_and_preserves_settled_correction(self):
        live = LiveSession(LiveConfig())
        live.start()
        prelim_calls: list[str] = []
        settled_calls: list[str] = []

        async def fake_on_prelim(_action):
            prelim_calls.append(_action.command.raw)
            return True

        async def fake_on_settled(text, _ctx, _packets):
            settled_calls.append(text)
            return True

        voice = VoiceInput(
            live,
            on_command=lambda _t: asyncio.sleep(0),
            on_interrupt=AsyncMock(),
            on_error=lambda _m: asyncio.sleep(0),
            on_settled=fake_on_settled,
            on_early_retract=lambda _o: asyncio.sleep(0),
            on_preliminary=fake_on_prelim,
            on_preliminary_cancel=lambda _r, _o: asyncio.sleep(0),
            preliminary_context=lambda: (ExecutionMode.DRIVE, "com.apple.TextEdit", {}),
            stt=LocalScript("Canopy, instead open Notes"),
        )
        self.addAsyncCleanup(voice.stop)
        self.assertTrue(voice.start("en"))

        # Even if a preliminary open started from a partial, when on_settled handles a paused correction
        # the preliminary tracker resets and never invokes on_command or duplicates after settled correction.
        assessment = await voice.handle_partial_text("Canopy, open Safari and")
        self.assertEqual(assessment.status, PreliminaryStatus.READY)
        self.assertEqual(prelim_calls, ['open "Safari"'])

        voice._utterance.extend(SPEECH)
        await voice._recognize(bytes(SPEECH), voice._epoch, 0.2, 0.01)
        self.assertEqual(settled_calls, ["Canopy, instead open Notes"])
        self.assertIsNone(voice._preliminary_action)

    async def test_preliminary_prescan_reuses_fresh_window_scan(self):
        self.session.active_app = "com.apple.Notes"
        await self.ready("Canopy, find the total in this window")
        self.feed(1, SPEECH + PAUSE)
        query = await self.read("ax.query")
        self.submit(
            "ax.result",
            request_id=query.data["request_id"],
            active_app="com.apple.Notes",
            scope_id="11111111-1111-1111-1111-111111111111",
            scan_status="complete",
            elements=[],
        )
        await self.settle()
        # Telemetry recorded the read-only pre-scan from speech start.
        self.assertEqual(len(self.session.telemetry.samples), 1)
        self.assertIsNotNone(
            compute_milestone_ms(self.session.telemetry.samples[0], "time_to_first_reversible_action_ms")
        )
        self.assertTrue(self.socket.sent.empty())

    async def start_early_open(self, *items, app="com.apple.TextEdit"):
        await self.ready(*items)
        self.feed(1, SPEECH + PAUSE)
        query = await self.read("ax.query")
        self.submit("ax.result", request_id=query.data["request_id"], active_app=app, elements=[])
        await self.read("task.started")
        return (await self.read("action.execute")).data

    async def finish_open(self, action, app="com.apple.Safari"):
        self.submit("ax.elements", active_app=app, elements=[], cmd_id=action["cmd_id"])
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Frontmost")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        await self.read("budget.update")

    async def drain(self):
        await self.settle()
        events = []
        while not self.socket.sent.empty():
            events.append(self.socket.sent.get_nowait())
        return events

    async def test_pause_before_typing_never_starts_a_planner(self):
        """The user stops for a moment in "focus Search and type mysuru"."""
        self.session.active_app = "com.apple.Safari"
        self.session.update_elements([AXElement(1, "AXTextField", "Search", (0, 0, 200, 30))])
        plan = self.session.router.stream_plan = AsyncMock()
        await self.ready("Canopy, focus Search and", "Canopy, focus Search and type mysuru")
        self.feed(1, SPEECH + PAUSE)
        self.assertEqual(await self.drain(), [])  # No scan, task, model call or no-model message.
        self.assertEqual(self.stt.calls, 1)
        self.feed(2, SPEECH + QUIET * 26)
        # The whole sentence has two commands, which speech already answers without a model.
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        plan.assert_not_awaited()
        self.assertFalse(self.session.tasks)

    async def test_early_words_never_reach_a_planner_or_routine(self):
        """Whatever a partial suggests, the server runs it only as a local command on the fresh window."""
        await self.ready("Canopy, open Safari")
        plan = self.session.router.stream_plan = AsyncMock()
        self.session.routines.get = Mock(side_effect=AssertionError("early words must not start a routine"))
        opened = extract_preliminary_action("Canopy, open Safari", mode=ExecutionMode.DRIVE).action
        for raw in ("focus #1", "show the sidebar", "tidy my desktop"):
            for starts in (lambda: self.voice.on_preliminary(replace(opened, spoken_command=raw)),
                           lambda: self.voice.on_early(raw)):
                with self.subTest(raw=raw):
                    self.assertTrue(await starts())
                    query = await self.read("ax.query")
                    self.submit("ax.result", request_id=query.data["request_id"], active_app="com.apple.TextEdit",
                                scan_status="complete", elements=[])
                    self.assertEqual(await self.drain(), [])
                    self.assertFalse(await self.voice.on_preliminary_settled())  # So the final words still run.
        # The task runner refuses too, if the window changes after the first check.
        self.session.routines.get = Mock(return_value=None)
        outcome = await self.session.run_task("focus #1", early=True)
        self.assertEqual(outcome["task"]["status"], "blocked")
        plan.assert_not_awaited()
        self.assertFalse(self.session.tasks)

    async def test_early_words_start_nothing_when_the_risk_check_is_online(self):
        await self.ready("Canopy, open Safari")
        action = extract_preliminary_action("Canopy, open Safari", mode=ExecutionMode.DRIVE).action
        self.session.decider.backend = "openai"
        self.assertFalse(await self.voice.on_preliminary(action))
        self.assertFalse(await self.voice.on_early("open Safari"))
        self.assertEqual(await self.drain(), [])

    async def test_failed_early_open_does_not_swallow_the_final_request(self):
        await self.ready("Canopy, open Safari")
        self.feed(1, SPEECH + PAUSE)
        early = await self.read("ax.query")
        # The early step was accepted, but its target could not be read, so nothing was sent.
        self.submit("ax.result", request_id=early.data["request_id"], active_app="", elements=[])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.feed(2, END)
        final = await self.read("ax.query")
        self.assertNotEqual(final.data["request_id"], early.data["request_id"])
        self.submit("ax.result", request_id=final.data["request_id"], active_app="com.apple.TextEdit", elements=[])
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual((action["kind"], action["args"]["target"]), ("open", "Safari"))
        await self.finish_open(action)

    async def test_final_words_wait_for_an_early_open_that_is_still_running(self):
        action = await self.start_early_open("Canopy, open Safari")
        self.feed(2, END)
        self.assertEqual([e.type for e in await self.drain()], [])
        await self.finish_open(action)
        self.assertEqual(await self.drain(), [])  # Proven, so it is not sent twice.

    async def test_final_request_scans_again_after_an_early_scan(self):
        self.session.active_app = "com.apple.Notes"
        await self.ready("Canopy, find the total in this window")
        self.feed(1, SPEECH + PAUSE)
        early = await self.read("ax.query")
        self.submit("ax.result", request_id=early.data["request_id"], active_app="com.apple.Notes",
                    scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete", elements=[])
        await self.settle()
        plan = AsyncMock()
        self.session.router.stream_plan = plan  # type: ignore[method-assign]
        # Nothing reported a change, but the window did change. Only a new scan can tell.
        self.feed(2, END)
        final = await self.read("ax.query")
        self.assertNotEqual(final.data["request_id"], early.data["request_id"])
        self.submit("ax.result", request_id=final.data["request_id"], active_app="", elements=[])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        plan.assert_not_awaited()

    async def test_spoken_stop_never_starts_an_undo(self):
        self.session.active_app = "com.apple.TextEdit"
        action = await self.start_early_open("Canopy, scroll down")
        self.assertEqual(action["kind"], "scroll")
        await self.finish_open(action, app="com.apple.TextEdit")
        # The session is idle, with a proven early step that an undo could reverse.
        self.assertIsNotNone(self.voice._preliminary_action.opposite_command)
        events = await self.speak_partial("Canopy, scroll down, stop")
        self.assertEqual([e.type for e in events], ["live.state"])
        self.assertFalse(self.session.mic_authorized)
        self.assertEqual(self.session.live.state, LiveState.STOPPED)

    async def speak_partial(self, text):
        await self.voice.handle_partial_text(text)
        return await self.drain()

    async def test_correction_pause_fences_an_early_open_and_its_undo(self):
        action = await self.start_early_open("Canopy, open Safari")
        self.submit("task.pause")
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data["uncertain"], True)
        # Neither the final words, a late result nor an undo can act in a paused session.
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Late")
        self.feed(2, END)
        await self.voice.on_preliminary_cancel("superseded_by_correction", 'open "TextEdit"')
        await self.voice.on_command("open Safari")
        kinds = [e.type for e in await self.drain()]
        self.assertNotIn("action.execute", kinds)
        self.assertNotIn("ax.query", kinds)
        self.assertNotIn("task.started", kinds)

    async def test_early_words_start_nothing_while_an_approval_is_open_or_without_act(self):
        await self.ready("Canopy, open Safari")
        for change in (
            {"review": object()},
            {"mode": ExecutionMode.GUIDE},
            {"mic_authorized": False},
            {"pending_effect": object()},
        ):
            with self.subTest(change=list(change)), patch.multiple(self.session, **change):
                action = extract_preliminary_action(
                    "Canopy, open Safari", mode=ExecutionMode.DRIVE, active_app="com.apple.TextEdit").action
                self.assertFalse(await self.voice.on_preliminary(action))
                self.assertEqual(await self.drain(), [])

    async def test_stop_during_preliminary_open_cancels_cleanly(self):
        await self.ready("Canopy, open Safari")
        self.feed(1, SPEECH + PAUSE)
        await self.read("ax.query")
        self.submit("live.stop")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.feed(2, END)
        await self.settle()
        self.assertTrue(self.socket.sent.empty())

    async def test_run_live_plan_deduplicates_verified_preliminary_step(self):
        session = BrainSession(
            providers=[ProviderSpec("ollama", "fixture")],
            mode=ExecutionMode.DRIVE,
            drive_consent=True,
        )
        session.active_app = "com.apple.Safari"
        session.scope_id = "11111111-1111-1111-1111-111111111111"
        session.scan_status = "complete"
        session.elements = {
            1: AXElement(1, "AXTextField", "Search", (0, 0, 200, 30), enabled=True, focused=True, secure=False),
        }

        dispatched: list[str] = []

        class FakeDesktop:
            async def execute(self, command, permit):
                dispatched.append(command["line"])
                if command["kind"] == "type":
                    session.observation_id += 1
                    return {
                        "ok": True,
                        "status": "verified",
                        "evidence": "AX selection replacement matched",
                        "dispatch_certainty": "observed_effect",
                    }
                session.observation_id += 1
                return {
                    "ok": True,
                    "status": "verified",
                    "evidence": "Verified",
                    "dispatch_certainty": "observed_effect",
                }

        session.desktop = FakeDesktop()  # type: ignore[assignment]
        # Planner proposes duplicate `open "Safari"` first; run_live_plan blocks it and moves to done/next.
        proposals = iter([
            ('open "Safari"', 5.0),
            ('done "Opened Safari"', 5.0),
        ])

        async def fake_stream_plan(**kwargs):
            line, lat = next(proposals)
            return "ollama:fixture", [line], lat

        from canopy_brain.commands import parse_command

        session.router.stream_plan = fake_stream_plan  # type: ignore[method-assign]
        with patch("canopy_brain.recovery.verify_goal", new=AsyncMock(return_value=(True, 2.0))):
            task = TaskRecord("t1", "open Safari")
            open_cmd = parse_command('open "Safari"')
            assert open_cmd is not None
            prelim_receipt = {
                "action": "open",
                "before": "com.apple.TextEdit",
                "after": "com.apple.Safari",
                "app_before": "com.apple.TextEdit",
                "target": "Safari",
                "fingerprint": open_cmd.fingerprint,
                "evidence": "Safari frontmost",
                "evidence_source": "ax_readback",
            }
            outcome = await run_live_plan(
                session,
                task,
                "open Safari",
                {},
                speech_start_ns=1_000_000,
                preliminary_receipts=[prelim_receipt],
            )
        self.assertEqual(outcome["task"]["status"], "completed")
        self.assertEqual(dispatched, [])  # Never duplicated `open "Safari"`.


class PairedOpenFixture(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": [
        "task.started", "voice.observe", "capture.invalidation", "act.general.v1",
    ]}
    script = ('plan 1 [[],[["app","{objective}",[]],["text","amber",[1]]]] :: open TextEdit',
              'node 2 :: type amber', 'say "Check the field"')
    pause_before_edit = False
    literal = "amber"
    preliminary_app = "TextEdit"
    app_objective = "TextEdit"
    goal = "open TextEdit, type amber"
    initial = dict(active_app="com.apple.Safari", window_id=11, display_id=1, capture_generation=1,
                   scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete", elements=[])
    opened = dict(initial, active_app="com.apple.TextEdit", window_id=22, capture_generation=2,
                  scope_id="33333333-3333-3333-3333-333333333333",
                  elements=[dict(ref=1, label="Body", role="AXTextArea", focused=True)])

    rescanned = dict(opened, capture_generation=3)

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.assertTrue(self.session.general_act)
        self.prompts = []
        self.waiting = asyncio.Event()

        async def respond(request):
            if len(self.prompts) == 1 and self.pause_before_edit:
                self.waiting.set()
                await asyncio.Future()
            content = json.loads(request.content)["messages"][-1]["content"]
            self.prompts.append(content[0]["text"] if isinstance(content, list) else content)
            line = self.script[len(self.prompts) - 1].format(objective=self.app_objective).replace("amber", self.literal)
            return httpx.Response(200, stream=Body(delta(line), DONE))

        self.session.router = AppNotesRouter([parse_provider_spec("ollama:fixture")], budget=self.session.budget,
                                              transport=httpx.MockTransport(respond))
        self.observe = Mock(wraps=self.session.observe_task_plan)
        self.session.observe_task_plan = self.observe

    def share_frontmost_window(self):
        self.initial = dict(self.opened, media_requirement="image_required", screen_authorized=True,
                            window_shared=True, display_scale=2, window_bounds=[0, 0, 800, 600])
        self.opened = dict(self.initial, capture_generation=4)
        self.rescanned = dict(self.initial, capture_generation=6)

    def observation(self, kind, data, **fields):
        if data.get("media_requirement") == "image_required":
            seq = data["capture_generation"]
            self.submit(kind, frame_seq=seq, **fields, **data)
            self.socket.inbox.put_nowait(encode_media_frame(MediaKind.SCREEN_FRAME, b"fixture", seq))
        else:
            self.submit(kind, **fields, **data)

    def edited(self, cmd_id):
        increment = 2 if self.opened.get("media_requirement") == "image_required" else 1
        self.observation("ax.elements", dict(self.opened, capture_generation=self.session.capture_generation + increment),
                         cmd_id=cmd_id)

    async def begin(self, spoken, *, final=None, stop=False, fail=False, refused=False, wrong_app=False,
                    invalid_identity=False, missing_picture=False):
        if spoken:
            stt = LocalScript(f"Canopy, open {self.preliminary_app}", "Canopy, " + self.goal)
            self.enterContext(patch("canopy_brain.server.route.prepare", return_value=stt))
            await self.listen()
            self.feed(1, SPEECH + PAUSE)
            query = await self.read("ax.query")
            self.observation("ax.result", self.initial, request_id=query.data["request_id"])
        else:
            self.submit("ax.elements", **self.initial)
            self.submit("input.text.append", text=self.goal)
        await self.read("task.started")
        if self.pause_before_edit and not spoken:
            await self.read("task.progress")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "open")
        if fail:
            self.submit("action.result", cmd_id=action["cmd_id"], ok=False, verified=False,
                        dispatch_certainty="not_sent", reason="Open failed")
            await self.read("task.updated")
            await self.read("budget.update")
            self.feed(2, SPEECH + QUIET * 26)
            query = await self.read("ax.query")
            self.observation("ax.result", self.initial, request_id=query.data["request_id"])
            await self.read("task.started")
            return action["cmd_id"]
        if missing_picture:
            self.submit("ax.elements", cmd_id=action["cmd_id"], **self.opened)
        else:
            self.observation("ax.elements", self.opened, cmd_id=action["cmd_id"])
        bundle = "com.apple.Safari" if wrong_app else self.opened["active_app"]
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                    evidence=f"Frontmost application verified: {bundle} (current Space=visible, minimized=no)")
        if spoken:
            self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
            await self.read("budget.update")
            self.feed(2, SPEECH + QUIET * 26)
            if refused or wrong_app or invalid_identity or missing_picture:
                self.assertEqual((await self.read("error")).data["code"], "voice_feedback" if refused else "voice_error")
                return
            query = await self.read("ax.query")
            if stop:
                self.submit("live.stop")
                self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
                await self.read("live.state")
                return
            self.observation("ax.result", final or self.rescanned, request_id=query.data["request_id"])
            if not final:
                await self.read("task.started")
        return action["cmd_id"]


@unittest.skipUnless(importlib.util.find_spec("cryptography"), "install checkpoints extra")
class TestDurableOpen(PairedOpenFixture):
    options = dict(PairedOpenFixture.options, confirmations=True, revoked_tasks=[],
                   capabilities=[*PairedOpenFixture.options["capabilities"], "task.progress"])
    literal = "Friday"
    goal = "open TextEdit, type Friday"
    pause_before_edit = True

    async def resume_open(self, spoken):
        db = Path(self.enterContext(tempfile.TemporaryDirectory())) / "pause.db"
        self.server.checkpoints = CheckpointStore(db, "test-owner")
        original = await self.begin(spoken)
        progress = (await self.read("task.progress")).data
        self.assertEqual([s["done"] for s in progress["steps"]], [True, False])
        await asyncio.wait_for(self.waiting.wait(), 2)
        self.submit("task.pause")
        await self.read("task.pausing")
        paused = (await self.read("task.paused")).data
        self.assertEqual(paused, dict(resume_id=progress["id"], uncertain=False))
        expected = input_identity(self.initial["active_app"], self.initial["window_id"],
                                  parse_command("open TextEdit"), None, {})
        task = next(reversed(self.session.tasks.values()))
        self.assertEqual(task.verified_inputs, [expected])
        self.assertEqual([r["action"] for r in task.verified_prefix], ["open"])
        self.assertNotIn("effect_identity", task.verified_prefix[0])
        self.assertNotIn(original, str(task.verified_prefix))

        await self.disconnect()
        self.server.checkpoints = CheckpointStore(db, "test-owner")
        self.socket = Socket()
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        nonce = "voice-resume-session"
        self.socket.inbox.put_nowait(Envelope("session.create", dict(
            self.options, owner_nonce=nonce, owner_proof=make_owner_proof("test-owner", nonce))).to_json())
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        self.session.router = AppNotesRouter([parse_provider_spec("ollama:fixture")], budget=self.session.budget)
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("ollama:fixture", ["type Sunday"], 1), ("ollama:fixture", ['say "Check the field"'], 1)])
        self.observation("ax.elements", self.opened)
        self.submit("task.resume", text="resume", resume_id=progress["id"], correction="Actually, use Sunday",
                    spoken_takeover=spoken, confirmed=False)
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        self.observation("ax.elements", self.rescanned, cmd_id=inspect["cmd_id"])
        self.submit("action.result", cmd_id=inspect["cmd_id"], ok=True, verified=True, evidence="Inspected")
        revised = (await self.read("task.progress")).data
        self.assertEqual([(s["request"], s["done"]) for s in revised["steps"]],
                         [("open TextEdit", True), ("type Sunday", False)])
        restored = self.session.tasks[task.task_id]
        self.assertEqual(restored.restored_effects, [fingerprint(expected[0])])
        edit = (await self.read("action.execute")).data
        self.assertEqual(edit["kind"], "type")
        self.assertEqual(edit["args"], {"text": "Sunday", "review": "required"})
        self.edited(edit["cmd_id"])
        self.submit("action.result", cmd_id=edit["cmd_id"], ok=True, verified=True,
                    evidence="AX selection replacement matched")
        self.assertTrue(all(s["done"] for s in (await self.read("task.progress")).data["steps"]))
        await self.read("task.updated")
        self.assertIsNone(self.server.checkpoints.take(progress["id"], True))

    async def test_typed_resume(self):
        await self.resume_open(False)

    async def test_picture_resume(self):
        self.share_frontmost_window()
        await self.resume_open(True)

    async def test_spoken_resume(self):
        await self.resume_open(True)


class TestPairedOpen(PairedOpenFixture):
    async def check_open(self, spoken):
        key = await self.begin(spoken)
        edit = (await self.read("action.execute")).data
        self.assertEqual(edit["kind"], "type")
        self.assertEqual(edit["args"]["text"], "amber")
        self.assertNotEqual(edit["cmd_id"], key)
        self.edited(edit["cmd_id"])
        self.submit("action.result", cmd_id=edit["cmd_id"], ok=True, verified=True,
                    evidence="AX selection replacement matched")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual([step["state"] for step in task["steps"]], ["verified", "verified"], task)
        self.assertNotIn(key, str(self.prompts))
        self.assertNotIn(key, str(self.session.tasks[task["task_id"]].verified_prefix))
        prefix = json.loads(self.prompts[1])["task_plan"]
        self.assertEqual(prefix["registry_actions"], [[1, "open"]])
        self.assertEqual(prefix["steps"], [["app", self.app_objective, []], ["text", "amber", [1]]])
        self.assertEqual(prefix["effects"], [[1, "app", 1]])
        self.assertEqual(prefix["ready"], [2])
        self.assertTrue(any(plan and plan.plan_revision == prefix["plan_revision"]
                            and [[n.output, n.objective, list(n.needs)] for n in plan.steps] == prefix["steps"]
                            and [result.cmd_id for result in plan.results] == [key, edit["cmd_id"]]
                            for (_, plan, _), _ in self.observe.call_args_list))

    async def assert_changed_target(self, **changes):
        await self.begin(True, final=dict(self.rescanned, **changes))
        await self.read("task.started")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.assertFalse(self.prompts)

    async def test_changed_window(self):
        await self.assert_changed_target(window_id=23)

    async def reject_identity(self, identity):
        with patch("canopy_brain.server.input_identity", return_value=identity) as capture:
            await self.begin(True, invalid_identity=True)
        capture.assert_called_once()
        self.assertEqual(capture.call_args.args[:2], ("com.apple.Safari", 11))
        self.assertFalse(self.prompts)
        self.assertFalse(next(reversed(self.session.tasks.values())).verified_inputs)

    async def test_missing_identity(self):
        await self.reject_identity(None)

    async def test_changed_identity_source(self):
        await self.reject_identity(input_identity("com.apple.TextEdit", 22, parse_command("open TextEdit"), None, {}))

    async def test_changed_identity_command(self):
        await self.reject_identity(input_identity("com.apple.Safari", 11, parse_command("open Finder"), None, {}))

    async def test_mismatched_native_readback(self):
        await self.begin(True, wrong_app=True)
        self.assertFalse(self.prompts)

    async def test_changed_editor(self):
        await self.assert_changed_target(elements=[dict(ref=1, label="Other", role="AXTextArea", focused=True)])

    async def test_changed_scope(self):
        await self.assert_changed_target(scope_id="22222222-2222-2222-2222-222222222222")

    async def test_picture_open(self):
        self.share_frontmost_window()
        await self.check_open(True)

    async def test_picture_missing_readback_frame(self):
        self.share_frontmost_window()
        await self.begin(True, missing_picture=True)
        self.assertFalse(self.prompts)

    async def test_picture_short_generation(self):
        self.share_frontmost_window()
        await self.assert_changed_target(capture_generation=5)

    async def test_picture_skipped_generation(self):
        self.share_frontmost_window()
        await self.assert_changed_target(capture_generation=7)

    async def test_picture_changed_window(self):
        self.share_frontmost_window()
        await self.assert_changed_target(window_id=23)

    async def test_picture_to_ax(self):
        self.share_frontmost_window()
        await self.assert_changed_target(media_requirement="ax_sufficient")

    async def test_ax_to_picture(self):
        await self.assert_changed_target(media_requirement="image_required", screen_authorized=True,
                                         window_shared=True, display_scale=2, window_bounds=[0, 0, 800, 600])

    async def test_changed_display(self):
        await self.assert_changed_target(display_id=2)

    async def test_reused_generation(self):
        await self.assert_changed_target(capture_generation=2)

    async def test_skipped_generation(self):
        await self.assert_changed_target(capture_generation=4)

    async def test_missing_generation(self):
        await self.assert_changed_target(capture_generation=None)

    async def test_stale_scan(self):
        await self.begin(True, final=dict(self.opened, capture_generation=1))
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.assertFalse(self.prompts)

    async def test_stop_during_final_scan(self):
        await self.begin(True, stop=True)
        self.assertFalse(self.prompts)

    async def test_failed_open_has_no_credit(self):
        failed = await self.begin(True, fail=True)
        retry = (await self.read("action.execute")).data
        self.assertEqual(retry["kind"], "open")
        self.assertNotEqual(failed, retry["cmd_id"])
        self.assertFalse(next(reversed(self.session.tasks.values())).verified_prefix)

    async def test_compound_remains_refused(self):
        self.goal = "open TextEdit then type amber"
        await self.begin(True, refused=True)
        self.assertFalse(self.prompts)

    async def test_incidental_open_cannot_verify_a_combined_clause(self):
        self.goal = "open TextEdit to type amber"
        await self.begin(True)
        edit = (await self.read("action.execute")).data
        self.assertEqual(edit["kind"], "type")
        self.assertNotIn("task_plan", json.loads(self.prompts[1]))
        self.assertFalse(next(reversed(self.session.tasks.values())).verified_prefix)
        self.assertFalse(next(reversed(self.session.tasks.values())).verified_inputs)

    async def test_typed_full_open_clause(self):
        self.app_objective = "open TextEdit"
        await self.check_open(False)

    async def test_spoken_full_open_clause(self):
        self.app_objective = "open TextEdit"
        await self.check_open(True)

    async def test_typed_open(self):
        await self.check_open(False)

    async def test_spoken_preliminary_open(self):
        await self.check_open(True)


class TestPreliminaryTelemetryMilestone(unittest.TestCase):
    def test_speech_start_to_first_reversible_action_groups_by_utterance(self) -> None:
        rec = TelemetryRecorder()
        t1 = rec.samples
        from canopy_brain.telemetry import AttemptTrace

        prelim = AttemptTrace(goal_id="prelim_1", revision=1, attempt_id="a1", route="instant")
        prelim.mark("speech_start", monotonic_ns=1_000_000_000)
        prelim.mark("admission", monotonic_ns=1_100_000_000)
        prelim.mark("snapshot_readiness", monotonic_ns=1_100_000_000)
        prelim.mark("local_authorization", monotonic_ns=1_100_000_000)
        prelim.mark("native_commit", monotonic_ns=1_100_000_000)
        prelim.mark("observed_effect", monotonic_ns=1_250_000_000)
        prelim.mark("first_reversible_action", monotonic_ns=1_250_000_000)
        prelim.mark("visible_response", monotonic_ns=1_260_000_000)
        rec.finalize_trace(prelim, cmd_id="0001", command="open", mode="drive", provider="instant:local", ok=True)

        later = AttemptTrace(goal_id="task_2", revision=2, attempt_id="a2", route="planner:ollama")
        later.mark("speech_start", monotonic_ns=1_000_000_000)
        later.mark("admission", monotonic_ns=1_800_000_000)
        later.mark("observed_effect", monotonic_ns=2_200_000_000)
        later.mark("first_reversible_action", monotonic_ns=2_200_000_000)
        later.mark("visible_response", monotonic_ns=2_220_000_000)
        rec.finalize_trace(later, cmd_id="0002", command="scroll", mode="drive", provider="ollama", ok=True)

        report = rec.replay_report()
        stat = report["milestones"]["time_to_first_reversible_action_ms"]
        self.assertEqual(stat["sample_count"], 1)
        self.assertEqual(stat["p50_ms"], 250.0)
        # end_to_end_ms continues to measure from admission (160ms for prelim, not 260ms).
        self.assertEqual(t1[0].total_ms, 160.0)


if __name__ == "__main__":
    unittest.main()
