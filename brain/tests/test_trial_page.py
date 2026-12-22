"""The supervised trial pages stay local, and stop ends only their own server."""
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class TrialPageTests(unittest.TestCase):
    def run_script(self, *args):
        return subprocess.run([sys.executable, str(ROOT / "scripts/trial-page.py"), *args], capture_output=True,
                              text=True, timeout=20, env={"TMPDIR": self.tmp, "PATH": "/usr/bin:/bin"})

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tmp = folder.name

    def test_start_serves_only_the_pages_on_loopback_and_stop_ends_it(self):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        self.addCleanup(self.run_script, "stop")
        self.assertEqual(self.run_script("start", "--port", str(port)).returncode, 0)
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        for path in ("/", "/two", "/password"):
            with opener.open(f"http://127.0.0.1:{port}{path}", timeout=3) as reply:
                policy = reply.headers["Content-Security-Policy"]
                self.assertIn("default-src 'none'", policy)
                self.assertIn("form-action 'none'", policy)
        for path in ("/../trial-page.py", "/index.html", "/two?x=1"):
            with self.assertRaises(urllib.error.HTTPError):
                opener.open(f"http://127.0.0.1:{port}{path}", timeout=3)
        listening = subprocess.run(["/usr/sbin/lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN"], capture_output=True, text=True)
        if listening.stdout:
            self.assertIn(f"127.0.0.1:{port}", listening.stdout)
            self.assertNotIn(f"*:{port}", listening.stdout)
        self.assertEqual(self.run_script("stop").stdout.strip(), "Stopped")
        self.assertEqual(self.run_script("status").returncode, 1)

    def test_stop_never_signals_a_process_that_is_not_the_server(self):
        other = subprocess.Popen(["/bin/sleep", "30"])
        self.addCleanup(other.wait)
        self.addCleanup(other.kill)
        state = Path(self.tmp) / f"canopy-trial-page-{os.getuid()}.json"
        state.write_text(json.dumps({"pid": other.pid, "port": 9}))
        self.assertEqual(self.run_script("stop").stdout.strip(), "Not running")
        self.assertIsNone(other.poll())

    def test_pages_name_no_other_host_and_make_no_requests(self):
        for page in (ROOT / "scripts/fixtures/trial").glob("*.html"):
            text = page.read_text()
            self.assertIsNone(re.search(r"https?:|//[a-z]|fetch\(|XMLHttp|WebSocket|sendBeacon|<img|<link|src=", text), page.name)


if __name__ == "__main__":
    unittest.main()
