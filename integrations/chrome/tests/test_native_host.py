"""Exercise the real relay with disposable pipes and a synthetic Unix peer."""
import hashlib
import json
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import unittest

HOST = Path(__file__).resolve().parents[1] / "native_host.py"
ORIGIN = "chrome-extension://" + "a" * 32 + "/"
CODE = "ABCDEFGH2345"
TAB = dict(window=3, tab=8, url="https://library.example/docs/start")
CHART = dict(id="1019c300-7536-4a81-bf10-510715c38d01", x=2, y=3, width=80,
             height=60, viewportWidth=800, viewportHeight=600)
BOUND = dict(TAB, document="a" * 32, destination=None, chart=CHART)


def frame(message, size=None):
    data = json.dumps(message).encode()
    if size:
        data = data.ljust(size)
    return struct.pack("<I", len(data)) + data


class RelayTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(directory.cleanup)
        name = ".canopy-tab-" + hashlib.sha256(CODE.encode()).hexdigest()[:32]
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(Path(directory.name) / name))
            listener.listen()
            listener.settimeout(3)
            self.proc = subprocess.Popen([sys.executable, "-I", str(HOST), ORIGIN],
                                         env={"HOME": directory.name}, stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.addCleanup(self.cleanup_host)
            pair = frame(dict(phase="pair", binding=TAB, code=CODE))
            self.send(pair)
            self.peer, _ = listener.accept()
        self.addCleanup(self.peer.close)
        self.peer.settimeout(3)
        self.reader = self.peer.makefile("rb")
        self.addCleanup(self.reader.close)
        self.assertEqual(self.reader.read(len(pair)), pair)
        self.reply(dict(phase="inspect", request=dict(action="chart", label="Sales")))

    def cleanup_host(self):
        if self.proc.poll() is None:
            self.proc.kill()
        _, errors = self.proc.communicate()
        self.assertEqual(errors, b"")

    def send(self, data):
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def reply(self, message):
        data = frame(message)
        self.peer.sendall(data)
        self.assertEqual(self.proc.stdout.read(len(data)), data)

    def test_chart_metadata_and_terminal_done(self):
        for message, response in [
            (dict(phase="prepare", binding=BOUND), dict(phase="review", ticket="ticket")),
            (dict(phase="approve", binding=BOUND, ticket="ticket"), dict(phase="dispatch")),
            (dict(phase="result", binding=BOUND, excerpt=None), dict(phase="done")),
        ]:
            data = frame(message, 16384)
            self.send(data[:2])
            self.send(data[2:])
            self.assertEqual(self.reader.read(len(data)), data)
            self.reply(response)
        self.assertEqual(self.proc.wait(timeout=2), 0)
        self.assertEqual(self.reader.read(), b"")

    def test_oversize_header_never_forwarded(self):
        self.send(struct.pack("<I", 16385))
        self.assertEqual(self.reader.read(1), b"")

    def test_preview_never_forwarded(self):
        self.send(frame(dict(phase="prepare", binding=dict(BOUND, chart=dict(CHART, preview="fixture")))))
        self.assertEqual(self.reader.read(1), b"")

    def test_duplicate_key_never_forwarded(self):
        data = b'{"phase":"prepare","binding":null,"binding":' + json.dumps(BOUND).encode() + b'}'
        self.send(struct.pack("<I", len(data)) + data)
        self.assertEqual(self.reader.read(1), b"")

    def test_no_approval_before_review(self):
        self.send(frame(dict(phase="approve", binding=BOUND, ticket="ticket")))
        self.assertEqual(self.reader.read(1), b"")

    def review(self):
        data = frame(dict(phase="prepare", binding=BOUND))
        self.send(data)
        self.assertEqual(self.reader.read(len(data)), data)
        self.reply(dict(phase="review", ticket="ticket"))

    def test_oversize_reply_never_forwarded(self):
        data = frame(dict(phase="prepare", binding=BOUND))
        self.send(data)
        self.assertEqual(self.reader.read(len(data)), data)
        self.peer.sendall(struct.pack("<I", 16385))
        self.proc.wait(timeout=2)
        self.assertEqual(self.proc.stdout.read(), b"")

    def test_chart_result_cannot_carry_excerpt(self):
        self.review()
        data = frame(dict(phase="approve", binding=BOUND, ticket="ticket"))
        self.send(data)
        self.assertEqual(self.reader.read(len(data)), data)
        self.reply(dict(phase="dispatch"))
        self.send(frame(dict(phase="result", binding=BOUND, excerpt="fixture")))
        self.assertEqual(self.reader.read(1), b"")

    def test_missing_ticket(self):
        self.review()
        self.send(frame(dict(phase="approve", binding=BOUND)))
        self.assertEqual(self.reader.read(1), b"")

    def test_refused_approval_never_retried(self):
        self.review()
        data = frame(dict(phase="approve", binding=BOUND, ticket="stale"))
        self.send(data)
        self.assertEqual(self.reader.read(len(data)), data)
        # ChromeExchange signals refusal by closing without dispatch.
        self.peer.shutdown(socket.SHUT_WR)
        self.proc.wait(timeout=2)
        self.assertEqual(self.proc.stdout.read(), b"")
        self.assertEqual(self.reader.read(), b"")

    def test_stop_during_fragment(self):
        self.send(b"\x01")
        self.peer.shutdown(socket.SHUT_WR)
        self.assertEqual(self.reader.read(), b"")


if __name__ == "__main__":
    unittest.main()
