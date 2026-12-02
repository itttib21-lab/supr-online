#!/usr/bin/env bash
# Build a release zip of the mod + bridge + docs (no toolchain, no runtime
# binaries, no IPC scratch files). The Windows bridge runtime is built separately
# (tools/build_bridge_windows.ps1 or CI) and shipped as its own artifact.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VER="$(grep -oE 'MOD_VERSION = "[^"]+"' mod/SupralandOnline/Scripts/net/protocol.lua | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || echo 0.1.0)"
OUT="$ROOT/release"
STAGE="$OUT/SupralandOnline"
mkdir -p "$STAGE"
rm -rf "$STAGE"
mkdir -p "$STAGE"

# Mod (exclude scratch/runtime).
mkdir -p "$STAGE/mod"
cp -r mod/SupralandOnline "$STAGE/mod/"
rm -rf "$STAGE/mod/SupralandOnline/ipc" "$STAGE/mod/SupralandOnline/Scripts/vendor/socket" 2>/dev/null || true
find "$STAGE" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true

# Bridge (exclude runtime binaries + scratch).
mkdir -p "$STAGE/bridge"
cp -r bridge/. "$STAGE/bridge/"
rm -rf "$STAGE/bridge/runtime" "$STAGE/bridge/ipc" 2>/dev/null || true

# Tools + docs + meta.
cp -r tools docs "$STAGE/"
cp install.ps1 README.md LICENSE Makefile "$STAGE/"
cp -r tests "$STAGE/"

ZIP="$OUT/SupralandOnline-$VER.zip"
rm -f "$ZIP"
( cd "$OUT" && zip -rq "SupralandOnline-$VER.zip" "SupralandOnline" )
echo "Built $ZIP"
echo "Contents:"
unzip -l "$ZIP" | tail -5