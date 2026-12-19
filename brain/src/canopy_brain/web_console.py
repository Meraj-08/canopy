"""Loopback telemetry with a read-only redacted history inspector."""

from __future__ import annotations

import json
import threading
from dataclasses import asdict, dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Callable

from .memory_graph import MemoryGraph
from .storage.journal import ActionJournal, _ROUTES, _metric


@dataclass
class ConsoleSnapshot:
    session_id: str = "idle"
    mode: str = "dry-run"
    provider_chain: str = "gemini:gemini-2.5-flash,ollama:qwen2.5-vl"
    spent_usd: float = 0.0
    max_usd: float = 2.0
    redactions: int = 0
    prompt_injections_blocked: int = 0
    actions_executed: int = 0
    stopped: bool = False
    clocks_ms: dict[str, float] = field(
        default_factory=lambda: {
            "capture": 0.0,
            "frame_gate": 0.0,
            "stt": 0.0,
            "llm_ttft": 0.0,
            "permit_verify": 0.0,
            "dispatch": 0.0,
        }
    )


DASHBOARD_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>Canopy v2 — Local Telemetry Console</title>
<style>
  :root { color-scheme: dark; --bg:#0b1117; --card:#131c26; --accent:#22c55e; --warn:#f59e0b; --danger:#ef4444; --muted:#94a3b8; }
  body { margin:0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background:var(--bg); color:#e2e8f0; padding:24px; }
  .grid { display:grid; grid-template-columns: repeat(auto-fit, minmax(240px, 1fr)); gap:16px; max-width:1080px; margin:0 auto; }
  .card { background:var(--card); border:1px solid #243242; border-radius:12px; padding:16px; }
  h1 { font-size:20px; margin:0 0 16px; display:flex; align-items:center; justify-content:space-between; max-width:1080px; margin-inline:auto; }
  .pill { font-size:12px; padding:4px 10px; border-radius:999px; background:#1e293b; color:var(--accent); font-family:monospace; }
  .metric { font-size:28px; font-weight:700; margin-top:6px; font-variant-numeric:tabular-nums; }
  .label { font-size:12px; color:var(--muted); text-transform:uppercase; letter-spacing:0.06em; }
  button.stop { background:var(--danger); color:#fff; border:none; border-radius:8px; padding:8px 14px; font-weight:600; cursor:pointer; }
  table { width:100%; border-collapse:collapse; margin-top:8px; font-size:13px; }
  td { padding:6px 0; border-bottom:1px solid #1e293b; }
  td:last-child { text-align:right; font-family:monospace; }
</style>
</head>
<body>
  <h1>
    <span>Canopy v2 Local Console <span id="mode" class="pill">dry-run</span></span>
    <!-- stop-control -->
  </h1>
  <!-- inspector-links -->
  <div class="grid">
    <div class="card"><div class="label">BudgetGuard Spend</div><div id="spend" class="metric">$0.000 / $2.00</div></div>
    <div class="card"><div class="label">Privacy Shield Redactions</div><div id="redactions" class="metric">0</div></div>
    <div class="card"><div class="label">Injections Quarantined</div><div id="injections" class="metric">0</div></div>
    <div class="card"><div class="label">Verified Actions</div><div id="actions" class="metric">0</div></div>
    <div class="card" style="grid-column:1/-1">
      <div class="label">6-Clock Latency Telemetry (ms)</div>
      <table id="clocks"></table>
    </div>
  </div>
<script>
async function refresh() {
  const r = await fetch('/api/status'); const s = await r.json();
  document.getElementById('mode').textContent = s.stopped ? 'STOPPED' : s.mode;
  document.getElementById('spend').textContent = `$${s.spent_usd.toFixed(3)} / $${s.max_usd.toFixed(2)}`;
  document.getElementById('redactions').textContent = s.redactions;
  document.getElementById('injections').textContent = s.prompt_injections_blocked;
  document.getElementById('actions').textContent = s.actions_executed;
  const table = document.getElementById('clocks');
  table.replaceChildren();
  for (const [name, value] of Object.entries(s.clocks_ms)) {
    const row = table.insertRow();
    row.insertCell().textContent = name;
    row.insertCell().textContent = `${Number(value).toFixed(1)} ms`;
  }
}
async function triggerStop() { await fetch('/api/stop', {method:'POST'}); refresh(); }
refresh(); setInterval(refresh, 1500);
</script>
</body>
</html>
"""


class CanopyWebConsole:
    """Loopback-only HTTP telemetry console bound strictly to 127.0.0.1."""

    def __init__(
        self,
        snapshot: ConsoleSnapshot | None = None,
        on_stop: Callable[[], None] | None = None,
        port: int = 0,
        *,
        journal: ActionJournal | None = None,
        memory_graph: MemoryGraph | None = None,
    ) -> None:
        self.snapshot = snapshot or ConsoleSnapshot()
        self._journal = journal
        self._memory_graph = memory_graph
        self._on_stop = on_stop if journal is None and memory_graph is None else None
        self._port = port
        self._server: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None

    def start(self) -> tuple[str, int]:
        console = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:  # noqa: N802
                if not self._local_request():
                    self._send(403)
                    return
                if self.path == "/":
                    self._send(200, console._dashboard(), content_type="text/html; charset=utf-8")
                    return
                journal, graph = console._journal, console._memory_graph
                if self.path == "/api/status":
                    data = console._redacted_status()
                elif self.path == "/api/receipts" and journal is not None:
                    snapshot = journal.inspect()
                    data = {key: snapshot[key] for key in ("receipts", "automatic_continuation")}
                elif self.path == "/api/unresolved" and journal is not None:
                    data = {"unresolved": journal.inspect(limit=0)["unresolved"]}
                elif self.path == "/api/memory" and graph is not None:
                    data = {"memory_graph": graph.inspect()}
                elif self.path == "/api/export" and (journal is not None or graph is not None):
                    data = journal.export_redacted() if journal is not None else {"schema_version": 1, "redacted": True}
                    if graph is not None:
                        data["memory_graph"] = graph.inspect()
                else:
                    self._send(404)
                    return
                self._send(200, json.dumps(data, allow_nan=False).encode(), export=self.path == "/api/export")

            def do_POST(self) -> None:  # noqa: N802
                if not self._local_request():
                    self._send(403)
                elif self.path == "/api/stop" and console._on_stop is not None:
                    console._on_stop()
                    console.snapshot.stopped = True
                    self._send(200, b'{"ok":true,"stopped":true}')
                else:
                    self._send(405)

            def _local_request(self) -> bool:
                hosts = {f"127.0.0.1:{self.server.server_port}", f"localhost:{self.server.server_port}"}
                host = self.headers.get("Host")
                origin = self.headers.get("Origin")
                return (
                    len(self.headers.get_all("Host", [])) == 1 and host in hosts
                    and (origin is None or origin == f"http://{host}")
                    and self.headers.get("Sec-Fetch-Site") not in {"cross-site", "same-site"}
                )

            def _send(self, status: int, body: bytes = b"", *, content_type: str = "application/json",
                      export: bool = False) -> None:
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.send_header("X-Frame-Options", "DENY")
                self.send_header("Referrer-Policy", "no-referrer")
                if export:
                    self.send_header("Content-Disposition", 'attachment; filename="canopy-redacted.json"')
                self.end_headers()
                self.wfile.write(body)

        self._server = ThreadingHTTPServer(("127.0.0.1", self._port), Handler)
        host, bound_port = self._server.server_address[:2]
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return str(host), int(bound_port)

    def _dashboard(self) -> bytes:
        links = []
        if self._journal is not None:
            links.extend(('<a href="/api/receipts">Receipts</a>',
                          '<a href="/api/unresolved">Unresolved effects</a>'))
        if self._memory_graph is not None:
            links.append('<a href="/api/memory">Memory graph</a>')
        if links:
            links.append('<a href="/api/export">Download redacted export</a>')
        body = DASHBOARD_HTML.replace("<!-- inspector-links -->", " · ".join(links))
        if self._on_stop is not None:
            body = body.replace("<!-- stop-control -->",
                                '<button class="stop" onclick="triggerStop()">Emergency Stop</button>')
        return body.encode()

    def _redacted_status(self) -> dict:
        snapshot = self.snapshot
        data = asdict(snapshot)
        vendors = [part.strip().partition(":")[0] for part in snapshot.provider_chain.split(",")]
        data["provider_chain"] = ",".join(vendor if vendor in _ROUTES else "unknown" for vendor in vendors)
        data["session_id"] = "idle" if snapshot.session_id == "idle" else "active"
        if snapshot.mode not in {"dry-run", "guide", "drive", "background", "live", "active"}:
            data["mode"] = "unknown"
        data["clocks_ms"] = {
            name: _metric(value) or 0 for name, value in snapshot.clocks_ms.items()
            if name in ConsoleSnapshot().clocks_ms
        }
        for name in ("spent_usd", "max_usd", "redactions", "prompt_injections_blocked", "actions_executed"):
            data[name] = _metric(data[name]) or 0
        data["stopped"] = snapshot.stopped is True
        return data

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
            self._server = None
