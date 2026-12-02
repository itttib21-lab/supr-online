# Calibrating bindings for your Supraland version

The sync engine is game-agnostic. `Scripts/game/bindings.lua` tells it **which
actors and player properties to replicate**. Defaults use common Unreal naming,
but Supraland's exact names vary by version — calibrate once and you're done.

You'll use the UE4SS console (or in-game console). All `so.*` commands print to
the UE4SS log/console.

## Step 1 — find the actor classes

Load into the world, then:
```
so.dumpactors
```
This lists every actor class with a count, e.g.:
```
BP_Door_C                 x14
BP_CoinPickup_C           x210
BP_Switch_C               x37
BP_TreasureChest_C        x9
BP_Enemy_Spider_C         x42
```
Filter to what you care about:
```
so.dumpactors door
so.dumpactors coin
```

> UE4SS also has a built-in `DumpAllActors()` for a full engine dump to disk.

## Step 2 — inspect an actor's properties

```
so.inspect BP_Door_C
```
Prints matching actors and their readable state properties:
```
---- BP_Door_C  [PersistentLevel.BP_Door_C_7] ----
    bOpen = false
    bLocked = false
    Location = 1200.0, -340.0, 96.0
```
Note the **property names** that represent the state you want to sync
(`bOpen`, `bLocked`, …).

## Step 3 — edit `bindings.lua`

Match the class pattern and list the properties:
```lua
{
  type = "door",
  class_patterns = { "door" },           -- substring, case-insensitive
  props = { "bOpen", "bLocked" },        -- the names you found
},
```
If the state lives under a different name than you want on the wire:
```lua
props = { { name = "bIsOpen", key = "open" } },
```

### Custom read/apply (for stubborn actors)

If setting a property doesn't reproduce the game's behavior, call the actor's own
UFunction instead. Find function names via a UE4SS SDK dump, then:
```lua
{
  type = "door",
  class_patterns = { "door" },
  read = function(actor, UE)
    return { open = UE.read_prop(actor, "bOpen") }
  end,
  apply = function(actor, props, UE)
    if props.open then
      pcall(function() actor:OpenDoor() end)   -- the real UFunction
    else
      pcall(function() actor:CloseDoor() end)
    end
  end,
},
```

### Collected pickups

Coins/pickups use `on_remove = "hide"` (default) so a collected item disappears
for everyone without destroying level state. Use `"destroy"` if you prefer.

### Cutscenes & secret passages (v0.7.0)

Two categories ship pre-wired:

- `secret` — hidden doors/walls/floors/illusion passages. Reveal/open props sync
  both ways; a reveal fires `secret_revealed` and pools the actor id into the
  shared `secrets` grow-only set.
- `sequence` — cutscene / level-sequence actors. Play state syncs; starting
  playback fires `cutscene`.

By default clients only get a **notification** for these events. To actually play
the same cutscene / reveal on clients, calibrate a handler once you know the
game's UFunction names (find them via `so.inspect` on the sequence/secret actor):

```lua
-- in bindings.lua, after the tables:
Bindings.events.cutscene = function(data, UE)
  UE.on_game_thread(function()
    local info = ... -- locate the sequence actor by data.id
    -- pcall(function() info.actor:Play() end)  -- real UFunction name varies
  end)
end
Bindings.events.secret_revealed = function(data, UE)
  -- optional: play a reveal sound / effect on clients
end
```

The transition detector is data-driven: `event_on = { props={...}, value=true,
event="name" }` on a category fires the event only when a watched prop flips to
`value` (no re-fire while it stays true). Add `progress_member_key="secrets"` to
also pool discoveries.

## Step 4 — progression fields

```
so.dumpplayer
```
Lists the local player pawn's properties:
```
==== player pawn: BP_PlayerCharacter_C ====
    Coins = 137
    MaxCoins = 999
    Health = 100
    bHasDoubleJump = true
    ...
```
Add entries to `progress_fields`:
```lua
Bindings.progress_fields = {
  { key = "coins", prop = "Coins", kind = "count", share = false },
  { key = "ability_doublejump", prop = "bHasDoubleJump", kind = "flag", share = true },
}
```
Read [PROGRESSION.md](PROGRESSION.md) before enabling `share = true` on counters.

## Step 5 — reload & test

- Hot-reload mods in UE4SS (default **Ctrl+R**) or restart the game.
- Host with `so.host`, join from a second instance, interact with a calibrated
  object, and confirm it changes on both. `so.status` shows the synced entity
  count.

## Tips

- Start with a few high-value categories (doors, coins, switches) and expand.
- `so.inspect` only probes a candidate property list; if a property isn't shown,
  do a full UE4SS object dump to find its exact name and add it to `props`.
- Class patterns are substrings — `"door"` matches `BP_Door_C`, `BP_SlidingDoor_C`.
- First matching category wins; order categories from specific to general.