"""Opt-in, in-memory approval continuation for an injected loopback test owner.

No client capability creates an owner. The native side owns classification,
cleanup and user decisions. A wire receipt alone cannot request authority.
"""
from __future__ import annotations

import asyncio
from copy import deepcopy
from dataclasses import dataclass
import time
from typing import Protocol
from uuid import uuid4

from .protocol import ExecutionMode


@dataclass(frozen=True)
class NativeContext:
    # Opaque native identity includes turn, generation, selection and authority
    # revision. Unsupported cards (including repeats) have no context.
    identity: str
    kind: str
    nonprivate: bool
    count: int
    before: bytes | None
    card_before: bytes | None
    card_after: bytes
    untimed: bool = False

    def matches(self, text: str) -> bool:
        return bool(type(self.identity) is str and self.identity and self.nonprivate is True
                    and type(self.untimed) is bool and type(self.count) is int
                    and self.count == 1 and self.card_after == text.encode()
                    and self.card_before == self.before
                    and ((self.kind == "type" and self.before is None)
                         or (self.kind == "replace" and type(self.before) is bytes)))


@dataclass(frozen=True)
class Binding:
    session: str
    task: str
    command: str
    permit: str
    question: str


class TestOwner(Protocol):
    def current(self) -> NativeContext | None: ...
    def bind(self, binding: Binding) -> None: ...
    def consume_deferred(self, binding: Binding) -> bool:
        """Consume the native first decision once, only after original command cleanup."""
        ...
    def waiting(self, step: DeferredStep) -> None: ...
    def ask(self, question: str) -> None: ...


class DeferredStep:
    """Lives only in the originating recovery coroutine, never checkpointed."""

    def __init__(self, session, task, command, owner: TestOwner):
        self.session, self.task, self.command, self.owner = session, task, command, owner
        self.context = owner.current()
        self.snapshot = deepcopy(self._snapshot())
        self.revision = session.observation_id
        self.phase = "original"
        self.binding = self.fresh = None
        self.committed = False
        self.refresh = self.question = None
        self.decision = asyncio.get_running_loop().create_future()
        self.worker = asyncio.current_task()
        self.remaining = 10.0
        self.deadline = None
        self.timer = None

    def _snapshot(self):
        s = self.session
        return (s.session_id, self.task.task_id, self.task.text, self.command.to_wire(""),
                s.target_app, s.active_app, s.mode, s.scope_id, s.route_digest(),
                s.current_capture_binding(), s.observed_window_id, s.observed_display_id,
                s.sharing, s.selections, s.window_shared, s.screen_authorized,
                s.latest_frame_seq, s.vision.revision, tuple(s.elements.items()))

    def current(self) -> bool:
        s, task = self.session, self.task
        context = self.owner.current()
        return (self.phase != "closed" and not self.worker.cancelling()
                and s._deferred_step is self and s._deferred_owner is self.owner
                and s.tasks.get(task.task_id) is task and task.status == "running"
                and not (task.resumed or task.redirected or task.saw_directives or s.stopped
                         or s.scope_revoked or s.capture_held or s.observation_invalidated.is_set()
                         or s.desktop.unresolved_command or s.has_secure_control() or s.transient_layer)
                and s.safety.drive_consent and s.mode == ExecutionMode.DRIVE
                and s.scan_status == "complete" and bool(s.scope_id and s.observed_window_id)
                and s.observation_id == self.revision and self._snapshot() == self.snapshot
                and self.context is not None and self.context.matches(self.command.args["text"])
                and context == self.context)

    def ready(self, task, cmd):
        return (task is self.task and cmd.kind == self.command.kind
                and cmd.args == {**self.command.args, "review": "required"}
                and ((self.phase == "original" and self.binding is None and self.idle())
                     or self.can_issue()))

    def bind(self, command, permit):
        if self.phase == "issuing":
            self.phase = "sent"
            self.fresh = permit
            self.wire = deepcopy(dict(command, permit=permit.to_dict()))
            return
        self.original = permit
        self.binding = Binding(self.session.session_id, self.task.task_id, command["cmd_id"],
                               permit.permit_id, str(uuid4()))
        self.owner.bind(self.binding)

    def original_observed(self, command_id):
        # LiveSessionController may post its ordinary command-tagged AX snapshot
        # before the refusal. Never count that snapshot as the Continue refresh.
        if self.phase == "original" and self.binding and self.binding.command == command_id:
            self.revision += 1
            if not self.current():
                self.close()

    @staticmethod
    def _no_effect_metadata(raw) -> bool:
        return (raw.get("change_observed", False) is False and raw.get("evidence", "") == ""
                and raw.get("app_response_ms") is None
                and "edit_stamp" not in raw and "appended_to" not in raw)

    def matches(self, raw) -> bool:
        b = self.binding
        return (self.phase == "original" and b is not None and raw.get("cmd_id") == b.command
                and raw.get("question_id") == b.question and raw.get("permit_id") == b.permit
                and raw.get("decision") == "deferred" and raw.get("dispatch_certainty") == "not_sent"
                and all(raw.get(k) is False for k in ("ok", "verified", "approved", "partial_change", "retryable"))
                and self._no_effect_metadata(raw))

    def accept(self):
        self.phase = "accepted"
        self.task.resumable = False

    def take_commit(self, wire):
        """One-use final check for the injected owner after simulated pacing."""
        if self.phase != "sent":
            return False
        self.phase = "spent"
        s, permit = self.session, self.fresh
        allowed = (
            self.current() and self.phase == "spent" and self.in_time()
            and s.desktop.pending is not None and not s.desktop.pending[1].done()
            and s.pending_effect is not None and not s.pending_effect.interrupted
            and s.pending_effect.command_id == s.desktop.pending[0] == permit.cmd_id
            and permit.cmd_id != self.binding.command and permit.permit_id != self.binding.permit
            and wire == self.wire and wire["action_proof"] == s.permits.action_proof(wire, permit)
            and self.requested_at <= permit.issued_at <= time.time() < permit.expires_at
            and s.permits.consume(permit)[0]
        )
        if allowed:
            self.committed = True
            self.phase = "committed"
        return allowed

    def contradicts_fresh(self, raw) -> bool:
        # Closing the question cannot undo an effect already authorized.
        if not self.fresh or raw.get("cmd_id") != self.fresh.cmd_id:
            return False
        if self.committed:
            return (self.phase != "committed" or raw.get("ok") is not True
                    or raw.get("dispatch_certainty") == "not_sent")
        return raw.get("ok") is True or (raw.get("dispatch_certainty") == "not_sent" and (
            raw.get("verified") is not False or raw.get("partial_change", False) is not False
            or not self._no_effect_metadata(raw)))

    def close(self):
        if self.timer:
            self.timer.cancel()
        self.phase = "closed"
        if not self.decision.done():
            self.decision.set_result(False)

    def release(self):
        # Keep guarding late success receipts until dispatch itself has unwound.
        self.close()
        if self.session._deferred_step is self:
            self.session._deferred_step = None

    def idle(self):
        s = self.session
        return self.current() and not (s.desktop.pending or s.pending_effect or s.review)

    async def wait(self, result):
        b = self.binding
        if self.phase != "accepted":
            return False
        self.phase = "settling"
        if not (result.get("cmd_id") == b.command
                and result.get("dispatch_certainty") == "not_sent" and result.get("ok") is False
                and result.get("dispatched") is True and self.idle() and self.owner.consume_deferred(b) is True
                and self.session.permits.consume(self.original)[0] and self.idle()):
            return False
        self.phase = "waiting"
        self.owner.waiting(self)
        return await self.decision and self.can_issue()

    def continue_review(self, binding: Binding) -> str | None:
        """Only the test owner can request a correlated read, never an action."""
        if self.phase != "waiting" or binding != self.binding:
            return None
        self.phase = "checking"
        if not self.idle():
            self.close()
            return None
        self.phase = "refresh"
        self.refresh = str(uuid4())
        return self.refresh

    def take_refresh(self, event) -> bool:
        if (self.phase != "refresh" or event.session != self.binding.session
                or event.data.get("cmd_id") != self.refresh):
            return False
        self.phase = "checking"
        if not self.idle():
            self.close()
            return False
        self.phase = "observing"
        self.revision += 1
        return True

    def observed(self):
        if self.phase != "observing" or not self.idle():
            self.close()
            return
        self.phase = "asking"
        self.question = str(uuid4())
        if not self.context.untimed:
            self.deadline = time.monotonic() + self.remaining
            self.timer = asyncio.get_running_loop().call_later(self.remaining, self.expire, self.question)
        self.owner.ask(self.question)

    def expire(self, question):
        if self.phase == "asking" and self.question == question:
            self.close()

    def answer(self, question: str, decision: str) -> bool:
        if self.phase != "asking" or question != self.question:
            return False
        self.phase = "consumed"
        if self.timer:
            self.timer.cancel()
        if not self.idle() or not self.in_time() or decision not in ("wait", "yes"):
            self.close()
            return False
        if decision == "wait":
            if self.deadline is not None:
                self.remaining = self.deadline - time.monotonic()
                self.deadline = None
            self.phase = "waiting"
            self.owner.waiting(self)
        else:
            self.requested_at = time.time()
            self.phase = "issuing"
            self.decision.set_result(True)
        return True

    def in_time(self):
        return self.context.untimed or (self.deadline is not None and time.monotonic() < self.deadline)

    def can_issue(self):
        return (self.phase == "issuing" and asyncio.current_task() is self.worker
                and self.idle() and self.in_time())
