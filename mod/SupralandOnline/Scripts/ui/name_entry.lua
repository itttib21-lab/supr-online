-- In-interface nickname entry. A tiny pure state machine (no UE4SS dependency)
-- so it is unit-testable. The overlay renders `display()` while active; the
-- menu wires keyboard keys to append/backspace/confirm/cancel. Confirming
-- returns the typed name (or nil if empty / not active).
local NameEntry = {}
NameEntry.__index = NameEntry

function NameEntry.new(opts)
  opts = opts or {}
  return setmetatable({
    active = false,
    buffer = "",
    max = opts.max or 24,
  }, NameEntry)
end

function NameEntry:is_active() return self.active end

-- Open the editor, pre-filled with the current name.
function NameEntry:start(current)
  self.active = true
  self.buffer = tostring(current or ""):sub(1, self.max)
end

function NameEntry:cancel()
  self.active = false
  self.buffer = ""
end

function NameEntry:append(ch)
  if not self.active then return end
  ch = tostring(ch or "")
  if #ch ~= 1 then return end
  if #self.buffer < self.max then self.buffer = self.buffer .. ch end
end

function NameEntry:backspace()
  if not self.active then return end
  self.buffer = self.buffer:sub(1, #self.buffer - 1)
end

-- Close and return the typed name, or nil if empty / not active.
function NameEntry:confirm()
  if not self.active then return nil end
  local n = self.buffer
  self.active = false
  self.buffer = ""
  if n == "" then return nil end
  return n
end

-- One-line prompt for the overlay, or nil when inactive.
function NameEntry:display()
  if not self.active then return nil end
  return "NEW NAME: " .. self.buffer .. "_   [Enter=ok  Esc=cancel  Backspace=del]"
end

return NameEntry
