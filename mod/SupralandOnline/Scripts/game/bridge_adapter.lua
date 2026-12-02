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
  -- Dynamic poses live in their own snapshot, rewritten only when a sample pass
  -- actually ran (dyn_sample_hz) — the per-tick up_state stays tiny.
  self.up_dyn = IPC.snapshot(self.dir .. "/up_dyn.json")
  self.up_events = IPC.mailbox(self.dir .. "/up_events.jsonl")
  self.down_cmds = IPC.mailbox(self.dir .. "/down_cmds.jsonl")
  self.down_state = IPC.snapshot(self.dir .. "/down_state.json")
  self.control = IPC.snapshot(self.dir .. "/control.json")
  self.bridge_status = IPC.snapshot(self.dir .. "/bridge_status.json")
end

function BridgeAdapter:_reset_files()
  for _, f in ipairs({ "up_state.json", "up_world.json", "up_dyn.json", "up_events.jsonl", "up_events.jsonl.ack",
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
  -- Performance knobs (keep the game-thread pump cheap; see docs/ARCHITECTURE.md).
  self.dyn_scan_interval = self.config.dyn_scan_interval or 20.0
  self.dyn_sample_interval = 1.0 / (self.config.dyn_sample_hz or 12)
  self.dyn_sample_budget = self.config.dyn_sample_budget or 48
  self.compact_interval = self.config.compact_interval or 2.0
  self.dyn_cache = {}        -- id -> last sampled transform (latest-wins on wire)
  self.dyn_cursor = 0        -- round-robin cursor over dyn_list
  self.last_dyn_sample = 0
  self.last_compact = 0
  self.dyn_dirty = false     -- host: pose cache changed since last up_dyn write
  -- Client: applying remote dynamic puppets is budgeted too (a big host world
  -- must not write thousands of transforms in one game-thread frame).
  self.dyn_apply_budget = self.config.dyn_apply_budget or 48
  self.dyn_apply_cursor = 0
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
    self:_sweep_dynamics()   -- populate the pose cache before the bridge samples
  end
  Log.info("session step 4/6: sampling transform + vitals ...")
  local xf = self.sup:sample_local_transform()
  local vitals = self.sup:sample_local_vitals()
  Log.info("session step 5/6: writing IPC snapshots ...")
  -- Join-at-start spawn point (host): an explicitly configured starting-house
  -- location, else the host's own position now. Broadcast to clients so they
  -- appear here on join. _join_spawned gates the client's one-time teleport.
  self.spawn_point = role == "host" and (self.config.spawn_point or (xf and xf.pos)) or nil
  self._join_spawned = false
  -- Connection watchdog state (client): turn the silent "Connecting..." into
  -- actionable feedback when the bridge is down or the host is unreachable.
  self._join_done = false
  self._join_t0 = nil
  self._bridge_up_t0 = nil
  self._warn_bridge = false
  self._warn_host = false
  -- World scan + dynamic id list go to their own (rarely rewritten) snapshot;
  -- the bridge reads them once when it starts hosting. Written BEFORE control.
  self.up_world:write({ world_scan = scan, dyn_list = self.dyn_list, spawn_point = self.spawn_point })
  -- Dynamic poses live in up_dyn (host swept them above); up_state stays tiny.
  self.up_dyn:write(self.dyn_cache)
  self.dyn_dirty = false
  self.up_state:write({
    transform = xf,
    progression_seed = self.prog_seed,
    vitals = vitals,
    ready = true,
  })
  -- Host: seed the bridge's authoritative world via explicit intents so it is
  -- complete regardless of snapshot/enumerate timing. One batched append (one
  -- file open) instead of one open per entity.
  if role == "host" and #scan > 0 then
    local batch = {}
    for i, e in ipairs(scan) do
      batch[i] = { intent = { kind = "set_entity", id = e.id, type = e.type, props = e.props } }
    end
    self.up_events:append_batch(batch)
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

-- Full sample sweep over the current dyn_list: (re)populate every live pose and
-- prune ids that disappeared. Runs at host start and on each (re)enumeration, so
-- the cache always contains every live dynamic (the bridge reads a missing
-- sample as a removal). Per-tick refreshes afterwards are budgeted.
function BridgeAdapter:_sweep_dynamics()
  local live = {}
  for _, d in ipairs(self.dyn_list or {}) do
    live[d.id] = true
    local s = self.sup:sample_dynamic(d.id)
    if s then self.dyn_cache[d.id] = { pos = s.pos, rot = s.rot, vel = s.vel, type = d.type } end
  end
  for id in pairs(self.dyn_cache) do if not live[id] then self.dyn_cache[id] = nil end end
  self.dyn_cursor = 0
end

-- Called every game frame by main.lua's loop.
function BridgeAdapter:pump()
  if not self.active then return end
  local now = self.sup:now()
  -- Perf profiler: log any pump slower than perf_log_ms, broken down by section,
  -- so a freeze can be pinned to the exact step in UE4SS.log. os.clock = CPU time
  -- (ms resolution); captures expensive Lua / UE4SS reflection work.
  local _clk = os.clock
  local _perf = (self.config.perf_log_ms or 30) / 1000
  local _t0 = _clk()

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
    -- Re-enumerate dynamics rarely (full actor walk) and fully (re)populate the
    -- pose cache. The cache must ALWAYS hold every live dynamic: the bridge
    -- treats a missing sample as a removal, so an empty cache would delete
    -- entities. Between sweeps, budgeted round-robin refreshes keep poses fresh.
    if not self.dyn_list or now - self.last_dyn_scan >= self.dyn_scan_interval then
      self.last_dyn_scan = now
      self.dyn_list = self.sup:enumerate_dynamics()
      self:_sweep_dynamics()
      self.last_dyn_sample = now
      self.dyn_dirty = true
      -- id list changed: refresh the rarely-written world snapshot.
      self.up_world:write({ world_scan = self.last_scan, dyn_list = self.dyn_list, spawn_point = self.spawn_point })
    end
    -- Refresh a bounded subset per pass (round-robin). A large dynamic set can
    -- never read thousands of transforms in one frame; unsampled ids keep their
    -- last cached pose. A transient nil keeps the last pose (real removals are
    -- handled by re-enumeration pruning, not by a single missed sample).
    local list = self.dyn_list or {}
    local n = #list
    if n > 0 and now - self.last_dyn_sample >= self.dyn_sample_interval then
      self.last_dyn_sample = now
      local budget = math.min(self.dyn_sample_budget, n)
      for _ = 1, budget do
        self.dyn_cursor = (self.dyn_cursor % n) + 1
        local d = list[self.dyn_cursor]
        local s = self.sup:sample_dynamic(d.id)
        if s then self.dyn_cache[d.id] = { pos = s.pos, rot = s.rot, vel = s.vel, type = d.type } end
      end
      self.dyn_dirty = true
    end
    -- Poses go to up_dyn, rewritten only when a sample pass actually ran. The
    -- snapshot itself also skips the disk write if the content is unchanged.
    if self.dyn_dirty then
      self.up_dyn:write(self.dyn_cache)
      self.dyn_dirty = false
    end
  end
  self.up_state:write(up)
  local _t1 = _clk()
  local intents = self.sup:poll_intents()
  if #intents > 0 then
    local batch = {}
    for i, intent in ipairs(intents) do batch[i] = { intent = intent } end
    self.up_events:append_batch(batch)
  end
  -- Compact the intent mailbox on a timer, NOT every tick: compact re-reads and
  -- re-parses the whole file, which is costly right after host start seeds many
  -- set_entity intents. The bridge acks + drains it independently.
  if now - self.last_compact >= self.compact_interval then
    self.last_compact = now
    self.up_events:compact(512)
  end
  local _t2 = _clk()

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
  local _t3 = _clk()

  -- 3) Apply latest-wins state (progression + avatars + dynamics + vitals).
  local st = self.down_state:read()
  if st then
    self.status = st
    -- Join-at-start: teleport the local player to the host's spawn point once
    -- (the starting house). Retries until the pawn is ready; then latches.
    if self.role ~= "host" and st.spawn_point and not self._join_spawned
        and self.config.join_teleport ~= false then
      if self.sup:teleport_local(st.spawn_point) then
        self._join_spawned = true
        self.sup:notify("Spawned at the host's start point.")
      end
    end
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
    -- Budgeted round-robin: a big host world never writes thousands of puppet
    -- transforms in one game-thread frame; every id is refreshed within a few
    -- ticks. Idle puppets are additionally skipped by the adapter (pose cache).
    if self.role ~= "host" and st.dynamics then
      local ids = {}
      for id in pairs(st.dynamics) do ids[#ids + 1] = id end
      local n = #ids
      if n > 0 then
        local budget = math.min(self.dyn_apply_budget, n)
        for _ = 1, budget do
          self.dyn_apply_cursor = (self.dyn_apply_cursor % n) + 1
          local id = ids[self.dyn_apply_cursor]
          local d = st.dynamics[id]
          self.sup:apply_dynamic(id, d, d.type)
        end
      end
    end
    -- Remote player vitals (health bars / nameplates).
    if st.avatar_vitals then
      for id, v in pairs(st.avatar_vitals) do
        self.sup:set_avatar_vitals(id, v.hp, v.maxhp)
      end
    end
  end
  -- Connection watchdog: only while a join is still pending (cheap otherwise).
  if self.role == "join" and self.active and not self._join_done then
    local bst = self.bridge_status:read()
    self:check_connection(os.time(), bst and bst.ts or nil)
  end
  local _t4 = _clk()
  local total = _t4 - _t0
  if _perf > 0 and total >= _perf then
    Log.warn(string.format("pump perf: total %.0fms | state %.0f | intents %.0f | cmds %.0f | apply %.0f",
      total * 1000, (_t1 - _t0) * 1000, (_t2 - _t1) * 1000, (_t3 - _t2) * 1000, (_t4 - _t3) * 1000))
  end
end

function BridgeAdapter:send_chat(text)
  if self.active then self.up_events:append({ intent = { kind = "event", name = "chat", data = { text = text } } }) end
end

-- Ask the host for a fresh full snapshot (heal any drift).
function BridgeAdapter:request_resync()
  if self.active then self.up_events:append({ intent = { kind = "resync" } }) end
end

-- Connection watchdog (client). `now` and `bridge_ts` are wall-clock seconds
-- (os.time() here; the bridge stamps bridge_status.ts with socket.gettime()).
-- While a join has not completed (no WELCOME id yet), tell the user exactly what
-- is wrong instead of leaving "Connecting..." on screen forever:
--   * bridge process not running  -> launch the desktop shortcut;
--   * bridge up but host unreachable -> check host F7 / IP / firewall.
function BridgeAdapter:check_connection(now, bridge_ts)
  if self.role ~= "join" or not self.active or self._join_done then return end
  local st = self.status
  if st and st.id then self._join_done = true; return end
  self._join_t0 = self._join_t0 or now
  local bridge_up = bridge_ts ~= nil and (now - bridge_ts) < 4
  if not bridge_up then
    if now - self._join_t0 >= 3 and not self._warn_bridge then
      self._warn_bridge = true
      Log.warn("join watchdog: bridge not running")
      self.sup:notify("Bridge is NOT running. Launch the «Supraland Online (мост)» desktop shortcut and keep its window open — the game will then connect (or so.join again).")
    end
    return
  end
  self._bridge_up_t0 = self._bridge_up_t0 or now
  if now - self._bridge_up_t0 >= 12 and not self._warn_host then
    self._warn_host = true
    Log.warn("join watchdog: host unreachable")
    self.sup:notify("Can't reach the host. Check: the host pressed F7 and its bridge is running; the IP is the host's Radmin address (26.x.x.x); Windows firewall allows TCP 27015 (re-run the installer to add the rule).")
  end
end

-- Host: pin a new join spawn point mid-session (so.setspawn). Rewrite up_world
-- so the bridge picks it up immediately; it rides the next snapshot to clients.
function BridgeAdapter:set_spawn_point(p)
  if not p then return end
  self.spawn_point = p
  if self.active and self.role == "host" then
    self.up_world:write({ world_scan = self.last_scan, dyn_list = self.dyn_list, spawn_point = p })
  end
end

function BridgeAdapter:peer_list()
  if self.status and self.status.peers then return self.status.peers end
  return {}
end

return BridgeAdapter