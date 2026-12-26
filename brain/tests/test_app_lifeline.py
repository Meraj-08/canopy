"""The brain must not outlive the Canopy app that launched it."""
from __future__ import annotations

import os
import signal
import socket
import subprocess
import sys
import time
import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "src"
SERVE = [sys.executable, "-m", "canopy_brain.cli", "serve", "--local-only", "--port"]
# Stands in for Canopy: launches the brain with a pipe, prints its PID, then hangs until it is killed.
APP = """
import subprocess, sys, time
brain = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stderr=subprocess.DEVNULL)
print(brain.pid, flush=True)
time.sleep(60)
"""


def unused_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def wait_until(condition, seconds: float) -> bool:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.05)
    return condition()


def listening(port: int) -> bool:
    with socket.socket() as probe:
        return probe.connect_ex(("127.0.0.1", port)) == 0


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class AppLifelineTests(unittest.TestCase):
    def setUp(self) -> None:
        self.port = unused_port()
        self.env = {**os.environ, "PYTHONPATH": str(SRC), "CANOPY_OWNER_TOKEN": "t" * 40}
        self.env.pop("CANOPY_STOP_WITH_APP", None)

    def brain(self, **env: str) -> subprocess.Popen:
        proc = subprocess.Popen([*SERVE, str(self.port)], stdin=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, env={**self.env, **env})
        self.addCleanup(proc.stdin.close)
        self.addCleanup(proc.wait)
        self.addCleanup(proc.kill)
        self.assertTrue(wait_until(lambda: listening(self.port), 20), "brain did not start")
        return proc

    def test_brain_exits_when_the_app_is_force_killed(self) -> None:
        app = subprocess.Popen([sys.executable, "-c", APP, *SERVE, str(self.port)], stdout=subprocess.PIPE,
                               env={**self.env, "CANOPY_STOP_WITH_APP": "1"})
        self.addCleanup(app.stdout.close)
        self.addCleanup(app.wait)
        self.addCleanup(app.kill)
        pid = int(app.stdout.readline())
        self.assertTrue(wait_until(lambda: listening(self.port), 20), "brain did not start")
        os.kill(app.pid, signal.SIGKILL)
        gone = wait_until(lambda: not alive(pid), 6)
        if not gone:
            os.kill(pid, signal.SIGKILL)
        self.assertTrue(gone, "the brain outlived the app")
        self.assertFalse(listening(self.port))

    def test_app_exit_and_sigterm_close_the_brain_cleanly(self) -> None:
        for name in ("pipe", "sigterm"):
            with self.subTest(name):
                self.port = unused_port()
                proc = self.brain(CANOPY_STOP_WITH_APP="1")
                proc.stdin.close() if name == "pipe" else proc.terminate()
                self.assertEqual(proc.wait(timeout=6), 0)

    def test_brain_started_by_hand_ignores_its_input_closing(self) -> None:
        proc = self.brain()
        proc.stdin.close()
        with self.assertRaises(subprocess.TimeoutExpired):
            proc.wait(timeout=3)

    def test_tools_the_brain_starts_get_neither_the_marker_nor_the_pipe(self) -> None:
        tool = "import os, sys; print(os.environ.get('CANOPY_STOP_WITH_APP'), len(sys.stdin.read()))"
        code = ("import subprocess, sys\n"
                "from canopy_brain.app_lifeline import take_lifeline\n"
                "assert take_lifeline() is not None\n"
                f"subprocess.run([sys.executable, '-c', {tool!r}], timeout=10, check=True)\n")
        proc = subprocess.Popen([sys.executable, "-c", code], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                env={**self.env, "CANOPY_STOP_WITH_APP": "1"})
        self.addCleanup(proc.stdout.close)
        self.addCleanup(proc.stdin.close)
        self.addCleanup(proc.kill)
        # The app's end stays open here, so a tool holding the pipe would wait for ever.
        self.assertEqual(proc.wait(timeout=15), 0)
        self.assertEqual(proc.stdout.read().split(), [b"None", b"0"])

    def test_a_blocked_server_still_exits(self) -> None:
        code = ("import asyncio, time\n"
                "from canopy_brain.app_lifeline import serve_until_stopped, take_lifeline\n"
                "async def stuck():\n    print('up', flush=True); time.sleep(60)\n"
                "asyncio.run(serve_until_stopped(stuck(), take_lifeline()))\n")
        proc = subprocess.Popen([sys.executable, "-c", code], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                env={**self.env, "CANOPY_STOP_WITH_APP": "1"})
        self.addCleanup(proc.stdout.close)
        self.addCleanup(proc.kill)
        proc.stdout.readline()
        proc.stdin.close()
        self.assertEqual(proc.wait(timeout=6), 0)


if __name__ == "__main__":
    unittest.main()
