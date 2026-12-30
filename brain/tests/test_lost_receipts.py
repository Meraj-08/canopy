"""Offline native dispatches against a disposable, reopened database."""
import asyncio
import secrets
import sqlite3
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

if __package__:
    from .test_voice_session import Socket
else:
    from test_voice_session import Socket

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import parse_command
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import AXElement, Envelope, MediaRequirement, make_owner_proof
from canopy_brain.providers import ProviderSpec
from canopy_brain.server import CanopyBrainServer
from canopy_brain.storage import JournalStatus

TEXT = "com.apple.TextEdit"
TYPE = 'type "disposable paragraph"'
CANVAS = "canvas draw 10 20 100 120"
ARCHIVE = 'mail archive Work Inbox "disposable message" 5'


def observe(s, app):
    s.active_app = app
    s.update_elements([AXElement(1, "AXTextArea", "Editor", (0, 0, 30, 30), focused=True)], window_id=700)
    s.scope_id = "private scope"
    s.media_requirement = MediaRequirement.IMAGE_REQUIRED
    s.screen_authorized = True
    s.bound_window_id = 700
    s.bound_display_id = 102
    s.bound_display_scale = 2.0
    s.capture_generation = 4
    s.latest_frame_seq = 12
    s.latest_frame_jpeg = b"\xff\xd8\xff\xd9"
    s.frame_observation = s.observation_id


def connect(brain, app, writes, reply=None, private=False):
    nonce = secrets.token_hex()
    s, _ = brain._create(dict(private_history=private, mode="drive", drive_consent=True, owner_nonce=nonce,
                              owner_proof=make_owner_proof(brain.owner_token, nonce)), SimpleNamespace(send=None))
    observe(s, app)

    async def send(raw):
        data = Envelope.from_json(raw).data
        writes.append(data["cmd_id"])
        if reply is None:
            raise ConnectionResetError()
        s.desktop.receive(Envelope("action.result", dict(cmd_id=data["cmd_id"], **reply), session=s.session_id))

    s.desktop = DesktopDispatch(s.session_id, send, 1)
    s.enable_general_act()
    return s


VERIFIED = dict(ok=True, verified=True, dispatch_certainty="observed_effect",
                evidence="AX selection replacement matched")


class LostReceipts(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = self.root / "brain.db"
        self.writes = []
        self.restart()

    def restart(self):
        if hasattr(self, "brain"):
            self.brain.journal.close()
        self.brain = CanopyBrainServer(owner_token=secrets.token_hex(), journal_db=self.path,
                                       providers=[ProviderSpec("ollama", "fixture")])
        self.addCleanup(self.brain.journal.close)

    async def attempt(self, line=TYPE, app=TEXT, reply=None):
        return await connect(self.brain, app, self.writes, reply).process_command(parse_command(line))

    async def test_lost_mail_inspections_do_not_fence_archive(self):
        for operation in ("read", "search"):
            await self.attempt(f'mail {operation} Work Inbox "disposable message"', "com.apple.mail")
            self.restart()
            self.assertEqual(self.brain.journal.unresolved_count(), 0)
        await self.attempt(ARCHIVE, "com.apple.mail")
        self.assertEqual(len(self.writes), 3)
        self.assertEqual(self.brain.journal.unresolved_count(), 1)

    async def test_disconnect_and_restart(self):
        for app, line in [(TEXT, TYPE), ("com.figma.Desktop", CANVAS), ("com.apple.mail", ARCHIVE)]:
            with self.subTest(line=line):
                self.writes.clear()
                first = await self.attempt(line, app)
                self.assertEqual(first["dispatch_certainty"], "possibly_sent")
                self.assertEqual(self.brain.journal.recent(1)[0].status, JournalStatus.UNCERTAIN)
                self.assertEqual((await self.attempt(line, app))["status"], "handoff")
                self.restart()
                self.assertEqual((await self.attempt(line, app))["status"], "handoff")
                self.assertEqual(len(self.writes), 1)
        for path in self.root.iterdir():
            for secret in (b"disposable paragraph", b"disposable message", b"private scope", TEXT.encode()):
                self.assertNotIn(secret, path.read_bytes())

    async def test_clear_history_keeps_overlap_but_allows_unrelated_target(self):
        await self.attempt()
        self.brain.journal.clear_history()
        self.restart()
        self.assertEqual(self.brain.journal.recent(), [])
        self.assertEqual((await self.attempt('type "paragraph"'))["status"], "handoff")
        self.assertEqual((await self.attempt(app="com.apple.Notes", reply=VERIFIED))["status"], "verified")
        self.assertEqual(len(self.writes), 2)

    async def test_crash_before_dispatch(self):
        self.brain.journal.record_intent(session_id="old", permit_id="permit", command_kind="type",
                                         target_app=TEXT, live_task=TYPE)
        self.restart()
        self.assertEqual((await self.attempt())["status"], "handoff")
        self.assertFalse(self.writes)

    async def test_journal_failure_refuses_dispatch(self):
        with patch.object(self.brain.journal, "record_intent", side_effect=sqlite3.OperationalError()):
            self.assertEqual((await self.attempt())["status"], "blocked")
        with patch.object(self.brain.journal, "mark", return_value=False):
            self.assertEqual((await self.attempt())["status"], "blocked")
        self.assertFalse(self.writes)

    async def test_changed_target_does_not_settle_original_edit(self):
        session = connect(self.brain, TEXT, self.writes, VERIFIED)
        send = session.desktop.send

        async def switch(raw):
            session.update_elements(list(session.elements.values()), window_id=701)
            await send(raw)

        session.desktop.send = switch
        result = await session.process_command(parse_command(TYPE))
        self.assertFalse(result["ok"])
        self.assertEqual(self.brain.journal.unresolved_count(), 1)
        self.assertEqual((await self.attempt())["status"], "handoff")
        self.assertEqual(len(self.writes), 1)

    async def test_result_write_failure_keeps_fence(self):
        with patch.object(self.brain.journal, "mark", side_effect=[True, OSError()]):
            self.assertEqual((await self.attempt(reply=VERIFIED))["status"], "handoff")
        self.restart()
        self.assertEqual((await self.attempt())["status"], "handoff")
        self.assertEqual(len(self.writes), 1)

    async def assert_uncertain_write(self, reply):
        result = await self.attempt(reply=reply)
        self.assertFalse(result["ok"])
        self.assertEqual(result["dispatch_certainty"], "possibly_sent")
        self.assertFalse(result.get("retryable"))
        self.restart()
        self.assertEqual(self.brain.journal.recent()[0].status, JournalStatus.UNCERTAIN)
        self.assertEqual((await self.attempt(reply=VERIFIED))["status"], "handoff")
        self.assertEqual(len(self.writes), 1)

    async def test_contradictory_refusal_cannot_authorize_retry(self):
        await self.assert_uncertain_write(dict(ok=False, verified=True, retryable=True,
                                               dispatch_certainty="not_sent"))

    async def test_change_signal_overrides_retryable_refusal(self):
        await self.assert_uncertain_write(dict(ok=False, verified=False, retryable=True,
                                               change_observed=True, dispatch_certainty="not_sent"))

    async def test_null_certainty_is_not_legacy_success(self):
        await self.assert_uncertain_write(dict(VERIFIED, dispatch_certainty=None))

    async def test_retryable_success_is_not_verified(self):
        await self.assert_uncertain_write(dict(VERIFIED, retryable=True))

    async def test_timeout_then_late_success_does_not_reopen_write(self):
        session = connect(self.brain, TEXT, self.writes)
        session.desktop.general = False
        session.desktop.timeout = .02

        async def lose_reply(raw):
            self.writes.append(Envelope.from_json(raw).data["cmd_id"])

        session.desktop.send = lose_reply
        result = await session.process_command(parse_command(TYPE))
        self.assertEqual(result["status"], "timeout")
        self.assertEqual(result["dispatch_certainty"], "possibly_sent")
        self.assertFalse(session.desktop.receive(Envelope(
            "action.result", dict(VERIFIED, cmd_id=self.writes[0]), session=session.session_id)))
        self.restart()
        self.assertEqual((await self.attempt(reply=VERIFIED))["status"], "handoff")
        self.assertEqual(len(self.writes), 1)

    async def test_unique_ids_and_definitive_outcomes(self):
        await self.attempt(reply=dict(ok=False, verified=False, dispatch_certainty="not_sent"))
        self.restart()
        self.assertTrue((await self.attempt(reply=VERIFIED))["ok"])
        self.assertEqual(len(set(self.writes)), 2)
        self.assertEqual([r.status for r in self.brain.journal.recent()],
                         [JournalStatus.VERIFIED, JournalStatus.NOT_SENT])
        self.assertFalse(self.brain.journal.unresolved())

    async def test_late_native_readback_is_bound_and_one_shot(self):
        await self.attempt()
        self.restart()
        socket = Socket()
        handler = asyncio.create_task(self.brain.handle_connection(socket))
        nonce = secrets.token_hex()
        hello = dict(mode="drive", drive_consent=True, owner_nonce=nonce,
                     owner_proof=make_owner_proof(self.brain.owner_token, nonce))
        socket.inbox.put_nowait(Envelope("session.create", hello).to_json())
        try:
            sid = (await asyncio.wait_for(socket.sent.get(), 1)).session
            data = dict(cmd_id=self.writes[0], target_app=TEXT, scope_id="private scope",
                        window_id=700, editor_ref=1, verified=True)

            async def readback(**changes):
                socket.inbox.put_nowait(Envelope("action.readback", {**data, **changes}, session=sid).to_json())
                return (await asyncio.wait_for(socket.sent.get(), 1)).type

            for change in (dict(scope_id="new"), dict(window_id=701), dict(editor_ref=True),
                           dict(target_app="com.apple.Notes"), dict(value="disposable paragraph")):
                self.assertEqual(await readback(**change), "error")
            self.assertEqual(self.brain.journal.unresolved_count(), 1)
            self.assertEqual(await readback(), "action.readback.ack")
            self.assertEqual(await readback(), "error")
            self.assertTrue(self.brain.sessions[sid].stopped)
            self.assertEqual(self.brain.journal.recent()[0].status, JournalStatus.VERIFIED)
            self.assertTrue(socket.sent.empty())
            self.assertEqual(len(self.writes), 1)
        finally:
            socket.inbox.put_nowait(None)
            await asyncio.wait_for(handler, 1)

    async def test_missing_comparison_key_cannot_hide_unresolved_writes(self):
        await self.attempt()
        self.brain.journal.close()
        Path(f"{self.path}.key").unlink()
        with self.assertRaises(PermissionError):
            self.restart()

    async def test_other_connection_sees_fence_before_delivery(self):
        peer = CanopyBrainServer(owner_token=secrets.token_hex(), journal_db=self.path,
                                 providers=[ProviderSpec("ollama", "fixture")])
        self.addCleanup(peer.journal.close)
        session = connect(self.brain, TEXT, self.writes)

        async def send(raw):
            self.assertEqual(peer.journal.unresolved()[0].status, JournalStatus.DISPATCHED)
            other = connect(peer, TEXT, self.writes)
            self.assertEqual((await other.process_command(parse_command(TYPE)))["status"], "handoff")
            raise ConnectionResetError()

        session.desktop.send = send
        await session.process_command(parse_command(TYPE))
        self.assertFalse(self.writes)


class AppLaunch(unittest.TestCase):
    def test_authenticated_serve_reopens_journal_without_checkpoint_option(self):
        import os
        from canopy_brain.cli import main

        root = self.enterContext(tempfile.TemporaryDirectory())

        def launch():
            with (patch.dict(os.environ, HOME=root, CANOPY_OWNER_TOKEN=secrets.token_hex()),
                  patch.object(CanopyBrainServer, "serve_forever", autospec=True) as serve):
                self.assertEqual(main(["serve"]), 0)
                return serve.call_args.args[0].journal

        journal = launch()
        journal.record_intent(session_id="s", permit_id="p", command_kind="type", target_app=TEXT)
        journal.close()
        reopened = launch()
        self.addCleanup(reopened.close)
        self.assertTrue(reopened.db_path.is_relative_to(root))
        self.assertEqual(reopened.unresolved_count(), 1)


class JournalPrivacy(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.brain = CanopyBrainServer(owner_token=secrets.token_hex(), journal_db=self.root / "journal.sqlite",
                                       providers=[ProviderSpec("ollama", "fixture")])
        self.addCleanup(self.brain.journal.close)
        self.writes = []

    async def test_private(self):
        def files():
            return {p.name: p.read_bytes() for p in self.root.iterdir()}

        # Prime SQLite’s shared-memory read mark before comparing all files.
        self.assertFalse(self.brain.journal.recent())
        before = files()
        for p in self.root.iterdir():
            self.assertEqual(p.stat().st_mode & 0o077, 0, p.name)
        session = connect(self.brain, TEXT, self.writes, private=True)
        await session.process_command(parse_command(TYPE))
        self.assertEqual(len(self.writes), 1)
        self.assertFalse(self.brain.journal.recent())
        session.stop_all()
        self.assertEqual(files().keys(), before.keys())
        for path, data in files().items():
            self.assertTrue(data == before[path], path)
        retry = connect(self.brain, TEXT, self.writes)
        self.assertEqual((await retry.process_command(parse_command(TYPE)))["status"], "handoff")

    async def test_private_cannot_bypass_saved_warning(self):
        await connect(self.brain, TEXT, self.writes).process_command(parse_command(TYPE))
        session = connect(self.brain, TEXT, self.writes, private=True)
        self.assertEqual((await session.process_command(parse_command(TYPE)))["status"], "handoff")
        self.assertEqual(len(self.writes), 1)

    async def test_separate_windows_and_clear(self):
        first = connect(self.brain, TEXT, self.writes)
        await first.process_command(parse_command(TYPE))
        self.brain.journal.clear_history()
        warning, = self.brain.journal.unresolved()
        self.assertEqual((warning.created_at, warning.updated_at, warning.session_id, warning.permit_id),
                         (0, 0, "", ""))
        other = connect(self.brain, TEXT, self.writes, VERIFIED)
        other.observed_window_id = other.bound_window_id = 701
        self.assertTrue((await other.process_command(parse_command(TYPE)))["ok"])

    async def test_consecutive_delivery(self):
        accepted = dict(ok=True, verified=False, evidence="Sent", dispatch_certainty="dispatched",
                        change_observed=True, approved=True)
        for app, lines in [("com.figma.Desktop", [CANVAS, "canvas draw 30 40 200 230"]),
                           ("com.apple.finder", ["ax_press #1", "ax_press #2"]),
                           ("com.apple.mail", ['mail prepare Work Inbox "disposable message" 5', ARCHIVE])]:
            with self.subTest(app=app):
                s = connect(self.brain, app, self.writes, accepted)
                if app == "com.apple.finder":
                    s.elements = {i: AXElement(i, "AXButton", "Next", (0, 0, 10, 10)) for i in (1, 2)}
                for line in lines:
                    if app == "com.figma.Desktop":
                        accepted.update(verified=True, dispatch_certainty="observed_effect",
                                        evidence="I saw the drawing along the sent path.")
                    elif app == "com.apple.mail":
                        accepted.update(verified=True, dispatch_certainty="observed_effect",
                                        evidence="Mail selection verified 3, kept 5" if "prepare" in line
                                        else "Mail archive verified 3, kept 5")
                    else:
                        accepted.update(verified=False, dispatch_certainty="dispatched",
                                        change_observed=True, evidence="Sent")
                    result = await s.process_command(parse_command(line))
                    self.assertTrue(result["ok"], result)

    async def start_stroke(self, plan, *, resume=None):
        socket = Socket()
        handler = asyncio.create_task(self.brain.handle_connection(socket))

        async def close():
            socket.inbox.put_nowait(None)
            await asyncio.wait_for(handler, 2)

        self.addAsyncCleanup(close)
        sid = None

        def post(kind, **data):
            socket.inbox.put_nowait(Envelope(kind, data, session=sid).to_json())

        async def read(kind):
            event = await asyncio.wait_for(socket.sent.get(), 2)
            self.assertEqual(event.type, kind, event.data)
            return event

        nonce = secrets.token_hex()
        capabilities = ["task.started", "capture.invalidation", "act.general.v1", "task.progress"] if resume else []
        post("session.create", mode="drive", drive_consent=True, history_controls=True,
             owner_nonce=nonce, owner_proof=make_owner_proof(self.brain.owner_token, nonce),
             capabilities=capabilities, revoked_tasks=[])
        sid = (await read("session.created")).session
        session = self.brain.sessions[sid]
        observe(session, "com.figma.Desktop")
        session.scope_id = "00000000-0000-0000-0000-000000000001"
        session.enable_general_act()

        plans = iter([plan, 'done "Finished"'])

        async def scripted(**kwargs):
            return "local:fixture", [next(plans)], 1.0

        session.router.stream_plan = scripted
        if resume:
            post("task.resume", resume_id=resume, text="resume", confirmed=True)
        else:
            post("input.text.append", text="Draw a short stroke on the canvas")
        return session, post, read, close

    async def test_history_checked_does_not_restore_interrupted_drawing(self):
        session, post, read, _ = await self.start_stroke(CANVAS)
        await read("action.execute")
        task, = session.tasks.values()
        self.assertTrue(task.canvas_dispatched)
        post("task.dismiss")
        notice = (await read("history.check")).data
        await read("task.updated")
        self.assertEqual(self.brain.journal.unresolved_count(), 1)
        post("history.checked", token=notice["token"])
        self.assertTrue((await read("history.result")).data["released"])
        self.assertEqual(self.brain.journal.unresolved_count(), 0)
        self.assertNotIn(task.resume_id, self.brain.paused)
        fresh, _, next_event, _ = await self.start_stroke(CANVAS, resume=task.resume_id)
        self.assertTrue(fresh._resume_history_clear())
        await next_event("task.started")
        self.assertEqual((await next_event("task.updated")).data["task"]["status"], "blocked")
        self.assertFalse(fresh.desktop.pending or fresh.mic_authorized)

    async def test_lost_stop_notice_is_offered_again_after_refusal(self):
        _, post, read, close = await self.start_stroke(CANVAS)
        await read("action.execute")
        post("task.dismiss")
        old = (await read("history.check")).data
        await read("task.updated")
        await close()
        self.assertEqual(self.brain.journal.unresolved_count(), 1)
        _, retry, blocked, _ = await self.start_stroke("canvas draw 30 40 200 230")
        other = (await blocked("history.check")).data
        await blocked("task.updated")
        await blocked("budget.update")
        self.assertNotEqual(other["token"], old["token"])
        for token, expected in [(old["token"], False), (other["token"], True)]:
            retry("history.checked", token=token)
            self.assertEqual((await blocked("history.result")).data["released"], expected)

    async def test_expired_stop_token_does_not_release(self):
        session, post, read, _ = await self.start_stroke(CANVAS)
        await read("action.execute")
        post("task.dismiss")
        notice = (await read("history.check")).data
        await read("task.updated")
        session.history_offer = replace(session.history_offer, expires_at=0)
        post("history.checked", token=notice["token"])
        self.assertFalse((await read("history.result")).data["released"])
        self.assertEqual(self.brain.journal.unresolved_count(), 1)

    async def test_dismiss_during_stroke(self):
        session, post, read, _ = await self.start_stroke(CANVAS)
        first = (await read("action.execute")).data
        post("task.dismiss")
        notice = (await read("history.check")).data
        self.assertEqual(set(notice), {"kind", "app", "token", "cmd_id"})
        self.assertEqual(notice["cmd_id"], first["cmd_id"])
        self.assertEqual(notice["kind"], "canvas")
        self.assertEqual((await read("task.updated")).data["task"]["status"], "stopped")
        self.assertTrue(session.stopped)
        self.assertFalse(session.mic_authorized or session.screen_authorized)
        corrected = "canvas draw 30 40 200 230"
        for kind, data in [
            ("input.text.append", dict(text=notice["token"])), ("task.resume", dict(resume_id="old")),
            ("confirm.reply", dict(approved=True)), ("live.start", {}),
            ("ax.elements", dict(active_app=TEXT, elements=[], screen_authorized=True)),
        ]:
            post(kind, **data)
            self.assertEqual((await read("error")).data["code"], "inactive")
        self.assertEqual(self.brain.journal.unresolved_count(), 1)
        for token, expected in [("wrong", False), (notice["token"], True), (notice["token"], False)]:
            post("history.checked", token=token)
            result = (await read("history.result")).data
            self.assertEqual(result["released"], expected)
            if expected:
                self.assertEqual(result["token"], notice["token"])
        self.assertEqual(self.brain.journal.unresolved_count(), 0)
        fresh, finish, next_event, _ = await self.start_stroke(corrected)
        second = (await next_event("action.execute")).data
        self.assertNotEqual(first["permit"]["permit_id"], second["permit"]["permit_id"])
        self.assertNotEqual(first["cmd_id"], second["cmd_id"])
        self.assertEqual(second["kind"], "canvas")
        self.assertEqual(second["args"]["points"], "30,40;200,230")
        finish("ax.elements", active_app="com.figma.Desktop", window_id=700, scope_id=fresh.scope_id,
               display_id=102, display_scale=2.0, capture_generation=fresh.capture_generation,
               media_requirement="ax_sufficient", scan_status="complete",
               screen_authorized=True, window_shared=True, elements=[],
               cmd_id=second["cmd_id"])
        finish("action.result", cmd_id=second["cmd_id"], ok=True, verified=True, approved=True,
               evidence="I saw the drawing along the sent path.", dispatch_certainty="observed_effect")
        task = (await next_event("task.updated")).data["task"]
        self.assertEqual(task["commands_dispatched"], 1)
        await next_event("budget.update")

    async def test_direct_notice_releases_only_one_without_dispatch(self):
        for app in (TEXT, "com.apple.Notes"):
            await connect(self.brain, app, self.writes).process_command(parse_command(TYPE))
        self.assertEqual(self.brain.journal.unresolved_count(), 2)
        socket = Socket()
        handler = asyncio.create_task(self.brain.handle_connection(socket))
        sid = None

        def post(kind, **data):
            socket.inbox.put_nowait(Envelope(kind, data, session=sid).to_json())

        async def read(kind):
            event = await asyncio.wait_for(socket.sent.get(), 2)
            self.assertEqual(event.type, kind, event.data)
            return event

        try:
            nonce = secrets.token_hex()
            post("session.create", mode="background", target_app=TEXT, history_controls=True,
                 owner_nonce=nonce, owner_proof=make_owner_proof(self.brain.owner_token, nonce))
            sid = (await read("session.created")).session
            post("ax.elements", active_app=TEXT, elements=[dict(
                ref=1, role="AXTextArea", label="Test", frame=[0, 0, 100, 100], focused=True)])
            post("input.text.append", text="type Canopy")
            notice = (await read("history.check")).data
            self.assertEqual((notice["kind"], notice["app"]), ("type", TEXT))
            await read("task.updated")
            await read("budget.update")
            for token, expected in [("yes", False), ("old", False), (notice["token"], True), (notice["token"], False)]:
                post("history.checked", token=token)
                response = await read("history.result")
                self.assertEqual(response.data["released"], expected)
            self.assertEqual(self.brain.journal.unresolved_count(), 1)
            self.assertTrue(self.brain.sessions[sid].stopped)
            self.assertTrue(socket.sent.empty())
            self.assertTrue((await connect(self.brain, TEXT, self.writes, VERIFIED).process_command(parse_command(TYPE)))["ok"])
            retry = connect(self.brain, "com.apple.Notes", self.writes)
            self.assertEqual((await retry.process_command(parse_command(TYPE)))["status"], "handoff")
        finally:
            socket.inbox.put_nowait(None)
            await asyncio.wait_for(handler, 2)

    async def test_consecutive_reviewed_clicks(self):
        from canopy_brain.server import TaskRecord
        reply = dict(ok=True, verified=True, approved=True, dispatch_certainty="observed_effect",
                     evidence="Calculator display matched the reviewed number")
        s = connect(self.brain, "com.apple.calculator", self.writes, reply)
        s.visual_review = s.review_enabled = s.tracked_observations = s.visual_binding_complete = True
        s.scan_status = "complete"
        send = s.desktop.send

        async def observed(raw):
            s.observation_id += 1
            s.frame_observation = s.observation_id
            await send(raw)

        s.desktop.send = observed
        for digit in (3, 4):
            result = await s.process_command(parse_command(f"reviewed_click 34 91 {digit} 12{digit}"),
                                             provider_name="local:fixture", task=TaskRecord("task", "Click digits"),
                                             gesture_deadline=asyncio.get_running_loop().time() + 90,
                                             gesture_frame=(s.latest_frame_seq, s.latest_frame_jpeg))
            self.assertTrue(result["ok"], result)
        self.assertEqual(len(set(self.writes)), 2)

    async def test_mail_delivery_without_proof_stops(self):
        reply = dict(ok=True, verified=False, approved=True, dispatch_certainty="dispatched",
                     change_observed=True, evidence="Sent")
        s = connect(self.brain, "com.apple.mail", self.writes, reply)
        for line in ('mail prepare Work Inbox "disposable message" 5', ARCHIVE):
            self.assertFalse((await s.process_command(parse_command(line)))["ok"])
        self.assertEqual(len(self.writes), 1)
