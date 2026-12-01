-- Headless co-op simulator / demo.
-- Runs a real TCP host + 3 friends with simulated worlds, drives a scripted
-- session (join, open doors, collect coins, pool progress, late join), and
-- verifies everyone converges. This exercises the exact sync core used in-game.
--
-- Run with:  make sim   (or see tools/run_sim.sh)
local root = (arg and arg[0] and arg[0]:match("^(.*)tools/sim%.lua$")) or ""
package.path = root .. "mod/SupralandOnline/Scripts/?.lua;" ..
               root .. "mod/SupralandOnline/Scripts/vendor/?.lua;" .. package.path
package.cpath = root .. ".toolchain/runtime/?.so;" .. package.cpath

local socket = require("socket")
local TcpTransport = require("net.transport").TcpTransport
local Replication = require("sync.replication")
local MockAdapter = require("game.mock_adapter")
local Log = require("util.log")
Log.set_level("warn") -- quiet engine logs; we print our own narration

local function say(...) print("[sim] " .. table.concat({ ... }, " ")) end

local function seed()
  return {
    door_red = { type = "door", props = { open = false } },
    door_blue = { type = "door", props = { open = false } },
    chest_treasure = { type = "chest", props = { looted = false } },
    coin_1 = { type = "coin", props = { collected = false } },
    coin_2 = { type = "coin", props = { collected = false } },
    coin_3 = { type = "coin", props = { collected = false } },
    switch_bridge = { type = "switch", props = { on = false } },
  }
end

local function peer(id, name, world)
  local t = TcpTransport.new()
  local ad = MockAdapter.new({ id = id, name = name, world = world })
  local r = Replication.new(t, ad, { tick_hz = 25, avatar_hz = 30 })
  return { t = t, ad = ad, r = r, id = id, name = name }
end

local peers = {}
local function frame(dt)
  for _, p in ipairs(peers) do p.ad:advance(dt) end
  for _, p in ipairs(peers) do p.r:update() end
  socket.sleep(0.002)
end
local function pump(n) for _ = 1, n do frame(0.03) end end

local function world_view(e) local v = {} for id, x in pairs(e) do v[id] = { type = x.type, props = x.props } end return v end
local function converge_check(label)
  local host = peers[1]
  local truth = world_view(host.r.world.entities)
  local ok = true
  for i = 2, #peers do
    local c = peers[i]
    local cv = world_view(c.ad.applied)
    for id, e in pairs(truth) do
      if not cv[id] or cv[id].props.open ~= e.props.open or cv[id].props.collected ~= e.props.collected
        or cv[id].props.on ~= e.props.on or cv[id].props.looted ~= e.props.looted then ok = false end
    end
    for id in pairs(cv) do if not truth[id] then ok = false end end
  end
  say((ok and "PASS" or "FAIL") .. " convergence: " .. label)
  return ok
end

say("Starting host with a 7-object puzzle world...")
local host = peer("host", "Host", seed())
assert(host.t:listen("127.0.0.1", 0))
local ip, port = host.t.bind_host, host.t.bind_port
host.r:host()
peers[#peers + 1] = host
say("Host listening on " .. ip .. ":" .. port)

say("Alice, Bob, Cara connect...")
for _, n in ipairs({ "Alice", "Bob", "Cara" }) do
  local c = peer(n:lower(), n)
  c.r:join(ip, port)
  peers[#peers + 1] = c
end
pump(80)
say("Everyone received the world snapshot.")
converge_check("initial snapshot")

say("Alice opens the red door; Bob collects coin_1; Cara finds 10 coins...")
peers[2].ad:queue_intent({ kind = "patch_entity", id = "door_red", type = "door", props = { open = true } })
peers[3].ad:queue_intent({ kind = "remove_entity", id = "coin_1" })
peers[4].ad:queue_intent({ kind = "progress", op = "count", key = "coins", delta = 10 })
peers[2].ad:queue_intent({ kind = "progress", op = "flag", key = "ability_doublejump" })
pump(70)
converge_check("after concurrent edits")
say("Shared coins = " .. host.r.progression:count("coins") .. "; double-jump shared = " .. tostring(host.r.progression:flag("ability_doublejump")))

say("Dan joins late (mid-session)...")
local dan = peer("dan", "Dan")
dan.r:join(ip, port)
peers[#peers + 1] = dan
pump(90)
converge_check("late joiner snapshot")

say("Dan loots the treasure chest and adds 5 coins; Alice flips the bridge switch...")
dan.ad:queue_intent({ kind = "patch_entity", id = "chest_treasure", type = "chest", props = { looted = true } })
dan.ad:queue_intent({ kind = "progress", op = "count", key = "coins", delta = 5 })
peers[2].ad:queue_intent({ kind = "patch_entity", id = "switch_bridge", type = "switch", props = { on = true } })
pump(80)
local all_ok = converge_check("final state")

say("---- final shared progression ----")
say("coins pooled: " .. host.r.progression:count("coins"))
say("abilities: double_jump=" .. tostring(host.r.progression:flag("ability_doublejump")))
say("players connected: " .. #peers)
for _, p in ipairs(peers) do p.r:stop() end

if all_ok then
  say("SUCCESS: all 5 peers converged over real TCP.")
  os.exit(0)
else
  say("FAILURE: peers diverged.")
  os.exit(1)
end