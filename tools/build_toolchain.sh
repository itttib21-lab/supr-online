#!/usr/bin/env bash
# Build a local Lua 5.4 + LuaSocket toolchain into .toolchain/ for running the
# headless tests and simulator on Linux/macOS. This is a DEV/CI convenience; the
# game itself uses UE4SS's embedded Lua + a Windows LuaSocket binary (see
# tools/build_luasocket_windows.md). Nothing here is committed to git.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TC="$ROOT/.toolchain"
mkdir -p "$TC"
cd "$TC"

LUA_TAG="v5.4.6"
SOCK_TAG="v3.1.0"

if [[ ! -x "$TC/lua-5.4.6/lua" ]]; then
  echo "== building Lua $LUA_TAG =="
  [[ -f lua.tar.gz ]] || curl -fsSL -o lua.tar.gz "https://codeload.github.com/lua/lua/tar.gz/refs/tags/$LUA_TAG"
  [[ -d lua-5.4.6 ]] || tar xzf lua.tar.gz
  ( cd lua-5.4.6 && make all MYCFLAGS="-std=c99 -DLUA_USE_LINUX" MYLIBS="-lm" -j"$(nproc 2>/dev/null || echo 4)" )
fi

if [[ ! -f "$TC/runtime/socket/core.so" ]]; then
  echo "== building LuaSocket $SOCK_TAG =="
  [[ -f luasocket.tar.gz ]] || curl -fsSL -o luasocket.tar.gz "https://codeload.github.com/lunarmodules/luasocket/tar.gz/refs/tags/$SOCK_TAG"
  [[ -d luasocket-3.1.0 ]] || tar xzf luasocket.tar.gz
  ( cd luasocket-3.1.0/src && make linux LUAV=5.4 \
      LUAINC_linux="$TC/lua-5.4.6" CC="gcc" \
      MYCFLAGS="-O2 -fPIC -I$TC/lua-5.4.6" MYLDFLAGS="-shared" )
  mkdir -p "$TC/runtime/socket" "$TC/runtime/mime"
  cp luasocket-3.1.0/src/socket-3.0.0.so "$TC/runtime/socket/core.so"
  cp luasocket-3.1.0/src/mime-1.0.3.so  "$TC/runtime/mime/core.so"
fi

echo "== toolchain ready =="
"$TC/lua-5.4.6/lua" -v