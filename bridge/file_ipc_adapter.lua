-- Bridge-side GameAdapter. The replication engine runs in the bridge process;
-- this adapter feeds it game state received from the UE4SS mod over the file
-- mailbox, and sends back apply-commands + high-rate state for the mod to render.
--
--   up_state  (mod->bridge snapshot): transform, world_scan, progression_seed
--   up_events (mod->bridge mailbox):  intents (world/progression changes)
--   down_cmds (bridge->mod mailbox):  apply_entity / remove_entity / event / notify
--   down_state(bridge->mod snapshot): avatars, progression, status (latest-wins)
local Class = require("util.class")
local GameAdapter = require("game.adapter")
local IPC = require("util.ipc")

local FileIpcAdapter = Class.extend(GameAdapter)

local function now_seconds()
  local ok, socket = pcall(require, "socket")
  if ok and socket.gettime then return socket.gettime() end
  return os.clock()
end

function FileIpcAdapter:ctor(dir)
  self.dir = dir
  self.up_state = IPC.snapshot(dir .. "/up_state.json")
  self.up_events = IPC.mailbox(dir .. "/up_events.jsonl")
  self.down_cmds = IPC.mailbox(dir .. "/down_cmds.jsonl")
  self.down_state = IPC.snapshot(dir .. "/down_state.json")
  self.control = IPC.snapshot(dir .. "/control.json")
  self.avatar_names = {}
  self.avatar_xforms = {}
  self.progression_state = nil
  self.pid = "bridge"
  self.pname = "Player"
end

function FileIpcAdapter:local_player_id() return self.pid end
function FileIpcAdapter:local_player_name() return self.pname end
function FileIpcAdapter:now() return now_seconds() end

function FileIpcAdapter:sample_local_transform()
  local s = self.up_state:read()
  if s and s.transform then return s.transform end
  return { pos = { x = 0, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } }
end

function FileIpcAdapter:enumerate_world()
  local s = self.up_state:read()
  if s and s.world_scan then return s.world_scan end
  return {}
end

function FileIpcAdapter:read_progression()
  local s = self.up_state:read()
  if s and s.progression_seed then return s.progression_seed end
  return {}
end

function FileIpcAdapter:poll_intents()
  local msgs = self.up_events:read_new()
  self.up_events:ack()
  local out = {}
  for _, m in ipairs(msgs) do
    if m.intent then out[#out + 1] = m.intent end
  end
  return out
end

function FileIpcAdapter:apply_entity(id, entity)
  self.down_cmds:append({ op = "apply_entity", id = id, entity = entity })
end
function FileIpcAdapter:remove_entity(id)
  self.down_cmds:append({ op = "remove_entity", id = id })
end
function FileIpcAdapter:spawn_avatar(id, name)
  self.avatar_names[id] = name or id
end
function FileIpcAdapter:update_avatar(id, xf)
  self.avatar_xforms[id] = xf
end
function FileIpcAdapter:despawn_avatar(id)
  self.avatar_names[id] = nil
  self.avatar_xforms[id] = nil
end
function FileIpcAdapter:apply_progression(state)
  self.progression_state = state
end
function FileIpcAdapter:apply_event(name, data)
  self.down_cmds:append({ op = "event", name = name, data = data })
end
function FileIpcAdapter:notify(text)
  self.down_cmds:append({ op = "notify", text = text })
end

-- Called once per bridge tick to publish latest-wins state to the mod.
function FileIpcAdapter:flush(session)
  local peers = session and session:peer_list() or {}
  self.down_state:write({
    running = session and session.running or false,
    role = session and session.role or nil,
    id = session and session.id or nil,
    peers = peers,
    world_count = session and session.world:count() or 0,
    coins = session and session.progression:count("coins") or 0,
    rtt = session and session.stats.rtt or nil,
    names = self.avatar_names,
    avatars = self.avatar_xforms,
    progression = self.progression_state,
  })
  self.down_cmds:compact(512)
end

return FileIpcAdapter