"""Use loopback fixtures and the built app. Never replace an existing server."""
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import subprocess
import threading

APP = Path(__file__).resolve().parents[1] / "dist/Canopy.app/Contents/MacOS/Canopy"
EXPECTED = "कैलकुलेटर खोलो\nInspect it"
CASES = {
    "truncated": (EXPECTED, "length"),
    "extra": ("Open Calculator\n" * 6, "stop"),
    "unsupported": ("Open Calculator\nSend email", "stop"),
    "valid": (EXPECTED, "stop"),
}


class Fixture(BaseHTTPRequestHandler):
    def do_POST(self):
        self.connection.settimeout(3)
        size = int(self.headers.get("Content-Length", 0))
        if self.path != "/v1/chat/completions" or not 0 < size <= 16384:
            return self.send_error(400)
        request = json.loads(self.rfile.read(size))
        messages = request["messages"]
        if (self.headers.get("Authorization") or request.get("model") != "canopy-test"
                or [m.get("role") for m in messages] != ["system", "user"]
                or any(not isinstance(m.get("content"), str) for m in messages)):
            return self.send_error(400)
        inputs = {"Canopy fixture " + name: name for name in CASES}
        key = inputs.get(messages[-1]["content"])
        if key is None:
            return self.send_error(400)
        self.server.received.append(key)
        content, finish = CASES[key]
        body = json.dumps({"choices": [{"message": {"content": content},
                                       "finish_reason": finish}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


with ExitStack() as stack:
    servers = []
    for port in (11434, 1234):
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", port), Fixture))
        server.received = []
        servers.append(server)
    for server in servers:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
    subprocess.run([str(APP), "--planner-test"], check=True, timeout=90)
    if any(s.received != list(CASES) for s in servers):
        raise SystemExit("Missing or repeated fixture calls")
    print("Both loopback fixtures received each test exactly once.")
