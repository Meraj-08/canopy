"""Canopy Brain Session & Local WebSocket Server.

Orchestrates the full agent loop:
  Instant 0ms Multilingual Path -> Self-Healing Routine Engine -> Streaming Multi-Model Router
  -> CommandStreamGuard -> 2-Tier SafetyGate -> PrivacyShield -> HMAC Single-Use PermitIssuer
  -> Post-Action Evidence Verification -> Undo Stack -> 7-Clock Telemetry.
"""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import re
import time
import uuid
from dataclasses import dataclass, field
from typing import Any

import websockets
from websockets.exceptions import ConnectionClosed

from .audio.stream import VoiceInput
from .dispatch import DesktopDispatch
from .commands import Command, CommandKind, CommandStreamGuard, CommandParseError, parse_command
from .decider import DecisionEngine, DecisionKind
from .goal_check import (APP_NAMES, ambiguous_slider_request, instant_placements_verified,
                         normalize_app, slider_request)
from .instant import match_instant_command
from .live import LiveConfig, LiveSession
from .protocol import (
    AXElement,
    DisplayInfo,
    Envelope,
    ExecutionMode,
    MediaKind,
    decode_media_frame,
    verify_owner_proof,
)
from .providers import BudgetGuard, ModelRouter, ProviderSpec, parse_provider_spec
from .recovery import run_live_plan, challenge_visible, describe
from .routines import RoutineEngine
from .review import PendingReview, review_edit
from .safety import PermitIssuer, PrivacyShield, SafetyDecision, SafetyGate
from .telemetry import ClockSample, TelemetryRecorder


@dataclass(slots=True)
class TaskRecord:
    task_id: str
    text: str
    status: str = "running"  # running | waiting_confirm | completed | blocked | stopped
    mode: str = "dry-run"
    commands_dispatched: int = 0
    commands_blocked: int = 0
    commands_verified: int = 0
    summary: str = ""
    created_at: float = field(default_factory=time.time)

    def to_dict(self) -> dict[str, Any]:
        return {
            "task_id": self.task_id,
            "text": self.text,
            "status": self.status,
            "mode": self.mode,
            "commands_dispatched": self.commands_dispatched,
            "commands_blocked": self.commands_blocked,
            "commands_verified": self.commands_verified,
            "summary": self.summary,
        }


@dataclass(slots=True)
class UndoEntry:
    cmd_id: str
    bundle: str
    ts: float = field(default_factory=time.time)


class BrainSession:
    """Stateful session backing both WebSocket clients and MCP/CLI runs."""

    def __init__(
        self,
        *,
        providers: list[ProviderSpec] | None = None,
        decider_backend: str = "local",
        mode: ExecutionMode = ExecutionMode.DRY_RUN,
        target_app: str | None = None,
        drive_consent: bool = False,
        confirmations: bool = True,
        max_cost_usd: float = 2.00,
    ) -> None:
        self.session_id = f"sess_{uuid.uuid4().hex[:12]}"
        self.mode = mode
        self.target_app = target_app
        self.active_app: str | None = target_app
        self.last_app: str | None = target_app
        self.displays: list[DisplayInfo] = []
        self.elements: dict[int, AXElement] = {}
        self.observation_id = 0
        self.frame_observation = -1
        self.latest_frame_seq: int = 0
        self.latest_frame_jpeg: bytes | None = None
        self.memory_text: str = ""
        self.stopped: bool = False

        specs = providers or [parse_provider_spec("fake:demo")]
        self.budget = BudgetGuard(max_usd=max_cost_usd)
        self.router = ModelRouter(specs, budget=self.budget)
        self.decider = DecisionEngine(backend=decider_backend)
        self.stream_guard = CommandStreamGuard()
        self.review_enabled = confirmations
        self.safety = SafetyGate(
            confirmations_enabled=True,
            drive_consent=drive_consent,
            target_app=target_app,
        )
        self.privacy = PrivacyShield()
        self.permits = PermitIssuer()
        self.desktop: DesktopDispatch | None = None
        self.routines = RoutineEngine()
        self.telemetry = TelemetryRecorder()
        self.live = LiveSession(LiveConfig(), decider=self.decider)

        self.tasks: dict[str, TaskRecord] = {}
        self.undo_stack: list[UndoEntry] = []
        self.review: PendingReview | None = None
        self.review_timeout = 30.0
        self._cmd_counter = 0
        self.require_initial_observation = False
        # One worker per connection. Keep the last mutation until the terminal
        # receipt is sent, including gaps between actions in an autonomous task.
        self.turn_mutation: tuple[str, TaskRecord | None, int] | None = None
        self.interrupted_cmd_id: str | None = None

    def interrupt_mutation(self) -> None:
        """Delivery may have happened. No late packet can reopen this session."""
        if self.turn_mutation is None or self.interrupted_cmd_id is not None:
            return
        self.interrupted_cmd_id, task, attempt = self.turn_mutation
        if task is not None:
            # Cancellation may skip the caller's normal post-dispatch accounting.
            task.commands_dispatched = max(task.commands_dispatched, attempt)
            task.summary = "An action may have changed the app. Check it before continuing."
        self.stop_all()
        self.active_app = None
        self.elements.clear()
        self.latest_frame_jpeg = None
        self.latest_frame_seq = 0
        self.frame_observation = -1
        self.undo_stack.clear()

    def next_cmd_id(self) -> str:
        self._cmd_counter += 1
        return f"{self._cmd_counter:04d}"

    def stop_all(self) -> None:
        """Immediate Esc x2 kill-switch: revokes all outstanding permits and halts live session."""
        self.stopped = True
        self.permits.revoke_session(self.session_id)
        if self.review:
            self.review.invalidate()
        self.live.stop("kill_switch")
        for t in self.tasks.values():
            if t.status in {"running", "waiting_confirm"}:
                t.status = "stopped"

    def set_mode(self, mode: ExecutionMode, *, drive_consent: bool | None = None) -> None:
        if self.review:
            self.review.invalidate()
        self.mode = mode
        if drive_consent is not None:
            self.safety.drive_consent = drive_consent

    def update_elements(self, elements: list[AXElement]) -> None:
        if self.review:
            self.review.invalidate()
        self.latest_frame_jpeg = None
        self.latest_frame_seq = 0
        self.frame_observation = -1
        self.observation_id += 1
        self.elements = {el.ref: el for el in elements}

    def ingest_binary_frame(self, raw: bytes) -> dict[str, Any]:
        frame = decode_media_frame(raw)
        if frame.kind == MediaKind.SCREEN_FRAME:
            if (not self.active_app or self.observation_id == 0 or self.frame_observation == self.observation_id
                    or not frame.payload or not self.live.accept_frame(frame.seq, fresh_observation=True)):
                return {"kind": "frame_dropped"}
            self.frame_observation = self.observation_id
            self.latest_frame_seq = frame.seq
            self.latest_frame_jpeg = frame.payload
            return {"kind": "screen_frame", "seq": frame.seq, "bytes": len(frame.payload)}
        return {"kind": frame.kind.name.lower(), "seq": frame.seq, "bytes": len(frame.payload)}

    async def process_command(self, cmd: Command, *, provider_name: str = "direct",
                              task: TaskRecord | None = None, literal_input: bool = False) -> dict[str, Any]:
        """Run a single Command through StreamGuard -> SafetyGate -> PermitIssuer -> Telemetry."""
        if self.stopped:
            return {"ok": False, "status": "stopped", "reason": "session_stopped"}

        if not cmd.is_read_only and challenge_visible(self.elements):
            return {"ok": False, "status": "handoff", "reason": "Complete human verification first"}
        t_start = time.perf_counter()
        allowed_stream, stream_reason = self.stream_guard.check(cmd)
        if not allowed_stream:
            return {"ok": False, "status": "suppressed", "reason": stream_reason}

        undoing = cmd.kind == CommandKind.UNDO
        if undoing:
            if (not self.undo_stack or cmd.args.get("steps") != 1 or
                    self.undo_stack[-1].bundle != self.active_app or self.active_app not in APP_NAMES):
                return {"ok": False, "status": "undo_empty", "reason": "No verified window change for this app"}
            # Geometry and the AX window handle stay in the native executor.
            cmd = Command(CommandKind.MOVE_WINDOW, "undo",
                          {"app": APP_NAMES[self.active_app], "position": "undo"})
        elif cmd.kind == CommandKind.MOVE_WINDOW and cmd.args.get("position", "").strip().lower() == "undo":
            return {"ok": False, "status": "blocked", "reason": "Request undo explicitly"}

        assessed_revision = self.observation_id
        # Tier-1 deterministic safety gate
        assessment = self.safety.evaluate(
            cmd,
            mode=self.mode,
            elements=self.elements,
            active_app=self.active_app,
        )
        if assessment.decision == SafetyDecision.DENY:
            return {
                "ok": False,
                "status": "denied",
                "reason": assessment.reason,
                "risk_score": assessment.risk_score,
            }

        # Tier-2 fast decision check for mutating actions
        if not cmd.is_read_only and assessment.decision == SafetyDecision.ALLOW:
            el_label = self.elements[cmd.element_ref].label if cmd.element_ref in self.elements else ""
            tier2 = await self.decider.decide(
                DecisionKind.IS_RISKY,
                {"line": cmd.raw, "element_label": el_label},
            )
            if tier2.answer and self.safety.confirmations_enabled and self.mode != ExecutionMode.DRY_RUN:
                assessment = type(assessment)(
                    decision=SafetyDecision.CONFIRM,
                    reason=f"tier2_risk_escalation:{tier2.reason}",
                    tier=2,
                    risk_score=tier2.confidence,
                    countdown_s=15,
                )

        # A challenge can replace the observed editor while the risk check yields.
        # Do not request approval or issue a permit against that new observation.
        if not cmd.is_read_only and challenge_visible(self.elements):
            return {"ok": False, "status": "handoff", "reason": "Complete human verification first"}
        if self.mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE):
            return {"ok": True, "status": "preview", "command": cmd.to_wire(self.next_cmd_id())}
        if cmd.kind in (CommandKind.SAY, CommandKind.DONE, CommandKind.NOTE, CommandKind.ANSWER):
            return {"ok": True, "status": "message", "command": cmd.to_wire(self.next_cmd_id())}
        if not self.desktop:
            return {"ok": False, "status": "unavailable", "reason": "No authenticated desktop"}
        target = self.target_app or self.active_app
        if self.require_initial_observation and (not self.observation_id or self.active_app != target):
            return {"ok": False, "status": "stale", "reason": "Observe the intended application first"}
        if not target or target == "*":
            return {"ok": False, "status": "blocked", "reason": "No application target"}
        if cmd.element_ref is not None and cmd.element_ref not in self.elements:
            return {"ok": False, "status": "blocked", "reason": "Unknown accessibility target"}
        if self.stopped:
            return {"ok": False, "status": "stopped"}
        # Direct low-risk dictation is already a literal user instruction.
        # Planner/routine writes always require review. Other risky actions
        # remain blocked even when the user disables interactive prompts.
        review = (assessment.decision == SafetyDecision.CONFIRM or cmd.kind == CommandKind.AX_SET
                  or (cmd.kind == CommandKind.TYPE and not literal_input))
        if review:
            if cmd.kind not in (CommandKind.AX_SET, CommandKind.TYPE):
                return {"ok": False, "status": "blocked", "reason": "Complete this high-impact action manually"}
            if task is None or not self.review_enabled:
                return {"ok": False, "status": "confirm_required", "reason": "Manual edit review required"}
            frozen = cmd.to_wire("")
            frozen["args"] = dict(cmd.args)
            decision, detail = await review_edit(self, task, cmd, target)
            if decision != "approved":
                return {"ok": False, "status": decision, "reason": detail}
            if frozen != cmd.to_wire("") or self.safety.evaluate(
                    cmd, mode=self.mode, elements=self.elements, active_app=self.active_app
            ).decision == SafetyDecision.DENY:
                return {"ok": False, "status": "stale", "reason": "Reviewed action changed"}
            cmd_id = detail
        else:
            cmd_id = self.next_cmd_id()
        destination = normalize_app(cmd) if cmd.kind == CommandKind.OPEN else None
        if cmd.kind == CommandKind.OPEN and destination is None:
            return {"ok": False, "status": "blocked", "reason": "Unsupported application"}
        slider_evidence = None
        if cmd.kind == CommandKind.DRAG:
            if assessed_revision != self.observation_id:
                return {"ok": False, "status": "stale", "reason": "Slider observation changed"}
            label = self.elements[cmd.element_ref].label
            slider_evidence = f"AX slider {label} at {cmd.args['value']}% of range"
        command = cmd.to_wire(cmd_id)
        permit = self.permits.issue(session_id=self.session_id, cmd_id=cmd_id,
                                    target_app=target, frame_seq=self.latest_frame_seq)
        start = time.perf_counter()
        command["action_proof"] = self.permits.action_proof(command, permit)
        if not cmd.is_read_only:
            # Mark before awaiting send. A cancelled send may already be on the wire.
            self.turn_mutation = (cmd_id, task, task.commands_dispatched + 1 if task else 1)
        revision = self.observation_id
        result = await self.desktop.execute(command, permit.to_dict())
        if slider_evidence and result["ok"] and (
                result.get("evidence") != slider_evidence or self.observation_id != revision + 1):
            result = dict(ok=False, status="unverified", retryable=False,
                          reason="Slider may have changed. Missing matching readback or fresh observation.")
        # In tracked sessions the connection accepts exactly one AX snapshot
        # tagged with this pending action's ID. A partial change is never a
        # success, even when native readback supports an explicit Undo.
        partial = result.get("partial_change") is True
        if partial and (self.stopped or self.active_app != target or self.observation_id != revision + 1):
            result = dict(ok=False, status="stale", reason="Cannot verify the partially changed window")
            partial = False
        # A delivery acknowledgement cannot establish which app now owns focus.
        # Check even the last launch, before updating follow-up context or undo.
        if result["ok"] and self.stopped:
            result = dict(ok=False, status="stopped", reason="Stopped")
        elif result["ok"] and (
            (destination and self.observation_id <= revision)
            or self.active_app != (destination or target)
        ):
            result = dict(ok=False, status="stale", reason="Expected application was not observed")
        elapsed = (time.perf_counter() - start) * 1000
        self.telemetry.record(ClockSample(
            cmd_id=cmd_id, command=cmd.kind.value, mode=self.mode.value, provider=provider_name,
            ok=result["ok"], dispatch_ms=(start - t_start) * 1000, feedback_ms=elapsed,
        ))
        if partial or result["status"] == "verified":
            if undoing:
                # A partial restoration updates the native entry in place.
                if not partial:
                    self.undo_stack.pop()
            elif cmd.kind in (CommandKind.MOVE_WINDOW, CommandKind.MAXIMIZE):
                if partial or result.get("evidence") == "AX position and size matched":
                    self.undo_stack.append(UndoEntry(cmd_id, target))
                    self.undo_stack = self.undo_stack[-32:]
            elif not cmd.is_read_only:
                self.undo_stack.clear()
        elif not cmd.is_read_only and not result.get("retryable"):
            self.undo_stack.clear()
        if destination and result["ok"] and result["status"] == "verified":
            self.last_app = APP_NAMES[destination]
        return {**result, "cmd_id": cmd_id, "dispatched": True}

    async def _execute_plan(self, task: TaskRecord, commands: list[Command], provider: str,
                            summary: str = "") -> list[dict[str, Any]]:
        results = []
        if not commands or len(commands) > 24:
            task.status = "blocked"
            task.summary = "Plan is empty or exceeds the 24 action limit"
            return results
        compound_layout = (provider == "instant:local" and any(c.kind == CommandKind.OPEN for c in commands)
                           and any(c.kind == CommandKind.MOVE_WINDOW for c in commands))
        steps = []
        for index, cmd in enumerate(commands):
            revision = self.observation_id
            before = self.active_app
            result = await self.process_command(cmd, provider_name=provider, task=task,
                                                literal_input=provider == "instant:local")
            windows = result.pop("_windows", {})
            if compound_layout and cmd.kind in (CommandKind.OPEN, CommandKind.MOVE_WINDOW):
                steps.append((self.active_app, cmd.args.get("position", ""), windows))
            results.append(result)
            task.commands_dispatched += int(result.get("dispatched", False))
            task.commands_verified += int(result["status"] == "verified")
            if not result["ok"]:
                task.commands_blocked += 1
                task.status = result["status"]
                task.summary = result.get("reason") or task.status
                return results
            if result["status"] == "verified" and challenge_visible(self.elements):
                # Retain the action receipt, but do not claim the task is complete
                # or continue a saved sequence through a human-only step.
                task.status = "handoff"
                task.summary = "Complete human verification before continuing"
                return results
            if cmd.kind == CommandKind.DONE:
                break
            if result["status"] == "verified" and any(
                not c.is_read_only for c in commands[index + 1:]
            ):
                if (self.observation_id <= revision or not self.active_app or
                        (cmd.kind != CommandKind.OPEN and before != self.active_app)):
                    task.status = "stale"
                    task.summary = "Cannot continue without a fresh observation of the expected application"
                    return results
        if task.commands_verified and compound_layout and not instant_placements_verified(steps):
            task.status = "unverified"
            task.summary = "Could not verify final placement of the requested windows"
        elif task.commands_verified:
            task.status = "completed"
            task.summary = summary or f"Verified {task.commands_verified} desktop action(s)"
        elif self.mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE):
            task.status = "preview"
            task.summary = f"Preview only: {len(results)} command(s)"
        else:
            task.status = "response"
            task.summary = "No desktop action executed"
        return results

    async def run_task(self, text: str, *, routine_param: str = "", card_order: tuple[str, ...] = ()) -> dict[str, Any]:
        """Run an end-to-end user request through instant -> routine -> multi-model planner."""
        self.stream_guard.begin_turn()
        task_id = f"task_{uuid.uuid4().hex[:8]}"
        scrubbed_text, redactions = self.privacy.scrub_text(text)
        task = TaskRecord(task_id=task_id, text=scrubbed_text, mode=self.mode.value)
        if len(self.tasks) >= 128:
            self.tasks.pop(next(iter(self.tasks)))
        self.tasks[task_id] = task


        # 2. Try 0ms multilingual instant fast-path
        instant = match_instant_command(scrubbed_text, last_app=self.last_app)
        if instant is not None:
            if not instant.commands:
                task.status, task.summary = "handoff", instant.spoken_reply
                results = []
            else:
                results = await self._execute_plan(task, instant.commands, "instant:local", instant.spoken_reply)
            return {
                "task": task.to_dict(),
                "route": "instant",
                "language": instant.language,
                "results": results,
                "budget": self.budget.report(),
            }

        # Never allow a planner to reinterpret rejected drag syntax as a valid slider.
        if (self.mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND)
                and re.match(r"^\s*drag\s+(?:#|[+-]?\d|nan\b|inf\b)", scrubbed_text, re.I)):
            task.status = "blocked"
            task.summary = "Use drag #N PERCENT for an observed slider"
            return {"task": task.to_dict(), "results": [], "route": "instant"}

        if (self.mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND)
                and ambiguous_slider_request(scrubbed_text)):
            task.status = "blocked"
            task.summary = "Request one named slider position as a percentage of its range."
            return {"task": task.to_dict(), "results": [], "route": "instant", "budget": self.budget.report()}

        # 3. Try self-healing saved routine
        if routine := self.routines.get(scrubbed_text):
            # Routines cannot express slider travel. A matching name is ambiguous.
            if self.mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND) and slider_request(scrubbed_text):
                task.status = "blocked"
                task.summary = "Slider request matches a saved routine. Rephrase the request."
                return {"task": task.to_dict(), "results": [], "route": "routine", "budget": self.budget.report()}
            resolution = self.routines.resolve(
                routine,
                elements=list(self.elements.values()),
                param=routine_param,
            )
            if not resolution.needs_planner_handoff:
                results = await self._execute_plan(task, resolution.commands, "routine:local")
                return {
                    "task": task.to_dict(),
                    "route": "routine",
                    "healed_bindings": resolution.healed_bindings,
                    "results": results,
                    "budget": self.budget.report(),
                }

        # Only the preview path may use a complete batch from the model.
        if self.mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            if self.desktop is None:
                task.status = "unavailable"
                task.summary = "No authenticated desktop"
                return {"task": task.to_dict(), "results": [], "route": "planner"}
            return await run_live_plan(self, task, scrubbed_text, redactions, card_order=card_order)

        # 4. General multi-model streaming planner with PrivacyShield audit
        full_prompt = describe(self, [], scrubbed_text)
        frame = self.latest_frame_jpeg if self.frame_observation == self.observation_id else None
        provider_used, lines, inference_ms = await self.router.stream_plan(
            prompt=full_prompt,
            frame_jpeg=frame,
        )
        self.privacy.record_egress(
            provider=provider_used,
            redactions=redactions,
            frame_included=frame is not None,
            target_app=self.target_app,
            char_count=len(full_prompt),
        )

        try:
            commands = [cmd for line in lines if (cmd := parse_command(line)) is not None]
        except CommandParseError:
            task.status = "parse_error"
            task.summary = "Invalid plan. No commands dispatched."
            results = []
        else:
            results = await self._execute_plan(task, commands, provider_used)
        return {
            "task": task.to_dict(),
            "route": "planner",
            "provider": provider_used,
            "inference_ms": round(inference_ms, 2),
            "redactions": redactions,
            "results": results,
            "budget": self.budget.report(),
        }


class CanopyBrainServer:
    """Async WebSocket server serving Protocol v2 at ws://127.0.0.1:8765/v1/session."""

    VOICE_OBSERVATION_TIMEOUT = 5.0

    @staticmethod
    def _valid_voice_controls(controls: Any) -> bool:
        if not isinstance(controls, list) or len(controls) > 160:
            return False
        seen = set()
        for el in controls:
            if not isinstance(el, dict):
                return False
            ref = el.get("ref")
            if type(ref) is not int or ref < 1 or ref in seen:
                return False
            seen.add(ref)
            frame = el.get("frame", [0, 0, 0, 0])
            if (not isinstance(frame, list) or len(frame) != 4
                    or any(type(n) not in (int, float) or not -1e7 < n < 1e7 for n in frame)
                    or any(type(el.get(k, False)) is not bool for k in ("secure", "enabled", "focused"))
                    or any(not isinstance(el.get(k), str) for k in ("role", "label"))):
                return False
        return True

    def __init__(
        self,
        *,
        host: str = "127.0.0.1",
        port: int = 8765,
        providers: list[ProviderSpec] | None = None,
        owner_token: str | None = None,
        action_timeout: float = 12.0,
    ) -> None:
        self.host = host
        self.port = port
        self.providers = providers or [parse_provider_spec("fake:demo")]
        self.owner_token = owner_token
        self.action_timeout = action_timeout
        self.nonces: set[str] = set()
        self.sessions: dict[str, BrainSession] = {}

    async def serve_forever(self) -> None:
        async with websockets.serve(self.handle_connection, self.host, self.port):
            await asyncio.Future()

    def _create(self, data: dict[str, Any], websocket: Any) -> tuple[BrainSession, dict[str, Any]]:
        nonce = str(data.get("owner_nonce", ""))
        if self.owner_token:
            if nonce in self.nonces or not verify_owner_proof(
                self.owner_token, nonce, str(data.get("owner_proof", ""))
            ):
                raise PermissionError("Invalid or reused owner proof")
            self.nonces.add(nonce)
        mode = ExecutionMode(data.get("mode", "dry-run"))
        if mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND) and not self.owner_token:
            raise PermissionError("Live actions require an authenticated desktop")
        session = BrainSession(
            providers=self.providers, mode=mode, target_app=data.get("target_app"),
            drive_consent=data.get("drive_consent") is True,
            confirmations=data.get("confirmations") is not False,
        )
        reply = {"session_id": session.session_id, "mode": mode.value,
                 "capabilities": ["ax.elements", "ax.verify", "routines", "privacy.shield", "budget.guard"]}
        requested = data.get("capabilities")
        if isinstance(requested, list) and "task.started" in requested:
            reply["capabilities"].append("task.started")
            session.require_initial_observation = True
            if self.owner_token and "voice.observe" in requested:
                reply["capabilities"].append("voice.observe")
        if self.owner_token:
            key = self.owner_token.encode()
            session.permits = PermitIssuer(secret=key)
            session.desktop = DesktopDispatch(session.session_id, websocket.send, self.action_timeout)
            reply["capabilities"].extend(["permits.hmac", "action.execute", "live"])
            reply["server_proof"] = hmac.digest(
                key, f"canopy brain\n{nonce}\n{session.session_id}".encode(), "sha256"
            ).hex()
        return session, reply

    async def handle_connection(self, websocket: Any) -> None:
        session = None
        worker: asyncio.Task | None = None
        voice: VoiceInput | None = None
        task_events = False
        refresh_voice = False
        voice_query: str | None = None
        voice_ready: asyncio.Future[bool] | None = None
        voice_frame: int | None = None
        last_observed_command = None
        accept_screen = False

        async def report(outcome: dict[str, Any]) -> bool:
            task = outcome["task"]
            if task["status"] in ("timeout", "stopped") or (session.desktop and session.desktop.unacknowledged):
                session.interrupt_mutation()
            if session.interrupted_cmd_id:
                task["interrupted_cmd_id"] = session.interrupted_cmd_id
                task["summary"] = ("An action may have changed the app. Check it and start "
                                   "a new session with a fresh observation before continuing.")
                if task["status"] not in ("timeout", "failed"):
                    task["status"] = "stopped"
            return await deliver_receipt("task.updated", outcome)

        async def deliver_receipt(kind: str, data: dict[str, Any]) -> bool:
            try:
                await emit(kind, data)
            except Exception:
                # A terminal send may have reached the client. Never replay it or
                # admit a replacement mutation while the transport is closing.
                session.interrupt_mutation()
                if not session.stopped:
                    session.stop_all()
                try:
                    await websocket.close()
                except (OSError, ConnectionClosed):
                    pass  # Transport already lost. The session stays retired.
                return False
            session.turn_mutation = None
            return True

        async def emit(kind: str, data: dict[str, Any]) -> None:
            sid = session.session_id if session else None
            await websocket.send(Envelope(kind, data, session=sid).to_json())

        async def run(text: str | None, card_order: tuple[str, ...] = ()) -> None:
            if task_events:
                await emit("task.started", {"mode": session.mode.value, "target_app": session.active_app})
            try:
                if text is None:
                    result = await session.process_command(Command(CommandKind.UNDO, "undo", {"steps": 1}))
                    if not task_events:
                        if result["status"] == "timeout":
                            session.interrupt_mutation()
                            result.update(interrupted_cmd_id=session.interrupted_cmd_id,
                                          reason="Undo may have changed the app. Check it and reconnect.")
                        await deliver_receipt("undo.result", result)
                        return
                    summary = ("Original window placement restored" if result["status"] == "verified"
                               else result.get("reason") or "Window undo unavailable")
                    outcome = {"task": {"status": result["status"], "summary": summary}}
                else:
                    outcome = await session.run_task(text, card_order=card_order)
            except Exception:
                # Avoid leaking provider error bodies, credentials or raw desktop text.
                session.interrupt_mutation()
                if not task_events and not session.interrupted_cmd_id:
                    await emit("error", {"code": "task_failed", "message": "Planning or dispatch failed"})
                    return
                outcome = {"task": {"status": "failed", "summary": "Planning or dispatch failed"}}
            if await report(outcome):
                await emit("budget.update", session.budget.report())

        async def run_speech(text: str) -> None:
            # Reserve the worker during capture without blocking the socket reader.
            # Replacing speech, stopping or disconnecting cancels this same worker.
            nonlocal voice_query, voice_ready, voice_frame, accept_screen
            voice_query = uuid.uuid4().hex
            voice_ready = asyncio.get_running_loop().create_future()
            accept_screen = False
            try:
                async with asyncio.timeout(self.VOICE_OBSERVATION_TIMEOUT):
                    await emit("ax.query", {"purpose": "voice", "request_id": voice_query})
                    valid = await voice_ready
            except TimeoutError:
                valid = False
            finally:
                voice_query = voice_ready = voice_frame = None
                accept_screen = False
            if not valid:
                await emit("task.updated", {"task": {"status": "stale", "summary":
                    "No fresh voice target. Check the intended app and repeat the request."}})
            elif voice and not session.stopped:
                await run(text)

        async def start(text: str, *, speech: bool = False, card_order: tuple[str, ...] = ()) -> None:
            nonlocal worker
            if worker and not worker.done():
                await emit("error", {"code": "busy", "message": "A task is already running"})
            elif session.stopped or not text.strip():
                await emit("error", {"code": "inactive", "message": "Empty command or stopped session"})
            else:
                worker = asyncio.create_task(run_speech(text) if speech and refresh_voice else run(text, card_order))

        async def cancel() -> None:
            if worker:
                session.interrupt_mutation()
                worker.cancel()
                await asyncio.gather(worker, return_exceptions=True)

        async def interrupt() -> None:
            if worker and not worker.done():
                await cancel()
                for task in session.tasks.values():
                    if task.status in ("running", "waiting_confirm"):
                        task.status = "stopped"
                await report({"task": {"status": "stopped", "summary": "Interrupted"}})

        async def voice_error(message: str) -> None:
            await emit("error", {"code": "voice_error", "message": message})

        async def end_voice() -> None:
            nonlocal voice
            if voice:
                active, voice = voice, None
                await active.stop()
            session.latest_frame_jpeg = None
            session.latest_frame_seq = 0

        try:
            async for message in websocket:
                if isinstance(message, bytes):
                    if session and voice and not session.stopped:
                        try:
                            frame = decode_media_frame(message)
                        except ValueError:
                            await emit("error", {"code": "bad_frame", "message": "Bad media packet"})
                            continue
                        if frame.kind == MediaKind.AUDIO_IN:
                            voice.feed(frame.seq, frame.payload)
                        elif frame.kind == MediaKind.SCREEN_FRAME and voice_ready is not None:
                            if not voice_ready.done() and frame.seq == voice_frame:
                                result = session.ingest_binary_frame(message)
                                voice_ready.set_result(result["kind"] == "screen_frame")
                        elif frame.kind == MediaKind.SCREEN_FRAME and accept_screen:
                            session.ingest_binary_frame(message)
                    continue
                try:
                    env = Envelope.from_json(message)
                except ValueError:
                    await emit("error", {"code": "bad_envelope", "message": "Invalid envelope"})
                    continue
                if env.type == "session.create" and session is None:
                    try:
                        session, reply = self._create(env.data, websocket)
                    except (PermissionError, ValueError) as exc:
                        await emit("error", {"code": "unauthorized", "message": str(exc)})
                        return
                    self.sessions[session.session_id] = session
                    task_events = "task.started" in reply["capabilities"]
                    refresh_voice = "voice.observe" in reply["capabilities"]
                    await emit("session.created", reply)
                    continue
                if (session is None or env.session not in (None, session.session_id)
                        or (task_events and env.session is None)):
                    await emit("error", {"code": "no_session", "message": "Session mismatch"})
                    continue
                if session.interrupted_cmd_id and env.type in ("ax.elements", "ax.result", "undo.request"):
                    code = "inactive" if env.type == "undo.request" else "unexpected_observation"
                    await emit("error", {"code": code, "message": "Interrupted session. Check the app and reconnect."})
                    continue
                if env.type == "confirm.reply":
                    if (env.session != session.session_id or not session.review
                            or not session.review.resolve(env)):
                        await emit("error", {"code": "unexpected_review", "message": "No matching review"})
                elif env.type == "action.result":
                    if env.data.get("partial_change") is True and (
                        not task_events or env.data.get("cmd_id") != last_observed_command
                    ):
                        # Force failure with no undo entry. Legacy observations
                        # carry no proof they belong to this command.
                        env.data.update(partial_change=False, retryable=False, verified=False,
                                        ok=False, message="No correlated window observation")
                    if task_events and env.data.get("ok") is True and (
                        env.data.get("cmd_id") != last_observed_command or not session.active_app
                    ):
                        # A success acknowledgement cannot substitute for the
                        # post-action AX snapshot, including on single-step tasks.
                        env.data["verified"] = False
                    if session.interrupted_cmd_id or not session.desktop or not session.desktop.receive(env):
                        await emit("error", {"code": "unexpected_result", "message": "No matching action"})
                elif env.type in ("ax.elements", "ax.result"):
                    # Typed requests and speech share a socket. A second request
                    # must not retarget a running task before it gets a busy reply.
                    accept_screen = False
                    busy = worker is not None and not worker.done()
                    cmd_id = env.data.get("cmd_id")
                    observed = env.data.get("active_app")
                    speech = env.type == "ax.result"
                    if speech:
                        if (voice_ready is None or voice_ready.done() or voice_frame is not None
                                or env.data.get("request_id") != voice_query or cmd_id is not None):
                            await emit("error", {"code": "unexpected_observation",
                                                 "message": "No matching voice request"})
                            continue
                        seq = env.data.get("frame_seq")
                        if (not isinstance(observed, str) or not observed.strip() or observed == "*"
                                or not self._valid_voice_controls(env.data.get("elements"))
                                or (session.target_app and observed != session.target_app)
                                or (session.mode == ExecutionMode.BACKGROUND and observed != session.active_app)
                                or (seq is not None and (type(seq) is not int or not 0 <= seq <= 0xFFFFFFFF))):
                            voice_ready.set_result(False)
                            continue
                        voice_frame = seq
                    elif task_events and (busy or cmd_id is not None):
                        pending = session.desktop.pending if session.desktop else None
                        if (not busy or not pending or pending[1].done() or env.session != session.session_id
                                or cmd_id != pending[0] or cmd_id == last_observed_command):
                            await emit("error", {"code": "unexpected_observation",
                                                 "message": "No matching desktop action"})
                            continue
                        last_observed_command = cmd_id
                    if busy and session.mode == ExecutionMode.BACKGROUND and observed != session.active_app:
                        # An app switch cannot be an intended result in Background.
                        # Clear the old snapshot before accepting any more speech.
                        session.active_app = None
                        session.update_elements([])
                        await interrupt()
                        continue
                    session.active_app = observed if task_events else observed or session.target_app
                    session.update_elements([
                        AXElement(
                            ref=int(e["ref"]), role=str(e.get("role", "")), label=str(e.get("label", "")),
                            frame=tuple(e.get("frame", [0, 0, 0, 0])), enabled=bool(e.get("enabled", True)),
                            focused=bool(e.get("focused")), secure=bool(e.get("secure")),
                            value_preview=None if e.get("secure") else e.get("value"),
                        ) for e in env.data.get("elements", [])
                    ])
                    if speech:
                        # Never attach a late JPEG to an AX-only utterance.
                        if voice_frame is None:
                            voice_ready.set_result(True)
                    else:
                        accept_screen = True
                elif env.type == "memory.set":
                    session.memory_text = str(env.data.get("text", ""))[:2000]
                elif env.type == "input.text.append":
                    # Bind only producer-supplied identities on the authenticated
                    # request to the current original JPEG. Never cache the image.
                    order = env.data.get("card_order")
                    frame = session.latest_frame_jpeg
                    if not (task_events and self.owner_token and frame
                            and session.frame_observation == session.observation_id
                            and isinstance(order, list) and 2 <= len(order) <= 4
                            and all(isinstance(app, str) and app in APP_NAMES for app in order)
                            and len(set(order)) == len(order)
                            and env.data.get("card_sha256") == hashlib.sha256(frame).hexdigest()):
                        order = ()
                    await start(str(env.data.get("text", "")), card_order=tuple(order))
                elif env.type == "live.start":
                    if not self.owner_token or session.stopped or voice:
                        await emit("error", {"code": "inactive", "message": "Requires an idle authenticated session"})
                        continue
                    voice = VoiceInput(session.live, on_command=lambda text: start(text, speech=True),
                                       on_interrupt=interrupt, on_error=voice_error)
                    session.live.config.live_provider = voice.provider
                    state = session.live.start()
                    if not voice.start(str(env.data.get("language_hint", "auto"))):
                        await end_voice()
                        session.live.stop("unavailable")
                        await emit("error", {"code": "voice_unavailable",
                                             "message": "Configure a local Whisper model and whisper-cli to enable voice."})
                        continue
                    await emit("live.state", state.data)
                elif env.type == "live.stop":
                    await interrupt()
                    await end_voice()
                    await emit("live.state", session.live.stop("client_stop").data)
                elif env.type == "undo.request":
                    if worker and not worker.done():
                        await emit("undo.result", {"ok": False, "status": "busy"})
                    else:
                        worker = asyncio.create_task(run(None))
                elif env.type == "task.dismiss":
                    session.stop_all()
                    await cancel()
                    await end_voice()
                    await report({"task": {"status": "stopped", "summary": "Stopped"}})
        except ConnectionClosed:
            pass
        finally:
            if session:
                session.stop_all()
                await cancel()
                await end_voice()
                self.sessions.pop(session.session_id, None)
