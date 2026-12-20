#!/usr/bin/env python3
"""Run Section 6 qualification and the separate P2 measurement tables.

Forwards every argument to ``canopy_brain.cli qualify``. ``--measurement-only``
prints fixture and human-app tables and exits 0 when the input loads. The
default qualify exit code is unchanged. Missing timings stay missing, and
``ack_ms`` is not treated as acknowledgement. This script does not invent
comparison scores.
"""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "brain" / "src"
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

from canopy_brain.cli import main  # noqa: E402


if __name__ == "__main__":
    raise SystemExit(main(["qualify", *sys.argv[1:]]))
