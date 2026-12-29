"""Connection-local, one-result native proof mailbox. No receipt or plan data."""
import asyncio
from dataclasses import asdict
from uuid import UUID, uuid4

from .protocol import Envelope
from .task_references import ReferenceEvidence

CAPABILITY = "task.references.v1"


def _uuid(value):
    try:
        parsed = UUID(value) if type(value) is str else None
        return parsed if parsed and parsed.int and str(parsed) == value.lower() else None
    except ValueError:
        return None


class NativeReferences:
    def __init__(self, desktop):
        self.desktop = desktop
        self.pending = self.expiry = None
        self.clear()

    def clear(self):
        if self.expiry:
            self.expiry.cancel()
            self.expiry = None
        if self.pending and not self.pending.done():
            self.pending.set_result(False)
        self.lifecycle = None
        self.expired = False
        self.owner = self.command = self.handle = self.scope = None
        self.pending = self.challenge = self.proof = None

    def start(self, task, command, provider):
        self.clear()
        self.command = command
        self.owner = dict(owner=str(uuid4()), task_id=task, provider=provider)
        return self.owner

    def receive(self, event):
        data = event.data
        if (event.session != self.desktop.session_id or not self.owner
                or data.get("owner") != self.owner["owner"] or data.get("cmd_id") != self.command):
            return
        handle = _uuid(data.get("handle"))
        if event.type == "reference.created":
            active = self.desktop.pending
            if not active or active[0] != self.command or active[1].done():
                return
            if self.handle or not handle or handle == _uuid(self.owner["owner"]):
                self.clear()
                return
            self.expiry = asyncio.get_running_loop().call_later(120, self.expire)
            self.handle = handle
            self.scope = data.get("scope")
        elif self.pending and not self.pending.done() and data.get("challenge") == self.challenge:
            self.pending.set_result(handle == self.handle and data.get("valid") is True)

    def expire(self):
        # Keep a tombstone so the next command cannot silently skip its check.
        if self.lifecycle:
            self.lifecycle.close()
        self.clear()
        self.expired = True

    def validate(self, command, handle, source, target):
        proof, self.proof = self.proof, None
        if (proof and proof == (command, handle, source) and source == target
                and handle == self.handle and command == self.command):
            return ReferenceEvidence((handle,), True, True)
        return None

    def attach(self, lifecycle, command, scope):
        if (not self.owner or not self.handle or command != self.command
                or not _uuid(scope.scope_id) or self.scope != asdict(scope)
                or any(type(self.scope[key]) is not int for key in ("window_id", "display_id"))
                or scope.task_id != self.owner["task_id"] or scope.provider != self.owner["provider"]):
            self.clear()
            return
        self.lifecycle = lifecycle
        self.scope = scope
        self.proof = command, self.handle, scope
        try:
            if not lifecycle.remember(command, self.handle):
                self.clear()
        finally:
            self.proof = None

    async def resolve(self, lifecycle):
        if self.pending or not self.handle or lifecycle is not self.lifecycle:
            return False
        future = self.pending = asyncio.get_running_loop().create_future()
        self.challenge = str(uuid4())
        request = dict(**self.owner, cmd_id=self.command, challenge=self.challenge,
                       handle=str(self.handle))
        try:
            async with asyncio.timeout(2):
                await self.desktop.send(Envelope("reference.resolve", request,
                                                 session=self.desktop.session_id).to_json())
                if not await future or future is not self.pending:
                    return False
            self.proof = self.command, self.handle, self.scope
            return lifecycle.resolve(self.command) == self.handle and self.handle is not None
        except (TimeoutError, OSError):
            return False
        finally:
            if future is self.pending:
                self.clear()
