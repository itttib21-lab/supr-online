-- Remote player avatar smoothing.
--
-- Each remote peer sends transform samples {pos, rot, vel, t}. We keep a small
-- time-ordered buffer and render at (now - interp_delay), interpolating between
-- the two surrounding samples. This hides jitter and packet spacing. If we run
-- out of future samples we extrapolate briefly from velocity, then hold.
local Avatar = {}
Avatar.__index = Avatar

local function lerp(a, b, t) return a + (b - a) * t end

local function lerp_vec(a, b, t)
  return { x = lerp(a.x, b.x, t), y = lerp(a.y, b.y, t), z = lerp(a.z, b.z, t) }
end

-- Shortest-path angular interpolation for yaw/pitch/roll (degrees).
local function lerp_angle(a, b, t)
  local d = (b - a) % 360
  if d > 180 then d = d - 360 end
  return a + d * t
end

local function lerp_rot(a, b, t)
  return {
    pitch = lerp_angle(a.pitch or 0, b.pitch or 0, t),
    yaw   = lerp_angle(a.yaw or 0,   b.yaw or 0,   t),
    roll  = lerp_angle(a.roll or 0,  b.roll or 0,  t),
  }
end

function Avatar.new(opts)
  opts = opts or {}
  return setmetatable({
    interp_delay = opts.interp_delay or 0.10, -- render 100ms in the past
    max_extrap = opts.max_extrap or 0.20,     -- extrapolate at most 200ms
    buffer = {},                              -- list of samples, ascending t
    max_buffer = opts.max_buffer or 32,
    last_render = nil,
  }, Avatar)
end

-- Push a received sample. Samples older than the newest are dropped (TCP is
-- ordered, but relays/reconnects can still reorder).
function Avatar:push(sample)
  local b = self.buffer
  local n = #b
  if n > 0 and sample.t <= b[n].t then
    -- allow identical-timestamp replacement, drop strictly older
    if sample.t < b[n].t then return end
    b[n] = sample
    return
  end
  b[#b + 1] = sample
  if #b > self.max_buffer then table.remove(b, 1) end
end

-- Compute the transform to render at wall-clock time `now`.
function Avatar:sample(now)
  local b = self.buffer
  if #b == 0 then return self.last_render end
  local rt = now - self.interp_delay

  -- Before the first sample: clamp to first.
  if rt <= b[1].t then
    self.last_render = { pos = b[1].pos, rot = b[1].rot }
    return self.last_render
  end

  -- Find bracketing pair.
  for i = 1, #b - 1 do
    local a, c = b[i], b[i + 1]
    if rt >= a.t and rt <= c.t then
      local span = c.t - a.t
      local alpha = span > 0 and (rt - a.t) / span or 0
      self.last_render = { pos = lerp_vec(a.pos, c.pos, alpha), rot = lerp_rot(a.rot or {}, c.rot or {}, alpha) }
      return self.last_render
    end
  end

  -- Past the newest sample: extrapolate from velocity for a bounded time.
  local newest = b[#b]
  local dt = rt - newest.t
  if dt <= self.max_extrap and newest.vel then
    self.last_render = {
      pos = {
        x = newest.pos.x + newest.vel.x * dt,
        y = newest.pos.y + newest.vel.y * dt,
        z = newest.pos.z + newest.vel.z * dt,
      },
      rot = newest.rot,
    }
  else
    self.last_render = { pos = newest.pos, rot = newest.rot }
  end
  return self.last_render
end

function Avatar:latest()
  local b = self.buffer
  if #b == 0 then return nil end
  return b[#b]
end

Avatar.lerp_vec = lerp_vec
Avatar.lerp_rot = lerp_rot
Avatar.lerp_angle = lerp_angle

return Avatar