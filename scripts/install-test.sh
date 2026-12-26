#!/bin/bash
set -euo pipefail
# Keep the readiness probe entry point. Python is only needed by the fixtures.
exec /usr/bin/python3 "$(dirname "$0")/test_installer.py" -v
