# Supraland Online — Implementation Plan

> **Status: implemented & tested.** The mod, companion bridge, sync engine,
> installers, docs, and CI are complete. **28 automated tests pass**
> (`make test-all`), including a real-TCP host + 3 clients + late joiner and a
> full bridge end-to-end test (real file IPC + real TCP). A live dashboard
> (`node tools/dashboard_server.js`) drives the real engine for visualization.
> Remaining work is game-side calibration (class/property names) and building the
> Windows bridge runtime — both documented. See [LIMITATIONS.md](LIMITATIONS.md).

## Goal
Add drop-in **co-op multiplayer** to Supraland (single-player UE4.26) over a
**Radmin VPN** virtual LAN, with synchronized world state and shared campaign
progression.

## Why this architecture
Supraland ships **no networking and no anti-cheat**, and is built on
**Unreal Engine 4.26**. The supported way to extend a shipped UE4 game without
source is **UE4SS** (Lua/C++ injection). Radmin VPN puts every player on one
virtual LAN (`26.x.x.x`), so peers can open **direct TCP** connections to the
host — no NAT punch-through, relay, or matchmaking service required.

We use a **host-authoritative** model:
- The host owns the truth for world objects and campaign progression.
- Clients send *intents* ("I opened door X", "I collected coin Y"); the host
  validates, applies, bumps a revision, and replicates deltas to everyone.
- Player **movement** is owner-authoritative (each peer broadcasts its own
  transform; remotes are interpolated) — standard for co-op.

## Layering (keeps the core testable without the game)
```
main.lua (UE4SS entry)         ui/menu.lua (console cmds + F7–F10 keybinds)
        │                              │
        ▼                              ▼
   game/supraland_adapter.lua   ← implements →   game/adapter.lua (interface)
        │
        ▼
   sync/replication.lua   (tick engine: host/client roles)
     ├── sync/world.lua        (entities, revisions, snapshot+delta)
     ├── sync/progression.lua  (CRDT merge: max / or / lww / gset)
     └── sync/avatar.lua       (transform interpolation)
        │
        ▼
   net/transport.lua  (TcpTransport | LoopbackTransport)
   net/protocol.lua   (length-prefixed JSON frames, versioned)
```
The entire `sync/` + `net/` stack depends only on a `GameAdapter` interface, so
it runs headless. `game/mock_adapter.lua` simulates a world for tests;
`game/supraland_adapter.lua` binds to real UE4 objects.

## In-game transport constraint (important)
UE4SS links Lua **statically and does not export the `lua_*` C API** (verified in
RE-UE4SS `deps/first/LuaRaw/xmake.lua`: `set_kind("static")`, no
`LUA_BUILD_AS_DLL`). Therefore an external LuaSocket C DLL **cannot** resolve its
`lua_*` imports inside the game, so `require("socket")` fails in UE4SS.

**Solution: a companion bridge.** A standalone Lua process (where LuaSocket loads
normally) runs the *same, already-tested* sync core and does all Radmin VPN TCP.
The UE4SS mod keeps the real UE4 adapter and exchanges state with the bridge over
a local **file mailbox** (pure-Lua `io`, no C module needed). This needs no C++
compilation by the user and reuses the verified engine verbatim.

```
Supraland (UE4SS Lua)                     Bridge (standalone Lua + LuaSocket)
  game/bridge_adapter.lua  ── up mailbox ──▶  bridge/file_ipc_adapter.lua
  (reads/writes UE4 actors) ◀─ down mailbox ──  sync/replication.lua (tested core)
                                                 net/transport.lua (TCP over Radmin)
```
The bridge is started once (run_bridge.bat); in-game `so.host`/`so.join` writes a
control file the bridge acts on. A single-process C++ UE4SS transport mod is
documented as an advanced alternative (cppmod/), for users who prefer no companion.

## Verification strategy
Because we cannot launch the Windows game here, we prove correctness of the
hard part — the distributed sync — by:
1. Unit tests for protocol framing, world deltas, progression merge, interp.
2. An **integration test** that starts a real TCP **host + 3 clients** on
   loopback, drives concurrent edits + a late joiner, and asserts every peer
   **converges** to identical world + progression state.

Lua 5.4 + LuaSocket are compiled locally (`.toolchain/`, git-ignored) to run
these. The Windows LuaSocket binary is produced by the documented build script.

## Deliverables
- UE4SS mod (`mod/SupralandOnline/`) with real Supraland bindings.
- Install + Radmin VPN guide, Windows build script for LuaSocket.
- Automated tests + headless simulator.
- Honest scope/limitations doc (what "full sync" covers, what needs the game).