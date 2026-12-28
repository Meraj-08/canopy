"""Offline planning contracts. Nothing here grants permission or sends input.

A plan is a topologically ordered JSON array. Facts are predictions conditional on
Swift verifying each command against fresh native state. They are never evidence,
object handles, approval, or a reason to retry a possibly dispatched operation.
Swift owns drive mode, edit leases, live risk and DispatchCertainty handling.
Recovery strings describe planning options only. An element_ref corresponds
to the command's top-level element, never a persistent object identity.
"""

from __future__ import annotations

from dataclasses import dataclass
from enum import StrEnum
import re
from types import MappingProxyType
from typing import Mapping

from .commands import CommandKind as Kind
from .goal_check import APP_NAMES


class Fact(StrEnum):
    ACTIVE = "active_app"
    WINDOW = "observed_window"
    FOCUSED = "focused_field"
    EDITED = "edited_text"
    MAXIMIZED = "maximized_window"
    SCROLLED = "scrolled_window"
    VERIFIED = "verified_result"


class Risk(StrEnum):
    READ = "read_only"
    NAVIGATION = "navigation"
    EDIT = "local_edit"


class Parameter(StrEnum):
    APP = "app"
    TEXT = "text"
    REF = "element_ref"
    INT = "int"


class InvalidPlan(ValueError):
    """The proposed composition is outside the supported planning subset."""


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

    def __post_init__(self) -> None:
        object.__setattr__(self, "parameters", MappingProxyType(dict(self.parameters)))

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
               "frontmost_app", Risk.NAVIGATION, False, "reobserve"),
    Descriptor(Kind.INSPECT, {"app": Parameter.APP}, (Fact.ACTIVE,), (Fact.WINDOW,),
               "target_window", Risk.READ, False, "reobserve"),
    Descriptor(Kind.FOCUS, {"element_ref": Parameter.REF}, (Fact.WINDOW,),
               (Fact.WINDOW, Fact.FOCUSED),
               "focused_element", Risk.NAVIGATION, False, "reobserve"),
    Descriptor(Kind.TYPE, {"text": Parameter.TEXT}, (Fact.WINDOW, Fact.FOCUSED),
               (Fact.EDITED,),
               "text_changed", Risk.EDIT, False, "stop_and_review", (Kind.AX_SET,)),
    Descriptor(Kind.AX_SET, {"element_ref": Parameter.REF, "value": Parameter.TEXT},
               (Fact.WINDOW,), (Fact.EDITED,), "value_matches", Risk.EDIT, False,
               "stop_and_review", (Kind.TYPE,)),
    Descriptor(Kind.MAXIMIZE, {"target": Parameter.APP}, (Fact.ACTIVE, Fact.WINDOW),
               (Fact.MAXIMIZED,),
               "window_frame", Risk.NAVIGATION, True, "undo_if_recorded"),
    Descriptor(Kind.SCROLL, dict.fromkeys(("x", "y", "dx", "dy"), Parameter.INT),
               (Fact.WINDOW,), (Fact.SCROLLED,), "scroll_position", Risk.NAVIGATION,
               False, "reobserve"),
    Descriptor(Kind.NEW_DOCUMENT, {}, (Fact.ACTIVE,), (Fact.WINDOW, Fact.FOCUSED),
               "blank_document", Risk.EDIT, False, "stop_and_review"),
    Descriptor(Kind.VERIFY, {"expect": Parameter.TEXT}, (Fact.WINDOW,), (Fact.VERIFIED,),
               "bundle_or_unique_label", Risk.READ, False, "reobserve"),
)
_REGISTRY = {d.capability.value: d for d in _DESCRIPTORS}


def discover(*, available: set[Fact] | None = None, produces: Fact | None = None,
             risk: Risk | None = None) -> tuple[Descriptor, ...]:
    """Filter by hypothetical inputs, desired output and advisory risk."""
    return tuple(d for d in _DESCRIPTORS
                 if (available is None or available.issuperset(d.requires))
                 and (produces is None or produces in d.produces)
                 and (risk is None or risk == d.risk))


def describe(capability: str) -> Descriptor:
    if not isinstance(capability, str) or capability not in _REGISTRY:
        raise InvalidPlan("unsupported capability")
    return _REGISTRY[capability]


# Known launcher names only. Availability is checked by Swift.
_APPS = frozenset(name.lower() for name in APP_NAMES.values())


def _valid(kind: Parameter, value: object, *, edit: bool) -> bool:
    if kind == Parameter.REF:
        return type(value) is int and 0 < value <= 2**31 - 1
    if kind == Parameter.INT:
        return type(value) is int and -(2**31) <= value < 2**31
    if not isinstance(value, str) or not value.strip() or len(value) > 4096:
        return False
    if kind == Parameter.APP:
        return value.lower() in _APPS
    if edit:
        # Literal line breaks, tabs and Unicode joiners are valid edit content.
        return all(char.isprintable() or char in "\n\r\t\u200c\u200d" for char in value)
    return value.isprintable()


def validate_parameters(capability: str, parameters: dict) -> Descriptor:
    descriptor = describe(capability)
    if not isinstance(parameters, dict) or parameters.keys() != descriptor.parameters.keys():
        raise InvalidPlan("unexpected or missing parameter")
    for name, kind in descriptor.parameters.items():
        edit = (descriptor.capability, name) in ((Kind.TYPE, "text"), (Kind.AX_SET, "value"))
        if not _valid(kind, parameters[name], edit=edit):
            raise InvalidPlan(f"invalid {name}")
    if descriptor.capability == Kind.SCROLL and (
        parameters["dx"] != 0 or not 1 <= abs(parameters["dy"]) <= 4000
    ):
        raise InvalidPlan("expected a bounded vertical scroll")
    return descriptor


def _identifier(value: object) -> bool:
    return isinstance(value, str) and bool(re.fullmatch(r"[A-Za-z0-9_.:-]{1,128}", value))


def validate_plan(steps: list[dict]) -> tuple[Descriptor, ...]:
    """Check declared ancestry and freshness in proposed order, without dispatch."""
    if not isinstance(steps, list) or not 1 <= len(steps) <= 128:
        raise InvalidPlan("expected 1..128 steps")
    ancestors: dict[str, set[str]] = {}
    producers: dict[Fact, str] = {}
    active_app = None
    last_mutation = None
    result = []
    for step in steps:
        if not isinstance(step, dict) or step.keys() != {
            "cmd_id", "capability", "parameters", "depends_on"
        }:
            raise InvalidPlan("invalid step fields")
        cmd_id, deps = step["cmd_id"], step["depends_on"]
        if not _identifier(cmd_id) or cmd_id in ancestors:
            raise InvalidPlan("invalid or duplicate cmd_id")
        if (not isinstance(deps, list) or len(deps) > len(ancestors)
                or any(not _identifier(dep) or dep not in ancestors for dep in deps)
                or len(set(deps)) != len(deps)):
            raise InvalidPlan("dependencies must be distinct earlier cmd_ids")
        parents = set(deps)
        for dep in deps:
            parents.update(ancestors[dep])
        ancestors[cmd_id] = parents
        params = step["parameters"]
        descriptor = validate_parameters(step["capability"], params)
        # One active desktop. A later operation must be ordered after the
        # most recent mutation, even if it only requires the same app.
        if last_mutation is not None and last_mutation not in parents:
            raise InvalidPlan("missing dependency on previous mutation")
        if descriptor.risk != Risk.READ:
            last_mutation = cmd_id
        for fact in descriptor.requires:
            if producers.get(fact) not in parents:
                raise InvalidPlan(f"missing dependency for {fact}")
        kind = descriptor.capability
        if kind == Kind.OPEN:
            active_app = params["target"].lower()
            producers.clear()
        elif kind in (Kind.INSPECT, Kind.MAXIMIZE):
            if params.get("app", params.get("target")).lower() != active_app:
                raise InvalidPlan("target differs from active app")
        elif kind == Kind.NEW_DOCUMENT and active_app != "textedit":
            raise InvalidPlan("new_document requires TextEdit")

        # Inspection and verification can refresh AX references. Keep only
        # the active app across steps, plus this step's predicted outputs.
        if kind != Kind.OPEN:
            producers = {Fact.ACTIVE: producers[Fact.ACTIVE]}
        producers.update(dict.fromkeys(descriptor.produces, cmd_id))
        result.append(descriptor)
    return tuple(result)
