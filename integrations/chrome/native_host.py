#!/usr/bin/env python3
"""One Chrome Native Messaging port to one local Canopy session. No logging."""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import socket
import struct
import sys


# Wire fields only. ChromeExchange owns consent, ticket and target checks.
CHART = {"id": str, **dict.fromkeys(("x", "y", "width", "height",
                                    "viewportWidth", "viewportHeight"), (int, float))}
TAB = {"window": int, "tab": int, "url": str}
BOUND = {**TAB, "document": str, "destination": str, "chart": CHART}
OPTIONAL = {"destination", "chart", "label", "excerpt"}
STEPS = (
    ("pair", {"code": str, "binding": TAB}, "inspect", {"request": {"action": str, "label": str}}),
    ("prepare", {"binding": BOUND}, "review", {"ticket": str}),
    ("approve", {"binding": BOUND, "ticket": str}, "dispatch", {}),
    ("result", {"binding": BOUND, "excerpt": str}, "done", {}),
)


def unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError
    return fields


def check_fields(message, schema):
    if not isinstance(message, dict) or message.keys() - schema.keys():
        raise ValueError
    for key, expected in schema.items():
        value = message.get(key)
        if value is None and key in OPTIONAL:
            continue
        if isinstance(expected, dict):
            check_fields(value, expected)
        elif isinstance(value, bool) or not isinstance(value, expected):
            raise ValueError


def read_exact(fd, size, other):
    data = bytearray()
    while len(data) < size:
        # A disconnect on either side must also interrupt a partial frame.
        ready, _, _ = select.select([fd] if other is None else [fd, other], [], [], 95)
        if not ready or other in ready:
            raise EOFError
        part = os.read(fd, size - len(data))
        if not part:
            raise EOFError
        data.extend(part)
    return bytes(data)


def read_frame(fd, other, phase, fields):
    header = read_exact(fd, 4, other)
    size, = struct.unpack("<I", header)
    if not 0 < size <= (1024 if phase == "pair" else 16384):
        raise ValueError
    data = read_exact(fd, size, other)
    message = json.loads(data.decode("utf-8"), object_pairs_hook=unique_fields)
    check_fields(message, {"phase": str, **fields})
    if message["phase"] != phase:
        raise ValueError
    return header + data, message


def registered_caller(args):
    # Chrome supplies the caller at launch, outside the popup message stream.
    if len(args) != 1 or not re.fullmatch(r"chrome-extension://[a-p]{32}/", args[0]):
        return False
    registration = Path.home() / "Library/Application Support/Google/Chrome/NativeMessagingHosts/dev.canopy.tab.json"
    with registration.open(encoding="utf-8") as stream:
        manifest = json.load(stream, object_pairs_hook=unique_fields)
    if not isinstance(manifest, dict):
        return False
    path = manifest.get("path")
    return (manifest.get("name") == "dev.canopy.tab"
            and manifest.get("type") == "stdio"
            and manifest.get("allowed_origins") == args
            and isinstance(path, str) and os.path.isabs(path)
            and os.path.samefile(path, __file__))


def main():
    if not registered_caller(sys.argv[1:]):
        return
    action = None
    with socket.socket(socket.AF_UNIX) as channel:
        for phase, fields, reply, response in STEPS:
            frame, message = read_frame(0, None if phase == "pair" else channel.fileno(), phase, fields)
            if phase == "pair":
                code = message["code"]
                if not re.fullmatch(r"[A-Z2-9]{12}", code):
                    return
                identifier = hashlib.sha256(code.encode("ascii")).hexdigest()[:32]
                channel.connect(os.path.expanduser("~/.canopy-tab-" + identifier))
            elif phase == "result" and message.get("excerpt") is not None:
                if action != "read" or message["binding"].get("chart") is not None:
                    raise ValueError
            channel.sendall(frame)
            answer, response_message = read_frame(channel.fileno(), 0, reply, response)
            if reply == "inspect":
                action = response_message["request"]["action"]
            sys.stdout.buffer.write(answer)
            sys.stdout.buffer.flush()


if __name__ == "__main__":
    try:
        main()
    except (IndexError, KeyError, TypeError, ValueError, RecursionError, EOFError, OSError):
        sys.exit(1)
