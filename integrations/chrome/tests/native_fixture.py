"""Exercise the installed protocol with a disposable home and no Chrome."""
import json
import pathlib
import struct
import subprocess
import sys

host = pathlib.Path(__file__).resolve().parents[1] / "native_host.py"
with subprocess.Popen([sys.executable, "-I", str(host), "chrome-extension://" + "a" * 32 + "/"],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
    def step(phase, expected, **payload):
        data = json.dumps(dict(phase=phase, **payload)).encode()
        proc.stdin.write(struct.pack("<I", len(data)) + data)
        proc.stdin.flush()
        size, = struct.unpack("<I", proc.stdout.read(4))
        reply = json.loads(proc.stdout.read(size))
        assert reply["phase"] == expected
        return reply

    try:
        initial = dict(window=3, tab=8, url="https://library.example/docs/start")
        request = step("pair", "inspect", code=sys.stdin.readline().strip(), binding=initial)["request"]
        assert request == {"action": "read"}
        binding = dict(window=3, tab=8, document="1019c300-7536-4a81-bf10-510715c38d01",
                       url="https://library.example/docs/start")
        ticket = step("prepare", "review", binding=binding)["ticket"]
        step("approve", "dispatch", ticket=ticket, binding=binding)
        step("result", "done", binding=binding, excerpt="Library hours")
        assert proc.wait(timeout=3) == 0
    finally:
        if proc.poll() is None:
            proc.kill()
