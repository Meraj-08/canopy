"""Canopy Brain Session & Local WebSocket Server.

Orchestrates the full agent loop:
  Instant 0ms Multilingual Path -> Self-Healing Routine Engine -> Streaming Multi-Model Router
  -> CommandStreamGuard -> 2-Tier SafetyGate -> PrivacyShield -> HMAC Single-Use PermitIssuer
  -> Post-Action Evidence Verification -> Undo Stack -> 7-Clock Telemetry.
"""

from __future__ import annotations

import asyncio
import hmac
import time
import uuid
from dataclasses import dataclass, field
from typing import Any

import websockets

from .audio.stream import VoiceInput
from .dispatch import DesktopDispatch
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
from .recovery import run_live_plan, challenge_visible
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
        self.safety = SafetyGate(
            confirmations_enabled=confirmations,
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
        self.observation_id += 1
        self.elements = {el.ref: el for el in elements}

    def ingest_binary_frame(self, raw: bytes) -> dict[str, Any]:
        frame = decode_media_frame(raw)
        if frame.kind == MediaKind.SCREEN_FRAME:
            if not self.live.accept_frame(frame.seq, changed=frame.payload != self.latest_frame_jpeg):
                return {"kind": "frame_dropped"}
            self.frame_observation = self.observation_id
            self.latest_frame_seq = frame.seq
            self.latest_frame_jpeg = frame.payload
            return {"kind": "screen_frame", "seq": frame.seq, "bytes": len(frame.payload)}
        return {"kind": frame.kind.name.lower(), "seq": frame.seq, "bytes": len(frame.payload)}

    async def process_command(self, cmd: Command, *, provider_name: str = "direct") -> dict[str, Any]:
        """Run a single Command through StreamGuard -> SafetyGate -> PermitIssuer -> Telemetry."""
        if self.stopped:
            return {"ok": False, "status": "stopped", "reason": "session_stopped"}

        if not cmd.is_read_only and challenge_visible(self.elements):
            return {"ok": False, "status": "handoff", "reason": "Complete human verification first"}
        t_start = time.perf_counter()
        allowed_stream, stream_reason = self.stream_guard.check(cmd)
        if not allowed_stream:
            return {"ok": False, "status": "suppressed", "reason": stream_reason}

        if cmd.kind == CommandKind.UNDO:
            # A guessed inverse (e.g. centering a window) is not a reversible snapshot.
            return {"ok": False, "status": "undo_empty", "reason": "No verified inverse available"}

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

        if assessment.decision == SafetyDecision.CONFIRM:
            return {"ok": False, "status": "confirm_required", "reason": assessment.reason}

        cmd_id = self.next_cmd_id()
        command = cmd.to_wire(cmd_id)
        if self.mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE):
            return {"ok": True, "status": "preview", "command": command}
        if cmd.kind in (CommandKind.SAY, CommandKind.DONE, CommandKind.NOTE, CommandKind.ANSWER):
            return {"ok": True, "status": "message", "command": command}
        if not self.desktop:
            return {"ok": False, "status": "unavailable", "reason": "No authenticated desktop"}
        target = self.target_app or self.active_app
        if not target or target == "*":
            return {"ok": False, "status": "blocked", "reason": "No application target"}
        if cmd.element_ref is not None and cmd.element_ref not in self.elements:
            return {"ok": False, "status": "blocked", "reason": "Unknown accessibility target"}
        if self.stopped:
            return {"ok": False, "status": "stopped"}
        permit = self.permits.issue(session_id=self.session_id, cmd_id=cmd_id,
                                    target_app=target, frame_seq=self.latest_frame_seq)
        start = time.perf_counter()
        command["action_proof"] = self.permits.action_proof(command, permit)
        result = await self.desktop.execute(command, permit.to_dict())
        elapsed = (time.perf_counter() - start) * 1000
        self.telemetry.record(ClockSample(
            cmd_id=cmd_id, command=cmd.kind.value, mode=self.mode.value, provider=provider_name,
            ok=result["ok"], dispatch_ms=(start - t_start) * 1000, feedback_ms=elapsed,
        ))
        if result["ok"] and cmd.kind == CommandKind.OPEN:
            self.last_app = str(cmd.args.get("target", ""))
        return {**result, "cmd_id": cmd_id, "dispatched": True}

    async def _execute_plan(self, task: TaskRecord, commands: list[Command], provider: str,
                            summary: str = "") -> list[dict[str, Any]]:
        results = []
        if not commands or len(commands) > 24:
            task.status = "blocked"
            task.summary = "Plan is empty or exceeds the 24 action limit"
            return results
        for index, cmd in enumerate(commands):
            revision = self.observation_id
            before = self.active_app
            result = await self.process_command(cmd, provider_name=provider)
            results.append(result)
            task.commands_dispatched += int(result.get("dispatched", False))
            task.commands_verified += int(result["status"] == "verified")
            if not result["ok"]:
                task.commands_blocked += 1
                task.status = result["status"]
                task.summary = result.get("reason") or task.status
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
        if task.commands_verified:
            task.status = "completed"
            task.summary = summary or f"Verified {task.commands_verified} desktop action(s)"
        elif self.mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE):
            task.status = "preview"
            task.summary = f"Preview only: {len(results)} command(s)"
        else:
            task.status = "response"
            task.summary = "No desktop action executed"
        return results

    async def run_task(self, text: str, *, routine_param: str = "") -> dict[str, Any]:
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
            results = await self._execute_plan(task, instant.commands, "instant:local", instant.spoken_reply)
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
            return await run_live_plan(self, task, scrubbed_text, redactions)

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

        async def emit(kind: str, data: dict[str, Any]) -> None:
            sid = session.session_id if session else None
            await websocket.send(Envelope(kind, data, session=sid).to_json())

        async def run(text: str) -> None:
            try:
                outcome = await session.run_task(text)
            except Exception:
                # Avoid leaking provider error bodies, credentials or raw desktop text.
                await emit("error", {"code": "task_failed", "message": "Planning or dispatch failed"})
                return
            await emit("task.updated", outcome)
            await emit("budget.update", session.budget.report())

        async def start(text: str) -> None:
            nonlocal worker
            if worker and not worker.done():
                await emit("error", {"code": "busy", "message": "A task is already running"})
            elif session.stopped or not text.strip():
                await emit("error", {"code": "inactive", "message": "Empty command or stopped session"})
            else:
                worker = asyncio.create_task(run(text))

        async def cancel() -> None:
            if worker:
                worker.cancel()
                await asyncio.gather(worker, return_exceptions=True)

        async def interrupt() -> None:
            if worker and not worker.done():
                await cancel()
                for task in session.tasks.values():
                    if task.status == "running":
                        task.status = "stopped"
                await emit("task.updated", {"task": {"status": "stopped", "summary": "Interrupted"}})

        async def voice_error(message: str) -> None:
            await emit("error", {"code": "voice_error", "message": message})

        async def end_voice() -> None:
            nonlocal voice
            if voice:
                await voice.stop()
                voice = None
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
                        elif frame.kind == MediaKind.SCREEN_FRAME:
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
                    await emit("session.created", reply)
                    continue
                if session is None or env.session not in (None, session.session_id):
                    await emit("error", {"code": "no_session", "message": "Session mismatch"})
                    continue
                if env.type == "action.result":
                    if not session.desktop or not session.desktop.receive(env):
                        await emit("error", {"code": "unexpected_result", "message": "No matching action"})
                elif env.type == "ax.elements":
                    session.active_app = env.data.get("active_app") or session.target_app
                    session.update_elements([
                        AXElement(
                            ref=int(e["ref"]), role=str(e.get("role", "")), label=str(e.get("label", "")),
                            frame=tuple(e.get("frame", [0, 0, 0, 0])), enabled=bool(e.get("enabled", True)),
                            focused=bool(e.get("focused")), secure=bool(e.get("secure")),
                            value_preview=None if e.get("secure") else e.get("value"),
                        ) for e in env.data.get("elements", [])
                    ])
                elif env.type == "memory.set":
                    session.memory_text = str(env.data.get("text", ""))[:2000]
                elif env.type == "input.text.append":
                    await start(str(env.data.get("text", "")))
                elif env.type == "live.start":
                    if not self.owner_token or session.stopped or voice:
                        await emit("error", {"code": "inactive", "message": "Requires an idle authenticated session"})
                        continue
                    voice = VoiceInput(session.live, on_command=start, on_interrupt=interrupt, on_error=voice_error)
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
                    await end_voice()
                    await interrupt()
                    await emit("live.state", session.live.stop("client_stop").data)
                elif env.type == "undo.request":
                    await emit("undo.result", {"ok": False, "status": "undo_empty"})
                elif env.type == "task.dismiss":
                    await end_voice()
                    session.stop_all()
                    await cancel()
                    await emit("task.updated", {"task": {"status": "stopped", "summary": "Stopped"}})
        except websockets.exceptions.ConnectionClosed:
            pass
        finally:
            if session:
                await end_voice()
                session.stop_all()
                self.sessions.pop(session.session_id, None)
            await cancel()
