# Wire protocol

Version: **2** (`net/protocol.lua`). Transport: **TCP** (reliable, ordered).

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
| `avatar` | P→P | transform + vitals sample (relayed) | `id`, `pos`, `rot`, `vel`, `ts`, `hp?`, `maxhp?` |
| `dyn` | H→C | host-simulated dynamic entity transforms | `ts`, `ents` (id→{pos,rot,vel,type}), `removed?` |
| `resync` | C→H | request a fresh full snapshot | — |
| `event` | H→C | one-shot / presence | `name`, `data` |
| `chat` | P→P | text (relayed) | `id`, `name`, `text` |
| `ping`/`pong` | both | keepalive / RTT | `ts` |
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

### Avatars

`pos = {x,y,z}`, `rot = {pitch,yaw,roll}` (degrees), `vel = {x,y,z}`, `ts` = sender
clock seconds. The host **overwrites `id`** with the authenticated peer id (never
trusts client-claimed identity) and relays to the other clients. Receivers buffer
samples and interpolate at `now - interp_delay`.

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