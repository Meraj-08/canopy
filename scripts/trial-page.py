#!/usr/bin/env python3
"""Local pages for the supervised Act trial. Loopback only, dummy data.

    python3 scripts/trial-page.py start [--port 8791]
    python3 scripts/trial-page.py status
    python3 scripts/trial-page.py stop
"""
import argparse
import http.server
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

PAGES = Path(__file__).resolve().parent / "fixtures" / "trial"
ROUTES = {"/": "index.html", "/two": "two.html", "/forgot": "forgot.html", "/password": "password.html"}
STATE = Path(tempfile.gettempdir()) / f"canopy-trial-page-{os.getuid()}.json"
MARK = "Canopy-Trial-Page"
# The pages cannot load, connect or submit anywhere, even if one is edited.
POLICY = ("default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
          "form-action 'none'; base-uri 'none'; frame-ancestors 'none'")


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = ROUTES.get(self.path)
        body = (PAGES / name).read_bytes() if name else b"Not found"
        self.send_response(200 if name else 404)
        for key, value in {
            "Content-Type": "text/html; charset=utf-8" if name else "text/plain",
            "Content-Length": str(len(body)), "Content-Security-Policy": POLICY,
            "Cache-Control": "no-store", "Referrer-Policy": "no-referrer", MARK: str(os.getpid()),
        }.items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def running():
    """The recorded server, only if it still answers with its own process id."""
    try:
        state = json.loads(STATE.read_text())
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(f"http://127.0.0.1:{int(state['port'])}/two", timeout=1) as reply:
            return state if reply.headers.get(MARK) == str(state["pid"]) else None
    except (OSError, ValueError, KeyError, TypeError):
        return None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["start", "stop", "status", "serve"])
    parser.add_argument("--port", type=int, default=8791)
    args = parser.parse_args()
    if args.command == "serve":  # Internal: the background half of start.
        http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
    state = running()
    if args.command == "start":
        if state:
            print(f"Already running: http://127.0.0.1:{state['port']}/")
            return 0
        child = subprocess.Popen([sys.executable, __file__, "serve", "--port", str(args.port)], start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        STATE.write_text(json.dumps({"pid": child.pid, "port": args.port}))
        for _ in range(50):
            if running():
                print(f"Trial page:    http://127.0.0.1:{args.port}/\nAccount link:  http://127.0.0.1:{args.port}/forgot\nPassword page: http://127.0.0.1:{args.port}/password")
                return 0
            if child.poll() is not None:
                break
            time.sleep(0.1)
        if child.poll() is None:
            child.terminate()
        STATE.unlink(missing_ok=True)
        print(f"Could not start. Port {args.port} may be in use; try --port.", file=sys.stderr)
        return 1
    if args.command == "status":
        print(f"Running: http://127.0.0.1:{state['port']}/" if state else "Not running")
        return 0 if state else 1
    if state:
        os.kill(state["pid"], signal.SIGTERM)
    STATE.unlink(missing_ok=True)
    print("Stopped" if state else "Not running")
    return 0


if __name__ == "__main__":
    sys.exit(main())
