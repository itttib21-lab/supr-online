-- Per-player nametag colors: stable, bright, distinct hues from a player id.
-- Pure logic (util/nametag.lua), no UE4SS needed.
local H = require("harness")
local Nametag = require("util.nametag")

H.test("nametag: color_for returns normalized rgb in [0,1]", function()
  local c = Nametag.color_for("p1")
  H.ok(type(c) == "table", "returns a table")
  for _, k in ipairs({ "r", "g", "b" }) do
    H.ok(type(c[k]) == "number", k .. " is a number")
    H.ok(c[k] >= 0 and c[k] <= 1, k .. " within [0,1]")
  end
end)

H.test("nametag: color is stable for the same id", function()
  local a = Nametag.color_for("alice")
  local b = Nametag.color_for("alice")
  H.eq(a, b, "same id -> same color")
end)

H.test("nametag: different players get different colors", function()
  local ids = { "p1", "p2", "p3", "p4", "host", "u0000abcd", "u0000ef01" }
  local seen = {}
  for _, id in ipairs(ids) do
    local c = Nametag.color_for(id)
    local key = string.format("%.3f,%.3f,%.3f", c.r, c.g, c.b)
    H.ok(not seen[key], "color for " .. id .. " is distinct")
    seen[key] = true
  end
end)

H.test("nametag: colors are bright (readable on screen)", function()
  for _, id in ipairs({ "p1", "p2", "p3", "p4", "p5" }) do
    local c = Nametag.color_for(id)
    local max = math.max(c.r, c.g, c.b)
    H.ok(max >= 0.9, "id " .. id .. " has a bright channel (value ~1)")
  end
end)

H.test("nametag: fcolor is 8-bit RGBA for UE4SS", function()
  local f = Nametag.fcolor("p1")
  for _, k in ipairs({ "R", "G", "B" }) do
    H.ok(f[k] == math.floor(f[k]), k .. " is an integer")
    H.ok(f[k] >= 0 and f[k] <= 255, k .. " within [0,255]")
  end
  H.eq(f.A, 255, "fully opaque")
  -- Consistent with the float color.
  local c = Nametag.color_for("p1")
  H.eq(f.R, math.floor(c.r * 255 + 0.5), "R matches float color")
end)

return H
