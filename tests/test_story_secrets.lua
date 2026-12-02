-- Cutscenes + secret passages: category matching, one-shot event detection,
-- pooled secret discoveries (gset), and client-side event dispatch.
local H = require("harness")
local Bindings = require("game.bindings")
local Progression = require("sync.progression")
local SupralandAdapter = require("game.supraland_adapter")

H.test("story: secret passages / hidden walls match the secret category", function()
  for _, cls in ipairs({ "BP_SecretDoor_C", "BP_HiddenPassage_C", "BP_FalseWall_C", "BP_IllusionFloor_C" }) do
    local cat = Bindings.match_category(cls)
    H.ok(cat and cat.type == "secret", cls .. " -> secret")
  end
  H.eq(Bindings.match_category("BP_Door_C").type, "door", "plain door still matches door")
end)

H.test("story: cutscenes / cinematics match the sequence category", function()
  for _, cls in ipairs({ "BP_LevelSequence_C", "CutsceneActor_C", "BP_Cinematic_C" }) do
    local cat = Bindings.match_category(cls)
    H.ok(cat and cat.type == "sequence", cls .. " -> sequence")
  end
end)

H.test("story: secret reveal fires a one-shot event only on the transition", function()
  local cat = Bindings.match_category("BP_SecretDoor_C")
  H.eq(Bindings.detect_event(cat, { bRevealed = false }, { bRevealed = true }), "secret_revealed", "false->true fires")
  H.eq(Bindings.detect_event(cat, { bRevealed = true }, { bRevealed = true }), nil, "already true does not re-fire")
  H.eq(Bindings.detect_event(cat, {}, { bRevealed = false }), nil, "false does not fire")
  H.eq(Bindings.detect_event(cat, {}, { Revealed = true }), "secret_revealed", "alias prop fires")
end)

H.test("story: cutscene start fires a one-shot event only on the transition", function()
  local cat = Bindings.match_category("BP_LevelSequence_C")
  H.eq(Bindings.detect_event(cat, { IsPlaying = false }, { IsPlaying = true }), "cutscene", "start fires")
  H.eq(Bindings.detect_event(cat, { IsPlaying = true }, { IsPlaying = true }), nil, "no re-fire while playing")
end)

H.test("story: secret discoveries pool into shared progression (grow-only set)", function()
  local a = Progression.new("a")
  local b = Progression.new("b")
  H.ok(a:apply_op({ op = "member", key = "secrets", member = "secret_1" }), "member added")
  H.ok(b:merge(a), "peer merges the discovery")
  H.ok(b:has("secrets", "secret_1"), "peer now knows the secret")
  H.ok(not b:merge(a), "re-merge is idempotent")
end)

H.test("story: apply_event dispatches to a calibrated client handler", function()
  local ad = SupralandAdapter.new({ config = {} })
  local got = nil
  Bindings.events.cutscene = function(data) got = data end
  ad:apply_event("cutscene", { id = "seq1" })
  H.ok(got and got.id == "seq1", "handler received the event data")
  Bindings.events.cutscene = nil
end)

H.test("story: apply_event default path is safe without a handler", function()
  local ad = SupralandAdapter.new({ config = {} })
  ad:apply_event("secret_revealed", { id = "s1" })
  ad:apply_event("unknown_event", {})
  H.ok(true, "default notifications do not throw headless")
end)

return H
