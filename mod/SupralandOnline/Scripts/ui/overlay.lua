-- Visible in-game interface (title + live status + controls), toggled with
-- F6 / so.menu. Two renderers:
--   * "text" (default): reliable on-screen text via KismetSystemLibrary
--     PrintString. Works on every UE4SS build. The whole list is printed once
--     per refresh (~1.5 s) so the screen holds ~one copy instead of stacking.
--   * "umg": a constructed UMG panel (UserWidget -> WidgetTree -> CanvasPanel ->
--     Border -> VerticalBox -> TextBlocks). Nicer, but from-scratch TextBlocks
--     need a valid FontObject or they render no text; we load the engine Roboto
--     font for that. If UMG can't be built it falls back to the text renderer.
-- There are no clickable buttons: UE4SS has no per-widget Lua click delegate, so
-- the interface is driven by the F6-F10 keys (listed in the display itself).
--
-- All game touches are guarded (pcall + IsValid) and run on the game thread.
local UE = require("game.ue")
local Log = require("util.log")
local HudModel = require("ui.hud_model")

local Overlay = {}
Overlay.__index = Overlay

local TEXT_INTERVAL = 1.5   -- seconds between full text redraws (avoid stacking)
local TEXT_DURATION = 1.8   -- on-screen lifetime of each text redraw

local function find_class(path)
  local ok, c = pcall(function() return StaticFindObject(path) end)
  if ok and UE.is_valid(c) then return c end
  return nil
end

-- Load a valid engine font so from-scratch UMG TextBlocks actually render text
-- (a null FontObject is the usual cause of an "empty" panel). Best-effort.
local function load_engine_font()
  local paths = {
    "/Engine/EngineFonts/Roboto.Roboto",
    "/Engine/EngineFonts/RobotoDistanceField.RobotoDistanceField",
  }
  for _, p in ipairs(paths) do
    local ok, f = pcall(function() return StaticFindObject(p) end)
    if ok and UE.is_valid(f) then return f end
    if _G.LoadAsset then
      local ok2, f2 = pcall(function() return LoadAsset(p) end)
      if ok2 and UE.is_valid(f2) then return f2 end
    end
  end
  return nil
end

function Overlay.new(controller, config)
  config = config or {}
  local renderer = (config.ui and config.ui.renderer) or config.renderer or "text"
  if renderer ~= "umg" then renderer = "text" end
  return setmetatable({
    controller = controller,
    config = config,
    renderer = renderer,
    text_mode = (renderer == "text"),
    visible = false,
    built = false,
    failed = false,
    widget = nil,
    status_text = nil,
    _keep = {},                 -- root created UObjects against UE GC
    _font = nil,                -- cached engine font for the UMG renderer
    last_refresh = 0,
    refresh_interval = 0.5,
  }, Overlay)
end

-- ---- state gathering (pure; reads the controller) ----
function Overlay:_state()
  local c = self.controller
  local ses = nil
  if c.get_session then ses = c.get_session() end
  return {
    bridge_alive = c.bridge_alive and c.bridge_alive() or false,
    in_game = c.in_game and c.in_game() or false,
    session = ses,
    default_ip = self.config.default_host_ip,
  }
end

-- ---- UMG construction ----
function Overlay:_make(class, outer)
  local ok, obj = pcall(function() return StaticConstructObject(class, outer) end)
  if ok and UE.is_valid(obj) then
    self._keep[#self._keep + 1] = obj
    return obj
  end
  return nil
end

function Overlay:_text(parent, str, size, color)
  local C_TextBlock = find_class("/Script/UMG.TextBlock")
  if not C_TextBlock then return nil end
  local tb = self:_make(C_TextBlock, parent)
  if not tb then return nil end
  pcall(function() tb:SetText(FText(str)) end)
  pcall(function()
    tb:SetColorAndOpacity({ SpecifiedColor = color or { R = 0.92, G = 0.96, B = 1, A = 1 }, ColorUseRule = 0 })
  end)
  -- A from-scratch TextBlock can have a null FontObject -> no text renders.
  -- Load the engine font once and assign it, then set the size. Try a direct
  -- nested write and the struct round-trip; different builds honor one or other.
  if self._font == nil then self._font = load_engine_font() or false end
  local font_obj = self._font or nil
  pcall(function() tb.Font.Size = size or 16 end)
  pcall(function()
    local font = tb.Font
    if font then
      if font_obj then font.FontObject = font_obj end
      font.Size = size or 16
      tb.Font = font
    end
  end)
  pcall(function() parent:AddChildToVerticalBox(tb) end)
  return tb
end

function Overlay:_build()
  if self.built or self.failed then return end
  local ok, err = pcall(function()
    local C_UserWidget  = find_class("/Script/UMG.UserWidget")
    local C_WidgetTree  = find_class("/Script/UMG.WidgetTree")
    local C_CanvasPanel = find_class("/Script/UMG.CanvasPanel")
    local C_Border      = find_class("/Script/UMG.Border")
    local C_VerticalBox = find_class("/Script/UMG.VerticalBox")
    assert(C_UserWidget and C_WidgetTree and C_CanvasPanel and C_Border and C_VerticalBox, "UMG classes not found")
    local pc = UE.player_controller()
    assert(pc, "no player controller")

    -- Construct the widget outered to the controller so GetWorld resolves; supply
    -- the WidgetTree directly (avoids Initialize/PreConstruct which can crash).
    local widget = self:_make(C_UserWidget, pc)
    assert(widget, "widget construct failed")
    local tree = self:_make(C_WidgetTree, widget)
    assert(tree, "tree construct failed")
    widget.WidgetTree = tree
    pcall(function() widget:SetOwningPlayer(pc) end)

    local canvas = self:_make(C_CanvasPanel, tree)
    assert(canvas, "canvas construct failed")
    tree.RootWidget = canvas

    local border = self:_make(C_Border, tree)
    assert(border, "border construct failed")
    local slot = canvas:AddChild(border)
    pcall(function()
      slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } })
      slot:SetAlignment({ X = 0, Y = 0 })
      slot:SetPosition({ X = 24, Y = 24 })
    end)
    -- Size the slot to its content. Without this the canvas slot stays ~0x0 and
    -- the whole panel collapses to a tiny background square in the corner.
    -- Auto-size gives a snug fit; the explicit size is a fallback for builds
    -- where auto-size is not honored (it is ignored when auto-size works).
    pcall(function() slot:SetAutoSize(true) end)
    pcall(function() slot:SetSize({ X = 520, Y = 440 }) end)
    pcall(function() border:SetBrushColor({ R = 0.04, G = 0.06, B = 0.10, A = 0.88 }) end)
    pcall(function() border:SetPadding({ Left = 18, Top = 14, Right = 18, Bottom = 14 }) end)

    local vbox = self:_make(C_VerticalBox, tree)
    assert(vbox, "vbox construct failed")
    border:AddChild(vbox)

    self:_text(vbox, "SUPRALAND ONLINE", 22, { R = 1, G = 0.82, B = 0.4, A = 1 })
    self.status_text = self:_text(vbox, "...", 16)
    self:_text(vbox, " ", 8)
    for _, line in ipairs(HudModel.help_lines(self.config)) do
      self:_text(vbox, line, 14, { R = 0.72, G = 0.8, B = 0.9, A = 1 })
    end

    widget:AddToViewport(1000)
    pcall(function() widget:SetVisibility(0) end)   -- 0 = Visible
    self.widget = widget
    self.built = true
    Log.info("in-game overlay panel constructed (UMG)")
  end)
  if not ok then
    self.failed = true
    Log.warn("UMG overlay unavailable; using on-screen text fallback: " .. tostring(err))
  end
end

-- ---- show / hide / toggle ----
function Overlay:show()
  self.visible = true
  if not UE.available() then return end
  UE.on_game_thread(function()
    if self.renderer == "umg" then
      self:_build()
      if self.widget and UE.is_valid(self.widget) then
        pcall(function() self.widget:SetVisibility(0) end)
      end
      if self.failed then self.text_mode = true end   -- UMG unavailable -> text
    else
      self.text_mode = true
    end
    self:_refresh_now()
  end)
  Log.info("interface renderer: " .. (self.text_mode and "on-screen text" or "UMG panel"))
end

function Overlay:hide()
  self.visible = false
  if self.widget and UE.is_valid(self.widget) then
    UE.on_game_thread(function() pcall(function() self.widget:SetVisibility(2) end) end) -- 2 = Hidden
  end
end

function Overlay:toggle()
  if self.visible then self:hide() else self:show() end
end

-- ---- refresh ----
function Overlay:_refresh_now()
  local state = self:_state()
  if not self.text_mode and self.built and self.status_text and UE.is_valid(self.status_text) then
    local txt = table.concat(HudModel.status_lines(state), "\n")
    pcall(function() self.status_text:SetText(FText(txt)) end)
    return
  end
  -- Reliable on-screen text (default renderer, or UMG fallback). Print the whole
  -- list once per refresh so the screen holds ~one copy: PrintString has no key
  -- in UE4.26 and would otherwise stack a fresh copy on every call.
  local ks = UE.kismet_system()
  local pc = UE.player_controller()
  if not (ks and pc) then return end
  local lines = { "== SUPRALAND ONLINE ==", HudModel.compact(state) }
  for _, l in ipairs(HudModel.status_lines(state)) do lines[#lines + 1] = l end
  for _, l in ipairs(HudModel.help_lines(self.config)) do lines[#lines + 1] = l end
  for i, l in ipairs(lines) do
    pcall(function()
      ks:PrintString(pc, l, true, false, { R = 0.4, G = 0.85, B = 1.0, A = 1.0 }, TEXT_DURATION)
    end)
    if i > 26 then break end
  end
end

-- Called from the main pump loop; refreshes the visible panel periodically.
function Overlay:refresh(now)
  if not self.visible then return end
  now = now or os.clock()
  local interval = self.text_mode and TEXT_INTERVAL or self.refresh_interval
  if now - self.last_refresh < interval then return end
  self.last_refresh = now
  if not UE.available() then return end
  UE.on_game_thread(function() self:_refresh_now() end)
end

-- Hot-reload / session cleanup.
function Overlay:destroy()
  if self.widget and UE.is_valid(self.widget) then
    UE.on_game_thread(function()
      pcall(function() self.widget:RemoveFromParent() end)
      pcall(function() self.widget:SetVisibility(2) end)
    end)
  end
  self.widget = nil
  self.status_text = nil
  self._keep = {}
  self._font = nil
  self.built = false
  self.failed = false
  self.text_mode = (self.renderer == "text")
  self.visible = false
end

return Overlay