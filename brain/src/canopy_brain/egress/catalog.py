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
    input_usd_per_1m: float
    output_usd_per_1m: float
    notes: str


MODEL_CATALOG: tuple[ModelEntry, ...] = (
    # Standard text rates: https://ai.google.dev/gemini-api/docs/models/gemini-3.5-flash-lite#pricing
    ModelEntry("gemini:gemini-3.5-flash-lite", "gemini", False, False, False, False, 0.30, 2.50, "Written hints"),
    ModelEntry("gemini:gemini-2.5-flash", "gemini", True, False, False, False, 0.15, 0.60, "Fastest low-cost vision planner"),
    ModelEntry("gemini-live:gemini-2.5-flash", "gemini", True, True, False, False, 0.30, 1.20, "Native bidirectional audio+video Live mode"),
    ModelEntry("gemini-computer-use:gemini-2.5-computer-use", "gemini", True, False, True, False, 0.30, 1.20, "Dedicated computer-use grounding"),
    ModelEntry("anthropic:claude-sonnet-4-20250514", "anthropic", True, False, True, False, 3.00, 15.00, "High-accuracy multi-step reasoning"),
    ModelEntry("openai:gpt-5", "openai", True, False, True, False, 2.50, 10.00, "Strong general vision + tool planner"),
    ModelEntry("openai-realtime:gpt-4o-realtime-preview", "openai", True, True, False, False, 5.00, 20.00, "Low-latency OpenAI Realtime voice"),
    ModelEntry("openrouter:anthropic/claude-sonnet-4", "openrouter", True, False, False, False, 3.00, 15.00, "Unified OpenRouter gateway"),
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
