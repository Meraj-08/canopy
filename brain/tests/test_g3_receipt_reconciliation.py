"""Offline Mail and drawing receipt tests using the real connection handler and a synthetic clock."""
from __future__ import annotations

import asyncio
import contextlib
import secrets
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain import dispatch as dispatch_mod
from canopy_brain import recovery as recovery_mod
from canopy_brain import safety as safety_mod
from canopy_brain import server as server_mod
from canopy_brain.protocol import Envelope, MediaKind, encode_media_frame, make_owner_proof
from canopy_brain.providers import ProviderSpec
from canopy_brain.server import GENERAL_CAPABILITY, CanopyBrainServer
from canopy_brain.storage import JournalStatus

MAIL = "com.apple.mail"
FIGMA = "com.figma.Desktop"
MAIL_SCOPE = '"Work" "Inbox" "failed PR"'
MAIL_GOAL = 'In Mail, archive messages matching "failed PR" in "Inbox" of account "Work", keeping the newest 5.'
STROKE_1 = "canvas draw 10 20 100 120"
STROKE_2 = "canvas draw 30 40 200 230"
HANDWRITING_1 = 'canvas handwriting 10 20 200 120 "Hello"'
JPEG_STUB = b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xd9"


class _SyntheticTimeout:
    """Deterministic drop-in for asyncio.timeout driven by SyntheticClock."""

    def __init__(self, clock: SyntheticClock, delay: float | None):
        self._clock = clock
        self._delay = delay
        self._when: float | None = None
        self._task: asyncio.Task | None = None
        self._expired = False
        self._cancelling_before = 0

    def when(self) -> float | None:
        return self._when

    def reschedule(self, when: float | None) -> None:
        self._when = when
        if when is not None and when <= self._clock.mono:
            self._fire()

    def _fire(self) -> None:
        if self._expired or self._task is None or self._task.done():
            return
        self._expired = True
        self._task.cancel()

    async def __aenter__(self) -> _SyntheticTimeout:
        self._task = asyncio.current_task()
        assert self._task is not None
        self._cancelling_before = self._task.cancelling()
        if self._delay is not None:
            self._clock.recorded_delays.append(self._delay)
            self._when = self._clock.mono + self._delay
        self._clock._timers.append(self)
        if self._when is not None and self._when <= self._clock.mono:
            self._fire()
        return self

    async def __aexit__(self, exc_type, exc_val, exc_tb) -> bool:
        if self in self._clock._timers:
            self._clock._timers.remove(self)
        if self._expired and exc_type is asyncio.CancelledError and self._task is not None:
            # Mirror CPython asyncio.Timeout: uncancel only our timeout cancellation.
            if self._task.cancelling() > self._cancelling_before:
                self._task.uncancel()
            raise TimeoutError from None
        return False


class _ClockedLoop:
    """Thin proxy exposing synthetic loop.time() while delegating everything else."""

    def __init__(self, loop: asyncio.AbstractEventLoop, clock: SyntheticClock):
        self._loop = loop
        self._clock = clock

    def time(self) -> float:
        return self._clock.mono

    def __getattr__(self, name: str):
        return getattr(self._loop, name)


class _ClockedAsyncio:
    """Module proxy for SUT modules only, leaving test asyncio.wait_for real."""

    def __init__(self, clock: SyntheticClock):
        self._clock = clock

    def timeout(self, delay: float | None) -> _SyntheticTimeout:
        return _SyntheticTimeout(self._clock, delay)

    def get_running_loop(self) -> _ClockedLoop:
        return _ClockedLoop(asyncio.get_running_loop(), self._clock)

    def __getattr__(self, name: str):
        return getattr(asyncio, name)


class _ClockedTime:
    """Module proxy for SUT `time` calls without freezing asyncio's internal monotonic clock."""

    def __init__(self, clock: SyntheticClock):
        self._clock = clock

    def time(self) -> float:
        return self._clock.wall

    def monotonic(self) -> float:
        return self._clock.mono

    def __getattr__(self, name: str):
        import time as _real_time
        return getattr(_real_time, name)


class SyntheticClock:
    """Advances wall, monotonic, and SUT asyncio.timeout deadlines without sleeping."""

    def __init__(self, *, wall: float = 1_735_000_000.0, mono: float = 10_000.0):
        self.wall = wall
        self.mono = mono
        self._timers: list[_SyntheticTimeout] = []
        self.recorded_delays: list[float] = []

    async def advance(self, seconds: float) -> None:
        self.wall += seconds
        self.mono += seconds
        for timer in list(self._timers):
            if timer._when is not None and timer._when <= self.mono:
                timer._fire()
        # Let cancelled tasks unwind through their finally/except handlers.
        for _ in range(5):
            await asyncio.sleep(0)

    @contextlib.contextmanager
    def installed(self):
        async_proxy = _ClockedAsyncio(self)
        time_proxy = _ClockedTime(self)
        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.object(dispatch_mod, "asyncio", async_proxy))
            stack.enter_context(patch.object(recovery_mod, "asyncio", async_proxy))
            stack.enter_context(patch.object(safety_mod, "time", time_proxy))
            stack.enter_context(patch.object(server_mod, "time", time_proxy))
            yield self


class WireSocket:
    """In-memory WebSocket transport matching CanopyBrainServer.handle_connection."""

    def __init__(self):
        self.inbox: asyncio.Queue[str | bytes | None] = asyncio.Queue()
        self.sent: asyncio.Queue[Envelope] = asyncio.Queue()

    async def __aiter__(self):
        while (msg := await self.inbox.get()) is not None:
            yield msg

    async def send(self, wire: str) -> None:
        self.sent.put_nowait(Envelope.from_json(wire))


class RealClient:
    """Drives a real CanopyBrainServer WebSocket session with wire envelopes."""

    def __init__(self, server: CanopyBrainServer, *, owner_token: str):
        self.server = server
        self.owner_token = owner_token
        self.socket = WireSocket()
        self.handler: asyncio.Task | None = None
        self.sid: str | None = None
        self.session = None
        self.scope_id = str(uuid.uuid4())
        self.frame_seq = 0
        self.generation = 1
        self.dispatched: list[dict] = []

    async def connect(self, *, private_history: bool = False) -> None:
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        nonce = secrets.token_hex(16)
        self.socket.inbox.put_nowait(Envelope("session.create", {
            "mode": "drive",
            "drive_consent": True,
            "history_controls": True,
            "private_history": private_history,
            "revoked_tasks": [],
            "capabilities": [
                "task.started",
                "capture.invalidation",
                GENERAL_CAPABILITY,
                "task.progress",
            ],
            "owner_nonce": nonce,
            "owner_proof": make_owner_proof(self.owner_token, nonce),
        }).to_json())
        created = await self.read("session.created")
        self.sid = created.session
        self.session = self.server.sessions[self.sid]
        assert self.session.general_act is True
        assert self.session.tracked_observations is True
        assert self.session.history_controls is True

    async def close(self) -> None:
        if self.handler is not None:
            self.socket.inbox.put_nowait(None)
            await asyncio.wait_for(self.handler, 2)
            self.handler = None

    def send(self, kind: str, data: dict | None = None, *, session: str | None = None) -> None:
        sid = self.sid if session is None else session
        self.socket.inbox.put_nowait(Envelope(kind, data or {}, session=sid).to_json())

    def send_observation(
        self,
        app: str,
        *,
        window_id: int = 700,
        display_id: int = 102,
        display_scale: float = 2.0,
        scope_id: str | None = None,
        cmd_id: str | None = None,
        with_frame: bool = False,
        elements: list[dict] | None = None,
    ) -> None:
        payload: dict = {
            "active_app": app,
            "window_id": window_id,
            "display_id": display_id,
            "display_scale": display_scale,
            "window_bounds": [0, 0, 1200, 800],
            "scope_id": scope_id if scope_id is not None else self.scope_id,
            "scan_status": "complete",
            "screen_authorized": True,
            "window_shared": True,
            "capture_generation": self.generation,
            "media_requirement": "image_required" if with_frame else "ax_sufficient",
            "elements": elements if elements is not None else [
                {"ref": 1, "role": "AXButton", "label": "Archive", "frame": [10, 10, 80, 30], "enabled": True},
            ],
        }
        if self.generation is None:
            del payload["capture_generation"]
        if cmd_id is not None:
            payload["cmd_id"] = cmd_id
        self.send("ax.elements", payload)
        if with_frame:
            self.frame_seq += 1
            self.socket.inbox.put_nowait(encode_media_frame(MediaKind.SCREEN_FRAME, JPEG_STUB, self.frame_seq))

    def install_script(self, commands: list[str]) -> None:
        queue = iter(commands)

        async def scripted(**kwargs):
            try:
                line = next(queue)
            except StopIteration:
                line = 'done "Finished"'
            provider = self.session.router.specs[0].full_name if self.session.action_vision_enabled else "local:fixture"
            return provider, [line], 1.0

        self.session.router.stream_plan = scripted

    async def next_event(self, *, timeout: float = 1.5) -> Envelope:
        event = await asyncio.wait_for(self.socket.sent.get(), timeout)
        if event.type == "action.execute":
            self.dispatched.append(event.data)
        return event

    async def read(self, expected: str, *, skip: set[str] | None = None, timeout: float = 1.5) -> Envelope:
        ignored = skip or set()
        while True:
            event = await self.next_event(timeout=timeout)
            if event.type == expected:
                return event
            if event.type in ignored:
                continue
            raise AssertionError(f"Expected {expected!r}, got {event.type!r}: {event.data}")

    async def drain_until(self, terminal: str, *, timeout: float = 1.5) -> list[Envelope]:
        events: list[Envelope] = []
        while True:
            event = await self.next_event(timeout=timeout)
            events.append(event)
            if event.type == terminal:
                return events


class _OfflineHarness(unittest.IsolatedAsyncioTestCase):
    """Shared offline test fixture with disposable SQLite journal + checkpoints."""

    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.journal_db = self.root / "brain.db"
        self.checkpoint_db = self.root / "checkpoints.db"
        self.owner_token = secrets.token_hex(24)
        self.clock = SyntheticClock()
        self.enterContext(self.clock.installed())
        self.server: CanopyBrainServer | None = None
        self.start_server(action_timeout=6.0)

    def start_server(self, *, action_timeout: float = 6.0, journal_db: Path | None = None) -> CanopyBrainServer:
        if self.server is not None and self.server.journal is not None:
            self.server.journal.close()
        self.server = CanopyBrainServer(
            owner_token=self.owner_token,
            journal_db=journal_db if journal_db is not None else self.journal_db,
            action_timeout=action_timeout,
            providers=[ProviderSpec("ollama", "fixture")],
        )
        self.addCleanup(self._close_journal, self.server)
        return self.server

    @staticmethod
    def _close_journal(server: CanopyBrainServer) -> None:
        if server.journal is not None:
            with contextlib.suppress(Exception):
                server.journal.close()

    async def open_client(self, *, app: str, with_frame: bool = False, private_history: bool = False) -> RealClient:
        assert self.server is not None
        client = RealClient(self.server, owner_token=self.owner_token)
        await client.connect(private_history=private_history)
        self.addAsyncCleanup(client.close)
        client.send_observation(app, with_frame=with_frame)
        # Allow handle_connection to ingest ax.elements (and optional screen frame).
        for _ in range(5):
            await asyncio.sleep(0)
        return client


class TestOverdueMailReceipts(_OfflineHarness):
    """Overdue Mail receipts, Stop and Resume."""

    async def _run_mail_until_archive_in_flight(
        self, client: RealClient, *, native_refresh: bool = False, picture: bool = False,
    ) -> dict:
        client.install_script([
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            'done "Finished"',
        ])
        client.send("input.text.append", {"text": MAIL_GOAL})
        prepare = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(prepare["kind"], "mail")
        self.assertEqual(prepare["args"]["operation"], "prepare")

        # Complete prepare normally with correlated post-action observation.
        if native_refresh:
            client.generation += 2 if picture else 1
        client.send_observation(MAIL, cmd_id=prepare["cmd_id"], with_frame=picture)
        client.send("action.result", {
            "cmd_id": prepare["cmd_id"],
            "ok": True,
            "verified": True,
            "approved": True,
            "partial_change": False,
            "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })
        archive = (await client.read("action.execute", skip={"task.progress"})).data
        self.assertEqual(archive["kind"], "mail")
        self.assertEqual(archive["args"]["operation"], "archive")
        return archive

    async def _blocked_mail_peer(self, *, private_history: bool = False) -> tuple[RealClient, str]:
        peer = await self.open_client(app=MAIL, private_history=private_history)
        peer.install_script([f"mail archive {MAIL_SCOPE} 5"])
        peer.send("input.text.append", {"text": MAIL_GOAL})
        events = await peer.drain_until("task.updated")
        self.assertEqual(events[-1].data["task"]["status"], "handoff")
        self.assertFalse(peer.dispatched)
        token, = [e.data["token"] for e in events if e.type == "history.check"]
        return peer, token

    async def test_overdue_mail_archive_verified_receipt_after_timeout_reconciles_without_resuming(self):
        """A Mail archive committed before permit expiry whose verified
        receipt arrives after the gesture timeout must reconcile ActionJournal by
        cmd_id without dropping as unexpected_result and without auto-resuming."""
        client = await self.open_client(app=MAIL)
        archive = await self._run_mail_until_archive_in_flight(client)
        cmd_id = archive["cmd_id"]
        permit_ttl = archive["permit"]["expires_at"] - archive["permit"]["issued_at"]
        gesture_timeout = client.session.desktop.gesture_timeout
        self.assertAlmostEqual(permit_ttl, 35.0, places=2)
        self.assertIn(gesture_timeout, self.clock.recorded_delays)

        # Swift commits at t=34.9s (< 35s permit), then Mail settle + observeTarget crosses gesture_timeout.
        await self.clock.advance(34.9)
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        await self.clock.advance(gesture_timeout - 34.9)  # DesktopDispatch gesture_timeout fires.

        events = await client.drain_until("task.updated")
        task = events[-1].data["task"]
        self.assertEqual(task["status"], "timeout")
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.UNCERTAIN)
        self.assertIsNotNone(client.session.pending_effect)

        # While still unreconciled, a second Mail mutation on a fresh session must be blocked.
        challenger, peer_token = await self._blocked_mail_peer()
        origin_token, = [e.data["token"] for e in events if e.type == "history.check"]
        self.assertNotEqual(origin_token, peer_token)

        # After the timeout, Swift delivers the correlated observation and verified Mail receipt.
        await self.clock.advance(1.2)
        client.send_observation(MAIL, cmd_id=cmd_id)
        client.send("action.result", {
            "cmd_id": cmd_id,
            "ok": True,
            "verified": True,
            "approved": True,
            "partial_change": False,
            "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 3, kept 5",
        })
        for _ in range(6):
            await asyncio.sleep(0)

        # Drain any wire replies triggered by the late observation/receipt.
        late_replies = []
        while not client.socket.sent.empty():
            late_replies.append(client.socket.sent.get_nowait())
        late_errors = [e.data for e in late_replies if e.type == "error"]
        late_dispatches = [e.data for e in late_replies if e.type == "action.execute"]

        self.assertEqual(late_dispatches, [], "Late receipt must never auto-resume or dispatch again")
        self.assertEqual(
            late_errors,
            [],
            f"Overdue verified Mail receipt was dropped by server handler: {late_errors}",
        )
        self.assertEqual(
            self.server.journal.unresolved_count(),
            0,
            "Overdue verified Mail receipt must reconcile ActionJournal instead of leaving split-brain fence",
        )
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.VERIFIED)

        self.assertIsNone(challenger.session.history_offer)
        self.assertEqual([e.data for e in late_replies if e.type == "history.withdrawn"],
                         [{"token": origin_token}])
        withdrawal = await challenger.read("history.withdrawn", skip={"budget.update"})
        self.assertEqual(withdrawal.session, challenger.sid)
        self.assertEqual(withdrawal.data, {"token": peer_token})
        challenger.send("history.checked", {"token": peer_token})
        self.assertEqual((await challenger.read("history.result")).data,
                         {"released": False, "token": peer_token})
        challenger.install_script(['done "Checked"'])
        challenger.send("input.text.append", {"text": "Check status"})
        follow_up = await challenger.drain_until("task.updated")
        self.assertFalse(any(e.type in ("history.check", "history.withdrawn", "action.execute")
                             for e in follow_up))

        # A duplicate replay of the already-reconciled late Mail receipt must be rejected.
        client.send("action.result", {
            "cmd_id": cmd_id,
            "ok": True,
            "verified": True,
            "approved": True,
            "partial_change": False,
            "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 3, kept 5",
        })
        self.assertEqual((await client.next_event()).type, "error")

    async def test_late_refusal_retires_only_peer_offers_for_the_same_journal_entry(self):
        origin = await self.open_client(app=MAIL)
        cmd = (await self._run_mail_until_archive_in_flight(origin))["cmd_id"]
        await self.clock.advance(origin.session.desktop.gesture_timeout)
        await origin.drain_until("task.updated")
        original = origin.session.history_offer
        peer, token = await self._blocked_mail_peer(private_history=True)
        self.assertIs(peer.session.journal, self.server.private_journal)
        self.assertIs(peer.session.history_offer.journal, original.journal)
        self.assertNotEqual(token, original.token)
        other = await self.open_client(app=MAIL)
        unrelated = server_mod.HistoryOffer(self.server.private_journal, original.action_id, "mail", MAIL)
        other.session.history_offer = unrelated
        other.session.history_notice_token = unrelated.token
        refusal = dict(cmd_id=cmd, ok=False, approved=False, verified=False,
                       dispatch_certainty="not_sent", partial_change=False, message="Nothing sent.")
        origin.send("action.result", dict(refusal, approved=1))
        self.assertEqual((await origin.read("error", skip={"budget.update"})).data["code"], "unexpected_result")
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        self.assertEqual(peer.session.history_offer.token, token)
        self.assertIs(origin.session.history_offer, original)
        origin.send("action.result", refusal)
        self.assertEqual((await origin.read("history.withdrawn")).data, {"token": original.token})
        self.assertEqual((await peer.read("history.withdrawn", skip={"budget.update"})).data, {"token": token})
        self.assertIsNone(peer.session.history_offer)
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.NOT_SENT)
        self.assertIs(other.session.history_offer, unrelated)
        self.assertTrue(other.socket.sent.empty())
        origin.send("action.result", refusal)
        self.assertEqual((await origin.read("error")).data["code"], "unexpected_result")
        self.assertTrue(peer.socket.sent.empty())
        self.assertFalse(peer.dispatched)

    async def test_slow_peer_withdrawal_does_not_block_receipt_socket(self):
        origin = await self.open_client(app=MAIL)
        cmd = (await self._run_mail_until_archive_in_flight(origin))["cmd_id"]
        await self.clock.advance(origin.session.desktop.gesture_timeout)
        await origin.drain_until("task.updated")
        peer, token = await self._blocked_mail_peer()
        sending, cancelled = asyncio.Event(), asyncio.Event()

        async def stalled_send(wire):
            notice = Envelope.from_json(wire)
            self.assertEqual((notice.type, notice.data), ("history.withdrawn", {"token": token}))
            sending.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        peer.session.desktop.send = stalled_send
        refusal = dict(cmd_id=cmd, ok=False, verified=False, dispatch_certainty="not_sent", message="Nothing sent.")
        origin.send("action.result", refusal)
        origin.send("action.result", refusal)
        await asyncio.wait_for(sending.wait(), 1)
        self.assertIsNone(peer.session.history_offer)
        await origin.read("history.withdrawn", skip={"budget.update"})
        self.assertEqual((await origin.read("error")).data["code"], "unexpected_result")
        await peer.close()
        self.assertTrue(cancelled.is_set())

    async def test_overdue_mail_out_of_order_and_post_timeout_stop_stay_fenced(self):
        """Out-of-order late Mail result without correlated snapshot, and any late Mail
        receipt arriving after task.dismiss (Stop), must be rejected and keep the fence."""
        # 1. Out-of-order action.result before ax.elements snapshot.
        client = await self.open_client(app=MAIL)
        archive = await self._run_mail_until_archive_in_flight(client)
        cmd_id = archive["cmd_id"]
        await self.clock.advance(client.session.desktop.gesture_timeout)
        self.assertEqual((await client.drain_until("task.updated"))[-1].data["task"]["status"], "timeout")
        while not client.socket.sent.empty():
            client.socket.sent.get_nowait()

        client.send("action.result", {
            "cmd_id": cmd_id,
            "ok": True,
            "verified": True,
            "approved": True,
            "partial_change": False,
            "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 3, kept 5",
        })
        self.assertEqual((await client.next_event()).type, "error")
        self.assertEqual(self.server.journal.unresolved_count(), 1)

        # 2. Stop (task.dismiss) after timeout permanently blocks late Mail reconciliation.
        client.send("task.dismiss")
        self.assertEqual((await client.drain_until("task.updated"))[-1].data["task"]["status"], "stopped")
        while not client.socket.sent.empty():
            client.socket.sent.get_nowait()
        client.send_observation(MAIL, cmd_id=cmd_id)
        self.assertEqual((await client.next_event()).type, "error")
        client.send("action.result", {
            "cmd_id": cmd_id,
            "ok": True,
            "verified": True,
            "approved": True,
            "partial_change": False,
            "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 3, kept 5",
        })
        self.assertEqual((await client.next_event()).type, "error")
        self.assertEqual(self.server.journal.unresolved_count(), 1)

    async def test_mail_fresh_prepare_after_not_sent_archive_allows_subsequent_archive(self):
        """After not_sent invalidates prepared_mail, a fresh verified mail prepare restores
        eligibility for a new mail archive."""
        client = await self.open_client(app=MAIL)
        client.install_script([
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            'done "Finished"',
            "complete",
        ])
        client.send("input.text.append", {"text": MAIL_GOAL})

        p1 = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        client.send_observation(MAIL, cmd_id=p1["cmd_id"])
        client.send("action.result", {
            "cmd_id": p1["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })

        a1 = (await client.read("action.execute", skip={"task.progress"})).data
        client.send_observation(MAIL, cmd_id=a1["cmd_id"])
        client.send("action.result", {
            "cmd_id": a1["cmd_id"], "ok": False, "verified": False, "retryable": True,
            "partial_change": False, "dispatch_certainty": "not_sent",
            "message": "Mail changed. Nothing was sent.", "evidence": "",
        })

        p2 = (await client.read("action.execute", skip={"task.progress"})).data
        self.assertEqual(p2["args"]["operation"], "prepare")
        client.send_observation(MAIL, cmd_id=p2["cmd_id"])
        client.send("action.result", {
            "cmd_id": p2["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 4, kept 5",
        })

        a2 = (await client.read("action.execute", skip={"task.progress"})).data
        self.assertEqual(a2["args"]["operation"], "archive")
        client.send_observation(MAIL, cmd_id=a2["cmd_id"])
        client.send("action.result", {
            "cmd_id": a2["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 4, kept 5",
        })
        done = (await client.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(done["status"], "completed")

    async def test_mail_36s_completes_in_band_inside_new_wait_without_timeout(self):
        """With permit unchanged at 35.0s and gesture_timeout=39.0s (action_timeout=6.0s),
        a Mail archive committed at 34.9s whose verified receipt arrives at 37.2s (past
        the old 36.0s cutoff, inside the new wait) completes normally without timing out."""
        client = await self.open_client(app=MAIL)
        client.install_script([
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            'done "Finished"',
            "complete",
        ])
        client.send("input.text.append", {"text": MAIL_GOAL})

        prepare = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        client.send_observation(MAIL, cmd_id=prepare["cmd_id"])
        client.send("action.result", {
            "cmd_id": prepare["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })

        archive = (await client.read("action.execute", skip={"task.progress"})).data
        permit_ttl = archive["permit"]["expires_at"] - archive["permit"]["issued_at"]
        self.assertAlmostEqual(permit_ttl, 35.0, places=2)
        self.assertEqual(client.session.desktop.gesture_timeout, 39.0)

        # Cross old 36.0s boundary (t=37.2s < 39.0s gesture_timeout): still in-band, no timeout.
        await self.clock.advance(37.2)
        client.send_observation(MAIL, cmd_id=archive["cmd_id"])
        client.send("action.result", {
            "cmd_id": archive["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 3, kept 5",
        })
        events = await client.drain_until("task.updated")
        self.assertEqual(events[-1].data["task"]["status"], "completed")
        self.assertEqual([e for e in events if e.type == "history.check"], [])
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.VERIFIED)

    async def test_overdue_mail_reconciliation_clears_only_matching_stale_history_offer(self):
        """G3 Edge Case 1: Reconciling a timed-out Mail action clears session.history_offer
        when it matches the settled journal_id (preventing stale history.check re-emission),
        while never clearing an unrelated history_offer."""
        # 1. Matching stale history_offer is cleared on late verified reconciliation.
        client = await self.open_client(app=MAIL)
        archive = await self._run_mail_until_archive_in_flight(client)
        cmd_id = archive["cmd_id"]
        await self.clock.advance(client.session.desktop.gesture_timeout)
        events = await client.drain_until("task.updated")
        self.assertEqual(events[-1].data["task"]["status"], "timeout")
        notices = [e.data for e in events if e.type == "history.check"]
        self.assertEqual(len(notices), 1)
        old_token = notices[0]["token"]
        self.assertIsNotNone(client.session.history_offer)
        while not client.socket.sent.empty():
            client.socket.sent.get_nowait()

        client.send_observation(MAIL, cmd_id=cmd_id)
        client.send("action.result", {
            "cmd_id": cmd_id, "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 3, kept 5",
        })
        for _ in range(6):
            await asyncio.sleep(0)
        self.assertIsNone(client.session.pending_effect)
        self.assertIsNone(client.session.history_offer)
        self.assertEqual(self.server.journal.unresolved_count(), 0)

        withdrawal = await client.read("history.withdrawn")
        self.assertEqual(withdrawal.session, client.session.session_id)
        self.assertEqual(withdrawal.data, {"token": old_token})
        # Old history.check token cannot release anything, and a subsequent task.updated
        # on the same socket does not re-emit a stale history.check.
        client.send("history.checked", {"token": old_token})
        self.assertEqual((await client.read("history.result")).data, {"released": False, "token": old_token})
        client.send_observation(MAIL)
        client.install_script(['done "Checked"'])
        client.send("input.text.append", {"text": "Check status"})
        follow_up = await client.drain_until("task.updated")
        self.assertEqual([e for e in follow_up if e.type == "history.check"], [])
        await client.close()

        # 2. Unrelated history_offer (different action_id) is preserved on late Mail settlement.
        client2 = await self.open_client(app=MAIL)
        archive2 = await self._run_mail_until_archive_in_flight(client2)
        cmd_id2 = archive2["cmd_id"]
        await self.clock.advance(client2.session.desktop.gesture_timeout)
        await client2.drain_until("task.updated")
        while not client2.socket.sent.empty():
            client2.socket.sent.get_nowait()
        unrelated = server_mod.HistoryOffer(self.server.journal, "unrelated-journal-id", "canvas", FIGMA)
        client2.session.history_offer = unrelated
        client2.send_observation(MAIL, cmd_id=cmd_id2)
        client2.send("action.result", {
            "cmd_id": cmd_id2, "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 3, kept 5",
        })
        for _ in range(6):
            await asyncio.sleep(0)
        self.assertIsNone(client2.session.pending_effect)
        self.assertIs(client2.session.history_offer, unrelated)
        self.assertTrue(client2.socket.sent.empty())

    async def test_overdue_mail_observed_effect_rejected_on_session_invalidation_or_secure_elements(self):
        """G3 Edge Case 2: Current session observation_invalidated, capture_held,
        scope_revoked, or secure/challenge elements in the late snapshot must reject late
        OBSERVED_EFFECT, preserve invalidation flags, and keep the write fence."""
        # 1. Session-level invalidations BEFORE late snapshot.
        for label, trigger in [
            ("ax.invalidated", lambda c: c.send("ax.invalidated", {})),
            ("capture_held", lambda c: c.send("observation.held", {"reason": "capture_held"})),
            ("scope_revoked", lambda c: c.send("observation.held", {"reason": "scope_revoked"})),
        ]:
            with self.subTest(case=label):
                self.start_server(action_timeout=6.0, journal_db=self.root / f"inv-{label}.db")
                c = await self.open_client(app=MAIL)
                archive = await self._run_mail_until_archive_in_flight(c)
                cmd_id = archive["cmd_id"]
                await self.clock.advance(c.session.desktop.gesture_timeout)
                await c.drain_until("task.updated")
                while not c.socket.sent.empty():
                    c.socket.sent.get_nowait()

                trigger(c)
                for _ in range(4):
                    await asyncio.sleep(0)
                c.send_observation(MAIL, cmd_id=cmd_id)
                self.assertEqual((await c.next_event()).type, "error")
                c.send("action.result", {
                    "cmd_id": cmd_id, "ok": True, "verified": True, "approved": True,
                    "partial_change": False, "dispatch_certainty": "observed_effect",
                    "evidence": "Mail archive verified 3, kept 5",
                })
                self.assertEqual((await c.next_event()).type, "error")
                self.assertEqual(self.server.journal.unresolved_count(), 1)
                self.assertIsNotNone(c.session.pending_effect)
                if label == "ax.invalidated":
                    self.assertTrue(c.session.observation_invalidated.is_set())
                elif label == "capture_held":
                    self.assertTrue(c.session.capture_held)
                elif label == "scope_revoked":
                    self.assertTrue(c.session.scope_revoked)
                await c.close()

        # 2. Invalidation arriving BETWEEN late snapshot and late OBSERVED_EFFECT result.
        with self.subTest(case="invalidated_between_snapshot_and_result"):
            self.start_server(action_timeout=6.0, journal_db=self.root / "inv-between.db")
            c = await self.open_client(app=MAIL)
            archive = await self._run_mail_until_archive_in_flight(c)
            cmd_id = archive["cmd_id"]
            await self.clock.advance(c.session.desktop.gesture_timeout)
            await c.drain_until("task.updated")
            while not c.socket.sent.empty():
                c.socket.sent.get_nowait()

            c.send_observation(MAIL, cmd_id=cmd_id)
            for _ in range(4):
                await asyncio.sleep(0)
            c.send("observation.held", {"reason": "scope_revoked"})
            for _ in range(4):
                await asyncio.sleep(0)
            c.send("action.result", {
                "cmd_id": cmd_id, "ok": True, "verified": True, "approved": True,
                "partial_change": False, "dispatch_certainty": "observed_effect",
                "evidence": "Mail archive verified 3, kept 5",
            })
            self.assertEqual((await c.next_event()).type, "error")
            self.assertEqual(self.server.journal.unresolved_count(), 1)
            self.assertTrue(c.session.scope_revoked)
            await c.close()

        # 3. Late snapshot containing a secure control or human verification challenge.
        for label, elements in [
            ("secure_element", [{"ref": 1, "role": "AXTextField", "label": "Password", "frame": [0, 0, 80, 24], "enabled": True, "secure": True}]),
            ("challenge_element", [{"ref": 1, "role": "AXStaticText", "label": "Verify you are human", "frame": [0, 0, 120, 24], "enabled": True}]),
        ]:
            with self.subTest(case=label):
                self.start_server(action_timeout=6.0, journal_db=self.root / f"inv-{label}.db")
                c = await self.open_client(app=MAIL)
                archive = await self._run_mail_until_archive_in_flight(c)
                cmd_id = archive["cmd_id"]
                await self.clock.advance(c.session.desktop.gesture_timeout)
                await c.drain_until("task.updated")
                while not c.socket.sent.empty():
                    c.socket.sent.get_nowait()

                c.send_observation(MAIL, cmd_id=cmd_id, elements=elements)
                self.assertEqual((await c.next_event()).type, "error")
                c.send("action.result", {
                    "cmd_id": cmd_id, "ok": True, "verified": True, "approved": True,
                    "partial_change": False, "dispatch_certainty": "observed_effect",
                    "evidence": "Mail archive verified 3, kept 5",
                })
                self.assertEqual((await c.next_event()).type, "error")
                self.assertEqual(self.server.journal.unresolved_count(), 1)
                await c.close()

    async def test_late_mail_snapshot_cannot_survive_superseding_observation(self):
        for case in ("window", "scope", "same", "secure", "released", "invalid_before", "invalid_after"):
            with self.subTest(case=case):
                self.start_server(journal_db=self.root / f"{case}.db")
                c = await self.open_client(app=MAIL)
                cmd = (await self._run_mail_until_archive_in_flight(c))["cmd_id"]
                await self.clock.advance(c.session.desktop.gesture_timeout)
                await c.drain_until("task.updated")
                offer = c.session.history_offer
                self.assertIsNotNone(offer)
                while not c.socket.sent.empty():
                    c.socket.sent.get_nowait()

                if case != "invalid_before":
                    c.send_observation(MAIL, cmd_id=cmd)
                if case.startswith("invalid"):
                    c.send("ax.invalidated")
                changes = {
                    "window": {"window_id": 999},
                    "scope": {"scope_id": str(uuid.uuid4())},
                    "secure": {"elements": [dict(ref=1, role="AXTextField", label="Password",
                                                 frame=[0, 0, 80, 24], enabled=True, secure=True)]},
                }
                if case == "released":
                    # A review can release a capture hold without a new AX revision.
                    c.send("observation.held", {"reason": "capture_held"})
                    for _ in range(4):
                        await asyncio.sleep(0)
                    self.assertTrue(c.session.capture_held)
                    c.session.release_capture_hold()
                else:
                    c.send_observation(MAIL, **changes.get(case, {}))
                if case in ("window", "scope", "secure"):
                    c.send_observation(MAIL)  # Returning to the original binding cannot revive proof.
                if case == "invalid_before":
                    c.send_observation(MAIL, cmd_id=cmd)
                    self.assertEqual((await c.next_event()).type, "error")
                c.send("action.result", dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                                             dispatch_certainty="observed_effect",
                                             evidence="Mail archive verified 3, kept 5"))
                self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
                self.assertIs(c.session.history_offer, offer)
                self.assertIsNotNone(c.session.pending_effect)
                self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.UNCERTAIN)

                # A genuine refusal still reconciles once, without replaying the command.
                refusal = dict(cmd_id=cmd, ok=False, verified=False, approved=False,
                               dispatch_certainty="not_sent", message="Nothing sent.", retryable=False)
                c.send("action.result", refusal)
                c.send("action.result", refusal)
                self.assertEqual((await c.read("history.withdrawn")).data, {"token": offer.token})
                self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
                self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.NOT_SENT)
                self.assertIsNone(c.session.pending_effect)
                self.assertIsNone(c.session.history_offer)
                await c.close()

    async def test_late_mail_ax_requires_dispatch_capture_generation(self):
        c = await self.open_client(app=MAIL)
        archive = await self._run_mail_until_archive_in_flight(c)
        cmd = archive["cmd_id"]
        generation = archive["permit"]["capture_generation"]
        self.assertEqual(generation, 1)
        await self.clock.advance(c.session.desktop.gesture_timeout)
        await c.drain_until("task.updated")
        while not c.socket.sent.empty():
            c.socket.sent.get_nowait()
        offer = c.session.history_offer
        self.assertIsNotNone(offer)
        receipt = dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                       dispatch_certainty="observed_effect", evidence="Mail archive verified 3, kept 5")
        for bad in (0, 3, "1", True, 1.0, None):
            with self.subTest(generation=repr(bad)):
                c.generation = bad
                c.send_observation(MAIL, cmd_id=cmd)
                self.assertEqual((await c.next_event()).type, "error")
                c.send("action.result", receipt)
                self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
                self.assertEqual(c.session.capture_generation, generation)
                self.assertFalse(c.session.pending_effect.snapshot_matched)
                self.assertIs(c.session.history_offer, offer)
                self.assertEqual(self.server.journal.unresolved_count(), 1)
        c.generation = generation
        c.send_observation(MAIL, cmd_id=cmd)
        c.send("action.result", receipt)
        c.send("action.result", receipt)
        self.assertEqual((await c.read("history.withdrawn")).data, {"token": offer.token})
        self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.VERIFIED)
        self.assertIsNone(c.session.history_offer)
        self.assertIsNone(c.session.pending_effect)

    async def test_cancelled_dispatch_future_preserves_mail_until_timeout_confirmed(self):
        for case in ("receipt_during", "receipt_after", "invalidation", "cancel"):
            with self.subTest(case=case):
                self.start_server(journal_db=self.root / f"cancel-{case}.db")
                c = await self.open_client(app=MAIL)
                cmd = (await self._run_mail_until_archive_in_flight(c))["cmd_id"]
                timer = next(t for t in self.clock._timers if t._delay == c.session.desktop.gesture_timeout)
                future = c.session.desktop.pending[1]
                receipt = dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                               dispatch_certainty="observed_effect", evidence="Mail archive verified 3, kept 5")
                transitions = []
                record = c.session._record_effect

                def observe_record(outcome, **kwargs):
                    transitions.append((outcome, c.session.pending_effect.timed_out))
                    return record(outcome, **kwargs)

                c.session._record_effect = observe_record
                # Wake the socket reader first, then cancel before it gets CPU time.
                c.send_observation(MAIL, cmd_id=cmd)
                if case != "receipt_after":
                    c.send("action.result", receipt)
                if case == "invalidation":
                    c.send("ax.invalidated")
                if case == "cancel":
                    timer._task.cancel()
                else:
                    timer._fire()
                self.assertTrue(future.cancelled())
                for _ in range(15):
                    await asyncio.sleep(0)
                if case == "receipt_after":
                    c.send("action.result", receipt)
                for _ in range(5):
                    await asyncio.sleep(0)
                while not c.socket.sent.empty():
                    self.assertNotIn(c.socket.sent.get_nowait().type, ("action.execute", "task.started", "error"))
                valid = case.startswith("receipt")
                expected = [(JournalStatus.UNCERTAIN, False)]
                if valid:
                    expected.append((JournalStatus.VERIFIED, True))
                self.assertEqual(transitions, expected)
                self.assertEqual(self.server.journal.unresolved_count(), int(not valid))
                self.assertEqual(c.session.pending_effect is None, valid)
                c.send("action.result", receipt)
                self.assertEqual((await c.next_event()).type, "error")
                await c.close()

    async def test_mail_receipt_waits_for_action_vision_cleanup(self):
        for case in ("valid", "refresh", "paused"):
            with self.subTest(case=case):
                self.start_server(journal_db=self.root / f"watch-{case}.db")
                c = await self.open_client(app=MAIL, with_frame=True)
                c.session.action_vision_enabled = True
                c.session.vision.enabled = True
                entered, release = asyncio.Event(), asyncio.Event()

                archive = await self._run_mail_until_archive_in_flight(c, native_refresh=True, picture=True)
                watch = c.session.action_vision
                self.assertIsNotNone(watch)
                gather = asyncio.gather

                def gated_gather(*tasks, **kwargs):
                    pending = gather(*tasks, **kwargs)
                    if watch.worker not in tasks:
                        return pending

                    async def cleanup():
                        entered.set()
                        await release.wait()
                        watch.paused = case == "paused"
                        return await pending

                    return cleanup()

                cmd = archive["cmd_id"]
                try:
                    with patch.object(asyncio, "gather", gated_gather):
                        await self.clock.advance(c.session.desktop.gesture_timeout)
                        await asyncio.wait_for(entered.wait(), 1)
                    self.assertIsNone(c.session.desktop.pending)
                    peer, peer_token = await self._blocked_mail_peer()
                    c.generation += 2
                    c.send_observation(MAIL, cmd_id=cmd, with_frame=True)
                    c.send("action.result", dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                                                 dispatch_certainty="observed_effect",
                                                 evidence="Mail archive verified 3, kept 5"))
                    if case == "refresh":
                        c.send_observation(MAIL, with_frame=True)
                    for _ in range(5):
                        await asyncio.sleep(0)
                    self.assertTrue(c.session.pending_effect.snapshot_matched)
                    self.assertFalse(c.session.pending_effect.timed_out)
                    self.assertEqual(self.server.journal.unresolved_count(), 1)
                    self.assertEqual(peer.session.history_offer.token, peer_token)
                finally:
                    release.set()
                events = await c.drain_until("task.updated")
                self.assertFalse(any(e.type == "history.withdrawn" for e in events))
                if case == "valid":
                    self.assertIsNone(peer.session.history_offer)
                    withdrawn = await peer.read("history.withdrawn", skip={"budget.update"})
                    self.assertEqual(withdrawn.data, {"token": peer_token})
                else:
                    self.assertEqual(peer.session.history_offer.token, peer_token)
                await peer.close()
                self.assertFalse(any(e.type == "action.execute" for e in events))
                self.assertEqual([e.data["code"] for e in events if e.type == "error"],
                                 ["unexpected_observation"] if case == "refresh" else [])
                self.assertEqual(self.server.journal.unresolved_count(), int(case != "valid"))
                self.assertEqual(c.session.pending_effect is None, case == "valid")
                await c.close()

    async def test_mail_timeout_between_installed_ax_and_result(self):
        for case in ("ax", "picture", "refresh", "invalidate", "wrong_scope"):
            with self.subTest(case=case):
                picture = case == "picture"
                self.start_server(journal_db=self.root / f"between-{case}.db")
                c = await self.open_client(app=MAIL, with_frame=picture)
                archive = await self._run_mail_until_archive_in_flight(c, native_refresh=True, picture=picture)
                cmd = archive["cmd_id"]
                revision = c.session.observation_id
                c.generation += 2 if picture else 1
                c.send_observation(MAIL, cmd_id=cmd, with_frame=picture,
                                   scope_id=str(uuid.uuid4()) if case == "wrong_scope" else c.scope_id)
                for _ in range(5):
                    await asyncio.sleep(0)
                self.assertEqual(c.session.observation_id, revision + 1)
                self.assertEqual(c.session.capture_generation, c.generation)
                self.assertFalse(c.session.pending_effect.timed_out)
                await self.clock.advance(c.session.desktop.gesture_timeout)
                await c.drain_until("task.updated")
                offer = c.session.history_offer
                self.assertIsNotNone(offer)
                while not c.socket.sent.empty():
                    self.assertNotEqual(c.socket.sent.get_nowait().type, "action.execute")
                if case == "refresh":
                    c.send_observation(MAIL)
                elif case == "invalidate":
                    c.send("ax.invalidated")
                receipt = dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                               dispatch_certainty="observed_effect", evidence="Mail archive verified 3, kept 5")
                c.send("action.result", receipt)
                c.send("action.result", receipt)
                if case in ("ax", "picture"):
                    self.assertEqual((await c.read("history.withdrawn")).data, {"token": offer.token})
                self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
                if case in ("ax", "picture"):
                    self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.VERIFIED)
                    self.assertIsNone(c.session.pending_effect)
                    self.assertIsNone(c.session.history_offer)
                else:
                    self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
                    self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.UNCERTAIN)
                    self.assertIs(c.session.history_offer, offer)
                    self.assertIsNotNone(c.session.pending_effect)
                await c.close()

    async def test_late_mail_native_post_action_generation(self):
        for picture in (False, True):
            with self.subTest(picture=picture):
                self.start_server(journal_db=self.root / f"native-{picture}.db")
                c = await self.open_client(app=MAIL, with_frame=picture)
                archive = await self._run_mail_until_archive_in_flight(c, native_refresh=True, picture=picture)
                cmd = archive["cmd_id"]
                generation = archive["permit"]["capture_generation"]
                self.assertEqual(generation, 3 if picture else 2)
                await self.clock.advance(c.session.desktop.gesture_timeout)
                await c.drain_until("task.updated")
                while not c.socket.sent.empty():
                    c.socket.sent.get_nowait()
                offer = c.session.history_offer
                self.assertIsNotNone(offer)
                receipt = dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                               dispatch_certainty="observed_effect", evidence="Mail archive verified 3, kept 5")
                successor = generation + (2 if picture else 1)
                for candidate in (generation, successor):
                    c.generation = candidate
                    for change in (dict(display_id=999, with_frame=picture),
                                   dict(display_scale=1.0, with_frame=picture),
                                   dict(with_frame=not picture)):
                        c.send_observation(MAIL, cmd_id=cmd, **change)
                        self.assertEqual((await c.next_event()).data["code"], "unexpected_observation")
                        c.send("action.result", receipt)
                        self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
                        self.assertFalse(c.session.pending_effect.snapshot_matched)
                        self.assertIs(c.session.history_offer, offer)
                        self.assertEqual(self.server.journal.unresolved_count(), 1)
                c.generation = successor
                c.send_observation(MAIL, cmd_id=cmd, with_frame=picture)
                c.send("action.result", receipt)
                c.send("action.result", receipt)
                self.assertEqual((await c.read("history.withdrawn")).data, {"token": offer.token})
                self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
                self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.VERIFIED)
                self.assertEqual(c.session.capture_generation, generation)
                self.assertIsNone(c.session.history_offer)
                self.assertIsNone(c.session.pending_effect)
                await c.close()

    async def test_archive_receipt_must_match_reviewed_counts(self):
        c = await self.open_client(app=MAIL)
        cmd = (await self._run_mail_until_archive_in_flight(c))["cmd_id"]
        await self.clock.advance(c.session.desktop.gesture_timeout)
        await c.drain_until("task.updated")
        while not c.socket.sent.empty():
            c.socket.sent.get_nowait()
        offer = c.session.history_offer
        self.assertIsNotNone(offer)
        c.send_observation(MAIL, cmd_id=cmd)
        receipt = dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                       dispatch_certainty="observed_effect", evidence="Mail archive verified 3, kept 5")
        for bad in (dict(receipt, evidence="Mail archive verified 2, kept 5"),
                    dict(receipt, evidence="Mail archive verified 4, kept 5"),
                    dict(receipt, evidence="Mail archive verified 3, kept 4"),
                    dict(cmd_id=cmd, ok=False, verified=False, change_observed=True,
                         dispatch_certainty="not_sent", message="Nothing sent.")):
            c.send("action.result", bad)
            self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
            self.assertIs(c.session.history_offer, offer)
            self.assertIsNotNone(c.session.pending_effect)
            self.assertEqual(self.server.journal.unresolved_count(), 1)
        c.send("action.result", receipt)
        c.send("action.result", receipt)
        self.assertEqual((await c.read("history.withdrawn")).data, {"token": offer.token})
        self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.VERIFIED)
        self.assertIsNone(c.session.history_offer)
        self.assertIsNone(c.session.pending_effect)

    async def test_in_band_archive_count_mismatch_stays_fenced(self):
        c = await self.open_client(app=MAIL)
        cmd = (await self._run_mail_until_archive_in_flight(c))["cmd_id"]
        c.send_observation(MAIL, cmd_id=cmd)
        c.send("action.result", dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                                     dispatch_certainty="observed_effect",
                                     evidence="Mail archive verified 2, kept 5"))
        events = await c.drain_until("task.updated")
        self.assertNotIn("action.execute", [event.type for event in events])
        self.assertIsNotNone(c.session.pending_effect)
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.UNCERTAIN)

    async def test_late_mail_malformed_optional_flags_preserve_fence(self):
        c = await self.open_client(app=MAIL)
        cmd = (await self._run_mail_until_archive_in_flight(c))["cmd_id"]
        await self.clock.advance(c.session.desktop.gesture_timeout)
        await c.drain_until("task.updated")
        while not c.socket.sent.empty():
            c.socket.sent.get_nowait()
        offer = c.session.history_offer
        refusal = dict(cmd_id=cmd, ok=False, verified=False,
                       dispatch_certainty="not_sent", message="Nothing sent.")
        for key in ("approved", "partial_change", "retryable", "change_observed"):
            for value in (1, 0, "true", None):
                c.send("action.result", {**refusal, key: value})
                self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
                self.assertIs(c.session.history_offer, offer)
                self.assertIsNotNone(c.session.pending_effect)
                self.assertEqual(self.server.journal.unresolved_count(), 1)
        c.send_observation(MAIL, cmd_id=cmd)
        c.send_observation(MAIL, cmd_id=cmd)
        self.assertEqual((await c.next_event()).data["code"], "unexpected_observation")
        receipt = dict(cmd_id=cmd, ok=True, verified=True, approved=True,
                       dispatch_certainty="observed_effect", evidence="Mail archive verified 3, kept 5")
        c.send("action.result", dict(receipt, retryable=True))
        self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        c.send("action.result", receipt)
        c.send("action.result", receipt)
        self.assertEqual((await c.read("history.withdrawn")).data, {"token": offer.token})
        self.assertEqual((await c.next_event()).data["code"], "unexpected_result")
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.VERIFIED)
        self.assertIsNone(c.session.history_offer)

    async def test_overdue_mail_not_sent_reconciles_on_changed_window_without_restoring_authority(self):
        """G3 Edge Case 3: When Mail precommit refuses with NOT_SENT because the window/scope
        changed or capture was held before commit, the stale ax.elements is rejected (blocking
        OBSERVED_EFFECT), while the authenticated same-session cmd_id-matched NOT_SENT receipt
        still clears the false UNCERTAIN fence and matching history_offer without restoring
        authority or resuming. Contradictory/uncertain/duplicate NOT_SENT payloads fail closed."""
        # 1. Changed window + observation_invalidated + authenticated NOT_SENT reconciles cleanly.
        client = await self.open_client(app=MAIL)
        archive = await self._run_mail_until_archive_in_flight(client)
        cmd_id = archive["cmd_id"]
        await self.clock.advance(client.session.desktop.gesture_timeout)
        await client.drain_until("task.updated")
        while not client.socket.sent.empty():
            client.socket.sent.get_nowait()
        self.assertIsNotNone(client.session.history_offer)

        # Window changed and session invalidated before Swift refused pre-commit.
        client.send("ax.invalidated", {})
        for _ in range(4):
            await asyncio.sleep(0)
        client.send_observation(MAIL, window_id=999, scope_id=str(uuid.uuid4()), cmd_id=cmd_id)
        self.assertEqual((await client.next_event()).type, "error")

        # Contradictory or uncertain payloads must NOT reconcile.
        for bad in [
            {"cmd_id": cmd_id, "ok": False, "verified": False, "approved": True, "partial_change": False,
             "dispatch_certainty": "not_sent", "message": "Contradictory approved flag", "evidence": ""},
            {"cmd_id": cmd_id, "ok": True, "verified": False, "partial_change": False,
             "dispatch_certainty": "not_sent", "message": "Contradictory ok flag", "evidence": ""},
            {"cmd_id": cmd_id, "ok": False, "verified": True, "partial_change": False,
             "dispatch_certainty": "not_sent", "message": "Contradictory verified flag", "evidence": ""},
            {"cmd_id": cmd_id, "ok": False, "verified": False, "partial_change": False,
             "dispatch_certainty": "not_sent", "message": "Claimed effect", "evidence": "Mail archive verified 3, kept 5"},
            {"cmd_id": cmd_id, "ok": False, "verified": False, "partial_change": False,
             "dispatch_certainty": "not_sent", "message": "   ", "evidence": ""},
            {"cmd_id": cmd_id, "ok": False, "verified": False, "partial_change": True,
             "dispatch_certainty": "not_sent", "message": "Partial change cannot be not_sent", "evidence": ""},
            {"cmd_id": cmd_id, "ok": False, "verified": False, "partial_change": False,
             "dispatch_certainty": "possibly_sent", "message": "Uncertain", "evidence": ""},
            {"cmd_id": "foreign-cmd", "ok": False, "verified": False, "partial_change": False,
             "dispatch_certainty": "not_sent", "message": "Wrong cmd", "evidence": ""},
        ]:
            client.send("action.result", bad)
            self.assertEqual((await client.next_event()).type, "error", f"Must reject: {bad}")
            self.assertEqual(self.server.journal.unresolved_count(), 1)

        # Authenticated same-session NOT_SENT for exact cmd_id clears false fence & matching offer,
        # while keeping observation_invalidated intact and emitting no dispatch/resume.
        client.send("action.result", {
            "cmd_id": cmd_id, "ok": False, "verified": False, "retryable": False,
            "partial_change": False, "dispatch_certainty": "not_sent",
            "message": "Mail changed. Nothing was sent.", "evidence": "",
        })
        for _ in range(6):
            await asyncio.sleep(0)
        replies = []
        while not client.socket.sent.empty():
            replies.append(client.socket.sent.get_nowait())
        self.assertEqual([e for e in replies if e.type in ("error", "action.execute")], [])
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.NOT_SENT)
        self.assertIsNone(client.session.pending_effect)
        self.assertIsNone(client.session.history_offer)
        self.assertTrue(client.session.observation_invalidated.is_set(), "NOT_SENT must never restore invalidated authority")

        # Duplicate replay after reconciliation is rejected.
        client.send("action.result", {
            "cmd_id": cmd_id, "ok": False, "verified": False, "retryable": False,
            "partial_change": False, "dispatch_certainty": "not_sent",
            "message": "Mail changed. Nothing was sent.", "evidence": "",
        })
        self.assertEqual((await client.next_event()).type, "error")

    async def test_overdue_mail_archive_not_sent_receipt_after_timeout_clears_false_fence(self):
        """If Mail refuses before commit and responds after timeout with
        dispatch_certainty='not_sent', the late receipt must reconcile ActionJournal to
        NOT_SENT without auto-retrying or leaving Mail falsely fenced."""
        client = await self.open_client(app=MAIL)
        archive = await self._run_mail_until_archive_in_flight(client)
        cmd_id = archive["cmd_id"]

        await self.clock.advance(client.session.desktop.gesture_timeout)
        events = await client.drain_until("task.updated")
        self.assertEqual(events[-1].data["task"]["status"], "timeout")
        self.assertEqual(self.server.journal.unresolved_count(), 1)

        await self.clock.advance(0.4)
        client.send_observation(MAIL, cmd_id=cmd_id)
        client.send("action.result", {
            "cmd_id": cmd_id,
            "ok": False,
            "verified": False,
            "retryable": True,
            "partial_change": False,
            "dispatch_certainty": "not_sent",
            "message": "Mail changed. Nothing was sent.",
            "evidence": "",
        })
        for _ in range(6):
            await asyncio.sleep(0)

        late_replies = []
        while not client.socket.sent.empty():
            late_replies.append(client.socket.sent.get_nowait())
        late_errors = [e.data for e in late_replies if e.type == "error"]
        late_dispatches = [e.data for e in late_replies if e.type == "action.execute"]

        self.assertEqual(late_dispatches, [], "Late not_sent receipt must not auto-retry on timed-out turn")
        self.assertEqual(late_errors, [], f"Overdue not_sent Mail receipt was rejected: {late_errors}")
        self.assertEqual(
            self.server.journal.unresolved_count(),
            0,
            "Late not_sent Mail receipt must clear the false UNCERTAIN fence",
        )
        self.assertEqual(self.server.journal.recent(1)[0].status, JournalStatus.NOT_SENT)

    async def test_overdue_mail_stale_foreign_duplicate_and_unverified_receipts_never_clear_fence(self):
        """Negative safety: foreign cmd_id, foreign session, stale window/scope observation,
        unapproved/dispatched/wrong-count Mail receipts, and duplicate replays must NEVER
        clear the Mail write fence or allow another Mail mutation."""
        client = await self.open_client(app=MAIL)
        archive = await self._run_mail_until_archive_in_flight(client)
        cmd_id = archive["cmd_id"]

        await self.clock.advance(client.session.desktop.gesture_timeout)
        events = await client.drain_until("task.updated")
        self.assertEqual(events[-1].data["task"]["status"], "timeout")
        # Drain budget.update if emitted after task.updated.
        while not client.socket.sent.empty():
            client.socket.sent.get_nowait()
        self.assertEqual(self.server.journal.unresolved_count(), 1)

        bad_cases = [
            # 1. Foreign cmd_id
            (None, {"cmd_id": "foreign-mail-cmd", "ok": True, "verified": True, "approved": True,
                    "partial_change": False, "dispatch_certainty": "observed_effect",
                    "evidence": "Mail archive verified 3, kept 5"}),
            # 2. Foreign session ID
            ("foreign-session-id", {"cmd_id": cmd_id, "ok": True, "verified": True, "approved": True,
                                    "partial_change": False, "dispatch_certainty": "observed_effect",
                                    "evidence": "Mail archive verified 3, kept 5"}),
            # 3. Unapproved Mail receipt
            (None, {"cmd_id": cmd_id, "ok": True, "verified": True, "approved": False,
                    "partial_change": False, "dispatch_certainty": "observed_effect",
                    "evidence": "Mail archive verified 3, kept 5"}),
            # 4. Dispatched-only Mail receipt (missing verified proof)
            (None, {"cmd_id": cmd_id, "ok": True, "verified": False, "approved": True,
                    "partial_change": False, "dispatch_certainty": "dispatched",
                    "change_observed": True, "evidence": "Sent"}),
            # 5. Wrong keep count in Mail proof
            (None, {"cmd_id": cmd_id, "ok": True, "verified": True, "approved": True,
                    "partial_change": False, "dispatch_certainty": "observed_effect",
                    "evidence": "Mail archive verified 3, kept 2"}),
            # 6. Duplicate replay of foreign/bad receipt
            (None, {"cmd_id": cmd_id, "ok": True, "verified": False, "approved": True,
                    "partial_change": False, "dispatch_certainty": "possibly_sent",
                    "evidence": ""}),
        ]

        # Stale observation with wrong window_id and wrong scope_id before bad receipts.
        client.send_observation(MAIL, window_id=999, scope_id=str(uuid.uuid4()), cmd_id=cmd_id)
        for _ in range(3):
            await asyncio.sleep(0)
        stale_reply = await client.next_event()
        self.assertEqual(stale_reply.type, "error")

        for session_override, payload in bad_cases:
            client.send("action.result", payload, session=session_override)
            reply = await client.next_event()
            self.assertEqual(reply.type, "error", f"Bad receipt must be rejected: {payload}")
            self.assertEqual(self.server.journal.unresolved_count(), 1)
            self.assertIsNotNone(client.session.pending_effect)

        # Restart server on the same journal DB and verify another Mail mutation is still blocked.
        await client.close()
        self.start_server(action_timeout=6.0)
        fresh = await self.open_client(app=MAIL)
        fresh.install_script([f"mail archive {MAIL_SCOPE} 5"])
        fresh.send("input.text.append", {"text": MAIL_GOAL})
        outcome = await fresh.drain_until("task.updated")
        self.assertEqual(outcome[-1].data["task"]["status"], "handoff")
        self.assertEqual(fresh.dispatched, [], "Another Mail mutation must remain blocked after bad receipts")

    async def test_mail_dispatch_timeout_budget_covers_permit_and_fits_task_extension(self):
        """Timeout budget invariant: gesture_timeout must leave >= 3s post-permit headroom
        for Mail press + 2x AX snapshot settle + observeTarget, AND must not exceed
        recovery.NATIVE_QUESTION_S (otherwise task_timeout cuts off DesktopDispatch)."""
        # Production default server uses action_timeout=12.0.
        default_server = self.start_server(action_timeout=12.0)
        default_client = await self.open_client(app=MAIL)
        default_gesture_timeout = default_client.session.desktop.gesture_timeout
        permit_ttl = 35.0  # safety.PermitIssuer.issue(..., native_question=True)

        # Short custom timeouts also need room for native readback.
        short_server = self.start_server(action_timeout=6.0)
        short_client = await self.open_client(app=MAIL)
        short_gesture_timeout = short_client.session.desktop.gesture_timeout

        with self.subTest("short_timeout_headroom"):
            self.assertGreaterEqual(
                short_gesture_timeout - permit_ttl,
                3.0,
                f"gesture_timeout ({short_gesture_timeout}s) leaves only "
                f"{short_gesture_timeout - permit_ttl:.1f}s beyond 35s permit for Mail settle + observeTarget",
            )
        with self.subTest("task_timeout_covers_default_dispatch"):
            self.assertGreaterEqual(
                recovery_mod.NATIVE_QUESTION_S,
                default_gesture_timeout,
                f"recovery.NATIVE_QUESTION_S ({recovery_mod.NATIVE_QUESTION_S}s) is shorter than "
                f"default DesktopDispatch.gesture_timeout ({default_gesture_timeout}s)",
            )
        _ = default_server, short_server

    async def test_mail_stale_revision_after_not_sent_archive_invalidates_prepared_mail(self):
        """Stale revision: after mail prepare succeeds and mail archive fails with
        not_sent (retryable=True) because Mail changed, Python must invalidate
        prepared_mail instead of re-dispatching mail archive without a fresh prepare."""
        client = await self.open_client(app=MAIL)
        # Planner retries mail archive directly on turn 3 without a fresh mail prepare.
        client.install_script([
            f"mail prepare {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            f"mail archive {MAIL_SCOPE} 5",
            'done "Finished"',
        ])
        client.send("input.text.append", {"text": MAIL_GOAL})

        prepare = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(prepare["args"]["operation"], "prepare")
        client.send_observation(MAIL, cmd_id=prepare["cmd_id"])
        client.send("action.result", {
            "cmd_id": prepare["cmd_id"],
            "ok": True,
            "verified": True,
            "approved": True,
            "partial_change": False,
            "dispatch_certainty": "observed_effect",
            "evidence": "Mail selection verified 3, kept 5",
        })

        first_archive = (await client.read("action.execute", skip={"task.progress"})).data
        self.assertEqual(first_archive["args"]["operation"], "archive")
        client.send_observation(MAIL, cmd_id=first_archive["cmd_id"])
        client.send("action.result", {
            "cmd_id": first_archive["cmd_id"],
            "ok": False,
            "verified": False,
            "retryable": True,
            "partial_change": False,
            "dispatch_certainty": "not_sent",
            "message": "Mail changed. Nothing was sent. Messages were already selected. Review the message list again.",
            "evidence": "",
        })

        # Observe what the real server emits next: either task.updated (blocked/failed)
        # or a second action.execute (stale-revision mail archive without fresh prepare).
        next_ev = await client.next_event()
        while next_ev.type == "task.progress":
            next_ev = await client.next_event()
        if next_ev.type == "action.execute":
            client.send("task.dismiss")
            await client.drain_until("task.updated")
        self.assertNotEqual(
            next_ev.type,
            "action.execute",
            f"Server re-dispatched {next_ev.data.get('args', {}).get('operation')!r} on stale "
            f"prepared_mail without requiring a fresh mail prepare",
        )

    async def test_mail_stop_and_pause_resume_fences(self):
        """Stop during in-flight Mail archive keeps fence until matching history.checked;
        Pause with task.unsent allows one-use resume, while Pause without task.unsent
        blocks resume."""
        # 1. Stop during in-flight Mail archive.
        client = await self.open_client(app=MAIL)
        archive = await self._run_mail_until_archive_in_flight(client)
        cmd_id = archive["cmd_id"]

        client.send("task.dismiss")
        notice = (await client.read("history.check")).data
        self.assertEqual(notice["kind"], "mail")
        self.assertEqual(notice["app"], MAIL)
        self.assertEqual(notice["cmd_id"], cmd_id)
        stopped = (await client.read("task.updated")).data["task"]
        self.assertEqual(stopped["status"], "stopped")
        self.assertEqual(self.server.journal.unresolved_count(), 1)

        # Wrong token and late duplicate receipt cannot clear the Stop fence.
        client.send("history.checked", {"token": "wrong-token"})
        self.assertFalse((await client.read("history.result")).data["released"])
        client.send("action.result", {
            "cmd_id": cmd_id,
            "ok": True,
            "verified": True,
            "approved": True,
            "partial_change": False,
            "dispatch_certainty": "observed_effect",
            "evidence": "Mail archive verified 3, kept 5",
        })
        self.assertEqual((await client.next_event()).type, "error")
        self.assertEqual(self.server.journal.unresolved_count(), 1)

        # Another Mail archive on a fresh session is blocked while Stop fence is active.
        challenger = await self.open_client(app=MAIL)
        challenger.install_script([f"mail archive {MAIL_SCOPE} 5"])
        challenger.send("input.text.append", {"text": MAIL_GOAL})
        self.assertEqual((await challenger.drain_until("task.updated"))[-1].data["task"]["status"], "handoff")
        self.assertEqual(challenger.dispatched, [])

        # Matching token clears the Stop fence exactly once.
        client.send("history.checked", {"token": notice["token"]})
        released = (await client.read("history.result")).data
        self.assertTrue(released["released"])
        self.assertEqual(released["token"], notice["token"])
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        client.send("history.checked", {"token": notice["token"]})
        self.assertFalse((await client.read("history.result")).data["released"])
        await client.close()

        # 2. Pause during in-flight Mail archive WITHOUT task.unsent -> uncertain, no resume_id.
        p1 = await self.open_client(app=MAIL)
        await self._run_mail_until_archive_in_flight(p1)
        p1.send("task.pause")
        await p1.read("task.pausing")
        paused = (await p1.read("task.paused", skip={"task.updated", "history.check", "budget.update"})).data
        self.assertIsNone(paused["resume_id"])
        self.assertTrue(paused["uncertain"])
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        await p1.close()

        # Clear fence cleanly so sub-case 3 tests Pause WITH proven task.unsent.
        unresolved = self.server.journal.unresolved()
        self.assertEqual(len(unresolved), 1)
        self.assertTrue(self.server.journal.release_checked(unresolved[0].action_id))

        # 3. Pause during in-flight Mail archive WITH proven task.unsent -> reconciles NOT_SENT
        # and emits a one-use resume_id that cannot be replayed twice.
        p2 = await self.open_client(app=MAIL)
        archive2 = await self._run_mail_until_archive_in_flight(p2)
        p2.send("task.pause")
        await p2.read("task.pausing")
        p2.send("task.unsent", {"cmd_id": archive2["cmd_id"]})
        paused2 = (await p2.read("task.paused", skip={"task.updated", "budget.update"})).data
        self.assertFalse(paused2["uncertain"])
        resume_id = paused2["resume_id"]
        self.assertIsInstance(resume_id, str)
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        await p2.close()

        # Resume on a fresh session consumes the one-use checkpoint; a second resume fails closed.
        r1 = await self.open_client(app=MAIL)
        r1.install_script([f"mail prepare {MAIL_SCOPE} 5", f"mail archive {MAIL_SCOPE} 5", 'done "Finished"'])
        r1.send("task.resume", {"resume_id": resume_id, "text": "Resume"})
        resumed_cmd = (await r1.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertNotEqual(resumed_cmd["cmd_id"], archive2["cmd_id"])
        r1.send("task.dismiss")
        await r1.drain_until("task.updated")
        await r1.close()
        for row in self.server.journal.unresolved():
            self.server.journal.release_checked(row.action_id)

        r2 = await self.open_client(app=MAIL)
        r2.send("task.resume", {"resume_id": resume_id, "text": "Resume"})
        replay_done = await r2.drain_until("task.updated")
        self.assertEqual(replay_done[-1].data["task"]["status"], "blocked")
        self.assertEqual(r2.dispatched, [], "Replayed resume_id must never dispatch again")


class TestUnresolvedDrawingWriteFence(_OfflineHarness):
    """Unverified drawing receipts must fence subsequent strokes."""

    UNVERIFIED_DRAW_RESULT = {
        "ok": True,
        "verified": False,
        "partial_change": False,
        "dispatch_certainty": "dispatched",
        "change_observed": False,
        "approved": True,
        "evidence": "I sent the gesture but couldn’t verify the change on the canvas.",
    }

    async def test_unverified_canvas_draw_must_keep_write_fence_against_changed_second_stroke_same_session(self):
        """When canvas draw completes input but CanvasVerification fails
        (ManipulationDispatch.swift:325 returns ok=True, verified=False, dispatched,
        change_observed=False), the write fence MUST stay up and block a changed second
        stroke in the same session."""
        client = await self.open_client(app=FIGMA, with_frame=True)
        client.install_script([STROKE_1, STROKE_2, 'done "Finished"'])
        client.send("input.text.append", {"text": "Draw two strokes on the canvas"})

        first = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(first["kind"], "canvas")
        self.assertEqual(first["args"]["canvas_op"], "draw")
        self.assertEqual(first["args"]["points"], "10,20;100,120")

        client.send_observation(FIGMA, cmd_id=first["cmd_id"], with_frame=True)
        client.send("action.result", {"cmd_id": first["cmd_id"], **self.UNVERIFIED_DRAW_RESULT})

        # Observe whether the real handler dispatches the changed second stroke.
        second_stroke_dispatched = False
        while True:
            ev = await client.next_event()
            if ev.type == "action.execute":
                second_stroke_dispatched = True
                # Fail fast if a second stroke was dispatched; dismiss so cleanup finishes cleanly.
                client.send("task.dismiss")
                await client.drain_until("task.updated")
                break
            if ev.type == "task.updated":
                break

        self.assertFalse(
            second_stroke_dispatched,
            "Unverified drawing cleared the write fence and allowed a changed second stroke "
            f"({STROKE_2!r}) to dispatch in the same session! Dispatched: {[c['args'].get('points') for c in client.dispatched]}",
        )
        self.assertEqual(len(client.dispatched), 1)
        self.assertIsNotNone(
            client.session.pending_effect,
            "session.pending_effect must remain set after unverified drawing",
        )
        self.assertEqual(
            self.server.journal.unresolved_count(),
            1,
            "ActionJournal must retain an unresolved fence after unverified drawing",
        )

    async def test_unverified_canvas_draw_must_keep_write_fence_across_reconnect_and_restart(self):
        """O1 Finding 2 (cross-session/restart): Even after disconnect and server restart,
        ActionJournal must block a changed second stroke on the same canvas window when
        the prior drawing was unverified (reason must NOT be bypassed as 'accepted')."""
        s1 = await self.open_client(app=FIGMA, with_frame=True)
        s1.install_script([STROKE_1, 'done "Finished"'])
        s1.send("input.text.append", {"text": "Draw the first stroke on the canvas"})

        first = (await s1.read("action.execute", skip={"task.started", "task.progress"})).data
        s1.send_observation(FIGMA, cmd_id=first["cmd_id"], with_frame=True)
        s1.send("action.result", {"cmd_id": first["cmd_id"], **self.UNVERIFIED_DRAW_RESULT})
        await s1.drain_until("task.updated")
        await s1.close()

        # Restart server on the same SQLite ActionJournal DB and try a changed second stroke.
        self.start_server(action_timeout=6.0)
        s2 = await self.open_client(app=FIGMA, with_frame=True)
        s2.install_script([STROKE_2, 'done "Finished"'])
        s2.send("input.text.append", {"text": "Draw a different second stroke on the canvas"})

        second_dispatched = False
        terminal_status = None
        while True:
            ev = await s2.next_event()
            if ev.type == "action.execute":
                second_dispatched = True
                s2.send("task.dismiss")
                await s2.drain_until("task.updated")
                break
            if ev.type == "task.updated":
                terminal_status = ev.data["task"]["status"]
                break

        self.assertFalse(
            second_dispatched,
            "Unverified drawing bypassed ActionJournal.check_overlap (reason='accepted') "
            "and allowed a changed second stroke after restart!",
        )
        self.assertEqual(terminal_status, "handoff")
        self.assertEqual(s2.dispatched, [])

    async def test_unverified_canvas_handwriting_must_keep_write_fence_against_changed_second_stroke(self):
        """O1 Finding 2 (handwriting): Unverified canvas handwriting must also keep the
        write fence and prevent a changed second stroke from dispatching."""
        client = await self.open_client(app=FIGMA, with_frame=True)
        client.install_script([HANDWRITING_1, STROKE_2, 'done "Finished"'])
        client.send("input.text.append", {"text": "Write Hello and draw a stroke on the canvas"})

        first = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(first["kind"], "canvas")
        self.assertEqual(first["args"]["canvas_op"], "handwriting")

        client.send_observation(FIGMA, cmd_id=first["cmd_id"], with_frame=True)
        client.send("action.result", {"cmd_id": first["cmd_id"], **self.UNVERIFIED_DRAW_RESULT})

        second_dispatched = False
        while True:
            ev = await client.next_event()
            if ev.type == "action.execute":
                second_dispatched = True
                client.send("task.dismiss")
                await client.drain_until("task.updated")
                break
            if ev.type == "task.updated":
                break

        self.assertFalse(
            second_dispatched,
            "Unverified canvas handwriting cleared the write fence and dispatched a changed second stroke!",
        )
        self.assertEqual(len(client.dispatched), 1)
        self.assertIsNotNone(client.session.pending_effect)

    async def test_unresolved_drawing_stale_foreign_duplicate_receipts_never_clear_fence_for_second_stroke(self):
        """Negative safety: after an overdue/timed-out drawing, stale observations,
        foreign cmd_ids, foreign sessions, duplicate receipts, and late unverified
        dispatched receipts must NEVER clear the fence or allow a changed second stroke."""
        client = await self.open_client(app=FIGMA, with_frame=True)
        client.install_script([STROKE_1, STROKE_2, 'done "Finished"'])
        client.send("input.text.append", {"text": "Draw on the canvas"})

        first = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        cmd_id = first["cmd_id"]

        # Advance synthetic clock past gesture_timeout so drawing times out as POSSIBLY_SENT.
        await self.clock.advance(client.session.desktop.gesture_timeout)
        events = await client.drain_until("task.updated")
        self.assertEqual(events[-1].data["task"]["status"], "timeout")
        while not client.socket.sent.empty():
            client.socket.sent.get_nowait()
        self.assertEqual(self.server.journal.unresolved_count(), 1)
        self.assertIsNotNone(client.session.pending_effect)

        # Stale observation (wrong window_id + wrong scope_id) must be rejected.
        client.send_observation(FIGMA, window_id=999, scope_id=str(uuid.uuid4()), cmd_id=cmd_id)
        self.assertEqual((await client.next_event()).type, "error")

        # Foreign cmd_id, foreign session, duplicate, and late unverified dispatched receipts.
        for session_override, payload in [
            (None, {"cmd_id": "foreign-stroke", "ok": True, "verified": True, "partial_change": False,
                    "dispatch_certainty": "observed_effect", "evidence": "I saw the drawing along the sent path."}),
            ("foreign-session", {"cmd_id": cmd_id, "ok": True, "verified": True, "partial_change": False,
                                 "dispatch_certainty": "observed_effect",
                                 "evidence": "I saw the drawing along the sent path."}),
            (None, {"cmd_id": cmd_id, **self.UNVERIFIED_DRAW_RESULT}),
            (None, {"cmd_id": cmd_id, **self.UNVERIFIED_DRAW_RESULT}),
        ]:
            client.send("action.result", payload, session=session_override)
            self.assertEqual((await client.next_event()).type, "error")
            self.assertEqual(self.server.journal.unresolved_count(), 1)
            self.assertIsNotNone(client.session.pending_effect)

        # Prove a changed second stroke is blocked even after reconnect + restart.
        await client.close()
        self.start_server(action_timeout=6.0)
        fresh = await self.open_client(app=FIGMA, with_frame=True)
        fresh.install_script([STROKE_2, 'done "Finished"'])
        fresh.send("input.text.append", {"text": "Draw a different second stroke"})
        done = await fresh.drain_until("task.updated")
        self.assertEqual(done[-1].data["task"]["status"], "handoff")
        self.assertEqual(fresh.dispatched, [], "Changed second stroke must stay blocked while drawing is unresolved")

    async def test_drawing_stop_fences_changed_second_stroke_until_matching_history_check(self):
        """Stop during in-flight drawing fences a changed second stroke across sessions
        until the exact cmd_id-bound history.checked token is acknowledged."""
        client = await self.open_client(app=FIGMA, with_frame=True)
        client.install_script([STROKE_1, 'done "Finished"'])
        client.send("input.text.append", {"text": "Draw a short stroke on the canvas"})

        first = (await client.read("action.execute", skip={"task.started", "task.progress"})).data
        client.send("task.dismiss")
        notice = (await client.read("history.check")).data
        self.assertEqual(notice["kind"], "canvas")
        self.assertEqual(notice["app"], FIGMA)
        self.assertEqual(notice["cmd_id"], first["cmd_id"])
        self.assertEqual((await client.read("task.updated")).data["task"]["status"], "stopped")
        self.assertEqual(self.server.journal.unresolved_count(), 1)

        # Before history.checked, a changed second stroke on a new session must be blocked.
        blocked = await self.open_client(app=FIGMA, with_frame=True)
        blocked.install_script([STROKE_2, 'done "Finished"'])
        blocked.send("input.text.append", {"text": "Draw a different second stroke"})
        self.assertEqual((await blocked.drain_until("task.updated"))[-1].data["task"]["status"], "handoff")
        self.assertEqual(blocked.dispatched, [])
        await blocked.close()

        # Wrong token and duplicate result cannot clear.
        client.send("history.checked", {"token": "not-the-token"})
        self.assertFalse((await client.read("history.result")).data["released"])
        client.send("action.result", {"cmd_id": first["cmd_id"], **self.UNVERIFIED_DRAW_RESULT})
        self.assertEqual((await client.next_event()).type, "error")
        self.assertEqual(self.server.journal.unresolved_count(), 1)

        # Matching token releases the fence; a fresh session can now dispatch STROKE_2 with new cmd_id.
        client.send("history.checked", {"token": notice["token"]})
        self.assertTrue((await client.read("history.result")).data["released"])
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        await client.close()

        fresh = await self.open_client(app=FIGMA, with_frame=True)
        fresh.install_script([STROKE_2, 'done "Finished"'])
        fresh.send("input.text.append", {"text": "Draw a different second stroke"})
        second = (await fresh.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertNotEqual(second["cmd_id"], first["cmd_id"])
        self.assertNotEqual(second["permit"]["permit_id"], first["permit"]["permit_id"])
        self.assertEqual(second["args"]["points"], "30,40;200,230")
        fresh.send("task.dismiss")
        await fresh.drain_until("task.updated")

    async def test_unverified_canvas_draw_recovers_only_after_explicit_history_check(self):
        """After an unverified drawing fences a changed second stroke, explicit
        history.checked reconciliation releases the fence once so a new stroke can run."""
        s1 = await self.open_client(app=FIGMA, with_frame=True)
        s1.install_script([STROKE_1, 'done "Finished"'])
        s1.send("input.text.append", {"text": "Draw the first stroke on the canvas"})

        first = (await s1.read("action.execute", skip={"task.started", "task.progress"})).data
        s1.send_observation(FIGMA, cmd_id=first["cmd_id"], with_frame=True)
        s1.send("action.result", {"cmd_id": first["cmd_id"], **self.UNVERIFIED_DRAW_RESULT})
        await s1.drain_until("task.updated")
        await s1.close()

        # Second session hits the fence and receives a one-use history.check token.
        s2 = await self.open_client(app=FIGMA, with_frame=True)
        s2.install_script([STROKE_2, 'done "Finished"'])
        s2.send("input.text.append", {"text": "Draw a different second stroke on the canvas"})
        notice = (await s2.read("history.check", skip={"task.started", "task.progress"})).data
        self.assertEqual(notice["kind"], "canvas")
        self.assertEqual(notice["app"], FIGMA)
        self.assertIsInstance(notice["token"], str)
        blocked = await s2.drain_until("task.updated")
        self.assertEqual(blocked[-1].data["task"]["status"], "handoff")
        self.assertEqual(s2.dispatched, [])

        # Explicit history.checked clears the fence once; a fresh session can then dispatch.
        s2.send("history.checked", {"token": notice["token"]})
        self.assertTrue((await s2.read("history.result", skip={"budget.update"})).data["released"])
        self.assertEqual(self.server.journal.unresolved_count(), 0)
        await s2.close()

        s3 = await self.open_client(app=FIGMA, with_frame=True)
        s3.install_script([STROKE_2, 'done "Finished"', "complete"])
        s3.send("input.text.append", {"text": "Draw the second stroke now"})
        second = (await s3.read("action.execute", skip={"task.started", "task.progress"})).data
        self.assertEqual(second["args"]["points"], "30,40;200,230")
        s3.send_observation(FIGMA, cmd_id=second["cmd_id"], with_frame=True)
        s3.send("action.result", {
            "cmd_id": second["cmd_id"], "ok": True, "verified": True, "approved": True,
            "partial_change": False, "dispatch_certainty": "observed_effect",
            "evidence": "I saw the drawing along the sent path.",
        })
        done = (await s3.drain_until("task.updated"))[-1].data["task"]
        self.assertEqual(done["status"], "completed")


if __name__ == "__main__":
    unittest.main()
