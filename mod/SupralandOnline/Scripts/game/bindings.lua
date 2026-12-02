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
--   event_on = { props={...}|prop="X", value=V, event="name" }
--                                      fire a one-shot event when a watched prop
--                                      transitions to V (cutscene / secret reveal)
--   progress_member_key = "secrets"    also pool the actor id into this grow-only
--                                      progression set when event_on fires
--
-- Bindings.events[name] = function(data, UE)  -- client-side one-shot handlers
-- Bindings.detect_event(cat, prev, new)       -- pure transition detector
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
  -- Secret passages / hidden walls / false floors / illusion doors. Listed FIRST
  -- so "secretdoor"/"hiddendoor" match here rather than the generic door category.
  -- Reveal/open state syncs both ways; a reveal also fires a one-shot event and
  -- pools the discovery into shared progression (grow-only set, key "secrets").
  {
    type = "secret",
    class_patterns = { "secret", "hidden", "passage", "falsewall", "fakefloor", "illusion", "reveal", "camouflage", "hiddendoor" },
    props = { "bRevealed", "Revealed", "bDiscovered", "Discovered", "bOpen", "Open", "bHidden", "Hidden", "bActive", "Active" },
    event_on = { props = { "bRevealed", "Revealed", "bDiscovered", "Discovered", "bOpen", "Open" }, value = true, event = "secret_revealed" },
    progress_member_key = "secrets",
  },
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
    -- NOTE: bare "trigger" was removed — it matched every engine TriggerVolume/
    -- TriggerBox (hundreds per level), flooding the sync set. Add a specific
    -- pattern (e.g. "puzzletrigger") via calibration if your build needs it.
    class_patterns = { "switch", "lever", "button", "pressureplate" },
    props = { "bOn", "On", "bActive", "Active", "bPressed", "Pressed", "bEnabled" },
  },
  {
    type = "breakable",
    -- NOTE: bare "pot" was removed — as a substring it matched "SpotLight"
    -- (s-pot-light), so every light became a "breakable". Use "claypot" /
    -- "breakablepot" via calibration for actual pots.
    class_patterns = { "breakable", "destructible", "crate", "barrel" },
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
    -- NOTE: bare "platform"/"lift" removed — they matched static mesh platforms
    -- and unrelated actors, turning them into host-simulated dynamics (sampled
    -- every tick). Keep specific moving-platform patterns; calibrate as needed.
    class_patterns = { "elevator", "movingplatform", "moving_platform" },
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
  -- Cutscenes / cinematics / level sequences. Play state syncs; starting playback
  -- fires a one-shot "cutscene" event so clients can react (notify or, once
  -- calibrated, play the same sequence via Bindings.events.cutscene).
  {
    type = "sequence",
    class_patterns = { "levelsequence", "cutscene", "cinematic", "sequenceactor", "matinee" },
    props = { "bPlayed", "bFinished", "bActive", "IsPlaying", "bPlaying", "bPaused" },
    event_on = { props = { "bActive", "IsPlaying", "bPlaying", "Active" }, value = true, event = "cutscene" },
  },
}

-- One-shot event handlers (host broadcasts, every client runs these). Override
-- to actually play game content once calibrated, e.g.:
--   Bindings.events.cutscene = function(data, UE)
--     -- find the sequence actor by data.id and call its Play UFunction
--   end
-- By default the adapter surfaces cutscene / secret events as notifications.
Bindings.events = {}

-- Data-driven one-shot trigger: returns the event name when a watched prop
-- transitions to `value` (prev ~= value, new == value), else nil. Pure/testable.
function Bindings.detect_event(cat, prev, new)
  local eo = cat and cat.event_on
  if not eo then return nil end
  local names = eo.props or { eo.prop }
  for _, n in ipairs(names) do
    if n and (new or {})[n] == eo.value and (prev or {})[n] ~= eo.value then
      return eo.event
    end
  end
  return nil
end

-- Types the host simulates and streams as dynamic transforms. A category is
-- dynamic when its `dynamic` flag is set (see above). `dynamic_only` categories
-- are excluded from the discrete world channel (transform-only).

-- Progression fields. Defaults are conservative: abilities/secret-style flags
-- are safe to pool (monotonic). Coin pooling is OFF by default because the game
-- also increments Coins on pickup; enable only if you want a shared purse and
-- have verified it doesn't double-count (see docs/PROGRESSION.md).
Bindings.progress_fields = {
  { key = "coins", prop = "Coins", kind = "count", share = false },
  -- Discovered secret passages pool as a grow-only set (members added by the
  -- adapter when a "secret" actor reveals). Monotonic + safe to share.
  { key = "secrets", prop = nil, kind = "gset", share = false },
  -- Story / cutscene stage syncs last-writer-wins. share=false keeps the game's
  -- own story logic untouched; set share=true only after verifying write-back.
  { key = "story_stage", prop = "StoryStage", kind = "lww", share = false },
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

-- Categories are matched case-insensitively; first match wins. Memoized per
-- class-name string: a level has hundreds of actors sharing a few class names,
-- so caching the result avoids re-running the pattern scan for every actor
-- during a world walk (a major game-thread cost when hosting).
local match_cache = {}

function Bindings.match_category(class_name)
  local hit = match_cache[class_name]
  if hit ~= nil then return hit or nil end
  local lower = class_name:lower()
  local found = nil
  for _, cat in ipairs(Bindings.world) do
    for _, pat in ipairs(cat.class_patterns) do
      if lower:find(pat:lower(), 1, true) then found = cat; break end
    end
    if found then break end
  end
  match_cache[class_name] = found or false
  return found
end

-- Clear the memo after editing Bindings.world for calibration.
function Bindings.reset_match_cache() match_cache = {} end

return Bindings