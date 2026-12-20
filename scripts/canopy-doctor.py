#!/usr/bin/env python3
"""Read-only combined Canopy doctor (app-owned readiness.json + terminal runtime checks)."""

from __future__ import annotations

import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "brain" / "src"))

from canopy_brain.doctor_readiness import main  # noqa: E402

if __name__ == "__main__":
    raise SystemExit(main())
