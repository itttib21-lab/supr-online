local H = require("harness")
local Avatar = require("sync.avatar")

H.test("avatar: interpolates between two samples", function()
  local av = Avatar.new({ interp_delay = 0.1 })
  av:push({ pos = { x = 0, y = 0, z = 0 }, rot = { yaw = 0 }, t = 1.0 })
  av:push({ pos = { x = 10, y = 0, z = 0 }, rot = { yaw = 90 }, t = 2.0 })
  -- render time = now - 0.1; choose now=1.6 -> rt=1.5 -> halfway
  local xf = av:sample(1.6)
  H.near(xf.pos.x, 5, 1e-6)
  H.near(xf.rot.yaw, 45, 1e-6)
end)

H.test("avatar: clamps before first sample", function()
  local av = Avatar.new({ interp_delay = 0.1 })
  av:push({ pos = { x = 3, y = 4, z = 5 }, rot = { yaw = 10 }, t = 1.0 })
  local xf = av:sample(1.0) -- rt=0.9 < first
  H.eq(xf.pos.x, 3)
end)

H.test("avatar: bounded velocity extrapolation past newest", function()
  local av = Avatar.new({ interp_delay = 0.0, max_extrap = 0.2 })
  av:push({ pos = { x = 0, y = 0, z = 0 }, rot = { yaw = 0 }, vel = { x = 100, y = 0, z = 0 }, t = 1.0 })
  local xf = av:sample(1.1) -- dt=0.1 within extrap window
  H.near(xf.pos.x, 10, 1e-6)
  local xf2 = av:sample(2.0) -- dt=1.0 beyond window -> hold
  H.near(xf2.pos.x, 0, 1e-6)
end)

H.test("avatar: shortest-path yaw interpolation across 360 wrap", function()
  H.near(Avatar.lerp_angle(350, 10, 0.5), 360, 1e-6) -- wraps forward through 0
  H.near(Avatar.lerp_angle(10, 350, 0.5), 0, 1e-6)   -- wraps backward through 0
end)

H.test("avatar: out-of-order older sample is dropped", function()
  local av = Avatar.new()
  av:push({ pos = { x = 5, y = 0, z = 0 }, t = 2.0 })
  av:push({ pos = { x = 1, y = 0, z = 0 }, t = 1.0 }) -- older, dropped
  H.eq(av:latest().t, 2.0)
  H.eq(av:latest().pos.x, 5)
end)

return H