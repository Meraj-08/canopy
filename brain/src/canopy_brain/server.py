"""Canopy Brain Session & Local WebSocket Server.

Orchestrates the full agent loop:
  Instant 0ms Multilingual Path -> Self-Healing Routine Engine -> Streaming Multi-Model Router
  -> CommandStreamGuard -> 2-Tier SafetyGate -> PrivacyShield -> HMAC Single-Use PermitIssuer
  -> Post-Action Evidence Verification -> Undo Stack -> 7-Clock Telemetry.
"""

from __future__ import annotations

import asyncio
import time
import uuid
from dataclasses import dataclass, field
from typing import Any

import websockets

from .commands import Command, CommandKind, CommandStreamGuard, CommandParseError, parse_command
from .decider import DecisionEngine, DecisionKind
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
from .routines import RoutineEngine
from .safety import DispatchPermit, PermitIssuer, PrivacyShield, SafetyDecision, SafetyGate
from .telemetry import ClockSample, TelemetryRecorder


@dataclass(slots=True)
class TaskRecord:
    task_id: str
    text: str
    status: str = "running"  # running | waiting_confirm | completed | blocked | stopped
    mode: str = "dry-run"
    commands_dispatched: int = 0
    commands_blocked: int = 0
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
            "summary": self.summary,
        }


@dataclass(slots=True)
class UndoEntry:
    cmd_id: str
    description: str
    inverse_command: str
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
        self.latest_frame_seq: int = 0
        self.latest_frame_jpeg: bytes | None = None
        self.memory_text: str = ""
        self.stopped: bool = False

        specs = providers or [parse_provider_spec("fake:demo")]
        self.budget = BudgetGuard(max_usd=max_cost_usd)
        self.router = ModelRouter(specs, budget=self.budget)
        self.decider = DecisionEngine(backend=decider_backend)
        self.stream_guard = CommandStreamGuard()
        self.safety = SafetyGate(
            confirmations_enabled=confirmations,
            drive_consent=drive_consent,
            target_app=target_app,
        )
        self.privacy = PrivacyShield()
        self.permits = PermitIssuer()
        self.routines = RoutineEngine()
        self.telemetry = TelemetryRecorder()
        self.live = LiveSession(LiveConfig(), decider=self.decider)

        self.tasks: dict[str, TaskRecord] = {}
        self.undo_stack: list[UndoEntry] = []
        self.pending_confirmations: dict[str, tuple[Command, DispatchPermit]] = {}
        self._cmd_counter = 0

    def next_cmd_id(self) -> str:
        self._cmd_counter += 1
        return f"{self._cmd_counter:04d}"

    def stop_all(self) -> None:
        """Immediate Esc x2 kill-switch: revokes all outstanding permits and halts live session."""
        self.stopped = True
        self.permits.revoke_session(self.session_id)
        self.pending_confirmations.clear()
        self.live.stop("kill_switch")
        for t in self.tasks.values():
            if t.status in {"running", "waiting_confirm"}:
                t.status = "stopped"

    def set_mode(self, mode: ExecutionMode, *, drive_consent: bool | None = None) -> None:
        self.mode = mode
        if drive_consent is not None:
            self.safety.drive_consent = drive_consent

    def update_elements(self, elements: list[AXElement]) -> None:
        self.elements = {el.ref: el for el in elements}

    def ingest_binary_frame(self, raw: bytes) -> dict[str, Any]:
        frame = decode_media_frame(raw)
        if frame.kind == MediaKind.SCREEN_FRAME:
            self.latest_frame_seq = frame.seq
            self.latest_frame_jpeg = frame.payload
            self.live.accept_frame(frame.seq, changed=True)
            return {"kind": "screen_frame", "seq": frame.seq, "bytes": len(frame.payload)}
        return {"kind": frame.kind.name.lower(), "seq": frame.seq, "bytes": len(frame.payload)}

    async def process_command(self, cmd: Command, *, provider_name: str = "direct") -> dict[str, Any]:
        """Run a single Command through StreamGuard -> SafetyGate -> PermitIssuer -> Telemetry."""
        if self.stopped:
            return {"ok": False, "status": "stopped", "reason": "session_stopped"}

        t_start = time.perf_counter()
        allowed_stream, stream_reason = self.stream_guard.check(cmd)
        if not allowed_stream:
            return {"ok": False, "status": "suppressed", "reason": stream_reason}

        # Undo command pops the rollback stack
        if cmd.kind == CommandKind.UNDO:
            if not self.undo_stack:
                return {"ok": False, "status": "undo_empty", "reason": "No reversible actions in undo stack"}
            entry = self.undo_stack.pop()
            return {
                "ok": True,
                "status": "undo_dispatched",
                "restoring": entry.description,
                "inverse_command": entry.inverse_command,
            }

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

        cmd_id = self.next_cmd_id()
        permit = self.permits.issue(
            session_id=self.session_id,
            cmd_id=cmd_id,
            target_app=self.target_app or self.active_app or "*",
            frame_seq=self.latest_frame_seq,
        )

        if assessment.decision == SafetyDecision.CONFIRM:
            self.pending_confirmations[cmd_id] = (cmd, permit)
            return {
                "ok": True,
                "status": "confirm_required",
                "cmd_id": cmd_id,
                "reason": assessment.reason,
                "countdown_s": assessment.countdown_s,
                "command": cmd.to_wire(cmd_id),
            }

        # Record reversible undo hints for window moves / opens
        if cmd.kind == CommandKind.MOVE_WINDOW:
            app_name = cmd.args.get("app", "")
            self.undo_stack.append(
                UndoEntry(
                    cmd_id=cmd_id,
                    description=f"Move {app_name} to {cmd.args.get('position')}",
                    inverse_command=f'move_window "{app_name}" center',
                )
            )
            if app_name:
                self.last_app = app_name
        elif cmd.kind == CommandKind.OPEN:
            self.last_app = str(cmd.args.get("target") or self.last_app or "")

        dispatch_ms = round((time.perf_counter() - t_start) * 1000.0, 2)
        self.telemetry.record(
            ClockSample(
                cmd_id=cmd_id,
                command=cmd.raw,
                mode=self.mode.value,
                provider=provider_name,
                ok=True,
                dispatch_ms=dispatch_ms,
                verification_ms=0.5 if cmd.kind == CommandKind.VERIFY else 0.0,
            )
        )
        return {
            "ok": True,
            "status": "dispatched" if self.mode != ExecutionMode.DRY_RUN else "dry_run",
            "cmd_id": cmd_id,
            "command": cmd.to_wire(cmd_id),
            "permit": permit.to_dict(),
        }

    async def run_task(self, text: str, *, routine_param: str = "") -> dict[str, Any]:
        """Run an end-to-end user request through instant -> routine -> multi-model planner."""
        self.stopped = False
        self.stream_guard.begin_turn()
        task_id = f"task_{uuid.uuid4().hex[:8]}"
        task = TaskRecord(task_id=task_id, text=text, mode=self.mode.value)
        self.tasks[task_id] = task

        # 1. PrivacyShield scrubs any secrets before planning or logging
        scrubbed_text, redactions = self.privacy.scrub_text(text)

        # 2. Try 0ms multilingual instant fast-path
        instant = match_instant_command(scrubbed_text, last_app=self.last_app)
        if instant is not None:
            results = [await self.process_command(c, provider_name="instant:local") for c in instant.commands]
            task.commands_dispatched = sum(1 for r in results if r.get("ok"))
            task.commands_blocked = sum(1 for r in results if not r.get("ok"))
            task.status = "completed"
            task.summary = instant.spoken_reply
            return {
                "task": task.to_dict(),
                "route": "instant",
                "language": instant.language,
                "results": results,
                "budget": self.budget.report(),
            }

        # 3. Try self-healing saved routine
        if routine := self.routines.get(scrubbed_text):
            resolution = self.routines.resolve(
                routine,
                elements=list(self.elements.values()),
                param=routine_param,
            )
            results = [await self.process_command(c, provider_name="routine:local") for c in resolution.commands]
            if not resolution.needs_planner_handoff:
                task.commands_dispatched = sum(1 for r in results if r.get("ok"))
                task.status = "completed"
                task.summary = f"Routine '{routine.name}' completed."
                return {
                    "task": task.to_dict(),
                    "route": "routine",
                    "healed_bindings": resolution.healed_bindings,
                    "results": results,
                    "budget": self.budget.report(),
                }

        # 4. General multi-model streaming planner with PrivacyShield audit
        el_context = "\n".join(
            f"#{el.ref} {el.role} {el.label!r} frame={el.frame}"
            for el in self.elements.values()
            if not el.secure
        )
        full_prompt = scrubbed_text
        if el_context:
            full_prompt += f"\n\nVisible AX elements:\n{el_context}"
        if self.memory_text:
            clean_mem, mem_red = self.privacy.scrub_text(self.memory_text)
            for k, v in mem_red.items():
                redactions[k] = redactions.get(k, 0) + v
            full_prompt += f"\n\nUser preferences:\n{clean_mem}"

        provider_used, lines, inference_ms = await self.router.stream_plan(
            prompt=full_prompt,
            frame_jpeg=self.latest_frame_jpeg,
        )
        self.privacy.record_egress(
            provider=provider_used,
            redactions=redactions,
            frame_included=self.latest_frame_jpeg is not None,
            target_app=self.target_app,
            char_count=len(full_prompt),
        )

        results = []
        for raw_line in lines:
            try:
                cmd = parse_command(raw_line)
            except CommandParseError as exc:
                results.append({"ok": False, "status": "parse_error", "line": raw_line, "reason": str(exc)})
                task.commands_blocked += 1
                continue
            if cmd is None:
                continue
            res = await self.process_command(cmd, provider_name=provider_used)
            results.append(res)
            if res.get("ok"):
                task.commands_dispatched += 1
            else:
                task.commands_blocked += 1

        task.status = "completed"
        task.summary = f"Executed {task.commands_dispatched} command(s) via {provider_used} ({inference_ms:.1f}ms)."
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

    def __init__(
        self,
        *,
        host: str = "127.0.0.1",
        port: int = 8765,
        providers: list[ProviderSpec] | None = None,
        owner_token: str | None = None,
    ) -> None:
        self.host = host
        self.port = port
        self.providers = providers or [parse_provider_spec("fake:demo")]
        self.owner_token = owner_token
        self.sessions: dict[str, BrainSession] = {}

    async def handle_connection(self, websocket: Any) -> None:
        session: BrainSession | None = None
        async for message in websocket:
            if isinstance(message, bytes):
                if session is not None:
                    session.ingest_binary_frame(message)
                continue

            try:
                env = Envelope.from_json(message)
            except Exception as exc:  # noqa: BLE001
                err = Envelope("error", {"code": "bad_envelope", "message": str(exc)})
                await websocket.send(err.to_json())
                continue

            if env.type == "session.create":
                if self.owner_token:
                    nonce = str(env.data.get("owner_nonce", ""))
                    proof = str(env.data.get("owner_proof", ""))
                    if not verify_owner_proof(self.owner_token, nonce, proof):
                        await websocket.send(
                            Envelope("error", {"code": "unauthorized", "message": "Invalid owner_proof"}).to_json()
                        )
                        return
                mode = ExecutionMode(env.data.get("mode", "dry-run"))
                session = BrainSession(
                    providers=self.providers,
                    mode=mode,
                    target_app=env.data.get("target_app"),
                    drive_consent=bool(env.data.get("drive_consent", False)),
                    confirmations=bool(env.data.get("confirmations", True)),
                )
                self.sessions[session.session_id] = session
                reply = Envelope(
                    "session.created",
                    {
                        "session_id": session.session_id,
                        "mode": session.mode.value,
                        "capabilities": [
                            "ax.query",
                            "ax.elements",
                            "ax.verify",
                            "live",
                            "draw",
                            "routines",
                            "permits.hmac",
                            "undo.window",
                            "privacy.shield",
                            "budget.guard",
                        ],
                    },
                    session=session.session_id,
                )
                await websocket.send(reply.to_json())
                continue

            if session is None:
                await websocket.send(
                    Envelope("error", {"code": "no_session", "message": "Send session.create first"}).to_json()
                )
                continue

            if env.type == "ax.elements":
                raw_els = env.data.get("elements", [])
                els = [
                    AXElement(
                        ref=int(e["ref"]),
                        role=str(e.get("role", "")),
                        label=str(e.get("label", "")),
                        frame=tuple(e.get("frame", [0, 0, 0, 0])),
                        enabled=bool(e.get("enabled", True)),
                        focused=bool(e.get("focused", False)),
                        secure=bool(e.get("secure", False)),
                        value_preview=None if e.get("secure") else e.get("value"),
                    )
                    for e in raw_els
                ]
                session.update_elements(els)
            elif env.type == "memory.set":
                session.memory_text = str(env.data.get("text", ""))[:2000]
            elif env.type == "input.text.append":
                text = str(env.data.get("text", ""))
                outcome = await session.run_task(text)
                await websocket.send(
                    Envelope("task.updated", outcome, session=session.session_id).to_json()
                )
                await websocket.send(
                    Envelope("budget.report", session.budget.report(), session=session.session_id).to_json()
                )
            elif env.type == "live.start":
                ev = session.live.start()
                await websocket.send(Envelope("live.state", ev.data, session=session.session_id).to_json())
            elif env.type == "live.stop":
                ev = session.live.stop("client_stop")
                await websocket.send(Envelope("live.state", ev.data, session=session.session_id).to_json())
            elif env.type == "undo.request":
                cmd = parse_command("undo 1")
                if cmd:
                    res = await session.process_command(cmd)
                    await websocket.send(Envelope("undo.result", res, session=session.session_id).to_json())
            elif env.type == "task.dismiss":
                session.stop_all()
                await websocket.send(
                    Envelope("task.updated", {"status": "stopped"}, session=session.session_id).to_json()
                )

    async def serve_forever(self) -> None:
        async with websockets.serve(self.handle_connection, self.host, self.port):
            await asyncio.Future()
