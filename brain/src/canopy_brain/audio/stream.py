"""One microphone stream per WebSocket, with final-only command dispatch.

CANOPY_WHISPER_MODEL selects a local model. CANOPY_WHISPER_BIN defaults to
whisper-cli on PATH. Remote transcription requires CANOPY_STT=openai and a key.
The wire format is mono, signed little-endian PCM16 at 24 kHz.
"""
from __future__ import annotations

import asyncio
import os
import re
import shutil
from collections import deque
from collections.abc import Awaitable, Callable, Coroutine
from pathlib import Path
from typing import Any, Protocol

from ..egress.policy import EgressPolicy
from ..instant import match_instant_command
from ..live import LiveSession, LiveState
from ..multilingual import route_multilingual_command
from ..providers import BudgetGuard
from .stt import MAX_CLIP_SECONDS, LocalWhisperSTT, OpenAIWhisperSTT, STTResult
from .utterance import TRAILING_INCOMPLETE_RE
from .vad import AdaptiveVAD, VADConfig

_RATE = 24_000
_WINDOW_BYTES = _RATE * 2 // 50  # 20 ms
_MAX_BYTES = int(MAX_CLIP_SECONDS * _RATE * 2)
_WAKE = re.compile(r"^(?:(?:hey|ok|okay|हे)\s+)?(?:canopy|कैनोपी|कैनेपी)[,.:!?।\s]+", re.I)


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
    backend = os.getenv("CANOPY_STT", "local").lower()
    if backend == "openai" and os.getenv("OPENAI_API_KEY") and not enforce_local:
        policy = egress if egress is not None else EgressPolicy()
        policy.validate_url("https://api.openai.com/v1/audio/transcriptions", vendor="openai")
        return OpenAIWhisperSTT(egress=policy, budget=budget)
    if (backend == "local" or enforce_local) and (model := os.getenv("CANOPY_WHISPER_MODEL")):
        executable = shutil.which(os.getenv("CANOPY_WHISPER_BIN", "whisper-cli"))
        if executable and Path(model).is_file():
            return LocalWhisperSTT(Path(executable), Path(model))
    return None


def directed_command(text: str) -> str | None:
    """Accept a known shortcut or an explicitly addressed general command.

    Unrelated speech must never reach a planner merely because it contains
    three or more words. A stop utterance is handled by the onset interruption.
    """
    clean = " ".join(text.split())
    if not clean or len(clean) > 2048:
        return None
    command, addressed = _WAKE.subn("", clean, count=1)
    if not command or TRAILING_INCOMPLETE_RE.search(command.rstrip(".,!?।")):
        return None
    if route_multilingual_command(command).action == "stop":
        return None
    if addressed:
        return command
    # Avoid treating "type two ..." or an incidental "undo" in conversation
    # as an instruction to mutate a document in the frontmost app.
    shortcut = match_instant_command(command)
    if shortcut and shortcut.intent not in {"type", "undo", "open_sequence"}:
        return command
    return None


class VoiceInput:
    """Feed packets synchronously. VAD, interruption and STT share the event loop.

    Callbacks should only signal cancellation or schedule work. Replacing an
    utterance aborts stale transcription, never the WebSocket receive loop.
    """

    def __init__(
        self,
        live: LiveSession,
        *,
        on_command: Callable[[str], Awaitable[None]],
        on_interrupt: Callable[[], Awaitable[None]],
        on_error: Callable[[str], Coroutine[Any, Any, None]],
        stt: Transcriber | None = None,
        local_only: bool = False,
        egress: EgressPolicy | None = None,
        budget: BudgetGuard | None = None,
    ) -> None:
        self.live = live
        self.on_command = on_command
        self.on_interrupt = on_interrupt
        self.on_error = on_error
        self.stt = (
            stt
            if stt is not None
            else configured_stt(local_only=local_only, egress=egress, budget=budget)
        )
        self._vad = AdaptiveVAD(VADConfig(hangover_frames=25))
        self._partial = bytearray()
        self._preroll: deque[bytes] = deque(maxlen=8)
        self._utterance = bytearray()
        self._discard = False
        self._quiet_frames = 0
        self._pending_epoch: int | None = None
        self._last_seq: int | None = None
        self._enabled = False
        self._language = "auto"
        self._epoch = 0
        self._jobs: set[asyncio.Task[None]] = set()
        self._recognition: asyncio.Task[None] | None = None
        self._interrupt: asyncio.Task[None] | None = None

    @property
    def provider(self) -> str:
        if isinstance(self.stt, OpenAIWhisperSTT):
            return f"openai:{self.stt.model}"
        if isinstance(self.stt, LocalWhisperSTT):
            return "whisper.cpp"
        return "injected" if self.stt is not None else "unconfigured"

    def start(self, language_hint: str = "auto") -> bool:
        if self.stt is None or self.live.state in {LiveState.IDLE, LiveState.STOPPED}:
            return False
        if not self._enabled:
            self._language = language_hint if language_hint in ("auto", "hi", "en") else "auto"
            self._enabled = True
        return True

    def _reset_buffers(self) -> None:
        self._partial.clear()
        self._preroll.clear()
        self._utterance.clear()
        self._discard = False
        self._quiet_frames = 0
        self._vad.reset()

    def cancel(self) -> set[asyncio.Task[None]]:
        """Invalidate callbacks and signal every job before joining any of them."""
        self._enabled = False
        self._epoch += 1
        self._pending_epoch = None
        self._reset_buffers()
        self._last_seq = None
        jobs = self._jobs.difference({asyncio.current_task()})
        for job in jobs:
            job.cancel()
        self._recognition = self._interrupt = None
        return jobs

    async def stop(self) -> None:
        await asyncio.gather(*self.cancel(), return_exceptions=True)

    def _schedule(self, work: Coroutine[Any, Any, None]) -> asyncio.Task[None]:
        job = asyncio.create_task(work)
        self._jobs.add(job)
        job.add_done_callback(self._jobs.discard)
        return job

    def _drop_damaged_audio(self) -> None:
        # A lost packet may contain a correction. Invalidate even a recognizer
        # that ignores cancellation, but never cancel an admitted command here.
        pending = self._pending_epoch == self._epoch
        warn = pending or bool(self._utterance)
        if pending:
            self._epoch += 1
            self._pending_epoch = None
            if self._recognition is not None:
                self._recognition.cancel()
        self._reset_buffers()
        self._discard = True
        if warn:
            self._schedule(self._report_gap(self._epoch))

    async def _report_gap(self, epoch: int) -> None:
        if (self._enabled and self._epoch == epoch
                and self.live.state not in {LiveState.STOPPED, LiveState.IDLE}):
            await self.on_error("Audio was interrupted. Check the app before you repeat the full request.")

    def feed(self, seq: int, pcm_bytes: bytes) -> None:
        if not self._enabled or self.live.state in {LiveState.IDLE, LiveState.STOPPED}:
            return
        gap = False
        if self._last_seq is not None:
            distance = (seq - self._last_seq) & 0xFFFFFFFF
            if not 0 < distance < 0x80000000:
                return  # replay or out-of-order frame
            gap = distance != 1
        self._last_seq = seq
        malformed = not pcm_bytes or len(pcm_bytes) % 2 != 0 or len(pcm_bytes) > _RATE * 2
        if gap or malformed:
            self._drop_damaged_audio()
        if malformed:
            return
        self._partial.extend(pcm_bytes)
        end = len(self._partial) // _WINDOW_BYTES * _WINDOW_BYTES
        for pos in range(0, end, _WINDOW_BYTES):
            self._window(bytes(self._partial[pos:pos + _WINDOW_BYTES]))
        del self._partial[:end]

    def _window(self, frame: bytes) -> None:
        result = self._vad.process_frame(frame)
        if self._discard:
            # One quiet frame can be a mid-word dip. Wait for the usual VAD
            # endpoint, or equivalent silence if the onset itself was lost.
            quiet = not result.is_speech and result.rms < self._vad.config.min_rms
            self._quiet_frames = self._quiet_frames + 1 if quiet else 0
            if result.speech_ended or self._quiet_frames >= self._vad.config.hangover_frames:
                self._discard = False
                self._quiet_frames = 0
                self._vad.reset()
            return
        if result.speech_started:
            self._epoch += 1
            self._pending_epoch = None
            if self._recognition is not None:
                self._recognition.cancel()
            self.live.on_user_barge_in()
            if self._interrupt is None or self._interrupt.done():
                self._interrupt = self._schedule(self._interrupt_previous())
            self._utterance.extend(b"".join(self._preroll))
            self._preroll.clear()
        if result.is_speech:
            if len(self._utterance) + len(frame) > _MAX_BYTES:
                self._discard = True
                self._utterance.clear()
                self._schedule(self.on_error("Voice request too long. Please repeat a shorter command."))
            else:
                self._utterance.extend(frame)
        elif result.speech_ended:
            clip = bytes(self._utterance)
            self._utterance.clear()
            self._pending_epoch = self._epoch
            self._recognition = self._schedule(self._recognize(clip, self._epoch))
        else:
            self._preroll.append(frame)

    async def _interrupt_previous(self) -> None:
        try:
            await self.on_interrupt()
        except Exception:
            self._enabled = False
            await self.on_error("Voice paused because cancellation failed.")

    async def _recognize(self, clip: bytes, epoch: int) -> None:
        assert self.stt is not None
        try:
            if self._interrupt:
                await asyncio.shield(self._interrupt)
            if not self._enabled or self._epoch != epoch:
                return
            result = await asyncio.wait_for(
                self.stt.transcribe(clip, sample_rate=_RATE, language_hint=self._language),
                timeout=32,
            )
        except Exception:
            # Neither raw provider errors nor user speech belong in logs.
            if self._enabled and self._epoch == epoch:
                await self.on_error("Speech recognition failed. Check the transcription configuration.")
            return
        finally:
            if self._pending_epoch == epoch:
                self._pending_epoch = None
        if result.partial or not self._enabled or self._epoch != epoch:
            return
        if self.live.state in {LiveState.STOPPED, LiveState.IDLE}:
            return
        text = directed_command(result.text)
        if text is not None:
            try:
                await self.on_command(text)
            except Exception:
                await self.on_error("Could not submit the voice request.")
