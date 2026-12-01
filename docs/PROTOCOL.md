# Wire protocol

Version: **3** (`net/protocol.lua`). Transport: **TCP** (reliable, ordered).

> **v3 time base.** All transform timestamps (`avatar.ts`, `dyn.ts`, snapshot
> `dyn_ts`) are in **host clock time**. The host is the time authority; clients
> estimate their offset to it via `ping`/`pong` and stamp/render on that shared
> timeline (`sync/clock.lua`). This fixes cross-machine interpolation when the
> players' wall clocks differ. v2 clients are rejected at handshake.

## Framing

Each message is a **4-byte big-endian unsigned length** followed by that many
bytes of **UTF-8 JSON**. The receiver accumulates bytes per connection and decodes
complete frames (`Protocol.Decoder`). Max frame size: **8 MiB** (corruption/abuse
guard). Every message has a `t` (type) field.

```
[ len:u32be ][ JSON body ]
```

JSON keeps the protocol debuggable and version-tolerant; on a LAN with a few co-op
peers the overhead is negligible.

## Message types

| Type | Dir | Purpose | Key fields |
|------|-----|---------|-----------|
| `hello` | C→H | handshake | `v` (proto ver), `mv` (mod ver), `name`, `cid` |
| `welcome` | H→C | accept | `id` (assigned), `host` (name), `hz` |
| `reject` | H→C | refuse | `reason` |
| `snapshot` | H→C | full state on join | `world`, `progression`, `names` |
| `intent` | C→H | request a mutation | `intent` (see below) |
| `delta` | H→C | changes since a seq | `seq`, `entities`, `removed`, `progression?` |
| `avatar` | P→P | transform + vitals sample (relayed) | `id`, `pos`, `rot`, `vel`, `ts` (host time), `hp?`, `maxhp?` |
| `dyn` | H→C | host-simulated dynamic entity transforms | `ts` (host time), `ents` (id→{pos,rot,vel,type}), `removed?` |
| `resync` | C→H | request a fresh full snapshot | — |
| `event` | H→C | one-shot / presence | `name`, `data` |
| `chat` | P→P | text (relayed) | `id`, `name`, `text` |
| `ping` | C→H | clock-sync / RTT probe | `t0` (client send time) |
| `pong` | H→C | clock-sync reply | `t0` (echo), `t1` (host receive time) |
| `bye` | both | graceful disconnect | — |

### Handshake

1. Client connects, sends `hello {v, name, cid}`.
2. Host checks `v == VERSION`. On mismatch → `reject` + close.
3. Host assigns `id = "p"..conn`, sends `welcome {id}`, then `snapshot`.
4. Host broadcasts `event {name:"peer_join", data:{id,name}}` to everyone.

### World snapshot / delta

`world` is a map `id -> { type, props, _rev }`. `snapshot` carries the full map +
current `seq`. `delta` carries only changed entities + a `removed` list, tagged
with the new `seq`. Clients ignore a delta whose `seq <= local seq` (idempotent).

```json
{ "t":"delta", "seq":42,
  "entities": { "PersistentLevel.Door_7": { "type":"door", "props": {"open":true}, "_rev":42 } },
  "removed": ["PersistentLevel.Coin_3"],
  "progression": { "flags": {...}, "gset": {...}, "counters": {...}, "lww": {...} } }
```

### Intents (client → host)

```json
{ "t":"intent", "intent": { "kind":"patch_entity", "id":"...Door_7", "type":"door", "props": {"open":true} } }
{ "t":"intent", "intent": { "kind":"remove_entity", "id":"...Coin_3" } }
{ "t":"intent", "intent": { "kind":"progress", "op":"count", "key":"coins", "delta":10 } }
{ "t":"intent", "intent": { "kind":"progress", "op":"flag", "key":"ability_doublejump" } }
{ "t":"intent", "intent": { "kind":"event", "name":"cutscene", "data": {"id":"intro"} } }
```

The host applies validated intents, attributing progression counters/LWW to the
originating player's node id (so shared counters stay conflict-free).

**Intent hardening (v3).** Before an intent touches authoritative state the host:
1. **Rate-limits** it with a per-connection token bucket (`intent_rate`/sec
   sustained, `intent_burst` capacity). A flooding client is throttled, not able
   to starve the host or other peers.
2. **Structurally validates** it: known `kind`, a non-empty string `id` ≤ 512
   chars for entity intents, table `props`, a known progression `op` + string
   `key`, numeric `count.delta`, string `event.name`. Malformed intents are
   rejected (counted in `stats.rejected`) and never mutate the world.

Trusted-friends co-op on a private VPN, but a buggy or hostile client can no
longer corrupt state or crash the host.

### Avatars

`pos = {x,y,z}`, `rot = {pitch,yaw,roll}` (degrees), `vel = {x,y,z}`, `ts` = **host
clock seconds** (the sender translates its local clock via its estimated offset).
The host **overwrites `id`** with the authenticated peer id (never trusts
client-claimed identity) and relays to the other clients. Receivers buffer samples
and interpolate at `host_now - interp_delay`, where `interp_delay` adapts to the
measured network jitter. Near-identical poses are suppressed to cut idle traffic;
a keyframe heartbeat (`xf_keyframe`, default 1 s) guarantees convergence.

### Clock synchronization (`ping`/`pong`)

The host is the time authority. A client periodically sends `ping {t0}` (its local
send time); the host replies `pong {t0, t1}` (echo + host receive time). On receipt
at local `t3` the client computes:

```
rtt    = t3 - t0
offset = t1 - (t0 + t3) / 2      -- host_time = local_time + offset
```

The first fix snaps the offset; later fixes slew it (bounded step) and feed an
EWMA RTT + RFC3550-style jitter estimate. The jitter drives an adaptive
interpolation buffer (`base_delay + clamp(jitter * jitter_gain, 0, max_extra_delay)`).
All transform timestamps on the wire are expressed in this shared host timeline,
so players on machines with different wall clocks still interpolate smoothly.

### Dynamic entities (host-authoritative simulation)

Enemies and physics puzzle blocks are simulated **only on the host**. The host
streams their transforms in `dyn` batches at `dyn_hz`; clients render them as
interpolated puppets (same smoother as avatars). Discrete state (enemy health /
death) still flows through the world channel.

```json
{ "t":"dyn", "ts":123.45,
  "ents": { "PersistentLevel.Enemy_7": { "pos":{"x":1,"y":2,"z":3}, "rot":{"pitch":0,"yaw":90,"roll":0}, "vel":{"x":0,"y":0,"z":0}, "type":"enemy" } },
  "removed": ["PersistentLevel.Enemy_3"] }
```

The join `snapshot` also carries a `dynamics` map (+ `dyn_ts`) so late joiners see
current poses immediately. `removed` tells clients to drop a puppet (e.g. a
despawned enemy).

### Resync

A client sends `resync` to request a fresh full `snapshot` (tagged `keyframe:true`
so it is applied silently). The host also broadcasts a keyframe snapshot every
`resync_interval` seconds to heal any drift. Clients auto-reconnect with backoff
if the TCP link drops, then receive a fresh snapshot.

### Presence events

`event.name` ∈ `peer_join` (`data:{id,name}`), `peer_leave` (`data:{id}`), or a
game-specific one-shot relayed to clients.

## Bridge IPC

The mod↔bridge channel is **not** this wire protocol; it is a local file mailbox
(`util/ipc.lua`) carrying snapshots + JSONL command/event queues. See
[ARCHITECTURE.md](ARCHITECTURE.md#file-mailbox-protocol-utilipclua). The bridge
translates between the mailbox and this TCP protocol via the `GameAdapter`.

## Versioning

Bump `Protocol.VERSION` on breaking changes. The host rejects mismatched clients
with a clear reason. Additive fields are backward-compatible (JSON).