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
  interp_delay = 0.10, -- base remote avatar / dynamic interpolation buffer (seconds)

  -- Sync quality (v0.4.0): host-reference clock sync + adaptive smoothing.
  ping_interval = 1.0,     -- client clock-sync / RTT probe period (seconds)
  max_extra_delay = 0.15,  -- adaptive interpolation headroom added under jitter (s)
  jitter_gain = 2.0,       -- seconds of extra buffer per second of measured jitter
  -- Transform send suppression: skip near-identical poses to cut idle traffic.
  xf_epsilon = 0.05,       -- position threshold (cm) below which a pose is "same"
  rot_epsilon = 0.1,       -- rotation threshold (degrees)
  xf_keyframe = 1.0,       -- force-send a pose at least this often (s) as a heartbeat
  -- Host intent hardening: structural validation + per-peer token-bucket rate limit.
  intent_rate = 200,       -- sustained intents/sec accepted per client
  intent_burst = 400,      -- token-bucket capacity (absorbs normal play bursts)

  -- World sync.
  spawn_avatars = true,    -- show remote players as clones of the host's character
  show_nametags = true,    -- floating nickname above each remote player
  nametag_height = 90,     -- cm above the avatar root (above the head)
  nametag_size = 24,       -- world text size of the nickname
  rescan_interval = 20.0,  -- seconds between full actor walks for newly streamed
                           -- actors (runs on the game thread; keep it infrequent)

  -- Performance (v0.7.4): keep the game-thread pump cheap so hosting does not
  -- tank FPS. The local player's transform/vitals still push every tick; the
  -- expensive world work below is rate-limited and budgeted.
  pump_interval_ms = 50,    -- main pump period (20 Hz). Lower = smoother remote
                            -- motion but more game-thread work; 50 is a good default.
  world_poll_hz = 4,        -- discrete world change-detection rate (doors/chests/coins)
  world_poll_budget = 120,  -- max tracked actors checked per world-poll pass (round-robin)
  dyn_sample_hz = 12,       -- host dynamic-entity (enemy/physics) transform sample rate
  dyn_sample_budget = 48,   -- max dynamics sampled per pass (round-robin over the rest)
  dyn_apply_budget = 48,    -- client: max remote dynamic puppets applied per pass
  dyn_scan_interval = 20.0, -- seconds between dynamic re-enumeration (reads cached list)
  compact_interval = 2.0,   -- seconds between intent-mailbox compactions (not every tick)
  scan_budget = 60,         -- actors classified per pump tick during a rescan walk
                            -- (spreads the full-level walk across frames; no freeze)
  client_scan_interval = 2.0, -- min seconds between client index rescans (anti-storm)
  perf_log_ms = 30,         -- log a pump breakdown to UE4SS.log when a tick exceeds
                            -- this many ms (diagnoses freezes; 0 disables)

  -- Reliability.
  resync_interval = 30,    -- host sends a full keyframe snapshot every N seconds (0=off)
  reconnect_delay = 2.0,   -- client: base seconds before reconnect attempt (backoff)
  reconnect_max = 8,       -- client: max reconnect attempts (0 = unlimited)

  -- Startup automation (optional).
  auto_host = false,       -- start hosting automatically once in-game
  auto_join = nil,         -- e.g. "26.0.0.1:27015" to auto-join

  -- Logging: trace | debug | info | warn | error | silent
  log_level = "info",

  -- Join-at-start spawn. When a player joins, they are teleported to the host's
  -- spawn point (the starting house) instead of wherever their own save left them.
  --   join_teleport = false  disables the auto-teleport on join.
  --   spawn_point = { x=…, y=…, z=… }  pins the host's spawn point explicitly.
  -- Normally leave spawn_point nil and use `so.setspawn` in-game: stand in the
  -- starting house and run it once (saved to spawn_point.json, reused forever).
  join_teleport = true,
  spawn_point = nil,

  -- Joining from the MAIN MENU (v0.7.9). so.join / F8 while still in the menu
  -- opens the world map automatically, waits for the player pawn, then joins
  -- and teleports to the host's start point. No need to load a save first.
  auto_enter_world = true,
  -- The base game's world map is "Map" (/Game/FirstPersonBP/Maps/Map).
  -- Crash DLC: set game_map = "Crash". Six Inches Under: "DLC2_Complete".
  game_map = nil,             -- explicit map name; overrides the candidate list
  game_maps = { "Map" },      -- candidates tried in order when game_map is nil
  menu_level_pattern = "menu|splash|title|frontend|start", -- what counts as "in menu"
  menu_enter_timeout = 45,    -- seconds to wait for the world before giving up
  menu_enter_retry = 6,       -- seconds between map-open attempts

  -- Keybinds (UE4SS Key names). Modifiers optional.
  keybinds = {
    menu   = "F6",   -- toggle the visible in-game interface panel
    host   = "F7",
    join   = "F8",
    leave  = "F9",
    status = "F10",
    rename = "F11",  -- open the in-interface nickname editor (type, Enter=ok)
  },

  -- In-game interface (visible panel toggled with F6 / so.menu).
  ui = {
    enabled = true,          -- enable the F6 interface
    -- How to draw it. "umg" (default) = a constructed UMG panel; the box and
    -- text render on most builds (we leave the engine default font untouched).
    -- "text" = on-screen PrintString text, for builds where UMG shows nothing.
    renderer = "umg",
    refresh_interval = 0.5,  -- seconds between status refreshes while visible
    show_on_start = false,   -- pop the interface open once you are in-world
  },
}