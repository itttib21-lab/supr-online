-- Per-player nametag colors. Pure logic (no UE4SS dependency) so it is unit
-- tested. Each player id maps to a stable, bright, distinct hue via a string
-- hash -> HSV -> RGB. Remote avatars keep the host's character model; only the
-- floating nickname above their head is tinted with this color.
local Nametag = {}

-- Stable arithmetic string hash (no bitwise ops, works on any Lua 5.x).
local function hash(s)
  s = tostring(s or "")
  local h = 0
  for i = 1, #s do
    h = (h * 31 + string.byte(s, i)) % 2147483647
  end
  return h
end

-- HSV (h in [0,360), s/v in [0,1]) -> RGB in [0,1].
local function hsv_to_rgb(h, s, v)
  local c = v * s
  local hp = (h % 360) / 60
  local x = c * (1 - math.abs(hp % 2 - 1))
  local r, g, b = 0, 0, 0
  if hp < 1 then r, g, b = c, x, 0
  elseif hp < 2 then r, g, b = x, c, 0
  elseif hp < 3 then r, g, b = 0, c, x
  elseif hp < 4 then r, g, b = 0, x, c
  elseif hp < 5 then r, g, b = x, 0, c
  else r, g, b = c, 0, x end
  local m = v - c
  return r + m, g + m, b + m
end

-- Bright, readable color for a player id, as {r,g,b} floats in [0,1].
-- The golden-angle spread keeps nearby ids visually far apart.
function Nametag.color_for(id)
  local hue = (hash(id) * 137.508) % 360
  local r, g, b = hsv_to_rgb(hue, 0.85, 1.0)
  return { r = r, g = g, b = b }
end

-- Same color as an 8-bit FColor table {R,G,B,A} (0..255) for UE4SS setters.
function Nametag.fcolor(id)
  local c = Nametag.color_for(id)
  return {
    R = math.floor(c.r * 255 + 0.5),
    G = math.floor(c.g * 255 + 0.5),
    B = math.floor(c.b * 255 + 0.5),
    A = 255,
  }
end

Nametag.hash = hash
Nametag.hsv_to_rgb = hsv_to_rgb

return Nametag
