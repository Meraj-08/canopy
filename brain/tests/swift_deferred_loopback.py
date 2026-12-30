"""Private test owner controls on stdio. All desktop traffic uses Brain's socket."""
import asyncio
from dataclasses import asdict, replace
import json
import os
import signal
import sys
import time
from unittest.mock import AsyncMock, Mock, patch

import websockets

from canopy_brain.protocol import Envelope
from canopy_brain.providers import ProviderSpec
from canopy_brain.safety import PermitIssuer
from canopy_brain.server import CanopyBrainServer
from test_deferred_bridge import Owner


def notify(**data):
    print(json.dumps(data), flush=True)


async def expect(value):
    assert (await asyncio.to_thread(sys.stdin.readline)).strip() == value


def clock_fixtures(target):
    """Decode-only controls, independent of the socket issuer and command ledger."""
    issuer = PermitIssuer()
    fixtures = {}
    for name, issued in (("down", 1700000000.0003), ("up", 1700000000.0007)):
        for precise in (False, True):
            cmd = name + ("Exact" if precise else "Rounded")
            permit = issuer.issue(session_id=target.session_id, cmd_id=cmd,
                                  target_app=target.target_app, frame_seq=target.frame_seq,
                                  capture_generation=target.capture_generation, window_id=target.window_id,
                                  display_id=target.display_id, display_scale=target.display_scale,
                                  now=issued, native_question=True, precise_issue_time=precise)
            data = dict(cmd_id=cmd, kind="type", args={"text": "fixture"}, permit=permit.to_dict())
            fixtures[cmd] = json.dumps(dict(type="action.execute", session=target.session_id, data=data))
    return fixtures


async def run():
    server = CanopyBrainServer(owner_token=os.environ["CANOPY_OWNER_TOKEN"], local_only=True,
                               providers=[ProviderSpec("ollama", "fixture")])
    create = server._create
    owner = Owner()
    if sys.argv[1] in ("replacement", "replacementSelection", "replacementBytes"):
        owner.context = replace(owner.context, kind="replace", before=b"old", card_before=b"old")
    case = sys.argv[1]
    actions, accepted, errors = [], [], []
    consume = owner.consume_deferred

    def accept(binding):
        result = consume(binding)
        if result:
            accepted.append(binding)
        return result

    owner.consume_deferred = accept
    terminal = asyncio.Event()
    brain = peer = record = None
    done = asyncio.Event()
    plan = AsyncMock(side_effect=[("local:fixture", [line], 1) for line in
                                  ('type "fixture"', 'done "finished"', 'complete')])

    def inject(*args):
        nonlocal brain
        assert brain is None
        session, reply = create(*args)
        brain = session
        session.permits.issue = Mock(wraps=session.permits.issue)
        session.router.stream_plan = plan
        session._deferred_owner = owner
        return session, reply

    async def shutdown():
        await done.wait()
        assert brain is not None and not server.sessions and brain._deferred_step is None
        assert record is not None

    async def handle(socket):
        nonlocal peer
        assert peer is None
        peer = socket
        class Trace:
            async def send(self, wire):
                nonlocal record
                event = Envelope.from_json(wire)
                if event.type == "action.execute":
                    session = server.sessions[event.session]
                    assert session is brain and event.session == owner.bound.session
                    task, = [t for t in session.tasks.values() if t.status == "running"]
                    assert task.task_id == owner.bound.task
                    if record is None:
                        record = task
                    assert record is task
                    step = session._deferred_step
                    permit = step.fresh if actions else step.original
                    assert event.data["permit"] == permit.to_dict()
                    assert event.data["cmd_id"] == permit.cmd_id
                    if not actions:
                        assert (permit.cmd_id, permit.permit_id) == (owner.bound.command, owner.bound.permit)
                    else:
                        assert permit.cmd_id != owner.bound.command and permit.permit_id != owner.bound.permit
                    actions.append(event.data)
                    if len(actions) == 1:
                        notify(**asdict(owner.bound))
                    elif sys.argv[1] == "proof":
                        changed = json.loads(wire)
                        changed["data"]["action_proof"] = "0" * 64
                        wire = json.dumps(changed)
                elif event.type == "error":
                    errors.append(event.data["code"])
                elif event.type == "task.updated":
                    terminal.set()
                await socket.send(wire)

            async def __aiter__(self):
                async for wire in socket:
                    event = Envelope.from_json(wire)
                    if event.type == "action.result" and len(actions) == 1:
                        if case == "decline":
                            assert "decision" not in event.data
                        else:
                            await expect("clean " + owner.bound.command)
                            owner.released = owner.bound
                    elif event.type == "action.result" and case in ("edit_stamp", "appended_to"):
                        # These keys cannot be emitted for a refusal by DesktopResult.wire.
                        changed = json.loads(wire)
                        changed["data"][case] = "contradiction"
                        wire = json.dumps(changed)
                    yield wire

        try:
            await server.handle_connection(Trace())
        finally:
            done.set()

    # Only freeze the deferred approval clock. Permit time and transport timers stay live.
    with patch.object(server, "_create", inject), patch("canopy_brain.deferred.time", wraps=time) as clock:
        async with websockets.serve(handle, "127.0.0.1", 0) as listener:
            notify(port=str(listener.sockets[0].getsockname()[1]))
            if case == "decline":
                await terminal.wait()
                assert not accepted and owner.waits.empty()
                assert brain.permits.issue.call_count == len(actions) == 1
                await shutdown()
                return
            step = await owner.waits.get()
            assert accepted == [owner.bound] and brain.permits.issue.call_count == 1
            assert not brain.permits.consume(step.original)[0]
            assert len(actions) == 1 and step.idle()
            notify(waiting=owner.bound.question)
            await expect("continue " + owner.bound.question)
            if case == "repeatWait":
                clock.monotonic.return_value = 100
            refresh = step.continue_review(owner.bound)
            assert refresh and len(actions) == 1
            notify(refresh=refresh)
            if case == "stale":
                await terminal.wait()
                await shutdown()
                assert errors == ["capture_stale_generation", "unexpected_observation"], errors
                assert step.phase == "closed" and owner.questions.empty()
                assert brain.permits.issue.call_count == len(actions) == 1
                return
            question = await owner.questions.get()
            assert brain.permits.issue.call_count == 1
            assert question != owner.bound.question and len(actions) == 1
            notify(new_question=question, **asdict(owner.bound))
            if case == "repeatWait":
                first = question
                await expect("wait " + first)
                assert step.deadline == 110
                clock.monotonic.return_value = 104
                assert step.answer(first, "wait") and step.deadline is None
                assert await owner.waits.get() is step
                await expect("continue " + owner.bound.question)
                clock.monotonic.return_value = 200
                again = step.continue_review(owner.bound)
                assert again and again != refresh
                notify(refresh=again)
                question = await owner.questions.get()
                assert step.deadline == 206 and question not in (first, owner.bound.question)
                assert not step.answer(first, "yes")
                assert not step.answer(owner.bound.question, "yes")
                assert brain.permits.issue.call_count == len(actions) == 1
                notify(new_question=question, **asdict(owner.bound))
            await expect("yes " + question)
            assert step.answer(question, "yes") and not step.answer(question, "yes")
            ready, request = (await asyncio.to_thread(sys.stdin.readline)).split()
            assert brain.permits.issue.call_count == len(actions) == 2 and plan.await_count == 1
            assert len({a["permit"]["permit_id"] for a in actions}) == 2
            if case == "remoteVeto":
                assert ready == "paced"
                assert step.phase == "sent" and step.current() and actions[1] == step.wire
                brain.invalidate_observation()
                assert owner.current() == step.context and not step.current()
            allowed = ready == "paced" and step.take_commit(actions[1])
            assert allowed == (ready == "paced" and case != "remoteVeto")
            assert step.committed == allowed
            if ready == "paced":
                assert not step.take_commit(actions[1])
            # Independent issuer value for Swift's decoder regression only.
            decision = dict(issuer_time=repr(step.fresh.issued_at), vote="commit" if allowed else "veto", session=brain.session_id,
                            task=record.task_id, question=question, request=request,
                            command=step.fresh.cmd_id, permit=step.fresh.permit_id)
            if case == "disconnect":
                await peer.close()
                await shutdown()
                assert step.worker.done() and not step.take_commit(actions[1])
                notify(**decision)
                return
            notify(**decision)
            if case == "valid":
                await terminal.wait()
                notify(**clock_fixtures(step.fresh))
            if case in ("postCommit", "edit_stamp", "appended_to", "clean", "remoteVeto"):
                await terminal.wait()
                clean = case in ("clean", "remoteVeto")
                statuses = [row.status.value for row in brain.journal.recent()]
                assert statuses == ["not_sent" if clean else "uncertain", "not_sent"], statuses
                if clean:
                    assert brain.pending_effect is None
                else:
                    assert brain.pending_effect.command_id == actions[1]["cmd_id"]
                assert not step.take_commit(actions[1])
            await shutdown()
            assert step.worker.done() and not step.take_commit(actions[1])
            assert len(actions) == 2 and accepted == [owner.bound]


if __name__ == "__main__":
    signal.alarm(25)
    asyncio.run(run())
