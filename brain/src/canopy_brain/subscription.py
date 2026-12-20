"""Planner-only subscription contract and versioned CLI bridge."""
from __future__ import annotations

import asyncio
from contextlib import asynccontextmanager
from typing import AsyncIterator, Protocol

from .provider_routes import Billing, Identity, RouteEvidence, discover_routes

SUBSCRIPTION_ROUTES = frozenset(
    route.id for route in discover_routes() if route.identity is Identity.SUBSCRIPTION
)


class SubscriptionError(RuntimeError):
    """A provider-independent failure. Details must exclude provider payloads and secrets."""

    def __init__(self, code: str, detail: str) -> None:
        super().__init__(detail)
        self.code = code
        self.detail = detail


class SubscriptionAdapter(Protocol):
    """One provider connection with no tools, filesystem access, or desktop actions.

    Discovery does not send planner data or perform interactive authentication.
    Completion must verify the exact model on this connection, isolate each prompt
    from previous turns, and return only a complete text response.
    """

    async def discover(self) -> RouteEvidence: ...

    async def complete(
        self, *, model: str, system: str, user: str, images: list[bytes]
    ) -> str: ...

    async def aclose(self) -> None: ...


def make_adapter(route_id: str) -> SubscriptionAdapter:
    from importlib import import_module

    try:
        adapters = import_module(".subscription_adapters", __package__)
    except ModuleNotFoundError as exc:
        if exc.name != f"{__package__}.subscription_adapters":
            raise
        raise SubscriptionError("unavailable", "Subscription adapter is not installed.") from None
    return adapters.make_adapter(route_id)


@asynccontextmanager
async def open_adapter(route_id: str) -> AsyncIterator[SubscriptionAdapter]:
    adapter = make_adapter(route_id)
    try:
        yield adapter
    finally:
        await adapter.aclose()


async def bridge(action: str, route_id: str, *, allow_cloud: bool) -> tuple[dict, int]:
    report = {
        "schema_version": 1,
        "route_id": route_id,
        "code": "ok",
        "detail": "",
        "models": [],
        "quota_available": None,
        "no_paid_fallback": False,
    }
    try:
        if not allow_cloud:
            raise SubscriptionError("cloud_consent_required", "Approve provider cloud access first.")
        if route_id not in SUBSCRIPTION_ROUTES:
            raise SubscriptionError("unknown_route", "Choose a supported subscription route.")
        if action == "login":
            from .subscription_adapters import login

            await login(route_id)
            report.update(code="signed_in", detail="Provider sign-in completed.")
            return report, 0
        async with asyncio.timeout(20):
            async with open_adapter(route_id) as adapter:
                evidence = await adapter.discover()
        if evidence.route_id != route_id:
            raise SubscriptionError("route_unavailable", "Provider reported an unexpected route.")
        report.update(
            models=[
                {"id": offer.model, "capabilities": sorted(cap.value for cap in offer.capabilities)}
                for offer in evidence.models
            ],
            quota_available=evidence.quota_available,
            no_paid_fallback=evidence.no_paid_fallback,
        )
        if not evidence.available or evidence.identity is not Identity.SUBSCRIPTION:
            raise SubscriptionError("auth_required", "Sign in with the provider's subscription account.")
        if action == "models":
            report["detail"] = "Model discovery completed."
        elif evidence.billing is not Billing.INCLUDED or not evidence.no_paid_fallback:
            raise SubscriptionError("billing_unverified", "Provider could not verify that overages are disabled.")
        elif evidence.quota_available is not True:
            code = "quota_exhausted" if evidence.quota_available is False else "quota_unknown"
            raise SubscriptionError(code, "Provider did not report available included quota.")
        elif not evidence.exact_routing:
            raise SubscriptionError("model_pin_unverified", "Provider could not verify exact model routing.")
        else:
            report["detail"] = "Provider reported available included quota."
        return report, 0
    except SubscriptionError as exc:
        report.update(code=exc.code, detail=exc.detail)
    except Exception:
        report.update(code="unavailable", detail="Provider utility could not complete the request.")
    return report, 1
