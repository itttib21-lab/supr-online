local H = require("harness")
local Protocol = require("net.protocol")

H.test("protocol: encode/decode roundtrip with utf8 + nested", function()
  local msg = { t = "chat", text = "привет 🌍", n = 42, nested = { a = 1, b = { 2, 3 } } }
  local dec = Protocol.Decoder.new()
  dec:feed(Protocol.encode(msg))
  local out = dec:next()
  H.eq(out.text, msg.text)
  H.eq(out.n, 42)
  H.eq(out.nested.b[2], 3)
  H.eq(dec:next(), nil)
end)

H.test("protocol: streaming across arbitrary chunk boundaries", function()
  local frame = Protocol.encode({ t = "delta", seq = 7, entities = { a = { type = "door", props = { open = true } } } })
  local dec = Protocol.Decoder.new()
  for i = 1, #frame do
    dec:feed(frame:sub(i, i))
    local m = dec:next()
    if i < #frame then H.eq(m, nil) else H.eq(m.seq, 7) end
  end
end)

H.test("protocol: multiple frames in one buffer drain in order", function()
  local dec = Protocol.Decoder.new()
  dec:feed(Protocol.encode({ t = "a", i = 1 }) .. Protocol.encode({ t = "b", i = 2 }) .. Protocol.encode({ t = "c", i = 3 }))
  local out = dec:drain()
  H.eq(#out, 3)
  H.eq(out[1].t, "a"); H.eq(out[2].t, "b"); H.eq(out[3].t, "c")
end)

H.test("protocol: oversize frame is rejected", function()
  local dec = Protocol.Decoder.new()
  -- craft a length prefix larger than MAX_FRAME
  local big = Protocol.MAX_FRAME + 1
  local prefix = string.char(math.floor(big / 16777216) % 256, math.floor(big / 65536) % 256, math.floor(big / 256) % 256, big % 256)
  dec:feed(prefix .. "xxxx")
  H.ok(not pcall(function() return dec:next() end), "should error on oversize")
end)

H.test("protocol: bad json is rejected", function()
  local dec = Protocol.Decoder.new()
  local body = "{not json"
  local prefix = string.char(0, 0, 0, #body)
  dec:feed(prefix .. body)
  H.ok(not pcall(function() return dec:next() end), "should error on bad json")
end)

return H