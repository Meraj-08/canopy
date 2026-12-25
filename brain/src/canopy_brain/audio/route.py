"""Authenticated continuous voice v1. Never infer a route from a client path."""
from __future__ import annotations

import asyncio
import hashlib
import io
import os
import re
import stat
import uuid
import wave
from contextlib import contextmanager
from pathlib import Path

from .. import whisper_model
from .stt import LocalWhisperSTT, STTResult

FIXTURE_SHA256 = "3e1cf3f3a819a80feeed7833b21a121a04a08593bd22f5f5a119041dce4432e5"
BASE = {
    "version": 1, "provider": "whisper", "model_id": whisper_model.MODEL_ID,
    "revision": whisper_model.MODEL_REVISION, "destination": "local",
}


def validate(data: dict) -> dict:
    route = data.get("voice_route")
    hint = data.get("language_hint")
    if not isinstance(route, dict) or hint not in ("auto", "hi", "en"):
        raise ValueError
    model_id = route.get("model_id")
    if not isinstance(model_id, str) or model_id not in whisper_model.MODELS:
        raise ValueError
    spec = whisper_model.MODELS[model_id]
    expected = {**BASE, "model_id": spec.id, "revision": spec.revision, "language_hint": hint}
    for key in ("selection_version", "recording_id"):
        value = route.get(key)
        if not isinstance(value, str) or str(uuid.UUID(value)) != value.lower():
            raise ValueError
        expected[key] = value
    if type(route.get("version")) is not int or route != expected:
        raise ValueError
    return expected


def _identity(path: Path) -> tuple[int, ...]:
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_mode & 0o022
            or info.st_uid not in (os.getuid(), 0) or path.resolve(strict=True) != path):
        raise ValueError
    return info.st_dev, info.st_ino, info.st_size, info.st_ctime_ns


class VerifiedWhisper(LocalWhisperSTT):
    """Pin the files used by the offline test for the recording lifetime."""

    def __init__(self, model_id: str) -> None:
        spec = whisper_model.MODELS[model_id]
        if os.getenv("CANOPY_STT", "local").strip().lower() != "local":
            raise ValueError
        binary = Path(os.environ["CANOPY_WHISPER_BIN"])
        resources = binary.parent.parent / "Resources"
        # A packaged Brain must use its own signed bundle, even if an override
        # points at another executable with the same name and directory layout.
        bundled = Path(__file__).resolve().parents[4]
        if bundled.parts[-2:] == ("Contents", "Resources") and resources != bundled:
            raise ValueError
        managed = whisper_model._directory() / spec.filename
        model = Path(os.environ.get("CANOPY_WHISPER_MODEL", str(managed)))
        legacy = spec.id == whisper_model.MODEL_ID and model == resources / spec.filename
        if (not binary.is_absolute() or binary.parts[-3:] != ("Contents", "MacOS", "whisper-cli")
                or not os.access(binary, os.X_OK) or (model != managed and not legacy)):
            raise ValueError
        super().__init__(binary, model)
        self.expected_model = spec
        self.identity = self._files()
        self.managed = model == managed
        if self.managed:
            for parent in (model.parent, *model.parent.parents):
                if parent == Path.home():
                    break
                info = parent.lstat()
                if info.st_uid != os.getuid() or info.st_mode & 0o022:
                    raise ValueError
            if model.parent.stat().st_mode & 0o077 or model.stat().st_mode & 0o177 or model.stat().st_uid != os.getuid():
                raise ValueError
        with self._lease(), whisper_model._regular(model) as source:
            whisper_model._verify(source, spec)
            info = os.fstat(source.fileno())
            if self.identity[1] != (info.st_dev, info.st_ino, info.st_size, info.st_ctime_ns):
                raise ValueError

    @contextmanager
    def _lease(self):
        if not self.managed:
            yield
            return
        with whisper_model._store(create=False, exclusive=False, spec=self.expected_model):
            yield

    def _files(self):
        return _identity(self.binary_path), _identity(self.model_path)

    async def transcribe(self, pcm16: bytes, *, sample_rate: int, language_hint: str) -> STTResult:
        with self._lease():
            if self.identity != self._files():
                raise ValueError
            result = await super().transcribe(pcm16, sample_rate=sample_rate, language_hint=language_hint)
            if self.identity != self._files() or result.backend != "whisper.cpp" or result.partial:
                raise ValueError
            return result

    async def transcribe_partial(
        self,
        pcm16: bytes,
        *,
        sample_rate: int,
        language_hint: str,
    ) -> STTResult | None:
        with self._lease():
            if self.identity != self._files():
                raise ValueError
            result = await super().transcribe_partial(
                pcm16, sample_rate=sample_rate, language_hint=language_hint
            )
            if result is None:
                return None
            if self.identity != self._files() or result.backend != "whisper.cpp" or not result.partial:
                return None
            return result


def _probe_audio(recognizer: VerifiedWhisper) -> bytes | None:
    fixture = recognizer.binary_path.parent.parent / "Resources" / "whisper-self-test.wav"
    if not recognizer.managed and not os.path.lexists(fixture):
        return None  # Older paired bundles predate the packaged speech fixture.
    if _identity(fixture)[2] > 512 * 1024:
        raise ValueError
    data = fixture.read_bytes()
    if hashlib.sha256(data).hexdigest() != FIXTURE_SHA256:
        raise ValueError
    with wave.open(io.BytesIO(data)) as audio:
        return audio.readframes(audio.getnframes())


async def prepare(model_id: str) -> VerifiedWhisper:
    recognizer = await asyncio.to_thread(VerifiedWhisper, model_id)
    pcm = await asyncio.to_thread(_probe_audio, recognizer)
    result = await recognizer.transcribe(pcm if pcm is not None else bytes(32000),
                                        sample_rate=16000, language_hint="en")
    if pcm is not None and re.findall(r"[a-z]+", result.text.lower()) != (
            "the quick brown fox jumps over the lazy dog".split()):
        raise ValueError
    return recognizer
