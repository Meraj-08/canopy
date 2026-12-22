"""Curated multi-provider model catalog and smart stack recommender."""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(slots=True, frozen=True)
class ModelEntry:
    spec: str
    vendor: str
    vision: bool
    realtime: bool
    computer_use: bool
    local: bool
    input_usd_per_1m: float | None
    output_usd_per_1m: float | None
    notes: str


MODEL_CATALOG: tuple[ModelEntry, ...] = (
    # Standard USD per million text tokens, checked 2026-12-22. No gateway
    # or preview price is inferred from the underlying model family.
    # https://ai.google.dev/gemini-api/docs/models/gemini-3.5-flash-lite#pricing
    ModelEntry("gemini:gemini-3.5-flash-lite", "gemini", False, False, False, False, 0.30, 2.50, "Written hints"),
    # No matching Developer API rate at https://ai.google.dev/gemini-api/docs/pricing.
    ModelEntry("gemini:gemini-2.5-flash", "gemini", True, False, False, False, None, None, "Vision planner"),
    ModelEntry("gemini-live:gemini-2.5-flash", "gemini", True, True, False, False, None, None, "Native bidirectional audio+video Live mode"),
    ModelEntry("gemini-computer-use:gemini-2.5-computer-use", "gemini", True, False, True, False, None, None, "Dedicated computer-use grounding"),
    # https://platform.claude.com/docs/en/about-claude/pricing (Sonnet 4)
    ModelEntry("anthropic:claude-sonnet-4-20250514", "anthropic", True, False, True, False, 3.00, 15.00, "High-accuracy multi-step reasoning"),
    # https://developers.openai.com/api/docs/models/gpt-5
    ModelEntry("openai:gpt-5", "openai", True, False, True, False, 1.25, 10.00, "Strong general vision + tool planner"),
    # https://developers.openai.com/api/docs/models/gpt-4o-realtime-preview
    ModelEntry("openai-realtime:gpt-4o-realtime-preview", "openai", True, True, False, False, 5.00, 20.00, "Low-latency OpenAI Realtime voice"),
    ModelEntry("openrouter:anthropic/claude-sonnet-4", "openrouter", True, False, False, False, None, None, "Unified OpenRouter gateway"),
    ModelEntry("ollama:qwen2.5-vl", "ollama", True, False, False, True, 0.0, 0.0, "100% local private vision model"),
    ModelEntry("lmstudio:qwen2.5-vl-7b", "lmstudio", True, False, False, True, 0.0, 0.0, "100% local LM Studio vision model"),
)


def recommend_stack(*, privacy_mode: str = "balanced", budget_tier: str = "low") -> dict[str, str]:
    """Recommend planner fallback chain + decider + live backend for the user's constraints."""
    if privacy_mode == "strict_local":
        return {
            "planner_chain": "ollama:qwen2.5-vl,lmstudio:qwen2.5-vl-7b",
            "decider": "local",
            "live": "disabled",
            "estimated_monthly_cost": "$0 (100% on-device)",
        }
    if budget_tier == "low":
        return {
            "planner_chain": "gemini:gemini-2.5-flash,ollama:qwen2.5-vl",
            "decider": "local",
            "live": "gemini-live:gemini-2.5-flash",
            "estimated_monthly_cost": "unknown",
        }
    return {
        "planner_chain": "anthropic:claude-sonnet-4-20250514,gemini:gemini-2.5-flash,openai:gpt-5",
        "decider": "local",
        "live": "gemini-live:gemini-2.5-flash",
        "estimated_monthly_cost": "unknown",
    }
