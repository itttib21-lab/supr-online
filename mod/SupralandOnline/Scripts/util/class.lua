-- Tiny class helper (single inheritance) used across the mod.
-- Dependency-free so it works inside UE4SS and in plain Lua tests.
--
--   local Animal = Class.extend()
--   function Animal:ctor(name) self.name = name end
--   local Dog = Class.extend(Animal)
--   function Dog:ctor(name) Dog.super.ctor(self, name) end
--   local d = Dog.new("Rex")
local Class = {}

function Class.extend(base)
  local c = {}
  c.__index = c
  c.super = base
  if base then setmetatable(c, { __index = base }) end
  function c.new(...)
    local self = setmetatable({}, c)
    if c.ctor then c.ctor(self, ...) end
    return self
  end
  return c
end

return Class