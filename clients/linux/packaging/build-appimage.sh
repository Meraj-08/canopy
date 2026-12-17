#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
cargo build --release --bin canopy-linux
APPDIR="$ROOT/target/Canopy.AppDir"
rm -rf "$APPDIR"
mkdir -p "$APPDIR/usr/bin"
cp "$ROOT/target/release/canopy-linux" "$APPDIR/usr/bin/canopy-linux"
cp "$ROOT/linux/packaging/canopy.desktop" "$APPDIR/canopy.desktop"
cat > "$APPDIR/AppRun" <<'EOF'
#!/usr/bin/env bash
HERE="$(dirname "$(readlink -f "${0}")")"
exec "$HERE/usr/bin/canopy-linux" "$@"
EOF
chmod +x "$APPDIR/AppRun"
echo "Staged Canopy AppDir at $APPDIR"
