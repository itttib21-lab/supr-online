#!/usr/bin/env bash
# Start the Supraland Online companion bridge (Linux/macOS dev, or Windows via
# WSL/Git-Bash). On Windows native, use run_bridge.bat instead.
#
# This builds the local Lua+LuaSocket toolchain if needed, then runs the bridge.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

LUA="$ROOT/.toolchain/lua-5.4.6/lua"
if [[ ! -x "$LUA" ]]; then
  echo "Building local Lua + LuaSocket toolchain..."
  bash "$ROOT/tools/build_toolchain.sh"
fi

IPC="${1:-$ROOT/mod/SupralandOnline/ipc}"
mkdir -p "$IPC"
echo "Starting bridge (ipc=$IPC). Leave this window open while playing."
exec "$LUA" "$HERE/bridge.lua" "$IPC"