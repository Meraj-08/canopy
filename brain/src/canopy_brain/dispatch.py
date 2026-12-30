"""One outstanding desktop action per authenticated connection, with registered capability dispatch."""
from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass, field
from enum import StrEnum
import inspect as pyinspect
import re
from types import MappingProxyType
from typing import Any

from websockets.exceptions import ConnectionClosed

from .capability_registry import (
    CompositionContext,
    Descriptor,
    ExecutionMode as RegistryExecutionMode,
    Fact,
    InvalidPlan,
    Risk,
    _identifier,
    _normalize_window_position,
    describe,
    validate_parameters,
    validate_plan,
)
from .commands import Command, CommandKind, GENERAL_STEPS, REVIEWED_GESTURES, drags_file, everyday_app
from .desktop_manipulation import is_protected_app
from .goal_check import APP_NAMES, has_independent_readback_evidence
from . import mail_workflow as mail
from .protocol import Envelope, ExecutionMode as ProtocolExecutionMode
from .safety import PrivacyShield


# The Command modifier spellings accepted by MacKeyMapper.parseChord.
SAVE_KEYS = ("cmd+s", "command+s", "meta+s", "super+s")

_APP_NAME_TO_BUNDLE: Mapping[str, str] = MappingProxyType({
    name.lower(): bundle for bundle, name in APP_NAMES.items()
})
_BUNDLE_TO_APP_NAME: Mapping[str, str] = MappingProxyType({
    bundle.lower(): name for bundle, name in APP_NAMES.items()
})
_STEP_KEYS = frozenset({"cmd_id", "capability", "parameters", "depends_on"})
_WIRE_ALLOWED_KEYS = frozenset({
    "cmd_id", "kind", "args", "line", "element", "action_proof", "draw_id", "options",
})
_PROTOCOL_TO_REGISTRY_MODE: Mapping[ProtocolExecutionMode, RegistryExecutionMode] = MappingProxyType({
    ProtocolExecutionMode.DRY_RUN: RegistryExecutionMode.DRY_RUN,
    ProtocolExecutionMode.GUIDE: RegistryExecutionMode.GUIDE,
    ProtocolExecutionMode.BACKGROUND: RegistryExecutionMode.BACKGROUND,
    ProtocolExecutionMode.DRIVE: RegistryExecutionMode.DRIVE,
})


class CapabilityRejection(InvalidPlan):
    """Structured pre-dispatch rejection with honest status classification."""

    def __init__(self, reason: str, *, status: str = "rejected") -> None:
        super().__init__(reason)
        self.status = status


def _coerce_mode(mode: object) -> RegistryExecutionMode:
    if isinstance(mode, RegistryExecutionMode):
        return mode
    if isinstance(mode, ProtocolExecutionMode):
        return _PROTOCOL_TO_REGISTRY_MODE[mode]
    raise CapabilityRejection("invalid execution mode", status="blocked")


def _is_protected_value(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip()) and is_protected_app(value)


def _resolve_allowlisted_app(value: object) -> tuple[str, str] | None:
    """Resolve an allowlisted launcher name or bundle ID to (launcher_name, bundle_id)."""
    if not isinstance(value, str) or not value.strip() or not value.isprintable():
        return None
    if is_protected_app(value):
        return None
    key = value.lower()
    if key in _APP_NAME_TO_BUNDLE:
        bundle = _APP_NAME_TO_BUNDLE[key]
        if is_protected_app(bundle):
            return None
        return APP_NAMES[bundle], bundle
    if key in _BUNDLE_TO_APP_NAME:
        name = _BUNDLE_TO_APP_NAME[key]
        bundle = _APP_NAME_TO_BUNDLE[name.lower()]
        if is_protected_app(bundle) or is_protected_app(name):
            return None
        return name, bundle
    return None


@dataclass(frozen=True, slots=True)
class CapabilityExecutionContext:
    """Live owner snapshot for registered capability validation and dispatch.

    Mirrors capability_registry.CompositionContext with live native-authority,
    observation-freshness, and unresolved-effect fences. Never grants
    permission or bypasses Swift native policy.
    """

    mode: RegistryExecutionMode | ProtocolExecutionMode = RegistryExecutionMode.DRIVE
    drive_consent: bool = False
    general_actions: bool = False
    reviewed_edit_lease: bool = False
    text_sharing: bool = False
    active_app: str | None = None
    observed_facts: frozenset[Fact] = frozenset()
    observation_id: int = 0
    scope_id: str | None = None
    window_id: int | None = None
    capture_generation: int = 0
    stopped: bool = False
    observation_invalidated: bool = False
    capture_held: bool = False
    scope_revoked: bool = False
    has_secure_control: bool = False
    has_unresolved_effect: bool = False
    known_elements: frozenset[int] | None = None
    undoable_origins: Mapping[str, str] = field(default_factory=dict)

    def __post_init__(self) -> None:
        object.__setattr__(self, "mode", _coerce_mode(self.mode))
        for flag_name in (
            "drive_consent", "general_actions", "reviewed_edit_lease", "text_sharing",
            "stopped", "observation_invalidated", "capture_held", "scope_revoked",
            "has_secure_control", "has_unresolved_effect",
        ):
            if type(getattr(self, flag_name)) is not bool:
                raise CapabilityRejection(f"{flag_name} must be bool", status="blocked")
        if type(self.observation_id) is not int or self.observation_id < 0:
            raise CapabilityRejection("invalid observation_id", status="stale")
        if type(self.capture_generation) is not int or self.capture_generation < 0:
            raise CapabilityRejection("invalid capture_generation", status="stale")
        if self.scope_id is not None and not isinstance(self.scope_id, str):
            raise CapabilityRejection("invalid scope_id", status="stale")
        if self.window_id is not None and type(self.window_id) is not int:
            raise CapabilityRejection("invalid window_id", status="stale")
        if not isinstance(self.observed_facts, (set, frozenset, tuple)):
            raise CapabilityRejection("observed_facts must be a set of Facts", status="rejected")
        facts = frozenset(self.observed_facts)
        if any(not isinstance(fact, Fact) for fact in facts):
            raise CapabilityRejection("invalid observed fact", status="rejected")
        if Fact.TEXT_SHARING in facts and not self.text_sharing:
            raise CapabilityRejection("text_sharing fact requires text_sharing permission", status="blocked")
        object.__setattr__(self, "observed_facts", facts)
        if self.active_app is not None:
            if not isinstance(self.active_app, str) or not self.active_app.strip():
                raise CapabilityRejection("invalid active_app", status="rejected")
        if self.known_elements is not None:
            if not isinstance(self.known_elements, (set, frozenset, tuple)):
                raise CapabilityRejection("known_elements must be a set of element refs", status="rejected")
            refs = frozenset(self.known_elements)
            if any(type(ref) is not int or not 0 < ref <= 2**31 - 1 for ref in refs):
                raise CapabilityRejection("invalid element ref in known_elements", status="rejected")
            object.__setattr__(self, "known_elements", refs)
        if not isinstance(self.undoable_origins, Mapping):
            raise CapabilityRejection("undoable_origins must be a mapping", status="rejected")
        normalized_origins: dict[str, str] = {}
        for origin_id, app_ref in self.undoable_origins.items():
            if not _identifier(origin_id):
                raise CapabilityRejection("invalid undo origin id", status="rejected")
            resolved = _resolve_allowlisted_app(app_ref)
            if resolved is None:
                raise CapabilityRejection("invalid undo origin app", status="rejected")
            normalized_origins[origin_id] = resolved[0].lower()
        object.__setattr__(self, "undoable_origins", MappingProxyType(normalized_origins))

    @property
    def resolved_app(self) -> tuple[str, str] | None:
        return _resolve_allowlisted_app(self.active_app)

    @property
    def canonical_app(self) -> str | None:
        resolved = self.resolved_app
        return resolved[0].lower() if resolved is not None else None

    @property
    def active_bundle(self) -> str | None:
        resolved = self.resolved_app
        return resolved[1] if resolved is not None else None

    @property
    def active_app_protected(self) -> bool:
        return _is_protected_value(self.active_app)

    @property
    def effective_facts(self) -> frozenset[Fact]:
        facts = set(self.observed_facts)
        if self.canonical_app is not None:
            facts.add(Fact.ACTIVE)
        if self.text_sharing:
            facts.add(Fact.TEXT_SHARING)
        return frozenset(facts)

    def to_composition_context(self) -> CompositionContext:
        if self.active_app_protected:
            raise CapabilityRejection("protected active app", status="blocked")
        initial_facts = set(self.observed_facts)
        if self.text_sharing:
            initial_facts.add(Fact.TEXT_SHARING)
        canonical = self.canonical_app
        if canonical is None and (initial_facts & {Fact.ACTIVE, Fact.WINDOW, Fact.FOCUSED}):
            raise CapabilityRejection(
                "app-scoped observed facts require an allowlisted active app",
                status="stale",
            )
        return CompositionContext(
            mode=self.mode,
            general_actions=self.general_actions,
            reviewed_edit_lease=self.reviewed_edit_lease,
            initial_facts=frozenset(initial_facts),
            initial_app=canonical,
        )


def normalize_capability_step(step: object) -> dict[str, Any]:
    """Normalize a 4-key registry step dict or RegistryStep without allowing extra fields."""
    if not isinstance(step, Mapping) and callable(getattr(step, "as_step", None)):
        step = step.as_step()
    if not isinstance(step, Mapping) or set(step.keys()) != _STEP_KEYS:
        raise CapabilityRejection("invalid step fields", status="rejected")
    cmd_id = step["cmd_id"]
    capability = step["capability"]
    params = step["parameters"]
    deps = step["depends_on"]
    if not _identifier(cmd_id):
        raise CapabilityRejection("invalid cmd_id", status="rejected")
    if not isinstance(capability, str):
        raise CapabilityRejection("unsupported capability", status="rejected")
    if not isinstance(params, Mapping):
        raise CapabilityRejection("invalid step parameters", status="rejected")
    if not isinstance(deps, list):
        raise CapabilityRejection("dependencies must be a list", status="rejected")
    return {
        "cmd_id": cmd_id,
        "capability": capability,
        "parameters": dict(params),
        "depends_on": list(deps),
    }


def _quote_arg(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
    return f'"{escaped}"'


def _format_command_line(kind: CommandKind, args: Mapping[str, Any], element_ref: int | None) -> str:
    if kind == CommandKind.OPEN:
        return f"open {_quote_arg(str(args['target']))}"
    if kind == CommandKind.INSPECT:
        return f"inspect {_quote_arg(str(args['app']))}"
    if kind == CommandKind.FOCUS:
        return f"focus #{element_ref}"
    if kind == CommandKind.TYPE:
        return f"type {_quote_arg(str(args['text']))}"
    if kind == CommandKind.AX_SET:
        return f"ax_set #{element_ref} {_quote_arg(str(args['value']))}"
    if kind == CommandKind.MOVE_WINDOW:
        return f"move_window {_quote_arg(str(args['app']))} {_quote_arg(str(args['position']))}"
    if kind in (CommandKind.MAXIMIZE, CommandKind.MINIMIZE):
        return f"{kind.value} {_quote_arg(str(args['target']))}"
    if kind == CommandKind.SCROLL:
        return f"scroll {args['x']} {args['y']} {args['dx']} {args['dy']}"
    if kind == CommandKind.NEW_DOCUMENT:
        return "new_document"
    if kind == CommandKind.VERIFY:
        return f"verify {_quote_arg(str(args['expect']))}"
    if kind == CommandKind.EVERYDAY:
        parts = ["everyday", str(args["operation"])]
        for key in ("item", "new_name", "destination", "payload"):
            if key in args:
                parts.append(_quote_arg(str(args[key])))
        return " ".join(parts)
    if kind == CommandKind.CROSS_DRAG:
        parts = [
            "cross_drag", str(args["x"]), str(args["y"]), str(args["dx"]), str(args["dy"]),
            _quote_arg(str(args["app"])), _quote_arg(str(args["dest_app"])),
            f"expect={_quote_arg(str(args['expect']))}",
        ]
        if "modifiers" in args:
            parts.append(f"mod={args['modifiers']}")
        if "display" in args:
            parts.append(f"display={_quote_arg(str(args['display']))}")
        if "dest_display" in args:
            parts.append(f"dest_display={_quote_arg(str(args['dest_display']))}")
        return " ".join(parts)
    if kind == CommandKind.DISPLAY_FOCUS:
        return f"display_focus {_quote_arg(str(args['display']))} {_quote_arg(str(args['app']))}"
    raise CapabilityRejection(f"unsupported capability: {kind.value}", status="rejected")


def step_to_command(step: Mapping[str, Any] | Any) -> Command:
    """Convert a strictly validated registered capability step into a Command."""
    normalized = normalize_capability_step(step)
    descriptor = validate_parameters(normalized["capability"], normalized["parameters"])
    params = dict(normalized["parameters"])
    element_ref = params.pop("element_ref", None)
    line = _format_command_line(descriptor.capability, params, element_ref)
    return Command(descriptor.capability, line, params, element_ref=element_ref)


def _check_context_fences(
    context: CapabilityExecutionContext,
    *,
    unresolved_command: str | None = None,
) -> None:
    if context.stopped:
        raise CapabilityRejection("session stopped", status="stopped")
    if unresolved_command is not None or context.has_unresolved_effect:
        raise CapabilityRejection(
            "unresolved prior effect blocks dispatch; reconcile before continuing",
            status="handoff",
        )
    if context.observation_invalidated:
        raise CapabilityRejection("observation invalidated before dispatch", status="stale")
    if context.capture_held:
        raise CapabilityRejection("capture is held; waiting for fresh observation", status="stale")
    if context.scope_revoked:
        raise CapabilityRejection("capture scope revoked", status="stale")
    if context.has_secure_control:
        raise CapabilityRejection("secure control detected; dispatch blocked", status="blocked")
    if context.active_app_protected:
        raise CapabilityRejection("protected active app blocks dispatch", status="blocked")


def _extract_command_contract(
    command: Mapping[str, Any],
    *,
    allow_server_tags: bool,
    general_actions: bool,
) -> tuple[str, str, dict[str, Any]]:
    if not isinstance(command, Mapping):
        raise CapabilityRejection("command must be a mapping", status="rejected")
    if "capability" in command and "kind" not in command:
        normalized = normalize_capability_step(command)
        return normalized["cmd_id"], normalized["capability"], normalized["parameters"]
    if not set(command.keys()) <= _WIRE_ALLOWED_KEYS:
        raise CapabilityRejection("unexpected command fields", status="rejected")
    cmd_id = command.get("cmd_id")
    if not _identifier(cmd_id):
        raise CapabilityRejection("invalid cmd_id", status="rejected")
    capability = command.get("kind")
    if not isinstance(capability, str) or not capability:
        raise CapabilityRejection("unsupported capability", status="rejected")
    raw_args = command.get("args")
    if not isinstance(raw_args, Mapping):
        raise CapabilityRejection("command args must be a mapping", status="rejected")
    if "element_ref" in raw_args:
        raise CapabilityRejection("element_ref must be carried on top-level element", status="rejected")
    if command.get("draw_id") is not None or command.get("options"):
        raise CapabilityRejection("registered capabilities do not accept draw_id or options", status="rejected")
    params = dict(raw_args)
    if "element" in command and command["element"] is not None:
        params["element_ref"] = command["element"]
    if allow_server_tags:
        if "review" in params:
            if params["review"] != "required" or not general_actions:
                raise CapabilityRejection("invalid review escalation tag", status="blocked")
            params.pop("review")
        if capability in (CommandKind.TYPE.value, CommandKind.AX_SET.value) and params.get("expect") == "new_document":
            params.pop("expect")
    return cmd_id, capability, params


def validate_registered_command(
    command: Mapping[str, Any],
    *,
    context: CapabilityExecutionContext,
    permit: Mapping[str, Any] | None = None,
    session_id: str | None = None,
    require_registered: bool = True,
    allow_server_tags: bool = False,
    unresolved_command: str | None = None,
    verified_facts: frozenset[Fact] | None = None,
    recorded_undo_origins: Mapping[str, str] | None = None,
) -> Descriptor | None:
    """Validate a wire command or registry step against capability_registry and live owner state.

    Preserves native authority, permissions, typed preconditions, app/element
    freshness, permit binding, and unresolved-effect fences without broadening
    any fallback.
    """
    if not isinstance(context, CapabilityExecutionContext):
        raise CapabilityRejection("invalid capability execution context", status="blocked")
    _check_context_fences(context, unresolved_command=unresolved_command)

    cmd_id, capability, params = _extract_command_contract(
        command,
        allow_server_tags=allow_server_tags,
        general_actions=context.general_actions,
    )
    try:
        descriptor = describe(capability)
    except InvalidPlan as exc:
        if require_registered:
            raise CapabilityRejection(f"unsupported capability: {capability}", status="rejected") from exc
        return None

    try:
        descriptor = validate_parameters(capability, params)
    except InvalidPlan as exc:
        raise CapabilityRejection(str(exc), status="rejected") from exc

    # Permissions & execution mode checks (mirrors capability_registry & Swift DesktopActionExecutor).
    if context.mode not in descriptor.allowed_modes:
        raise CapabilityRejection(
            f"{capability} not allowed in {context.mode.value} mode",
            status="blocked",
        )
    if context.mode == RegistryExecutionMode.DRIVE and not context.drive_consent:
        raise CapabilityRejection("drive consent required", status="blocked")
    if context.general_actions and context.mode != RegistryExecutionMode.DRIVE:
        raise CapabilityRejection("general actions require drive mode", status="blocked")
    if descriptor.requires_general_actions and not context.general_actions:
        if not (descriptor.allows_reviewed_edit_lease and context.reviewed_edit_lease):
            raise CapabilityRejection(f"{capability} requires general_actions", status="blocked")
    if descriptor.requires_text_sharing and not context.text_sharing:
        raise CapabilityRejection(f"{capability} requires text_sharing", status="blocked")

    # Typed preconditions: require live observed facts AND (when running a multi-step plan)
    # verified producer facts, never offline predictions alone.
    live_facts = context.effective_facts
    active_facts = live_facts if verified_facts is None else (live_facts & verified_facts)
    for fact in descriptor.requires:
        if fact not in active_facts:
            status = "blocked" if fact == Fact.TEXT_SHARING else "stale"
            raise CapabilityRejection(f"missing precondition {fact.value}", status=status)

    # App scope & active-app compatibility checks.
    kind = descriptor.capability
    active_app = context.canonical_app
    if descriptor.allowed_apps is not None and active_app not in descriptor.allowed_apps:
        raise CapabilityRejection(f"{capability} not allowed in active app", status="stale")
    if kind in (CommandKind.INSPECT, CommandKind.MAXIMIZE, CommandKind.MINIMIZE, CommandKind.MOVE_WINDOW):
        target_name = params.get("app", params.get("target"))
        if target_name.lower() != active_app:
            raise CapabilityRejection("target differs from active app", status="stale")
        if kind == CommandKind.MOVE_WINDOW and _normalize_window_position(params["position"]) == "undo":
            origins = recorded_undo_origins if recorded_undo_origins is not None else context.undoable_origins
            origin = params["value"]
            if origins.get(origin) != active_app:
                raise CapabilityRejection(
                    "move_window undo requires recorded placement in same app",
                    status="stale",
                )
    elif kind == CommandKind.NEW_DOCUMENT and active_app != "textedit":
        raise CapabilityRejection("new_document requires TextEdit", status="stale")
    elif kind == CommandKind.EVERYDAY:
        required_bundle = everyday_app(params)
        if required_bundle is None or context.active_bundle != required_bundle:
            raise CapabilityRejection(f"everyday {params['operation']} target app mismatch", status="stale")
    elif kind == CommandKind.CROSS_DRAG:
        if params["app"].lower() != active_app:
            raise CapabilityRejection("cross_drag source differs from active app", status="stale")

    # Freshness of referenced AX element against current observation.
    if "element_ref" in params and context.known_elements is not None:
        if params["element_ref"] not in context.known_elements:
            raise CapabilityRejection("stale or unknown element_ref", status="stale")

    # Native permit binding consistency (never mints or replaces Swift permit verification).
    if permit is not None:
        if not isinstance(permit, Mapping):
            raise CapabilityRejection("invalid dispatch permit", status="blocked")
        if session_id is not None and "session_id" in permit and permit["session_id"] != session_id:
            raise CapabilityRejection("permit session_id mismatch", status="blocked")
        if "cmd_id" in permit and permit["cmd_id"] != cmd_id:
            raise CapabilityRejection("permit cmd_id mismatch", status="blocked")
        permit_app = permit.get("target_app")
        if not isinstance(permit_app, str) or not permit_app.strip() or is_protected_app(permit_app):
            raise CapabilityRejection("invalid or protected permit target_app", status="blocked")
        if kind not in (CommandKind.OPEN, CommandKind.DISPLAY_FOCUS):
            if context.active_bundle is not None and permit_app != context.active_bundle:
                raise CapabilityRejection("permit target_app differs from active app", status="stale")
            if kind == CommandKind.NEW_DOCUMENT and permit_app != "com.apple.TextEdit":
                raise CapabilityRejection("permit target_app must be TextEdit", status="stale")
            if kind == CommandKind.EVERYDAY and permit_app != everyday_app(params):
                raise CapabilityRejection("permit target_app differs from everyday app", status="stale")
            if kind == CommandKind.CROSS_DRAG:
                src_resolved = _resolve_allowlisted_app(params["app"])
                if src_resolved is None or permit_app != src_resolved[1]:
                    raise CapabilityRejection("permit target_app differs from cross_drag source", status="stale")

    return descriptor


def valid_stamp(value: object) -> bool:
    return isinstance(value, str) and re.fullmatch("(?:untitled:)?[0-9a-f]{64}", value) is not None


def _gesture_evidence(command: dict[str, Any], app: str) -> str:
    """Exact native readback messages. A click acknowledgement or pixel diff is insufficient."""
    args = command["args"]
    if command["kind"] == "reviewed_click":
        if app == "com.apple.calculator":
            return "Calculator display matched the reviewed number"
        return "Visible button changed to " + args["expect"]
    if args["target"] == "selection":
        return "Selected the reviewed text without changing the document"
    if app == "com.apple.finder" and drags_file(args):
        return "Moved the reviewed item into the reviewed folder"
    return f"Reviewed slider reached {args['expect']}%"


def _reports_partial_input(command: dict[str, Any]) -> bool:
    """Strokes and drags the Mac can stop partway. Unlike a placement, nothing can undo them."""
    kind = command["kind"]
    return kind in ("canvas", "cross_drag") or (
        kind == "visual_act" and command.get("args", {}).get("operation") == "drag")


class DispatchCertainty(StrEnum):
    NOT_SENT = "not_sent"
    POSSIBLY_SENT = "possibly_sent"
    OBSERVED_EFFECT = "observed_effect"
    # Accepted by the app. Whether it did what was wanted is not proven.
    DISPATCHED = "dispatched"


def contradictory_desktop_result(data: Mapping[str, Any]) -> bool:
    """Check native delivery claims before privacy or observation fallback can erase them."""
    certainty = data.get("dispatch_certainty")
    if data.get("decision") == "draft_declined":
        # Check before privacy and observation fallbacks can erase contradictory flags.
        return not (data.keys() == {"cmd_id", "ok", "verified", "message", "evidence", "retryable",
                                    "partial_change", "dispatch_certainty", "decision"}
                    and certainty == DispatchCertainty.NOT_SENT and data["ok"] is False
                    and data["verified"] is False and data["retryable"] is False
                    and data["partial_change"] is False and data["evidence"] == ""
                    and isinstance(data["message"], str))
    # Legacy clients omit certainty. An explicit null is never legacy proof.
    if "dispatch_certainty" in data and certainty is None:
        return True
    if data.get("partial_change", False) is not False:
        return "dispatch_certainty" in data and certainty != DispatchCertainty.POSSIBLY_SENT
    if data.get("ok") is True:
        return (data.get("retryable", False) is not False
                or (certainty == DispatchCertainty.NOT_SENT
                    and data.get("change_observed", False) is not False))
    if certainty == DispatchCertainty.NOT_SENT:
        return (data.get("ok") is not False or data.get("verified") is not False
                or data.get("change_observed", False) is not False or data.get("evidence", "") != ""
                or any(key in data for key in ("edit_stamp", "appended_to", "app_response_ms")))
    return False


PREVIEW = "com.apple.Preview"
THUMBNAILS_CHECKED = "AX Preview Thumbnails checked"
THUMBNAILS_ALREADY_CHECKED = "AX Preview Thumbnails already checked"


def preview_thumbnails(app: str, kind: str, args: dict) -> bool:
    return (app == PREVIEW and kind == "menu" and args.get("target") == "View"
            and args.get("value") == "Thumbnails")


@dataclass(frozen=True, slots=True)
class CapabilityStepOutcome:
    """Structured per-step outcome for registered capability execution."""

    cmd_id: str
    capability: str
    ok: bool
    status: str
    dispatch_certainty: DispatchCertainty
    dispatched: bool
    verified: bool
    retryable: bool = False
    evidence: str = ""
    reason: str = ""
    partial_change: bool = False
    unresolved_effect: bool = False
    wire_cmd_id: str | None = None
    produced_facts: frozenset[Fact] = frozenset()


@dataclass(frozen=True, slots=True)
class CapabilityPlanOutcome:
    """Structured multi-step outcome for registered capability plans (W13.5 / W13.6 contract)."""

    ok: bool
    status: str
    steps: tuple[CapabilityStepOutcome, ...]
    dispatched_count: int
    verified_count: int
    reason: str = ""
    failed_step_id: str | None = None
    unresolved_effect: str | None = None
    verified_facts: frozenset[Fact] = frozenset()
    dispatch_certainty: DispatchCertainty = DispatchCertainty.NOT_SENT


def _target_identity(ctx: CapabilityExecutionContext) -> tuple[str | None, str | None, int | None]:
    """Bind app-scoped verified facts to the exact (app, scope_id, window_id) snapshot."""
    return (ctx.canonical_app, ctx.scope_id, ctx.window_id)


def _permit_observation_key(
    ctx: CapabilityExecutionContext,
) -> tuple[int, str | None, str | None, str | None, int | None, int, frozenset[int] | None]:
    """Exact observation identity underlying an issued permit."""
    return (
        ctx.observation_id,
        ctx.canonical_app,
        ctx.active_app,
        ctx.scope_id,
        ctx.window_id,
        ctx.capture_generation,
        ctx.known_elements,
    )


def _coerce_certainty(value: object) -> DispatchCertainty:
    if isinstance(value, DispatchCertainty):
        return value
    if isinstance(value, str):
        try:
            return DispatchCertainty(value)
        except ValueError:
            pass
    return DispatchCertainty.POSSIBLY_SENT


_OBSERVED_FACT_PRODUCERS = frozenset({
    CommandKind.OPEN,
    CommandKind.DISPLAY_FOCUS,
    CommandKind.INSPECT,
    CommandKind.FOCUS,
    CommandKind.NEW_DOCUMENT,
})


def _requires_post_context(descriptor: Descriptor, *, require_observation_advance: bool) -> bool:
    return (
        descriptor.capability in _OBSERVED_FACT_PRODUCERS
        or (require_observation_advance and descriptor.risk != Risk.READ)
    )


def _verify_capability_outcome(
    descriptor: Descriptor,
    params: Mapping[str, Any],
    result: Mapping[str, Any],
    *,
    before_ctx: CapabilityExecutionContext,
    after_ctx: CapabilityExecutionContext | None,
    require_observation_advance: bool,
) -> tuple[bool, str, DispatchCertainty, bool, str]:
    """Verify native readback, certainty, and fresh observation for a registered capability.

    Returns (verified, status, certainty, unresolved_effect, reason).
    """
    status = str(result.get("status") or ("verified" if result.get("ok") else "failed"))
    certainty = _coerce_certainty(result.get("dispatch_certainty"))
    delivery_unknown = bool(result.get("_delivery_unknown"))
    partial = result.get("partial_change") is True
    placement = descriptor.capability in (CommandKind.MOVE_WINDOW, CommandKind.MAXIMIZE)
    is_undo = (
        descriptor.capability == CommandKind.MOVE_WINDOW
        and _normalize_window_position(str(params.get("position", ""))) == "undo"
    )
    reason = str(result.get("reason") or "")

    if delivery_unknown or status in ("timeout", "unverified") or (partial and not placement):
        return False, status, DispatchCertainty.POSSIBLY_SENT, True, reason or "Unresolved desktop effect"

    if result.get("ok") is not True:
        if partial and placement:
            return False, status, DispatchCertainty.POSSIBLY_SENT, False, reason or "Window placement incomplete"
        if certainty == DispatchCertainty.NOT_SENT:
            return False, status, DispatchCertainty.NOT_SENT, False, reason or "Desktop rejected the action"
        return False, status, DispatchCertainty.POSSIBLY_SENT, True, reason or "Uncertain desktop failure"

    if status == "dispatched" or certainty == DispatchCertainty.DISPATCHED:
        return (
            False,
            "dispatched",
            DispatchCertainty.DISPATCHED,
            False,
            str(result.get("evidence") or "Accepted without independent verification"),
        )

    if status != "verified":
        return (
            False,
            status,
            certainty,
            certainty != DispatchCertainty.NOT_SENT,
            reason or "Step did not reach verified status",
        )

    evidence = result.get("evidence")
    evidence_source = result.get("evidence_source")
    if not has_independent_readback_evidence(
        evidence if isinstance(evidence, str) else None,
        evidence_source if isinstance(evidence_source, str) else None,
    ):
        return (
            False,
            "unverified",
            DispatchCertainty.POSSIBLY_SENT,
            True,
            "Missing independent readback evidence",
        )

    satisfied_placement = (
        placement
        and not is_undo
        and evidence == "AX placement already matched"
    )
    if descriptor.risk == Risk.READ:
        if certainty not in (DispatchCertainty.NOT_SENT, DispatchCertainty.OBSERVED_EFFECT):
            return False, "unverified", DispatchCertainty.POSSIBLY_SENT, True, "Unexpected read certainty"
    elif satisfied_placement:
        if certainty not in (DispatchCertainty.NOT_SENT, DispatchCertainty.OBSERVED_EFFECT):
            return False, "unverified", DispatchCertainty.POSSIBLY_SENT, True, "Unexpected placement certainty"
    else:
        if certainty != DispatchCertainty.OBSERVED_EFFECT:
            return (
                False,
                "unverified",
                DispatchCertainty.POSSIBLY_SENT,
                True,
                f"{descriptor.capability.value} requires observed_effect verification",
            )

    needs_advance = require_observation_advance and (
        descriptor.capability == CommandKind.INSPECT
        or (descriptor.risk != Risk.READ and not (satisfied_placement and certainty == DispatchCertainty.NOT_SENT))
    )
    needs_post_ctx = needs_advance or descriptor.capability in _OBSERVED_FACT_PRODUCERS

    if after_ctx is None:
        if needs_post_ctx:
            return (
                False,
                "stale",
                DispatchCertainty.POSSIBLY_SENT if certainty != DispatchCertainty.NOT_SENT else DispatchCertainty.NOT_SENT,
                certainty != DispatchCertainty.NOT_SENT,
                "Missing post-action observation context",
            )
        return True, "verified", certainty, False, ""

    if after_ctx.stopped:
        return False, "stopped", certainty, certainty != DispatchCertainty.NOT_SENT, "Session stopped"
    if (
        after_ctx.observation_invalidated
        or after_ctx.capture_held
        or after_ctx.scope_revoked
        or after_ctx.has_secure_control
        or after_ctx.active_app_protected
    ):
        return (
            False,
            "stale",
            DispatchCertainty.POSSIBLY_SENT if certainty != DispatchCertainty.NOT_SENT else DispatchCertainty.NOT_SENT,
            certainty != DispatchCertainty.NOT_SENT,
            "Post-action observation invalidated or blocked",
        )
    if after_ctx.has_unresolved_effect:
        return False, "handoff", DispatchCertainty.POSSIBLY_SENT, True, "Unresolved effect reported after step"

    if needs_advance and after_ctx.observation_id <= before_ctx.observation_id:
        return (
            False,
            "stale",
            DispatchCertainty.POSSIBLY_SENT if certainty != DispatchCertainty.NOT_SENT else DispatchCertainty.NOT_SENT,
            certainty != DispatchCertainty.NOT_SENT,
            "Missing fresh observation after action",
        )

    kind = descriptor.capability
    after_app = after_ctx.canonical_app
    after_facts = after_ctx.effective_facts
    if kind == CommandKind.OPEN:
        if after_app != params["target"].lower():
            return False, "stale", DispatchCertainty.POSSIBLY_SENT, True, "Expected target app was not observed"
    elif kind == CommandKind.DISPLAY_FOCUS:
        if after_app != params["app"].lower() or Fact.WINDOW not in after_facts:
            return False, "stale", DispatchCertainty.POSSIBLY_SENT, True, "Focused display window was not observed"
    elif kind == CommandKind.INSPECT:
        if after_app != params["app"].lower() or Fact.WINDOW not in after_facts:
            return False, "stale", DispatchCertainty.NOT_SENT, False, "Inspected window was not observed"
    elif kind == CommandKind.FOCUS:
        if (
            _target_identity(after_ctx) != _target_identity(before_ctx)
            or Fact.FOCUSED not in after_facts
        ):
            return False, "stale", DispatchCertainty.POSSIBLY_SENT, True, "Focused field was not observed"
    elif kind == CommandKind.NEW_DOCUMENT:
        if after_app != "textedit" or Fact.WINDOW not in after_facts or Fact.FOCUSED not in after_facts:
            return False, "stale", DispatchCertainty.POSSIBLY_SENT, True, "New blank TextEdit window was not observed"
    elif kind != CommandKind.CROSS_DRAG:
        if (
            after_app != before_ctx.canonical_app
            or (before_ctx.scope_id is not None and after_ctx.scope_id != before_ctx.scope_id)
            or (before_ctx.window_id is not None and after_ctx.window_id != before_ctx.window_id)
        ):
            return (
                False,
                "stale",
                DispatchCertainty.POSSIBLY_SENT if certainty != DispatchCertainty.NOT_SENT else DispatchCertainty.NOT_SENT,
                certainty != DispatchCertainty.NOT_SENT,
                "Active application or target window changed unexpectedly",
            )

    return True, "verified", certainty, False, ""


class DesktopDispatch:
    def __init__(self, session_id: str, send: Callable[[str], Awaitable[None]], timeout: float):
        self.session_id = session_id
        self.send = send
        self.timeout = timeout
        self.pending: tuple[str, asyncio.Future] | None = None
        self.timed_out_command: str | None = None
        self.drawing_command: str | None = None
        self.unresolved_command: str | None = None
        self.general = False
        self._privacy = PrivacyShield()
        self._capability_context_provider: Callable[[], CapabilityExecutionContext] | None = None
        self._require_registered_capabilities = False
        self._allow_server_tags = True
        self._active_verified_facts: frozenset[Fact] | None = None
        self._active_undo_origins: Mapping[str, str] | None = None
        self._last_dispatched = False

    def bind_capability_context(
        self,
        provider: Callable[[], CapabilityExecutionContext] | None,
        *,
        require_registered: bool = False,
        allow_server_tags: bool = True,
    ) -> None:
        """Bind a live owner context provider for pre-dispatch registry validation."""
        self._capability_context_provider = provider
        self._require_registered_capabilities = bool(require_registered)
        self._allow_server_tags = bool(allow_server_tags)

    def reconcile_unresolved(self, cmd_id: str) -> bool:
        """Explicitly clear an unresolved-effect fence once the owner has reconciled it."""
        if self.unresolved_command is not None and cmd_id == self.unresolved_command:
            self.unresolved_command = None
            return True
        return False

    def validate_command(
        self,
        command: Mapping[str, Any],
        permit: Mapping[str, Any] | None = None,
        *,
        context: CapabilityExecutionContext | None = None,
        require_registered: bool = True,
        allow_server_tags: bool = False,
        verified_facts: frozenset[Fact] | None = None,
        recorded_undo_origins: Mapping[str, str] | None = None,
    ) -> Descriptor | None:
        ctx = context
        if ctx is None:
            if self._capability_context_provider is None:
                raise CapabilityRejection("missing capability execution context", status="blocked")
            ctx = self._capability_context_provider()
        return validate_registered_command(
            command,
            context=ctx,
            permit=permit,
            session_id=self.session_id,
            require_registered=require_registered,
            allow_server_tags=allow_server_tags,
            unresolved_command=self.unresolved_command,
            verified_facts=verified_facts,
            recorded_undo_origins=recorded_undo_origins,
        )

    def _screen_feedback(self, result: dict[str, Any]) -> dict[str, Any]:
        # Clipping first can hide the end of a credential and leave a usable
        # prefix in History. Keep delivery facts even when proof is withheld.
        key, limit = ("evidence", 500) if result["ok"] else ("reason", 300)
        text = result.pop(key)
        if self._privacy.scrub_area(text)[1]:
            if result["status"] == "verified":
                result["status"] = "blocked"
            result.update(ok=False, retryable=False, reason="Private feedback withheld. Check the app.")
        else:
            result[key] = text[:limit]
        return result

    def _note_unresolved(self, cmd_id: str, kind: str, result: dict[str, Any]) -> dict[str, Any]:
        certainty = result.get("dispatch_certainty")
        placement_partial = (
            result.get("partial_change") is True
            and kind in ("move_window", "maximize")
        )
        if certainty == DispatchCertainty.POSSIBLY_SENT and not placement_partial:
            self.unresolved_command = cmd_id
        elif result.get("ok") is False and result.get("status") == "blocked" and certainty == DispatchCertainty.OBSERVED_EFFECT:
            self.unresolved_command = cmd_id
        return result

    @property
    def gesture_timeout(self) -> float:
        # Leave >= 4s post-permit headroom beyond the 35s permit for native settle + observeTarget.
        return max(39.0, self.timeout + 30.0)

    def receive(self, event: Envelope) -> bool:
        if event.session != self.session_id or not self.pending:
            return False
        expected, future = self.pending
        if future.done() or event.data.get("cmd_id") != expected:
            return False
        future.set_result(event.data)
        return True

    async def execute(self, command: dict[str, Any], permit: dict[str, Any]) -> dict[str, Any]:
        if self.pending is not None:
            raise RuntimeError("dispatch already in flight")
        self._last_dispatched = False
        if not isinstance(command, Mapping) or not isinstance(permit, Mapping):
            return {
                "ok": False, "status": "rejected", "reason": "Malformed command or permit",
                "retryable": False, "dispatch_certainty": DispatchCertainty.NOT_SENT,
            }
        cmd_id = command.get("cmd_id")
        if not isinstance(cmd_id, str) or not cmd_id:
            return {
                "ok": False, "status": "rejected", "reason": "Missing command identifier",
                "retryable": False, "dispatch_certainty": DispatchCertainty.NOT_SENT,
            }
        if "session_id" in permit and permit["session_id"] != self.session_id:
            return {
                "ok": False, "status": "blocked", "reason": "Permit session mismatch",
                "retryable": False, "dispatch_certainty": DispatchCertainty.NOT_SENT,
            }
        if "cmd_id" in permit and permit["cmd_id"] != cmd_id:
            return {
                "ok": False, "status": "blocked", "reason": "Permit command mismatch",
                "retryable": False, "dispatch_certainty": DispatchCertainty.NOT_SENT,
            }
        if _is_protected_value(permit.get("target_app")):
            return {
                "ok": False, "status": "blocked", "reason": "Protected target application",
                "retryable": False, "dispatch_certainty": DispatchCertainty.NOT_SENT,
            }
        if self._capability_context_provider is not None:
            try:
                ctx = self._capability_context_provider()
                validate_registered_command(
                    command,
                    context=ctx,
                    permit=permit,
                    session_id=self.session_id,
                    require_registered=self._require_registered_capabilities,
                    allow_server_tags=self._allow_server_tags,
                    unresolved_command=self.unresolved_command,
                    verified_facts=self._active_verified_facts,
                    recorded_undo_origins=self._active_undo_origins,
                )
            except CapabilityRejection as exc:
                return {
                    "ok": False, "status": exc.status, "reason": str(exc),
                    "retryable": False, "dispatch_certainty": DispatchCertainty.NOT_SENT,
                }
            except InvalidPlan as exc:
                return {
                    "ok": False, "status": "rejected", "reason": str(exc),
                    "retryable": False, "dispatch_certainty": DispatchCertainty.NOT_SENT,
                }

        result = asyncio.get_running_loop().create_future()
        self.timed_out_command = None
        self.pending = cmd_id, result
        if command["kind"] == "canvas" and command["args"].get("canvas_op") in ("draw", "handwriting"):
            self.drawing_command = cmd_id
        event = Envelope("action.execute", {**command, "permit": permit}, session=self.session_id)
        try:
            gesture = command["kind"] in REVIEWED_GESTURES
            general = self.general and command["kind"] in GENERAL_STEPS
            # The Mac decides whether a restore has button consent or needs a
            # 30-second inline review. Both use the same signed command shape.
            undo = command["kind"] == "move_window" and command.get("args", {}).get("position") == "undo"
            # The native executor prompts inline before it may send any input.
            async with asyncio.timeout(self.gesture_timeout if gesture or general or undo else self.timeout):
                self._last_dispatched = True
                await self.send(event.to_json())
                data = await result
        except TimeoutError:
            self.timed_out_command = cmd_id
            self.unresolved_command = cmd_id
            # Ambiguous delivery is never retried. The desktop may already have mutated.
            return {"ok": False, "status": "timeout", "reason": "No action result. Check the desktop.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT, "_delivery_unknown": True}
        except (OSError, ConnectionClosed):
            self.unresolved_command = cmd_id
            return {"ok": False, "status": "unverified", "reason": "Action delivery is uncertain. Check the desktop.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT, "_delivery_unknown": True}
        except BaseException:
            self.unresolved_command = cmd_id
            raise
        finally:
            self.pending = None
            self.drawing_command = None

        inconsistent = contradictory_desktop_result(data)
        if data.get("decision") == "draft_declined" and not inconsistent:
            args = command.get("args", {})
            if (general and command["kind"] in ("type", "ax_set")
                    and args.get("expect") == "new_document" and args.get("review") == "required"):
                return {"ok": False, "status": "declined", "reason": "You declined the edit. No text was sent.",
                        "retryable": False, "dispatch_certainty": DispatchCertainty.NOT_SENT}
            inconsistent = True
        if inconsistent:
            return self._note_unresolved(cmd_id, command["kind"], {
                "ok": False, "status": "unverified", "reason": "Inconsistent desktop result",
                "retryable": False, "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
            })
        certainty = data.get("dispatch_certainty")
        evidence = data.get("evidence")
        partial = data.get("partial_change", False)
        if partial is not False:
            # Any reported side effect rules out automatic retry. Only a
            # failed placement may advertise a native inverse for explicit Undo.
            placement = command["kind"] in ("move_window", "maximize")
            stroke = _reports_partial_input(command) and certainty == DispatchCertainty.POSSIBLY_SENT
            if (partial is True and data.get("ok") is False and data.get("verified") is False
                    and (placement or stroke)):
                return self._note_unresolved(cmd_id, command["kind"], self._screen_feedback({
                    "ok": False, "status": "failed", "partial_change": True,
                    "reason": str(data.get("message", "Window placement incomplete" if placement
                                           else "Input stopped partway. Check the window.")),
                    "retryable": False, "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                }))
            return self._note_unresolved(cmd_id, command["kind"], {
                "ok": False, "status": "unverified", "reason": "Inconsistent partial change result",
                "retryable": False, "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
            })
        if data.get("ok") is False:
            certainty = (DispatchCertainty.NOT_SENT if certainty == DispatchCertainty.NOT_SENT
                         else DispatchCertainty.POSSIBLY_SENT)
            return self._note_unresolved(cmd_id, command["kind"], self._screen_feedback({
                "ok": False, "status": "failed",
                "reason": str(data.get("message", "Desktop rejected the action")),
                "retryable": certainty == DispatchCertainty.NOT_SENT and data.get("retryable") is True,
                "dispatch_certainty": certainty,
            }))
        # Measured by the Mac on its own clock, from sending the input to first seeing a change.
        seen = data.get("app_response_ms")
        timing = {"app_response_ms": float(seen)} if type(seen) in (int, float) and 0 <= seen <= 60_000 else {}
        approval = {"approved": True} if general and (
            data.get("approved") is True or command.get("args", {}).get("review") == "required") else {}
        private = {}
        stamp = data.get("edit_stamp")
        # AX-only sessions may have no window number in the permit. The native
        # stamp always binds a unique resolved window, even in that case.
        args = command.get("args", {})
        textedit = permit.get("target_app") == "com.apple.TextEdit"
        bound = textedit and certainty == DispatchCertainty.OBSERVED_EFFECT and valid_stamp(stamp)
        if "save_stamp" in args:
            expected = args["save_stamp"]
            save = textedit and command["kind"] == "press" and args.get("keys") in SAVE_KEYS
            if save and valid_stamp(expected) and expected.startswith("untitled:"):
                if not (args.get("review") == "required" and data.get("approved") is True
                        and certainty == DispatchCertainty.DISPATCHED):
                    return self._note_unresolved(cmd_id, command["kind"], {
                        "ok": False, "status": "unverified", "reason": "Check the TextEdit Save panel.",
                        "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                    })
            elif save and bound and stamp == expected and evidence == "Saved document matched exact text":
                private["edit_stamp"] = stamp
            else:
                return self._note_unresolved(cmd_id, command["kind"], {
                    "ok": False, "status": "unverified", "reason": "Check the edited document on disk.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                })
        elif bound and command["kind"] in ("type", "ax_set"):
            private["edit_stamp"] = stamp
            if command["kind"] == "type" and valid_stamp(data.get("appended_to")):
                private["appended_to"] = data["appended_to"]
        if command["kind"] == "everyday":
            proof = {"com.apple.finder": "Finder result verified.", "com.apple.Notes": "Notes result verified.",
                     "com.apple.TextEdit": "TextEdit result verified."}
            if (not general or data.get("approved") is not True or certainty != DispatchCertainty.OBSERVED_EFFECT
                    or not evidence or evidence != proof.get(permit["target_app"])):
                return self._note_unresolved(cmd_id, command["kind"], {
                    "ok": False, "status": "unverified", "reason": "Check the result in the app.",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                })
        if command["kind"] == "mail":
            op = command["args"]["operation"]
            keep = command["args"].get("count")
            read = op in ("read", "search")
            expected = DispatchCertainty.NOT_SENT if read else DispatchCertainty.OBSERVED_EFFECT
            if (not general or data.get("approved") is not True or certainty != expected
                    or not mail.proof_matches(op, evidence, keep)):
                return self._note_unresolved(cmd_id, command["kind"], {
                    "ok": False, "status": "unverified", "reason": "Missing Mail review or readback",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                })
        # A restore cannot use the legacy fallback that infers observation
        # from success flags. WindowPlacement supplies explicit AX proof.
        if undo and (certainty != DispatchCertainty.OBSERVED_EFFECT or data.get("retryable", False) is not False):
            return self._note_unresolved(cmd_id, command["kind"], {
                "ok": False, "status": "unverified", "reason": "Missing window restore confirmation",
                "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
            })
        # Only the exact Preview selection can return these fixed observations.
        already_checked = evidence == THUMBNAILS_ALREADY_CHECKED
        if already_checked or evidence == THUMBNAILS_CHECKED:
            expected = DispatchCertainty.NOT_SENT if already_checked else DispatchCertainty.OBSERVED_EFFECT
            if (not preview_thumbnails(permit.get("target_app"), command["kind"], command.get("args", {}))
                    or not permit.get("window_id") or certainty != expected):
                return self._note_unresolved(cmd_id, command["kind"], {
                    "ok": False, "status": "unverified", "reason": "Unbound Preview menu readback",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                })
        if certainty == DispatchCertainty.DISPATCHED:
            changed = data.get("change_observed")
            if (not general or data.get("ok") is not True or data.get("verified") is not False
                    or type(changed) is not bool or not isinstance(evidence, str) or not evidence.strip()):
                return self._note_unresolved(cmd_id, command["kind"], {
                    "ok": False, "status": "unverified", "reason": "Inconsistent desktop result",
                    "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                })
            return self._screen_feedback({
                **approval, **timing, "ok": True, "status": "dispatched", "evidence": evidence,
                "change_observed": changed, "dispatch_certainty": DispatchCertainty.DISPATCHED,
            })
        if gesture and (certainty != DispatchCertainty.OBSERVED_EFFECT
                        or evidence != _gesture_evidence(command, permit["target_app"])):
            return self._note_unresolved(cmd_id, command["kind"], {
                "ok": False, "status": "unverified", "reason": "Missing reviewed gesture readback",
                "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
            })
        satisfied_placement = (
            command["kind"] in ("move_window", "maximize")
            and command.get("args", {}).get("position") != "undo"
            and evidence == "AX placement already matched"
        )
        verified_without_write = certainty == DispatchCertainty.NOT_SENT and (
            command["kind"] in ("inspect", "verify", "mail") or satisfied_placement or already_checked
        )
        if (data.get("ok") is not True or data.get("verified") is not True
                or not isinstance(evidence, str) or not evidence.strip()
                or (command["kind"] == "lesson_press" and certainty != DispatchCertainty.OBSERVED_EFFECT)
                or (certainty is not None and certainty != DispatchCertainty.OBSERVED_EFFECT
                    and not verified_without_write)):
            return self._note_unresolved(cmd_id, command["kind"], {
                "ok": False, "status": "unverified", "reason": "Missing desktop evidence",
                "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
            })
        return self._note_unresolved(cmd_id, command["kind"], self._screen_feedback({
            **private, **approval, **timing, "ok": True, "status": "verified", "evidence": evidence,
            "dispatch_certainty": (DispatchCertainty.NOT_SENT if certainty == DispatchCertainty.NOT_SENT
                                   else DispatchCertainty.OBSERVED_EFFECT),
        }))

    async def execute_capability_step(
        self,
        step: Mapping[str, Any] | Any,
        *,
        context: CapabilityExecutionContext,
        permit: Mapping[str, Any],
        after_context: Callable[[], CapabilityExecutionContext] | None = None,
        require_observation_advance: bool = True,
    ) -> CapabilityStepOutcome:
        """Validate and dispatch a single registered capability step with zero fallback."""
        try:
            normalized = normalize_capability_step(step)
            cmd = step_to_command(normalized)
            wire = cmd.to_wire(normalized["cmd_id"])
            descriptor = validate_registered_command(
                wire,
                context=context,
                permit=permit,
                session_id=self.session_id,
                require_registered=True,
                allow_server_tags=False,
                unresolved_command=self.unresolved_command,
            )
            assert descriptor is not None
            if (
                _requires_post_context(descriptor, require_observation_advance=require_observation_advance)
                and after_context is None
            ):
                raise CapabilityRejection(
                    "post-action context callback required to verify step",
                    status="blocked",
                )
        except CapabilityRejection as exc:
            raw_id = step.get("cmd_id", "") if isinstance(step, Mapping) else getattr(step, "cmd_id", "")
            raw_cap = step.get("capability", "") if isinstance(step, Mapping) else getattr(step, "capability", "")
            return CapabilityStepOutcome(
                cmd_id=str(raw_id),
                capability=str(raw_cap),
                ok=False,
                status=exc.status,
                dispatch_certainty=DispatchCertainty.NOT_SENT,
                dispatched=False,
                verified=False,
                retryable=False,
                reason=str(exc),
                unresolved_effect=(exc.status == "handoff"),
            )
        except InvalidPlan as exc:
            raw_id = step.get("cmd_id", "") if isinstance(step, Mapping) else getattr(step, "cmd_id", "")
            raw_cap = step.get("capability", "") if isinstance(step, Mapping) else getattr(step, "capability", "")
            return CapabilityStepOutcome(
                cmd_id=str(raw_id),
                capability=str(raw_cap),
                ok=False,
                status="rejected",
                dispatch_certainty=DispatchCertainty.NOT_SENT,
                dispatched=False,
                verified=False,
                retryable=False,
                reason=str(exc),
            )

        prev_provider = self._capability_context_provider
        prev_require = self._require_registered_capabilities
        prev_tags = self._allow_server_tags
        self.bind_capability_context(lambda: context, require_registered=True, allow_server_tags=False)
        try:
            result = await self.execute(wire, dict(permit))
        finally:
            self.bind_capability_context(
                prev_provider,
                require_registered=prev_require,
                allow_server_tags=prev_tags,
            )

        raw_after = after_context() if after_context is not None else None
        after_ctx = raw_after if isinstance(raw_after, CapabilityExecutionContext) else None
        verified, status, certainty, unresolved, reason = _verify_capability_outcome(
            descriptor,
            normalized["parameters"],
            result,
            before_ctx=context,
            after_ctx=after_ctx,
            require_observation_advance=require_observation_advance,
        )
        if unresolved:
            self.unresolved_command = normalized["cmd_id"]
        return CapabilityStepOutcome(
            cmd_id=normalized["cmd_id"],
            capability=descriptor.capability.value,
            ok=verified,
            status=status,
            dispatch_certainty=certainty,
            dispatched=self._last_dispatched,
            verified=verified,
            retryable=bool(result.get("retryable", False)) and certainty == DispatchCertainty.NOT_SENT,
            evidence=str(result.get("evidence") or ""),
            reason=reason or str(result.get("reason") or ""),
            partial_change=result.get("partial_change") is True,
            unresolved_effect=unresolved,
            wire_cmd_id=normalized["cmd_id"],
            produced_facts=frozenset(descriptor.produces) if verified else frozenset(),
        )

    async def execute_capability_plan(
        self,
        steps: Sequence[Mapping[str, Any] | Any],
        *,
        context_provider: Callable[[], CapabilityExecutionContext],
        issue_permit: Callable[
            [dict[str, Any], Descriptor, CapabilityExecutionContext],
            Mapping[str, Any] | Awaitable[Mapping[str, Any]],
        ],
        require_observation_advance: bool = True,
    ) -> CapabilityPlanOutcome:
        """Validate and execute a multi-step registered capability plan through this dispatcher."""

        async def _dispatch_one(
            normalized_step: dict[str, Any],
            descriptor: Descriptor,
            ctx: CapabilityExecutionContext,
            verified_facts: frozenset[Fact],
            undo_origins: Mapping[str, str],
        ) -> dict[str, Any]:
            cmd = step_to_command(normalized_step)
            wire = cmd.to_wire(normalized_step["cmd_id"])
            permit_obs = _permit_observation_key(ctx)
            permit_or_coro = issue_permit(wire, descriptor, ctx)
            permit = await permit_or_coro if pyinspect.isawaitable(permit_or_coro) else permit_or_coro

            def _live_pre_send_ctx() -> CapabilityExecutionContext:
                live_ctx = context_provider()
                if not isinstance(live_ctx, CapabilityExecutionContext):
                    raise CapabilityRejection("invalid capability execution context", status="blocked")
                _check_context_fences(live_ctx, unresolved_command=self.unresolved_command)
                if _permit_observation_key(live_ctx) != permit_obs:
                    raise CapabilityRejection(
                        "target observation changed before dispatch",
                        status="stale",
                    )
                return live_ctx

            prev_provider = self._capability_context_provider
            prev_require = self._require_registered_capabilities
            prev_tags = self._allow_server_tags
            prev_facts = self._active_verified_facts
            prev_origins = self._active_undo_origins
            self.bind_capability_context(_live_pre_send_ctx, require_registered=True, allow_server_tags=False)
            self._active_verified_facts = verified_facts
            self._active_undo_origins = undo_origins
            try:
                result = await self.execute(wire, dict(permit))
            finally:
                self._active_verified_facts = prev_facts
                self._active_undo_origins = prev_origins
                self.bind_capability_context(
                    prev_provider,
                    require_registered=prev_require,
                    allow_server_tags=prev_tags,
                )
            return {**result, "cmd_id": normalized_step["cmd_id"], "dispatched": self._last_dispatched}

        return await execute_capability_plan(
            steps,
            context_provider=context_provider,
            dispatch_step=_dispatch_one,
            unresolved_provider=lambda: self.unresolved_command,
            mark_unresolved=lambda cid: setattr(self, "unresolved_command", cid),
            require_observation_advance=require_observation_advance,
        )


async def execute_capability_plan(
    steps: Sequence[Mapping[str, Any] | Any],
    *,
    context_provider: Callable[[], CapabilityExecutionContext],
    dispatch_step: Callable[
        [dict[str, Any], Descriptor, CapabilityExecutionContext, frozenset[Fact], Mapping[str, str]],
        Awaitable[Mapping[str, Any]],
    ],
    unresolved_provider: Callable[[], str | None] | None = None,
    mark_unresolved: Callable[[str], None] | None = None,
    require_observation_advance: bool = True,
) -> CapabilityPlanOutcome:
    """Validate and execute a topologically ordered registered capability plan.

    1. Checks live fences and runs capability_registry.validate_plan() up front;
       any unsupported capability, invalid parameter, permission gap, ordering
       violation, or stale precondition rejects the whole plan with zero input.
    2. Before each step, re-reads live owner context, re-checks permissions,
       active app, element freshness, verified dependencies, live typed
       preconditions, and unresolved-effect fences.
    3. After each step, verifies native readback, DispatchCertainty, and fresh
       observation advancement before updating verified facts or undo origins.
    4. Never broadens fallback, never auto-retries, and never substitutes
       alternative capabilities after a failure or uncertain effect.
    """
    try:
        initial_ctx = context_provider()
        if not isinstance(initial_ctx, CapabilityExecutionContext):
            raise CapabilityRejection("invalid capability execution context", status="blocked")
        existing_unresolved = unresolved_provider() if unresolved_provider is not None else None
        _check_context_fences(initial_ctx, unresolved_command=existing_unresolved)
        if not isinstance(steps, Sequence) or isinstance(steps, (str, bytes)) or not steps:
            raise CapabilityRejection("expected 1..128 steps", status="rejected")
        normalized_steps = [normalize_capability_step(step) for step in steps]
        composition_ctx = initial_ctx.to_composition_context()
        descriptors = validate_plan(normalized_steps, context=composition_ctx)
        if initial_ctx.mode == RegistryExecutionMode.DRIVE and not initial_ctx.drive_consent:
            raise CapabilityRejection("drive consent required", status="blocked")
    except CapabilityRejection as exc:
        existing = unresolved_provider() if unresolved_provider is not None else None
        return CapabilityPlanOutcome(
            ok=False,
            status=exc.status,
            steps=(),
            dispatched_count=0,
            verified_count=0,
            reason=str(exc),
            unresolved_effect=(
                existing or ("existing_unresolved_effect" if exc.status == "handoff" else None)
            ),
            dispatch_certainty=DispatchCertainty.NOT_SENT,
        )
    except InvalidPlan as exc:
        reason = str(exc)
        status = (
            "blocked"
            if any(tok in reason for tok in ("mode", "general_actions", "text_sharing"))
            else "stale"
            if any(tok in reason for tok in ("observed_window", "focused_field", "active_app", "active app"))
            else "rejected"
        )
        return CapabilityPlanOutcome(
            ok=False,
            status=status,
            steps=(),
            dispatched_count=0,
            verified_count=0,
            reason=reason,
            dispatch_certainty=DispatchCertainty.NOT_SENT,
        )

    # Track live verified state strictly from real verified native outcomes,
    # binding app-scoped facts (WINDOW, FOCUSED) to their exact (app, scope, window).
    verified_ids: set[str] = set()
    producers: dict[Fact, str] = {}
    ambient_facts: set[Fact] = set(initial_ctx.effective_facts)
    verified_app: str | None = initial_ctx.canonical_app
    fact_targets: dict[Fact, tuple[str | None, str | None, int | None]] = {}
    initial_target = _target_identity(initial_ctx)
    for scoped_fact in (Fact.WINDOW, Fact.FOCUSED):
        if scoped_fact in initial_ctx.observed_facts:
            fact_targets[scoped_fact] = initial_target
    undoable_origins: dict[str, str] = dict(initial_ctx.undoable_origins)
    outcomes: list[CapabilityStepOutcome] = []
    dispatched_count = 0
    verified_count = 0

    for step, descriptor in zip(normalized_steps, descriptors, strict=True):
        cmd_id = step["cmd_id"]
        params = step["parameters"]
        deps = step["depends_on"]

        # Re-read live owner context before every step so mid-plan revocation,
        # stop, target drift, invalidation, or unresolved effects fail closed.
        try:
            ctx = context_provider()
            if not isinstance(ctx, CapabilityExecutionContext):
                raise CapabilityRejection("invalid capability execution context", status="blocked")
            existing_unresolved = unresolved_provider() if unresolved_provider is not None else None
            _check_context_fences(ctx, unresolved_command=existing_unresolved)
            if any(dep not in verified_ids for dep in deps):
                raise CapabilityRejection("unverified prerequisite dependency", status="stale")

            live_target = _target_identity(ctx)
            if Fact.ACTIVE in descriptor.requires and verified_app is not None and ctx.canonical_app != verified_app:
                raise CapabilityRejection("active application drifted before dispatch", status="stale")
            for scoped_fact in (Fact.WINDOW, Fact.FOCUSED):
                if scoped_fact in descriptor.requires:
                    expected_target = fact_targets.get(scoped_fact)
                    if expected_target is None or live_target != expected_target:
                        raise CapabilityRejection(
                            f"verified {scoped_fact.value} target drifted before dispatch",
                            status="stale",
                        )

            live_verified_facts = set(ambient_facts) | set(producers.keys())
            if ctx.text_sharing:
                live_verified_facts.add(Fact.TEXT_SHARING)
            else:
                live_verified_facts.discard(Fact.TEXT_SHARING)
            if verified_app is not None and ctx.canonical_app != verified_app:
                live_verified_facts.discard(Fact.ACTIVE)
            for scoped_fact in (Fact.WINDOW, Fact.FOCUSED):
                if scoped_fact in live_verified_facts and fact_targets.get(scoped_fact) != live_target:
                    live_verified_facts.discard(scoped_fact)

            validate_registered_command(
                step,
                context=ctx,
                require_registered=True,
                allow_server_tags=False,
                unresolved_command=existing_unresolved,
                verified_facts=frozenset(live_verified_facts),
                recorded_undo_origins=undoable_origins,
            )
        except CapabilityRejection as exc:
            outcomes.append(CapabilityStepOutcome(
                cmd_id=cmd_id,
                capability=descriptor.capability.value,
                ok=False,
                status=exc.status,
                dispatch_certainty=DispatchCertainty.NOT_SENT,
                dispatched=False,
                verified=False,
                retryable=False,
                reason=str(exc),
                unresolved_effect=(exc.status == "handoff"),
            ))
            existing = unresolved_provider() if unresolved_provider is not None else None
            return CapabilityPlanOutcome(
                ok=False,
                status=exc.status,
                steps=tuple(outcomes),
                dispatched_count=dispatched_count,
                verified_count=verified_count,
                reason=str(exc),
                failed_step_id=cmd_id,
                unresolved_effect=(
                    existing or ("existing_unresolved_effect" if exc.status == "handoff" else None)
                ),
                verified_facts=frozenset(producers.keys() | (ambient_facts & ctx.effective_facts if isinstance(locals().get("ctx"), CapabilityExecutionContext) else set())),
                dispatch_certainty=DispatchCertainty.NOT_SENT,
            )

        # Dispatch through the owner/native pathway (permits, SafetyGate, journal).
        result = await dispatch_step(step, descriptor, ctx, frozenset(live_verified_facts), dict(undoable_origins))
        was_dispatched = bool(result.get("dispatched", False))
        if was_dispatched:
            dispatched_count += 1
        wire_cmd_id = result.get("cmd_id") if isinstance(result.get("cmd_id"), str) else cmd_id

        after_ctx = context_provider()
        verified, status, certainty, unresolved, reason = _verify_capability_outcome(
            descriptor,
            params,
            result,
            before_ctx=ctx,
            after_ctx=after_ctx if isinstance(after_ctx, CapabilityExecutionContext) else None,
            require_observation_advance=require_observation_advance,
        )
        # Owner preflight refusals (SafetyGate, review denial) may omit both
        # fields. A missing dispatch counter cannot overrule delivery evidence.
        if (not was_dispatched and not verified and "dispatch_certainty" not in result
                and not result.get("_delivery_unknown") and not result.get("partial_change")
                and status in ("blocked", "denied", "declined", "expired", "confirm_required", "rejected",
                               "stale", "stopped", "suppressed", "unavailable", "undo_empty",
                               "handoff", "preview", "message")):
            certainty = DispatchCertainty.NOT_SENT
            unresolved = bool(unresolved_provider() if unresolved_provider is not None else False) or (
                isinstance(after_ctx, CapabilityExecutionContext) and after_ctx.has_unresolved_effect
            )
            status = str(result.get("status") or status)

        if unresolved and mark_unresolved is not None:
            mark_unresolved(wire_cmd_id)

        step_outcome = CapabilityStepOutcome(
            cmd_id=cmd_id,
            capability=descriptor.capability.value,
            ok=verified,
            status=status,
            dispatch_certainty=certainty,
            dispatched=was_dispatched,
            verified=verified,
            retryable=bool(result.get("retryable", False)) and certainty == DispatchCertainty.NOT_SENT,
            evidence=str(result.get("evidence") or ""),
            reason=reason or str(result.get("reason") or ""),
            partial_change=result.get("partial_change") is True,
            unresolved_effect=unresolved,
            wire_cmd_id=wire_cmd_id,
            produced_facts=frozenset(descriptor.produces) if verified else frozenset(),
        )
        outcomes.append(step_outcome)

        if not verified:
            return CapabilityPlanOutcome(
                ok=False,
                status=status,
                steps=tuple(outcomes),
                dispatched_count=dispatched_count,
                verified_count=verified_count,
                reason=step_outcome.reason,
                failed_step_id=cmd_id,
                unresolved_effect=wire_cmd_id if unresolved else None,
                verified_facts=frozenset(producers.keys()),
                dispatch_certainty=certainty,
            )

        # Advance live verified facts, target bindings, and undo origins strictly from verified native outcomes.
        verified_count += 1
        verified_ids.add(cmd_id)
        kind = descriptor.capability
        after_target = _target_identity(after_ctx) if isinstance(after_ctx, CapabilityExecutionContext) else (None, None, None)
        if kind in (CommandKind.OPEN, CommandKind.DISPLAY_FOCUS):
            producers.clear()
            ambient_facts.difference_update({Fact.ACTIVE, Fact.WINDOW, Fact.FOCUSED})
            fact_targets.clear()
            undoable_origins.clear()
            verified_app = after_ctx.canonical_app if isinstance(after_ctx, CapabilityExecutionContext) else None
        else:
            if kind == CommandKind.MOVE_WINDOW and _normalize_window_position(params["position"]) == "undo":
                undoable_origins.pop(params["value"], None)
            elif kind == CommandKind.MAXIMIZE or (
                kind == CommandKind.MOVE_WINDOW and _normalize_window_position(params["position"]) != "undo"
            ):
                if certainty == DispatchCertainty.OBSERVED_EFFECT and after_ctx.canonical_app is not None:
                    undoable_origins[cmd_id] = after_ctx.canonical_app
            elif descriptor.risk != Risk.READ:
                undoable_origins.clear()

            if Fact.ACTIVE in producers:
                producers = {Fact.ACTIVE: producers[Fact.ACTIVE]}
            else:
                producers = {}
            ambient_facts.difference_update({Fact.WINDOW, Fact.FOCUSED})
            fact_targets.pop(Fact.WINDOW, None)
            fact_targets.pop(Fact.FOCUSED, None)
            if isinstance(after_ctx, CapabilityExecutionContext) and kind != CommandKind.CROSS_DRAG:
                verified_app = after_ctx.canonical_app

        for fact in descriptor.produces:
            producers[fact] = cmd_id
            if fact in (Fact.WINDOW, Fact.FOCUSED):
                fact_targets[fact] = after_target
            elif fact == Fact.ACTIVE and isinstance(after_ctx, CapabilityExecutionContext):
                verified_app = after_ctx.canonical_app

    return CapabilityPlanOutcome(
        ok=True,
        status="completed",
        steps=tuple(outcomes),
        dispatched_count=dispatched_count,
        verified_count=verified_count,
        verified_facts=frozenset(producers.keys()),
        dispatch_certainty=(
            outcomes[-1].dispatch_certainty if outcomes else DispatchCertainty.NOT_SENT
        ),
    )
