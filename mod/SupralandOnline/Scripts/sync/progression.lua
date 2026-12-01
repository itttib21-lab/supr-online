-- Shared campaign progression, modeled as a small state-based CRDT so that
-- concurrent edits from different players merge deterministically without a
-- global lock. This is what lets a co-op group *pool* progress: coins add up,
-- once-anyone-unlocks-an-ability everyone has it, discovered secrets union, etc.
--
-- Four registers, each with a conflict-free merge:
--   flags    : key -> bool                (OR-set; monotonic true)  e.g. quests, abilities
--   gset     : key -> { member=true }      (grow-only set union)     e.g. discovered secrets, unique pickups
--   counters : key -> { node -> {p,n} }    (PN-counter)              e.g. shared coin purse
--   lww      : key -> {v, ts, node }        (last-writer-wins)        e.g. current checkpoint / story stage
--
-- Every peer has a stable `node` id. Local mutations only touch that node's
-- slice, so merges are commutative, associative and idempotent.
local Progression = {}
Progression.__index = Progression

local function copy(t)
  local r = {}
  for k, v in pairs(t) do r[k] = v end
  return r
end

function Progression.new(node)
  return setmetatable({
    node = assert(node, "node id required"),
    flags = {},
    gset = {},
    counters = {},
    lww = {},
    version = 0,   -- bumped on any local/remote change (for cheap dirty checks)
  }, Progression)
end

-- ---- local mutations (only this node's slice) ----

function Progression:set_flag(key, value)
  value = value and true or false
  -- OR-set semantics: we only ever raise a flag to true in shared progression.
  if value and not self.flags[key] then
    self.flags[key] = true
    self.version = self.version + 1
    return true
  end
  return false
end

function Progression:add_member(key, member)
  local s = self.gset[key]
  if not s then s = {}; self.gset[key] = s end
  if not s[member] then
    s[member] = true
    self.version = self.version + 1
    return true
  end
  return false
end

-- Increment attributed to a specific node. Local callers use self.node; the
-- host uses the originating client's node so shared counters (e.g. coins) keep
-- per-player PN-counter slices and stay conflict-free.
function Progression:add_count_for(node, key, delta)
  delta = delta or 1
  local c = self.counters[key]
  if not c then c = {}; self.counters[key] = c end
  local slice = c[node]
  if not slice then slice = { p = 0, n = 0 }; c[node] = slice end
  if delta >= 0 then slice.p = slice.p + delta else slice.n = slice.n - delta end
  self.version = self.version + 1
  return true
end

function Progression:add_count(key, delta)
  return self:add_count_for(self.node, key, delta)
end

function Progression:set_lww_for(node, key, value, ts)
  ts = ts or os.time()
  local cur = self.lww[key]
  if not cur or ts > cur.ts or (ts == cur.ts and node >= cur.node) then
    self.lww[key] = { v = value, ts = ts, node = node }
    self.version = self.version + 1
    return true
  end
  return false
end

function Progression:set_lww(key, value, ts)
  return self:set_lww_for(self.node, key, value, ts)
end

-- Apply a single progression operation, attributed to `node`. Used by the host
-- to apply validated client intents, and by clients for optimistic local edits.
--   op = { op="flag",   key }
--        { op="member", key, member }
--        { op="count",  key, delta }
--        { op="lww",    key, value, ts }
function Progression:apply_op(op, node)
  node = node or self.node
  if op.op == "flag" then
    return self:set_flag(op.key, true)
  elseif op.op == "member" then
    return self:add_member(op.key, op.member)
  elseif op.op == "count" then
    return self:add_count_for(node, op.key, op.delta or 1)
  elseif op.op == "lww" then
    return self:set_lww_for(node, op.key, op.value, op.ts)
  end
  return false
end

-- ---- reads ----

function Progression:flag(key) return self.flags[key] == true end

function Progression:has(key, member)
  local s = self.gset[key]; return s ~= nil and s[member] == true
end

function Progression:members(key)
  local s = self.gset[key]; local out = {}
  if s then for m in pairs(s) do out[#out + 1] = m end end
  table.sort(out)
  return out
end

function Progression:count(key)
  local c = self.counters[key]; if not c then return 0 end
  local total = 0
  for _, pn in pairs(c) do total = total + (pn.p - pn.n) end
  return total
end

function Progression:value(key)
  local e = self.lww[key]; return e and e.v or nil
end

-- ---- serialization ----

function Progression:state()
  return {
    flags = self.flags,
    gset = self.gset,
    counters = self.counters,
    lww = self.lww,
  }
end

-- Merge a remote state into ours. Returns true if anything changed.
function Progression:merge(remote)
  if not remote then return false end
  local changed = false

  if remote.flags then
    for k, v in pairs(remote.flags) do
      if v and not self.flags[k] then self.flags[k] = true; changed = true end
    end
  end

  if remote.gset then
    for k, s in pairs(remote.gset) do
      local mine = self.gset[k]
      if not mine then mine = {}; self.gset[k] = mine end
      for m, present in pairs(s) do
        if present and not mine[m] then mine[m] = true; changed = true end
      end
    end
  end

  if remote.counters then
    for k, c in pairs(remote.counters) do
      local mine = self.counters[k]
      if not mine then mine = {}; self.counters[k] = mine end
      for node, pn in pairs(c) do
        local cur = mine[node]
        if not cur then
          mine[node] = { p = pn.p, n = pn.n }; changed = true
        else
          -- PN-counter merge: component-wise max is monotonic and idempotent.
          if pn.p > cur.p then cur.p = pn.p; changed = true end
          if pn.n > cur.n then cur.n = pn.n; changed = true end
        end
      end
    end
  end

  if remote.lww then
    for k, e in pairs(remote.lww) do
      local cur = self.lww[k]
      if not cur or e.ts > cur.ts or (e.ts == cur.ts and e.node > cur.node) then
        self.lww[k] = { v = e.v, ts = e.ts, node = e.node }; changed = true
      end
    end
  end

  if changed then self.version = self.version + 1 end
  return changed
end

return Progression