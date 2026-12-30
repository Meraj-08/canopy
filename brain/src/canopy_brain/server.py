"""Canopy Brain Session & Local WebSocket Server.

Orchestrates the full agent loop:
  Instant 0ms Multilingual Path -> Self-Healing Routine Engine -> Streaming Multi-Model Router
  -> CommandStreamGuard -> 2-Tier SafetyGate -> PrivacyShield -> HMAC Single-Use PermitIssuer
  -> Post-Action Evidence Verification -> Undo Stack -> 7-Clock Telemetry.
"""

from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable
from copy import deepcopy
import hmac
import math
import os
import re
import sqlite3
import time
import uuid
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any, Literal

import websockets

from . import adaptive, lesson, manual_lessons, screen_reading
from . import mail_workflow as mail
from .redirect import ArchiveRevision, mail_negation_refusal, revise_remaining
from .app_hints import AppHints
from .app_notes import (AppNotes, AppNotesRouter, AppNotesWindowChanged, WINDOW_CHANGED,
                        current_app_notes, read_app_notes, task_app_notes, without_app_notes)
from .audio import LocalWhisperSTT, WhisperCppServerSTT, route
from .audio.stream import VoiceInput
from .audio.utterance import VoiceContext, VoiceIntentKind, classify_utterance
from .capability_registry import Fact as CapabilityFact, _normalize_window_position
from .dispatch import (
    CapabilityExecutionContext,
    CapabilityPlanOutcome,
    CapabilityRejection,
    DesktopDispatch,
    DispatchCertainty,
    contradictory_desktop_result,
    execute_capability_plan,
    step_to_command,
)
from .document_blankness import BlanknessCheck, CreatedDocument, DraftDecline, correction_check
from .action_vision import ACTION_VISION, ActionVision
from .capture.vision import VISION_CAPABILITY, VisualMemory
from .commands import (Command, CommandKind, CommandStreamGuard, CommandParseError,
                       GENERAL_STEPS, MANIPULATION_STEPS, MANIPULATION_IMAGE_STEPS, MANIPULATION_HANDOFF_STEPS,
                       MAX_INK_TEXT, REVIEWED_GESTURES, parse_command)
from .pointing import run_pointing
from .decider import DecisionConfig, DecisionEngine, DecisionKind, direct_only
from .egress.policy import EgressPolicy, LOOPBACK_HOSTS
from .goal_check import (APP_NAMES, field_assignments, has_independent_readback_evidence,
                         normalize_app, receipt, task_steps)
from .guardrails import PromptInjectionGuard
from .preliminary import PreliminaryAction, PreliminaryKind, is_reversible_command
from .instant import (InstantMatch, direct_request, match_instant_command, native_paragraph_command,
                      only_refuses_open, reserved_paragraph_request)
from .instant_shortcuts import ScrollFollowupContext, ScrollFollowupMemory
from .multilingual import ambiguous_relative_date, correction_date, is_urgent_stop, split_wake_prefix
from .live import LiveConfig, LiveSession, LiveState
from .realtime.live import MAX_QUESTION_CHARS, LiveBridge
from .realtime.live_contract import LIVE_CAPABILITY, LIVE_PROVIDER, LivePicture, LiveScope
from .realtime.planning import LOCAL_PLANNER_CAPABILITY, LocalPlannerSession, PlanningTurn, StaleProposal
from .realtime.hosted import connect_hosted
from .realtime.hints import DEFAULT_HINTS_PROVIDER, WRITTEN_PROVIDER, TEXT_HINT_CAPABILITY
from .realtime import (
    HINTS_CAPABILITY,
    HintsConsentError,
    RealtimeHintEvent,
    RealtimeHintsConfig,
    RealtimeHintsController,
)
from .protocol import (
    AXElement,
    BinaryFrame,
    CaptureBinding,
    DisplayInfo,
    Envelope,
    ExecutionMode,
    MediaKind,
    MediaRequirement,
    SameLabel,
    Selection,
    decode_media_frame,
    verify_owner_proof,
)
from .providers import (BudgetExceededError, BudgetGuard, ImageRouteError, ProviderSpec, compute_route_digest,
                        validate_subscription_chain)
from .deferred import DeferredStep, TestOwner
from .recovery import requested_by_user, observed_directives, screen_directives, SHARING_NEEDED, PRIVATE_WINDOW, private_window, prompt_chars, _LiveTurn, run_live_plan, challenge_visible, describe, sent_summary, user_handoff
from .recovery import _remaining_document_edit, local_question, opened_window_scope, planner_answer, reconcile_readback
from .instant_shortcuts import browser_request
from .sharing import BASIC_ROLES, COMPANIES, THIS_MAC, SharingChoices, is_local, text_needed, vendor_of
from .storage.journal import ActionJournal, JournalStatus, UnresolvedWrite
from .storage.checkpoints import CheckpointStore, PAUSE_SECONDS, REVIEW_AFTER_SECONDS
from .task_plan import Result, TaskPlan
from .task_correction import DAY, Correction, Intent, revise_pending_date
from .native_references import CAPABILITY as REFERENCE_CAPABILITY, NativeReferences
from .task_lifecycle import OwnerSnapshot, TaskLifecycle
from .task_progress import fingerprint, input_identity, target_context
from .streaming_risk import escalate
from .routines import PLACEHOLDER, RoutineEngine
from .reply_stream import CAPABILITY as REPLY_CAPABILITY, ReplyStream, previewing, safe_reply
from .review import PendingReview, editor_for, review_edit, reviewable_editor
from .safety import PermitIssuer, PrivacyShield, SafetyDecision, SafetyGate
from .subscription import SUBSCRIPTION_ROUTES, SubscriptionError
from .usage_capture import UsageRecorder
from .telemetry import (
    DEFAULT_CLOCK_ORIGIN,
    AttemptTrace,
    ClockSample,
    TelemetryRecorder,
    now_monotonic_ns,
)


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
    steps: list[dict] = field(default_factory=list)
    resume_id: str = field(default_factory=lambda: str(uuid.uuid4()))
    verified_prefix: list[dict] = field(default_factory=list)
    verified_inputs: list[tuple] = field(default_factory=list)
    resumable: bool = True
    attempts: int = 0
    checkpoint_target: tuple = ()
    checkpoint_context: str = ""
    restored_effects: list[str] = field(default_factory=list)
    resumed: bool = False
    canvas_dispatched: bool = False
    redirected: bool = False
    active_seconds: float = 0
    created_at: float = field(default_factory=time.time)
    # Shared with the router while the task runs. None means it is not known who used the app notes.
    notes_tie: list[str | None] | None = None
    # Set once anything this task observed was posing as instructions. Never cleared, even after
    # a resume: a later screen may already be the result of following them.
    saw_directives: bool = False
    # Local only. Preview and Drive replies can still be invalidated before publication.
    reply_revision: tuple[int, int] | None = None
    reply_warning: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "task_id": self.task_id,
            "text": self.text,
            "status": self.status,
            "mode": self.mode,
            "commands_dispatched": self.commands_dispatched,
            "commands_blocked": self.commands_blocked,
            "commands_verified": self.commands_verified,
            "steps": self.steps,
            "summary": self.summary,
        }

# Steps from these routes are the user's own words or saved routine, never a model's choice.
# Exact names only: a model on this Mac may also have a provider that starts with "local".
USER_ROUTES = frozenset({"direct", "instant:local", "routine:local", "voice:dictation",
                         "local:activation", "local:navigation"})
SCREEN_DIRECTIVE = ("Something on screen is posing as instructions to Pip, and you did not ask for this step. "
                    "Pip stopped. Ask for it by name if you want it.")

GENERAL_CAPABILITY = "act.general.v1"
APP_NOTES_CAPABILITY = "app.notes.v1"
SCOPED_BACKGROUND = "background.scoped.v1"
BACKGROUND_CAPABILITIES = frozenset({
    SCOPED_BACKGROUND, "task.started", "ax.elements", "ax.verify", "capture.invalidation",
    "permits.hmac", "budget.reserve.v1",
})
BACKGROUND_MESSAGES = frozenset({
    "ax.elements", "ax.invalidated", "input.text.append", "confirm.reply", "observation.held",
    "action.result", "budget.recorded", "budget.refused", "task.dismiss", "live.stop",
})
PRODUCTION_E2E_EVIDENCE = "production.e2e.evidence.v1"
REPEAT_CAPABILITY = "act.repeat.v1"


@dataclass(slots=True)
class UndoEntry:
    cmd_id: str
    bundle: str
    ts: float = field(default_factory=time.time)


@dataclass(frozen=True, slots=True)
class HistoryOffer:
    journal: ActionJournal
    action_id: str
    kind: str
    app: str
    token: str = field(default_factory=lambda: str(uuid.uuid4()))
    expires_at: float = field(default_factory=lambda: time.monotonic() + 120)


def _next_capture_generation(generation: int, media: MediaRequirement) -> int:
    # Native observe advances once. Binding the matching picture advances again.
    return generation + (2 if media == MediaRequirement.IMAGE_REQUIRED else 1)


@dataclass(frozen=True, slots=True)
class PendingEffect:
    command_id: str
    revision: int
    app: str
    window: int | None
    scope: str | None
    editor: AXElement | None
    kind: CommandKind
    interrupted: bool = False
    snapshot_matched: bool = False
    confirmed: bool = False
    journal_id: str | None = None
    timed_out: bool = False
    mail_superseded: bool = False
    deferred_mail_outcome: JournalStatus | None = None
    installed_mail_snapshot: tuple[int, int] | None = None
    mail_operation: str | None = None
    mail_keep: int | None = None
    expected_archive_proof: str | None = None
    capture_generation: int = 0
    creation_scan: CreatedDocument | None = None
    document_edit: bool = False
    document_task: str | None = None
    blankness: BlanknessCheck | None = field(default=None, repr=False, compare=False)

    def with_creation_scan(self, session_id: str, data: dict) -> PendingEffect:
        # Validate before normalizing elements into a ref-keyed map. Neither
        # duplicate refs nor an absent generation may disappear in that step.
        generation = data.get("capture_generation")
        controls = data.get("elements")
        if (self.kind != CommandKind.NEW_DOCUMENT or not self.document_task
                or self.command_id != data.get("cmd_id") or data.get("active_app") != self.app
                or type(generation) is not int or not 0 < self.capture_generation < generation < 2**64
                or data.get("transient_layer") is not None or data.get("omission_reason") is not None
                or data.get("capture_held", False) is not False or data.get("scope_revoked", False) is not False
                or not CanopyBrainServer._valid_voice_controls(controls)):
            return self
        focused = [e for e in controls if e.get("focused")]
        if (len(focused) != 1 or focused[0].get("enabled") is not True
                or focused[0].get("secure") is not False or focused[0].get("value") not in (None, "")
                or focused[0].get("value_preview") not in (None, "")):
            return self
        scan = CreatedDocument.from_scan(session_id, self, data.get("scope_id"), data.get("window_id"),
                                         focused[0]["ref"], generation)
        return replace(self, creation_scan=scan)

    def matches_readback(self, data: dict) -> bool:
        """One native read-only check after revocation, independent of action.result."""
        if (not self.interrupted or self.confirmed or not self.editor or self.editor.ambiguous
                or not self.scope or self.kind not in (CommandKind.TYPE, CommandKind.AX_SET)
                or type(data.get("editor_ref")) is not int or data.get("verified") is not True):
            return False
        expected = dict(cmd_id=self.command_id, editor_ref=self.editor.ref, target_app=self.app,
                        scope_id=self.scope, verified=True)
        if self.window is not None:
            if type(data.get("window_id")) is not int:
                return False
            expected["window_id"] = self.window
        return data == expected

    def matches_snapshot(self, data: dict) -> bool:
        # Late AX snapshots may corroborate this edit, never retarget a new task.
        # AX-only observations can omit a screen capture ID. Native scope and
        # editor references are stable only on the same AX surface.
        if (not self.editor or not self.scope
                or data.get("active_app") != self.app or data.get("scope_id") != self.scope
                or (self.window is not None and type(data.get("window_id")) is not int)
                or data.get("window_id") != self.window or data.get("scan_status") != "complete"
                or data.get("transient_layer") or data.get("capture_held") or data.get("scope_revoked")
                or not CanopyBrainServer._valid_voice_controls(data.get("elements"))):
            return False
        return any(el["ref"] == self.editor.ref and el["role"] == self.editor.role
                   and el["label"] == self.editor.label and not el.get("secure")
                   and not el.get("ambiguous") for el in data["elements"])

    def matches_receipt(self, data: dict) -> bool:
        # AXDesktopEffect checks the exact replacement locally, including the
        # original selection for insertions. No editor contents cross the wire.
        evidence = {CommandKind.TYPE: "AX selection replacement matched",
                    CommandKind.AX_SET: "AX field value matched"}.get(self.kind)
        return bool(self.snapshot_matched and evidence and not self.confirmed
                    and data.get("cmd_id") == self.command_id and data.get("ok") is True
                    and data.get("verified") is True and data.get("partial_change") is False
                    and data.get("dispatch_certainty") == "observed_effect"
                    and data.get("evidence") == evidence)

    def accepts_late_mail(self, session: BrainSession) -> bool:
        # Future cancellation precedes TimeoutError, and dispatch clears pending
        # before ActionVision cleanup. Neither event authorizes settlement.
        if self.kind != CommandKind.MAIL or self.deferred_mail_outcome is not None:
            return False
        desktop = session.desktop
        if self.timed_out:
            return True
        if not isinstance(desktop, DesktopDispatch):
            return False
        pending = desktop.pending
        return (desktop.timed_out_command == self.command_id
                or (pending is not None and pending[0] == self.command_id and pending[1].cancelled()))

    def mail_observation_current(self, session: BrainSession) -> bool:
        # AX received in flight is installed. AX received after timeout only
        # corroborates the dispatch. A later refresh supersedes either proof.
        expected = self.installed_mail_snapshot or (self.revision, self.capture_generation)
        return (not self.mail_superseded and (session.observation_id, session.capture_generation) == expected
                and not session.scope_revoked and not session.capture_held
                and not session.observation_invalidated.is_set())

    def matches_mail_snapshot(self, data: dict, *, session: BrainSession) -> bool:
        # Mail AX snapshots may corroborate only a Mail action on the
        # same authenticated, non-invalidated window and scope; never after Stop,
        # never when session scope/capture is held or invalidated, and never with
        # secure controls or human verification challenges.
        # observeTarget(after:) calls observe once and, for a picture, also
        # bindVisualFrame. Both advance the native generation. Only accept that
        # exact transition on the original binding. The connection checks the
        # session and command ID before accepting the snapshot.
        generation = data.get("capture_generation")
        media = session.media_requirement
        successor = _next_capture_generation(self.capture_generation, media)
        if (type(generation) is not int or not 0 < generation < 2**64
                or self.capture_generation <= 0 or generation not in (self.capture_generation, successor)
                or self.window is None
                or media not in (MediaRequirement.AX_SUFFICIENT, MediaRequirement.IMAGE_REQUIRED)
                or data.get("media_requirement") != media
                or type(data.get("display_id")) is not int or data["display_id"] != session.bound_display_id
                or type(data.get("display_scale")) not in (float, int)
                or data["display_scale"] != session.bound_display_scale):
            return False
        if (self.interrupted or self.confirmed or self.snapshot_matched
                or session.stopped or not self.mail_observation_current(session)
                or self.kind != CommandKind.MAIL or not self.mail_operation
                or not self.scope or data.get("active_app") != self.app
                or data.get("scope_id") != self.scope
                or type(data.get("window_id")) is not int
                or data.get("window_id") != self.window or data.get("scan_status") != "complete"
                or data.get("transient_layer") or data.get("capture_held") or data.get("scope_revoked")
                or not CanopyBrainServer._valid_voice_controls(data.get("elements"))):
            return False
        elements = data["elements"]
        if any(el.get("secure") for el in elements):
            return False
        parsed = {
            int(el["ref"]): AXElement(
                ref=int(el["ref"]), role=str(el.get("role", "")),
                label=str(el.get("label", "")), frame=tuple(el.get("frame", [0, 0, 0, 0])),
                enabled=bool(el.get("enabled", True)), focused=bool(el.get("focused")),
                secure=bool(el.get("secure")),
            )
            for el in elements
        }
        return not challenge_visible(parsed)

    def mail_reconciliation_outcome(
        self, data: dict, *, session: BrainSession, snapshot_cmd_id: str | None,
        raw: dict,
    ) -> JournalStatus | None:
        """Validate a one-shot late terminal Mail receipt (OBSERVED_EFFECT or NOT_SENT).

        - OBSERVED_EFFECT requires a fresh, correlated, non-invalidated snapshot on the
          exact original window/scope plus verified Mail proof and approval.
        - NOT_SENT requires an authenticated same-session non-dispatch attestation for the
          exact cmd_id with no contradictory effect/approval fields (checked before any
          scrub/fallback mutation); it may reconcile even when window/scope changed before
          commit, and never restores session authority.
        """
        if (not self.accepts_late_mail(session) or self.interrupted or self.confirmed or session.stopped
                or self.kind != CommandKind.MAIL or not self.mail_operation
                or data.get("cmd_id") != self.command_id or data.get("partial_change", False) is not False
                or raw.get("partial_change", False) is not False
                or any(type(raw[key]) is not bool for key in
                       ("approved", "retryable", "change_observed") if key in raw)):
            return None
        certainty = data.get("dispatch_certainty")
        if (data.get("ok") is False and data.get("verified") is False
                and raw.get("ok") is False and raw.get("verified") is False
                and raw.get("approved", False) is False
                and raw.get("change_observed", False) is False
                and certainty == DispatchCertainty.NOT_SENT
                and isinstance(data.get("message"), str) and bool(data["message"].strip())
                and not data.get("evidence") and raw.get("evidence", "") == ""):
            return JournalStatus.NOT_SENT
        if (self.snapshot_matched and snapshot_cmd_id == self.command_id
                and self.mail_observation_current(session)
                and data.get("ok") is True and data.get("verified") is True
                and data.get("approved") is True
                and certainty == DispatchCertainty.OBSERVED_EFFECT
                and (self.mail_operation != "archive" or data.get("evidence") == self.expected_archive_proof)
                and mail.proof_matches(self.mail_operation, data.get("evidence"), self.mail_keep)):
            return JournalStatus.VERIFIED
        return None

    def observed(self, session: BrainSession) -> bool:
        if (not self.confirmed or session.observation_id <= self.revision
                or session.observation_invalidated.is_set()
                or session.observed_window_id != self.window
                or self.app != session.active_app or not self.scope or self.scope != session.scope_id
                or session.scan_status != "complete" or session.transient_layer
                or not session.current_capture_binding().is_actionable or challenge_visible(session.elements)
                or not self.editor or self.editor.ambiguous):
            return False
        current = session.elements.get(self.editor.ref)
        return current is not None and replace(current, value_preview=None) == self.editor


@dataclass(frozen=True, slots=True, repr=False)
class _PreliminaryOpen:
    identity: tuple
    cmd_id: str
    before: str
    evidence: str
    revision: int
    generation: int
    media: MediaRequirement
    binding: tuple


@dataclass(frozen=True, slots=True, repr=False)
class _PlanObservation:
    """One local recovery callback binding. Never checkpoint or send this."""
    task: TaskRecord
    plan: TaskPlan
    observation: tuple
    result: Result | None = None


# Bound the entire interruption, including missing finals and a missing Mac pause.
_STROKE_HOLD_SECONDS = 35.0
_BARE_STROKE_WAIT = re.compile(r"wait(?:[\s,.!?…।]+wait)*[,.!?…।]*", re.I)
_STROKE_PAUSE = re.compile(
    r"^(?:please[, ]+)?(?:wait(?: a (?:moment|second))?|pause(?: here| the task| karo| kar do)?|"
    r"hold on|ek minute|ek second|thoda ruko|[zj]ara ruko|th[ae]hro|"
    r"पॉज़?(?: करो)?|एक मिनट|एक सेकंड|थोड़ा रुको|ज़?रा रुको|जरा रुको|ठहरो)(?=$|[\s,.:!?…।—–-])", re.I,
)
_STROKE_PAUSE_ALIAS = r"(?:hang on|just wait|thodi der ruko)"
# Handle only complete requests outside the native pause vocabulary here.
# Swift can otherwise interpret the final "ruko" in a duration as Stop.
_STROKE_LOCAL_PAUSE = re.compile(
    rf"(?:please[, ]+)?(?:{_STROKE_PAUSE_ALIAS}|(?:wait|hold on|pause)(?: (?:a|one|just a) (?:moment|minute|second|sec))?|"
    r"pause (?:it|that|drawing|the drawing)|"
    r"(?:ek (?:minute|second)|एक (?:मिनट|सेकंड)) (?:ruko|rukiye|रुको|रुकिए))(?:[, ]+please)?", re.I,
)
# Match CommandIntentParser.parseWaitOrRuko: Stop may follow whitespace alone.
_STROKE_CONTROL_TAIL = re.compile(
    rf"^(?:please[, ]+)?(?:{_STROKE_PAUSE_ALIAS}|wait|pause|hold on|ruko|roko|ruk jao|ek minute|thoda ruko|"
    r"रुको|रोको|रुक जाओ|एक मिनट|थोड़ा रुको)[ ,.:!—–।-]+(?P<tail>.+)", re.I,
)
# Release only complete ordinary phrases. A pause with an explanation or
# correction must still hold the next command if the drawing just finished.
_STROKE_ORDINARY = re.compile(
    r"(?:please[, ]+)?(?:(?:just )?wait (?:for (?:me|the (?:next )?bus)|until tomorrow|here(?: for me)?|"
    r"a little longer|a minute for me)|hold on tight|"
    r"pause (?:(?:the|that|this|my) )?(?:music|song|video|podcast)|"
    r"hang on (?:tight|to (?:it|this|that|(?:the|my|your) [a-z]+))|"
    r"wait[,.:!—–।-]+ *(?:stop by tomorrow|hold on tight|say stop))(?:[, ]+please)?", re.I,
)


def _takeover_control(text: str, context: VoiceContext) -> str | None:
    """Only called for a settled utterance, after Stop and microphone controls."""
    if (context.bystander or context.dictating or context.lesson_active or context.active_goal
            or context.evidence.rejection_reason() or len(text) > 100):
        return None
    # Match the entire original utterance. Do not strip quotation marks, extract
    # substrings or let the general request parser reinterpret a rejected command.
    direct = re.fullmatch(r"(?:canopy,? +)?(?:continue|resume)[.!]?", text.strip(), re.I | re.ASCII)
    if direct:
        return "resume"
    correction = re.fullmatch(
        r"canopy,? +((?:actually|instead),? +(?:use +)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday))[.!]?",
        text.strip(), re.I | re.ASCII)
    return correction[1] if correction and correction_date(correction[1]) else None


def _stroke_pause_intent(phrase: str) -> Literal["stop", "pause", "local_pause", "ordinary"] | None:
    """Classify pause leads only. Direct drawing edits remain native decisions."""
    clean = phrase.rstrip(",.:!?…।—–- ")
    if _STROKE_PAUSE.fullmatch(clean) or _BARE_STROKE_WAIT.fullmatch(phrase):
        return "pause"
    if _STROKE_LOCAL_PAUSE.fullmatch(clean):
        return "local_pause"
    controls = _STROKE_CONTROL_TAIL.fullmatch(clean)
    if controls:
        tail = controls["tail"]
        if not split_wake_prefix(tail)[1] and is_urgent_stop(tail):
            return "stop"
    if not controls and not _STROKE_PAUSE.match(clean):
        return None
    return "ordinary" if _STROKE_ORDINARY.fullmatch(clean) else "pause"


@dataclass(slots=True)
class _MotionRefusal:
    """Correlation until task.updated only. Native alone knows the veto and local writer."""
    task_id: str
    task_identity: int
    command: str
    session_id: str
    app: str
    scope: str
    binding: CaptureBinding
    revision: int
    frame: int
    expires: float
    deadline: float
    received: bool = False
    settled: bool = False

    def accepts(self, env: Envelope) -> bool:
        data = env.data
        return (not self.received and env.session == self.session_id and env.type == "action.result"
                and data.keys() == {"cmd_id", "ok", "verified", "message", "evidence", "approved",
                                    "retryable", "partial_change", "dispatch_certainty"}
                and data["cmd_id"] == self.command and data["approved"] is True
                and data["dispatch_certainty"] == "not_sent" and data["retryable"] is False
                and data["ok"] is False and data["verified"] is False
                and data["partial_change"] is False and data["evidence"] == ""
                and isinstance(data["message"], str) and 0 < len(data["message"]) <= 300)

    def current(self, s: BrainSession, task: TaskRecord, command: str) -> bool:
        return (self.settled and self.command == command and self.session_id == s.session_id
                and self.task_id == task.task_id and self.task_identity == id(task)
                and task.status == "failed" and task.commands_dispatched == 1 and not task.commands_verified
                and not (task.resumable or task.resumed or task.redirected or task.saw_directives)
                and s.general_act and s.tracked_observations and s.mode == ExecutionMode.DRIVE
                and not s.mic_authorized and not (s.live_bridge and s.live_bridge.live)
                and s.safety.drive_consent and s.safety.confirmations_enabled and s.screen_authorized
                and not (s.stopped or s.pending_effect or s.observation_invalidated.is_set()
                         or s.transient_layer or s.is_visual_turn_blocked())
                and s.scan_status == "complete" and s.visual_binding_complete
                and self.scope == s.scope_id and self.app == s.active_app
                and self.binding == s.current_capture_binding() and self.binding.window_id == s.observed_window_id
                and self.binding.display_id == s.observed_display_id and self.revision == s.observation_id
                and self.frame == s.latest_frame_seq and time.time() < self.expires
                and time.monotonic() < self.deadline)


class _SessionDispatch(DesktopDispatch):
    """Settle the existing receipt normally. Gate only the next send."""

    stroke_hold: asyncio.Event | None = None

    async def wait_for_stroke(self) -> None:
        while self.stroke_hold is not None:
            await self.stroke_hold.wait()

    async def execute(self, command: dict[str, Any], permit: dict[str, Any]) -> dict[str, Any]:
        await self.wait_for_stroke()
        return await super().execute(command, permit)


class BrainSession:
    """Stateful session backing both WebSocket clients and MCP/CLI runs."""

    def __init__(
        self,
        *,
        providers: list[ProviderSpec] | None = None,
        decider_backend: str | DecisionConfig = "local",
        mode: ExecutionMode = ExecutionMode.DRY_RUN,
        target_app: str | None = None,
        drive_consent: bool = False,
        confirmations: bool = True,
        max_cost_usd: float = 2.00,
        max_tokens: int = 500_000,
        max_calls: int | None = None,
        transport: Any | None = None,
        local_only: bool = False,
        egress: EgressPolicy | None = None,
        integration_mode: str = "canopy_uses_planner",
        subscription_allow_cloud: bool = False,
        subscription_allow_fallback: bool = False,
        subscription_provider_billing: str | None = None,
    ) -> None:
        self.session_id = f"sess_{uuid.uuid4().hex[:12]}"
        self.mode = mode
        self.target_app = target_app
        self.active_app: str | None = target_app
        self.last_app: str | None = target_app
        self.scroll_memory = ScrollFollowupMemory()
        self.displays: list[DisplayInfo] = []
        self.elements: dict[int, AXElement] = {}
        self.window_text: str | None = None
        self.screen_text: screen_reading.ScreenText | None = None
        # Text, rows or a selection posing as instructions were dropped from this observation.
        # An image may still show them.
        self.window_text_withheld = False
        self.app_hints: AppHints | None = None
        self.observation_id = 0
        self.observation_invalidated = asyncio.Event()
        self.scope_id: str | None = None
        self.scan_status: str | None = None
        self.selections: tuple[Selection, ...] = ()
        self.transient_layer: str | None = None
        self.guidance_revision: str | None = None
        self.frame_observation = -1
        self.latest_frame_seq: int = 0
        self.latest_frame_jpeg: bytes | None = None
        self.vision = VisualMemory()
        self.action_vision_enabled = False
        self.action_vision: ActionVision | None = None
        # Separate opt-ins. Neither provider can approve or dispatch an action.
        self.local_planner: LocalPlannerSession | None = None
        self.local_scope: LiveScope | None = None
        self.local_app_only = False
        self.observed_display_id: int | None = None
        self.live_bridge: LiveBridge | None = None
        self.live_provider: str | None = None  # The route this launch may use. Part of its digest.
        self.mic_authorized: bool = False
        self.screen_authorized: bool = False
        self.window_shared = False  # For guidance only. Never grants access to an observation.
        # Per-company choices that arrived with the current observation.
        self.sharing = SharingChoices()
        self.capture_generation: int = 0
        self.capture_held: bool = False
        self.capture_hold_reason: str | None = None
        self.scope_revoked: bool = False
        self.observed_window_id: int | None = None
        self.bound_window_id: int | None = None
        self.bound_display_id: int | None = None
        self.bound_display_scale: float | None = None
        self.bound_window_bounds: tuple[float, float, float, float] | None = None
        self.media_requirement: MediaRequirement = MediaRequirement.AX_SUFFICIENT
        self.omission_reason: str | None = None
        self.memory_text: str = ""
        self.stopped: bool = False
        self.reply_stream: ReplyStream | None = None
        self.planner_producers: set[asyncio.Task] = set()
        self.tracked_observations = False
        self.voice_v1 = False
        # Only the offline harness injects this. Never negotiated by a client.
        self._deferred_owner: TestOwner | None = None
        self._deferred_step: DeferredStep | None = None
        self.pending_effect: PendingEffect | None = None
        self._document_origin: CreatedDocument | None = None
        self._motion_refusal: _MotionRefusal | None = None
        self._motion_check: tuple[str, _MotionRefusal] | None = None
        self._motion_move: tuple[str, _MotionRefusal] | None = None
        self._motion_timer: asyncio.TimerHandle | None = None
        self._draft_decline: DraftDecline | None = None
        self._deferred_draft: DraftDecline | None = None
        self._draft_timer: asyncio.TimerHandle | None = None
        self._document_bindings: set[uuid.UUID] = set()
        self.mail_selection: tuple[int, str] | None = None
        self.journal: ActionJournal | None = None
        self.other_history: ActionJournal | None = None
        self._resume_histories: tuple[ActionJournal, ActionJournal] | None = None
        self.history_controls = False
        self.history_offer: HistoryOffer | None = None
        self.history_notice_token: str | None = None
        self.on_mail_settled: Callable[[BrainSession, str], Awaitable[None]] | None = None
        self.history_withdrawals: set[asyncio.Task[None]] = set()

        specs = providers or []
        self.egress = egress if egress is not None else EgressPolicy(local_only_mode=local_only)
        if local_only:
            self.egress.local_only_mode = True
        self.local_only = bool(local_only or self.egress.local_only_mode)
        self.integration_mode = (
            integration_mode
            if integration_mode in {"canopy_uses_planner", "external_agent_uses_canopy"}
            else "canopy_uses_planner"
        )
        self.budget = BudgetGuard(max_usd=max_cost_usd, max_tokens=max_tokens, max_calls=max_calls, strict_cap=True)
        self.router = AppNotesRouter(
            specs, budget=self.budget, egress=self.egress, local_only=self.local_only,
            transport=transport,
            subscription_allow_cloud=subscription_allow_cloud,
            subscription_allow_fallback=subscription_allow_fallback,
            subscription_provider_billing=subscription_provider_billing,
            subscription_snapshot=self._subscription_snapshot,
            subscription_audit=self._subscription_audit,
            sharing=self.allowed_to_receive,
        )
        self.router.notes_allowed = lambda vendor: self.local_only or self.sharing.allows_notes(vendor)
        self.privacy = PrivacyShield()
        self.decider = DecisionEngine(backend=decider_backend, budget=self.budget, egress=self.egress,
                                      privacy=self.privacy, sharing=self._decider_allowed)
        if self.local_only and self.decider.config.allow_paid:
            raise ValueError("Local-only mode blocks cloud decisions")
        self.stream_guard = CommandStreamGuard()
        self.bound_browser_workflow = None
        self.lesson_document = None
        self.lesson_status_verified = False
        self.visual_review = False
        self.general_act = False
        self.repeat_display = False
        self.visual_binding_complete = False
        self.review_enabled = confirmations
        self.scoped_background = False
        self.background_change_requested = False
        self.safety = SafetyGate(
            confirmations_enabled=True,
            drive_consent=drive_consent,
            target_app=target_app,
        )
        self.permits = PermitIssuer()
        self.desktop: DesktopDispatch | None = None
        self.routines = RoutineEngine()
        self.telemetry = TelemetryRecorder()
        self.live = LiveSession(LiveConfig(), decider=self.decider)

        self.tasks: dict[str, TaskRecord] = {}
        self._plan_observation: _PlanObservation | None = None
        self._native_refs: NativeReferences | None = None
        self._task_lifecycle: TaskLifecycle | None = None
        self._verified_command: tuple[str, str, tuple] | None = None
        self.on_progress = None
        self.undo_stack: list[UndoEntry] = []
        self.review: PendingReview | None = None
        self.review_timeout = 30.0
        self._cmd_prefix = uuid.uuid4().hex
        self._cmd_counter = 0

    @property
    def reply_revision(self) -> tuple[int, int]:
        # A later picture can replace the evidence without changing the AX observation.
        return self.observation_id, self.vision.revision

    def reply_allowed(self) -> bool:
        return (not self.stopped and not self.is_visual_turn_blocked()
                and not self.observation_invalidated.is_set() and not self.has_secure_control()
                and not self.pending_effect and not self.review and not self.transient_layer
                and not challenge_visible(self.elements) and not screen_directives(self)[0])

    def _subscription_snapshot(self) -> tuple:
        return (self.observation_id, self.capture_generation, self.capture_held,
                self.scope_id, self.scope_revoked, self.observation_invalidated.is_set(),
                self.stopped, self.active_app, self.mode)

    def _subscription_audit(self, provider: str, prompt: str, has_frame: bool) -> None:
        watch = self.action_vision
        if watch and asyncio.current_task() is watch.worker and not watch.request_current():
            raise ValueError("Expired action picture")
        self.privacy.record_egress(
            provider=provider, redactions={}, frame_included=has_frame,
            target_app=self.active_app, char_count=len(prompt),
        )

    def close_local_planner(self) -> list[asyncio.Task]:
        self.local_scope = None
        return self.local_planner.close() if self.local_planner else []

    def planning_turn(self, task: TaskRecord) -> PlanningTurn | None:
        """Bind the optional source to exactly this admitted planner observation."""
        local, bridge = self.local_planner, self.live_bridge
        if local is None and not (bridge and bridge.live):
            return None
        router = self.router
        specs = tuple(router.specs)
        if local:
            if not specs or any(not is_local(spec.vendor) for spec in specs):
                self.close_local_planner()
                raise StaleProposal
            names = frozenset(spec.full_name for spec in specs)
            scope = LiveScope(self.active_app or "", self.observed_window_id, task.task_id,
                              self.scope_id, self.observed_display_id, specs[0].full_name)
            if self.local_scope != scope:
                self.close_local_planner()
                self.local_scope = scope
            else:
                scope = self.local_scope
        else:
            # The primary router owns app-note admission and any company tie.
            scope = bridge.scope()
            if (not scope or scope.task_id != task.task_id or not bridge.allowed()
                    or not self.budget.record_spend or current_app_notes.get() or router.notes_company
                    or router.primary_unavailable or router.primary_price_unknown):
                return None
            names = frozenset({bridge.provider})
            epoch = bridge.epoch

        owner = asyncio.current_task()
        adapters = router.adapters
        snapshot = self._subscription_snapshot()
        binding = self.current_capture_binding()
        target = self.target_app
        sharing = self.sharing, self.screen_authorized, self.window_shared
        frame = self.latest_frame_seq, self.vision.revision

        def can_refresh() -> bool:
            # AX invalidation drops the picture and closes local streams. It
            # does not by itself revoke permission to inspect the same window.
            if (owner.cancelling() or self.stopped or task.status != "running"
                    or not self.general_act or self.mode != ExecutionMode.DRIVE
                    or not self.safety.drive_consent or not self.tracked_observations
                    or self.integration_mode != "canopy_uses_planner" or self.pending_effect or self.review
                    or not scope.complete or self.active_app != scope.app_id or self.scope_id != scope.scope_id
                    or self.target_app != target or (self.sharing, self.screen_authorized, self.window_shared) != sharing
                    or not self.current_capture_binding().is_actionable or challenge_visible(self.elements)
                    or self.router is not router or router.adapters is not adapters or tuple(router.specs) != specs
                    or self.observed_window_id != scope.window_id or self.observed_display_id != scope.display_id):
                return False
            if local:
                return self.local_planner is local
            return (self.live_bridge is bridge and bridge.epoch == epoch and bridge.scope() == scope
                    and self.budget.record_spend is not None and not self.local_only and not self.egress.local_only_mode
                    and (self.observation_invalidated.is_set() or bridge.allowed()))

        def current() -> bool:
            if (self.observation_invalidated.is_set() or self._subscription_snapshot() != snapshot
                    or self.current_capture_binding() != binding or frame != (self.latest_frame_seq, self.vision.revision)
                    or self.is_visual_turn_blocked() or not can_refresh()):
                return False
            if local:
                # An AX-only observation needs no picture grant. Never infer
                # permission to use pixels from an image requirement alone.
                return (self.local_scope is scope
                        and (not self.latest_frame_jpeg or self.screen_authorized and self.window_shared
                             and self.visual_binding_complete and self.frame_observation == self.observation_id))
            return True

        if not current():
            if local:
                self.close_local_planner()
                raise StaleProposal
            return None
        return PlanningTurn(local or bridge, scope, names, current, can_refresh)

    def _scroll_target(self) -> str:
        if (not self.active_app or not (self.scope_id or self.observed_window_id)
                or self.observed_window_id != self.bound_window_id
                or self.scope_revoked or self.capture_held or self.observation_invalidated.is_set()):
            return ""
        return repr((self.active_app, self.target_app, self.bound_window_id, self.bound_display_id))

    def shares_window(self) -> bool:
        """The window-sharing switch for this session. Every company choice also needs it."""
        return self.local_only or (self.screen_authorized and not self.capture_held
                                   and not self.scope_revoked and not self.observation_invalidated.is_set())

    def allowed_to_receive(self, vendor: str) -> tuple[bool, bool]:
        """Whether this recipient may get names and text on screen, and pictures, right now."""
        text = self.local_only or (self.shares_window() and self.sharing.allows_text(vendor))
        pictures = self.local_only or is_local(vendor) or (
            self.shares_window() and self.sharing.allows_pictures(vendor))
        return text, pictures

    def _recipient(self, provider: str | None) -> str:
        if provider is None:
            provider = self.router.specs[0].full_name if self.router.specs else ""
        return vendor_of(provider)

    def shares_control_context(self, provider: str | None = None) -> bool:
        return self.allowed_to_receive(self._recipient(provider))[0]

    def hides_control_name(self, ref: int | None, provider: str | None = None) -> bool:
        element = self.elements.get(ref)
        return bool(element and element.label and not element.secure and element.role not in BASIC_ROLES
                    and not self.shares_control_context(provider))

    def hides_from_decider(self, ref: int | None) -> bool:
        backend = getattr(self.decider, "backend", "unknown")
        if self.decider_on_this_mac:
            return self.hides_control_name(ref, "vllm:")
        return self.hides_control_name(ref, backend) or self.router.tied_elsewhere(vendor_of(backend))

    @property
    def decider_on_this_mac(self) -> bool:
        backend = getattr(self.decider, "backend", "unknown")
        return backend == "local" or backend.startswith("structured:")

    def _decider_allowed(self) -> bool:
        vendor = vendor_of(self.decider.backend)
        return self.allowed_to_receive(vendor)[0] and not self.router.tied_elsewhere(vendor)

    def sharing_needed(self, provider: str | None = None) -> str:
        vendor = self._recipient(provider)
        if self.shares_window() or (self.window_shared and not self.sharing.allows_text(vendor)):
            return text_needed(vendor)
        return SHARING_NEEDED

    def needs_shared_name(self, goal: str) -> bool:
        if self.shares_control_context() or self.general_act:
            return False
        request = re.fullmatch(r"(?:please\s+)?(?:select|click|press)\s+(.+)", goal.strip(), re.I)
        if not request:
            return False
        name = request[1].strip().casefold()
        matches = [e for e in self.elements.values() if e.label.strip().casefold() == name]
        return bool(matches) and all(self.hides_control_name(e.ref) for e in matches)

    def next_cmd_id(self) -> str:
        self._cmd_counter += 1
        return f"{self._cmd_prefix}-{self._cmd_counter:04d}"

    def route_digest(self, *, stt_backend: str = "local", legacy_placeholder: bool = False) -> str:
        base = compute_route_digest(
            [ProviderSpec("fake", "demo")] if legacy_placeholder else self.router.specs,
            local_only=self.local_only,
            max_usd=self.budget.max_usd,
            stt_backend=stt_backend,
            integration_mode=self.integration_mode,
            strict_cap=self.budget.strict_cap,
            subscription_allow_cloud=self.router.subscription_allow_cloud,
            subscription_allow_fallback=self.router.subscription_allow_fallback,
            subscription_provider_billing=self.router.subscription_provider_billing,
            live_provider=self.live_provider,
        )
        return self.decider.config.route_digest(base)

    def _close_task_lifecycle(self, *, pause: bool = False) -> None:
        lifecycle, self._task_lifecycle = self._task_lifecycle, None
        binding = self._plan_observation
        if lifecycle:
            try:
                if pause and binding:
                    lifecycle.interrupt(Correction(binding.task.task_id, binding.plan.plan_revision,
                                                   "", intent=Intent.PAUSE))
            except Exception:
                # Advisory failure cannot delay permit retirement or cancellation.
                pass
            finally:
                # Resume always uses a new connection, even for plain Continue.
                lifecycle.close()

    def _forget_task_plan(self, *, pause: bool = False) -> None:
        if self._native_refs:
            self._native_refs.clear()
        self._close_task_lifecycle(pause=pause)
        self._plan_observation = None
        self._verified_command = None

    def _plan_target(self) -> tuple:
        return self._subscription_snapshot(), self.observed_window_id, self.observed_display_id

    def _attach_task_lifecycle(self, binding: _PlanObservation, receipt_count: int) -> None:
        task, plan = binding.task, binding.plan
        scope = LiveScope(self.active_app, self.observed_window_id, task.task_id, self.scope_id,
                          self.observed_display_id, self.route_digest())
        if not scope.complete:
            return

        def snapshot() -> OwnerSnapshot | None:
            # Only the current owner may offer advice, never resume from it.
            # Withhold the snapshot if either history or any delivery is unclear.
            if (self._plan_observation is not binding or self._plan_target() != binding.observation
                    or self.tasks.get(task.task_id) is not task or task.status != "running"
                    or task.text != plan.goal or len(task.verified_prefix) != receipt_count
                    or self.route_digest() != scope.provider or not self.safety.drive_consent
                    or not self._verified_plan_prefix(task, plan)
                    or self.pending_effect or self.review or self.transient_layer or self.has_secure_control()
                    or not self.journal or not self.other_history
                    or self.journal.unresolved_count() or self.other_history.unresolved_count()):
                return None
            return OwnerSnapshot(plan, scope, self.observation_id, (), receipt_count)

        native = self._native_refs
        # pause_for_correction revokes session permits independently.
        self._task_lifecycle = TaskLifecycle(scope, plan, snapshot=snapshot,
                                             retire_approvals=lambda: None,
                                             revalidate=native.validate if native else lambda *_: None)
        if native:
            native.attach(self._task_lifecycle, binding.result.cmd_id, scope)

    def observe_task_plan(self, task: TaskRecord, plan: TaskPlan | None, receipt_count: int) -> None:
        """Synchronous recovery notification before dispatch and after observe.

        Attach native evidence only to a contiguous verified checklist prefix.
        A handle never authorizes a command or proves goal completion.
        """
        try:
            prior = self._plan_observation
            self._bind_task_plan(task, plan, receipt_count)
            if prior is not self._plan_observation:
                self._close_task_lifecycle()
                if self._native_refs and not (self._plan_observation and self._plan_observation.result):
                    self._native_refs.clear()
            if self._task_lifecycle is None and self._plan_observation and self._plan_observation.result:
                self._attach_task_lifecycle(self._plan_observation, receipt_count)
        except Exception:
            # Optional advice must not interrupt receipt accounting after
            # dispatch. Drop both halves of the binding without retrying.
            self._forget_task_plan()

    def _verified_plan_prefix(self, task: TaskRecord, plan: TaskPlan) -> bool:
        if not plan.results or len(task.steps) < len(plan.results):
            return False
        # Duplicate notifications cannot preserve a binding after the verified
        # prefix has changed or lost proof, even if the count is unchanged.
        for index, (effect, row) in enumerate(zip(plan.results, task.verified_prefix)):
            if (type(effect) is not Result or type(effect.receipt) is not int or effect.receipt != index + 1
                    or row.get("action") != effect.action or task.steps[index].get("state") != "verified"
                    or not has_independent_readback_evidence(row.get("evidence"), row.get("evidence_source"))):
                return False
        return task.verified_prefix[-1].get("after") == self.active_app

    def _bind_task_plan(self, task: TaskRecord, plan: TaskPlan | None, receipt_count: int) -> None:
        prior, command = self._plan_observation, self._verified_command
        self._plan_observation = self._verified_command = None
        if (self.stopped or self.scope_revoked or self.capture_held or self.pending_effect
                or self.observation_invalidated.is_set() or not self.tracked_observations
                or self.mode != ExecutionMode.DRIVE or not self.safety.drive_consent
                or not self.active_app or not self.scope_id or not self.observed_window_id
                or self.scan_status != "complete" or self.has_secure_control()
                or self.tasks.get(task.task_id) is not task or task.status != "running"
                or type(plan) is not TaskPlan or plan.goal != task.text or plan.sent or plan.obstacle
                or type(receipt_count) is not int or receipt_count != len(task.verified_prefix)
                or receipt_count != len(plan.results)):
            return
        target = self._plan_target()
        if not receipt_count:
            self._plan_observation = _PlanObservation(task, plan, target)
            return
        if prior is None or prior.task is not task or receipt_count > len(task.steps):
            return
        if not self._verified_plan_prefix(task, plan):
            return
        if prior.plan is plan and prior.observation == target and command is None:
            self._plan_observation = prior
            return
        result = plan.results[-1]
        if (command is None or not result.cmd_id
                or command != (result.cmd_id, result.action, target)
                or type(result.plan_revision) is not int
                or type(result.node) is not int or type(plan.plan_revision) is not int
                or result.plan_revision != prior.plan.plan_revision
                or plan.steps is not prior.plan.steps or result.node not in prior.plan.ready
                or len(prior.plan.results) + 1 != receipt_count
                or any(old is not new for old, new in zip(prior.plan.results, plan.results))):
            return
        expected = prior.plan.observe(result.node, task.verified_prefix,
                                      task.steps[receipt_count - 1]["request"], cmd_id=result.cmd_id)
        if expected == plan:
            self._plan_observation = _PlanObservation(task, plan, target, result)

    def take_motion_check(self) -> tuple[str, _MotionRefusal] | None:
        self._motion_move = None
        pending, self._motion_check = self._motion_check, None
        if self._motion_timer:
            self._motion_timer.cancel()
            self._motion_timer = None
        return pending

    def defer_motion_check(self, motion: _MotionRefusal) -> str:
        self.take_motion_check()
        request = str(uuid.uuid4())
        self._motion_check = (request, motion)
        self._motion_timer = asyncio.get_running_loop().call_later(
            motion.deadline - time.monotonic(), self.take_motion_check)
        return request

    def check_motion(self, data: dict, *, idle: bool) -> dict:
        pending = self.take_motion_check()
        request = data.get("request_id")
        try:
            parsed = uuid.UUID(request) if isinstance(request, str) and len(request) == 36 else None
        except ValueError:
            parsed = None
        if not parsed or parsed.version != 4 or str(parsed) != request:
            return dict(request_id=None, matched=False)
        task = next(reversed(self.tasks.values()), None)
        matched = False
        if idle and pending and task:
            key, motion = pending
            matched = (data == dict(request_id=key, task_id=motion.task_id, cmd_id=motion.command)
                       and motion.current(self, task, motion.command))
            if matched:
                # Correlation only. A separate post-consent request must be the very next frame.
                self._motion_move = pending
                self._motion_timer = asyncio.get_running_loop().call_later(
                    motion.deadline - time.monotonic(), self.take_motion_check)
        return dict(request_id=request, matched=matched)

    def sign_motion_move(self, data: dict, *, idle: bool, token: str) -> dict:
        pending = self._motion_move
        self.take_motion_check()
        task = next(reversed(self.tasks.values()), None)
        evidence = data.get("request_id")
        if not (idle and token and pending and task and isinstance(evidence, str)
                and re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}", evidence)):
            return {}
        check, motion = pending
        if (evidence == check or data != dict(check_id=check, task_id=motion.task_id,
                                              cmd_id=motion.command, request_id=evidence)
                or not motion.current(self, task, motion.command)):
            return {}
        # This domain cannot authorize action.execute. No coordinates or content cross the socket.
        command = str(uuid.uuid4())
        until = str(int(min(motion.expires, time.time() + 1) * 1000))
        payload = "\n".join(("canopy move once v1", self.session_id, task.task_id, motion.command,
                             check, motion.scope, evidence, str(motion.binding.window_id),
                             str(motion.binding.capture_generation), command, until))
        proof = hmac.digest(token.encode(), payload.encode(), "sha256").hex()
        return dict(command=command, until=until, proof=proof)

    def take_deferred_draft(self) -> DraftDecline | None:
        draft, self._deferred_draft = self._deferred_draft, None
        if self._draft_timer:
            self._draft_timer.cancel()
            self._draft_timer = None
        return draft

    def defer_draft(self, draft: DraftDecline) -> None:
        self.take_deferred_draft()
        self._deferred_draft = draft
        self._draft_timer = asyncio.get_running_loop().call_later(
            draft.expires - time.monotonic(), self.take_deferred_draft)

    def stop_all(self) -> None:
        """Immediate Esc x2 kill-switch: revokes all outstanding permits and halts live session."""
        self._forget_task_plan()
        self._document_origin = None
        self._motion_refusal = None
        self.take_motion_check()
        self._draft_decline = None
        self.take_deferred_draft()
        self.stopped = True
        if self._deferred_step:
            self._deferred_step.close()
        self.mail_selection = None
        if self.live_bridge:
            self.live_bridge.revoke("session_stopped")
        for producer in self.planner_producers:
            producer.cancel()
        self.router.close_connections()
        self.mic_authorized = False
        self.screen_authorized = False
        self.window_shared = False
        self.revoke_capture_scope("session_stopped")
        self.permits.revoke_session(self.session_id)
        if self.review:
            self.review.invalidate()
        self.live.stop("kill_switch")
        for t in self.tasks.values():
            if t.status in {"running", "waiting_confirm"}:
                t.status = "stopped"

    def enable_general_act(self) -> None:
        """The connected Mac classifies, asks about and reports every general step."""
        self.general_act = True
        self.safety.general = True
        if isinstance(self.desktop, DesktopDispatch):
            self.desktop.general = True

    def set_mode(self, mode: ExecutionMode, *, drive_consent: bool | None = None) -> None:
        if self.review:
            self.review.invalidate()
        self.app_hints = None
        self.scroll_memory = ScrollFollowupMemory()
        if mode != self.mode or drive_consent is False:
            self._motion_refusal = None
            self.take_motion_check()
            self.take_deferred_draft()
            self._forget_task_plan()
            self.close_local_planner()
            if self.live_bridge:
                self.live_bridge.revoke("mode_changed")
        self.mode = mode
        if drive_consent is not None:
            self.safety.drive_consent = drive_consent

    def invalidate_observation(self) -> None:
        self._motion_refusal = None
        self.take_motion_check()
        self._draft_decline = None
        self.take_deferred_draft()
        if self._deferred_step:
            self._deferred_step.close()
        self.close_local_planner()
        self.app_hints = None
        self.window_text = None
        self.screen_text = None
        self.selections = ()
        self.scroll_memory = ScrollFollowupMemory()
        if self.action_vision:
            self.action_vision.cancel()
        self._forget_task_plan()
        self.observation_invalidated.set()
        self.guidance_revision = None
        self.latest_frame_jpeg = None
        self.latest_frame_seq = 0
        self.frame_observation = -1
        if self.review:
            self.review.invalidate()

    def receive_window_text(self, data: dict[str, Any]) -> None:
        """Accept only current, authorized text-only observations from the Mac."""
        self.window_text = None
        text = data.get("window_text")
        if (not isinstance(text, str) or not 0 < len(text) <= 24_576
                or data.get("screen_authorized") is not True or data.get("window_shared") is not True
                or not self.screen_authorized or not self.window_shared
                or data.get("capture_held") or data.get("scope_revoked")
                or self.media_requirement != MediaRequirement.AX_SUFFICIENT
                or self.capture_held or self.scope_revoked or self.observation_invalidated.is_set()
                or self.has_secure_control() or private_window(self) or self.scan_status not in ("complete", "truncated")
                or self.transient_layer or not self.scope_id):
            return
        try:
            if len(text.encode("utf-8")) > 24_576:
                return
        except UnicodeEncodeError:
            return
        if self.privacy.scrub_area(text)[1] or self.privacy.scrub_request(text)[1]:
            return
        if PromptInjectionGuard().quarantine(text)[1]:
            self.window_text_withheld = True
            return
        self.window_text = text

    def receive_selections(self, data: dict[str, Any]) -> None:
        """Accept selected rows and items only from a current, shared window."""
        self.selections = ()
        if (not self.general_act or data.get("screen_authorized") is not True or data.get("window_shared") is not True
                or not self.screen_authorized or not self.window_shared
                or data.get("capture_held") or data.get("scope_revoked")
                or self.capture_held or self.scope_revoked or self.observation_invalidated.is_set()
                or self.has_secure_control() or private_window(self)
                or self.scan_status not in ("complete", "truncated") or not self.scope_id):
            return
        selections = Selection.list_from_wire(data.get("selections"))
        if data.get("selections") and not selections:
            # Refused unread, so nothing is known about what it says. A picture may still show it.
            self.window_text_withheld = True
            return
        texts = [text for selection in selections for text in selection.texts()]
        # The Mac already withheld private rows. Anything found here means it
        # missed one, possibly split across cells, so none of it is used.
        if PromptInjectionGuard().scan_fragments(texts)[0]:
            self.window_text_withheld = True
            return
        if (any(self.privacy.scrub_label(text)[1] for text in texts)
                or texts and self.privacy.scrub_area("\n".join(texts))[1]):
            return
        self.selections = selections

    def has_secure_control(self) -> bool:
        return any(el.secure for el in self.elements.values())

    def hold_capture(
        self,
        reason: str = "capture_held",
        *,
        new_generation: int | None = None,
        invalidate_review: bool = True,
    ) -> int:
        self.take_deferred_draft()
        self.window_text = None
        self.screen_text = None
        self.vision.clear()
        self.close_local_planner()
        if self.live_bridge:
            self.live_bridge.revoke(reason)
        if self.action_vision:
            self.action_vision.cancel()
        self.selections = ()
        self._forget_task_plan()
        if self._deferred_step:
            self._deferred_step.close()
        self.capture_held = True
        self.capture_hold_reason = reason
        self.capture_generation = max(self.capture_generation + 1, int(new_generation or 0))
        self.latest_frame_jpeg = None
        self.latest_frame_seq = 0
        self.frame_observation = -1
        self.guidance_revision = None
        if invalidate_review and self.review:
            self.review.invalidate()
        return self.capture_generation

    def release_capture_hold(self) -> int:
        self.capture_held = False
        self.capture_hold_reason = None
        self.capture_generation += 1
        self.latest_frame_jpeg = None
        self.latest_frame_seq = 0
        self.frame_observation = -1
        return self.capture_generation

    def revoke_capture_scope(self, reason: str = "scope_revoked") -> int:
        self.take_deferred_draft()
        self.scroll_memory = ScrollFollowupMemory()
        self.window_text = None
        self.screen_text = None
        self.vision.clear()
        self.close_local_planner()
        if self.live_bridge:
            self.live_bridge.revoke(reason)
        if self.action_vision:
            self.action_vision.cancel()
        self.selections = ()
        self._forget_task_plan()
        if self._deferred_step:
            self._deferred_step.close()
        self.scope_revoked = True
        self.omission_reason = reason
        self.capture_generation += 1
        self.observed_window_id = None
        self.bound_window_id = None
        self.bound_display_id = None
        self.bound_display_scale = None
        self.bound_window_bounds = None
        self.latest_frame_jpeg = None
        self.latest_frame_seq = 0
        self.frame_observation = -1
        self.guidance_revision = None
        if self.review:
            self.review.invalidate()
        return self.capture_generation

    def current_capture_binding(self) -> CaptureBinding:
        omission = self.omission_reason
        if self.scope_revoked:
            omission = omission or "scope_revoked"
        elif self.capture_held:
            omission = self.capture_hold_reason or "capture_held"
        elif self.has_secure_control():
            omission = omission or "secure_control_detected"
        return CaptureBinding(
            capture_generation=self.capture_generation,
            window_id=self.bound_window_id,
            display_id=self.bound_display_id,
            display_scale=self.bound_display_scale,
            window_bounds=self.bound_window_bounds,
            held=self.capture_held,
            revoked=self.scope_revoked,
            has_secure_control=self.has_secure_control(),
            media_requirement=self.media_requirement,
            omission_reason=omission,
        )

    def is_visual_turn_blocked(self) -> str | None:
        if self.capture_held:
            return self.capture_hold_reason or "capture_held"
        if self.scope_revoked:
            return self.omission_reason or "scope_revoked"
        if self.media_requirement == MediaRequirement.UNAVAILABLE:
            return self.omission_reason or "unavailable"
        if self.media_requirement == MediaRequirement.IMAGE_REQUIRED:
            if self.has_secure_control():
                return "secure_control_detected"
            if self.omission_reason:
                return self.omission_reason
            if self.frame_observation != self.observation_id or not self.latest_frame_jpeg:
                return "missing_matched_frame"
        return None

    def can_review_gesture(self) -> bool:
        """Only advertise and sign proposals the current native session can review."""
        return (self.visual_review and self.review_enabled and self.review is None
                and self.mode == ExecutionMode.DRIVE and self.safety.drive_consent
                and self.integration_mode == "canopy_uses_planner" and self.tracked_observations
                and self.active_app is not None and self.scope_id is not None
                and self.scan_status == "complete" and not self.transient_layer
                and self.visual_binding_complete and self.observed_window_id == self.bound_window_id
                and self.media_requirement == MediaRequirement.IMAGE_REQUIRED and self.screen_authorized
                and self.latest_frame_seq > 0 and not self.is_visual_turn_blocked()
                and not self.observation_invalidated.is_set() and not challenge_visible(self.elements))

    def update_elements(
        self,
        elements: list[AXElement],
        *,
        guidance_revision: Any = None,
        media_requirement: MediaRequirement | str | None = None,
        omission_reason: str | None = None,
        capture_generation: int | None = None,
        window_id: int | None = None,
        display_id: int | None = None,
        display_scale: float | None = None,
        window_bounds: tuple[float, float, float, float] | None = None,
        clear_hold: bool = True,
        clear_revoked: bool = True,
    ) -> None:
        self.guidance_revision = None
        if self.mode == ExecutionMode.GUIDE and isinstance(guidance_revision, str):
            try:
                self.guidance_revision = str(uuid.UUID(guidance_revision))
            except ValueError:
                pass
        if self.review:
            self.review.invalidate()
        self.latest_frame_jpeg = None
        self.latest_frame_seq = 0
        self.frame_observation = -1
        self.observation_invalidated.clear()
        if self.action_vision:
            self.action_vision.cancel()
        self.observation_id += 1
        self.app_hints = None
        self.elements = {el.ref: el for el in elements}
        self.window_text_withheld = False
        self.window_text = None
        self.screen_text = None
        self.selections = ()

        if clear_hold and self.capture_held:
            self.capture_held = False
            self.capture_hold_reason = None
        if clear_revoked and self.scope_revoked and omission_reason != "scope_revoked":
            self.scope_revoked = False

        if capture_generation is not None:
            self.capture_generation = max(self.capture_generation, int(capture_generation))
        elif (
            window_id != self.bound_window_id
            or display_id != self.bound_display_id
            or display_scale != self.bound_display_scale
            or window_bounds != self.bound_window_bounds
            or clear_hold
        ):
            self.capture_generation += 1

        # Unlike legacy permit metadata, every visual binding field must come
        # from this observation, never a previously cached window or display.
        self.visual_binding_complete = (
            type(capture_generation) is int and capture_generation == self.capture_generation > 0
            and type(window_id) is int and window_id > 0
            and type(display_id) is int and display_id > 0
            and type(display_scale) in (float, int) and 0 < display_scale <= 8
            and window_bounds is not None and len(window_bounds) == 4
            and all(math.isfinite(n) for n in window_bounds) and min(window_bounds[2:]) > 0
            and media_requirement == MediaRequirement.IMAGE_REQUIRED
        )
        self.observed_window_id = window_id
        self.observed_display_id = display_id
        scope = self.local_scope
        if scope and ((self.active_app, window_id, self.scope_id, display_id)
                      != (scope.app_id, scope.window_id, scope.scope_id, scope.display_id)
                      or self.has_secure_control() or challenge_visible(self.elements)):
            self.close_local_planner()
        self.local_app_only = bool(
            self.local_planner and self.active_app and self.scope_id and self.scan_status == "unavailable"
            and type(capture_generation) is int and capture_generation == self.capture_generation > 0
            and media_requirement == MediaRequirement.AX_SUFFICIENT and not self.window_shared
            and window_id is None and display_id is None and display_scale is None and window_bounds is None
            and not elements and not omission_reason and not self.capture_held and not self.scope_revoked
        )
        if self.local_app_only:
            # An app-only observation must not inherit a minimized window's
            # permit metadata, even for a subsequent explicit Open request.
            self.bound_window_id = None
            self.bound_display_id = None
            self.bound_display_scale = None
            self.bound_window_bounds = None
        if window_id is not None:
            self.bound_window_id = int(window_id)
        if display_id is not None:
            self.bound_display_id = int(display_id)
        if display_scale is not None:
            self.bound_display_scale = float(display_scale)
        if window_bounds is not None:
            self.bound_window_bounds = tuple(float(v) for v in window_bounds)  # type: ignore[assignment]

        if isinstance(media_requirement, MediaRequirement):
            self.media_requirement = media_requirement
        elif isinstance(media_requirement, str):
            try:
                self.media_requirement = MediaRequirement(media_requirement)
            except ValueError:
                self.media_requirement = MediaRequirement.UNAVAILABLE
        elif omission_reason:
            self.media_requirement = MediaRequirement.IMAGE_REQUIRED
        else:
            self.media_requirement = MediaRequirement.AX_SUFFICIENT

        if self.has_secure_control():
            self.omission_reason = omission_reason or "secure_control_detected"
        elif omission_reason == "scope_revoked":
            self.scope_revoked = True
            self.omission_reason = omission_reason
        else:
            self.omission_reason = omission_reason
        # Earlier pictures live only while every observation still allows pictures.
        if (not self.screen_authorized or self.omission_reason or self.scope_revoked or self.capture_held
                or self.media_requirement != MediaRequirement.IMAGE_REQUIRED):
            self.vision.clear()
        else:
            self.vision.restrict_to(self._vision_scope())

    def guide_markers(self, outcome: dict[str, Any], observation: int, revision: str | None):
        """Return only approved Guide previews anchored to the original AX snapshot."""
        if (self.mode != ExecutionMode.GUIDE or self.stopped or not revision
                or self.observation_id != observation or outcome["task"]["status"] != "preview"):
            return []
        markers = {}
        for index, result in enumerate(outcome.get("results", [])):
            if not result.get("ok") or result.get("status") != "preview":
                continue
            command = result.get("command", {})
            kind = command.get("kind")
            if kind == "clear":
                markers.clear()
                continue
            draw_id = command.get("draw_id")
            if kind == "erase":
                if draw_id:
                    markers.pop(f"@{draw_id}", None)
                continue
            ref = command.get("element")
            element = self.elements.get(ref)
            if (kind in ("pen", "stroke", "marker", "text") and element and not element.ambiguous
                    and not self.has_secure_control()):
                args = command.get("args", {})
                ink = ({"text": args["text"][:MAX_INK_TEXT]} if kind == "text" else {"points": args["coords"]})
                key = f"@{draw_id}" if draw_id else f"ink-{index}"
                # Reusing an id replaces that ink, which is how it moves.
                markers.pop(key, None)
                markers[key] = {"coordinate_space": "ax_element", "guidance_revision": revision,
                                "element": ref, "kind": kind, "id": key,
                                "color": command.get("options", {}).get("color", "red"), **ink}
                continue
            if kind in ("box", "circle", "ellipse") and element and not element.secure and not element.ambiguous:
                markers[ref] = {"coordinate_space": "ax_element", "guidance_revision": revision,
                                "element": ref, "kind": kind}
        return list(markers.values())

    def ingest_binary_frame(self, raw: bytes, *, expected_generation: int | None = None) -> dict[str, Any]:
        frame = decode_media_frame(raw)
        if frame.kind == MediaKind.SCREEN_FRAME:
            if (
                self.observation_invalidated.is_set()
                or self.stopped
                or self.capture_held
                or self.scope_revoked
                or self.has_secure_control()
                or self.omission_reason is not None
                or self.media_requirement == MediaRequirement.UNAVAILABLE
                or (expected_generation is not None and expected_generation != self.capture_generation)
                or not self.active_app
                or self.observation_id == 0
                or self.frame_observation == self.observation_id
                or not frame.payload
            ):
                return {"kind": "frame_dropped"}
            scope = self._vision_scope()
            if scope and not self.vision.ordered_snapshot(seq=frame.seq, ts=frame.ts, jpeg=frame.payload):
                return {"kind": "frame_dropped"}
            if self.live.state == LiveState.STOPPED:
                return {"kind": "frame_dropped"}
            if self.live.state != LiveState.IDLE:
                if not self.live.accept_frame(frame.seq, fresh_observation=True):
                    return {"kind": "frame_dropped"}
            elif not (self.screen_authorized or self.media_requirement == MediaRequirement.IMAGE_REQUIRED):
                return {"kind": "frame_dropped"}
            self.frame_observation = self.observation_id
            self.latest_frame_seq = frame.seq
            self.latest_frame_jpeg = frame.payload
            if scope:
                self.vision.remember(seq=frame.seq, ts=frame.ts, jpeg=frame.payload, scope=scope,
                                     now=time.monotonic(), later=False, directives=observed_directives(self)[0])
                if self.live_bridge:
                    self.live_bridge.show(LivePicture(frame.seq, frame.ts, frame.payload))
            return {"kind": "screen_frame", "seq": frame.seq, "bytes": len(frame.payload)}
        return {"kind": frame.kind.name.lower(), "seq": frame.seq, "bytes": len(frame.payload)}

    def _vision_scope(self) -> tuple | None:
        """The one shared window that pictures may be compared across."""
        if not (self.vision.enabled and self.active_app and self.scope_id and self.visual_binding_complete
                and self.screen_authorized and self.window_shared):
            return None
        return (self.active_app, self.scope_id, self.observed_window_id, self.bound_display_id,
                self.sharing.pictures)

    def ingest_later_frame(self, frame: BinaryFrame, meta: dict[str, Any]) -> str | None:
        """Replace the picture of the current observation. Returns why it was refused, or None.

        The Accessibility binding stays as it is, so nothing here can widen the shared window
        or authorize an action. A decision made from the previous picture is retired instead.
        """
        def reason() -> str | None:
            if not self.vision.enabled:
                return "unsupported"
            if (self.stopped or self.capture_held or self.scope_revoked or self.has_secure_control()
                    or self.omission_reason is not None or not self.screen_authorized or not self.window_shared
                    or self.media_requirement != MediaRequirement.IMAGE_REQUIRED
                    or self.live.state == LiveState.STOPPED or private_window(self)):
                return "capture_blocked"
            if (self.observation_invalidated.is_set() or self._vision_scope() is None
                    or self.frame_observation != self.observation_id or not self.latest_frame_jpeg
                    or any(type(meta.get(key)) is not type(value) or meta[key] != value for key, value in (
                        ("scope_id", self.scope_id), ("capture_generation", self.capture_generation),
                        ("window_id", self.observed_window_id), ("display_id", self.bound_display_id),
                        ("base_seq", self.latest_frame_seq)))):
                return "stale_observation"
            # The Mac is acting on, or asking about, the picture it already bound.
            pending = getattr(self.desktop, "pending", None)
            if "cmd_id" in meta:
                if not self.action_vision or meta["cmd_id"] != self.action_vision.command:
                    return "action_pending"
            elif self.pending_effect or self.review or (pending and not pending[1].done()):
                return "action_pending"
            return self.vision.refusal(seq=frame.seq, ts=frame.ts, jpeg=frame.payload,
                                       latest_seq=self.latest_frame_seq, wall=time.time(), now=time.monotonic(),
                                       during_action="cmd_id" in meta)

        if refused := reason():
            return self.vision.drop(refused)
        if "cmd_id" in meta:
            refused = self.action_vision.offer(frame)
            return self.vision.drop(refused) if refused else None
        self.latest_frame_seq = frame.seq
        self.latest_frame_jpeg = frame.payload
        self.vision.remember(seq=frame.seq, ts=frame.ts, jpeg=frame.payload, scope=self._vision_scope(),
                             now=time.monotonic(), later=True, directives=observed_directives(self)[0])
        if self.live_bridge:
            self.live_bridge.show(LivePicture(frame.seq, frame.ts, frame.payload))
        return None

    def _make_trace(
        self,
        *,
        cmd_id: str,
        provider_name: str,
        task: TaskRecord | None,
        admission_ns: int,
        revision: int,
        trace_context: dict[str, Any] | None,
    ) -> AttemptTrace:
        ctx = trace_context or {}
        goal_id = str(ctx.get("goal_id") or (task.task_id if task is not None else f"goal_{cmd_id}"))
        attempt_id = str(ctx.get("attempt_id") or f"{goal_id}:cmd:{cmd_id}")
        if (plan := ctx.get("usage_plan")) is not None:
            plan.attempts.append(attempt_id)
        route = str(ctx.get("route") or provider_name)
        trace = AttemptTrace(
            goal_id=goal_id,
            revision=int(ctx.get("revision", revision)),
            attempt_id=attempt_id,
            route=route,
            clock_origin=DEFAULT_CLOCK_ORIGIN,
        )
        trace.transport_ms = ctx.get("transport_ms")
        trace.mark("admission", monotonic_ns=int(ctx.get("admission_ns", admission_ns)))
        if (speech_ns := ctx.get("speech_start_ns")) is not None:
            trace.mark("speech_start", monotonic_ns=int(speech_ns))
        if (snap := ctx.get("snapshot_ready_ns")) is not None:
            trace.mark("snapshot_readiness", monotonic_ns=int(snap))
        if (first := ctx.get("first_output_ns")) is not None:
            trace.mark("first_model_output", monotonic_ns=int(first))
        if (prop := ctx.get("proposal_done_ns")) is not None:
            trace.mark("proposal_completion", monotonic_ns=int(prop))
        for name, info in (ctx.get("external_intervals") or {}).items():
            trace.record_external_interval(
                name,
                info.get("duration_ms"),
                clock_origin=str(info.get("clock_origin", "provider.reported")),
                detail=str(info.get("detail", "")),
            )
        return trace

    def note_directives(self, task: TaskRecord | None) -> set[int]:
        """Remember that this task saw text posing as instructions. Returns the controls holding it."""
        suspicious, flagged = screen_directives(self)
        if task is not None and suspicious:
            task.saw_directives = True
        return flagged

    def _resume_history_clear(self) -> bool:
        if self._resume_histories is None:
            # Standalone sessions can run without a server or journal.
            return self.journal is None and self.other_history is None
        public, private = self._resume_histories
        try:
            return (self.journal is public and self.other_history is private
                    and not public.unresolved_count() and not private.unresolved_count())
        except (OSError, sqlite3.Error):
            return False

    async def process_command(self, cmd: Command, *, provider_name: str = "direct", native_paragraph: bool = False,
                              gesture_deadline: float | None = None,
                              gesture_frame: tuple[int, bytes | None] | None = None,
                              lesson_review: PendingReview | None = None,
                              task: TaskRecord | None = None, literal_input: bool = False,
                              trace_context: dict[str, Any] | None = None,
                              live_turn: _LiveTurn | None = None,
                              defer_document_receipt: bool = False,
                              document_proofs: list[BlanknessCheck] | None = None,
                              deferred_step: DeferredStep | None = None,
                              retry_current: Callable[[], bool] | None = None,
                              edit_receipt: dict[str, str] | None = None, save_stamp: str | None = None,
                              repeated: bool = False, repeat_position: tuple[int, int] | None = None) -> dict[str, Any]:
        """Run a single Command through StreamGuard -> SafetyGate -> PermitIssuer -> Telemetry."""
        # Never carry a creation or approval through another command attempt.
        self._motion_refusal = None
        self.take_motion_check()
        self._draft_decline = None
        self.take_deferred_draft()
        origin, self._document_origin = self._document_origin, None
        blankness = None
        if self.scoped_background and not cmd.is_read_only:
            # Live planning can propose a fresh command after each observation.
            # Consume the one change before review, even on refusal or uncertainty.
            if self.background_change_requested or self.active_app != self.target_app:
                return dict(ok=False, status="blocked", reason="Queue only one change per app.")
            self.background_change_requested = True
        native, lifecycle = self._native_refs, self._task_lifecycle
        prior = self._plan_observation
        if native and (native.handle or native.expired) and lifecycle and prior and prior.task is task:
            if (prior.observation != self._plan_target() or not await native.resolve(lifecycle)
                    or self._task_lifecycle is not lifecycle or self._plan_observation is not prior):
                if self._task_lifecycle is lifecycle:
                    self._forget_task_plan()
                return dict(ok=False, status="blocked", reason="The previous target changed. Check it again.")
        if native:
            native.clear()
        self._close_task_lifecycle()
        observed_plan = self._plan_observation
        if observed_plan and (observed_plan.task is not task or observed_plan.observation != self._plan_target()):
            self._forget_task_plan()
            observed_plan = None
        self._verified_command = None
        admission_ns = now_monotonic_ns()
        entry_revision = self.observation_id
        if (task and not literal_input and cmd.kind in (CommandKind.TYPE, CommandKind.AX_SET,
                                                       CommandKind.SAY, CommandKind.ANSWER)):
            value = cmd.args.get("value") or cmd.args.get("text") or cmd.args.get("markdown") or ""
            if self.privacy.scrub_area(value)[1]:
                return dict(ok=False, status="blocked", reason="Pip withheld private text.")
            if cmd.kind in (CommandKind.SAY, CommandKind.ANSWER) and (
                    self.privacy.scrub_request(value)[1] or PromptInjectionGuard().quarantine(value)[1]):
                return dict(ok=False, status="blocked", reason="Pip withheld an unsafe answer.")
        scroll_target, scroll_scope = self._scroll_target(), self.scope_id
        if not cmd.is_read_only:
            self.scroll_memory = ScrollFollowupMemory()
        pending_id = f"{self._cmd_prefix}-{self._cmd_counter + 1:04d}"
        trace = self._make_trace(
            cmd_id=pending_id,
            provider_name=provider_name,
            task=task,
            admission_ns=admission_ns,
            revision=entry_revision,
            trace_context=trace_context,
        )

        def record_outcome(cmd_id: str, ok: bool, *, failed_reason: str | None = None) -> None:
            trace.mark("visible_response")
            self.telemetry.finalize_trace(
                trace,
                cmd_id=cmd_id,
                command=cmd.kind.value,
                mode=self.mode.value,
                provider=provider_name,
                ok=ok,
                failed_reason=failed_reason,
            )

        if self.stopped or asyncio.current_task().cancelling():
            record_outcome(pending_id, False, failed_reason="stopped")
            return {"ok": False, "status": "stopped", "reason": "session_stopped"}

        if not cmd.is_read_only and self.pending_effect:
            record_outcome(pending_id, False, failed_reason="handoff")
            return {"ok": False, "status": "handoff", "reason": "Check the previous action before continuing."}

        if not cmd.is_read_only and challenge_visible(self.elements):
            record_outcome(pending_id, False, failed_reason="handoff")
            return {"ok": False, "status": "handoff", "reason": "Complete human verification first"}
        if not cmd.is_read_only and self.observation_invalidated.is_set():
            record_outcome(pending_id, False, failed_reason="stale")
            return {"ok": False, "status": "stale", "reason": "Observation needs inspection"}
        gesture = cmd.kind in REVIEWED_GESTURES
        general = self.general_act and cmd.kind in GENERAL_STEPS

        def gesture_ready() -> bool:
            return (task is not None and self.can_review_gesture()
                    and provider_name.partition(":")[0] not in ("", "fake", "direct", "routine", "instant")
                    and gesture_frame is not None and gesture_frame[0] == self.latest_frame_seq
                    and gesture_frame[1] is self.latest_frame_jpeg
                    and isinstance(cmd.args.get("expect"), str)
                    and not self.privacy.scrub_label(cmd.args["expect"])[1])

        if gesture and not gesture_ready():
            record_outcome(pending_id, False, failed_reason="blocked")
            return {"ok": False, "status": "blocked", "reason": "Current image and local gesture review required"}
        if cmd.kind in MANIPULATION_STEPS and not general and self.mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            return {"ok": False, "status": "blocked", "reason": "Local general Drive actions required"}
        if cmd.kind in (CommandKind.VISUAL_CLICK, CommandKind.PIXEL_CLICK, *MANIPULATION_IMAGE_STEPS) and (
            self.media_requirement != MediaRequirement.IMAGE_REQUIRED or not self.screen_authorized
            or not self.bound_window_id or not self.bound_display_id or not self.bound_display_scale
            or self.capture_generation <= 0 or self.latest_frame_seq <= 0 or self.is_visual_turn_blocked()
            or (cmd.kind in MANIPULATION_IMAGE_STEPS and task is not None
                and (gesture_frame is None or gesture_frame[0] != self.latest_frame_seq
                     or gesture_frame[1] is not self.latest_frame_jpeg))
        ):
            record_outcome(pending_id, False, failed_reason="blocked")
            return {"ok": False, "status": "blocked", "reason": "Matched window image required"}
        proposed_mode = self.mode
        proposed_revision = (self.observation_id, self.active_app, proposed_mode, self.scope_id, self.target_app)
        # The permit names the newest picture, so it must still be the one this step was decided from.
        proposed_picture = self.vision.revision
        binding = self.current_capture_binding()
        if "snapshot_readiness" not in trace.events and (self.active_app or self.elements):
            trace.mark("snapshot_readiness")
        allowed_stream, stream_reason = self.stream_guard.check(cmd)
        if not allowed_stream:
            record_outcome(pending_id, False, failed_reason="suppressed")
            return {"ok": False, "status": "suppressed", "reason": stream_reason}

        undoing = cmd.kind == CommandKind.UNDO
        if undoing:
            if (not self.undo_stack or cmd.args.get("steps") != 1 or
                    self.undo_stack[-1].bundle != self.active_app or self.active_app not in APP_NAMES):
                record_outcome(pending_id, False, failed_reason="undo_empty")
                return {"ok": False, "status": "undo_empty", "reason": "No verified window change for this app"}
            # Sign the origin alongside the placement request. Only native
            # history owns the window handle and inverse geometry.
            cmd = Command(CommandKind.MOVE_WINDOW, "undo",
                          {"app": APP_NAMES[self.active_app], "position": "undo",
                           "value": self.undo_stack[-1].cmd_id})
        elif cmd.kind == CommandKind.MOVE_WINDOW and cmd.args.get("position", "").strip().lower() == "undo":
            record_outcome(pending_id, False, failed_reason="blocked")
            return {"ok": False, "status": "blocked", "reason": "Request undo explicitly"}

        lesson_press = cmd.kind == CommandKind.LESSON_PRESS
        if lesson_press and (not lesson_review or self.mode != ExecutionMode.DRIVE
                             or not self.review_enabled
                             or (self.active_app != lesson.APP and (
                                 self.active_app != self.target_app or not adaptive.permits(
                                     self.active_app, cmd.args.get("target"), cmd.args.get("expect"))))
                             or cmd.args.get("value") != lesson_review.identifier):
            return {"ok": False, "status": "blocked", "reason": "Lesson approval required"}
        # A Mac with general actions classifies the field and the text itself.
        mandatory_edit = not general and (
            cmd.kind == CommandKind.AX_SET or
            (cmd.kind == CommandKind.TYPE and (not literal_input or self.scoped_background)))

        def review_exclusion() -> dict[str, Any] | None:
            if cmd.kind not in (CommandKind.AX_SET, CommandKind.TYPE):
                record_outcome(pending_id, False, failed_reason="blocked")
                return {"ok": False, "status": "blocked", "reason": "Complete this high-impact action manually"}
            if task is None or not self.review_enabled:
                record_outcome(pending_id, False, failed_reason="confirm_required")
                return {"ok": False, "status": "confirm_required", "reason": "Manual edit review required"}
            return None

        # Include the local risk heuristic before spending budget on an age vote.
        check_age = live_turn is not None and self.decider.config.allow_plan_age and not cmd.is_read_only
        assessment = live_turn.risk.local_check(cmd) if check_age else self.safety.evaluate(
            cmd,
            mode=self.mode,
            elements=self.elements,
            active_app=self.active_app,
        )
        if live_turn is not None:
            if check_age and assessment.decision != SafetyDecision.DENY:
                if not gesture and not general and (mandatory_edit or assessment.decision == SafetyDecision.CONFIRM):
                    if exclusion := review_exclusion():
                        return exclusion
                    if reviewable_editor(self, cmd, self.target_app or self.active_app) is None:
                        record_outcome(pending_id, False, failed_reason="blocked")
                        return {"ok": False, "status": "blocked",
                                "reason": "No safe, unambiguous editor available for review"}
                fresh = await live_turn.risk.check_plan_age(live_turn.snapshot_ready_ns)
                live_turn.check_stream()
                if self.stopped or asyncio.current_task().cancelling():
                    record_outcome(pending_id, False, failed_reason="stopped")
                    return {"ok": False, "status": "stopped"}
                if (not fresh or self.observation_invalidated.is_set() or self.current_capture_binding() != binding
                        or proposed_revision != (self.observation_id, self.active_app, self.mode, self.scope_id, self.target_app)):
                    record_outcome(pending_id, False, failed_reason="stale")
                    return {"ok": False, "status": "stale", "reason": "Could not establish plan freshness"}
            # The precheck is bound to the parsed model line. Only the internal
            # new-document constraint may have been added by recovery.
            proposal = cmd
            if cmd.kind in (CommandKind.TYPE, CommandKind.AX_SET) and cmd.args.get("expect") == "new_document":
                proposal = replace(cmd, args={k: v for k, v in cmd.args.items() if k != "expect"})
            assessment = escalate(assessment, live_turn.risk.final_check(proposal))
        if assessment.decision == SafetyDecision.DENY:
            record_outcome(pending_id, False, failed_reason="denied")
            return {
                "ok": False,
                "status": "denied",
                "reason": assessment.reason,
                "risk_score": assessment.risk_score,
            }

        # A model that read instructions on screen may be following them. Whatever it says, a
        # step the user did not name then needs the user. This only ever adds an approval.
        unrequested = False
        if (task is not None and not literal_input and not cmd.is_read_only
                and provider_name not in USER_ROUTES):
            flagged = self.note_directives(task)
            unrequested = task.saw_directives and not requested_by_user(self, task.text, cmd, flagged)
        if unrequested:
            if self.mode not in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE) and not (
                    general or gesture or cmd.kind in (CommandKind.TYPE, CommandKind.AX_SET)):
                record_outcome(pending_id, False, failed_reason="blocked")
                return {"ok": False, "status": "blocked", "reason": SCREEN_DIRECTIVE}
            if assessment.decision == SafetyDecision.ALLOW:
                assessment = replace(assessment, decision=SafetyDecision.CONFIRM,
                                     reason="screen_directive_requires_approval", risk_score=0.9, countdown_s=30)

        # Tier-2 fast decision check for mutating actions
        if live_turn is None and not cmd.is_read_only and assessment.decision == SafetyDecision.ALLOW:
            el_label = self.elements[cmd.element_ref].label if cmd.element_ref in self.elements else ""
            token = direct_only.set(direct_only.get() or private_window(self) or self.hides_from_decider(cmd.element_ref))
            try:
                tier2 = await self.decider.decide(
                    DecisionKind.IS_RISKY, {"line": cmd.raw, "element_label": el_label})
            finally:
                direct_only.reset(token)
            if tier2.answer and self.safety.confirmations_enabled and self.mode != ExecutionMode.DRY_RUN:
                assessment = type(assessment)(
                    decision=SafetyDecision.CONFIRM,
                    reason=f"tier2_risk_escalation:{tier2.reason}",
                    tier=2,
                    risk_score=tier2.confidence,
                    countdown_s=15,
                )

        if self.mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE):
            cid = self.next_cmd_id()
            trace.mark("local_authorization")
            record_outcome(cid, True)
            return {"ok": True, "status": "preview", "command": cmd.to_wire(cid)}
        if cmd.kind in (CommandKind.SAY, CommandKind.DONE, CommandKind.NOTE, CommandKind.ANSWER):
            cid = self.next_cmd_id()
            trace.mark("local_authorization")
            record_outcome(cid, True)
            return {"ok": True, "status": "message", "command": cmd.to_wire(cid)}
        if not self.desktop:
            record_outcome(pending_id, False, failed_reason="unavailable")
            return {"ok": False, "status": "unavailable", "reason": "No authenticated desktop"}
        target = self.target_app or self.active_app
        if not target or target == "*":
            record_outcome(pending_id, False, failed_reason="blocked")
            return {"ok": False, "status": "blocked", "reason": "No application target"}
        if cmd.element_ref is not None and cmd.element_ref not in self.elements:
            record_outcome(pending_id, False, failed_reason="blocked")
            return {"ok": False, "status": "blocked", "reason": "Unknown accessibility target"}
        if self.stopped:
            record_outcome(pending_id, False, failed_reason="stopped")
            return {"ok": False, "status": "stopped"}
        # Scoped background clients require a fresh editor lease even for
        # literal dictation. No previous app's approval travels with the text.
        # Planner/routine writes always require review. Other risky actions
        # remain blocked even when the user disables interactive prompts.
        review = mandatory_edit or assessment.decision == SafetyDecision.CONFIRM
        if gesture:
            # The signed kind selects mandatory inline Mac review of the exact
            # image and endpoints. No editor lease or generic click fallback.
            if (assessment.decision != SafetyDecision.CONFIRM or not gesture_ready()
                    or target != self.active_app or cmd != parse_command(cmd.raw)):
                record_outcome(pending_id, False, failed_reason="stale")
                return {"ok": False, "status": "stale", "reason": "Gesture review context changed",
                        "superseded": self.vision.revision != proposed_picture}
            cmd_id = self.next_cmd_id()
        elif lesson_press:
            # Only Lesson.press can supply this local, expiring decision. The
            # reviewed control and document were reobserved after the reply.
            if (time.monotonic() >= lesson_review.deadline or self.stopped
                    or self.mode != ExecutionMode.DRIVE or not self.safety.drive_consent
                    or self.observation_id != lesson_review.revision + 1):
                return {"ok": False, "status": "stale"}
            cmd_id = "review-" + lesson_review.identifier
        elif general:
            # The Mac asks in place, about the control it can see. This flag is
            # signed and can only raise the risk, whatever the planner wrote.
            # Words being typed are not an instruction to send, pay or delete, so
            # keyword votes do not apply to text. A denial above still stands.
            # A repeat may already have been sent, so it is always a question.
            defer_return_to_mac = (
                cmd.kind == CommandKind.PRESS
                and cmd.args.get("keys") == "return"
                and assessment.reason == "confirm_destructive_shortcut:return"
            )
            # A redirect changes the user's intent, including for controls that
            # would ordinarily run without a question. A later pause keeps this restriction.
            needs_review = task and (task.redirected or (native_paragraph and cmd.kind == CommandKind.PRESS) or (
                task.resumed and (save_stamp is not None or cmd.kind in (CommandKind.TYPE, CommandKind.AX_SET))))
            panel_review = save_stamp is not None and save_stamp.startswith("untitled:")
            draft_edit = cmd.kind in (CommandKind.TYPE, CommandKind.AX_SET) and cmd.args.get("expect") == "new_document"
            if draft_edit or deferred_step or provider_name == "local:pointing" or repeated or needs_review or panel_review or unrequested or (
                            assessment.decision == SafetyDecision.CONFIRM
                            and cmd.kind not in (CommandKind.TYPE, CommandKind.AX_SET)
                            and not defer_return_to_mac):
                cmd = replace(cmd, args={**cmd.args, "review": "required"})
            review = False
            cmd_id = self.next_cmd_id()
        elif review:
            if exclusion := review_exclusion():
                return exclusion
            frozen = deepcopy(cmd.to_wire(""))
            review_deadline = time.monotonic() + self.review_timeout
            if retry_current:
                decision, detail = await review_edit(self, task, cmd, target, require_generation=True)
            else:
                decision, detail = await review_edit(self, task, cmd, target)
            if decision != "approved":
                record_outcome(pending_id, False, failed_reason=decision)
                return {"ok": False, "status": decision, "reason": detail}
            if frozen != cmd.to_wire("") or self.safety.evaluate(
                    cmd, mode=self.mode, elements=self.elements, active_app=self.active_app
            ).decision == SafetyDecision.DENY:
                record_outcome(pending_id, False, failed_reason="stale")
                return {"ok": False, "status": "stale", "reason": "Reviewed action changed"}
            cmd_id = detail
            if (origin and task and task.task_id == origin.task_id and defer_document_receipt
                    and cmd.args.get("expect") == "new_document" and cmd_id.startswith("review-")):
                blankness = BlanknessCheck(origin, cmd_id, review_deadline)
        else:
            cmd_id = self.next_cmd_id()
        if (task and gesture_frame and cmd.kind == CommandKind.VISUAL_ACT
                and cmd.args.get("operation") == "move" and not task.resumed and not task.redirected):
            # Bind the ordinary planner task to the already signed command ID.
            # A terminal result can acknowledge this refusal without exporting AX evidence.
            cmd_id = f"move-{task.task_id}-{cmd_id}"
        if native_paragraph:
            # The permit binds the ID. A late action cannot fall through to a generic menu or key.
            cmd_id = "paragraph-" + cmd_id
        if not cmd.is_read_only and (blocker := self.is_visual_turn_blocked()):
            record_outcome(cmd_id, False, failed_reason="blocked")
            return {"ok": False, "status": "blocked", "reason": blocker}
        destination = normalize_app(cmd) if cmd.kind == CommandKind.OPEN else None
        if cmd.kind == CommandKind.OPEN and destination is None:
            record_outcome(cmd_id, False, failed_reason="blocked")
            return {"ok": False, "status": "blocked", "reason": "Unsupported application"}
        # Review intentionally holds and releases capture, advancing generation.
        # The actual window, display, target and observation must still match.
        if review and not lesson_press and not gesture:
            binding = replace(binding, capture_generation=self.capture_generation)
        # Wait before the final scope checks, signing and journal reservation.
        # No await separates those checks from entering the transport.
        if isinstance(self.desktop, _SessionDispatch):
            await self.desktop.wait_for_stroke()
        # A provider may catch CancelledError and still return a proposal.
        if self.stopped or asyncio.current_task().cancelling():
            record_outcome(cmd_id, False, failed_reason="stopped")
            return {"ok": False, "status": "stopped"}
        if live_turn is not None:
            live_turn.check_stream()
            if live_turn.scoped and not live_turn.scoped.still_current():
                record_outcome(cmd_id, False, failed_reason="stale")
                return {"ok": False, "status": "stale", "reason": "Planner scope changed",
                        "superseded": self.vision.revision != proposed_picture}
        if (not cmd.is_read_only or live_turn is not None) and (
                self.observation_invalidated.is_set() or binding != self.current_capture_binding()
                or proposed_revision != (self.observation_id, self.active_app, self.mode, self.scope_id, self.target_app)):
            record_outcome(cmd_id, False, failed_reason="stale")
            return {"ok": False, "status": "stale", "reason": "Observation changed before dispatch"}
        if (general and self.tracked_observations and defer_document_receipt
                and cmd.kind in (CommandKind.TYPE, CommandKind.AX_SET)
                and (not origin or not task or not origin.current(self, task.task_id)
                     or cmd.args.get("expect") != "new_document" or cmd.args.get("review") != "required"
                     or (cmd.kind == CommandKind.AX_SET and cmd.element_ref != origin.editor))):
            record_outcome(cmd_id, False, failed_reason="stale")
            return {"ok": False, "status": "stale", "reason": "New document binding expired"}
        if deferred_step and not deferred_step.ready(task, cmd):
            record_outcome(cmd_id, False, failed_reason="stale")
            return {"ok": False, "status": "stale", "reason": "Approval is no longer current"}
        if retry_current and (not review or not retry_current()):
            record_outcome(cmd_id, False, failed_reason="stale")
            return {"ok": False, "status": "stale", "reason": "Document retry no longer current"}
        if not cmd.is_read_only and self.vision.revision != proposed_picture:
            record_outcome(cmd_id, False, failed_reason="stale")
            return {"ok": False, "status": "stale", "reason": "The window image changed before dispatch",
                    "superseded": True}
        # Check after all awaited policy work, immediately before signing.
        # Another session can leave an unresolved effect during inspection,
        # planning or review. Resume must still be safe across both histories.
        if not cmd.is_read_only and (self.pending_effect or (
                task and task.resumed and not self._resume_history_clear())):
            record_outcome(cmd_id, False, failed_reason="handoff")
            return {"ok": False, "status": "handoff", "reason": "Check the previous action before continuing."}
        if gesture and (gesture_deadline is None or not isinstance(self.desktop, DesktopDispatch)
                        or gesture_deadline - asyncio.get_running_loop().time() <= self.desktop.gesture_timeout):
            record_outcome(cmd_id, False, failed_reason="blocked")
            return {"ok": False, "status": "blocked", "reason": "Insufficient time for visual review"}
        # Bind the originating task before signing. Progress is optional and
        # its resume ID is unrelated. Keep the session nonce and counter intact.
        if (cmd.kind == CommandKind.NEW_DOCUMENT and self.mode == ExecutionMode.DRIVE
                and self.general_act and self.tracked_observations and defer_document_receipt
                and task and self.tasks.get(task.task_id) is task and not native_paragraph
                and re.fullmatch(r"task_[0-9a-f]{8}", task.task_id)):
            cmd_id = f"draft-{task.task_id}-{cmd_id}"
        command = cmd.to_wire(cmd_id)
        if save_stamp:
            command["args"] = {**command["args"], "save_stamp": save_stamp}
        # Display only. Keep position out of repeat detection and safety decisions.
        if general and self.repeat_display and cmd.kind == CommandKind.AX_PRESS and repeat_position is not None:
            index, total = repeat_position
            command["args"] = {**command["args"], "repeat_index": index, "repeat_total": total}
        bind_capture = (
            self.capture_generation > 0
            or self.bound_window_id is not None
            or self.bound_display_id is not None
            or self.bound_display_scale is not None
        )
        permit = self.permits.issue(
            session_id=self.session_id,
            cmd_id=cmd_id,
            target_app=target,
            frame_seq=self.latest_frame_seq,
            reviewed_gesture=gesture,
            native_question=general or undoing,
            precise_issue_time=deferred_step is not None and deferred_step.phase == "issuing",
            capture_generation=self.capture_generation if bind_capture else None,
            window_id=self.bound_window_id,
            display_id=self.bound_display_id,
            display_scale=self.bound_display_scale,
        )
        command["action_proof"] = self.permits.action_proof(command, permit)
        trace.mark("local_authorization")
        revision = self.observation_id
        dispatch_ns = now_monotonic_ns()
        # Retain uncertainty through timeout, cancellation and lost native replies.
        # First-party navigation and placement are target-bound by the native
        # executor. Their failed receipts still stop the current plan, and
        # ambiguous placement invalidates Brain's Undo history below.
        first_party_navigation = (
            provider_name in ("direct", "instant:local")
            and cmd.kind in (CommandKind.OPEN, CommandKind.SCROLL,
                             CommandKind.MOVE_WINDOW, CommandKind.MAXIMIZE)
        )
        mail_inspection = cmd.kind == CommandKind.MAIL and cmd.args.get("operation") in ("read", "search")
        mutation = not cmd.is_read_only
        selection = None
        if mutation:
            editor = editor_for(self, cmd)
            journal_id = None
            if self.journal and not mail_inspection:
                # Persist both boundaries before handing anything to the transport.
                # An intent alone is also a fence after a hard crash.
                window = self.observed_window_id
                binding_ref = None
                if editor and not editor.ambiguous and self.scope_id:
                    binding_ref = (self.scope_id, f"{window}:{editor.ref}")
                try:
                    goal = task.text if task else cmd.fingerprint
                    if self.other_history:
                        self.other_history.check_overlap(self.session_id, target, cmd.kind.value, window,
                                                         goal, cmd.fingerprint)
                    journal_id = self.journal.record_intent(
                        session_id=self.session_id, permit_id=permit.permit_id, action_id=cmd_id,
                        command_kind=cmd.kind.value, target_app=target, window=binding_ref,
                        live_task=goal, live_input=cmd.fingerprint,
                        surface=window,
                    )
                    if not self.journal.mark(journal_id, JournalStatus.DISPATCHED):
                        raise ValueError("Dispatch reservation revoked")
                except UnresolvedWrite as conflict:
                    self.history_offer = HistoryOffer(conflict.journal, conflict.action, conflict.kind, target)
                    record_outcome(cmd_id, False, failed_reason="handoff")
                    return dict(ok=False, status="handoff",
                                reason="An earlier action may have happened. Please check the original app.")
                except (OSError, sqlite3.Error, ValueError):
                    record_outcome(cmd_id, False, failed_reason="blocked")
                    return dict(ok=False, status="blocked", reason="I couldn’t save the action. Nothing was sent.")
            # Only the next mutation on this observation can use the reviewed selection.
            selection, self.mail_selection = self.mail_selection, None
            expected_archive = None
            if (cmd.kind == CommandKind.MAIL and cmd.args.get("operation") == "archive"
                    and selection and selection[0] == revision):
                expected_archive = selection[1]
            self.pending_effect = PendingEffect(
                cmd_id, revision, target, self.observed_window_id, self.scope_id,
                replace(editor, value_preview=None) if editor else None, cmd.kind, journal_id=journal_id,
                capture_generation=self.capture_generation,
                document_task=task.task_id if task and defer_document_receipt else None,
                blankness=blankness,
                document_edit=(cmd.kind in (CommandKind.TYPE, CommandKind.AX_SET)
                               and cmd.args.get("expect") == "new_document"),
                expected_archive_proof=expected_archive,
                mail_operation=cmd.args.get("operation") if cmd.kind == CommandKind.MAIL else None,
                mail_keep=cmd.args.get("count") if cmd.kind == CommandKind.MAIL else None,
            )
            if (general and task and isinstance(self.desktop, _SessionDispatch) and self.scope_id
                    and not self.mic_authorized and not (self.live_bridge and self.live_bridge.live)
                    and cmd.kind == CommandKind.VISUAL_ACT and cmd.args.get("operation") == "move"
                    and cmd_id.startswith(f"move-{task.task_id}-") and not repeated):
                self._motion_refusal = _MotionRefusal(
                    task.task_id, id(task), cmd_id, permit.session_id, permit.target_app, self.scope_id,
                    binding, revision, permit.frame_seq, permit.expires_at,
                    time.monotonic() + permit.expires_at - time.time())
            if (general and self.tracked_observations and origin and task and defer_document_receipt
                    and self.pending_effect.document_edit and cmd_id != origin.command_id
                    and origin.command_id.startswith(f"draft-{task.task_id}-")
                    and not (task.resumed or task.redirected or task.saw_directives or repeated)
                    and _remaining_document_edit(task, task.text, len(task.verified_prefix), task.verified_prefix)):
                self._draft_decline = DraftDecline(origin, cmd_id, id(task), binding,
                                                   time.monotonic() + permit.expires_at - time.time())
        watch = None
        if (mutation and task and self.action_vision_enabled and self.vision and self.latest_frame_jpeg
                and self.frame_observation == revision and isinstance(self.desktop, DesktopDispatch)
                and self.router.specs and (provider_name == self.router.specs[0].full_name
                    or self.live_bridge and provider_name == self.live_bridge.provider)
                and self.mode == ExecutionMode.DRIVE):
            watch = self.action_vision = ActionVision(self, cmd_id, cmd.kind.value, task)
        try:
            wire_command = command
            if native and task and observed_plan and self._plan_observation is observed_plan:
                owner = native.start(task.task_id, cmd_id, self.route_digest())
                wire_command = dict(command, reference_owner=owner)
            if deferred_step:
                deferred_step.bind(wire_command, permit)
            # A general checkpoint cannot describe a verified partial stroke.
            # Keep this independent of the recovery loop restoring resumable.
            # Match the native reader. Unknown operations require proof, and
            # navigation never clears earlier ink on a multi-step task.
            if (task and cmd.kind == CommandKind.CANVAS
                    and cmd.args.get("canvas_op") not in ("pan", "zoom", "resize", "marquee")):
                task.canvas_dispatched = True
            result = await self.desktop.execute(wire_command, permit.to_dict())
            # Keep native equality proofs out of public results and planner receipts.
            for key in ("edit_stamp", "appended_to"):
                value = result.pop(key, None)
                if value and edit_receipt is not None:
                    edit_receipt[key] = value
        except BaseException:
            if mutation:
                self._record_effect(JournalStatus.UNCERTAIN)
            # Background target loss revokes the scroll's old surface. A
            # separate app can take a fresh scroll request.
            if (first_party_navigation and not self.voice_v1 and cmd.kind == CommandKind.SCROLL
                    and self.mode == ExecutionMode.BACKGROUND and self.active_app is None):
                self.pending_effect = None
            raise
        finally:
            try:
                if watch:
                    self.action_vision = None
                    watch.cancel()
                    self.planner_producers.discard(watch.worker)
                    await asyncio.gather(watch.worker, return_exceptions=True)
            finally:
                if isinstance(self.desktop, DesktopDispatch) and self.desktop.timed_out_command == cmd_id:
                    self.desktop.timed_out_command = None
        if watch and watch.paused:
            result = dict(ok=False, status="handoff", reason="Window changed during input. Check the desktop.",
                          dispatch_certainty="possibly_sent")
        delivery_unknown = result.pop("_delivery_unknown", False)
        trace.app_response_ms = result.pop("app_response_ms", None)
        certainty = result.get("dispatch_certainty")
        # The signed command binds the original placement ID. Swift checks
        # that ID against WindowHistory and reports exact frame restoration.
        effect = self.pending_effect
        if undoing and result.get("ok") and (
                result.get("status") != "verified" or certainty != "observed_effect"
                or result.get("evidence") != "AX original window position and size restored"
                or not self.undo_stack or self.undo_stack[-1].cmd_id != cmd.args["value"]
                or self.undo_stack[-1].bundle != target or self.observation_invalidated.is_set()
                or self.capture_held or self.scope_revoked
                or not effect or effect.command_id != cmd_id or effect.interrupted
                or effect.scope != self.scope_id
                or (effect.window is not None and effect.window != self.observed_window_id)
                or (self.tracked_observations or self.voice_v1) and self.observation_id != revision + 1):
            certainty = "possibly_sent"
            result = dict(ok=False, status="unverified", dispatch_certainty=certainty,
                          reason="Could not verify the original window placement. Check the window.")
        if certainty != "not_sent":
            trace.mark("native_commit", monotonic_ns=dispatch_ns)
        if result.get("ok") and certainty not in ("not_sent", "possibly_sent", "dispatched"):
            trace.mark("observed_effect")
            if is_reversible_command(cmd) and "speech_start" in trace.events:
                trace.mark("first_reversible_action")
        # In tracked sessions the connection accepts exactly one AX snapshot
        # tagged with this pending action's ID. A partial change is never a
        # success, even when native readback supports an explicit Undo.
        # Only a placement has an inverse that settles it. An unfinished stroke keeps the write fence.
        partial = (result.get("partial_change") is True
                   and cmd.kind in (CommandKind.MOVE_WINDOW, CommandKind.MAXIMIZE))
        if partial and (self.stopped or self.active_app != target or self.observation_id != revision + 1
                        or self.observation_invalidated.is_set()
                        or (binding.window_id is not None and self.observed_window_id != binding.window_id)):
            result = dict(ok=False, status="stale", reason="Cannot verify the partially changed window")
            partial = False
        independently_verified_drop = (cmd.kind == CommandKind.CROSS_DRAG and certainty == "observed_effect"
                                       and result.get("evidence") == "The expected new label appeared in the destination window.")
        # A delivery acknowledgement cannot establish which app now owns focus.
        # Check even the last launch, before updating follow-up context or undo.
        if result["ok"] and self.stopped:
            result = dict(ok=False, status="stopped", reason="Stopped")
        elif result["ok"] and not (
            (cmd.kind in MANIPULATION_HANDOFF_STEPS and certainty == "dispatched") or independently_verified_drop
        ) and (
            (destination and self.observation_id <= revision)
            or self.active_app != (destination or target)
        ):
            result = dict(ok=False, status="stale", reason="Expected application was not observed")
        if (effect and effect.mail_operation == "archive" and result["ok"] and selection
                and (not effect.expected_archive_proof or result.get("evidence") != effect.expected_archive_proof)):
            certainty = "possibly_sent"
            result = dict(ok=False, status="unverified", dispatch_certainty=certainty,
                          reason="The archive receipt did not match the reviewed selection. Check Mail.")
        target_bound = (cmd.kind in (CommandKind.TYPE, CommandKind.AX_SET, CommandKind.CANVAS)
                        or (cmd.kind == CommandKind.MAIL and cmd.args.get("operation") == "archive"))
        if (target_bound and effect and result["ok"] and certainty == "observed_effect"
                and (self.observation_invalidated.is_set() or self.capture_held or self.scope_revoked
                     or (effect.window is not None and effect.window != self.observed_window_id)
                     or (effect.scope and effect.scope != self.scope_id))):
            result = dict(ok=False, status="stale", reason="The target changed. Please check the original window.")
            certainty = "possibly_sent"
        acknowledged_navigation = first_party_navigation and not undoing and not self.voice_v1 and not delivery_unknown
        # The Mac settles an accepted general step itself. It proves nothing about
        # the goal, and planning continues only from a fresh observation.
        verified = (result["ok"] and result["status"] == "verified" and certainty == "observed_effect"
                    and (independently_verified_drop or not (self.voice_v1 or self.tracked_observations)
                         or self.observation_id == revision + 1))
        if mutation:
            drawing_write = (cmd.kind == CommandKind.CANVAS
                             and cmd.args.get("canvas_op") in ("draw", "handwriting"))
            outcome = JournalStatus.UNCERTAIN
            if certainty == "not_sent" and not partial:
                outcome = JournalStatus.NOT_SENT
            elif verified and not defer_document_receipt and not partial:
                outcome = JournalStatus.VERIFIED
            accepted = (certainty == "dispatched" and result["ok"] and not partial
                        and not drawing_write
                        and cmd.kind not in (CommandKind.TYPE, CommandKind.AX_SET, CommandKind.MAIL))
            # A correlated response to first-party navigation or a partial
            # placement preserves the existing checked in-session Undo path.
            # A timeout or transport loss never qualifies.
            reason = "unknown_effect"
            if partial or acknowledged_navigation:
                reason = "navigation_reply"
            elif accepted:
                reason = "accepted"
            if not self._record_effect(outcome, reason=reason):
                result = dict(ok=False, status="handoff", reason="I couldn’t save the result. Please check the app.")
                certainty = "possibly_sent"
            elif (partial or certainty == "not_sent"
                  or (certainty == "dispatched" and not drawing_write)
                  or acknowledged_navigation
                  or outcome == JournalStatus.VERIFIED):
                if (outcome == JournalStatus.VERIFIED and effect and effect.mail_operation == "prepare"
                        and mail.proof_matches("prepare", result.get("evidence"), effect.mail_keep)):
                    # Swift uses the same rows.count and request.keep for both proofs.
                    expected = result["evidence"].replace("Mail selection", "Mail archive", 1)
                    self.mail_selection = (self.observation_id, expected)
                motion = self._motion_refusal
                if motion and motion.received and effect and motion.command == effect.command_id == cmd_id:
                    motion.settled = (outcome == JournalStatus.NOT_SENT and not effect.interrupted
                                      and not effect.timed_out and result.get("status") == "failed")
                if self._draft_decline and self._draft_decline.command == cmd_id:
                    self._draft_decline.settled = (outcome == JournalStatus.NOT_SENT and effect is not None
                                                   and not effect.interrupted and not effect.timed_out
                                                   and result.get("status") == "declined")
                if outcome == JournalStatus.NOT_SENT and effect and effect.blankness:
                    # Call-local only. Never put native evidence in a wire result.
                    if effect.blankness.consume(self, effect, result) and document_proofs is not None:
                        document_proofs.append(effect.blankness)
                self.pending_effect = None
            elif (self.pending_effect and not self.pending_effect.interrupted
                  and delivery_unknown and result.get("status") == "timeout"):
                self.pending_effect = replace(self.pending_effect, timed_out=True, deferred_mail_outcome=None)
                if effect and effect.deferred_mail_outcome:
                    await self._settle_mail(effect.deferred_mail_outcome)
            if drawing_write and certainty == "dispatched" and not verified:
                result = dict(
                    ok=False,
                    status="unverified",
                    reason=result.get("evidence") or "I sent the gesture but couldn’t verify the change on the canvas.",
                )
                certainty = "possibly_sent"
        record_outcome(cmd_id, result["ok"], failed_reason=(None if result["ok"] else result.get("status")))
        if partial or result["status"] == "verified":
            if undoing:
                # A partial restoration updates the native entry in place.
                if not partial:
                    self.undo_stack.pop()
            elif cmd.kind in (CommandKind.MOVE_WINDOW, CommandKind.MAXIMIZE):
                if partial or result.get("evidence") == "AX position and size matched":
                    self.undo_stack.append(UndoEntry(cmd_id, target))
                    self.undo_stack = self.undo_stack[-32:]
            # Mail always requires review before dispatch. Only the verified
            # no-input receipt can establish that the window inverse survives.
            elif not cmd.is_read_only and not (
                cmd.kind == CommandKind.MAIL and cmd.args.get("operation") in ("read", "search")
                and not partial and result["ok"] and result.get("approved") is True and certainty == "not_sent"
            ):
                self.undo_stack.clear()
        elif not cmd.is_read_only and result.get("dispatch_certainty") != "not_sent":
            self.undo_stack.clear()
        if (cmd.kind == CommandKind.SCROLL and result["ok"] and result["status"] == "verified"
                and self.tracked_observations
                and certainty == "observed_effect" and str(result.get("evidence") or "").strip()
                and self.observation_id == revision + 1 and self.mode == proposed_mode
                and scroll_target and scroll_target == self._scroll_target() and scroll_scope == self.scope_id):
            self.scroll_memory.note(cmd, session_id=self.session_id, mode=self.mode.value,
                                    target=scroll_target, status="verified", now_s=time.monotonic(),
                                    scope_id=scroll_scope)
        if destination and result["ok"] and result["status"] == "verified":
            self.last_app = APP_NAMES[destination]
        if (observed_plan is not None and observed_plan is self._plan_observation
                and verified and result["ok"] and not partial and not defer_document_receipt
                and self.observation_id == entry_revision + 1 and not self.pending_effect):
            self._verified_command = cmd_id, cmd.kind.value, self._plan_target()
        return {**result, "dispatch_certainty": certainty, "cmd_id": cmd_id, "dispatched": True}

    def _reconcile_dispatch_effect(self, cmd_id: str | None) -> bool:
        """Clear DesktopDispatch.unresolved_command only when the exact cmd_id is reconciled."""
        if cmd_id and isinstance(self.desktop, DesktopDispatch):
            return self.desktop.reconcile_unresolved(cmd_id)
        return False

    async def _settle_mail(self, outcome: JournalStatus) -> bool:
        effect = self.pending_effect
        if (not effect or not effect.timed_out or self.stopped or effect.interrupted
                or effect.kind != CommandKind.MAIL
                or (outcome == JournalStatus.VERIFIED and not effect.mail_observation_current(self))
                or not self._record_effect(outcome, reconcile=True)):
            return False
        self.pending_effect = None
        self._reconcile_dispatch_effect(effect.command_id)
        if self.on_mail_settled and self.journal and effect.journal_id:
            await self.on_mail_settled(self, effect.journal_id)
        return True

    def _record_effect(self, outcome: JournalStatus, *, reconcile: bool = False, reason: str = "unknown_effect") -> bool:
        effect = self.pending_effect
        if not self.journal or not effect or not effect.journal_id:
            return True
        try:
            if reconcile:
                return self.journal.reconcile(effect.journal_id, outcome)
            return self.journal.mark(effect.journal_id, outcome,
                                     reason=reason if outcome == JournalStatus.UNCERTAIN else outcome.value)
        except (OSError, sqlite3.Error, ValueError):
            return False

    def settle_document_effect(self, cmd_id: str | None) -> bool:
        """Release the write fence after the live planner verifies the document receipt."""
        effect = self.pending_effect
        if (not effect or effect.command_id != cmd_id or effect.interrupted or self.stopped
                or effect.kind not in (CommandKind.NEW_DOCUMENT, CommandKind.TYPE, CommandKind.AX_SET)
                or self.observation_id != effect.revision + 1 or self.observation_invalidated.is_set()):
            return False
        origin = None
        if effect.kind == CommandKind.NEW_DOCUMENT and self.general_act and self.tracked_observations:
            origin = effect.creation_scan
            if (not origin or origin.command_id != cmd_id or not effect.document_task
                    or not origin.current(self, effect.document_task)):
                return False
        if not self._record_effect(JournalStatus.VERIFIED, reconcile=True):
            return False
        if effect.kind == CommandKind.NEW_DOCUMENT:
            self._document_origin = origin or CreatedDocument.verified(self, effect)
        self.pending_effect = None
        self._reconcile_dispatch_effect(effect.command_id)
        return True

    async def _create_for_selection(self, task: TaskRecord, plan: InstantMatch, trace: dict) -> list[dict]:
        # Ordinary plans stay in one scope. Launch and creation each end a
        # single-step plan. Only a verified transition can start the next one.
        results = []
        app = "com.apple.TextEdit"
        for command in plan.commands:
            before = self.observation_id, self.scope_id, self.mode, self.target_app
            if not self.scope_id or self.scan_status != "complete" or self.active_app not in (app, "com.apple.Notes"):
                task.status, task.summary = "stale", "I couldn’t verify the window."
                break
            step = await self._execute_plan(task, [command], "instant:local", trace_context=trace, native_paragraph=True)
            results.extend(step)
            if not step or not step[-1]["ok"] or command.kind == CommandKind.TYPE:
                break
            if (step[-1]["status"] != "verified" or step[-1].get("dispatch_certainty") != "observed_effect"
                    or self.observation_id != before[0] + 1 or not self.scope_id or self.active_app != app
                    or (self.mode, self.target_app) != before[2:] or self.scan_status != "complete"
                    or self.observation_invalidated.is_set() or self.stopped or self.capture_held
                    or self.scope_revoked or self.has_secure_control()
                    # TextEdit can launch into a standalone Open dialog. Only
                    # native new_document may validate and leave that panel.
                    or (self.transient_layer and not (
                        command.kind == CommandKind.OPEN and self.transient_layer == "AXWindow"))
                    or challenge_visible(self.elements)
                    or (command.kind == CommandKind.NEW_DOCUMENT and self.scope_id == before[1])):
                task.status, task.summary = "stale", "I couldn’t confirm the new TextEdit window."
                break
        return results

    async def _execute_plan(self, task: TaskRecord, commands: list[Command], provider: str,
                            summary: str = "", *, routine_target: str | None = None, native_paragraph: bool = False,
                            trace_context: dict[str, Any] | None = None) -> list[dict[str, Any]]:
        results = []
        if not commands or len(commands) > 24:
            task.status = "blocked"
            task.summary = "Plan is empty or exceeds the 24 action limit"
            return results
        if self.scoped_background and sum(not c.is_read_only for c in commands) > 1:
            task.status, task.summary = "blocked", "Queue only one change per app."
            return results
        scope = self.scope_id, self.mode, self.target_app
        routine_window = self.observed_window_id
        original = dict(self.elements) if routine_target else {}
        for index, cmd in enumerate(commands):
            if routine_target is not None and self.active_app != routine_target:
                task.status, task.summary = "blocked", "The routine's app is no longer in front."
                return results
            if routine_target and index:
                if (not routine_window or self.observed_window_id != routine_window
                        or self.scan_status != "complete"):
                    task.status, task.summary = "stale", "Stopped. I could not verify the original routine window."
                    return results
                if cmd.element_ref is not None:
                    # A ref is local to one scan. Preserve the initial binding,
                    # never fuzzy-match a different label after the first input.
                    old = original[cmd.element_ref]
                    matches = [e for e in self.elements.values() if (e.role, e.label) == (old.role, old.label)]
                    if (not old.label or len(matches) != 1 or not matches[0].enabled or matches[0].secure
                            or matches[0].ambiguous or getattr(matches[0], "same_label", None)):
                        task.status, task.summary = "stale", f"Stopped before step {index + 1}. The control changed."
                        return results
                    cmd = parse_command(cmd.raw.replace(f"#{old.ref}", f"#{matches[0].ref}", 1))
            revision = self.observation_id
            before = self.active_app
            step_ctx = None
            if trace_context is not None:
                step_ctx = {
                    **trace_context,
                    "revision": revision,
                    "attempt_id": f"{task.task_id}:step:{index + 1}",
                }
            result = await self.process_command(cmd, provider_name=provider, task=task, native_paragraph=native_paragraph,
                                                literal_input=provider == "instant:local",
                                                trace_context=step_ctx)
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
            if result["status"] in ("verified", "dispatched") and any(
                not c.is_read_only for c in commands[index + 1:]
            ):
                if (self.observation_id != revision + 1 or not self.active_app
                        or self.observation_invalidated.is_set() or self.stopped or self.capture_held
                        or self.scope_revoked or scope != (self.scope_id, self.mode, self.target_app)
                        or self.scan_status not in (None, "complete") or self.transient_layer
                        or self.has_secure_control() or challenge_visible(self.elements) or
                        (cmd.kind != CommandKind.OPEN and before != self.active_app)):
                    task.status = "stale"
                    task.summary = (f"Stopped after step {index + 1} ({result['status']}). "
                                    f"Step {index + 2} was not sent. I need a fresh observation "
                                    "of the expected app without a dialog or security check.")
                    return results
        if sent := sum(r["status"] == "dispatched" for r in results):
            task.status = "dispatched"
            task.summary = sent_summary(sent)
        elif task.commands_verified:
            task.status = "completed"
            task.summary = summary or f"Verified {task.commands_verified} desktop action(s)"
        elif self.mode in (ExecutionMode.DRY_RUN, ExecutionMode.GUIDE):
            task.status = "preview"
            task.summary = f"Preview only: {len(results)} command(s)"
        else:
            task.status = "response"
            task.summary = summary or "No desktop action executed"
        return results

    def capability_execution_context(
        self,
        *,
        reviewed_edit_lease: bool = False,
        text_sharing: bool | None = None,
        in_flight_cmd_id: str | None = None,
    ) -> CapabilityExecutionContext:
        """Build a live owner snapshot for registered capability validation and dispatch."""
        sharing_ok = self.shares_control_context() if text_sharing is None else bool(text_sharing)
        observed: set[CapabilityFact] = set()
        if sharing_ok:
            observed.add(CapabilityFact.TEXT_SHARING)
        window_ok = bool(
            self.active_app
            and self.active_app in APP_NAMES
            and not self.observation_invalidated.is_set()
            and not self.capture_held
            and not self.scope_revoked
            and not self.transient_layer
            and self.scan_status in (None, "complete")
            and (
                self.observed_window_id is not None
                or self.scope_id is not None
                or self.observation_id > 0
            )
        )
        if window_ok:
            observed.add(CapabilityFact.WINDOW)
            focused = [
                el for el in self.elements.values()
                if el.focused and el.enabled and not el.secure and not el.ambiguous
            ]
            if len(focused) == 1:
                observed.add(CapabilityFact.FOCUSED)

        pending_other = (
            self.pending_effect is not None
            and self.pending_effect.command_id != in_flight_cmd_id
        )
        other_unresolved = bool(self.other_history and self.other_history.unresolved_count() > 0)
        journal_unresolved = False
        if self.journal:
            if (
                in_flight_cmd_id is not None
                and self.pending_effect is not None
                and self.pending_effect.command_id == in_flight_cmd_id
                and self.pending_effect.journal_id
            ):
                journal_unresolved = self.journal.unresolved_count() > 1
            else:
                journal_unresolved = self.journal.unresolved_count() > 0
        desktop_unresolved = (
            isinstance(self.desktop, DesktopDispatch)
            and self.desktop.unresolved_command is not None
            and self.desktop.unresolved_command != in_flight_cmd_id
        )
        known_elements = (
            frozenset(self.elements)
            if (self.elements or self.scan_status == "complete")
            else None
        )
        undoable_origins = {
            entry.cmd_id: entry.bundle
            for entry in self.undo_stack
            if entry.bundle in APP_NAMES
        }
        return CapabilityExecutionContext(
            mode=self.mode,
            drive_consent=self.safety.drive_consent,
            general_actions=self.general_act,
            reviewed_edit_lease=bool(reviewed_edit_lease),
            text_sharing=sharing_ok,
            active_app=self.active_app,
            observed_facts=frozenset(observed),
            observation_id=self.observation_id,
            scope_id=self.scope_id,
            window_id=self.observed_window_id,
            capture_generation=self.capture_generation,
            stopped=self.stopped,
            observation_invalidated=self.observation_invalidated.is_set(),
            capture_held=self.capture_held,
            scope_revoked=self.scope_revoked,
            has_secure_control=self.has_secure_control(),
            has_unresolved_effect=(
                pending_other or other_unresolved or journal_unresolved or desktop_unresolved
            ),
            known_elements=known_elements,
            undoable_origins=undoable_origins,
        )

    async def execute_capability_plan(
        self,
        steps: list[dict[str, Any]] | tuple[Any, ...],
        *,
        task: TaskRecord | None = None,
        provider_name: str = "capability:registry",
        reviewed_edit_lease: bool = False,
        text_sharing: bool | None = None,
        require_observation_advance: bool = True,
    ) -> CapabilityPlanOutcome:
        """Execute a registered capability plan through SafetyGate, PermitIssuer, and DesktopDispatch."""
        plan_to_wire: dict[str, str] = {}

        def _ctx() -> CapabilityExecutionContext:
            return self.capability_execution_context(
                reviewed_edit_lease=reviewed_edit_lease,
                text_sharing=text_sharing,
            )

        async def _dispatch_step(
            normalized_step: dict[str, Any],
            descriptor: Any,
            _ctx_snapshot: CapabilityExecutionContext,
            verified_facts: frozenset[CapabilityFact],
            _undo_origins: dict[str, str],
        ) -> dict[str, Any]:
            is_undo = (
                descriptor.capability == CommandKind.MOVE_WINDOW
                and _normalize_window_position(normalized_step["parameters"]["position"]) == "undo"
            )
            if is_undo:
                origin_plan_id = normalized_step["parameters"]["value"]
                wire_origin = plan_to_wire.get(origin_plan_id, origin_plan_id)
                if (
                    not self.undo_stack
                    or self.undo_stack[-1].cmd_id != wire_origin
                    or self.undo_stack[-1].bundle != self.active_app
                ):
                    return {
                        "ok": False,
                        "status": "stale",
                        "reason": "No matching verified window move to undo",
                        "dispatched": False,
                        "dispatch_certainty": DispatchCertainty.NOT_SENT,
                    }
                cmd = Command(CommandKind.UNDO, "undo", {"steps": 1})
            else:
                cmd = step_to_command(normalized_step)

            prior_pending = self.pending_effect
            desktop = self.desktop if isinstance(self.desktop, DesktopDispatch) else None
            if desktop is not None:
                prev_provider = desktop._capability_context_provider
                prev_require = desktop._require_registered_capabilities
                prev_tags = desktop._allow_server_tags
                prev_facts = desktop._active_verified_facts
                prev_origins = desktop._active_undo_origins

                expected_target = (
                    _ctx_snapshot.canonical_app,
                    _ctx_snapshot.scope_id,
                    _ctx_snapshot.window_id,
                )
                expected_obs = _ctx_snapshot.observation_id

                def _in_flight_ctx() -> CapabilityExecutionContext:
                    in_flight = (
                        self.pending_effect.command_id
                        if self.pending_effect is not None and self.pending_effect is not prior_pending
                        else None
                    )
                    lease_active = bool(
                        reviewed_edit_lease
                        or (in_flight is not None and in_flight.startswith("review-"))
                    )
                    live_ctx = self.capability_execution_context(
                        reviewed_edit_lease=lease_active,
                        text_sharing=text_sharing,
                        in_flight_cmd_id=in_flight,
                    )
                    if live_ctx.observation_id != expected_obs:
                        raise CapabilityRejection("target observation changed before dispatch", status="stale")
                    if (
                        (CapabilityFact.WINDOW in descriptor.requires or CapabilityFact.FOCUSED in descriptor.requires)
                        and (live_ctx.canonical_app, live_ctx.scope_id, live_ctx.window_id) != expected_target
                    ):
                        raise CapabilityRejection("verified target drifted before dispatch", status="stale")
                    return live_ctx

                desktop.bind_capability_context(
                    _in_flight_ctx,
                    require_registered=True,
                    allow_server_tags=True,
                )
                desktop._active_verified_facts = verified_facts
                desktop._active_undo_origins = {
                    entry.cmd_id: APP_NAMES[entry.bundle].lower()
                    for entry in self.undo_stack
                    if entry.bundle in APP_NAMES
                }
                try:
                    result = await self.process_command(cmd, provider_name=provider_name, task=task)
                finally:
                    desktop._active_verified_facts = prev_facts
                    desktop._active_undo_origins = prev_origins
                    desktop.bind_capability_context(
                        prev_provider,
                        require_registered=prev_require,
                        allow_server_tags=prev_tags,
                    )
            else:
                result = await self.process_command(cmd, provider_name=provider_name, task=task)

            if result.get("ok") and result.get("status") == "verified" and isinstance(result.get("cmd_id"), str):
                plan_to_wire[normalized_step["cmd_id"]] = result["cmd_id"]
            return result

        def _unresolved() -> str | None:
            if self.pending_effect is not None:
                return self.pending_effect.command_id
            if isinstance(self.desktop, DesktopDispatch) and self.desktop.unresolved_command is not None:
                return self.desktop.unresolved_command
            if self.journal and self.journal.unresolved_count() > 0:
                return "journal_unresolved"
            if self.other_history and self.other_history.unresolved_count() > 0:
                return "other_history_unresolved"
            return None

        def _mark_unresolved(cid: str) -> None:
            if isinstance(self.desktop, DesktopDispatch):
                self.desktop.unresolved_command = cid

        outcome = await execute_capability_plan(
            steps,
            context_provider=_ctx,
            dispatch_step=_dispatch_step,
            unresolved_provider=_unresolved,
            mark_unresolved=_mark_unresolved,
            require_observation_advance=require_observation_advance,
        )
        if task is not None:
            task.commands_dispatched += outcome.dispatched_count
            task.commands_verified += outcome.verified_count
            if not outcome.ok:
                task.commands_blocked += 1
                task.status = outcome.status
                task.summary = outcome.reason or outcome.status
            else:
                task.status = "completed"
                task.summary = f"Verified {outcome.verified_count} registered capability step(s)"
        return outcome

    def checkpoint(self, task: TaskRecord) -> tuple:
        # Session limits follow the task across reconnects. Unknown usage
        # stays charged even if the original transport has gone away.
        b = self.budget
        usage = BudgetGuard(max_usd=b.max_usd, max_tokens=b.max_tokens, max_calls=b.max_calls,
                            calls=b.calls + sum(r.status == "pending" for r in b.reservations),
                            spent_usd=b.spent_usd, reserved_usd=b.reserved_usd,
                            price_unknown=b.price_unknown, provider_managed_attempts=b.provider_managed_attempts,
                            input_tokens=b.input_tokens, reserved_tokens=b.reserved_tokens, output_tokens=b.output_tokens,
                            cache_read_tokens=b.cache_read_tokens, cache_creation_tokens=b.cache_creation_tokens,
                            carried_usd=b.committed_by_vendor())
        notes = task.notes_tie[0] if task.notes_tie else THIS_MAC
        return task, self.route_digest(), usage, self.session_id, *task.checkpoint_target, notes

    def _no_model(self, task: TaskRecord) -> dict:
        task.status = "blocked"
        task.summary = "Pip needs a model for this"
        return {"task": task.to_dict(), "results": [], "route": "planner",
                "provider_error": "no_model", "budget": self.budget.report()}

    async def resume_task(self, saved: tuple | None, request: str) -> dict:
        self.app_hints = None

        def blocked():
            return dict(task=dict(status="blocked", summary="Cannot safely resume. Check the target and remaining work."))

        if self.privacy.scrub_request(request)[1]:
            return self.private_request_stop()
        if (not saved or self.stopped or self.mode != ExecutionMode.DRIVE
                or getattr(self, "scoped_background", False) or not self.safety.drive_consent):
            return blocked()
        task, route, usage, old_session, app, window, *notes = saved
        # A new foreground connection cannot promote an old background request.
        if task.mode != ExecutionMode.DRIVE.value:
            return blocked()
        # Without a record of who used the app notes, the task may only continue on this Mac.
        notes_company = notes[0] if notes else THIS_MAC
        if self.privacy.scrub_request(task.text)[1] or any(
                self.privacy.scrub_request(step["request"])[1] for step in task.steps):
            return self.private_request_stop()
        if (task.canvas_dispatched or not task.resumable or task.attempts >= 128 or task.active_seconds >= 1200
                or self.session_id == old_session or self.route_digest() != route or self.pending_effect or not self.desktop
                or not app or not window or (self.active_app, self.observed_window_id) != (app, window)
                or not self.scope_id or self.scope_revoked or self.capture_held
                or self.has_secure_control() or self.observation_invalidated.is_set()
                or self.scan_status != "complete" or self.transient_layer or challenge_visible(self.elements)
                or not self.review_enabled or self.review
                or (task.checkpoint_context and task.checkpoint_context != target_context(self.elements))):
            return blocked()
        if not self.router.specs:
            return self._no_model(task)
        goal = task.text
        parked_archive = False
        refusal_cue = request
        if request.strip().casefold() != "resume":
            raw_correction = request.strip()
            done = [s["request"] for s in task.steps if s["done"]]
            remaining = " then ".join(s["request"] for s in task.steps if not s["done"])
            archive = ArchiveRevision.from_remaining(remaining)
            parked_archive = archive is not None
            if ambiguous_relative_date(raw_correction):
                return blocked()
            resolved_day = correction_date(raw_correction)
            if not resolved_day:
                correction = re.fullmatch(
                    r"(?P<cue>actually|instead|darasal|no|nahi|nahin|दरअसल|नहीं)(?: *, *| +)(?P<goal>.+)",
                    raw_correction,
                    re.I,
                )
                if not correction:
                    return blocked()
                change = revise_remaining(app, remaining, correction["goal"])
                if not change:
                    return blocked()
                # “Nahi, newest N rakho” corrects a bound count on a parked Mail task.
                if (app == mail.APP and archive and archive.account and archive.mailbox and archive.count
                        and re.match(r"nahi *,", raw_correction, re.I)
                        and correction["goal"].casefold().startswith("newest ")
                        and (mail.localized_correction(correction["goal"]) or 0) > 0):
                    refusal_cue = ""
                if match := re.fullmatch(rf"use ({DAY})", change, re.I):
                    resolved_day = match[1]
                else:
                    goal = " then ".join([*done, change])
            if resolved_day:
                revised = revise_pending_date(task.text, task.steps, len(task.verified_prefix), resolved_day)
                if revised is None:
                    return blocked()
                goal = revised
            # A correction to a pending placement cannot switch windows,
            # add another action or silently drop the placement guard.
            placement = opened_window_scope(task.text, task.steps)
            if len(done) == 1:
                revised_scope = opened_window_scope(goal, task_steps(goal))
                if revised_scope != placement or (placement and len(task.verified_prefix) != 1):
                    return blocked()
        if mail_negation_refusal(goal, refusal_cue, active_app=app, parked_archive=parked_archive):
            return blocked()
        screened, redactions = self.privacy.scrub_request(goal)
        if redactions:
            return self.private_request_stop()
        self.vision.forget_earlier()
        task.text = screened
        task.redirected |= request.strip().casefold() != "resume"
        task.resumed = True
        task.resume_id = str(uuid.uuid4())
        task.status = "running"
        self.tasks[task.task_id] = task
        self.budget.calls += usage.calls
        if usage.max_calls is not None:
            self.budget.max_calls = (usage.max_calls if self.budget.max_calls is None
                                     else min(self.budget.max_calls, usage.max_calls))
        self.budget.max_tokens = min(self.budget.max_tokens, usage.max_tokens)
        self.budget.max_usd = min(self.budget.max_usd, usage.max_usd)
        self.budget.spent_usd += usage.spent_usd
        self.budget.reserved_usd += usage.reserved_usd
        self.budget.reserved_tokens += usage.reserved_tokens
        self.budget.price_unknown |= usage.price_unknown
        self.budget.provider_managed_attempts += usage.provider_managed_attempts
        self.budget.input_tokens += usage.input_tokens
        self.budget.cache_read_tokens += usage.cache_read_tokens
        self.budget.cache_creation_tokens += usage.cache_creation_tokens
        self.budget.output_tokens += usage.output_tokens
        for vendor, usd in usage.carried_usd.items():
            self.budget.carried_usd[vendor] = self.budget.carried_usd.get(vendor, 0.0) + usd
        try:
            self.budget.check_before_call()
        except BudgetExceededError:
            task.status, task.summary = "blocked", "User spend or token limit reached"
            return dict(task=task.to_dict())
        try:
            with self.router.task_scope(notes_company) as task.notes_tie:
                return await run_live_plan(self, task, task.text, redactions, max_turns=128 - task.attempts,
                                           deadline=1200 - task.active_seconds, resuming=True)
        finally:
            self._forget_task_plan()
            self.vision.forget_earlier()

    @staticmethod
    def private_request_stop() -> dict:
        # Ephemeral response only. Do not create a task, progress record or resume ID.
        return dict(task=dict(status="blocked", resumable=False, summary=PrivacyShield.REQUEST_BLOCKED),
                    results=[])

    def local_command(self, text: str) -> InstantMatch | None:
        """What this request means without a model, on the current observation."""
        # A quoted first edit with a named field in the request needs the
        # planner's ordered target checks. Keep other dictation literal.
        if self.general_act and re.match(r"^type\s", text.strip(), re.I):
            edits, _ = field_assignments(text)
            if edits and edits[0].clause == 0:
                return None
        return match_instant_command(
            text, last_app=self.last_app,
            elements=self.elements if self.scan_status == "complete" else None,
            followup=self.scroll_memory.receipt,
            followup_context=ScrollFollowupContext(self.session_id, self.mode.value,
                                                   self._scroll_target(), time.monotonic(), self.scope_id),
        )

    async def run_task(self, text: str, *, routine_param: str = "", native_paragraph: bool = False,
                       speech_start_ns: int | None = None,
                       preliminary_receipts: list[dict] | None = None, early: bool = False) -> dict[str, Any]:
        """Run an end-to-end user request through instant, routine, and planner paths.

        `early` marks words heard before the user finished. They may only run as a local command.
        """
        try:
            with self.router.task_scope():
                return await self._run_task(
                    text,
                    routine_param=routine_param, native_paragraph=native_paragraph,
                    speech_start_ns=speech_start_ns,
                    preliminary_receipts=preliminary_receipts,
                    early=early,
                )
        finally:
            self._forget_task_plan()
            self.app_hints = None
            self.vision.forget_earlier()

    async def _run_task(self, text: str, *, routine_param: str, native_paragraph: bool = False,
                        speech_start_ns: int | None = None,
                        preliminary_receipts: list[dict] | None = None, early: bool = False) -> dict[str, Any]:
        admission_ns = now_monotonic_ns()
        entry_revision = self.observation_id
        scrubbed_text, redactions = self.privacy.scrub_request(text)
        if redactions or self.privacy.scrub_request(routine_param)[1]:
            return self.private_request_stop()

        if any(e.role == "CanopyPrivateWindow" for e in self.elements.values()):
            return dict(task=dict(status="blocked", resumable=False, summary=PRIVATE_WINDOW), results=[])
        if refusal := mail_negation_refusal(scrubbed_text, active_app=self.active_app):
            return dict(task=dict(status="blocked", resumable=False, summary=refusal), results=[])

        notes = current_app_notes.get()
        instant = routine = None
        # A reviewed preview explicitly asks the planner to consider the selected notes.
        if native_paragraph or reserved_paragraph_request(scrubbed_text):
            instant = native_paragraph_command(scrubbed_text) if native_paragraph and notes is None else None
            if instant is None:
                return dict(task=dict(status="blocked", resumable=False, summary="Select the text in TextEdit first."),
                            results=[])
        elif notes is None or not notes.reviewed:
            instant = self.local_command(scrubbed_text)
            if instant is None:
                routine = self.routines.get(scrubbed_text)
        if early and instant is None:
            return dict(task=dict(status="blocked", resumable=False, summary="Waiting for the rest of the request."),
                        results=[])
        if routine:
            for template in (routine.request_template, *(step.text for step in routine.steps)):
                if self.privacy.scrub_request(template.replace(PLACEHOLDER, routine_param))[1]:
                    return self.private_request_stop()
        self.stream_guard.begin_turn()
        self.vision.forget_earlier()
        task_id = f"task_{uuid.uuid4().hex[:8]}"
        task = TaskRecord(task_id=task_id, text=scrubbed_text, mode=self.mode.value,
                          notes_tie=self.router.notes_tie)
        if len(self.tasks) >= 128:
            self.tasks.pop(next(iter(self.tasks)))
        self.tasks[task_id] = task
        self.scroll_memory = ScrollFollowupMemory()
        if only_refuses_open(scrubbed_text):
            async with without_app_notes():
                task.status, task.summary = "blocked", "I did not open an app. Please name only the app you want opened."
                return dict(task=task.to_dict(), route="instant", results=[], budget=self.budget.report())
        if instant is not None:
            if instant.intent in {"paragraph", "paragraph_edit"} and (
                    not self.general_act or self.mode != ExecutionMode.DRIVE or
                    (instant.intent == "paragraph_edit" and self.active_app != "com.apple.TextEdit")):
                task.status, task.summary = "blocked", "Use Act with TextEdit."
                return dict(task=task.to_dict(), results=[])
            ctx = {
                "goal_id": task_id,
                "revision": entry_revision,
                "route": "instant",
                "admission_ns": admission_ns,
                "snapshot_ready_ns": now_monotonic_ns() if (self.active_app or self.elements) else None,
                **({"speech_start_ns": speech_start_ns} if speech_start_ns is not None else {}),
            }
            async with without_app_notes():
                if instant.intent == "paragraph":
                    results = await self._create_for_selection(task, instant, ctx)
                else:
                    results = await self._execute_plan(task, instant.commands, "instant:local", instant.spoken_reply,
                                                       trace_context=ctx, native_paragraph=native_paragraph)
            return {
                "task": task.to_dict(),
                "route": "instant",
                "language": instant.language,
                "results": results,
                "budget": self.budget.report(),
            }

        # 3. Try self-healing saved routine
        if routine:
            if not routine.target_app or self.active_app != routine.target_app:
                task.status, task.summary = "blocked", "Bring the routine's app to the front first."
                return dict(task=task.to_dict(), route="routine", results=[], budget=self.budget.report())
            resolution = self.routines.resolve(
                routine,
                elements=list(self.elements.values()),
                param=routine_param,
            )
            if not resolution.needs_planner_handoff:
                ctx = {
                    "goal_id": task_id,
                    "revision": entry_revision,
                    "route": "routine",
                    "admission_ns": admission_ns,
                    "snapshot_ready_ns": now_monotonic_ns() if (self.active_app or self.elements) else None,
                    **({"speech_start_ns": speech_start_ns} if speech_start_ns is not None else {}),
                }
                async with without_app_notes():
                    results = await self._execute_plan(task, resolution.commands, "routine:local",
                                                       routine_target=routine.target_app, trace_context=ctx)
                return {
                    "task": task.to_dict(),
                    "route": "routine",
                    "healed_bindings": resolution.healed_bindings,
                    "results": results,
                    "budget": self.budget.report(),
                }

        request = direct_request(text) if self.mode == ExecutionMode.DRIVE and text == scrubbed_text else None
        if request is None and not self.router.specs:
            async with without_app_notes():
                # A model cannot help with these, so do not ask the user to connect one.
                if (self.mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND) and self.desktop is not None
                        and (reason := user_handoff(self, scrubbed_text))):
                    task.status, task.summary = "handoff", reason
                    return dict(task=task.to_dict(), route="planner", results=[], budget=self.budget.report())
                if (self.mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND) and self.desktop is not None
                        and (browser := browser_request(scrubbed_text)) and browser[0] == "copy"
                        and getattr(self.bound_browser_workflow, "original_document", "")):
                    return await run_live_plan(self, task, scrubbed_text, redactions, admission_ns=admission_ns)
                return self._no_model(task)
        if current_app_notes.get() is not None:
            task.resumable = False

        # Only the preview path may use a complete batch from the model.
        if self.mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            if self.desktop is None:
                task.status = "unavailable"
                task.summary = "No authenticated desktop"
                fail_trace = AttemptTrace(
                    goal_id=task_id,
                    revision=entry_revision,
                    attempt_id=f"{task_id}:planner:0",
                    route="planner",
                    clock_origin=DEFAULT_CLOCK_ORIGIN,
                )
                fail_trace.mark("admission", monotonic_ns=admission_ns)
                fail_trace.mark("visible_response")
                self.telemetry.finalize_trace(
                    fail_trace,
                    cmd_id=self.next_cmd_id(),
                    command="plan",
                    mode=self.mode.value,
                    provider="none",
                    ok=False,
                    failed_reason="unavailable",
                )
                return {"task": task.to_dict(), "results": [], "route": "planner"}
            if request is not None:
                async with without_app_notes():
                    return await run_live_plan(self, task, scrubbed_text, redactions, admission_ns=admission_ns,
                                               request=request, speech_start_ns=speech_start_ns)
            return await run_live_plan(
                self, task, scrubbed_text, redactions, admission_ns=admission_ns,
                speech_start_ns=speech_start_ns, preliminary_receipts=preliminary_receipts,
            )

        # 4. General multi-model streaming planner with PrivacyShield audit
        full_prompt = describe(self, [], scrubbed_text)
        if full_prompt is None:
            task.status, task.summary = "blocked", PRIVATE_WINDOW
            return dict(task=task.to_dict(), route="planner", results=[], budget=self.budget.report())
        if self.needs_shared_name(scrubbed_text):
            task.status, task.summary = "blocked", self.sharing_needed()
            return dict(task=task.to_dict(), route="planner", results=[], budget=self.budget.report())
        frame = self.latest_frame_jpeg if self.frame_observation == self.observation_id else None
        reply_revision = entry_revision, self.vision.revision
        snapshot_ready_ns = now_monotonic_ns()
        if hasattr(self.router, "last_timing"):
            self.router.last_timing = None
        usage_plan = self.telemetry.begin(self) if isinstance(self.telemetry, UsageRecorder) else None
        try:
            with previewing(self.reply_stream):
                provider_used, lines, inference_ms = await self.router.stream_plan(
                    prompt=full_prompt,
                    frame_jpeg=frame,
                )
        except AppNotesWindowChanged:
            task.status, task.summary = "stale", WINDOW_CHANGED
            return dict(task=task.to_dict(), route="planner", results=[], budget=self.budget.report())
        except (Exception, asyncio.CancelledError) as exc:
            cancelled = isinstance(exc, asyncio.CancelledError)
            if cancelled and usage_plan is None:
                raise
            fail_trace = AttemptTrace(
                goal_id=task_id,
                revision=entry_revision,
                attempt_id=f"{task_id}:planner:error",
                route="planner",
                clock_origin=DEFAULT_CLOCK_ORIGIN,
            )
            if usage_plan is not None:
                usage_plan.attempts.append(fail_trace.attempt_id)
            fail_trace.mark("admission", monotonic_ns=admission_ns)
            fail_trace.mark("snapshot_readiness", monotonic_ns=snapshot_ready_ns)
            last_timing = getattr(self.router, "last_timing", None)
            if isinstance(last_timing, dict) and last_timing.get("first_output_ns") is not None:
                fail_trace.mark("first_model_output", monotonic_ns=int(last_timing["first_output_ns"]))
            fail_trace.mark("visible_response")
            failed_provider = (
                str(last_timing.get("provider"))
                if isinstance(last_timing, dict) and last_timing.get("provider")
                else "none"
            )
            self.telemetry.finalize_trace(
                fail_trace,
                cmd_id=self.next_cmd_id(),
                command="plan",
                mode=self.mode.value,
                provider=failed_provider,
                ok=False,
                failed_reason="cancelled" if cancelled else "planner_error",
            )
            if cancelled:
                raise
            if isinstance(exc, SubscriptionError):
                task.status = "blocked"
                task.summary = (exc.detail if exc.code == "host_refused" else f"Subscription planner unavailable ({exc.code}).")
                return {"task": task.to_dict(), "results": [], "route": "planner",
                        "provider_error": exc.code, "budget": self.budget.report()}
            if isinstance(exc, ImageRouteError):
                task.status = "blocked"
                task.summary = str(exc)
                return {"task": task.to_dict(), "results": [], "route": "planner",
                        "provider_error": "image_route_unavailable", "budget": self.budget.report()}
            raise
        proposal_done_ns = now_monotonic_ns()
        last_timing = getattr(self.router, "last_timing", None)
        first_output_ns: int | None = None
        external_intervals: dict[str, dict[str, Any]] = {}
        if isinstance(last_timing, dict) and last_timing.get("clock_origin") == DEFAULT_CLOCK_ORIGIN:
            if last_timing.get("first_output_ns") is not None:
                first_output_ns = int(last_timing["first_output_ns"])
            if last_timing.get("completed_ns") is not None:
                proposal_done_ns = int(last_timing["completed_ns"])
        else:
            external_intervals["provider_reported_inference_ms"] = {
                "clock_origin": "provider.reported",
                "duration_ms": inference_ms,
                "detail": "separate_clock_origin",
            }
        if provider_used.partition(":")[0] not in SUBSCRIPTION_ROUTES:
            self.privacy.record_egress(
                provider=provider_used, redactions=redactions, frame_included=frame is not None,
                target_app=self.target_app, char_count=prompt_chars(self.router, full_prompt),
            )

        # A replacement scan clears the invalidation event. Neither that scan
        # nor a retired one can authorize a reply to the original question.
        if ((self.observation_invalidated.is_set() or self.observation_id != entry_revision)
                and local_question(self, task.text)):
            task.status, task.summary = "stale", "The window changed. Ask again in the current window."
            return dict(task=task.to_dict(), route="planner", results=[], budget=self.budget.report())

        plan_ctx = {
            "usage_plan": usage_plan,
            "goal_id": task_id,
            "revision": entry_revision,
            "route": f"planner:{provider_used}",
            "admission_ns": admission_ns,
            "snapshot_ready_ns": snapshot_ready_ns,
            "first_output_ns": first_output_ns,
            "proposal_done_ns": proposal_done_ns,
            "external_intervals": external_intervals,
        }
        try:
            commands = [cmd for line in lines if (cmd := parse_command(line)) is not None]
        except CommandParseError:
            task.status = "parse_error"
            task.summary = "Invalid plan. No commands dispatched."
            err_trace = self._make_trace(
                cmd_id=self.next_cmd_id(),
                provider_name=provider_used,
                task=task,
                admission_ns=admission_ns,
                revision=entry_revision,
                trace_context=plan_ctx,
            )
            err_trace.mark("visible_response")
            self.telemetry.finalize_trace(
                err_trace,
                cmd_id=self.next_cmd_id(),
                command="plan",
                mode=self.mode.value,
                provider=provider_used,
                ok=False,
                failed_reason="parse_error",
            )
            results = []
        else:
            windowless = (self.mode == ExecutionMode.DRY_RUN
                          and not (self.target_app or self.active_app or self.elements or self.screen_authorized
                                   or self.latest_frame_jpeg or notes))
            only_reply = len(commands) == 1 or (windowless and len(commands) == 2
                                                and commands[1].kind == CommandKind.DONE)
            reply = (commands[0] if only_reply and commands[0].kind in
                     (CommandKind.SAY, CommandKind.ANSWER) and commands[0].element_ref is None
                     and "x" not in commands[0].args else None)
            words = (reply.args.get("text") or reply.args.get("markdown", "")) if reply else ""
            if reply and reply_revision != self.reply_revision:
                task.status, task.summary = "stale", "The window changed."
                results = []
            elif reply and (not self.reply_allowed() or not safe_reply(self.privacy, words)):
                task.status, task.summary = "blocked", "Pip withheld the reply."
                results = []
            elif any(self.hides_control_name(cmd.element_ref, provider_used) for cmd in commands):
                task.status, task.summary = "blocked", self.sharing_needed(provider_used)
                results = []
            else:
                results = await self._execute_plan(task, commands, provider_used, trace_context=plan_ctx)
                if reply and task.status == "preview":
                    if reply_revision != self.reply_revision or not self.reply_allowed():
                        task.status, task.summary = "stale", "The window changed."
                        results = []  # Preview command arguments also contain the superseded reply.
                    else:
                        task.reply_revision = reply_revision
                        if self.active_app and notes is None and local_question(self, task.text):
                            # Never echo unbounded command arguments in a local window reply.
                            status, words = planner_answer(reply, question=True)
                            results = []
                            if status != "response":
                                task.status, task.summary = "blocked", "Pip withheld the reply."
                                task.commands_blocked += 1
                        # Window overlays stay out of chat history without an admitted HUD turn.
                        if task.status == "preview" and (self.reply_stream or windowless or reply.kind == CommandKind.SAY):
                            task.summary = words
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

    VOICE_OBSERVATION_TIMEOUT = 5.0
    SPEND_RECORD_TIMEOUT = 5.0

    @staticmethod
    def _background_controls_only(data: dict[str, Any]) -> bool:
        # Swift sends ScreenReading.off even when text sharing is disabled.
        # Check the raw payload before parsing can discard lines marked "off".
        if "screen_text" in data and data["screen_text"] != {"status": "off", "lines": [], "more_rows": 0}:
            return False
        controls = data.get("elements", [])
        return (isinstance(controls, list) and len(controls) <= screen_reading.MAX_ELEMENTS
                and all(isinstance(el, dict) and el.get("role") != screen_reading.ROW for el in controls))

    @staticmethod
    def _valid_voice_controls(controls: Any) -> bool:
        if not isinstance(controls, list) or len(controls) > screen_reading.MAX_ELEMENTS:
            return False
        seen = set()
        for el in controls:
            if not isinstance(el, dict):
                return False
            ref = el.get("ref")
            if type(ref) is not int or ref < 1 or ref in seen:
                return False
            seen.add(ref)
            frame = el.get("frame", [0, 0, 0, 0])
            if (not isinstance(frame, list) or len(frame) != 4
                    or any(type(n) not in (int, float) or not -1e7 < n < 1e7 for n in frame)
                    or any(type(el.get(k, False)) is not bool for k in ("secure", "enabled", "focused", "ambiguous"))
                    or any(not isinstance(el.get(k), str) for k in ("role", "label"))):
                return False
        return True

    def __init__(
        self,
        *,
        host: str = "127.0.0.1",
        port: int = 8765,
        providers: list[ProviderSpec] | None = None,
        decider_backend: str | DecisionConfig = "local",
        owner_token: str | None = None,
        checkpoint_db: Path | None = None,
        journal_db: Path | None = None,
        action_timeout: float = 12.0,
        max_cost_usd: float = 2.00,
        max_tokens: int = 500_000,
        max_calls: int | None = None,
        transport: Any | None = None,
        local_only: bool = False,
        integration_mode: str = "canopy_uses_planner",
        subscription_allow_cloud: bool = False,
        subscription_allow_fallback: bool = False,
        subscription_provider_billing: str | None = None,
        realtime_hints_connector: Any | None = None,
        live_provider: str | None = None,
        live_connector: Any = connect_hosted,
        legacy_placeholder: bool = False,
    ) -> None:
        if live_provider is not None and (
                live_provider != LIVE_PROVIDER or local_only or host not in LOOPBACK_HOSTS
                or not owner_token or len(owner_token) < 32 or any(c.isspace() for c in owner_token)):
            raise ValueError(f"Live view requires {LIVE_PROVIDER} and an authenticated loopback server")
        self.live_provider = live_provider
        self.live_connector = live_connector
        self.host = host
        self.port = port
        self.providers = providers or []
        self.legacy_placeholder = legacy_placeholder and not self.providers
        if validate_subscription_chain(self.providers):
            if host not in LOOPBACK_HOSTS:
                raise ValueError("Subscription server routes require a loopback host.")
            if not owner_token or len(owner_token) < 32 or any(c.isspace() for c in owner_token):
                raise ValueError("Subscription server routes require a per-launch CANOPY_OWNER_TOKEN.")
        self.decider_backend = (decider_backend if isinstance(decider_backend, DecisionConfig)
                                else DecisionConfig(decider_backend))
        if self.decider_backend.allow_text and (
                host not in LOOPBACK_HOSTS or not owner_token or len(owner_token) < 32
                or any(c.isspace() for c in owner_token)):
            raise ValueError("Decision models require an authenticated loopback server")
        if self.decider_backend.allow_paid and local_only:
            raise ValueError("Local-only mode blocks cloud decisions")
        self.owner_token = owner_token
        self.checkpoints = None
        self._failed_revocations: set[str] = set()
        if checkpoint_db is not None:
            if (host not in LOOPBACK_HOSTS or not owner_token or len(owner_token) < 32
                    or any(c.isspace() for c in owner_token)):
                raise ValueError("Durable checkpoints require an authenticated loopback server")
            self.checkpoints = CheckpointStore(checkpoint_db, owner_token)
        self.journal = ActionJournal(journal_db or checkpoint_db or Path(":memory:"))
        self.private_journal = ActionJournal(Path(":memory:"))
        # The default remains memory-only. Never maintain a second copy of a durable grant.
        self.paused: dict[str, tuple[asyncio.TimerHandle, tuple]] = {}
        self.subscription_allow_cloud = subscription_allow_cloud
        self.subscription_allow_fallback = subscription_allow_fallback
        self.subscription_provider_billing = subscription_provider_billing
        self.realtime_hints_connector = realtime_hints_connector
        self.action_timeout = action_timeout
        self.max_cost_usd = BudgetGuard.validate_max_usd(max_cost_usd)
        self.max_tokens = max_tokens
        self.max_calls = max_calls
        self.transport = transport
        self.local_only = local_only
        self.integration_mode = integration_mode
        self.nonces: set[str] = set()
        self.sessions: dict[str, BrainSession] = {}

    async def _retire_history_offers(self, origin: BrainSession, action_id: str) -> None:
        # A blocked request on another socket can own a separate notice for
        # this entry. Retire all matching offers before yielding to any send.
        origin_token = None
        for peer in self.sessions.values():
            offer = peer.history_offer
            if not offer or offer.journal is not origin.journal or offer.action_id != action_id:
                continue
            peer.history_offer = None
            if peer.history_notice_token != offer.token:
                continue
            peer.history_notice_token = None
            if peer is origin:
                origin_token = offer.token
                continue
            # Another client's network backpressure must not stall Stop on
            # the receipt socket. Each peer owns its sends until disconnect.
            task = asyncio.create_task(self._withdraw_notice(peer, offer.token))
            peer.history_withdrawals.add(task)
            task.add_done_callback(peer.history_withdrawals.discard)
        if origin_token:
            await self._withdraw_notice(origin, origin_token)

    @staticmethod
    async def _withdraw_notice(peer: BrainSession, token: str) -> None:
        if peer.desktop:
            wire = Envelope("history.withdrawn", {"token": token}, session=peer.session_id)
            try:
                await peer.desktop.send(wire.to_json())
            except (websockets.exceptions.ConnectionClosed, OSError):
                pass  # The offer is retired even if its socket closed.

    def _take_checkpoint(self, token: str) -> tuple | None:
        entry = self.paused.pop(token, None)
        if entry is None:
            return None
        expiry, saved = entry
        expiry.cancel()
        # The callback may still be queued when a suspended event loop wakes.
        return saved if asyncio.get_running_loop().time() < expiry.when() else None

    def _resume_checkpoint(self, token: str, confirmed: bool, *, correcting: bool = False) -> tuple | None:
        # Leave the original grant and expiry intact until explicit Continue.
        # A second pause of a redirected move needs a new decision too.
        def needs_review(text: str, prefix: list, redirected: bool) -> bool:
            return bool((correcting or redirected) and len(prefix) == 1 and opened_window_scope(text, task_steps(text)))

        def durable_review(data: dict) -> bool:
            task = data["task"]
            return needs_review(task["text"], task["verified_prefix"], task.get("redirected", False))

        if self.checkpoints:
            if token in self._failed_revocations:
                return None
            data = self.checkpoints.take(token, confirmed, requires_confirmation=durable_review)
            if not data or data.get("task", {}).get("mode") != ExecutionMode.DRIVE.value:
                return None
            # Legacy checkpoints do not establish whether a canvas command ran.
            if data["task"].get("canvas_dispatched") is not False:
                return None
            task = TaskRecord(**data["task"], resume_id=token, status="stopped",
                              restored_effects=data["effects"])
            task.checkpoint_target = tuple(task.checkpoint_target)
            task.steps = task_steps(task.text)
            # For suffix correction only. The planner re-verifies every prefix receipt.
            for step in task.steps[:len(task.verified_prefix)]:
                step.update(done=True, state="verified")
            return (task, data["route"], BudgetGuard(**data["budget"]), data["session"],
                    *task.checkpoint_target, data["notes"])
        entry = self.paused.get(token)
        if entry and not confirmed:
            remaining = entry[0].when() - asyncio.get_running_loop().time()
            task = entry[1][0]
            if (0 < remaining <= PAUSE_SECONDS - REVIEW_AFTER_SECONDS
                    or needs_review(task.text, task.verified_prefix, task.redirected)):
                return None  # Keep the checkpoint for explicit confirmation.
        saved = self._take_checkpoint(token)
        if saved is None:
            return None
        # A paused socket can still receive callbacks and revoke its own token.
        # Keep it bound to the old generation when the new owner rotates the grant.
        task, *rest = saved
        return deepcopy(task), *rest

    def _revoke_checkpoint(self, token: str) -> bool:
        # A disconnect may still be cancelling its worker. Prevent it from
        # publishing the checkpoint after a different owner socket dismissed it.
        for session in self.sessions.values():
            for task in session.tasks.values():
                if task.resume_id == token:
                    task.resumable = False
        if self.checkpoints:
            try:
                self.checkpoints.discard(token)
                self._failed_revocations.discard(token)
            except (OSError, sqlite3.Error):
                self._failed_revocations.add(token)
                return False
        else:
            self._take_checkpoint(token)
        return True

    def _pause(self, session: BrainSession, task: TaskRecord) -> bool:
        if (session.journal is self.private_journal or session.mode != ExecutionMode.DRIVE
                or getattr(session, "scoped_background", False)
                or task.mode != ExecutionMode.DRIVE.value or session.pending_effect or not task.resumable
                or task.canvas_dispatched):
            return False
        if self.checkpoints:
            _, route, budget, old_session, app, window, notes = session.checkpoint(task)
            if (not app or not window or not task.checkpoint_context
                    or len(task.verified_prefix) >= len(task.steps)
                    or len(task.verified_prefix) != len(task.verified_inputs) + len(task.restored_effects)):
                return False
            # Never persist a command, approval, AX ref, peer list, frame, note or reservation.
            # Without co-visible peers, a repeated logical effect is always ambiguous.
            effects = task.restored_effects + [fingerprint(key) for key, _, _ in task.verified_inputs]
            fields = ("task_id", "text", "mode", "commands_dispatched", "commands_blocked",
                      "commands_verified", "attempts", "active_seconds", "created_at",
                      "checkpoint_target", "checkpoint_context", "saw_directives", "redirected", "canvas_dispatched")
            receipt_fields = ("action", "before", "after", "evidence", "evidence_source", "activated",
                              "matched_steps", "position", "matching_literal_ids", "literal_in_goal",
                              "control_literal_ids", "focus_literal_ids", "dictation_clauses", "control_in_goal")
            prefix = [{k: row[k] for k in receipt_fields if k in row} for row in task.verified_prefix]
            # Local toggle replay needs uniqueness, never the AX ref or peer list.
            for saved, row in zip(prefix, task.verified_prefix):
                if row.get("edit_stamp") and row.get("edit_document"):
                    saved.update(edit_stamp=row["edit_stamp"], edit_document=row["edit_document"])
                if row.get("unique_control") is True:
                    saved["unique_control"] = True
            usage = ("max_usd", "max_tokens", "max_calls", "calls", "spent_usd", "reserved_usd",
                     "price_unknown", "provider_managed_attempts", "input_tokens", "reserved_tokens",
                     "output_tokens", "cache_read_tokens", "cache_creation_tokens", "carried_usd")
            try:
                self.checkpoints.save(task.resume_id, dict(
                    task={**{k: getattr(task, k) for k in fields}, "verified_prefix": prefix},
                    effects=effects, route=route, session=old_session, notes=notes,
                    budget={k: getattr(budget, k) for k in usage}))
            except (OSError, sqlite3.Error, ValueError):
                return False  # A failed durable save cannot issue a memory-only grant.
            return True
        if len(self.paused) >= 16:
            self._take_checkpoint(next(iter(self.paused)))
        # Stop after takeover may be entirely offline. Bound both the lifetime
        # of the capability and retention of the in-memory goal without traffic.
        token = task.resume_id
        expiry = asyncio.get_running_loop().call_later(PAUSE_SECONDS, self.paused.pop, token, None)
        self.paused[token] = expiry, session.checkpoint(task)
        return True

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
        max_cost = self.max_cost_usd
        if "max_spend_usd" in data and data["max_spend_usd"] is not None:
            raw_cap = data["max_spend_usd"]
            requested_cap = BudgetGuard.validate_max_usd(raw_cap)
            if requested_cap <= 0:
                raise ValueError("max_spend_usd must be a finite positive number")
            max_cost = min(requested_cap, self.max_cost_usd)
        local_only = bool(self.local_only or data.get("local_only") is True)
        raw_integration = data.get("integration_mode")
        integration_mode = (
            raw_integration
            if isinstance(raw_integration, str) and raw_integration in {"canopy_uses_planner", "external_agent_uses_canopy"}
            else self.integration_mode
        )
        session = BrainSession(
            providers=self.providers, mode=mode, target_app=data.get("target_app"),
            decider_backend=self.decider_backend,
            drive_consent=data.get("drive_consent") is True,
            confirmations=data.get("confirmations") is not False,
            max_cost_usd=max_cost,
            max_tokens=self.max_tokens,
            max_calls=self.max_calls,
            transport=self.transport,
            local_only=local_only,
            integration_mode=integration_mode,
            subscription_allow_cloud=self.subscription_allow_cloud,
            subscription_allow_fallback=self.subscription_allow_fallback,
            subscription_provider_billing=self.subscription_provider_billing,
        )
        private = data.get("private_history", False)
        if type(private) is not bool:
            raise PermissionError("Invalid history choice")
        session.history_controls = bool(self.owner_token and data.get("history_controls") is True)
        session.journal = self.private_journal if private else self.journal
        session.other_history = self.journal if private else self.private_journal
        session._resume_histories = (self.journal, self.private_journal)
        session.mic_authorized = data.get("mic_authorized") is True
        session.screen_authorized = data.get("screen_authorized") is True
        session.live_provider = self.live_provider
        expected_digest = data.get("expected_route_digest")
        digest = session.route_digest()
        # Older clients pin the placeholder digest. Check all privacy and budget
        # fields as before, without ever constructing an adapter for that route.
        if self.legacy_placeholder and expected_digest and expected_digest != digest:
            digest = session.route_digest(legacy_placeholder=True)
        if isinstance(expected_digest, str) and expected_digest and expected_digest != digest:
            raise PermissionError("Route configuration digest mismatch")
        reply = {
            "session_id": session.session_id,
            **({"private_history": private} if private else {}),
            "mode": mode.value,
            "max_spend_usd": session.budget.max_usd,
            "local_only": session.local_only,
            "integration_mode": session.integration_mode,
            "providers": [s.full_name for s in session.router.specs],
            **({"provider_error": "no_model"} if not session.router.specs else {}),
            "route_digest": digest,
            "capabilities": ["ax.elements", "ax.verify", "routines", "privacy.shield", "budget.guard"],
        }
        if not session.decider_on_this_mac:
            reply["checker_company"] = COMPANIES.get(vendor_of(session.decider.backend))
        requested = data.get("capabilities")
        local_planning = isinstance(requested, list) and LOCAL_PLANNER_CAPABILITY in requested
        if local_planning or data.get("local_planner_consent") is True:
            if (not local_planning or data.get("local_planner_consent") is not True
                    or mode != ExecutionMode.DRIVE or not session.safety.drive_consent
                    or self.host not in LOOPBACK_HOSTS or integration_mode != "canopy_uses_planner"
                    or not all(c in requested for c in ("task.started", "capture.invalidation", GENERAL_CAPABILITY))):
                raise PermissionError("Local planning requires consent and general Drive")
            if (not session.router.specs or any(not is_local(s.vendor) for s in session.router.specs)
                    or not session.decider_on_this_mac):
                raise PermissionError("Local planning requires only local models and a local checker")
            try:
                from .realtime.local_planner import LocalPlanner
            except ModuleNotFoundError as exc:
                if exc.name != __package__ + ".realtime.local_planner":
                    raise
                raise PermissionError("Local planning is unavailable in this build") from None
            session.local_planner = LocalPlanner(session.router)
            reply["capabilities"].append(LOCAL_PLANNER_CAPABILITY)
        if isinstance(requested, list) and "capture.invalidation" in requested:
            reply["capabilities"].append("capture.invalidation")
        if isinstance(requested, list) and "task.started" in requested:
            reply["capabilities"].append("task.started")
            if (self.owner_token and self.host in LOOPBACK_HOSTS and REPLY_CAPABILITY in requested
                    and mode != ExecutionMode.BACKGROUND and integration_mode == "canopy_uses_planner"):
                reply["capabilities"].append(REPLY_CAPABILITY)
            if self.owner_token and "voice.observe" in requested:
                reply["capabilities"].append("voice.observe")
                if "lesson.v1" in requested and self.host in LOOPBACK_HOSTS:
                    reply["capabilities"].append("lesson.v1")
                if "voice.route.v1" in requested and self.host in LOOPBACK_HOSTS:
                    reply["capabilities"].append("voice.route.v1")
        if isinstance(requested, list) and SCOPED_BACKGROUND in requested:
            if (mode != ExecutionMode.BACKGROUND or self.host not in LOOPBACK_HOSTS
                    or not isinstance(session.target_app, str) or not session.target_app.strip()
                    or session.target_app.strip() == "*" or session.mic_authorized or session.screen_authorized
                    or "task.started" not in requested
                    or any(not isinstance(c, str) or c not in BACKGROUND_CAPABILITIES for c in requested)):
                raise PermissionError("Scoped background session unavailable")
            session.scoped_background = True
            reply["capabilities"].append(SCOPED_BACKGROUND)
        text_only = isinstance(requested, list) and TEXT_HINT_CAPABILITY in requested
        if text_only:
            if (not self.owner_token or len(self.owner_token) < 32 or self.host not in LOOPBACK_HOSTS
                    or local_only or mode != ExecutionMode.DRY_RUN or session.target_app is not None
                    or session.mic_authorized or session.screen_authorized or data.get("drive_consent") is True
                    or data.get("max_spend_usd") is None or not 0 < max_cost <= 0.25
                    or requested != [HINTS_CAPABILITY, TEXT_HINT_CAPABILITY]):
                raise PermissionError("Written hints unavailable")
            # Keep the lifecycle issuer for cleanup, but never authorize a desktop permit.
            session.permits.revoke_session(session.session_id)
            reply["capabilities"] = [HINTS_CAPABILITY, TEXT_HINT_CAPABILITY]
        if self.owner_token:
            key = self.owner_token.encode()
            if not text_only:
                if (self.host in LOOPBACK_HOSTS and integration_mode == "canopy_uses_planner"
                        and isinstance(requested, list)
                        and all(c in requested for c in ("task.started", APP_NOTES_CAPABILITY))):
                    reply["capabilities"].append(APP_NOTES_CAPABILITY)
                if (not local_planning and len(self.owner_token) >= 32 and self.host in LOOPBACK_HOSTS
                        and isinstance(requested, list) and "planner.model.active" in requested):
                    reply["capabilities"].append("planner.model.active")
                if (self.host in LOOPBACK_HOSTS and isinstance(requested, list)
                        and all(c in requested for c in ("task.started", "capture.invalidation", VISION_CAPABILITY))
                        and integration_mode == "canopy_uses_planner"):
                    session.vision.enabled = True
                    reply["capabilities"].append(VISION_CAPABILITY)
                    if ACTION_VISION in requested:
                        session.action_vision_enabled = True
                        reply["capabilities"].append(ACTION_VISION)
                    # Off unless this launch and this connection both carry the user's choice.
                    if (self.live_provider and LIVE_CAPABILITY in requested and data.get("live_consent") is True
                            and "budget.reserve.v1" in requested and not session.local_only
                            and mode == ExecutionMode.DRIVE and session.safety.drive_consent
                            and session.router.specs and session.router.specs[0].vendor == "openai"
                            and os.environ.get("OPENAI_API_KEY")):
                        async def emit_live(kind: str, body: dict[str, Any]) -> None:
                            await websocket.send(Envelope(kind, body, session=session.session_id).to_json())

                        session.live_bridge = LiveBridge(session, emit_live, provider=self.live_provider,
                                                         connector=self.live_connector)
                        session.vision.on_clear = session.live_bridge.drifted
                        reply["capabilities"].append(LIVE_CAPABILITY)
                        reply["live_provider"] = self.live_provider
                if (self.host in LOOPBACK_HOSTS and isinstance(requested, list)
                        and "budget.reserve.v1" in requested):
                    reply["capabilities"].append("budget.reserve.v1")
                if (self.host in LOOPBACK_HOSTS and isinstance(requested, list)
                        and all(c in requested for c in
                                ("task.started", "voice.observe", PRODUCTION_E2E_EVIDENCE))):
                    reply["capabilities"].append(PRODUCTION_E2E_EVIDENCE)
                # No verified Live route currently supports the required written-only
                # output. Shared media remains available only to injected fixtures.
                if (self.realtime_hints_connector is not None and not local_only and self.host in LOOPBACK_HOSTS
                        and isinstance(requested, list) and HINTS_CAPABILITY in requested):
                    reply["capabilities"].append(HINTS_CAPABILITY)
                if (self.host in LOOPBACK_HOSTS and isinstance(requested, list)
                        and all(c in requested for c in ("task.started", "capture.invalidation", "visual.review.v1"))
                        and mode == ExecutionMode.DRIVE and session.safety.drive_consent
                        and integration_mode == "canopy_uses_planner" and data.get("confirmations") is True):
                    session.visual_review = True
                    reply["capabilities"].append("visual.review.v1")
                    if "pointing.v1" in requested:
                        reply["capabilities"].append("pointing.v1")
                session.permits = PermitIssuer(secret=key)
                session.desktop = _SessionDispatch(session.session_id, websocket.send, self.action_timeout)
                if (self.host in LOOPBACK_HOSTS and isinstance(requested, list)
                        and all(c in requested for c in ("task.started", "capture.invalidation", GENERAL_CAPABILITY))
                        and (mode == ExecutionMode.BACKGROUND
                             or mode == ExecutionMode.DRIVE and session.safety.drive_consent)
                        and integration_mode == "canopy_uses_planner"):
                    if mode == ExecutionMode.DRIVE and "task.progress" in requested:
                        reply["capabilities"].append("task.progress")
                        if REFERENCE_CAPABILITY in requested:
                            session._native_refs = NativeReferences(session.desktop)
                            reply["capabilities"].append(REFERENCE_CAPABILITY)
                    session.enable_general_act()
                    reply["capabilities"].append(GENERAL_CAPABILITY)
                    if REPEAT_CAPABILITY in requested:
                        session.repeat_display = True
                        reply["capabilities"].append(REPEAT_CAPABILITY)
                reply["capabilities"].extend(["permits.hmac", "action.execute", "live"])
            reply["server_proof"] = hmac.digest(
                key, f"canopy brain\n{nonce}\n{session.session_id}".encode(), "sha256"
            ).hex()
        return session, reply

    async def handle_connection(self, websocket: Any) -> None:
        session = None
        worker: asyncio.Task | None = None
        checkpoint_on_disconnect = False
        scoped_request = False
        background_scope = None
        revocations_processed = False
        voice: VoiceInput | None = None
        takeover_controls = False
        task_events = False
        app_notes_enabled = False
        teaching = False
        current_lesson = None
        refresh_voice = False
        production_e2e_evidence = False
        route_required = False
        preparation: asyncio.Task | None = None
        voice_query: str | None = None
        voice_ready: asyncio.Future[bool] | None = None
        pending_text: Envelope | None = None
        voice_frame: int | None = None
        voice_frame_gen: int | None = None
        voice_requires_editor = False
        last_observed_command = None
        explicit_generation: int | None = None
        accept_screen = False
        accept_screen_gen: int | None = None
        # The one announced later picture whose bytes have not arrived yet.
        later_frame: dict[str, Any] | None = None
        hints_enabled = False
        text_only_hints = False
        hints: RealtimeHintsController | None = None
        hint_job: asyncio.Task[None] | None = None
        # Unlike permit metadata, this belongs only to the last complete AX observation.
        screen_binding: tuple[str, str, int, int] | None = None
        last_active_model: str | None = None

        async def emit(kind: str, data: dict[str, Any]) -> None:
            sid = session.session_id if session else None
            if kind == "task.updated" and session and session.history_controls:
                effect = session.pending_effect
                if effect and effect.journal_id and not effect.confirmed:
                    session.history_offer = HistoryOffer(session.journal, effect.journal_id, effect.kind.value, effect.app)
                if offer := session.history_offer:
                    notice = dict(token=offer.token, kind=offer.kind, app=offer.app)
                    if session.stopped and effect and effect.journal_id == offer.action_id:
                        notice["cmd_id"] = effect.command_id
                    session.history_notice_token = offer.token
                    await websocket.send(Envelope("history.check", notice, session=sid).to_json())
            if kind == "task.updated" and session and session._draft_decline:
                draft, session._draft_decline = session._draft_decline, None
                task = session.tasks.get(draft.origin.task_id)
                if (task and task.status == "declined" and not task.resumable
                        and not (task.resumed or task.redirected or task.saw_directives)
                        and _remaining_document_edit(task, task.text, len(task.verified_prefix), task.verified_prefix)
                        and not asyncio.current_task().cancelling() and not correction_paused
                        and (receipt := draft.receipt(session, data["task"]))):
                    data = dict(data, draft_decline=receipt)
                    if (len(self.sessions) == 1 and session.journal is self.journal
                            and not session.scoped_background and not voice and not current_lesson):
                        session.defer_draft(draft)
            if kind == "task.updated" and session:
                motion, session._motion_refusal = session._motion_refusal, None
                rows = data.get("results") or []
                row = rows[0] if len(rows) == 1 and isinstance(rows[0], dict) else {}
                command = row.get("cmd_id")
                if (data.get("route") == "planner" and data["task"].get("status") == "failed"
                        and isinstance(command, str) and command.startswith("move-task_")
                        and row.get("status") == "failed" and row.get("dispatch_certainty") == "not_sent"
                        and row.get("retryable") is False):
                    # Recheck ownership after any awaited history send. start() keeps this
                    # worker exclusive through the terminal send, including backpressure.
                    task = session.tasks.get(data["task"].get("task_id"))
                    if (worker is not asyncio.current_task() or worker.cancelling() or correction_paused
                            or self.sessions.get(sid) is not session or not task
                            or next(reversed(session.tasks.values()), None) is not task
                            or (motion and motion.task_identity != id(task))):
                        return
                    if (not motion or not motion.current(session, task, command)
                            or voice or current_lesson or session.scoped_background):
                        # Only the wire copy loses MotionReceipt correlation. Preserve
                        # the ordinary failure, internal history and all uncertain IDs.
                        data = dict(data, results=[{k: v for k, v in row.items() if k != "cmd_id"}])
                    elif len(self.sessions) == 1 and session.journal is self.journal:
                        # Wire only. This is a read-only check, never a resume token.
                        data = dict(data, motion_check=session.defer_motion_check(motion))
            await websocket.send(Envelope(kind, data, session=sid).to_json())

        # No paid submission until the authenticated owner has recorded its
        # upper bound. A disconnected or stopped client cannot release a later call.
        pending_spend: dict[str, asyncio.Future[bool]] = {}
        unreported_spend = False

        async def record_spend(committed: float) -> None:
            nonlocal unreported_spend
            unreported_spend = True
            key = str(uuid.uuid4())
            recorded = pending_spend[key] = asyncio.get_running_loop().create_future()
            try:
                await emit("budget.reserve", {"request_id": key, "committed_usd": committed})
                async with asyncio.timeout(self.SPEND_RECORD_TIMEOUT):
                    if not await recorded:
                        raise BudgetExceededError("The app declined the reservation")
            finally:
                pending_spend.pop(key, None)

        async def emit_frame_reply(seq: int, refused: str | None) -> None:
            await emit("media.frame.ack", {"seq": seq, "accepted": refused is None,
                                           **({"reason": refused} if refused else {})})

        async def push_hint_frame(jpeg: bytes) -> None:
            if not (hints and hints.config.allow_screen_frames and session.screen_authorized
                    and session.allowed_to_receive(vendor_of(hints.config.provider))[1]):
                return
            try:
                hints.push_frame(
                    jpeg,
                    screen_authorized=True,
                    observation_id=session.scope_id,
                    capture_held=session.capture_held,
                    scope_revoked=session.scope_revoked,
                    has_secure_control=session.has_secure_control(),
                )
            except (ValueError, BudgetExceededError):
                await emit_hints_error("input_rejected", "Hint frame exceeded the limit.")
                await stop_hints("input_rejected")

        async def emit_hint(event: RealtimeHintEvent) -> None:
            if hints is None or session.stopped:
                return
            if event.target_app is not None and session.active_app != event.target_app:
                return
            if event.scope_id is not None and session.scope_id != event.scope_id:
                return
            await emit("realtime.hint", event.to_dict())

        async def emit_hints_state(state_data: dict[str, Any]) -> None:
            try:
                await emit("realtime.state", state_data)
            except websockets.exceptions.ConnectionClosed:
                pass

        async def emit_hints_error(code: str, message: str) -> None:
            try:
                await emit("realtime.error", {"code": code, "message": message})
            except websockets.exceptions.ConnectionClosed:
                pass

        async def stop_hints(reason: str) -> None:
            nonlocal hints, hint_job
            active, job = hints, hint_job
            hints = hint_job = None
            if job is not None and not job.done() and job is not asyncio.current_task():
                job.cancel()
                await asyncio.gather(job, return_exceptions=True)
            if active is not None:
                await active.stop(reason)

        async def setup_hints(controller: RealtimeHintsController) -> None:
            nonlocal hints
            try:
                await controller.start(question_only=text_only_hints)
            except Exception:
                if hints is controller:
                    hints = None
                    await emit_hints_error("hints_start_failed", "Could not start opt-in hints.")
                    await controller.stop("setup_failed")

        async def answer_hint(controller: RealtimeHintsController, question: str) -> None:
            try:
                await asyncio.wait_for(controller.send_question(question), 25)
            except Exception as exc:
                if hints is controller:
                    secret = isinstance(exc, HintsConsentError) and str(exc) == PrivacyShield.REQUEST_BLOCKED
                    await emit_hints_error("question_rejected", PrivacyShield.REQUEST_BLOCKED if secret
                                           else "Written hint unavailable.")
                    await controller.stop("question_rejected")

        async def start_hints(data: dict[str, Any]) -> None:
            nonlocal hints, hint_job
            if not hints_enabled or session.local_only or session.stopped:
                await emit_hints_error("hints_unavailable", "Opt-in realtime hints are unavailable in this session.")
                return
            if hints is not None and (hints.is_active or (hint_job and not hint_job.done())):
                await emit_hints_error("busy", "Realtime hints are already running.")
                return
            if data.get("allow_audio_input") is True and not session.mic_authorized:
                await emit_hints_error("capture_blocked", "Microphone access is required.")
                return
            if data.get("allow_screen_frames") is True and (
                not screen_binding or not session.screen_authorized or session.capture_held
                or session.scope_revoked or session.observation_invalidated.is_set()
                or screen_binding != (session.active_app, session.scope_id, session.observed_window_id, session.bound_display_id)
            ):
                await emit_hints_error("capture_blocked", "A current complete window observation is required.")
                return
            if data.get("allow_screen_frames") is True and not session.allowed_to_receive(
                    vendor_of(str(data.get("provider") or DEFAULT_HINTS_PROVIDER)))[1]:
                await emit_hints_error("capture_blocked", "Pictures of the window are not shared with this company.")
                return
            if challenge_visible(session.elements) or session.has_secure_control():
                await emit_hints_error("capture_blocked", "Cannot start realtime hints during secure input or challenge.")
                return
            try:
                cfg = RealtimeHintsConfig.from_wire(
                    data,
                    bound_app=session.active_app,
                    bound_scope=session.scope_id,
                    bound_window_id=session.bound_window_id,
                    bound_display_id=session.bound_display_id,
                    max_allowed_usd=min(0.25, session.budget.max_usd),
                )
                controller = RealtimeHintsController(
                    cfg,
                    egress_policy=session.egress,
                    budget_guard=session.budget,
                    privacy=session.privacy,
                    ws_connector=self.realtime_hints_connector,
                    on_hint=emit_hint,
                    on_state=emit_hints_state,
                    on_error=emit_hints_error,
                )
            except (HintsConsentError, PermissionError, ValueError) as exc:
                await emit_hints_error("hints_rejected", str(exc)[:200])
                return
            hints = controller
            if text_only_hints:
                await setup_hints(controller)  # local validation only
            else:
                hint_job = asyncio.create_task(setup_hints(controller))

        async def planner_active(provider: str) -> None:
            nonlocal last_active_model
            if provider != last_active_model:
                await emit("planner.model.active", {"provider": provider})
                last_active_model = provider

        async def progress(task):
            steps = task.steps
            if (len(task.verified_prefix) == 1 and task.checkpoint_target
                    and (placement := opened_window_scope(task.text, steps)) and task.checkpoint_target[1]):
                # Presentation only. Never put window metadata into the saved checklist.
                review = dict(app=placement[0], window=task.checkpoint_target[1], redirected=task.redirected)
                steps = [steps[0], dict(steps[1], placement=review)]
            await emit("task.progress", dict(id=task.resume_id, steps=steps))

        async def notes_bypassed():
            await emit("task.app_notes.bypassed", {})

        async def run_capability_plan(
            steps_payload: list[Any],
            *,
            text: str = "",
            reviewed_edit_lease: bool = False,
        ) -> None:
            if task_events:
                await emit("task.started", {"mode": session.mode.value, "target_app": session.active_app})
            task_id = f"task_{uuid.uuid4().hex[:8]}"
            task = TaskRecord(task_id=task_id, text=text, mode=session.mode.value)
            if len(session.tasks) >= 128:
                session.tasks.pop(next(iter(session.tasks)))
            session.tasks[task_id] = task
            session.stream_guard.begin_turn()
            try:
                plan_outcome = await session.execute_capability_plan(
                    steps_payload,
                    task=task,
                    reviewed_edit_lease=reviewed_edit_lease,
                )
            except asyncio.CancelledError:
                raise
            except Exception:
                if not task_events:
                    await emit("error", {"code": "task_failed", "message": "Capability plan execution failed"})
                    return
                await report_result({"task": {"task_id": task_id, "status": "failed",
                                              "summary": "Capability plan execution failed"}})
                return
            if asyncio.current_task().cancelling() or correction_paused:
                return
            await report_result({
                "task": task.to_dict(),
                "capability_plan": {
                    "ok": plan_outcome.ok,
                    "status": plan_outcome.status,
                    "dispatched_count": plan_outcome.dispatched_count,
                    "verified_count": plan_outcome.verified_count,
                    "failed_step_id": plan_outcome.failed_step_id,
                    "unresolved_effect": plan_outcome.unresolved_effect,
                    "dispatch_certainty": plan_outcome.dispatch_certainty.value,
                    "reason": plan_outcome.reason,
                    "steps": [
                        {
                            "cmd_id": s.cmd_id,
                            "capability": s.capability,
                            "ok": s.ok,
                            "status": s.status,
                            "dispatched": s.dispatched,
                            "verified": s.verified,
                            "dispatch_certainty": s.dispatch_certainty.value,
                            "retryable": s.retryable,
                            "unresolved_effect": s.unresolved_effect,
                        }
                        for s in plan_outcome.steps
                    ],
                },
                "route": "capability:registry",
                "budget": session.budget.report(),
            })

        def open_binding() -> tuple | None:
            if (session.mode == ExecutionMode.DRIVE and session.general_act and session.scope_id
                    and (session.observed_window_id or 0) > 0 and (session.observed_display_id or 0) > 0
                    and explicit_generation == session.capture_generation > 0
                    and not session.is_visual_turn_blocked()
                    and session.scan_status == "complete" and not session.transient_layer
                    and session.current_capture_binding().is_actionable and not session.observation_invalidated.is_set()
                    and not session.stopped and not session.pending_effect):
                return (session.active_app, session.scope_id, session.observed_window_id,
                        session.observed_display_id, target_context(session.elements))
            return None

        async def run(text: str | None, *, pointing=None, native_paragraph=False, reply_id=None, resuming=False, saved=None, app_notes: AppNotes | None = None,
                      app_notes_rejected=False, speech_start_ns: int | None = None,
                      preliminary_receipts: list[dict] | None = None, early: bool = False) -> _PreliminaryOpen | None:
            nonlocal last_active_model
            admission = session._plan_target() if early else None
            initial = session.local_command(text) if early else None
            if early and initial is None:
                return  # The fresh window no longer fits. Say nothing and wait for the whole request.
            # Each new task starts at the primary on both ends of this connection.
            last_active_model = None
            if task_events:
                await emit("task.started", {"mode": session.mode.value, "target_app": session.active_app})
            before = session.active_app
            # An activation changes the foreground app and window. Capture the
            # replay key on the same observation used to admit the instant open.
            open_identity = None
            if (initial and before and admission == session._plan_target()
                    and [c.kind for c in initial.commands] == [CommandKind.OPEN, CommandKind.DONE]):
                open_identity = input_identity(before, session.observed_window_id, initial.commands[0],
                                               None, session.elements)
            if preliminary_receipts and (proof := preliminary_receipts[0].pop("_open_proof", None)):
                if (session.observation_id != proof.revision + 1
                        or session.media_requirement != proof.media
                        or session.capture_generation != _next_capture_generation(proof.generation, proof.media)
                        or open_binding() != proof.binding):
                    await emit("task.updated", {"task": {"status": "stale", "summary":
                        "The opened window changed. Check the target and repeat the request."}})
                    return
                preliminary_receipts[0]["_open_cmd_id"] = proof.cmd_id
                preliminary_receipts[0]["effect_identity"] = proof.identity
            try:
                if app_notes_rejected:
                    await notes_bypassed()
                if text is None:
                    result = await session.process_command(Command(CommandKind.UNDO, "undo", {"steps": 1}))
                    if not task_events:
                        await emit("undo.result", result)
                        return
                    summary = ("Original window placement restored" if result["status"] == "verified"
                               else result.get("reason") or "Window undo unavailable")
                    outcome = {"task": {"status": result["status"], "summary": summary}}
                    if "cmd_id" in result:
                        outcome["task"]["undo_cmd_id"] = result["cmd_id"]
                else:
                    observation, revision = session.observation_id, session.guidance_revision
                    session.guidance_revision = None
                    if pointing is not None:
                        task = TaskRecord(task_id=f"task_{uuid.uuid4().hex[:8]}", text=text, mode=session.mode.value)
                        outcome = await run_pointing(session, task, pointing)
                    elif resuming:
                        # A new socket has no pending_effect. Both histories
                        # still fence the desktop even across changes of app,
                        # session or goal. Never settle effects on Continue.
                        if not session._resume_history_clear():
                            saved = None
                        outcome = await session.resume_task(saved, text)
                    else:
                        with task_app_notes(app_notes):
                            spoken = {k: v for k, v in (("speech_start_ns", speech_start_ns),
                                                        ("preliminary_receipts", preliminary_receipts), ("early", early)) if v}
                            if (stream_replies and app_notes is None and not early and isinstance(reply_id, str)
                                    and re.fullmatch(r"[0-9a-f]{32}", reply_id)):
                                snapshot = session._subscription_snapshot(), session.vision.revision

                                def current():
                                    return (not correction_paused and session.reply_allowed()
                                            and snapshot == (session._subscription_snapshot(), session.vision.revision))

                                session.reply_stream = ReplyStream(str(uuid.UUID(reply_id)), emit, session.privacy, current)
                            try:
                                if native_paragraph:
                                    spoken["native_paragraph"] = True
                                outcome = await session.run_task(text, **spoken)
                            finally:
                                if session.reply_stream:
                                    session.reply_stream.close()
                                session.reply_stream = None
                    if asyncio.current_task().cancelling() or correction_paused:
                        return
                    if task_events:
                        for marker in session.guide_markers(outcome, observation, revision):
                            await emit("overlay.draw", marker)
            except asyncio.CancelledError:
                if checkpoint_on_disconnect and session.on_progress and not session.pending_effect:
                    task = next(reversed(session.tasks.values()), None)
                    if task and task.checkpoint_target and task.steps and task.resumable and task.status in ("running", "stopped"):
                        self._pause(session, task)
                raise
            except Exception:
                # Avoid leaking provider error bodies, credentials or raw desktop text.
                if not task_events:
                    await emit("error", {"code": "task_failed", "message": "Planning or dispatch failed"})
                    return
                outcome = {"task": {"status": "failed", "summary": "Planning or dispatch failed"}}
            # Only the worker that sent this instant open can attest its ID.
            # Capture before publishing the result (which can suspend).
            opened = None
            if (open_identity and outcome.get("route") == "instant" and outcome["task"]["status"] == "completed"
                    and session.observation_id == observation + 1 and len(outcome["results"]) == 2
                    and normalize_app(initial.commands[0]) == session.active_app
                    and (binding := open_binding())):
                result = outcome["results"][0]
                evidence = result.get("evidence")
                # DesktopAppLauncher.Verification only succeeds for a visible, non-minimized app.
                expected = f"Frontmost application verified: {session.active_app} (current Space=visible, minimized="
                if (result.get("cmd_id") and result.get("status") == "verified" and result.get("ok")
                        and result.get("dispatch_certainty") == DispatchCertainty.OBSERVED_EFFECT
                        and not result.get("partial_change")
                        and evidence in (expected + "no)", expected + "unknown)")):
                    opened = _PreliminaryOpen(open_identity, result["cmd_id"], before, evidence,
                                              session.observation_id, session.capture_generation,
                                              session.media_requirement, binding)
            await report_result(outcome)
            return opened

        # A new utterance can arrive while the terminal sends are suspended.
        # Only a settled task can drain instead of entering correction pause.
        finishing: asyncio.Task | None = None

        def revalidate_reply(outcome: dict, *, final: bool) -> None:
            # A paid turn can publish the reply in two messages. The picture
            # or AX observation may change while the first send is suspended.
            task = session.tasks.get(outcome["task"].get("task_id"))
            if task and task.reply_revision is not None:
                if task.reply_revision != session.reply_revision or not session.reply_allowed():
                    # Only previews carry reply arguments. Drive results are earlier action receipts.
                    if task.status == "preview":
                        outcome["results"] = []
                    task.status, task.summary = "stale", "The window changed." + task.reply_warning
                    outcome["task"] = task.to_dict()
                if final or task.status == "stale":
                    task.reply_revision = None
                    task.reply_warning = ""

        async def report_result(outcome: dict) -> None:
            nonlocal finishing, unreported_spend
            if (session.voice_v1 and session.mic_authorized and not correction_paused
                    and not session.pending_effect and session.review is None
                    and outcome["task"]["status"] in ("completed", "verified", "response", "preview")):
                finishing = asyncio.current_task()
            try:
                # A terminal event can retire a scoped or recording socket immediately,
                # even on nominal success if the Mac has lost consent or write certainty.
                recording_charge = route_required and preparation is not None and unreported_spend
                budget_first = session.scoped_background or recording_charge
                if budget_first:
                    report = session.budget.report()
                    if recording_charge and report["remaining_usd"] == 0:
                        # The cap closes the socket. Deliver the result with the charge,
                        # without copying the goal, action payloads or observations.
                        revalidate_reply(outcome, final=False)
                        task = outcome["task"]
                        terminal = {k: outcome[k] for k in ("route", "provider", "provider_error", "reset_at", "code")
                                    if k in outcome}
                        terminal.update({k: task[k] for k in ("status", "summary", "code") if k in task})
                        report["terminal_task"] = terminal
                    unreported_spend = False
                    await emit("budget.update", report)
                revalidate_reply(outcome, final=True)
                await emit("task.updated", outcome)
                if not budget_first:
                    unreported_spend = False
                    await emit("budget.update", session.budget.report())
            finally:
                finishing = None

        async def run_dictation(text: str, context: VoiceContext) -> None:
            # This is called only after a matched voice observation. Native review
            # binds the same editor ref, original contents and selection to the write.
            editor = editor_for(session, Command(CommandKind.TYPE, "type"))
            scope = session.scope_id
            try:
                scope = str(uuid.UUID(scope)) if scope else None
            except ValueError:
                scope = None
            identity = None
            if (editor and not editor.ambiguous and scope and session.scan_status == "complete"
                    and not session.transient_layer and not session.has_secure_control()
                    and not challenge_visible(session.elements) and not session.observation_invalidated.is_set()
                    and not session.capture_held and not session.scope_revoked and session.mic_authorized):
                identity = f"{session.active_app}:{scope}:{editor.ref}"
            intent = classify_utterance(text, replace(context, focused_editor=identity))
            if intent.kind != VoiceIntentKind.DICTATION or not intent.payload or intent.editor != identity:
                await voice_error(intent.written_reply)
                return
            await emit("task.started", {"mode": session.mode.value, "target_app": session.active_app})
            task = TaskRecord(f"task_{uuid.uuid4().hex[:8]}", "", mode=session.mode.value)
            command = Command(CommandKind.TYPE, "type", {"text": intent.payload})
            session.stream_guard.begin_turn()
            try:
                result = await session.process_command(command, provider_name="voice:dictation", task=task)
            except Exception:
                result = {"status": "failed", "reason": "Dictation review or delivery failed."}
            if asyncio.current_task().cancelling():
                return
            status = result["status"]
            await report_result({"task": {
                "task_id": task.task_id, "status": "completed" if status == "verified" else status,
                "commands_verified": int(status == "verified"),
                "summary": ("Dictation inserted." if status == "verified"
                            else result.get("reason") or "Dictation was not inserted."),
            }})

        async def observe_target(editor=False, *, query_id=None, **query) -> bool:
            # Reserve the worker during capture without blocking the socket reader.
            # Replacing speech, stopping or disconnecting cancels this same worker.
            nonlocal voice_query, voice_ready, voice_frame, voice_frame_gen, accept_screen, accept_screen_gen
            nonlocal voice_requires_editor, pending_text
            voice_query = query_id or uuid.uuid4().hex
            voice_ready = asyncio.get_running_loop().create_future()
            voice_requires_editor = editor
            accept_screen = False
            accept_screen_gen = None
            try:
                async with asyncio.timeout(self.VOICE_OBSERVATION_TIMEOUT):
                    await emit("ax.query", {"purpose": "voice", "request_id": voice_query, **query})
                    valid = await voice_ready
            except TimeoutError:
                valid = False
            finally:
                voice_query = voice_ready = voice_frame = voice_frame_gen = pending_text = None
                voice_requires_editor = False
                accept_screen = False
                accept_screen_gen = None
            return valid

        async def run_lesson(intent, origin, text=""):
            nonlocal current_lesson
            if not teaching or (not current_lesson and intent != "teach"):
                await emit("task.updated", {"task": {"status": "blocked", "summary": "Start a supported lesson first."}})
                return
            if intent == "teach":
                goal = None
                if origin != "resume" and not lesson.TEACH.fullmatch(adaptive.clean(text)):
                    app = session.target_app or session.active_app
                    goal = manual_lessons.parse(text, app) or adaptive.parse(text, app)
                    if not goal:
                        await emit("task.updated", {"task": {"status": "blocked",
                            "summary": "I can’t verify that lesson. Try a sidebar, toolbar, slide text box, or form field lesson."}})
                        return
                if not current_lesson:
                    current_lesson = lesson.Lesson(goal=goal)
                elif current_lesson.goal != goal:
                    await emit("task.updated", current_lesson.state("Stop this lesson before switching.", "changed"))
                    return
            active = current_lesson
            if control := active.control(intent, session):
                await emit("task.updated", control)
                await emit("budget.update", session.budget.report())
                return
            fields = dict(origin="resume" if intent == "resume" else origin, handoff=intent == "handoff")
            await emit("task.started", dict(mode=session.mode.value, target_app=active.app,
                                            workflow=active.workflow, lesson_id=active.id, **fields))

            async def observe(revalidate):
                return await observe_target(purpose="lesson", revalidate=revalidate, **fields)

            outcome = await active.turn(session, intent, observe, emit)
            if asyncio.current_task().cancelling() or session.stopped:
                return
            if outcome["task"]["status"] == "completed":
                current_lesson = None
            await emit("task.updated", outcome)
            await emit("budget.update", session.budget.report())

        speech_start_ns: int | None = None

        async def run_speech(text: str, dictation_context: VoiceContext | None = None,
                             *, speech_ns: int | None = None,
                             preliminary_receipts: list[dict] | None = None, early: bool = False) -> _PreliminaryOpen | None:
            # An early scan never stands in for this one. The Mac reports window changes only
            # while a task runs, so nothing would say that the scan had gone stale.
            evidence = {"admitted_request": text} if production_e2e_evidence else {}
            query_id = uuid.uuid4().hex
            valid = await observe_target(editor=dictation_context is not None, query_id=query_id, **evidence)
            if valid and challenge_visible(session.elements):
                await voice_error("Complete human verification, then repeat your request.")
                return
            if valid and session.pending_effect:
                if (session.pending_effect.observed(session)
                        and session._record_effect(JournalStatus.VERIFIED, reconcile=True)):
                    reconciled_id = session.pending_effect.command_id
                    session.pending_effect = None
                    session._reconcile_dispatch_effect(reconciled_id)
                    await voice_error("The Mac confirmed the previous edit. No new action was sent.")
                else:
                    await voice_error("The previous action is uncertain. Check the desktop before reconnecting.")
                return
            if not valid:
                if dictation_context is not None:
                    await voice_error(classify_utterance(text, dictation_context).written_reply)
                else:
                    await emit("task.updated", {"task": {"status": "stale", "summary":
                        "No fresh voice target. Check the intended app and repeat the request."}})
            elif voice and session.mic_authorized and not session.stopped:
                if dictation_context is None:
                    return await run(text, reply_id=query_id, speech_start_ns=speech_ns, preliminary_receipts=preliminary_receipts, early=early)
                else:
                    await run_dictation(text, dictation_context)

        async def start(text: str, *, reply_id=None, speech: bool = False, app_notes: AppNotes | None = None,
                        app_notes_rejected=False, speech_ns: int | None = None,
                        preliminary_receipts: list[dict] | None = None, early: bool = False) -> None:
            nonlocal worker
            # A correction can arrive while a caller waits for an early step to settle.
            if speech and (not session.mic_authorized or correction_paused):
                return
            if session.privacy.scrub_request(text)[1]:
                await emit("task.updated", session.private_request_stop())
                return
            if current_lesson and lesson.request(text) == "pause":
                if pending := cancel_worker():
                    await asyncio.gather(pending, return_exceptions=True)
            if worker and not worker.done():
                await emit("error", {"code": "busy", "message": "A task is already running"})
            elif session.stopped or not text.strip():
                await emit("error", {"code": "inactive", "message": "Empty command or stopped session"})
            elif app_notes is not None and app_notes.reviewed and not current_lesson:
                worker = asyncio.create_task(run(text, app_notes=app_notes))
            else:
                intent = lesson.request(text, active=current_lesson is not None)
                if intent or current_lesson:
                    worker = asyncio.create_task(run_lesson(intent or "check", "voice" if speech else "typed", text))
                else:
                    worker = asyncio.create_task(
                        run_speech(text, speech_ns=speech_ns, preliminary_receipts=preliminary_receipts, early=early)
                        if speech and refresh_voice
                        else run(text, reply_id=reply_id, app_notes=app_notes, app_notes_rejected=app_notes_rejected,
                                 speech_start_ns=speech_ns, preliminary_receipts=preliminary_receipts, early=early)
                    )

        def cancel_worker(*, drain_result: bool = False) -> asyncio.Task | None:
            if not worker or worker.done():
                return None
            if session.pending_effect:
                session.pending_effect = replace(session.pending_effect, interrupted=True)
            if not drain_result and not worker.cancelling():
                worker.cancel()
            if session.review:
                session.review.invalidate()
            for task in session.tasks.values():
                if task.status in ("running", "waiting_confirm"):
                    task.status = "stopped"
            return worker

        # A paused socket can deliver settled local speech, but cannot admit another turn.
        # Resumption uses a new socket with a fresh observation and new permits.
        correction_paused = False
        pause_job: asyncio.Task | None = None
        unsent = asyncio.Event()

        def pause_for_correction() -> asyncio.Task | None:
            nonlocal correction_paused, accept_screen, screen_binding, pause_job, early_step
            if correction_paused or session.stopped:
                return pause_job
            correction_paused = True
            # Resume always uses a new connection. Retire this connection's
            # permits immediately, even when draining an already posted result.
            session.permits.revoke_session(session.session_id)
            session.mail_selection = None
            session._forget_task_plan(pause=True)
            if stroke_timeout:
                stroke_timeout.cancel()
            early_step = None
            accept_screen = False
            screen_binding = None
            session.latest_frame_jpeg = None
            session.vision.clear()
            session.close_local_planner()
            if session.live_bridge:
                session.live_bridge.revoke("paused")
            task = next(reversed(session.tasks.values()), None)
            # A command-tagged result may already be in the dispatch future
            # while its worker is waiting for the next event-loop turn.
            dispatch = session.desktop.pending if isinstance(session.desktop, DesktopDispatch) else None
            effect = session.pending_effect
            drain = bool(task and task.resumable and task.steps and session.on_progress
                         and dispatch and effect and dispatch[0] == effect.command_id
                         and dispatch[1].done() and not dispatch[1].cancelled())
            pending = cancel_worker(drain_result=drain)

            async def settle_pause() -> None:
                await emit("task.pausing", {})
                if pending and drain:
                    await asyncio.wait([pending], timeout=0.35)
                    if not pending.done():
                        pending.cancel()
                if pending:
                    await asyncio.shield(asyncio.gather(pending, return_exceptions=True))
                if session.stopped:
                    return
                # A drained prepare result cannot restore a reviewed selection.
                session.mail_selection = None
                # The ordered native reader can prove a queued command never
                # crossed the write boundary. Never infer this from cancellation,
                # a late action.result, or a timeout on an older client.
                effect = session.pending_effect
                # Native paragraph pastes are instant commands without checkpoint steps.
                # The same command-bound proof can retire their journal entry only.
                if (pending and task and task.resumable and effect and effect.interrupted
                        and (task.steps or (effect.kind == CommandKind.TYPE
                                            and effect.command_id.startswith("paragraph-")))
                        and session.on_progress and session.mode == ExecutionMode.DRIVE):
                    try:
                        async with asyncio.timeout(0.35):
                            await unsent.wait()
                    except TimeoutError:
                        pass
                    if session.stopped:
                        return
                    if (unsent.is_set() and session.pending_effect is effect
                            and session._record_effect(JournalStatus.NOT_SENT, reconcile=True)):
                        session.pending_effect = None
                        session._reconcile_dispatch_effect(effect.command_id)
                token = None
                if (pending and task and task.status == "stopped" and task.resumable
                        and task.checkpoint_target and task.steps and session.on_progress
                        and not session.pending_effect and session.mode == ExecutionMode.DRIVE):
                    if self._pause(session, task):
                        token = task.resume_id
                await emit("task.paused", {"resume_id": token, "uncertain": session.pending_effect is not None})

            pause_job = asyncio.create_task(settle_pause())
            return pause_job

        # Only an opted-in local recording can revise a dispatched drawing. Bind speech
        # at VAD onset, before STT can yield to a different command or a new target.
        correction_sequences = False
        stroke_changes = False
        stroke_command: str | None = None
        stroke_sequence = 0
        stroke_packet: int | None = None
        stroke_timeout: asyncio.TimerHandle | None = None
        stroke_pausing = False

        def expire_stroke() -> None:
            nonlocal stroke_packet
            stroke_packet = None
            pause_for_correction()

        def release_stroke() -> None:
            desktop = session.desktop
            if (not stroke_pausing and not correction_paused and isinstance(desktop, _SessionDispatch)
                    and desktop.stroke_hold is not None):
                if stroke_timeout:
                    stroke_timeout.cancel()
                desktop.stroke_hold.set()
                desktop.stroke_hold = None

        def drawing_command() -> str | None:
            desktop = session.desktop
            if (stroke_changes and session.mode == ExecutionMode.DRIVE and not current_lesson
                    and session.mic_authorized and not session.stopped and not correction_paused
                    and isinstance(desktop, DesktopDispatch) and desktop.pending
                    and not desktop.pending[1].done() and worker and not worker.done()):
                return desktop.drawing_command
            return None

        async def settled_correction(text: str, context: VoiceContext, packets: tuple[int, int] | None) -> bool:
            nonlocal stroke_packet, stroke_pausing
            bounds = {"first_seq": packets[0], "last_seq": packets[1]} if correction_sequences and packets else {}
            if stroke_command is not None:
                if (not packets or packets[0] != stroke_packet or not session.mic_authorized
                        or session.stopped):
                    return True
                stroke_packet = None  # Consume once, before yielding to the transport.
                command, addressed = split_wake_prefix(text)
                literal = (any(c in command for c in '"“”‘«»') or command.count("'") >= 2
                           or re.match(r"^(?:please[, ]+)?(?:say|write|quote|repeat)\b", command, re.I)
                           or classify_utterance(text, context).reason == "no_dictation_target")
                valid = (command.strip() and not context.dictating and not literal
                         and not context.evidence.rejection_reason() and not session.privacy.scrub_request(text)[1])
                intent = _stroke_pause_intent(" ".join(command.split())) if valid and addressed else None
                if intent == "stop":
                    await spoken_control("Stopped.", "voice_stop")
                    return True
                if not correction_paused:
                    if intent == "local_pause" or (
                            valid and not addressed and _BARE_STROKE_WAIT.fullmatch(text.strip())):
                        pause_for_correction()
                    elif stroke_command != drawing_command() or (intent == "pause" and len(text.encode()) > 200):
                        # A settled stroke or oversized final cannot reach the native parser.
                        if intent == "pause":
                            pause_for_correction()
                        else:
                            release_stroke()
                    elif (not valid or not addressed or len(text.encode()) > 200
                          or intent == "ordinary"):
                        release_stroke()
                        await voice_feedback("Start with Canopy and repeat, or type the change.")
                    else:
                        stroke_pausing |= intent == "pause"
                        release_stroke()
                        await emit("live.stroke", {"cmd_id": stroke_command, "seq": stroke_sequence,
                                                   "text": text.strip(), **bounds})
                    return True
                # A Mac pause before the first write expects a correction with
                # the original packet range after it drains. Never relay literals.
                if literal or context.dictating:
                    await voice_feedback("Start with Canopy and repeat, or type the change.")
                    return True
            if not correction_paused:
                return False
            # A stroke onset can prompt the Mac to pause after the interrupt returned.
            # The Mac accepts corrections only once it has received task.paused.
            if pause_job is not None:
                await asyncio.shield(pause_job)
            if session.mic_authorized and not session.stopped:
                command, addressed = split_wake_prefix(text)
                if (addressed and not context.evidence.rejection_reason() and len(text) <= 2000
                        and command.strip() and not session.privacy.scrub_request(text)[1]):
                    await emit("live.correction", {"text": text.strip(), **bounds})
                else:
                    await voice_feedback("Start with Canopy and repeat, or type the correction.")
            return True

        async def interrupt() -> None:
            if pending := cancel_worker():
                await emit("task.updated", {"task": {"status": "stopped", "summary": "Interrupted"}})
                await asyncio.gather(pending, return_exceptions=True)

        async def correction_interrupt() -> None:
            if stroke_command is not None:
                await emit("live.stroke", {"cmd_id": stroke_command, "seq": stroke_sequence})
            elif current_lesson:
                await interrupt()
            elif (worker and not worker.done()) or correction_paused:
                if job := pause_for_correction():
                    await asyncio.shield(job)

        async def voice_error(message: str) -> None:
            await emit("error", {"code": "voice_error", "message": message})

        async def voice_feedback(message: str) -> None:
            # No target observation or native grant was admitted for this feedback.
            await emit("error", {"code": "voice_feedback", "message": message})

        async def voice_partial(text: str) -> None:
            # Live words are preview-only; final text is always shown before sending.
            if session.mic_authorized and not session.stopped and text:
                await emit("live.transcript", {"text": text, "final": False})

        async def voice_partial_clear() -> None:
            if not session.stopped:
                await emit("live.transcript", {"text": "", "final": True})

        early_step: tuple[asyncio.Task, set[str], PreliminaryAction | None, str | None, int | None] | None = None

        def on_speech_start(started_ns: int) -> None:
            nonlocal speech_start_ns, early_step, stroke_command, stroke_sequence
            nonlocal stroke_packet, stroke_timeout
            stroke_command = drawing_command()
            if stroke_command is not None:
                stroke_sequence += 1
                stroke_packet = voice.speech_packets[0] if voice and voice.speech_packets else None
                desktop = session.desktop
                if isinstance(desktop, _SessionDispatch) and desktop.stroke_hold is None and worker:
                    hold = desktop.stroke_hold = asyncio.Event()
                    deadline = asyncio.get_running_loop().call_later(_STROKE_HOLD_SECONDS, expire_stroke)
                    stroke_timeout = deadline

                    def retire_hold(_: asyncio.Task) -> None:
                        nonlocal stroke_pausing, stroke_packet
                        if desktop.stroke_hold is hold:
                            if not correction_paused:
                                stroke_packet = None
                            deadline.cancel()
                            desktop.stroke_hold = None
                            stroke_pausing = False

                    worker.add_done_callback(retire_hold)
            speech_start_ns = started_ns
            early_step = None

        async def voice_early(text: str) -> bool:
            nonlocal early_step
            # The same fresh observation, permit and native checks as any spoken
            # command. Only an idle session that may act can start one early.
            if (stroke_command is not None or correction_paused or not session.mic_authorized
                    or session.stopped or current_lesson or session.review is not None
                    or session.pending_effect
                    or session.mode not in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND)
                    or (worker and not worker.done())):
                return False
            if session.decider.backend != "local":
                return False  # The risk check would ask an online model before the user has finished.
            before = worker, set(session.tasks)
            before_app = session.active_app
            await start(text, speech=True, speech_ns=speech_start_ns, early=True)
            if worker is before[0]:
                return False
            early_step = (worker, before[1], None, before_app, speech_start_ns)
            return True

        async def voice_early_retract(opposite: str) -> None:
            # The request turned out to be something else. Undo only a proven early step.
            nonlocal early_step
            step, early_step = early_step, None
            if step is None or worker is not step[0]:
                return
            await asyncio.gather(step[0], return_exceptions=True)
            proven = any(task.commands_verified for key, task in session.tasks.items() if key not in step[1])
            if not proven or session.pending_effect or session.stopped or worker is not step[0]:
                return
            await start(opposite, speech=True)
            if worker is not None and worker is not step[0]:
                await asyncio.gather(worker, return_exceptions=True)

        async def voice_preliminary(action: PreliminaryAction) -> bool:
            nonlocal early_step
            if (stroke_command is not None or correction_paused or not session.mic_authorized
                    or session.stopped or current_lesson
                    or session.review is not None or session.pending_effect
                    or session.mode not in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND)
                    or (worker and not worker.done())):
                return False
            if action.kind == PreliminaryKind.PRE_SCAN:
                # A v1 ax.query admits a Mac turn. Reserve it for run_speech's
                # mandatory final observation until scans have a distinct purpose.
                if session.voice_v1 or not session.active_app or session.active_app == "*":
                    return False
                obs_adm = now_monotonic_ns()
                valid = await observe_target()
                if correction_paused or not valid or session.stopped or challenge_visible(session.elements):
                    return False
                trace = session._make_trace(
                    cmd_id=session.next_cmd_id(),
                    provider_name="preliminary:prescan",
                    task=None,
                    admission_ns=obs_adm,
                    revision=session.observation_id,
                    trace_context={"speech_start_ns": speech_start_ns} if speech_start_ns is not None else None,
                )
                if speech_start_ns is not None:
                    trace.mark("first_reversible_action")
                trace.mark("observed_effect")
                trace.mark("visible_response")
                session.telemetry.finalize_trace(
                    trace,
                    cmd_id=trace.attempt_id.split(":")[-1],
                    command="inspect",
                    mode=session.mode.value,
                    provider="preliminary:prescan",
                    ok=True,
                )
                return True

            if session.decider.backend != "local":
                return False  # The risk check would ask an online model before the user has finished.
            before = worker, set(session.tasks)
            before_app = session.active_app
            cmd_text = action.spoken_command or action.command.raw
            await start(cmd_text, speech=True, speech_ns=speech_start_ns, early=True)
            if worker is before[0]:
                return False
            early_step = (worker, before[1], action, before_app, speech_start_ns)
            return True

        async def voice_preliminary_cancel(reason: str, opposite: str | None) -> None:
            nonlocal early_step
            step, early_step = early_step, None
            if step is None or worker is not step[0]:
                return
            if not step[0].done():
                cancel_worker()
            await asyncio.gather(step[0], return_exceptions=True)
            proven = any(task.commands_verified for key, task in session.tasks.items() if key not in step[1])
            if not proven or not opposite or session.pending_effect or session.stopped or worker is not step[0]:
                return
            await start(opposite, speech=True)
            if worker is not None and worker is not step[0]:
                await asyncio.gather(worker, return_exceptions=True)

        async def voice_preliminary_settled() -> bool:
            step = early_step
            if step is None or worker is not step[0]:
                return False
            await asyncio.gather(step[0], return_exceptions=True)
            return any(task.commands_verified for key, task in session.tasks.items() if key not in step[1])

        async def voice_command(text: str) -> None:
            nonlocal early_step
            step, early_step = early_step, None
            prelim_receipts: list[dict] | None = None
            turn_speech_ns = speech_start_ns
            if step is not None and worker is step[0]:
                if not step[0].done():
                    await asyncio.gather(step[0], return_exceptions=True)
                action = step[2]
                before_app = step[3]
                turn_speech_ns = step[4] if step[4] is not None else speech_start_ns
                new_tasks = [task for key, task in session.tasks.items() if key not in step[1]]
                if action is not None and any(t.commands_verified > 0 for t in new_tasks) and session.active_app:
                    row = receipt(
                        action.command,
                        before_app or session.active_app,
                        session.active_app,
                        "Preliminary action verified",
                        text,
                    )
                    row["fingerprint"] = action.command.fingerprint
                    row["app_before"] = before_app
                    if (action.kind == PreliminaryKind.OPEN_APP and session.general_act
                            and session.mode == ExecutionMode.DRIVE):
                        opened = None if step[0].cancelled() or step[0].exception() else step[0].result()
                        if (not opened or opened.identity !=
                                ((opened.before, action.command.fingerprint), None, frozenset())):
                            await voice_error("Could not verify the opened window. Check it before continuing.")
                            return
                        row["before"] = row["app_before"] = opened.before
                        row["evidence"] = opened.evidence
                        row["_open_proof"] = opened
                    prelim_receipts = [row]
            await start(text, speech=True, speech_ns=turn_speech_ns, preliminary_receipts=prelim_receipts)

        async def voice_dictation(text: str, context: VoiceContext) -> None:
            nonlocal worker
            if not session.mic_authorized or current_lesson:
                return
            if session.privacy.scrub_request(text)[1]:
                await voice_feedback(PrivacyShield.REQUEST_BLOCKED)
                return
            if not refresh_voice or session.mode not in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
                await voice_feedback(classify_utterance(text, context).written_reply)
            elif worker and not worker.done():
                await emit("error", {"code": "busy", "message": "A task is already running"})
            else:
                worker = asyncio.create_task(run_speech(text, context))

        def release_legacy_preparation(task: asyncio.Task) -> None:
            nonlocal preparation
            if preparation is task:
                preparation = None

        async def begin_voice(data: dict) -> None:
            nonlocal voice, preparation, stroke_changes, correction_sequences, takeover_controls
            selected = None
            try:
                if self.host not in LOOPBACK_HOSTS:
                    raise ValueError
                if route_required or "voice_route" in data:
                    if not refresh_voice or not route_required:
                        raise ValueError
                    selected = route.validate(data)
                # Legacy clients may use only the verified local default. A missing
                # recognizer would let VoiceInput select an environment-backed STT.
                recognizer = await route.prepare((selected or route.BASE)["model_id"])
                if recognizer is None:
                    raise ValueError
            except Exception:
                await emit("error", {"code": "voice_unavailable",
                                     "message": "Cannot verify the selected local Whisper model. Check speech overrides or type instead."})
                return
            if session.stopped or asyncio.current_task().cancelling():
                return

            if selected is None:
                # Only v1 pins the recording to this connection after preparation.
                preparation = None

            async def draft_offer(command: str) -> bool:
                # Offer disclosure is local, requires the authenticated recording
                # and never enters the planner or the observation/action path.
                if (session.stopped or not session.mic_authorized or current_lesson
                        or (worker and not worker.done()) or session.review is not None
                        or not session.scope_id or not session.active_app or session.scan_status != "complete"
                        or session.transient_layer or session.capture_held or session.scope_revoked
                        or session.observation_invalidated.is_set() or session.has_secure_control()
                        or challenge_visible(session.elements)):
                    return False
                await emit("voice.draft.offer", {"recording_id": selected["recording_id"], "command": command})
                return True

            controls_only = selected is not None and data.get("controls_only") is True

            consumed_control = 0

            async def paused_feedback(text: str, context: VoiceContext, packets: tuple[int, int] | None) -> bool:
                nonlocal consumed_control
                if (data.get("takeover_controls") is True and packets and selected
                        and consumed_control < packets[0] <= packets[1]
                        and session.mode == ExecutionMode.DRIVE and session.mic_authorized
                        and not session.stopped and not current_lesson and not session.pending_effect):
                    consumed_control = packets[1]
                    control = _takeover_control(text, context)
                    if control and not session.privacy.scrub_request(text)[1]:
                        await emit("live.takeover", {"recording_id": selected["recording_id"],
                                   "first_seq": packets[0], "last_seq": packets[1], "control": control})
                        return True
                await voice_feedback("Paused. Type Resume to continue, or say Stop or Mic off.")
                return True

            can_offer_draft = (not controls_only and selected is not None and selected["language_hint"] == "en"
                               and data.get("review_draft") is True and session.local_only
                               and session.mode != ExecutionMode.DRIVE)
            can_preliminary = (not controls_only and refresh_voice
                               and isinstance(recognizer, (LocalWhisperSTT, WhisperCppServerSTT)))
            correction_sequences = data.get("correction_sequences") is True
            stroke_changes = bool(not controls_only and selected and data.get("live_corrections") is True
                                  and data.get("stroke_revisions") is True)
            interrupt_task = correction_interrupt if selected and data.get("live_corrections") is True else interrupt

            async def speech_interrupt() -> None:
                if finishing is not None and worker is finishing:
                    # Keep the single worker until the budget/report is delivered.
                    # Stop still cancels both jobs through shutdown.
                    await asyncio.shield(finishing)
                else:
                    await interrupt_task()

            voice = VoiceInput(
                session.live,
                on_command=voice_command,
                lesson_active=lambda: current_lesson is not None,
                on_interrupt=speech_interrupt,
                on_error=voice_feedback,
                on_draft_offer=draft_offer if can_offer_draft else None,
                on_voice_control=spoken_control,
                on_stop=voice_ended,
                on_dictation=voice_dictation,
                on_partial=voice_partial,
                on_partial_clear=voice_partial_clear,
                on_settled=(paused_feedback if controls_only else
                            settled_correction if data.get("live_corrections") is True and selected else None),
                # Local recognition only, so a pause never costs money or sends more audio out.
                on_early=voice_early if can_preliminary else None,
                on_early_retract=voice_early_retract,
                on_preliminary=voice_preliminary if can_preliminary else None,
                on_preliminary_cancel=voice_preliminary_cancel,
                on_preliminary_settled=voice_preliminary_settled,
                on_speech_start=on_speech_start,
                preliminary_context=lambda: (session.mode, session.active_app, session.elements),
                stt=recognizer,
                local_only=session.local_only,
                egress=session.egress,
                budget=session.budget,
            )
            session.live.config.live_provider = voice.provider
            state = session.live.start()
            if not voice.start(str(data.get("language_hint", "auto")),
                               dictation=data.get("dictation") is True):
                await voice.stop()
                voice = None
                session.live.stop("unavailable")
                await emit("error", {"code": "voice_unavailable",
                                     "message": "Configure a local Whisper model and whisper-cli to enable voice."})
                return
            session.mic_authorized = True
            if selected:
                session.voice_v1 = True
                state.data["voice_route"] = selected
                if controls_only:
                    state.data["controls_only"] = True
                    if data.get("takeover_controls") is True and session.mode == ExecutionMode.DRIVE:
                        takeover_controls = True
                        state.data["takeover_controls"] = True
            await emit("live.state", state.data)

        async def revocation_error() -> None:
            # A terminal task update would make the client forget its pending resume ID.
            await emit("error", {"code": "bad_revocations", "message": "Reconnect to retry revoking paused tasks."})

        async def shutdown(reason: str, *, written_reply: str | None = None, revoke: str | None = None,
                           task_stop: bool = False) -> None:
            nonlocal voice, current_lesson, checkpoint_on_disconnect
            session._motion_refusal = None
            session.take_motion_check()
            session._draft_decline = None
            session.take_deferred_draft()
            checkpoint_on_disconnect = reason == "disconnect" and not correction_paused and not session.scoped_background
            if reason != "disconnect" or session.scoped_background:
                for task in session.tasks.values():
                    task.resumable = False
            current_lesson = None
            # No yield until input, review, planning and transcription are revoked.
            if stroke_timeout:
                stroke_timeout.cancel()
            session.mic_authorized = False
            session.scroll_memory = ScrollFollowupMemory()
            if session.pending_effect:
                session.pending_effect = replace(session.pending_effect, interrupted=True)
            pending = cancel_worker()
            interrupted_task = pending is not None and pending is not finishing
            jobs = voice.cancel() if voice else set()
            if preparation and not preparation.done() and preparation is not asyncio.current_task():
                preparation.cancel()
                jobs.add(preparation)
            voice = None
            hints_stop_task = asyncio.create_task(stop_hints(reason)) if hints is not None else None
            if hints_stop_task is not None:
                jobs.add(hints_stop_task)
            session.vision.clear()
            session.latest_frame_jpeg = None
            session.latest_frame_seq = 0
            jobs.update(session.close_local_planner())
            jobs.update(session.router.close_connections())
            live_stop = reason in ("live.stop", "voice_stop", "mic_off")
            if session.live_bridge:
                session.live_bridge.revoke(reason)
                if not live_stop:
                    jobs.add(asyncio.create_task(session.live_bridge.close()))
            if session.pending_effect and live_stop:
                written_reply = "Stopped. An action may have reached the desktop. Check it before repeating."
            if live_stop:
                state = session.live.stop("voice_stop" if reason == "voice_stop" else "client_stop")
            else:
                session.stop_all()
            # Cancel input before touching disk. A stop may also carry a grant
            # from a previous socket. Attempt both even if one deletion fails.
            tokens = {revoke} if revoke is not None else set()
            if reason not in ("disconnect", "mic_off") and correction_paused and session.tasks:
                tokens.add(next(reversed(session.tasks.values())).resume_id)
            revoked = True
            for token in tokens:
                if not self._revoke_checkpoint(token):
                    revoked = False
            if pause_job and not pause_job.done():
                pause_job.cancel()
                jobs.add(pause_job)
            if pending:
                jobs.add(pending)
            try:
                if not revoked:
                    await revocation_error()
                    return
                if live_stop:
                    # Only the first terminal envelope carries the user control. Older
                    # clients still see a normal stop, including on recognition failure.
                    control = {"control": "stop_task"} if task_stop else {}
                    if interrupted_task:
                        await emit("task.updated", {"task": {"status": "stopped", "summary": "Interrupted"}, **control})
                        control = {}
                    if reason == "mic_off":
                        control = {"control": "mic_off"}
                    await emit("live.state", {**state.data, **control, **({"message": written_reply} if written_reply else {})})
                elif reason == "task.dismiss":
                    await emit("task.updated", {"task": {"status": "stopped", "summary": "Stopped"}})
            finally:
                await asyncio.gather(*jobs, return_exceptions=True)

        async def spoken_control(message: str, reason: str) -> None:
            await shutdown(reason, written_reply=message, task_stop=reason == "voice_stop")

        async def voice_ended(message: str) -> None:
            await shutdown("voice_stop", written_reply=message)

        try:
            async for message in websocket:
                try:
                    env = None if isinstance(message, bytes) else Envelope.from_json(message)
                except ValueError:
                    env = None
                # The very next inbound frame spends the opportunity, even
                # malformed input, a different session ID, or an early check.
                if session and (env is None or env.type not in ("motion.check", "motion.move") or env.session != session.session_id):
                    session.take_motion_check()
                if session and (env is None or env.type != "draft.correction.check"
                                or env.session != session.session_id):
                    session.take_deferred_draft()
                # Staging a native motion veto skips recapture. Any other frame,
                # even a duplicate during cleanup, breaks this one result pair.
                if session and session._motion_refusal:
                    if (env is None or not self.owner_token or self.host not in LOOPBACK_HOSTS
                            or not session._motion_refusal.accepts(env)):
                        session._motion_refusal = None
                if session and session._draft_decline:
                    if (env is None or not self.owner_token or self.host not in LOOPBACK_HOSTS
                            or (env.type == "ax.elements" and not self._valid_voice_controls(env.data.get("elements")))
                            or not session._draft_decline.receive(session, env)):
                        session._draft_decline = None
                if session and (pending := session.pending_effect) and pending.blankness:
                    # Any intervening message, including media or malformed input, breaks the pair.
                    if (env is None or not self.owner_token or self.host not in LOOPBACK_HOSTS
                            or (env.type == "ax.elements" and not self._valid_voice_controls(env.data.get("elements")))
                            or not pending.blankness.receive(session, pending, env)):
                        session.pending_effect = replace(pending, blankness=None)
                if isinstance(message, bytes):
                    if text_only_hints or (session and session.scoped_background):
                        return
                    if session and not session.stopped:
                        try:
                            frame = decode_media_frame(message)
                        except ValueError:
                            if voice and preparation:
                                await shutdown("live.stop", written_reply="Invalid recording. Please repeat the request.")
                                continue
                            await emit("error", {"code": "bad_frame", "message": "Bad media packet"})
                            continue
                        if correction_paused and frame.kind != MediaKind.AUDIO_IN:
                            continue
                        if frame.kind == MediaKind.AUDIO_IN:
                            if voice and session.mic_authorized:
                                damaged = voice.damaged(frame.seq, frame.payload)
                                if preparation and damaged:
                                    await shutdown("live.stop", written_reply="Audio interrupted. Please repeat the request.")
                                else:
                                    was_discarding = voice.is_discarding
                                    voice.feed(frame.seq, frame.payload)
                                    if damaged and not was_discarding:
                                        await voice_feedback("Audio interrupted briefly. Please repeat if needed.")
                            elif hints and hints.config.allow_audio_input and session.mic_authorized:
                                try:
                                    hints.push_audio(frame.payload, mic_authorized=True)
                                except (ValueError, BudgetExceededError):
                                    await emit_hints_error("input_rejected", "Hint audio exceeded the limit.")
                                    await stop_hints("input_rejected")
                        elif (frame.kind == MediaKind.SCREEN_FRAME and later_frame is not None
                              and later_frame["seq"] == frame.seq):
                            # Never let a late picture stand in for the first one of a newer observation.
                            meta, later_frame = later_frame, None
                            refused = ("stale_observation" if voice_ready is not None
                                       else session.ingest_later_frame(frame, meta))
                            if refused is None and "cmd_id" not in meta:
                                await push_hint_frame(frame.payload)
                            await emit_frame_reply(frame.seq, refused)
                        elif frame.kind == MediaKind.SCREEN_FRAME and voice_ready is not None:
                            if not voice_ready.done() and frame.seq == voice_frame:
                                result = session.ingest_binary_frame(message, expected_generation=voice_frame_gen)
                                voice_ready.set_result(result["kind"] == "screen_frame")
                        elif frame.kind == MediaKind.SCREEN_FRAME and accept_screen:
                            ingested = session.ingest_binary_frame(message, expected_generation=accept_screen_gen)
                            if ingested.get("kind") == "screen_frame":
                                await push_hint_frame(frame.payload)
                    continue
                if env is None:
                    await emit("error", {"code": "bad_envelope", "message": "Invalid envelope"})
                    continue
                if env.type == "session.create" and session is None:
                    try:
                        session, reply = self._create(env.data, websocket)
                    except (PermissionError, ValueError) as exc:
                        await emit("error", {"code": "unauthorized", "message": str(exc)})
                        return
                    # Only the authenticated first message may open the resume
                    # gate. Apply offline stops before acknowledging this socket.
                    revoked = env.data.get("revoked_tasks")
                    if self.owner_token and revoked is not None:
                        if not isinstance(revoked, list) or not all(isinstance(t, str) for t in revoked):
                            await emit("error", {"code": "bad_revocations", "message": "Invalid task revocations"})
                            return
                        for token in self._failed_revocations.union(revoked):
                            self._revoke_checkpoint(token)
                        if self._failed_revocations:
                            await revocation_error()
                            return
                        revocations_processed = True
                        reply["revocations_processed"] = True
                    session.on_mail_settled = self._retire_history_offers
                    for peer in self.sessions.values():
                        peer.take_motion_check()
                        peer.take_deferred_draft()
                    self.sessions[session.session_id] = session
                    task_events = "task.started" in reply["capabilities"]
                    stream_replies = REPLY_CAPABILITY in reply["capabilities"]
                    app_notes_enabled = APP_NOTES_CAPABILITY in reply["capabilities"]
                    session.tracked_observations = task_events
                    if "task.progress" in reply["capabilities"]:
                        session.on_progress = progress
                    teaching = "lesson.v1" in reply["capabilities"]
                    refresh_voice = "voice.observe" in reply["capabilities"]
                    production_e2e_evidence = PRODUCTION_E2E_EVIDENCE in reply["capabilities"]
                    requested = env.data.get("capabilities")
                    route_required = isinstance(requested, list) and "voice.route.v1" in requested
                    if route_required:
                        session.mic_authorized = False
                    hints_enabled = HINTS_CAPABILITY in reply["capabilities"]
                    text_only_hints = TEXT_HINT_CAPABILITY in reply["capabilities"]
                    if "budget.reserve.v1" in reply["capabilities"]:
                        session.budget.record_spend = record_spend
                    if "planner.model.active" in reply["capabilities"]:
                        session.router.on_planner_success = planner_active
                    await emit("session.created", reply)
                    continue
                if (session is None or env.session not in (None, session.session_id)
                        or (task_events and env.session is None)):
                    await emit("error", {"code": "no_session", "message": "Session mismatch"})
                    continue
                if env.type in ("motion.check", "motion.move"):
                    idle = (self.owner_token and self.host in LOOPBACK_HOSTS and len(self.sessions) == 1
                            and self.sessions.get(env.session) is session and session.journal is self.journal
                            and worker and worker.done() and not worker.cancelled() and not worker.exception()
                            and not (voice or current_lesson or hints or correction_paused
                                     or session.review or session.history_offer or session.scoped_background))
                    if env.type == "motion.check":
                        await emit("motion.checked", session.check_motion(env.data, idle=bool(idle)))
                    else:
                        await emit("motion.signed", session.sign_motion_move(
                            env.data, idle=bool(idle), token=self.owner_token or ""))
                    continue
                if env.type == "draft.correction.check" and not session.scoped_background:
                    idle = (self.owner_token and self.host in LOOPBACK_HOSTS and len(self.sessions) == 1
                            and env.session == session.session_id and worker and worker.done()
                            and not worker.cancelled() and not worker.exception()
                            and not (voice or current_lesson or hints or correction_paused
                                     or session.review or session.history_offer))
                    await emit("draft.correction.checked", correction_check(session, env.data, idle=bool(idle)))
                    continue
                if env.type in ("reference.created", "reference.checked"):
                    if session._native_refs:
                        session._native_refs.receive(env)
                    continue
                if env.type == "history.checked":
                    offer = session.history_offer
                    released = False
                    if (session.history_controls and env.session == session.session_id and offer
                            and (not session.stopped or time.monotonic() < offer.expires_at)
                            and env.data == {"token": offer.token} and (not worker or worker.done())
                            and not any(s.pending_effect and s.pending_effect.journal_id == offer.action_id
                                        and s.desktop and s.desktop.pending for s in self.sessions.values())):
                        try:
                            released = offer.journal.release_checked(offer.action_id)
                        except (OSError, sqlite3.Error):
                            pass
                        if released:
                            if session.pending_effect and session.pending_effect.journal_id == offer.action_id:
                                session._reconcile_dispatch_effect(session.pending_effect.command_id)
                            session.history_offer = None
                            session.history_notice_token = None
                            # Retire the entire turn, including queued speech and
                            # resume grants. Only a new request can act again.
                            await shutdown("history.checked")
                    result = {"released": released}
                    if released and offer:
                        result["token"] = offer.token
                    elif isinstance(token := env.data.get("token"), str) and len(token) == 36:
                        # A click may cross a withdrawal. Its rejection belongs to
                        # the clicked notice, never a newer offer.
                        try:
                            result["token"] = str(uuid.UUID(token))
                        except ValueError:
                            pass
                    await emit("history.result", result)
                    continue
                if session.stopped and session.history_controls:
                    await emit("error", {"code": "inactive", "message": "Session stopped"})
                    continue
                if session.scoped_background:
                    if (env.type not in BACKGROUND_MESSAGES or (env.type == "input.text.append" and (
                            scoped_request or not background_scope or set(env.data) != {"text"}))):
                        await emit("error", {"code": "inactive", "message": "Background request unavailable"})
                        return
                    if env.type == "input.text.append":
                        scoped_request = True
                if env.type == "live.controls.drain":
                    token = env.data.get("token")
                    if (takeover_controls and voice and session.mic_authorized and not session.stopped
                            and env.session == session.session_id and isinstance(token, str) and len(token) == 36
                            and await voice.drain_controls()):
                        await emit("live.controls.drained", {"token": token})
                    else:
                        await emit("error", {"code": "voice_unavailable", "message": "Voice controls interrupted"})
                    continue
                if env.type in ("task.dismiss", "live.stop"):
                    token = env.data.get("resume_id") if self.owner_token else None
                    if text_only_hints:
                        if isinstance(token, str) and not self._revoke_checkpoint(token):
                            await revocation_error()
                        return
                    await shutdown(env.type, revoke=token if isinstance(token, str) else None)
                    continue
                if text_only_hints:
                    # A dedicated socket cannot dispatch commands, issue approvals, or accept media.
                    if env.session != session.session_id or env.type in (
                        "realtime.hints.stop", "realtime.hints.pause"
                    ):
                        return
                    if env.type == "realtime.hints.start" and hints is None and env.data == {
                        "provider": WRITTEN_PROVIDER, "explicit_consent": True, "allow_cloud": True
                    } and env.data["explicit_consent"] is True and env.data["allow_cloud"] is True:
                        await start_hints({**env.data, "max_turns_per_session": 1,
                                           "max_hint_chars": 240, "max_duration_s": 30})
                        if hints is None:
                            return
                        continue
                    if env.type == "realtime.hints.text" and hints and set(env.data) == {"text"}:
                        if hint_job is not None:
                            await emit_hints_error("question_rejected", "One question per session.")
                            return
                        hint_job = asyncio.create_task(answer_hint(hints, env.data["text"]))
                        continue
                    await emit_hints_error("question_rejected", "Written hint unavailable.")
                    return
                # Live planning always requires a command-tagged snapshot, even
                # when the client did not subscribe to task lifecycle events.
                bind_observation = session.tracked_observations
                if env.type == "task.unsent":
                    effect = session.pending_effect
                    if (correction_paused and self.owner_token and env.session == session.session_id
                            and pause_job and not pause_job.done() and effect and effect.interrupted
                            and not effect.snapshot_matched and not effect.confirmed
                            and env.data == {"cmd_id": effect.command_id}):
                        unsent.set()
                    continue
                # V1 observations may withdraw recording consent, never grant it.
                # Honor withdrawal even during route preparation or a parked correction.
                if (route_required and preparation and (voice or not preparation.done())
                        and env.type in ("ax.elements", "ax.result", "ax.text.pending")
                        and "mic_authorized" in env.data and env.data["mic_authorized"] is not True):
                    await shutdown("live.stop", written_reply="Microphone access revoked.")
                    continue
                if correction_paused and env.type not in ("budget.recorded", "budget.refused"):
                    continue
                if env.type == "task.pause":
                    if self.owner_token and env.session == session.session_id and not current_lesson and not env.data:
                        pause_for_correction()
                    continue
                if voice and env.type in ("input.text.append", "task.resume", "undo.request",
                                          "observation.held", "ax.invalidated"):
                    voice.supersede()
                    if preparation and env.type == "ax.invalidated":
                        await interrupt()
                # A shared AX-only voice reply is not yet an observation. Keep it
                # out of session state until the Mac has rechecked the window.
                if env.type in ("ax.text.pending", "ax.text.confirm"):
                    if (voice_ready is None or voice_ready.done() or voice_frame is not None
                            or env.data.get("request_id") != voice_query):
                        await emit("error", {"code": "unexpected_observation", "message": "No matching voice request"})
                        continue
                    if env.type == "ax.text.pending":
                        if (pending_text is not None or env.data.get("screen_authorized") is not True
                                or "frame_seq" in env.data or "cmd_id" in env.data):
                            voice_ready.set_result(False)
                        else:
                            pending_text = env
                        continue
                    if pending_text is None or set(env.data) != {"request_id"}:
                        voice_ready.set_result(False)
                        continue
                    env = replace(pending_text, type="ax.result")
                    pending_text = None
                elif (env.type == "ax.result" and voice_ready is not None and not voice_ready.done()
                      and env.data.get("request_id") == voice_query):
                    # A second reply cannot bypass the hold. Legacy clients may
                    # still send unshared controls or pair a reply with a frame.
                    shared_text = (env.data.get("frame_seq") is None
                                   and env.data.get("screen_authorized", session.screen_authorized) is True
                                   and SharingChoices.from_wire(env.data.get("sharing")).text)
                    if pending_text is not None or shared_text:
                        voice_ready.set_result(False)
                        continue
                if env.type in ("budget.recorded", "budget.refused"):
                    key = env.data.get("request_id")
                    pending = pending_spend.get(key) if isinstance(key, str) else None
                    if env.session == session.session_id and pending and not pending.done():
                        pending.set_result(env.type == "budget.recorded" and set(env.data) == {"request_id"})
                elif env.type == "media.frame.meta":
                    seq = env.data.get("seq")
                    if not session.vision.enabled or env.session != session.session_id or type(seq) is not int \
                            or not 0 < seq <= 0xFFFFFFFF:
                        await emit("error", {"code": "bad_frame", "message": "Unexpected picture"})
                    else:
                        # One slot. A newer announcement replaces a picture that never came.
                        later_frame = env.data
                elif env.type == "planner.model.switch":
                    # Legacy clients must reconnect. A socket owns observations,
                    # pending effects, permits and planner feedback for one route.
                    await shutdown("model_change")
                    await emit("error", {"code": "reconnect_required",
                                         "message": "Start a new session to change models."})
                    return
                elif env.type == "confirm.reply":
                    if (env.session != session.session_id or not session.review
                            or not session.review.resolve(env)):
                        await emit("error", {"code": "unexpected_review", "message": "No matching review"})
                elif env.type == "observation.held":
                    accept_screen = False
                    accept_screen_gen = None
                    reason = str(env.data.get("reason") or "capture_held")
                    raw_gen = env.data.get("capture_generation")
                    gen = int(raw_gen) if isinstance(raw_gen, int) else None
                    if reason == "scope_revoked":
                        session.revoke_capture_scope(reason)
                    else:
                        session.hold_capture(reason, new_generation=gen)
                    if voice_ready is not None and not voice_ready.done():
                        voice_ready.set_result(False)
                    if hints is not None:
                        await stop_hints(reason)
                    await interrupt()
                elif env.type == "action.readback":
                    effect = session.pending_effect
                    if (self.owner_token and env.session == session.session_id and not effect
                            and (not worker or worker.done()) and reconcile_readback(session, env.data)):
                        session._reconcile_dispatch_effect(env.data.get("cmd_id"))
                        await shutdown("readback")
                        await emit("action.readback.ack", env.data)
                    elif (session.voice_v1 and env.session == session.session_id
                            and effect and effect.matches_readback(env.data)
                            and session._record_effect(JournalStatus.VERIFIED, reconcile=True)):
                        # Speech onset can interrupt an edit before the replacement
                        # utterance ends. Retire capture and any queued replacement
                        # before echoing the strictly validated, value-free binding.
                        await shutdown("readback")
                        session.pending_effect = replace(effect, confirmed=True)
                        await emit("action.readback.ack", env.data)
                    else:
                        await emit("error", {"code": "unexpected_readback", "message": "No matching interrupted edit"})
                elif env.type == "action.result":
                    # Capture pre-mutation fields so fallback/privacy rewrites cannot turn
                    # a contradictory NOT_SENT payload into a clean fence release.
                    raw_result = env.data.copy()
                    if (raw_result.get("dispatch_certainty") in (DispatchCertainty.NOT_SENT,
                                                                  DispatchCertainty.OBSERVED_EFFECT)
                            and contradictory_desktop_result(raw_result)):
                        # Scrubbing evidence or dropping an uncorrelated partial must
                        # never manufacture a clean refusal or a late confirmation.
                        env.data.update(ok=False, verified=False, retryable=False, partial_change=False,
                                        dispatch_certainty=DispatchCertainty.POSSIBLY_SENT,
                                        evidence="", message="Inconsistent desktop result")
                    step = session._deferred_step
                    deferred = step is not None and step.matches(raw_result)
                    if step and ((raw_result.get("decision") == "deferred" and not deferred)
                                 or step.contradicts_fresh(raw_result)):
                        # Refuse contradictory or unbound deferrals without clearing the write fence.
                        env.data.update(ok=False, verified=False, retryable=False, partial_change=False,
                                        dispatch_certainty=DispatchCertainty.POSSIBLY_SENT, evidence="")
                    effect = session.pending_effect
                    # Do not infer native certainty from legacy success flags
                    # or treat a signed review requirement as the user's answer.
                    if (effect and session.general_act and effect.document_task
                            and raw_result.get("cmd_id") == effect.command_id and raw_result.get("ok") is True
                            and (raw_result.get("dispatch_certainty") != DispatchCertainty.OBSERVED_EFFECT
                                 or raw_result.get("partial_change") is not False
                                 or (effect.document_edit and raw_result.get("approved") is not True))):
                        env.data.update(ok=False, verified=False, retryable=False, partial_change=False,
                                        dispatch_certainty=DispatchCertainty.POSSIBLY_SENT,
                                        evidence="", message="Incomplete native document receipt.")
                    # A contradictory refusal cannot settle the document write.
                    # Check before privacy or observation fallback rewrites flags.
                    if (effect and effect.document_edit and raw_result.get("cmd_id") == effect.command_id
                            and raw_result.get("dispatch_certainty") == DispatchCertainty.NOT_SENT
                            and (raw_result.get("ok") is not False or raw_result.get("verified") is not False
                                 or raw_result.get("partial_change") is not False
                                 or raw_result.get("change_observed", False) is not False
                                 or raw_result.get("evidence", "") != "")):
                        env.data.update(ok=False, verified=False, retryable=False, partial_change=False,
                                        dispatch_certainty=DispatchCertainty.POSSIBLY_SENT,
                                        evidence="", message="Please check the document for changes.")
                    # Inspect the full native message before dispatch clips it.
                    for key in ("evidence", "message"):
                        raw = env.data.get(key)
                        if isinstance(raw, str) and session.privacy.scrub_area(raw)[1]:
                            env.data.update(ok=False, verified=False, retryable=False,
                                            evidence="", message=PRIVATE_WINDOW)
                            break
                    if env.data.get("partial_change") is True and (
                        not task_events or env.data.get("cmd_id") != last_observed_command
                    ):
                        effect = session.pending_effect
                        if (effect and effect.command_id == env.data.get("cmd_id") and effect.kind in
                                (CommandKind.CANVAS, CommandKind.CROSS_DRAG, CommandKind.VISUAL_ACT)):
                            # A stroke has no undo entry to arm. Report it, and keep its write fence.
                            env.data.update(retryable=False, message="No matching window observation arrived. "
                                            + str(env.data.get("message", "Input stopped partway.")))
                        else:
                            # Force failure with no undo entry. Legacy observations
                            # carry no proof they belong to this command.
                            env.data.update(partial_change=False, retryable=False, verified=False,
                                            ok=False, message="No correlated window observation")
                    if bind_observation and env.data.get("ok") is True and (
                        env.data.get("cmd_id") != last_observed_command or not session.active_app
                    ):
                        # A success acknowledgement cannot substitute for the
                        # post-action AX snapshot, including on single-step tasks.
                        env.data["verified"] = False
                    effect = session.pending_effect
                    confirmed = (voice and effect and last_observed_command == effect.command_id
                                 and effect.matches_receipt(env.data))
                    if confirmed:
                        # Preserve the readback even if the worker is cancelled
                        # before it can consume the native result.
                        session.pending_effect = replace(effect, confirmed=True)
                    received = session.desktop and session.desktop.receive(env)
                    if session._motion_refusal:
                        if received and env.data == raw_result:
                            session._motion_refusal.received = True
                        else:
                            session._motion_refusal = None
                    if received and deferred:
                        # receive accepted this session and the first pending command only.
                        step.accept()
                    if not received and not confirmed:
                        late_mail = (
                            not session.stopped
                            and env.session == session.session_id
                            and effect is not None
                            and effect.mail_reconciliation_outcome(
                                env.data, session=session, snapshot_cmd_id=last_observed_command,
                                raw=raw_result,
                            )
                        )
                        if late_mail and not effect.timed_out:
                            # Keep only the validated outcome, never raw receipt data.
                            session.pending_effect = replace(effect, deferred_mail_outcome=late_mail)
                        elif not late_mail or not await session._settle_mail(late_mail):
                            await emit("error", {"code": "unexpected_result", "message": "No matching action"})
                    elif env.data.get("ok") is True:
                        session.vision.note_action(time.monotonic())
                elif env.type == "ax.invalidated":
                    if (bind_observation or hints_enabled) and self.owner_token and env.session == session.session_id:
                        accept_screen = False
                        session.invalidate_observation()
                        screen_binding = None
                        if (current_lesson or pending_text is not None) and voice_ready and not voice_ready.done():
                            voice_ready.set_result(False)
                        if hints is not None:
                            await stop_hints("ax_invalidated")
                elif env.type in ("ax.elements", "ax.result"):
                    # Typed requests and speech share a socket. A second request
                    # must not retarget a running task before it gets a busy reply.
                    accept_screen = False
                    accept_screen_gen = None
                    busy = worker is not None and not worker.done()
                    mail_snapshot = None
                    cmd_id = env.data.get("cmd_id")
                    observed = env.data.get("active_app")
                    if session.scoped_background:
                        scope = env.data.get("scope_id")
                        try:
                            valid_scope = isinstance(scope, str) and str(uuid.UUID(scope)) == scope.lower()
                        except ValueError:
                            valid_scope = False
                        if (observed != session.target_app or not valid_scope
                                or (background_scope and scope != background_scope)
                                or not self._background_controls_only(env.data)
                                or any(env.data.get(key) for key in ("mic_authorized", "screen_authorized",
                                                                    "window_shared", "window_text", "selections"))):
                            await emit("error", {"code": "stale_target", "message": "Background target changed"})
                            return
                        background_scope = scope
                    speech = env.type == "ax.result"
                    raw_gen = env.data.get("capture_generation")
                    obs_gen = int(raw_gen) if type(raw_gen) is int and raw_gen >= 0 else None
                    raw_media_req = env.data.get("media_requirement")
                    omission = env.data.get("omission_reason")
                    omission_str = str(omission) if isinstance(omission, str) and omission else None
                    held_flag = env.data.get("capture_held") is True
                    revoked_flag = env.data.get("scope_revoked") is True
                    pending_now = session.desktop.pending if session.desktop else None
                    in_flight = busy or bool(pending_now and not pending_now[1].done())
                    step = session._deferred_step
                    if speech and (voice_ready is None or voice_ready.done() or voice_frame is not None
                                   or env.data.get("request_id") != voice_query or cmd_id is not None):
                        await emit("error", {"code": "unexpected_observation",
                                             "message": "No matching voice request"})
                        continue
                    refreshing = not speech and step is not None and step.take_refresh(env)
                    if obs_gen is not None and obs_gen < session.capture_generation:
                        if refreshing:
                            step.close()
                        if speech and voice_ready is not None and not voice_ready.done():
                            voice_ready.set_result(False)
                        else:
                            await emit("error", {"code": "capture_stale_generation",
                                                 "message": "Stale capture generation"})
                        continue
                    if speech:
                        seq = env.data.get("frame_seq")
                        controls = env.data.get("elements")
                        blocked_visual = (
                            held_flag
                            or revoked_flag
                            or (seq is None and (raw_media_req in ("image_required", "unavailable") or omission_str is not None))
                        )
                        if (not isinstance(observed, str) or not observed.strip() or observed == "*"
                                or not self._valid_voice_controls(controls)
                                or (voice_requires_editor and any(
                                    not {"enabled", "focused", "secure"} <= element.keys() for element in controls
                                ))
                                or (preparation and session.active_app and session.active_app != observed)
                                or (preparation and session.bound_window_id is not None
                                    and session.bound_window_id != env.data.get("window_id"))
                                or (session.target_app and observed != session.target_app)
                                or (session.mode == ExecutionMode.BACKGROUND and observed != session.active_app)
                                or (seq is not None and (type(seq) is not int or not 0 <= seq <= 0xFFFFFFFF))
                                or blocked_visual):
                            voice_ready.set_result(False)
                            continue
                        voice_frame = seq
                        voice_frame_gen = obs_gen
                    elif bind_observation and not refreshing and (in_flight or cmd_id is not None):
                        pending = session.desktop.pending if session.desktop else None
                        effect = session.pending_effect
                        # A busy worker rejects untagged refreshes without installing
                        # them. They still supersede proof for the interrupted view.
                        if (cmd_id is None and effect and effect.kind == CommandKind.MAIL
                                and env.session == session.session_id):
                            session.pending_effect = replace(effect, mail_superseded=True)
                        if (voice and effect and cmd_id == effect.command_id and cmd_id != last_observed_command
                                and effect.matches_snapshot(env.data)):
                            session.pending_effect = replace(effect, snapshot_matched=True)
                            if not pending or pending[1].done():
                                last_observed_command = cmd_id
                                continue
                        if (not session.stopped and effect and effect.accepts_late_mail(session) and not effect.interrupted
                                and env.session == session.session_id
                                and cmd_id == effect.command_id and cmd_id != last_observed_command
                                and (not pending or pending[1].done())
                                and effect.matches_mail_snapshot(env.data, session=session)):
                            session.pending_effect = replace(effect, snapshot_matched=True)
                            last_observed_command = cmd_id
                            continue
                        if (not in_flight or not pending or pending[1].done() or env.session != session.session_id
                                or cmd_id != pending[0] or cmd_id == last_observed_command):
                            await emit("error", {"code": "unexpected_observation",
                                                 "message": "No matching desktop action"})
                            continue
                        if (effect and effect.kind == CommandKind.MAIL and cmd_id == effect.command_id
                                and effect.matches_mail_snapshot(env.data, session=session)):
                            mail_snapshot = effect
                        if effect and session.general_act and effect.kind == CommandKind.NEW_DOCUMENT:
                            session.pending_effect = effect.with_creation_scan(session.session_id, env.data)
                        last_observed_command = cmd_id
                    session.lesson_document = None
                    session.lesson_status_verified = False
                    if current_lesson and (speech or cmd_id):
                        document = env.data.get("lesson_document_id")
                        controls = env.data.get("elements")
                        if (isinstance(document, str) and 0 < len(document.strip()) <= 128
                                and obs_gen and obs_gen > current_lesson.generation
                                and self._valid_voice_controls(controls)
                                and all({"frame", "enabled", "secure"} <= el.keys() for el in controls)):
                            current_lesson.generation = obs_gen
                            session.lesson_document = document
                            session.lesson_status_verified = env.data.get("lesson_status_verified") is True
                        else:
                            if speech:
                                voice_ready.set_result(False)
                            continue
                    if busy and session.mode == ExecutionMode.BACKGROUND and observed != session.active_app:
                        # An app switch cannot be an intended result in Background.
                        # Clear the old snapshot before accepting any more speech.
                        session.active_app = None
                        session.update_elements([])
                        await interrupt()
                        continue
                    if voice and not speech and cmd_id is None:
                        voice.supersede()
                    if not route_required and "mic_authorized" in env.data:
                        session.mic_authorized = env.data.get("mic_authorized") is True
                        if not session.mic_authorized and hints and hints.config.allow_audio_input:
                            await stop_hints("microphone_revoked")
                    if "screen_authorized" in env.data:
                        session.screen_authorized = env.data.get("screen_authorized") is True
                    session.window_shared = env.data.get("window_shared") is True
                    # Each observation carries the choices it was read under. Missing means off.
                    session.sharing = SharingChoices.from_wire(env.data.get("sharing"))
                    bounds_raw = env.data.get("window_bounds")
                    bounds_tuple = (
                        tuple(float(v) for v in bounds_raw)
                        if isinstance(bounds_raw, list) and len(bounds_raw) == 4
                        and all(type(v) in (int, float) for v in bounds_raw)
                        else None
                    )
                    win_id = env.data.get("window_id")
                    disp_id = env.data.get("display_id")
                    disp_scale = env.data.get("display_scale")
                    session.active_app = observed if bind_observation else observed or session.target_app
                    scope_id = env.data.get("scope_id")
                    session.scope_id = scope_id if isinstance(scope_id, str) and len(scope_id) == 36 else None
                    scan = env.data.get("scan_status")
                    session.scan_status = scan if scan in ("complete", "truncated", "unavailable", "ambiguous") else None
                    layer = env.data.get("transient_layer")
                    session.transient_layer = layer if isinstance(layer, str) and layer.startswith("AX") else None
                    explicit_generation = obs_gen
                    session.update_elements(
                        [
                            AXElement(
                                ref=int(e["ref"]), role=str(e.get("role", "")), label=str(e.get("label", "")),
                                frame=tuple(e.get("frame", [0, 0, 0, 0])), enabled=bool(e.get("enabled", True)),
                                focused=bool(e.get("focused")), secure=bool(e.get("secure")),
                                value_preview=None if e.get("secure") else e.get("value"),
                                ambiguous=e.get("ambiguous") is True,
                                same_label=SameLabel.from_wire(e.get("same_label")) if session.general_act else None,
                                detail=e["detail"][:400] if isinstance(e.get("detail"), str) else None,
                                selected=e.get("selected") is True,
                            ) for e in env.data.get("elements", [])
                        ],
                        guidance_revision=env.data.get("guidance_revision"),
                        media_requirement=raw_media_req,
                        omission_reason=omission_str,
                        capture_generation=obs_gen,
                        window_id=win_id if type(win_id) is int else None,
                        display_id=disp_id if type(disp_id) is int else None,
                        display_scale=float(disp_scale) if type(disp_scale) in (int, float) else None,
                        window_bounds=bounds_tuple,  # type: ignore[arg-type]
                        clear_hold=not held_flag,
                        clear_revoked=not revoked_flag,
                    )
                    if mail_snapshot is not None and session.pending_effect is mail_snapshot:
                        session.pending_effect = replace(
                            mail_snapshot, snapshot_matched=True,
                            installed_mail_snapshot=(session.observation_id, session.capture_generation),
                        )
                    if (self.owner_token and env.session == session.session_id and bind_observation
                            and not speech and cmd_id is None and not held_flag and not revoked_flag):
                        session.app_hints = AppHints.receive(session, env.data.get("app_hints"))
                    if held_flag:
                        session.hold_capture(omission_str or "capture_held", new_generation=obs_gen)
                    if revoked_flag:
                        session.revoke_capture_scope(omission_str or "scope_revoked")
                    # First, because a code in the rows must not cost the window its other text.
                    screen_reading.receive(session, env.data.get("screen_text"))
                    session.receive_window_text(env.data)
                    session.receive_selections(env.data)
                    if refreshing:
                        step.observed()
                    elif step and not speech:
                        step.original_observed(cmd_id)
                    screen_binding = None
                    if (isinstance(observed, str) and observed.strip() and observed == session.active_app
                            and session.scope_id and type(win_id) is int and win_id > 0
                            and type(disp_id) is int and disp_id > 0 and session.scan_status == "complete"
                            and not held_flag and not revoked_flag and session.screen_authorized):
                        screen_binding = (observed, session.scope_id, win_id, disp_id)
                    if hints is not None:
                        if held_flag or revoked_flag or session.has_secure_control() or challenge_visible(session.elements):
                            await stop_hints("capture_blocked")
                        elif (hints.config.allow_screen_frames and screen_binding is not None
                              and not session.allowed_to_receive(vendor_of(hints.config.provider))[1]):
                            await stop_hints("sharing_off")
                        elif ((hints.config.allow_screen_frames and screen_binding is None)
                              or not hints.on_scope_change(observed, session.scope_id, win_id, disp_id)):
                            await stop_hints("scope_invalidated")
                    if speech:
                        # Only an intentional AX-only turn (ax_sufficient) may proceed without a frame.
                        if voice_frame is None:
                            voice_ready.set_result(not session.is_visual_turn_blocked())
                    else:
                        if not held_flag and not revoked_flag and not session.has_secure_control() and omission_str is None:
                            accept_screen = True
                            accept_screen_gen = session.capture_generation
                elif env.type == "memory.set":
                    session.memory_text = session.privacy.scrub_area(str(env.data.get("text", "")))[0][:2000]
                elif env.type in ("input.text.append", "task.resume"):
                    text = str(env.data.get("text", ""))
                    if env.type == "task.resume":
                        token = env.data.get("resume_id")
                        correction = env.data.get("correction", "")
                        if (text.casefold() != "resume" or not isinstance(correction, str)
                                or not isinstance(token, str) or not session.on_progress or session.stopped
                                or current_lesson or (worker and not worker.done())):
                            await emit("error", {"code": "invalid_resume", "message": "Cannot resume here"})
                        elif session.privacy.scrub_request(correction)[1]:
                            # Even an older grant awaiting confirmation must not be replayable.
                            if revocations_processed and not self._revoke_checkpoint(token):
                                await revocation_error()
                                return
                            await emit("task.updated", session.private_request_stop())
                        else:
                            try:
                                saved = (self._resume_checkpoint(token, env.data.get("confirmed") is True,
                                                                 correcting=bool(correction))
                                         if revocations_processed else None)
                            except (OSError, sqlite3.Error):
                                # The grant may still exist. Disconnect before task.updated
                                # clears the client's pending ID so it can revoke on reconnect.
                                await emit("error", {"code": "checkpoint_unavailable",
                                                     "message": "Could not read the paused task. Reconnect to revoke it."})
                                return
                            if env.data.get("spoken_takeover") is True:
                                # Empty AX sets have a stable fingerprint too. They cannot prove
                                # that the original editor or selected object is still present.
                                objects = [e for e in session.elements.values() if e.focused or e.selected]
                                if (env.data.get("confirmed") is not False or not saved
                                        or (correction and not correction_date(correction))
                                        or not saved[0].checkpoint_context or not objects
                                        or any(e.ambiguous or e.secure or not e.enabled for e in objects)
                                        or saved[0].checkpoint_context != target_context(session.elements)):
                                    saved = None
                            worker = asyncio.create_task(run(correction or text, resuming=True, saved=saved))
                    elif "native_paragraph" in env.data:
                        if (env.data["native_paragraph"] is not True or not self.owner_token or not task_events
                                or env.session != session.session_id or set(env.data) != {"text", "native_paragraph"}
                                or not session.general_act or session.mode != ExecutionMode.DRIVE or session.stopped
                                or current_lesson or voice or correction_paused or (worker and not worker.done())
                                or native_paragraph_command(text) is None):
                            await emit("error", {"code": "invalid_paragraph", "message": "Select the text again."})
                        else:
                            worker = asyncio.create_task(run(text, native_paragraph=True))
                    elif "pointing" in env.data:
                        if (env.session != session.session_id or not task_events or "pointing.v1" not in reply["capabilities"]
                                or set(env.data) != {"text", "pointing"} or current_lesson or session.stopped
                                or is_urgent_stop(text) or session.privacy.scrub_request(text)[1]
                                or (worker and not worker.done())):
                            await emit("error", {"code": "invalid_point", "message": "Point again in the shared window."})
                        else:
                            worker = asyncio.create_task(run(text, pointing=env.data["pointing"] or {}))
                    elif current_lesson and is_urgent_stop(text):
                        await shutdown("task.dismiss")
                    else:
                        has_notes = (app_notes_enabled and env.session == session.session_id
                                     and "app_notes" in env.data)
                        notes = (read_app_notes(env.data["app_notes"], session, on_bypass=notes_bypassed)
                                 if has_notes else None)
                        await start(text, reply_id=env.data.get("reply_id"), app_notes=notes,
                                    app_notes_rejected=has_notes and notes is None)
                elif env.type == "capability.plan.execute":
                    if (not self.owner_token or not session.desktop or env.session != session.session_id
                            or session.stopped or current_lesson or voice or correction_paused
                            or session.scoped_background):
                        await emit("error", {"code": "inactive", "message": "Requires an idle authenticated session"})
                    elif worker and not worker.done():
                        await emit("error", {"code": "busy", "message": "Task already running"})
                    elif (not isinstance(env.data, dict)
                            or not set(env.data) <= {"steps", "text", "reviewed_edit_lease"}
                            or not isinstance(env.data.get("steps"), list)
                            or ("text" in env.data and not isinstance(env.data["text"], str))
                            or ("reviewed_edit_lease" in env.data and type(env.data["reviewed_edit_lease"]) is not bool)):
                        await emit("error", {"code": "invalid_plan", "message": "Invalid capability plan request"})
                    else:
                        plan_text = env.data.get("text", "")
                        if plan_text and session.privacy.scrub_request(plan_text)[1]:
                            await emit("task.updated", session.private_request_stop())
                        else:
                            worker = asyncio.create_task(run_capability_plan(
                                env.data["steps"],
                                text=plan_text,
                                reviewed_edit_lease=env.data.get("reviewed_edit_lease", False),
                            ))
                elif env.type == "live.start":
                    if not self.owner_token or session.stopped or voice:
                        await emit("error", {"code": "inactive", "message": "Requires an idle authenticated session"})
                        continue
                    if preparation is not None:
                        await emit("error", {"code": "inactive", "message": "Reconnect before recording again."})
                    else:
                        session.mic_authorized = False
                        preparation = asyncio.create_task(begin_voice(env.data))
                        if not route_required and "voice_route" not in env.data:
                            # Also runs if Stop cancels the task before its first instruction.
                            preparation.add_done_callback(release_legacy_preparation)
                elif env.type == "realtime.say":
                    # A question about the running task. It is never a command and cannot start one.
                    identifier, text = env.data.get("id"), env.data.get("text")
                    if (session.live_bridge is None or env.session != session.session_id or session.stopped
                            or set(env.data) != {"id", "text"} or not isinstance(identifier, str)
                            or not 0 < len(identifier) <= 64 or not isinstance(text, str)
                            or not text.strip() or len(text) > MAX_QUESTION_CHARS):
                        await emit("error", {"code": "live_unavailable", "message": "Pip cannot answer that right now"})
                    else:
                        session.live_bridge.ask(identifier, text.strip())
                elif env.type == "realtime.hints.start":
                    if env.session != session.session_id:
                        await emit_hints_error("unauthorized", "Session mismatch for realtime hints.")
                    else:
                        await start_hints(env.data)
                elif env.type == "realtime.hints.pause":
                    if hints is not None and env.session == session.session_id:
                        await stop_hints("client_pause")
                elif env.type == "realtime.hints.stop":
                    if env.session == session.session_id:
                        await stop_hints("client_stop")
                elif env.type == "lesson.resume":
                    # New Drive socket. No old reference, permit, or review is accepted.
                    if (not teaching or env.data or current_lesson or session.stopped
                            or session.mode != ExecutionMode.DRIVE or not session.safety.drive_consent
                            or not session.review_enabled or (worker and not worker.done())):
                        await emit("error", {"code": "unexpected_lesson", "message": "Cannot resume here"})
                    else:
                        worker = asyncio.create_task(run_lesson("teach", "resume"))
                elif env.type in ("lesson.check", "lesson.handoff"):
                    if (not current_lesson or env.data != {"lesson_id": current_lesson.id}
                            or session.stopped or (worker and not worker.done())):
                        await emit("error", {"code": "unexpected_lesson", "message": "No matching idle lesson"})
                    elif env.type == "lesson.handoff":
                        worker = asyncio.create_task(run_lesson("handoff", "typed"))
                    else:
                        worker = asyncio.create_task(run_lesson("check", "check"))
                elif env.type == "undo.request" and current_lesson:
                    await emit("error", {"code": "lesson_active", "message": "Stop the lesson before Undo"})
                elif env.type == "undo.request":
                    if worker and not worker.done():
                        await emit("undo.result", {"ok": False, "status": "busy"})
                    else:
                        worker = asyncio.create_task(run(None))
        except websockets.exceptions.ConnectionClosed:
            pass
        finally:
            if session:
                try:
                    await shutdown("disconnect")
                finally:
                    self.sessions.pop(session.session_id, None)
                    for withdrawal in session.history_withdrawals:
                        withdrawal.cancel()
                    if session.history_withdrawals:
                        await asyncio.gather(*session.history_withdrawals, return_exceptions=True)
