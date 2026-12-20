"""Streaming audio pipeline: Adaptive VAD, semantic utterance endpointing, and multilingual STT."""

from .stt import (
    FakeStreamingSTT,
    LocalWhisperSTT,
    OpenAIWhisperSTT,
    STTResult,
    pcm16_to_wav_bytes,
)
from .whisper_server import WhisperCppServerSTT
from .utterance import EndpointDecision, EndpointState, UtteranceTracker
from .vad import (
    AdaptiveVAD,
    BargeInEvent,
    SpeechSegment,
    VADConfig,
    VADFrameResult,
    compute_frame_metrics,
    compute_rms_and_zcr,
)

__all__ = [
    "AdaptiveVAD",
    "BargeInEvent",
    "EndpointDecision",
    "EndpointState",
    "FakeStreamingSTT",
    "LocalWhisperSTT",
    "OpenAIWhisperSTT",
    "WhisperCppServerSTT",
    "STTResult",
    "SpeechSegment",
    "UtteranceTracker",
    "VADConfig",
    "VADFrameResult",
    "compute_frame_metrics",
    "compute_rms_and_zcr",
    "pcm16_to_wav_bytes",
]
