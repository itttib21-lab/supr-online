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
-- UE4SS facts that shape this code (verified against v3.0.1 sources):
--   * RegisterKeyBind callbacks run on UE4SS's WORKER thread, console command
--     handlers on the GAME thread, LoopAsync/ExecuteWithDelay callbacks on the
--     ASYNC thread. Calling UFunctions directly from the worker/async thread
--     can crash the game ("Fatal error!") — every UE touch must be marshaled.
--   * ExecuteInGameThread is ASYNCHRONOUS: it queues the closure and returns
--     immediately; the closure runs inside the next ProcessEvent on the game
--     thread (one queued action per ProcessEvent).
--   * Waiting for a queued action is only safe from the ASYNC thread. The
--     worker thread holds the action mutex while a keybind callback runs, and
--     the game thread obviously cannot wait for itself — so keybind/console
--     entry points must first hop to the async thread via UE.defer below.

UE.game_thread_timeout = 1.0   -- seconds; a stalled game thread skips the read
UE._clock = os.clock           -- injectable for tests

-- The Lua coroutine currently executing one of OUR game-thread actions.
-- Hook states are lua_newthread coroutines of the main state, so identity
-- comparison reliably detects nested calls (which must run inline: queuing
-- from inside an action would deadlock, only one action runs per ProcessEvent).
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

-- Fire-and-forget: queue fn on the game thread, never wait. Use for writes
-- and UI where no return value is needed (spawn/apply/notify/overlay).
function UE.post(fn)
  if not UE.available() then return pcall(fn) end
  ExecuteInGameThread(function()
    local ok, err = run_action(fn)
    if not ok then Log.error("game-thread action error:", err) end
  end)
  return true
end

-- Run fn on the game thread and WAIT for its result. Returns ok, result.
-- Safe from the async thread (LoopAsync / ExecuteWithDelay) and inline when
-- already inside one of our game-thread actions. On timeout returns
-- false, "timeout" so callers can fall back instead of hanging.
function UE.on_game_thread(fn)
  if not UE.available() then return pcall(fn) end
  if UE.in_game_action() then return pcall(fn) end
  local done = false
  local ok, res
  ExecuteInGameThread(function()
    ok, res = run_action(fn)
    done = true
  end)
  local start = UE._clock()
  while not done do
    if UE._clock() - start >= UE.game_thread_timeout then
      Log.warn("game thread busy; action skipped (timeout)")
      return false, "timeout"
    end
  end
  return ok, res
end

-- Hop to UE4SS's async thread before doing any real work. Keybind callbacks
-- (worker thread) and console handlers (game thread) MUST go through this:
-- it releases the input hook / console frame immediately and serializes the
-- work with the LoopAsync pump, where blocking on_game_thread waits are safe.
-- Headless (tests / plain Lua): run inline.
function UE.defer(fn)
  if _G.ExecuteWithDelay then
    ExecuteWithDelay(1, function()
      local ok, err = pcall(fn)
      if not ok then Log.error("deferred action error:", err) end
    end)
  else
    local ok, err = pcall(fn)
    if not ok then Log.error("deferred action error:", err) end
  end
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

function UE.player_pawn()
  local h = UE.helpers()
  if h and h.GetPlayer then
    local ok, p = pcall(h.GetPlayer)
    if ok and UE.is_valid(p) then return p end
  end
  local pc = UE.player_controller()
  if pc then
    local ok, p = pcall(function() return pc:K2_GetPawn() end)
    if ok and UE.is_valid(p) then return p end
    local ok2, p2 = pcall(function() return pc.Pawn end)
    if ok2 and UE.is_valid(p2) then return p2 end
  end
  return nil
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

-- Enumerate all actors via GameplayStatics.GetAllActorsOfClass(AActor). Returns
-- a plain Lua list of valid actor userdata. Guarded; returns {} on any failure.
function UE.all_actors()
  local out = {}
  local gs = UE.gameplay_statics()
  local ctx = UE.player_pawn() or UE.player_controller()
  if not gs or not ctx then return out end
  local ok, actor_class = pcall(function() return StaticFindObject("/Script/Engine.Actor") end)
  if not ok or not actor_class then return out end
  local ok2, arr = pcall(function() return gs:GetAllActorsOfClass(ctx, actor_class) end)
  if not ok2 or not arr then return out end
  -- TArray iteration differs across UE4SS versions; try ForEach then numeric.
  local collected = false
  pcall(function()
    arr:ForEach(function(_i, elem)
      local a = elem.get and elem:get() or elem
      if UE.is_valid(a) then out[#out + 1] = a end
    end)
    collected = true
  end)
  if not collected then
    pcall(function()
      local n = arr:GetArrayNum()
      for i = 1, n do
        local a = arr[i]
        if a and a.get then a = a:get() end
        if UE.is_valid(a) then out[#out + 1] = a end
      end
    end)
  end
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