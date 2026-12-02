-- Auto-enter the world when a join is requested from the main menu (v0.7.9).
--
-- so.join / F8 in the menu used to just warn "load into the game world first".
-- Now the request is remembered, the game world map is opened automatically
-- (base Supraland's map is "Map" — /Game/FirstPersonBP/Maps/Map), and once the
-- local pawn exists the join proceeds normally (bridge start -> WELCOME ->
-- teleport to the host's starting-house spawn point).
--
-- Pure state machine: all engine access goes through injected callbacks, so it
-- is unit-testable headless. The owner calls :update() from the game-thread
-- pump; :request() replaces any previous pending request.
--
-- deps = {
--   in_game()    -> bool          local pawn exists (world loaded)
--   level_name() -> string|nil    current level, lowercased
--   open_level(map) -> bool       console 'open <map>'
--   join(ip, port)                perform the actual join (world is ready)
--   notify(text)                  user-visible progress message
--   now()        -> seconds
--   config       -> table         auto_enter_world / game_map / game_maps /
--                                 menu_level_pattern / menu_enter_timeout /
--                                 menu_enter_retry
-- }
local AutoJoin = {}
AutoJoin.__index = AutoJoin

function AutoJoin.new(deps)
  return setmetatable({ d = deps, pending = nil }, AutoJoin)
end

-- `pattern` is a '|'-separated list of plain substrings (Lua patterns have no
-- alternation, so match each alternative literally).
local function menu_like(name, pattern)
  if not name or name == "" then return false end
  name = name:lower()
  for alt in (pattern or ""):gmatch("[^|]+") do
    if name:find(alt, 1, true) then return true end
  end
  return false
end

-- Remember a join request made while not in-world. Returns true when the
-- request was accepted (auto-enter enabled); false when the caller should
-- handle it directly (already in game, or the feature is disabled).
function AutoJoin:request(ip, port)
  local d = self.d
  local cfg = d.config or {}
  if cfg.auto_enter_world == false then return false end
  if d.in_game() then return false end
  self.pending = { ip = ip, port = port }
  self.tried = {}
  self.next_try = 0
  self.deadline = d.now() + (cfg.menu_enter_timeout or 45)
  d.notify("You are in the menu — loading into the world, then joining " .. tostring(ip) .. " ...")
  return true
end

function AutoJoin:cancel()
  self.pending = nil
end

function AutoJoin:is_pending()
  return self.pending ~= nil
end

-- Drive the state machine (call every pump tick, game thread).
function AutoJoin:update()
  local p = self.pending
  if not p then return end
  local d = self.d
  local cfg = d.config or {}

  -- World is up: complete the join exactly once.
  if d.in_game() then
    self.pending = nil
    d.notify("World loaded — joining " .. tostring(p.ip) .. " ...")
    d.join(p.ip, p.port)
    return
  end

  local t = d.now()
  if t >= self.deadline then
    self.pending = nil
    d.notify("Could not enter the world automatically. Load a save (or set so.set game_map <map>), then so.join again.")
    return
  end
  if t < self.next_try then return end

  -- Only auto-open from a MENU level. No pawn on a non-menu level means a
  -- loading screen / respawn in progress — wait, never reopen the map there.
  local lvl = d.level_name()
  local is_menu = menu_like(lvl, cfg.menu_level_pattern or "menu|splash|title|frontend|start")
  if not is_menu and not (lvl == nil and cfg.game_map) then
    self.next_try = t + 1.0
    return
  end

  -- Pick the next untried map candidate (explicit game_map wins).
  local candidates = cfg.game_map and { cfg.game_map } or cfg.game_maps or { "Map" }
  local map = nil
  for _, m in ipairs(candidates) do
    if not self.tried[m] then map = m; break end
  end
  if not map then
    -- Every candidate was opened already; give the world time to appear.
    self.next_try = t + 2.0
    return
  end
  self.tried[map] = true
  self.next_try = t + (cfg.menu_enter_retry or 6)
  d.notify("Opening world map '" .. map .. "' ...")
  d.open_level(map)
end

return AutoJoin
