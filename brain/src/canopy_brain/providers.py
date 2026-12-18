"""Model-agnostic streaming provider adapters, SmartModelRouter, and BudgetGuard.

Supports OpenAI Responses, Anthropic Messages, Google Gemini, OpenRouter, Ollama,
LM Studio, vLLM, any OpenAI-compatible endpoint, and deterministic Fake scripts —
with automatic circuit-breaker failover and live USD/token spend caps.
"""

from __future__ import annotations

import base64
import json
import os
import time
from dataclasses import dataclass, field
from typing import Any, AsyncIterator

import httpx


@dataclass(slots=True, frozen=True)
class ProviderSpec:
    vendor: str
    model: str
    base_url: str | None = None
    key_env: str | None = None

    @property
    def full_name(self) -> str:
        return f"{self.vendor}:{self.model}"


DEFAULT_KEY_ENVS: dict[str, str] = {
    "openai": "OPENAI_API_KEY",
    "anthropic": "ANTHROPIC_API_KEY",
    "gemini": "GEMINI_API_KEY",
    "openrouter": "OPENROUTER_API_KEY",
}

DEFAULT_BASE_URLS: dict[str, str] = {
    "openai": "https://api.openai.com/v1",
    "anthropic": "https://api.anthropic.com/v1",
    "gemini": "https://generativelanguage.googleapis.com/v1beta",
    "openrouter": "https://openrouter.ai/api/v1",
    "ollama": "http://127.0.0.1:11434/v1",
    "lmstudio": "http://127.0.0.1:1234/v1",
    "vllm": "http://127.0.0.1:8000/v1",
}

# Approximate per-1M-token USD pricing for live budget estimation (0.0 for local/fake)
MODEL_PRICING_PER_1M: dict[str, tuple[float, float]] = {
    "openai": (2.50, 10.00),
    "anthropic": (3.00, 15.00),
    "gemini": (0.15, 0.60),
    "openrouter": (1.50, 6.00),
    "ollama": (0.0, 0.0),
    "lmstudio": (0.0, 0.0),
    "vllm": (0.0, 0.0),
    "fake": (0.0, 0.0),
}


def parse_provider_spec(spec: str, *, key_env: str | None = None, base_url: str | None = None) -> ProviderSpec:
    if ":" not in spec:
        raise ValueError(f"Provider spec must be 'vendor:model', got {spec!r}")
    vendor, model = spec.split(":", 1)
    vendor = vendor.strip().lower()
    model = model.strip()
    if not vendor or not model:
        raise ValueError(f"Invalid provider spec: {spec!r}")
    return ProviderSpec(
        vendor=vendor,
        model=model,
        base_url=base_url or DEFAULT_BASE_URLS.get(vendor),
        key_env=key_env or DEFAULT_KEY_ENVS.get(vendor),
    )


class BudgetExceededError(RuntimeError):
    pass


@dataclass(slots=True)
class BudgetGuard:
    """Tracks live session token & USD spend with hard caps (never silently burns a $100+ quota)."""

    max_usd: float = 2.00
    max_tokens: int = 500_000
    input_tokens: int = 0
    output_tokens: int = 0
    spent_usd: float = 0.0
    calls: int = 0

    def check_before_call(self) -> None:
        if self.spent_usd >= self.max_usd:
            raise BudgetExceededError(f"Session USD budget cap reached (${self.spent_usd:.4f} >= ${self.max_usd:.2f})")
        if (self.input_tokens + self.output_tokens) >= self.max_tokens:
            raise BudgetExceededError(f"Session token cap reached ({self.input_tokens + self.output_tokens} >= {self.max_tokens})")

    def record(self, vendor: str, in_tok: int, out_tok: int) -> None:
        self.calls += 1
        self.input_tokens += max(0, in_tok)
        self.output_tokens += max(0, out_tok)
        in_rate, out_rate = MODEL_PRICING_PER_1M.get(vendor, (1.0, 4.0))
        self.spent_usd += (in_tok * in_rate + out_tok * out_rate) / 1_000_000.0

    def report(self) -> dict[str, Any]:
        return {
            "calls": self.calls,
            "input_tokens": self.input_tokens,
            "output_tokens": self.output_tokens,
            "spent_usd": round(self.spent_usd, 6),
            "max_usd": self.max_usd,
            "remaining_usd": round(max(0.0, self.max_usd - self.spent_usd), 6),
        }


@dataclass(slots=True)
class ModelResponse:
    provider: str
    lines: list[str]
    input_tokens: int = 0
    output_tokens: int = 0
    latency_ms: float = 0.0


CANOPY_PLANNER_SYSTEM_PROMPT = """You are Canopy, a high-speed verified desktop & voice agent.
Write ONE command per line using Canopy's command grammar so each line executes as it streams:
- Pointer/AX: click #N | ax_press #N | focus #N | ax_set #N "text" | click X Y | double X Y | drag #N PERCENT | scroll X Y DX DY | point "description"
- Use drag only for a unique, currently observed AXSlider labeled Zoom, Magnification, Text Size, Icon Size, Font Size or Thumbnail Size. PERCENT is an integer from 0 to 100. General drag-and-drop is unsupported.
- Keyboard: type "text" | press KEY[+KEY]
- Windows: open "App" | minimize "App" | maximize "App" | move_window "App" left|right|center|top left|top right|bottom left|bottom right | undo
- Annotations (for Guide/teaching): box #N "label" | circle #N | arrow #N "label" | step 1 #N "label" | card #N "text" | answer "markdown" | clear
- Verification & speech: verify "expected state" | say "short reply" | done "summary"
Prefer semantic AX element refs (#N) over raw pixel coordinates whenever available.
Never invent credentials, never bypass confirmations, and finish with done "summary"."""


class BaseAdapter:
    def __init__(self, spec: ProviderSpec) -> None:
        self.spec = spec

    def api_key(self) -> str | None:
        if not self.spec.key_env:
            return None
        return os.environ.get(self.spec.key_env)

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> AsyncIterator[str]:
        raise NotImplementedError


class FakeAdapter(BaseAdapter):
    """Deterministic offline provider for demos, CI, and zero-key onboarding."""

    SCRIPTS: dict[str, list[str]] = {
        "demo": [
            'say "Checking the screen and highlighting the target."',
            'box 120 80 260 44 "Search field" color=cyan @search',
            'step 1 120 80 "Click search" color=green @step1',
            'done "Demo dry-run completed with zero side effects."',
        ],
        "directory": [
            'ax_set #1 "Jev"',
            "ax_press #2",
            'verify "Results for Jev"',
            'say "Found Jev in Directory."',
            'done "Searched Directory for Jev"',
        ],
        "guide": [
            'circle #1 "Click here" color=blue keep @hint1',
            'answer "Click the highlighted button to toggle Dark Mode."',
            'done "Guided user to Dark Mode toggle"',
        ],
    }

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> AsyncIterator[str]:
        script = self.SCRIPTS.get(self.spec.model)
        if script is None:
            script = [
                f'say "Planning: {prompt[:60]}"',
                f'done "Simulated completion for: {prompt[:80]}"',
            ]
        for line in script:
            yield line


class OpenAICompatibleAdapter(BaseAdapter):
    """Thin SSE streaming adapter for OpenAI, OpenRouter, Ollama, LM Studio, and vLLM."""

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> AsyncIterator[str]:
        url = f"{(self.spec.base_url or '').rstrip('/')}/chat/completions"
        headers: dict[str, str] = {"Content-Type": "application/json"}
        if key := self.api_key():
            headers["Authorization"] = f"Bearer {key}"

        user_content: Any
        if frame_jpeg:
            b64 = base64.b64encode(frame_jpeg).decode("ascii")
            user_content = [
                {"type": "text", "text": prompt},
                {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{b64}"}},
            ]
        else:
            user_content = prompt

        payload = {
            "model": self.spec.model,
            "stream": True,
            "temperature": 0.0,
            "max_tokens": 512,
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user_content},
            ],
        }
        buf = ""
        async with httpx.AsyncClient(timeout=45.0) as client:
            async with client.stream("POST", url, headers=headers, json=payload) as resp:
                resp.raise_for_status()
                async for raw_line in resp.aiter_lines():
                    if not raw_line.startswith("data:"):
                        continue
                    data = raw_line[5:].strip()
                    if data == "[DONE]":
                        break
                    chunk = json.loads(data)
                    delta = (chunk.get("choices") or [{}])[0].get("delta", {}).get("content", "")
                    if not isinstance(delta, str) or not delta:
                        continue
                    buf += delta
                    while "\n" in buf:
                        line, buf = buf.split("\n", 1)
                        if line.strip():
                            yield line.strip()
        if buf.strip():
            yield buf.strip()


class AnthropicAdapter(BaseAdapter):
    """Thin SSE streaming adapter for Anthropic Messages API."""

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> AsyncIterator[str]:
        key = self.api_key()
        if not key:
            raise RuntimeError("Missing ANTHROPIC_API_KEY")
        url = f"{(self.spec.base_url or 'https://api.anthropic.com/v1').rstrip('/')}/messages"
        headers = {
            "x-api-key": key,
            "anthropic-version": "2023-06-01",
            "content-type": "application/json",
        }
        content: list[dict[str, Any]] = []
        if frame_jpeg:
            content.append(
                {
                    "type": "image",
                    "source": {
                        "type": "base64",
                        "media_type": "image/jpeg",
                        "data": base64.b64encode(frame_jpeg).decode("ascii"),
                    },
                }
            )
        content.append({"type": "text", "text": prompt})
        payload = {
            "model": self.spec.model,
            "max_tokens": 512,
            "temperature": 0.0,
            "stream": True,
            "system": system,
            "messages": [{"role": "user", "content": content}],
        }
        buf = ""
        async with httpx.AsyncClient(timeout=45.0) as client:
            async with client.stream("POST", url, headers=headers, json=payload) as resp:
                resp.raise_for_status()
                async for raw_line in resp.aiter_lines():
                    if not raw_line.startswith("data:"):
                        continue
                    event = json.loads(raw_line[5:].strip())
                    if event.get("type") == "content_block_delta":
                        delta = event.get("delta", {}).get("text", "")
                        if delta:
                            buf += delta
                            while "\n" in buf:
                                line, buf = buf.split("\n", 1)
                                if line.strip():
                                    yield line.strip()
        if buf.strip():
            yield buf.strip()


class GeminiAdapter(BaseAdapter):
    """Thin SSE streaming adapter for Google Gemini API."""

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> AsyncIterator[str]:
        key = self.api_key()
        if not key:
            raise RuntimeError("Missing GEMINI_API_KEY")
        base = (self.spec.base_url or "https://generativelanguage.googleapis.com/v1beta").rstrip("/")
        url = f"{base}/models/{self.spec.model}:streamGenerateContent?alt=sse"
        parts: list[dict[str, Any]] = [{"text": prompt}]
        if frame_jpeg:
            parts.append(
                {
                    "inline_data": {
                        "mime_type": "image/jpeg",
                        "data": base64.b64encode(frame_jpeg).decode("ascii"),
                    }
                }
            )
        payload = {
            "system_instruction": {"parts": [{"text": system}]},
            "contents": [{"role": "user", "parts": parts}],
            "generationConfig": {"temperature": 0.0, "maxOutputTokens": 512},
        }
        buf = ""
        async with httpx.AsyncClient(timeout=45.0) as client:
            async with client.stream("POST", url, headers={"x-goog-api-key": key}, json=payload) as resp:
                resp.raise_for_status()
                async for raw_line in resp.aiter_lines():
                    if not raw_line.startswith("data:"):
                        continue
                    chunk = json.loads(raw_line[5:].strip())
                    cands = chunk.get("candidates", [])
                    if not cands:
                        continue
                    for part in cands[0].get("content", {}).get("parts", []):
                        delta = part.get("text", "")
                        if delta:
                            buf += delta
                            while "\n" in buf:
                                line, buf = buf.split("\n", 1)
                                if line.strip():
                                    yield line.strip()
        if buf.strip():
            yield buf.strip()


def build_adapter(spec: ProviderSpec) -> BaseAdapter:
    if spec.vendor == "fake":
        return FakeAdapter(spec)
    if spec.vendor == "anthropic":
        return AnthropicAdapter(spec)
    if spec.vendor == "gemini":
        return GeminiAdapter(spec)
    return OpenAICompatibleAdapter(spec)


@dataclass(slots=True)
class _CircuitState:
    failures: int = 0
    open_until: float = 0.0


class ModelRouter:
    """Routes planner calls across an ordered fallback chain with circuit breakers and BudgetGuard."""

    def __init__(
        self,
        specs: list[ProviderSpec],
        *,
        budget: BudgetGuard | None = None,
        failure_threshold: int = 2,
        cooldown_s: float = 30.0,
    ) -> None:
        if not specs:
            raise ValueError("ModelRouter requires at least one ProviderSpec")
        self.specs = specs
        self.adapters = [build_adapter(s) for s in specs]
        self.budget = budget or BudgetGuard()
        self.failure_threshold = failure_threshold
        self.cooldown_s = cooldown_s
        self._circuits: dict[str, _CircuitState] = {s.full_name: _CircuitState() for s in specs}

    def _is_open(self, name: str, now: float) -> bool:
        st = self._circuits[name]
        return st.open_until > now

    async def stream_plan(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> tuple[str, list[str], float]:
        """Stream lines from the first healthy provider, automatically failing over on error."""
        self.budget.check_before_call()
        now = time.monotonic()
        last_err: Exception | None = None

        for adapter in self.adapters:
            name = adapter.spec.full_name
            if self._is_open(name, now):
                continue
            t0 = time.perf_counter()
            lines: list[str] = []
            try:
                async for line in adapter.stream_lines(prompt=prompt, system=system, frame_jpeg=frame_jpeg):
                    lines.append(line)
                if not lines:
                    raise RuntimeError("Provider returned no command")
                latency_ms = (time.perf_counter() - t0) * 1000.0
                self._circuits[name] = _CircuitState()  # reset on success
                est_in = max(1, (len(prompt) + len(system)) // 4) + (256 if frame_jpeg else 0)
                est_out = max(1, sum(len(l) for l in lines) // 4)
                self.budget.record(adapter.spec.vendor, est_in, est_out)
                return name, lines, latency_ms
            except Exception as exc:  # noqa: BLE001
                last_err = exc
                st = self._circuits[name]
                st.failures += 1
                if st.failures >= self.failure_threshold:
                    st.open_until = time.monotonic() + self.cooldown_s

        raise RuntimeError(f"No available planner ({type(last_err).__name__})") from None
