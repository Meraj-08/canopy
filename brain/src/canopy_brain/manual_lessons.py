"""Manual-only Guide packs. Observations are cues and evidence, never input."""
from dataclasses import dataclass
import math
import re

from . import adaptive

SLIDE_APPS = {"powerpoint": "com.microsoft.Powerpoint", "keynote": "com.apple.iWork.Keynote"}
FORM_APPS = {"com.apple.Safari", "com.google.Chrome"}


@dataclass(frozen=True)
class Pack:
    app: str
    workflow: str

    def read(self, elements):
        if self.workflow == "form_field":
            field = unique(elements, "AXTextField")
            return (3 if field.focused else 0, field)

        editor = [el for el in elements if el.label == "Text Box" and el.role == "AXTextArea"]
        if any(el.focused for el in editor):
            return 3, unique(editor, "AXTextArea", "Text Box")
        text_box = [el for el in elements if el.label == "Text Box" and el.role == "AXButton"]
        if text_box:
            return 1, unique(text_box, "AXButton", "Text Box")
        # Keynote's Text toolbar button inserts a box directly.
        if self.app == SLIDE_APPS["keynote"]:
            return 1, unique(elements, "AXButton", "Text")
        return 0, unique(elements, ("AXButton", "AXTab", "AXRadioButton"), "Insert")

    def cue(self, step):
        if self.workflow == "form_field":
            return ("The field has focus. Read its label, help text, and any example before deciding what to enter."
                    if step == 3 else "Click the labeled field. I’ll check where focus lands.")
        if step == 3:
            return "The text box has focus. You can type your slide text now."
        if step == 0:
            return "Open Insert. I’ll look for Text Box."
        return ("Click Text to add a box to the slide." if self.app == SLIDE_APPS["keynote"]
                else "Click Text Box and place it on the slide.")

    def advances(self, before, after):
        return (before, after) in (
            {(0, 3)} if self.workflow == "form_field" else {(0, 1), (1, 3)}
        )


def unique(elements, role, label=None):
    roles = (role,) if isinstance(role, str) else role
    matches = [el for el in elements if (el.role in roles if label is None else el.label == label)]
    if len(matches) == 1:
        el = matches[0]
        if (el.role in roles and el.label.strip() and el.ref > 0 and el.enabled and not el.ambiguous and not el.secure
                and all(math.isfinite(n) for n in el.frame) and el.frame[2] > 0 and el.frame[3] > 0):
            return el
    raise ValueError("No unique usable lesson control")


def parse(text: str, app: str | None) -> Pack | None:
    phrase = adaptive.clean(text)
    prefix = adaptive.PREFIX.match(phrase)
    if not prefix:
        return None
    goal = phrase[prefix.end():].strip().lower()
    slide = re.fullmatch(r"(?:add|insert|adding|inserting) (?:a )?text box(?: to (?:a|the) slide)?"
                         r"(?: in (powerpoint|keynote))?", goal)
    if slide and app in SLIDE_APPS.values() and (not slide[1] or SLIDE_APPS[slide[1]] == app):
        return Pack(app, "slide_text_box")
    if app in FORM_APPS and re.fullmatch(r"(?:(?:understand|inspect|using|understanding|use) )?"
                                         r"(?:an? |the |this )?(?:unfamiliar )?form field", goal):
        return Pack(app, "form_field")
    return None
