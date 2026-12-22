"""Run the real CLI with Ollama pointed at a private, ephemeral SSE fixture."""
import json
import os
from pathlib import Path
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread

from canopy_brain import cli, providers


class Planner(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if body["model"] == "hud-missing" and "CANOPY_HUD_MARKER" in os.environ:
            Path(os.environ["CANOPY_HUD_MARKER"]).touch()
            self.send_error(404, "Model is not installed")
            return
        if self.path != "/v1/chat/completions" or body["model"] != "hud-fixture":
            self.send_error(404)
            return
        plan = 'say "Scripted HUD reply"\nbox 120 80 260 44 "Search field" color=cyan @search\ndone "Completed"\n'
        event = {"choices": [{"delta": {"content": plan}, "finish_reason": "stop"}]}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.write(f"data: {json.dumps(event)}\n\ndata: [DONE]\n\n".encode())


with HTTPServer(("127.0.0.1", 0), Planner) as server:
    providers.DEFAULT_BASE_URLS["ollama"] = f"http://127.0.0.1:{server.server_port}/v1"
    Thread(target=server.serve_forever, daemon=True).start()
    raise SystemExit(cli.main(sys.argv[1:]))
