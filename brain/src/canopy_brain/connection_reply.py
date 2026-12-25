"""One explicitly requested, context-free reply. Never run by discovery."""
from __future__ import annotations

import asyncio
import json
import math
import signal
import sys
from uuid import UUID

import httpx

from . import providers as p
from . import connections
from .egress.catalog import UNAVAILABLE
from .egress.policy import EgressPolicy, LOCAL_VENDORS
from .subscription import SubscriptionError

_RECIPIENTS = {
    "openai": "OpenAI", "anthropic": "Anthropic", "gemini": "Google",
    "deepseek": "DeepSeek",
    "codex-app-server": "OpenAI",
    "antigravity-acp": "Google", "grok-acp": "xAI",
}
_SYSTEM = "Answer with the requested word only. Do not use tools."
_PROMPT = "Reply with exactly CANOPY."
_EXPECTED = "CANOPY"


def _text(spec: p.ProviderSpec, data: dict) -> str:
    """Require the provider's model identity and a single finished text answer."""
    if not isinstance(data, dict) or "error" in data:
        raise ValueError
    if data.get("modelVersion" if spec.vendor == "gemini" else "model") != spec.model:
        raise ValueError
    p._check_no_nested_tool_payload(data)
    if spec.vendor == "gemini":
        candidate, = data["candidates"]
        part, = candidate["content"]["parts"]
        if (candidate["finishReason"] != "STOP" or candidate["content"]["role"] != "model"
                or set(part) != {"text"}):
            raise ValueError
        return part["text"]
    if spec.vendor == "anthropic":
        block, = data["content"]
        if data["role"] != "assistant" or data["stop_reason"] != "end_turn" or block["type"] != "text":
            raise ValueError
        return block["text"]
    choice, = data["choices"]
    message = choice["message"]
    if (choice["finish_reason"] != "stop" or message["role"] != "assistant"
            or message.get("tool_calls") or message.get("function_call") or message.get("refusal")):
        raise ValueError
    return message["content"]


def _usage_cost(adapter, data: dict) -> float | None:
    """Price reported counts separately, without releasing the original reservation."""
    usage = {}
    if adapter.spec.vendor == "anthropic":
        adapter._read_usage({"type": "message_start", "message": data}, usage)
        adapter._read_usage({"type": "message_delta", "usage": data.get("usage")}, usage)
    else:
        adapter._read_usage(data, usage)
    counts = (usage.get("input"), usage.get("output"), usage.get("read", 0), usage.get("creation", 0))
    if not all(type(n) is int and 0 <= n <= 10_000_000 for n in counts) or min(counts[:2]) == 0:
        return None
    spec = adapter.spec
    comparison = p.BudgetGuard(max_usd=1e9)
    reservation = comparison.reserve(spec.vendor, 512, 64, model=spec.model, server=spec.compatible)
    comparison.settle(reservation, *counts)
    return reservation.actual_usd if reservation.status == "settled" else None


async def _http_reply(adapter, transport, result: dict, reserved_usd: float, on_reserve) -> str:
    spec = adapter.spec
    url = adapter.endpoint_url()
    if spec.vendor not in LOCAL_VENDORS and not adapter.api_key():
        raise PermissionError
    headers, payload = adapter._request(_PROMPT, _SYSTEM, None)
    if spec.vendor == "gemini":
        url = url.removesuffix(":streamGenerateContent?alt=sse") + ":generateContent"
        payload["generationConfig"]["maxOutputTokens"] = 64
    else:
        payload["stream"] = False
        payload.pop("stream_options", None)
        payload["max_completion_tokens" if "max_completion_tokens" in payload else "max_tokens"] = 64
    adapter._validate_destination(url)
    headers["Accept-Encoding"] = "identity"
    async with httpx.AsyncClient(transport=transport, follow_redirects=False, trust_env=False,
                                 timeout=connections._CHECK_TIMEOUT) as client:
        # Once dispatch is attempted even a transport failure can be billable.
        if reserved_usd:
            result["reserved_usd"] = reserved_usd
            # Flush the receipt before dispatch so a killed helper cannot lose
            # the reservation. The terminal result repeats it, never adds to it.
            if on_reserve is not None:
                on_reserve(dict(result, code="reserved"))
        async with client.stream("POST", url, headers=headers, json=payload) as response:
            response.raise_for_status()
            if response.status_code != 200 or response.headers.get("content-encoding", "identity") != "identity":
                raise ValueError
            body = bytearray()
            async for chunk in response.aiter_bytes():
                body.extend(chunk)
                if len(body) > 65536:
                    raise ValueError
    data = json.loads(body)
    answer = _text(spec, data)
    if reserved_usd and (cost := _usage_cost(adapter, data)) is not None:
        result["usage_usd"] = cost
    return answer


async def check(request: dict, *, transport=None, on_reserve=None) -> dict:
    """The transport parameter is for offline fixtures only, never wire input."""
    result = {"schema_version": 1, "code": "invalid_request"}
    try:
        for field in ("request_id", "session_id"):
            UUID(request[field])
            result[field] = request[field]
        server = None
        if request["model"].startswith("compatible:"):
            server = p.CompatibleServer(**request["compatible"])
            result["recipient"] = server.recipient
        spec = p.parse_provider_spec(request["model"], compatible=server)
        if spec.full_name != request["model"] or not connections._model_id(spec.model):
            return result
        result["model"] = spec.full_name
        local = spec.vendor in LOCAL_VENDORS
        if spec.full_name in UNAVAILABLE or (not local and not server and spec.vendor not in _RECIPIENTS):
            return dict(result, code="unsupported")
        verify = getattr(p.subscription, "plan_isolation_verified", None)
        if spec.vendor in p.subscription.SUBSCRIPTION_ROUTES and (verify is None or verify(spec.vendor) is not True):
            return dict(result, code="tools_unverified")
        reserved_usd = 0.0
        if local:
            if request.get("verified_local") is not True or "cloud" in spec.model.lower():
                return dict(result, code="local_unverified")
        else:
            consent = request.get("consent") or {}
            if (request.get("local_only") is not False or consent.get("model") != spec.full_name
                    or consent.get("recipient") != (server.recipient if server else _RECIPIENTS[spec.vendor])
                    or not all(consent.get(k) is True for k in ("use", "sharing", "billing"))):
                return dict(result, code="consent_required")
            # Plan quota is rechecked on the adapter connection. Only API keys
            # are governed by the app's dollar limit and price catalog.
            if spec.vendor not in p.subscription.SUBSCRIPTION_ROUTES:
                if spec.full_name not in p.MODEL_PRICING_PER_1M and not (server and server.rates):
                    return dict(result, code="price_unknown")
                limit = consent.get("max_usd")
                if type(limit) not in (int, float) or not math.isfinite(limit) or limit <= 0:
                    return dict(result, code="budget_exceeded")
                budget = p.BudgetGuard(max_usd=limit)
                budget.check_before_call()
                reserved_usd = budget.reserve(spec.vendor, 512, 64, model=spec.model, server=server).reserved_usd

        adapter = p.build_adapter(spec, egress=EgressPolicy(local_only_mode=local))
        async with asyncio.timeout(connections._CHECK_TIMEOUT):
            if isinstance(adapter, p.SubscriptionPlannerAdapter):
                # The adapter verifies quota and pins the exact model on this connection.
                reply = await adapter.plan(prompt=_PROMPT, system=_SYSTEM, frame=None,
                                           before_prompt=lambda: None, allow_cloud=True, managed_billing=True)
            else:
                reply = await _http_reply(adapter, transport, result, reserved_usd, on_reserve)
        return dict(result, code="answered" if reply.strip() == _EXPECTED else "unverified")
    except SubscriptionError as exc:
        if exc.code in {"host_refused", "account_address_unsupported"}:
            return dict(result, code=exc.code, message=exc.detail)
        code = exc.code if exc.code in {"quota_exhausted", "quota_unknown", "auth_required", "access_suspended",
                                        "billing_unverified", "key_override_unknown", "tools_unverified", "timeout"} else "unverified"
    except p.BudgetExceededError:
        code = "budget_exceeded"
    except httpx.HTTPStatusError as exc:
        code = {401: "auth_required", 403: "auth_required", 429: "quota_exhausted"}.get(
            exc.response.status_code, "unverified")
    except (TimeoutError, httpx.TimeoutException):
        code = "timeout"
    except httpx.TransportError:
        code = "offline"
    except p.UnexpectedToolCallError:
        code = "unverified"
    except PermissionError:
        code = "auth_required"
    except Exception:
        code = "unverified"
    return dict(result, code=code)


async def _main() -> int:
    raw = sys.stdin.buffer.read(65537)
    if len(raw) > 65536:
        return 2
    task = asyncio.current_task()
    loop = asyncio.get_running_loop()
    loop.add_signal_handler(signal.SIGTERM, task.cancel)
    try:
        request = json.loads(raw)
        def emit(receipt):
            print(json.dumps(receipt), flush=True)

        notify = isinstance(request, dict) and request.get("reservation_notice") is True
        print(json.dumps(await check(request, on_reserve=emit if notify else None)))
    except (asyncio.CancelledError, ValueError):
        return 1
    finally:
        loop.remove_signal_handler(signal.SIGTERM)
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(_main()))
