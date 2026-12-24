"""Offline Mac adapter with independent target state, observation and delivery faults."""

import asyncio
import json
from pathlib import Path
import unittest
from time import monotonic
from unittest.mock import patch

from canopy_brain.audio.utterance import EndpointState, UtteranceTracker
from canopy_brain.capture import DisplayLayout, FrameRingBuffer
from canopy_brain.decider import DecisionEngine, DecisionKind
from canopy_brain.dispatch import DispatchCertainty as Certainty
from canopy_brain.live import DispatchResult, LiveSession, Observation, Subgoal, Target
from canopy_brain.multilingual import route_multilingual_command
from canopy_brain.pointer import PointerResult, TargetRefusal, TargetResolver
from canopy_brain.protocol import AXElement, DisplayInfo, ExecutionMode

MOVE = Subgoal("place", "move_window", "browser", "middle")
SEARCH = Subgoal("lookup", "search", "browser", "Mysuru {date}")
NOTE = Subgoal("save", "create_note", "notes", "Mysuru {date}: {result}", creates=True, source="lookup")
DEPARTURES = {"Mysuru tomorrow": "07:10, 08:15", "Mysuru Friday": "06:05, 09:00"}


class Mac:
    def __init__(self):
        self.seq = 0
        self.profiles = ["Work#1", "Work#2"]
        self.notes = []
        self.windows = {}
        self.searches = {}
        self.inputs = []
        self.prepared = []
        self.uploads = []
        self.lost = set()
        self.disabled_until = 0
        self.wrong_ack = False
        self.blocked = False
        self.frame_seq = None

    async def observe(self, step, after):
        self.seq += 1
        if step.scope == "notes":
            targets = (Target("Notes/On My Mac", tuple(self.notes)),)
        else:
            values = self.windows if step.operation == "move_window" else self.searches
            targets = tuple(Target(p, (values.get(p, ""),), self.seq > self.disabled_until,
                                   DEPARTURES.get(self.searches.get(p), "")) for p in self.profiles)
        ack = "unrelated" if self.wrong_ack else after.id if after else None
        return Observation(self.seq, targets, ack, blocked=self.blocked, frame_seq=self.frame_seq)

    async def prepare(self, attempt, frame):
        self.prepared.append(attempt)
        if frame:
            self.uploads.append(frame.seq)
        return True

    async def dispatch(self, attempt):
        assert attempt.observation == self.seq
        self.inputs.append(attempt)
        step = attempt.step
        if step.operation == "move_window":
            self.windows[attempt.target] = step.expected
        elif step.operation == "search":
            self.searches[attempt.target] = step.expected
        elif step.operation == "create_note":
            self.notes.append(step.expected)
        else:
            raise AssertionError("Unsupported operation")
        if step.effect_id in self.lost:
            raise TimeoutError("Acknowledgement dropped after input")
        return DispatchResult(Certainty.OBSERVED_EFFECT)


def session():
    live = LiveSession()
    live.start()
    return live


class LiveLoopTests(unittest.IsolatedAsyncioTestCase):
    async def test_profile_search_correct_save_and_reconcile(self):
        for phrase in ("Actually, use Friday", "शुक्रवार का कर दो", "Friday ka kar do"):
            with self.subTest(phrase=phrase):
                live, mac = session(), Mac()
                goal = live.begin_goal([MOVE, SEARCH, NOTE], date="tomorrow")
                self.assertEqual((await goal.run(mac)).kind, "ambiguous_target")
                self.assertFalse(mac.inputs)
                goal.choose("browser", "Work#2")
                mac.lost.add("save")
                prepare = mac.prepare

                async def correct_during_inference(attempt, frame):
                    if attempt.step.creates and attempt.revision == 1:
                        self.assertEqual(list(goal.verified), ["place", "lookup"])
                        await live.on_partial_transcript(phrase)
                        self.assertEqual(goal.date, "tomorrow")
                        event = await live.on_partial_transcript(phrase, is_final=True)
                        self.assertEqual(event.data["verified"], ["place"])
                        self.assertEqual(event.data["remaining"], ["lookup", "save"])
                    return await prepare(attempt, frame)

                mac.prepare = correct_during_inference
                self.assertEqual((await goal.run(mac)).kind, "paused")
                self.assertEqual((await goal.run(mac)).kind, "paused")
                self.assertEqual(len(mac.inputs), 2)
                self.assertEqual((await goal.resume(mac)).kind, "completed")
                self.assertEqual([a.step.expected for a in mac.inputs],
                                 ["middle", "Mysuru tomorrow", "Mysuru Friday", "Mysuru Friday: 06:05, 09:00"])
                self.assertEqual(mac.windows, {"Work#2": "middle"})
                self.assertEqual(mac.searches, {"Work#2": "Mysuru Friday"})
                self.assertEqual(goal.revision, 2)
                self.assertEqual(list(goal.verified), ["place", "lookup", "save"])
                self.assertIsNone(goal.pending)
                await goal.run(mac)
                self.assertEqual(mac.notes, ["Mysuru Friday: 06:05, 09:00"])
                event = await live.on_partial_transcript("Actually use Saturday", is_final=True)
                self.assertEqual(event.kind, "review_required")
                self.assertEqual((await goal.resume(mac)).kind, "review_required")
                self.assertEqual(len(mac.inputs), 4)

    async def test_existing_note_and_duplicates(self):
        expected = "Mysuru Friday: 06:05, 09:00"
        for notes, status in (([expected], "completed"), ([expected] * 2, "ambiguous_effect"),
                              (["Different content"], "review_required")):
            live, mac = session(), Mac()
            mac.notes = notes.copy()
            mac.profiles = ["Work"]
            mac.searches["Work"] = "Mysuru Friday"
            goal = live.begin_goal([SEARCH, NOTE], date="Friday")
            self.assertEqual((await goal.run(mac)).kind, status)
            self.assertEqual(mac.inputs, [])

    async def test_lost_ack_rechecks_only_exact_attempt_before_resume(self):
        live, mac = session(), Mac()
        mac.profiles = ["Work"]
        mac.wrong_ack = True
        mac.lost.add("place")
        goal = live.begin_goal([MOVE, SEARCH], date="Friday")
        for _ in range(2):
            self.assertEqual((await goal.run(mac)).kind, "reconcile")
            self.assertFalse(goal.verified)
            self.assertEqual(len(mac.inputs), 1)
        mac.wrong_ack = False
        self.assertEqual((await goal.run(mac)).kind, "reconciled")
        self.assertEqual(len(mac.inputs), 1)
        self.assertEqual((await goal.run(mac)).kind, "completed")
        self.assertEqual(len(mac.inputs), 2)

    async def test_no_readback_never_replays_even_on_retryable(self):
        for certainty in (Certainty.POSSIBLY_SENT, Certainty.OBSERVED_EFFECT):
            live, mac = session(), Mac()
            mac.profiles = ["Work"]

            async def no_effect(attempt):
                mac.inputs.append(attempt)
                return DispatchResult(certainty, retryable=True)

            mac.dispatch = no_effect
            goal = live.begin_goal([MOVE])
            self.assertEqual((await goal.run(mac)).kind, "reconcile")
            self.assertEqual(mac.seq, 4)
            self.assertEqual((await goal.run(mac)).kind, "reconcile")
            self.assertEqual(len(mac.inputs), 1)
            self.assertFalse(goal.verified)

    async def test_correction_while_note_in_flight_requires_review(self):
        live, mac = session(), Mac()
        mac.profiles = ["Work"]
        original = mac.dispatch

        async def correct(attempt):
            result = await original(attempt)
            if attempt.step.creates:
                await live.on_partial_transcript("शुक्रवार का कर दो", is_final=True)
                return DispatchResult(Certainty.POSSIBLY_SENT)
            return result

        mac.dispatch = correct
        goal = live.begin_goal([SEARCH, NOTE], date="tomorrow")
        self.assertEqual((await goal.run(mac)).kind, "paused")
        self.assertEqual((await goal.resume(mac)).kind, "review_required")
        self.assertEqual((await goal.run(mac)).kind, "review_required")
        self.assertEqual(mac.notes, ["Mysuru tomorrow: 07:10, 08:15"])

    async def test_only_proven_not_sent_retries_twice_with_fresh_binding(self):
        live, mac = session(), Mac()
        mac.profiles = ["Work"]
        mac.disabled_until = 2

        async def reject(attempt):
            return DispatchResult(Certainty.NOT_SENT, retryable=True)

        mac.dispatch = reject
        goal = live.begin_goal([MOVE])
        self.assertEqual((await goal.run(mac)).kind, "not_sent")
        self.assertEqual((await goal.run(mac)).kind, "not_sent")
        self.assertEqual([a.observation for a in mac.prepared], [3, 4, 5])
        self.assertEqual(len({a.id for a in mac.prepared}), 3)
        self.assertFalse(goal.verified)

    async def test_stop_or_partial_during_planning_prevents_input(self):
        for stop in (False, True):
            live, mac = session(), Mac()
            mac.profiles = ["Work"]

            async def interrupt(attempt, frame):
                if stop:
                    live.stop()
                else:
                    await live.on_partial_transcript("Actually use")
                return True

            mac.prepare = interrupt
            goal = live.begin_goal([MOVE])
            self.assertEqual((await goal.run(mac)).kind, "paused")
            self.assertFalse(mac.inputs)

    async def test_cancelled_dispatch_can_only_reconcile_after_restart(self):
        live, mac = session(), Mac()
        mac.profiles = ["Work"]
        original = mac.dispatch

        async def stop_during_input(attempt):
            await original(attempt)
            live.stop()
            raise asyncio.CancelledError

        mac.dispatch = stop_during_input
        goal = live.begin_goal([MOVE, SEARCH], date="Friday")
        with self.assertRaises(asyncio.CancelledError):
            await goal.run(mac)
        self.assertIsNotNone(goal.pending)
        self.assertEqual((await goal.run(mac)).kind, "paused")
        live.start()
        self.assertEqual((await goal.run(mac)).kind, "reconciled")
        self.assertEqual((await goal.run(mac)).kind, "paused")
        self.assertEqual(len(mac.inputs), 1)
        self.assertFalse(mac.searches)

    async def test_stale_frame_cannot_support_dispatch(self):
        live, mac = session(), Mac()
        mac.profiles = ["Work"]
        mac.frame_seq = 1
        live.observe_frame(1, b"old")
        live.observe_frame(2, b"new")
        self.assertEqual((await live.begin_goal([MOVE]).run(mac)).kind, "unavailable")
        self.assertFalse(mac.uploads)
        self.assertFalse(mac.inputs)

    async def test_settle_deadline(self):
        live, mac = session(), Mac()
        live.config.settle_timeout_s = 0.01

        async def stalled(step, after):
            await asyncio.Event().wait()

        mac.observe = stalled
        self.assertEqual((await live.begin_goal([MOVE]).run(mac)).kind, "unavailable")
        self.assertFalse(mac.inputs)

    def test_correction_grammar_rejects_ambiguity(self):
        tracker = UtteranceTracker()
        for text in ("Friday का कर दो", "शुक्रवार का कर दो", "Use Friday instead", "shukrawar ko karo"):
            self.assertEqual(route_multilingual_command(text).target, "Friday")
            decision = tracker.on_final(text)
            self.assertEqual(decision.state, EndpointState.CORRECTION_NEEDED)
            self.assertEqual(decision.replacement_date, "Friday")
        for text in ("Friday or Saturday", "use Friday and delete", "Don't use Friday", "Friday?"):
            self.assertIsNone(tracker.on_final(text).replacement_date)


def pixels(banner, dialog=False):
    frame = bytearray(32 * 32)
    frame[:64] = bytes([banner]) * 64
    if dialog:
        frame[16 * 32 + 16] = 255
    return dict(width_px=32, height_px=32, luma=bytes(frame), banner_regions=((0, 0, 32, 2),))


class CaptureTests(unittest.IsolatedAsyncioTestCase):
    async def test_decider_uses_material_revision_over_raw_frame_count(self):
        decider = DecisionEngine()
        context = dict(plan_frame_seq=1, current_frame_seq=100,
                       plan_material_revision=7, current_material_revision=7)
        self.assertFalse((await decider.decide(DecisionKind.IS_PLAN_STALE, context)).answer)
        context["current_material_revision"] = 8
        self.assertTrue((await decider.decide(DecisionKind.IS_PLAN_STALE, context)).answer)
        self.assertFalse((await decider.decide(DecisionKind.IS_STEP_DONE, {"ok": True})).answer)

    def test_material_regions_and_focus_override_banner(self):
        ring = FrameRingBuffer(min_interval_s=0)
        ring.push(seq=1, jpeg=b"start", **pixels(0))
        before = ring.revision
        self.assertIsNone(ring.push(seq=2, jpeg=b"animation", **pixels(40)))
        self.assertIsNone(ring.push(seq=3, jpeg=b"reencoded", **pixels(40)))
        self.assertEqual((ring.dropped_banner, ring.dropped_unchanged), (1, 1))
        self.assertEqual(ring.revision, before)
        dialog = ring.push(seq=4, jpeg=b"dialog", **pixels(60, True))
        self.assertIn((16, 16, 2, 2), dialog.changed_regions)
        self.assertGreater(dialog.revision, before)
        for seq, change in enumerate(({"focus": "address"}, {"navigation": "/new"}, {"modal": "sheet"}), 5):
            self.assertIsNotNone(ring.push(seq=seq, jpeg=b"dialog", **pixels(60, True), **change))

    def test_learned_motion_and_rate_limited_material_invalidation(self):
        ring = FrameRingBuffer(min_interval_s=1)
        for seq in range(1, 5):
            metadata = pixels(seq * 20)
            del metadata["banner_regions"]
            ring.push(seq=seq, ts=seq, jpeg=bytes([seq]), **metadata)
        self.assertEqual(ring.dropped_banner, 2)
        revision = ring.revision
        ring.push(seq=5, ts=4.1, jpeg=b"first", **pixels(100, True))
        self.assertIsNone(ring.push(seq=6, ts=4.2, jpeg=b"second", **pixels(120)))
        self.assertGreater(ring.revision, revision + 1)
        self.assertEqual(ring.dropped_rate_limited, 1)

    def test_generation_change_rejects_late_pixels_even_at_higher_seq(self):
        ring = FrameRingBuffer()
        ring.push(seq=8, jpeg=b"old", generation=4)
        current = ring.push(seq=1, jpeg=b"new", generation=5)
        self.assertEqual(current.generation, 5)
        self.assertIsNone(ring.push(seq=20, jpeg=b"old", generation=4))
        self.assertEqual(ring.recent(), [current])

    def test_banner_does_not_starve_pending_dialog(self):
        ring = FrameRingBuffer(min_interval_s=1)
        ring.push(seq=1, jpeg=b"first", ts=0, **pixels(0))
        self.assertIsNone(ring.push(seq=2, jpeg=b"dialog", ts=.1, **pixels(1, True)))
        frame = ring.push(seq=3, jpeg=b"next", ts=1, **pixels(2, True))
        self.assertIn((16, 16, 2, 2), frame.changed_regions)

    def test_bounded_retention_mask_and_clear(self):
        ring = FrameRingBuffer(max_frames=3, max_bytes=8, min_interval_s=0)
        for seq in range(10):
            ring.push(seq=seq, jpeg=bytes([seq]) * 4)
        self.assertEqual([f.seq for f in ring.recent()], [8, 9])
        sensitive = ((0, 0, 3, 3),)
        frame = ring.push(seq=10, jpeg=b"secret", sensitive_regions=sensitive)
        self.assertEqual(frame.sensitive_regions, sensitive)
        self.assertFalse(frame.jpeg)
        self.assertIsNone(ring.get_by_seq(9))
        self.assertIsNone(ring.push(seq=9, jpeg=b"late"))
        ring.clear()
        self.assertIsNone(ring.latest)

    async def test_banner_during_inference_vs_pixel_only_dialog(self):
        for dialog in (True, False):
            live, mac = session(), Mac()
            mac.profiles = ["Work"]
            mac.frame_seq = 1
            self.assertTrue(live.observe_frame(1, b"current", **pixels(0)))
            prepare = mac.prepare

            async def change(attempt, frame):
                await prepare(attempt, frame)
                self.assertFalse(live.observe_frame(2, b"changed", **pixels(30)))
                mac.frame_seq = 2
                if dialog:
                    self.assertTrue(live.observe_frame(3, b"dialog", **pixels(40, True)))
                    mac.blocked = True
                return True

            mac.prepare = change
            outcome = await live.begin_goal([MOVE]).run(mac)
            self.assertEqual(mac.uploads, [1])
            self.assertEqual(outcome.kind, "blocked" if dialog else "completed")
            self.assertEqual(len(mac.inputs), 0 if dialog else 1)
            live.stop()
            self.assertIsNone(live.frames.latest)

    async def test_no_upload_when_redacted_or_repeated(self):
        live, mac = session(), Mac()
        mac.profiles = ["Work"]
        mac.frame_seq = 1
        live.observe_frame(1, b"secret", sensitive_regions=((0, 0, 3, 3),))
        await live.begin_goal([MOVE]).run(mac)
        self.assertEqual(mac.uploads, [])
        mac.frame_seq = 2
        live.observe_frame(2, b"safe")
        await live.begin_goal([SEARCH, NOTE], date="Friday").run(mac)
        self.assertEqual(mac.uploads, [2])


class Visual:
    def __init__(self):
        self.calls = 0

    async def locate(self, description, jpeg):
        self.calls += 1
        return PointerResult("click", 40, 20, confidence=0.9)


class GroundingTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.layout = DisplayLayout([DisplayInfo(1, 1000, 700, 1), DisplayInfo(2, 800, 600, 2, (-800, -100))])
        self.visual = Visual()
        self.resolver = TargetResolver(pointer_client=self.visual)
        self.capture = dict(layout=self.layout, display_id=2, size_px=(200, 100),
                            crop_px=(20, 60), frame_jpeg=b"authorized", frame_monotonic=monotonic())
        self.ax = AXElement(7, "AXButton", "Search", (-790, -80, 40, 40))

    def test_half_open_seams_crop_rotation_and_inverse(self):
        layout = self.layout
        self.assertEqual(layout.display_for_point(0, 100).id, 1)
        self.assertEqual(layout.display_for_point(-0.1, 100).id, 2)
        self.assertEqual(layout.point_to_pixel(-770, -60, display_id=2), (60, 80))
        self.assertEqual(layout.capture_to_point(.2, .2, display_id=2, size_px=(200, 100),
                                                crop_px=(20, 60), normalized=True), (-770, -60))
        self.assertEqual(layout.capture_to_point(0, 0, display_id=2, size_px=(200, 100),
                                                rotation=90), (-750.5, -100))
        with self.assertRaises(ValueError):
            layout.get(99)
        with self.assertRaises(ValueError):
            layout.capture_to_point(200, 20, display_id=2, size_px=(200, 100))

    async def test_guide_only_even_at_previous_ax_coordinate(self):
        bound = await self.resolver.find("Search", elements=[self.ax], **self.capture)
        self.assertFalse(bound.guide_only)
        self.assertTrue(self.resolver.is_coordinate_grounded(-770, -60))
        candidate = await self.resolver.find("Search", elements=[], **self.capture)
        self.assertEqual((candidate.x, candidate.y), (-770, -60))
        self.assertTrue(candidate.guide_only)
        self.assertFalse(self.resolver.is_coordinate_grounded(candidate.x, candidate.y))
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND, ExecutionMode.DRY_RUN):
            self.assertIsNone(await self.resolver.find("Search", elements=[], mode=mode, **self.capture))
        self.assertEqual(self.visual.calls, 1)
        with self.assertRaises(ValueError):
            PointerResult("click", 40, 20).to_command_line()

    async def test_ambiguous_secure_and_wrong_display_never_fall_back(self):
        other = AXElement(8, "AXButton", "Search", (0, 0, 20, 10))
        for elements in ([self.ax, other], [other], [AXElement(4, "AXSecureTextField", "Secret",
                                                               (0, 0, 20, 10), secure=True)]):
            self.assertIsNone(await self.resolver.find("Search", elements=elements, **self.capture))
        self.assertEqual(self.visual.calls, 0)

    async def test_exact_names_and_fresh_pictures_only(self):
        for label in ("Search", "खोजें"):
            el = AXElement(7, "AXButton", label, (10, 20, 40, 40))
            self.assertEqual((await self.resolver.find(label, elements=[el])).element_ref, 7)
            self.assertIsNone(await self.resolver.find(label, elements=[el, el]))
            self.assertEqual(self.resolver.refusal, TargetRefusal.AMBIGUOUS)
            self.assertFalse(self.resolver.is_coordinate_grounded(30, 40))
        similar = AXElement(8, "AXButton", "Sеarch", (10, 20, 40, 40))  # Cyrillic e
        self.assertIsNone(await self.resolver.find("Search", elements=[self.ax, similar], **self.capture))
        self.assertEqual(self.resolver.refusal, TargetRefusal.LOOK_ALIKE)
        for stamp in (None, monotonic() - 2, monotonic() + 10):
            self.capture["frame_monotonic"] = stamp
            self.assertIsNone(await self.resolver.find("Search", elements=[], **self.capture))
            self.assertEqual(self.resolver.refusal, TargetRefusal.STALE)
        self.assertEqual(self.visual.calls, 0)

    async def test_shared_look_alikes(self):
        path = Path(__file__).parent / "fixtures" / "target-lookalikes.json"
        pairs = json.loads(path.read_text(encoding="utf-8"))
        self.assertGreaterEqual(len(pairs), 15)
        for left, right in pairs:
            for label, competitor in ((left, right), (right, left)):
                elements = [AXElement(7, "AXButton", label, (-790, -80, 40, 40)),
                            AXElement(8, "AXButton", competitor, (-740, -80, 40, 40))]
                for scan in (elements, elements[::-1]):
                    self.assertIsNone(await self.resolver.find(label, elements=scan, **self.capture))
                    self.assertEqual(self.resolver.refusal, TargetRefusal.LOOK_ALIKE)
        self.assertEqual(self.visual.calls, 0)

    async def test_picture_expires_while_waiting_for_hint(self):
        self.capture["frame_monotonic"] = 10
        with patch("canopy_brain.pointer.grounding.monotonic", side_effect=[10, 12]):
            self.assertIsNone(await self.resolver.find("Search", elements=[], **self.capture))
        self.assertEqual(self.visual.calls, 1)
        self.assertEqual(self.resolver.refusal, TargetRefusal.STALE)

    async def test_bounded_visual_and_bad_geometry(self):
        async def stalled(description, jpeg):
            await asyncio.Event().wait()

        self.visual.locate = stalled
        self.assertIsNone(await self.resolver.find("Search", elements=[], timeout_s=.01, **self.capture))
        self.assertFalse(self.resolver.is_coordinate_grounded(0, 0))
        self.assertEqual(self.layout.capture_to_point(.999, .999, normalized=True, rotation=180,
                                                      size_px=(100, 80), display_id=2), (-800, -100))

    async def test_delayed_ax_and_stale_visual(self):
        calls = []

        async def refresh():
            calls.append(1)
            return [self.ax] if len(calls) == 2 else []

        result = await self.resolver.find("Search", elements=[], refresh=refresh, **self.capture)
        self.assertEqual(result.element_ref, 7)
        self.assertEqual(len(calls), 2)
        self.assertEqual(self.visual.calls, 0)

        async def stale(description, jpeg):
            self.resolver.clear_history()
            return PointerResult("click", 40, 20, confidence=1)

        self.visual.locate = stale
        self.assertIsNone(await self.resolver.find("Search", elements=[], **self.capture))
