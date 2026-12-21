"""Shared Realtime multimodal transport interface, tool proposals, and session bridge.

Enforces Canopy's target architecture invariants for live streaming transports:
- Model streams may emit typed, non-executable ToolProposals only (never direct actions).
- All model replies are strictly text-only; audio is input-only and playback is blocked.
- Barge-in and Stop synchronously revoke the active epoch/generation, purge volatile
  buffers, release pending budget reservations, and emit cancel frames immediately.
- Outbound connection and turn setup pass through egress and budget pre-check hooks.
"""

from __future__ import annotations

import uuid
from collections import deque
from collections.abc import Callable
from dataclasses import dataclass, field
from enum import Enum
from typing import Any, Protocol

from ..egress.policy import EgressPolicy

LIVE_TOOL_DECLARATIONS: list[dict[str, Any]] = [
    {
        "name": "act",
        "description": "Propose one or more Canopy command lines to be checked by the safety gate and native broker.",
        "parameters": {
            "type": "object",
            "required": ["commands"],
            "properties": {"commands": {"type": "string"}},
        },
    },
    {
        "name": "find",
        "description": "Resolve a described UI target via the live AX element table first, falling back to the pointer model.",
        "parameters": {
            "type": "object",
            "required": ["description"],
            "properties": {
                "description": {"type": "string"},
                "role": {"type": "string"},
            },
        },
    },
    {
        "name": "check",
        "description": "Ask the fast decision engine whether the current step is complete or verified.",
        "parameters": {
            "type": "object",
            "required": ["expected"],
            "properties": {"expected": {"type": "string"}},
        },
    },
    {
        "name": "draw",
        "description": "Draw a visual teaching annotation or answer card on screen (box, circle, arrow, step, card, answer, clear).",
        "parameters": {
            "type": "object",
            "required": ["command"],
            "properties": {"command": {"type": "string"}},
        },
    },
    {
        "name": "say",
        "description": "Display a concise written reply to the user. Audio output is disabled; replies are text-only.",
        "parameters": {
            "type": "object",
            "required": ["text"],
            "properties": {"text": {"type": "string"}},
        },
    },
    {
        "name": "task",
        "description": "Hand off a longer multi-step request to Canopy's streaming planner.",
        "parameters": {
            "type": "object",
            "required": ["text"],
            "properties": {"text": {"type": "string"}},
        },
    },
    {
        "name": "undo",
        "description": "Undo the most recent reversible desktop action.",
        "parameters": {"type": "object", "properties": {}},
    },
]

_TOOL_SCHEMAS: dict[str, dict[str, Any]] = {t["name"]: t["parameters"] for t in LIVE_TOOL_DECLARATIONS}
ALLOWED_REALTIME_TOOLS: frozenset[str] = frozenset(_TOOL_SCHEMAS)
FORBIDDEN_REALTIME_TOOLS: frozenset[str] = frozenset({
    "exec",
    "shell",
    "bash",
    "zsh",
    "python",
    "eval",
    "system",
    "subprocess",
    "raw_input",
    "approve",
    "set_mode",
    "canopy_set_mode",
    "mcp_call",
    "tool_call",
    "function_call",
    "speak",
    "tts",
    "audio_out",
    "play_audio",
})
_AUDIO_OUTPUT_ARG_KEYS: frozenset[str] = frozenset({"speak", "audio", "voice", "tts", "voice_out", "play_audio"})

TEXT_ONLY_POLICY_REASON = "text_only_policy"


class RealtimeSessionState(str, Enum):
    IDLE = "idle"
    CONNECTING = "connecting"
    READY = "ready"
    ACTIVE = "active"
    INTERRUPTED = "interrupted"
    STOPPED = "stopped"
    ERROR = "error"


class AudioOutputBlockedError(PermissionError):
    """Raised when a caller attempts to enable audio playback on a text-only Canopy stream."""


class BudgetHook(Protocol):
    """Structural interface compatible with canopy_brain.providers.BudgetGuard."""

    def check_before_call(self) -> None: ...

    def reserve(
        self,
        vendor: str,
        max_in_tok: int,
        max_out_tok: int,
        *,
        model: str = "",
        role: str = "planner",
    ) -> Any: ...

    def settle(self, res: Any, in_tok: int, out_tok: int) -> None: ...

    def mark_pending(self, res: Any, reason: str) -> None: ...

    def release(self, res: Any, reason: str = "not_sent") -> None: ...


@dataclass(slots=True, frozen=True)
class RealtimeToolCall:
    call_id: str
    name: str
    arguments: dict[str, Any] = field(default_factory=dict)


@dataclass(slots=True, frozen=True)
class ToolProposal:
    """Typed, non-executable tool proposal emitted by a realtime model stream.

    Proposals must pass Canopy's native SafetyGate, target rebinding, and
    single-use permit checks before any side effect may occur.
    """

    proposal_id: str
    call_id: str
    tool_name: str
    arguments: dict[str, Any] = field(default_factory=dict)
    generation: int = 0
    epoch: int = 0
    observation_id: str | None = None
    executable: bool = False
    commands_preview: tuple[str, ...] = ()
    validation_error: str | None = None

    def __post_init__(self) -> None:
        if self.executable:
            raise ValueError("ToolProposal can never be marked directly executable")

    @property
    def is_valid(self) -> bool:
        return self.validation_error is None

    def to_dict(self) -> dict[str, Any]:
        return {
            "proposal_id": self.proposal_id,
            "call_id": self.call_id,
            "tool_name": self.tool_name,
            "arguments": dict(self.arguments),
            "generation": self.generation,
            "epoch": self.epoch,
            "observation_id": self.observation_id,
            "executable": False,
            "commands_preview": list(self.commands_preview),
            "validation_error": self.validation_error,
        }


def validate_tool_call_to_proposal(
    call: RealtimeToolCall,
    *,
    generation: int = 0,
    epoch: int = 0,
    observation_id: str | None = None,
    proposal_id: str = "",
) -> ToolProposal:
    """Validate a raw model tool call and frame it as a non-executable ToolProposal."""
    pid = proposal_id or f"prop_{uuid.uuid4().hex[:12]}"
    raw_name = (call.name or "").strip()
    norm_name = raw_name.lower()

    if not norm_name:
        return ToolProposal(
            proposal_id=pid,
            call_id=call.call_id,
            tool_name="",
            generation=generation,
            epoch=epoch,
            observation_id=observation_id,
            validation_error="Empty tool name",
        )

    if norm_name in FORBIDDEN_REALTIME_TOOLS or norm_name.startswith(("mcp.", "mcp__", "mcp:")):
        return ToolProposal(
            proposal_id=pid,
            call_id=call.call_id,
            tool_name=raw_name,
            generation=generation,
            epoch=epoch,
            observation_id=observation_id,
            validation_error=f"Forbidden realtime tool: {raw_name!r}",
        )

    schema = _TOOL_SCHEMAS.get(norm_name)
    if schema is None:
        return ToolProposal(
            proposal_id=pid,
            call_id=call.call_id,
            tool_name=raw_name,
            generation=generation,
            epoch=epoch,
            observation_id=observation_id,
            validation_error=f"Unknown realtime tool: {raw_name!r}",
        )

    if not isinstance(call.arguments, dict):
        return ToolProposal(
            proposal_id=pid,
            call_id=call.call_id,
            tool_name=norm_name,
            generation=generation,
            epoch=epoch,
            observation_id=observation_id,
            validation_error="Tool arguments must be a JSON object",
        )

    args = dict(call.arguments)
    required = schema.get("required") or []
    properties = schema.get("properties") or {}

    # Reject unknown properties on strict tool framing except say's audio flags (stripped below).
    sanitized_args: dict[str, Any] = {}
    for key, val in args.items():
        if norm_name == "say" and key.lower() in _AUDIO_OUTPUT_ARG_KEYS:
            # Strip any attempted audio/TTS parameter so replies stay strictly written.
            continue
        if key not in properties:
            return ToolProposal(
                proposal_id=pid,
                call_id=call.call_id,
                tool_name=norm_name,
                arguments=args,
                generation=generation,
                epoch=epoch,
                observation_id=observation_id,
                validation_error=f"Unexpected argument {key!r} for tool {norm_name!r}",
            )
        expected_type = properties[key].get("type")
        if expected_type == "string" and not isinstance(val, str):
            return ToolProposal(
                proposal_id=pid,
                call_id=call.call_id,
                tool_name=norm_name,
                arguments=args,
                generation=generation,
                epoch=epoch,
                observation_id=observation_id,
                validation_error=f"Argument {key!r} for tool {norm_name!r} must be a string",
            )
        sanitized_args[key] = val

    for req_key in required:
        if req_key not in sanitized_args:
            return ToolProposal(
                proposal_id=pid,
                call_id=call.call_id,
                tool_name=norm_name,
                arguments=sanitized_args,
                generation=generation,
                epoch=epoch,
                observation_id=observation_id,
                validation_error=f"Missing required argument {req_key!r} for tool {norm_name!r}",
            )
        if properties.get(req_key, {}).get("type") == "string" and not sanitized_args[req_key].strip():
            return ToolProposal(
                proposal_id=pid,
                call_id=call.call_id,
                tool_name=norm_name,
                arguments=sanitized_args,
                generation=generation,
                epoch=epoch,
                observation_id=observation_id,
                validation_error=f"Required argument {req_key!r} for tool {norm_name!r} cannot be blank",
            )

    preview: tuple[str, ...] = ()
    if norm_name == "act":
        preview = tuple(line.strip() for line in sanitized_args["commands"].splitlines() if line.strip())
    elif norm_name == "draw":
        preview = (sanitized_args["command"].strip(),)

    return ToolProposal(
        proposal_id=pid,
        call_id=call.call_id,
        tool_name=norm_name,
        arguments=sanitized_args,
        generation=generation,
        epoch=epoch,
        observation_id=observation_id,
        executable=False,
        commands_preview=preview,
    )


def enforce_text_only_event(event: dict[str, Any]) -> tuple[dict[str, Any], int]:
    """Strip any audio output bytes from a parsed server event.

    Returns `(sanitized_event, dropped_audio_bytes)`.
    """
    dropped = int(event.get("dropped_audio_bytes", 0) or 0)
    raw_audio = event.get("audio_pcm")
    if isinstance(raw_audio, (bytes, bytearray, memoryview)) and len(raw_audio) > 0:
        dropped += len(raw_audio)

    kind = str(event.get("kind", "unknown"))
    sanitized = dict(event)
    if kind == "audio":
        sanitized["kind"] = "audio_blocked"
        sanitized["reason"] = TEXT_ONLY_POLICY_REASON
    if "audio_pcm" in sanitized or kind in {"audio", "audio_blocked"}:
        sanitized["audio_pcm"] = b""
    if dropped > 0 or kind in {"audio", "audio_blocked"}:
        sanitized["audio_blocked"] = True
        sanitized["dropped_audio_bytes"] = dropped
    sanitized["playback_allowed"] = False
    return sanitized, dropped


class RealtimeTransport:
    """Base protocol contract for live bidirectional audio-in + video + tool-proposal transports."""

    vendor: str = "unknown"
    text_only: bool = True

    def validate_egress(self, url: str, policy: EgressPolicy | None = None) -> None:
        active_policy = policy if policy is not None else EgressPolicy()
        active_policy.validate_url(url, vendor=self.vendor)

    def build_setup_payload(self, system_instruction: str) -> dict[str, Any]:
        raise NotImplementedError

    def build_audio_payload(self, pcm16: bytes, sample_rate: int = 24_000) -> dict[str, Any]:
        raise NotImplementedError

    def build_frame_payload(self, jpeg: bytes) -> dict[str, Any]:
        raise NotImplementedError

    def build_cancel_payload(self) -> dict[str, Any] | None:
        return None

    def build_tool_response_payload(self, call_id: str, name: str, result: dict[str, Any]) -> dict[str, Any]:
        raise NotImplementedError

    def parse_server_event(self, event: dict[str, Any]) -> dict[str, Any]:
        raise NotImplementedError


@dataclass(slots=True)
class RealtimeSessionPolicy:
    """Egress, budget, coalescing, and payload guardrails for a RealtimeStreamBridge."""

    egress_policy: EgressPolicy | None = None
    budget_guard: BudgetHook | None = None
    vendor: str = ""
    model: str = ""
    role: str = "realtime"
    max_in_tokens_per_turn: int = 2_000
    max_out_tokens_per_turn: int = 1_000
    max_queued_frames: int = 2
    max_audio_chunk_bytes: int = 96_000  # 2 s of 24 kHz mono PCM16
    max_frame_bytes: int = 4_000_000  # 4 MB JPEG upper bound

    def resolved_egress(self) -> EgressPolicy:
        return self.egress_policy if self.egress_policy is not None else EgressPolicy()


@dataclass(slots=True, frozen=True)
class QueuedRealtimeFrame:
    seq: int
    generation: int
    epoch: int
    observation_id: str | None
    payload: dict[str, Any]


CancelListener = Callable[[str, int, int], None]


class RealtimeStreamBridge:
    """Hardened lifecycle wrapper around any RealtimeTransport.

    Guarantees:
    - Egress and budget pre-checks before connect, setup, and every turn.
    - Strict text-only output enforcement (zero audio playback bytes emitted).
    - Typed, non-executable ToolProposal framing (never executes desktop actions).
    - Bounded frame coalescing with generation tagging and volatile buffer purge.
    - Instant synchronous barge-in and Stop cancellation propagation.
    """

    def __init__(
        self,
        transport: RealtimeTransport,
        policy: RealtimeSessionPolicy | None = None,
    ) -> None:
        if not getattr(transport, "text_only", True):
            raise AudioOutputBlockedError("Realtime transport must enforce text-only replies")
        self.transport = transport
        self.policy = policy or RealtimeSessionPolicy()
        self.vendor = self.policy.vendor or getattr(transport, "vendor", "unknown")
        self.model = self.policy.model or getattr(transport, "model", "")

        self.state: RealtimeSessionState = RealtimeSessionState.IDLE
        self.epoch: int = 0
        self.generation: int = 0
        self.active_observation_id: str | None = None

        self._frame_seq: int = 0
        self._pending_frames: deque[QueuedRealtimeFrame] = deque()
        self._pending_audio_chunks: deque[dict[str, Any]] = deque()
        self._pending_proposals: list[ToolProposal] = []
        self._rejected_proposals: list[ToolProposal] = []
        self._cancel_listeners: list[CancelListener] = []
        self._active_reservation: Any | None = None
        self._turn_dispatched = False
        self._last_cancel_reason: str | None = None

        self.blocked_audio_chunks: int = 0
        self.blocked_audio_bytes: int = 0
        self.dropped_frames: int = 0
        self.dropped_stale_events: int = 0
        self.cancelled_count: int = 0
        self.egress_checks: int = 0
        self.budget_reservations_released: int = 0
        self.budget_reservations_settled: int = 0

    def add_cancel_listener(self, listener: CancelListener) -> None:
        """Register a synchronous callback invoked as `(reason, epoch, generation)` on revocation."""
        self._cancel_listeners.append(listener)

    def _fire_cancel_listeners(self, reason: str) -> None:
        for listener in list(self._cancel_listeners):
            try:
                listener(reason, self.epoch, self.generation)
            except Exception:
                # Cancellation propagation must never be blocked by a failing listener.
                continue

    def _purge_volatile_buffers(self) -> tuple[int, int]:
        purged_frames = len(self._pending_frames)
        purged_audio = len(self._pending_audio_chunks)
        self._pending_frames.clear()
        self._pending_audio_chunks.clear()
        return purged_frames, purged_audio

    def mark_turn_dispatched(self) -> None:
        """The provider may bill this input even if no final reply arrives."""
        self._turn_dispatched = self._active_reservation is not None

    def _release_active_reservation(self, reason: str) -> bool:
        res = self._active_reservation
        if res is None:
            return False
        self._active_reservation = None
        if self.policy.budget_guard is not None:
            if self._turn_dispatched:
                self.policy.budget_guard.mark_pending(res, reason=reason)
            else:
                self.policy.budget_guard.release(res, reason=reason)
                self.budget_reservations_released += 1
        self._turn_dispatched = False
        return True

    def validate_connection(self, url: str) -> None:
        """Run egress and budget pre-checks before opening a WebSocket."""
        if self.state == RealtimeSessionState.STOPPED:
            raise RuntimeError("Cannot connect a stopped realtime session")
        self.egress_checks += 1
        self.policy.resolved_egress().validate_url(url, vendor=self.vendor)
        if self.policy.budget_guard is not None:
            self.policy.budget_guard.check_before_call()

    def validate_redirect(self, origin_url: str, location: str) -> str:
        """Validate a WebSocket/HTTP redirect against the active egress policy."""
        self.egress_checks += 1
        return self.policy.resolved_egress().validate_redirect(origin_url, location, vendor=self.vendor)

    def prepare_setup(self, system_instruction: str, *, url: str | None = None) -> dict[str, Any]:
        """Validate egress/budget and return the text-only transport setup payload."""
        if self.state == RealtimeSessionState.STOPPED:
            raise RuntimeError("Cannot setup a stopped realtime session")
        if url is not None:
            self.validate_connection(url)
        elif self.policy.budget_guard is not None:
            self.policy.budget_guard.check_before_call()
        self.state = RealtimeSessionState.CONNECTING
        return self.transport.build_setup_payload(system_instruction)

    def mark_ready(self) -> bool:
        if self.state == RealtimeSessionState.STOPPED:
            return False
        self.state = RealtimeSessionState.READY
        return True

    def bind_observation(self, observation_id: str | None, *, advance_generation: bool = False) -> int:
        if advance_generation:
            self.generation += 1
            self._purge_volatile_buffers()
            self._pending_proposals.clear()
        self.active_observation_id = observation_id
        return self.generation

    def begin_turn(
        self,
        *,
        max_in_tokens: int | None = None,
        max_out_tokens: int | None = None,
        observation_id: str | None = None,
    ) -> int:
        """Reserve budget and activate a new generation for an outbound model turn."""
        if self.state == RealtimeSessionState.STOPPED:
            raise RuntimeError("Cannot begin turn on a stopped realtime session")
        if self._active_reservation is not None:
            self._release_active_reservation(reason="superseded")
        if self.policy.budget_guard is not None:
            in_tok = self.policy.max_in_tokens_per_turn if max_in_tokens is None else max_in_tokens
            out_tok = self.policy.max_out_tokens_per_turn if max_out_tokens is None else max_out_tokens
            self._active_reservation = self.policy.budget_guard.reserve(
                self.vendor,
                in_tok,
                out_tok,
                model=self.model,
                role=self.policy.role,
            )
        self.generation += 1
        if observation_id is not None:
            self.active_observation_id = observation_id
        self.state = RealtimeSessionState.ACTIVE
        return self.generation

    def settle_turn(self, in_tokens: int, out_tokens: int) -> bool:
        res = self._active_reservation
        if res is None:
            return False
        self._active_reservation = None
        self._turn_dispatched = False
        if self.policy.budget_guard is not None:
            self.policy.budget_guard.settle(res, in_tokens, out_tokens)
            self.budget_reservations_settled += 1
        return True

    def release_turn(self, reason: str = "not_sent") -> bool:
        return self._release_active_reservation(reason=reason)

    def enqueue_audio(self, pcm16: bytes, sample_rate: int = 24_000) -> dict[str, Any] | None:
        """Queue an audio-input-only PCM16 chunk bound to the current epoch and generation."""
        if self.state == RealtimeSessionState.STOPPED:
            return None
        if not pcm16:
            return None
        if len(pcm16) % 2 != 0:
            raise ValueError("PCM16 audio chunk must have an even byte length")
        if len(pcm16) > self.policy.max_audio_chunk_bytes:
            raise ValueError(
                f"PCM16 audio chunk exceeds limit: {len(pcm16)} > {self.policy.max_audio_chunk_bytes} bytes"
            )
        payload = self.transport.build_audio_payload(pcm16, sample_rate=sample_rate)
        self._pending_audio_chunks.append(payload)
        while len(self._pending_audio_chunks) > 8:
            self._pending_audio_chunks.popleft()
        return payload

    def enqueue_frame(
        self,
        jpeg: bytes,
        *,
        observation_id: str | None = None,
        generation: int | None = None,
    ) -> QueuedRealtimeFrame | None:
        """Queue a screen frame with bounded coalescing and generation checks.

        Drops stale-generation frames immediately and drops the oldest superseded
        frame when the queue is at `max_queued_frames`.
        """
        if self.state == RealtimeSessionState.STOPPED:
            return None
        if generation is not None and generation != self.generation:
            self.dropped_stale_events += 1
            return None
        if not jpeg:
            return None
        if len(jpeg) > self.policy.max_frame_bytes:
            raise ValueError(f"JPEG frame exceeds limit: {len(jpeg)} > {self.policy.max_frame_bytes} bytes")

        cap = max(1, self.policy.max_queued_frames)
        while len(self._pending_frames) >= cap:
            self._pending_frames.popleft()
            self.dropped_frames += 1

        self._frame_seq += 1
        frame = QueuedRealtimeFrame(
            seq=self._frame_seq,
            generation=self.generation,
            epoch=self.epoch,
            observation_id=observation_id if observation_id is not None else self.active_observation_id,
            payload=self.transport.build_frame_payload(jpeg),
        )
        self._pending_frames.append(frame)
        return frame

    def drain_pending_frames(self) -> list[QueuedRealtimeFrame]:
        """Return queued frames matching the current generation and clear the buffer."""
        if self.state == RealtimeSessionState.STOPPED:
            self._pending_frames.clear()
            return []
        valid = [f for f in self._pending_frames if f.generation == self.generation and f.epoch == self.epoch]
        stale = len(self._pending_frames) - len(valid)
        if stale:
            self.dropped_stale_events += stale
        self._pending_frames.clear()
        return valid

    def drain_pending_audio(self) -> list[dict[str, Any]]:
        if self.state == RealtimeSessionState.STOPPED:
            self._pending_audio_chunks.clear()
            return []
        chunks = list(self._pending_audio_chunks)
        self._pending_audio_chunks.clear()
        return chunks

    def trigger_barge_in(self, reason: str = "barge_in") -> dict[str, Any]:
        """Immediately revoke the active turn, purge volatile buffers, and emit cancel signal."""
        self.epoch += 1
        self.generation += 1
        self.cancelled_count += 1
        self._last_cancel_reason = reason
        purged_frames, purged_audio = self._purge_volatile_buffers()
        dropped_proposals = len(self._pending_proposals)
        self._pending_proposals.clear()
        released_budget = self._release_active_reservation(reason=reason)
        if self.state != RealtimeSessionState.STOPPED:
            self.state = RealtimeSessionState.INTERRUPTED
        cancel_payload = self.transport.build_cancel_payload()
        self._fire_cancel_listeners(reason)
        return {
            "kind": "barge_in",
            "reason": reason,
            "epoch": self.epoch,
            "generation": self.generation,
            "cancel_payload": cancel_payload,
            "dropped_proposals": dropped_proposals,
            "purged_frames": purged_frames,
            "purged_audio_chunks": purged_audio,
            "released_budget": released_budget,
        }

    def stop(self, reason: str = "stop") -> dict[str, Any]:
        """Terminal Stop revocation. Rejects all future media, events, and tool proposals."""
        self.epoch += 1
        self.generation += 1
        self.cancelled_count += 1
        self._last_cancel_reason = reason
        self.state = RealtimeSessionState.STOPPED
        purged_frames, purged_audio = self._purge_volatile_buffers()
        dropped_proposals = len(self._pending_proposals)
        self._pending_proposals.clear()
        self.active_observation_id = None
        released_budget = self._release_active_reservation(reason=reason)
        cancel_payload = self.transport.build_cancel_payload()
        self._fire_cancel_listeners(reason)
        return {
            "kind": "stopped",
            "reason": reason,
            "epoch": self.epoch,
            "generation": self.generation,
            "cancel_payload": cancel_payload,
            "dropped_proposals": dropped_proposals,
            "purged_frames": purged_frames,
            "purged_audio_chunks": purged_audio,
            "released_budget": released_budget,
        }

    def handle_server_event(
        self,
        event: dict[str, Any],
        *,
        event_generation: int | None = None,
    ) -> dict[str, Any]:
        """Parse and enforce safety invariants on an incoming server WebSocket event."""
        if self.state == RealtimeSessionState.STOPPED:
            self.dropped_stale_events += 1
            return {
                "kind": "dropped_stopped",
                "epoch": self.epoch,
                "generation": self.generation,
                "playback_allowed": False,
                "audio_pcm": b"",
            }

        if event_generation is not None and event_generation != self.generation:
            self.dropped_stale_events += 1
            return {
                "kind": "dropped_stale",
                "epoch": self.epoch,
                "generation": self.generation,
                "event_generation": event_generation,
                "playback_allowed": False,
                "audio_pcm": b"",
            }

        parsed = self.transport.parse_server_event(event)
        sanitized, dropped_audio = enforce_text_only_event(parsed)
        if dropped_audio > 0:
            self.blocked_audio_chunks += 1
            self.blocked_audio_bytes += dropped_audio

        kind = str(sanitized.get("kind", "unknown"))
        if kind == "ready":
            self.state = RealtimeSessionState.READY
            sanitized["epoch"] = self.epoch
            sanitized["generation"] = self.generation
            return sanitized

        if kind in {"barge_in", "interrupted"}:
            return self.trigger_barge_in(reason=str(sanitized.get("reason", kind)))

        if kind == "tool_calls":
            calls: list[RealtimeToolCall] = list(sanitized.get("calls") or [])
            accepted: list[ToolProposal] = []
            rejected: list[ToolProposal] = []
            for call in calls:
                proposal = validate_tool_call_to_proposal(
                    call,
                    generation=self.generation,
                    epoch=self.epoch,
                    observation_id=self.active_observation_id,
                )
                if proposal.is_valid:
                    self._pending_proposals.append(proposal)
                    accepted.append(proposal)
                else:
                    self._rejected_proposals.append(proposal)
                    rejected.append(proposal)
            return {
                "kind": "tool_proposals",
                "proposals": accepted,
                "rejected": rejected,
                "executable": False,
                "playback_allowed": False,
                "epoch": self.epoch,
                "generation": self.generation,
            }

        if kind == "error":
            self.state = RealtimeSessionState.ERROR
            self._release_active_reservation(reason="provider_error")

        sanitized["epoch"] = self.epoch
        sanitized["generation"] = self.generation
        return sanitized

    def consume_pending_proposals(self) -> list[ToolProposal]:
        """Drain validated non-executable proposals for routing through the SafetyGate/broker."""
        if self.state == RealtimeSessionState.STOPPED:
            self._pending_proposals.clear()
            return []
        proposals = [p for p in self._pending_proposals if p.generation == self.generation and p.epoch == self.epoch]
        self._pending_proposals.clear()
        return proposals

    def build_tool_response(
        self,
        call_id: str,
        name: str,
        result: dict[str, Any],
        *,
        generation: int | None = None,
    ) -> dict[str, Any] | None:
        if self.state == RealtimeSessionState.STOPPED:
            return None
        if generation is not None and generation != self.generation:
            self.dropped_stale_events += 1
            return None
        return self.transport.build_tool_response_payload(call_id, name, result)

    def stats(self) -> dict[str, Any]:
        return {
            "state": self.state.value,
            "vendor": self.vendor,
            "model": self.model,
            "epoch": self.epoch,
            "generation": self.generation,
            "last_cancel_reason": self._last_cancel_reason,
            "pending_frames": len(self._pending_frames),
            "pending_audio_chunks": len(self._pending_audio_chunks),
            "pending_proposals": len(self._pending_proposals),
            "rejected_proposals": len(self._rejected_proposals),
            "blocked_audio_chunks": self.blocked_audio_chunks,
            "blocked_audio_bytes": self.blocked_audio_bytes,
            "dropped_frames": self.dropped_frames,
            "dropped_stale_events": self.dropped_stale_events,
            "cancelled_count": self.cancelled_count,
            "egress_checks": self.egress_checks,
            "budget_reservations_released": self.budget_reservations_released,
            "budget_reservations_settled": self.budget_reservations_settled,
            "text_only": True,
        }
