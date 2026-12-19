#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for app in FieldNotes Canopy; do
    codesign --verify --strict "dist/$app.app"
done
dist/FieldNotes.app/Contents/MacOS/FieldNotes --self-test
.build/release/CanopySmoke --self-test
