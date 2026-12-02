-- Safe wrappers around the UE4SS Lua API.
--
-- Every game touch is guarded: UE4SS returns *invalid* objects (never nil), a
-- bad UFunction call can crash the process, and most helpers must run on the
-- game thread. These helpers centralize the defensive patterns so the adapter
-- stays readable. This module is only used in-game; tests use the mock adapter.
local Log = require("util.log")

local UE = {}

-- True when running inside UE4SS (globals injected). Lets main.lua degrade
-- gracefully if loaded in a plain Lua interpreter.
function UE.available()
  return _G.RegisterKeyBind ~= nil and _G.ExecuteInGameThread ~= nil
end

function UE.helpers()
  local ok, h = pcall(require, "UEHelpers")
  if ok then return h end
  return nil
end

function UE.is_valid(o)
  if o == nil then return false end
  local ok, v = pcall(function() return o:IsValid() end)
  return ok and v == true
end

-- ---- game-thread marshaling (UE4SS 3.0.1 semantics) ----
-- UE4SS facts that shape this code (verified against the v3.0.1 sources):
--   * RegisterKeyBind callbacks run on UE4SS's WORKER thread, console handlers
--     on the GAME thread, LoopAsync/ExecuteWithDelay callbacks on the ASYNC
--     thread. All of these coroutines share ONE global Lua state, and UE4SS
--     does NOT serialize Lua execution between the async and game threads.
--   * ExecuteInGameThread is ASYNCHRONOUS: it queues a closure that runs inside
--     the next ProcessEvent on the game thread.
--
-- Consequence: running Lua on the async thread *at the same time* as the game
-- thread races the shared Lua state (GC / string table) and crashes the game
-- ("Fatal error!"). A busy-wait on the async thread is therefore forbidden —
-- it keeps the async VM spinning while the game thread also runs Lua.
--
-- The safe model used here: ALL mod logic (UE reads/writes, the pump, file I/O)
-- runs on the GAME thread inside ExecuteInGameThread actions. The async thread
-- (LoopAsync) is only a timer that posts work to the game thread and does
-- almost no Lua itself. Keybind/console entry points likewise just post.
--
-- Nested calls inside one of our actions run INLINE (detected by Lua coroutine
-- identity), so a whole pump tick executes synchronously on the game thread
-- with no queuing, no waiting and no races.

-- The Lua coroutine currently executing one of OUR game-thread actions.
local action_co = nil

local function run_action(fn)
  local prev = action_co
  action_co = coroutine.running()
  local ok, res = pcall(fn)
  action_co = prev
  return ok, res
end

function UE.in_game_action()
  return action_co ~= nil and coroutine.running() == action_co
end

-- Run fn on the game thread. Inline if we are already inside one of our
-- actions (or headless); otherwise queue it (fire-and-forget) and return.
-- Used for writes / UI / the pump body where no synchronous result is needed.
function UE.post(fn)
  if not UE.available() then return pcall(fn) end
  if UE.in_game_action() then return pcall(fn) end
  ExecuteInGameThread(function()
    local ok, err = run_action(fn)
    if not ok then Log.error("game-thread action error:", err) end
  end)
  return true
end

-- Run fn on the game thread and return ok, result. Inside one of our actions
-- (the normal case: the pump / host start run as actions) this is INLINE and
-- synchronous. If somehow called outside an action it queues fire-and-forget
-- and returns false,"deferred" — callers then fall back instead of blocking.
-- With a synchronous executor (unit tests) the result is available immediately.
function UE.on_game_thread(fn)
  if not UE.available() then return pcall(fn) end
  if UE.in_game_action() then return pcall(fn) end
  local ok, res
  ExecuteInGameThread(function()
    ok, res = run_action(fn)
  end)
  if ok == nil then return false, "deferred" end
  return ok, res
end

-- Entry-point hop: keybind (worker thread) / console (game thread) callbacks
-- call this to run the real work as a game-thread action. It only queues, so
-- the calling thread is released immediately and never runs mod logic itself.
-- Headless (tests / plain Lua): run inline.
function UE.defer(fn)
  return UE.post(fn)
end

function UE.player_controller()
  local h = UE.helpers()
  if h and h.GetPlayerController then
    local ok, pc = pcall(h.GetPlayerController)
    if ok and UE.is_valid(pc) then return pc end
  end
  local ok, pc = pcall(function() return FindFirstOf("PlayerController") end)
  if ok and UE.is_valid(pc) then return pc end
  return nil
end

-- The local pawn is looked up several times per pump tick (transform, vitals,
-- progression, nametag billboards). Cache it briefly to avoid repeated
-- FindFirstOf / GetPlayer searches; IsValid still guards against a stale pawn
-- (respawn / level change forces a refresh).
local pawn_cache, pawn_cache_t = nil, 0
local function perf_now()
  local ok, s = pcall(require, "socket")
  if ok and s.gettime then return s.gettime() end
  return os.clock()
end

function UE.player_pawn()
  local t = perf_now()
  if pawn_cache and (t - pawn_cache_t) < 0.5 and UE.is_valid(pawn_cache) then
    return pawn_cache
  end
  local p
  local h = UE.helpers()
  if h and h.GetPlayer then
    local ok, r = pcall(h.GetPlayer)
    if ok and UE.is_valid(r) then p = r end
  end
  if not p then
    local pc = UE.player_controller()
    if pc then
      local ok, r = pcall(function() return pc:K2_GetPawn() end)
      if ok and UE.is_valid(r) then p = r end
      if not p then
        local ok2, r2 = pcall(function() return pc.Pawn end)
        if ok2 and UE.is_valid(r2) then p = r2 end
      end
    end
  end
  pawn_cache, pawn_cache_t = p, t
  return p
end

function UE.get_location(actor)
  local ok, v = pcall(function() return actor:K2_GetActorLocation() end)
  if ok and v then return { x = v.X, y = v.Y, z = v.Z } end
  return nil
end

function UE.get_rotation(actor)
  local ok, v = pcall(function() return actor:K2_GetActorRotation() end)
  if ok and v then return { pitch = v.Pitch, yaw = v.Yaw, roll = v.Roll } end
  return nil
end

function UE.get_velocity(actor)
  local ok, v = pcall(function() return actor:GetVelocity() end)
  if ok and v then return { x = v.X, y = v.Y, z = v.Z } end
  return { x = 0, y = 0, z = 0 }
end

function UE.set_location(actor, pos)
  return pcall(function()
    actor:K2_SetActorLocation({ X = pos.x, Y = pos.y, Z = pos.z }, false, {}, false)
  end)
end

function UE.set_rotation(actor, rot)
  return pcall(function()
    actor:K2_SetActorRotation({ Pitch = rot.pitch or 0, Yaw = rot.yaw or 0, Roll = rot.roll or 0 }, false)
  end)
end

-- Teleport the local player pawn to a world position (join-at-start). Uses
-- bTeleport=true so physics treats it as an instant move (no sweep/interp), and
-- zeroes velocity so the player does not keep drifting after the jump. A small
-- +Z lift avoids spawning embedded in the floor. Guarded; returns success.
function UE.teleport_local(pos)
  if not pos then return false end
  local pawn = UE.player_pawn()
  if not pawn then return false end
  local ok = pcall(function()
    pawn:K2_SetActorLocation({ X = pos.x, Y = pos.y, Z = pos.z + 20 }, false, {}, true)
  end)
  pcall(function()
    local mc = pawn.CharacterMovement or pawn.MovementComponent
    if mc then mc:StopMovementImmediately() end
  end)
  return ok and true or false
end

function UE.full_name(o)
  local ok, n = pcall(function() return o:GetFullName() end)
  if ok and n then return n end
  return nil
end

function UE.class_name(o)
  local ok, n = pcall(function() return o:GetClass():GetFName():ToString() end)
  if ok and n then return n end
  local ok2, n2 = pcall(function() return o:GetClass():GetName() end)
  if ok2 and n2 then return n2 end
  return "?"
end

-- GameplayStatics CDO (for spawning / console commands).
function UE.gameplay_statics()
  local ok, gs = pcall(function() return StaticFindObject("/Script/Engine.Default__GameplayStatics") end)
  if ok and UE.is_valid(gs) then return gs end
  return nil
end

function UE.kismet_system()
  local ok, ks = pcall(function() return StaticFindObject("/Script/Engine.Default__KismetSystemLibrary") end)
  if ok and UE.is_valid(ks) then return ks end
  return nil
end

-- Enumerate all actors. Returns a plain Lua list of valid actor userdata.
-- Primary path: FindAllOf("Actor") — UE4SS-native, returns a numerically indexed
-- Lua table of ALL instances including Blueprint subclasses (per UE4SS docs).
-- This avoids GameplayStatics.GetAllActorsOfClass + TArray iteration, whose
-- out-array handling could read invalid memory and crash ("Fatal error!") on
-- some builds. GetAllActorsOfClass is kept only as a guarded fallback.
function UE.all_actors()
  local out = {}
  local ok, arr = pcall(function() return FindAllOf("Actor") end)
  if ok then
    -- FindAllOf ran: trust its result. It returns a 1-indexed table of all
    -- instances, or nil when there are none (e.g. not in a loaded world). A nil
    -- here means "no actors", NOT "call failed" — so do NOT fall through to the
    -- crash-prone GetAllActorsOfClass path in that case.
    if type(arr) == "table" then
      for _, a in ipairs(arr) do
        if UE.is_valid(a) then out[#out + 1] = a end
      end
    end
    return out
  end
  -- Last resort ONLY if FindAllOf is unavailable on this build: guarded
  -- GameplayStatics.GetAllActorsOfClass with numeric (no ForEach) iteration.
  local gs = UE.gameplay_statics()
  local ctx = UE.player_pawn() or UE.player_controller()
  if not gs or not ctx then return out end
  local okc, actor_class = pcall(function() return StaticFindObject("/Script/Engine.Actor") end)
  if not okc or not actor_class then return out end
  local ok2, arr2 = pcall(function() return gs:GetAllActorsOfClass(ctx, actor_class) end)
  if not ok2 or not arr2 then return out end
  pcall(function()
    local n = arr2:GetArrayNum()
    for i = 1, n do
      local a = arr2[i]
      if a and a.get then a = a:get() end
      if UE.is_valid(a) then out[#out + 1] = a end
    end
  end)
  return out
end

-- Spawn a proxy actor of `class` at a transform. Best-effort; returns actor|nil.
function UE.spawn_actor(class, pos, rot)
  local gs = UE.gameplay_statics()
  local ctx = UE.player_pawn() or UE.player_controller()
  if not gs or not ctx or not class then return nil end
  local xform = {
    Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
    Translation = { X = pos.x, Y = pos.y, Z = pos.z },
    Scale3D = { X = 1, Y = 1, Z = 1 },
  }
  local ok, actor = pcall(function()
    -- ESpawnActorCollisionHandlingMethod.AlwaysSpawn = 2 (numeric avoids enum dependency)
    local a = gs:BeginDeferredActorSpawnFromClass(ctx, class, xform, 2)
    if a then
      local fin = gs:FinishSpawningActor(a, xform)
      return fin or a
    end
    return nil
  end)
  if ok and UE.is_valid(actor) then return actor end
  return nil
end

function UE.destroy_actor(actor)
  if not UE.is_valid(actor) then return end
  pcall(function() actor:K2_DestroyActor() end)
end

function UE.console(cmd)
  local ks = UE.kismet_system()
  local pc = UE.player_controller()
  if ks and pc then
    pcall(function() ks:ExecuteConsoleCommand(pc, cmd, nil) end)
  end
end

-- Current level name (lowercased, PIE prefix stripped) or nil. Works in the
-- main menu too (the menu has its own PlayerController as world context).
function UE.level_name()
  local gs = UE.gameplay_statics()
  local ctx = UE.player_controller() or UE.player_pawn()
  if not gs or not ctx then return nil end
  local ok, name = pcall(function() return gs:GetCurrentLevelName(ctx, true) end)
  if not ok or name == nil then return nil end
  if type(name) ~= "string" then
    local ok2, s = pcall(function() return name:ToString() end)
    if ok2 and type(s) == "string" then name = s else return nil end
  end
  name = name:gsub("^UEDPIE_%d+_", "")
  return name:lower()
end

-- Open a level by short name via the console 'open' command (works from the
-- main menu; a wrong name just fails the travel and keeps the current level).
-- Falls back to GameplayStatics:OpenLevel. Game thread only.
function UE.open_level(map)
  if not map or map == "" then return false end
  local ctx = UE.player_controller() or UE.player_pawn()
  if not ctx then return false end
  local ks = UE.kismet_system()
  if ks then
    local ok = pcall(function() ks:ExecuteConsoleCommand(ctx, "open " .. map, nil) end)
    if ok then return true end
  end
  local gs = UE.gameplay_statics()
  if gs then
    local ok = pcall(function() gs:OpenLevel(ctx, map, true, "") end)
    return ok and true or false
  end
  return false
end

-- Read a property defensively; returns nil if absent/unreadable.
function UE.read_prop(obj, name)
  local ok, v = pcall(function() return obj[name] end)
  if ok then return v end
  return nil
end

function UE.write_prop(obj, name, value)
  return pcall(function() obj[name] = value end)
end

return UE