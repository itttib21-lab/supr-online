-- Authoritative world state.
--
-- The world is a set of entities keyed by a stable string id (the adapter maps
-- these to UE4 objects, e.g. an actor's full path name). Each entity has:
--   { type=<string>, props=<table>, _rev=<int> }
--
-- Host model:
--   * Only the host mutates authoritative state (via :apply on validated
--     intents, or :set for host-local changes).
--   * Every mutation bumps a global monotonic `seq` and stamps the entity's
--     `_rev`, and marks it dirty.
--   * :take_delta() returns entities changed since the last call, tagged with
--     the new seq. :snapshot() returns the full state at the current seq.
--
-- Client model:
--   * :apply_snapshot() replaces local state.
--   * :apply_delta() merges a delta if its seq is newer (idempotent / in-order
--     over TCP). Returns the list of {id, entity, removed} changes so the
--     adapter can push them into the game.
--
-- Determinism: props are compared with a deep-equal so no-op writes don't
-- create traffic. Removed entities become tombstones for one delta so clients
-- that already have them can delete them.
local World = {}
World.__index = World

local function deep_equal(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not deep_equal(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end
World.deep_equal = deep_equal

local function shallow_copy(t)
  local r = {}
  for k, v in pairs(t) do r[k] = v end
  return r
end

function World.new()
  return setmetatable({
    seq = 0,
    entities = {},     -- id -> { type, props, _rev }
    dirty = {},        -- id -> true (changed since last take_delta)
    removed = {},      -- id -> true (tombstones pending one delta)
  }, World)
end

-- Host: create or replace an entity's props. Returns true if it changed.
function World:set(id, etype, props)
  local e = self.entities[id]
  if e and e.type == etype and deep_equal(e.props, props) then
    return false
  end
  self.seq = self.seq + 1
  if e then
    e.type = etype
    e.props = props
    e._rev = self.seq
  else
    self.entities[id] = { type = etype, props = props, _rev = self.seq }
  end
  self.dirty[id] = true
  self.removed[id] = nil
  return true
end

-- Host: merge individual props into an existing (or new) entity.
function World:patch(id, etype, partial)
  local e = self.entities[id]
  local props = e and shallow_copy(e.props) or {}
  for k, v in pairs(partial) do props[k] = v end
  return self:set(id, etype or (e and e.type) or "generic", props)
end

-- Host: remove an entity (e.g. a collected coin, a destroyed crate).
function World:remove(id)
  if not self.entities[id] then return false end
  self.seq = self.seq + 1
  self.entities[id] = nil
  self.dirty[id] = nil
  self.removed[id] = true
  return true
end

function World:get(id) return self.entities[id] end

-- Host: build a delta of everything changed since the previous take_delta.
-- Returns nil if nothing changed. Clears the dirty/removed marks.
function World:take_delta()
  if next(self.dirty) == nil and next(self.removed) == nil then return nil end
  local changed = {}
  for id in pairs(self.dirty) do
    local e = self.entities[id]
    if e then changed[id] = { type = e.type, props = e.props, _rev = e._rev } end
  end
  local removed = {}
  local has_removed = false
  for id in pairs(self.removed) do removed[#removed + 1] = id; has_removed = true end
  local delta = {
    seq = self.seq,
    entities = changed,
    removed = has_removed and removed or nil,
  }
  self.dirty = {}
  self.removed = {}
  return delta
end

-- Host: full snapshot at current seq.
function World:snapshot()
  local ents = {}
  for id, e in pairs(self.entities) do
    ents[id] = { type = e.type, props = e.props, _rev = e._rev }
  end
  return { seq = self.seq, entities = ents }
end

-- Client: replace local state from a snapshot. Returns change list for adapter.
function World:apply_snapshot(snap)
  local changes = {}
  local old = self.entities
  self.entities = {}
  self.seq = snap.seq
  for id, e in pairs(snap.entities) do
    self.entities[id] = { type = e.type, props = e.props, _rev = e._rev }
    changes[#changes + 1] = { id = id, entity = self.entities[id] }
  end
  for id in pairs(old) do
    if not self.entities[id] then changes[#changes + 1] = { id = id, removed = true } end
  end
  self.dirty = {}; self.removed = {}
  return changes
end

-- Client: apply a delta. Ignores stale/out-of-order seqs (idempotent). Returns
-- change list (possibly empty).
function World:apply_delta(delta)
  if delta.seq <= self.seq then return {} end
  local changes = {}
  self.seq = delta.seq
  if delta.entities then
    for id, e in pairs(delta.entities) do
      self.entities[id] = { type = e.type, props = e.props, _rev = e._rev }
      changes[#changes + 1] = { id = id, entity = self.entities[id] }
    end
  end
  if delta.removed then
    for _, id in ipairs(delta.removed) do
      if self.entities[id] then
        self.entities[id] = nil
        changes[#changes + 1] = { id = id, removed = true }
      end
    end
  end
  return changes
end

function World:count()
  local n = 0
  for _ in pairs(self.entities) do n = n + 1 end
  return n
end

return World