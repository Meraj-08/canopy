"""Exercise the real session loop without a desktop or provider."""
import asyncio
from uuid import uuid4

from canopy_brain.commands import parse_command

if __package__:
    from . import test_runtime_task_owner as runtime
else:
    import test_runtime_task_owner as runtime


class NativeOwnerTests(runtime.ReviewFixture):
    paired = True
    payload = runtime.RuntimeOwnerTests.payload
    options = dict(runtime.RuntimeOwnerTests.options, capabilities=[
        *runtime.RuntimeOwnerTests.options["capabilities"], "task.references.v1"])
    park = runtime.RuntimeOwnerTests.park

    async def read(self, expected):
        event = await super().read(expected)
        if expected == "action.execute":
            self.owner = event.data["reference_owner"]
        return event

    def post(self, msg, **data):
        if msg == "action.result" and hasattr(self, "owner"):
            self.reference_id = str(uuid4())
            super().post("reference.created", cmd_id=data["cmd_id"], owner=self.owner["owner"],
                         handle=self.reference_id, scope=dict(
                             task_id=self.owner["task_id"], provider=self.owner["provider"],
                             app_id="com.apple.Notes", window_id=42, display_id=1,
                             scope_id="11111111-1111-1111-1111-111111111111"))
        super().post(msg, **data)

    async def start_check(self):
        task = await self.park(editor=True, before_pause=True)
        self.assertNotIn(self.reference_id, str(task.to_dict()))
        self.assertEqual(str(self.session._native_refs.handle), self.reference_id)
        pending = asyncio.create_task(self.session.process_command(parse_command('say "ok"'), task=task))
        check = (await self.read("reference.resolve")).data
        self.assertEqual(check["handle"], self.reference_id)
        return pending, check

    async def test_fresh_proof(self):
        pending, check = await self.start_check()
        self.post("reference.checked", **check, valid=True)
        self.assertEqual((await pending)["status"], "message")
        self.assertIsNone(self.session._native_refs.handle)

    async def test_substitution(self):
        pending, check = await self.start_check()
        self.post("reference.checked", **dict(check, handle=str(uuid4())), valid=True)
        self.assertEqual((await pending)["status"], "blocked")

    async def test_stop_while_resolving(self):
        pending, check = await self.start_check()
        self.session.stop_all()
        self.post("reference.checked", **check, valid=True)
        self.assertEqual((await pending)["status"], "blocked")
        self.assertIsNone(self.session._native_refs.handle)

    async def test_changed_target_during_check(self):
        pending, check = await self.start_check()
        self.session.observed_display_id += 1
        self.post("reference.checked", **check, valid=True)
        self.assertEqual((await pending)["status"], "blocked")

    async def test_expiry_retires_graph(self):
        task = await self.park(editor=True, before_pause=True)
        refs = self.session._native_refs
        refs.expire()
        self.assertIsNone(refs.handle)
        result = await self.session.process_command(parse_command('say "ok"'), task=task)
        self.assertEqual(result["status"], "blocked")
        self.assertTrue(self.outgoing.empty())

    async def test_wrong_owner_and_replay_cannot_complete_pending_check(self):
        pending, check = await self.start_check()
        self.post("reference.checked", **dict(check, owner=str(uuid4())), valid=True)
        self.post("reference.checked", **dict(check, challenge=str(uuid4())), valid=True)
        self.post("reference.checked", **check, valid=False)
        self.assertEqual((await pending)["status"], "blocked")

    async def test_real_second_plan_node(self):
        from unittest.mock import AsyncMock
        target = dict(active_app="com.apple.Notes", window_id=42, display_id=1,
                      elements=[self.field], scan_status="complete",
                      scope_id="11111111-1111-1111-1111-111111111111")
        self.post("ax.elements", **dict(target, active_app="com.apple.TextEdit", window_id=41))
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", [line], 1) for line in (
                f"plan 1 {self.payload} :: open Notes", 'node 2 :: type "Thursday"', 'done "Done"', "complete")])
        self.post("input.text.append", text='open Notes then type "Thursday"')
        await self.read("task.started")
        await self.read("task.progress")
        first = (await self.read("action.execute")).data
        self.post("ax.elements", cmd_id=first["cmd_id"], **target)
        self.post("action.result", cmd_id=first["cmd_id"], **runtime.verified("Foreground app verified"))
        await self.read("task.progress")
        check = (await self.read("reference.resolve")).data
        self.assertEqual(check["handle"], self.reference_id)
        self.post("reference.checked", **check, valid=True)
        second = (await self.read("action.execute")).data
        self.assertEqual(second["kind"], "type")
        self.assertNotIn(self.reference_id, str(second))
        self.post("ax.elements", cmd_id=second["cmd_id"], **target)
        self.post("action.result", cmd_id=second["cmd_id"], approved=True,
                  **runtime.verified("AX selection replacement matched"))
        await self.read("task.progress")
        finished = (await self.read("task.updated")).data
        self.assertNotIn(self.reference_id, str(finished))
        self.assertIsNone(self.session._native_refs.handle)

    async def test_creation_requires_pending_command_uuid_owner_and_session(self):
        from canopy_brain.protocol import Envelope
        refs = self.session._native_refs
        desktop = self.session.desktop
        for change in ("owner", "session", "cmd_id", "zero", "invalid", "duplicate", "settled"):
            owner = refs.start("task", "command", "fixture")
            future = asyncio.get_running_loop().create_future()
            desktop.pending = "command", future
            if change == "settled":
                future.set_result({})
            data = dict(owner=owner["owner"], cmd_id="command", handle=str(uuid4()))
            if change in ("owner", "cmd_id"):
                data[change] = "different"
            if change == "zero":
                data["handle"] = "00000000-0000-0000-0000-000000000000"
            if change == "invalid":
                data["handle"] = "not-a-uuid"
            event = Envelope("reference.created", data, session="other" if change == "session" else self.sid)
            refs.receive(event)
            if change == "duplicate":
                self.assertIsNotNone(refs.handle)
                refs.receive(event)
            self.assertIsNone(refs.handle, change)
            desktop.pending = None

    async def test_swift_wire_contract(self):
        import json
        from pathlib import Path
        from unittest.mock import patch
        from uuid import UUID
        from canopy_brain.protocol import Envelope
        from canopy_brain.realtime.live_contract import LiveScope

        fixture = json.loads((Path(__file__).parent / "fixtures/native-reference.json").read_text())
        request = fixture["resolve"]
        scope = LiveScope(**fixture["created"]["scope"])
        refs = self.session._native_refs
        with patch("canopy_brain.native_references.uuid4",
                   side_effect=[UUID(request["owner"]), UUID(request["challenge"])]):
            refs.start(scope.task_id, request["cmd_id"], scope.provider)
            self.session.desktop.pending = "c", asyncio.get_running_loop().create_future()
            refs.receive(Envelope("reference.created", fixture["created"], session=self.sid))
            self.session.desktop.pending = None
            self.assertEqual(str(refs.handle), request["handle"])

            class Graph:
                def remember(self, command, handle):
                    return bool(refs.validate(command, handle, scope, scope))

                def resolve(self, command):
                    return refs.validate(command, refs.handle, scope, scope).matches[0]

            graph = Graph()
            refs.attach(graph, "c", scope)
            pending = asyncio.create_task(refs.resolve(graph))
            self.assertEqual((await self.read("reference.resolve")).data, request)
            refs.receive(Envelope("reference.checked", fixture["checked"], session=self.sid))
            self.assertTrue(await pending)
