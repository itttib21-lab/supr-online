-- Supraland GameAdapter: binds the sync engine to the live UE4.26 game via UE4SS.
--
-- World sync strategy: rather than hooking every interaction Blueprint (whose
-- names vary by game version), the adapter REGISTERS actors by class pattern
-- (game/bindings.lua) and detects changes by polling their replicated
-- properties each tick. Local changes become intents; replicated changes are
-- written back. Echo is suppressed by tracking last-synced props per actor, so
-- applying a remote change never re-emits it as a new intent.
--
-- This covers level-placed puzzle actors (doors, chests, coins, switches,
-- breakables, enemies, movable blocks) which share stable object paths across
-- players loading the same map. Transient spawned actors are out of scope.
local Class = require("util.class")
local GameAdapter = require("game.adapter")
local UE = require("game.ue")
local Bindings = require("game.bindings")
local Log = require("util.log")
local Nametag = require("util.nametag")

local SupralandAdapter = Class.extend(GameAdapter)

local function now_seconds()
  local ok, socket = pcall(require, "socket")
  if ok and socket.gettime then return socket.gettime() end
  return os.clock()
end

local function props_equal(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not props_equal(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

-- True when two poses are close enough that re-writing them to UE4 is wasted
-- work (idle puppets / avatars). Saves SetActorLocation/Rotation calls — and the
-- nametag follow — on the game thread when nothing actually moved.
local function pose_close(a, b)
  if not a or not b then return false end
  local pa, pb = a.pos, b.pos
  if pa and pb then
    if math.abs((pa.x or 0) - (pb.x or 0)) > 0.05 then return false end
    if math.abs((pa.y or 0) - (pb.y or 0)) > 0.05 then return false end
    if math.abs((pa.z or 0) - (pb.z or 0)) > 0.05 then return false end
  elseif pa or pb then
    return false
  end
  local ra, rb = a.rot, b.rot
  if ra and rb then
    if math.abs((ra.yaw or 0) - (rb.yaw or 0)) > 0.1 then return false end
    if math.abs((ra.pitch or 0) - (rb.pitch or 0)) > 0.1 then return false end
    if math.abs((ra.roll or 0) - (rb.roll or 0)) > 0.1 then return false end
  elseif ra or rb then
    return false
  end
  return true
end

function SupralandAdapter:ctor(opts)
  opts = opts or {}
  self.config = opts.config or {}
  self.bindings = opts.bindings or Bindings
  self.pid = "u" .. string.format("%08x", math.floor((now_seconds() * 1000) % 0xffffffff))
  self.pname = self.config.player_name or "Player"
  self.tracked = {}          -- id -> { actor, cat, last_props }
  self.actor_index = {}      -- id -> { actor, cat }  (client lookup)
  self.avatar_actors = {}    -- player id -> proxy actor
  self.avatar_vitals = {}    -- player id -> { hp, maxhp }
  self.avatar_nametags = {}  -- player id -> floating nickname TextRenderActor
  self._nametag_class = nil
  self.dyn_index = {}        -- id -> { actor, cat }  (dynamic entities)
  self.dyn_puppeted = {}     -- id -> true  (client: already neutered for puppeting)
  self.dyn_applied = {}      -- id -> last puppet pose written (idle-write suppression)
  self.avatar_last = {}      -- id -> last avatar pose written (idle-write suppression)
  self.intent_queue = {}
  self.last_scan = 0
  self.rescan_interval = self.config.rescan_interval or 20.0
  -- Discrete world change-detection is rate-limited + budgeted so polling a
  -- large world never stalls the game thread (the cause of "zero FPS" hosting).
  self.world_poll_interval = 1.0 / (self.config.world_poll_hz or 4)
  self.world_poll_budget = self.config.world_poll_budget or 120
  self.last_world_poll = 0
  self.world_cursor = 0
  -- Incremental actor walk: classify at most scan_budget actors per pump tick so
  -- a full-level rescan never stalls a frame. Client index rescans are throttled.
  self.scan_budget = self.config.scan_budget or 60
  self.client_scan_interval = self.config.client_scan_interval or 2.0
  self._last_client_scan = 0
  self.dyn_list = nil          -- cached dynamic id list (kept fresh by the walk)
  -- Per-actor category cache (weak keys): the first walk pays the class-name
  -- reflection; later rescans reuse the result, so periodic walks are cheap.
  -- Weak keys let GC drop entries for actors that are gone.
  self._actor_cat = setmetatable({}, { __mode = "k" })
  self._index_seeded = false
  self.progress_last = {}    -- key -> last local value (for change detection)
  self._pawn_class = nil
end

-- ---- identity / time ----
function SupralandAdapter:local_player_id() return self.pid end
function SupralandAdapter:local_player_name() return self.pname end
function SupralandAdapter:now() return now_seconds() end

-- ---- local transform ----
function SupralandAdapter:sample_local_transform()
  local zero = { pos = { x = 0, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } }
  -- Called from the async pump/start; marshal the UE reads to the game thread.
  local ok, xf = UE.on_game_thread(function()
    local pawn = UE.player_pawn()
    if not pawn then return zero end
    return {
      pos = UE.get_location(pawn) or { x = 0, y = 0, z = 0 },
      rot = UE.get_rotation(pawn) or { pitch = 0, yaw = 0, roll = 0 },
      vel = UE.get_velocity(pawn),
    }
  end)
  return (ok and xf) or zero
end

-- ---- join-at-start spawn ----
-- The host's spawn point is captured by BridgeAdapter:start (config.spawn_point
-- or the host's position at host time) and broadcast to clients. Here we only
-- implement the client-side teleport of the local pawn (game thread only).
function SupralandAdapter:get_spawn_point()
  return self.config.spawn_point
end

function SupralandAdapter:teleport_local(pos)
  if not pos then return false end
  local ok, done = UE.on_game_thread(function() return UE.teleport_local(pos) end)
  return ok and done or false
end

-- ---- remote avatars (visual clones of the player character) ----
function SupralandAdapter:_pawn_class()
  if self._pawn_class and UE.is_valid(self._pawn_class) then return self._pawn_class end
  local pawn = UE.player_pawn()
  if pawn then
    local ok, c = pcall(function() return pawn:GetClass() end)
    if ok and c then self._pawn_class = c end
  end
  return self._pawn_class
end

-- Floating nickname above a remote avatar. Uses an engine TextRenderActor
-- (3D text with a default font, so it renders without UMG construction). The
-- avatar body stays the host's character model; only this nametag is tinted,
-- with a stable per-player color. All UE touches are guarded / best-effort.
function SupralandAdapter:_nametag_class()
  if self._nametag_class and UE.is_valid(self._nametag_class) then return self._nametag_class end
  local ok, c = pcall(function() return StaticFindObject("/Script/Engine.TextRenderActor") end)
  if ok and UE.is_valid(c) then self._nametag_class = c end
  return self._nametag_class
end

function SupralandAdapter:_spawn_nametag(id, name, pos)
  if self.config.show_nametags == false then return end
  local class = self:_nametag_class()
  if not class then return end
  local height = self.config.nametag_height or 90
  local tag = UE.spawn_actor(class, { x = pos.x, y = pos.y, z = pos.z + height }, { pitch = 0, yaw = 0, roll = 0 })
  if not tag then return end
  pcall(function() tag:SetActorEnableCollision(false) end)
  pcall(function() tag:SetActorTickEnabled(false) end)
  -- ATextRenderActor exposes its UTextRenderComponent as `.TextRender`.
  local comp = nil
  pcall(function() comp = tag.TextRender end)
  if not (comp and UE.is_valid(comp)) then
    pcall(function()
      local cc = StaticFindObject("/Script/Engine.TextRenderComponent")
      if cc then comp = tag:GetComponentByClass(cc) end
    end)
  end
  if comp and UE.is_valid(comp) then
    local col = Nametag.fcolor(id)
    pcall(function() comp:SetText(FText(tostring(name or id))) end)
    pcall(function() comp:SetTextRenderColor(col) end)
    pcall(function() comp.TextRenderColor = col end)
    pcall(function() comp:SetWorldSize(self.config.nametag_size or 24) end)
    pcall(function() comp:SetHorizontalAlignment(1) end)  -- center
    pcall(function() comp:SetVerticalAlignment(1) end)    -- center
  end
  self.avatar_nametags[id] = tag
end

function SupralandAdapter:_update_nametag(id, pos)
  local tag = self.avatar_nametags[id]
  if not UE.is_valid(tag) then return end
  local height = self.config.nametag_height or 90
  UE.set_location(tag, { x = pos.x, y = pos.y, z = pos.z + height })
  -- Billboard toward the local player so the name stays readable.
  local pawn = UE.player_pawn()
  local me = pawn and UE.get_location(pawn)
  if me then
    local yaw = math.deg(math.atan(me.y - pos.y, me.x - pos.x))
    UE.set_rotation(tag, { pitch = 0, yaw = yaw, roll = 0 })
  end
end

function SupralandAdapter:spawn_avatar(id, name)
  if self.config.spawn_avatars == false then return end
  if self.avatar_actors[id] then return end
  UE.post(function()
    local class = self._pawn_class()
    if not class then return end
    local pawn = UE.player_pawn()
    local pos = (pawn and UE.get_location(pawn)) or { x = 0, y = 0, z = 0 }
    local proxy = UE.spawn_actor(class, pos, { pitch = 0, yaw = 0, roll = 0 })
    if not proxy then
      Log.warn("avatar spawn failed for", id, "(see docs/LIMITATIONS.md)")
      return
    end
    -- Neuter the proxy so it is purely visual: no collision, no input, no AI.
    pcall(function() proxy:SetActorEnableCollision(false) end)
    pcall(function() proxy:SetActorTickEnabled(false) end)
    pcall(function() proxy.bUseControllerRotationYaw = false end)
    pcall(function()
      local pc = UE.player_controller()
      if pc then proxy:DetachFromControllerPendingDestroy() end
    end)
    pcall(function() proxy:Rename(nil, nil, 0) end)
    self.avatar_actors[id] = proxy
    self:_spawn_nametag(id, name, pos)
    Log.info("spawned avatar proxy for", id, name or "")
  end)
end

function SupralandAdapter:update_avatar(id, xf)
  -- Idle fast path: a standing-still remote player needs no SetActorLocation /
  -- Rotation / nametag-follow writes. Skip the whole game-thread action.
  if pose_close(xf, self.avatar_last[id]) then return end
  UE.post(function()
    local proxy = self.avatar_actors[id]
    if not UE.is_valid(proxy) then return end
    if xf.pos then
      UE.set_location(proxy, xf.pos)
      self:_update_nametag(id, xf.pos)
    end
    if xf.rot then UE.set_rotation(proxy, xf.rot) end
    self.avatar_last[id] = { pos = xf.pos, rot = xf.rot }
  end)
end

function SupralandAdapter:despawn_avatar(id)
  local proxy = self.avatar_actors[id]
  local tag = self.avatar_nametags[id]
  if proxy or tag then
    UE.post(function()
      if proxy then UE.destroy_actor(proxy) end
      if tag then UE.destroy_actor(tag) end
    end)
  end
  self.avatar_actors[id] = nil
  self.avatar_nametags[id] = nil
  self.avatar_last[id] = nil
end

-- ---- world enumeration / reading ----
function SupralandAdapter:_read_props(actor, cat)
  if cat.read then
    local ok, p = pcall(cat.read, actor, UE)
    if ok then return p or {} end
    return {}
  end
  local props = {}
  for _, entry in ipairs(cat.props or {}) do
    local name = type(entry) == "table" and entry.name or entry
    local key = type(entry) == "table" and (entry.key or entry.name) or entry
    local v = UE.read_prop(actor, name)
    if v ~= nil then
      -- Normalize UE bool/number to plain Lua values.
      if type(v) == "boolean" or type(v) == "number" then
        props[key] = v
      elseif type(v) == "string" then
        props[key] = v
      end
    end
  end
  return props
end

-- ---- unified actor walk (world + dynamics in one pass) ----
-- One FindAllOf per cycle; the per-actor classification (class name + category +
-- full name) is the expensive part, so it is spread across pump ticks in the
-- incremental form. This removes the periodic full-level walk that froze a frame
-- every rescan. Start / client fallback use the synchronous full form.

function SupralandAdapter:_walk_begin()
  self._walk_list = UE.all_actors()
  self._walk_n = #self._walk_list
  self._last_total_actors = self._walk_n   -- diagnostic: total actors in level
  self._walk_cursor = 0
  self._walk_world = {}
  self._walk_dyn = {}
end

-- Advance the walk by up to `budget` actors. Returns true when the cycle ends.
function SupralandAdapter:_walk_step(budget)
  if not self._walk_list then self:_walk_begin() end
  local list, n = self._walk_list, self._walk_n
  local stop = math.min(n, self._walk_cursor + budget)
  for i = self._walk_cursor + 1, stop do
    local actor = list[i]
    if UE.is_valid(actor) then
      -- Cached classification: class-name reflection is the expensive part, so
      -- reuse it across rescans (same actors => same class). false = no match.
      local cat = self._actor_cat[actor]
      if cat == nil then
        cat = self.bindings.match_category(UE.class_name(actor)) or false
        self._actor_cat[actor] = cat
      end
      if cat then
        local id = UE.full_name(actor)
        if id then
          if cat.dynamic then self._walk_dyn[id] = { actor = actor, cat = cat } end
          -- dynamic_only categories skip the discrete world channel.
          if not cat.dynamic_only then self._walk_world[id] = { actor = actor, cat = cat } end
        end
      end
    end
  end
  self._walk_cursor = stop
  if stop >= n then
    self._walk_list = nil   -- cycle complete; accumulators stay readable
    return true
  end
  return false
end

-- Synchronous full walk (host start / client fallback). One-time cost.
function SupralandAdapter:_full_walk()
  self:_walk_begin()
  while self._walk_list do self:_walk_step(0x7fffffff) end
  return self._walk_world, self._walk_dyn
end

-- World-only full scan (client index fallback / diagnostics).
function SupralandAdapter:_scan()
  return (self:_full_walk())
end

-- Commit a dynamics classification: refresh dyn_index + dyn_list, drop stale ids.
function SupralandAdapter:_commit_dynamics(found)
  local seen, list = {}, {}
  for id, info in pairs(found) do
    seen[id] = true
    self.dyn_index[id] = info
    list[#list + 1] = { id = id, type = info.cat.type }
  end
  for id in pairs(self.dyn_index) do
    if not seen[id] then
      self.dyn_index[id] = nil; self.dyn_puppeted[id] = nil; self.dyn_applied[id] = nil
    end
  end
  self.dyn_list = list
end

-- ---- dynamic entities (host simulates; clients puppet) ----
-- Returns the cached dynamic id list, kept fresh by the incremental walk (so the
-- periodic call is cheap — no full-level walk). The first call, before any walk
-- has run, does one synchronous full walk to seed it.
function SupralandAdapter:enumerate_dynamics()
  UE.on_game_thread(function()
    if not self.dyn_list then
      local _, dyn = self:_full_walk()
      self:_commit_dynamics(dyn)
    end
  end)
  return self.dyn_list or {}
end

function SupralandAdapter:sample_dynamic(id)
  local ok, s = UE.on_game_thread(function()
    local info = self.dyn_index[id]
    if not info or not UE.is_valid(info.actor) then return nil end
    local pos = UE.get_location(info.actor)
    if not pos then return nil end
    return {
      pos = pos,
      rot = UE.get_rotation(info.actor) or { pitch = 0, yaw = 0, roll = 0 },
      vel = UE.get_velocity(info.actor) or { x = 0, y = 0, z = 0 },
    }
  end)
  if ok then return s end
  return nil
end

-- Client: position a dynamic puppet. On first apply, neuter local simulation
-- (AI / physics) so the network transform drives it instead of fighting it.
function SupralandAdapter:apply_dynamic(id, xf, _etype)
  -- Idle fast path: skip the game-thread action entirely when the pose has not
  -- changed since the last write (a resting enemy / physics block).
  if self.dyn_puppeted[id] and pose_close(xf, self.dyn_applied[id]) then return end
  UE.post(function()
    local info = self.dyn_index[id]
    if not info or not UE.is_valid(info.actor) then
      -- Try to locate it (may have streamed in since the last enumeration).
      self:enumerate_dynamics()
      info = self.dyn_index[id]
      if not info or not UE.is_valid(info.actor) then return end
    end
    local actor = info.actor
    if not self.dyn_puppeted[id] then
      self.dyn_puppeted[id] = true
      pcall(function() actor:DetachFromControllerPendingDestroy() end) -- stop AI input
      pcall(function()
        local root = actor.RootComponent
        if root then root:SetSimulatePhysics(false) end
      end)
      pcall(function() actor:SetActorEnableCollision(true) end)
    end
    if xf.pos then UE.set_location(actor, xf.pos) end
    if xf.rot then UE.set_rotation(actor, xf.rot) end
    self.dyn_applied[id] = { pos = xf.pos, rot = xf.rot }
  end)
end

function SupralandAdapter:remove_dynamic(id)
  -- Stop puppeting; discrete death/removal is handled by the world channel.
  self.dyn_puppeted[id] = nil
  self.dyn_applied[id] = nil
end

-- ---- player vitals ----

function SupralandAdapter:sample_local_vitals()
  local ok, v = UE.on_game_thread(function()
    local pawn = UE.player_pawn()
    if not pawn then return nil end
    local hp = UE.read_prop(pawn, "Health")
    if type(hp) ~= "number" then return nil end
    local maxhp = UE.read_prop(pawn, "MaxHealth")
    return { hp = hp, maxhp = type(maxhp) == "number" and maxhp or hp }
  end)
  if ok then return v end
  return nil
end

function SupralandAdapter:set_avatar_vitals(id, hp, maxhp)
  self.avatar_vitals[id] = { hp = hp, maxhp = maxhp }
end

function SupralandAdapter:enumerate_world()
  local out = {}
  UE.on_game_thread(function()
    -- One full walk seeds both the world index and the dynamic list at start.
    local found, dyn = self:_full_walk()
    self.actor_index = found
    self.tracked = {}
    for id, info in pairs(found) do
      local props = self:_read_props(info.actor, info.cat)
      self.tracked[id] = { actor = info.actor, cat = info.cat, last_props = props }
      out[#out + 1] = { id = id, type = info.cat.type, props = props }
    end
    self:_commit_dynamics(dyn)
    self.last_scan = self:now()
  end)
  Log.info("world scan:", #out, "syncable actors of", self._last_total_actors or 0, "total in level")
  if #out == 0 then
    Log.warn("No syncable actors matched. Load a save (be in-world), then run 'so.dumpactors'")
    Log.warn("to list real class names and calibrate game/bindings.lua (see docs/CALIBRATION.md).")
  end
  return out
end

function SupralandAdapter:read_entity(id)
  local t = self.tracked[id]
  if not t or not UE.is_valid(t.actor) then return nil end
  return { type = t.cat.type, props = self:_read_props(t.actor, t.cat) }
end

-- ---- client: apply replicated world state ----
-- The client index is built ONCE synchronously at join (a one-time load hitch),
-- then kept fresh by the incremental walk that already runs in poll_intents.
-- _find_actor NEVER does a synchronous full walk: a missing id just kicks the
-- incremental walk (throttled) and applies on a later snapshot / resync. This
-- removes the repeated full-level freezes when a world snapshot references many
-- not-yet-indexed ids.
function SupralandAdapter:_client_rescan()
  local now = self:now()
  if now - (self._last_client_scan or 0) < self.client_scan_interval then return end
  self._last_client_scan = now
  -- Force the incremental walk to (re)start on the next poll_intents; do NOT
  -- walk synchronously here (that froze a frame).
  if not self._walk_list then self.last_scan = 0 end
end

function SupralandAdapter:_ensure_index()
  if next(self.actor_index) == nil and not self._index_seeded then
    self._index_seeded = true
    UE.on_game_thread(function() self.actor_index = self:_scan() end)  -- one-time
  end
end

function SupralandAdapter:_find_actor(id)
  local info = self.actor_index[id]
  if info and UE.is_valid(info.actor) then return info end
  self:_client_rescan()
  info = self.actor_index[id]
  if info and UE.is_valid(info.actor) then return info end
  return nil
end

function SupralandAdapter:_apply_props(actor, cat, props)
  if cat.apply then
    pcall(cat.apply, actor, props, UE)
    return
  end
  for _, entry in ipairs(cat.props or {}) do
    local name = type(entry) == "table" and entry.name or entry
    local key = type(entry) == "table" and (entry.key or entry.name) or entry
    if props[key] ~= nil then
      UE.write_prop(actor, name, props[key])
    end
  end
end

function SupralandAdapter:apply_entity(id, entity)
  UE.post(function()
    self:_ensure_index()
    local info = self:_find_actor(id)
    if not info then return end
    local cat = info.cat
    self:_apply_props(info.actor, cat, entity.props or {})
    -- Suppress echo: remember what we just applied.
    self.tracked[id] = { actor = info.actor, cat = cat, last_props = entity.props or {} }
  end)
end

function SupralandAdapter:remove_entity(id)
  UE.post(function()
    local info = self:_find_actor(id)
    if not info then return end
    local actor = info.actor
    if info.cat.on_remove == "destroy" then
      UE.destroy_actor(actor)
    else -- "hide": make invisible + non-interactive without destroying level state
      pcall(function() actor:SetActorHiddenInGame(true) end)
      pcall(function() actor:SetActorEnableCollision(false) end)
    end
    self.tracked[id] = nil
  end)
end

-- ---- progression ----
-- UE4SS can return non-plain values for some properties (bitfield bools come
-- back as TrivialObject userdata, enums/structs as userdata). Only plain Lua
-- booleans/numbers/strings are safe to replicate / JSON-encode, so filter.
local function plain(v)
  local t = type(v)
  if t == "boolean" or t == "number" or t == "string" then return v end
  return nil
end

function SupralandAdapter:read_progression()
  -- Seed the host's shared progression from the local player's current values.
  local ok, state = UE.on_game_thread(function()
    local st = { flags = {}, gset = {}, counters = {}, lww = {} }
    local pawn = UE.player_pawn()
    if not pawn then return st end
    for _, f in ipairs(self.bindings.progress_fields) do
      if f.prop then
        local v = plain(UE.read_prop(pawn, f.prop))
        if v ~= nil then
          if f.kind == "flag" and v == true then
            st.flags[f.key] = true
          elseif f.kind == "count" and type(v) == "number" then
            st.counters[f.key] = { [self.pid] = { p = v, n = 0 } }
          elseif f.kind == "lww" then
            st.lww[f.key] = { v = v, ts = os.time(), node = self.pid }
          end
          self.progress_last[f.key] = v
        end
      end
    end
    return st
  end)
  if ok and state then return state end
  return { flags = {}, gset = {}, counters = {}, lww = {} }
end

function SupralandAdapter:apply_progression(state)
  if not state then return end
  UE.post(function()
    local pawn = UE.player_pawn()
    if not pawn then return end
    for _, f in ipairs(self.bindings.progress_fields) do
      if f.share then
        if f.kind == "flag" then
          if state.flags and state.flags[f.key] then UE.write_prop(pawn, f.prop, true) end
        elseif f.kind == "count" then
          local total = 0
          if state.counters and state.counters[f.key] then
            for _, pn in pairs(state.counters[f.key]) do total = total + (pn.p - pn.n) end
          end
          UE.write_prop(pawn, f.prop, total)
          self.progress_last[f.key] = total
        elseif f.kind == "lww" then
          local e = state.lww and state.lww[f.key]
          if e then UE.write_prop(pawn, f.prop, e.v); self.progress_last[f.key] = e.v end
        end
      end
    end
  end)
end

-- ---- intents: detect local world + progression changes ----
function SupralandAdapter:poll_intents()
  local q = self.intent_queue
  self.intent_queue = {}
  local now = self:now()

  UE.on_game_thread(function()
    -- Periodic rescan for newly streamed/spawned actors, done INCREMENTALLY:
    -- start a walk every rescan_interval, then classify only scan_budget actors
    -- per pump tick (world + dynamics together). A big level no longer freezes a
    -- frame on a full walk; the cycle completes over a couple of seconds.
    if not self._walk_list and now - self.last_scan >= self.rescan_interval then
      self.last_scan = now
      self:_walk_begin()
    end
    if self._walk_list and self:_walk_step(self.scan_budget) then
      for id, info in pairs(self._walk_world) do
        self.actor_index[id] = info
        if not self.tracked[id] then
          local props = self:_read_props(info.actor, info.cat)
          self.tracked[id] = { actor = info.actor, cat = info.cat, last_props = props }
          q[#q + 1] = { kind = "set_entity", id = id, type = info.cat.type, props = props }
        end
      end
      self:_commit_dynamics(self._walk_dyn)
    end

    -- Detect changes / removals among tracked actors. Rate-limited (world_poll_hz)
    -- and budgeted (world_poll_budget per pass, round-robin cursor) so polling a
    -- large world never reads thousands of properties in one game-thread frame.
    -- Discrete state (doors/chests/coins) tolerates a few Hz; changes/removals
    -- surface within a couple of seconds even for big worlds.
    if now - self.last_world_poll >= self.world_poll_interval then
      self.last_world_poll = now
      local ids = {}
      for id in pairs(self.tracked) do ids[#ids + 1] = id end
      local n = #ids
      if n > 0 then
        local budget = math.min(self.world_poll_budget, n)
        for _ = 1, budget do
          self.world_cursor = (self.world_cursor % n) + 1
          local id = ids[self.world_cursor]
          local t = self.tracked[id]
          if t then
            if not UE.is_valid(t.actor) then
              q[#q + 1] = { kind = "remove_entity", id = id }
              self.tracked[id] = nil
            else
              local props = self:_read_props(t.actor, t.cat)
              if not props_equal(props, t.last_props) then
                local prev = t.last_props
                -- One-shot triggers (cutscene start / secret reveal) + pooled discovery.
                local ev = self.bindings.detect_event and self.bindings.detect_event(t.cat, prev, props)
                if ev then
                  q[#q + 1] = { kind = "event", name = ev, data = { id = id, type = t.cat.type } }
                  if t.cat.progress_member_key then
                    q[#q + 1] = { kind = "progress", op = "member", key = t.cat.progress_member_key, member = id }
                  end
                end
                t.last_props = props
                q[#q + 1] = { kind = "set_entity", id = id, type = t.cat.type, props = props }
              end
            end
          end
        end
      end
      -- Detect progression changes on the local player. Same rate gate as the
      -- world poll: a few Hz is plenty for coins/story flags, and it avoids
      -- reading the pawn's properties on every single pump tick.
      local pawn = UE.player_pawn()
      if pawn then
        for _, f in ipairs(self.bindings.progress_fields) do
          if f.prop then
            local v = plain(UE.read_prop(pawn, f.prop))
            if v ~= nil and v ~= self.progress_last[f.key] then
              local prev = self.progress_last[f.key]
              self.progress_last[f.key] = v
              if f.kind == "flag" and v == true then
                q[#q + 1] = { kind = "progress", op = "flag", key = f.key }
              elseif f.kind == "count" and type(v) == "number" then
                local delta = v - (type(prev) == "number" and prev or 0)
                if delta ~= 0 then q[#q + 1] = { kind = "progress", op = "count", key = f.key, delta = delta } end
              elseif f.kind == "lww" then
                q[#q + 1] = { kind = "progress", op = "lww", key = f.key, value = v, ts = os.time() }
              end
            end
          end
        end
      end
    end
  end)

  return q
end

-- Queue a one-shot event (e.g. from a UI action or a hooked cutscene).
function SupralandAdapter:queue_event(name, data)
  self.intent_queue[#self.intent_queue + 1] = { kind = "event", name = name, data = data }
end

function SupralandAdapter:apply_event(name, data)
  -- Calibrated client-side handler wins (play the sequence / reveal effect).
  local handler = self.bindings.events and self.bindings.events[name]
  if type(handler) == "function" then
    local ok, err = pcall(handler, data, UE)
    if not ok then Log.warn("event handler error:", name, err) end
    return
  end
  -- Sensible defaults so co-op players still see story / secret moments.
  if name == "cutscene" then
    self:notify("Host triggered a cutscene")
  elseif name == "secret_revealed" then
    self:notify("Secret passage revealed!")
  else
    Log.info("event:", name)
  end
end

function SupralandAdapter:notify(text)
  Log.info(text)
  UE.post(function()
    local ks = UE.kismet_system()
    local pc = UE.player_controller()
    if ks and pc then
      pcall(function() ks:PrintString(pc, "[Co-op] " .. tostring(text), true, false, { R = 0.3, G = 0.8, B = 1.0, A = 1.0 }, 4.0) end)
    end
  end)
end

return SupralandAdapter