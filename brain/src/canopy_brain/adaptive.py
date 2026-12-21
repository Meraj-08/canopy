"""Constrained lessons over fresh, visible accessibility controls."""
from __future__ import annotations

from dataclasses import dataclass
import re

APPS = {
    "finder": ("com.apple.finder", {"sidebar", "toolbar", "preview"}),
    "preview": ("com.apple.Preview", {"sidebar", "toolbar", "inspector"}),
    "safari": ("com.apple.Safari", {"sidebar", "toolbar"}),
    "textedit": ("com.apple.TextEdit", {"toolbar", "ruler"}),
}
PREFIX = re.compile(r"(?:actually,? )?(?:please )?(?:teach me(?: (?:how )?to)?|show me how to|walk me through|guide me through)\b", re.I)
GOAL = re.compile(
    r"(show|hide|open|close|display|showing|hiding|opening|closing) (?:the )?"
    r"(sidebar|side bar|toolbar|tool bar|inspector|preview|ruler|sidebar and (?:the )?toolbar|toolbar and (?:the )?sidebar)"
    r"(?: (?:in|on) (finder|preview|safari|textedit))?", re.I)
ADDRESS = re.compile(r"^(?:pip|canopy)[,.:! ]+", re.I)


def clean(text: str) -> str:
    return ADDRESS.sub("", " ".join(text.split())).rstrip(".!?")


@dataclass(frozen=True)
class Goal:
    app: str
    workflow: str

    @property
    def pairs(self) -> tuple[tuple[str, str], ...]:
        if self.workflow == "show_workspace":
            return (("Show Toolbar", "Hide Toolbar"), ("Show Sidebar", "Hide Sidebar"))
        action, feature = self.workflow.split("_")
        inverse = "hide" if action == "show" else "show"
        return ((f"{action.title()} {feature.title()}", f"{inverse.title()} {feature.title()}"),)


def permits(app: str, target: str, expected: str) -> bool:
    """Only concrete inverse pairs can reach a signed, reviewed press."""
    return any(bundle == app and (target, expected) == Goal(bundle, f"{action}_{feature}").pairs[0]
               for bundle, features in APPS.values() for feature in features for action in ("show", "hide"))


def parse(text: str, current_app: str | None) -> Goal | None:
    phrase = clean(text)
    prefix = PREFIX.match(phrase)
    if not prefix:
        return None
    match = GOAL.fullmatch(phrase[prefix.end():].strip().lower())
    if not match:
        return None
    action, feature, name = match.groups()
    action = "hide" if action in ("hide", "hiding", "close", "closing") else "show"
    app = APPS[name][0] if name else current_app
    for bundle, supported in APPS.values():
        if bundle != app:
            continue
        if " and " in feature:
            if action == "show" and {"sidebar", "toolbar"} <= supported:
                return Goal(bundle, "show_workspace")
        elif feature.replace(" ", "") in supported:
            return Goal(bundle, action + "_" + feature.replace(" ", ""))
    return None
