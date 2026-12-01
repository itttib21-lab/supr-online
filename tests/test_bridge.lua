-- Full end-to-end test of the companion-bridge architecture:
--   mod-side BridgeAdapter (mock UE4)  <--file mailbox-->  bridge engine  <--TCP-->  peer
-- Two bridges (host + client) talk over REAL TCP; both mod sides exchange state
-- over REAL files on disk. Asserts the client's game world converges to the host.
local H = require("harness")
local socket = require("socket")
local TcpTransport = require("net.transport").TcpTransport
local Replication = require("sync.replication")
local FileIpcAdapter = require("file_ipc_adapter")
local BridgeAdapter = require("game.bridge_adapter")
local MockAdapter = require("game.mock_adapter")

local function mkdir(p) os.execute('mkdir -p "' .. p .. '" 2>/dev/null') end
local function tmpdir()
  local p = "/tmp/sonet_test_" .. tostring(math.floor(socket.gettime() * 1000)) .. "_" .. tostring(math.random(1e6))
  mkdir(p)
  return p
end

local function seed()
  return {
    door_red = { type = "door", props = { open = false } },
    chest_1 = { type = "chest", props = { looted = false } },
    coin_a = { type = "coin", props = { collected = false } },
    switch_1 = { type = "switch", props = { on = false } },
  }
end

local function world_view(e) local v = {} for id, x in pairs(e) do v[id] = { type = x.type, props = x.props } end return v end

H.test("bridge: mod<->bridge file IPC + bridge<->bridge TCP converges", function()
  local base = tmpdir()
  local ipc_host, ipc_client = base .. "/host", base .. "/client"
  mkdir(ipc_host); mkdir(ipc_client)
  local cfg = { player_name = "P", host_port = 27015, bind_address = "127.0.0.1", tick_hz = 25, avatar_hz = 30, rescan_interval = 999 }

  -- Host bridge (engine + TCP listener).
  local host_adapter = FileIpcAdapter.new(ipc_host)
  local host_transport = TcpTransport.new()
  H.ok(host_transport:listen("127.0.0.1", 0))
  local ip, port = host_transport.bind_host, host_transport.bind_port
  local host_session = Replication.new(host_transport, host_adapter, { tick_hz = 25, avatar_hz = 30 })
  host_session:host()

  -- Client bridge (engine + TCP connect).
  local client_adapter = FileIpcAdapter.new(ipc_client)
  local client_transport = TcpTransport.new()
  local client_session = Replication.new(client_transport, client_adapter, { tick_hz = 25, avatar_hz = 30 })
  H.ok(client_session:join(ip, port))

  -- Mod sides (mock UE4 backends).
  local host_sup = MockAdapter.new({ id = "host", name = "Host", world = seed() })
  local host_mod = BridgeAdapter.new(ipc_host, cfg, host_sup)
  host_mod:start("host")
  local client_sup = MockAdapter.new({ id = "client", name = "Client" })
  local client_mod = BridgeAdapter.new(ipc_client, cfg, client_sup)
  client_mod:start("join", ip, port)

  local function frame(dt)
    host_sup:advance(dt); client_sup:advance(dt)
    host_mod:pump(); client_mod:pump()
    host_session:update(); host_adapter:flush(host_session)
    client_session:update(); client_adapter:flush(client_session)
    socket.sleep(0.003)
  end
  local function pump(n) for _ = 1, n do frame(0.03) end end

  pump(120)
  -- Client game world should match host authoritative world via the full chain.
  H.eq(world_view(client_sup.applied), world_view(host_session.world.entities), "client converged through bridge+IPC")
  H.ok(client_sup.applied.door_red, "door replicated to client game")

  -- Host player opens a door + collects a coin + earns coins (queued on mock UE4).
  host_sup:queue_intent({ kind = "patch_entity", id = "door_red", type = "door", props = { open = true } })
  host_sup:queue_intent({ kind = "remove_entity", id = "coin_a" })
  host_sup:queue_intent({ kind = "progress", op = "count", key = "coins", delta = 10 })
  pump(120)
  H.eq(client_sup.applied.door_red.props.open, true, "door open propagated to client")
  H.eq(client_sup.applied.coin_a, nil, "coin removed on client")
  H.eq(client_session.progression:count("coins"), 10, "coins pooled to client")

  -- Client player flips a switch; must propagate back to host world.
  client_sup:queue_intent({ kind = "patch_entity", id = "switch_1", type = "switch", props = { on = true } })
  pump(120)
  H.eq(host_session.world:get("switch_1").props.on, true, "client edit reached host authority")
  H.eq(client_sup.applied.switch_1.props.on, true, "and back to client game")

  host_session:stop(); client_session:stop()
  os.execute('rm -rf "' .. base .. '"')
end)

return H