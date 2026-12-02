-- Replication engine: the host-authoritative co-op session.
--
-- Roles:
--   HOST   owns world + progression truth AND simulates dynamic entities
--          (enemies, physics blocks). Accepts clients, handshakes, sends a full
--          snapshot on join, validates client intents, applies them, and
--          broadcasts world deltas + merged progression every tick. Streams
--          dynamic-entity transforms and relays avatars / events between peers.
--   CLIENT connects, handshakes, receives snapshot + deltas and pushes them into
--          the game via the adapter. Samples its own transform + vitals and local
--          intents and sends them to the host. Renders remote avatars and dynamic
--          entities as interpolated puppets. Auto-reconnects if the link drops.
--
-- The engine is transport-agnostic (Tcp or Loopback) and game-agnostic (any
-- GameAdapter), so it is fully unit/integration testable headless.
local Protocol = require("net.protocol")
local World = require("sync.world")
local Progression = require("sync.progression")
local Avatar = require("sync.avatar")
local Dynamics = require("sync.dynamics")
local Clock = require("sync.clock")
local Log = require("util.log")

local MSG = Protocol.MSG

-- True if two transforms differ enough to be worth sending (position threshold
-- in cm, rotation threshold in degrees, shortest-path angle compare). Defined
-- before any function that uses it so the local upvalue resolves correctly.
local function xf_changed(a, b, pos_eps, rot_eps)
  if not a or not b then return true end
  local pa, pb = a.pos, b.pos
  if not pa or not pb then return true end
  if math.abs(pa.x - pb.x) > pos_eps or math.abs(pa.y - pb.y) > pos_eps
    or math.abs(pa.z - pb.z) > pos_eps then return true end
  local ra, rb = a.rot or {}, b.rot or {}
  local function angdiff(x, y)
    local d = math.abs((x or 0) - (y or 0)) % 360
    if d > 180 then d = 360 - d end
    return d
  end
  if angdiff(ra.pitch, rb.pitch) > rot_eps or angdiff(ra.yaw, rb.yaw) > rot_eps
    or angdiff(ra.roll, rb.roll) > rot_eps then return true end
  return false
end

local Replication = {}
Replication.__index = Replication
Replication._xf_changed = xf_changed

function Replication.new(transport, adapter, opts)
  opts = opts or {}
  local self = setmetatable({}, Replication)
  self.transport = transport
  self.adapter = adapter
  self.role = nil                 -- "host" | "client"
  self.running = false
  self.tick_hz = opts.tick_hz or 15
  self.avatar_hz = opts.avatar_hz or 30
  self.dyn_hz = opts.dyn_hz or 20
  self.id = nil                   -- local player id (assigned)
  self.name = adapter:local_player_name()
  self.world = World.new()
  self.progression = Progression.new(adapter:local_player_id())
  self.avatars = {}               -- player id -> Avatar
  self.names = {}                 -- player id -> display name
  self.peers = {}                 -- host: conn -> { id, name }
  self.host_conn = nil            -- client: conn id of host (1)
  self.last_tick = 0
  self.last_avatar = 0
  self.last_dyn = 0
  self.last_dyn_scan = 0
  self.last_prog_version = -1
  self.stats = { intents = 0, deltas = 0, snapshots = 0, rtt = nil,
    jitter = 0, clock_offset = 0, interp_delay = opts.interp_delay or 0.10,
    rejected = 0, throttled = 0, dyn_skipped = 0, avatars_sent = 0, dyn_sent = 0 }
  -- Host-reference clock sync + adaptive interpolation (see sync/clock.lua).
  self.clock = Clock.new({
    base_delay = opts.interp_delay or 0.10,
    interval = opts.ping_interval or 1.0,
    max_extra_delay = opts.max_extra_delay or 0.15,
    jitter_gain = opts.jitter_gain or 2.0,
  })
  self.ping_interval = opts.ping_interval or 1.0
  -- Transform send suppression: skip near-identical samples, keep a keyframe
  -- heartbeat so late joiners / drift still converge.
  self.xf_epsilon = opts.xf_epsilon or 0.05        -- cm position threshold
  self.rot_epsilon = opts.rot_epsilon or 0.1       -- degree rotation threshold
  self.xf_keyframe = opts.xf_keyframe or 1.0       -- force-send at least this often (s)
  self._last_sent_xf = nil
  self._last_sent_xf_t = -1e9
  self._last_dyn_sent = {}                         -- host: id -> { pos, rot, t }
  -- Host intent validation + per-peer rate limiting (trusted-friends co-op,
  -- but a buggy/malicious client must not corrupt state or flood the host).
  self.intent_rate = opts.intent_rate or 200       -- intents/sec sustained
  self.intent_burst = opts.intent_burst or 400     -- token bucket capacity
  self._buckets = {}                             -- host: conn -> { tokens, t }
  -- Dynamic entities (host-authoritative simulation).
  self.dyn_ids = {}               -- host: set of dynamic entity ids
  self.dyn_types = {}             -- host: id -> type tag
  self.dyn_removed_pending = {}   -- host: removals to broadcast
  self.dynamics = Dynamics.new(opts)   -- client: interpolation buffers
  self.dyn_scan_interval = opts.dyn_scan_interval or 3.0
  -- Periodic keyframe resync (host) to heal any drift.
  self.resync_interval = opts.resync_interval or 30
  self.last_resync = 0
  -- Auto-reconnect (client).
  self.reconnect = nil            -- { addr, port } when enabled
  self.reconnect_delay = opts.reconnect_delay or 2.0
  self.reconnect_max = opts.reconnect_max or 8   -- 0 = unlimited
  self._reconnect_at = nil
  self._reconnect_attempts = 0
  self._clean_stop = false
  return self
end

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------

function Replication:host()
  self.role = "host"
  self.id = "host"
  self.clock.is_host = true
  self.names[self.id] = self.name
  self.progression.node = self.id
  -- Seed authoritative world + progression from the live game.
  for _, e in ipairs(self.adapter:enumerate_world()) do
    self.world:set(e.id, e.type, e.props)
  end
  self.world:take_delta() -- consume initial dirty marks; snapshot carries state
  self.progression:merge(self.adapter:read_progression())
  self:_refresh_dynamics()
  self.running = true
  self.last_resync = self.adapter:now()
  Log.info("hosting as", self.id, "with", self.world:count(), "world entities")
  return true
end

function Replication:join(addr, port)
  self.role = "client"
  self.reconnect = { addr = addr, port = port }
  self._clean_stop = false
  local ok, err = self.transport:connect(addr, port)
  if not ok then return nil, err end
  self.running = true
  Log.info("connecting to", addr, port)
  return true
end

function Replication:stop()
  self._clean_stop = true
  if self.running and self.role == "client" and self.host_conn then
    pcall(function() self.transport:send(self.host_conn, { t = MSG.BYE }) end)
  end
  self.running = false
  self.transport:close()
end

-- ---------------------------------------------------------------------------
-- Main update (call once per game frame)
-- ---------------------------------------------------------------------------

function Replication:update()
  -- Let file-backed adapters reset their per-tick snapshot cache (no-op for
  -- adapters that read live state, e.g. the mock).
  if self.adapter.begin_tick then self.adapter:begin_tick() end
  local now = self.adapter:now()

  -- Offline client: try to reconnect on schedule.
  if not self.running then
    self:_maybe_reconnect(now)
    return
  end

  -- 1) Pump transport and handle events.
  local events = self.transport:poll()
  for _, ev in ipairs(events) do
    if ev.event == "connected" then
      self:_on_connected(ev.conn)
    elseif ev.event == "disconnected" then
      self:_on_disconnected(ev.conn, ev.reason)
    elseif ev.event == "message" then
      local ok, err = pcall(function() self:_on_message(ev.conn, ev.msg) end)
      if not ok then Log.error("message handler error:", err) end
    end
  end

  -- 2) Local intents (player actions / detected world changes).
  self:_pump_intents()

  -- 2b) Client: periodic clock-sync ping (measures RTT/jitter + host offset).
  if self.role == "client" and self.host_conn and now - self.clock.last_ping >= self.ping_interval then
    local p = self.clock:make_ping(now)
    self.transport:send(self.host_conn, { t = MSG.PING, t0 = p.t0 })
  end

  -- 2c) Keep the interpolation buffer adaptive to measured network jitter.
  self:_apply_interp_delay()

  -- 3) Periodic avatar sampling (movement + vitals).
  if now - self.last_avatar >= 1 / self.avatar_hz then
    self.last_avatar = now
    self:_send_avatar(now)
  end

  -- 4) Host: periodic world/progression delta broadcast.
  if self.role == "host" and now - self.last_tick >= 1 / self.tick_hz then
    self.last_tick = now
    self:_broadcast_delta()
  end

  -- 5) Host: stream dynamic entity transforms; client: render puppets.
  if self.role == "host" then
    if now - self.last_dyn_scan >= self.dyn_scan_interval then
      self.last_dyn_scan = now
      self:_refresh_dynamics()
    end
    if now - self.last_dyn >= 1 / self.dyn_hz then
      self.last_dyn = now
      self:_broadcast_dynamics(now)
    end
    -- Periodic keyframe snapshot to heal drift.
    if self.resync_interval > 0 and now - self.last_resync >= self.resync_interval then
      self.last_resync = now
      self:_send_keyframe_all(now)
    end
  else
    self.dynamics:render(self.clock:host_time(now), function(id, xf, etype)
      self.adapter:apply_dynamic(id, xf, etype)
    end)
  end

  -- 6) Render remote avatars (in host time, so clocks agree across machines).
  self:_render_avatars(self.clock:host_time(now))
end

-- Push the adaptive interpolation delay (base + jitter headroom) into every
-- smoother and refresh the link-quality stats surfaced to the UI.
function Replication:_apply_interp_delay()
  local delay = self.clock:interp_delay()
  self.stats.interp_delay = delay
  self.stats.jitter = self.clock.jitter
  self.stats.clock_offset = self.clock.offset
  self.stats.rtt = self.clock:rtt_ms()
  self.dynamics.interp_delay = delay
  for _, buf in pairs(self.dynamics.buffers) do buf.interp_delay = delay end
  for _, av in pairs(self.avatars) do av.interp_delay = delay end
end

-- ---------------------------------------------------------------------------
-- Connection events
-- ---------------------------------------------------------------------------

function Replication:_on_connected(conn)
  if self.role == "client" then
    self.host_conn = conn
    self.transport:send(conn, Protocol.hello(self.name, self.adapter:local_player_id()))
    Log.info("connected to host, sent hello")
  else
    Log.debug("host: client conn", conn, "awaiting hello")
  end
end

function Replication:_on_disconnected(conn, reason)
  if self.role == "host" then
    local peer = self.peers[conn]
    if peer then
      self.peers[conn] = nil
      self.avatars[peer.id] = nil
      self.adapter:despawn_avatar(peer.id)
      self.names[peer.id] = nil
      self.transport:broadcast({ t = MSG.EVENT, name = "peer_leave", data = { id = peer.id } })
      self.adapter:notify(peer.name .. " left (" .. tostring(reason) .. ")")
      Log.info("peer left:", peer.id, reason)
    end
  else
    self.host_conn = nil
    self.running = false
    -- Drop remote proxies; a fresh snapshot will rebuild them on reconnect.
    for id in pairs(self.avatars) do self.adapter:despawn_avatar(id) end
    self.avatars = {}
    self.names = {}
    self.dynamics = Dynamics.new({ interp_delay = self.dynamics.interp_delay })
    if self.reconnect and not self._clean_stop then
      if self.reconnect_max == 0 or self._reconnect_attempts < self.reconnect_max then
        local delay = self.reconnect_delay * math.min(2 ^ self._reconnect_attempts, 8)
        self._reconnect_at = self.adapter:now() + delay
        self.adapter:notify("Connection lost — reconnecting in " .. string.format("%.0f", delay) .. "s...")
        Log.warn("disconnected; reconnect scheduled:", reason)
      else
        self.adapter:notify("Disconnected from host (reconnect limit reached)")
      end
    else
      self.adapter:notify("Disconnected from host: " .. tostring(reason))
      Log.warn("disconnected from host:", reason)
    end
  end
end

function Replication:_maybe_reconnect(now)
  if self.role ~= "client" or not self.reconnect or self._clean_stop then return end
  if not self._reconnect_at or now < self._reconnect_at then return end
  self._reconnect_at = nil
  self._reconnect_attempts = self._reconnect_attempts + 1
  local ok = self.transport:connect(self.reconnect.addr, self.reconnect.port)
  if ok then
    self.running = true
    self.adapter:notify("Reconnecting to host (attempt " .. self._reconnect_attempts .. ")...")
    Log.info("reconnect attempt", self._reconnect_attempts)
  elseif self.reconnect_max == 0 or self._reconnect_attempts < self.reconnect_max then
    local delay = self.reconnect_delay * math.min(2 ^ self._reconnect_attempts, 8)
    self._reconnect_at = now + delay
  else
    self.adapter:notify("Could not reconnect to host")
  end
end

-- ---------------------------------------------------------------------------
-- Message dispatch
-- ---------------------------------------------------------------------------

function Replication:_on_message(conn, msg)
  if self.role == "host" then
    return self:_host_message(conn, msg)
  else
    return self:_client_message(conn, msg)
  end
end

-- ---- HOST ----

function Replication:_host_message(conn, msg)
  local t = msg.t
  if t == MSG.HELLO then
    if msg.v ~= Protocol.VERSION then
      self.transport:send(conn, Protocol.reject("protocol version mismatch (host v" ..
        Protocol.VERSION .. ", client v" .. tostring(msg.v) .. ")"))
      self.transport:close_conn(conn, "version mismatch")
      return
    end
    local id = "p" .. conn
    local name = msg.name or id
    self.peers[conn] = { id = id, name = name }
    self.names[id] = name
    -- Accept + full state.
    self.transport:send(conn, Protocol.welcome(id, self.name, self.tick_hz))
    self.transport:send(conn, self:_build_snapshot(self.adapter:now()))
    self.stats.snapshots = self.stats.snapshots + 1
    -- Tell everyone (including the newcomer) about the new peer.
    self.transport:broadcast({ t = MSG.EVENT, name = "peer_join", data = { id = id, name = name } })
    self.adapter:spawn_avatar(id, name)
    self.adapter:notify(name .. " joined")
    Log.info("peer joined:", id, name)

  elseif t == MSG.INTENT then
    local peer = self.peers[conn]
    if not peer then return end
    if not self:_allow_intent(conn) then
      self.stats.throttled = self.stats.throttled + 1
      return
    end
    if not self:_validate_intent(msg.intent) then
      self.stats.rejected = self.stats.rejected + 1
      Log.warn("rejected malformed intent from", peer.id)
      return
    end
    self:_apply_intent(msg.intent, peer.id, conn)

  elseif t == MSG.AVATAR then
    local peer = self.peers[conn]
    if not peer then return end
    msg.id = peer.id -- authoritative: never trust client-claimed identity
    self:_ingest_avatar(msg)
    self.transport:broadcast(msg, conn) -- relay to the other clients

  elseif t == MSG.RESYNC then
    local peer = self.peers[conn]
    if not peer then return end
    local snap = self:_build_snapshot(self.adapter:now())
    snap.keyframe = true
    self.transport:send(conn, snap)
    self.stats.snapshots = self.stats.snapshots + 1

  elseif t == MSG.CHAT then
    local peer = self.peers[conn]
    if not peer then return end
    local out = { t = MSG.CHAT, id = peer.id, name = peer.name, text = tostring(msg.text):sub(1, 500) }
    self.transport:broadcast(out) -- relay to all (incl. sender for echo)
    self.adapter:notify("[" .. peer.name .. "] " .. out.text)

  elseif t == MSG.PING then
    -- Clock sync: echo the client's send time and stamp host receive time.
    self.transport:send(conn, { t = MSG.PONG, t0 = msg.t0, t1 = self.adapter:now() })

  elseif t == MSG.BYE then
    self.transport:close_conn(conn, "client bye")
  end
end

-- Build a full snapshot (world + progression + names + current dynamic poses).
function Replication:_build_snapshot(now)
  local dynsnap = {}
  for id in pairs(self.dyn_ids) do
    local s = self.adapter:sample_dynamic(id)
    if s then dynsnap[id] = { pos = s.pos, rot = s.rot, vel = s.vel, type = self.dyn_types[id] } end
  end
  return {
    t = MSG.SNAPSHOT,
    world = self.world:snapshot(),
    progression = self.progression:state(),
    names = self.names,
    dynamics = dynsnap,
    dyn_ts = now,
    -- Join-at-start: where a joining client should appear (host's start point).
    spawn_point = self.adapter.get_spawn_point and self.adapter:get_spawn_point() or nil,
  }
end

function Replication:_send_keyframe_all(now)
  if next(self.peers) == nil then return end
  local snap = self:_build_snapshot(now)
  snap.keyframe = true
  self.transport:broadcast(snap)
  self.stats.snapshots = self.stats.snapshots + 1
end

-- Host: per-connection token-bucket rate limit. Sustained `intent_rate`/sec with
-- a `intent_burst` capacity absorbs normal play bursts but caps a flooding client.
function Replication:_allow_intent(conn)
  local now = self.adapter:now()
  local b = self._buckets[conn]
  if not b then
    b = { tokens = self.intent_burst, t = now }
    self._buckets[conn] = b
  end
  local dt = now - b.t
  if dt > 0 then
    b.tokens = math.min(self.intent_burst, b.tokens + dt * self.intent_rate)
    b.t = now
  end
  if b.tokens < 1 then return false end
  b.tokens = b.tokens - 1
  return true
end

-- Host: structural validation of a client intent before it touches authoritative
-- state. Rejects unknown kinds, missing/oversized ids, and non-table props so a
-- buggy or hostile client cannot corrupt the world or crash the host.
local INTENT_KINDS = {
  set_entity = true, patch_entity = true, remove_entity = true,
  progress = true, event = true,
}
local PROGRESS_OPS = { flag = true, member = true, count = true, lww = true }
function Replication:_validate_intent(intent)
  if type(intent) ~= "table" then return false end
  local k = intent.kind
  if type(k) ~= "string" or not INTENT_KINDS[k] then return false end
  if k == "set_entity" or k == "patch_entity" or k == "remove_entity" then
    if type(intent.id) ~= "string" or #intent.id == 0 or #intent.id > 512 then return false end
    if intent.props ~= nil and type(intent.props) ~= "table" then return false end
    if intent.type ~= nil and type(intent.type) ~= "string" then return false end
  elseif k == "progress" then
    if type(intent.op) ~= "string" or not PROGRESS_OPS[intent.op] then return false end
    if type(intent.key) ~= "string" or #intent.key == 0 or #intent.key > 256 then return false end
    if intent.op == "count" and intent.delta ~= nil and type(intent.delta) ~= "number" then return false end
  elseif k == "event" then
    if type(intent.name) ~= "string" or #intent.name == 0 or #intent.name > 256 then return false end
  end
  return true
end

-- Host applies a validated intent. `node` is the originating player id; `conn`
-- is the source connection (nil for host-local intents).
function Replication:_apply_intent(intent, node, conn)
  if not intent or not intent.kind then return end
  self.stats.intents = self.stats.intents + 1
  local k = intent.kind
  if k == "set_entity" then
    self.world:set(intent.id, intent.type or "generic", intent.props or {})
  elseif k == "patch_entity" then
    self.world:patch(intent.id, intent.type, intent.props or {})
  elseif k == "remove_entity" then
    self.world:remove(intent.id)
  elseif k == "progress" then
    if self.progression:apply_op(intent, node) then
      self.adapter:apply_progression(self.progression:state())
    end
  elseif k == "event" then
    -- Relay a one-shot event to all clients except the originator (who already
    -- played it locally), and play it on the host too.
    self.transport:broadcast({ t = MSG.EVENT, name = intent.name, data = intent.data }, conn)
    self.adapter:apply_event(intent.name, intent.data)
  else
    Log.warn("unknown intent kind:", tostring(k))
  end
end

function Replication:_broadcast_delta()
  local delta = self.world:take_delta()
  local prog_changed = self.progression.version ~= self.last_prog_version
  if not delta and not prog_changed then return end
  local msg = {
    t = MSG.DELTA,
    seq = self.world.seq,
    entities = delta and delta.entities or nil,
    removed = delta and delta.removed or nil,
    progression = prog_changed and self.progression:state() or nil,
  }
  self.transport:broadcast(msg)
  self.stats.deltas = self.stats.deltas + 1
  if prog_changed then
    self.last_prog_version = self.progression.version
    self.adapter:apply_progression(self.progression:state())
  end
end

-- ---- Dynamic entities (host) ----

function Replication:_refresh_dynamics()
  local list = self.adapter:enumerate_dynamics()
  local seen = {}
  for _, d in ipairs(list or {}) do
    seen[d.id] = true
    if not self.dyn_ids[d.id] then
      self.dyn_ids[d.id] = true
      self.dyn_types[d.id] = d.type
    end
  end
  for id in pairs(self.dyn_ids) do
    if not seen[id] then
      self.dyn_ids[id] = nil
      self.dyn_types[id] = nil
      self.dyn_removed_pending[#self.dyn_removed_pending + 1] = id
    end
  end
end

function Replication:_broadcast_dynamics(now)
  local ents = {}
  local any = false
  local skipped = 0
  for id in pairs(self.dyn_ids) do
    local s = self.adapter:sample_dynamic(id)
    if s then
      -- Per-entity suppression: only send poses that actually changed, with a
      -- periodic keyframe so late joiners / drift still converge. Idle enemies
      -- and resting physics blocks cost ~zero bandwidth between keyframes.
      local prev = self._last_dyn_sent[id]
      local moved = xf_changed(s, prev, self.xf_epsilon, self.rot_epsilon)
      local keyframe = not prev or (now - prev.t) >= self.xf_keyframe
      if moved or keyframe then
        ents[id] = { pos = s.pos, rot = s.rot, vel = s.vel, type = self.dyn_types[id] }
        self._last_dyn_sent[id] = { pos = s.pos, rot = s.rot, t = now }
        any = true
      else
        skipped = skipped + 1
      end
    else
      self.dyn_ids[id] = nil
      self.dyn_types[id] = nil
      self._last_dyn_sent[id] = nil
      self.dyn_removed_pending[#self.dyn_removed_pending + 1] = id
    end
  end
  self.stats.dyn_skipped = skipped
  local removed = self.dyn_removed_pending
  if not any and #removed == 0 then return end
  self.stats.dyn_sent = self.stats.dyn_sent + 1
  self.transport:broadcast({
    t = MSG.DYN, ts = self.clock:host_time(now), ents = ents,
    removed = (#removed > 0) and removed or nil,
  })
  self.dyn_removed_pending = {}
end

-- ---- CLIENT ----

function Replication:_client_message(conn, msg)
  local t = msg.t
  if t == MSG.WELCOME then
    self.id = msg.id
    self.progression.node = msg.id
    self.names[msg.id] = self.name
    self._reconnect_attempts = 0
    self.adapter:notify("Joined host " .. tostring(msg.host) .. " as " .. msg.id)
    Log.info("welcomed as", msg.id)

  elseif t == MSG.REJECT then
    self.adapter:notify("Join rejected: " .. tostring(msg.reason))
    Log.error("join rejected:", msg.reason)
    self.running = false
    self._clean_stop = true
    self.transport:close_conn(conn, "rejected")

  elseif t == MSG.SNAPSHOT then
    if msg.names then for id, n in pairs(msg.names) do self.names[id] = n end end
    -- Join-at-start: relay the host's spawn point to the mod (it teleports once).
    if msg.spawn_point and self.adapter.set_spawn_point then
      self.adapter:set_spawn_point(msg.spawn_point)
    end
    local changes = self.world:apply_snapshot(msg.world)
    self:_apply_world_changes(changes)
    if self.progression:merge(msg.progression) then
      self.adapter:apply_progression(self.progression:state())
    end
    -- Seed dynamic entity poses.
    if msg.dynamics then
      for id, s in pairs(msg.dynamics) do
        self.dynamics:seed(msg.dyn_ts or self.adapter:now(), id, s, s.type)
      end
    end
    -- Spawn avatars for everyone already present.
    for id, n in pairs(self.names) do
      if id ~= self.id then self:_ensure_avatar(id, n) end
    end
    if not msg.keyframe then
      self.adapter:notify("World synced (" .. self.world:count() .. " entities)")
    end
    Log.info("snapshot applied:", self.world:count(), "entities")

  elseif t == MSG.DELTA then
    local changes = self.world:apply_delta(msg)
    self:_apply_world_changes(changes)
    if msg.progression and self.progression:merge(msg.progression) then
      self.adapter:apply_progression(self.progression:state())
    end

  elseif t == MSG.DYN then
    if msg.ents then
      for id, s in pairs(msg.ents) do
        self.dynamics:ingest(msg.ts, id, s, s.type)
      end
    end
    if msg.removed then
      for _, id in ipairs(msg.removed) do
        self.dynamics:remove(id)
        self.adapter:remove_dynamic(id)
      end
    end

  elseif t == MSG.AVATAR then
    if msg.id ~= self.id then self:_ingest_avatar(msg) end

  elseif t == MSG.EVENT then
    if msg.name == "peer_join" then
      local d = msg.data or {}
      if d.id and d.id ~= self.id then
        self.names[d.id] = d.name or d.id
        self:_ensure_avatar(d.id, d.name)
        self.adapter:notify((d.name or d.id) .. " joined")
      end
    elseif msg.name == "peer_leave" then
      local d = msg.data or {}
      if d.id then
        self.avatars[d.id] = nil
        self.names[d.id] = nil
        self.adapter:despawn_avatar(d.id)
        self.adapter:notify((d.id) .. " left")
      end
    else
      self.adapter:apply_event(msg.name, msg.data)
    end

  elseif t == MSG.CHAT then
    self.adapter:notify("[" .. tostring(msg.name or msg.id) .. "] " .. tostring(msg.text))

  elseif t == MSG.PONG then
    -- Clock sync fix: estimate host offset + RTT/jitter from the round trip.
    self.clock:on_pong(msg.t0, msg.t1, self.adapter:now())
    self.stats.rtt = self.clock:rtt_ms()

  elseif t == MSG.BYE then
    self.adapter:notify("Host closed the session")
    self.running = false
    self._clean_stop = true
  end
end

function Replication:_apply_world_changes(changes)
  for _, ch in ipairs(changes) do
    if ch.removed then
      self.adapter:remove_entity(ch.id)
    else
      self.adapter:apply_entity(ch.id, ch.entity)
    end
  end
end

-- ---------------------------------------------------------------------------
-- Avatars
-- ---------------------------------------------------------------------------

function Replication:_ensure_avatar(id, name)
  if not self.avatars[id] then
    self.avatars[id] = Avatar.new()
    self.adapter:spawn_avatar(id, name or self.names[id] or id)
  end
  return self.avatars[id]
end

function Replication:_ingest_avatar(msg)
  if not msg.id or msg.id == self.id then return end
  local av = self:_ensure_avatar(msg.id, self.names[msg.id])
  av:push({ pos = msg.pos, rot = msg.rot, vel = msg.vel, t = msg.ts })
  if msg.hp ~= nil and self.adapter.set_avatar_vitals then
    self.adapter:set_avatar_vitals(msg.id, msg.hp, msg.maxhp)
  end
end

function Replication:_send_avatar(now)
  local xf = self.adapter:sample_local_transform()
  local v = nil
  if self.adapter.sample_local_vitals then v = self.adapter:sample_local_vitals() end

  -- Suppress near-identical samples to cut idle traffic, but force a keyframe
  -- heartbeat so late joiners and any drift still converge. Vitals changes
  -- (health) always go through immediately.
  local vitals_changed = false
  if v and self._last_vitals then
    vitals_changed = v.hp ~= self._last_vitals.hp or v.maxhp ~= self._last_vitals.maxhp
  elseif v ~= nil or self._last_vitals ~= nil then
    vitals_changed = true
  end
  local moved = xf_changed(xf, self._last_sent_xf, self.xf_epsilon, self.rot_epsilon)
  local keyframe = (now - self._last_sent_xf_t) >= self.xf_keyframe
  if not moved and not keyframe and not vitals_changed then return end

  self._last_sent_xf = xf
  self._last_sent_xf_t = now
  self._last_vitals = v
  -- Stamp in HOST time so every machine interpolates on the same timeline.
  local msg = { t = MSG.AVATAR, id = self.id, pos = xf.pos, rot = xf.rot, vel = xf.vel,
    ts = self.clock:host_time(now) }
  if v then msg.hp = v.hp; msg.maxhp = v.maxhp end
  self.stats.avatars_sent = self.stats.avatars_sent + 1
  if self.role == "host" then
    self.transport:broadcast(msg)
  elseif self.host_conn then
    self.transport:send(self.host_conn, msg)
  end
end

function Replication:_render_avatars(now)
  for id, av in pairs(self.avatars) do
    local xf = av:sample(now)
    if xf then self.adapter:update_avatar(id, xf) end
  end
end

-- ---------------------------------------------------------------------------
-- Intents
-- ---------------------------------------------------------------------------

function Replication:_pump_intents()
  local intents = self.adapter:poll_intents()
  if not intents or #intents == 0 then return end
  for _, intent in ipairs(intents) do
    if intent.kind == "resync" then
      -- Client asks the host for a fresh keyframe snapshot.
      if self.role == "client" then self:request_resync() end
    elseif self.role == "host" then
      -- Host applies its own actions directly to authoritative state.
      self:_apply_intent(intent, self.id, nil)
    elseif self.host_conn then
      -- Client: optimistic local progression, then request host authority.
      if intent.kind == "progress" then
        if self.progression:apply_op(intent, self.id) then
          self.adapter:apply_progression(self.progression:state())
        end
      end
      self.transport:send(self.host_conn, { t = MSG.INTENT, intent = intent })
    end
  end
end

-- ---------------------------------------------------------------------------
-- Public helpers (UI / chat / diagnostics)
-- ---------------------------------------------------------------------------

function Replication:send_chat(text)
  if self.role == "host" then
    local out = { t = MSG.CHAT, id = self.id, name = self.name, text = tostring(text):sub(1, 500) }
    self.transport:broadcast(out)
    self.adapter:notify("[" .. self.name .. "] " .. out.text)
  elseif self.host_conn then
    self.transport:send(self.host_conn, { t = MSG.CHAT, text = text })
  end
end

function Replication:ping()
  if self.role == "client" and self.host_conn then
    local p = self.clock:make_ping(self.adapter:now())
    self.transport:send(self.host_conn, { t = MSG.PING, t0 = p.t0 })
  end
end

-- Client: ask the host for a fresh full snapshot (heal drift on demand).
function Replication:request_resync()
  if self.role == "client" and self.host_conn then
    self.transport:send(self.host_conn, { t = MSG.RESYNC })
    return true
  end
  return false
end

function Replication:peer_list()
  local out = { { id = self.id, name = self.name, you = true } }
  if self.role == "host" then
    for _, p in pairs(self.peers) do out[#out + 1] = { id = p.id, name = p.name } end
  else
    for id, n in pairs(self.names) do
      if id ~= self.id then out[#out + 1] = { id = id, name = n } end
    end
  end
  return out
end

return Replication