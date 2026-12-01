# Optional: single-process C++ transport (`SupralandOnlineNet`)

> **Status: advanced skeleton, untested in this repo's CI.** The default,
> fully-tested path is the **companion bridge** (`../bridge`). Use this only if
> you specifically want a single-process mod (no companion) and are comfortable
> building a UE4SS C++ mod and testing in-game.

## Why this exists

UE4SS links Lua statically without exporting `lua_*`, so LuaSocket can't load
in-game. A **C++ UE4SS mod** *can* call the Lua C API (it's built inside the UE4SS
tree), so it can register a socket library (`sonet`) directly into the game's Lua
state. The tested sync engine then runs in-process with no bridge and no file IPC.

## What it provides

`src/dllmain.cpp` registers a global `sonet` table backed by non-blocking WinSock:

| Function | Returns | Notes |
|----------|---------|-------|
| `sonet.gettime()` | number | monotonic seconds |
| `sonet.listen(host, port)` | ok, err? | host mode |
| `sonet.connect(host, port)` | conn_id, err? | async connect |
| `sonet.send(conn_id, data)` | ok | queues framed bytes |
| `sonet.poll()` | events[] | `{event="connected"/"disconnected"/"message", conn, data?}` |
| `sonet.close(conn_id)` | — | |

`poll()` returns raw byte chunks; the Lua backend does framing via
`net/protocol.lua` (same as `TcpTransport`).

## Build

1. Get the **UE4SS source** (UE4SS-RE/RE-UE4SS) and its build prerequisites
   (MSVC, xmake, the UE4SS submodule deps).
2. Copy `SupralandOnlineNet/` into the UE4SS tree's `cppmods/`.
3. Build the UE4SS solution (the `ue4ss.mod` xmake rule wires includes/libs).
4. The resulting `SupralandOnlineNet.dll` goes in `Mods/SupralandOnlineNet/dlls/`
   with an `enabled.txt`, per UE4SS C++ mod layout.

## Lua integration (sketch)

Add a `SonetTransport` backend mirroring `net/transport.lua`'s interface but
calling `sonet.*`, then select it in `main.lua` instead of the bridge:

```lua
-- net/sonet_transport.lua (sketch — implement to match TcpTransport's interface)
local Protocol = require("net.protocol")
local T = {}; T.__index = T
function T.new() return setmetatable({ decs = {}, mode = nil }, T) end
function T:listen(host, port) self.mode = "host"; return sonet.listen(host, port) end
function T:connect(host, port) self.mode = "client"; self.cid = sonet.connect(host, port); return true end
function T:send(conn, msg) sonet.send(conn, Protocol.encode(msg)) end
function T:broadcast(msg, except) for _, id in ipairs(self:connections()) do if id ~= except then self:send(id, msg) end end end
function T:poll()
  local out = {}
  for _, ev in ipairs(sonet.poll()) do
    if ev.event == "message" then
      local d = self.decs[ev.conn] or Protocol.Decoder.new(); self.decs[ev.conn] = d
      d:feed(ev.data)
      for _, m in ipairs(d:drain()) do out[#out+1] = { event = "message", conn = ev.conn, msg = m } end
    else out[#out+1] = ev end
  end
  return out
end
-- connections()/close_conn()/close(): track ids from connected/disconnected events.
```

Then in `main.lua`, use `Replication.new(SonetTransport.new(), SupralandAdapter.new(...))`
directly (no bridge). The engine, world, progression, and avatars are unchanged.

## Caveats

- This C++ is a **starting point**: verify the `on_lua_start` overload and
  `LuaMadeSimple::Lua::get_lua_state()` against your UE4SS version, complete the
  `SonetTransport` connection bookkeeping, and test thoroughly in-game.
- The bridge remains the recommended path because it is tested end-to-end and
  needs no compilation.