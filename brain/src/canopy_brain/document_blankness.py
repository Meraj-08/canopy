"""Live creation identity and advisory blank-editor evidence. Never an approval."""

from __future__ import annotations

from dataclasses import dataclass, replace
import time
from typing import TYPE_CHECKING
from uuid import UUID

from .commands import CommandKind
from .dispatch import DispatchCertainty, contradictory_desktop_result
from .protocol import CaptureBinding, Envelope, ExecutionMode

if TYPE_CHECKING:
    from .server import BrainSession, PendingEffect

_FIELDS = frozenset(("task_id", "creation_cmd_id", "rejected_cmd_id", "scope_id", "window_id",
                     "capture_generation", "field_ref", "observation_binding"))


def _uuid(value: object) -> UUID | None:
    if isinstance(value, str) and len(value) == 36:
        try:
            key = UUID(value)
            if key.int and str(key) == value.lower():
                return key
        except ValueError:
            pass
    return None


def _blank_field(data: dict, ref: int) -> bool:
    # The caller has checked unique integer refs and boolean flag types.
    focused = [el for el in data["elements"] if el.get("focused")]
    if len(focused) != 1:
        return False
    field = focused[0]
    if (field["ref"] != ref or field["role"] != "AXTextArea" or field.get("enabled") is not True
            or field.get("secure") is not False or field.get("ambiguous") or field.get("value") not in (None, "")
            or field.get("value_preview") not in (None, "")):
        return False
    return True


def _current(s: BrainSession, task_id: str) -> bool:
    task = s.tasks.get(task_id)
    return bool(task and task.status == "running" and s.mode == ExecutionMode.DRIVE
                and s.safety.drive_consent and s.tracked_observations and s.local_only
                and s.integration_mode == "canopy_uses_planner" and not s.general_act
                and not s.stopped and not s.scope_revoked and not s.capture_held
                and not s.observation_invalidated.is_set() and not s.transient_layer
                and s.scan_status == "complete" and not s.has_secure_control()
                and s.active_app == "com.apple.TextEdit")


@dataclass(frozen=True, slots=True)
class CreatedDocument:
    session_id: str
    task_id: str
    command_id: str
    scope: str
    window: int
    revision: int
    editor: int
    generation: int = 0

    def current(self, s: BrainSession, task_id: str) -> bool:
        # Unsaved documents have no persistent file ID. The native executor
        # retains the actual AX window/field pair only for this live creation.
        focused = [el for el in s.elements.values() if el.focused]
        return (self.session_id == s.session_id and self.task_id == task_id
                and s.mode == ExecutionMode.DRIVE and s.safety.drive_consent
                and not s.stopped and not s.scope_revoked and not s.capture_held
                and not s.observation_invalidated.is_set() and not s.transient_layer
                and s.scan_status == "complete" and not s.has_secure_control()
                and s.active_app == "com.apple.TextEdit" and self.scope == s.scope_id
                and self.window == s.observed_window_id and self.revision == s.observation_id
                and self.generation == s.capture_generation
                and len(focused) == 1 and focused[0].ref == self.editor
                and focused[0].role == "AXTextArea" and focused[0].enabled
                and not focused[0].ambiguous and focused[0].value_preview in (None, ""))

    @classmethod
    def from_scan(cls, session_id: str, effect: PendingEffect, scope: object, window: object,
                  editor: int, generation: int) -> CreatedDocument | None:
        # Only a candidate until native command-specific readback and settlement.
        previous, current = _uuid(effect.scope), _uuid(scope)
        if (not effect.document_task or effect.app != "com.apple.TextEdit"
                or not isinstance(scope, str) or not previous or not current or previous == current
                or type(effect.window) is not int or not 0 < effect.window < 2**32 or effect.window == window
                or type(window) is not int or not 0 < window < 2**32):
            return None
        return cls(session_id, effect.document_task, effect.command_id, scope, window,
                   effect.revision + 1, editor, generation)

    @classmethod
    def verified(cls, s: BrainSession, effect: PendingEffect) -> CreatedDocument | None:
        # Called only after command-specific creation readback and journal settlement.
        if (not effect.document_task or not _current(s, effect.document_task)
                or not _uuid(s.scope_id) or type(s.observed_window_id) is not int
                or not 0 < s.observed_window_id < 2**32):
            return None
        focused = [el for el in s.elements.values() if el.focused]
        if len(focused) != 1 or focused[0].role != "AXTextArea" or focused[0].ambiguous or not focused[0].enabled:
            return None
        return cls(s.session_id, effect.document_task, effect.command_id, s.scope_id, s.observed_window_id,
                   s.observation_id, focused[0].ref)


@dataclass(slots=True)
class BlanknessCheck:
    origin: CreatedDocument
    reviewed_id: str
    deadline: float
    generation: int = 0
    field_ref: int = 0
    refused: bool = False

    def authority_current(self, s: BrainSession) -> bool:
        return (s.session_id == self.origin.session_id and time.monotonic() < self.deadline
                and _current(s, self.origin.task_id))

    def current(self, s: BrainSession, effect: PendingEffect) -> bool:
        o = self.origin
        return (self.authority_current(s)
                and effect.document_edit and effect.document_task == o.task_id
                and effect.kind in (CommandKind.TYPE, CommandKind.AX_SET)
                and effect.command_id == self.reviewed_id != o.command_id
                and effect.revision == o.revision and not effect.timed_out and not effect.interrupted
                and effect.scope == o.scope == s.scope_id and effect.window == o.window == s.observed_window_id
                and effect.editor is not None and effect.editor.ref == o.editor)

    def observe(self, data: dict, effect: PendingEffect, seen: set[UUID]) -> bool:
        """The native owner checks object identity. Field refs are scan-local."""
        proof = data.get("document_blankness")
        if type(proof) is not dict or proof.keys() != _FIELDS:
            return False
        key = _uuid(proof["observation_binding"])
        if not key or key == _uuid(self.origin.scope) or key in seen or len(seen) >= 1024:
            return False
        seen.add(key)
        o = self.origin
        generation, ref = proof["capture_generation"], proof["field_ref"]
        if (proof["task_id"] != o.task_id or proof["creation_cmd_id"] != o.command_id
                or proof["rejected_cmd_id"] != self.reviewed_id or data.get("cmd_id") != self.reviewed_id
                or proof["scope_id"] != o.scope or data.get("scope_id") != o.scope
                or type(proof["window_id"]) is not int or type(data.get("window_id")) is not int
                or proof["window_id"] != o.window or data["window_id"] != o.window
                or type(generation) is not int or not 0 < effect.capture_generation < generation < 2**64
                or type(data.get("capture_generation")) is not int or data["capture_generation"] != generation
                or type(ref) is not int or not 0 < ref < 2**31
                or data.get("active_app") != "com.apple.TextEdit" or data.get("scan_status") != "complete"
                or data.get("transient_layer") is not None or data.get("omission_reason") is not None
                or data.get("capture_held", False) is not False or data.get("scope_revoked", False) is not False):
            return False
        if not _blank_field(data, ref):
            return False
        self.generation, self.field_ref = generation, ref
        return True

    def receive(self, s: BrainSession, effect: PendingEffect, env: Envelope) -> bool:
        """Require the first post-review scan followed by its raw refusal."""
        if (env.session != s.session_id or not self.current(s, effect) or self.refused
                or env.data.get("cmd_id") != self.reviewed_id or s.pending_effect is not effect):
            return False
        if not self.generation:
            return (env.type == "ax.elements" and s.observation_id == effect.revision
                    and self.observe(env.data, effect, s._document_bindings))
        raw = env.data
        self.refused = (env.type == "action.result" and raw.get("ok") is False
                        and raw.get("verified") is False and raw.get("retryable") is True
                        and raw.get("partial_change") is False and raw.get("change_observed", False) is False
                        and raw.get("approved", False) is False and raw.get("evidence", "") == ""
                        and raw.get("dispatch_certainty") == "not_sent")
        return self.refused

    def consume(self, s: BrainSession, effect: PendingEffect, result: dict) -> bool:
        """After the journal accepts NOT_SENT, recheck the installed observation once."""
        refused, self.refused = self.refused, False
        field = s.elements.get(self.field_ref)
        return bool(refused and s.pending_effect is effect and self.current(s, effect) and s.observation_id == effect.revision + 1
                    and self.generation == s.capture_generation and field and field.focused
                    and result.get("ok") is False and result.get("retryable") is True
                    and result.get("status") == "failed"
                    and result.get("dispatch_certainty") == DispatchCertainty.NOT_SENT)


@dataclass(slots=True)
class DraftDecline:
    """One authenticated scan/result pair. Never an edit target or resume token."""
    origin: CreatedDocument
    command: str
    task_identity: int
    binding: CaptureBinding
    expires: float
    review: str | None = None
    fresh: CreatedDocument | None = None
    refused: bool = False
    settled: bool = False

    def current(self, s: BrainSession) -> bool:
        scan = self.fresh or self.origin
        return (time.monotonic() < self.expires and self.binding.is_actionable
                and id(s.tasks.get(scan.task_id)) == self.task_identity
                and next(reversed(s.tasks), None) == scan.task_id
                and s.general_act and s.tracked_observations and scan.current(s, scan.task_id)
                and s.current_capture_binding() == replace(self.binding, capture_generation=scan.generation))

    def receive(self, s: BrainSession, env: Envelope) -> bool:
        effect = s.pending_effect
        o = self.origin
        data = env.data
        if (not effect or effect.command_id != self.command or effect.document_task != o.task_id
                or effect.revision != o.revision or effect.scope != o.scope or effect.window != o.window
                or effect.capture_generation != o.generation or not effect.editor or effect.editor.ref != o.editor
                or not effect.document_edit or effect.interrupted or effect.timed_out or self.refused
                or env.session != o.session_id or data.get("cmd_id") != self.command or not self.current(s)):
            return False
        if self.fresh:
            self.refused = (env.type == "action.result" and data.get("decision") == "draft_declined"
                            and not contradictory_desktop_result(data))
            return self.refused

        proof = data.get("draft_review")
        if (env.type != "ax.elements" or "document_blankness" in data or type(proof) is not dict
                or proof.keys() != {"review_id", "creation_cmd_id", "field_ref"}):
            return False
        key = _uuid(proof["review_id"])
        if (not key or key.version != 4 or key in s._document_bindings or key == _uuid(o.scope)
                or len(s._document_bindings) >= 1024):
            return False
        s._document_bindings.add(key)
        ref = proof["field_ref"]
        generation = data.get("capture_generation")
        if (proof["creation_cmd_id"] != o.command_id or type(ref) is not int or not 0 < ref < 2**31
                or type(generation) is not int or generation != o.generation + 1 or generation >= 2**64
                or type(data.get("display_id")) is not int or data["display_id"] != self.binding.display_id
                or data.get("scope_id") != o.scope or type(data.get("window_id")) is not int
                or data["window_id"] != o.window or data.get("active_app") != "com.apple.TextEdit"
                or data.get("scan_status") != "complete" or data.get("transient_layer") is not None
                or data.get("omission_reason") is not None or data.get("capture_held", False) is not False
                or data.get("scope_revoked", False) is not False):
            return False
        if not _blank_field(data, ref):
            return False
        self.review = proof["review_id"]
        self.fresh = replace(o, generation=generation, editor=ref, revision=o.revision + 1)
        self.expires = min(self.expires, time.monotonic() + 10)
        return True

    def receipt(self, s: BrainSession, task: dict) -> dict | None:
        o = self.origin
        if (self.settled and self.refused and self.review and not s.pending_effect and self.current(s)
                and task.get("task_id") == o.task_id and task.get("status") == "declined"):
            return dict(session_id=o.session_id, task_id=o.task_id, creation_cmd_id=o.command_id,
                        review_id=self.review, declined_cmd_id=self.command)
        return None


def correction_check(s: BrainSession, data: dict, *, idle: bool) -> dict:
    """Correlate metadata only. This cannot prove native identity or approve an edit."""
    draft = s.take_deferred_draft()
    request = data.get("request_id")
    key = _uuid(request)
    if not key or key.version != 4:
        return {"matched": False}
    reply = {"request_id": request, "matched": False}
    if key in s._document_bindings or len(s._document_bindings) >= 1024:
        return reply
    # A rejected check cannot supply a fresh ID for a later decline.
    s._document_bindings.add(key)
    if not draft or key == _uuid(draft.origin.scope):
        return reply
    task = s.tasks.get(draft.origin.task_id)
    if (idle and data.keys() == {"request_id", "draft_decline"} and task and not task.resumable
            and key != _uuid(task.resume_id) and s._resume_history_clear()
            and not (task.resumed or task.redirected or task.saw_directives)
            and (receipt := draft.receipt(s, task.to_dict())) and receipt == data["draft_decline"]):
        reply["matched"] = True
    return reply
