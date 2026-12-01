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
  "so.dumpactors [f]     list actor classes",
  "so.inspect <substr>   dump actor properties",
  "so.dumpplayer         dump player properties",
}

local function join_args(parts, from)
  local out = {}
  for i = from, #parts do out[#out + 1] = parts[i] end
  return table.concat(out, " ")
end

-- controller: { host, join, leave, status, chat, set_name, set_config, config }
function Menu.register(controller)
  if not _G.RegisterConsoleCommandHandler then
    Log.warn("UE4SS console API unavailable; commands not registered")
    return
  end

  RegisterConsoleCommandHandler("so", function(_cmd, parts, _ar)
    local sub = (parts[2] or "help"):lower()
    if sub == "menu" or sub == "ui" then
      if controller.menu then controller.menu() else Log.warn("interface not available") end
    elseif sub == "host" then
      controller.host(tonumber(parts[3]))
    elseif sub == "join" then
      local ip = parts[3]
      local port = tonumber(parts[4])
      if not ip then Log.warn("usage: so.join <ip> [port]") else controller.join(ip, port) end
    elseif sub == "leave" or sub == "stop" then
      controller.leave()
    elseif sub == "status" then
      controller.status()
    elseif sub == "resync" then
      controller.resync()
    elseif sub == "chat" or sub == "say" then
      controller.chat(join_args(parts, 3))
    elseif sub == "name" then
      controller.set_name(join_args(parts, 3))
    elseif sub == "set" then
      controller.set_config(parts[3], join_args(parts, 4))
    elseif sub == "dumpactors" then
      Discovery.dump_actors(parts[3])
    elseif sub == "inspect" then
      Discovery.inspect(parts[3])
    elseif sub == "dumpplayer" then
      Discovery.dump_player()
    else
      Log.info("==== Supraland Online commands ====")
      for _, line in ipairs(HELP) do Log.info("  " .. line) end
    end
    return true
  end)

  -- Keybinds.
  if _G.RegisterKeyBind and _G.Key then
    local kb = controller.config.keybinds or {}
    local function bind(name, fn)
      local key = _G.Key[name]
      if key then
        RegisterKeyBind(key, function()
          local ok, err = pcall(fn)
          if not ok then Log.error("keybind error:", err) end
        end)
      end
    end
    bind(kb.menu, function() if controller.menu then controller.menu() end end)
    bind(kb.host, function() controller.host() end)
    bind(kb.join, function() controller.join(controller.config.default_host_ip) end)
    bind(kb.leave, function() controller.leave() end)
    bind(kb.status, function() controller.status() end)
  end

  Log.info("commands + keybinds registered (type 'so.help' in console)")
end

return Menu