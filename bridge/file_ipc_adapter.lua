-- Bridge-side GameAdapter. The replication engine runs in the bridge process;
-- this adapter feeds it game state received from the UE4SS mod over the file
-- mailbox, and sends back apply-commands + high-rate state for the mod to render.
--
--   up_state  (mod->bridge snapshot): transform, vitals, dynamics, prog seed
--   up_world  (mod->bridge snapshot): world_scan (written on scan, read once)
--   up_events (mod->bridge mailbox):  intents (world/progression changes)
--   down_cmds (bridge->mod mailbox):  apply_entity / remove_entity / event / notify
--   down_state(bridge->mod snapshot): avatars, progression, status (latest-wins)
local Class = require("util.class")
local GameAdapter = require("game.adapter")
local IPC = require("util.ipc")

local FileIpcAdapter = Class.extend(GameAdapter)

local function now_seconds()
  local ok, socket = pcall(require, "socket")
  if ok and socket.gettime then return socket.gettime() end
  return os.clock()
end

function FileIpcAdapter:ctor(dir)
  self.dir = dir
  self.up_state = IPC.snapshot(dir .. "/up_state.json")
  self.up_world = IPC.snapshot(dir .. "/up_world.json")
  self.up_dyn = IPC.snapshot(dir .. "/up_dyn.json")
  self.up_events = IPC.mailbox(dir .. "/up_events.jsonl")
  self.down_cmds = IPC.mailbox(dir .. "/down_cmds.jsonl")
  self.down_state = IPC.snapshot(dir .. "/down_state.json")
  self.control = IPC.snapshot(dir .. "/control.json")
  -- Per-tick snapshot cache: the engine reads up_state once per sample call
  -- (transform + vitals + every dynamic). Without this, one bridge tick re-read
  -- and re-parsed the same file N+3 times. Replication:update() calls begin_tick.
  self._tick_cache = {}
  self.avatar_names = {}
  self.avatar_xforms = {}
  self.avatar_vitals = {}
  self.dyn_xforms = {}       -- client puppets: id -> { pos, rot, type }
  self.progression_state = nil
  self.pid = "bridge"
  self.pname = "Player"
end

function FileIpcAdapter:local_player_id() return self.pid end
function FileIpcAdapter:local_player_name() return self.pname end
function FileIpcAdapter:now() return now_seconds() end

-- Called by Replication:update() once per bridge tick. Clears the per-tick
-- snapshot cache so each file is read + parsed at most once per tick.
function FileIpcAdapter:begin_tick()
  self._tick_cache = {}
end

-- Read a snapshot at most once per tick (memoized by path).
function FileIpcAdapter:_snap(snap)
  local c = self._tick_cache
  local hit = c[snap.path]
  if hit ~= nil then return hit or nil end
  local v = snap:read()
  c[snap.path] = v or false
  return v
end

function FileIpcAdapter:sample_local_transform()
  local s = self:_snap(self.up_state)
  if s and s.transform then return s.transform end
  return { pos = { x = 0, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } }
end

function FileIpcAdapter:enumerate_world()
  -- The world scan lives in its own snapshot (written on scan, not per tick).
  local s = self:_snap(self.up_world)
  if s and s.world_scan then return s.world_scan end
  return {}
end

function FileIpcAdapter:read_progression()
  local s = self:_snap(self.up_state)
  if s and s.progression_seed then return s.progression_seed end
  return {}
end

function FileIpcAdapter:poll_intents()
  local msgs = self.up_events:read_new()
  self.up_events:ack()
  local out = {}
  for _, m in ipairs(msgs) do
    if m.intent then out[#out + 1] = m.intent end
  end
  return out
end

function FileIpcAdapter:apply_entity(id, entity)
  self.down_cmds:append({ op = "apply_entity", id = id, entity = entity })
end
function FileIpcAdapter:remove_entity(id)
  self.down_cmds:append({ op = "remove_entity", id = id })
end
function FileIpcAdapter:spawn_avatar(id, name)
  self.avatar_names[id] = name or id
end
function FileIpcAdapter:update_avatar(id, xf)
  self.avatar_xforms[id] = xf
end
function FileIpcAdapter:despawn_avatar(id)
  self.avatar_names[id] = nil
  self.avatar_xforms[id] = nil
  self.avatar_vitals[id] = nil
end
function FileIpcAdapter:apply_progression(state)
  self.progression_state = state
end
function FileIpcAdapter:apply_event(name, data)
  self.down_cmds:append({ op = "event", name = name, data = data })
end
function FileIpcAdapter:notify(text)
  self.down_cmds:append({ op = "notify", text = text })
end

-- Dynamic entities: host reads poses the mod sampled; client puppets go back down.
-- The id list lives in up_world (rewritten on re-enumeration); the poses live in
-- up_dyn (rewritten only when a sample pass ran). Both are cached per tick.
function FileIpcAdapter:enumerate_dynamics()
  local s = self:_snap(self.up_world)
  if s and s.dyn_list then return s.dyn_list end
  return {}
end
function FileIpcAdapter:sample_dynamic(id)
  local s = self:_snap(self.up_dyn)
  if s and s[id] then return s[id] end
  return nil
end

-- Join-at-start spawn point. Host: read what the mod wrote to up_world. Client:
-- the replication engine stores the host's spawn point here, and flush relays it
-- to the mod via down_state (the mod teleports the local player once).
function FileIpcAdapter:get_spawn_point()
  local s = self:_snap(self.up_world)
  if s and s.spawn_point then return s.spawn_point end
  return nil
end
function FileIpcAdapter:set_spawn_point(p)
  self.spawn_point = p
end
function FileIpcAdapter:apply_dynamic(id, xf, etype)
  self.dyn_xforms[id] = { pos = xf.pos, rot = xf.rot, type = etype }
end
function FileIpcAdapter:remove_dynamic(id)
  self.dyn_xforms[id] = nil
  self.down_cmds:append({ op = "remove_dynamic", id = id })
end

-- Vitals: local player health up; remote avatar health down.
function FileIpcAdapter:sample_local_vitals()
  local s = self:_snap(self.up_state)
  if s and s.vitals then return s.vitals end
  return nil
end
function FileIpcAdapter:set_avatar_vitals(id, hp, maxhp)
  self.avatar_vitals[id] = { hp = hp, maxhp = maxhp }
end

-- Called once per bridge tick to publish latest-wins state to the mod.
function FileIpcAdapter:flush(session)
  local peers = session and session:peer_list() or {}
  self.down_state:write({
    running = session and session.running or false,
    role = session and session.role or nil,
    id = session and session.id or nil,
    peers = peers,
    world_count = session and session.world:count() or 0,
    coins = session and session.progression:count("coins") or 0,
    rtt = session and session.stats.rtt or nil,
    jitter = session and session.stats.jitter or nil,
    clock_offset = session and session.stats.clock_offset or nil,
    interp_delay = session and session.stats.interp_delay or nil,
    rejected = session and session.stats.rejected or nil,
    throttled = session and session.stats.throttled or nil,
    names = self.avatar_names,
    avatars = self.avatar_xforms,
    avatar_vitals = self.avatar_vitals,
    dynamics = self.dyn_xforms,
    progression = self.progression_state,
    spawn_point = self.spawn_point,
  })
  self.down_cmds:compact(512)
end

return FileIpcAdapter