"""Give the local review UI a finite command ID without exposing recognition text."""

from __future__ import annotations

import re

from .utterance import VoiceContext, VoiceIntent

# Only fixed, useful desktop commands. An ID contains no recognized names or text.
_APPS = {
    "calculator": "open_calculator", "calc": "open_calculator",
    "finder": "open_finder", "notes": "open_notes", "preview": "open_preview",
    "safari": "open_safari", "textedit": "open_textedit", "text edit": "open_textedit",
}
_ADDRESSED_COMMAND = re.compile(
    r"(?:(?:hey|ok|okay) +)?canopy(?: *, *| +)(?:please +)?"
    r"(?:(?:open|launch) +(?P<app>[a-z]+(?: +[a-z]+)?)|(?:scroll|page) +(?P<direction>up|down))[.!]?",
    re.IGNORECASE | re.ASCII,
)


def reviewable_command(text: str, context: VoiceContext, intent: VoiceIntent) -> str | None:
    """Offer a draft only when confidence was the rejection and the grammar is exact."""
    if (intent.reason != "low_confidence" or intent.language != "en" or context.active_goal
            or context.dictating or context.lesson_active or context.bystander):
        return None
    match = _ADDRESSED_COMMAND.fullmatch(text.strip(" "))
    if not match:
        return None
    if direction := match["direction"]:
        return "scroll_" + direction.lower()
    return _APPS.get(" ".join(match["app"].lower().split()))
