"""Standard API rates in USD per million tokens, not subscription or gateway rates."""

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
    source: str
    checked: str = "2026-12-22"
    cache_read: float | None = None
    cache_write: float | None = None  # default TTL, Anthropic 5m or OpenAI 30m
    # Above this many total input tokens, replace all four rates for the whole request.
    long_context: tuple[int, float, float, float, float] | None = None


GEMINI_WRITTEN = "gemini:gemini-3.5-flash-lite"
CLAUDE_PLANNER = "anthropic:claude-sonnet-5-6"
OPENAI_PLANNER = "openai:gpt-6.2-sol"
OPENAI_DECIDER = "openai:gpt-6-luna"
LOCAL_PLANNER = "ollama:qwen3-vl:8b"
CLAUDE_PRICES = "https://platform.claude.com/docs/en/about-claude/pricing"
CLAUDE_IDS = "https://platform.claude.com/docs/en/about-claude/models/overview"
OPENAI_MODELS = "https://developers.openai.com/api/docs/models/"

DEEPSEEK_PRICES = "https://api-docs.deepseek.com/quick_start/pricing/"

MODEL_CATALOG = (
    # Reserve at peak rates. Do not assume a cache hit or an off-peak discount.
    ModelEntry("deepseek:deepseek-flash", "deepseek", True, False, False, False, 0.30, 1.20,
               "Peak rates", DEEPSEEK_PRICES, checked="2026-12-24", cache_read=0.006),
    ModelEntry("deepseek:deepseek-v4-pro", "deepseek", False, False, False, False, 1.32, 3.96,
               "Text only, peak rates", DEEPSEEK_PRICES, checked="2026-12-24", cache_read=0.044),
    ModelEntry(GEMINI_WRITTEN, "gemini", True, False, False, False, 0.30, 2.50,
               "Written hints and vision planning",
               "https://ai.google.dev/gemini-api/docs/models/gemini-3.5-flash-lite#pricing", cache_read=0.03),
    ModelEntry("gemini:gemini-4-carbon", "gemini", True, False, False, False, 4, 20,
               "Vision and reasoning", "https://ai.google.dev/gemini-api/docs/models/gemini-4-carbon#pricing",
               cache_read=0.20),
    ModelEntry(CLAUDE_PLANNER, "anthropic", True, False, True, False, 2, 10,
               "Vision planner", CLAUDE_PRICES, cache_read=0.10, cache_write=2.50),
    ModelEntry("anthropic:claude-opus-5-6", "anthropic", True, False, True, False, 4, 20,
               "Vision planner", CLAUDE_PRICES, cache_read=0.20, cache_write=5),
    ModelEntry("anthropic:claude-haiku-5-5", "anthropic", True, False, False, False, 0.10, 0.50,
               "Short tasks", CLAUDE_PRICES, cache_read=0.01, cache_write=0.125,
               long_context=(100_000, 0.50, 2.50, 0.05, 0.625)),
    ModelEntry(OPENAI_PLANNER, "openai", True, False, True, False, 2, 10,
               "Vision planner", OPENAI_MODELS + "gpt-6.2-sol", cache_read=0.10, cache_write=2.50,
               long_context=(272_000, 4, 15, 0.20, 5)),
    ModelEntry("openai:gpt-6.3-astra", "openai", True, False, True, False, 8, 40,
               "Vision planner", OPENAI_MODELS + "gpt-6.3-astra", cache_read=0.40, cache_write=10,
               long_context=(272_000, 16, 60, 0.80, 20)),
    ModelEntry("openai:gpt-6.1-terra", "openai", True, False, True, False, 1, 5,
               "Vision planner", OPENAI_MODELS + "gpt-6.1-terra", cache_read=0.05, cache_write=1.25,
               long_context=(272_000, 2, 7.50, 0.10, 2.50)),
    ModelEntry(OPENAI_DECIDER, "openai", True, False, False, False, 0.10, 0.50,
               "Planner, standard text output", OPENAI_MODELS + "gpt-6-luna",
               cache_read=0.01, cache_write=0.125, long_context=(272_000, 0.20, 0.75, 0.02, 0.25)),
    # The opt-in live view uses this with written replies only. See LIVE_RATE.
    ModelEntry("openai-realtime:gpt-realtime-2.1", "openai", True, True, False, False, 4, 24,
               "Live view only. Text rates only. Audio input/cache/output $32/$0.40/$64, "
               "image input/cache $5/$0.50 per million.", OPENAI_MODELS + "gpt-realtime-2.1", cache_read=0.40),
    ModelEntry(LOCAL_PLANNER, "ollama", True, False, False, True, 0, 0,
               "On device", "https://ollama.com/library/qwen3-vl"),
    ModelEntry("lmstudio:qwen/qwen3-vl-8b", "lmstudio", True, False, False, True, 0, 0,
               "Use the loaded server identifier", "https://lmstudio.ai/models/qwen/qwen3-vl-8b"),
)

# Decisions has a distinct output rate. Never apply it to Chat Completions.
DECISIONS_RATE = ModelEntry(OPENAI_DECIDER, "openai", False, False, False, False, 0.10, 0,
                            "Decisions only", "https://developers.openai.com/api/docs/guides/decisions",
                            cache_read=0.01, cache_write=0.125, long_context=(272_000, 0.20, 0, 0.02, 0.25))

# Live view mixes text and window pictures and never sends or requests audio. Its usage report has one
# cached total, so every input token counts at the higher picture rate and a turn is never undercounted.
LIVE_RATE = ModelEntry("openai-realtime:gpt-realtime-2.1", "openai", True, True, False, False, 5, 24,
                       "Text and pictures in, text out", OPENAI_MODELS + "gpt-realtime-2.1",
                       checked="2026-12-26", cache_read=0.50)

# Exact saved IDs only. A provider-side redirect also requires explicit selection.
# Checked 2026-12-22. Local server names and subscription CLI IDs are independent.
UNAVAILABLE = {
    # https://ai.google.dev/gemini-api/docs/deprecations
    "gemini:gemini-2.5-flash", "gemini-live:gemini-2.5-flash",
    # https://platform.claude.com/docs/en/about-claude/model-deprecations
    "anthropic:claude-sonnet-4-20250514",
    # https://developers.openai.com/api/docs/deprecations
    "openai:gpt-5", "openai:gpt-5-2025-08-07", "openai:gpt-4o-realtime-preview",
    "openai-realtime:gpt-4o-realtime-preview",
}


def recommend_stack(*, privacy_mode: str = "balanced", budget_tier: str = "low") -> dict[str, str]:
    local = privacy_mode == "strict_local"
    chain = [LOCAL_PLANNER] if local else (
        [GEMINI_WRITTEN, LOCAL_PLANNER] if budget_tier == "low"
        else [CLAUDE_PLANNER, GEMINI_WRITTEN, OPENAI_PLANNER]
    )
    return {
        "planner_chain": ",".join(chain),
        "decider": "local",
        "live": "disabled",
        "estimated_monthly_cost": "$0 (100% on-device)" if local else "unknown",
    }
