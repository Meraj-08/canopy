"""Localhost-only (`127.0.0.1`) live telemetry & session inspector HTTP console for Canopy Brain.
Zero external dependencies — serves a clean dark-mode dashboard + JSON `/api/status` & `/api/stop`.
"""

from __future__ import annotations

import json
import threading
from dataclasses import asdict, dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Callable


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
    <button class="stop" onclick="triggerStop()">Emergency Stop (Esc×2)</button>
  </h1>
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
  const rows = Object.entries(s.clocks_ms).map(([k,v]) => `<tr><td>${k}</td><td>${Number(v).toFixed(1)} ms</td></tr>`).join('');
  document.getElementById('clocks').innerHTML = rows;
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
    ) -> None:
        self.snapshot = snapshot or ConsoleSnapshot()
        self._on_stop = on_stop
        self._port = port
        self._server: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None

    def start(self) -> tuple[str, int]:
        console = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:  # noqa: A002
                return

            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/api/status":
                    body = json.dumps(asdict(console.snapshot)).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    body = DASHBOARD_HTML.encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            def do_POST(self) -> None:  # noqa: N802
                if self.path == "/api/stop":
                    console.snapshot.stopped = True
                    if console._on_stop:
                        console._on_stop()
                    body = b'{"ok":true,"stopped":true}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

        self._server = ThreadingHTTPServer(("127.0.0.1", self._port), Handler)
        host, bound_port = self._server.server_address[:2]
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return str(host), int(bound_port)

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
            self._server = None
