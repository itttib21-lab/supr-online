-- In-game interface: a visible UMG panel (F6 / so.menu) plus console commands,
-- keybinds and on-screen notifications. The panel itself lives in ui/overlay.lua;
-- this module wires the console/keybind surface to the controller.
--
-- Console (open with UE4SS's console key, default ` or F10):
--   so.menu               toggle the visible interface panel (F6)
--   so.host [port]        start hosting
--   so.join <ip> [port]   join a friend's Radmin IP
--   so.leave              leave / stop session
--   so.status             show session status + peers
--   so.chat <text>        send chat to friends
--   so.name <name>        set your display name
--   so.set <key> <value>  change a config value live
--   so.dumpactors [f]     list actor classes (calibration)
--   so.inspect <substr>   dump matching actors' properties
--   so.dumpplayer         dump local player properties
--   so.help               list commands
local Log = require("util.log")
local UE = require("game.ue")
local Discovery = require("game.discovery")

local Menu = {}

local HELP = {
  "so.menu               toggle the visible interface panel (F6)",
  "so.host [port]        start hosting",
  "so.join <ip> [port]   join a friend's Radmin IP (26.x.x.x)",
  "so.leave              leave / stop session",
  "so.status             session status + peers",
  "so.resync             request a fresh full world snapshot",
  "so.chat <text>        send chat",
  "so.name <name>        set display name",
  "so.set <key> <value>  change config live",
  "so.setspawn           set join spawn point to where you stand (host)",
  "so.spawn              teleport yourself to the join spawn point",
  "so.dumpactors [f]     list actor classes",
  "so.inspect <substr>   dump actor properties",
  "so.dumpplayer         dump player properties",
}

-- Shared command dispatcher. `sub` is the subcommand; `args` holds the arguments
-- that follow it. UE4SS passes console parameters WITHOUT the command name, so
-- callers must strip the command token before invoking this.
local function dispatch(controller, sub, args)
  sub = (sub or "help"):lower()
  if sub == "menu" or sub == "ui" then
    if controller.menu then controller.menu() else Log.warn("interface not available") end
  elseif sub == "host" then
    controller.host(tonumber(args[1]))
  elseif sub == "join" then
    local ip = args[1]
    local port = tonumber(args[2])
    if not ip then Log.warn("usage: so.join <ip> [port]") else controller.join(ip, port) end
  elseif sub == "leave" or sub == "stop" then
    controller.leave()
  elseif sub == "status" then
    controller.status()
  elseif sub == "resync" then
    controller.resync()
  elseif sub == "chat" or sub == "say" then
    controller.chat(table.concat(args, " "))
  elseif sub == "name" then
    controller.set_name(table.concat(args, " "))
  elseif sub == "rename" then
    if controller.rename then controller.rename() else Log.warn("rename not available") end
  elseif sub == "set" then
    local rest = {}
    for i = 2, #args do rest[#rest + 1] = args[i] end
    controller.set_config(args[1], table.concat(rest, " "))
  elseif sub == "dumpactors" then
    Discovery.dump_actors(args[1])
  elseif sub == "inspect" then
    Discovery.inspect(args[1])
  elseif sub == "dumpplayer" then
    Discovery.dump_player()
  elseif sub == "setspawn" then
    if controller.setspawn then controller.setspawn() else Log.warn("setspawn not available") end
  elseif sub == "spawn" then
    if controller.spawn then controller.spawn() else Log.warn("spawn not available") end
  else
    Log.info("==== Supraland Online commands ====")
    for _, line in ipairs(HELP) do Log.info("  " .. line) end
  end
end

-- Subcommands exposed both as "so <sub>" and as the documented "so.<sub>".
local SUBCOMMANDS = {
  "menu", "ui", "host", "join", "leave", "stop", "status", "resync",
  "chat", "say", "name", "rename", "set", "setspawn", "spawn",
  "dumpactors", "inspect", "dumpplayer", "help",
}

-- controller: { host, join, leave, status, chat, set_name, set_config, config }
function Menu.register(controller)
  if not _G.RegisterConsoleCommandHandler then
    Log.warn("UE4SS console API unavailable; commands not registered")
    return
  end

  -- Space form: "so host 27015". UE4SS matches the first token exactly and
  -- passes the remaining tokens as parameters (command name excluded), so the
  -- subcommand is params[1] and the arguments start at params[2].
  -- The handler runs on the GAME thread: hop to the async thread (UE.defer)
  -- before doing any work, or blocking game-thread waits would deadlock.
  RegisterConsoleCommandHandler("so", function(_full, params, _ar)
    local args = {}
    for i = 2, #params do args[#args + 1] = params[i] end
    local sub = params[1]
    UE.defer(function() dispatch(controller, sub, args) end)
    return true
  end)

  -- Dotted form: "so.host 27015". UE4SS looks the handler up by the exact first
  -- token, so each documented so.* command needs its own registration; the
  -- parameters here are already just the arguments.
  for _, sub in ipairs(SUBCOMMANDS) do
    RegisterConsoleCommandHandler("so." .. sub, function(_full, params, _ar)
      local args = {}
      for i = 1, #params do args[i] = params[i] end
      UE.defer(function() dispatch(controller, sub, args) end)
      return true
    end)
  end

  -- Keybinds.
  if _G.RegisterKeyBind and _G.Key then
    local kb = controller.config.keybinds or {}
    -- Keybind callbacks fire on UE4SS's WORKER thread while it holds the
    -- action mutex. Doing UE work (or waiting on the game thread) here crashes
    -- or deadlocks — the F7 "fatal error". Hop to the async thread first.
    local function bind(name, fn)
      local key = _G.Key[name]
      if key then
        RegisterKeyBind(key, function() UE.defer(fn) end)
      end
    end
    bind(kb.menu, function() if controller.menu then controller.menu() end end)
    bind(kb.host, function() controller.host() end)
    bind(kb.join, function() controller.join(controller.config.default_host_ip) end)
    bind(kb.leave, function() controller.leave() end)
    bind(kb.status, function() controller.status() end)
    bind(kb.rename, function() if controller.rename then controller.rename() end end)

    -- Nickname typing. These callbacks no-op unless the name editor is open,
    -- so normal gameplay keys are unaffected the rest of the time.
    local function reg(key, fn)
      RegisterKeyBind(key, function() UE.defer(fn) end)
    end
    local function namekey(kind, ch)
      return function() if controller.name_key then controller.name_key(kind, ch) end end
    end
    -- Bind the first UE4SS Key name that exists for a physical key.
    local function bind_any(names, fn)
      for _, n in ipairs(names) do
        local k = _G.Key[n]
        if k then reg(k, fn); return end
      end
    end
    for c = string.byte("A"), string.byte("Z") do
      local ch = string.char(c)
      bind_any({ ch }, namekey("char", ch))
    end
    local digit_names = { [0] = "Zero", [1] = "One", [2] = "Two", [3] = "Three", [4] = "Four",
      [5] = "Five", [6] = "Six", [7] = "Seven", [8] = "Eight", [9] = "Nine" }
    for d = 0, 9 do
      local ch = tostring(d)
      bind_any({ digit_names[d], ch }, namekey("char", ch))
    end
    bind_any({ "SpaceBar", "Space" }, namekey("char", " "))
    bind_any({ "BackSpace", "Backspace" }, namekey("backspace"))
    bind_any({ "Enter", "Return" }, namekey("confirm"))
    bind_any({ "Escape", "Esc" }, namekey("cancel"))
  end

  Log.info("commands + keybinds registered (type 'so.help' or 'so help' in console)")
end

return Menu