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

local function write_atomic(path, content)
  local tmp = path .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then return false end
  f:write(content)
  f:close()
  os.remove(path)
  local ok = os.rename(tmp, path)
  if not ok then
    -- Windows rename can fail if target exists; fall back to direct write.
    local g = io.open(path, "w")
    if g then g:write(content); g:close(); os.remove(tmp) end
  end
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
  return write_atomic(self.path, json.encode(obj))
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
  return setmetatable({ path = path, ack_path = path .. ".ack", seq = 0, last_read = 0 }, Mailbox)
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

-- Reader: return messages with seq > last_read, in order. Updates last_read.
function Mailbox:read_new()
  local s = read_all(self.path)
  if not s or s == "" then return {} end
  local out = {}
  local max_seq = self.last_read
  for line in s:gmatch("[^\n]+") do
    local ok, obj = pcall(json.decode, line)
    if ok and type(obj) == "table" and type(obj.seq) == "number" then
      if obj.seq > self.last_read then
        out[#out + 1] = obj
        if obj.seq > max_seq then max_seq = obj.seq end
      end
    end
    -- unparseable trailing line (partial write) is ignored
  end
  self.last_read = max_seq
  return out
end

-- Reader: publish how far we've consumed, so the writer can compact safely.
function Mailbox:ack()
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