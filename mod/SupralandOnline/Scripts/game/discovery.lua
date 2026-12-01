-- Discovery tools to calibrate game/bindings.lua for your Supraland build.
-- Registered as console commands by main.lua:
--   so.dumpactors [filter]   list actor classes + counts (optionally filtered)
--   so.inspect <substring>   dump matching actors' readable properties
--   so.dumpplayer            dump the local player pawn's properties
--
-- These print to the UE4SS console/log. Use them to find the real class and
-- property names, then edit bindings.lua accordingly.
local UE = require("game.ue")
local Log = require("util.log")

local Discovery = {}

-- Candidate property names we probe when inspecting (common puzzle/state flags).
local PROBE_PROPS = {
  "bOpen", "Open", "bIsOpen", "IsOpen", "bLocked", "Locked",
  "bLooted", "Looted", "bOpened", "Opened", "bIsEmpty",
  "bCollected", "Collected", "bPickedUp", "bTaken", "bIsActive",
  "bOn", "On", "bActive", "Active", "bPressed", "Pressed", "bEnabled",
  "bBroken", "Broken", "bDestroyed", "bIsBroken", "Health", "MaxHealth",
  "bDead", "bIsDead", "bAlive", "Coins", "MaxCoins",
}

function Discovery.dump_actors(filter)
  UE.on_game_thread(function()
    local actors = UE.all_actors()
    local counts = {}
    for _, a in ipairs(actors) do
      local cn = UE.class_name(a)
      if not filter or cn:lower():find(filter:lower(), 1, true) then
        counts[cn] = (counts[cn] or 0) + 1
      end
    end
    local keys = {}
    for k in pairs(counts) do keys[#keys + 1] = k end
    table.sort(keys)
    Log.info("==== actor classes (" .. #keys .. ") ====")
    for _, k in ipairs(keys) do
      Log.info(string.format("  %-50s x%d", k, counts[k]))
    end
    Log.info("Tip: UE4SS also has DumpAllActors() for a full engine dump.")
  end)
end

function Discovery.inspect(substring)
  if not substring or substring == "" then
    Log.warn("usage: so.inspect <class-name-substring>")
    return
  end
  UE.on_game_thread(function()
    local actors = UE.all_actors()
    local shown = 0
    for _, a in ipairs(actors) do
      local cn = UE.class_name(a)
      if cn:lower():find(substring:lower(), 1, true) and shown < 12 then
        shown = shown + 1
        Log.info("---- " .. cn .. "  [" .. tostring(UE.full_name(a)) .. "] ----")
        for _, p in ipairs(PROBE_PROPS) do
          local v = UE.read_prop(a, p)
          if v ~= nil and (type(v) == "boolean" or type(v) == "number" or type(v) == "string") then
            Log.info(string.format("    %s = %s", p, tostring(v)))
          end
        end
        local loc = UE.get_location(a)
        if loc then Log.info(string.format("    Location = %.1f, %.1f, %.1f", loc.x, loc.y, loc.z)) end
      end
    end
    if shown == 0 then Log.warn("no actors matched '" .. substring .. "'") end
  end)
end

function Discovery.dump_player()
  UE.on_game_thread(function()
    local pawn = UE.player_pawn()
    if not pawn then Log.warn("no local pawn yet") end
    if not pawn then return end
    Log.info("==== player pawn: " .. UE.class_name(pawn) .. " ====")
    -- Probe a broad set of progression-ish property names.
    local probe = {
      "Coins", "MaxCoins", "Health", "MaxHealth", "Armor",
      "bHasDoubleJump", "bHasDash", "bHasWallJump", "bHasGrapple",
      "SwordDamage", "GunRefireRate", "StoryStage", "CurrentCheckpoint",
      "bCanDoubleJump", "bCanDash", "Upgrades", "Abilities",
    }
    for _, p in ipairs(probe) do
      local v = UE.read_prop(pawn, p)
      if v ~= nil and (type(v) == "boolean" or type(v) == "number" or type(v) == "string") then
        Log.info(string.format("    %s = %s", p, tostring(v)))
      end
    end
    Log.info("Edit game/bindings.lua progress_fields with the names found above.")
  end)
end

return Discovery