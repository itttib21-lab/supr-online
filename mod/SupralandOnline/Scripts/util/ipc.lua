-- File-based IPC between the UE4SS mod and the companion bridge.
--
-- Two primitives, both pure-Lua (io/os only), so they work inside UE4SS and in
-- the standalone bridge without any C module:
--
--   Mailbox  — append-only JSONL queue with monotonic seq + ack-based compaction.
--              Used for things that must not be dropped (intents, apply cmds).
--   Snapshot — a single JSON document rewritten atomically (latest-wins).
--              Used for high-rate state (transform, world scan, status).
--
-- Concurrency: the writer appends whole lines; the reader skips an unparseable
-- trailing line (a partial write in flight). Compaction only removes lines the
-- reader has acked, so it never drops unread messages.
local json = require("util.json")

local IPC = {}

local function read_all(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- Write a snapshot. Direct truncate+write (no temp file / rename): on Windows
-- the remove+rename dance fails and retries whenever the bridge process holds
-- the file open for reading, which made every moving-player write expensive.
-- Readers are tolerant of a partial read (json.decode is pcall-guarded and the
-- mailbox skips incomplete lines), so a occasionally-torn read just falls back
-- to the previous value for one tick.
local function write_atomic(path, content)
  local f = io.open(path, "w")
  if not f then return false end
  f:write(content)
  f:close()
  return true
end

-- ---------------------------------------------------------------------------
-- Snapshot
-- ---------------------------------------------------------------------------
local Snapshot = {}
Snapshot.__index = Snapshot

function IPC.snapshot(path)
  return setmetatable({ path = path }, Snapshot)
end

function Snapshot:write(obj)
  local content = json.encode(obj)
  -- Idle fast path: skip the disk write when the encoded content is identical
  -- to the last write (e.g. an idle player's state). Saves file churn on the
  -- game thread; readers keep seeing the same (latest) content.
  if content == self._last then return true end
  self._last = content
  return write_atomic(self.path, content)
end

function Snapshot:read()
  local s = read_all(self.path)
  if not s or s == "" then return nil end
  local ok, obj = pcall(json.decode, s)
  if ok then return obj end
  return nil
end

-- ---------------------------------------------------------------------------
-- Mailbox (append-only JSONL + ack)
-- ---------------------------------------------------------------------------
local Mailbox = {}
Mailbox.__index = Mailbox

function IPC.mailbox(path)
  return setmetatable({ path = path, ack_path = path .. ".ack", seq = 0, last_read = 0,
    _offset = 0, _last_acked = nil }, Mailbox)
end

-- Writer: append one message, returns its seq.
function Mailbox:append(obj)
  self.seq = self.seq + 1
  obj.seq = self.seq
  local f = io.open(self.path, "a")
  if not f then return nil end
  f:write(json.encode(obj), "\n")
  f:close()
  return self.seq
end

-- Batch append: one open/write/close for many messages (host start seeds the
-- whole world at once; per-message opens caused a long game-thread stall).
function Mailbox:append_batch(objs)
  if not objs or #objs == 0 then return end
  local parts = {}
  for i, obj in ipairs(objs) do
    self.seq = self.seq + 1
    obj.seq = self.seq
    parts[i] = json.encode(obj)
  end
  local f = io.open(self.path, "a")
  if not f then return end
  f:write(table.concat(parts, "\n"), "\n")
  f:close()
end

-- Reader: return messages with seq > last_read, in order. Updates last_read.
-- Incremental: only the bytes appended since the previous read are parsed, so
-- an idle mailbox costs one seek and a mailbox with history never re-parses it.
-- A shrunk file means the writer compacted — restart from the beginning. A
-- same-size file means no new appends (compaction only removes lines, so it can
-- never produce a same-size file with different content).
function Mailbox:read_new()
  local f = io.open(self.path, "r")
  if not f then return {} end
  local size = f:seek("end") or 0
  if size < self._offset then self._offset = 0 end   -- compacted / recreated
  if size == self._offset then f:close(); return {} end
  f:seek("set", self._offset)
  local chunk = f:read("*a") or ""
  f:close()
  local last_nl = chunk:match(".*()\n")
  local complete = last_nl and chunk:sub(1, last_nl) or ""
  self._offset = self._offset + #complete   -- leave a partial trailing line for next time
  local out = {}
  local max_seq = self.last_read
  for line in complete:gmatch("[^\n]+") do
    local ok, obj = pcall(json.decode, line)
    if ok and type(obj) == "table" and type(obj.seq) == "number" then
      if obj.seq > self.last_read then
        out[#out + 1] = obj
        if obj.seq > max_seq then max_seq = obj.seq end
      end
    end
    -- unparseable line (corrupt / partial) is ignored
  end
  self.last_read = max_seq
  return out
end

-- Reader: publish how far we've consumed, so the writer can compact safely.
-- Only writes when the ack actually advanced (was a file write every tick).
function Mailbox:ack()
  if self.last_read == self._last_acked then return end
  self._last_acked = self.last_read
  write_atomic(self.ack_path, tostring(self.last_read))
end

function Mailbox:_acked_seq()
  local s = read_all(self.ack_path)
  return tonumber(s) or 0
end

-- Writer: drop acked lines once the file grows. Keeps a safety margin.
function Mailbox:compact(max_lines)
  max_lines = max_lines or 512
  local s = read_all(self.path)
  if not s then return end
  local lines = {}
  for line in s:gmatch("[^\n]+") do lines[#lines + 1] = line end
  if #lines <= max_lines then return end
  local acked = self:_acked_seq()
  local kept = {}
  for _, line in ipairs(lines) do
    local ok, obj = pcall(json.decode, line)
    if ok and type(obj) == "table" and type(obj.seq) == "number" and obj.seq > acked then
      kept[#kept + 1] = line
    end
  end
  write_atomic(self.path, table.concat(kept, "\n") .. (#kept > 0 and "\n" or ""))
end

IPC.Snapshot = Snapshot
IPC.Mailbox = Mailbox
IPC.read_all = read_all
IPC.write_atomic = write_atomic

return IPC