-- Performance guards (v0.7.4): hosting must not tank FPS. The game-thread pump
-- rate-limits + budgets the expensive world work, category matching is memoized,
-- and the broad false-positive class patterns are gone.
local H = require("harness")
local UE = require("game.ue")
local Bindings = require("game.bindings")
local SupralandAdapter = require("game.supraland_adapter")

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
