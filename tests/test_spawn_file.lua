-- v0.7.10 regression: a missing / empty / corrupt spawn_point.json must never
-- break mod startup. In 0.7.8–0.7.9 main.lua referenced the json module without
-- requiring it, so an empty spawn file (left by a failed so.setspawn write)
-- aborted main.lua at load time: "attempt to index a nil value (global 'json')".
local H = require("harness")

local main_path = package.searchpath("main", package.path)
local config = require("config")

local function spawn_path()
  return main_path:gsub("main%.lua$", "spawn_point.json")
end

local function write_file(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text); f:close()
end

local function load_main()
  local chunk = assert(loadfile(main_path))
  return pcall(chunk)
end

local function with_spawn_file(text, fn)
  local path = spawn_path()
  local saved = nil
  local f = io.open(path, "r")
  if f then saved = f:read("*a"); f:close() end
  write_file(path, text)
  local ok, err = pcall(fn)
  os.remove(path)
  if saved then write_file(path, saved) end
  config.spawn_point = nil
  if not ok then error(err, 2) end
end

H.test("startup: main.lua loads with an EMPTY spawn_point.json", function()
  H.ok(main_path, "main.lua found on package.path")
  with_spawn_file("", function()
    H.ok(load_main(), "empty spawn file does not abort mod startup")
    H.eq(config.spawn_point, nil, "no spawn point invented from an empty file")
  end)
end)

H.test("startup: main.lua loads with a CORRUPT spawn_point.json", function()
  with_spawn_file("{corrupt!!", function()
    H.ok(load_main(), "corrupt spawn file does not abort mod startup")
    H.eq(config.spawn_point, nil, "corrupt file ignored")
  end)
end)

H.test("startup: a VALID spawn_point.json is loaded into config", function()
  with_spawn_file('{"x":123,"y":456,"z":789}', function()
    H.ok(load_main(), "valid spawn file loads")
    H.eq(config.spawn_point, { x = 123, y = 456, z = 789 }, "spawn point restored from disk")
  end)
end)

return H
