-- v0.7.11: the join connection watchdog. After so.join the mod used to show
-- "Connecting..." forever with no feedback. check_connection() now tells the
-- user exactly what is wrong: bridge process not running, or host unreachable.
-- Pure logic (wall-clock values injected), no files / sockets needed.
local H = require("harness")
local BridgeAdapter = require("game.bridge_adapter")
local MockAdapter = require("game.mock_adapter")

local function make(role)
  local sup = MockAdapter.new({ id = "c", name = "C" })
  local ba = setmetatable({
    sup = sup, role = role or "join", active = true, status = nil,
    _join_done = false, _join_t0 = nil, _bridge_up_t0 = nil,
    _warn_bridge = false, _warn_host = false,
  }, BridgeAdapter)
  return ba, sup
end

H.test("watchdog: silent while the bridge is up and connection is fresh", function()
  local ba, sup = make()
  ba:check_connection(100, 100)   -- bridge alive, just started
  ba:check_connection(105, 105)
  H.eq(#sup.notifications, 0, "no premature warnings")
end)

H.test("watchdog: warns the bridge is not running after 3s", function()
  local ba, sup = make()
  ba:check_connection(100, nil)   -- no bridge_status at all
  H.eq(#sup.notifications, 0, "not before 3s")
  ba:check_connection(103, nil)
  H.eq(#sup.notifications, 1, "warns once")
  H.ok(sup.notifications[1]:find("Bridge is NOT running"), "names the bridge problem")
  ba:check_connection(110, nil)
  H.eq(#sup.notifications, 1, "does not spam the same warning")
end)

H.test("watchdog: stale bridge_status counts as bridge down", function()
  local ba, sup = make()
  ba:check_connection(100, 90)    -- ts 10s old -> down
  ba:check_connection(104, 90)
  H.ok(#sup.notifications >= 1 and sup.notifications[1]:find("Bridge is NOT running"),
    "stale heartbeat treated as bridge down")
end)

H.test("watchdog: bridge up but no host -> unreachable hint after 12s", function()
  local ba, sup = make()
  ba:check_connection(100, 100)   -- bridge up, timer starts
  ba:check_connection(108, 108)
  H.eq(#sup.notifications, 0, "not before 12s of bridge-up")
  ba:check_connection(113, 113)
  H.eq(#sup.notifications, 1, "warns once")
  H.ok(sup.notifications[1]:find("Can't reach the host"), "names the host problem")
  H.ok(sup.notifications[1]:find("27015"), "mentions the port / firewall")
end)

H.test("watchdog: a completed join (WELCOME id) latches and stops warning", function()
  local ba, sup = make()
  ba:check_connection(100, nil)
  ba.status = { id = "c1" }       -- WELCOME arrived
  ba:check_connection(120, nil)
  H.ok(ba._join_done, "latched on success")
  H.eq(#sup.notifications, 0, "no warning once connected")
  ba.status = nil
  ba:check_connection(200, nil)
  H.eq(#sup.notifications, 0, "never warns again after a successful join")
end)

H.test("watchdog: host role is never nagged", function()
  local ba, sup = make("host")
  ba:check_connection(100, nil)
  ba:check_connection(200, nil)
  H.eq(#sup.notifications, 0, "host does not run the join watchdog")
end)

H.test("watchdog: bridge coming up late switches from bridge-warn to host-warn", function()
  local ba, sup = make()
  ba:check_connection(100, nil)
  ba:check_connection(104, nil)   -- bridge-down warning
  H.eq(#sup.notifications, 1, "bridge warning first")
  -- Bridge launches; host still unreachable.
  ba:check_connection(110, 110)
  ba:check_connection(123, 123)   -- 13s of bridge-up
  H.eq(#sup.notifications, 2, "then the host-unreachable hint")
  H.ok(sup.notifications[2]:find("Can't reach the host"), "second warning is about the host")
end)

return H
