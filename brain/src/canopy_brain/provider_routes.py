"""Offline discovery and readiness for one explicitly selected provider route.

The caller supplies fresh, trusted evidence scoped to the actual endpoint,
client configuration and account. This module does no IO, reads no credentials
and never launches an agent. Readiness is conditional on that evidence.
"""

from __future__ import annotations

from collections.abc import Awaitable, Callable, Mapping
from dataclasses import dataclass, replace
from decimal import Decimal
from enum import StrEnum


class Transport(StrEnum):
    API = "api"
    ACP = "acp"
    CLI = "cli"
    LOCAL_HTTP = "local-http"


class Identity(StrEnum):
    API_KEY = "api-key"
    SUBSCRIPTION = "provider-sign-in"
    LOCAL = "local-runtime"


class Billing(StrEnum):
    METERED = "metered-api"
    FREE_API = "free-api"
    INCLUDED = "included-quota"
    LOCAL = "local-compute"


class Privacy(StrEnum):
    PROVIDER = "provider-cloud"
    BROKER = "broker-and-upstream"
    LOCAL = "local-only"


class Capability(StrEnum):
    TEXT = "text"
    IMAGE_INPUT = "image-input"
    STREAMING = "streaming"


@dataclass(frozen=True, slots=True)
class Route:
    id: str
    provider: str
    transport: Transport
    identity: Identity
    billing_options: tuple[Billing, ...]
    privacy: Privacy
    docs: tuple[str, ...]
    setup: str
    endpoint: str | None = None
    sdk: str | None = None
    key_env: str | None = None
    discovery_path: str | None = None
    inference_path: str | None = None
    acp_command: tuple[str, ...] = ()


_CODEX_APP_SERVER = Route(
    "codex-app-server", "openai", Transport.CLI, Identity.SUBSCRIPTION, (Billing.INCLUDED,),
    Privacy.PROVIDER,
    ("https://learn.chatgpt.com/docs/app-server", "https://learn.chatgpt.com/docs/auth",
     "https://help.openai.com/en/articles/12642688-chatgpt-rate-card-for-plus-pro-and-business"),
    "Use OpenAI Codex App Server and its documented ChatGPT sign-in.",
)


_ROUTES = (
    Route(
        "openai-api", "openai", Transport.API, Identity.API_KEY, (Billing.METERED,),
        Privacy.PROVIDER,
        ("https://developers.openai.com/api/reference/resources/models/methods/list",
         "https://github.com/openai/openai-python", "https://platform.openai.com/pricing/"),
        "Use an OpenAI Platform API key and confirm its project's API billing.",
        "https://api.openai.com/v1", "openai", "OPENAI_API_KEY", "/models", "/chat/completions",
    ),
    Route(
        "anthropic-api", "anthropic", Transport.API, Identity.API_KEY, (Billing.METERED,),
        Privacy.PROVIDER,
        ("https://platform.claude.com/docs/en/cli-sdks-libraries/sdks/python",
         "https://platform.claude.com/docs/en/api/models/list"),
        "Use a Claude Console developer API key and confirm its workspace's API billing.",
        "https://api.anthropic.com/v1", "anthropic", "ANTHROPIC_API_KEY", "/models", "/messages",
    ),
    Route(
        "gemini-api", "gemini", Transport.API, Identity.API_KEY,
        (Billing.METERED, Billing.FREE_API), Privacy.PROVIDER,
        ("https://ai.google.dev/api/models", "https://github.com/googleapis/python-genai",
         "https://ai.google.dev/gemini-api/docs/billing"),
        "Use a Gemini API key and confirm the billing tier of the associated project.",
        "https://generativelanguage.googleapis.com/v1beta", "google-genai", "GEMINI_API_KEY",
        "/models", "/models/{model}:streamGenerateContent",
    ),
    Route(
        "openrouter-api", "openrouter", Transport.API, Identity.API_KEY,
        (Billing.METERED, Billing.FREE_API), Privacy.BROKER,
        ("https://openrouter.ai/docs/api/reference/overview",
         "https://openrouter.ai/docs/guides/routing/provider-selection"),
        "Use an OpenRouter API key and confirm billing and the exact upstream endpoint.",
        "https://openrouter.ai/api/v1", "openai", "OPENROUTER_API_KEY",
        "/models", "/chat/completions",
    ),
    Route(
        "deepseek-api", "deepseek", Transport.API, Identity.API_KEY, (Billing.METERED,),
        Privacy.PROVIDER,
        ("https://api-docs.deepseek.com/api/list-models/", "https://api-docs.deepseek.com/quick_start/pricing/"),
        "Use a DeepSeek API key and verify the current model and account's API billing.",
        "https://api.deepseek.com", "openai", "DEEPSEEK_API_KEY", "/models", "/chat/completions",
    ),
    Route(
        "ollama-local", "ollama", Transport.LOCAL_HTTP, Identity.LOCAL, (Billing.LOCAL,),
        Privacy.LOCAL,
        ("https://docs.ollama.com/api/tags", "https://docs.ollama.com/openai",
         "https://docs.ollama.com/faq"),
        "Use the loopback Ollama server with cloud features disabled and a downloaded model.",
        "http://127.0.0.1:11434/v1", "openai", discovery_path="/models",
        inference_path="/chat/completions",
    ),
    Route(
        "lmstudio-local", "lmstudio", Transport.LOCAL_HTTP, Identity.LOCAL, (Billing.LOCAL,),
        Privacy.LOCAL,
        ("https://lmstudio.ai/docs/developer/openai-compat/models",
         "https://lmstudio.ai/docs/app/offline"),
        "Use the loopback LM Studio server with a downloaded model served by this machine.",
        "http://127.0.0.1:1234/v1", "openai", discovery_path="/models",
        inference_path="/chat/completions",
    ),
    Route(
        "vllm-local", "vllm", Transport.LOCAL_HTTP, Identity.LOCAL, (Billing.LOCAL,),
        Privacy.LOCAL, ("https://docs.vllm.ai/en/latest/serving/online_serving/",),
        "Use the loopback vLLM server with an explicitly served local chat model.",
        "http://127.0.0.1:8000/v1", "openai", discovery_path="/models",
        inference_path="/chat/completions",
    ),
    _CODEX_APP_SERVER,
    replace(_CODEX_APP_SERVER, id="codex-acp"),
    Route(
        "antigravity-acp", "gemini", Transport.ACP, Identity.SUBSCRIPTION, (Billing.INCLUDED,),
        Privacy.PROVIDER,
        ("https://antigravity.google/docs/ide/extensions/acp/",
         "https://antigravity.google/docs/plans/"),
        "Use an existing Antigravity CLI and its documented Google Account sign-in.",
        acp_command=("agy", "acp"),
    ),
    Route(
        "grok-acp", "xai", Transport.ACP, Identity.SUBSCRIPTION, (Billing.INCLUDED,),
        Privacy.PROVIDER,
        ("https://x.ai/build", "https://docs.grok.com/build/cli/reference",
         "https://docs.grok.com/build/agents-window/models-and-pricing"),
        "Use Grok Build's documented browser sign-in and verify included usage and disabled overages.",
        acp_command=("grok", "agent", "--no-leader", "stdio"),
    ),
    Route(
        "claude-code", "anthropic", Transport.CLI, Identity.SUBSCRIPTION, (Billing.INCLUDED,),
        Privacy.PROVIDER,
        ("https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use",),
        "Claude Code consumer subscriptions are unavailable for third-party Canopy inference.",
    ),
)
_ROUTES_BY_ID = {route.id: route for route in _ROUTES}


@dataclass(frozen=True, slots=True)
class TokenRates:
    """Caller-supplied USD per million input/output tokens for the pinned offering."""

    input_usd: Decimal
    output_usd: Decimal

    def __post_init__(self) -> None:
        for rate in (self.input_usd, self.output_usd):
            if not isinstance(rate, Decimal) or not rate.is_finite() or rate < 0:
                raise ValueError("Token rates must be finite, nonnegative Decimal values.")


@dataclass(frozen=True, slots=True)
class ModelOffer:
    """Capabilities verified for the exact model on this route and upstream."""

    model: str
    capabilities: frozenset[Capability]
    upstream: str | None = None
    rates: TokenRates | None = None
    exact_model: bool = False


@dataclass(frozen=True, slots=True)
class AcpSession:
    """Normalized ACP v1 session state on the same connection as the account evidence."""

    session_id: str
    model_config_id: str
    offered_models: frozenset[str]
    current_model: str | None = None
    protocol_version: int = 1


@dataclass(frozen=True, slots=True)
class RouteEvidence:
    """Fresh observations from a trusted caller or an offline fixture.

    `available` covers transport/account access or a reachable local runtime.
    `identity` is the active authentication method. No account identifiers or
    credential values are needed. `quota_available` is relevant to cloud routes.
    `no_paid_fallback` covers account overage and automatic billing transitions.
    `exact_routing` means the actual executor can enforce the model pin, including
    provider/agent-side routing. ACP model acknowledgement alone cannot prove it.
    `local_only` requires verified local inference, even on a loopback endpoint.
    """

    route_id: str
    models: tuple[ModelOffer, ...] = ()
    available: bool = False
    identity: Identity | None = None
    billing: Billing | None = None
    quota_available: bool | None = None
    no_paid_fallback: bool = False
    exact_routing: bool = False
    local_only: bool = False
    acp_session: AcpSession | None = None
    provider_managed_eligible: bool = False
    reset_at: int | None = None


@dataclass(frozen=True, slots=True)
class RouteRequest:
    route_id: str
    model: str
    billing: Billing
    required: frozenset[Capability] = frozenset({Capability.TEXT})
    allow_cloud: bool = False
    upstream: str | None = None
    allow_provider_managed_billing: bool = False


@dataclass(frozen=True, slots=True)
class AcpModelSelection:
    """ACP v1 model configuration on an already initialized, signed-in session."""

    session_id: str
    config_id: str
    model: str

    @property
    def method(self) -> str:
        return "session/set_config_option"

    def params(self) -> dict[str, str]:
        return {"sessionId": self.session_id, "configId": self.config_id, "value": self.model}

    async def configure(
        self,
        request: Callable[[str, dict[str, str]], Awaitable[Mapping[str, object]]],
    ) -> bool:
        """Apply only the model change over the caller's existing ACP connection."""
        result = await request(self.method, self.params())
        return self.confirmed_by(result)

    def confirmed_by(self, result: Mapping[str, object]) -> bool:
        """Check the correlated ACP response result before refreshing session evidence."""
        options = result.get("configOptions")
        if not isinstance(options, list):
            return False
        matches = [
            option for option in options
            if isinstance(option, Mapping) and option.get("id") == self.config_id
        ]
        return (len(matches) == 1 and matches[0].get("type") == "select"
                and matches[0].get("currentValue") == self.model)


@dataclass(frozen=True, slots=True)
class RouteSelection:
    route: Route
    offer: ModelOffer
    billing: Billing
    acp_session_id: str | None = None

    @property
    def rates(self) -> TokenRates | None:
        """Quoted marginal token rates. Local power/hardware and plan fees are separate."""
        if self.billing is Billing.METERED:
            return self.offer.rates
        return TokenRates(Decimal(0), Decimal(0))

    def request_fields(self) -> dict[str, object]:
        """Required chat request fields for an OpenRouter executor."""
        if self.route.id != "openrouter-api":
            raise ValueError("Request-field overrides apply only to OpenRouter.")
        return {
            "model": self.offer.model,
            "provider": {
                "only": [self.offer.upstream],
                "allow_fallbacks": False,
            },
        }


@dataclass(frozen=True, slots=True)
class Readiness:
    code: str
    detail: str
    selection: RouteSelection | None = None
    acp_config: AcpModelSelection | None = None

    @property
    def ready(self) -> bool:
        return self.selection is not None


def discover_routes() -> tuple[Route, ...]:
    """Return documented integration routes and their setup requirements."""
    return _ROUTES


def discover_models(route_id: str, evidence: RouteEvidence | None = None) -> tuple[ModelOffer, ...]:
    """Return observed catalog entries for this route. Listing alone implies no readiness."""
    if evidence is None or route_id not in _ROUTES_BY_ID or evidence.route_id != route_id:
        return ()
    return evidence.models


def select_route(request: RouteRequest, evidence: RouteEvidence | None = None) -> Readiness:
    """Validate exactly one route/model. No fallback path is generated."""
    route = _ROUTES_BY_ID.get(request.route_id)
    if route is None:
        return Readiness("unknown_route", "Choose a route from discover_routes().")
    if not isinstance(request.billing, Billing) or request.billing not in route.billing_options:
        return Readiness("unsupported_billing", "Choose an explicit billing mode supported by this route.")
    if route.privacy is not Privacy.LOCAL and request.allow_cloud is not True:
        return Readiness("cloud_consent_required", f"Approve data egress to {route.privacy.value}.")
    if route.id == "claude-code":
        return Readiness("unsupported", route.setup)
    if evidence is None or evidence.route_id != route.id or evidence.available is not True:
        return Readiness("route_unavailable", route.setup)
    if evidence.identity is not route.identity:
        return Readiness("identity_unverified", route.setup)
    managed = (request.allow_provider_managed_billing is True
               and route.identity is Identity.SUBSCRIPTION
               and evidence.provider_managed_eligible is True)
    if evidence.billing is not request.billing or (evidence.no_paid_fallback is not True and not managed):
        return Readiness("billing_unverified", "Verify the active billing mode and absence of paid fallback.")
    if route.privacy is Privacy.LOCAL:
        if evidence.local_only is not True:
            return Readiness("local_execution_unverified", route.setup)
    elif evidence.quota_available is not True:
        return Readiness("quota_unavailable", "Confirm available quota or credits for the selected billing mode.")

    if route.privacy is Privacy.BROKER:
        if not request.upstream or request.upstream != request.upstream.strip():
            return Readiness("upstream_required", "Choose one exact OpenRouter upstream endpoint.")
        if request.model == "openrouter/auto" or request.model.endswith((":floor", ":nitro", ":online")):
            return Readiness("unsupported_model_router", "Choose a model ID without automatic routing shortcuts.")
    elif request.upstream is not None:
        return Readiness("unsupported_upstream", "Choose the model directly on this route.")
    offers = [
        offer for offer in discover_models(route.id, evidence)
        if offer.model == request.model and offer.upstream == request.upstream
    ]
    if len(offers) != 1 or not request.model or request.model != request.model.strip():
        return Readiness("model_unverified", "Choose one exact, unambiguous model from this route's catalog.")
    offer = offers[0]
    if offer.exact_model is not True or evidence.exact_routing is not True:
        return Readiness("model_pin_unverified", "Verify that the model and upstream cannot silently change.")
    if not all(isinstance(cap, Capability) and cap in offer.capabilities for cap in request.required):
        return Readiness("missing_capability", "Verify all required capabilities for the model on this transport.")
    if request.billing is Billing.METERED and offer.rates is None:
        return Readiness("pricing_unknown", "Supply current input and output token rates for the pinned offering.")
    if request.billing is Billing.FREE_API and (
        offer.rates is None or offer.rates.input_usd != 0 or offer.rates.output_usd != 0
    ):
        return Readiness("free_pricing_unverified", "Verify zero token charges for this exact free offering.")

    if route.transport is Transport.ACP:
        session = evidence.acp_session
        if (session is None or session.protocol_version != 1 or not session.session_id
                or not session.model_config_id or offer.model not in session.offered_models):
            return Readiness("acp_session_unverified", "Read the advertised ACP v1 session model options.")
        if session.current_model != offer.model:
            config = AcpModelSelection(session.session_id, session.model_config_id, offer.model)
            return Readiness("acp_model_unconfirmed", "Set the exact model and verify the returned session options.",
                             acp_config=config)
        return Readiness("ready", "The selected ACP session model is confirmed.",
                         RouteSelection(route, offer, request.billing, session.session_id))

    return Readiness("ready", "The selected route and model passed readiness checks.",
                     RouteSelection(route, offer, request.billing))
