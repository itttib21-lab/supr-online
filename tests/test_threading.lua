-- Game-thread marshaling (v0.7.1). UE4SS 3.0.1 runs keybind callbacks on its
-- worker thread, console handlers on the game thread, and LoopAsync /
-- ExecuteWithDelay on the async thread; ExecuteInGameThread is asynchronous.
-- These tests pin the contract that fixes the F7 "fatal error":
--   * UE.on_game_thread waits for a result (and runs inline when nested),
--   * UE.post is fire-and-forget,
--   * UE.defer hops to the async thread before any work,
--   * menu keybinds/console commands defer instead of running inline.
local H = require("harness")
local UE = require("game.ue")
local Menu = require("ui.menu")

local GLOBALS = { "RegisterKeyBind", "ExecuteInGameThread", "ExecuteWithDelay",
                  "RegisterConsoleCommandHandler", "Key" }

local function save_globals()
  local s = {}
  for _, n in ipairs(GLOBALS) do s[n] = _G[n] end
  return s
end
local function restore_globals(s)
  for _, n in ipairs(GLOBALS) do _G[n] = s[n] end
end

-- A "game thread" that processes queued actions immediately (synchronous fake).
local function install_sync_game_thread()
  _G.RegisterKeyBind = function() end
  _G.ExecuteInGameThread = function(fn) fn() end
end

H.test("on_game_thread returns the action result", function()
  local s = save_globals()
  install_sync_game_thread()
  local ok, res = UE.on_game_thread(function() return 7 * 6 end)
  restore_globals(s)
  H.eq(ok, true)
  H.eq(res, 42)
end)

H.test("nested on_game_thread runs inline (single queue entry)", function()
  local s = save_globals()
  local queued = 0
  _G.RegisterKeyBind = function() end
  _G.ExecuteInGameThread = function(fn) queued = queued + 1; fn() end
  local ok, res = UE.on_game_thread(function()
    local ok2, inner = UE.on_game_thread(function() return "inner" end)
    H.eq(ok2, true)
    return inner
  end)
  restore_globals(s)
  H.eq(ok, true)
  H.eq(res, "inner")
  H.eq(queued, 1)   -- the nested call did NOT re-queue
end)

H.test("on_game_thread times out safely when the game thread stalls", function()
  local s = save_globals()
  _G.RegisterKeyBind = function() end
  _G.ExecuteInGameThread = function(_fn) end   -- never runs the action
  local saved_clock, saved_timeout = UE._clock, UE.game_thread_timeout
  local t = 0
  UE._clock = function() t = t + 1; return t end
  UE.game_thread_timeout = 0.5
  local ok, err = UE.on_game_thread(function() return "never" end)
  UE._clock, UE.game_thread_timeout = saved_clock, saved_timeout
  restore_globals(s)
  H.eq(ok, false)
  H.eq(err, "timeout")
end)

H.test("post is fire-and-forget and runs the action", function()
  local s = save_globals()
  install_sync_game_thread()
  local ran = false
  local ret = UE.post(function() ran = true end)
  restore_globals(s)
  H.eq(ran, true)
  H.eq(ret, true)
end)

H.test("post swallows action errors", function()
  local s = save_globals()
  install_sync_game_thread()
  local ok = pcall(function() UE.post(function() error("boom") end) end)
  restore_globals(s)
  H.eq(ok, true)   -- error logged, not propagated
end)

H.test("defer hops to the async thread via ExecuteWithDelay", function()
  local s = save_globals()
  local deferred = {}
  _G.ExecuteWithDelay = function(ms, fn) deferred[#deferred + 1] = { ms = ms, fn = fn } end
  local ran = false
  UE.defer(function() ran = true end)
  H.eq(ran, false)          -- not run on the calling thread
  H.eq(#deferred, 1)
  deferred[1].fn()               -- async thread picks it up
  restore_globals(s)
  H.eq(ran, true)
end)

H.test("defer runs inline when ExecuteWithDelay is absent (headless)", function()
  local s = save_globals()
  _G.ExecuteWithDelay = nil
  local ran = false
  UE.defer(function() ran = true end)
  restore_globals(s)
  H.eq(ran, true)
end)

H.test("defer survives errors in the deferred action", function()
  local s = save_globals()
  _G.ExecuteWithDelay = nil
  local ok = pcall(function() UE.defer(function() error("boom") end) end)
  restore_globals(s)
  H.eq(ok, true)
end)

-- Minimal controller stub for Menu.register.
local function stub_controller()
  return {
    config = { default_host_ip = "26.0.0.1", keybinds = { host = "F7" } },
    host = function() end, join = function() end, leave = function() end,
    status = function() end,
  }
end

H.test("F7 keybind defers host instead of running it inline", function()
  local s = save_globals()
  local keybinds, deferred = {}, {}
  _G.RegisterKeyBind = function(key, fn) keybinds[key] = fn end
  _G.RegisterConsoleCommandHandler = function() end
  _G.ExecuteWithDelay = function(_ms, fn) deferred[#deferred + 1] = fn end
  _G.Key = { F7 = 118 }
  local hosted = false
  local c = stub_controller()
  c.host = function() hosted = true end
  Menu.register(c)
  H.eq(type(keybinds[118]), "function")
  keybinds[118]()                -- simulate the worker-thread keybind callback
  H.eq(hosted, false)     -- must NOT touch UE on the worker thread
  H.eq(#deferred, 1)
  deferred[1]()                -- async thread runs the real work
  restore_globals(s)
  H.eq(hosted, true)
end)

H.test("console 'so host' defers dispatch", function()
  local s = save_globals()
  local handlers, deferred = {}, {}
  _G.RegisterKeyBind = function() end
  _G.RegisterConsoleCommandHandler = function(name, fn) handlers[name] = fn end
  _G.ExecuteWithDelay = function(_ms, fn) deferred[#deferred + 1] = fn end
  _G.Key = {}
  local hosted, got_port = false, nil
  local c = stub_controller()
  c.host = function(port) hosted = true; got_port = port end
  Menu.register(c)
  -- Space form: params exclude the command name -> { "host", "27015" }.
  handlers["so"](nil, { "host", "27015" }, nil)
  H.eq(hosted, false)
  H.eq(#deferred, 1)
  deferred[1]()
  H.eq(hosted, true)
  H.eq(got_port, 27015)
  -- Dotted form: params are just the arguments -> { "27016" }.
  deferred = {}
  _G.ExecuteWithDelay = function(_ms, fn) deferred[#deferred + 1] = fn end
  handlers["so.host"](nil, { "27016" }, nil)
  H.eq(#deferred, 1)
  deferred[1]()
  restore_globals(s)
  H.eq(got_port, 27016)
end)
