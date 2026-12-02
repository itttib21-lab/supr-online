-- Game-thread marshaling (v0.7.2). UE4SS 3.0.1 shares ONE global Lua state
-- across its worker / async / game threads and does NOT serialize Lua between
-- them, so running Lua on the async thread concurrently with the game thread
-- crashes the game. The safe model: ALL mod logic runs on the game thread;
-- the async thread is only a timer that posts work. These tests pin that:
--   * UE.on_game_thread / UE.post run INLINE inside one of our game actions,
--   * outside an action they queue fire-and-forget (never busy-wait),
--   * UE.defer posts entry-point work to the game thread,
--   * menu keybinds / console commands defer instead of running inline.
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

H.test("on_game_thread returns the action result (sync executor)", function()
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

H.test("on_game_thread outside an action defers WITHOUT blocking", function()
  local s = save_globals()
  _G.RegisterKeyBind = function() end
  _G.ExecuteInGameThread = function(_fn) end   -- async: never runs here
  -- Must return immediately (no busy-wait that would race the game thread).
  local ok, err = UE.on_game_thread(function() return "never" end)
  restore_globals(s)
  H.eq(ok, false)
  H.eq(err, "deferred")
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

H.test("post runs inline inside a game action (no extra queue)", function()
  local s = save_globals()
  local queued = 0
  _G.RegisterKeyBind = function() end
  _G.ExecuteInGameThread = function(fn) queued = queued + 1; fn() end
  local ran = false
  UE.post(function()
    UE.post(function() ran = true end)   -- nested: inline, not re-queued
  end)
  restore_globals(s)
  H.eq(ran, true)
  H.eq(queued, 1)
end)

H.test("post swallows action errors", function()
  local s = save_globals()
  install_sync_game_thread()
  local ok = pcall(function() UE.post(function() error("boom") end) end)
  restore_globals(s)
  H.eq(ok, true)   -- error logged, not propagated
end)

H.test("defer hops to the game thread via ExecuteInGameThread", function()
  local s = save_globals()
  local queued = {}
  _G.RegisterKeyBind = function() end
  _G.ExecuteInGameThread = function(fn) queued[#queued + 1] = fn end
  local ran = false
  UE.defer(function() ran = true end)
  H.eq(ran, false)          -- not run on the calling thread
  H.eq(#queued, 1)
  queued[1]()             -- game thread picks it up
  restore_globals(s)
  H.eq(ran, true)
end)

H.test("defer runs inline when headless", function()
  local s = save_globals()
  _G.RegisterKeyBind = nil
  _G.ExecuteInGameThread = nil
  local ran = false
  UE.defer(function() ran = true end)
  restore_globals(s)
  H.eq(ran, true)
end)

H.test("defer survives errors in the action", function()
  local s = save_globals()
  _G.RegisterKeyBind = nil
  _G.ExecuteInGameThread = nil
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
  local keybinds, queued = {}, {}
  _G.RegisterKeyBind = function(key, fn) keybinds[key] = fn end
  _G.RegisterConsoleCommandHandler = function() end
  _G.ExecuteInGameThread = function(fn) queued[#queued + 1] = fn end
  _G.Key = { F7 = 118 }
  local hosted = false
  local c = stub_controller()
  c.host = function() hosted = true end
  Menu.register(c)
  H.eq(type(keybinds[118]), "function")
  keybinds[118]()                -- simulate the worker-thread keybind callback
  H.eq(hosted, false)            -- must NOT touch UE on the worker thread
  H.eq(#queued, 1)
  queued[1]()                  -- game thread runs the real work
  restore_globals(s)
  H.eq(hosted, true)
end)

H.test("console 'so host' defers dispatch", function()
  local s = save_globals()
  local handlers, queued = {}, {}
  _G.RegisterKeyBind = function() end
  _G.RegisterConsoleCommandHandler = function(name, fn) handlers[name] = fn end
  _G.ExecuteInGameThread = function(fn) queued[#queued + 1] = fn end
  _G.Key = {}
  local hosted, got_port = false, nil
  local c = stub_controller()
  c.host = function(port) hosted = true; got_port = port end
  Menu.register(c)
  -- Space form: params exclude the command name -> { "host", "27015" }.
  handlers["so"](nil, { "host", "27015" }, nil)
  H.eq(hosted, false)
  H.eq(#queued, 1)
  queued[1]()
  H.eq(hosted, true)
  H.eq(got_port, 27015)
  -- Dotted form: params are just the arguments -> { "27016" }.
  queued = {}
  handlers["so.host"](nil, { "27016" }, nil)
  H.eq(#queued, 1)
  queued[1]()
  restore_globals(s)
  H.eq(got_port, 27016)
end)
