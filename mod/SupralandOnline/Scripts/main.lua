-- ============================================================================
-- Supraland Online — UE4SS entry point
-- ============================================================================
-- Host-authoritative co-op over Radmin VPN. See README.md and docs/ for setup.
--
-- Transport: the companion bridge (bridge/bridge.lua) runs the sync engine and
-- does all TCP. This mod reads/writes UE4 actors and exchanges state with the
-- bridge over a local file mailbox. Start the bridge once with run_bridge.bat,
-- then use so.host / so.join in-game (or the F7/F8 keybinds).
-- ============================================================================

local function script_dir()
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  return src:match("^(.*)[/\\]main%.lua$") or "."
end
local DIR = script_dir()
package.path = DIR .. "/?.lua;" .. DIR .. "/vendor/?.lua;" .. package.path
package.cpath = DIR .. "/vendor/?.dll;" .. DIR .. "/vendor/?.so;" .. package.cpath

local Log = require("util.log")
local config = require("config")
Log.set_level(config.log_level or "info")

local M = { bridge = nil, config = config }

-- Hot-reload safety: supersede any previous instance.
local TOKEN = {}
if _G.__SupralandOnlineBridge then
  pcall(function() _G.__SupralandOnlineBridge:stop() end)
  _G.__SupralandOnlineBridge = nil
end
if _G.__SupralandOnlineOverlay then
  pcall(function() _G.__SupralandOnlineOverlay:destroy() end)
  _G.__SupralandOnlineOverlay = nil
end
_G.__SupralandOnlineToken = TOKEN

local UE = require("game.ue")
local BridgeAdapter = require("game.bridge_adapter")
local AutoJoin = require("game.auto_join")
local Menu = require("ui.menu")
local Overlay = require("ui.overlay")
local NameEntry = require("ui.name_entry")
local IPC = require("util.ipc")
local json = require("util.json")

-- IPC dir lives at the mod root (Mods/SupralandOnline/ipc), shared with bridge.
local IPC_DIR = (DIR .. "/../ipc"):gsub("\\", "/")
local function ensure_ipc_dir()
  os.execute('mkdir "' .. IPC_DIR:gsub("/", "\\") .. '" 2>nul')
  os.execute('mkdir -p "' .. IPC_DIR .. '" 2>/dev/null')
end

-- Marshaled: called from the async thread (deferred commands / auto-host loop)
-- and from inside overlay game-thread actions (where it runs inline).
local function in_game()
  local ok, v = UE.on_game_thread(function() return UE.is_valid(UE.player_pawn()) end)
  return ok and v or false
end

local function bridge_alive()
  local st = IPC.snapshot(IPC_DIR .. "/bridge_status.json"):read()
  if not st or not st.ts then return false end
  local ok, socket = pcall(require, "socket")
  local now = (ok and socket.gettime) and socket.gettime() or os.time()
  return (now - st.ts) < 3.0
end

local function stop_session()
  if M.bridge then
    pcall(function() M.bridge:stop() end)
    M.bridge = nil
    _G.__SupralandOnlineBridge = nil
    Log.info("session stopped")
  end
end

-- ---- controller (console commands + keybinds) ----
local controller = { config = config, bridge_alive = bridge_alive, in_game = in_game }
local autojoin  -- menu -> world auto-enter for join requests (created below)

-- Structured session snapshot for the visible interface (nil when offline).
function controller.get_session()
  if not M.bridge then return nil end
  local st = M.bridge.status or {}
  return {
    role = st.role, id = st.id, world_count = st.world_count,
    coins = st.coins, rtt = st.rtt,
    jitter = st.jitter, clock_offset = st.clock_offset, interp_delay = st.interp_delay,
    rejected = st.rejected, throttled = st.throttled,
    peers = (M.bridge.peer_list and M.bridge:peer_list()) or {},
  }
end

local function require_ready()
  if not UE.available() then Log.warn("UE4SS not available") return false end
  if not in_game() then Log.warn("Load into the game world first.") return false end
  if not bridge_alive() then
    Log.warn("Bridge not running. Start it with run_bridge.bat (see docs/INSTALL.md).")
    Log.warn("Attempting to continue anyway — start the bridge if nothing happens.")
  end
  return true
end

function controller.host(port)
  if not require_ready() then return end
  stop_session()
  ensure_ipc_dir()
  port = port or config.host_port
  M.bridge = BridgeAdapter.new(IPC_DIR, config)
  M.bridge:start("host", nil, port)
  _G.__SupralandOnlineBridge = M.bridge
  local msg = string.format("Hosting on port %d. Friends join your Radmin IP:%d", port, port)
  Log.info(msg); M.bridge.sup:notify(msg)
end

local function do_join(ip, port)
  if not bridge_alive() then
    Log.warn("Bridge not running. Start it with run_bridge.bat (see docs/INSTALL.md).")
    Log.warn("Attempting to continue anyway — start the bridge if nothing happens.")
  end
  stop_session()
  ensure_ipc_dir()
  port = port or config.host_port
  M.bridge = BridgeAdapter.new(IPC_DIR, config)
  M.bridge:start("join", ip, port)
  _G.__SupralandOnlineBridge = M.bridge
  M.bridge.sup:notify("Connecting to " .. ip .. ":" .. port .. " ...")
end

function controller.join(ip, port)
  if not UE.available() then Log.warn("UE4SS not available") return end
  if not ip or ip == "" then Log.warn("usage: so.join <ip> [port]") return end
  if not in_game() then
    -- In the main menu: remember the request, open the world map, and join
    -- automatically once the pawn exists (then teleport to the host's start).
    if autojoin and autojoin:request(ip, port) then return end
    Log.warn("Load into the game world first.")
    return
  end
  do_join(ip, port)
end

function controller.leave()
  if autojoin then autojoin:cancel() end
  stop_session()
  Log.info("Left the session.")
end

-- Menu -> world auto-enter. Runs inside the game-thread pump; the join
-- callback re-enters controller.join once the world (pawn) is ready.
autojoin = AutoJoin.new({
  config = config,
  in_game = in_game,
  level_name = function() return UE.level_name() end,
  open_level = function(map) return UE.open_level(map) end,
  join = function(ip, port) controller.join(ip, port) end,
  notify = function(text) Log.info("[auto-join] " .. text) end,
  now = function()
    local ok, s = pcall(require, "socket")
    if ok and s.gettime then return s.gettime() end
    return os.clock()
  end,
})

function controller.status()
  if not M.bridge then
    Log.info("Status: offline. Bridge " .. (bridge_alive() and "running" or "NOT running") ..
      ". Use so.host or so.join <ip>.")
    return
  end
  local st = M.bridge.status or {}
  Log.info(string.format("Role: %s | id: %s | world entities: %s | coins: %s | RTT: %s ms",
    tostring(st.role), tostring(st.id), tostring(st.world_count), tostring(st.coins),
    st.rtt and string.format("%.0f", st.rtt) or "?"))
  local peers = M.bridge:peer_list()
  Log.info("Players (" .. #peers .. "):")
  for _, p in ipairs(peers) do Log.info("  - " .. tostring(p.name) .. (p.you and " (you)" or "")) end
end

function controller.chat(text)
  if not M.bridge then Log.warn("not in a session") return end
  if not text or text == "" then return end
  M.bridge:send_chat(text)
end

function controller.resync()
  if not M.bridge then Log.warn("not in a session") return end
  M.bridge:request_resync()
  Log.info("Requested a fresh world snapshot from the host.")
end

function controller.set_name(name)
  if not name or name == "" then return end
  config.player_name = name
  Log.info("display name set to " .. name .. " (applies on next host/join)")
end

function controller.set_config(key, value)
  if not key then Log.warn("usage: so.set <key> <value>") return end
  local n = tonumber(value)
  if value == "true" then value = true elseif value == "false" then value = false elseif n then value = n end
  config[key] = value
  if key == "log_level" then Log.set_level(value) end
  Log.info("config." .. key .. " = " .. tostring(value))
end

-- ---- join-at-start spawn point ----
-- Load a spawn point saved by a previous `so.setspawn` (persists across sessions).
local SPAWN_FILE = DIR .. "/spawn_point.json"
-- A missing / empty / corrupt spawn file must NEVER break mod startup (v0.7.10:
-- an empty file left by a failed write used to abort main.lua at load time).
pcall(function()
  local f = io.open(SPAWN_FILE, "r")
  if not f then return end
  local txt = f:read("*a"); f:close()
  if not txt or txt == "" then return end
  local ok, p = pcall(json.decode, txt)
  if ok and type(p) == "table" and tonumber(p.x) then config.spawn_point = p end
end)

-- Host: stand in the starting house and run `so.setspawn` to pin the exact spot
-- where joining players appear. Saved to disk and used by every future host.
function controller.setspawn()
  local ok, pos = UE.on_game_thread(function()
    local pawn = UE.player_pawn()
    if not pawn then return nil end
    return UE.get_location(pawn)
  end)
  if not ok or not pos then Log.warn("setspawn: no player position (are you in-game?)") return end
  config.spawn_point = pos
  if M.bridge then M.bridge:set_spawn_point(pos) end
  -- Persist atomically-ish: encode FIRST, then write — a failed encode must not
  -- leave an empty spawn_point.json behind (that used to break the next load).
  local ok2, txt = pcall(json.encode, pos)
  if ok2 and txt then
    local f = io.open(SPAWN_FILE, "w")
    if f then f:write(txt); f:close() end
  end
  Log.info(string.format("join spawn point set to (%.0f, %.0f, %.0f) — joining players will appear here",
    pos.x, pos.y, pos.z))
end

-- Teleport yourself to the current join spawn point (host's start / setspawn).
function controller.spawn()
  local st = M.bridge and M.bridge.status or nil
  local pos = (st and st.spawn_point) or config.spawn_point or (M.bridge and M.bridge.spawn_point)
  if not pos then Log.warn("no spawn point set (host: stand in the starting house and run so.setspawn)") return end
  local ok, done = UE.on_game_thread(function() return UE.teleport_local(pos) end)
  if ok and done then Log.info("teleported to the join spawn point")
  else Log.warn("teleport failed (are you in-game?)") end
end

-- ---- visible in-game interface (UMG panel, toggled with F6 / so.menu) ----
local overlay = nil
if not config.ui or config.ui.enabled ~= false then
  overlay = Overlay.new(controller, config)
  if config.ui and config.ui.refresh_interval then overlay.refresh_interval = config.ui.refresh_interval end
  controller.overlay = overlay
  _G.__SupralandOnlineOverlay = overlay
end

function controller.menu()
  if overlay then
    overlay:toggle()
    Log.info("interface " .. (overlay.visible and "shown" or "hidden"))
  else
    Log.info("Interface disabled (set config.ui.enabled = true).")
  end
end

-- ---- in-interface nickname editor (F11 / so.rename) ----
-- Typing is captured by keybinds registered in ui/menu.lua; the prompt is drawn
-- by the overlay. The new name is stored in config.player_name and applies on
-- the next host/join (same semantics as so.name).
local name_entry = NameEntry.new()
controller.name_entry = name_entry

local function refresh_ui()
  if overlay then
    overlay.last_refresh = 0
    overlay:refresh(os.clock())
  end
end

function controller.name_entry_display()
  return name_entry:display()
end

function controller.rename()
  if name_entry:is_active() then
    name_entry:cancel()
    Log.info("nickname edit cancelled")
  else
    name_entry:start(config.player_name)
    if overlay and not overlay.visible then overlay:show() end
    Log.info("nickname editor open: type a name, Enter=ok, Esc=cancel")
  end
  refresh_ui()
end

-- kind: "char" | "backspace" | "confirm" | "cancel"
function controller.name_key(kind, ch)
  if not name_entry:is_active() then return end
  if kind == "char" then
    name_entry:append(ch)
  elseif kind == "backspace" then
    name_entry:backspace()
  elseif kind == "cancel" then
    name_entry:cancel()
    Log.info("nickname edit cancelled")
  elseif kind == "confirm" then
    local n = name_entry:confirm()
    if n then
      controller.set_name(n)
      Log.info("nickname changed to " .. n)
    end
  end
  refresh_ui()
end

-- ---- register interface ----
if UE.available() then
  Menu.register(controller)
else
  Log.warn("Not running inside UE4SS; mod idle (expected in tests).")
end

-- ---- main pump loop ----
-- The async LoopAsync thread is ONLY a timer: it posts the whole pump to the
-- game thread and does almost no Lua itself. All mod logic (UE reads/writes +
-- file I/O) then runs on the game thread, serialized with the engine, so the
-- async and game threads never execute Lua concurrently (which crashes UE4SS).
-- `pending` prevents queuing a new tick before the previous one finished.
if _G.LoopAsync then
  local pending = false
  -- Pump period (ms). 50 ms = 20 Hz: the bridge interpolates remote motion, so
  -- 20 Hz sampling is smooth while cutting per-tick game-thread work by a third
  -- vs 30 Hz. Tune with config.pump_interval_ms (lower = smoother, more CPU).
  LoopAsync(config.pump_interval_ms or 50, function()
    if _G.__SupralandOnlineToken ~= TOKEN then return true end
    if pending then return false end
    pending = true
    UE.post(function()
      if autojoin and autojoin:is_pending() then
        local ok, err = pcall(function() autojoin:update() end)
        if not ok then Log.error("auto-join error:", err) end
      end
      if M.bridge and M.bridge.active then
        local ok, err = pcall(function() M.bridge:pump() end)
        if not ok then Log.error("pump error:", err) end
      end
      if overlay then
        local ok, err = pcall(function() overlay:refresh() end)
        if not ok then Log.error("overlay refresh error:", err) end
      end
      pending = false
    end)
    return false
  end)
end

-- ---- optional: pop the interface open once you are in-world ----
if overlay and config.ui and config.ui.show_on_start and _G.LoopAsync then
  local shown = false
  LoopAsync(1000, function()
    if _G.__SupralandOnlineToken ~= TOKEN then return true end
    if shown then return true end
    UE.post(function()
      if not shown and in_game() then shown = true; overlay:show() end
    end)
    return shown
  end)
end

-- ---- optional startup automation, gated on world + bridge readiness ----
if _G.LoopAsync and (config.auto_host or config.auto_join) then
  local fired = false
  LoopAsync(1000, function()
    if _G.__SupralandOnlineToken ~= TOKEN then return true end
    if fired then return true end
    UE.post(function()
      if fired then return end
      if not bridge_alive() then return end
      if config.auto_host then
        -- Hosting still requires a loaded save (the host's world is authoritative).
        if in_game() then fired = true; controller.host() end
      elseif config.auto_join then
        -- Joining works from the menu too: controller.join routes through the
        -- auto-enter state machine when the world is not loaded yet.
        fired = true
        local ip, port = config.auto_join:match("^([^:]+):?(%d*)$")
        controller.join(ip, tonumber(port) or config.host_port)
      end
    end)
    return false
  end)
end

Log.info("Supraland Online v" .. require("net.protocol").MOD_VERSION .. " loaded. Start the bridge, then 'so.help'.")

return M