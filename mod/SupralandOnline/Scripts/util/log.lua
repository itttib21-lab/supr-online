-- Leveled logger. In UE4SS it prints to the UE4SS console/log; in tests it
-- prints to stdout. Level is adjustable at runtime via Log.set_level.
local Log = {}

local LEVELS = { trace = 10, debug = 20, info = 30, warn = 40, error = 50, silent = 100 }
local current = LEVELS.info
local sink = nil -- optional function(msg) override (used by tests / GUI)

local function emit(level, ...)
  if LEVELS[level] < current then return end
  local parts = {}
  for i = 1, select("#", ...) do
    parts[#parts + 1] = tostring((select(i, ...)))
  end
  local line = string.format("[SupralandOnline][%s] %s", level:upper(), table.concat(parts, " "))
  if sink then
    sink(level, line)
  else
    print(line)
  end
end

function Log.set_level(name)
  current = LEVELS[name] or LEVELS.info
end

function Log.set_sink(fn) sink = fn end

function Log.trace(...) emit("trace", ...) end
function Log.debug(...) emit("debug", ...) end
function Log.info(...)  emit("info", ...)  end
function Log.warn(...)  emit("warn", ...)  end
function Log.error(...) emit("error", ...) end

return Log