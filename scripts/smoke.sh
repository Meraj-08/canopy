#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for app in FieldNotes Canopy; do
    codesign --verify --strict "dist/$app.app"
    "dist/$app.app/Contents/MacOS/$app" --self-test
done
