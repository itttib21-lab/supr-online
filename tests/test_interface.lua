-- In-game interface: the pure HUD view-model, and the UMG overlay driven through
-- the real game/ue.lua wrappers with fake UE4SS globals (StaticFindObject /
-- StaticConstructObject / FText / ExecuteInGameThread). Verifies the panel builds,
-- shows live status, toggles visibility, and falls back to on-screen text when
-- UMG construction is unavailable.
local H = require("harness")
local HudModel = require("ui.hud_model")

-- ---- pure view-model ----
H.test("interface: status lines describe an offline session", function()
  local lines = HudModel.status_lines({ bridge_alive = false, in_game = false, session = nil, default_ip = "26.0.0.1" })
  local blob = table.concat(lines, "\n")
  H.ok(blob:find("NOT running", 1, true), "flags bridge down")
  H.ok(blob:find("Session: offline", 1, true), "shows offline")
  H.ok(blob:find("26.0.0.1", 1, true), "hints the join IP")
end)

H.test("interface: status lines describe a host session with peers", function()
  local lines = HudModel.status_lines({
    bridge_alive = true, in_game = true,
    session = { role = "host", id = "host", world_count = 42, coins = 7, rtt = 12,
      peers = { { name = "Host", you = true }, { name = "Alice" } } },
  })
  local blob = table.concat(lines, "\n")
  H.ok(blob:find("HOST", 1, true), "shows HOST role")
  H.ok(blob:find("Players (2)", 1, true), "counts peers")
  H.ok(blob:find("Alice", 1, true), "lists peer name")
  H.ok(blob:find("(you)", 1, true), "marks self")
  H.ok(blob:find("42", 1, true), "shows world count")
end)

H.test("interface: compact indicator + help reference", function()
  local off = HudModel.compact({ bridge_alive = true, session = nil })
  H.ok(off:find("offline", 1, true), "compact offline")
  local on = HudModel.compact({ session = { role = "join", coins = 3, peers = { {}, {} } } })
  H.ok(on:find("CLIENT", 1, true), "compact client role")
  H.ok(on:find("players 2", 1, true), "compact peer count")
  local help = table.concat(HudModel.help_lines({ keybinds = { menu = "F6", host = "F7" } }), "\n")
  H.ok(help:find("F6", 1, true), "help lists menu key")
  H.ok(help:find("so.join", 1, true), "help lists console join")
end)

-- ---- fake UE4SS object graph ----
local function fake_obj(kind)
  local o = { _kind = kind, _valid = true, Font = { Size = 0 }, _prints = 0 }
  function o:IsValid() return self._valid end
  function o:SetText(t) self._text = t end
  function o:SetVisibility(v) self._visibility = v end
  function o:AddToViewport(z) self._viewport = z end
  function o:SetOwningPlayer(pc) self._owner = pc end
  function o:RemoveFromParent() self._removed = true end
  function o:AddChild(_child) return fake_obj("slot") end
  function o:AddChildToVerticalBox(_child) return fake_obj("slot") end
  function o:PrintString(_pc, line, ...) self._prints = self._prints + 1; self._last = line; return true end
  -- Any other UMG setter is a harmless no-op.
  return setmetatable(o, { __index = function() return function() end end })
end

-- Install fake globals; returns a restore fn. umg=false makes UMG classes missing.
local function install_ue(umg)
  local saved = {}
  local names = { "RegisterKeyBind", "ExecuteInGameThread", "FindFirstOf",
                  "StaticFindObject", "StaticConstructObject", "FText" }
  for _, n in ipairs(names) do saved[n] = _G[n] end
  local pc = fake_obj("pc")
  local ks = fake_obj("ks")
  _G.RegisterKeyBind = function() end
  _G.ExecuteInGameThread = function(fn) fn() end
  _G.FindFirstOf = function() return pc end
  _G.StaticFindObject = function(path)
    if path:find("/Script/UMG", 1, true) then
      if not umg then return nil end
      return fake_obj("class")
    end
    if path:find("KismetSystemLibrary", 1, true) then return ks end
    return fake_obj("class")
  end
  _G.StaticConstructObject = function(class, _outer) return fake_obj(class and class._kind or "widget") end
  _G.FText = function(s) return s end
  local function restore() for _, n in ipairs(names) do _G[n] = saved[n] end end
  return restore, pc, ks
end

local function fake_controller(session)
  return {
    config = { default_host_ip = "26.0.0.1", keybinds = { menu = "F6", host = "F7" } },
    bridge_alive = function() return true end,
    in_game = function() return true end,
    get_session = function() return session end,
  }
end

H.test("interface: UMG panel builds, shows status, and toggles", function()
  local restore = install_ue(true)
  local Overlay = require("ui.overlay")
  local session = { role = "host", id = "host", world_count = 5, coins = 2, rtt = 8,
    peers = { { name = "Host", you = true } } }
  local ov = Overlay.new(fake_controller(session), { default_host_ip = "26.0.0.1" })
  ov:show()
  H.ok(ov.built, "panel constructed")
  H.ok(not ov.failed, "no fallback triggered")
  H.ok(ov.widget and ov.widget._viewport == 1000, "added to viewport")
  H.eq(ov.widget._visibility, 0, "visible after show")
  H.ok(ov.status_text, "status text block exists")
  H.ok(ov.status_text._text and ov.status_text._text:find("HOST", 1, true), "status shows HOST")

  -- Refresh updates the live status text.
  session.coins = 99
  ov:refresh(1000)
  H.ok(ov.status_text._text:find("99", 1, true), "refresh picked up new coin count")

  -- Toggle hides; toggle again shows.
  ov:toggle()
  H.ok(not ov.visible, "hidden after toggle")
  H.eq(ov.widget._visibility, 2, "visibility Hidden")
  ov:toggle()
  H.ok(ov.visible, "shown after second toggle")
  H.eq(ov.widget._visibility, 0, "visibility Visible again")

  ov:destroy()
  H.ok(ov.widget == nil and not ov.built, "destroy clears the panel")
  restore()
end)

H.test("interface: falls back to on-screen text when UMG is unavailable", function()
  local restore, _pc, ks = install_ue(false)
  package.loaded["ui.overlay"] = nil
  local Overlay = require("ui.overlay")
  local ov = Overlay.new(fake_controller(nil), { default_host_ip = "26.0.0.1" })
  ov:show()
  H.ok(ov.failed, "UMG build failed -> fallback")
  H.ok(not ov.built, "no widget built")
  H.ok(ks._prints > 0, "interface drawn via PrintString fallback")
  H.ok(ks._last ~= nil, "fallback emitted text")
  restore()
  package.loaded["ui.overlay"] = nil
end)

return H