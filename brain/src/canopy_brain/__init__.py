"""Canopy Brain v2.0 — Verified, Model-Agnostic, Multilingual Voice & Screen Agent Engine."""

__version__ = "2.0.0"

from .commands import Command, CommandKind, CommandStreamGuard, parse_command, parse_commands
from .decider import Decision, DecisionEngine, DecisionKind
from .instant import InstantMatch, match_instant_command
from .live import LiveConfig, LiveSession, LiveState
from .protocol import (
    BinaryFrame,
    Envelope,
    ExecutionMode,
    MediaKind,
    decode_media_frame,
    encode_media_frame,
    make_owner_proof,
    verify_owner_proof,
)
from .providers import BudgetGuard, ModelResponse, ModelRouter, ProviderSpec, parse_provider_spec
from .routines import Routine, RoutineEngine, RoutineStep
from .safety import (
    DispatchPermit,
    PermitIssuer,
    PrivacyAuditEntry,
    PrivacyShield,
    RiskAssessment,
    SafetyDecision,
    SafetyGate,
)
from .telemetry import ClockSample, TelemetryRecorder

__all__ = [
    "__version__",
    "BinaryFrame",
    "BudgetGuard",
    "ClockSample",
    "Command",
    "CommandKind",
    "CommandStreamGuard",
    "Decision",
    "DecisionEngine",
    "DecisionKind",
    "DispatchPermit",
    "Envelope",
    "ExecutionMode",
    "InstantMatch",
    "LiveConfig",
    "LiveSession",
    "LiveState",
    "MediaKind",
    "ModelResponse",
    "ModelRouter",
    "PermitIssuer",
    "PrivacyAuditEntry",
    "PrivacyShield",
    "ProviderSpec",
    "RiskAssessment",
    "Routine",
    "RoutineEngine",
    "RoutineStep",
    "SafetyDecision",
    "SafetyGate",
    "TelemetryRecorder",
    "decode_media_frame",
    "encode_media_frame",
    "make_owner_proof",
    "match_instant_command",
    "parse_command",
    "parse_commands",
    "parse_provider_spec",
    "verify_owner_proof",
]
