"""Audit Closure Test B: capture invalidation, hold, mixed-scale binding, and AX-only separation."""

from __future__ import annotations

import asyncio
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.providers import ProviderSpec
from canopy_brain.commands import parse_command
from canopy_brain.protocol import (
    AXElement,
    DisplayInfo,
    Envelope,
    ExecutionMode,
    MediaKind,
    MediaRequirement,
    encode_media_frame,
    make_owner_proof,
)
from canopy_brain.safety import PermitIssuer
from canopy_brain.server import CanopyBrainServer

APP = "com.apple.TextEdit"


class Socket:
    def __init__(self):
        self.inbox = asyncio.Queue()
        self.sent = asyncio.Queue()

    async def __aiter__(self):
        while (msg := await self.inbox.get()) is not None:
            yield msg

    async def send(self, wire):
        self.sent.put_nowait(Envelope.from_json(wire))


class CaptureContractTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.socket = Socket()
        self.server = CanopyBrainServer(providers=[ProviderSpec("ollama", "fixture")], owner_token="test-token", action_timeout=2)
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        self.addAsyncCleanup(self.close)
        self.sid = None

    async def close(self):
        self.socket.inbox.put_nowait(None)
        await asyncio.wait_for(self.handler, 2)
        self.assertFalse(self.server.sessions)

    async def connect(self, **options):
        self.socket.inbox.put_nowait(
            Envelope(
                "session.create",
                {
                    "mode": "drive",
                    "target_app": APP,
                    "drive_consent": True,
                    "capabilities": ["task.started", "capture.invalidation", "voice.observe"],
                    "owner_nonce": "nonce-b",
                    "owner_proof": make_owner_proof("test-token", "nonce-b"),
                    **options,
                },
            ).to_json()
        )
        created = await self.read("session.created")
        self.sid = created.session
        self.session = self.server.sessions[self.sid]
        self.assertIn("capture.invalidation", created.data["capabilities"])
        return created

    def submit(self, kind, **data):
        self.socket.inbox.put_nowait(Envelope(kind, data, session=self.sid).to_json())

    def send_frame(self, seq: int, payload: bytes):
        self.socket.inbox.put_nowait(encode_media_frame(MediaKind.SCREEN_FRAME, payload, seq))

    async def read(self, expected: str) -> Envelope:
        event = await asyncio.wait_for(self.socket.sent.get(), 1)
        self.assertEqual(event.type, expected, event.data)
        return event

    async def test_authorized_ax_only_requires_neither_image_nor_mic(self):
        await self.connect(mic_authorized=False, screen_authorized=False)
        self.session.router.stream_plan = AsyncMock(
            side_effect=[
                ("test:local", ["focus #1"], 1.0),
                ("test:local", ['done "Focused"'], 1.0),
                ("test:local", ["complete"], 1.0),
            ]
        )
        btn = AXElement(1, "AXButton", "Save", (10, 20, 80, 28), enabled=True).safe_summary()
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[btn],
            capture_generation=3,
            window_id=404,
            display_id=1,
            display_scale=1.0,
            media_requirement="ax_sufficient",
            mic_authorized=False,
            screen_authorized=False,
        )
        self.submit("input.text.append", text="Focus Save")
        await self.read("task.started")
        action = await self.read("action.execute")
        self.assertEqual(action.data["permit"]["frame_seq"], 0)
        self.assertEqual(action.data["permit"]["capture_generation"], 3)
        self.assertEqual(action.data["permit"]["window_id"], 404)
        self.assertEqual(action.data["permit"]["display_id"], 1)
        self.assertEqual(action.data["permit"]["display_scale"], 1.0)
        self.assertFalse(self.session.mic_authorized)
        self.assertFalse(self.session.screen_authorized)

        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[btn],
            cmd_id=action.data["cmd_id"],
            capture_generation=4,
            window_id=404,
            display_id=1,
            display_scale=1.0,
            media_requirement="ax_sufficient",
        )
        self.submit("action.result", cmd_id=action.data["cmd_id"], ok=True, verified=True, evidence="AX focus matched")
        updated = await self.read("task.updated")
        self.assertEqual(updated.data["task"]["status"], "completed")
        await self.read("budget.update")

    async def test_blocked_visual_turn_never_downgrades_to_ax_only(self):
        await self.connect(mic_authorized=False, screen_authorized=True)
        self.session.router.stream_plan = AsyncMock(return_value=("test:local", ["focus #1"], 1.0))
        btn = AXElement(1, "AXButton", "Save", (10, 20, 80, 28), enabled=True).safe_summary()
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[btn],
            capture_generation=5,
            window_id=404,
            display_id=2,
            display_scale=2.0,
            media_requirement="image_required",
            omission_reason="permission_denied",
        )
        self.submit("input.text.append", text="Click Save")
        await self.read("task.started")
        updated = await self.read("task.updated")
        self.assertEqual(updated.data["task"]["status"], "blocked")
        self.session.router.stream_plan.assert_not_called()
        await self.read("budget.update")

    async def test_typed_visual_turn_accepts_frame_without_mic_and_binds_display_scale(self):
        await self.connect(mic_authorized=False, screen_authorized=True)
        prompts = []

        async def plan(**kwargs):
            prompts.append(kwargs)
            if len(prompts) == 1:
                return "test:local", ["focus #1"], 1.0
            if len(prompts) == 2:
                return "test:local", ['done "Focused"'], 1.0
            return "test:local", ["complete"], 1.0

        self.session.router.stream_plan = plan
        btn = AXElement(1, "AXButton", "Save", (10, 20, 80, 28), enabled=True).safe_summary()
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[btn],
            capture_generation=10,
            window_id=707,
            display_id=2,
            display_scale=2.0,
            window_bounds=[100, 100, 640, 480],
            media_requirement="image_required",
            mic_authorized=False,
            screen_authorized=True,
        )
        self.send_frame(9, b"retina-frame")
        self.submit("input.text.append", text="Focus Save")
        await self.read("task.started")
        action = await self.read("action.execute")
        self.assertEqual(prompts[0]["frame_jpeg"], b"retina-frame")
        self.assertEqual(action.data["permit"]["frame_seq"], 9)
        self.assertEqual(action.data["permit"]["capture_generation"], 10)
        self.assertEqual(action.data["permit"]["display_id"], 2)
        self.assertEqual(action.data["permit"]["display_scale"], 2.0)

        # Window moves to a 1.0x secondary display in post-action observation.
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[btn],
            cmd_id=action.data["cmd_id"],
            capture_generation=11,
            window_id=707,
            display_id=3,
            display_scale=1.0,
            window_bounds=[-1500, 100, 640, 480],
            media_requirement="image_required",
        )
        self.send_frame(10, b"standard-frame")
        self.submit("action.result", cmd_id=action.data["cmd_id"], ok=True, verified=True, evidence="AX focus matched")
        updated = await self.read("task.updated")
        self.assertEqual(updated.data["task"]["status"], "completed")
        self.assertEqual(prompts[1]["frame_jpeg"], b"standard-frame")
        await self.read("budget.update")

    async def test_capture_hold_during_approval_rejects_old_frame_before_new_frame(self):
        await self.connect(mic_authorized=False, screen_authorized=True)
        self.session.router.stream_plan = AsyncMock(return_value=("test:local", ["ax_set #1 hello"], 1.0))
        field = AXElement(1, "AXTextArea", "Draft", (10, 20, 400, 200), focused=True).safe_summary()
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[field],
            capture_generation=1,
            window_id=404,
            display_id=2,
            display_scale=2.0,
            media_requirement="image_required",
        )
        self.send_frame(1, b"pre-hold")
        self.submit("input.text.append", text="ax_set #1 hello")
        await self.read("task.started")
        review = (await self.read("confirm.request")).data
        self.assertTrue(self.session.capture_held)
        self.assertIsNone(self.session.latest_frame_jpeg)
        hold_gen = self.session.capture_generation
        self.assertGreater(hold_gen, 1)

        # Frame delivered during hold must be dropped.
        self.send_frame(2, b"during-hold")
        # Approve review; review_edit releases hold and advances generation.
        self.submit(
            "confirm.reply",
            review_id=review["review_id"],
            approved=True,
            target_app=APP,
            elements=[field],
            capture_generation=hold_gen + 1,
            window_id=404,
            display_id=2,
            display_scale=2.0,
        )
        # Because this turn is image_required and no post-hold matched frame arrived yet,
        # process_command blocks dispatch rather than reusing the pre-hold frame!
        updated = await self.read("task.updated")
        self.assertEqual(updated.data["task"]["status"], "blocked")
        self.assertEqual(updated.data["results"][0]["reason"], "missing_matched_frame")
        await self.read("budget.update")

        # Now deliver an old pre-hold frame via ingest_binary_frame -> rejected by generation check.
        old_drop = self.session.ingest_binary_frame(
            encode_media_frame(MediaKind.SCREEN_FRAME, b"pre-hold", 1),
            expected_generation=1,
        )
        self.assertEqual(old_drop["kind"], "frame_dropped")

        # Deliver a fresh observation + matched frame at the new generation -> succeeds!
        new_gen = self.session.capture_generation + 1
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[field],
            capture_generation=new_gen,
            window_id=404,
            display_id=2,
            display_scale=2.0,
            media_requirement="image_required",
        )
        self.send_frame(3, b"post-hold-fresh")
        # Stale observation with an older generation is rejected.
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[field],
            capture_generation=1,
        )
        err = await self.read("error")
        self.assertEqual(err.data["code"], "capture_stale_generation")
        self.assertEqual(self.session.latest_frame_jpeg, b"post-hold-fresh")
        self.assertEqual(self.session.capture_generation, new_gen)

    async def test_secure_control_and_revoked_scope_suppress_frames_and_actions(self):
        await self.connect(mic_authorized=False, screen_authorized=True)
        self.session.router.stream_plan = AsyncMock(return_value=("test:local", ["focus #1"], 1.0))
        secure = AXElement(
            1, "AXSecureTextField", "Password", (10, 20, 200, 24),
            secure=True, value_preview="top-secret-password",
        ).safe_summary()
        self.assertIsNone(secure["value"])
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[secure],
            capture_generation=2,
            window_id=404,
            display_id=2,
            display_scale=2.0,
            media_requirement="image_required",
        )
        self.send_frame(1, b"should-be-dropped")
        self.submit("input.text.append", text="Focus field")
        await self.read("task.started")
        updated = await self.read("task.updated")
        self.assertIsNone(self.session.latest_frame_jpeg)
        self.assertEqual(self.session.omission_reason, "secure_control_detected")
        self.assertEqual(updated.data["task"]["status"], "blocked")
        await self.read("budget.update")

        # Now clear secure field, establish valid visual frame, then revoke scope via observation.held.
        btn = AXElement(2, "AXButton", "Next", (10, 60, 80, 28)).safe_summary()
        self.submit(
            "ax.elements",
            active_app=APP,
            elements=[btn],
            capture_generation=3,
            window_id=404,
            display_id=2,
            display_scale=2.0,
            media_requirement="image_required",
        )
        self.session.router.stream_plan.reset_mock()
        self.send_frame(2, b"valid-frame")
        self.submit("observation.held", capture_generation=4, reason="scope_revoked")
        self.submit("input.text.append", text="Focus Next")
        await self.read("task.started")
        revoked_update = await self.read("task.updated")
        self.assertEqual(revoked_update.data["task"]["status"], "blocked")
        self.assertIn("scope_revoked", revoked_update.data["task"]["summary"])
        self.session.router.stream_plan.assert_not_called()
        await self.read("budget.update")

    async def test_100_round_mixed_scale_hold_and_ax_only_determinism(self):
        issuer = PermitIssuer(secret=b"test-token")
        d1 = DisplayInfo(id=2, width_pt=1512, height_pt=982, scale=2.0, origin=(0, 0))
        d2 = DisplayInfo(id=3, width_pt=1920, height_pt=1080, scale=1.0, origin=(-1920, 0))
        self.assertFalse(d1.matches_geometry(d2))

        await self.connect(mic_authorized=False, screen_authorized=False)
        for i in range(100):
            self.session.update_elements(
                [AXElement(1, "AXButton", "OK", (10, 20, 80, 28))],
                capture_generation=i * 3 + 1,
                window_id=404,
                display_id=d1.id,
                display_scale=d1.scale,
                media_requirement=MediaRequirement.IMAGE_REQUIRED,
            )
            self.session.hold_capture("capture_held")
            gen_held = self.session.capture_generation
            # Old pre-hold frame rejected.
            dropped = self.session.ingest_binary_frame(
                encode_media_frame(MediaKind.SCREEN_FRAME, b"old", i + 1),
                expected_generation=i * 3 + 1,
            )
            self.assertEqual(dropped["kind"], "frame_dropped")
            # New observation on display 2 at new generation accepted.
            gen_new = gen_held + 1
            self.session.update_elements(
                [AXElement(1, "AXButton", "OK", (-1500, 20, 80, 28))],
                capture_generation=gen_new,
                window_id=404,
                display_id=d2.id,
                display_scale=d2.scale,
                media_requirement=MediaRequirement.IMAGE_REQUIRED,
            )
            accepted = self.session.ingest_binary_frame(
                encode_media_frame(MediaKind.SCREEN_FRAME, f"new-{i}".encode(), i + 101),
                expected_generation=gen_new,
            )
            self.assertEqual(accepted["kind"], "screen_frame")
            permit = issuer.issue(
                session_id="s1",
                cmd_id=f"c{i}",
                target_app=APP,
                frame_seq=i + 101,
                now=100.0,
                capture_generation=gen_new,
                window_id=404,
                display_id=d2.id,
                display_scale=d2.scale,
            )
            # Tampered scale fails HMAC verification before permit consumption.
            tampered = type(permit)(
                permit_id=permit.permit_id,
                session_id=permit.session_id,
                cmd_id=permit.cmd_id,
                target_app=permit.target_app,
                frame_seq=permit.frame_seq,
                issued_at=permit.issued_at,
                expires_at=permit.expires_at,
                signature=permit.signature,
                capture_generation=permit.capture_generation,
                window_id=permit.window_id,
                display_id=permit.display_id,
                display_scale=2.0,
            )
            self.assertEqual(issuer.consume(tampered, now=101.0), (False, "permit_invalid"))
            self.assertEqual(issuer.consume(permit, now=101.0), (True, None))


if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture


class VoiceCaptureContractTests(VoiceSessionFixture):
    options = {
        "mode": "drive",
        "drive_consent": True,
        "mic_authorized": True,
        "screen_authorized": False,
        "capabilities": ["task.started", "voice.observe", "capture.invalidation"],
    }

    async def test_voice_ax_only_vs_blocked_visual_turn(self):
        self.submit("ax.elements", active_app=APP, elements=[], media_requirement="ax_sufficient")
        await self.listen()
        # 1. Blocked visual turn (image_required with no frame / omission_reason) must NOT proceed as AX-only.
        self.feed(1)
        q1 = (await self.read("ax.query")).data["request_id"]
        self.submit(
            "ax.result",
            request_id=q1,
            active_app=APP,
            elements=[{"ref": 1, "label": "Save", "role": "AXButton"}],
            media_requirement="image_required",
            omission_reason="permission_denied",
        )
        blocked_update = await self.read("task.updated")
        self.assertEqual(blocked_update.data["task"]["status"], "stale")
        self.assertFalse(self.session.tasks)

        # 2. Intentional AX-only voice turn (ax_sufficient, no frame) succeeds without screen capture.
        self.feed(2)
        q2 = (await self.read("ax.query")).data["request_id"]
        self.submit(
            "ax.result",
            request_id=q2,
            active_app=APP,
            elements=[{"ref": 1, "label": "Save", "role": "AXButton"}],
            media_requirement="ax_sufficient",
            mic_authorized=True,
            screen_authorized=False,
        )
        started = await self.read("task.started")
        self.assertEqual(started.data["target_app"], APP)
        action = await self.read("action.execute")
        self.assertEqual(action.data["permit"]["frame_seq"], 0)
        self.submit("ax.elements", active_app=APP, elements=[], cmd_id=action.data["cmd_id"])
        self.submit("action.result", cmd_id=action.data["cmd_id"], ok=True, verified=True, evidence="AX scroll changed")
        completed = await self.read("task.updated")
        self.assertEqual(completed.data["task"]["status"], "completed")
        await self.read("budget.update")


if __name__ == "__main__":
    unittest.main()
