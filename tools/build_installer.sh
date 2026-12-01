#!/usr/bin/env bash
# Build the one-click Windows installer: SupralandOnline-Setup.exe
#   - cross-compiles the Windows bridge runtime (lua.exe + LuaSocket) via Zig
#   - cross-compiles the GUI installer via Zig
#   - embeds the mod + bridge + runtime as a self-extracting payload
# Requires: python3, gcc (for the dev toolchain), internet (PyPI for ziglang).
# Output:   installer/SupralandOnline-Setup.exe
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

ZIGPY="$ROOT/.toolchain/venv/bin/python"
if [ ! -x "$ZIGPY" ]; then
  echo "[setup] creating venv + installing ziglang..."
  python3 -m venv "$ROOT/.toolchain/venv"
fi
"$ZIGPY" -m pip install --quiet ziglang pefile
ZIG="$ZIGPY -m ziglang"

echo "[1/5] Windows bridge runtime"
bash tools/build_runtime_zig.sh

echo "[2/5] staging payload"
MOD_VERSION="$(sed -n 's/.*MOD_VERSION[[:space:]]*=[[:space:]]*"\([0-9.]*\)".*/\1/p' mod/SupralandOnline/Scripts/net/protocol.lua | head -n1)"
if [ -z "$MOD_VERSION" ]; then echo "ERROR: cannot read MOD_VERSION from protocol.lua" >&2; exit 1; fi
echo "       mod version: $MOD_VERSION"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -r mod/SupralandOnline/Scripts "$STAGE/Scripts"
cp mod/SupralandOnline/enabled.txt "$STAGE/enabled.txt"
printf '%s\n' "$MOD_VERSION" > "$STAGE/version.txt"
rm -rf bridge/ipc 2>/dev/null || true
cp -r bridge "$STAGE/bridge"
find "$STAGE" -name '*.pdb' -delete 2>/dev/null || true
mkdir -p "$STAGE/docs"
cp docs/INSTALL.md docs/RADMIN_SETUP.md docs/CALIBRATION.md docs/LIMITATIONS.md docs/PROGRESSION.md "$STAGE/docs/"
cp README.md "$STAGE/README.md"
cp LICENSE "$STAGE/LICENSE"

echo "[3/5] packing payload"
PAYLOAD="$ROOT/.toolchain/payload.bin"
python3 tools/make_payload.py "$STAGE" "$PAYLOAD"

echo "[4/5] compiling installer (GUI, x64)"
BASE="$ROOT/.toolchain/Setup_base.exe"
$ZIG cc -target x86_64-windows-gnu -O2 -municode -Wl,--subsystem,windows \
  -DMOD_VERSION="\"$MOD_VERSION\"" \
  installer/installer.c installer/sonet_logic.c -o "$BASE" \
  -luser32 -lgdi32 -lshell32 -lole32 -ladvapi32 -lwininet

echo "[5/5] appending payload + trailer"
FINAL="$ROOT/installer/SupralandOnline-Setup.exe"
python3 - "$BASE" "$PAYLOAD" "$FINAL" <<'PY'
import sys, struct, os
base, payload, final = sys.argv[1:4]
b = open(base, "rb").read()
d = open(payload, "rb").read()
off = len(b)
with open(final, "wb") as f:
    f.write(b); f.write(d)
    f.write(struct.pack("<Q", off)); f.write(b"SONETPK1")
print(f"Final installer: {final} ({os.path.getsize(final)} bytes; payload {len(d)} bytes)")
PY

echo "=== verifying PE + payload ==="
"$ZIGPY" - "$FINAL" <<'PY'
import sys, pefile, struct
p = sys.argv[1]
pe = pefile.PE(p, fast_load=True)
assert pe.FILE_HEADER.Machine == 0x8664, "not x64"
assert pe.OPTIONAL_HEADER.Subsystem == 2, "not GUI"
data = open(p, "rb").read()
off = struct.unpack("<Q", data[-16:-8])[0]
assert data[-8:] == b"SONETPK1", "bad trailer magic"
assert data[off:off+4] == b"SNPK", "bad payload magic"
n = struct.unpack("<I", data[off+4:off+8])[0]
print(f"OK: x64 GUI, payload at {off}, {n} entries")
PY
echo "Done: $FINAL"