-- Safe actor enumeration + plain-value progression (v0.7.3). The F7 crash on
-- the user's build traced to actor enumeration returning 0 then crashing; the
-- fix uses UE4SS-native FindAllOf (a plain Lua table, incl. subclasses) instead
-- of GetAllActorsOfClass + TArray iteration, and filters non-plain property
-- values (UE4SS bitfield/struct userdata) out of progression.
local H = require("harness")
local UE = require("game.ue")
local SupralandAdapter = require("game.supraland_adapter")

H.test("all_actors uses FindAllOf and filters invalid actors", function()
  local saved = _G.FindAllOf
  local a1 = { IsValid = function() return true end }
  local a2 = { IsValid = function() return false end }
  local a3 = { IsValid = function() return true end }
  _G.FindAllOf = function(cls)
    if cls == "Actor" then return { a1, a2, a3 } end
    return nil
  end
  local actors = UE.all_actors()
  _G.FindAllOf = saved
  H.eq(#actors, 2, "invalid actor filtered out")
  H.eq(actors[1], a1)
  H.eq(actors[2], a3)
end)

H.test("all_actors returns empty when FindAllOf finds nothing", function()
  local saved = _G.FindAllOf
  _G.FindAllOf = function() return nil end
  -- No GameplayStatics fallback available headless -> empty, no crash.
  local actors = UE.all_actors()
  _G.FindAllOf = saved
  H.eq(#actors, 0)
end)

H.test("read_progression keeps only plain values (skips userdata/table)", function()
  local adapter = SupralandAdapter.new({ config = {} })
  local sp, sr = UE.player_pawn, UE.read_prop
  UE.player_pawn = function() return {} end
  UE.read_prop = function(_, name)
    if name == "Coins" then return 5 end
    if name == "StoryStage" then return {} end   -- non-plain -> must be skipped
    return nil
  end
  local st = adapter:read_progression()
  UE.player_pawn, UE.read_prop = sp, sr
  H.ok(st.counters.coins, "plain coin counter kept")
  H.eq(st.counters.coins[adapter.pid].p, 5)
  H.eq(st.lww.story_stage, nil, "non-plain story_stage skipped (JSON-safe)")
end)
