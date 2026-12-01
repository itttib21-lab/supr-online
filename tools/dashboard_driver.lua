-- Dashboard driver: runs the REAL sync engine (host + friends) over the
-- in-memory loopback transport and streams JSON state to stdout, one line per
-- step. The Node server (dashboard_server.js) drives the clock by sending
-- {"cmd":"tick"} and forwards user actions. This visualizes the same replication
-- engine used in-game (the TCP transport is verified separately by the tests).
local root = (arg and arg[0] and arg[0]:match("^(.*)tools/dashboard_driver%.lua$")) or ""
package.path = root .. "mod/SupralandOnline/Scripts/?.lua;" .. package.path

local json = require("util.json")
local Loopback = require("net.loopback")
local Replication = require("sync.replication")
local MockAdapter = require("game.mock_adapter")
local Log = require("util.log")
Log.set_level("silent")

local bus = Loopback.net()
local peers = {}
local targets = {}   -- peer index -> {x,y} movement target
local COLORS = { "#ffd166", "#06d6a0", "#118ab2", "#ef476f", "#9b5de5", "#f15bb5" }

-- Fixed 2D layout for visualization (positions are not replicated; state is).
local LAYOUT = {
  door_red   = { type = "door",   x = 230, y = 140, props = { open = false } },
  door_blue  = { type = "door",   x = 470, y = 300, props = { open = false } },
  chest_1    = { type = "chest",  x = 560, y = 150, props = { looted = false } },
  coin_1     = { type = "coin",   x = 160, y = 320, props = { collected = false } },
  coin_2     = { type = "coin",   x = 360, y = 200, props = { collected = false } },
  coin_3     = { type = "coin",   x = 600, y = 380, props = { collected = false } },
  coin_4     = { type = "coin",   x = 300, y = 430, props = { collected = false } },
  switch_1   = { type = "switch", x = 420, y = 420, props = { on = false } },
}

local function seed()
  local w = {}
  for id, o in pairs(LAYOUT) do w[id] = { type = o.type, props = { open = o.props.open, looted = o.props.looted, collected = o.props.collected, on = o.props.on } } end
  return w
end

-- Host-simulated enemies patrol ellipses; clients see interpolated puppets.
local ENEMIES = {
  enemy_1 = { cx = 320, cy = 250, rx = 120, ry = 70, speed = 0.9, t = 0 },
  enemy_2 = { cx = 480, cy = 380, rx = 90, ry = 50, speed = 1.3, t = 2 },
}
local function enemy_seed()
  local d = {}
  for id, e in pairs(ENEMIES) do
    d[id] = { type = "enemy", pos = { x = e.cx + e.rx, y = e.cy, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } }
  end
  return d
end

local function make_peer(name, is_host)
  local idx = #peers + 1
  local t = is_host and bus:make_host() or bus:make_client()
  local ad = MockAdapter.new({
    id = name:lower(), name = name, world = is_host and seed() or {},
    dynamics = is_host and enemy_seed() or nil,
    vitals = { hp = 100 - (idx - 1) * 15, maxhp = 100 },
  })
  ad:set_transform({ pos = { x = 90 + idx * 20, y = 90, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } })
  local r = Replication.new(t, ad, { tick_hz = 30, avatar_hz = 30, dyn_hz = 20, resync_interval = 0 })
  local p = { idx = idx, name = name, t = t, ad = ad, r = r, color = COLORS[((idx - 1) % #COLORS) + 1], host = is_host }
  if is_host then t:listen("*", 7777); r:host() else r:join("host", 7777) end
  peers[#peers + 1] = p
  targets[idx] = { x = 90 + idx * 20, y = 90 }
  return p
end

make_peer("Host", true)

local function world_view(e) local v = {} for id, x in pairs(e) do v[id] = x.props end return v end

local function converged(client)
  local truth = world_view(peers[1].r.world.entities)
  local cv = world_view(client.ad.applied)
  for id, props in pairs(truth) do
    local c = cv[id]
    if not c then return false end
    for k, val in pairs(props) do if c[k] ~= val then return false end end
  end
  for id in pairs(cv) do if not truth[id] then return false end end
  return true
end

local function step()
  -- Move players toward their targets (owner-authoritative movement).
  for i, p in ipairs(peers) do
    local tg = targets[i]
    local xf = p.ad.transform
    local nx = xf.pos.x + (tg.x - xf.pos.x) * 0.15
    local ny = xf.pos.y + (tg.y - xf.pos.y) * 0.15
    p.ad:set_transform({ pos = { x = nx, y = ny, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = (tg.x - xf.pos.x), y = (tg.y - xf.pos.y), z = 0 } })
    p.ad:advance(0.05)
  end
  -- Host simulates enemy patrols (host-authoritative dynamics).
  local host = peers[1]
  for id, e in pairs(ENEMIES) do
    e.t = e.t + 0.05
    local x = e.cx + math.cos(e.t * e.speed) * e.rx
    local y = e.cy + math.sin(e.t * e.speed) * e.ry
    host.ad:set_dynamic(id, { type = "enemy", pos = { x = x, y = y, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } })
  end
  -- Pump the engine several sub-steps so messages propagate within a frame.
  for _ = 1, 3 do for _, p in ipairs(peers) do p.r:update() end end
end

local function emit()
  local host = peers[1]
  local players = {}
  for _, p in ipairs(peers) do
    players[#players + 1] = { id = p.r.id or p.name, name = p.name, x = p.ad.transform.pos.x, y = p.ad.transform.pos.y, color = p.color, host = p.host, hp = p.ad.vitals and p.ad.vitals.hp or 100, maxhp = p.ad.vitals and p.ad.vitals.maxhp or 100 }
  end
  -- Host-authoritative enemy positions + whether clients' puppets converged.
  local enemies = {}
  for id, e in pairs(ENEMIES) do
    local d = host.ad.dynamics_seed[id]
    local synced = true
    for i = 2, #peers do
      local puppet = peers[i].ad.dynamics_applied[id]
      if not puppet or math.abs(puppet.pos.x - d.pos.x) > 40 or math.abs(puppet.pos.y - d.pos.y) > 40 then synced = false end
    end
    enemies[#enemies + 1] = { id = id, x = d.pos.x, y = d.pos.y, synced = synced }
  end
  local world = {}
  for id, o in pairs(LAYOUT) do
    local e = host.r.world:get(id)
    local present = e ~= nil
    world[#world + 1] = { id = id, type = o.type, x = o.x, y = o.y, present = present, props = e and e.props or {} }
  end
  local clients = {}
  for i = 2, #peers do
    clients[#clients + 1] = { name = peers[i].name, color = peers[i].color, converged = converged(peers[i]), joined = peers[i].r.id ~= nil }
  end
  local abilities = {}
  for k, v in pairs(host.r.progression.flags) do if v then abilities[#abilities + 1] = k end end
  table.sort(abilities)
  local state = {
    players = players, world = world, clients = clients, enemies = enemies,
    coins = host.r.progression:count("coins"), abilities = abilities,
    world_count = host.r.world:count(),
    secrets = host.r.progression:members("secrets"),
  }
  io.write(json.encode(state), "\n")
  io.flush()
end

local function handle(cmd)
  if cmd.cmd == "add_peer" then
    if #peers < 6 then make_peer(cmd.name or ("Friend" .. #peers), false) end
  elseif cmd.cmd == "move" then
    local p = peers[cmd.peer or 1]
    if p then targets[p.idx] = { x = cmd.x, y = cmd.y } end
  elseif cmd.cmd == "intent" then
    local p = peers[cmd.peer or 1]
    if p then p.ad:queue_intent(cmd.intent) end
  elseif cmd.cmd == "earn" then
    local p = peers[cmd.peer or 1]
    if p then p.ad:queue_intent({ kind = "progress", op = "count", key = "coins", delta = cmd.amount or 10 }) end
  elseif cmd.cmd == "ability" then
    local p = peers[cmd.peer or 1]
    if p then p.ad:queue_intent({ kind = "progress", op = "flag", key = cmd.key or "ability_doublejump" }) end
  elseif cmd.cmd == "secret" then
    local p = peers[cmd.peer or 1]
    if p then p.ad:queue_intent({ kind = "progress", op = "member", key = "secrets", member = cmd.member or ("secret_" .. #peers) }) end
  end
end

-- Initial state.
step(); emit()

-- Command loop: the Node server sends {"cmd":"tick"} on a timer plus actions.
for line in io.lines() do
  local ok, cmd = pcall(json.decode, line)
  if ok and type(cmd) == "table" then
    if cmd.cmd == "quit" then break end
    handle(cmd)
    step()
    emit()
  end
end