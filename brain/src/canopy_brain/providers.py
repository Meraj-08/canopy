"""Model-agnostic streaming provider adapters, SmartModelRouter, and BudgetGuard.

Supports OpenAI Chat Completions, Anthropic Messages, Google Gemini, OpenRouter, Ollama,
LM Studio, vLLM, and OpenAI-compatible endpoints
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
from collections.abc import AsyncGenerator, Awaitable, Callable
from contextlib import AsyncExitStack, aclosing, asynccontextmanager, contextmanager
from contextvars import ContextVar
from copy import copy
from dataclasses import dataclass, field
from http.cookiejar import CookieJar, DefaultCookiePolicy
from typing import Any, AsyncIterator

import httpx

from .usage_capture import PlanUsage
from .reply_stream import planner_preview
from .capture.vision import captioned_images, earlier_frames
from .compatible import XAI_BASE_URL, CompatibleServer
from .egress.catalog import DECISIONS_RATE, LIVE_RATE, MODEL_CATALOG, UNAVAILABLE
from .egress.policy import EgressPolicy, EgressViolation, LOCAL_VENDORS
from .provider_routes import Billing, Capability, RouteRequest, select_route
from . import subscription
from .sharing import COMPANIES, THIS_MAC, ScreenPrompt, is_local, pictures_needed, prompt_for, vendor_of, with_notes


@dataclass(slots=True, frozen=True)
class ProviderSpec:
    vendor: str
    model: str
    base_url: str | None = None
    key_env: str | None = None
    compatible: CompatibleServer | None = None

    @property
    def full_name(self) -> str:
        return f"{self.vendor}:{self.model}"


DEFAULT_KEY_ENVS: dict[str, str] = {
    "deepseek": "DEEPSEEK_API_KEY",
    "compatible": "CANOPY_COMPATIBLE_API_KEY",
    "openai": "OPENAI_API_KEY",
    "anthropic": "ANTHROPIC_API_KEY",
    "gemini": "GEMINI_API_KEY",
    "openrouter": "OPENROUTER_API_KEY",
}

DEFAULT_BASE_URLS: dict[str, str] = {
    "deepseek": "https://api.deepseek.com",
    "openai": "https://api.openai.com/v1",
    "anthropic": "https://api.anthropic.com/v1",
    "gemini": "https://generativelanguage.googleapis.com/v1beta",
    "openrouter": "https://openrouter.ai/api/v1",
    "ollama": "http://127.0.0.1:11434/v1",
    "lmstudio": "http://127.0.0.1:1234/v1",
    "vllm": "http://127.0.0.1:8000/v1",
}

# Endpoint-specific keys keep Decisions output pricing out of planner requests.
# Never bill a mixed-media stream using a text-only rate.
_RATES = {entry.spec: entry for entry in MODEL_CATALOG if not entry.realtime}
_RATES["decisions:" + DECISIONS_RATE.spec] = DECISIONS_RATE
_RATES["live:" + LIVE_RATE.spec] = LIVE_RATE
MODEL_PRICING_PER_1M = {vendor: (0.0, 0.0) for vendor in LOCAL_VENDORS}
CACHE_RATES: dict[str, tuple[float, float | None]] = {}
for _key, _entry in _RATES.items():
    if _entry.input_usd_per_1m is not None and _entry.output_usd_per_1m is not None:
        MODEL_PRICING_PER_1M[_key] = (_entry.input_usd_per_1m, _entry.output_usd_per_1m)
        if _entry.cache_read is not None:
            CACHE_RATES[_key] = (_entry.cache_read, _entry.cache_write)
        if _entry.long_context:
            _, _input, _output, _read, _write = _entry.long_context
            MODEL_PRICING_PER_1M["long:" + _key] = (_input, _output)
            CACHE_RATES["long:" + _key] = (_read, _write)


def _tier(key: str, inputs: int) -> str:
    entry = _RATES.get(key)
    if entry and entry.long_context and inputs > entry.long_context[0]:
        return "long:" + key
    return key


def _price_key(vendor: str, model: str, role: str = "planner", inputs: int = 0) -> str:
    if vendor in LOCAL_VENDORS or vendor in subscription.SUBSCRIPTION_ROUTES:
        return vendor
    key = f"{vendor}:{model}"
    if role == "decider" and key == DECISIONS_RATE.spec:
        key = "decisions:" + key
    elif role == "live" and key == LIVE_RATE.spec:
        key = "live:" + key
    return _tier(key, inputs)


def parse_provider_spec(spec: str, *, key_env: str | None = None, base_url: str | None = None,
                        compatible: CompatibleServer | None = None) -> ProviderSpec:
    if ":" not in spec:
        raise ValueError(f"Provider spec must be 'vendor:model', got {spec!r}")
    vendor, model = spec.split(":", 1)
    vendor = vendor.strip().lower()
    model = model.strip()
    if vendor == "fake":
        raise ValueError("Unsupported planner provider")
    if not vendor or not model:
        raise ValueError(f"Invalid provider spec: {spec!r}")
    if vendor == "compatible":
        if compatible is None:
            try:
                compatible = CompatibleServer(**json.loads(os.environ.get("CANOPY_COMPATIBLE_SERVER", "{}")))
            except (ValueError, TypeError, OverflowError):
                raise ValueError("Choose a compatible server") from None
        if model != compatible.model or base_url is not None or key_env is not None:
            raise ValueError("Choose the approved server and model")
        base_url = compatible.base_url
    elif compatible is not None or (vendor == "deepseek" and (key_env or base_url)):
        raise ValueError("Unexpected server override")
    return ProviderSpec(
        compatible=compatible,
        vendor=vendor,
        model=model,
        base_url=base_url or DEFAULT_BASE_URLS.get(vendor),
        key_env=key_env or DEFAULT_KEY_ENVS.get(vendor),
    )


class BudgetExceededError(RuntimeError):
    pass


class _EmptyReply(RuntimeError):
    """The provider closed the stream without a usable reply."""


class InterruptedPlannerReply(RuntimeError):
    """Partial provider output cannot be retried on another route."""


class ModelUnavailableError(BudgetExceededError):
    code = "model_unavailable"

    def __init__(self):
        super().__init__("This model is no longer available. Choose a new model in Settings.")


class PriceUnknownError(BudgetExceededError):
    code = "price_unknown"

    def __init__(self):
        super().__init__("Model cost unknown. Choose a model with a known price.")


class ImageRouteError(EgressViolation):
    """The selected planner could not handle the shared window image."""

    def __init__(self) -> None:
        super().__init__("Select an available image-capable planner and share the window again.")


class SharingOffError(ImageRouteError):
    """The user has not allowed this company to receive what the request contains."""

    def __init__(self, message: str) -> None:
        EgressViolation.__init__(self, message)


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
        raise UnexpectedToolCallError("Blocked nested tool invocation from planner")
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
    live_provider: str | None = None,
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
                **({"rates": s.compatible.rates} if s.compatible else {}),
            }
            for s in specs
        ],
    }
    if any(spec.vendor in subscription.SUBSCRIPTION_ROUTES for spec in specs):
        payload["subscription_allow_cloud"] = subscription_allow_cloud
        payload["subscription_allow_fallback"] = subscription_allow_fallback
        if subscription_provider_billing:
            payload["subscription_provider_billing"] = subscription_provider_billing
    if live_provider:
        payload["live_provider"] = live_provider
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
    status: str = "pending"  # pending | settled | released | failed_pending | usage_pending
    actual_usd: float = 0.0
    reason: str = ""
    custom_rates: tuple[float, float] | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "vendor": self.vendor,
            "model": self.model,
            "role": self.role,
            "reserved_usd": round(self.reserved_usd, 6),
            "actual_usd": None if self.vendor in subscription.SUBSCRIPTION_ROUTES else round(self.actual_usd, 6),
            "status": self.status,
            "reason": self.reason,
        }


@dataclass(slots=True)
class BudgetGuard:
    """Tracks live session token & USD spend with pre-flight reservations and hard caps."""

    max_usd: float = 2.00
    max_tokens: int = 500_000
    max_calls: int | None = None
    strict_cap: bool = True
    input_tokens: int = 0
    cache_read_tokens: int = 0
    cache_creation_tokens: int = 0
    output_tokens: int = 0
    spent_usd: float = 0.0
    reserved_usd: float = 0.0
    reserved_tokens: int = 0
    calls: int = 0
    failed_attempts: int = 0
    provider_managed_attempts: int = 0
    reservations: list[BudgetReservation] = field(default_factory=list)
    # What each vendor was committed to before a reconnect. Already part of the totals above.
    carried_usd: dict[str, float] = field(default_factory=dict)
    _seq: int = 0
    price_unknown: bool = False
    subscription_plan: bool = False
    provider_managed_plan: bool = False
    cap_reason: str | None = None
    record_spend: Callable[[float], Awaitable[None]] | None = field(default=None, repr=False, compare=False)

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
        if self.max_calls is not None and (type(self.max_calls) is not int or self.max_calls < 0):
            raise ValueError("Call budget must be a nonnegative integer")

    def estimate_usd(self, vendor: str, in_tok: int, out_tok: int, *, strict_cap: bool | None = None) -> float:
        # Subscription quota is gated separately. No API dollars reserved.
        if vendor in subscription.SUBSCRIPTION_ROUTES:
            return 0.0
        if vendor in UNAVAILABLE:
            raise ModelUnavailableError()
        vendor = _tier(vendor, in_tok)
        if vendor not in MODEL_PRICING_PER_1M:
            self.price_unknown = True
            raise PriceUnknownError()
        in_rate, out_rate = MODEL_PRICING_PER_1M[vendor]
        return (max(0, in_tok) * in_rate + max(0, out_tok) * out_rate) / 1_000_000.0

    def check_api_price(self) -> None:
        if self.price_unknown:
            raise PriceUnknownError()

    def check_before_call(self) -> None:
        committed = self.spent_usd + self.reserved_usd
        if committed >= self.max_usd:
            self.cap_reason = "max_usd"
            raise BudgetExceededError(
                f"Session USD budget cap reached (${committed:.4f} >= ${self.max_usd:.2f})"
            )
        total_tok = self.input_tokens + self.output_tokens + self.reserved_tokens
        if total_tok >= self.max_tokens:
            self.cap_reason = "max_tokens"
            raise BudgetExceededError(f"Session token cap reached ({total_tok} >= {self.max_tokens})")
        if self.max_calls is not None:
            pending_calls = sum(1 for r in self.reservations if r.status == "pending")
            if self.calls + pending_calls >= self.max_calls:
                self.cap_reason = "max_calls"
                raise BudgetExceededError(f"Session call cap reached ({self.calls + pending_calls} >= {self.max_calls})")

    def reserve(
        self,
        vendor: str,
        max_in_tok: int,
        max_out_tok: int,
        *,
        model: str = "",
        role: str = "planner",
        awaits_recording: bool = False,
        server: CompatibleServer | None = None,
        vendor_limit_usd: float | None = None,
    ) -> BudgetReservation:
        if vendor not in LOCAL_VENDORS and vendor not in subscription.SUBSCRIPTION_ROUTES:
            self.check_api_price()
        pricing = _price_key(vendor, model, role, max_in_tok)
        rates = server.rates if vendor == "compatible" and server and server.model == model else None
        if rates:
            est_usd = (max(0, max_in_tok) * rates[0] + max(0, max_out_tok) * rates[1]) / 1_000_000
        else:
            est_usd = self.estimate_usd(pricing, max_in_tok, max_out_tok)
        # A negotiated session must not acquire a second, untracked paid path.
        if self.record_spend and est_usd > 0 and not awaits_recording:
            raise BudgetExceededError("Cannot confirm this request's cost")
        # Never count on a hit. Reserve up to the full input at the write rate.
        if pricing in CACHE_RATES and (write := CACHE_RATES[pricing][1]) is not None:
            est_usd += max(0, max_in_tok) * (write - MODEL_PRICING_PER_1M[pricing][0]) / 1_000_000
        est_tok = max(0, max_in_tok) + max(0, max_out_tok)
        if vendor_limit_usd is not None and self.committed_to(vendor) + est_usd > vendor_limit_usd + 1e-12:
            # The session itself can still afford other work, so this is not its cap.
            raise BudgetExceededError("This feature's share of the session budget is used up")
        committed_usd = self.spent_usd + self.reserved_usd
        if est_usd > 0 and (committed_usd + est_usd > self.max_usd + 1e-12):
            self.cap_reason = "max_usd"
            raise BudgetExceededError(
                f"Pre-flight budget shortfall: need ${est_usd:.6f}, "
                f"remaining ${max(0.0, self.max_usd - committed_usd):.6f}"
            )
        if est_usd == 0 and committed_usd >= self.max_usd:
            self.cap_reason = "max_usd"
            raise BudgetExceededError(
                f"Session USD budget cap reached (${committed_usd:.4f} >= ${self.max_usd:.2f})"
            )
        committed_tok = self.input_tokens + self.output_tokens + self.reserved_tokens
        if committed_tok + est_tok > self.max_tokens:
            self.cap_reason = "max_tokens"
            raise BudgetExceededError(
                f"Session token cap shortfall: need {est_tok}, "
                f"remaining {max(0, self.max_tokens - committed_tok)}"
            )
        if self.max_calls is not None:
            pending_calls = sum(1 for r in self.reservations if r.status == "pending")
            if self.calls + pending_calls + 1 > self.max_calls:
                self.cap_reason = "max_calls"
                raise BudgetExceededError(
                    f"Session call cap reached ({self.calls + pending_calls} >= {self.max_calls})"
                )
        self._seq += 1
        res = BudgetReservation(
            id=f"res_{self._seq:04d}",
            vendor=vendor,
            model=model,
            role=role,
            reserved_usd=est_usd,
            custom_rates=rates,
            reserved_tokens=est_tok,
            status="pending",
        )
        self.reserved_usd += est_usd
        self.reserved_tokens += est_tok
        self.reservations.append(res)
        return res

    def committed_to(self, vendor: str) -> float:
        """What one vendor has cost, plus everything it may still cost."""
        return self.carried_usd.get(vendor, 0.0) + sum(
            r.actual_usd if r.status == "settled" else r.reserved_usd
            for r in self.reservations if r.vendor == vendor and r.status != "released")

    def committed_by_vendor(self) -> dict[str, float]:
        return {vendor: self.committed_to(vendor)
                for vendor in {*self.carried_usd, *(r.vendor for r in self.reservations)}}

    async def reserve_recorded(self, vendor: str, max_in_tok: int, max_out_tok: int, *,
                               model: str, role: str, server: CompatibleServer | None = None,
                               vendor_limit_usd: float | None = None) -> BudgetReservation:
        """Return only after the owner has counted the upper bound, before submission."""
        reservation = self.reserve(vendor, max_in_tok, max_out_tok, model=model,
                                   role=role, awaits_recording=True, server=server,
                                   vendor_limit_usd=vendor_limit_usd)
        if self.record_spend and reservation.reserved_usd > 0:
            try:
                await self.record_spend(self.spent_usd + self.reserved_usd)
                if asyncio.current_task().cancelling():
                    raise asyncio.CancelledError
            except BaseException:
                self.release(reservation, reason="not_recorded")
                raise
        return reservation

    def settle(self, res: BudgetReservation, in_tok: int, out_tok: int,
               cache_read: int = 0, cache_creation: int = 0) -> None:
        if res.status != "pending":
            return
        if (type(cache_read) is not int or type(cache_creation) is not int
                or min(cache_read, cache_creation) < 0 or cache_read + cache_creation > in_tok):
            self.mark_usage_unknown(res)
            return
        pricing = _price_key(res.vendor, res.model, res.role, in_tok)
        read_rate, write_rate = CACHE_RATES.get(pricing, (None, None))
        if res.custom_rates:
            # Custom rates cover all input tokens without a cache discount.
            read_rate = res.custom_rates[0]
        if (cache_read and read_rate is None) or (cache_creation and write_rate is None):
            self.price_unknown = True
            self.mark_usage_unknown(res)
            return
        ordinary = in_tok - cache_read - cache_creation
        if res.custom_rates:
            actual = (ordinary * res.custom_rates[0] + out_tok * res.custom_rates[1]) / 1_000_000
        else:
            actual = self.estimate_usd(pricing, ordinary, out_tok)
        actual += (cache_read * (read_rate or 0) + cache_creation * (write_rate or 0)) / 1_000_000
        self.cache_read_tokens += cache_read
        self.cache_creation_tokens += cache_creation
        self.reserved_usd = max(0.0, self.reserved_usd - res.reserved_usd)
        self.reserved_tokens = max(0, self.reserved_tokens - res.reserved_tokens)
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

    def mark_usage_unknown(self, res: BudgetReservation) -> None:
        if res.status != "pending":
            return
        self.calls += 1
        res.status = "usage_pending"
        res.reason = "usage_unavailable"

    def record(self, vendor: str, in_tok: int, out_tok: int) -> None:
        self.spent_usd += self.estimate_usd(vendor, in_tok, out_tok)
        self.calls += 1
        self.input_tokens += max(0, in_tok)
        self.output_tokens += max(0, out_tok)

    def report(self) -> dict[str, Any]:
        # Preserve known API charges if a session also used a subscription.
        plan_only = self.subscription_plan and not (self.spent_usd or self.reserved_usd)
        basis = "estimate"
        if self.price_unknown and not (plan_only and self.provider_managed_plan):
            basis = "unknown"
        elif self.provider_managed_plan or self.provider_managed_attempts:
            basis = "plan, extra charges possible"
        elif plan_only:
            basis = "included in your plan"
        unknown = [r for r in self.reservations if r.status in {"failed_pending", "usage_pending"}]
        return {
            "calls": self.calls,
            "failed_attempts": self.failed_attempts,
            "provider_managed_attempts": self.provider_managed_attempts,
            "input_tokens": self.input_tokens,
            "ordinary_input_tokens": self.input_tokens - self.cache_read_tokens - self.cache_creation_tokens,
            "cache_read_input_tokens": self.cache_read_tokens,
            "cache_creation_input_tokens": self.cache_creation_tokens,
            "output_tokens": self.output_tokens,
            # ProtocolV2.BudgetReport requires a number. cost_basis describes its scope.
            "spent_usd": round(self.spent_usd, 6),
            "reserved_usd": round(self.reserved_usd, 6),
            "pending_reservations": len(unknown) + sum(r.status == "pending" for r in self.reservations),
            "unknown_usage_reservations": len(unknown),
            "unknown_usage_reserved_usd": round(sum(r.reserved_usd for r in unknown), 6),
            "unknown_usage_reserved_tokens": sum(r.reserved_tokens for r in unknown),
            "cost_basis": basis,
            "cost_scope": "Settled usage and pending reservations use approximate token counts and rates.",
            "billing_verified": False,
            "quota_verified": False,
            "cost_exclusions": "Provider invoices, credits, subscription charges, and upstream runtime costs",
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
- Ink (Guide only, drawn live over the app): text #N "handwritten note" | pen #N X1 Y1 X2 Y2 ... | marker #N X1 Y1 X2 Y2 ... with points 0-1000 across and down element #N. Add @id and a color name. Reuse @id to move ink, erase @id to remove it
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
        if self.spec.vendor in {"deepseek", "compatible"}:
            if self.spec.key_env != DEFAULT_KEY_ENVS[self.spec.vendor]:
                raise EgressViolation("Unexpected account")
            policy = self.egress or EgressPolicy()
            if self.spec.vendor == "compatible":
                server = self.spec.compatible
                if not server or server.model != self.spec.model or url != server.recipient or policy.local_only_mode:
                    raise EgressViolation("Unapproved server")
                if not server.rates:
                    raise PriceUnknownError()
                return
            policy.validate_url(url, vendor=self.spec.vendor)
        elif self.egress is not None:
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


# Companies whose models accept several pictures in one request. Every other
# route, including models on this Mac, gets only the current picture.
_MULTI_IMAGE_VENDORS = frozenset({"openai", "anthropic", "gemini", *subscription.SUBSCRIPTION_ROUTES})


# One bounded turn. Count wire bytes (including comments and framing) separately
# from planner text, which uses the same estimate as the budget reservation.
_MAX_STREAM_BYTES = 1 << 20
_MAX_EVENT_BYTES = 64 << 10
_MAX_OUTPUT_TOKENS = 512
_MAX_OUTPUT_CHARS = 4 * _MAX_OUTPUT_TOKENS
_MAX_LINES = 128
_CLOSE_TIMEOUT_S = 1.0
# Long enough for the next step, and shorter than the idle limits servers commonly use.
_KEEP_OPEN_S = 20.0
# A finished reply must be read to its end before the connection can be used again.
_DRAIN_S = 0.1


async def _sse_data(response: httpx.Response) -> AsyncGenerator[str, None]:
    """Decode complete SSE events only. Bound input before decoding or JSON parsing."""
    total = event_size = 0
    line = bytearray()
    data: list[str] = []
    after_cr = False
    first = True
    async for packet in response.aiter_bytes():
        total += len(packet)
        if total > _MAX_STREAM_BYTES:
            raise ValueError("Planner stream too large")
        for offset, byte in enumerate(packet, total - len(packet) + 1):
            # A buffered transport can deliver many events without suspending.
            if offset % 8192 == 0:
                await asyncio.sleep(0)
            if after_cr and byte == 10:
                after_cr = False
                continue
            after_cr = byte == 13
            if byte not in (10, 13):
                line.append(byte)
                if len(line) + event_size > _MAX_EVENT_BYTES:
                    raise ValueError("Planner event too large")
                continue
            field = line.decode("utf-8-sig" if first else "utf-8")
            first = False
            event_size += len(line) + 1
            line.clear()
            if not field:
                event_size = 0
                if data:
                    yield "\n".join(data)
                    data.clear()
            elif field.startswith("data:") or field == "data":
                data.append(field[5:].removeprefix(" "))
            elif field.startswith("event:") and field[6:].strip() == "error":
                raise ValueError("Planner stream error")
    if line or data:
        raise ValueError("Incomplete planner event")


# The event loop keeps only weak references to tasks.
_CLOSING: set[asyncio.Task] = set()


@asynccontextmanager
async def _http_stream():
    """Give response and client cleanup their own deadline, including after Stop."""
    stack = AsyncExitStack()
    try:
        yield stack
    finally:
        async with asyncio.timeout(_CLOSE_TIMEOUT_S):
            await stack.aclose()


class _SSEAdapter(BaseAdapter):
    done_marker: str | None = None
    # One open connection to this adapter's one recipient. Never shared with another
    # session, provider, address or key, and closed on Stop, model change or sign-out.
    _client: httpx.AsyncClient | None = None
    _client_for: tuple | None = None
    _client_users = 0
    _client_expiry: asyncio.TimerHandle | None = None

    def _new_client(self) -> httpx.AsyncClient:
        # A reused client must stay as anonymous as a new one, so it keeps no cookies.
        return httpx.AsyncClient(
            timeout=45.0, follow_redirects=False, transport=self.transport, trust_env=False,
            cookies=CookieJar(DefaultCookiePolicy(allowed_domains=[])),
            limits=httpx.Limits(max_keepalive_connections=1, keepalive_expiry=_KEEP_OPEN_S),
        )

    @property
    def _keeps_connection(self) -> bool:
        # Local servers gain nothing, and a user's own server may drop idle connections at any time.
        return self.spec.vendor not in LOCAL_VENDORS and self.spec.vendor != "compatible"

    def _borrow_client(self, owner: tuple) -> httpx.AsyncClient:
        if self._client_expiry:
            self._client_expiry.cancel()
            self._client_expiry = None
        if self._client is None:
            self._client, self._client_for, self._client_users = self._new_client(), owner, 0
        self._client_users += 1
        return self._client

    def _return_client(self, client: httpx.AsyncClient, failed: bool) -> None:
        if client is not self._client:
            return
        self._client_users -= 1
        if failed:
            self.close_connection()
        elif not self._client_users:
            self._client_expiry = asyncio.get_running_loop().call_later(_KEEP_OPEN_S, self.close_connection)

    def close_connection(self) -> asyncio.Task | None:
        """Take the connection out of use now. The returned task finishes closing it."""
        client, owner = self._client, self._client_for
        self._client = self._client_for = None
        self._client_users = 0
        if self._client_expiry:
            self._client_expiry.cancel()
            self._client_expiry = None
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return None
        if client is None or owner[0] is not loop:
            return None

        async def close() -> None:
            try:
                async with asyncio.timeout(_CLOSE_TIMEOUT_S):
                    await client.aclose()
            except Exception:  # noqa: BLE001
                pass  # Already out of use. A broken socket has nothing left to protect.

        task = loop.create_task(close())
        _CLOSING.add(task)
        task.add_done_callback(_CLOSING.discard)
        return task

    def _request(self, prompt: str, system: str, frame_jpeg: bytes | None) -> tuple[dict, dict]:
        raise NotImplementedError

    def _decode(self, chunk: dict) -> tuple[str, bool]:
        """Return a text fragment and whether the provider completed the message."""
        raise NotImplementedError

    def _read_usage(self, chunk: dict, usage: dict) -> None:
        """Collect provider accounting fields without inferring usage from output text."""
        raise NotImplementedError

    async def stream_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
        on_fragment: Callable[[str], Awaitable[None]] | None = None,
        on_usage: Callable[[int, int, int, int], None] | None = None,
        capture: PlanUsage | None = None,
        before_send: Callable[[], None] | None = None,
        on_retry: Callable[[], None] | None = None,
        on_unsent: Callable[[], None] | None = None,
        on_sent: Callable[[float, bool], None] | None = None,
        on_complete: Callable[[], None] | None = None,
    ) -> AsyncGenerator[str, None]:
        url = self.endpoint_url()
        owner = asyncio.get_running_loop(), self.transport, url, self.api_key()
        if self._client_for != owner:
            self.close_connection()
        self._validate_destination(url)
        headers, payload = self._request(prompt, system, frame_jpeg)
        headers["Accept-Encoding"] = "identity"
        tail = ""
        size = 0
        usage: dict = {}
        waiting_for_usage = False
        for attempt in range(2):
            retrying = False
            finished = False
            async with _http_stream() as stack:
                keep = self._keeps_connection
                if keep:
                    client = self._borrow_client(owner)
                    stack.push(lambda kind, *_: self._return_client(client, (not finished) or kind is not None))
                else:
                    client = await stack.enter_async_context(self._new_client())
                self._validate_destination(url)
                if attempt == 0:
                    if before_send:
                        before_send()
                elif on_retry:
                    on_retry()
                elif before_send:
                    before_send()
                call = None
                unsent = False

                def mark_sent():
                    nonlocal call
                    if capture is not None and call is None:
                        call = capture.sent(self.spec.full_name)

                opened = False
                sending = False
                sending_ns = time.monotonic_ns()

                async def trace(event: str, _info: dict) -> None:
                    nonlocal opened, sending
                    if ".send_request_headers." in event or ".send_request_body." in event:
                        sending = True
                    opened = opened or event == "connection.connect_tcp.started"
                    if event.endswith(".send_request_body.complete"):
                        mark_sent()
                        if on_sent:
                            on_sent((time.monotonic_ns() - sending_ns) / 1e6, not opened)

                try:
                    resp = await stack.enter_async_context(client.stream(
                        "POST", url, headers=headers, json=payload, extensions={"trace": trace}))
                    mark_sent()  # A response proves submission even without transport tracing.
                except (httpx.ConnectError, httpx.ConnectTimeout, httpx.PoolTimeout):
                    # A reused connection or missing trace cannot prove a read/write
                    # failure was unsent. Retry only pre-send connection acquisition.
                    if sending:
                        raise
                    unsent = True
                    if on_unsent:
                        on_unsent()
                    if attempt == 0:
                        retrying = True
                    else:
                        raise
                finally:
                    if capture is not None and call is None and not unsent:
                        # No proof that bytes left. Never report a guessed inventory.
                        capture.complete = False
                if not retrying:
                    self._check_redirect(url, resp)
                    resp.raise_for_status()
                    if resp.headers.get("content-encoding", "identity").lower() != "identity":
                        raise ValueError("Unsupported planner stream encoding")
                    async with aclosing(_sse_data(resp)) as events:
                        async for data in events:
                            if data.strip() == self.done_marker:
                                break
                            chunk = json.loads(data)
                            if not isinstance(chunk, dict):
                                raise ValueError("Invalid planner event")
                            _check_no_nested_tool_payload(chunk)
                            if "error" in chunk or chunk.get("type") == "error":
                                raise ValueError("Planner stream error")
                            self._read_usage(chunk, usage)
                            if waiting_for_usage:
                                if chunk.get("choices"):
                                    raise ValueError("Unexpected planner choice after completion")
                                continue
                            delta, done = self._decode(chunk)
                            if delta:
                                delta.encode("utf-8")  # reject escaped lone surrogates
                                if on_fragment:
                                    await on_fragment(delta)
                                size += len(delta)
                                if size > _MAX_OUTPUT_CHARS:
                                    raise ValueError("Planner output too large")
                                *lines, tail = (tail + delta).split("\n")
                                for line in lines:
                                    if line.strip():
                                        _check_no_nested_tool_line(line)
                                        yield line.strip()
                            if done:
                                if on_complete:
                                    on_complete()
                                if payload.get("stream_options", {}).get("include_usage") is True:
                                    waiting_for_usage = True
                                    # The provider has confirmed the end of the text. Only its token
                                    # count is still to come, and the last command need not wait for it.
                                    # An error after this point still stops the plan before its next step.
                                    line, tail = tail.strip(), ""
                                    if line:
                                        _check_no_nested_tool_line(line)
                                        yield line
                                else:
                                    break
                        else:
                            raise _EmptyReply("Planner disconnected before completion")
                        inputs, outputs = usage.get("input"), usage.get("output")
                        read, creation = usage.get("read", 0), usage.get("creation", 0)
                        if (call is not None and usage.get("explicit_cache")
                                and all(type(n) is int and n >= 0 for n in (inputs, outputs, read, creation))
                                and read + creation <= inputs):
                            call["model"] = _tier(self.spec.full_name, inputs)
                            call["usage"] = dict(ordinary_input_tokens=inputs - read - creation,
                                                 cache_read_input_tokens=read,
                                                 cache_creation_input_tokens=creation, output_tokens=outputs)
                        if (on_usage and type(inputs) is int and inputs > 0
                                and type(outputs) is int and outputs > 0
                                and type(read) is int and type(creation) is int
                                and min(read, creation) >= 0 and read + creation <= inputs):
                            on_usage(inputs, outputs, read, creation)
                        if not keep:
                            await stack.aclose()
                        if tail.strip():
                            _check_no_nested_tool_line(tail)
                            yield tail.strip()
                        if keep:
                            # The step above is already on its way. Nothing read here is used.
                            try:
                                async with asyncio.timeout(_DRAIN_S):
                                    async for _ in events:
                                        pass
                            except Exception:  # noqa: BLE001
                                pass  # Closing an unfinished reply drops its connection.
                    finished = True
                    return


class OpenAICompatibleAdapter(_SSEAdapter):
    """Thin SSE streaming adapter for OpenAI, OpenRouter, Ollama, LM Studio, and vLLM."""

    done_marker = "[DONE]"

    def endpoint_url(self) -> str:
        return f"{(self.spec.base_url or '').rstrip('/')}/chat/completions"

    def _request(self, prompt: str, system: str, frame_jpeg: bytes | None) -> tuple[dict, dict]:
        headers: dict[str, str] = {"Content-Type": "application/json"}
        if key := self.api_key():
            headers["Authorization"] = f"Bearer {key}"
        elif self.spec.vendor in {"deepseek", "compatible"}:
            raise PermissionError("Add a key for this account")

        user_content: Any
        if frame_jpeg:
            user_content = [{"type": "text", "text": prompt}]
            for caption, jpeg in captioned_images(frame_jpeg):
                if caption:
                    user_content.append({"type": "text", "text": caption})
                b64 = base64.b64encode(jpeg).decode("ascii")
                user_content.append({"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{b64}"}})
        else:
            user_content = prompt

        payload = {
            "model": self.spec.model,
            "stream": True,
            "temperature": 0.0,
            "max_tokens": _MAX_OUTPUT_TOKENS,
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user_content},
            ],
        }
        if self.spec.vendor == "deepseek":
            payload["thinking"] = {"type": "disabled"}
        if self.spec.vendor in {"deepseek", "compatible"}:
            payload["stream_options"] = {"include_usage": True}
        if self.spec.vendor == "compatible" and self.spec.base_url == XAI_BASE_URL:
            payload["max_completion_tokens"] = payload.pop("max_tokens")
            if self.spec.model == "grok-4.3":
                # xAI bills reasoning outside the output cap. Only this model can turn it off.
                # https://docs.grok.com/developers/model-capabilities/text/reasoning
                payload["reasoning_effort"] = "none"
        if self.spec.vendor == "openai" and self.endpoint_url() == f"{DEFAULT_BASE_URLS['openai']}/chat/completions":
            payload["stream_options"] = {"include_usage": True}
            if self.spec.full_name in _RATES:
                payload.pop("temperature")
                payload["max_completion_tokens"] = payload.pop("max_tokens")
        return headers, payload

    def _decode(self, chunk: dict) -> tuple[str, bool]:
        choices = chunk.get("choices") or []
        if not choices:
            return "", False
        choice, = choices
        if choice.get("index", 0) != 0:
            raise ValueError("Unexpected planner choice")
        reason = choice.get("finish_reason")
        if reason not in (None, "stop"):
            raise ValueError("Incomplete planner response")
        return (choice.get("delta") or {}).get("content") or "", reason == "stop"

    def _read_usage(self, chunk: dict, usage: dict) -> None:
        reported = chunk.get("usage")
        if isinstance(reported, dict):
            inputs, outputs = reported.get("prompt_tokens"), reported.get("completion_tokens")
            if self.spec.vendor == "compatible" and self.spec.base_url == XAI_BASE_URL:
                # xAI reports billed reasoning beside completion_tokens, not inside them.
                extra = reported.get("completion_tokens_details")
                extra = extra.get("reasoning_tokens", 0) if isinstance(extra, dict) else 0
                outputs = outputs + extra if type(outputs) is int and type(extra) is int and extra >= 0 else None
            if "total_tokens" in reported and (
                type(inputs) is not int or type(outputs) is not int
                or type(reported["total_tokens"]) is not int or reported["total_tokens"] != inputs + outputs
            ):
                usage.clear()
            else:
                details = reported.get("prompt_tokens_details") or {}
                if isinstance(details, dict):
                    read = reported.get("prompt_cache_hit_tokens", 0) if self.spec.vendor == "deepseek" else 0
                    usage["explicit_cache"] = ("cache_write_tokens" in details and (
                        "cached_tokens" in details or
                        (self.spec.vendor == "deepseek" and "prompt_cache_hit_tokens" in reported)))
                    usage.update(input=inputs, output=outputs, read=details.get("cached_tokens", read),
                                 creation=details.get("cache_write_tokens", 0))


class AnthropicAdapter(_SSEAdapter):
    """Thin SSE streaming adapter for Anthropic Messages API."""

    def endpoint_url(self) -> str:
        return f"{(self.spec.base_url or 'https://api.anthropic.com/v1').rstrip('/')}/messages"

    def _request(self, prompt: str, system: str, frame_jpeg: bytes | None) -> tuple[dict, dict]:
        key = self.api_key()
        if not key:
            raise RuntimeError("Missing ANTHROPIC_API_KEY")
        headers = {
            "x-api-key": key,
            "anthropic-version": "2023-06-01",
            "content-type": "application/json",
        }
        content: list[dict[str, Any]] = [{"type": "text", "text": prompt}]
        for caption, jpeg in captioned_images(frame_jpeg) if frame_jpeg else ():
            if caption:
                content.append({"type": "text", "text": caption})
            content.append(
                {
                    "type": "image",
                    "source": {
                        "type": "base64",
                        "media_type": "image/jpeg",
                        "data": base64.b64encode(jpeg).decode("ascii"),
                    },
                }
            )
        # Only static system instructions, never the observation or request.
        # https://platform.claude.com/docs/en/build-with-claude/prompt-caching
        cacheable = (system and self.spec.full_name in CACHE_RATES
                     and self.endpoint_url() == "https://api.anthropic.com/v1/messages")
        payload = {
            "model": self.spec.model,
            "max_tokens": _MAX_OUTPUT_TOKENS,
            "stream": True,
            "system": [{"type": "text", "text": system,
                        "cache_control": {"type": "ephemeral", "ttl": "5m"}}] if cacheable else system,
            "messages": [{"role": "user", "content": content}],
        }
        return headers, payload

    def _decode(self, chunk: dict) -> tuple[str, bool]:
        kind = chunk.get("type")
        if kind == "content_block_start":
            return chunk["content_block"].get("text", ""), False
        if kind == "content_block_delta":
            return chunk["delta"].get("text", ""), False
        if kind == "message_delta" and chunk["delta"].get("stop_reason") not in (None, "end_turn", "stop_sequence"):
            raise ValueError("Incomplete planner response")
        return "", kind == "message_stop"

    def _read_usage(self, chunk: dict, usage: dict) -> None:
        if chunk.get("type") == "message_start":
            message = chunk.get("message")
            reported = message.get("usage") if isinstance(message, dict) else None
            if isinstance(reported, dict):
                counts = [reported.get("input_tokens"), reported.get("cache_creation_input_tokens", 0),
                          reported.get("cache_read_input_tokens", 0)]
                if all(type(count) is int and count >= 0 for count in counts):
                    creation = reported.get("cache_creation") or {}
                    if (isinstance(creation, dict) and not creation.get("ephemeral_1h_input_tokens")
                            and creation.get("ephemeral_5m_input_tokens", counts[1]) == counts[1]):
                        usage["explicit_cache"] = ("cache_creation_input_tokens" in reported
                                                   and "cache_read_input_tokens" in reported)
                        usage.update(input=sum(counts), creation=counts[1], read=counts[2])
        elif chunk.get("type") == "message_delta" and isinstance(reported := chunk.get("usage"), dict):
            usage["output"] = reported.get("output_tokens")


class GeminiAdapter(_SSEAdapter):
    """Thin SSE streaming adapter for Google Gemini API."""

    def endpoint_url(self) -> str:
        base = (self.spec.base_url or "https://generativelanguage.googleapis.com/v1beta").rstrip("/")
        return f"{base}/models/{self.spec.model}:streamGenerateContent?alt=sse"

    def _request(self, prompt: str, system: str, frame_jpeg: bytes | None) -> tuple[dict, dict]:
        key = self.api_key()
        if not key:
            raise RuntimeError("Missing GEMINI_API_KEY")
        parts: list[dict[str, Any]] = [{"text": prompt}]
        for caption, jpeg in captioned_images(frame_jpeg) if frame_jpeg else ():
            if caption:
                parts.append({"text": caption})
            parts.append(
                {
                    "inline_data": {
                        "mime_type": "image/jpeg",
                        "data": base64.b64encode(jpeg).decode("ascii"),
                    }
                }
            )
        payload = {
            "system_instruction": {"parts": [{"text": system}]},
            "contents": [{"role": "user", "parts": parts}],
            "generationConfig": {"maxOutputTokens": _MAX_OUTPUT_TOKENS},
        }
        return {"x-goog-api-key": key}, payload

    def _decode(self, chunk: dict) -> tuple[str, bool]:
        candidates = chunk.get("candidates") or []
        if not candidates:
            return "", False
        candidate, = candidates
        if candidate.get("index", 0) != 0:
            raise ValueError("Unexpected planner candidate")
        reason = candidate.get("finishReason")
        if reason not in (None, "STOP"):
            raise ValueError("Incomplete planner response")
        parts = candidate.get("content", {}).get("parts", [])
        return "".join(p.get("text", "") for p in parts if not p.get("thought")), reason == "STOP"

    def _read_usage(self, chunk: dict, usage: dict) -> None:
        reported = chunk.get("usageMetadata")
        if isinstance(reported, dict):
            inputs, total = reported.get("promptTokenCount"), reported.get("totalTokenCount")
            usage.update(input=inputs, read=reported.get("cachedContentTokenCount", 0),
                         output=total - inputs if type(inputs) is int and type(total) is int else None)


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
            raise subscription.SubscriptionError(
                code, readiness.detail, reset_at=getattr(evidence, "reset_at", None)
            )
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
                images = captioned_images(frame) if frame is not None else []
                if any(subscription.image_mime_type(image) is None for _, image in images):
                    raise subscription.SubscriptionError("unsupported", "Subscription planner images must be JPEG or PNG.")
                before_prompt()
                # These hosts take pictures as a plain list, so number the captions.
                captions = [f"Image {i}: {caption}" for i, (caption, _) in enumerate(images, 1) if caption]
                return await adapter.complete(
                    model=self.spec.model, system=system, user="\n".join([prompt, *captions]),
                    images=[image for _, image in images],
                    **({"allow_provider_managed_billing": True} if managed_billing else {}),
                )


def validate_subscription_chain(specs: list[ProviderSpec]) -> bool:
    if "CANOPY_CLAUDE_SDK_KEY" in os.environ and specs and specs != [
        parse_provider_spec("anthropic:claude-sonnet-5-6")
    ]:
        raise ValueError("Claude SDK requires a single approved Anthropic route")

    if len(specs) > 1 and any(s.vendor in {"deepseek", "compatible"} for s in specs):
        raise ValueError("Choose this API account on its own.")
    has_subscription = any(s.vendor in subscription.SUBSCRIPTION_ROUTES for s in specs)
    if has_subscription and any(
        s.vendor not in subscription.SUBSCRIPTION_ROUTES
        or s.base_url is not None or s.key_env is not None
        for s in specs
    ):
        raise ValueError("Subscription chains support subscription routes only.")
    return has_subscription


def build_adapter(
    spec: ProviderSpec,
    *,
    egress: EgressPolicy | None = None,
    transport: httpx.AsyncBaseTransport | None = None,
) -> BaseAdapter:
    if spec.vendor in subscription.SUBSCRIPTION_ROUTES:
        return SubscriptionPlannerAdapter(spec, egress=egress)
    if spec.vendor.strip().lower() == "fake":
        raise ValueError("Unsupported planner provider")
    if spec.vendor == "anthropic":
        return AnthropicAdapter(spec, egress=egress, transport=transport)
    if spec.vendor == "gemini":
        return GeminiAdapter(spec, egress=egress, transport=transport)
    return OpenAICompatibleAdapter(spec, egress=egress, transport=transport)


@dataclass(slots=True)
class _CircuitState:
    failures: int = 0
    open_until: float = 0.0
    succeeded: bool = False


async def _batch_lines(lines: list[str]) -> AsyncGenerator[str, None]:
    for line in lines:
        yield line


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
        sharing: Callable[[str], tuple[bool, bool]] | None = None,
    ) -> None:
        if any(s.vendor in LOCAL_VENDORS and "cloud" in s.model.lower() for s in specs):
            raise ValueError("Choose a downloaded local model")
        self.specs = specs
        # Returns (names and text, pictures) for a vendor. A session always sets it.
        self.sharing = sharing
        # Reviewed app notes for a vendor, or None. Called only where notes_allowed is true.
        self.notes_for: Callable[[str], str | None] | None = None
        self.notes_allowed: Callable[[str], bool] = is_local
        # A shared cell, because each planner turn runs in a copied context.
        self._notes_company: ContextVar[list[str | None] | None] = ContextVar("notes_company", default=None)
        self.has_subscription = validate_subscription_chain(specs)
        self.subscription_allow_cloud = subscription_allow_cloud
        self.subscription_allow_fallback = subscription_allow_fallback
        if subscription_provider_billing is not None and (
            subscription_provider_billing not in subscription.SUBSCRIPTION_ROUTES - {"claude-code"}
            or not specs or subscription_provider_billing != specs[0].vendor
        ):
            raise ValueError("Provider-managed billing must name the explicitly selected primary subscription route.")
        self.subscription_provider_billing = subscription_provider_billing
        self.subscription_snapshot = subscription_snapshot
        self.subscription_audit = subscription_audit
        self.usage_plan: ContextVar[PlanUsage | None] = ContextVar("usage_plan", default=None)
        self._task_route: ContextVar[int | None] = ContextVar("task_route", default=None)
        self.budget = budget or BudgetGuard()
        self.budget.subscription_plan = self.has_subscription
        self.budget.provider_managed_plan = subscription_provider_billing is not None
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

    @property
    def primary_unavailable(self) -> bool:
        return bool(self.specs and self.specs[0].full_name in UNAVAILABLE)

    @property
    def primary_price_unknown(self) -> bool:
        if not self.specs or self.has_subscription:
            return False
        primary = self.specs[0]
        if primary.compatible:
            return primary.compatible.rates is None
        return _price_key(primary.vendor, primary.model) not in MODEL_PRICING_PER_1M

    def select_subscription(self, specs: list[ProviderSpec], *, managed_billing: bool = False) -> None:
        self.has_subscription = validate_subscription_chain(specs)
        self.close_connections()
        self.budget.subscription_plan = self.has_subscription
        self.budget.provider_managed_plan = managed_billing
        self.specs = specs
        self.adapters = [build_adapter(spec, egress=self.egress) for spec in specs]
        self._circuits = {spec.full_name: _CircuitState() for spec in specs}
        self.subscription_allow_cloud = True
        self.subscription_allow_fallback = len(specs) > 1
        self.subscription_provider_billing = specs[0].vendor if managed_billing else None
        if self._task_route.get() is not None:
            self._task_route.set(0)

    def for_conversation(self, snapshot: Callable[[], object]) -> ModelRouter:
        """The same models, limits and notes tie, for a question asked while a task is planning.

        Its connections, timing and failures stay its own, so a question cannot disturb the
        task's next step. The caller closes its connections.
        """
        router = copy(self)
        router.adapters = [build_adapter(a.spec, egress=self.egress, transport=a.transport) for a in self.adapters]
        router._circuits = {spec.full_name: _CircuitState() for spec in self.specs}
        router.last_timing = None
        router.before_planner_turn = router.on_planner_success = None
        router.subscription_snapshot = snapshot
        return router

    def close_connections(self) -> list[asyncio.Task]:
        """No open model connection outlives Stop, sign-out or a change of model."""
        return [task for adapter in self.adapters if isinstance(adapter, _SSEAdapter)
                and (task := adapter.close_connection())]

    @contextmanager
    def task_scope(self, notes_company: str | None = None):
        """One task. A resumed task passes the company that already used its app notes."""
        usage_token = self.usage_plan.set(None)
        token = self._task_route.set(0)
        tie = [notes_company]
        notes = self._notes_company.set(tie)
        try:
            yield tie
        finally:
            self._notes_company.reset(notes)
            self.usage_plan.reset(usage_token)
            self._task_route.reset(token)

    @property
    def notes_tie(self) -> list[str | None] | None:
        """The running task's own record of notes_company. It outlives the scope for a later resume."""
        return self._notes_company.get()

    @property
    def notes_company(self) -> str | None:
        """Who may continue this task once a reply used the user's notes: one company, or only THIS_MAC."""
        cell = self._notes_company.get()
        return cell[0] if cell else None

    @notes_company.setter
    def notes_company(self, company: str | None) -> None:
        cell = self._notes_company.get()
        if cell is None:
            raise RuntimeError("Notes need a task")
        cell[0] = company

    def _is_open(self, name: str, now: float) -> bool:
        st = self._circuits[name]
        return st.open_until > now

    def local_health(self) -> dict[str, str]:
        """Passive observations only. Never probe, discover or select another endpoint."""
        now = time.monotonic()
        result = {}
        for spec in self.specs:
            if spec.vendor in LOCAL_VENDORS:
                state = self._circuits[spec.full_name]
                result[spec.full_name] = (
                    "cooldown" if state.open_until > now else
                    "retry" if state.failures else "healthy" if state.succeeded else "unknown"
                )
        return result

    def _record_failure(self, name: str) -> None:
        state = self._circuits[name]
        state.failures += 1
        if state.failures >= self.failure_threshold:
            state.open_until = time.monotonic() + self.cooldown_s

    def _validate_adapter(self, adapter: BaseAdapter) -> None:
        vendor = adapter.spec.vendor
        if self.egress.local_only_mode and vendor not in LOCAL_VENDORS:
            raise EgressViolation(f"Local-only privacy mode blocks remote vendor {vendor!r}")
        url = adapter.endpoint_url()
        if url:
            if vendor in {"deepseek", "compatible"}:
                adapter._validate_destination(url)
            else:
                self.egress.validate_url(url, vendor=vendor)

    def outbound_prompt(self, provider: str, prompt: str) -> str:
        """The exact version of this prompt that this recipient may get now."""
        return prompt_for(prompt, self.sharing is not None and self.sharing(vendor_of(provider))[0])

    def tied_elsewhere(self, vendor: str) -> bool:
        tied = self.notes_company
        return tied is not None and not is_local(vendor) and COMPANIES.get(vendor) != tied

    def _outbound(self, vendor: str, prompt: str, frame_jpeg: bytes | None, role: str) -> tuple[str, bool]:
        """The prompt for this recipient, and whether it carries app notes."""
        if self.tied_elsewhere(vendor):
            raise SharingOffError("This task used your app notes, so Pip did not continue it with another company.")
        if frame_jpeg and self.sharing is not None and not self.sharing(vendor)[1]:
            raise SharingOffError(pictures_needed(vendor))
        text = self.outbound_prompt(vendor, prompt)
        # Outside a task there is nothing to tie to one company, so notes stay here.
        if (role == "planner" and self.notes_for is not None and self._notes_company.get() is not None
                and self.notes_allowed(vendor) and (notes := self.notes_for(vendor))):
            return with_notes(text, notes), True
        return text, False

    async def stream_plan(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
        role: str = "planner",
    ) -> tuple[str, list[str], float]:
        """Collect a full response for verification and other batch consumers."""
        return await self.collect_plan(self.stream_plan_lines(
            prompt=prompt, system=system, frame_jpeg=frame_jpeg, role=role,
        ))

    async def collect_plan(self, source: AsyncGenerator[tuple[str, str, float], None]) -> tuple[str, list[str], float]:
        lines: list[str] = []
        async with aclosing(source) as stream:
            async for name, line, elapsed_ms in stream:
                lines.append(line)
        timing = self.last_timing
        if timing:
            elapsed_ms = (timing["completed_ns"] - timing["started_ns"]) / 1e6
        return name, lines, elapsed_ms

    async def stream_plan_lines(
        self,
        *,
        prompt: str,
        system: str = CANOPY_PLANNER_SYSTEM_PROMPT,
        frame_jpeg: bytes | None = None,
        role: str = "planner",
        timeout_s: float = 45.0,
        on_submit: Callable[[str], None] | None = None,
    ) -> AsyncGenerator[tuple[str, str, float], None]:
        """Yield (provider, complete line, elapsed ms). Use aclosing when stopping early.

        on_submit audits each non-subscription attempt just before sending.
        Subscription attempts use the existing subscription_audit hook.
        """
        source = await self.prepare_plan_lines(prompt=prompt, system=system, frame_jpeg=frame_jpeg,
                                               role=role, timeout_s=timeout_s, on_submit=on_submit)
        async with aclosing(source):
            async for item in source:
                yield item

    async def prepare_plan_lines(
        self, *, prompt: str, system: str, frame_jpeg: bytes | None,
        role: str = "planner", timeout_s: float = 45.0, on_submit: Callable[[str], None] | None = None,
        check_current: Callable[[], None] | None = None,
    ) -> AsyncGenerator[tuple[str, str, float], None]:
        """Resolve switches before planning. check_current runs before every send, including retries."""
        self.last_timing = None
        if not math.isfinite(timeout_s) or timeout_s <= 0:
            raise ValueError("Planner timeout must be finite and positive")
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout_s
        snapshot = self.subscription_snapshot() if self.subscription_snapshot else None
        adapters = self.adapters
        if self.before_planner_turn:
            async with asyncio.timeout_at(deadline):
                await self.before_planner_turn()
        if not self.adapters:
            raise ValueError("no_model")
        # A retired choice requires reselection even if privacy or cooldown would skip it.
        if self.primary_unavailable:
            raise ModelUnavailableError()
        if frame_jpeg:
            if self.adapters is not adapters:
                raise ImageRouteError()
            primary = adapters[0].spec
            if primary.vendor in {"deepseek", "compatible"}:
                entry = _RATES.get(primary.full_name)
                if not entry or not entry.vision:
                    raise ImageRouteError()
        return self._prepared_lines(prompt, system, frame_jpeg, role, on_submit, deadline, snapshot, self.adapters,
                                    check_current)

    async def _prepared_lines(
        self, prompt: str, system: str, frame_jpeg: bytes | None, role: str,
        on_submit: Callable[[str], None] | None, deadline: float, snapshot: object, adapters: list[BaseAdapter],
        check_current: Callable[[], None] | None,
    ) -> AsyncGenerator[tuple[str, str, float], None]:
        loop = asyncio.get_running_loop()
        self.budget.check_before_call()
        now = time.monotonic()
        last_err: Exception | None = None
        egress_err: EgressViolation | None = None

        image_allowance = 0
        if frame_jpeg:
            # https://api-docs.deepseek.com/guides/vision/#token-usage
            image_allowance = 1024 if adapters[0].spec.vendor == "deepseek" else 256
            if adapters[0].spec.vendor not in _MULTI_IMAGE_VENDORS:
                frame_jpeg = bytes(frame_jpeg)
            # Every earlier picture adds its own tokens and a caption.
            image_allowance += 512 * len(earlier_frames(frame_jpeg))
        start = self._task_route.get() or 0
        end = len(adapters)
        if self.has_subscription and not self.subscription_allow_fallback:
            end = 1
        # A shared frame is scoped to the selected primary route. Permission
        # to fall back for text does not authorize a second image recipient.
        if frame_jpeg:
            end = 1
            if start != 0:
                raise ImageRouteError()

        def check_turn() -> None:
            if self.adapters is not adapters:
                raise EgressViolation("Planner route changed during inference")
            if loop.time() >= deadline:
                raise TimeoutError
            if (task := asyncio.current_task()) and task.cancelling():
                raise asyncio.CancelledError

        # Never turn a local stall or ambiguous disconnect into cloud consent.
        local_chain = all(a.spec.vendor in LOCAL_VENDORS for a in adapters[:end])
        skipped_company = False
        for index in range(start, end):
            check_turn()
            adapter = adapters[index]
            # Resume starts at index zero even when a backup used the notes.
            # Only select the bound company, within the existing route limits.
            vendor = adapter.spec.vendor
            if self.notes_company is not None and self.notes_company != (
                    THIS_MAC if is_local(vendor) else COMPANIES.get(vendor)):
                skipped_company = True
                continue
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

            # Each recipient gets only what the user allowed for that company.
            text, has_notes = self._outbound(adapter.spec.vendor, prompt, frame_jpeg, role)
            # Use a conservative text allowance for admission. Provider framing
            # and image tokenization can still vary.
            input_allowance = max(1, len(text.encode("utf-8")) + len(system.encode("utf-8"))) + image_allowance

            sdk = "CANOPY_CLAUDE_SDK_KEY" in os.environ
            if sdk:
                validate_subscription_chain([adapter.spec])
                input_allowance += 4096  # SDK framing, tool schema and CLI instructions.
            # 2. Reserve upper-bound spend before any bytes leave.
            async with asyncio.timeout_at(deadline):
                res = await self.budget.reserve_recorded(
                    adapter.spec.vendor, input_allowance, _MAX_OUTPUT_TOKENS,
                    model=adapter.spec.model, role=role, server=adapter.spec.compatible,
                )

            started_ns = time.monotonic_ns()
            timing = self.last_timing = {
                "clock_origin": "brain.monotonic",
                "provider": name,
                "started_ns": started_ns,
                "prompt_chars": len(text),
                "shared_text": isinstance(prompt, ScreenPrompt) and text == prompt.shared,
                "first_output_ns": None,
                "first_line_ns": None,
                "completed_ns": None,
                "transport_ms": None,
                "connection_reused": None,
                "reply_complete": False,
                "ok": False,
                "error": None,
            }
            is_subscription = isinstance(adapter, SubscriptionPlannerAdapter)
            is_sse = isinstance(adapter, _SSEAdapter)
            capture = self.usage_plan.get()
            if capture is not None:
                capture.pending += 1
            submitted = False
            subscription_confirmed = False
            output_chars = 0
            count = 0
            usage: tuple[int, int, int, int] | None = None
            managed_billing = index == 0 and self.subscription_provider_billing == adapter.spec.vendor

            def check_prompt_guards() -> None:
                check_turn()
                if check_current is not None:
                    check_current()
                self._validate_adapter(adapter)
                if self.subscription_snapshot and self.subscription_snapshot() != snapshot:
                    raise EgressViolation("The authorized observation changed during provider discovery.")
                # Last check before any bytes leave. The choice may have changed since.
                if self._outbound(adapter.spec.vendor, prompt, frame_jpeg, role) != (text, has_notes):
                    raise SharingOffError("Sharing changed before Pip sent this step. Nothing was sent.")
                if not is_subscription and adapter.spec.vendor not in LOCAL_VENDORS:
                    self.budget.check_api_price()

            def before_prompt() -> None:
                nonlocal submitted
                check_prompt_guards()
                if is_subscription and self.subscription_audit:
                    self.subscription_audit(name, text, frame_jpeg is not None)
                if not is_subscription and on_submit is not None:
                    try:
                        on_submit(name)
                    except Exception:
                        raise EgressViolation("Planner submission audit failed") from None
                submitted = True
                if capture is not None and not (is_sse or is_subscription):
                    capture.complete = False
                if managed_billing:
                    self.budget.provider_managed_attempts += 1

            def retry_prompt() -> None:
                nonlocal submitted
                check_prompt_guards()
                submitted = True

            def mark_unsent() -> None:
                nonlocal submitted
                submitted = False

            def fail(exc: BaseException, reason: str) -> None:
                timing["error"] = type(exc).__name__
                if submitted:
                    self.budget.mark_pending(res, reason=reason)
                else:
                    self.budget.release(res, reason=reason)

            first_read: asyncio.Timeout | None = None

            async def fragment(text: str) -> None:
                nonlocal output_chars
                if text and has_notes and self.notes_company is None:
                    self.notes_company = COMPANIES.get(adapter.spec.vendor, THIS_MAC)
                if text and timing["first_output_ns"] is None:
                    timing["first_output_ns"] = time.monotonic_ns()
                    # A prefix (even without a newline) commits this turn to one provider.
                    if first_read is not None and not first_read.expired():
                        first_read.reschedule(deadline)
                output_chars += len(text)
                if output_chars > _MAX_OUTPUT_CHARS:
                    raise ValueError("Planner output too large")

                if is_sse and role == "planner" and (preview := planner_preview()):
                    check_turn()
                    await preview.fragment(text)

            def record_usage(inputs: int, outputs: int, read: int, creation: int) -> None:
                nonlocal usage
                usage = inputs, outputs, read, creation

            def sent(elapsed_ms: float, reused: bool) -> None:
                timing.update(transport_ms=elapsed_ms, connection_reused=reused)

            def complete() -> None:
                timing["reply_complete"] = True

            def account() -> None:
                if usage is not None:
                    self.budget.settle(res, *usage)
                else:
                    self.budget.mark_usage_unknown(res)

            try:
                check_turn()
                if sdk:
                    from .claude_session import ClaudeSession
                    timing["transport"] = "claude-agent-sdk-api"
                    async with asyncio.timeout_at(deadline):
                        result = await ClaudeSession().plan(
                            os.environ["CANOPY_CLAUDE_SDK_KEY"], text, system, frame_jpeg, before_prompt)
                    check_prompt_guards()
                    counts = [result.usage.get(k) for k in (
                        "input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")]
                    if not all(type(n) is int and n >= 0 for n in counts):
                        raise ValueError("Invalid SDK usage")
                    record_usage(*counts)
                    if capture is not None:
                        capture.sent(name)
                    complete()
                    await fragment(result.summary)
                    source = _batch_lines([result.summary])
                elif is_subscription:
                    async with asyncio.timeout_at(deadline):
                        output = await adapter.plan(
                            prompt=text, system=system, frame=frame_jpeg,
                            before_prompt=before_prompt, allow_cloud=self.subscription_allow_cloud,
                            managed_billing=managed_billing,
                        )
                    # before_prompt precedes host-side model and billing checks.
                    # A returned reply confirms inference even if parsing fails.
                    if capture is not None:
                        capture.sent(name)
                        subscription_confirmed = True
                    await fragment(output)
                    lines = [line.strip() for line in output.splitlines() if line.strip()]
                    if len(lines) > _MAX_LINES:
                        raise ValueError("Too many planner lines")
                    for line in lines:
                        _check_no_nested_tool_line(line)
                    source = _batch_lines(lines)
                elif is_sse:
                    source = adapter.stream_lines(
                        prompt=text, system=system, frame_jpeg=frame_jpeg,
                        before_send=before_prompt, on_retry=retry_prompt, on_unsent=mark_unsent,
                        on_fragment=fragment, on_usage=record_usage, on_sent=sent,
                        on_complete=complete, **({"capture": capture} if capture is not None else {}),
                    )
                else:
                    before_prompt()
                    source = adapter.stream_lines(prompt=text, system=system, frame_jpeg=frame_jpeg)

                async with aclosing(source):
                    while True:
                        # Never leave a timeout armed on the caller during a yield.
                        check_turn()
                        read_deadline = deadline
                        if local_chain and not count and index + 1 < end:
                            # Split remaining time among explicitly selected, eligible locals.
                            now_read = loop.time()
                            backups = sum(not self._is_open(a.spec.full_name, now)
                                          for a in adapters[index + 1:end])
                            if backups:
                                read_deadline = now_read + (deadline - now_read) / (1 + backups)
                        async with asyncio.timeout_at(read_deadline) as timer:
                            first_read = timer if read_deadline < deadline else None
                            line = await anext(source, None)
                        first_read = None
                        check_turn()
                        if line is None:
                            break
                        if not (is_sse or is_subscription):
                            await fragment(line)
                        count += 1
                        if count > _MAX_LINES or line.splitlines() != [line]:
                            raise ValueError("Invalid planner line")
                        _check_no_nested_tool_line(line)
                        ready_ns = time.monotonic_ns()
                        if count == 1:
                            timing["first_line_ns"] = ready_ns
                            if self.on_planner_success:
                                async with asyncio.timeout_at(deadline):
                                    await self.on_planner_success(name)
                                check_turn()
                        self.last_timing = timing
                        yield name, line, (ready_ns - started_ns) / 1e6
                if not count:
                    raise _EmptyReply("Provider returned no command")
                account()
                timing["ok"] = True
                self._circuits[name] = _CircuitState(succeeded=True)
                return
            except GeneratorExit:
                # The provider may have generated an unread suffix.
                account()
                timing["ok"] = True
                self._circuits[name] = _CircuitState()
                raise
            except (asyncio.CancelledError, TimeoutError) as exc:
                reason = "cancelled" if isinstance(exc, asyncio.CancelledError) else "timeout"
                fail(exc, reason if submitted else reason + "_before_prompt")
                if reason == "timeout" and submitted and local_chain and self.adapters is adapters:
                    self._record_failure(name)
                    if not count and not output_chars and index + 1 < end:
                        check_turn()
                        last_err = exc
                        continue
                raise
            except subscription.SubscriptionError as exc:
                fail(exc, exc.code)
                if frame_jpeg and not submitted and exc.code == "missing_capability":
                    raise ImageRouteError() from None
                # Only an explicitly authorized, known quota refusal before any
                # planner output may advance the task-local subscription route.
                if (not is_subscription or count or output_chars
                        or exc.code != "quota_exhausted" or index + 1 >= end):
                    raise
                if self._task_route.get() is not None:
                    self._task_route.set(index + 1)
                continue
            except (BudgetExceededError, EgressViolation, UnexpectedToolCallError) as exc:
                fail(exc, type(exc).__name__)
                raise
            except Exception as exc:  # noqa: BLE001
                fail(exc, type(exc).__name__ if submitted else "discovery_failed")
                if is_subscription:
                    raise subscription.SubscriptionError(
                        "inference_failed", "Subscription planner did not complete the request."
                    ) from None
                last_err = exc
                check_turn()
                self._record_failure(name)
                # A rejected request can fail over. Never replay a text prefix
                # or an ambiguous failure while reading a successful response.
                rejected = isinstance(exc, httpx.HTTPStatusError)
                if count or output_chars:
                    raise InterruptedPlannerReply("Planner failed after partial output") from None
                if local_chain and isinstance(exc, (httpx.TransportError, _EmptyReply)):
                    continue
                if is_sse and submitted and not rejected:
                    raise RuntimeError(f"Planner failed ({type(exc).__name__})") from None
            finally:
                if capture is not None:
                    if is_subscription and submitted and not subscription_confirmed:
                        capture.complete = False
                    capture.pending -= 1
                timing["completed_ns"] = time.monotonic_ns()
                self.last_timing = timing

        if skipped_company:
            raise SharingOffError("This task used your app notes, so Pip did not continue it with another company.")
        if frame_jpeg and egress_err is None:
            raise ImageRouteError()
        if egress_err is not None and self.egress.local_only_mode:
            raise egress_err
        if isinstance(last_err, EgressViolation):
            raise last_err
        raise RuntimeError(f"No available planner ({type(last_err).__name__})") from None
