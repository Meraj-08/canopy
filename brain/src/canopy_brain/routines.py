"""Self-healing parameterized routines with live AX binding and automatic planner handoff.

Combines Canopy's safe `{{input}}` parameterization (rejecting newline/command injection)
with Freefall's live AX element binding AND adds fuzzy self-healing resolution so renamed
or moved buttons still resolve safely — or seamlessly hand off to the visual planner.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from difflib import SequenceMatcher
from typing import Any

from .commands import Command, parse_command
from .protocol import AXElement

PLACEHOLDER = "{{input}}"


@dataclass(slots=True, frozen=True)
class RoutineStep:
    action: str  # "press", "focus", "type", "plan", "verify"
    role: str = ""
    label: str = ""
    text: str = ""


@dataclass(slots=True)
class Routine:
    name: str
    target_app: str
    request_template: str
    steps: list[RoutineStep] = field(default_factory=list)


@dataclass(slots=True)
class RoutineResolution:
    commands: list[Command]
    needs_planner_handoff: bool = False
    handoff_reason: str | None = None
    healed_bindings: list[str] = field(default_factory=list)


def _sanitize_param(value: str) -> str:
    if "\n" in value or "\r" in value or PLACEHOLDER in value:
        raise ValueError("Routine parameter cannot contain newlines or nested placeholders")
    if len(value) > 512:
        raise ValueError("Routine parameter exceeds 512 characters")
    return value


def _fuzzy_match_element(role: str, label: str, elements: list[AXElement]) -> tuple[AXElement | None, bool]:
    """Return (matched_element, was_fuzzy_healed). Rejects ambiguous ties."""
    target_role = role.lower()
    target_label = label.lower().strip()

    # Exact match first
    exact = [
        el
        for el in elements
        if (not target_role or el.role.lower() == target_role)
        and el.label.lower().strip() == target_label
        and not el.secure
    ]
    if len(exact) == 1:
        return exact[0], False
    if len(exact) > 1:
        return None, False  # Ambiguous exact match — refuse blindly guessing

    # Fuzzy self-healing match (handles minor renames like "Search" -> "Search Contacts")
    scored: list[tuple[float, AXElement]] = []
    for el in elements:
        if el.secure or not el.enabled:
            continue
        if target_role and el.role.lower() != target_role:
            continue
        el_lbl = el.label.lower().strip()
        if not el_lbl:
            continue
        ratio = SequenceMatcher(None, target_label, el_lbl).ratio()
        if target_label in el_lbl:
            ratio = max(ratio, 0.86)
        if ratio >= 0.78:
            scored.append((ratio, el))

    if not scored:
        return None, False
    scored.sort(key=lambda pair: pair[0], reverse=True)
    if len(scored) > 1 and (scored[0][0] - scored[1][0]) < 0.08:
        return None, False  # Ambiguous fuzzy match
    return scored[0][1], True


class RoutineEngine:
    """Stores, matches, resolves, and self-heals parameterized desktop routines."""

    def __init__(self, max_routines: int = 40) -> None:
        self.max_routines = max_routines
        self._routines: dict[str, Routine] = {}

    def register(self, routine: Routine) -> None:
        key = routine.name.strip().lower()
        if key not in self._routines and len(self._routines) >= self.max_routines:
            raise ValueError(f"Routine library limit reached ({self.max_routines})")
        self._routines[key] = routine

    def get(self, name: str) -> Routine | None:
        return self._routines.get(name.strip().lower())

    def list_names(self) -> list[str]:
        return [r.name for r in self._routines.values()]

    def resolve(
        self,
        routine: Routine,
        *,
        elements: list[AXElement],
        param: str = "",
    ) -> RoutineResolution:
        safe_param = _sanitize_param(param) if param else ""
        commands: list[Command] = []
        healed: list[str] = []

        for step in routine.steps:
            if step.action == "plan":
                return RoutineResolution(
                    commands=commands,
                    needs_planner_handoff=True,
                    handoff_reason="explicit_plan_handoff",
                    healed_bindings=healed,
                )
            if step.action == "verify":
                expect = step.text.replace(PLACEHOLDER, safe_param)
                cmd = parse_command(f'verify "{expect}"')
                if cmd:
                    commands.append(cmd)
                continue

            el, was_healed = _fuzzy_match_element(step.role, step.label, elements)
            if el is None:
                return RoutineResolution(
                    commands=commands,
                    needs_planner_handoff=True,
                    handoff_reason=f"control_not_found:{step.role}:{step.label}",
                    healed_bindings=healed,
                )
            if was_healed:
                healed.append(f"{step.label} -> #{el.ref} ({el.label})")

            if step.action == "press":
                cmd = parse_command(f"ax_press #{el.ref}")
            elif step.action == "focus":
                cmd = parse_command(f"focus #{el.ref}")
            elif step.action == "type":
                val = step.text.replace(PLACEHOLDER, safe_param)
                # Backslashes first, or a path such as C:\\new is read as a line break.
                escaped = val.replace("\\", "\\\\").replace('"', '\\"')
                cmd = parse_command(f'ax_set #{el.ref} "{escaped}"')
            else:
                raise ValueError(f"Unsupported routine step action: {step.action!r}")
            if cmd:
                commands.append(cmd)

        return RoutineResolution(commands=commands, needs_planner_handoff=False, healed_bindings=healed)
