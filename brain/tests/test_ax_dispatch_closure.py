"""Deterministic E/F fixtures. No desktop, socket or planner provider is used."""
import asyncio
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.providers import ProviderSpec
from canopy_brain.commands import parse_command
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode
from canopy_brain.recovery import run_live_plan
from canopy_brain.server import BrainSession, TaskRecord


def field(ref, *, enabled=True, ambiguous=False):
    return AXElement(ref, "AXTextField", "Editor", (1, 2, 3, 4), enabled=enabled,
                     focused=True, ambiguous=ambiguous)


class AXDispatchClosureTests(unittest.IsolatedAsyncioTestCase):
    def session(self):
        session = BrainSession(providers=[ProviderSpec("ollama", "fixture")], mode=ExecutionMode.DRIVE, drive_consent=True)
        session.active_app = "com.apple.Notes"
        session.scope_id = "initial-tab-and-profile"
        session.update_elements([field(1)])
        return session

    async def run_plan(self, session):
        return await run_live_plan(session, TaskRecord("test", "Edit the selected note"), "Edit the selected note", {})

    async def test_banner_does_not_replan_but_modal_and_unrelated_layout_invalidate(self):
        for change in ("banner", "modal", "layout"):
            for iteration in range(100):
                session = self.session()
                trace = []
                uploads = []
                session.latest_frame_jpeg = b"authorized fixture"
                session.frame_observation = session.observation_id
                session.desktop = AsyncMock()

                async def plan(**kwargs):
                    uploads.append(kwargs["frame_jpeg"])
                    trace.append("plan")
                    if trace == ["plan"]:
                        if change != "banner":
                            session.invalidate_observation()
                            trace.append("hold")
                        # Variation alternates where the local signal reaches the loop.
                        if iteration % 2:
                            await asyncio.sleep(0)
                        return "local:fixture", ["focus #1"], 1
                    self.assertEqual(json.loads(kwargs["prompt"])["controls"][0]["ref"], 2)
                    return "local:fixture", ["say \"Please inspect the current window\""], 1

                async def execute(command, _):
                    trace.append(command["kind"])
                    if change == "banner":
                        self.assertEqual(command["element"], 1)
                        return dict(ok=False, status="failed", dispatch_certainty="not_sent")
                    self.assertEqual(command["kind"], "inspect")
                    session.transient_layer = "AXDialog" if change == "modal" else None
                    session.update_elements([field(2)])
                    return dict(ok=True, status="verified", dispatch_certainty="not_sent", evidence="Fresh AX")

                session.desktop.execute.side_effect = execute
                session.router.stream_plan = plan
                outcome = await self.run_plan(session)
                if change == "banner":
                    self.assertEqual(trace, ["plan", "focus"])
                    self.assertEqual(len(uploads), 1)
                else:
                    self.assertEqual(trace, ["plan", "hold", "inspect", "plan"])
                    self.assertEqual(uploads, [b"authorized fixture", None])
                    self.assertEqual(outcome["task"]["status"], "handoff")
                    if change == "modal":
                        self.assertNotIn("Please inspect the current window", outcome["task"]["summary"])
                self.assertEqual(outcome["task"]["commands_verified"], 0)

    async def test_tab_or_profile_swap_cannot_rebind_old_proposal(self):
        for new_scope in ("different-tab", "different-profile"):
            for _ in range(100):
                session = self.session()
                session.desktop = AsyncMock()

                async def plan(**_):
                    session.scope_id = new_scope
                    session.update_elements([field(1)])
                    return "local:fixture", ["focus #1"], 1

                session.router.stream_plan = plan
                outcome = await self.run_plan(session)
                self.assertEqual(outcome["task"]["status"], "stale")
                session.desktop.execute.assert_not_called()

    async def test_delayed_enabled_control_requires_fresh_inspection(self):
        session = self.session()
        session.update_elements([field(1, enabled=False)])
        trace = []

        async def plan(**kwargs):
            enabled = json.loads(kwargs["prompt"])["controls"][0]["enabled"]
            trace.append(("plan", enabled))
            if not enabled:
                asyncio.get_running_loop().call_soon(session.invalidate_observation)
                return "local:fixture", ["wait 500", "focus #1"], 1
            return "local:fixture", ["focus #2"], 1

        async def execute(command, _):
            trace.append((command["kind"], command.get("element")))
            session.update_elements([field(2)])
            if command["kind"] == "inspect":
                return dict(ok=True, status="verified", dispatch_certainty="not_sent", evidence="Enabled")
            return dict(ok=False, status="failed", dispatch_certainty="not_sent")

        session.desktop = AsyncMock()
        session.desktop.execute.side_effect = execute
        session.router.stream_plan = plan
        await self.run_plan(session)
        self.assertEqual(trace, [("plan", False), ("inspect", None), ("plan", True), ("focus", 2)])

    async def test_lost_insertion_acknowledgement_never_replays(self):
        for iteration in range(100):
            session = self.session()
            insertions = []

            async def transport(raw):
                event = Envelope.from_json(raw)
                if event.type == "confirm.request":
                    editor = session.elements[1].safe_summary()
                    session.review.resolve(Envelope("confirm.reply", dict(
                        review_id=event.data["review_id"], approved=True, elements=[editor],
                        target_app=session.active_app), session=session.session_id))
                    return
                self.assertEqual(event.data["kind"], "type")
                insertions.append(event.data["args"]["text"])
                if iteration % 2:
                    # A new snapshot arrived, but the input acknowledgement was lost.
                    session.update_elements([field(2)])
                raise TimeoutError

            session.desktop = DesktopDispatch(session.session_id, transport, 1)
            session.router.stream_plan = AsyncMock(return_value=("local:fixture", ['type "one insertion"'], 1))
            outcome = await self.run_plan(session)
            self.assertEqual(insertions, ["one insertion"])
            self.assertEqual(outcome["task"]["status"], "timeout")
            self.assertEqual(outcome["results"][0]["dispatch_certainty"], "possibly_sent")
            self.assertEqual(outcome["task"]["commands_verified"], 0)
            session.router.stream_plan.assert_awaited_once()

    async def test_generic_retryable_flag_cannot_attest_zero_input(self):
        for certainty in (None, "possibly_sent", "observed_effect"):
            session = self.session()

            async def transport(raw):
                req = Envelope.from_json(raw)
                session.update_elements([field(2)])
                session.desktop.receive(Envelope("action.result", dict(
                    cmd_id=req.data["cmd_id"], ok=False, retryable=True, dispatch_certainty=certainty),
                    session=session.session_id))

            session.desktop = DesktopDispatch(session.session_id, transport, 1)
            session.router.stream_plan = AsyncMock(return_value=("local:fixture", ["focus #1"], 1))
            outcome = await self.run_plan(session)
            self.assertEqual(outcome["results"][0]["dispatch_certainty"], "possibly_sent")
            session.router.stream_plan.assert_awaited_once()

    async def test_typed_retry_after_transport_loss_cannot_send_a_second_write(self):
        for error in (TimeoutError, ConnectionError):
            with self.subTest(error=error.__name__):
                session = self.session()
                sent = []

                async def transport(raw):
                    sent.append(Envelope.from_json(raw))
                    raise error

                session.desktop = DesktopDispatch(session.session_id, transport, 1)
                command = parse_command("focus #1")
                result = await session.process_command(command)
                self.assertEqual(result["dispatch_certainty"], "possibly_sent")

                session.update_elements([field(1)])
                self.assertEqual((await session.process_command(command))["status"], "handoff")
                self.assertEqual(len(sent), 1)

    async def test_first_party_placement_stays_fenced_when_no_receipt_arrives(self):
        session = self.session()
        sent = []

        async def transport(raw):
            sent.append(Envelope.from_json(raw))
            raise ConnectionError

        session.desktop = DesktopDispatch(session.session_id, transport, 1)
        command = parse_command("move_window Notes left")
        result = await session.process_command(command, provider_name="instant:local")
        self.assertEqual(result["dispatch_certainty"], "possibly_sent")
        self.assertEqual((await session.process_command(
            command, provider_name="instant:local"))["status"], "handoff")
        self.assertEqual(len(sent), 1)

    async def test_cancelled_typed_write_cannot_authorize_a_correction_by_late_reply(self):
        session = self.session()
        sent = asyncio.Queue()

        async def transport(raw):
            sent.put_nowait(Envelope.from_json(raw))

        session.desktop = DesktopDispatch(session.session_id, transport, 1)
        original = asyncio.create_task(session.process_command(parse_command("focus #1")))
        action = await sent.get()
        original.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await original
        session.update_elements([field(2)])
        self.assertFalse(session.desktop.receive(Envelope("action.result", dict(
            cmd_id=action.data["cmd_id"], ok=True, verified=True,
            dispatch_certainty="observed_effect", evidence="AX focus matched"), session=session.session_id)))

        self.assertEqual((await session.process_command(parse_command("focus #2")))["status"], "handoff")
        self.assertTrue(sent.empty())

    async def test_canvas_only_guide_can_suggest_human_step_without_input(self):
        session = self.session()
        session.set_mode(ExecutionMode.GUIDE)
        session.update_elements([])
        session.scan_status = "unavailable"
        session.desktop = AsyncMock()
        outcome = await session.process_command(
            parse_command('say "Select the item on the canvas"'))
        self.assertEqual(outcome["status"], "preview")
        self.assertEqual(session.guide_markers({"task": {"status": "preview"}, "results": [outcome]},
                                               session.observation_id, session.guidance_revision), [])
        session.desktop.execute.assert_not_called()
