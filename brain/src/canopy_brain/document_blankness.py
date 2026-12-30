"""Live creation identity and advisory blank-editor evidence. Never an approval."""

from __future__ import annotations

from dataclasses import dataclass
import time
from typing import TYPE_CHECKING
from uuid import UUID

from .commands import CommandKind
from .dispatch import DispatchCertainty
from .protocol import Envelope, ExecutionMode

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
        # The caller has checked unique integer refs and boolean flag types.
        focused = [el for el in data["elements"] if el.get("focused")]
        if len(focused) != 1:
            return False
        field = focused[0]
        if (field["ref"] != ref or field["role"] != "AXTextArea" or field.get("enabled") is not True
                or field.get("secure") is not False or field.get("ambiguous") or field.get("value") not in (None, "")
                or field.get("value_preview") not in (None, "")):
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
