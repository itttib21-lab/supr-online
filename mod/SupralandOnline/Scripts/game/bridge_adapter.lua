-- Mod-side bridge adapter. Runs inside UE4SS. Keeps the real UE4 reads/writes
-- (via SupralandAdapter) and exchanges state with the companion bridge over the
-- file mailbox. The replication engine itself runs in the bridge process.
--
-- This is the default in-game transport because UE4SS's statically-linked Lua
-- cannot load an external LuaSocket C module (see docs/ARCHITECTURE.md).
local IPC = require("util.ipc")
local SupralandAdapter = require("game.supraland_adapter")
local UE = require("game.ue")
local Log = require("util.log")

local BridgeAdapter = {}
BridgeAdapter.__index = BridgeAdapter

local function remove(path) os.remove(path) end

function BridgeAdapter.new(dir, config, sup_override)
  local self = setmetatable({}, BridgeAdapter)
  self.dir = dir:gsub("\\", "/")
  self.config = config
  -- sup_override lets tests inject a mock UE4 backend; in-game it is the real
  -- SupralandAdapter that reads/writes UE4 actors.
  self.sup = sup_override or SupralandAdapter.new({ config = config })
  self.spawned = {}        -- avatar id -> true
  self.last_prog = nil
  self.status = nil
  self.active = false
  self:_open()
  return self
end

function BridgeAdapter:_open()
  self.up_state = IPC.snapshot(self.dir .. "/up_state.json")
  -- The world scan is large and only changes on (re)scan, so it lives in its
  -- own snapshot written rarely — the per-tick up_state stays small. This keeps
  -- the game-thread pump cheap (it runs on the game thread; see game/ue.lua).
  self.up_world = IPC.snapshot(self.dir .. "/up_world.json")
  self.up_events = IPC.mailbox(self.dir .. "/up_events.jsonl")
  self.down_cmds = IPC.mailbox(self.dir .. "/down_cmds.jsonl")
  self.down_state = IPC.snapshot(self.dir .. "/down_state.json")
  self.control = IPC.snapshot(self.dir .. "/control.json")
  self.bridge_status = IPC.snapshot(self.dir .. "/bridge_status.json")
end

function BridgeAdapter:_reset_files()
  for _, f in ipairs({ "up_state.json", "up_world.json", "up_events.jsonl", "up_events.jsonl.ack",
    "down_cmds.jsonl", "down_cmds.jsonl.ack", "down_state.json", "control.json" }) do
    remove(self.dir .. "/" .. f)
  end
  self:_open()
end

-- Begin a session: clear stale IPC, seed initial world, signal the bridge.
function BridgeAdapter:start(role, ip, port)
  self:_reset_files()
  self.spawned = {}
  self.last_prog = nil
  self.role = role
  self.dyn_list = nil
  self.last_dyn_scan = 0
  -- Step logs: if the game crashes on a native call, the LAST line printed
  -- pinpoint the failing step (see UE4SS.log).
  Log.info("session step 1/6: scanning world ...")
  local scan = self.sup:enumerate_world()
  self.last_scan = scan
  Log.info("session step 2/6: reading progression ...")
  self.prog_seed = self.sup:read_progression()
  if role == "host" then
    Log.info("session step 3/6: enumerating dynamics ...")
    self.dyn_list = self.sup:enumerate_dynamics()
  end
  Log.info("session step 4/6: sampling transform + vitals ...")
  local xf = self.sup:sample_local_transform()
  local vitals = self.sup:sample_local_vitals()
  Log.info("session step 5/6: writing IPC snapshots ...")
  -- World scan goes to its own (rarely rewritten) snapshot; the bridge reads it
  -- once when it starts hosting. Written BEFORE control.json so it is ready.
  self.up_world:write({ world_scan = scan })
  self.up_state:write({
    transform = xf,
    progression_seed = self.prog_seed,
    vitals = vitals,
    dyn_list = self.dyn_list,
    ready = true,
  })
  -- Host: seed the bridge's authoritative world via explicit intents so it is
  -- complete regardless of snapshot/enumerate timing.
  if role == "host" then
    for _, e in ipairs(scan) do
      self.up_events:append({ intent = { kind = "set_entity", id = e.id, type = e.type, props = e.props } })
    end
  end
  Log.info("session step 6/6: signaling bridge ...")
  self.control:write({
    active = true, role = role, ip = ip, port = port or self.config.host_port,
    bind = self.config.bind_address, name = self.config.player_name,
    tick_hz = self.config.tick_hz, avatar_hz = self.config.avatar_hz,
    dyn_hz = self.config.dyn_hz, interp_delay = self.config.interp_delay,
    resync_interval = self.config.resync_interval,
    reconnect_delay = self.config.reconnect_delay, reconnect_max = self.config.reconnect_max,
    ping_interval = self.config.ping_interval, max_extra_delay = self.config.max_extra_delay,
    jitter_gain = self.config.jitter_gain, xf_epsilon = self.config.xf_epsilon,
    rot_epsilon = self.config.rot_epsilon, xf_keyframe = self.config.xf_keyframe,
    intent_rate = self.config.intent_rate, intent_burst = self.config.intent_burst,
  })
  self.active = true
  Log.info("bridge session requested:", role, ip or "", port or self.config.host_port)
end

function BridgeAdapter:stop()
  self.control:write({ active = false })
  for id in pairs(self.spawned) do self.sup:despawn_avatar(id) end
  self.spawned = {}
  self.active = false
end

-- Called every game frame by main.lua's loop.
function BridgeAdapter:pump()
  if not self.active then return end
  local now = self.sup:now()

  -- 1) Push local state up to the bridge (transform, vitals, host dynamics).
  -- The pump runs as a game-thread action, so every sup read below executes
  -- inline (synchronously) — no queuing, no waiting. world_scan lives in
  -- up_world.json (written on scan), so this per-tick snapshot stays small.
  local up = {
    transform = self.sup:sample_local_transform(),
    progression_seed = self.prog_seed,
    vitals = self.sup:sample_local_vitals(),
    ready = true,
  }
  if self.role == "host" then
    if not self.dyn_list or now - self.last_dyn_scan >= 3.0 then
      self.last_dyn_scan = now
      self.dyn_list = self.sup:enumerate_dynamics()
    end
    local dyn = {}
    for _, d in ipairs(self.dyn_list or {}) do
      local s = self.sup:sample_dynamic(d.id)
      if s then dyn[d.id] = { pos = s.pos, rot = s.rot, vel = s.vel, type = d.type } end
    end
    up.dyn_list = self.dyn_list
    up.dynamics = dyn
  end
  self.up_state:write(up)
  local intents = self.sup:poll_intents()
  for _, intent in ipairs(intents) do
    self.up_events:append({ intent = intent })
  end
  self.up_events:compact(512)

  -- 2) Apply must-not-drop commands from the bridge.
  local cmds = self.down_cmds:read_new()
  for _, c in ipairs(cmds) do
    if c.op == "apply_entity" then
      self.sup:apply_entity(c.id, c.entity)
    elseif c.op == "remove_entity" then
      self.sup:remove_entity(c.id)
    elseif c.op == "remove_dynamic" then
      self.sup:remove_dynamic(c.id)
    elseif c.op == "event" then
      self.sup:apply_event(c.name, c.data)
    elseif c.op == "notify" then
      self.sup:notify(c.text)
    end
  end
  self.down_cmds:ack()

  -- 3) Apply latest-wins state (progression + avatars + dynamics + vitals).
  local st = self.down_state:read()
  if st then
    self.status = st
    if st.progression and st.progression ~= self.last_prog then
      self.sup:apply_progression(st.progression)
      self.last_prog = st.progression
    end
    local names = st.names or {}
    local avatars = st.avatars or {}
    for id, name in pairs(names) do
      if not self.spawned[id] then
        self.sup:spawn_avatar(id, name)
        self.spawned[id] = true
      end
      if avatars[id] then self.sup:update_avatar(id, avatars[id]) end
    end
    for id in pairs(self.spawned) do
      if not names[id] then
        self.sup:despawn_avatar(id)
        self.spawned[id] = nil
      end
    end
    -- Client: puppet host-simulated dynamic entities (role is "join" in-game).
    if self.role ~= "host" and st.dynamics then
      for id, d in pairs(st.dynamics) do
        self.sup:apply_dynamic(id, d, d.type)
      end
    end
    -- Remote player vitals (health bars / nameplates).
    if st.avatar_vitals then
      for id, v in pairs(st.avatar_vitals) do
        self.sup:set_avatar_vitals(id, v.hp, v.maxhp)
      end
    end
  end
end

function BridgeAdapter:send_chat(text)
  if self.active then self.up_events:append({ intent = { kind = "event", name = "chat", data = { text = text } } }) end
end

-- Ask the host for a fresh full snapshot (heal any drift).
function BridgeAdapter:request_resync()
  if self.active then self.up_events:append({ intent = { kind = "resync" } }) end
end

function BridgeAdapter:peer_list()
  if self.status and self.status.peers then return self.status.peers end
  return {}
end

return BridgeAdapter