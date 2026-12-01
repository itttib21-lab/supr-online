-- Host-reference clock synchronization (NTP-like) + link quality estimation.
--
-- The HOST is the time authority (offset = 0). Every transform sample on the
-- wire is stamped in HOST time. A CLIENT estimates the offset between its local
-- clock and the host clock from periodic ping/pong round trips, so it can:
--   * stamp its OWN avatar samples in host time (ts = local_now + offset), and
--   * render remote avatars / dynamics at (local_now + offset - interp_delay).
-- Without this, two machines whose wall clocks differ would mis-interpolate
-- (remote players freeze at spawn or jitter). RTT + jitter are measured from the
-- same round trips and drive an adaptive interpolation buffer.
--
-- Pure Lua, deterministic, no sockets — unit-testable with a fake clock.
local Clock = {}
Clock.__index = Clock

local function clamp(v, lo, hi)
  if v < lo then return lo elseif v > hi then return hi end
  return v
end

function Clock.new(opts)
  opts = opts or {}
  return setmetatable({
    is_host = opts.is_host or false,
    offset = 0,                 -- host_time = local_time + offset
    rtt = nil,                  -- smoothed round-trip time (seconds)
    jitter = 0,                 -- smoothed RTT variation (seconds, RFC3550-style)
    samples = 0,                -- number of pong samples ingested
    interval = opts.interval or 1.0,        -- seconds between pings
    alpha = opts.alpha or 0.25,             -- EWMA smoothing factor
    max_step = opts.max_step or 0.05,       -- max offset slew per sample (s)
    base_delay = opts.base_delay or 0.10,   -- base interpolation delay (s)
    max_extra_delay = opts.max_extra_delay or 0.15, -- adaptive headroom (s)
    jitter_gain = opts.jitter_gain or 2.0,  -- delay added per second of jitter
    last_ping = -1e9,
    pending = nil,              -- local send time of the in-flight ping
  }, Clock)
end

-- Client: build a ping carrying the local send timestamp.
function Clock:make_ping(now)
  self.last_ping = now
  self.pending = now
  return { t0 = now }
end

-- Client: ingest a pong. t0 = our echoed send time, t1 = host timestamp,
-- t3 = our local receive time. NTP offset = t1 - (t0 + t3)/2 (symmetric path).
function Clock:on_pong(t0, t1, t3)
  if type(t0) ~= "number" or type(t1) ~= "number" or type(t3) ~= "number" then return end
  local rtt_sample = t3 - t0
  if rtt_sample < 0 then rtt_sample = 0 end
  local candidate = t1 - (t0 + t3) / 2

  if self.samples == 0 then
    -- First fix: snap directly so we converge fast on join.
    self.offset = candidate
    self.rtt = rtt_sample
  else
    -- RFC3550 jitter: smooth the deviation of successive RTT samples.
    local dev = math.abs(rtt_sample - (self.rtt or rtt_sample))
    self.jitter = self.jitter + self.alpha * (dev - self.jitter)
    self.rtt = self.rtt + self.alpha * (rtt_sample - self.rtt)
    -- Slew the offset toward the candidate (bounded step avoids time jumps).
    -- Low-RTT samples are more trustworthy: allow a bigger step when RTT is low.
    local step = self.max_step
    if self.rtt and self.rtt < 0.05 then step = self.max_step * 4 end
    self.offset = self.offset + clamp(candidate - self.offset, -step, step)
  end
  self.samples = self.samples + 1
  self.pending = nil
end

-- Translate a local clock reading into host time.
function Clock:host_time(local_now)
  return local_now + self.offset
end

-- Adaptive interpolation delay: base + headroom proportional to measured jitter.
function Clock:interp_delay()
  local extra = clamp(self.jitter * self.jitter_gain, 0, self.max_extra_delay)
  return self.base_delay + extra
end

-- Convenience: smoothed RTT in milliseconds (nil until first fix).
function Clock:rtt_ms()
  if not self.rtt then return nil end
  return self.rtt * 1000
end

Clock.clamp = clamp

return Clock