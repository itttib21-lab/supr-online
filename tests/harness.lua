-- Minimal test harness. No external deps.
local H = {}
local tests = {}
local only = nil

function H.test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end
function H.only(name) only = name end

local function deep_equal(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not deep_equal(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end
H.deep_equal = deep_equal

function H.eq(a, b, msg)
  if not deep_equal(a, b) then
    error((msg or "eq failed") .. "\n  expected: " .. H.dump(b) .. "\n  actual:   " .. H.dump(a), 2)
  end
end
function H.ok(v, msg) if not v then error(msg or "expected truthy", 2) end end
function H.near(a, b, eps, msg)
  if math.abs(a - b) > (eps or 1e-6) then
    error((msg or "near failed") .. " (" .. a .. " vs " .. b .. ")", 2)
  end
end

function H.dump(v, indent)
  indent = indent or ""
  if type(v) ~= "table" then
    if type(v) == "string" then return string.format("%q", v) end
    return tostring(v)
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = indent .. "  " .. tostring(k) .. "=" .. H.dump(v[k], indent .. "  ")
  end
  return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
end

function H.run()
  local pass, fail = 0, 0
  for _, t in ipairs(tests) do
    if only and not t.name:find(only, 1, true) then goto continue end
    local ok, err = xpcall(t.fn, debug.traceback)
    if ok then
      pass = pass + 1
      print(string.format("  ok   %s", t.name))
    else
      fail = fail + 1
      print(string.format("  FAIL %s\n%s", t.name, err))
    end
    ::continue::
  end
  print(string.format("\n%d passed, %d failed", pass, fail))
  return fail == 0
end

return H