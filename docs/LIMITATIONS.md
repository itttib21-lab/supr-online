# Scope & limitations (read this)

This project is a **working co-op framework with a rigorously tested network
core**, plus real UE4SS bindings for Supraland. It is honest about the boundary
between what is verified and what depends on the live game.

## What is verified (automated tests, run here)

- **Protocol framing**: length-prefixed JSON, UTF-8, partial-chunk reassembly,
  oversize/bad-frame rejection.
- **World replication**: snapshot + delta, tombstones, idempotent/stale-delta
  handling, host↔client convergence.
- **Progression CRDT**: flags/gset/PN-counter/LWW merge correctness,
  commutativity, idempotence, per-node attribution.
- **Avatar interpolation**: bracketing lerp, shortest-path angles, bounded
  extrapolation, out-of-order rejection.
- **Real TCP**: host + 3 clients + late joiner + conflicting edits converge; a
  **2000-entity** snapshot reassembles across read boundaries and 500-entity
  deltas converge.
- **Companion bridge end-to-end**: mod↔bridge **real file IPC** + bridge↔bridge
  **real TCP**, convergence in both directions, late join, pooled progression,
  **dynamic entities + vitals** through the full chain.
- **Full-sync features**: host-authoritative **dynamic entities** (enemies /
  physics blocks) stream + interpolate to client puppets; dynamic removal;
  **player vitals** (health); **auto-reconnect** with re-convergence;
  **on-demand + periodic keyframe resync** healing drift.
- **Installer**: copies/enables the mod into a simulated UE4SS layout; deployed
  bridge resolves its paths and loads LuaSocket.
- **In-game interface**: the HUD view-model (offline/host/client status + controls)
  and the UMG overlay logic — construction, live refresh, show/hide toggle,
  destroy, and the on-screen-text fallback — driven through the real `game/ue.lua`
  wrappers with fake UE4SS globals.
- **Sync quality (v0.4.0)**: host-reference **clock sync** (a client 1000 s off the
  host clock still converges and renders the host avatar moving); **adaptive
  interpolation** delay grows with measured jitter and is capped; **transform
  suppression** (stationary avatars send keyframes only, idle dynamics skipped but
  still converge); **intent hardening** (malformed intents rejected, valid ones
  apply; per-peer token-bucket throttles a flood).

Run them: `make test-all` (115 tests). Demo: `make sim`.

## What requires the live game (cannot be tested in this repo)

These depend on Supraland's actual UE4 objects and UE4SS runtime behavior, which
are not present in a headless Linux environment:

1. **Exact class/property names.** Supraland's Blueprint class and property names
   vary by game version. `game/bindings.lua` ships with common-name defaults
   (door/chest/coin/switch/…; `Coins`, etc.). You must **calibrate once** with
   `so.dumpactors` / `so.inspect` / `so.dumpplayer` (see CALIBRATION.md). Until
   calibrated, some objects won't sync.
2. **Avatar proxies.** Remote players are spawned as clones of your character
   class with collision/input disabled. Some builds may run side effects on spawn
   or restrict spawning; if avatars misbehave, set `spawn_avatars=false` (you
   still get world + progression sync) or refine the proxy in
   `supraland_adapter.lua:spawn_avatar`. A floating nickname (`TextRenderActor`,
   stable per-player color) is drawn above each head; it is best-effort and
   billboarded toward you. Tune `nametag_height`/`nametag_size` or disable with
   `show_nametags=false` in `config.lua`.
3. **Property write semantics.** Setting a replicated property (e.g. `bOpen`)
   may not trigger the same visual/logic as the game's own interaction function.
   For stubborn actors, add a custom `apply(actor, props, UE)` in bindings that
   calls the right UFunction (discovered via UE4SS dumps).
4. **Windows bridge runtime.** Built by `tools/build_bridge_windows.ps1` (MSVC /
   MinGW) or downloaded from Releases. The Linux/dev runtime is built and tested
   here; the Windows build follows the standard Lua+LuaSocket recipe but is not
   compiled in this environment.
5. **UMG panel rendering.** The interface logic (construction, refresh, toggle,
   fallback) is unit-tested with fake UE4SS globals, but the actual on-screen
   widget depends on Supraland's UMG/Slate runtime. The panel is built from engine
   classes via `StaticConstructObject`; if a build rejects that, the overlay
   automatically falls back to on-screen text (`PrintString`), so status + controls
   remain visible. The panel is read-only status + a controls reference; actions
   use the F6–F10 keybinds / `so.*` console rather than clickable buttons (UE4SS Lua
   has no reliable per-widget click delegate).

## Design limitations (by choice, for a first working version)

- **Level-placed actors only.** World sync targets actors with stable object
  paths (doors, chests, coins, switches, breakables, enemies, movable blocks,
  elevators, keys, checkpoints, **secret passages / hidden walls**, and
  **cutscene / level-sequence actors**). Transient dynamically-spawned actors
  (projectiles, particles) are not synced.
- **Cutscenes / secrets are state + event sync, not guaranteed playback.** A
  secret's reveal/open state and a sequence's play state replicate, and the
  transition fires a one-shot event (`secret_revealed` / `cutscene`) that clients
  surface as a notification by default. Actually *playing* the same cutscene or
  reveal effect on clients requires a calibrated `Bindings.events.<name>` handler
  (call the game's Play/reveal UFunction), because Supraland's sequence/trigger
  names vary by version. Discovered secrets pool into shared progression
  (`secrets` grow-only set).
- **Enemies / physics are host-simulated.** The host runs their AI/physics and
  streams transforms; clients puppet them (local AI/physics disabled on first
  apply). This needs per-class calibration to neuter the right components —
  see `supraland_adapter.lua:apply_dynamic`. Discrete enemy health/death flows
  through the world channel.
- **Polling-based discrete change detection.** Robust and version-agnostic, but a
  discrete change is detected within one tick (~`1/tick_hz`). Continuous motion
  uses the faster dynamic channel (`dyn_hz`). Fast one-shot effects may need an
  explicit `event` hook for immediacy.
- **Host migration: none.** If the host leaves, the session ends. Friends can
  re-host and rejoin; world state is not transferred between hosts.
- **No save-file writing.** The mod never modifies saves. Shared-only progression
  (e.g. a pooled coin counter) is session-scoped. Back up saves regardless.
- **Player count.** Designed for 2–6 co-op players on a LAN/VPN, not large
  servers. Avatar traffic scales with players × `avatar_hz`.
- **Security.** Intents are validated for shape and identity, but this is a
  trusted-friends co-op mod on a private VPN, not a hardened public server. Play
  with people you trust.
- **IPC latency.** The file mailbox adds ~1 frame; with interpolation it is
  unnoticeable for co-op. The optional C++ transport (`cppmod/`) removes it.

## Roadmap ideas

- Per-actor `apply` hooks for puzzle-critical interactions.
- Host migration + session state transfer.
- Optional pooled-progression persistence keyed to the host save slot.
- Clickable buttons in the F6 panel (needs a verified UE4SS click delegate or a
  C++ UE4SS mod); today the panel is status + controls driven by keybinds/console.
- UDP transport for avatars to cut bandwidth at higher player counts.

## Safety

- No anti-cheat in Supraland, but **use at your own risk** and **back up saves**.
- The mod wraps all game access in `pcall` + `IsValid` and degrades gracefully;
  a missing binding skips that object rather than crashing.
- Not affiliated with or endorsed by Supra Games.