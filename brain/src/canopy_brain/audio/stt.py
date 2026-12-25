"""Multilingual Speech-to-Text (STT) adapters with strict 30s privacy clip caps.

Supports:
- LocalWhisperSTT: offline whisper.cpp CLI (including Canopy's Hindi GBNF grammar support)
- WhisperCppServerSTT: opt-in loopback whisper.cpp server (see whisper_server.py)
- OpenAIWhisperSTT: remote Whisper / gpt-4o-transcribe HTTP API (opt-in)
- FakeStreamingSTT: deterministic offline transcripts for tests and demos
"""

from __future__ import annotations

import asyncio
import io
import json
import math
import os
import struct
import tempfile
import time
import unicodedata
import wave
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

import httpx

from ..egress.policy import EgressPolicy, EgressViolation
from ..providers import BudgetGuard

if TYPE_CHECKING:
    from ..whisper_model import Model as WhisperModel

MAX_CLIP_SECONDS = 30.0


@dataclass(slots=True, frozen=True)
class STTResult:
    text: str
    language: str
    latency_ms: float
    backend: str
    partial: bool = False
    confidence: float | None = None


def pcm16_to_wav_bytes(pcm16: bytes, sample_rate: int = 24_000, channels: int = 1) -> bytes:
    """Wrap raw PCM16 little-endian audio in a valid RIFF/WAVE container."""
    max_bytes = int(MAX_CLIP_SECONDS * sample_rate * channels * 2)
    clipped = pcm16[:max_bytes]
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(clipped)
    return buf.getvalue()


class FakeStreamingSTT:
    """Deterministic offline STT adapter for CI and demos."""

    def __init__(self, canned_text: str = "Open Calculator", language: str = "en") -> None:
        self.canned_text = canned_text
        self.language = language

    async def transcribe(self, pcm16: bytes, *, sample_rate: int = 24_000, language_hint: str = "auto") -> STTResult:
        t0 = time.perf_counter()
        _ = pcm16_to_wav_bytes(pcm16, sample_rate)
        lang = self.language if language_hint == "auto" else language_hint
        return STTResult(
            text=self.canned_text,
            language=lang,
            latency_ms=round((time.perf_counter() - t0) * 1000.0, 2),
            backend="fake",
            confidence=1.0,
        )


def _whisper_pcm(pcm16: bytes, sample_rate: int) -> bytes:
    """Convert 24 kHz mono wire audio to whisper.cpp's 16 kHz mono input."""
    if sample_rate == 16_000:
        return pcm16
    if sample_rate != 24_000:
        raise ValueError("Expected 16 or 24 kHz PCM")
    # Integrate each output sample over 1.5 input samples. The center sample
    # contributes equally to both halves of each three-sample block.
    size = min(len(pcm16) // 6, int(MAX_CLIP_SECONDS * 8_000))
    out = bytearray(size * 4)
    for i, (a, b, c) in enumerate(struct.iter_unpack("<hhh", pcm16[:size * 6])):
        struct.pack_into("<hh", out, i * 4, (2 * a + b) // 3, (b + 2 * c) // 3)
    return bytes(out)


def _token_confidence(tokens: object, *, log_probability: bool = False) -> float | None:
    if not isinstance(tokens, list) or not tokens:
        return None
    scores = []
    for token in tokens:
        if not isinstance(token, dict):
            return None
        value = token.get("logprob" if log_probability else "p")
        if type(value) not in (float, int):
            return None
        if log_probability:
            if not -math.inf < value <= 0:
                return None
            value = math.exp(value)
        elif not 0 <= value <= 1:
            return None
        scores.append(value)
    # A high-confidence wake word cannot mask uncertainty about the action or target.
    return min(scores)


def _local_transcription(segments: object) -> tuple[str, float | None]:
    if not isinstance(segments, list) or not all(
        isinstance(segment, dict) and isinstance(segment.get("text"), str) for segment in segments
    ):
        raise RuntimeError("Invalid local Whisper transcript")
    text = "".join(segment["text"] for segment in segments).strip()
    if "\ufffd" in text:
        raise RuntimeError("Invalid local Whisper transcript")
    scores = []
    for segment in segments:
        if not segment["text"].strip():
            continue
        tokens = segment.get("tokens")
        if not isinstance(tokens, list):
            return text, None
        spoken = [
            token for token in tokens
            if not (isinstance(token, dict) and isinstance(token.get("text"), str)
                    and token["text"].startswith("[_") and token["text"].endswith("_]"))
        ]
        confidence = _token_confidence(spoken)
        if confidence is None:
            return text, None
        scores.append(confidence)
    return text, min(scores) if scores else None


def stabilize_partial_text(previous: str, candidate: str) -> str:
    """Return a monotonic preview update while preserving real corrections.

    Normalizes Unicode to NFC so Devanagari combining marks stay intact, drops
    control or replacement characters, suppresses backward truncation flicker
    when a shorter window returns a prefix of ``previous``, and allows
    substantive revisions (e.g. Hindi/Hinglish word corrections).
    """
    prev = " ".join(unicodedata.normalize("NFC", previous).split())
    if not isinstance(candidate, str) or "\ufffd" in candidate:
        return prev
    cleaned = " ".join(unicodedata.normalize("NFC", candidate).split())
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in cleaned):
        return prev
    if not cleaned:
        return prev
    if not prev or cleaned == prev:
        return cleaned
    if cleaned.startswith(prev):
        return cleaned
    if prev.startswith(cleaned):
        return prev
    return cleaned


class LocalWhisperSTT:
    """Offline whisper.cpp subprocess STT with automatic temp-file deletion."""

    expected_model: WhisperModel | None = None
    partial_timeout: float = 8.0

    def __init__(
        self,
        binary_path: Path,
        model_path: Path,
        grammar_path: Path | None = None,
        *,
        partial_timeout: float = 8.0,
    ) -> None:
        self.binary_path = binary_path
        self.model_path = model_path
        self.grammar_path = grammar_path
        self.partial_timeout = partial_timeout

    async def _run_whisper(
        self,
        pcm16: bytes,
        *,
        sample_rate: int,
        language_hint: str,
        timeout: float,
        partial: bool,
    ) -> STTResult:
        t0 = time.perf_counter()
        mono16 = await asyncio.to_thread(_whisper_pcm, pcm16, sample_rate)
        wav_bytes = pcm16_to_wav_bytes(mono16, sample_rate=16_000)
        with tempfile.TemporaryDirectory(prefix="canopy-stt-") as directory:
            tmp_path = Path(directory) / "clip.wav"
            tmp_path.write_bytes(wav_bytes)
            output = Path(directory) / "transcript"
            cmd = [
                str(self.binary_path),
                "-m",
                str(self.model_path),
                "-f",
                str(tmp_path),
                "--no-timestamps",
                "--output-json-full", "--output-file", str(output),
                "-l",
                language_hint,
            ]
            if self.grammar_path and self.grammar_path.exists():
                cmd.extend(["--grammar", str(self.grammar_path)])

            proc = await asyncio.create_subprocess_exec(
                *cmd,
                # The microphone worker needs no planner credentials or desktop token.
                env={name: os.environ[name] for name in
                     ("PATH", "HOME", "TMPDIR", "TEMP", "SYSTEMROOT", "LANG", "LC_ALL")
                     if name in os.environ},
                stdout=asyncio.subprocess.DEVNULL,
                stderr=asyncio.subprocess.DEVNULL,
            )
            try:
                await asyncio.wait_for(proc.communicate(), timeout=timeout)
            except (asyncio.CancelledError, TimeoutError):
                if proc.returncode is None:
                    try:
                        proc.kill()
                    except ProcessLookupError:
                        pass
                    await proc.communicate()
                raise
            if proc.returncode != 0:
                raise RuntimeError(f"whisper-cli failed ({proc.returncode})")
            try:
                body = json.loads(output.with_suffix(".json").read_text(encoding="utf-8"))
            except (OSError, ValueError) as exc:
                raise RuntimeError("Invalid local Whisper transcript") from exc
            if not isinstance(body, dict):
                raise RuntimeError("Invalid local Whisper transcript")
            if self.expected_model is not None and not self.expected_model.matches_metadata(body.get("model")):
                raise RuntimeError("Unexpected Whisper model")
            text, confidence = _local_transcription(body.get("transcription"))
            return STTResult(
                text=text,
                language=language_hint,
                latency_ms=round((time.perf_counter() - t0) * 1000.0, 2),
                backend="whisper.cpp",
                partial=partial,
                confidence=confidence if text else None,
            )

    async def transcribe(self, pcm16: bytes, *, sample_rate: int = 16_000, language_hint: str = "auto") -> STTResult:
        return await self._run_whisper(
            pcm16,
            sample_rate=sample_rate,
            language_hint=language_hint,
            timeout=25.0,
            partial=False,
        )

    async def transcribe_partial(
        self,
        pcm16: bytes,
        *,
        sample_rate: int = 16_000,
        language_hint: str = "auto",
    ) -> STTResult | None:
        """Best-effort windowed preview; returns None to fall back to final-only."""
        try:
            result = await self._run_whisper(
                pcm16,
                sample_rate=sample_rate,
                language_hint=language_hint,
                timeout=self.partial_timeout,
                partial=True,
            )
        except asyncio.CancelledError:
            raise
        except (RuntimeError, TimeoutError, OSError, ValueError):
            return None
        if not result.text:
            return None
        return result


class OpenAIWhisperSTT:
    """Thin HTTP client for OpenAI Audio Transcriptions API (requires explicit key and egress approval)."""

    def __init__(
        self,
        model: str = "gpt-4o-mini-transcribe",
        key_env: str = "OPENAI_API_KEY",
        *,
        base_url: str = "https://api.openai.com/v1",
        egress: EgressPolicy | None = None,
        budget: BudgetGuard | None = None,
        transport: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        self.model = model
        self.key_env = key_env
        self.base_url = base_url.rstrip("/")
        self.egress = egress if egress is not None else EgressPolicy()
        self.budget = budget
        self.transport = transport

    async def transcribe(self, pcm16: bytes, *, sample_rate: int = 24_000, language_hint: str = "auto") -> STTResult:
        url = f"{self.base_url}/audio/transcriptions"
        # Enforce EgressPolicy before reading secrets or sending any audio bytes.
        self.egress.validate_url(url, vendor="openai")
        api_key = os.environ.get(self.key_env)
        if not api_key:
            raise RuntimeError(f"Missing {self.key_env}")
        t0 = time.perf_counter()
        wav_bytes = pcm16_to_wav_bytes(pcm16, sample_rate=sample_rate)
        data = {"model": self.model}
        if self.model.startswith(("gpt-transcribe", "gpt-4o-transcribe", "gpt-4o-mini-transcribe")) and "diarize" not in self.model:
            data.update({"response_format": "json", "include[]": "logprobs"})
        if language_hint and language_hint != "auto":
            data["language"] = language_hint
        res = None
        est_in = max(25, len(wav_bytes) // 1000)
        if self.budget is not None:
            res = await self.budget.reserve_recorded("openai", est_in, 128, model=self.model, role="transcription")
        try:
            async with httpx.AsyncClient(
                timeout=30.0,
                follow_redirects=False,
                transport=self.transport,
            ) as client:
                resp = await client.post(
                    url,
                    headers={"Authorization": f"Bearer {api_key}"},
                    data=data,
                    files={"file": ("clip.wav", wav_bytes, "audio/wav")},
                )
                if resp.status_code in {301, 302, 303, 307, 308}:
                    location = resp.headers.get("location", "")
                    self.egress.validate_redirect(url, location, vendor="openai")
                    raise EgressViolation(f"Blocked unapproved STT redirect to {location!r}")
                resp.raise_for_status()
                body = resp.json()
        except asyncio.CancelledError:
            if self.budget is not None and res is not None:
                self.budget.mark_pending(res, reason="cancelled")
            raise
        except EgressViolation:
            if self.budget is not None and res is not None:
                self.budget.mark_pending(res, reason="redirect_blocked")
            raise
        except Exception as exc:
            if self.budget is not None and res is not None:
                self.budget.mark_pending(res, reason=type(exc).__name__)
            raise
        if not isinstance(body.get("text"), str):
            if self.budget is not None and res is not None:
                self.budget.mark_pending(res, reason="invalid_response")
            raise ValueError("Invalid transcription response")
        text = body["text"].strip()
        if self.budget is not None and res is not None:
            self.budget.settle(res, est_in, max(1, len(text) // 4))
        return STTResult(
            text=text,
            language=language_hint,
            latency_ms=round((time.perf_counter() - t0) * 1000.0, 2),
            backend=f"openai:{self.model}",
            confidence=_token_confidence(body.get("logprobs"), log_probability=True),
        )
