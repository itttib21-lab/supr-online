# Testing

The network/sync core is verified headless — no game required. A local Lua 5.4 +
LuaSocket toolchain is built into `.toolchain/` (git-ignored).

## Quick start

```bash
make toolchain     # build Lua 5.4 + LuaSocket (Linux/macOS; needs gcc, make, curl)
make test          # unit + loopback integration  (120 tests)
make test-tcp      # real TCP + companion bridge   (5 tests)
make test-all      # everything                    (125 tests)
make sim           # scripted 5-player co-op demo over real TCP
```

Or run directly:
```bash
.toolchain/lua-5.4.6/lua tests/run.lua            # unit + loopback
.toolchain/lua-5.4.6/lua tests/run_tcp.lua        # real TCP + bridge
.toolchain/lua-5.4.6/lua tests/run.lua world      # filter by name
```

## What each suite covers

### `tests/run.lua` (no sockets)
- `test_protocol.lua` — framing, UTF-8, partial chunks, multi-frame drain,
  oversize/bad-frame rejection.
- `test_world.lua` — set/patch/remove, seq bumps, no-op suppression, deltas,
  tombstones, snapshot→delta convergence, idempotent stale deltas.
- `test_progression.lua` — flag OR, gset union, PN-counter pooling + commutativity
  + idempotence, LWW tie-breaking, per-node op attribution.
- `test_avatar.lua` — interpolation, clamping, bounded extrapolation,
  shortest-path yaw, out-of-order rejection.
- `test_integration.lua` — host + 3 clients over the in-memory loopback bus:
  concurrent + conflicting edits, late joiner, pooled progression, avatar
  replication, disconnect despawn.
- `test_fullsync.lua` — host-authoritative dynamic entities (enemy/physics puppets
  follow + removal), player vitals (health), auto-reconnect re-convergence,
  on-demand resync drift healing, periodic keyframes.
- `test_interface.lua` — the in-game interface: the pure HUD view-model
  (`ui/hud_model.lua`) for offline/host/client status + controls reference, and the
  UMG overlay (`ui/overlay.lua`) driven through the real `game/ue.lua` wrappers with
  fake UE4SS globals — panel construction, live status refresh, show/hide toggle,
  destroy, and the on-screen-text fallback when UMG classes are unavailable. Also
  a console-dispatch regression: both `so <cmd>` and the documented `so.<cmd>`
  forms route to the right action with UE4SS's parameter layout (command name
  excluded), and all five keybinds register.
- `test_sync_quality.lua` — the v0.4.0 sync upgrades: the pure clock module
  (`sync/clock.lua`) offset snap + adaptive jitter buffer; a client converging to a
  host clock **1000 s ahead** and still rendering the host avatar moving (the
  cross-machine interpolation fix); stationary-avatar keyframe-only suppression vs
  moving sends more; idle-dynamic suppression with keyframe convergence; malformed
  intent rejection (valid ones still apply); per-peer token-bucket flood throttling.
- `test_nametag.lua` — per-player nickname colors (`util/nametag.lua`): normalized
  RGB, stable per id, distinct across players, bright/readable, and the 8-bit
  FColor conversion used by the UE4SS TextRenderActor setters.
- `test_name_entry.lua` — the in-interface nickname editor (`ui/name_entry.lua`):
  start/pre-fill, append/backspace, max length, confirm returns the typed name
  and closes, empty confirm rejected, cancel discards, keys ignored while
  inactive. `test_interface.lua` also checks the F11/`so.rename` help reference
  and that the overlay leaves the engine default font untouched.
- `test_story_secrets.lua` — cutscenes + secret passages (v0.7.0): `secret` and
  `sequence` category matching, the pure `Bindings.detect_event` transition
  detector (fires once on reveal/play, not while already true, alias props),
  pooled secret discoveries via the progression grow-only set (idempotent
  merge), and client-side `apply_event` dispatch to a calibrated handler plus a
  safe default notification path.
- `test_threading.lua` — game-thread marshaling (v0.7.2, the F7 "fatal error"
  fix): `UE.on_game_thread` / `UE.post` run **inline** inside one of our game
  actions (nested calls don't re-queue) and **defer without blocking** outside
  one (no busy-wait that would race the game thread); `UE.post` swallows errors;
  `UE.defer` posts entry-point work to the game thread (inline when headless);
  and `menu.lua` keybinds / console commands **defer** the work instead of
  touching UE on the caller's thread.
- `test_actor_enum.lua` — safe actor enumeration + JSON-safe progression
  (v0.7.3, the *second* F7 "fatal error" fix): `UE.all_actors` uses UE4SS-native
  `FindAllOf("Actor")` (a plain Lua table incl. subclasses) and filters invalid
  actors, returning `{}` when it finds nothing instead of falling through to the
  crash-prone `GetAllActorsOfClass` + `TArray` path; `read_progression` keeps only
  plain boolean/number/string values so UE4SS bitfield/struct userdata never
  reaches the JSON encoder.
- `test_perf.lua` — game-thread performance guards (v0.7.4–0.7.5, the "zero FPS
  while hosting" fixes): the broad false-positive patterns no longer match
  (`SpotLight`/`TriggerVolume`/static platform), `match_category` is memoized,
  `poll_intents` rate-limits + budgets the tracked-actor walk (round-robin), and
  host dynamics sampling is budgeted per pass with a persistent pose cache.
  v0.7.5 adds: incremental mailbox `read_new` (survives compaction + partial
  lines), skip-identical `Snapshot:write`, advance-only `ack`, `append_batch`,
  budgeted client dynamic apply, idle-pose write suppression for dynamics and
  avatars, the bridge's once-per-tick snapshot cache, and the integer JSON fast
  path. v0.7.6 adds: the incremental actor walk (budgeted per tick, classifies
  world + dynamics, `enumerate_dynamics` then needs no full walk) and the
  throttled client index rescan. v0.7.7 adds: cached actor classification across
  walks and the guarantee that client `_find_actor` never does a synchronous full
  walk (it kicks the incremental walk instead). v0.7.8 adds: the join-at-start
  spawn point rides snapshots host -> client (`test_fullsync`), and the
  end-to-end bridge test teleports a joining client exactly once, honours
  `join_teleport=false`, never moves the host, and relays a mid-session
  `so.setspawn` update without re-teleporting (`test_bridge`). v0.7.9 adds
  `test_auto_join.lua` (10 tests): the menu -> world state machine opens the
  right map, waits out the retry delay, joins exactly once when the pawn
  appears, never re-opens a loading game level, honours `game_map` /
  `auto_enter_world=false`, replaces/cancels pending requests, and times out
  with a manual-load hint.
- `test_auto_join.lua` — the v0.7.9 join-from-menu state machine (see above):
  menu detection, map candidates + retry pacing, exactly-once join, loading
  protection, opt-out, request replacement/cancel, and the give-up deadline.
- `test_spawn_file.lua` — v0.7.10 startup regression: `main.lua` must load with
  a missing / **empty** / corrupt `spawn_point.json` (the 0.7.8–0.7.9 "index a
  nil value (global 'json')" abort), and a valid file restores the spawn point
  into config.
- `test_join_watchdog.lua` — v0.7.11 connection watchdog: stays silent while the
  bridge is up and the join is fresh; warns "bridge not running" after 3 s (also
  on a stale heartbeat); warns "host unreachable" after 12 s of bridge-up without
  a WELCOME; latches on a successful join and never nags again; ignores the host
  role; switches from the bridge warning to the host warning when the bridge
  launches late.

### `tests/run_tcp.lua` (real sockets + files)
- `test_tcp.lua` — host + 3 clients + late joiner over **real TCP loopback**;
  a **2000-entity** snapshot reassembled across read boundaries + 500-entity
  delta convergence.
- `test_bridge.lua` — the **full companion-bridge chain**: mod-side
  `BridgeAdapter` (mock UE4) ↔ **real file mailbox** ↔ bridge engine ↔ **real TCP**
  ↔ peer bridge. Asserts convergence both directions (host→client and
  client→host), coin pooling, removals, and the **join-at-start teleport**
  (joiner lands on the host's spawn point exactly once; `join_teleport=false`
  opts out; a mid-session `so.setspawn` propagates without re-teleporting).

## Test architecture

The engine talks only to the `GameAdapter` interface, so tests inject
`game/mock_adapter.lua` (a simulated world + controllable clock). The loopback
transport (`net/loopback.lua`) delivers messages instantly for deterministic unit
tests; the TCP tests use the real `TcpTransport` with `socket.sleep` to let bytes
flow. The bridge test exercises the real `util/ipc.lua` files on disk.

## Simulator / demo

`tools/sim.lua` runs a real TCP host + Alice/Bob/Cara + late-joining Dan, drives a
scripted session (open doors, collect coins, pool progress, flip switches), and
prints PASS/FAIL convergence at each step. Great for a quick sanity check or a
live demo.

## CI

`.github/workflows/ci.yml` runs `make test-all` on Linux for every push/PR, and
builds the Windows bridge runtime as a release artifact.

## Adding tests

Use the tiny harness (`tests/harness.lua`):
```lua
local H = require("harness")
H.test("my case", function()
  H.eq(actual, expected)
  H.ok(cond, "message")
  H.near(a, b, 1e-6)
end)
return H
```
Register the file in `tests/run.lua` (or `run_tcp.lua` if it needs sockets/files).