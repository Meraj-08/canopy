"""Strict network egress policy: loopback-only for local models, TLS-only for cloud APIs, SSRF guard."""

from __future__ import annotations

import ipaddress
from urllib.parse import urljoin, urlparse

LOCAL_VENDORS = frozenset({"ollama", "lmstudio", "vllm"})
LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})

DEFAULT_CLOUD_HOSTS = frozenset({
    "api.openai.com",
    "api.anthropic.com",
    "generativelanguage.googleapis.com",
    "openrouter.ai",
})


class EgressViolation(PermissionError):
    pass


class EgressPolicy:
    """Validates every outbound HTTP/WebSocket URL before any frame or prompt leaves the device."""

    def __init__(self, *, extra_allowed_hosts: set[str] | None = None, local_only_mode: bool = False) -> None:
        self.allowed_hosts = set(DEFAULT_CLOUD_HOSTS) | {h.lower() for h in (extra_allowed_hosts or set())}
        self.local_only_mode = local_only_mode

    def validate_url(self, url: str, *, vendor: str) -> None:
        parsed = urlparse(url)
        scheme = (parsed.scheme or "").lower()
        host = (parsed.hostname or "").lower()
        if not host:
            raise EgressViolation(f"Missing host in URL: {url!r}")

        is_loopback = host in LOOPBACK_HOSTS
        if vendor == "deepseek":
            if self.local_only_mode or url != "https://api.deepseek.com/chat/completions":
                raise EgressViolation("Unapproved DeepSeek destination")
            return
        if vendor in LOCAL_VENDORS:
            if not is_loopback:
                raise EgressViolation(f"Local vendor {vendor!r} restricted to loopback, got {host!r}")
            if scheme not in {"http", "https", "ws", "wss"}:
                raise EgressViolation(f"Unsupported scheme {scheme!r} for local vendor")
            return

        if self.local_only_mode and not is_loopback:
            raise EgressViolation(f"Local-only privacy mode blocks remote host {host!r}")

        if scheme not in {"https", "wss"}:
            raise EgressViolation(f"Remote vendor {vendor!r} requires TLS (https/wss), got {scheme!r}")

        # Block raw private/link-local/metadata IP SSRF targets (e.g. 169.254.169.254, 10.x.x.x)
        try:
            ip = ipaddress.ip_address(host)
            if ip.is_private or ip.is_link_local or ip.is_loopback or ip.is_reserved:
                raise EgressViolation(f"Refusing remote connection to non-public IP {host!r}")
        except ValueError:
            pass  # Hostname, not raw IP

        if host not in self.allowed_hosts:
            raise EgressViolation(f"Host {host!r} is not in Canopy's approved egress allowlist")

    def validate_redirect(self, origin_url: str, location: str, *, vendor: str) -> str:
        """Resolve and validate an HTTP redirect destination against the active egress policy."""
        if not location or not location.strip():
            raise EgressViolation("Redirect response missing Location header")
        resolved = urljoin(origin_url, location.strip())
        origin_host = (urlparse(origin_url).hostname or "").lower()
        target_host = (urlparse(resolved).hostname or "").lower()
        if self.local_only_mode and target_host not in LOOPBACK_HOSTS:
            raise EgressViolation(
                f"Local-only privacy mode blocks redirect from {origin_host!r} to {target_host!r}"
            )
        self.validate_url(resolved, vendor=vendor)
        if target_host != origin_host:
            raise EgressViolation(
                f"Unapproved cross-host redirect from {origin_host!r} to {target_host!r}"
            )
        return resolved
