-- Pure view-model for the in-game interface. Formats the session status and the
-- controls reference shown in the overlay panel. No UE4SS dependency, so it is
-- unit-testable headless. The overlay (ui/overlay.lua) renders these strings.
local HudModel = {}

local function yn(b) return b and "yes" or "no" end

-- Build the status block from a plain state table:
--   { bridge_alive, in_game, session = { role, id, world_count, coins, rtt,
--     peers = { {name, you}, ... } } | nil, default_ip, port }
function HudModel.status_lines(s)
  s = s or {}
  local lines = {}
  if s.name_entry then lines[#lines + 1] = s.name_entry end
  lines[#lines + 1] = "Bridge: " .. (s.bridge_alive and "running" or "NOT running (start run_bridge.bat)")
  lines[#lines + 1] = "In world: " .. yn(s.in_game)
  local ses = s.session
  if not ses then
    lines[#lines + 1] = "Session: offline"
    lines[#lines + 1] = "Press F7 to host, or F8 to join " .. tostring(s.default_ip or "?")
    return lines
  end
  local role = ses.role == "host" and "HOST" or "CLIENT"
  lines[#lines + 1] = "Session: " .. role .. "  (id " .. tostring(ses.id or "?") .. ")"
  lines[#lines + 1] = string.format("World entities: %s   Coins: %s   Ping: %s",
    tostring(ses.world_count or 0), tostring(ses.coins or 0),
    ses.rtt and string.format("%.0f ms", ses.rtt) or "-")
  -- Sync quality line: jitter, adaptive interpolation buffer, host-clock offset.
  local jit = ses.jitter and string.format("%.1f ms", ses.jitter * 1000) or "-"
  local buf = ses.interp_delay and string.format("%.0f ms", ses.interp_delay * 1000) or "-"
  local off = ses.clock_offset and string.format("%+.0f ms", ses.clock_offset * 1000) or "-"
  lines[#lines + 1] = string.format("Sync: jitter %s   buffer %s   clock %s", jit, buf, off)
  local peers = ses.peers or {}
  lines[#lines + 1] = "Players (" .. #peers .. "):"
  for _, p in ipairs(peers) do
    lines[#lines + 1] = "   - " .. tostring(p.name or p.id or "?") .. (p.you and "  (you)" or "")
  end
  if #peers == 0 then lines[#lines + 1] = "   (waiting for friends...)" end
  return lines
end

-- One-line compact indicator (for the fallback / notifications).
function HudModel.compact(s)
  s = s or {}
  local ses = s.session
  if not ses then
    return "[Co-op] offline | bridge " .. (s.bridge_alive and "ok" or "DOWN") .. " | F7 host / F8 join / F6 menu"
  end
  local role = ses.role == "host" and "HOST" or "CLIENT"
  return string.format("[Co-op] %s | players %d | coins %s | ping %s | F6 menu",
    role, #(ses.peers or {}), tostring(ses.coins or 0),
    ses.rtt and string.format("%.0fms", ses.rtt) or "-")
end

-- The controls reference block (hotkeys + console commands).
function HudModel.help_lines(cfg)
  cfg = cfg or {}
  local kb = cfg.keybinds or {}
  local ip = cfg.default_host_ip or "26.x.x.x"
  return {
    "---- Controls ----",
    (kb.host or "F7") .. "  Host a session",
    (kb.join or "F8") .. "  Join " .. ip,
    (kb.leave or "F9") .. "  Leave session",
    (kb.status or "F10") .. "  Status to console",
    (kb.menu or "F6") .. "  Toggle this menu",
    (kb.rename or "F11") .. "  Change your nickname (type, Enter=ok)",
    "---- Console (so.*) ----",
    "so.join <ip>   join a specific Radmin IP",
    "so.resync      re-sync the whole world",
    "so.chat <msg>  chat   |   so.name <n>  name",
    "so.rename      open the nickname editor",
    "so.help        all commands",
  }
end

return HudModel