"""Offline planning contracts. Nothing here grants permission or sends input.

A plan is a topologically ordered JSON array. Facts are predictions conditional on
Swift verifying each command against fresh native state. They are never evidence,
object handles, approval, or a reason to retry a possibly dispatched operation.
Swift owns drive mode, edit leases, live risk and DispatchCertainty handling.
Recovery strings describe planning options only. An element_ref corresponds
to the command's top-level element, never a persistent object identity.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import StrEnum
import re
from types import MappingProxyType
from typing import Mapping

from .commands import CommandKind as Kind, everyday_app
from .desktop_manipulation import _HUMAN_CHECK_RE, is_protected_app, parse_modifiers
from .goal_check import APP_NAMES
from .secret_text import sensitive_lines


class Fact(StrEnum):
    ACTIVE = "active_app"
    WINDOW = "observed_window"
    FOCUSED = "focused_field"
    EDITED = "edited_text"
    MAXIMIZED = "maximized_window"
    POSITIONED = "positioned_window"
    MINIMIZED = "minimized_window"
    SCROLLED = "scrolled_window"
    VERIFIED = "verified_result"
    TEXT_SHARING = "text_sharing"
    EVERYDAY_COMPLETED = "everyday_completed"
    CROSS_APP_TRANSFERRED = "cross_app_transferred"


class Risk(StrEnum):
    READ = "read_only"
    NAVIGATION = "navigation"
    EDIT = "local_edit"
    APPROVAL = "approval_required"


class ExecutionMode(StrEnum):
    DRY_RUN = "dry_run"
    GUIDE = "guide"
    BACKGROUND = "background"
    DRIVE = "drive"


class Parameter(StrEnum):
    APP = "app"
    TEXT = "text"
    REF = "element_ref"
    INT = "int"
    WINDOW_POSITION = "window_position"
    OPERATION = "operation"
    DISPLAY_SELECTOR = "display_selector"
    MODIFIERS = "modifiers"
    COMMAND_ID = "cmd_id"


class InvalidPlan(ValueError):
    """The proposed composition is outside the supported planning subset."""


_DRIVE_ONLY = frozenset({ExecutionMode.DRIVE})
_DRIVE_OR_BACKGROUND = frozenset({ExecutionMode.DRIVE, ExecutionMode.BACKGROUND})
_EVERYDAY_APPS = frozenset({"notes", "finder", "textedit"})
_WINDOW_POSITIONS = frozenset({
    "left", "left half",
    "right", "right half",
    "top half", "bottom half",
    "top left", "top right",
    "bottom left", "bottom right",
    "center", "maximize", "undo",
})


@dataclass(frozen=True, slots=True)
class Descriptor:
    capability: Kind
    parameters: Mapping[str, Parameter]
    requires: tuple[Fact, ...]
    produces: tuple[Fact, ...]
    verification: str
    risk: Risk
    undo_supported: bool
    recovery: str
    alternatives: tuple[Kind, ...] = ()
    optional_parameters: Mapping[str, Parameter] = field(default_factory=dict)
    allowed_modes: frozenset[ExecutionMode] = _DRIVE_ONLY
    requires_general_actions: bool = False
    allows_reviewed_edit_lease: bool = False
    requires_text_sharing: bool = False
    allowed_apps: frozenset[str] | None = None

    def __post_init__(self) -> None:
        object.__setattr__(self, "parameters", MappingProxyType(dict(self.parameters)))
        object.__setattr__(self, "optional_parameters", MappingProxyType(dict(self.optional_parameters)))

    def to_dict(self) -> dict:
        return {
            "capability": self.capability.value,
            "parameters": {k: v.value for k, v in self.parameters.items()},
            "requires": [f.value for f in self.requires],
            "produces": [f.value for f in self.produces],
            "verification": self.verification,
            "risk": self.risk.value,
            "undo_supported": self.undo_supported,
            "recovery": self.recovery,
            "alternatives": [k.value for k in self.alternatives],
        }


# Alternatives are candidates for a new plan. They have their own inputs and
# preconditions and never permit automatic substitution after a failed action.
_DESCRIPTORS = (
    Descriptor(Kind.OPEN, {"target": Parameter.APP}, (), (Fact.ACTIVE,),
               "frontmost_app", Risk.NAVIGATION, False, "reobserve",
               (Kind.DISPLAY_FOCUS,), allowed_modes=_DRIVE_ONLY),
    Descriptor(Kind.INSPECT, {"app": Parameter.APP}, (Fact.ACTIVE,), (Fact.WINDOW,),
               "target_window", Risk.READ, False, "reobserve",
               allowed_modes=_DRIVE_OR_BACKGROUND),
    Descriptor(Kind.FOCUS, {"element_ref": Parameter.REF}, (Fact.WINDOW,),
               (Fact.WINDOW, Fact.FOCUSED),
               "focused_element", Risk.NAVIGATION, False, "reobserve",
               allowed_modes=_DRIVE_OR_BACKGROUND),
    Descriptor(Kind.TYPE, {"text": Parameter.TEXT}, (Fact.WINDOW, Fact.FOCUSED),
               (Fact.EDITED,),
               "text_changed", Risk.EDIT, False, "stop_and_review", (Kind.AX_SET,),
               allowed_modes=_DRIVE_OR_BACKGROUND,
               requires_general_actions=True, allows_reviewed_edit_lease=True),
    Descriptor(Kind.AX_SET, {"element_ref": Parameter.REF, "value": Parameter.TEXT},
               (Fact.WINDOW,), (Fact.EDITED,), "value_matches", Risk.EDIT, False,
               "stop_and_review", (Kind.TYPE,),
               allowed_modes=_DRIVE_OR_BACKGROUND,
               requires_general_actions=True, allows_reviewed_edit_lease=True),
    Descriptor(Kind.MOVE_WINDOW, {"app": Parameter.APP, "position": Parameter.WINDOW_POSITION},
               (Fact.ACTIVE, Fact.WINDOW), (Fact.POSITIONED,),
               "window_frame", Risk.NAVIGATION, True, "undo_if_recorded",
               (Kind.MAXIMIZE,),
               optional_parameters={"value": Parameter.COMMAND_ID},
               allowed_modes=_DRIVE_OR_BACKGROUND),
    Descriptor(Kind.MAXIMIZE, {"target": Parameter.APP}, (Fact.ACTIVE, Fact.WINDOW),
               (Fact.MAXIMIZED,),
               "window_frame", Risk.NAVIGATION, True, "undo_if_recorded",
               (Kind.MOVE_WINDOW,),
               allowed_modes=_DRIVE_OR_BACKGROUND),
    Descriptor(Kind.MINIMIZE, {"target": Parameter.APP}, (Fact.ACTIVE, Fact.WINDOW),
               (Fact.MINIMIZED,),
               "ax_minimized", Risk.NAVIGATION, False, "reobserve",
               allowed_modes=_DRIVE_OR_BACKGROUND),
    Descriptor(Kind.SCROLL, dict.fromkeys(("x", "y", "dx", "dy"), Parameter.INT),
               (Fact.WINDOW,), (Fact.SCROLLED,), "scroll_position", Risk.NAVIGATION,
               False, "reobserve",
               allowed_modes=_DRIVE_OR_BACKGROUND),
    Descriptor(Kind.NEW_DOCUMENT, {}, (Fact.ACTIVE,), (Fact.WINDOW, Fact.FOCUSED),
               "blank_document", Risk.EDIT, False, "stop_and_review",
               allowed_modes=_DRIVE_ONLY, allowed_apps=frozenset({"textedit"})),
    Descriptor(Kind.VERIFY, {"expect": Parameter.TEXT}, (Fact.WINDOW,), (Fact.VERIFIED,),
               "bundle_or_unique_label", Risk.READ, False, "reobserve",
               allowed_modes=_DRIVE_OR_BACKGROUND),
    Descriptor(Kind.EVERYDAY, {"operation": Parameter.OPERATION},
               (Fact.WINDOW, Fact.TEXT_SHARING), (Fact.EVERYDAY_COMPLETED,),
               "everyday_ax_readback", Risk.APPROVAL, False, "stop_and_review",
               optional_parameters={
                   "item": Parameter.TEXT,
                   "new_name": Parameter.TEXT,
                   "destination": Parameter.TEXT,
                   "payload": Parameter.TEXT,
               },
               allowed_modes=_DRIVE_ONLY, requires_general_actions=True,
               requires_text_sharing=True, allowed_apps=_EVERYDAY_APPS),
    Descriptor(Kind.CROSS_DRAG, {
                   "x": Parameter.INT, "y": Parameter.INT,
                   "dx": Parameter.INT, "dy": Parameter.INT,
                   "app": Parameter.APP, "dest_app": Parameter.APP,
                   "expect": Parameter.TEXT,
               },
               (Fact.WINDOW,), (Fact.CROSS_APP_TRANSFERRED,),
               "destination_label_appeared", Risk.APPROVAL, False, "stop_and_review",
               optional_parameters={
                   "modifiers": Parameter.MODIFIERS,
                   "display": Parameter.DISPLAY_SELECTOR,
                   "dest_display": Parameter.DISPLAY_SELECTOR,
               },
               allowed_modes=_DRIVE_ONLY, requires_general_actions=True),
    Descriptor(Kind.DISPLAY_FOCUS, {"display": Parameter.DISPLAY_SELECTOR, "app": Parameter.APP},
               (), (Fact.ACTIVE, Fact.WINDOW),
               "display_window_focused", Risk.NAVIGATION, False, "reobserve",
               (Kind.OPEN,),
               allowed_modes=_DRIVE_ONLY, requires_general_actions=True),
)
_REGISTRY = {d.capability.value: d for d in _DESCRIPTORS}


# Known launcher names only. Availability is checked by Swift.
_APPS = frozenset(name.lower() for name in APP_NAMES.values())


@dataclass(frozen=True, slots=True)
class CompositionContext:
    """Offline mode, permission, and initial-evidence snapshot for planning checks.

    Mirrors Swift CapabilityCompositionContext without opening apps, probing OS
    state, or granting live execution authority.
    """

    mode: ExecutionMode = ExecutionMode.DRIVE
    general_actions: bool = True
    reviewed_edit_lease: bool = False
    initial_facts: frozenset[Fact] = frozenset()
    initial_app: str | None = None

    def __post_init__(self) -> None:
        if not isinstance(self.mode, ExecutionMode):
            raise InvalidPlan("invalid execution mode")
        if type(self.general_actions) is not bool or type(self.reviewed_edit_lease) is not bool:
            raise InvalidPlan("permission flags must be bool")
        if not isinstance(self.initial_facts, (set, frozenset, tuple)):
            raise InvalidPlan("initial_facts must be a set of Facts")
        facts = frozenset(self.initial_facts)
        if any(not isinstance(fact, Fact) for fact in facts):
            raise InvalidPlan("invalid initial fact")
        object.__setattr__(self, "initial_facts", facts)
        if self.initial_app is not None:
            if not _valid(Parameter.APP, self.initial_app, edit=False):
                raise InvalidPlan("invalid initial_app")
            object.__setattr__(self, "initial_app", self.initial_app.lower())
        elif facts & {Fact.ACTIVE, Fact.WINDOW, Fact.FOCUSED}:
            raise InvalidPlan("initial app-scoped facts require initial_app")


def _admitted_by_permissions(
    descriptor: Descriptor,
    *,
    mode: ExecutionMode | None,
    general_actions: bool | None,
    reviewed_edit_lease: bool,
) -> bool:
    if mode is not None and mode not in descriptor.allowed_modes:
        return False
    if general_actions is not None:
        # Matches Swift DesktopActionExecutor.dispatch: general sessions require Drive mode.
        if general_actions and mode is not None and mode != ExecutionMode.DRIVE:
            return False
        if not general_actions and descriptor.requires_general_actions:
            if not (descriptor.allows_reviewed_edit_lease and reviewed_edit_lease):
                return False
    return True


def discover(
    *,
    available: set[Fact] | frozenset[Fact] | None = None,
    produces: Fact | None = None,
    risk: Risk | None = None,
    mode: ExecutionMode | None = None,
    general_actions: bool | None = None,
    reviewed_edit_lease: bool = False,
    app: str | None = None,
) -> tuple[Descriptor, ...]:
    """Filter by hypothetical inputs, desired output, advisory risk, and offline context."""
    target_app: str | None = None
    if app is not None:
        if not _valid(Parameter.APP, app, edit=False):
            return ()
        target_app = app.lower()
    if mode is not None and not isinstance(mode, ExecutionMode):
        return ()
    if general_actions is not None and type(general_actions) is not bool:
        return ()
    if type(reviewed_edit_lease) is not bool:
        return ()
    return tuple(
        d for d in _DESCRIPTORS
        if (available is None or available.issuperset(d.requires))
        and (produces is None or produces in d.produces)
        and (risk is None or risk == d.risk)
        and _admitted_by_permissions(
            d, mode=mode, general_actions=general_actions, reviewed_edit_lease=reviewed_edit_lease
        )
        and (target_app is None or d.allowed_apps is None or target_app in d.allowed_apps)
    )


def describe(capability: str) -> Descriptor:
    if not isinstance(capability, str) or capability not in _REGISTRY:
        raise InvalidPlan("unsupported capability")
    return _REGISTRY[capability]


def _normalize_window_position(value: str) -> str:
    return " ".join(value.lower().split())


def _valid(kind: Parameter, value: object, *, edit: bool) -> bool:
    if kind == Parameter.REF:
        return type(value) is int and 0 < value <= 2**31 - 1
    if kind == Parameter.INT:
        return type(value) is int and -(2**31) <= value < 2**31
    if kind == Parameter.COMMAND_ID:
        return _identifier(value)
    if not isinstance(value, str) or not value.strip():
        return False
    try:
        byte_length = len(value.encode("utf-8"))
    except UnicodeEncodeError:
        return False
    if byte_length > 4096:
        return False
    if kind == Parameter.APP:
        return (byte_length <= 256 and value.isprintable()
                and value.lower() in _APPS and not is_protected_app(value))
    if kind == Parameter.WINDOW_POSITION:
        return (byte_length <= 64 and value.isprintable()
                and _normalize_window_position(value) in _WINDOW_POSITIONS)
    if kind in (Parameter.OPERATION, Parameter.DISPLAY_SELECTOR):
        return byte_length <= 64 and value.isprintable()
    if kind == Parameter.MODIFIERS:
        if byte_length > 64 or not value.isprintable():
            return False
        try:
            return bool(parse_modifiers(value))
        except ValueError:
            return False
    if edit:
        # Literal line breaks, tabs and Unicode joiners are valid edit content.
        return all(char.isprintable() or char in "\n\r\t\u200c\u200d" for char in value)
    return value.isprintable()


def validate_parameters(capability: str, parameters: dict) -> Descriptor:
    descriptor = describe(capability)
    if not isinstance(parameters, dict):
        raise InvalidPlan("unexpected or missing parameter")
    required = descriptor.parameters
    optional = descriptor.optional_parameters
    if (not required.keys() <= parameters.keys()
            or not parameters.keys() <= (required.keys() | optional.keys())):
        raise InvalidPlan("unexpected or missing parameter")
    for name, value in parameters.items():
        kind = required.get(name) or optional[name]
        edit = (descriptor.capability, name) in ((Kind.TYPE, "text"), (Kind.AX_SET, "value"))
        if not _valid(kind, value, edit=edit):
            raise InvalidPlan(f"invalid {name}")
    if descriptor.capability == Kind.SCROLL and (
        parameters["dx"] != 0 or not 1 <= abs(parameters["dy"]) <= 4000
    ):
        raise InvalidPlan("expected a bounded vertical scroll")
    if descriptor.capability == Kind.MOVE_WINDOW:
        # Swift checks the raw lowercased keyword when binding the undo origin.
        pos = _normalize_window_position(parameters["position"])
        if pos == "undo" and parameters["position"].lower() != pos:
            raise InvalidPlan("move_window undo must not contain surrounding whitespace")
        if pos == "undo" and "value" not in parameters:
            raise InvalidPlan("move_window undo requires value")
        if pos != "undo" and "value" in parameters:
            raise InvalidPlan("unexpected value for non-undo move_window")
    if descriptor.capability == Kind.EVERYDAY:
        if everyday_app(parameters) is None:
            raise InvalidPlan("invalid everyday operation or parameters")
    if descriptor.capability == Kind.CROSS_DRAG:
        if (parameters["x"], parameters["y"]) == (parameters["dx"], parameters["dy"]):
            raise InvalidPlan("cross_drag requires distinct source and destination coordinates")
        expect = parameters["expect"]
        if (expect.strip() != expect or len(expect) > 96
                or _HUMAN_CHECK_RE.search(expect) or sensitive_lines([expect])):
            raise InvalidPlan("invalid cross_drag expect")
    return descriptor


def _identifier(value: object) -> bool:
    return isinstance(value, str) and bool(re.fullmatch(r"[A-Za-z0-9_.:-]{1,128}", value))


def validate_plan(
    steps: list[dict],
    *,
    context: CompositionContext | None = None,
) -> tuple[Descriptor, ...]:
    """Check declared ancestry, permissions, and freshness in proposed order, without dispatch."""
    return _validate_plan(steps, context=context, prepared=())


def _validate_plan(
    steps: list[dict], *, context: CompositionContext | None, prepared: tuple[Descriptor, ...]
) -> tuple[Descriptor, ...]:
    """Only verified projection may supply previously checked parameter contracts."""
    if context is None:
        ctx = CompositionContext()
    elif isinstance(context, CompositionContext):
        ctx = context
    else:
        raise InvalidPlan("invalid composition context")
    if not isinstance(steps, list) or not 1 <= len(steps) <= 128:
        raise InvalidPlan("expected 1..128 steps")
    ancestors: dict[str, set[str]] = {}
    producers: dict[Fact, str] = {}
    ambient: set[Fact] = set(ctx.initial_facts)
    active_app: str | None = ctx.initial_app
    if active_app is not None:
        ambient.add(Fact.ACTIVE)
    last_mutation = None
    undoable_window_moves: dict[str, str] = {}
    result = []
    for step in steps:
        if not isinstance(step, dict) or step.keys() != {
            "cmd_id", "capability", "parameters", "depends_on"
        }:
            raise InvalidPlan("invalid step fields")
        cmd_id, deps = step["cmd_id"], step["depends_on"]
        # For the same immutable step only syntax and parameter checks are
        # reusable. Rebuild ancestry, permissions and facts even on a hit.
        checked = len(result) < len(prepared)
        if (not checked and not _identifier(cmd_id)) or cmd_id in ancestors:
            raise InvalidPlan("invalid or duplicate cmd_id")
        if (not isinstance(deps, list) or len(deps) > len(ancestors)
                or any((not checked and not _identifier(dep)) or dep not in ancestors for dep in deps)
                or len(set(deps)) != len(deps)):
            raise InvalidPlan("dependencies must be distinct earlier cmd_ids")
        parents = set(deps)
        for dep in deps:
            parents.update(ancestors[dep])
        ancestors[cmd_id] = parents
        params = step["parameters"]
        if checked:
            descriptor = prepared[len(result)]
            if descriptor is not describe(step["capability"]):
                raise InvalidPlan("changed capability contract")
        else:
            descriptor = validate_parameters(step["capability"], params)
        if ctx.mode not in descriptor.allowed_modes:
            raise InvalidPlan(f"{descriptor.capability.value} not allowed in {ctx.mode.value} mode")
        if ctx.general_actions and ctx.mode != ExecutionMode.DRIVE:
            raise InvalidPlan("general actions require drive mode")
        if descriptor.requires_general_actions and not ctx.general_actions:
            if not (descriptor.allows_reviewed_edit_lease and ctx.reviewed_edit_lease):
                raise InvalidPlan(f"{descriptor.capability.value} requires general_actions")
        # One active desktop. A later operation must be ordered after the
        # most recent mutation, even if it only requires the same app.
        if last_mutation is not None and last_mutation not in parents:
            raise InvalidPlan("missing dependency on previous mutation")
        if descriptor.risk != Risk.READ:
            last_mutation = cmd_id
        for fact in descriptor.requires:
            if fact in producers:
                if producers[fact] not in parents:
                    raise InvalidPlan(f"missing dependency for {fact}")
            elif fact not in ambient:
                raise InvalidPlan(f"missing dependency for {fact}")
        kind = descriptor.capability
        if kind == Kind.OPEN:
            active_app = params["target"].lower()
            producers.clear()
            ambient.difference_update({Fact.ACTIVE, Fact.WINDOW, Fact.FOCUSED})
            undoable_window_moves.clear()
        elif kind == Kind.DISPLAY_FOCUS:
            active_app = params["app"].lower()
            producers.clear()
            ambient.difference_update({Fact.ACTIVE, Fact.WINDOW, Fact.FOCUSED})
            undoable_window_moves.clear()
        elif kind in (Kind.INSPECT, Kind.MAXIMIZE, Kind.MINIMIZE, Kind.MOVE_WINDOW):
            if params.get("app", params.get("target")).lower() != active_app:
                raise InvalidPlan("target differs from active app")
            if kind == Kind.MOVE_WINDOW and _normalize_window_position(params["position"]) == "undo":
                origin = params["value"]
                if undoable_window_moves.get(origin) != active_app or origin not in parents:
                    raise InvalidPlan("move_window undo requires recorded placement in same app")
                del undoable_window_moves[origin]
        elif kind == Kind.NEW_DOCUMENT and active_app != "textedit":
            raise InvalidPlan("new_document requires TextEdit")
        elif kind == Kind.EVERYDAY:
            required_bundle = everyday_app(params)
            required_name = APP_NAMES[required_bundle]
            if active_app != required_name.lower():
                raise InvalidPlan(f"everyday {params['operation']} requires {required_name}")
        elif kind == Kind.CROSS_DRAG:
            if params["app"].lower() != active_app:
                raise InvalidPlan("cross_drag source differs from active app")

        if kind == Kind.MAXIMIZE or (
            kind == Kind.MOVE_WINDOW and _normalize_window_position(params["position"]) != "undo"
        ):
            assert active_app is not None
            undoable_window_moves[cmd_id] = active_app

        # Inspection, verification, and mutations invalidate prior AX/window facts.
        # Keep only the active app (and session-level text_sharing) across steps,
        # plus this step's predicted outputs.
        if kind not in (Kind.OPEN, Kind.DISPLAY_FOCUS):
            if Fact.ACTIVE in producers:
                producers = {Fact.ACTIVE: producers[Fact.ACTIVE]}
            else:
                producers = {}
            ambient.difference_update({Fact.WINDOW, Fact.FOCUSED})
        producers.update(dict.fromkeys(descriptor.produces, cmd_id))
        result.append(descriptor)
    return tuple(result)
