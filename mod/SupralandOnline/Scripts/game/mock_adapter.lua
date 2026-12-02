-- Mock GameAdapter for headless tests / simulator.
--
-- Simulates a tiny game: a movable local player, a set of world entities, a
-- progression store, and remote avatar proxies. Time is a controllable clock so
-- tests are deterministic (no wall-clock sleeps for logic).
local Class = require("util.class")
local GameAdapter = require("game.adapter")
local MockAdapter = Class.extend(GameAdapter)

function MockAdapter:ctor(opts)
  opts = opts or {}
  self.pid = opts.id or "player"
  self.pname = opts.name or self.pid
  self.clock = opts.clock or 0
  self.transform = { pos = { x = 0, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } }
  self.world_seed = opts.world or {}      -- id -> {type, props}
  self.applied = {}                       -- id -> entity (what the game now shows)
  self.removed = {}                       -- id -> true
  self.avatars = {}                       -- id -> {name, xform}
  self.progression_applied = nil
  self.events = {}                        -- list of {name, data}
  self.notifications = {}
  self.intent_queue = {}
  -- Dynamic entities (host simulates) + vitals.
  self.dynamics_seed = opts.dynamics or {}   -- id -> { type, pos, rot, vel }
  self.dynamics_applied = {}                 -- id -> last puppet transform
  self.dynamics_removed = {}                 -- id -> true
  self.vitals = opts.vitals or nil           -- { hp, maxhp }
  -- Initialize applied world from seed so client mirrors start consistent.
  for id, e in pairs(self.world_seed) do
    self.applied[id] = { type = e.type, props = e.props }
  end
end

function MockAdapter:local_player_id() return self.pid end
function MockAdapter:local_player_name() return self.pname end
function MockAdapter:now() return self.clock end
function MockAdapter:advance(dt) self.clock = self.clock + dt end

function MockAdapter:sample_local_transform() return self.transform end
function MockAdapter:set_transform(xf) self.transform = xf end

function MockAdapter:spawn_avatar(id, name) self.avatars[id] = { name = name, xform = nil } end
function MockAdapter:update_avatar(id, xf)
  if not self.avatars[id] then self.avatars[id] = { name = id } end
  self.avatars[id].xform = xf
end
function MockAdapter:despawn_avatar(id) self.avatars[id] = nil end

function MockAdapter:enumerate_world()
  local out = {}
  for id, e in pairs(self.world_seed) do out[#out + 1] = { id = id, type = e.type, props = e.props } end
  return out
end
function MockAdapter:read_entity(id)
  local e = self.world_seed[id]
  if e then return { type = e.type, props = e.props } end
  return nil
end
function MockAdapter:apply_entity(id, entity)
  self.applied[id] = { type = entity.type, props = entity.props }
  self.removed[id] = nil
end
function MockAdapter:remove_entity(id)
  self.applied[id] = nil
  self.removed[id] = true
end

-- Dynamic entities: host samples from dynamics_seed; client records puppets.
function MockAdapter:enumerate_dynamics()
  local out = {}
  for id, d in pairs(self.dynamics_seed) do out[#out + 1] = { id = id, type = d.type } end
  return out
end
function MockAdapter:sample_dynamic(id)
  local d = self.dynamics_seed[id]
  if not d then return nil end
  return { pos = d.pos, rot = d.rot, vel = d.vel }
end
function MockAdapter:set_dynamic(id, d) self.dynamics_seed[id] = d end
function MockAdapter:apply_dynamic(id, xf, etype)
  self.dynamics_applied[id] = { pos = xf.pos, rot = xf.rot, type = etype }
  self.dynamics_removed[id] = nil
end
function MockAdapter:remove_dynamic(id)
  self.dynamics_applied[id] = nil
  self.dynamics_removed[id] = true
end

-- Join-at-start spawn.
function MockAdapter:get_spawn_point() return self._spawn_point end
function MockAdapter:set_spawn_point(p) self._spawn_point = p end
function MockAdapter:teleport_local(pos)
  if not pos then return false end
  self.teleported = pos
  self.transform = { pos = pos, rot = self.transform.rot, vel = { x = 0, y = 0, z = 0 } }
  return true
end

-- Vitals.
function MockAdapter:sample_local_vitals() return self.vitals end
function MockAdapter:set_vitals(v) self.vitals = v end
function MockAdapter:set_avatar_vitals(id, hp, maxhp)
  if not self.avatars[id] then self.avatars[id] = { name = id } end
  self.avatars[id].vitals = { hp = hp, maxhp = maxhp }
end

function MockAdapter:read_progression() return self._progression_seed or {} end
function MockAdapter:set_progression_seed(s) self._progression_seed = s end
function MockAdapter:apply_progression(state) self.progression_applied = state end

function MockAdapter:poll_intents()
  local q = self.intent_queue
  self.intent_queue = {}
  return q
end
function MockAdapter:queue_intent(intent) self.intent_queue[#self.intent_queue + 1] = intent end

function MockAdapter:apply_event(name, data) self.events[#self.events + 1] = { name = name, data = data } end
function MockAdapter:notify(text) self.notifications[#self.notifications + 1] = text end

return MockAdapter