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
  local o = { _kind = kind, _valid = true, Font = { Size = 0 }, _prints = 0, _calls = {} }
  function o:IsValid() return self._valid end
  function o:SetText(t) self._text = t end
  function o:SetVisibility(v) self._visibility = v end
  function o:AddToViewport(z) self._viewport = z end
  function o:SetOwningPlayer(pc) self._owner = pc end
  function o:RemoveFromParent() self._removed = true end
  function o:AddChild(_child) local s = fake_obj("slot"); self._last_slot = s; return s end
  function o:AddChildToVerticalBox(_child) local s = fake_obj("slot"); self._last_slot = s; return s end
  function o:PrintString(_pc, line, ...) self._prints = self._prints + 1; self._last = line; return true end
  -- Any other UMG setter is recorded (so tests can assert layout calls) and
  -- otherwise a harmless no-op.
  return setmetatable(o, { __index = function(t, k)
    return function(_, ...) t._calls[#t._calls + 1] = { name = k, args = { ... } } end
  end })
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
  local ov = Overlay.new(fake_controller(session), { default_host_ip = "26.0.0.1", renderer = "umg" })
  ov:show()
  H.ok(ov.built, "panel constructed")
  H.ok(not ov.failed, "no fallback triggered")
  H.ok(ov.widget and ov.widget._viewport == 1000, "added to viewport")
  H.eq(ov.widget._visibility, 0, "visible after show")
  H.ok(ov.status_text, "status text block exists")
  H.ok(ov.status_text._text and ov.status_text._text:find("HOST", 1, true), "status shows HOST")

  -- Regression: the canvas slot must be sized, otherwise the panel collapses to
  -- a tiny background square in the corner (the reported bug). Either auto-size
  -- or an explicit non-zero size fixes it.
  local canvas = ov.widget.WidgetTree.RootWidget
  H.ok(canvas, "canvas is the root widget")
  local slot = canvas._last_slot
  H.ok(slot, "border got a canvas slot")
  local function slot_call(name)
    for _, c in ipairs(slot._calls) do if c.name == name then return c end end
    return nil
  end
  local auto = slot_call("SetAutoSize")
  local size = slot_call("SetSize")
  H.ok((auto and auto.args[1] == true) or (size and size.args[1] and size.args[1].X > 0),
    "canvas slot is sized (auto-size or explicit) so the panel won't collapse")
  -- Regression: the overlay must NOT rewrite the TextBlock Font (doing so drops
  -- FontObject and renders no text). The fake default font stays untouched.
  H.eq(ov.status_text.Font.Size, 0, "engine default font left untouched (no font rewrite)")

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
  local ov = Overlay.new(fake_controller(nil), { default_host_ip = "26.0.0.1", renderer = "umg" })
  ov:show()
  H.ok(ov.failed, "UMG build failed -> fallback")
  H.ok(not ov.built, "no widget built")
  H.ok(ks._prints > 0, "interface drawn via PrintString fallback")
  H.ok(ks._last ~= nil, "fallback emitted text")
  restore()
  package.loaded["ui.overlay"] = nil
end)

-- ---- text renderer (opt-in fallback; no UMG needed) ----
H.test("interface: text renderer draws status + controls via PrintString", function()
  local restore, _pc, ks = install_ue(true)
  package.loaded["ui.overlay"] = nil
  local Overlay = require("ui.overlay")
  local ov = Overlay.new(fake_controller(nil), {
    default_host_ip = "26.0.0.1",
    renderer = "text",
    keybinds = { menu = "F6", host = "F7", join = "F8", leave = "F9", status = "F10" },
  })
  H.eq(ov.renderer, "text", "explicit text renderer selected")
  ov:show()
  H.ok(ov.text_mode, "text mode active")
  H.ok(not ov.built, "no UMG panel built in text mode")
  H.ok(ks._prints > 0, "status + controls drawn via PrintString")
  H.ok(ks._last ~= nil, "text emitted")
  -- A refresh redraws the whole list once (not per-line every frame).
  local before = ks._prints
  ov:refresh(1000)
  H.ok(ks._prints > before, "refresh redraws the text display")
  ov:destroy()
  H.ok(not ov.visible, "destroy hides the interface")
  restore()
  package.loaded["ui.overlay"] = nil
end)

H.test("interface: default renderer is the UMG panel", function()
  local restore = install_ue(true)
  package.loaded["ui.overlay"] = nil
  local Overlay = require("ui.overlay")
  local ov = Overlay.new(fake_controller(nil), { default_host_ip = "26.0.0.1" })
  H.eq(ov.renderer, "umg", "no renderer specified -> umg")
  H.ok(not ov.text_mode, "not in text mode by default")
  ov:destroy()
  restore()
  package.loaded["ui.overlay"] = nil
end)

-- ---- in-interface nickname editor prompt ----
H.test("interface: nickname editor prompt shows in the status block", function()
  local lines = HudModel.status_lines({ bridge_alive = true, in_game = true, session = nil,
    name_entry = "NEW NAME: Bob_   [Enter=ok  Esc=cancel  Backspace=del]" })
  H.ok(lines[1]:find("NEW NAME: Bob_", 1, true), "name-entry prompt is shown first")
  local help = table.concat(HudModel.help_lines({ keybinds = { rename = "F11" } }), "\n")
  H.ok(help:find("F11", 1, true), "help lists the rename key")
  H.ok(help:find("so.rename", 1, true), "help lists so.rename")
end)

-- ---- console command dispatch (regression: so.* + so <cmd>, UE4SS param layout) ----
-- UE4SS matches the first console token EXACTLY and passes the remaining tokens
-- as parameters WITHOUT the command name. Earlier the mod read the subcommand
-- from params[2] (off by one) and only registered "so", so the documented
-- "so.host" did nothing and "so host" printed help. Verify both forms now work.
H.test("interface: console commands dispatch for both 'so <cmd>' and 'so.<cmd>'", function()
  local handlers = {}
  local keybind_count = 0
  local saved = {
    RegisterConsoleCommandHandler = _G.RegisterConsoleCommandHandler,
    RegisterKeyBind = _G.RegisterKeyBind, Key = _G.Key,
  }
  _G.RegisterConsoleCommandHandler = function(name, fn) handlers[name] = fn end
  _G.RegisterKeyBind = function() keybind_count = keybind_count + 1 end
  _G.Key = { F6 = 117, F7 = 118, F8 = 119, F9 = 120, F10 = 121 }

  local calls = {}
  local function rec(name) return function(...) calls[#calls + 1] = { name = name, args = { ... } } end end
  local function last(name)
    for i = #calls, 1, -1 do if calls[i].name == name then return calls[i] end end
    return nil
  end
  local controller = {
    config = { default_host_ip = "26.0.0.1",
      keybinds = { menu = "F6", host = "F7", join = "F8", leave = "F9", status = "F10" } },
    host = rec("host"), join = rec("join"), leave = rec("leave"), status = rec("status"),
    resync = rec("resync"), chat = rec("chat"), set_name = rec("set_name"),
    set_config = rec("set_config"), menu = rec("menu"),
  }

  package.loaded["ui.menu"] = nil
  local Menu = require("ui.menu")
  Menu.register(controller)

  H.ok(handlers["so"], "space-form 'so' registered")
  H.ok(handlers["so.host"], "dotted 'so.host' registered")
  H.ok(handlers["so.join"], "dotted 'so.join' registered")
  H.eq(keybind_count, 5, "all five keybinds registered")

  local ar = {}
  -- Space form: parameters exclude the command name -> {"host","27015"}.
  handlers["so"]("so host 27015", { "host", "27015" }, ar)
  H.eq(last("host").args[1], 27015, "'so host 27015' -> host(27015)")
  handlers["so"]("so join 26.1.2.3 27016", { "join", "26.1.2.3", "27016" }, ar)
  H.eq(last("join").args[1], "26.1.2.3", "'so join' parses ip")
  H.eq(last("join").args[2], 27016, "'so join' parses port")

  -- Dotted form: parameters are already just the arguments.
  handlers["so.host"]("so.host 27015", { "27015" }, ar)
  H.eq(last("host").args[1], 27015, "'so.host 27015' -> host(27015)")
  handlers["so.join"]("so.join 26.9.9.9", { "26.9.9.9" }, ar)
  H.eq(last("join").args[1], "26.9.9.9", "'so.join <ip>' parses ip")
  handlers["so.menu"]("so.menu", {}, ar)
  H.ok(last("menu"), "'so.menu' toggles the interface")
  handlers["so.chat"]("so.chat hello world", { "hello", "world" }, ar)
  H.eq(last("chat").args[1], "hello world", "'so.chat' joins words")
  handlers["so.set"]("so.set log_level debug", { "log_level", "debug" }, ar)
  H.eq(last("set_config").args[1], "log_level", "'so.set' key")
  H.eq(last("set_config").args[2], "debug", "'so.set' value")

  -- Bare "so" shows help and must not trigger any action.
  local before = #calls
  handlers["so"]("so", {}, ar)
  H.eq(#calls, before, "bare 'so' shows help without side effects")

  _G.RegisterConsoleCommandHandler = saved.RegisterConsoleCommandHandler
  _G.RegisterKeyBind = saved.RegisterKeyBind
  _G.Key = saved.Key
  package.loaded["ui.menu"] = nil
end)

return H