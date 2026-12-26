#!/usr/bin/env python3
"""One Chrome Native Messaging port to one local Canopy session. No logging."""
import hashlib
import json
import os
import re
import select
import socket
import struct
import sys


def read_exact(fd, size):
    data = bytearray()
    while len(data) < size:
        part = os.read(fd, size - len(data))
        if not part:
            raise EOFError
        data.extend(part)
    return bytes(data)


def main():
    if not re.fullmatch(r"chrome-extension://[a-p]{32}/", sys.argv[1]):
        return
    header = read_exact(0, 4)
    size, = struct.unpack("<I", header)
    if not 0 < size <= 1024:
        return
    data = read_exact(0, size)
    code = json.loads(data)["code"]
    if not re.fullmatch(r"[A-Z2-9]{12}", code):
        return
    identifier = hashlib.sha256(code.encode("ascii")).hexdigest()[:32]
    path = os.path.expanduser("~/.canopy-tab-" + identifier)
    with socket.socket(socket.AF_UNIX) as channel:
        channel.connect(path)
        channel.sendall(header + data)
        while True:
            ready, _, _ = select.select([0, channel], [], [], 95)
            if not ready:
                return
            if 0 in ready:
                chunk = os.read(0, 16384)
                if not chunk:
                    return
                channel.sendall(chunk)
            if channel in ready:
                chunk = channel.recv(16384)
                if not chunk:
                    return
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()


if __name__ == "__main__":
    try:
        main()
    except (IndexError, KeyError, TypeError, ValueError, EOFError, OSError):
        sys.exit(1)
