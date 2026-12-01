-- ============================================================================
-- Supraland Online — companion bridge
-- ============================================================================
-- Standalone Lua process that runs the (tested) sync core and does all TCP over
-- Radmin VPN. The UE4SS mod exchanges game state with it via a local file
-- mailbox. Start it once with run_bridge.bat (Windows) or run_bridge.sh.
--
-- Usage: lua bridge.lua [ipc_dir]
-- The mod writes ipc_dir/control.json to tell the bridge to host/join/stop.
-- ============================================================================

local function script_dir()
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  return src:match("^(.*)[/\\]bridge%.lua$") or "."
end
local BRIDGE_DIR = script_dir()
local PARENT = BRIDGE_DIR:match("^(.*)[/\\]bridge$") or (BRIDGE_DIR .. "/..")

local function exists(p) local f = io.open(p, "r"); if f then f:close(); return true end return false end

-- Resolve the mod Scripts dir in both the dev repo layout and the deployed
-- UE4SS layout (Mods/SupralandOnline/{Scripts,bridge}).
local SCRIPTS
if exists(PARENT .. "/mod/SupralandOnline/Scripts/util/json.lua") then
  SCRIPTS = PARENT .. "/mod/SupralandOnline/Scripts"          -- dev repo
elseif exists(PARENT .. "/Scripts/util/json.lua") then
  SCRIPTS = PARENT .. "/Scripts"                             -- deployed
else
  SCRIPTS = (arg and arg[2]) or (PARENT .. "/Scripts")
end

package.path = SCRIPTS .. "/?.lua;" .. SCRIPTS .. "/vendor/?.lua;" .. BRIDGE_DIR .. "/?.lua;" .. package.path
-- LuaSocket core: prefer a bundled runtime next to the bridge, then dev toolchain.
local cpath_candidates = {
  BRIDGE_DIR .. "/runtime/?.dll",
  BRIDGE_DIR .. "/runtime/?.so",
  PARENT .. "/.toolchain/runtime/?.so",
}
package.cpath = table.concat(cpath_candidates, ";") .. ";" .. (os.getenv("SONET_CPATH") or "") .. ";" .. package.cpath

local IPC = require("util.ipc")
local Log = require("util.log")
local TcpTransport = require("net.transport").TcpTransport
local Replication = require("sync.replication")
local FileIpcAdapter = require("file_ipc_adapter")

local ipc_dir = (arg and arg[1]) or (PARENT .. "/ipc")
-- normalize
ipc_dir = ipc_dir:gsub("\\", "/")
Log.info("bridge starting; ipc dir = " .. ipc_dir)

local control = IPC.snapshot(ipc_dir .. "/control.json")
local status_out = IPC.snapshot(ipc_dir .. "/bridge_status.json")

local ok_sock, socket = pcall(require, "socket")
if not ok_sock then
  Log.error("LuaSocket not found. Build it (tools/build_toolchain.sh) or place")
  Log.error("socket/core + mime/core under bridge/runtime/. See docs/INSTALL.md.")
  os.exit(1)
end
Log.info("LuaSocket " .. tostring(socket._VERSION) .. " loaded")

local session, adapter, current_key = nil, nil, nil

local function stop_session()
  if session then pcall(function() session:stop() end) end
  session, adapter, current_key = nil, nil, nil
end

local function start_session(ctrl)
  stop_session()
  adapter = FileIpcAdapter.new(ipc_dir)
  adapter.pname = ctrl.name or "Player"
  local transport = TcpTransport.new()
  session = Replication.new(transport, adapter, {
    tick_hz = ctrl.tick_hz or 15, avatar_hz = ctrl.avatar_hz or 30,
    dyn_hz = ctrl.dyn_hz or 20, interp_delay = ctrl.interp_delay or 0.10,
    resync_interval = ctrl.resync_interval or 30,
    reconnect_delay = ctrl.reconnect_delay or 2.0, reconnect_max = ctrl.reconnect_max or 8,
    ping_interval = ctrl.ping_interval or 1.0, max_extra_delay = ctrl.max_extra_delay or 0.15,
    jitter_gain = ctrl.jitter_gain or 2.0, xf_epsilon = ctrl.xf_epsilon or 0.05,
    rot_epsilon = ctrl.rot_epsilon or 0.1, xf_keyframe = ctrl.xf_keyframe or 1.0,
    intent_rate = ctrl.intent_rate or 200, intent_burst = ctrl.intent_burst or 400,
  })
  if ctrl.role == "host" then
    local ok, err = transport:listen(ctrl.bind or "0.0.0.0", ctrl.port or 27015)
    if not ok then Log.error("listen failed: " .. tostring(err)); stop_session(); return end
    session:host()
    Log.info(string.format("HOSTING on %s:%d — friends join your Radmin IP", ctrl.bind or "0.0.0.0", ctrl.port or 27015))
  else
    local ok, err = session:join(ctrl.ip, ctrl.port or 27015)
    if not ok then Log.error("join failed: " .. tostring(err)); stop_session(); return end
    Log.info("JOINING " .. tostring(ctrl.ip) .. ":" .. tostring(ctrl.port or 27015))
  end
  current_key = (ctrl.role or "") .. ":" .. (ctrl.ip or "") .. ":" .. tostring(ctrl.port or "")
end

Log.info("bridge ready — waiting for so.host / so.join in-game ...")

-- Main loop (~60 Hz).
while true do
  local ctrl = control:read()
  if ctrl and ctrl.active then
    local key = (ctrl.role or "") .. ":" .. (ctrl.ip or "") .. ":" .. tostring(ctrl.port or "")
    if key ~= current_key then
      start_session(ctrl)
    end
    if session then
      local ok, err = pcall(function() session:update() end)
      if not ok then Log.error("update error: " .. tostring(err)) end
      adapter:flush(session)
      if not session.running then
        Log.info("session ended")
        stop_session()
        status_out:write({ state = "idle", ts = socket.gettime() })
      else
        status_out:write({ state = session.role, id = session.id, peers = #session:peer_list(),
          world = session.world:count(), coins = session.progression:count("coins"), ts = socket.gettime() })
      end
    end
  else
    if session then stop_session() end
    status_out:write({ state = "idle", ts = socket.gettime() })
  end
  socket.sleep(0.016)
end