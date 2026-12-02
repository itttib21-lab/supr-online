-- Transport layer.
--
-- Two implementations behind one interface:
--   * TcpTransport      — real non-blocking TCP via LuaSocket (used in-game and
--                         in the socket integration test).
--   * LoopbackTransport — in-memory bus for fast, deterministic unit tests.
--
-- Interface (event pump, driven once per game tick by :poll()):
--   t:listen(host, port)         -> ok, err   (host mode)
--   t:connect(host, port)        -> ok, err   (client mode; async)
--   t:send(conn, msg)            -> queues a message table for delivery
--   t:broadcast(msg, except_conn)-> send to all conns except `except_conn`
--   t:poll()                     -> list of events:
--        { event="connected",    conn=id }
--        { event="disconnected", conn=id, reason=string }
--        { event="message",      conn=id, msg=table }
--   t:close_conn(conn, reason)
--   t:close()
--   t:connections()              -> list of live conn ids
--
-- Conn ids: host assigns increasing integers to accepted clients; a client has
-- exactly one conn to the host, always id 1.
local Protocol = require("net.protocol")
local Log = require("util.log")

local TcpTransport = {}
TcpTransport.__index = TcpTransport

local function load_socket()
  -- LuaSocket is vendored; the caller sets package.path/cpath so that
  -- require("socket") resolves to vendor/socket.lua + socket/core.
  local ok, socket = pcall(require, "socket")
  if not ok then
    error("LuaSocket not available: " .. tostring(socket) ..
      "\nInstall the platform socket/core binary (see tools/build_luasocket).")
  end
  return socket
end

function TcpTransport.new()
  local self = setmetatable({}, TcpTransport)
  self.socket = load_socket()
  self.mode = nil          -- "host" | "client"
  self.listener = nil
  self.conns = {}          -- conn id -> { sock, dec, outbox, state }
  self.next_id = 1
  self.pending_client = nil
  return self
end

local function new_conn(sock, dec)
  return { sock = sock, dec = dec or Protocol.Decoder.new(), outbox = "", state = "open" }
end

function TcpTransport:listen(host, port)
  self.mode = "host"
  local srv, err = self.socket.bind(host or "*", port)
  if not srv then return nil, err end
  srv:settimeout(0)
  self.listener = srv
  self.bind_host, self.bind_port = srv:getsockname()
  return true
end

function TcpTransport:connect(host, port)
  self.mode = "client"
  local c, err = self.socket.tcp()
  if not c then return nil, err end
  c:settimeout(0)
  local ok, cerr = c:connect(host, port)
  -- Non-blocking connect returns nil,"timeout" immediately and completes in the
  -- background; anything else is a hard failure.
  if not ok and cerr ~= "timeout" then
    c:close()
    return nil, cerr
  end
  self.conns[1] = new_conn(c)
  self.conns[1].state = "connecting"
  self.pending_client = 1
  return true
end

function TcpTransport:_enqueue(conn, data)
  local c = self.conns[conn]
  if not c or c.state == "closed" then return end
  c.outbox = c.outbox .. data
end

function TcpTransport:send(conn, msg)
  self:_enqueue(conn, Protocol.encode(msg))
end

function TcpTransport:broadcast(msg, except_conn)
  local frame = Protocol.encode(msg)
  for id, c in pairs(self.conns) do
    if id ~= except_conn and c.state == "open" then
      c.outbox = c.outbox .. frame
    end
  end
end

function TcpTransport:connections()
  local ids = {}
  for id, c in pairs(self.conns) do
    if c.state == "open" then ids[#ids + 1] = id end
  end
  table.sort(ids)
  return ids
end

function TcpTransport:close_conn(conn, reason)
  local c = self.conns[conn]
  if not c then return end
  if c.sock then pcall(function() c.sock:close() end) end
  c.state = "closed"
  self.conns[conn] = nil
  self._pending_disc = self._pending_disc or {}
  self._pending_disc[#self._pending_disc + 1] = { event = "disconnected", conn = conn, reason = reason or "closed" }
end

-- Flush one connection's outbox; returns false if the peer died.
function TcpTransport:_flush(c)
  if #c.outbox == 0 then return true end
  local sent, err, last = c.sock:send(c.outbox)
  if sent then
    c.outbox = ""
    return true
  elseif err == "timeout" then
    c.outbox = c.outbox:sub((last or 0) + 1)
    return true
  else
    return false, err
  end
end

-- Read whatever is available; returns false if the peer closed.
function TcpTransport:_read(c, events, id)
  while true do
    local data, err, partial = c.sock:receive(8192)
    local chunk = data or partial
    if chunk and #chunk > 0 then
      local ok, derr = pcall(function() c.dec:feed(chunk) end)
      if not ok then return false, derr end
      while true do
        local ok2, msg = pcall(function() return c.dec:next() end)
        if not ok2 then return false, msg end
        if not msg then break end
        events[#events + 1] = { event = "message", conn = id, msg = msg }
      end
    end
    if data then
      -- got a full chunk; loop to try reading more
    elseif err == "timeout" then
      return true
    elseif err == "closed" then
      return false, "closed"
    else
      return false, err
    end
  end
end

function TcpTransport:poll()
  local events = {}
  if self._pending_disc then
    for _, e in ipairs(self._pending_disc) do events[#events + 1] = e end
    self._pending_disc = nil
  end

  -- Accept new clients (host).
  if self.listener then
    while true do
      local cli = self.listener:accept()
      if not cli then break end
      cli:settimeout(0)
      local id = self.next_id
      self.next_id = self.next_id + 1
      self.conns[id] = new_conn(cli)
      events[#events + 1] = { event = "connected", conn = id }
    end
  end

  -- Resolve pending client connect.
  if self.pending_client then
    local id = self.pending_client
    local c = self.conns[id]
    if c then
      local _, w = self.socket.select(nil, { c.sock }, 0)
      if w and #w > 0 then
        -- writable => connect finished (success or refused). Probe peername.
        local peer = c.sock:getpeername()
        if peer then
          c.state = "open"
          self.pending_client = nil
          events[#events + 1] = { event = "connected", conn = id }
        else
          self:close_conn(id, "connect failed")
          self.pending_client = nil
        end
      end
    else
      self.pending_client = nil
    end
  end

  -- IO on open connections.
  for id, c in pairs(self.conns) do
    if c.state == "open" then
      local ok, err = self:_read(c, events, id)
      if ok then ok, err = self:_flush(c) end
      if not ok then
        self:close_conn(id, err)
      end
    end
  end

  -- Surface disconnects generated during this poll.
  if self._pending_disc then
    for _, e in ipairs(self._pending_disc) do events[#events + 1] = e end
    self._pending_disc = nil
  end
  return events
end

function TcpTransport:close()
  if self.listener then pcall(function() self.listener:close() end); self.listener = nil end
  for id in pairs(self.conns) do self:close_conn(id, "shutdown") end
  self.conns = {}
end

return { TcpTransport = TcpTransport }