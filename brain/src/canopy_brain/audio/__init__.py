"""Streaming audio pipeline: Adaptive VAD, semantic utterance endpointing, and multilingual STT."""

from .stt import (
    FakeStreamingSTT,
    LocalWhisperSTT,
    OpenAIWhisperSTT,
    STTResult,
    pcm16_to_wav_bytes,
)
from .utterance import EndpointDecision, EndpointState, UtteranceTracker
from .vad import AdaptiveVAD, VADConfig, VADFrameResult, compute_rms_and_zcr

__all__ = [
    "AdaptiveVAD",
    "EndpointDecision",
    "EndpointState",
    "FakeStreamingSTT",
    "LocalWhisperSTT",
    "OpenAIWhisperSTT",
    "STTResult",
    "UtteranceTracker",
    "VADConfig",
    "VADFrameResult",
    "compute_rms_and_zcr",
    "pcm16_to_wav_bytes",
]
