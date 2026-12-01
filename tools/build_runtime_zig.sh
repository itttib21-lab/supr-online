#!/usr/bin/env bash
# Cross-compile the Windows bridge runtime (lua.exe, lua54.dll, socket/core.dll,
# mime/core.dll) from Linux using Zig's bundled MinGW-w64 toolchain.
#   pip install ziglang        (into .toolchain/venv, done by build_installer.sh)
# Output: bridge/runtime/  (git-ignored; embedded into the installer payload)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
ZIG="${ZIG:-$ROOT/.toolchain/venv/bin/python -m ziglang}"
LUA_SRC="$ROOT/.toolchain/lua-5.4.6"
LS_SRC="$ROOT/.toolchain/luasocket-3.1.0/src"
OUT="$ROOT/bridge/runtime"
TARGET="x86_64-windows-gnu"
mkdir -p "$OUT/socket" "$OUT/mime"

# Ensure Lua + LuaSocket sources exist (reuse the dev toolchain build).
if [ ! -f "$LUA_SRC/lua.h" ] || [ ! -f "$LS_SRC/luasocket.c" ]; then
  bash tools/build_toolchain.sh
fi

CC="$ZIG cc -target $TARGET -O2 -Wno-everything"

echo "[1/4] lua54.dll"
LUA_CORE="lapi lauxlib lbaselib lcode lcorolib lctype ldblib ldebug ldo ldump lfunc lgc linit liolib llex lmathlib lmem loadlib lobject lopcodes loslib lparser lstate lstring lstrlib ltable ltablib ltm lundump lutf8lib lvm lzio"
SRCS=""; for m in $LUA_CORE; do SRCS="$SRCS $LUA_SRC/$m.c"; done
$CC -shared -DLUA_BUILD_AS_DLL -DLUA_CORE -DLUA_LIB \
    -Wl,--out-implib,"$OUT/liblua54.dll.a" -o "$OUT/lua54.dll" $SRCS

echo "[2/4] lua.exe"
$CC -DLUA_BUILD_AS_DLL -I"$LUA_SRC" -o "$OUT/lua.exe" "$LUA_SRC/lua.c" \
    -L"$OUT" -llua54

echo "[3/4] socket/core.dll"
SOCK_SRCS="luasocket timeout buffer io auxiliar compat options inet wsocket except select tcp udp"
SRCS=""; for m in $SOCK_SRCS; do SRCS="$SRCS $LS_SRC/$m.c"; done
$CC -shared -I"$LUA_SRC" -I"$LS_SRC" -DLUASOCKET_NDEBUG \
    -DWINVER=0x0601 -D_WIN32_WINNT=0x0601 \
    -o "$OUT/socket/core.dll" $SRCS -L"$OUT" -llua54 -lws2_32

echo "[4/4] mime/core.dll"
$CC -shared -I"$LUA_SRC" -I"$LS_SRC" -DLUASOCKET_NDEBUG \
    -o "$OUT/mime/core.dll" "$LS_SRC/mime.c" "$LS_SRC/compat.c" -L"$OUT" -llua54

rm -f "$OUT/liblua54.dll.a"
echo "=== Windows runtime built ==="
ls -la "$OUT" "$OUT/socket" "$OUT/mime"
file "$OUT/lua.exe" "$OUT/lua54.dll" "$OUT/socket/core.dll" "$OUT/mime/core.dll" 2>/dev/null || true