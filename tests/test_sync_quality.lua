-- Sync-quality upgrades (v0.4.0): host-reference clock sync, adaptive
-- interpolation buffer, transform send suppression, and host intent hardening
-- (structural validation + per-peer rate limiting). Deterministic over loopback.
local H = require("harness")
local Loopback = require("net.loopback")
local Replication = require("sync.replication")
local MockAdapter = require("game.mock_adapter")
local Clock = require("sync.clock")

-- ---- pure clock module ----
H.test("clock: first pong snaps offset to the host skew", function()
  local c = Clock.new({ base_delay = 0.1 })
  -- Client clock 0-based, host clock 1000-based. Symmetric 20ms path.
  -- t0=10.0 (send), host receives at 1010.01, client receives pong at 10.02.
  c:on_pong(10.0, 1010.01, 10.02)
  H.near(c.offset, 1000.0, 1e-6, "offset == host skew")
  H.near(c:rtt_ms(), 20.0, 1e-6, "RTT 20ms")
  H.near(c:host_time(10.0), 1010.0, 1e-6, "host_time translates local->host")
end)

H.test("clock: adaptive interpolation delay grows with jitter", function()
  local c = Clock.new({ base_delay = 0.10, max_extra_delay = 0.15, jitter_gain = 2.0 })
  H.near(c:interp_delay(), 0.10, 1e-9, "no jitter -> base delay")
  -- Feed pongs with varying RTT to build jitter.
  local t = 0
  for _, rtt in ipairs({ 0.02, 0.08, 0.02, 0.09, 0.03, 0.10 }) do
    local t0 = t
    local t3 = t + rtt
    c:on_pong(t0, 1000 + t0 + rtt / 2, t3)
    t = t3 + 0.05
  end
  H.ok(c.jitter > 0, "jitter measured")
  H.ok(c:interp_delay() > 0.10, "delay increased above base under jitter")
  H.ok(c:interp_delay() <= 0.25 + 1e-9, "delay capped at base + max_extra")
end)

-- ---- helpers ----
local function make_peer(bus, role, id, name, seed, extra, clockbase)
  local t = role == "host" and bus:make_host() or bus:make_client()
  local ad = MockAdapter.new({ id = id, name = name, world = seed, clock = clockbase or 0 })
  local opts = { tick_hz = 20, avatar_hz = 30, dyn_hz = 20, resync_interval = 0 }
  for k, v in pairs(extra or {}) do opts[k] = v end
  local r = Replication.new(t, ad, opts)
  return { t = t, ad = ad, r = r, id = id }
end
local function frame(peers, dt, rounds)
  rounds = rounds or 3
  for _, p in ipairs(peers) do p.ad:advance(dt) end
  for _ = 1, rounds do for _, p in ipairs(peers) do p.r:update() end end
end
local function pump(peers, frames, dt) for _ = 1, frames do frame(peers, dt or 0.05) end end
local function xf(x) return { pos = { x = x, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } } end

H.test("clock sync: client converges to host clock despite a large skew", function()
  local bus = Loopback.net()
  -- Host wall clock is 1000s ahead of the client's. Without clock sync the
  -- client would mis-interpolate the host avatar (freeze at spawn).
  local host = make_peer(bus, "host", "host", "Host", {}, { ping_interval = 0.2 }, 1000)
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice", {}, { ping_interval = 0.2 }, 0)
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 30)
  H.ok(c1.r.clock.samples > 0, "client received pong fixes")
  H.near(c1.r.clock.offset, 1000.0, 0.5, "client offset converged to host skew")
  H.ok(c1.r.stats.rtt ~= nil, "RTT measured automatically")

  -- Host moves; the client must render the host avatar moving (not frozen),
  -- which only works if both interpolate on the same host timeline.
  for i = 1, 40 do
    host.ad:set_transform(xf(i * 10))
    frame(peers, 0.05)
  end
  pump(peers, 10)
  local host_view = c1.ad.avatars["host"]
  H.ok(host_view and host_view.xform, "client renders host avatar")
  H.ok(host_view.xform.pos.x > 200, "host avatar moves on client despite clock skew (x=" ..
    tostring(host_view.xform.pos.x) .. ")")
end)

H.test("suppression: stationary avatar sends keyframes only, moving sends more", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {}, { xf_keyframe = 1.0 })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice", {}, { xf_keyframe = 1.0 })
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20) -- settle handshake
  local base = c1.r.stats.avatars_sent
  pump(peers, 60) -- 3s stationary
  local idle = c1.r.stats.avatars_sent - base
  H.ok(idle <= 8, "stationary client sent only keyframe heartbeats (got " .. idle .. ")")
  -- Now move every frame: should send far more than the idle heartbeat rate.
  local base2 = c1.r.stats.avatars_sent
  for i = 1, 40 do
    c1.ad:set_transform(xf(i * 5))
    frame(peers, 0.05)
  end
  local moving = c1.r.stats.avatars_sent - base2
  H.ok(moving > idle, "moving client sends more samples than idle (" .. moving .. " > " .. idle .. ")")
end)

H.test("suppression: idle dynamics are skipped but still converge via keyframe", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {}, { xf_keyframe = 0.5 })
  host.ad:set_dynamic("mover", { type = "enemy", pos = xf(0).pos, rot = xf(0).rot, vel = xf(0).vel })
  host.ad:set_dynamic("idler", { type = "movable", pos = xf(500).pos, rot = xf(0).rot, vel = xf(0).vel })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice", {}, { xf_keyframe = 0.5 })
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)
  H.ok(c1.ad.dynamics_applied["idler"], "idle dynamic seeded on client")
  local skipped_seen = false
  for i = 1, 40 do
    host.ad:set_dynamic("mover", { type = "enemy", pos = xf(i * 10).pos, rot = xf(0).rot, vel = { x = 100, y = 0, z = 0 } })
    frame(peers, 0.05)
    if host.r.stats.dyn_skipped > 0 then skipped_seen = true end
  end
  H.ok(skipped_seen, "idle dynamic pose was skipped on some ticks")
  H.ok(c1.ad.dynamics_applied["mover"].pos.x > 250, "moving dynamic still tracks")
  H.ok(c1.ad.dynamics_applied["idler"], "idle dynamic still present (keyframe heartbeat)")
end)

H.test("hardening: malformed intents are rejected, valid ones apply", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {})
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice", {})
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)
  -- Bad: numeric id, unknown kind, non-table props.
  c1.ad:queue_intent({ kind = "set_entity", id = 123, props = {} })
  c1.ad:queue_intent({ kind = "totally_bogus" })
  c1.ad:queue_intent({ kind = "patch_entity", id = "door_x", props = "not a table" })
  pump(peers, 10)
  H.ok(host.r.stats.rejected >= 3, "malformed intents rejected (got " .. host.r.stats.rejected .. ")")
  H.eq(host.r.world:get("door_x"), nil, "bad intent did not touch world")
  -- Good: a valid intent still applies.
  c1.ad:queue_intent({ kind = "set_entity", id = "door_ok", type = "door", props = { open = true } })
  pump(peers, 10)
  H.ok(host.r.world:get("door_ok"), "valid intent applied")
  H.eq(host.r.world:get("door_ok").props.open, true, "valid intent props correct")
end)

H.test("hardening: per-peer rate limit throttles a flood", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {}, { intent_rate = 10, intent_burst = 5 })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice", {})
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)
  local before = host.r.world:count()
  -- Flood 100 valid intents in a single frame; only the burst should pass.
  for i = 1, 100 do
    c1.ad:queue_intent({ kind = "set_entity", id = "flood_" .. i, type = "door", props = { open = true } })
  end
  frame(peers, 0.05)
  H.ok(host.r.stats.throttled > 0, "flood throttled (got " .. host.r.stats.throttled .. ")")
  local added = host.r.world:count() - before
  H.ok(added <= 6, "only the burst capacity applied (added " .. added .. ")")
  H.eq(host.r.stats.rejected, 0, "flooded intents were valid (throttled, not rejected)")
end)

return H