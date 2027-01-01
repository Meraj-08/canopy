"""A single user-selected Chat Completions destination. No discovery or redirects."""
from __future__ import annotations

import ipaddress
import re
from dataclasses import dataclass
from urllib.parse import urlsplit

from .egress.policy import LOOPBACK_HOSTS

XAI_BASE_URL = "https://api.grok.com/v1"


@dataclass(frozen=True, slots=True)
class CompatibleServer:
    base_url: str
    model: str
    input_per_million: float | None = None
    output_per_million: float | None = None

    def __post_init__(self):
        if (not isinstance(self.model, str)
                or not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_./:+-]{0,159}", self.model)
                or self.model.lower().startswith(("fake:", "sk-", "ghp-", "eyj", "aiza", "xai-"))):
            raise ValueError("Invalid model name")
        if not isinstance(self.base_url, str) or len(self.base_url) > 512 or not re.fullmatch(
            r"https?://(?:[a-z0-9.-]+|\[::1\])(?::[1-9][0-9]{0,4})?(?:/[a-zA-Z0-9._~-]+)*", self.base_url
        ):
            raise ValueError("Invalid server address")
        url = urlsplit(self.base_url)
        host = url.hostname
        if not host or url.port == 0 or any(x in (".", "..") for x in url.path.split("/")):
            raise ValueError("Invalid server address")
        if url.scheme == "http" and host not in {"127.0.0.1", "::1"}:
            raise ValueError("HTTP requires a literal loopback address")
        if host not in LOOPBACK_HOSTS:
            if url.scheme != "https":
                raise ValueError("Use HTTPS outside this Mac")
            try:
                ipaddress.ip_address(host)
            except ValueError:
                labels = host.split(".")
                if (len(labels) < 2 or not labels[-1].isalpha()
                        or not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", x) for x in labels)):
                    raise ValueError("Invalid server name") from None
            else:
                raise ValueError("Use a server name or loopback")
        prices = self.input_per_million, self.output_per_million
        if prices != (None, None) and not all(type(p) in (int, float) and 0 < p <= 1e6 for p in prices):
            raise ValueError("Provide both prices or leave both blank")

    @property
    def recipient(self) -> str:
        return self.base_url + "/chat/completions"

    @property
    def rates(self):
        if self.input_per_million is None:
            return None
        return self.input_per_million, self.output_per_million
