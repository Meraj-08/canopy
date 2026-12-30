"""One microphone stream per WebSocket. Commands wait for the end of speech.

The one exception is an exact, reversible scroll, which may start in the pause
before the end of speech is certain. See `early_command`.

CANOPY_WHISPER_MODEL selects a local model. CANOPY_WHISPER_BIN defaults to
whisper-cli on PATH. CANOPY_STT=whisper-server is the explicit loopback
whisper.cpp HTTP backend and does not fall back to the CLI or the cloud.
Remote transcription requires CANOPY_STT=openai and a key.
The wire format is mono, signed little-endian PCM16 at 24 kHz.
"""
from __future__ import annotations

import asyncio
import math
import os
import shutil
from collections import deque
from collections.abc import Awaitable, Callable, Coroutine, Mapping
from pathlib import Path
from typing import Any, Protocol

from ..egress.policy import EgressPolicy
from ..guardrails import VoiceEvidence
from ..instant import match_instant_command
from ..live import LiveSession, LiveState
from ..multilingual import is_urgent_stop, written_reply
from ..preliminary import (
    PreliminaryAction,
    PreliminaryAssessment,
    PreliminaryStatus,
    PreliminaryTracker,
    is_partial_stop,
)
from ..protocol import AXElement, ExecutionMode
from ..providers import BudgetGuard
from ..telemetry import now_monotonic_ns
from .reviewed_draft import reviewable_command
from .stt import (
    MAX_CLIP_SECONDS,
    LocalWhisperSTT,
    OpenAIWhisperSTT,
    STTResult,
    stabilize_partial_text,
)
from .utterance import VoiceContext, VoiceIntentKind, classify_utterance
from .whisper_server import WhisperCppServerSTT
from .vad import AdaptiveVAD, VADConfig

_RATE = 24_000
_WINDOW_BYTES = _RATE * 2 // 50  # 20 ms
_MAX_BYTES = int(MAX_CLIP_SECONDS * _RATE * 2)
_EARLY_PAUSE_FRAMES = 10  # 200 ms, against 500 ms for the end of speech.

# The only commands that may start before the end of speech. Each one moves the
# view, changes no content and has an exact opposite.
EARLY_OPPOSITES = {"scroll_down": "scroll up", "scroll_up": "scroll down"}


def early_command(text: str) -> str | None:
    """The intent of a whole, exact, reversible command. Nothing else may start early."""
    command = match_instant_command(text)
    return command.intent if command and command.intent in EARLY_OPPOSITES else None


class Transcriber(Protocol):
    async def transcribe(self, pcm16: bytes, *, sample_rate: int, language_hint: str) -> STTResult: ...


def configured_stt(
    *,
    local_only: bool = False,
    egress: EgressPolicy | None = None,
    budget: BudgetGuard | None = None,
) -> Transcriber | None:
    """Only the local process environment can enable remote transcription.

    When local_only mode is enabled, remote STT is always refused even if
    CANOPY_STT=openai and OPENAI_API_KEY are set.
    """
    enforce_local = local_only or (egress is not None and egress.local_only_mode)
    backend = os.getenv("CANOPY_STT", "local").strip().lower()
    if backend == "whisper-server":
        # Explicit opt-in. An invalid or missing URL stays unconfigured; it
        # must not fall through to whisper-cli or OpenAI.
        url = os.getenv("CANOPY_WHISPER_SERVER_URL", "").strip()
        if not url:
            return None
        try:
            return WhisperCppServerSTT(url)
        except ValueError:
            return None
    if backend == "openai" and os.getenv("OPENAI_API_KEY") and not enforce_local:
        policy = egress if egress is not None else EgressPolicy()
        policy.validate_url("https://api.openai.com/v1/audio/transcriptions", vendor="openai")
        return OpenAIWhisperSTT(egress=policy, budget=budget)
    if (backend == "local" or enforce_local) and (model := os.getenv("CANOPY_WHISPER_MODEL")):
        executable = shutil.which(os.getenv("CANOPY_WHISPER_BIN", "whisper-cli"))
        if executable and Path(model).is_file():
            return LocalWhisperSTT(Path(executable), Path(model))
    return None


class VoiceInput:
    """Feed packets synchronously. VAD, interruption and STT share the event loop.

    Callbacks should only signal cancellation or schedule work. Replacing an
    utterance aborts stale transcription, never the WebSocket receive loop.
    """

    INITIAL_AUDIO_TIMEOUT = 15.0
    AUDIO_GAP_TIMEOUT = 1.5

    def __init__(
        self,
        live: LiveSession,
        *,
        on_command: Callable[[str], Awaitable[None]],
        on_interrupt: Callable[[], Awaitable[None]],
        on_error: Callable[[str], Coroutine[Any, Any, None]],
        on_voice_control: Callable[[str, str], Awaitable[None]] | None = None,
        on_stop: Callable[[str], Awaitable[None]] | None = None,
        on_dictation: Callable[[str, VoiceContext], Awaitable[None]] | None = None,
        on_partial: Callable[[str], Awaitable[None]] | None = None,
        on_partial_clear: Callable[[], Awaitable[None]] | None = None,
        on_settled: Callable[[str, VoiceContext, tuple[int, int] | None], Awaitable[bool]] | None = None,
        on_early: Callable[[str], Awaitable[bool]] | None = None,
        on_early_retract: Callable[[str], Awaitable[None]] | None = None,
        on_preliminary: Callable[[PreliminaryAction], Awaitable[bool]] | None = None,
        on_preliminary_cancel: Callable[[str, str | None], Awaitable[None]] | None = None,
        on_preliminary_settled: Callable[[], Awaitable[bool]] | None = None,
        on_speech_start: Callable[[int], None] | None = None,
        preliminary_context: Callable[[], tuple[ExecutionMode, str | None, Mapping[int, AXElement] | None]] | None = None,
        lesson_active: Callable[[], bool] | None = None,
        on_draft_offer: Callable[[str], Awaitable[bool]] | None = None,
        stt: Transcriber | None = None,
        local_only: bool = False,
        egress: EgressPolicy | None = None,
        budget: BudgetGuard | None = None,
        partial_min_ms: float = 400.0,
        partial_interval_ms: float = 600.0,
    ) -> None:
        self.live = live
        self.on_command = on_command
        self.on_interrupt = on_interrupt
        self.on_error = on_error
        self.on_voice_control = on_voice_control
        self.on_stop = on_stop
        self.on_dictation = on_dictation
        self.on_partial = on_partial
        self.on_partial_clear = on_partial_clear
        self.on_settled = on_settled
        self._has_partial = False
        # `on_early` starts a command in the pause before speech is known to have
        # ended. Whoever accepts one must also be able to take it back.
        self.on_early = on_early if on_early_retract is not None else None
        self.on_early_retract = on_early_retract
        self.on_preliminary = on_preliminary if (on_early_retract is not None or on_preliminary_cancel is not None) else None
        self.on_preliminary_cancel = on_preliminary_cancel
        # Accepting an early action only starts it. This waits for it and says whether it worked.
        self.on_preliminary_settled = on_preliminary_settled
        self.on_speech_start = on_speech_start
        self.preliminary_context = preliminary_context
        self._pause_frames = 0
        self._early_task: asyncio.Task[STTResult | None] | None = None
        self._early_sending = False
        self._early_intent: str | None = None
        self._preliminary_tracker = PreliminaryTracker(stabilize_count=2)
        self._preliminary_action: PreliminaryAction | None = None
        self._speech_start_ns: int | None = None
        self.lesson_active = lesson_active
        self.on_draft_offer = on_draft_offer
        self.stt = (
            stt
            if stt is not None
            else configured_stt(local_only=local_only, egress=egress, budget=budget)
        )
        self._vad = AdaptiveVAD(VADConfig(hangover_frames=25))
        self._partial = bytearray()
        self._partial_seq: int | None = None
        self._attack_seq: int | None = None
        self._preroll: deque[bytes] = deque(maxlen=8)
        self._utterance = bytearray()
        self._discard = False
        self._quiet_frames = 0
        self._last_seq: int | None = None
        # Original microphone packet numbers, excluding the trailing silence
        # and any later packets received while recognition was running.
        self.speech_packets: tuple[int, int] | None = None
        self._enabled = False
        self._language = "auto"
        self._dictating = False
        self._voiced_energy = 0.0
        self._voiced_frames = 0
        self._noise_floor = 0.0
        self._epoch = 0
        self._jobs: set[asyncio.Task[None]] = set()
        self._recognition: asyncio.Task[None] | None = None
        self._lost_recognition = False
        self._partial_task: asyncio.Task[None] | None = None
        self._interrupt: asyncio.Task[None] | None = None
        self._audio_deadline: asyncio.TimerHandle | None = None
        self._partial_min_bytes = max(_WINDOW_BYTES, int((partial_min_ms / 1000.0) * _RATE * 2))
        self._partial_step_bytes = max(_WINDOW_BYTES, int((partial_interval_ms / 1000.0) * _RATE * 2))
        self._last_partial_bytes = 0
        self._last_partial_text = ""

    @property
    def provider(self) -> str:
        if isinstance(self.stt, OpenAIWhisperSTT):
            return f"openai:{self.stt.model}"
        if isinstance(self.stt, LocalWhisperSTT):
            return "whisper.cpp"
        if isinstance(self.stt, WhisperCppServerSTT):
            return "whisper.cpp-server"
        return "injected" if self.stt is not None else "unconfigured"

    def start(self, language_hint: str = "auto", *, dictation: bool = False) -> bool:
        if self.stt is None or self.live.state in {LiveState.IDLE, LiveState.STOPPED}:
            return False
        if not self._enabled:
            self._language = language_hint if language_hint in ("auto", "hi", "en") else "auto"
            self._dictating = dictation
            self._enabled = True
            self._lost_recognition = False
            # The client starts hardware after receiving the listening acknowledgement.
            self._arm_audio_deadline(self.INITIAL_AUDIO_TIMEOUT)
        return True

    def _arm_audio_deadline(self, delay: float) -> None:
        if self._audio_deadline is not None:
            self._audio_deadline.cancel()
        self._audio_deadline = asyncio.get_running_loop().call_later(delay, self._audio_timed_out)

    def _audio_timed_out(self) -> None:
        if self._audio_deadline is not None:
            self._audio_deadline.cancel()
        self._audio_deadline = None
        if self._enabled:
            # Close admission now, before the shutdown callback can yield.
            self._enabled = False
            self._schedule(self._halt(
                "Microphone audio stopped. Check the input device and start listening again.",
                reason="microphone_stalled",
            ))

    async def _clear_partial(self) -> None:
        self._last_partial_text = ""
        if self._has_partial:
            self._has_partial = False
            if self.on_partial_clear is not None:
                await self.on_partial_clear()

    async def _halt(self, message: str, *, reason: str) -> None:
        self._enabled = False
        await self._clear_partial()
        if reason in {"voice_stop", "mic_off"} and self.on_voice_control:
            await self.on_voice_control(message, reason)
        elif self.on_stop:
            await self.on_stop(message)
        else:
            self.live.stop(reason)
            await self.stop()
            if reason != "voice_stop":
                await self.on_error(message)

    def _cancel_partial(self) -> None:
        if self._partial_task is not None and not self._partial_task.cancelling():
            self._partial_task.cancel()
        self._partial_task = None
        self._last_partial_bytes = 0
        self._last_partial_text = ""

    def _reset_buffers(self) -> None:
        self._partial.clear()
        self._partial_seq = self._attack_seq = None
        self.speech_packets = None
        self._preroll.clear()
        self._utterance.clear()
        self._discard = False
        self._quiet_frames = 0
        self._drop_early()
        self._cancel_partial()
        self._vad.reset()

    def _drop_early(self) -> None:
        if self._early_task is not None and not self._early_sending:
            self._early_task.cancel()
        self._early_task = None
        self._early_intent = None
        self._preliminary_action = None
        self._preliminary_tracker.reset()
        self._pause_frames = 0

    def supersede(self) -> None:
        """Retire pending recognition when the desktop task or its target changes."""
        if self._discard:
            return  # Keep the current silence boundary across consecutive supersessions.
        if self._utterance or self._partial:
            self._gap()
        else:
            self._epoch += 1
            self._supersede_recognition()
            self._reset_buffers()

    def _supersede_recognition(self) -> None:
        # A later utterance can still deliver Stop or Mic off, but it cannot
        # prove the cancelled utterance was safe to ignore during handoff.
        if self._recognition is not None and not self._recognition.done():
            self._lost_recognition = True
            if not self._recognition.cancelling():
                self._recognition.cancel()

    def _gap(self) -> None:
        self._epoch += 1
        self._supersede_recognition()
        self._reset_buffers()
        self._discard = True  # Drop fragments up to the next silence boundary.

    def cancel(self) -> set[asyncio.Task[None]]:
        """Invalidate callbacks and signal every job before joining any of them."""
        self._enabled = False
        self._epoch += 1
        if self._audio_deadline is not None:
            self._audio_deadline.cancel()
            self._audio_deadline = None
        self._reset_buffers()
        self._last_seq = None
        jobs = self._jobs.difference({asyncio.current_task()})
        for job in jobs:
            if not job.cancelling():
                job.cancel()
        self._recognition = self._partial_task = self._interrupt = None
        return jobs

    async def stop(self) -> None:
        await asyncio.gather(*self.cancel(), return_exceptions=True)

    def _schedule(self, work: Coroutine[Any, Any, None]) -> asyncio.Task[None]:
        job = asyncio.create_task(work)
        self._jobs.add(job)
        job.add_done_callback(self._jobs.discard)
        return job

    @property
    def is_discarding(self) -> bool:
        return self._discard

    async def drain_controls(self) -> bool:
        """Settle prior PCM on the ordered reader before retiring a controls route."""
        if not self._enabled or self._discard or self._utterance or self._attack_seq is not None:
            return False
        # A partial 20 ms window may contain the start of another command.
        if self._partial:
            self._window(bytes(self._partial).ljust(_WINDOW_BYTES, b"\0"), self._last_seq, self._last_seq)
            self._partial.clear()
            self._partial_seq = None
        if self._utterance or self._attack_seq is not None:
            return False
        if self._recognition is not None:
            result, = await asyncio.gather(self._recognition, return_exceptions=True)
            if isinstance(result, BaseException):
                return False
        return self._enabled and not self._discard and not self._lost_recognition

    def damaged(self, seq: int, pcm: bytes) -> bool:
        distance = 1 if self._last_seq is None else (seq - self._last_seq) & 0xFFFFFFFF
        return 1 < distance < 0x80000000 or not pcm or len(pcm) % 2 != 0 or len(pcm) > _RATE * 2

    def feed(self, seq: int, pcm_bytes: bytes) -> None:
        if not self._enabled or self.live.state in {LiveState.IDLE, LiveState.STOPPED}:
            return
        if self._audio_deadline is not None and asyncio.get_running_loop().time() >= self._audio_deadline.when():
            self._audio_timed_out()
            return
        if self._last_seq is not None:
            distance = (seq - self._last_seq) & 0xFFFFFFFF
            if not 0 < distance < 0x80000000:
                return  # replay or out-of-order frame
            if distance != 1:
                self._gap()
        self._last_seq = seq
        if not pcm_bytes or len(pcm_bytes) % 2 or len(pcm_bytes) > _RATE * 2:
            self._gap()
            return
        self._arm_audio_deadline(self.AUDIO_GAP_TIMEOUT)
        # A 20 ms window may span several microphone packets.
        first_seq = self._partial_seq if self._partial_seq is not None else seq
        self._partial.extend(pcm_bytes)
        end = len(self._partial) // _WINDOW_BYTES * _WINDOW_BYTES
        for pos in range(0, end, _WINDOW_BYTES):
            self._window(bytes(self._partial[pos:pos + _WINDOW_BYTES]), first_seq, seq)
            first_seq = seq
        del self._partial[:end]
        self._partial_seq = first_seq if self._partial else None

    def _window(self, frame: bytes, first_seq: int, last_seq: int) -> None:
        result = self._vad.process_frame(frame)
        if self._discard:
            self._quiet_frames = self._quiet_frames + 1 if result.rms < self._vad.config.min_rms else 0
            if result.speech_ended or self._quiet_frames >= self._vad.config.hangover_frames:
                self._discard = False
            return
        # The VAD confirms onset only after consecutive voiced frames. A
        # rejected attack must not backdate the next successful utterance.
        if not result.is_speech:
            if not result.is_voiced:
                self._attack_seq = None
            elif self._attack_seq is None:
                self._attack_seq = first_seq
        if result.speech_started:
            start = self._attack_seq if self._attack_seq is not None else first_seq
            self.speech_packets = (start, last_seq)
            self._attack_seq = None
            self._epoch += 1
            self._supersede_recognition()
            self._drop_early()
            self._speech_start_ns = now_monotonic_ns()
            self._preliminary_tracker.mark_speech_start(self._speech_start_ns)
            if self.on_speech_start is not None:
                self.on_speech_start(self._speech_start_ns)
            self.live.on_user_barge_in()
            if self._interrupt is None or self._interrupt.done():
                self._interrupt = self._schedule(self._interrupt_previous())
            self._utterance.extend(b"".join(self._preroll))
            self._preroll.clear()
            self._voiced_energy = 0.0
            self._voiced_frames = 0
            self._noise_floor = result.noise_floor
        if result.is_speech:
            if len(self._utterance) + len(frame) > _MAX_BYTES:
                self._discard = True
                self._utterance.clear()
                self._schedule(self.on_error("Voice request too long. Please repeat a shorter command."))
            else:
                self._utterance.extend(frame)
                if result.is_voiced:
                    if self.speech_packets:
                        self.speech_packets = (self.speech_packets[0], last_seq)
                    self._voiced_energy += result.rms ** 2
                    self._voiced_frames += 1
                    self._pause_frames = 0
                    # More words: an unsent guess is void. A sent one is settled at the end.
                    if self._early_task is not None:
                        if not self._early_sending and not self._early_task.done():
                            self._early_task.cancel()
                        self._early_task = None
                else:
                    self._pause_frames += 1
                    if (self._pause_frames == _EARLY_PAUSE_FRAMES and (self.on_early is not None or self.on_preliminary is not None)
                            and self._early_intent is None and self._preliminary_action is None
                            and not self._early_sending and not self._dictating):
                        self._early_task = self._schedule_early(bytes(self._utterance), self._epoch)
                self._maybe_schedule_partial()
        elif result.speech_ended:
            self._cancel_partial()
            clip = bytes(self._utterance)
            self._utterance.clear()
            rms = math.sqrt(self._voiced_energy / self._voiced_frames) if self._voiced_frames else 0.0
            early, self._early_task = self._early_task, None
            # Bind the immutable range before recognition can yield to another onset.
            self._recognition = self._schedule(self._recognize(
                clip, self._epoch, rms, self._noise_floor, early, packets=self.speech_packets))
        else:
            self._preroll.append(frame)

    def _speech_rms(self) -> float:
        return math.sqrt(self._voiced_energy / self._voiced_frames) if self._voiced_frames else 0.0

    def _preliminary_ctx(self) -> tuple[ExecutionMode, str | None, Mapping[int, AXElement] | None]:
        if self.preliminary_context is not None:
            return self.preliminary_context()
        return ExecutionMode.DRIVE, None, None

    async def handle_partial_text(
        self,
        text: str,
        *,
        is_final: bool = False,
        paused: bool = False,
        confidence: float | None = 0.99,
        speech_rms: float | None = None,
        noise_floor: float | None = None,
        emit_preview: bool = True,
    ) -> PreliminaryAssessment:
        """Evaluate an incremental partial transcript for safe preliminary action or cancellation."""
        mode, active_app, elements = self._preliminary_ctx()
        epoch = self._epoch
        if self._speech_start_ns is None and text.strip():
            self._speech_start_ns = now_monotonic_ns()
            self._preliminary_tracker.mark_speech_start(self._speech_start_ns)
            if self.on_speech_start is not None:
                self.on_speech_start(self._speech_start_ns)

        if is_partial_stop(text) if not is_final else is_urgent_stop(text, is_final=True):
            # Stop comes first and starts nothing, not even an undo of the early step.
            self._preliminary_tracker.cancel("urgent_stop")
            self._preliminary_action = None
            await self._clear_partial()
            await self._halt(written_reply(self._language, "Stopped.", "रोक दिया गया है।", "Rok diya gaya hai."),
                             reason="voice_stop")
            return PreliminaryAssessment(PreliminaryStatus.STOP, reason="urgent_stop")

        if not is_final and emit_preview:
            preview = " ".join(text.strip().split())
            if preview and self.on_partial is not None and self._current(epoch):
                self._has_partial = True
                await self.on_partial(preview)

        rms = self._speech_rms() if speech_rms is None else speech_rms
        floor = self._noise_floor if noise_floor is None else noise_floor
        if confidence is not None and VoiceEvidence(confidence, rms if rms > 0 else 0.05, floor).rejection_reason() is not None:
            return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason="insufficient_voice_evidence")

        assessment = self._preliminary_tracker.on_partial(
            text,
            paused=paused,
            mode=mode,
            active_app=active_app,
            elements=elements,
            dictating=self._dictating,
            lesson_active=bool(self.lesson_active and self.lesson_active()),
        )
        if assessment.status == PreliminaryStatus.CORRECTION:
            prior = self._preliminary_action
            self._preliminary_action = None
            if prior is not None and self.on_preliminary_cancel is not None:
                await self.on_preliminary_cancel(assessment.reason, prior.opposite_command)
            elif prior is not None and prior.opposite_command and self.on_early_retract is not None:
                await self.on_early_retract(prior.opposite_command)
            return assessment

        if assessment.status == PreliminaryStatus.READY and assessment.action is not None:
            if self.on_preliminary is not None and self._current(epoch):
                if self._interrupt:
                    await asyncio.shield(self._interrupt)
                if not self._current(epoch):
                    return PreliminaryAssessment(PreliminaryStatus.REFUSED, reason="superseded")
                self._early_sending = True
                try:
                    accepted = await self.on_preliminary(assessment.action)
                finally:
                    self._early_sending = False
                if accepted and self._current(epoch):
                    self._preliminary_action = assessment.action
                    self._preliminary_tracker.record_receipt(
                        assessment.action,
                        verified=True,
                        target_bundle=active_app,
                        first_action_ns=now_monotonic_ns(),
                    )
        return assessment

    def _schedule_early(self, clip: bytes, epoch: int) -> asyncio.Task[STTResult | None]:
        job = asyncio.create_task(self._recognize_early(clip, epoch))
        self._jobs.add(job)
        job.add_done_callback(self._jobs.discard)
        return job

    async def _recognize_early(self, clip: bytes, epoch: int) -> STTResult | None:
        """Transcribe in the pause. The end of speech reuses the result if no word follows."""
        assert self.stt is not None
        job = asyncio.current_task()
        try:
            result = await asyncio.wait_for(
                self.stt.transcribe(clip, sample_rate=_RATE, language_hint=self._language), timeout=32,
            )
            # Once speech has ended the ordinary path owns the words.
            if not self._current(epoch) or self._early_task is not job:
                return result
            if result.partial:
                if self.on_preliminary is not None:
                    await self.handle_partial_text(
                        result.text, is_final=False, paused=True,
                        confidence=result.confidence, speech_rms=self._speech_rms(), noise_floor=self._noise_floor,
                    )
                return result
            if self.on_preliminary is not None:
                mode, active_app, elements = self._preliminary_ctx()
                evidence_err = VoiceEvidence(result.confidence, self._speech_rms(), self._noise_floor).rejection_reason()
                if is_urgent_stop(result.text, is_final=False):
                    await self._clear_partial()
                    await self._halt(written_reply(self._language, "Stopped.", "रोक दिया गया है।", "Rok diya gaya hai."),
                                     reason="voice_stop")
                    return result
                if evidence_err is None:
                    assessment = self._preliminary_tracker.on_partial(
                        result.text,
                        paused=True,
                        mode=mode,
                        active_app=active_app,
                        elements=elements,
                        dictating=self._dictating,
                        lesson_active=bool(self.lesson_active and self.lesson_active()),
                    )
                    if assessment.status == PreliminaryStatus.READY and assessment.action is not None:
                        if self._interrupt:
                            await asyncio.shield(self._interrupt)
                        if not self._current(epoch) or self._early_task is not job:
                            return result
                        self._early_sending = True
                        try:
                            if await self.on_preliminary(assessment.action) and self._current(epoch):
                                self._preliminary_action = assessment.action
                                self._preliminary_tracker.record_receipt(
                                    assessment.action,
                                    verified=True,
                                    target_bundle=active_app,
                                    first_action_ns=now_monotonic_ns(),
                                )
                        finally:
                            self._early_sending = False
                        return result
            intent = classify_utterance(result.text, self._context(result, self._speech_rms(), self._noise_floor))
            name = early_command(intent.payload or "") if intent.kind == VoiceIntentKind.DESKTOP_COMMAND else None
            if name is None or self.on_early is None:
                return result
            if self._interrupt:
                await asyncio.shield(self._interrupt)
            if not self._current(epoch) or self._early_task is not job:
                return result
            self._early_sending = True
            try:
                if await self.on_early(intent.payload or "") and self._current(epoch):
                    self._early_intent = name
            finally:
                self._early_sending = False
            return result
        except Exception:
            return None  # A guess that fails is never reported. The end of speech tries again.

    def _maybe_schedule_partial(self) -> None:
        transcribe_partial = getattr(self.stt, "transcribe_partial", None)
        if not callable(transcribe_partial):
            return
        if self._partial_task is not None and not self._partial_task.done():
            return
        size = len(self._utterance)
        if size < self._partial_min_bytes:
            return
        if size - self._last_partial_bytes < self._partial_step_bytes:
            return
        self._last_partial_bytes = size
        clip = bytes(self._utterance)
        rms = math.sqrt(self._voiced_energy / self._voiced_frames) if self._voiced_frames else 0.0
        self._partial_task = self._schedule(
            self._recognize_partial(clip, self._epoch, rms, self._noise_floor)
        )

    async def _recognize_partial(self, clip: bytes, epoch: int, speech_rms: float, noise_floor: float) -> None:
        transcribe_partial = getattr(self.stt, "transcribe_partial", None)
        if not callable(transcribe_partial) or not self._current(epoch):
            return
        try:
            result = await asyncio.wait_for(
                transcribe_partial(clip, sample_rate=_RATE, language_hint=self._language),
                timeout=10.0,
            )
        except asyncio.CancelledError:
            raise
        except Exception:
            # Partial previews are best-effort; fall back cleanly to final-only.
            return
        if result is None or not self._current(epoch):
            return
        goal = self.live.goal
        context = VoiceContext(
            evidence=VoiceEvidence(result.confidence, speech_rms, noise_floor),
            active_goal=bool(goal and not goal.cancelled and (goal.running or goal.pending or goal.remaining)),
            dictating=self._dictating,
            lesson_active=bool(self.lesson_active and self.lesson_active()),
        )
        intent = classify_utterance(result.text, context, is_final=False)
        if intent.kind == VoiceIntentKind.URGENT_STOP or is_partial_stop(result.text):
            # Stop comes first and starts nothing, not even an undo of the early step.
            self._preliminary_tracker.cancel("urgent_stop")
            self._preliminary_action = None
            await self._clear_partial()
            await self._halt(intent.written_reply, reason="voice_stop")
            return
        stabilized = stabilize_partial_text(self._last_partial_text, result.text)
        if stabilized and stabilized != self._last_partial_text and self._current(epoch):
            self._last_partial_text = stabilized
            self._has_partial = True
            if self.on_partial is not None:
                await self.on_partial(stabilized)
            if self.on_preliminary is not None and not self._dictating:
                await self.handle_partial_text(
                    stabilized,
                    is_final=False,
                    paused=False,
                    confidence=result.confidence,
                    speech_rms=speech_rms,
                    noise_floor=noise_floor,
                    emit_preview=False,
                )

    async def _interrupt_previous(self) -> None:
        try:
            await self.on_interrupt()
        except Exception:
            if self._enabled:
                await self._halt(
                    "Voice stopped because cancellation failed. Start listening again or type your request.",
                    reason="cancellation_failed",
                )

    def _current(self, epoch: int) -> bool:
        return (self._enabled and self._epoch == epoch
                and self.live.state not in {LiveState.STOPPED, LiveState.IDLE})

    def _context(self, result: STTResult, speech_rms: float, noise_floor: float, *,
                 guide: bool = False) -> VoiceContext:
        goal = self.live.goal
        return VoiceContext(
            evidence=VoiceEvidence(result.confidence, speech_rms, noise_floor),
            guide=guide,
            active_goal=bool(goal and not goal.cancelled and (goal.running or goal.pending or goal.remaining)),
            dictating=self._dictating,
            lesson_active=bool(self.lesson_active and self.lesson_active()),
        )

    async def _recognize(self, clip: bytes, epoch: int, speech_rms: float, noise_floor: float,
                         early: asyncio.Task[STTResult | None] | None = None, *,
                         packets: tuple[int, int] | None = None) -> None:
        assert self.stt is not None
        try:
            if not self._current(epoch):
                return
            result = await early if early is not None else None
            if result is None:
                result = await asyncio.wait_for(
                    self.stt.transcribe(clip, sample_rate=_RATE, language_hint=self._language),
                    timeout=32,
                )
        except Exception:
            # Neither raw provider errors nor user speech belong in logs.
            if self._current(epoch):
                await self._clear_partial()
                await self._halt(
                    "Speech recognition failed. Check the transcription configuration or type your request.",
                    reason="recognition_failed",
                )
            return
        if not self._current(epoch):
            return
        goal = self.live.goal
        context = self._context(result, speech_rms, noise_floor,
                                guide=not result.partial and self._preliminary_ctx()[0] == ExecutionMode.GUIDE)
        if not result.partial and result.text.casefold().strip().rstrip(".!?") in {
            "mic off", "microphone off", "canopy mic off", "canopy, mic off",
        }:
            await self._halt("Microphone off.", reason="mic_off")
            return
        intent = classify_utterance(result.text, context, is_final=not result.partial)
        if intent.kind == VoiceIntentKind.URGENT_STOP:
            await self._clear_partial()
            await self._halt(intent.written_reply, reason="voice_stop")
            return
        if result.partial:
            # Surface partial words for display, and evaluate strictly safe preliminary actions if enabled.
            if self.on_preliminary is not None:
                await self.handle_partial_text(
                    result.text, is_final=False, paused=False,
                    confidence=result.confidence, speech_rms=speech_rms, noise_floor=noise_floor,
                )
            else:
                preview = " ".join(result.text.strip().split())
                if preview and self.on_partial is not None and self._current(epoch):
                    self._has_partial = True
                    await self.on_partial(preview)
            return
        await self._clear_partial()
        if self._interrupt:
            await asyncio.shield(self._interrupt)
        if not self._current(epoch):
            return
        try:
            if self.on_settled and await self.on_settled(result.text, context, packets):
                self._preliminary_action = None
                self._preliminary_tracker.reset()
                return
            if prelim := self._preliminary_action:
                self._preliminary_action = None
                mode, active_app, elements = self._preliminary_ctx()
                handoff = self._preliminary_tracker.reconcile_final(
                    result.text,
                    mode=mode,
                    active_app=active_app,
                    elements=elements,
                    require_wake=not self._dictating,
                )
                self._preliminary_tracker.reset()
                if handoff.retract_previous:
                    if self.on_preliminary_cancel is not None:
                        await self.on_preliminary_cancel(handoff.reason, handoff.opposite_command)
                    elif handoff.opposite_command and self.on_early_retract is not None:
                        await self.on_early_retract(handoff.opposite_command)
                    if not self._current(epoch):
                        return
                elif handoff.already_satisfied:
                    if self.on_preliminary_settled is None or await self.on_preliminary_settled():
                        return  # Already executed and verified preliminarily; never duplicate.
                    if not self._current(epoch):
                        return
            if sent := self._early_intent:
                self._early_intent = None
                if (intent.kind == VoiceIntentKind.DESKTOP_COMMAND
                        and early_command(intent.payload or "") == sent):
                    return  # Already done once.
                if self.on_early_retract is not None:
                    await self.on_early_retract(EARLY_OPPOSITES[sent])
                if not self._current(epoch):
                    return
            if not result.text.strip():
                await self.on_error(written_reply(
                    self._language, "No speech was recognized. Try again or type your request.",
                    "आवाज़ पहचानी नहीं गई। फिर कोशिश करें या अपना अनुरोध लिखें।",
                    "Speech samajh nahi aayi. Phir se boliye ya apni request likhiye.",
                ))
            elif intent.kind == VoiceIntentKind.DESKTOP_COMMAND and intent.payload:
                await self.on_command(intent.payload)
            elif intent.kind == VoiceIntentKind.GOAL_CORRECTION and intent.payload and goal is self.live.goal and goal:
                correction = goal.correct_date(intent.payload)
                if correction.kind == "corrected":
                    await self.on_error(intent.written_reply)
                elif correction.kind == "review_required":
                    await self.on_error(written_reply(
                        intent.language, "The date changed. Review the previous effect in writing before continuing.",
                        "तारीख़ बदल गई है। आगे बढ़ने से पहले पिछले बदलाव की जाँच करें।",
                        "Date badal gayi hai. Aage badhne se pehle pichla badlav review karein.",
                    ))
                else:
                    await self.on_error(written_reply(
                        intent.language, "I can’t replace a date in this goal. Type the full corrected request.",
                        "इस लक्ष्य में तारीख़ नहीं बदल सकती। पूरा संशोधित अनुरोध लिखें।",
                        "Is goal mein date replace nahi ho sakti. Puri corrected request type karein.",
                    ))
            elif intent.reason == "no_dictation_target" and self.on_dictation:
                await self.on_dictation(result.text, context)
            else:
                if self.on_draft_offer and result.backend == "whisper.cpp":
                    if offer := reviewable_command(result.text, context, intent):
                        if await self.on_draft_offer(offer):
                            return
                await self.on_error(intent.written_reply)
        except Exception:
            if self._current(epoch):
                await self.on_error("Could not submit the voice request.")
