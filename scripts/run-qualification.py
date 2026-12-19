#!/usr/bin/env python3
"""Thin CLI wrapper invoking `canopy_brain.cli qualify` for Section 6 evaluation."""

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
