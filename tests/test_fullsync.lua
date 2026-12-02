-- Full-sync features: host-authoritative dynamic entities (enemies / physics),
-- player vitals, auto-reconnect, and on-demand + periodic resync. Deterministic
-- over the loopback bus.
local H = require("harness")
local Loopback = require("net.loopback")
local Replication = require("sync.replication")
local MockAdapter = require("game.mock_adapter")

local function world_view(entities)
  local v = {}
  for id, e in pairs(entities) do v[id] = { type = e.type, props = e.props } end
  return v
end

local function make_peer(bus, role, id, name, seed, extra)
  local t = role == "host" and bus:make_host() or bus:make_client()
  local ad = MockAdapter.new({ id = id, name = name, world = seed })
  local opts = { tick_hz = 20, avatar_hz = 30, dyn_hz = 20, reconnect_delay = 0.2, resync_interval = 0 }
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

H.test("fullsync: dynamic entities replicate host -> client puppets", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {})
  host.ad:set_dynamic("enemy_1", { type = "enemy", pos = xf(0).pos, rot = xf(0).rot, vel = xf(0).vel })
  host.ad:set_dynamic("block_1", { type = "movable", pos = xf(50).pos, rot = xf(0).rot, vel = xf(0).vel })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)

  -- Snapshot seeded the dynamic buffers.
  H.ok(c1.r.dynamics.buffers["enemy_1"], "client has enemy_1 buffer from snapshot")
  H.ok(c1.r.dynamics.buffers["block_1"], "client has block_1 buffer from snapshot")

  -- Host moves the enemy; client puppet must follow (interpolated).
  for i = 1, 40 do
    host.ad:set_dynamic("enemy_1", { type = "enemy", pos = xf(i * 10).pos, rot = xf(0).rot, vel = { x = 100, y = 0, z = 0 } })
    frame(peers, 0.05)
  end
  pump(peers, 12)
  local puppet = c1.ad.dynamics_applied["enemy_1"]
  H.ok(puppet, "client rendered enemy puppet")
  H.ok(puppet.pos.x > 300, "enemy puppet followed host (x=" .. tostring(puppet.pos.x) .. ")")
  H.eq(puppet.type, "enemy", "puppet carries type tag")
  -- The block stayed put.
  H.ok(c1.ad.dynamics_applied["block_1"], "block puppet present")
end)

H.test("fullsync: dynamic entity removal propagates", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {})
  host.ad:set_dynamic("enemy_2", { type = "enemy", pos = xf(0).pos, rot = xf(0).rot, vel = xf(0).vel })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)
  H.ok(c1.r.dynamics.buffers["enemy_2"], "enemy present before death")
  -- Enemy dies / is removed on the host.
  host.ad.dynamics_seed["enemy_2"] = nil
  pump(peers, 12)
  H.eq(c1.r.dynamics.buffers["enemy_2"], nil, "client dropped enemy buffer")
  H.ok(c1.ad.dynamics_removed["enemy_2"], "client notified of dynamic removal")
end)

H.test("fullsync: player vitals (health) replicate", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {})
  host.ad:set_vitals({ hp = 80, maxhp = 100 })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.ad:set_vitals({ hp = 50, maxhp = 100 })
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 25)
  H.ok(host.ad.avatars[c1.r.id] and host.ad.avatars[c1.r.id].vitals, "host has client vitals")
  H.eq(host.ad.avatars[c1.r.id].vitals.hp, 50, "host sees client hp=50")
  H.ok(c1.ad.avatars["host"] and c1.ad.avatars["host"].vitals, "client has host vitals")
  H.eq(c1.ad.avatars["host"].vitals.hp, 80, "client sees host hp=80")
end)

H.test("fullsync: client auto-reconnects and re-converges", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {
    door_red = { type = "door", props = { open = false } },
  })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)
  H.eq(world_view(c1.ad.applied), world_view(host.r.world.entities), "converged before drop")

  -- Host changes the door, then the link drops.
  host.ad:queue_intent({ kind = "patch_entity", id = "door_red", type = "door", props = { open = true } })
  pump(peers, 5)
  host.t:close_conn(1, "link drop")
  pump(peers, 3)
  H.eq(c1.r.running, false, "client offline after drop")

  -- Advance past the reconnect delay (0.2s backoff).
  pump(peers, 30)
  H.ok(c1.r.running, "client reconnected")
  H.ok(c1.r.id ~= nil, "client re-assigned id")
  pump(peers, 20)
  H.eq(world_view(c1.ad.applied), world_view(host.r.world.entities), "re-converged after reconnect")
  H.eq(c1.ad.applied.door_red.props.open, true, "client got the door change it missed")
end)

H.test("fullsync: on-demand resync heals client drift", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {
    door_red = { type = "door", props = { open = true } },
    chest_1 = { type = "chest", props = { looted = true } },
  })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)
  -- Simulate client-side drift (a missed / corrupted local apply).
  c1.ad.applied["door_red"] = { type = "door", props = { open = false } }
  c1.ad.applied["chest_1"] = nil
  H.ok(c1.r:request_resync(), "resync requested")
  pump(peers, 12)
  H.eq(world_view(c1.ad.applied), world_view(host.r.world.entities), "drift healed by keyframe")
end)

H.test("fullsync: host spawn point rides snapshots to clients", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {})
  host.ad:set_spawn_point({ x = 123, y = 456, z = 789 })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)
  H.eq(c1.ad:get_spawn_point(), { x = 123, y = 456, z = 789 }, "client received the host spawn point")
  -- Host moves the pinned point (so.setspawn); the next keyframe carries it.
  host.ad:set_spawn_point({ x = -50, y = 10, z = 900 })
  host.r:_send_keyframe_all(host.ad:now())
  pump(peers, 6)
  H.eq(c1.ad:get_spawn_point(), { x = -50, y = 10, z = 900 }, "updated spawn point propagated")
end)

H.test("fullsync: no spawn point -> client keeps nil (no teleport source)", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {})
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.r:join("host", 7777)
  pump({ host, c1 }, 20)
  H.eq(c1.ad:get_spawn_point(), nil, "no spawn point invented when the host has none")
end)

H.test("fullsync: periodic keyframe snapshots are sent", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {
    door_red = { type = "door", props = { open = false } },
  }, { resync_interval = 1.0 })
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)
  local before = host.r.stats.snapshots
  pump(peers, 30) -- 1.5s > 1.0s interval
  H.ok(host.r.stats.snapshots > before, "periodic keyframe sent")
  H.eq(world_view(c1.ad.applied), world_view(host.r.world.entities), "still converged after keyframe")
end)

return H