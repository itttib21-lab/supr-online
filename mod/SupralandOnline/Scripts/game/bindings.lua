-- ============================================================================
-- Supraland world & progression bindings  (EDIT ME to calibrate for your build)
-- ============================================================================
-- The sync engine is game-agnostic; THIS file tells it which Supraland actors
-- and player properties to replicate. Defaults below use common Unreal naming
-- and the property names surfaced by community cheat tables (Coins, etc.).
--
-- Supraland's exact Blueprint class/property names vary by game version, so the
-- mod ships with a discovery tool: in the UE4SS console run
--     so.dumpactors            list actor classes + counts
--     so.inspect <substring>   dump matching actors' readable properties
--     so.dumpplayer            dump the local player's properties
-- then adjust `class_patterns` / `props` / `progress_fields` to match.
--
-- Each WORLD category:
--   type           network type tag (arbitrary string)
--   class_patterns substrings matched against an actor's class name (case-insensitive)
--   props          list of property names to replicate. Each entry may be:
--                    "PropName"                      -- read/write obj.PropName
--                    { name="PropName", key="open" } -- replicate under a different key
--   optional:
--   read(actor, UE)   -> props table   (override automatic property reading)
--   apply(actor, props, UE)            (override automatic property writing)
--   on_remove(actor, UE)               (how to "collect"/hide; default: hide+disable)
--
-- Each PROGRESSION field:
--   key    shared progression key
--   prop   player property backing it
--   kind   "flag" (monotonic bool) | "count" (pooled counter) | "lww" (last-writer-wins)
--   share  if true, the merged shared value is written back to the local player
--          (use with care for counters the game also mutates — see docs/PROGRESSION.md)
-- ============================================================================

local Bindings = {}

Bindings.world = {
  {
    type = "door",
    class_patterns = { "door", "gate" },
    props = { "bOpen", "Open", "bIsOpen", "IsOpen", "bLocked", "Locked" },
  },
  {
    type = "chest",
    class_patterns = { "chest", "treasure", "lootbox" },
    props = { "bLooted", "Looted", "bOpened", "Opened", "bIsEmpty" },
  },
  {
    type = "coin",
    class_patterns = { "coin", "currency", "moneypickup" },
    props = { "bCollected", "Collected", "bPickedUp", "bIsActive" },
    -- A collected coin disappears for everyone.
    on_remove = "hide",
  },
  {
    type = "pickup",
    class_patterns = { "pickup", "collectible", "upgradeitem", "abilitypickup" },
    props = { "bCollected", "Collected", "bPickedUp", "bTaken" },
    on_remove = "hide",
  },
  {
    type = "switch",
    class_patterns = { "switch", "lever", "button", "pressureplate", "trigger" },
    props = { "bOn", "On", "bActive", "Active", "bPressed", "Pressed", "bEnabled" },
  },
  {
    type = "breakable",
    class_patterns = { "breakable", "destructible", "crate", "barrel", "pot" },
    props = { "bBroken", "Broken", "bDestroyed", "Health", "bIsBroken" },
  },
  {
    type = "enemy",
    class_patterns = { "enemy", "monster", "ai_", "creature" },
    props = { "Health", "bDead", "bIsDead", "bAlive" },
  },
  {
    type = "movable",
    class_patterns = { "movableblock", "pushblock", "physicsblock", "carryable" },
    -- Movable puzzle blocks replicate their transform so co-op partners see the
    -- same solution state.
    read = function(actor, UE)
      local p = UE.get_location(actor)
      local r = UE.get_rotation(actor)
      return { pos = p, rot = r }
    end,
    apply = function(actor, props, UE)
      if props.pos then UE.set_location(actor, props.pos) end
      if props.rot then UE.set_rotation(actor, props.rot) end
    end,
  },
}

-- Progression fields. Defaults are conservative: abilities/secret-style flags
-- are safe to pool (monotonic). Coin pooling is OFF by default because the game
-- also increments Coins on pickup; enable only if you want a shared purse and
-- have verified it doesn't double-count (see docs/PROGRESSION.md).
Bindings.progress_fields = {
  { key = "coins", prop = "Coins", kind = "count", share = false },
  -- Example ability/upgrade flags — rename `prop` to match your build via
  -- so.dumpplayer. Left commented until calibrated:
  -- { key = "ability_doublejump", prop = "bHasDoubleJump", kind = "flag", share = true },
  -- { key = "ability_dash",       prop = "bHasDash",       kind = "flag", share = true },
  -- { key = "story_stage",        prop = "StoryStage",     kind = "lww",  share = true },
}

-- Categories are matched case-insensitively; first match wins.
function Bindings.match_category(class_name)
  local lower = class_name:lower()
  for _, cat in ipairs(Bindings.world) do
    for _, pat in ipairs(cat.class_patterns) do
      if lower:find(pat:lower(), 1, true) then
        return cat
      end
    end
  end
  return nil
end

return Bindings