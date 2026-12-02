-- Wire protocol for Supraland Online.
--
-- Framing: each message is a 4-byte big-endian unsigned length prefix followed
-- by that many bytes of UTF-8 JSON. TCP is a byte stream, so we accumulate into
-- a per-connection buffer and decode as many complete frames as are available.
--
-- JSON keeps the protocol debuggable and trivially cross-version tolerant;
-- on a Radmin LAN with a handful of co-op peers the overhead is negligible.
--
-- v3 time base: ALL transform timestamps (AVATAR.ts, DYN.ts, snapshot dyn_ts)
-- are expressed in HOST clock time. The host is the time authority; clients
-- estimate their offset to the host via PING/PONG (t0 = client send, t1 = host
-- receive) and stamp/render on that shared timeline (see sync/clock.lua). This
-- fixes cross-machine interpolation when wall clocks differ.
local json = require("util.json")

local Protocol = {}

Protocol.VERSION = 3          -- bump on breaking wire changes (v3: host-time clock sync)
Protocol.MOD_VERSION = "0.7.11" -- 0.7.11: join watchdog (clear "bridge not running" / "host unreachable" hints instead of silent Connecting) + installer firewall rule; 0.7.10: spawn-file startup fix
Protocol.MAX_FRAME = 8 * 1024 * 1024 -- 8 MiB hard cap (anti-corruption / abuse)

-- Message types. Direction noted: C->H client to host, H->C host to client,
-- P->P peer via host relay.
Protocol.MSG = {
  HELLO    = "hello",    -- C->H  handshake: version, name
  WELCOME  = "welcome",  -- H->C  accept: assigned id, host name, tick config
  REJECT   = "reject",   -- H->C  refuse: reason (version mismatch, full, ...)
  SNAPSHOT = "snapshot", -- H->C  full world + progression + avatars
  INTENT   = "intent",   -- C->H  request a world/progression mutation
  DELTA    = "delta",    -- H->C  world/progression changes since a revision
  AVATAR   = "avatar",   -- P->P  player transform sample (relayed by host)
  DYN      = "dyn",      -- H->C  host-simulated dynamic entity transforms (batch)
  RESYNC   = "resync",   -- C->H  request a fresh full snapshot
  EVENT    = "event",    -- H->C  one-shot gameplay event (sound, cutscene, ...)
  CHAT     = "chat",     -- P->P  text chat (relayed by host)
  PING     = "ping",     -- both  keepalive / RTT probe
  PONG     = "pong",     -- both  keepalive reply
  BYE      = "bye",      -- both  graceful disconnect
}

local function pack_len(n)
  -- 4-byte big-endian
  local b1 = math.floor(n / 16777216) % 256
  local b2 = math.floor(n / 65536) % 256
  local b3 = math.floor(n / 256) % 256
  local b4 = n % 256
  return string.char(b1, b2, b3, b4)
end

local function unpack_len(s, i)
  local b1, b2, b3, b4 = s:byte(i, i + 3)
  return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

-- Encode a message table into a length-prefixed frame (string).
function Protocol.encode(msg)
  local body = json.encode(msg)
  return pack_len(#body) .. body
end

-- A streaming decoder. Feed it bytes with :feed(chunk); pull complete messages
-- with :next() until it returns nil. Malformed frames raise a Lua error which
-- the transport treats as a fatal connection error.
local Decoder = {}
Decoder.__index = Decoder

function Decoder.new()
  return setmetatable({ buf = "" }, Decoder)
end

function Decoder:feed(chunk)
  if chunk and #chunk > 0 then
    self.buf = self.buf .. chunk
  end
end

function Decoder:next()
  local buf = self.buf
  if #buf < 4 then return nil end
  local len = unpack_len(buf, 1)
  if len > Protocol.MAX_FRAME then
    error("frame too large: " .. len)
  end
  if #buf < 4 + len then return nil end
  local body = buf:sub(5, 4 + len)
  self.buf = buf:sub(5 + len)
  local ok, msg = pcall(json.decode, body)
  if not ok then error("bad json frame: " .. tostring(msg)) end
  if type(msg) ~= "table" or type(msg.t) ~= "string" then
    error("frame missing message type")
  end
  return msg
end

-- Convenience: decode all currently-complete frames from a decoder into a list.
function Decoder:drain()
  local out = {}
  while true do
    local m = self:next()
    if not m then break end
    out[#out + 1] = m
  end
  return out
end

Protocol.Decoder = Decoder

-- Message builders (thin, so call sites stay readable and consistent).
function Protocol.hello(name, client_id)
  return { t = Protocol.MSG.HELLO, v = Protocol.VERSION, mv = Protocol.MOD_VERSION, name = name, cid = client_id }
end

function Protocol.welcome(assigned_id, host_name, tick_hz)
  return { t = Protocol.MSG.WELCOME, v = Protocol.VERSION, id = assigned_id, host = host_name, hz = tick_hz }
end

function Protocol.reject(reason)
  return { t = Protocol.MSG.REJECT, reason = reason }
end

return Protocol