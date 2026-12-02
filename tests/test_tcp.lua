-- End-to-end convergence over REAL TCP sockets (loopback NIC). This exercises
-- the exact transport used in-game over Radmin VPN: non-blocking connect,
-- length-prefixed framing across read boundaries, snapshot + delta flow.
local H = require("harness")
local socket = require("socket")
local TcpTransport = require("net.transport").TcpTransport
local Replication = require("sync.replication")
local MockAdapter = require("game.mock_adapter")

local function seed_world()
  return {
    door_red = { type = "door", props = { open = false } },
    chest_1 = { type = "chest", props = { looted = false } },
    coin_a = { type = "coin", props = { collected = false } },
    coin_b = { type = "coin", props = { collected = false } },
    switch_1 = { type = "switch", props = { on = false } },
    big_platform = { type = "platform", props = { pos = { x = 0, y = 0, z = 0 }, active = false } },
  }
end

local function world_view(entities)
  local v = {}
  for id, e in pairs(entities) do v[id] = { type = e.type, props = e.props } end
  return v
end

local function make_peer(role, id, name, seed)
  local t = TcpTransport.new()
  local ad = MockAdapter.new({ id = id, name = name, world = seed })
  local r = Replication.new(t, ad, { tick_hz = 25, avatar_hz = 30 })
  return { t = t, ad = ad, r = r, id = id }
end

-- One real-time frame: advance mock clocks, pump every peer, let bytes flow.
local function frame(peers, dt)
  for _, p in ipairs(peers) do p.ad:advance(dt) end
  for _, p in ipairs(peers) do p.r:update() end
  socket.sleep(0.003)
end
local function pump(peers, n, dt) for _ = 1, n do frame(peers, dt or 0.03) end end

H.test("tcp: host + 3 clients + late joiner converge over real sockets", function()
  local host = make_peer("host", "host", "Host", seed_world())
  H.ok(host.t:listen("127.0.0.1", 0))
  local ip, port = host.t.bind_host, host.t.bind_port
  host.r:host()

  local c1 = make_peer("client", "c1", "Alice")
  local c2 = make_peer("client", "c2", "Bob")
  local c3 = make_peer("client", "c3", "Cara")
  local peers = { host, c1, c2, c3 }
  for _, c in ipairs({ c1, c2, c3 }) do H.ok(c.r:join(ip, port)) end

  pump(peers, 80)
  for _, c in ipairs({ c1, c2, c3 }) do
    H.ok(c.r.id, c.id .. " welcomed")
    H.eq(world_view(c.ad.applied), world_view(host.r.world.entities), c.id .. " snapshot over TCP")
  end

  -- Concurrent + conflicting edits.
  c1.ad:queue_intent({ kind = "patch_entity", id = "door_red", type = "door", props = { open = true } })
  c2.ad:queue_intent({ kind = "remove_entity", id = "coin_a" })
  c3.ad:queue_intent({ kind = "progress", op = "count", key = "coins", delta = 10 })
  c1.ad:queue_intent({ kind = "progress", op = "flag", key = "ability_doublejump" })
  pump(peers, 60)
  c1.ad:queue_intent({ kind = "patch_entity", id = "switch_1", type = "switch", props = { on = true } })
  c2.ad:queue_intent({ kind = "patch_entity", id = "switch_1", type = "switch", props = { on = false } })
  pump(peers, 60)

  -- Late joiner over TCP.
  local c4 = make_peer("client", "c4", "Dan")
  peers[#peers + 1] = c4
  H.ok(c4.r:join(ip, port))
  pump(peers, 90)
  c4.ad:queue_intent({ kind = "progress", op = "count", key = "coins", delta = 5 })
  c4.ad:queue_intent({ kind = "progress", op = "member", key = "secrets", member = "secret_42" })
  pump(peers, 70)

  local truth = world_view(host.r.world.entities)
  for _, c in ipairs({ c1, c2, c3, c4 }) do
    H.eq(world_view(c.ad.applied), truth, c.id .. " world converged over TCP")
    H.eq(c.r.progression:count("coins"), 15, c.id .. " coins pooled over TCP")
    H.ok(c.r.progression:flag("ability_doublejump"), c.id .. " shares ability")
    H.ok(c.r.progression:has("secrets", "secret_42"), c.id .. " shares secret")
  end
  H.eq(truth.coin_a, nil, "coin removed everywhere")
  H.eq(host.r.progression:count("coins"), 15, "host coins pooled")

  for _, p in ipairs(peers) do p.r:stop() end
end)

H.test("tcp: large world snapshot (2000 entities) reassembles + converges", function()
  local seed = {}
  for i = 1, 2000 do seed["e" .. i] = { type = "coin", props = { collected = false, idx = i } } end
  local host = make_peer("host", "host", "Host", seed)
  H.ok(host.t:listen("127.0.0.1", 0))
  local ip, port = host.t.bind_host, host.t.bind_port
  host.r:host()
  local c1 = make_peer("client", "c1", "Alice")
  H.ok(c1.r:join(ip, port))
  local peers = { host, c1 }
  pump(peers, 150, 0.02)
  H.eq(c1.ad.applied.e1999.props.idx, 1999, "large snapshot entity present")
  local function count(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end
  H.eq(count(c1.ad.applied), 2000, "all 2000 entities replicated")
  -- mutate 500 of them, ensure delta converges
  for i = 1, 500 do host.r.world:patch("e" .. i, "coin", { collected = true }) end
  pump(peers, 120, 0.02)
  H.eq(c1.ad.applied.e500.props.collected, true, "delta applied")
  H.eq(c1.ad.applied.e501.props.collected, false, "untouched entity unchanged")
  for _, p in ipairs(peers) do p.r:stop() end
end)

return H