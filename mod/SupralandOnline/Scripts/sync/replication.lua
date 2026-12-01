-- Replication engine: the host-authoritative co-op session.
--
-- Roles:
--   HOST   owns world + progression truth. Accepts clients, handshakes, sends a
--          full snapshot on join, validates client intents, applies them, and
--          broadcasts world deltas + merged progression every tick. Relays
--          avatars and one-shot events between peers.
--   CLIENT connects, handshakes, receives snapshot + deltas and pushes them into
--          the game via the adapter. Samples its own transform and local intents
--          and sends them to the host. Renders remote avatars with interpolation.
--
-- The engine is transport-agnostic (Tcp or Loopback) and game-agnostic (any
-- GameAdapter), so it is fully unit/integration testable headless.
local Protocol = require("net.protocol")
local World = require("sync.world")
local Progression = require("sync.progression")
local Avatar = require("sync.avatar")
local Log = require("util.log")

local MSG = Protocol.MSG

local Replication = {}
Replication.__index = Replication

function Replication.new(transport, adapter, opts)
  opts = opts or {}
  local self = setmetatable({}, Replication)
  self.transport = transport
  self.adapter = adapter
  self.role = nil                 -- "host" | "client"
  self.running = false
  self.tick_hz = opts.tick_hz or 15
  self.avatar_hz = opts.avatar_hz or 30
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
  self.last_prog_version = -1
  self.stats = { intents = 0, deltas = 0, snapshots = 0, rtt = nil }
  self._pending_ping = nil
  return self
end

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------

function Replication:host()
  self.role = "host"
  self.id = "host"
  self.names[self.id] = self.name
  self.progression.node = self.id
  -- Seed authoritative world + progression from the live game.
  for _, e in ipairs(self.adapter:enumerate_world()) do
    self.world:set(e.id, e.type, e.props)
  end
  self.world:take_delta() -- consume initial dirty marks; snapshot carries state
  self.progression:merge(self.adapter:read_progression())
  self.running = true
  Log.info("hosting as", self.id, "with", self.world:count(), "world entities")
  return true
end

function Replication:join(addr, port)
  self.role = "client"
  local ok, err = self.transport:connect(addr, port)
  if not ok then return nil, err end
  self.running = true
  Log.info("connecting to", addr, port)
  return true
end

function Replication:stop()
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
  if not self.running then return end
  local now = self.adapter:now()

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

  -- 3) Periodic avatar sampling.
  if now - self.last_avatar >= 1 / self.avatar_hz then
    self.last_avatar = now
    self:_send_avatar(now)
  end

  -- 4) Host: periodic world/progression delta broadcast.
  if self.role == "host" and now - self.last_tick >= 1 / self.tick_hz then
    self.last_tick = now
    self:_broadcast_delta()
  end

  -- 5) Render remote avatars.
  self:_render_avatars(now)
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
    self.adapter:notify("Disconnected from host: " .. tostring(reason))
    Log.warn("disconnected from host:", reason)
    self.running = false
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
    self.transport:send(conn, {
      t = MSG.SNAPSHOT,
      world = self.world:snapshot(),
      progression = self.progression:state(),
      names = self.names,
    })
    self.stats.snapshots = self.stats.snapshots + 1
    -- Tell everyone (including the newcomer) about the new peer.
    self.transport:broadcast({ t = MSG.EVENT, name = "peer_join", data = { id = id, name = name } })
    self.adapter:spawn_avatar(id, name)
    self.adapter:notify(name .. " joined")
    Log.info("peer joined:", id, name)

  elseif t == MSG.INTENT then
    local peer = self.peers[conn]
    if not peer then return end
    self:_apply_intent(msg.intent, peer.id, conn)

  elseif t == MSG.AVATAR then
    local peer = self.peers[conn]
    if not peer then return end
    msg.id = peer.id -- authoritative: never trust client-claimed identity
    self:_ingest_avatar(msg)
    self.transport:broadcast(msg, conn) -- relay to the other clients

  elseif t == MSG.CHAT then
    local peer = self.peers[conn]
    if not peer then return end
    local out = { t = MSG.CHAT, id = peer.id, name = peer.name, text = tostring(msg.text):sub(1, 500) }
    self.transport:broadcast(out) -- relay to all (incl. sender for echo)
    self.adapter:notify("[" .. peer.name .. "] " .. out.text)

  elseif t == MSG.PING then
    self.transport:send(conn, { t = MSG.PONG, ts = msg.ts })

  elseif t == MSG.BYE then
    self.transport:close_conn(conn, "client bye")
  end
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

-- ---- CLIENT ----

function Replication:_client_message(conn, msg)
  local t = msg.t
  if t == MSG.WELCOME then
    self.id = msg.id
    self.progression.node = msg.id
    self.names[msg.id] = self.name
    self.adapter:notify("Joined host " .. tostring(msg.host) .. " as " .. msg.id)
    Log.info("welcomed as", msg.id)

  elseif t == MSG.REJECT then
    self.adapter:notify("Join rejected: " .. tostring(msg.reason))
    Log.error("join rejected:", msg.reason)
    self.running = false
    self.transport:close_conn(conn, "rejected")

  elseif t == MSG.SNAPSHOT then
    if msg.names then for id, n in pairs(msg.names) do self.names[id] = n end end
    local changes = self.world:apply_snapshot(msg.world)
    self:_apply_world_changes(changes)
    if self.progression:merge(msg.progression) then
      self.adapter:apply_progression(self.progression:state())
    end
    -- Spawn avatars for everyone already present.
    for id, n in pairs(self.names) do
      if id ~= self.id then self:_ensure_avatar(id, n) end
    end
    self.adapter:notify("World synced (" .. self.world:count() .. " entities)")
    Log.info("snapshot applied:", self.world:count(), "entities")

  elseif t == MSG.DELTA then
    local changes = self.world:apply_delta(msg)
    self:_apply_world_changes(changes)
    if msg.progression and self.progression:merge(msg.progression) then
      self.adapter:apply_progression(self.progression:state())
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
    if self._pending_ping then
      self.stats.rtt = (self.adapter:now() - self._pending_ping) * 1000
      self._pending_ping = nil
    end

  elseif t == MSG.BYE then
    self.adapter:notify("Host closed the session")
    self.running = false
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
end

function Replication:_send_avatar(now)
  local xf = self.adapter:sample_local_transform()
  local msg = { t = MSG.AVATAR, id = self.id, pos = xf.pos, rot = xf.rot, vel = xf.vel, ts = now }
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
    if self.role == "host" then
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
    self._pending_ping = self.adapter:now()
    self.transport:send(self.host_conn, { t = MSG.PING, ts = self._pending_ping })
  end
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