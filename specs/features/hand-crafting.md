---
service: zig_engine
created: 2026-12-11
status: implemented
---

# Craft a block in the player's hands

## Intent

Let a player turn a carried log into planks or a toolbox, or turn planks into a pallet,
a basket or a toolbox. Each recipe uses the single carried slot and can be started anywhere.

## Context

Mining a tree trunk already yields one `tree_trunk`. Planks already have a material,
appearance and placement rules. The toolbox is a new material. The world-data service
owns the carried slot and commits its changes together with terrain edits and manual
warehouse transfers. [Material definitions](../../src/engine/voxel/voxel_chunk.zig) ·
[Player inventory authority](warehouses.md#player-inventory-authority)

Player placement uses a timed hold with its own progress bar below the crosshair. The
game also has modal dialogs with a free cursor, and a world clock that can slow down or
pause independently of rendering. [Player interaction](../../src/voxel_app/player_interaction.zig) ·
[Input and dialogs](../../docs/scenes.md) · [World clock](../../docs/world-clock.md)

## Requirements

- R1. Each recipe consumes one carried input and produces one carried
  output. The input occupies the slot and remains usable until completion.

  | Input | Output | World time |
  | --- | --- | ---: |
  | Log (`tree_trunk`) | Planks (`planks`) | 10 s |
  | Log (`tree_trunk`) | Toolbox | 20 s |
  | Log (`tree_trunk`) | Sapling | 10 s |
  | Planks (`planks`) | Pallet | 10 s |
  | Planks (`planks`) | Basket | 20 s |
  | Planks (`planks`) | Toolbox | 10 s |

  Placing a basket on real floor registers a gatherer's hut.
  Sapling planting follows separate tree lifecycle rules.
  [Gathering rules](food.md#gathering) · [Tree lifecycle](tree-lifecycle.md#from-log-to-adult)

- R2. A fresh `Tab` press in ordinary player control opens the crafting dialog for the carried
  material. With empty hands, show the action error `You need a block in your hands to craft.`
  and keep the game view active. With an item, show the available outputs and the duration
  of each recipe. For an item with zero recipes, keep the dialog open and display
  `No recipes for this block.`
- R3. Selecting a recipe starts one craft for that player and closes the dialog. Walking,
  looking around and opening or closing a non-pausing interface allow the craft to continue.
  Show a long progress bar at the bottom of the game view while crafting. Keep the existing
  hold indicator available when the player also attempts placement.
- R4. Pressing `Tab` during a craft opens its active view with the output, time remaining and
  a `Cancel` button. Cancel keeps the input, discards elapsed progress and immediately
  shows the recipes for the item now in hand in the same dialog. Escape dismisses either
  view and preserves the craft. If it finishes with the dialog open, refresh the view
  for the actual output. A recipe click must not also start a world interaction.
- R5. Measure from the accepted start on the common world clock. At the deadline,
  replace the original input with exactly one output and clear the craft together.
  Save the accepted craft with the player's inventory and restore its remaining world
  time. A paused or closed world earns zero progress.
- R6. A successful action that spends the input before the deadline cancels the craft
  in the same inventory change. This includes ordinary placement, filling a construction
  target, or depositing at a warehouse. Interrupted holds and rejected commands preserve
  the craft. Taking another log after spending the first starts with no progress.
  If crafting finishes during a hold, discard the obsolete hold. Acting on the new
  item requires a fresh press.
- R7. The toolbox has a distinct appearance in hand and in the world. A player can place
  it on an eligible floor directly below, recover it as one toolbox, and deposit or take
  one at a matching warehouse. A placed toolbox has collision and provides zero structural
  support. Check dependencies when its floor is edited. A block above may still be legal
  if it has independent support. Existing plank behavior applies to crafted planks.

## Clarifications

- Q1. Which clock sets the pace? Use world time for all recipes. Seven world seconds
  into crafting a toolbox from a log, the player has thirteen left, including after a save
  and reopen.
- Q2. How should simultaneous use be resolved? Resolve a due craft before
  processing an inventory use or cancellation at the same
  world timestamp. Before the deadline, an accepted use or cancellation wins. A delayed
  request targeting the old item or craft cannot act on its replacement.
- Q3. Which surfaces support the toolbox? The toolbox uses the existing pallet
  floor eligibility for the cell below. This permits ordinary planks as a floor and
  excludes putting one toolbox on another. Give the toolbox its own appearance and
  collision. [Floor eligibility](../../docs/block-placement.md#pallets-and-packed-warehouse-cargo)
- Q4. Where does the shortcut apply? Use ordinary player input. Text entry, the map,
  other foreground tools and their dialogs keep control of their own keys. The observer's
  selected material is separate from the player's carried item. Switching to spectator
  view after starting a craft leaves it on the same world schedule.

## Acceptance Criteria

- AC1. GIVEN empty hands WHEN the player presses `Tab` THEN the specified error appears
  and the crafting dialog stays closed. [R2]
- AC2. GIVEN a log WHEN the player opens crafting THEN the two rows offer one block
  of planks in 10 s and one toolbox in 20 s. GIVEN carried planks, the dialog offers one
  pallet or one toolbox in 10 s, or one basket in 20 s. GIVEN a toolbox or pallet, the dialog
  displays the no-recipes message. [R1, R2]
- AC3. GIVEN any recipe WHEN the player selects it and walks away THEN the dialog
  closes, the bottom bar advances, the hand retains the input until the deadline and
  then holds one chosen output. The bar disappears. [R1, R3, R5]
- AC4. GIVEN an active craft WHEN the player opens it, presses Escape, reopens it and
  clicks `Cancel` before the deadline THEN Escape preserved progress, cancellation
  keeps the input and shows its recipes, and a newly selected recipe starts from zero. [R4]
- AC5. GIVEN an active craft visible in the dialog WHEN it finishes THEN the dialog
  shows the options for the new item and the old Cancel action cannot undo completion. [R4, R5]
- AC6. GIVEN an active craft WHEN a placement hold is released early or a warehouse
  rejects a deposit THEN the log and original deadline survive. WHEN terrain placement,
  construction fulfillment or a deposit succeeds before the deadline THEN that destination
  receives the log once and the old craft produces nothing, even after another log is taken. [R6]
- AC7. GIVEN a placement hold for the original log WHEN crafting finishes before the
  hold commits, including at the same timestamp under Q2, THEN the product stays in
  hand and the target stays unchanged until a new action. [R5, R6]
- AC8. GIVEN a toolbox recipe with 7 s elapsed WHEN the world pauses, is saved and
  reopens THEN the player holds the log and needs 13 more world seconds. Under slowdown
  those seconds elapse at world speed. Reopening after completion yields one toolbox
  and no pending craft. [R5]
- AC9. GIVEN a crafted toolbox WHEN placed on a valid floor and subsequently recovered
  THEN the world shows a colliding toolbox and recovery returns one toolbox. Placement
  over air or another toolbox fails, and removing its required floor is rejected. [R7]
- AC10. GIVEN a placed toolbox WHEN a block above relies solely on the toolbox THEN
  ordinary placement and blueprint-target fulfillment reject it. WHEN planks above have
  valid already-real lateral support THEN both paths allow them under their respective
  support rules. [R7]
- AC11. GIVEN the warehouse material chooser WHEN the player selects toolboxes, configures
  a warehouse, deposits a toolbox, saves, reopens and takes it back THEN one unit makes
  the round trip as a toolbox. [R7]
- AC12. GIVEN blueprint name entry or spectator control WHEN the user presses `Tab` THEN
  the foreground retains its existing behavior and the player's inventory is untouched. [R2, Q4]

## Constraints

Keep the craft and its completion under the existing player inventory authority. Retries,
stale replies and client prediction must preserve a single inventory outcome. Derive HUD
progress from the accepted schedule. Idle players need no periodic inventory scan.

## Out of Scope

Workbench construction, workstation recipes, multiple ingredients, batch crafting and NPC
production belong to later features.

## Plan

1. Add the toolbox material across placement, support, recovery, rendering, warehouse
   selection and save validation. Reuse the existing plank material unchanged.
2. Define the hand recipes. Add per-player start, cancel and completion to the
   world-data service. Capture the active recipe and schedule with the carried item
   and check every path that can spend it.
3. Connect the game dialog and HUD to authoritative inventory and world time. Exercise
   normal input, competing holds and save/reopen through their ordinary entry points.

## Tasks

- [x] T1. Verify the toolbox material through placement, recovery and storage (AC9–AC11).
- [x] T2. Implement inventory crafting, deadline ordering and persistence (AC3–AC8).
- [x] T3. Implement the recipe and active views, error, input routing and HUD (AC1–AC5, AC7, AC12).
- [x] T-val. Run the acceptance scenarios, including all recipes through the player UI.
  Check the English recipe rows, messages and Cancel label in the rendered dialog and action error.

### T2 authority boundary

The service exposes value-only hand recipes, accepted schedules, start/cancel commands
and a coalesced per-player observation replica. Player terrain/construction/warehouse
uses carry the item revision captured at action start; craft cancellation names its
accepted generation. Due crafts resolve before same-timestamp use/cancel, including
retained command retries and an executor deadline backlog. Inventory schema 2 in format
20 persists slot revision, craft generation and exact common-clock schedule. Formats
16–19 remain readable with revision zero and no active craft. No offline time is added.

See [authority and observation APIs](../../docs/persistence.md#hand-crafting-authority).

### T3 and acceptance validation

In [the Game client](../../src/voxel_app/main.zig), Tab opens the dialog in ordinary
player control. Selecting a recipe or pressing Escape closes the dialog. An admitted
Cancel immediately shows disabled recipes until its result arrives. Delayed
terrain/warehouse acquisitions keep recipes disabled until
the observed material and revision agree with the settled carried slot. Admission and
rejection errors remain visible inside the dialog and clear on retry or reopening.

The HUD and active view share one lock-free sample of published common world time per
rendered frame. The lower white bar reserves its own lane above simulation feedback;
placement diagnostics move above it, and the crosshair hold remains available. Neither
rendering nor client prediction completes a craft or changes the authoritative slot.
One retained command identity is retried at a bounded rate and acknowledged on delivery;
late results update values without reopening dismissed or replaced UI.

| Acceptance | Verification |
| --- | --- |
| AC1–AC5 | `hand crafting Tab and ImGui clicks select recipes cancel escape and show progress` runs all recipes through Tab and actual ImGui button clicks, walks, checks retained input, remaining time, immediate cancellation view, restart at zero, pause and completion with the dialog open. It clicks the pallet recipe from the same dialog after crafting planks and verifies that the new craft uses the updated inventory revision. `hand crafting English empty error and no recipes render through the game font` checks empty hands, toolboxes and pallets. |
| AC6 | Service tests `hand craft successful terrain construction and warehouse uses cancel atomically and old uses cannot spend another log` and `hand craft equal timestamp use ordering and rejected uses preserve original deadline`; the Game scenario also releases a placement hold early. |
| AC7 | `hand crafting completion clears an obsolete real E placement hold until a fresh press`, plus the service's equal-timestamp ordering regression. |
| AC8 | Service regression `hand craft cancellation discards progress fences newer craft and reopens with thirteen world seconds remaining` covers pause/save/reopen, while the published-clock regressions cover fractional input, slowdown and paused reads. |
| AC9–AC11 | Existing `toolbox public placement recovery warehouse transfer and save reopen retain exactly one item`, `toolbox authority ordinary and blueprint support reject the fixture and accept real lateral planks`, and toolbox terrain-collision tests. |
| AC12 | `hand crafting Tab respects all foreground and spectator gates and stale replies cannot reopen`, plus the existing blueprint foreground-routing regression. |

Additional Game regressions drop a result notification and recover through the retained
command, show Busy/session errors and a rejected deadline-racing Cancel in the modal,
block clicks during predicted acquisitions, and check diagnostic/bar/hold geometry at
1× and 2× DPI. Narrow-window checks keep wrapped messages and recipe click rectangles
inside the capped dialog, including the first frame after cancellation. English recipe rows, messages and errors are checked against the glyphs emitted by
actual Dear ImGui frames using the game's font. Local overlay raster captures were
visually checked for the dialog, active view, progress bars and specified action error.
No new font asset or dependency was required.

Validation uses Zig 0.17.1 and
`env ZIG_GLOBAL_CACHE_DIR=/private/tmp/zig-engine-global-cache zig build … -j3`:
production build passed; `test-app -Dtest-filter='hand crafting'` passed all 20 selected
tests, and the existing blueprint foreground-routing selection passed. UI and visual
checks used automated real Game/ImGui frames and overlay raster captures; they do not
represent a manual play session.
