"""Model-agnostic streaming provider adapters, SmartModelRouter, and BudgetGuard.

Supports OpenAI Responses, Anthropic Messages, Google Gemini, OpenRouter, Ollama,
LM Studio, vLLM, any OpenAI-compatible endpoint, and deterministic Fake scripts —
with automatic circuit-breaker failover and live USD/token spend caps.
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import json
import math
import os
import re
import time
from collections.abc import Awaitable, Callable
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, field
from typing import Any, AsyncIterator

import httpx

from .egress.policy import EgressPolicy, EgressViolation, LOCAL_VENDORS
from .provider_routes import Billing, Capability, RouteRequest, select_route
from . import subscription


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
    **dict.fromkeys(subscription.SUBSCRIPTION_ROUTES, (0.0, 0.0)),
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


class UnexpectedToolCallError(PermissionError):
    """Raised when a planner route attempts a nested desktop or MCP tool invocation."""


FORBIDDEN_PLANNER_TOOLS = frozenset({
    "canopy_observe",
    "canopy_run_task",
    "canopy_act",
    "canopy_decide",
    "canopy_draw",
    "canopy_undo",
    "canopy_privacy_audit",
    "canopy_budget",
    "canopy_set_mode",
    "canopy_stop",
    "tool_call",
    "function_call",
    "mcp_call",
})

_FORBIDDEN_TOOL_RE = re.compile(
    r"^(?:mcp(?:\.|__|:))?(?:canopy_(?:observe|run_task|act|decide|draw|undo|privacy_audit|budget|set_mode|stop)|tool_call|function_call|mcp_call)\b",
    re.I,
)


def _check_no_nested_tool_line(line: str) -> None:
    stripped = line.strip()
    if not stripped:
        return
    if _FORBIDDEN_TOOL_RE.match(stripped):
        raise UnexpectedToolCallError(f"Blocked nested tool invocation from planner: {stripped.split()[0]!r}")
    if stripped.startswith("{") and stripped.endswith("}"):
        try:
            obj = json.loads(stripped)
        except ValueError:
            return
        if isinstance(obj, dict):
            if any(k in obj for k in ("tool_calls", "function_call", "mcp_call", "tool_use")):
                raise UnexpectedToolCallError("Blocked structured nested tool call from planner")
            if obj.get("type") in {"tool_use", "tool_call", "function_call", "mcp_call"}:
                raise UnexpectedToolCallError("Blocked structured nested tool call from planner")
            name = obj.get("name") or obj.get("tool")
            if isinstance(name, str) and name.lower() in FORBIDDEN_PLANNER_TOOLS:
                raise UnexpectedToolCallError(f"Blocked nested MCP tool call: {name!r}")


def _check_no_nested_tool_payload(chunk: dict[str, Any]) -> None:
    if not isinstance(chunk, dict):
        return
    if chunk.get("type") in {"tool_use", "tool_call", "function_call", "mcp_call"}:
        raise UnexpectedToolCallError(f"Blocked unexpected tool event {chunk.get('type')!r} from planner")
    if isinstance(chunk.get("content_block"), dict) and chunk["content_block"].get("type") in {
        "tool_use", "mcp_tool_use", "server_tool_use"
    }:
        raise UnexpectedToolCallError("Blocked unexpected tool_use block from planner")
    for choice in chunk.get("choices") or []:
        if not isinstance(choice, dict):
            continue
        delta = choice.get("delta") or {}
        if isinstance(delta, dict) and (delta.get("tool_calls") or delta.get("function_call")):
            raise UnexpectedToolCallError("Blocked unexpected tool_calls from planner")
        if choice.get("finish_reason") in {"tool_calls", "function_call"}:
            raise UnexpectedToolCallError("Blocked tool_calls finish_reason from planner")
    for cand in chunk.get("candidates") or []:
        if not isinstance(cand, dict):
            continue
        content = cand.get("content") or {}
        for part in content.get("parts") or []:
            if isinstance(part, dict) and ("functionCall" in part or "executableCode" in part):
                raise UnexpectedToolCallError("Blocked unexpected functionCall from planner")


def compute_route_digest(
    specs: list[ProviderSpec],
    *,
    local_only: bool,
    max_usd: float,
    stt_backend: str = "local",
    integration_mode: str = "canopy_uses_planner",
    strict_cap: bool = True,
    subscription_allow_cloud: bool = False,
    subscription_allow_fallback: bool = False,
    subscription_provider_billing: str | None = None,
) -> str:
    """Deterministic SHA-256 digest of the effective routing and budget configuration."""
    payload = {
        "integration_mode": integration_mode,
        "local_only": bool(local_only),
        "max_usd": round(float(max_usd), 6),
        "strict_cap": bool(strict_cap),
        "stt_backend": stt_backend,
        "providers": [
            {
                "vendor": s.vendor,
                "model": s.model,
                "base_url": s.base_url or "",
                "key_env": s.key_env or "",
            }
            for s in specs
        ],
    }
    if any(spec.vendor in subscription.SUBSCRIPTION_ROUTES for spec in specs):
        payload["subscription_allow_cloud"] = subscription_allow_cloud
        payload["subscription_allow_fallback"] = subscription_allow_fallback
        if subscription_provider_billing:
            payload["subscription_provider_billing"] = subscription_provider_billing
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


@dataclass(slots=True)
class BudgetReservation:
    id: str
    vendor: str
    model: str
    role: str
    reserved_usd: float
    reserved_tokens: int
    status: str = "pending"  # pending | settled | released | failed_pending
    actual_usd: float = 0.0
    reason: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "vendor": self.vendor,
            "model": self.model,
            "role": self.role,
            "reserved_usd": round(self.reserved_usd, 6),
            "actual_usd": round(self.actual_usd, 6),
            "status": self.status,
            "reason": self.reason,
        }


@dataclass(slots=True)
class BudgetGuard:
    """Tracks live session token & USD spend with pre-flight reservations and hard caps."""

    max_usd: float = 2.00
    max_tokens: int = 500_000
    strict_cap: bool = True
    input_tokens: int = 0
    output_tokens: int = 0
    spent_usd: float = 0.0
    reserved_usd: float = 0.0
    reserved_tokens: int = 0
    calls: int = 0
    failed_attempts: int = 0
    provider_managed_attempts: int = 0
    reservations: list[BudgetReservation] = field(default_factory=list)
    _seq: int = 0

    @staticmethod
    def validate_max_usd(value: float) -> float:
        if type(value) not in (int, float) or not 0 <= value < math.inf:
            raise ValueError("USD budget must be finite and nonnegative")
        try:
            return float(value)
        except OverflowError as exc:
            raise ValueError("USD budget exceeds the supported range") from exc

    def __post_init__(self) -> None:
        self.max_usd = self.validate_max_usd(self.max_usd)
        if type(self.max_tokens) is not int or self.max_tokens < 0:
            raise ValueError("Token budget must be a nonnegative integer")

    def estimate_usd(self, vendor: str, in_tok: int, out_tok: int, *, strict_cap: bool | None = None) -> float:
        strict = self.strict_cap if strict_cap is None else strict_cap
        if vendor not in MODEL_PRICING_PER_1M:
            if strict:
                raise BudgetExceededError(
                    f"Unpriceable paid route {vendor!r} blocked under strict budget cap"
                )
            in_rate, out_rate = (1.0, 4.0)
        else:
            in_rate, out_rate = MODEL_PRICING_PER_1M[vendor]
        return (max(0, in_tok) * in_rate + max(0, out_tok) * out_rate) / 1_000_000.0

    def check_before_call(self) -> None:
        committed = self.spent_usd + self.reserved_usd
        if committed >= self.max_usd:
            raise BudgetExceededError(
                f"Session USD budget cap reached (${committed:.4f} >= ${self.max_usd:.2f})"
            )
        total_tok = self.input_tokens + self.output_tokens + self.reserved_tokens
        if total_tok >= self.max_tokens:
            raise BudgetExceededError(f"Session token cap reached ({total_tok} >= {self.max_tokens})")

    def reserve(
        self,
        vendor: str,
        max_in_tok: int,
        max_out_tok: int,
        *,
        model: str = "",
        role: str = "planner",
    ) -> BudgetReservation:
        est_usd = self.estimate_usd(vendor, max_in_tok, max_out_tok)
        est_tok = max(0, max_in_tok) + max(0, max_out_tok)
        committed_usd = self.spent_usd + self.reserved_usd
        if est_usd > 0 and (committed_usd + est_usd > self.max_usd + 1e-12):
            raise BudgetExceededError(
                f"Pre-flight budget shortfall: need ${est_usd:.6f}, "
                f"remaining ${max(0.0, self.max_usd - committed_usd):.6f}"
            )
        if est_usd == 0 and committed_usd >= self.max_usd:
            raise BudgetExceededError(
                f"Session USD budget cap reached (${committed_usd:.4f} >= ${self.max_usd:.2f})"
            )
        committed_tok = self.input_tokens + self.output_tokens + self.reserved_tokens
        if committed_tok + est_tok > self.max_tokens:
            raise BudgetExceededError(
                f"Session token cap shortfall: need {est_tok}, "
                f"remaining {max(0, self.max_tokens - committed_tok)}"
            )
        self._seq += 1
        res = BudgetReservation(
            id=f"res_{self._seq:04d}",
            vendor=vendor,
            model=model,
            role=role,
            reserved_usd=est_usd,
            reserved_tokens=est_tok,
            status="pending",
        )
        self.reserved_usd += est_usd
        self.reserved_tokens += est_tok
        self.reservations.append(res)
        return res

    def settle(self, res: BudgetReservation, in_tok: int, out_tok: int) -> None:
        if res.status != "pending":
            return
        self.reserved_usd = max(0.0, self.reserved_usd - res.reserved_usd)
        self.reserved_tokens = max(0, self.reserved_tokens - res.reserved_tokens)
        actual = self.estimate_usd(res.vendor, in_tok, out_tok, strict_cap=False)
        self.calls += 1
        self.input_tokens += max(0, in_tok)
        self.output_tokens += max(0, out_tok)
        self.spent_usd += actual
        res.actual_usd = actual
        res.status = "settled"

    def release(self, res: BudgetReservation, reason: str = "not_sent") -> None:
        if res.status != "pending":
            return
        self.reserved_usd = max(0.0, self.reserved_usd - res.reserved_usd)
        self.reserved_tokens = max(0, self.reserved_tokens - res.reserved_tokens)
        res.status = "released"
        res.reason = reason

    def mark_pending(self, res: BudgetReservation, reason: str = "attempt_failed") -> None:
        if res.status != "pending":
            return
        self.calls += 1
        self.failed_attempts += 1
        res.status = "failed_pending"
        res.reason = reason

    def record(self, vendor: str, in_tok: int, out_tok: int) -> None:
        self.calls += 1
        self.input_tokens += max(0, in_tok)
        self.output_tokens += max(0, out_tok)
        in_rate, out_rate = MODEL_PRICING_PER_1M.get(vendor, (1.0, 4.0))
        self.spent_usd += (in_tok * in_rate + out_tok * out_rate) / 1_000_000.0

    def report(self) -> dict[str, Any]:
        pending_count = sum(1 for r in self.reservations if r.status in {"pending", "failed_pending"})
        return {
            "calls": self.calls,
            "failed_attempts": self.failed_attempts,
            "provider_managed_attempts": self.provider_managed_attempts,
            "input_tokens": self.input_tokens,
            "output_tokens": self.output_tokens,
            "spent_usd": round(self.spent_usd, 6),
            "reserved_usd": round(self.reserved_usd, 6),
            "pending_reservations": pending_count,
            "max_usd": self.max_usd,
            "strict_cap": self.strict_cap,
            "remaining_usd": round(max(0.0, self.max_usd - self.spent_usd - self.reserved_usd), 6),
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
- Pointer/AX: click #N | ax_press #N | focus #N | ax_set #N "text" | click X Y | double X Y | drag X1 Y1 X2 Y2 | scroll X Y DX DY | point "description"
- Keyboard: type "text" | press KEY[+KEY]
- Windows: open "App" | minimize "App" | maximize "App" | move_window "App" left|right|center|top left|top right|bottom left|bottom right | undo
- Annotations (for Guide/teaching): box #N "label" | circle #N | arrow #N "label" | step 1 #N "label" | card #N "text" | answer "markdown" | clear
- Verification & speech: verify "expected state" | say "short reply" | done "summary"
Prefer semantic AX element refs (#N) over raw pixel coordinates whenever available.
Never invent credentials, never bypass confirmations, and finish with done "summary"."""


class BaseAdapter:
    def __init__(
        self,
        spec: ProviderSpec,
        *,
        egress: EgressPolicy | None = None,
        transport: httpx.AsyncBaseTransport | None = None,
    ) -> None:
        self.spec = spec
        self.egress = egress
        self.transport = transport

    def endpoint_url(self) -> str | None:
        return None

    def _validate_destination(self, url: str) -> None:
        if self.egress is not None:
            self.egress.validate_url(url, vendor=self.spec.vendor)

    def _check_redirect(self, origin_url: str, resp: httpx.Response) -> None:
        if resp.status_code in {301, 302, 303, 307, 308}:
            location = resp.headers.get("location", "")
            if self.egress is not None:
                self.egress.validate_redirect(origin_url, location, vendor=self.spec.vendor)
            raise EgressViolation(f"Blocked unapproved redirect ({resp.status_code}) from {origin_url!r} to {location!r}")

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

    def endpoint_url(self) -> str:
        return f"{(self.spec.base_url or '').rstrip('/')}/chat/completions"

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> AsyncIterator[str]:
        url = self.endpoint_url()
        self._validate_destination(url)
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
        async with httpx.AsyncClient(timeout=45.0, follow_redirects=False, transport=self.transport) as client:
            async with client.stream("POST", url, headers=headers, json=payload) as resp:
                self._check_redirect(url, resp)
                resp.raise_for_status()
                async for raw_line in resp.aiter_lines():
                    if not raw_line.startswith("data:"):
                        continue
                    data = raw_line[5:].strip()
                    if data == "[DONE]":
                        break
                    chunk = json.loads(data)
                    _check_no_nested_tool_payload(chunk)
                    delta = (chunk.get("choices") or [{}])[0].get("delta", {}).get("content", "")
                    if not isinstance(delta, str) or not delta:
                        continue
                    buf += delta
                    while "\n" in buf:
                        line, buf = buf.split("\n", 1)
                        if line.strip():
                            _check_no_nested_tool_line(line.strip())
                            yield line.strip()
        if buf.strip():
            _check_no_nested_tool_line(buf.strip())
            yield buf.strip()


class AnthropicAdapter(BaseAdapter):
    """Thin SSE streaming adapter for Anthropic Messages API."""

    def endpoint_url(self) -> str:
        return f"{(self.spec.base_url or 'https://api.anthropic.com/v1').rstrip('/')}/messages"

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> AsyncIterator[str]:
        url = self.endpoint_url()
        self._validate_destination(url)
        key = self.api_key()
        if not key:
            raise RuntimeError("Missing ANTHROPIC_API_KEY")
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
        async with httpx.AsyncClient(timeout=45.0, follow_redirects=False, transport=self.transport) as client:
            async with client.stream("POST", url, headers=headers, json=payload) as resp:
                self._check_redirect(url, resp)
                resp.raise_for_status()
                async for raw_line in resp.aiter_lines():
                    if not raw_line.startswith("data:"):
                        continue
                    event = json.loads(raw_line[5:].strip())
                    _check_no_nested_tool_payload(event)
                    if event.get("type") == "content_block_delta":
                        delta = event.get("delta", {}).get("text", "")
                        if delta:
                            buf += delta
                            while "\n" in buf:
                                line, buf = buf.split("\n", 1)
                                if line.strip():
                                    _check_no_nested_tool_line(line.strip())
                                    yield line.strip()
        if buf.strip():
            _check_no_nested_tool_line(buf.strip())
            yield buf.strip()


class GeminiAdapter(BaseAdapter):
    """Thin SSE streaming adapter for Google Gemini API."""

    def endpoint_url(self) -> str:
        base = (self.spec.base_url or "https://generativelanguage.googleapis.com/v1beta").rstrip("/")
        return f"{base}/models/{self.spec.model}:streamGenerateContent?alt=sse"

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
    ) -> AsyncIterator[str]:
        url = self.endpoint_url()
        self._validate_destination(url)
        key = self.api_key()
        if not key:
            raise RuntimeError("Missing GEMINI_API_KEY")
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
        async with httpx.AsyncClient(timeout=45.0, follow_redirects=False, transport=self.transport) as client:
            async with client.stream("POST", url, headers={"x-goog-api-key": key}, json=payload) as resp:
                self._check_redirect(url, resp)
                resp.raise_for_status()
                async for raw_line in resp.aiter_lines():
                    if not raw_line.startswith("data:"):
                        continue
                    chunk = json.loads(raw_line[5:].strip())
                    _check_no_nested_tool_payload(chunk)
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
                                    _check_no_nested_tool_line(line.strip())
                                    yield line.strip()
        if buf.strip():
            _check_no_nested_tool_line(buf.strip())
            yield buf.strip()


class SubscriptionPlannerAdapter(BaseAdapter):
    """Bridge one complete planner response into Canopy's command stream."""

    async def _check(
        self, adapter: subscription.SubscriptionAdapter, *, image: bool, allow_cloud: bool,
        managed_billing: bool = False,
    ) -> None:
        required = {Capability.TEXT}
        if image:
            required.add(Capability.IMAGE_INPUT)
        route = self.spec.vendor
        request = RouteRequest(
            route, self.spec.model, Billing.INCLUDED,
            required=frozenset(required), allow_cloud=allow_cloud,
            allow_provider_managed_billing=managed_billing,
        )
        evidence = await adapter.discover()
        readiness = select_route(request, evidence)
        if readiness.code == "quota_unavailable":
            code = "quota_exhausted" if evidence.quota_available is False else "quota_unknown"
            raise subscription.SubscriptionError(code, readiness.detail)
        if not readiness.ready and readiness.acp_config is None:
            raise subscription.SubscriptionError(readiness.code, readiness.detail)

    async def probe(self, *, managed_billing: bool = False) -> None:
        async with asyncio.timeout(20):
            async with subscription.open_adapter(self.spec.vendor) as adapter:
                await self._check(adapter, image=False, allow_cloud=True, managed_billing=managed_billing)

    async def plan(
        self,
        *,
        prompt: str,
        system: str,
        frame: bytes | None,
        before_prompt: Callable[[], None],
        allow_cloud: bool,
        managed_billing: bool = False,
    ) -> str:
        async with asyncio.timeout(30):
            async with subscription.open_adapter(self.spec.vendor) as adapter:
                await self._check(adapter, image=frame is not None, allow_cloud=allow_cloud, managed_billing=managed_billing)
                if frame is not None and subscription.image_mime_type(frame) is None:
                    raise subscription.SubscriptionError("unsupported", "Subscription planner images must be JPEG or PNG.")
                before_prompt()
                return await adapter.complete(
                    model=self.spec.model, system=system, user=prompt,
                    images=[frame] if frame is not None else [],
                    **({"allow_provider_managed_billing": True} if managed_billing else {}),
                )


def validate_subscription_chain(specs: list[ProviderSpec]) -> bool:
    has_subscription = any(s.vendor in subscription.SUBSCRIPTION_ROUTES for s in specs)
    if has_subscription and any(
        s.vendor not in subscription.SUBSCRIPTION_ROUTES | {"fake"}
        or s.base_url is not None or s.key_env is not None
        for s in specs
    ):
        raise ValueError("Subscription chains support subscription routes and offline fake fixtures only.")
    return has_subscription


def build_adapter(
    spec: ProviderSpec,
    *,
    egress: EgressPolicy | None = None,
    transport: httpx.AsyncBaseTransport | None = None,
) -> BaseAdapter:
    if spec.vendor in subscription.SUBSCRIPTION_ROUTES:
        return SubscriptionPlannerAdapter(spec, egress=egress)
    if spec.vendor == "fake":
        return FakeAdapter(spec, egress=egress, transport=transport)
    if spec.vendor == "anthropic":
        return AnthropicAdapter(spec, egress=egress, transport=transport)
    if spec.vendor == "gemini":
        return GeminiAdapter(spec, egress=egress, transport=transport)
    return OpenAICompatibleAdapter(spec, egress=egress, transport=transport)


@dataclass(slots=True)
class _CircuitState:
    failures: int = 0
    open_until: float = 0.0


class ModelRouter:
    """Routes planner calls across an ordered fallback chain with egress validation, reservations, and circuit breakers."""

    def __init__(
        self,
        specs: list[ProviderSpec],
        *,
        budget: BudgetGuard | None = None,
        egress: EgressPolicy | None = None,
        local_only: bool = False,
        transport: httpx.AsyncBaseTransport | None = None,
        failure_threshold: int = 2,
        cooldown_s: float = 30.0,
        subscription_allow_cloud: bool = False,
        subscription_allow_fallback: bool = False,
        subscription_provider_billing: str | None = None,
        subscription_snapshot: Callable[[], object] | None = None,
        subscription_audit: Callable[[str, str, bool], None] | None = None,
    ) -> None:
        if not specs:
            raise ValueError("ModelRouter requires at least one ProviderSpec")
        self.specs = specs
        self.has_subscription = validate_subscription_chain(specs)
        self.subscription_allow_cloud = subscription_allow_cloud
        self.subscription_allow_fallback = subscription_allow_fallback
        if subscription_provider_billing is not None and (
            subscription_provider_billing not in subscription.SUBSCRIPTION_ROUTES - {"claude-code"}
            or subscription_provider_billing != specs[0].vendor
        ):
            raise ValueError("Provider-managed billing must name the explicitly selected primary subscription route.")
        self.subscription_provider_billing = subscription_provider_billing
        self.subscription_snapshot = subscription_snapshot
        self.subscription_audit = subscription_audit
        self._task_route: ContextVar[int | None] = ContextVar("task_route", default=None)
        self.budget = budget or BudgetGuard()
        self.egress = egress if egress is not None else EgressPolicy(local_only_mode=local_only)
        if local_only:
            self.egress.local_only_mode = True
        self.adapters = [build_adapter(s, egress=self.egress, transport=transport) for s in specs]
        self.failure_threshold = failure_threshold
        self.cooldown_s = cooldown_s
        self._circuits: dict[str, _CircuitState] = {s.full_name: _CircuitState() for s in specs}
        self.last_timing: dict[str, Any] | None = None
        self.before_planner_turn: Callable[[], Awaitable[None]] | None = None
        self.on_planner_success: Callable[[str], Awaitable[None]] | None = None

    def select_subscription(self, specs: list[ProviderSpec], *, managed_billing: bool = False) -> None:
        self.has_subscription = validate_subscription_chain(specs)
        self.specs = specs
        self.adapters = [build_adapter(spec, egress=self.egress) for spec in specs]
        self._circuits = {spec.full_name: _CircuitState() for spec in specs}
        self.subscription_allow_cloud = True
        self.subscription_allow_fallback = len(specs) > 1
        self.subscription_provider_billing = specs[0].vendor if managed_billing else None
        if self._task_route.get() is not None:
            self._task_route.set(0)

    @contextmanager
    def task_scope(self):
        token = self._task_route.set(0)
        try:
            yield
        finally:
            self._task_route.reset(token)

    def _is_open(self, name: str, now: float) -> bool:
        st = self._circuits[name]
        return st.open_until > now

    def _validate_adapter(self, adapter: BaseAdapter) -> None:
        vendor = adapter.spec.vendor
        if vendor == "fake":
            return
        if self.egress.local_only_mode and vendor not in LOCAL_VENDORS:
            raise EgressViolation(f"Local-only privacy mode blocks remote vendor {vendor!r}")
        url = adapter.endpoint_url()
        if url:
            self.egress.validate_url(url, vendor=vendor)

    async def stream_plan(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
        role: str = "planner",
    ) -> tuple[str, list[str], float]:
        """Stream lines from the first healthy, policy-approved provider within pre-flight budget."""
        self.last_timing = None
        snapshot = self.subscription_snapshot() if self.subscription_snapshot else None
        if self.before_planner_turn:
            await self.before_planner_turn()
        self.budget.check_before_call()
        now = time.monotonic()
        last_err: Exception | None = None
        egress_err: EgressViolation | None = None

        est_in = max(1, (len(prompt) + len(system)) // 4) + (256 if frame_jpeg else 0)

        start = self._task_route.get() or 0
        end = len(self.adapters)
        if self.has_subscription and not self.subscription_allow_fallback:
            end = 1

        for index in range(start, end):
            adapter = self.adapters[index]
            name = adapter.spec.full_name
            if not self.has_subscription and self._is_open(name, now):
                continue

            # 1. Enforce EgressPolicy before reservation or any bytes leaving.
            try:
                self._validate_adapter(adapter)
            except EgressViolation as exc:
                if self.has_subscription:
                    raise
                egress_err = exc
                last_err = exc
                continue

            if isinstance(adapter, SubscriptionPlannerAdapter) and not self.subscription_allow_cloud:
                raise EgressViolation("Explicit provider cloud consent is required for subscription inference.")

            # 2. Reserve upper-bound spend before any bytes leave.
            est_max_out = 0 if adapter.spec.vendor == "fake" else 512
            res = self.budget.reserve(
                adapter.spec.vendor,
                est_in,
                est_max_out,
                model=adapter.spec.model,
                role=role,
            )

            started_ns = time.monotonic_ns()
            first_output_ns: int | None = None
            t0 = time.perf_counter()
            lines: list[str] = []
            submitted = False
            managed_billing = index == 0 and self.subscription_provider_billing == adapter.spec.vendor

            def before_prompt() -> None:
                nonlocal submitted
                self._validate_adapter(adapter)
                if self.subscription_snapshot and self.subscription_snapshot() != snapshot:
                    raise EgressViolation("The authorized observation changed during provider discovery.")
                if self.subscription_audit:
                    self.subscription_audit(name, prompt, frame_jpeg is not None)
                submitted = True
                if managed_billing:
                    self.budget.provider_managed_attempts += 1

            try:
                if isinstance(adapter, SubscriptionPlannerAdapter):
                    output = await adapter.plan(
                        prompt=prompt, system=system, frame=frame_jpeg,
                        before_prompt=before_prompt, allow_cloud=self.subscription_allow_cloud,
                        managed_billing=managed_billing,
                    )
                    lines = [line.strip() for line in output.splitlines() if line.strip()]
                    for line in lines:
                        _check_no_nested_tool_line(line)
                else:
                    async for line in adapter.stream_lines(prompt=prompt, system=system, frame_jpeg=frame_jpeg):
                        _check_no_nested_tool_line(line)
                        if first_output_ns is None:
                            first_output_ns = time.monotonic_ns()
                        lines.append(line)
                if not lines:
                    raise RuntimeError("Provider returned no command")
                completed_ns = time.monotonic_ns()
                latency_ms = (time.perf_counter() - t0) * 1000.0
                self.last_timing = {
                    "clock_origin": "brain.monotonic",
                    "provider": name,
                    "started_ns": started_ns,
                    "first_output_ns": first_output_ns,
                    "completed_ns": completed_ns,
                    "ok": True,
                    "error": None,
                }
                self._circuits[name] = _CircuitState()  # reset on success
                est_out = max(1, sum(len(l) for l in lines) // 4)
                self.budget.settle(res, est_in, est_out)
                if self.on_planner_success:
                    await self.on_planner_success(name)
                return name, lines, latency_ms
            except asyncio.CancelledError:
                if isinstance(adapter, SubscriptionPlannerAdapter) and not submitted:
                    self.budget.release(res, reason="cancelled_before_prompt")
                else:
                    self.budget.mark_pending(res, reason="cancelled")
                raise
            except subscription.SubscriptionError as exc:
                if submitted:
                    self.budget.settle(res, est_in, 0)
                else:
                    self.budget.release(res, reason=exc.code)
                if exc.code != "quota_exhausted" or index + 1 >= end:
                    raise
                if self._task_route.get() is not None:
                    self._task_route.set(index + 1)
                continue
            except EgressViolation as exc:
                self.budget.release(res, reason="egress_blocked")
                egress_err = exc
                last_err = exc
                if self.has_subscription or self.egress.local_only_mode:
                    raise
                continue
            except UnexpectedToolCallError:
                self.budget.mark_pending(res, reason="unexpected_tool_call")
                raise
            except Exception as exc:  # noqa: BLE001
                if isinstance(adapter, SubscriptionPlannerAdapter):
                    if submitted:
                        self.budget.mark_pending(res, reason="inference_failed")
                    else:
                        self.budget.release(res, reason="discovery_failed")
                    raise subscription.SubscriptionError(
                        "inference_failed", "Subscription planner did not complete the request."
                    ) from None
                self.budget.mark_pending(res, reason=type(exc).__name__)
                last_err = exc
                self.last_timing = {
                    "clock_origin": "brain.monotonic",
                    "provider": name,
                    "started_ns": started_ns,
                    "first_output_ns": first_output_ns,
                    "completed_ns": time.monotonic_ns(),
                    "ok": False,
                    "error": type(exc).__name__,
                }
                st = self._circuits[name]
                st.failures += 1
                if st.failures >= self.failure_threshold:
                    st.open_until = time.monotonic() + self.cooldown_s

        if egress_err is not None and self.egress.local_only_mode:
            raise egress_err
        if isinstance(last_err, EgressViolation):
            raise last_err
        raise RuntimeError(f"No available planner ({type(last_err).__name__})") from None
