-- In-memory transport for deterministic unit tests. Implements the same
-- interface as TcpTransport but delivers messages instantly through a shared
-- bus, with no sockets and no wall-clock timing.
--
--   local net = Loopback.net()
--   local host = net:make_host()
--   local c1   = net:make_client()
--   host:listen("*", 7777)
--   c1:connect("host", 7777)
--   -- host:poll() -> {connected conn=1}; c1:poll() -> {connected conn=1}
local Protocol = require("net.protocol")

local Bus = {}
Bus.__index = Bus

local Transport = {}
Transport.__index = Transport

local function new_transport(bus, role)
  return setmetatable({
    bus = bus, role = role, mode = nil,
    conns = {},          -- conn id -> { peer=transport, peer_conn=id, state }
    next_id = 1,
    inbox = {},          -- pending events for :poll()
    listening = false,
  }, Transport)
end

function Bus.new()
  return setmetatable({ host = nil }, Bus)
end

function Bus:make_host()
  local t = new_transport(self, "host")
  self.host = t
  return t
end

function Bus:make_client()
  return new_transport(self, "client")
end

function Transport:listen(_host, _port)
  self.mode = "host"; self.listening = true
  return true
end

function Transport:connect(_host, _port)
  self.mode = "client"
  local host = self.bus.host
  if not host or not host.listening then return nil, "no listener" end
  local hid = host.next_id; host.next_id = host.next_id + 1
  local cid = 1
  host.conns[hid] = { peer = self, peer_conn = cid, state = "open" }
  self.conns[cid] = { peer = host, peer_conn = hid, state = "open" }
  host.inbox[#host.inbox + 1] = { event = "connected", conn = hid }
  self.inbox[#self.inbox + 1] = { event = "connected", conn = cid }
  return true
end

function Transport:send(conn, msg)
  local c = self.conns[conn]
  if not c or c.state ~= "open" then return end
  -- Round-trip through encode/decode so tests exercise the real wire format.
  local frame = Protocol.encode(msg)
  local dec = Protocol.Decoder.new(); dec:feed(frame)
  local decoded = dec:next()
  local peer = c.peer
  peer.inbox[#peer.inbox + 1] = { event = "message", conn = c.peer_conn, msg = decoded }
end

function Transport:broadcast(msg, except_conn)
  for id, c in pairs(self.conns) do
    if id ~= except_conn and c.state == "open" then self:send(id, msg) end
  end
end

function Transport:connections()
  local ids = {}
  for id, c in pairs(self.conns) do if c.state == "open" then ids[#ids + 1] = id end end
  table.sort(ids)
  return ids
end

function Transport:close_conn(conn, reason)
  local c = self.conns[conn]
  if not c then return end
  c.state = "closed"
  self.conns[conn] = nil
  self.inbox[#self.inbox + 1] = { event = "disconnected", conn = conn, reason = reason or "closed" }
  local peer, pc = c.peer, c.peer_conn
  if peer and peer.conns[pc] then
    peer.conns[pc].state = "closed"
    peer.conns[pc] = nil
    peer.inbox[#peer.inbox + 1] = { event = "disconnected", conn = pc, reason = reason or "peer closed" }
  end
end

function Transport:poll()
  local ev = self.inbox
  self.inbox = {}
  return ev
end

function Transport:close()
  for id in pairs(self.conns) do self:close_conn(id, "shutdown") end
end

return { net = Bus.new }