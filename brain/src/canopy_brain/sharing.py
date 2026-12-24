"""The user's saved choice of what each company may receive from the screen.

Separate choices per company: names and text on screen, pictures, and app notes. Anything that is
missing, damaged, unknown or from an older app means off. A choice belongs to one
company only. It never moves to a backup or to a newly selected model.
"""

from __future__ import annotations

import json
from dataclasses import dataclass
from typing import Any

from .egress.policy import LOCAL_VENDORS

# Must match SharingCompany in Sources/CanopyBrainClient/SharingChoices.swift.
COMPANIES = {
    "openai": "openai", "openai-realtime": "openai", "codex-app-server": "openai", "codex-acp": "openai",
    "anthropic": "anthropic", "claude-code": "anthropic",
    "gemini": "google", "antigravity-acp": "google",
    "xai": "xai", "grok-acp": "xai",
    "openrouter": "openrouter",  # Its hosts vary, so no other company's choice applies.
}
COMPANY_NAMES = {"openai": "OpenAI", "anthropic": "Anthropic", "google": "Google", "xai": "xAI",
                 "openrouter": "OpenRouter"}
THIS_MAC = "this-mac"
# Controls whose names go with every request. All other names count as text on screen.
BASIC_ROLES = frozenset({"AXButton", "AXTextField", "AXTextArea", "AXSearchField"})


def vendor_of(provider: str | None) -> str:
    return (provider or "").partition(":")[0].strip().lower()


def is_local(vendor: str) -> bool:
    return vendor in LOCAL_VENDORS


@dataclass(frozen=True, slots=True)
class SharingChoices:
    """Companies the user turned on. Models on this Mac are not listed here."""

    text: frozenset[str] = frozenset()
    pictures: frozenset[str] = frozenset()
    notes: frozenset[str] = frozenset()

    @classmethod
    def from_wire(cls, raw: Any) -> SharingChoices:
        if not isinstance(raw, dict):
            return cls()

        def on(kind: str) -> frozenset[str]:
            return frozenset(company for company, choice in raw.items()
                             if company in COMPANY_NAMES and isinstance(choice, dict) and choice.get(kind) is True)

        return cls(on("text"), on("pictures"), on("notes"))

    def allows_text(self, vendor: str) -> bool:
        return is_local(vendor) or COMPANIES.get(vendor) in self.text

    def allows_pictures(self, vendor: str) -> bool:
        return is_local(vendor) or COMPANIES.get(vendor) in self.pictures

    def allows_notes(self, vendor: str) -> bool:
        return is_local(vendor) or COMPANIES.get(vendor) in self.notes


class ScreenPrompt(str):
    """A prompt whose plain value is always the version without names and text on screen.

    Code that does not know about sharing can therefore only send the smaller one.
    """

    shared: str | None

    def __new__(cls, basic: str, shared: str | None = None) -> ScreenPrompt:
        prompt = super().__new__(cls, basic)
        prompt.shared = shared
        return prompt


def prompt_for(prompt: str, text_allowed: bool) -> str:
    if text_allowed and isinstance(prompt, ScreenPrompt) and prompt.shared is not None:
        return prompt.shared
    return str(prompt)


def with_notes(prompt: str, notes: str) -> str:
    """Add notes to a planner prompt. Anything but a JSON object is an error, never a plain append."""
    facts = json.loads(prompt)
    if not isinstance(facts, dict) or "app_notes" in facts:
        raise ValueError("Unexpected planner prompt")
    return json.dumps(facts | {"app_notes": notes}, ensure_ascii=False, separators=(",", ":"))


def text_needed(vendor: str) -> str:
    company = COMPANY_NAMES.get(COMPANIES.get(vendor, ""), "your online model")
    return (f"Pip needs to send names and text on screen to {company} for this step. "
            "You can allow it in Settings, under Privacy.")


def pictures_needed(vendor: str) -> str:
    company = COMPANY_NAMES.get(COMPANIES.get(vendor, ""), "your online model")
    return f"Pictures of the window are not shared with {company}. You can allow it in Settings, under Privacy."
