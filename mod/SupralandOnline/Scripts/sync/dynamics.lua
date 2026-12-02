-- Dynamic entity smoothing (client side).
--
-- Host-authoritative "dynamic" entities (enemies, physics puzzle blocks) are
-- simulated only on the host. The host streams their transforms; each client
-- keeps a per-entity interpolation buffer (the same Avatar smoother used for
-- remote players) and renders them as puppets. This module manages those
-- buffers and the render pass; the replication engine drives it.
local Avatar = require("sync.avatar")

local Dynamics = {}
Dynamics.__index = Dynamics

function Dynamics.new(opts)
  opts = opts or {}
  return setmetatable({
    interp_delay = opts.interp_delay or 0.10,
    max_extrap = opts.max_extrap or 0.25,
    buffers = {},          -- id -> Avatar
    types = {},            -- id -> type tag (for the adapter)
    last_seen = {},        -- id -> timestamp of last sample (stale cleanup)
  }, Dynamics)
end

-- Client: ingest one transform sample for an entity.
function Dynamics:ingest(ts, id, sample, etype)
  local buf = self.buffers[id]
  if not buf then
    buf = Avatar.new({ interp_delay = self.interp_delay, max_extrap = self.max_extrap })
    self.buffers[id] = buf
  end
  if etype then self.types[id] = etype end
  buf:push({ pos = sample.pos, rot = sample.rot, vel = sample.vel, t = ts })
  self.last_seen[id] = ts
end

-- Client: seed from a snapshot (single sample, no interpolation history).
function Dynamics:seed(ts, id, sample, etype)
  self:ingest(ts, id, sample, etype)
end

-- Client: render all entities at (now - interp_delay), invoking apply_fn(id, xf, type).
function Dynamics:render(now, apply_fn)
  for id, buf in pairs(self.buffers) do
    local xf = buf:sample(now)
    if xf then apply_fn(id, xf, self.types[id]) end
  end
end

-- Client: drop an entity (host removed it / it died).
function Dynamics:remove(id)
  self.buffers[id] = nil
  self.types[id] = nil
  self.last_seen[id] = nil
end

function Dynamics:count()
  local n = 0
  for _ in pairs(self.buffers) do n = n + 1 end
  return n
end

function Dynamics:ids()
  local out = {}
  for id in pairs(self.buffers) do out[#out + 1] = id end
  return out
end

return Dynamics