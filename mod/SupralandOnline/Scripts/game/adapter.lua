-- GameAdapter: the boundary between the network/sync core and the actual game.
--
-- The replication engine talks ONLY to this interface, never to UE4 directly.
-- That is what lets the whole sync stack run headless in tests (mock adapter)
-- and in-game (Supraland adapter) without changes.
--
-- A concrete adapter must provide:
--
--   Identity / time
--     :local_player_id()            -> stable string id for the local player
--     :local_player_name()          -> display name
--     :now()                        -> monotonic seconds (float)
--
--   Local player sampling (owner-authoritative movement)
--     :sample_local_transform()     -> { pos={x,y,z}, rot={pitch,yaw,roll}, vel={x,y,z} }
--
--   Remote avatars
--     :spawn_avatar(id, name)       -> create a remote player proxy
--     :update_avatar(id, xform)     -> move a remote proxy to a transform
--     :despawn_avatar(id)
--
--   World entities (host reads truth; clients apply replicated state)
--     :enumerate_world()            -> list of { id, type, props } (host, at join/scan)
--     :read_entity(id)              -> { type, props } | nil (host, on change)
--     :apply_entity(id, entity)     -> push replicated entity into the game (client)
--     :remove_entity(id)            -> remove replicated entity from the game (client)
--
--   Progression
--     :read_progression()           -> progression state table (host local slice)
--     :apply_progression(state)     -> reflect merged shared progression into game
--
--   Intents (client -> host requests). The engine calls :poll_intents() each
--   tick to collect local actions the player took that must be authorized.
--     :poll_intents()               -> list of intent tables:
--         { kind="set_entity", id, type, props }
--         { kind="patch_entity", id, type, props }
--         { kind="remove_entity", id }
--         { kind="progress", op, key, ... }   -- flag/member/count/lww
--         { kind="event", name, data }        -- one-shot relayed event
--
--   Events (host -> clients one-shot, e.g. play a sound / trigger a cutscene)
--     :apply_event(name, data)
--
--   UI / diagnostics (optional; default no-ops provided below)
--     :notify(text)
--
-- This base provides no-op defaults so partial adapters (and tests) can override
-- only what they need.
local Class = require("util.class")
local GameAdapter = Class.extend()

function GameAdapter:ctor() end

function GameAdapter:local_player_id() return "player" end
function GameAdapter:local_player_name() return "Player" end
function GameAdapter:now() return os.clock() end

function GameAdapter:sample_local_transform()
  return { pos = { x = 0, y = 0, z = 0 }, rot = { pitch = 0, yaw = 0, roll = 0 }, vel = { x = 0, y = 0, z = 0 } }
end

function GameAdapter:spawn_avatar(_id, _name) end
function GameAdapter:update_avatar(_id, _xform) end
function GameAdapter:despawn_avatar(_id) end

function GameAdapter:enumerate_world() return {} end
function GameAdapter:read_entity(_id) return nil end
function GameAdapter:apply_entity(_id, _entity) end
function GameAdapter:remove_entity(_id) end

-- Dynamic entities (host simulates; clients puppet). Optional.
--   :enumerate_dynamics()   -> list of { id, type }  (host)
--   :sample_dynamic(id)     -> { pos, rot, vel } | nil  (host)
--   :apply_dynamic(id, xform, type)   (client puppet)
--   :remove_dynamic(id)               (client cleanup)
function GameAdapter:enumerate_dynamics() return {} end
function GameAdapter:sample_dynamic(_id) return nil end
function GameAdapter:apply_dynamic(_id, _xform, _type) end
function GameAdapter:remove_dynamic(_id) end

-- Player vitals (health), piggybacked on the avatar channel. Optional.
--   :sample_local_vitals()  -> { hp, maxhp } | nil
--   :set_avatar_vitals(id, hp, maxhp)
function GameAdapter:sample_local_vitals() return nil end
function GameAdapter:set_avatar_vitals(_id, _hp, _maxhp) end

function GameAdapter:read_progression() return {} end
function GameAdapter:apply_progression(_state) end

function GameAdapter:poll_intents() return {} end
function GameAdapter:apply_event(_name, _data) end

function GameAdapter:notify(_text) end

-- Join-at-start spawn. Optional.
--   :get_spawn_point()      -> { x, y, z } | nil   (host: where joiners appear)
--   :set_spawn_point(p)     (bridge: store the host's spawn point for the mod)
--   :teleport_local(pos)    -> bool                (client: jump the local pawn)
function GameAdapter:get_spawn_point() return nil end
function GameAdapter:set_spawn_point(_p) end
function GameAdapter:teleport_local(_pos) return false end

return GameAdapter