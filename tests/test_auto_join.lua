-- Join-from-menu (v0.7.9): the AutoJoin state machine opens the world map when
-- a join is requested in the main menu, waits for the pawn, then joins exactly
-- once. Pure logic with injected engine callbacks (no UE4SS needed).
local H = require("harness")
local AutoJoin = require("game.auto_join")

local function env(opts)
  opts = opts or {}
  local e = {
    t = 0,
    pawn = opts.pawn or false,
    level = (opts.level == nil) and "mainmenu" or (opts.level or nil),
    opened = {},          -- list of map names passed to open_level
    joins = {},           -- list of {ip, port}
    notes = {},
    config = opts.config or {},
  }
  e.aj = AutoJoin.new({
    config = e.config,
    in_game = function() return e.pawn end,
    level_name = function() return e.level end,
    open_level = function(map) e.opened[#e.opened + 1] = map; return true end,
    join = function(ip, port) e.joins[#e.joins + 1] = { ip = ip, port = port } end,
    notify = function(text) e.notes[#e.notes + 1] = text end,
    now = function() return e.t end,
  })
  return e
end

H.test("autojoin: in-game request is handled directly (no auto-enter)", function()
  local e = env({ pawn = true })
  H.eq(e.aj:request("26.1.2.3", 27015), false, "caller joins directly")
  H.eq(e.aj:is_pending(), false, "nothing pending")
  e.aj:update()
  H.eq(#e.opened, 0, "no map opened")
  H.eq(#e.joins, 0, "state machine does not join by itself")
end)

H.test("autojoin: menu request opens the default map and joins when the pawn appears", function()
  local e = env({ level = "MainMenu" })
  H.ok(e.aj:request("26.1.2.3", 27015), "request accepted from the menu")
  H.ok(e.aj:is_pending(), "pending")
  e.aj:update()
  H.eq(e.opened, { "Map" }, "base game map 'Map' opened")
  H.eq(#e.joins, 0, "not joined yet (still loading)")
  -- World finishes loading.
  e.t = 3; e.pawn = true; e.level = "map"
  e.aj:update()
  H.eq(e.joins, { { ip = "26.1.2.3", port = 27015 } }, "joined with the original ip/port")
  H.eq(e.aj:is_pending(), false, "latched after join")
  e.aj:update()
  H.eq(#e.joins, 1, "join fires exactly once")
end)

H.test("autojoin: respects the retry delay between map attempts", function()
  local e = env({ config = { game_maps = { "Map", "Crash" }, menu_enter_retry = 6 } })
  e.aj:request("26.1.2.3", nil)
  e.aj:update()
  H.eq(e.opened, { "Map" }, "first candidate opened")
  e.t = 2; e.aj:update()
  H.eq(#e.opened, 1, "no second open before the retry delay")
  e.t = 6; e.aj:update()
  H.eq(e.opened, { "Map", "Crash" }, "second candidate after the delay")
  e.t = 20; e.aj:update()
  H.eq(#e.opened, 2, "candidates are not retried endlessly")
end)

H.test("autojoin: explicit game_map wins over the candidate list", function()
  local e = env({ config = { game_map = "Crash", game_maps = { "Map" } } })
  e.aj:request("26.1.2.3", nil)
  e.aj:update()
  H.eq(e.opened, { "Crash" }, "configured map opened")
end)

H.test("autojoin: non-menu level without a pawn is treated as loading (no map open)", function()
  local e = env({ level = "map", pawn = false })
  e.aj:request("26.1.2.3", nil)
  e.aj:update()
  e.t = 5; e.aj:update()
  H.eq(#e.opened, 0, "never reopens the map while a game level is loading")
  e.pawn = true
  e.aj:update()
  H.eq(#e.joins, 1, "joins once the pawn is back (respawn / travel)")
end)

H.test("autojoin: unknown level name does not open a map unless game_map is set", function()
  local e = env({ level = false })   -- level_name() returns nil
  e.aj:request("26.1.2.3", nil)
  e.aj:update()
  H.eq(#e.opened, 0, "safe: no blind map open")
  local e2 = env({ level = false, config = { game_map = "Map" } })
  e2.aj:request("26.1.2.3", nil)
  e2.aj:update()
  H.eq(e2.opened, { "Map" }, "explicit game_map opts into opening anyway")
end)

H.test("autojoin: gives up after the timeout with a helpful message", function()
  local e = env({ config = { menu_enter_timeout = 10 } })
  e.aj:request("26.1.2.3", nil)
  e.t = 11; e.aj:update()
  H.eq(e.aj:is_pending(), false, "pending cleared on timeout")
  H.eq(#e.joins, 0, "no join after giving up")
  H.ok(e.notes[#e.notes]:find("Load a save"), "tells the user what to do")
end)

H.test("autojoin: disabled via auto_enter_world=false", function()
  local e = env({ config = { auto_enter_world = false } })
  H.eq(e.aj:request("26.1.2.3", nil), false, "request declined")
  e.aj:update()
  H.eq(#e.opened, 0, "nothing opened")
end)

H.test("autojoin: a new request replaces the pending one; cancel clears it", function()
  local e = env()
  e.aj:request("26.1.1.1", 1111)
  e.aj:request("26.2.2.2", 2222)
  e.pawn = true
  e.aj:update()
  H.eq(e.joins, { { ip = "26.2.2.2", port = 2222 } }, "latest request wins")
  e.aj:request("26.3.3.3", nil)
  e.aj:cancel()
  H.eq(e.aj:is_pending(), false, "cancel clears the request")
  e.aj:update()
  H.eq(#e.joins, 1, "cancelled request never joins")
end)

H.test("autojoin: menu pattern covers splash/title/frontend levels", function()
  for _, lvl in ipairs({ "DLC2_Menu", "DLC2_Splash", "TitleScreen", "Frontend", "StartMenu" }) do
    local e = env({ level = lvl })
    e.aj:request("26.1.2.3", nil)
    e.aj:update()
    H.eq(#e.opened, 1, "map opened from " .. lvl)
  end
end)

return H
