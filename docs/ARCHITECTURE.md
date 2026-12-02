# Architecture

## Design goals

1. Add co-op to a single-player UE4 game **without game source**.
2. Work over a **Radmin VPN** virtual LAN with **no port forwarding / relay**.
3. Keep the hard part — distributed state sync — **fully testable headless**.
4. Require **no C++ compilation** from end users.

## Layers

```
┌─────────────────────────── Supraland (UE4SS Lua) ───────────────────────────┐
│ main.lua ── ui/menu.lua (console + keybinds) ── ui/overlay.lua (F6 UMG panel) │
│     │            ui/hud_model.lua (pure status/controls view-model)          │
│     ▼                                                                        │
│ game/bridge_adapter.lua ── game/supraland_adapter.lua ── game/ue.lua (UE4SS)  │
│     │  (reads/writes UE4 actors; detects local changes as intents)            │
└─────┼────────────────────────────────────────────────────────────────────────┘
      │  file mailbox (util/ipc.lua): up_state/up_events ▲▼ down_cmds/down_state
┌─────┼─────────────────────────── Bridge (standalone Lua) ────────────────────┐
│ bridge/bridge.lua ── bridge/file_ipc_adapter.lua                              │
│     │                                                                        │
│     ▼                                                                        │
│ sync/replication.lua  (host/client engine)                                   │
│   ├── sync/world.lua        entities, revisions, snapshot + delta            │
│   ├── sync/progression.lua  CRDT: flags / gset / PN-counter / LWW            │
│   └── sync/avatar.lua       transform interpolation                          │
│     │                                                                        │
│     ▼                                                                        │
│ net/transport.lua (TcpTransport) ── net/protocol.lua (framed JSON)           │
└─────┼────────────────────────────────────────────────────────────────────────┘
      │  TCP over Radmin VPN (26.x.x.x)
      ▼
   other players' bridges
```

The `sync/` + `net/` stack depends only on a **`GameAdapter` interface**
(`game/adapter.lua`). Two implementations exist:
- `game/mock_adapter.lua` — simulated world for tests.
- `bridge/file_ipc_adapter.lua` — feeds the engine from the file mailbox.

This seam is what lets the entire engine run headless and be verified without the
game.

## Why a companion bridge?

UE4SS links Lua **statically** and does **not** export the `lua_*` C API
(verified in RE-UE4SS `deps/first/LuaRaw/xmake.lua`: `set_kind("static")`, no
`LUA_BUILD_AS_DLL`). An external LuaSocket C DLL therefore cannot resolve its
`lua_*` imports inside the game, so `require("socket")` fails in UE4SS.

Rather than ship a C++ mod that users must compile, we run the **same tested Lua
engine** in a standalone Lua process (where LuaSocket loads normally) and bridge
it to the game over a **local file mailbox** (pure-Lua `io`, no C module). The
in-game mod keeps the real UE4 adapter; the bridge owns the network.

Trade-off: a companion process + ~1 frame of IPC latency. For LAN co-op with
interpolation this is negligible. A single-process **C++ UE4SS transport mod** is
provided as an advanced alternative under [`cppmod/`](../cppmod/).

## Host-authoritative model

- **World & progression:** the host is the single source of truth. Clients send
  *intents* (`set_entity`, `patch_entity`, `remove_entity`, `progress`, `event`).
  The host validates, applies, bumps a monotonic `seq`, and broadcasts deltas.
  New joiners get a full **snapshot**, then deltas. TCP guarantees ordering, so
  deltas apply cleanly; stale/duplicate seqs are ignored (idempotent).
- **Movement:** owner-authoritative. Each peer samples its own transform + vitals
  (health) at `avatar_hz` and the host relays it; remotes render at
  `host_now - interp_delay` with interpolation + bounded extrapolation
  (`sync/avatar.lua`). Timestamps are in **host clock time** (see Sync quality
  below); near-identical poses are suppressed with a keyframe heartbeat.
- **Dynamic entities (enemies / physics):** host-authoritative *simulation*. The
  host runs their AI/physics and streams transforms in `dyn` batches at `dyn_hz`;
  clients render interpolated puppets (`sync/dynamics.lua`) with local AI/physics
  disabled. Discrete state (enemy health/death) still uses the world channel.
- **Progression:** a state-based **CRDT** (`sync/progression.lua`) so concurrent
  edits merge deterministically — see [PROGRESSION.md](PROGRESSION.md).
- **Reliability:** clients **auto-reconnect** with exponential backoff and get a
  fresh snapshot; the host broadcasts a periodic **keyframe snapshot**
  (`resync_interval`), and a client can request one on demand (`so.resync`).

## Sync quality (v0.4.0)

Four upgrades make the replication smooth, efficient, and robust across real
machines — all in the transport-agnostic engine, so they are unit-tested headless:

- **Host-reference clock sync (`sync/clock.lua`).** The host is the time authority.
  Clients periodically `ping {t0}`; the host replies `pong {t0, t1}`. The client
  estimates `offset = t1 - (t0 + t3)/2` (NTP-style) so `host_time = local + offset`.
  Every transform timestamp on the wire is in host time, and every receiver renders
  on that shared timeline. **This fixes the core cross-machine bug:** without it,
  two players whose wall clocks differ would mis-interpolate (remote avatars freeze
  at spawn or jitter). The first fix snaps; later fixes slew with a bounded step.
- **Adaptive interpolation buffer.** The same round trips measure RTT + RFC3550
  jitter. The render delay becomes `base + clamp(jitter * gain, 0, max_extra)`, so a
  jittery link gets a deeper buffer (smoother) while a clean LAN stays low-latency.
- **Transform send suppression.** Avatars and dynamic entities skip poses that
  haven't changed beyond `xf_epsilon`/`rot_epsilon`, with a `xf_keyframe` heartbeat
  (default 1 s) so late joiners and drift still converge. Idle enemies and resting
  physics blocks cost ~zero bandwidth between keyframes; vitals changes always pass.
- **Host intent hardening.** A per-connection **token bucket** (`intent_rate` /
  `intent_burst`) caps a flooding client, and **structural validation** rejects
  malformed intents (unknown kind, bad id/props/op) before they touch authoritative
  state. Counters (`stats.rejected`, `stats.throttled`) surface in diagnostics.

Link quality (RTT, jitter, clock offset, buffer depth) flows through the bridge
status into the F6 interface panel, so players can see their sync health live.

## World change detection (no per-Blueprint hooks)

Instead of hooking every interaction Blueprint (names vary by version), the
Supraland adapter **registers actors by class pattern** (`game/bindings.lua`) and
**polls their replicated properties** each tick. Local changes become intents;
replicated changes are written back. **Echo suppression**: applying a remote
change updates the actor's last-synced props so it is never re-emitted as a new
intent. Level-placed actors share stable object paths across players loading the
same map, which makes them natural network IDs.

## File mailbox protocol (`util/ipc.lua`)

- **Snapshot** files (`up_state.json`, `down_state.json`): one JSON document,
  rewritten atomically (latest-wins). High-rate state: transform, avatars,
  progression, status.
- **Mailbox** files (`up_events.jsonl`, `down_cmds.jsonl`): append-only JSONL with
  monotonic `seq` + **ack-based compaction**. Must-not-drop messages: intents,
  apply-commands, events, chat. The reader skips an unparseable trailing line (a
  partial write in flight); compaction only removes acked lines.
- **Control** (`control.json`): the mod tells the bridge to host/join/stop.
- **Status** (`bridge_status.json`): the bridge's liveness + session summary.

## Threading

UE4SS 3.0.1 has **three** relevant threads (verified against the v3.0.1 sources):

- **Game thread** — the only thread that may touch UE4 objects / call UFunctions.
- **Worker thread** — fires `RegisterKeyBind` callbacks *while holding the action
  mutex*.
- **Async thread** — runs `LoopAsync` / `ExecuteWithDelay` callbacks.

Crucially, all of these run Lua on coroutines of **one shared global Lua state**,
and UE4SS does **not** serialize Lua execution between the async and game
threads. Running Lua on the async thread *at the same time* as the game thread
races the shared state (GC / string table) and crashes the game ("Fatal error!").
`ExecuteInGameThread` is **asynchronous**: it queues a closure that runs inside
the next `ProcessEvent` on the game thread.

**The model (v0.7.2): ALL mod logic runs on the game thread.** The async thread
is only a timer. `game/ue.lua` provides:

- `UE.post(fn)` — run `fn` as a game-thread action. **Inline** if already inside
  one of our actions (detected by Lua coroutine identity), otherwise queue it
  fire-and-forget. Used for the pump body, writes, UI, and entry points.
- `UE.on_game_thread(fn)` — like `post` but returns `ok, result`. Inside an
  action it is inline/synchronous (the normal case); outside it queues and
  returns `false, "deferred"` (never blocks). Used for reads.
- `UE.defer(fn)` — entry-point hop (= `post`). Every keybind / console command
  goes through it, so the worker/game thread is released immediately.

`main.lua`'s `LoopAsync` is a pure timer: each tick it `UE.post`s the whole pump
(pump + overlay refresh) to the game thread and does almost no Lua itself. A
`pending` flag prevents queuing a new tick before the previous one finishes.
Because the pump runs as one game-thread action, every adapter read/write inside
it executes **inline and synchronously** — no queuing, no waiting, no races.

To keep the game-thread pump cheap, the large **world scan** lives in its own
snapshot `up_world.json` (written only on (re)scan, read once by the bridge at
host start); the per-tick `up_state.json` carries only transform / vitals /
dynamics. The periodic actor rescan runs every `rescan_interval` (8 s) to limit
game-thread hitches.

History: v0.7.0 ran `controller.host` directly in the worker-thread keybind
callback (crash). v0.7.1 deferred to the async thread but used a busy-wait to
collect read results — that kept the async Lua VM spinning concurrently with the
game thread and still crashed. v0.7.2 removes the busy-wait entirely and moves
all logic to the game thread. All UE access is additionally wrapped in
`pcall` + `IsValid`. The bridge runs its own process loop with non-blocking
sockets (`settimeout(0)`), so it never blocks on I/O.

**Actor enumeration (v0.7.3).** Even with the threading fixed, `F7` still crashed
on the user's build: the world scan reported `0 … of 0 total` and the game then
hit a native "Fatal error!". The culprit was `UE.all_actors` using
`GameplayStatics:GetAllActorsOfClass` and iterating the returned **`TArray`** —
out-array marshaling that can read invalid memory on some UE4SS/UE builds (a
native crash `pcall` cannot catch). v0.7.3 switches to UE4SS-native
**`FindAllOf("Actor")`**, which returns a plain 1-indexed Lua table of *all*
instances including Blueprint subclasses (or `nil` when there are none). A
successful `FindAllOf` call is trusted even when it returns `nil` (= "no actors",
e.g. not in a loaded world) so we never fall through to the crash-prone path;
`GetAllActorsOfClass` remains only as a guarded last resort if `FindAllOf` is
absent. Progression reads now keep only plain boolean/number/string values, so
UE4SS bitfield/struct userdata never reaches the JSON encoder. Host start logs
six numbered steps (`session step N/6 …`) so any future native crash is pinned to
the exact failing step in `UE4SS.log`.

**Performance: keeping the game-thread pump cheap (v0.7.4).** Once `FindAllOf`
actually returned the level's hundreds/thousands of actors, hosting tanked FPS to
near zero: the pump ran on the game thread and did *unbounded* O(all-actors) work
every 33 ms tick — reading every tracked actor's properties, sampling every
dynamic's transform, and re-parsing the whole intent mailbox (`compact`) each
tick. Broad default class patterns made it worse (`"pot"` matched `SpotLight`,
`"trigger"` matched every `TriggerVolume`, bare `"platform"` matched static
meshes), inflating the synced set. v0.7.4 bounds every per-tick cost:

- **Discrete world polling** (`poll_intents`) is rate-limited to `world_poll_hz`
  (4 Hz) and budgeted to `world_poll_budget` (120) actors per pass via a
  round-robin cursor; changes/removals surface within a couple of seconds even
  for big worlds. The local player's transform/vitals still push every tick.
- **Host dynamics** are sampled at `dyn_sample_hz` (12 Hz), at most
  `dyn_sample_budget` (48) per pass (round-robin). A pose **cache** always holds
  every live dynamic — a full sweep runs at host start and on each
  re-enumeration (`dyn_scan_interval`, 20 s) — because the bridge reads a missing
  sample as a *removal*. Between sweeps, budgeted refreshes update subsets and a
  transient `nil` keeps the last pose (real removals come from re-enumeration).
- **Intent-mailbox compaction** runs on a timer (`compact_interval`, 2 s), not
  every tick, so the thousands of `set_entity` intents seeded at host start are
  not re-parsed 30×/second.
- **Category matching** (`Bindings.match_category`) is memoized per class-name
  string, and full actor walks are infrequent (`rescan_interval` /
  `dyn_scan_interval`, 20 s). The false-positive patterns were removed.

All knobs live in `config.lua` and can be tuned live with `so.set`.

**Further FPS: cutting file I/O, JSON and idle writes (v0.7.5).** With the actor
work bounded, the remaining per-tick game-thread cost was the file mailbox itself
and redundant UE4 writes. v0.7.5 removes most of it:

- **Split snapshots.** Dynamic poses moved out of the per-tick `up_state.json`
  into `up_dyn.json`, rewritten only when a sample pass actually ran
  (`dyn_sample_hz`); the dynamic id list lives in `up_world.json`. `up_state`
  now carries just transform / vitals / progression seed, so the 20 Hz write is
  tiny.
- **Skip-identical writes.** `Snapshot:write` compares the encoded JSON to the
  last write and skips the disk write when unchanged (an idle player's state
  costs no file I/O).
- **Incremental mailbox.** `Mailbox:read_new` parses only the bytes appended
  since the previous read (one seek when idle); a shrunk file means the writer
  compacted, so it restarts without re-delivering acked messages. `ack` writes
  only when it advanced, and `append_batch` seeds the whole world in one open.
- **Idle-write suppression.** `apply_dynamic` / `update_avatar` skip the
  game-thread action entirely when the pose has not moved (a resting enemy or a
  standing-still remote player needs no `SetActorLocation`/`Rotation`).
- **Client apply budget.** Applying remote dynamic puppets is round-robin
  budgeted (`dyn_apply_budget`), mirroring the host sample budget.
- **Bridge per-tick cache.** `FileIpcAdapter` reads each snapshot at most once
  per bridge tick (`begin_tick`, called by `Replication:update`) instead of
  re-reading + re-parsing `up_state` for every dynamic sample.
- **Cheaper JSON + cadence.** Integer encoding takes a `tostring` fast path, and
  the pump runs at 20 Hz (`pump_interval_ms`, was 30 Hz) — the bridge interpolates
  remote motion, so it stays smooth. The local pawn lookup is cached briefly.

**Eliminating periodic freezes: the incremental actor walk (v0.7.6).** Even with
per-tick work bounded, a *periodic* freeze remained: every `rescan_interval` the
host did a full-level walk (`_scan`) and `enumerate_dynamics` did another — each
iterating every actor with `class_name` reflection in a single frame (hundreds of
ms on a big level), and the two could coincide. v0.7.6 replaces both with one
**incremental walk**:

- `_walk_begin` takes one `FindAllOf` snapshot; `_walk_step(budget)` classifies
  only `scan_budget` (120) actors per pump tick into world + dynamic accumulators.
  A full level spreads over a couple of seconds of tiny slices instead of one
  stalled frame. On completion the world index/tracked set and the dynamic list
  are committed together.
- `enumerate_dynamics` now returns the cached `dyn_list` the walk maintains (the
  periodic call is cheap); only the very first call, before any walk, does one
  synchronous full walk. Host start (`enumerate_world`) uses one full walk to seed
  both channels at once.
- **Client index rescans are throttled** (`client_scan_interval`, 2 s): a world
  snapshot referencing many not-yet-indexed ids no longer triggers a full walk
  per missing id — at most one walk per interval; stragglers apply on a later
  snapshot / resync.

If a machine still hitches during a walk, lower `scan_budget` (e.g.
`so.set scan_budget 60`).

**Camera-movement freezes + the pump profiler (v0.7.7).** A remaining freeze
correlated with moving the camera: when the player moves, the transform changes,
so `up_state` is written every tick (idle writes are skipped). The old atomic
write (`tmp` + `os.remove` + `os.rename`) fails and retries on Windows whenever
the bridge holds the file open for reading, making each moving-player write
expensive. v0.7.7:

- **Direct snapshot writes.** `write_atomic` now truncate+writes in place (no
  temp/rename). Readers tolerate a torn read (`json.decode` is pcall-guarded; the
  mailbox skips incomplete lines), so an occasional partial read just falls back
  to the previous value for one tick.
- **Cached actor classification.** The walk memoizes each actor's category
  (weak-keyed), so the first walk pays the class-name reflection and later rescans
  reuse it — periodic walks become cheap table lookups.
- **No synchronous client walk.** `_find_actor` never full-walks; a missing id
  kicks the incremental walk (throttled) and applies on a later snapshot/resync.
  The client index is seeded once at join.
- **Pump profiler.** Each pump times its four sections (state / intents / cmds /
  apply) and logs a breakdown to `UE4SS.log` when a tick exceeds `perf_log_ms`
  (30 ms; `0` disables). This pins any remaining freeze to the exact step.

**Join-at-start spawn (v0.7.8).** A joining client used to stay wherever their
own save left them — often a different part of the map than the host. Now the
host publishes a **spawn point** and joiners are teleported there once:

- **Capture (host).** `BridgeAdapter:start("host")` pins
  `config.spawn_point` (set by `so.setspawn`, persisted to `spawn_point.json`)
  or, by default, the host's own position at host time — typically the starting
  house. It is written to `up_world.json` alongside the world scan.
- **Transport.** `FileIpcAdapter:get_spawn_point()` reads it; every full
  snapshot (`_build_snapshot`) carries `spawn_point`. On the client the
  replication engine calls `adapter:set_spawn_point(p)`, and `flush` relays it
  through `down_state.json`. A mid-session `so.setspawn` rewrites `up_world`, so
  the next keyframe carries the new point (no reconnect needed).
- **Apply (client).** The mod pump teleports the local pawn
  (`K2_SetActorLocation` with `bTeleport=true`, velocity zeroed, +20 Z lift)
  the first time a spawn point arrives, then latches `_join_spawned` — later
  keyframes never yank the player again. `join_teleport=false` opts out;
  `so.spawn` teleports on demand. All UE calls stay on the game thread.

**Join from the main menu (v0.7.9).** `so.join` / F8 used to require a loaded
save ("Load into the game world first"). Now a join request made in the menu is
handled by `game/auto_join.lua`, a pure state machine driven by the game-thread
pump:

1. **Request.** Not in-world → the ip/port is remembered and the user sees
   `[auto-join]` progress lines. `auto_enter_world=false` restores the old warn.
2. **Open the map.** Only from a *menu-like* level (`GetCurrentLevelName`
   matches `menu_level_pattern`, default `menu|splash|title|frontend|start`).
   The base game's world map is **`Map`** (`/Game/FirstPersonBP/Maps/Map`,
   confirmed from the game's pak data); `game_map` overrides it (Crash DLC:
   `Crash`, SIU: `DLC2_Complete`), `game_maps` is the candidate list. The open
   goes through `ExecuteConsoleCommand("open <map>")` with the menu's
   PlayerController as context — a wrong name fails the travel harmlessly.
   A non-menu level without a pawn is treated as *loading* and never re-opened
   (protects respawns / level travel in-game).
3. **Join.** Once the local pawn exists, the machine calls `controller.join`
   exactly once — the normal bridge start, WELCOME, snapshot, and the v0.7.8
   teleport to the host's starting-house spawn. A deadline
   (`menu_enter_timeout`, 45 s) gives up with a manual-load hint.

**Join connection watchdog (v0.7.11).** "Connecting..." used to stay on screen
forever when the bridge process was not running or the host was unreachable —
the mod had no feedback path for a failed join. `BridgeAdapter:check_connection`
(now run from the pump while a join is pending) compares wall-clock time against
the bridge's `bridge_status.ts` heartbeat and the WELCOME id:

- no fresh heartbeat for ~3 s → notify "Bridge is NOT running — launch the
  «Supraland Online (мост)» shortcut" (the bridge reads the persistent
  `control.json` on startup, so launching it late still connects);
- bridge up but no WELCOME for ~12 s → notify "Can't reach the host — check host
  F7 / Radmin IP / firewall TCP 27015";
- a WELCOME id latches `_join_done` so the watchdog never nags again.

The installer also adds a Windows Firewall allow rule for TCP 27015 (elevated
`allow_firewall.bat`, kept as a manual fallback) — the most common silent cause
of a stuck join on the host's Radmin adapter. Covered by `test_join_watchdog.lua`.

**Startup robustness (v0.7.10).** The persisted `spawn_point.json` is read
inside a `pcall` with the `util.json` module properly required, and empty or
corrupt files are ignored — a bad spawn file can never abort `main.lua` at load
time (the 0.7.8–0.7.9 "index a nil value (global 'json')" bug). `so.setspawn`
encodes before opening the file, so a failed encode cannot leave an empty file
behind. Covered by `test_spawn_file.lua`.

The client's own save is irrelevant on this path: the host's snapshot brings
the world and pooled progression, and the spawn teleport places the player.
The startup `auto_join` config now also fires from the menu through the same
machine; `auto_host` still requires a loaded save (host world is authoritative).

## In-game interface (`ui/`)

The visible interface is split into a **pure view-model** and a **renderer**:

- `ui/hud_model.lua` — no UE4SS dependency. Formats the session status (role, id,
  world count, coins, ping, peer list) and the controls reference into plain
  strings. Unit-tested headless.
- `ui/overlay.lua` — builds a UMG panel from engine classes via
  `StaticConstructObject` (`UserWidget → WidgetTree → CanvasPanel → Border →
  VerticalBox → TextBlocks`). This is the verified UE4SS pattern: constructing the
  widget directly (rather than `WidgetBlueprintLibrary:Create`, which runs
  `Initialize`/`PreConstruct` and can crash on some games) and supplying the
  `WidgetTree` ourselves. Created UObjects are rooted in a keep-alive table and the
  widget is added to the viewport so UE's GC cannot sweep Lua-only references.
  Every game touch is `pcall` + `IsValid` guarded and marshaled onto the game
  thread. If UMG construction fails on a given build, it **falls back to on-screen
  text** (`KismetSystemLibrary:PrintString`) so status + controls stay visible.
- `ui/menu.lua` — wires the console (`so.menu`, `so.host`, …) and keybinds
  (**F6** toggle, F7–F10) to the controller.

`main.lua` owns one `Overlay` instance, exposes `controller.get_session()` for the
view-model, refreshes the visible panel from the pump loop (`config.ui.refresh_interval`),
and destroys it on hot-reload. The panel is **read-only status + a controls
reference**: actions are driven by the existing keybinds/console rather than
per-widget click delegates (UE4SS Lua has no reliable per-widget `OnClicked`
binding), which keeps the interface robust across game builds.

## Testing

See [TESTING.md](TESTING.md). The engine is verified with unit tests, a real-TCP
host + 3 clients + late joiner + conflicting edits, a 2000-entity snapshot, and a
full bridge test (real files + real TCP between two bridges, both directions).