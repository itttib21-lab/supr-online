-- ============================================================================
-- Supraland Online — user configuration
-- ============================================================================
-- Edit this file, or change values live with the `so.set` console command.
-- See docs/RADMIN_SETUP.md for how to find your Radmin VPN IP (26.x.x.x).
return {
  -- Your display name shown to friends.
  player_name = "Player",

  -- Networking. The host listens on bind_address:host_port; friends join the
  -- host's Radmin VPN IP at that port. 0.0.0.0 listens on every interface
  -- (including the Radmin virtual adapter).
  host_port = 27015,
  bind_address = "0.0.0.0",
  default_host_ip = "26.0.0.1",   -- example; set to your friend's Radmin IP

  -- Replication rates.
  tick_hz = 15,        -- world/progression delta broadcast rate (host)
  avatar_hz = 30,      -- player transform + vitals send rate
  dyn_hz = 20,         -- host-simulated dynamic entity (enemy/physics) stream rate
  interp_delay = 0.10, -- remote avatar / dynamic interpolation buffer (seconds)

  -- World sync.
  spawn_avatars = true,    -- show remote players as character clones
  rescan_interval = 3.0,   -- seconds between scans for newly streamed actors

  -- Reliability.
  resync_interval = 30,    -- host sends a full keyframe snapshot every N seconds (0=off)
  reconnect_delay = 2.0,   -- client: base seconds before reconnect attempt (backoff)
  reconnect_max = 8,       -- client: max reconnect attempts (0 = unlimited)

  -- Startup automation (optional).
  auto_host = false,       -- start hosting automatically once in-game
  auto_join = nil,         -- e.g. "26.0.0.1:27015" to auto-join

  -- Logging: trace | debug | info | warn | error | silent
  log_level = "info",

  -- Keybinds (UE4SS Key names). Modifiers optional.
  keybinds = {
    menu   = "F6",   -- toggle the visible in-game interface panel
    host   = "F7",
    join   = "F8",
    leave  = "F9",
    status = "F10",
  },

  -- In-game interface (visible panel toggled with F6 / so.menu).
  ui = {
    enabled = true,          -- build the UMG overlay panel
    refresh_interval = 0.5,  -- seconds between status refreshes while visible
    show_on_start = false,   -- pop the panel open once you are in-world
  },
}