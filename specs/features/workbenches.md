---
service: zig_engine
status: implemented
---

# Workbenches

## Intent

Let a player assemble a workbench from blocks and choose a recipe for automatic
production. When NPC food is short, the player can start one faster batch. Its products
stay at the bench until the whole batch can enter its output buffer.

## Context

Hand crafting already supplies the three members. The toolbox needs a real floor directly
below and provides no structural support. Blueprints can capture, rotate and build the
real planks and toolbox. The material catalog includes cement, plain concrete and
reinforced concrete.
The longer-term kiln and aggregate chain remains in the game vision.
[Hand crafting](hand-crafting.md) · [Placement](../../docs/block-placement.md) ·
[Material catalog](../../src/engine/voxel/voxel_chunk.zig) ·
[Cement and concrete production](../../docs/game-vision.md#cement-and-concrete-production)

Simulation already separates production from outbound delivery. A consumer publishes input
demand, and a producer offers finished stock. Workbenches can deliver to other workbenches,
construction sites and warehouses. All three warehouse roles can supply ingredients and
receive finished products. The 5,000 m range, relay selection, balancing thresholds and
dispatch rule in the warehouse-balancing feature apply to transfers between warehouses.
[Supply and demand](../../docs/simulation-notes.md#event-driven-demand-and-supply-matching) ·
[Warehouse roles](warehouse-balancing.md) · [Direct deliveries](direct-workbench-deliveries.md) ·
[Multiblock structures](../../docs/multiblock-structures.md)

## Requirements

- **R1. Recognition.** Looking from the working side, the three real members at base height
  read left to right as `Planks | Planks | Toolbox`. Resolve the front from this order,
  independently of the camera. The pattern can face any of the four horizontal directions.
  The envelope is five cells wide, two deep and four high. Of its 40 terrain cells, three
  contain the members and the other 37 must be clear at registration. All ten cells
  directly beneath the 5×2 footprint must provide real floor, including the entire
  front row. These cells sit one layer below the 40-cell envelope. While registered,
  the bench protects each of the ten against edits that would remove its floor.

  | Base layer seen from above | Left end | Left member | Centre | Right member | Right end |
  | --- | --- | --- | --- | --- | --- |
  | Rear row | Input pallet | Planks | Planks | Toolbox | Output pallet |
  | Front row, facing the members | Air | Air | Air | Air | Air |

  Both buffer columns are clear before registration. The three layers above the base
  are initially clear across both rows. Seen from the working aisle, the input pallet
  is on the left and the output pallet on the right, beside the toolbox, in every rotation.
- **R2. Trigger and claims.** Reconsider local candidates when a committed edit places
  a member, supplies the last missing floor cell or clears an obstruction, including one
  in the upper front row. R13 covers candidates inside a construction site. A miniature,
  an unconfirmed edit and warehouse cargo cannot complete a pattern.
  Expiry of a placed food crate counts as clearing an obstruction even when
  nobody observes the area. [Food storage rules](food.md#food-and-storage)
  In a readable save from before workbenches, an existing pattern stays ordinary
  terrain when the world opens or its chunks load. A committed edit to its members,
  required floor or clearance triggers a local check of the resulting pattern.
  Registration and its claims begin only if the pattern then meets the usual rules.
  Register each valid bench once and protect all 40 cells from terrain placement and removal.
  Two facing benches may share a one-cell-wide front aisle. The overlapping cells must
  be front-row clearance for both benches. Each bench protects the shared clearance and
  its required floor independently. Each uses its own buffer for transfers at a shared
  access cell. A bench and a warehouse can likewise share a one-cell-wide aisle when
  their envelopes intersect only in the bench's empty front row and the warehouse's
  empty clearance. Members, buffer columns and potential warehouse cargo cells remain
  exclusive even when empty. Couriers for either object may use the shared cells.
  Unregistering either object leaves the other's clearance claims in force.
  [Warehouse clearance](warehouses.md#shared-warehouse-clearance)
  A registered workbench and a designated quarry must have disjoint cells. Test the
  entire quarry volume against all 40 envelope cells, including empty clearance, and
  all ten required floor cells. Reject whichever registration is attempted second if
  even one cell overlaps. They may stand directly beside each other when these sets
  are disjoint and the floor has valid support with the quarry treated as air.
  [Quarry support rules](resource-extraction-zones.md#quarry-support-rules)

  When one edit or one site completion makes several candidates ready together, consider
  them in ascending lexicographic order of their middle plank's world cell (canonical
  wrapped X, then Y, then Z). Break a coordinate tie by the direction from the members
  toward the front aisle: North (+Y), East (+X), South (−Y), West (−X). Register each
  valid candidate whose claims are compatible with existing registrations and with those
  already accepted from the same event. A skipped candidate keeps its ordinary blocks.
  Chunk loading order and the player's viewpoint do not affect the outcome.
  If the world reaches its workbench record limit, register candidates in the same
  order up to that limit. The remaining patterns stay ordinary terrain and the
  construction site completes.

  Preserve normal building support rules outside the claim. Unregister releases its claims
  and leaves exactly the original three members in place. That pattern stays unregistered
  across chunk reloads and world reopen. Automatic registration becomes possible again
  after a committed edit breaks the member row, floor or required clearance and a later
  edit restores the complete pattern. Nearby edits that leave the pattern intact have
  no effect on its dismantled state.
- **R3. Presentation and interaction.** Keep rendering the three ordinary members. Show
  a pallet at each buffer base and up to four units in each vertical column. The display
  pallets cost no material and take no slot away from the four. Use packed warehouse
  goods for targeting, movement collision and display. They supply zero terrain, road or
  blueprint support. Mouse2 opens management. Use English for all player-facing text.
  [Packed blocks](../../docs/packed-blocks.md)

  Render each accepted delivery with the existing flying cube for the carried material.
  Ingredients fly from the sender's pickup cell to the input pallet's handover cell.
  Products fly from the output pallet's handover cell to another bench's input handover,
  a construction target or a warehouse drop-off. Follow the shortest wrapped straight
  segment through terrain using the accepted trip schedule. A client observing only
  the middle of the route can discover the shipment and show it at its current position.
  Show `Direct delivery: 50 m` and `Warehouse delivery: 100 m` in the workbench dialog.
  [Direct delivery presentation](direct-workbench-deliveries.md#requirements)
- **R4. Transfers.** A player can quickly put one matching carried block into the input
  and take one available product from the output into empty hands, following the warehouse
  interaction (Mouse1/E, about 100 ms, a fresh press per unit). Production and eligible
  returns from cancelled direct construction deliveries supply output stock. While
  enabled, only production can remove input stock. While stopped,
  a player with empty hands can use the same pickup interaction to take one ingredient
  already in the input buffer, even during an accepted trip or batch or with a full output
  buffer. At pickup, check that the bench is still stopped and the unit is still present.
  Incoming cargo becomes available for pickup on arrival. Wrong-direction,
  wrong-material and full-buffer actions preserve both inventories. Picking up a block
  never converts its material. A successful deposit of a log being hand-crafted consumes
  that log and cancels its hand craft through the existing inventory rule.
- **R5. Recipes.** A newly registered bench is enabled, has empty input and output
  buffers, and has no selected recipe or ingredient demand. The player selects the
  first recipe in the Mouse2 menu. The menu closes after `Apply recipe` succeeds.
  An enabled bench immediately requests ingredients
  for one batch under R6. The bench retains its recipe until the player changes it.
  Each cycle makes one **batch**.
  Quantities count material units, including repeated units of one material. Total
  input and total output are each at most four. A recipe can specify multiple material
  kinds on either side. Durations use the common world clock.
  Player-started batches use the player duration. Automatic batches take three times as long.
  The listed food is the NPC production cost per batch, separate from transport costs.
  NPC batches debit local food at the middle plank at acceptance. A player batch
  uses no food. [Food payment rules](food.md#payment-and-scheduling)

  | Input | Output | Player | NPC | NPC food |
  | --- | --- | ---: | ---: | ---: |
  | 1 log | 2 planks | 10 s | 30 s | 50 |
  | 1 log | 1 toolbox | 10 s | 30 s | 50 |
  | 1 log | 1 sapling | 10 s | 30 s | 50 |
  | 1 clay | 1 cement | 10 s | 30 s | 50 |
  | 3 crushed stone + 1 cement | 4 plain concrete | 60 s | 180 s | 200 |
  | 1 block of planks | 4 pallets | 10 s | 30 s | 50 |
  | 1 block of planks | 1 basket | 10 s | 30 s | 50 |
  | 1 block of planks | 1 toolbox | 5 s | 15 s | 50 |

  By hand, one block of planks makes one pallet or one toolbox in 10 s, or one basket in 20 s.
  [Hand crafting](hand-crafting.md)
- **R6. Input capacity.** Apply the same limits to a manual deposit and a promised
  delivery. For each ingredient, projected stock counts units present plus all accepted
  inbound cargo. Test the proposed addition against this projection before accepting it.
  Handover converts one promise to one present unit; only present units can enter a batch.

  | Recipe quantities | Allowed projected input |
  | --- | --- |
  | 1, 2, 3 or 4 of one kind | Up to 4 of that kind |
  | A+B | At most 2A and 2B |
  | A+B+C | Any one kind may occupy the spare slot; leave room for one of each other kind |
  | 2A+B | At most 3A or 2B, with four units total and room for one complete recipe |
  | Any recipe totalling 4, e.g. 3A+B, 2A+2B, 2A+B+C or A+B+C+D | At most each required quantity |

  An equivalent check is to reject unrelated materials, let `r[i]` be the recipe
  quantity and `p[i]` projected stock **after** the proposed addition, and require
  `sum(max(p[i], r[i])) <= 4`. For A+B also require `p[A] <= 2` and `p[B] <= 2`.
  This leaves room for every missing ingredient regardless of arrival order.
  An enabled bench requests the ingredients for one next batch. For each ingredient,
  the amount still to order is `max(0, required - present - accepted_inbound)`.
  Promises from workbenches, warehouses and log piles count toward the same order.
  Recalculate as soon as a batch consumes its inputs, even while that batch is running.
  Manual deposits may use the remaining capacity within the limits above and count
  toward the next batch.
- **R7. Batch lifecycle.** An enabled, idle bench with a selected recipe and all
  ingredients present starts an NPC batch as soon as it can pay the recipe's NPC food
  cost. When insufficient food is the only missing prerequisite, a player can choose
  `Work one batch` in the Mouse2 dialog. Recheck these conditions at acceptance,
  including the food shortfall. Accept at most one start per idle bench across NPC
  and player requests. A player start consumes no NPC food and uses the player duration.
  In a single acceptance, consume the ingredients and applicable food, record the
  recipe, products and deadline, and free the input slots.
  While enabled, reconsider demand for the next batch immediately. Start even with zero
  free output slots. A paid batch runs to completion and cannot be cancelled or have its
  recipe, rate or yield changed afterwards. Closing the dialog or walking away leaves
  a player-started batch running. A player can start batches at any number of benches.
  Once the batch enters output, evaluate ordinary automatic eligibility again. If food
  is still short, another player-started batch requires a fresh action.
- **R8. Blocked output.** At or after the deadline, move the **entire** batch to output if
  it fits. Otherwise keep its products in a durable `Waiting for output space` state.
  The bench remains occupied by this batch. Its products become available for pickup
  once they enter the output buffer. Recheck on space becoming available, including pickup by
  a courier. Publish the batch exactly once, then release the bench for another start.
  No warehouse destination is required to release a batch into its own buffer.
- **R9. Logistics and Stop.** While enabled, the input requests ingredients from eligible
  workbenches and warehouses. A bench requesting logs can also receive them from
  [log piles](tree-lifecycle.md#felling-and-collection). Available output can serve nearby workbenches and construction
  sites or ship to a warehouse. Each inbound trip carries one block from the sender's
  pickup cell to the bench's input handover cell.
  Each accepted trip covers one unit of the corresponding ingredient demand. At dispatch, debit
  the source and reserve destination capacity, including the ingredient's allowance on
  an inbound trip. Stop blocks new automated inbound trips, new NPC batches and new
  outbound trips. Accepted inbound and outbound trips complete on their schedules. A
  paid batch can finish and release output while stopped. Freeing slots or receiving
  its last ingredient while stopped never starts a new NPC batch.
  At a warehouse with scarce stock, rotate among eligible workbenches, construction
  sites and requesting warehouses with one turn per ready object. A bench needing
  three units gets one block per turn. Skip objects that cannot accept a block,
  advance on a successful dispatch and retain the turn position when stock runs out.
  [Scarce-source turns](warehouse-balancing.md#clarifications)

  Ready direct deliveries take priority over warehouse fallback on both sides of a bench.
  Each producer rotates among eligible receiving benches and sites, one block per object
  per successful turn, across all finished materials. When several producers offer the
  same ingredient after their turns, choose the earliest arrival and use stable producer
  identity to break ties. Compare direct and warehouse suppliers for the same construction
  cell while following the site's existing order among cells.
  [Direct delivery matching](direct-workbench-deliveries.md#choosing-a-shipment)

  Each automatic dispatch from a bench's output carries one block. All materials
  and destinations share that bench's minimum interval of one world second between
  successful departures. The first eligible load can leave immediately. Each accepted
  departure starts the interval, even while earlier cargo is still in flight. Idle time
  earns no extra departures. Manual pickup follows R4 independently.

  All freight routes use the construction haul calculation. Measure displacement
  from pickup to drop-off in blocks, with the shortest wrapped X displacement and
  positive `dz` uphill. The trip takes `(abs(dx) + abs(dy) + 2 * abs(dz)) * 0.5`
  world seconds and costs `2 * (abs(dx) + abs(dy)) + 10 * max(dz, 0) + 4 * max(-dz, 0)`
  food. Pay each trip at its sender, using the warehouse body or the sending bench's
  middle plank. A direct construction delivery adds 20 food and three seconds of
  mounting after arrival. Pay NPC production separately.
  [Travel time and food](../../docs/simulation-notes.md#extraction-duration-travel-and-food)

  When a workbench competes to fill a warehouse's last missing unit, compare ready
  offers of finished stock by arrival time at that warehouse. Each offer must be
  eligible to dispatch now. The earliest arrival wins. At equal arrival times the
  first successful reservation takes the unit of demand. A sole ready supplier can
  dispatch immediately. Later offers respect accepted reservations. The separate
  quarry/provider comparison includes extraction and uses its existing 30-second
  threshold. [Warehouse allocation](warehouse-balancing.md#clarifications)
- **R10. Recovery.** Save registration identity and orientation, selected recipe and operating
  state, both buffers, the earliest next outbound departure, paid freight with its endpoint
  lifetimes and reservations, and any paid batch including
  its timing, worker kind and products. Restore them at one coherent world time, including
  the case of a stopped, output-blocked bench with no player nearby. The first qualifying
  withdrawal after reopen releases the saved batch once. Closing the world earns no time.
- **R11. Changing a recipe and unregistering.** Replacing an existing recipe or
  unregistering requires a stopped bench
  with empty input, no accepted inbound or outbound trips, and no batch running or
  waiting for output space. This includes outstanding direct inputs and construction
  cargo sent from the bench. Changing the recipe preserves the materials and counts in
  output. They remain available for player pickup and, once enabled, automatic delivery.
  Unregistering also requires empty output.
- **R12. Warehouse reach and selection.** For both inbound ingredients and outbound
  products, measure the Euclidean distance between the warehouse center and the center
  of the middle plank in the three-block member row, using the shortest wrapped X
  displacement. The warehouse is within reach when that distance minus `sqrt(5² + 2² + 4²) / 2`
  is at most 100 metres. Both buffers share this spatial candidate set. Among otherwise
  eligible warehouses, choose the nearest warehouse center to the input buffer for
  deliveries to the bench, or to the output buffer for deliveries from it. A courier
  drops ingredients in the base-level aisle cell directly in front of the input pallet
  and picks up products in the corresponding cell in front of the output pallet.
  These cells are fixed regardless of stock height. Calculate travel time from the
  actual pickup cell to the actual drop-off cell.
  [Supply reach and actual haul distance](../../docs/simulation-notes.md#supply-reach-and-actual-haul-distance)

  Direct bench-to-bench reach is 50 m between middle plank centers, with shortest
  wrapped X displacement. Direct construction uses the bench's middle plank and
  the original rotated blueprint box with half its diagonal as a reach allowance.
  [Direct delivery geometry](direct-workbench-deliveries.md#reach-and-travel)
- **R13. Assembly from a blueprint.** A blueprint can capture, rotate and build both
  planks and the toolbox. It copies the real members and excludes display pallets,
  buffer contents, recipes and active work. Fulfil the toolbox target with one toolbox
  on an eligible real floor directly below it. A placed toolbox provides no structural
  support.
  For the first version, defer recognition of a new bench inside an active site until
  the site reaches `complete` and releases its claims after materialization. Recheck
  members, floor and clearance then, including for benches assembled partly by a
  player. Register each valid bench once without requiring another player edit.
  Outside an active site, R2 applies at the edit that completes the pattern.
  [Construction completion and handback](construction-state-ownership.md#q5--completion-and-handback)
- **R14. Cement and plain concrete.** Cement is cargo for player inventory, warehouses,
  workbench buffers and deliveries. A player can place one carried cement block in the
  empty cell directly above a floor eligible for a toolbox, even without a warehouse
  or bench nearby. Placement frees the player's hands. While the cement is there,
  its floor is protected from removal or replacement with an ineligible material.
  Cement provides no structural support. A player with empty hands can pick it up
  and recover exactly one block of cement.
  Mining one plain concrete block yields one plain concrete block. Blueprint capture
  retains plain concrete in each captured wall cell. Each corresponding construction
  target requests and consumes one plain concrete block.
  Plain concrete uses the existing 20-level mineral height limit and foundation
  resets. A wall of mixed plain and reinforced concrete carries the same height count
  across material changes. Plain concrete can extend one horizontal block from a
  directly supported plain-concrete block, enough for a lintel over a one-cell doorway.
  A reinforced slab bearing on a plain-concrete wall has its usual four-block lateral
  reach. Plain concrete does not extend that reach.
  [Current construction limits](../../src/voxel_app/block_rules.zig)

## Clarifications

- **Q1. Food availability (resolved).** An enabled, idle bench with present inputs
  offers `Work one batch` when nearby food falls short of the selected NPC recipe
  cost. The player starts one batch at player speed under R7. The next batch goes
  through ordinary NPC admission. [Local food payment](food.md#payment-and-scheduling)
- **Q2. Initial setup, recipe changes and dismantling (resolved).** R5 covers
  registration and first recipe selection. R4 and R11 cover pickup of leftovers,
  changing an existing recipe and dismantling.
- **Q3. Automatic recognition after unregister (resolved).** R2 defines how a later
  terrain edit can reassemble the bench. The first version has no manual
  `Register workbench` action on Mouse2.
- **Q4. Demand and freight policy (resolved).** R6 sets the order quantity.
  R12 settles reach, warehouse selection and the workbench handover cells.
  All enabled warehouse roles can supply matching inputs or receive outputs for which
  they have demand. R9 specifies one-block deliveries, travel time, food, dispatch
  pacing and allocation when suppliers or consumers compete.
- **Q5. Floors, orientation and competing claims (resolved).** R1 requires
  a full 5×2 floor. R13 covers whole-bench blueprints and recognition after construction.
  R2 covers shared aisles between facing benches and between a bench and a warehouse.
  R1 fixes the buffer orientation. R2 settles overlap with quarries in either registration order.
  Simultaneous candidates follow R2's middle-plank and direction ordering.
- **Q6. Material placement (resolved).** R14 specifies cement placement and pickup,
  concrete support, mining yield and the material required for a concrete blueprint target.
- **Q7. Existing worlds and presentation (resolved).** R2 covers edit-triggered
  recognition in older readable saves and reassembly after an explicit unregister.
  R3 covers presentation of both freight routes.

## Acceptance Criteria

- **AC1.** GIVEN a full floor outside an active site in each of four rotations WHEN
  a player places the last member or clears the final obstruction in the far upper
  front cell THEN exactly one bench appears. Viewed from its aisle, its input is on
  the left and its output is immediately to the right of the toolbox.
- **AC2.** GIVEN a miniature, an occupied clearance cell or an incompatible reservation
  WHEN recognition runs THEN it acquires no partial claim. GIVEN a registered bench
  WHEN an edit would place or remove terrain within its envelope THEN the edit is rejected.
- **AC3.** GIVEN an input, output or empty display pallet WHEN the player interacts
  THEN the permitted transfer changes carried inventory and that buffer by one, a
  forbidden direction changes neither, and packed goods supply no building support.
- **AC4.** GIVEN any recipe WHEN a player or NPC starts one batch THEN the
  committed inputs, food for the NPC, duration and entire yield match R5. A second
  starter cannot pay for or claim the same ingredients.
- **AC5.** GIVEN 2A+B and one B present plus one B promised WHEN another B is offered
  THEN it is refused and there is room for two A. GIVEN A+B+C with two A present
  WHEN a second B is offered after the first THEN reject it and retain the slot for C. Exercise
  all R6 partitions, both arrival orders for two kinds, and manual/automatic contention.
- **AC6.** GIVEN a concrete batch ready to start and one item already in output WHEN the
  bench accepts the batch THEN it debits the inputs immediately and can request the next
  ingredients. After 60 player seconds or 180 NPC seconds, all four products wait behind
  the three free output slots. Taking the old item releases four concrete together.
- **AC7.** GIVEN that blocked batch WHEN the world saves, reopens and the output is
  drained THEN the four products arrive exactly once with no repeated food or input
  debit. Also round-trip a running timer and each direction of accepted freight.
- **AC8.** GIVEN accepted freight and a running batch WHEN the bench is stopped THEN
  deliveries and the paid batch finish, and new automatic jobs wait for Enable.
  Unregister remains unavailable while the bench owns any of those obligations.
- **AC9.** GIVEN a dismantlable bench WHEN it is unregistered THEN both display pallets
  disappear, the three members remain and ordinary edits become available subject to
  other owners' rules. After a chunk reload or save/reopen the intact row still consists
  of ordinary blocks. Removing and replacing a plank registers exactly one bench.
  Placing and then clearing an obstruction in the required front row also qualifies.
- **AC10 (food shortage).** GIVEN two enabled, idle concrete benches, each with one batch of ingredients,
  empty output and access to fewer than 200 food WHEN one player chooses `Work one batch`
  at each and walks away THEN each releases four concrete after 60 world seconds from
  its own start. Each consumes one set of ingredients and zero food. With ingredients
  refilled and food still short, both stay idle until another explicit start or sufficient
  food arrives. If a bench can pay exactly 200 food before the player command is accepted,
  only normal NPC production is eligible, with a 180-second duration. A stopped bench or
  one already running or waiting for output cannot accept a player start.
- **AC11.** GIVEN a stopped concrete bench with one cement in input, a full output
  buffer and an accepted delivery of crushed stone WHEN a player picks up the cement
  THEN one cement moves directly into their empty hands. The delivery retains its
  reservation and deposits the stone on arrival. A player with empty hands can then
  pick up that stone while stopped. Enabling the bench before pickup prevents input
  withdrawal. Any previously started batch continues on its accepted schedule.
- **AC12.** GIVEN an enabled bench producing planks with empty input WHEN a warehouse
  accepts one log delivery THEN demand falls to zero. During that batch the player can
  deposit three more logs, leaving space for the accepted delivery. At the next batch
  start, order one log only if none remains present or promised after consumption.
  For concrete, two crushed stone present and one cement inbound leave demand for
  exactly one crushed stone.
- **AC13.** GIVEN a stopped bench with empty input, one plank in output and all work
  complete WHEN the player changes the recipe to concrete THEN the plank remains
  available for pickup and prevents unregistering. If it is still there when a new
  concrete batch finishes, all four concrete wait for the plank to leave.
- **AC14.** GIVEN a bench and otherwise eligible warehouses WHEN the adjusted center
  distance is exactly 100 m THEN the warehouse is in range for either buffer. A warehouse
  centered 103.5 m directly above the middle plank is out of range for both. Exercise
  range checks across the wrapped X seam as well.
  With two warehouses in range on opposite sides of the bench, the input and output can
  select different nearest warehouses. In each bench rotation, inbound trips end in
  front of the input pallet and outbound trips start in front of the output pallet
  at base height. Each trip uses its pickup and drop-off cells for timing, including
  when their separation exceeds 100 m.
- **AC15.** GIVEN a ready bench, site and requesting warehouse sharing a source that
  receives stone one block at a time WHEN all three remain eligible for three dispatches
  THEN each receives one block, even when the bench needs three stone for its recipe.
- **AC16.** Check registration with each of the ten floor positions missing in turn.
  Each gap prevents registration. In ordinary play, leave a gap at the far corner of
  the front aisle and fill it last. The bench registers and then protects that floor.
- **AC17.** Capture a bench, rotate the blueprint and build it using two planks and a
  toolbox on a valid floor. No bench is registered while the site is building or
  materializing. After site completion exactly one bench appears with the rotated
  orientation and empty buffers. Repeat with a save/reopen during materialization.
  If a clearance cell is occupied at completion, registration must fail.
- **AC18.** Register two benches facing each other across one empty row with valid
  floors. Unregister either one. The other can still transfer goods at its aisle
  cells and still rejects filling the shared clearance or removing its floor.
- **AC19.** With no warehouse or bench nearby, place one carried cement block above
  a plank floor. The hands become empty and the plank stays in place. Attempts to
  remove that plank or stack another cement block on top of the first are rejected.
  Picking up the cement with empty hands returns one cement, clears its cell and
  releases its claim on the plank. On an eligible foundation,
  a narrow column of plain or mixed concrete reaches level 20. Level 21 requires a
  fresh foundation or another eligible support route. With a single lateral support,
  a plain-concrete lintel extends one block over air. A second unsupported step fails.
  A reinforced slab on the same wall can extend four steps when its height permits.
- **AC20.** Capture a plain concrete wall. In the applied blueprint, each wall cell
  requests one plain concrete block. Fulfilling one such cell consumes one block
  and produces a plain concrete wall cell. Once the site is complete, legally removing
  an exposed wall block returns one plain concrete block.
- **AC21.** Register a bench with stocked warehouses in reach. Both buffers start
  empty and no ingredients are ordered. Open its Mouse2 menu and select concrete
  as its first recipe while it is still enabled. The bench immediately requests
  three crushed stone and one cement for the first batch.
- **AC22.** A bench with four concrete in output is ready to dispatch at time zero.
  With enough receiving demand, a continuously serviced bench can dispatch one block
  at each of 0, 1, 2 and 3 world seconds, even when the first trip takes ten seconds.
  A second destination cannot accept another departure from that bench at 0.5 seconds.
  Saving and reopening at that point preserves the one-second deadline.
- **AC23.** A warehouse needs one plank. A bench can deliver it in eight world seconds
  and a providing warehouse in nine. If both can dispatch now, the bench gets the
  reservation. Swap the haul durations and the provider gets it. With equal durations,
  exactly one dispatch succeeds, from whichever source reserves first. If the bench
  is still producing, the ready provider can reserve immediately.
- **AC24.** For each freight direction, observe only a middle section of a trip while
  both endpoints are outside the client's observed area. When the cargo passes through
  view, the player sees the cube for the carried material moving toward its destination.
  Joining mid-flight or reopening the world shows the cube at the position given by
  the restored schedule. Delivery commits exactly once regardless of observation.
- **AC25.** Open an older readable world with an intact plank–plank–toolbox row,
  full floor and clear envelope. Visiting the area or reloading its chunks leaves
  the blocks editable with no workbench claim or display pallets. Remove one plank,
  then replace it. The first edit leaves the row incomplete. The second registers
  exactly one bench and protects its envelope.
- **AC26.** Exercise both registration orders with a single shared cell, first in
  the bench's empty upper clearance and then only in its floor. Each attempt to
  register the second object fails and preserves the first object's claims. Move the
  quarry alongside the bench with independent floor support and no shared cells.
  Both registrations then succeed.
- **AC27.** Register a bench and warehouse on opposite sides of one empty aisle,
  in either order. Both can use the shared aisle for deliveries. Unregister either
  object and verify that the other still protects its clearance and can use its own
  stock. An intersection with an empty buffer or potential warehouse cargo column
  prevents registration of the second object.
- **AC28.** Complete a site containing two otherwise valid bench patterns whose buffer
  columns would occupy the same cell. Only the first candidate in R2 order registers.
  The other row retains its two planks and toolbox. Repeat with the target chunks
  loaded in reverse order and check that the same bench registers. A third, disjoint
  candidate completed by that site also registers.
- **AC29.** Start with empty input, the concrete recipe selected and sufficient warehouse
  stock. Fulfilling the first order takes four deliveries: three crushed stone and one
  cement. Inbound reservations reduce outstanding demand immediately. The NPC batch
  starts only after all four blocks arrive. Each trip incurs its own transport cost
  under R9, and starting the batch incurs its 200 food production cost once.

## Constraints

Simulation owns the bench, freight, reservations and paid batch. Player transfers must
commit coherently with the carried slot owned by the world-data service. Detect candidates
through bounded local edits, including across chunk boundaries and the wrapped X seam.
Reconsider idle or blocked benches on relevant changes without per-tick polling. Preserve
accepted work without a client subscription. Apply the existing SIM-05 limits only where
the next automatic start has a known, simple predecessor; a mixed-input batch defaults
to actual acceptance time. [Simulation timing](../../docs/simulation-notes.md#late-processing-and-dependent-work)

## Out of Scope

Workbench models, worker animations, new road routing, finite food dispensers, industrial
kilns and recipes beyond those listed above belong to separate features.

## Plan

Deliver the feature in independently reviewable steps.

1. Add cement, plain concrete and their material rules (implemented).
2. Recognize workbenches, including blueprint assembly, and enforce spatial claims (implemented).
3. Implement buffers, batch processing and persistence (implemented in the world-data authority).
4. Add player interaction and configuration (implemented).
5. Integrate freight in both directions.
   - Implement timed dispatch, handover, recovery and flying cargo for a selected
     warehouse and workbench. Verify the production cycle through the world-data service
     (implemented).
   - Add automatic warehouse selection, scarce-source turns and competition for
     receiving demand. Verify the chain through ordinary world-data commands (implemented).

The world-data service queues an enabled bench when a transfer, recipe selection,
Enable, or batch release makes it eligible. Automatic starts share the existing
admission budget. A stocked bench waiting for food becomes runnable when the
balance covers its recipe. A running batch has one common-clock deadline. A batch waiting
for output space has no scheduled event and is reconsidered on withdrawal. A
queued start uses its actual acceptance time when the bench's previous batch
releases or its inputs came from player transfers. An arrival that supplies the
sole missing input to an idle, enabled bench can set the assigned NPC start under
SIM-05. A food shortfall while waiting for admission clears that credit. The
same credit survives a save before or after the handover while NPC admission
is pending. The saved batch retains both its assigned and actual start times. Reopening checks
the saved freight against both endpoints and their obligations, then rebuilds
the deadline and ready queues at the saved world time.

The automatic freight scenarios use the same registration, recipe selection, Stop,
Enable and stock transfer commands as play. They step the common clock through a full
concrete cycle, checking supplier selection, reservations and food debits. They reopen
halfway through an outbound departure interval and finish without observers. Separate
scenarios exercise both links with every warehouse role, three consumers sharing six
one-block restocks, and a bench and provider competing for the last unit of warehouse demand.

```shell
zig build test-world-service -Dtest-filter='automatic workbench freight'
```

## Tasks

- [x] Settle the first-release gameplay rules in Q1–Q7.
- [x] Verify recognition, protected space and dismantling through ordinary and construction paths.
- [x] Verify all ingredient quotas, competing starts and whole-batch release before and after reload.
- [x] Wire player controls and management, including Stop, manual buffer transfers and automatic batch status.
- [x] Exercise both freight directions in a working warehouse chain.
