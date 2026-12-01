-- End-to-end convergence over the in-memory loopback bus (deterministic).
-- Host + 3 clients, concurrent + conflicting edits, a late joiner, pooled
-- progression, and avatar replication. Asserts every peer converges.
local H = require("harness")
local Loopback = require("net.loopback")
local Replication = require("sync.replication")
local MockAdapter = require("game.mock_adapter")

local function seed_world()
  return {
    door_red = { type = "door", props = { open = false } },
    door_blue = { type = "door", props = { open = false } },
    chest_1 = { type = "chest", props = { looted = false } },
    coin_a = { type = "coin", props = { collected = false } },
    coin_b = { type = "coin", props = { collected = false } },
    switch_1 = { type = "switch", props = { on = false } },
  }
end

local function world_view(entities)
  local v = {}
  for id, e in pairs(entities) do v[id] = { type = e.type, props = e.props } end
  return v
end

local function make_peer(bus, role, id, name, seed)
  local t = role == "host" and bus:make_host() or bus:make_client()
  local ad = MockAdapter.new({ id = id, name = name, world = seed })
  local r = Replication.new(t, ad, { tick_hz = 20, avatar_hz = 30 })
  return { t = t, ad = ad, r = r, id = id }
end

-- Advance one simulated frame across all peers (host first, then clients).
local function frame(peers, dt, rounds)
  rounds = rounds or 3
  for _, p in ipairs(peers) do p.ad:advance(dt) end
  for _ = 1, rounds do
    for _, p in ipairs(peers) do p.r:update() end
  end
end

local function pump(peers, frames, dt)
  for _ = 1, frames do frame(peers, dt or 0.05) end
end

H.test("integration: host + 3 clients converge with late joiner + conflicts", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", seed_world())
  host.t:listen("*", 7777)
  host.r:host()

  local c1 = make_peer(bus, "client", "c1", "Alice")
  local c2 = make_peer(bus, "client", "c2", "Bob")
  local c3 = make_peer(bus, "client", "c3", "Cara")
  local peers = { host, c1, c2, c3 }
  for _, c in ipairs({ c1, c2, c3 }) do c.r:join("host", 7777) end

  -- Handshake + snapshot.
  pump(peers, 20)
  for _, c in ipairs({ c1, c2, c3 }) do
    H.eq(world_view(c.ad.applied), world_view(host.r.world.entities), c.id .. " snapshot matches host")
    H.ok(c.r.id ~= nil, c.id .. " got assigned id")
  end

  -- Concurrent edits from different clients.
  c1.ad:queue_intent({ kind = "patch_entity", id = "door_red", type = "door", props = { open = true } })
  c2.ad:queue_intent({ kind = "remove_entity", id = "coin_a" })
  c3.ad:queue_intent({ kind = "progress", op = "count", key = "coins", delta = 10 })
  c1.ad:queue_intent({ kind = "progress", op = "flag", key = "ability_doublejump" })
  pump(peers, 20)

  -- Conflicting edits to the SAME entity from two clients in the same window.
  c1.ad:queue_intent({ kind = "patch_entity", id = "switch_1", type = "switch", props = { on = true } })
  c2.ad:queue_intent({ kind = "patch_entity", id = "switch_1", type = "switch", props = { on = false } })
  pump(peers, 20)

  -- Late joiner arrives mid-session; must receive a full snapshot.
  local c4 = make_peer(bus, "client", "c4", "Dan")
  peers[#peers + 1] = c4
  c4.r:join("host", 7777)
  pump(peers, 25)

  -- More pooled progression from the late joiner.
  c4.ad:queue_intent({ kind = "progress", op = "count", key = "coins", delta = 5 })
  c4.ad:queue_intent({ kind = "progress", op = "member", key = "secrets", member = "secret_42" })
  pump(peers, 25)

  -- ASSERT: every client's rendered world == host authoritative world.
  local truth = world_view(host.r.world.entities)
  for _, c in ipairs({ c1, c2, c3, c4 }) do
    H.eq(world_view(c.ad.applied), truth, c.id .. " world converged to host")
  end
  H.eq(truth.door_red.props.open, true, "door_red opened")
  H.eq(truth.coin_a, nil, "coin_a collected/removed everywhere")

  -- ASSERT: progression pooled & identical across all peers.
  H.eq(host.r.progression:count("coins"), 15, "coins pooled 10+5")
  for _, c in ipairs({ c1, c2, c3, c4 }) do
    H.eq(c.r.progression:count("coins"), 15, c.id .. " coins pooled")
    H.ok(c.r.progression:flag("ability_doublejump"), c.id .. " shares double jump")
    H.ok(c.r.progression:has("secrets", "secret_42"), c.id .. " shares secret")
  end

  -- ASSERT: host sees 4 remote avatars; each client sees host + 3 others.
  local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end
  H.eq(count(host.ad.avatars), 4, "host renders 4 client avatars")
  H.eq(count(c4.ad.avatars), 4, "late joiner renders host + 3 peers")
end)

H.test("integration: avatar transforms replicate and interpolate", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {})
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  c1.r:join("host", 7777)
  local peers = { host, c1 }
  pump(peers, 20)

  -- Move the client along +x over several frames; host should see it move.
  for i = 1, 30 do
    c1.ad:set_transform({ pos = { x = i * 10, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 100, y = 0, z = 0 } })
    frame(peers, 0.05)
  end
  pump(peers, 5)
  local host_view_of_c1 = host.ad.avatars[c1.r.id]
  H.ok(host_view_of_c1 and host_view_of_c1.xform, "host has client avatar transform")
  H.ok(host_view_of_c1.xform.pos.x > 100, "host sees client moved along +x (got " .. tostring(host_view_of_c1.xform.pos.x) .. ")")
end)

H.test("integration: client disconnect despawns avatar on host + peers", function()
  local bus = Loopback.net()
  local host = make_peer(bus, "host", "host", "Host", {})
  host.t:listen("*", 7777); host.r:host()
  local c1 = make_peer(bus, "client", "c1", "Alice")
  local c2 = make_peer(bus, "client", "c2", "Bob")
  c1.r:join("host", 7777); c2.r:join("host", 7777)
  local peers = { host, c1, c2 }
  pump(peers, 20)
  H.ok(host.ad.avatars[c1.r.id], "host sees c1")
  c1.r:stop()
  pump(peers, 20)
  H.eq(host.ad.avatars[c1.r.id], nil, "c1 avatar gone from host")
  H.eq(c2.ad.avatars[c1.r.id], nil, "c1 avatar gone from c2")
end)

return H