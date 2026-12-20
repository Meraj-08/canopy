"""Opt-in whisper.cpp HTTP transcription bound to a literal loopback endpoint.

This client is separate from the offline whisper-cli adapter. It never reads
proxy variables, follows redirects, sends credentials, or falls back to a
cloud recognizer. Confidence is taken only from per-word probabilities the
server actually returns.
"""

from __future__ import annotations

import asyncio
import json
import math
import re
import unicodedata
from urllib.parse import urlsplit, urlunsplit

import httpx

from .stt import MAX_CLIP_SECONDS, STTResult, _whisper_pcm, pcm16_to_wav_bytes

_ALLOWED_HOSTS = frozenset({"127.0.0.1", "::1"})
_LANGUAGE_NAMES = {
    "en": "en",
    "eng": "en",
    "english": "en",
    "hi": "hi",
    "hin": "hi",
    "hindi": "hi",
}
_SELECTED_LANGUAGES = frozenset({"en", "hi"})
_TRANSCRIPTION_PATH = "/v1/audio/transcriptions"
_MAX_RESPONSE_BYTES = 256 * 1024
_MAX_TRANSCRIPT_CHARS = 2048
_CONNECT_TIMEOUT = 2.0
_DEFAULT_TIMEOUT = 20.0
_CONTROL_CHARS = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
_HIDDEN_TEXT = re.compile(r"[\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufeff\u00ad]")
_NO_SPEECH_FLOOR = 0.6


class WhisperServerConfigError(ValueError):
    """The configured endpoint is not a literal loopback transcription URL."""


class WhisperServerError(RuntimeError):
    """The local server failed, timed out, or returned a transcript we will not use."""


class StaleWhisperResult(WhisperServerError):
    """A response arrived after a newer transcription had already started."""


def canonical_language(value: object) -> str | None:
    """Map a whisper.cpp language label to ``en`` or ``hi``."""
    if not isinstance(value, str):
        return None
    token = value.strip().lower().replace("_", "-")
    if token in _LANGUAGE_NAMES:
        return _LANGUAGE_NAMES[token]
    return _LANGUAGE_NAMES.get(token.split("-", 1)[0])


def resolve_loopback_endpoint(base_url: str) -> str:
    """Accept only ``http://127.0.0.1`` or ``http://[::1]`` with an explicit port.

    The path must be ``/v1`` or the transcription path itself. The returned
    string is rebuilt from the parsed pieces so encoded hosts, userinfo,
    queries, and fragments cannot change the destination.
    """
    if not isinstance(base_url, str) or not base_url.strip():
        raise WhisperServerConfigError("whisper-server URL is empty")
    raw = base_url.strip()
    if any(mark in raw for mark in ("@", "\\", "%", " ", "\t", "\n", "\r")):
        raise WhisperServerConfigError("whisper-server URL contains a forbidden component")
    parsed = urlsplit(raw)
    host = parsed.hostname
    if parsed.scheme != "http" or host not in _ALLOWED_HOSTS:
        raise WhisperServerConfigError("whisper-server URL must use http on 127.0.0.1 or ::1")
    if parsed.username or parsed.password or parsed.query or parsed.fragment:
        raise WhisperServerConfigError("whisper-server URL must not carry userinfo, a query, or a fragment")
    if parsed.port is None or not 1 <= parsed.port <= 65535:
        raise WhisperServerConfigError("whisper-server URL requires an explicit port")
    path = parsed.path or ""
    if path != path.rstrip("/") and path != "/":
        path = path.rstrip("/")
    if len(path) > 1:
        path = path.rstrip("/")
    # A bare origin is not implied consent to send microphone audio.
    if path == "/v1":
        path = _TRANSCRIPTION_PATH
    elif path != _TRANSCRIPTION_PATH:
        raise WhisperServerConfigError("whisper-server URL path must be /v1 or /v1/audio/transcriptions")
    netloc = f"[{host}]:{parsed.port}" if host == "::1" else f"{host}:{parsed.port}"
    endpoint = urlunsplit(("http", netloc, path, "", ""))
    checked = urlsplit(endpoint)
    if checked.scheme != "http" or checked.hostname not in _ALLOWED_HOSTS or checked.path != path:
        raise WhisperServerConfigError("whisper-server endpoint failed its own loopback check")
    return endpoint


def _selected_language(language_hint: str) -> str | None:
    if language_hint == "auto":
        return None
    selected = canonical_language(language_hint)
    if selected not in _SELECTED_LANGUAGES:
        raise WhisperServerError("whisper-server language must be en, hi, or auto")
    return selected


def _validate_audio(pcm16: bytes, sample_rate: int) -> None:
    if sample_rate not in (16_000, 24_000):
        raise ValueError("whisper-server audio must be 16 or 24 kHz mono PCM16")
    if not pcm16 or len(pcm16) % 2:
        raise ValueError("whisper-server audio must be non-empty even-length PCM16")
    if len(pcm16) > int(MAX_CLIP_SECONDS * sample_rate) * 2:
        raise ValueError("whisper-server audio exceeds the 30 second limit")


def _no_speech(segments: object) -> bool:
    if not isinstance(segments, list) or not segments:
        return False
    saw_probability = False
    for segment in segments:
        if not isinstance(segment, dict):
            return False
        probability = segment.get("no_speech_prob")
        if probability is None:
            return False
        if type(probability) not in (int, float) or not math.isfinite(probability):
            return False
        if probability < _NO_SPEECH_FLOOR:
            return False
        saw_probability = True
    return saw_probability


def _probability(value: object) -> float | None:
    if type(value) not in (int, float) or not math.isfinite(value) or not 0.0 <= float(value) <= 1.0:
        return None
    return float(value)


def _has_word_entries(segments: object) -> bool:
    return isinstance(segments, list) and any(
        isinstance(segment, dict) and "words" in segment for segment in segments
    )


def _compact_label(text: str) -> str:
    """Compare letters, numbers, and combining marks. Punctuation and spaces are ignored.

    Devanagari vowel signs are marks, not alphanumeric characters. Dropping them
    makes खेलो and खोलो look identical.
    """
    normalized = unicodedata.normalize("NFC", text).casefold()
    return "".join(
        ch for ch in normalized
        if unicodedata.category(ch)[0] in {"L", "M", "N"}
    )


def _covers_transcript(transcript: str, labels: list[str]) -> bool:
    target = _compact_label(transcript)
    if not target:
        return False
    covered = "".join(_compact_label(label) for label in labels)
    return covered == target


def _word_confidence(transcript: str, segments: object) -> float | None:
    """Minimum per-word probability when those words are exactly the transcript."""
    if not isinstance(segments, list):
        return None
    scores: list[float] = []
    labels: list[str] = []
    saw_spoken_segment = False
    for segment in segments:
        if not isinstance(segment, dict):
            return None
        segment_text = segment.get("text")
        spoken = isinstance(segment_text, str) and bool(segment_text.strip())
        words = segment.get("words")
        if words is None:
            if spoken:
                return None
            continue
        if not isinstance(words, list):
            return None
        if spoken:
            saw_spoken_segment = True
        segment_scores: list[float] = []
        for word in words:
            if not isinstance(word, dict):
                return None
            label = word.get("word")
            if isinstance(label, str) and (not label.strip() or (label.startswith("[_") and label.endswith("_]"))):
                continue
            if not isinstance(label, str):
                return None
            value = _probability(word.get("probability"))
            if value is None:
                return None
            labels.append(label)
            segment_scores.append(value)
        if spoken and not segment_scores:
            return None
        scores.extend(segment_scores)
    if saw_spoken_segment and not scores:
        return None
    if not _covers_transcript(transcript, labels):
        return None
    return min(scores) if scores else None


def _token_object_confidence(transcript: str, segments: object) -> float | None:
    """Use token probability objects only when their text is exactly the transcript."""
    if not isinstance(segments, list):
        return None
    scores: list[float] = []
    labels: list[str] = []
    for segment in segments:
        if not isinstance(segment, dict):
            return None
        spoken = isinstance(segment.get("text"), str) and bool(segment["text"].strip())
        tokens = segment.get("tokens")
        if tokens is None or (isinstance(tokens, list) and tokens and all(type(token) is int for token in tokens)):
            if spoken:
                return None
            continue
        if not isinstance(tokens, list):
            return None
        segment_scores: list[float] = []
        for token in tokens:
            if not isinstance(token, dict):
                return None
            label = token.get("text")
            if isinstance(label, str) and (not label.strip() or (label.startswith("[_") and label.endswith("_]"))):
                continue
            if not isinstance(label, str):
                return None
            value = _probability(token.get("p") if "p" in token else token.get("probability"))
            if value is None:
                return None
            labels.append(label)
            segment_scores.append(value)
        if spoken and not segment_scores:
            return None
        scores.extend(segment_scores)
    if not scores or not _covers_transcript(transcript, labels):
        return None
    return min(scores)


def _response_language(body: dict[str, object], selected: str | None) -> str:
    reported = body.get("language")
    detected = body.get("detected_language")
    reported_code = canonical_language(reported) if reported is not None else None
    detected_code = canonical_language(detected) if detected is not None else None
    if reported is not None and reported_code is None:
        raise WhisperServerError("whisper-server language is not English or Hindi")
    if detected is not None and detected_code is None:
        raise WhisperServerError("whisper-server language is not English or Hindi")
    if reported_code and detected_code and reported_code != detected_code:
        raise WhisperServerError("whisper-server transcript did not match the selected language")
    observed = reported_code or detected_code
    if selected is not None and observed is not None and observed != selected:
        raise WhisperServerError("whisper-server transcript did not match the selected language")
    if selected is not None:
        return selected
    return observed or "auto"


def _validate_transcript(body: object, *, selected: str | None) -> tuple[str, str, float | None]:
    if not isinstance(body, dict):
        raise WhisperServerError("whisper-server response was not a transcription object")
    task = body.get("task")
    if task is not None and task != "transcribe":
        raise WhisperServerError("whisper-server transcript failed validation")
    duration = body.get("duration")
    if duration is not None and (
        type(duration) not in (int, float) or not math.isfinite(duration) or duration < 0
        or duration > MAX_CLIP_SECONDS + 0.5
    ):
        raise WhisperServerError("whisper-server transcript failed validation")
    raw_text = body.get("text")
    if not isinstance(raw_text, str):
        raise WhisperServerError("whisper-server response was not a transcription object")
    if "\ufffd" in raw_text or _CONTROL_CHARS.search(raw_text) or _HIDDEN_TEXT.search(raw_text):
        raise WhisperServerError("whisper-server transcript failed validation")
    if "[_" in raw_text or "<|" in raw_text:
        raise WhisperServerError("whisper-server transcript failed validation")
    # Keep line breaks so a second command on the next line stays a compound request.
    text = "\n".join(" ".join(line.split()) for line in raw_text.replace("\r\n", "\n").replace("\r", "\n").split("\n"))
    text = text.strip("\n")
    if len(text) > _MAX_TRANSCRIPT_CHARS:
        raise WhisperServerError("whisper-server transcript failed validation")
    segments = body.get("segments")
    if segments is not None and not isinstance(segments, list):
        raise WhisperServerError("whisper-server transcript failed validation")
    language = _response_language(body, selected)
    if _no_speech(segments):
        return "", language, None
    if _has_word_entries(segments):
        confidence = _word_confidence(text, segments)
    else:
        confidence = _token_object_confidence(text, segments)
    return text, language, confidence if text else None


class WhisperCppServerSTT:
    """Post one bounded clip to a whisper.cpp server on this machine."""

    def __init__(
        self,
        base_url: str,
        *,
        timeout: float = _DEFAULT_TIMEOUT,
        transport: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        if type(timeout) not in (int, float) or not math.isfinite(timeout) or timeout <= 0 or timeout > 25:
            raise WhisperServerConfigError("whisper-server timeout must be between 0 and 25 seconds")
        self.endpoint = resolve_loopback_endpoint(base_url)
        self.timeout = float(timeout)
        self._transport = transport
        self._generation = 0

    async def _post_transcription(self, form: dict[str, str], wav_bytes: bytes) -> object:
        """Read the local response in chunks and stop at the byte cap."""
        timeout = httpx.Timeout(self.timeout, connect=min(_CONNECT_TIMEOUT, self.timeout))
        async with httpx.AsyncClient(
            timeout=timeout,
            follow_redirects=False,
            trust_env=False,
            transport=self._transport,
        ) as client:
            async with client.stream(
                "POST",
                self.endpoint,
                data=form,
                files={"file": ("clip.wav", wav_bytes, "audio/wav")},
                headers={"Accept": "application/json"},
            ) as response:
                if response.status_code in {301, 302, 303, 307, 308}:
                    raise WhisperServerError("whisper-server redirect refused")
                if response.status_code != 200:
                    raise WhisperServerError("whisper-server request failed")
                parts: list[bytes] = []
                total = 0
                async for chunk in response.aiter_bytes():
                    total += len(chunk)
                    if total > _MAX_RESPONSE_BYTES:
                        raise WhisperServerError("whisper-server response exceeds limit")
                    parts.append(chunk)
        try:
            parsed = json.loads(b"".join(parts))
        except ValueError as exc:
            raise WhisperServerError("whisper-server response was not a transcription object") from exc
        return parsed

    async def transcribe(
        self,
        pcm16: bytes,
        *,
        sample_rate: int = 24_000,
        language_hint: str = "auto",
    ) -> STTResult:
        self._generation += 1
        generation = self._generation
        _validate_audio(pcm16, sample_rate)
        selected = _selected_language(language_hint)
        started = asyncio.get_running_loop().time()
        mono16 = await asyncio.to_thread(_whisper_pcm, pcm16, sample_rate)
        if generation != self._generation:
            raise StaleWhisperResult("stale whisper-server result discarded")
        if not mono16:
            raise ValueError("whisper-server audio is too short")
        wav_bytes = pcm16_to_wav_bytes(mono16, sample_rate=16_000)
        form = {"response_format": "verbose_json"}
        if selected is not None:
            form["language"] = selected
        try:
            body = await asyncio.wait_for(
                self._post_transcription(form, wav_bytes),
                timeout=self.timeout,
            )
        except asyncio.CancelledError:
            raise
        except (TimeoutError, httpx.TimeoutException) as exc:
            raise WhisperServerError("whisper-server timed out") from exc
        except httpx.TransportError as exc:
            raise WhisperServerError("whisper-server request failed") from exc
        if generation != self._generation or asyncio.get_running_loop().time() - started > self.timeout:
            raise StaleWhisperResult("stale whisper-server result discarded")
        text, language, confidence = _validate_transcript(body, selected=selected)
        if generation != self._generation:
            raise StaleWhisperResult("stale whisper-server result discarded")
        elapsed_ms = (asyncio.get_running_loop().time() - started) * 1000.0
        return STTResult(
            text=text,
            language=language,
            latency_ms=round(elapsed_ms, 2),
            backend="whisper.cpp-server",
            partial=False,
            confidence=confidence,
        )
