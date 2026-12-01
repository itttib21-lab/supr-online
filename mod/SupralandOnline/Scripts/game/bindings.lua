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
    class_patterns = { "enemy", "monster", "ai_", "creature", "spider", "bot_" },
    props = { "Health", "bDead", "bIsDead", "bAlive" },
    -- Enemies are host-simulated: discrete state (health/death) goes through the
    -- world channel; position/movement streams through the dynamic channel.
    dynamic = true,
  },
  {
    type = "movable",
    class_patterns = { "movableblock", "pushblock", "physicsblock", "carryable", "pushable", "physicscube" },
    -- Physics puzzle blocks are host-simulated; their transform streams through
    -- the dynamic channel (dynamic_only skips the discrete world channel).
    dynamic = true,
    dynamic_only = true,
  },
  {
    type = "elevator",
    class_patterns = { "elevator", "lift", "movingplatform", "platform" },
    props = { "bActive", "Active", "bMoving", "TargetFloor", "Floor" },
    dynamic = true,
  },
  {
    type = "key",
    class_patterns = { "keypickup", "keyitem", "keys_" },
    props = { "bCollected", "Collected", "bPickedUp" },
    on_remove = "hide",
  },
  {
    type = "checkpoint",
    class_patterns = { "checkpoint", "respawnpoint", "savepoint" },
    props = { "bActive", "Active", "bReached" },
  },
}

-- Types the host simulates and streams as dynamic transforms. A category is
-- dynamic when its `dynamic` flag is set (see above). `dynamic_only` categories
-- are excluded from the discrete world channel (transform-only).

-- Progression fields. Defaults are conservative: abilities/secret-style flags
-- are safe to pool (monotonic). Coin pooling is OFF by default because the game
-- also increments Coins on pickup; enable only if you want a shared purse and
-- have verified it doesn't double-count (see docs/PROGRESSION.md).
Bindings.progress_fields = {
  { key = "coins", prop = "Coins", kind = "count", share = false },
  -- Ability/upgrade flags are monotonic and SAFE to pool (share=true). Rename
  -- `prop` to match your build via so.dumpplayer, then uncomment. Supraland's
  -- upgrade names vary; these are common candidates:
  -- { key = "ability_doublejump", prop = "bHasDoubleJump",  kind = "flag", share = true },
  -- { key = "ability_triplejump", prop = "bHasTripleJump",  kind = "flag", share = true },
  -- { key = "ability_dash",       prop = "bHasDash",        kind = "flag", share = true },
  -- { key = "ability_sword",      prop = "bHasSword",       kind = "flag", share = true },
  -- { key = "ability_gun",        prop = "bHasGun",         kind = "flag", share = true },
  -- { key = "ability_magnet",     prop = "bHasMagnet",      kind = "flag", share = true },
  -- { key = "story_stage",        prop = "StoryStage",      kind = "lww",  share = true },
  -- Secrets / unique discoveries pool as a grow-only set (use op="member"):
  -- { key = "secrets", prop = nil, kind = "gset", share = false },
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