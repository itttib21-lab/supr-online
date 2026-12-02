# Shared progression

Campaign progression is pooled across players using a small **state-based CRDT**
(`sync/progression.lua`). Every peer has a stable `node` id; local mutations only
touch that node's slice, so merges are **commutative, associative, and
idempotent** — concurrent edits from different players converge without a lock.

## Registers

| Register | Shape | Merge rule | Use |
|----------|-------|-----------|-----|
| `flags` | `key → bool` | OR (monotonic true) | abilities, quest completion |
| `gset` | `key → {member=true}` | set union (grow-only) | discovered secrets, unique pickups |
| `counters` | `key → {node → {p,n}}` | PN-counter (component-wise max) | shared coin purse |
| `lww` | `key → {v, ts, node}` | last-writer-wins (ts, then node) | checkpoint / story stage |

### Why these merge safely

- **flags**: once anyone unlocks an ability, everyone has it; it never re-locks.
- **gset**: discoveries only ever accumulate; the union is the same regardless of
  merge order.
- **counters (PN-counter)**: each node keeps its own positive (`p`) and negative
  (`n`) totals. Value = Σ(p − n). Merging takes the component-wise max per node,
  so re-receiving the same state is a no-op and spending (negative) works.
- **lww**: newest timestamp wins; ties broken by node id for determinism.

The host applies client `progress` intents attributed to the client's node, then
broadcasts the merged state. Clients merge it (idempotent) and reflect shared
fields back into the game.

## Binding progression to Supraland

`game/bindings.lua → progress_fields` maps shared keys to player properties:

```lua
Bindings.progress_fields = {
  { key = "coins", prop = "Coins", kind = "count", share = false },
  -- { key = "ability_doublejump", prop = "bHasDoubleJump", kind = "flag", share = true },
  -- { key = "story_stage", prop = "StoryStage", kind = "lww", share = true },
}
```

- `kind`: `flag` | `count` | `lww` | `gset`.
- `share`: if `true`, the merged shared value is **written back** to the local
  player property.

Shipped active by default (v0.7.0): `secrets` (`gset`, `share=false`) — secret
passage discoveries are pooled as a grow-only set when a `secret` actor reveals
(the adapter adds the actor id as a member); and `story_stage` (`lww`,
`share=false`) — cutscene/story stage syncs last-writer-wins without touching the
game's own story logic. Set `share=true` only after verifying write-back safety.

### ⚠️ The coin-pooling caveat

`coins` defaults to **`share = false`**. The game *also* increments `Coins` when
you pick up a coin. If you set `share = true`, the mod writes the pooled total
back to `Coins`, which can **double-count** or fight the game's own logic.

Recommended approaches:
- **Contributions only (`share=false`, default):** each player's pickups add to a
  shared *counter* visible in `so.status`, but the game's own `Coins` is left
  alone. Safe; good for a shared score / goal.
- **Shared purse (`share=true`):** only enable after verifying in-game that
  writing `Coins` doesn't conflict with pickup logic (e.g. test picking up a coin
  and watching the value). You may need to bind a different property or disable
  the game's increment via a hook.

Flags (abilities) and gset (discoveries) are **safe to share** because they are
monotonic — setting them true never conflicts with the game granting them.

## Calibration

Use `so.dumpplayer` to list the local player's properties, then add/rename
`progress_fields` entries to match your build. See [CALIBRATION.md](CALIBRATION.md).

## Persistence

Progression is shared **within a session**. It is not written to save files (the
mod never touches saves). When the host saves, their game save reflects whatever
the game itself recorded; shared-only state (e.g. a pooled counter) lives for the
session. Cross-session persistence of pooled state is a possible future
enhancement (see LIMITATIONS.md).