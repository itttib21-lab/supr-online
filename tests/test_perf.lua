-- Performance guards (v0.7.4): hosting must not tank FPS. The game-thread pump
-- rate-limits + budgets the expensive world work, category matching is memoized,
-- and the broad false-positive class patterns are gone.
local H = require("harness")
local UE = require("game.ue")
local Bindings = require("game.bindings")
local SupralandAdapter = require("game.supraland_adapter")
local IPC = require("util.ipc")

local function tmpdir()
  local p = "/tmp/sonet_perf_" .. tostring(math.floor(os.clock() * 1000)) .. "_" .. tostring(math.random(1e6))
  os.execute('mkdir -p "' .. p .. '" 2>/dev/null')
  return p
end
local function rmdir(p) os.execute('rm -rf "' .. p .. '" 2>/dev/null') end

H.test("perf: broad false-positive patterns no longer match", function()
  Bindings.reset_match_cache()
  H.eq(Bindings.match_category("SpotLight"), nil, "SpotLight is not a breakable ('pot' removed)")
  H.eq(Bindings.match_category("TriggerVolume"), nil, "TriggerVolume is not a switch ('trigger' removed)")
  H.eq(Bindings.match_category("StaticMeshPlatform"), nil, "static platform is not an elevator")
  H.eq(Bindings.match_category("BP_Door_C").type, "door", "door still matches")
  H.eq(Bindings.match_category("BP_Coin_C").type, "coin", "coin still matches")
  H.eq(Bindings.match_category("BP_SecretDoor_C").type, "secret", "secret still matches")
end)

H.test("perf: match_category is memoized (same table returned)", function()
  Bindings.reset_match_cache()
  local a = Bindings.match_category("BP_Chest_C")
  local b = Bindings.match_category("BP_Chest_C")
  H.eq(a, b, "memoized result is the identical category table")
  H.eq(a.type, "chest")
end)

H.test("perf: world poll is rate-limited + budgeted (round-robin)", function()
  local cfg = { world_poll_hz = 4, world_poll_budget = 3, rescan_interval = 999 }
  local a = SupralandAdapter.new({ config = cfg })
  local t = 1000
  a.now = function() return t end
  a.last_scan = t            -- skip the periodic full rescan in this test
  local cat = { type = "door" }
  for i = 1, 5 do
    a.tracked["id" .. i] = { actor = { id = i }, cat = cat, last_props = { open = false } }
  end
  local reads = 0
  a._read_props = function(_, _, _) reads = reads + 1; return { open = true } end
  local sv, sp = UE.is_valid, UE.player_pawn
  UE.is_valid = function() return true end
  UE.player_pawn = function() return nil end

  a:poll_intents()
  H.eq(reads, 3, "first pass checks at most world_poll_budget (3) actors")
  a:poll_intents()
  H.eq(reads, 3, "no extra reads before world_poll_interval elapses (rate-limited)")
  t = t + 0.3
  a:poll_intents()
  H.eq(reads, 6, "next interval checks another budget slice (round-robin)")

  UE.is_valid, UE.player_pawn = sv, sp
end)

H.test("perf: host dynamics sampling is budgeted per pass", function()
  local MockAdapter = require("game.mock_adapter")
  local BridgeAdapter = require("game.bridge_adapter")
  local dir = "/tmp/sonet_perf_" .. tostring(math.floor(os.clock() * 1000)) .. "_" .. tostring(math.random(1e6))
  os.execute('mkdir -p "' .. dir .. '" 2>/dev/null')
  local dyn = {}
  for i = 1, 10 do
    dyn["e" .. i] = { type = "enemy", pos = { x = 0, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } }
  end
  local sup = MockAdapter.new({ id = "host", name = "H", dynamics = dyn })
  local calls = 0
  local orig = sup.sample_dynamic
  sup.sample_dynamic = function(self, id) calls = calls + 1; return orig(self, id) end
  local cfg = { player_name = "H", host_port = 27015, bind_address = "127.0.0.1",
    dyn_sample_budget = 3, dyn_sample_hz = 10, dyn_scan_interval = 999, rescan_interval = 999, compact_interval = 999 }
  local mod = BridgeAdapter.new(dir, cfg, sup)
  mod:start("host")
  local t = 1000
  sup.now = function() return t end
  mod.last_dyn_scan = t      -- dyn_list already enumerated by start(); skip re-walk
  mod.last_dyn_sample = 0
  calls = 0
  mod:pump()
  H.eq(calls, 3, "first dynamics pass samples at most dyn_sample_budget (3)")
  mod:pump()
  H.eq(calls, 3, "no extra samples before dyn_sample_interval (rate-limited)")
  t = t + 0.2
  mod:pump()
  H.eq(calls, 6, "next interval samples another budget slice")
  H.ok(mod.dyn_cache, "unsampled dynamics keep a cached transform map")
  mod:stop()
  os.execute('rm -rf "' .. dir .. '" 2>/dev/null')
end)

-- ---- v0.7.5: file-IPC + idle-write + bridge-cache optimizations ----

H.test("perf: mailbox read_new is incremental + survives compaction", function()
  local dir = tmpdir()
  local w = IPC.mailbox(dir .. "/m.jsonl")
  local r = IPC.mailbox(dir .. "/m.jsonl")
  w:append({ v = 1 }); w:append({ v = 2 })
  H.eq(#r:read_new(), 2, "first read returns both")
  H.eq(#r:read_new(), 0, "no new bytes -> empty without re-parsing")
  w:append({ v = 3 })
  local got = r:read_new()
  H.eq(#got, 1, "only the newly appended message returned")
  H.eq(got[1].v, 3)
  r:ack()
  w:compact(1)                       -- all acked -> file shrinks to empty
  H.eq(#r:read_new(), 0, "compaction does not re-deliver acked messages")
  w:append({ v = 5 })
  got = r:read_new()
  H.eq(#got, 1, "new message after compaction delivered")
  H.eq(got[1].v, 5)
  rmdir(dir)
end)

H.test("perf: mailbox ignores a partial trailing line until complete", function()
  local dir = tmpdir()
  local r = IPC.mailbox(dir .. "/p.jsonl")
  local f = io.open(dir .. "/p.jsonl", "a"); f:write('{"v":1,"seq":1}\n{"v":2,"seq":'); f:close()
  local got = r:read_new()
  H.eq(#got, 1, "only the complete line returned"); H.eq(got[1].v, 1)
  H.eq(#r:read_new(), 0, "partial line still pending")
  f = io.open(dir .. "/p.jsonl", "a"); f:write('2}\n'); f:close()
  got = r:read_new()
  H.eq(#got, 1, "completed line returned"); H.eq(got[1].v, 2)
  rmdir(dir)
end)

H.test("perf: snapshot write skips identical content", function()
  local dir = tmpdir()
  local s = IPC.snapshot(dir .. "/s.json")
  s:write({ a = 1 })
  local f = io.open(dir .. "/s.json", "w"); f:write("SENTINEL"); f:close()
  s:write({ a = 1 })                 -- identical -> must not touch disk
  H.eq(IPC.read_all(dir .. "/s.json"), "SENTINEL", "identical write skipped")
  s:write({ a = 2 })                 -- changed -> written
  H.ok(IPC.read_all(dir .. "/s.json") ~= "SENTINEL", "changed write applied")
  rmdir(dir)
end)

H.test("perf: mailbox ack only writes when it advanced", function()
  local dir = tmpdir()
  local w = IPC.mailbox(dir .. "/m.jsonl")
  local r = IPC.mailbox(dir .. "/m.jsonl")
  w:append({ v = 1 }); r:read_new(); r:ack()
  local f = io.open(dir .. "/m.jsonl.ack", "w"); f:write("X"); f:close()
  r:ack()                            -- no advance -> no write
  H.eq(IPC.read_all(dir .. "/m.jsonl.ack"), "X", "no advance -> no ack write")
  w:append({ v = 2 }); r:read_new(); r:ack()
  H.ok(IPC.read_all(dir .. "/m.jsonl.ack") ~= "X", "advance -> ack written")
  rmdir(dir)
end)

H.test("perf: append_batch writes many messages with sequential seq", function()
  local dir = tmpdir()
  local w = IPC.mailbox(dir .. "/b.jsonl")
  local r = IPC.mailbox(dir .. "/b.jsonl")
  w:append_batch({ { v = 1 }, { v = 2 }, { v = 3 } })
  local got = r:read_new()
  H.eq(#got, 3, "all batched messages delivered")
  H.eq(got[3].v, 3); H.eq(got[3].seq, 3, "seq assigned in order")
  rmdir(dir)
end)

H.test("perf: client dynamic apply is budgeted (round-robin)", function()
  local MockAdapter = require("game.mock_adapter")
  local BridgeAdapter = require("game.bridge_adapter")
  local dir = tmpdir()
  local sup = MockAdapter.new({ id = "client", name = "C" })
  local applied = 0
  local orig = sup.apply_dynamic
  sup.apply_dynamic = function(self, id, xf, t) applied = applied + 1; return orig(self, id, xf, t) end
  local cfg = { player_name = "C", host_port = 27015, bind_address = "127.0.0.1",
    dyn_apply_budget = 2, rescan_interval = 999, compact_interval = 999 }
  local mod = BridgeAdapter.new(dir, cfg, sup)
  mod:start("join", "127.0.0.1", 27015)
  local dyn = {}
  for i = 1, 5 do dyn["e" .. i] = { type = "enemy", pos = { x = i, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 } } end
  IPC.snapshot(dir .. "/down_state.json"):write({ dynamics = dyn })
  applied = 0
  mod:pump()
  H.eq(applied, 2, "first pass applies at most dyn_apply_budget (2)")
  mod:pump()
  H.eq(applied, 4, "next pass applies another budget slice")
  mod:stop()
  rmdir(dir)
end)

H.test("perf: idle dynamic pose is not re-written to UE4", function()
  local a = SupralandAdapter.new({ config = {} })
  local writes = 0
  local sl, sr, sv = UE.set_location, UE.set_rotation, UE.is_valid
  UE.set_location = function() writes = writes + 1; return true end
  UE.set_rotation = function() return true end
  UE.is_valid = function() return true end
  a.dyn_index["e"] = { actor = {}, cat = { type = "enemy" } }
  a.dyn_puppeted["e"] = true
  local pose = { pos = { x = 1, y = 2, z = 3 }, rot = { pitch = 0, yaw = 0, roll = 0 } }
  a:apply_dynamic("e", pose, "enemy"); H.eq(writes, 1, "first apply writes")
  a:apply_dynamic("e", pose, "enemy"); H.eq(writes, 1, "identical pose skipped")
  a:apply_dynamic("e", { pos = { x = 9, y = 2, z = 3 }, rot = pose.rot }, "enemy")
  H.eq(writes, 2, "moved pose written")
  UE.set_location, UE.set_rotation, UE.is_valid = sl, sr, sv
end)

H.test("perf: idle avatar pose is not re-written to UE4", function()
  local a = SupralandAdapter.new({ config = {} })
  local writes = 0
  local sl, sr, sv = UE.set_location, UE.set_rotation, UE.is_valid
  UE.set_location = function() writes = writes + 1; return true end
  UE.set_rotation = function() return true end
  UE.is_valid = function() return true end
  a.avatar_actors["p"] = {}
  a._update_nametag = function() end
  local xf = { pos = { x = 1, y = 2, z = 3 }, rot = { pitch = 0, yaw = 0, roll = 0 } }
  a:update_avatar("p", xf); H.eq(writes, 1)
  a:update_avatar("p", xf); H.eq(writes, 1, "identical avatar pose skipped")
  a:update_avatar("p", { pos = { x = 5, y = 2, z = 3 }, rot = xf.rot }); H.eq(writes, 2)
  UE.set_location, UE.set_rotation, UE.is_valid = sl, sr, sv
end)

H.test("perf: bridge reads each snapshot once per tick", function()
  local FileIpcAdapter = require("file_ipc_adapter")
  local dir = tmpdir()
  IPC.snapshot(dir .. "/up_state.json"):write({ transform = { pos = { x = 1, y = 0, z = 0 } }, vitals = { hp = 5, maxhp = 10 } })
  local ad = FileIpcAdapter.new(dir)
  local reads = 0
  local orig = ad.up_state.read
  ad.up_state.read = function(self) reads = reads + 1; return orig(self) end
  ad:begin_tick()
  ad:sample_local_transform(); ad:sample_local_vitals(); ad:sample_local_transform()
  H.eq(reads, 1, "up_state read once per tick despite 3 calls")
  ad:begin_tick()
  ad:sample_local_transform()
  H.eq(reads, 2, "a new tick re-reads once")
  rmdir(dir)
end)

H.test("perf: json encodes integers fast and round-trips", function()
  local json = require("util.json")
  H.eq(json.encode(42), "42")
  H.eq(json.encode(-7), "-7")
  local dec = json.decode(json.encode({ a = 1, b = 2.5, c = { 1, 2, 3 }, d = "x" }))
  H.eq(dec.a, 1); H.eq(dec.b, 2.5); H.eq(dec.c[3], 3); H.eq(dec.d, "x")
end)

-- ---- v0.7.6: incremental actor walk (no periodic full-level freeze) ----

H.test("perf: rescan walk is incremental and classifies world + dynamics", function()
  local a = SupralandAdapter.new({ config = { scan_budget = 2, rescan_interval = 999 } })
  -- 3 doors (world only), 2 movable blocks (dynamic_only), 1 light (no match).
  local actors = { "door1", "door2", "door3", "movableblock1", "movableblock2", "light1" }
  local sa, sc, sf, sv = UE.all_actors, UE.class_name, UE.full_name, UE.is_valid
  UE.all_actors = function() return actors end
  UE.is_valid = function() return true end
  UE.class_name = function(o) return o end
  UE.full_name = function(o) return "id_" .. o end
  Bindings.reset_match_cache()
  a:_walk_begin()
  H.eq(a._walk_n, 6, "walk sees all actors")
  H.eq(a:_walk_step(2), false, "budget 2 of 6 -> not done")
  H.eq(a._walk_cursor, 2, "only budget actors classified per step")
  H.eq(a:_walk_step(2), false)
  H.eq(a:_walk_step(2), true, "6 of 6 -> cycle complete")
  local wc, dc = 0, 0
  for _ in pairs(a._walk_world) do wc = wc + 1 end
  for _ in pairs(a._walk_dyn) do dc = dc + 1 end
  H.eq(wc, 3, "3 doors in world channel")
  H.eq(dc, 2, "2 movable blocks in dynamic channel")
  -- Committing dynamics caches the list; enumerate_dynamics then needs no walk.
  a:_commit_dynamics(a._walk_dyn)
  H.eq(#a.dyn_list, 2)
  local calls = 0
  UE.all_actors = function() calls = calls + 1; return actors end
  local lst = a:enumerate_dynamics()
  H.eq(calls, 0, "enumerate_dynamics returns cached list (no full-level walk)")
  H.eq(#lst, 2)
  UE.all_actors, UE.class_name, UE.full_name, UE.is_valid = sa, sc, sf, sv
end)

H.test("perf: client _find_actor never does a synchronous full walk", function()
  local a = SupralandAdapter.new({ config = { client_scan_interval = 2.0 } })
  local t = 1000
  a.now = function() return t end
  local walks = 0
  local sa, sv = UE.all_actors, UE.is_valid
  UE.all_actors = function() walks = walks + 1; return {} end
  UE.is_valid = function() return true end
  a:_find_actor("missing_1")
  a:_find_actor("missing_2")
  H.eq(walks, 0, "no synchronous full walk from _find_actor")
  H.eq(a._last_client_scan, 1000, "kicked the incremental walk (throttle recorded)")
  a:_find_actor("missing_3")
  H.eq(a._last_client_scan, 1000, "within interval -> throttled")
  t = t + 2.1
  a:_find_actor("missing_4")
  H.eq(a._last_client_scan, 1002.1, "after interval -> kick again")
  H.eq(walks, 0, "still never a synchronous walk")
  UE.all_actors, UE.is_valid = sa, sv
end)

H.test("perf: actor classification is cached across walks", function()
  local a = SupralandAdapter.new({ config = { scan_budget = 100 } })
  local actors = { "door1", "coin1", "light1" }
  local class_calls = 0
  local sa, sc, sf, sv = UE.all_actors, UE.class_name, UE.full_name, UE.is_valid
  UE.all_actors = function() return actors end
  UE.is_valid = function() return true end
  UE.class_name = function(o) class_calls = class_calls + 1; return o end
  UE.full_name = function(o) return "id_" .. o end
  Bindings.reset_match_cache()
  a:_full_walk()
  local first = class_calls
  H.eq(first, 3, "first walk classifies each actor once")
  a:_full_walk()
  H.eq(class_calls, first, "second walk reuses cached classification (no reflection)")
  UE.all_actors, UE.class_name, UE.full_name, UE.is_valid = sa, sc, sf, sv
end)
