---
service: zig_engine
created: 2026-12-10
updated: 2026-12-11
status: implemented
---

# Warehouse-to-warehouse deliveries

## Intent

Let players use requesting warehouses to draw stock, providing warehouses to distribute it,
and normal warehouses to share it locally. The first version works without roads. A chain
of normal warehouses balances its own stocks; it does not promise a route for an individual order.

## Context

The [role table](../../docs/simulation-notes.md#warehouse-roles-and-balancing) describes
which pairs may trade. The [warehouse contract](warehouses.md#q2--what-does-active-capacity-restrict)
already separates actual stock, delivery promises, and physical places held for construction
refunds. The [transfer primitive](../../src/voxel_app/warehouse_state.zig) moves stock into
cargo and reserves receiving space. Role selection, retained neighbor matching, timed
warehouse flights, source-local allocation and regional client observation are implemented.
The [validation record](../../docs/validation/warehouse-balancing.md) maps the acceptance
criteria to automated coverage and separates component measurements from remaining
whole-economy performance work.

## Requirements

- R1: Only enabled warehouses storing the same material may start an inter-warehouse
  delivery. A requesting warehouse receives from normal and providing warehouses without
  a source-role preference and never exports to another warehouse. A providing warehouse
  never imports from another warehouse. Normal and providing sources prefer requesting
  destinations; a normal destination prefers a providing source over a normal one. All
  roles can receive from extraction/production and supply construction/production.
- R2: For **every** permitted warehouse-to-warehouse pair in v1, the inclusive range is
  5,000 m in straight three-dimensional distance between the fixed warehouse envelope
  centers, using the shortest wrapped X displacement. No road or bounding-box allowance
  is required. Only normal-to-normal balancing is restricted to neighbors. Other allowed
  pairs may deliver directly within range. The 100 m whole-object quarry/construction
  supply rule is unchanged. For actual hauling, choose a pair of base-level side-halo
  cells from [Q15](warehouses.md#q15--courier-loading-and-unloading-points-wh-02) that
  minimizes the agreed haul time between their cell centers. Break equal-time ties by
  the canonical wrapped (source X,Y,Z, destination X,Y,Z) tuple in lexicographic order.
  Terrain, walls, endpoint floors and walking connectivity do not gate these transfers.
- R3: For normal warehouses A and C, consider **all** other enabled normal warehouses B
  of the same material that can relay goods (positive active pallet count), irrespective
  of current stock or incoming reservations. Suppress the direct link if **any** B satisfies
  `AB < AC`, `BC < AC` and `AB + BC <= 1.25 * AC`. All distances use R2. Equal-length
  legs do not qualify as shorter. Check B even if another warehouse suppresses A–B or
  B–C as a direct link. This makes the test symmetric for relay-capable nodes: every
  removed link has a replacement via two strictly shorter in-range links. On a finite
  graph of relay-capable warehouses, repeated replacement preserves each range-connected
  component. This is connectivity in the layout, not guaranteed movement of goods.
- R4: For positive active pallet count `A`, compare `(C + I) / (4A)`, where `C` is
  stock on hand and `I` is already accepted incoming cargo. Do not cap the ratio at 100%.
  Only `C` is available to send. At departure subtract cargo from source `C` and reserve
  the quantity in destination `I` in one acceptance. Handover exchanges `I` for `C`
  exactly once. A place held for a construction refund is neither supply nor incoming
  stock but still reduces physical room. Use the existing admission limits at departure;
  Stop and capacity reductions do not revoke accepted arrivals.
- R5: Use hysteresis for normal-to-normal balancing. Initial tuning: an idle pair starts
  above a **10 percentage point** fill gap; a pair already balancing in that direction
  stops at or below **5 points**. The predicted transfer of a whole block must strictly
  reduce the absolute gap, even above the start threshold. Stop sending if another block
  would only exchange the imbalance. Only new starts are affected. This may redistribute
  surplus above target into free receiving buffer; it does not create new quarry demand
  above target or apply these thresholds to requesting warehouses.
  Retain each pair's idle state or active sending direction independently of its live
  deliveries, keyed by both warehouse registration lifetimes. A successful first dispatch
  activates its direction; return to idle when that direction's projected gap reaches
  5 points or less. Lack of stock, receiving room or a live flight does not itself reset
  an active direction. Save and restore this state even with no cargo in flight; a pair
  without saved state starts idle. Reset to idle when either endpoint changes role,
  material, enabled state or active pallet count, or the pair loses its eligible normal
  neighbor relationship through registration, removal, range or relay-topology changes.
  A newly eligible or reinstated pair starts idle. Reconsider the current gap after a
  reset; accepted deliveries and the source's dispatch deadline remain unchanged.
  Rebuilding derived neighbor indexes on reopen is not itself a topology change.
- R6: An enabled normal warehouse with `A = 0` may send remaining physical stock for
  balancing but may not receive a new balancing delivery. Treat it as a source of surplus:
  do not compute its fill ratio, compare it against the percentage thresholds, or use it
  as an intermediary to exclude another link. Receiving warehouses must still have room.
  A previously accepted arrival may replenish the stock available to drain. This setting
  neither enters Retire nor changes the warehouse's role.
- R7: Use [retained demand and supply](../../docs/simulation-notes.md#event-driven-demand-and-supply-matching).
  Local balancing need not forward a rare block just because a remote requester needs it.
  Apply priorities only among known, ready alternatives competing for the same stock or
  deficit. Do not delay an eligible dispatch to search for a hypothetical better offer.
  Generally prefer direct consumption to redistribution, with the site/requester rule in
  Q1. For a provider competing with a quarry, use Q2. Accepted work keeps its cargo,
  destination and schedule even if a better offer becomes ready later.
- R8: Each automatic warehouse-to-warehouse delivery carries exactly one block in v1.
  A future backpack upgrade may carry up to two blocks per trip; it is a separate feature.
- R9: A player may change a warehouse's role while it is operating. Reconsider new work
  under the new role, including whether the warehouse can still relay for its neighbors.
  Preserve accepted incoming and outgoing deliveries, their reservations and their schedules,
  even if the new role forbids starting the same transfer. A role change does not Enable a
  stopped warehouse or change its material.
- R10: Show loading and unloading in the client animation. The client can derive both from
  the accepted endpoints and schedule; neither needs a separate simulation event. Pickup
  debits the source once at acceptance and handover credits the destination once. Watching
  an animation, or missing it entirely, has no effect on either stock count.
  If both chosen endpoints are the same shared halo cell, the haul duration is zero and
  handover is due at the acceptance simulation time. Apply the ordinary coherent
  acceptance, cargo/reservation and exactly-once completion rules, including retry and
  save/reopen behavior. Do not add a minimum duration, visible flight or handling gesture
  to an empty interval. This successful dispatch sets the same source cooldown as any
  other delivery.

## Clarifications

- Q1 — **Agreed: turns at a scarce source.** Rotate among known, ready construction sites
  and requesting warehouses by object, advancing only on successful dispatch. Multiple
  ready cells at one site count as one turn. Keep the position when stock runs out; skip
  an object that cannot start and release the block to the next ready object. The
  implementation reuses retained source links and keeps a bounded source-local cursor;
  the construction-first fallback was not needed. The cursor survives empty stock within
  the running session and restarts on reopen with the other ready queues. Accepted work,
  cargo, reservations and schedules remain durable independently of that cursor.
  The [workbench design](workbenches.md) extends the same object turns to benches requesting ingredients.
- Q2 — **Agreed: arrival time can override the provider preference.** When a ready
  providing warehouse and a ready quarry compete to fill the last missing block at a
  normal warehouse, compare when that block would actually reach the receiver. For the
  provider, count the haul. For the quarry, count extraction and the haul. Choose the
  quarry only if its block would arrive **more than 30 simulation seconds earlier**.
  At exactly 30 seconds of savings, choose the provider. A sole ready offer can start
  immediately.
  Do not supersede an accepted reservation. The provider may later receive a quarry
  shipment only if it is itself an eligible destination with demand.
- Q3 — **Agreed dispatch pacing.** All inter-warehouse deliveries from a source share
  its [dispatch interval](#dispatch-interval). Longer trips can have more cargo in flight
  at the same departure rate when stock and receiving space allow.
- Q4 — **Agreed handling animation.** Show loading at the start and unloading at the end
  of the accepted trip. Shorten both gestures on short trips so they fit entirely between
  dispatch and handover; omit them when the interval is empty. The client currently holds
  the cargo at each endpoint for `min(100 ms, trip duration / 4)` and interpolates travel
  through the remaining interval. This presentation tuning adds no authoritative time,
  event, food charge or stock change. The player's 100 ms manual transfer is independent.
- Q5 — **Agreed role selection and surplus allocation.** In the pallet-base creation
  dialog, show the material and all three warehouse roles together. Preselect Normal for
  each new warehouse. On successful confirmation, register it with the chosen material
  and role. Canceling before submission leaves the pallets available. When a zero-active
  normal source balances with normal neighbors, choose the eligible receiver with the
  lowest projected fill fraction from R4. Break ties by nearest center, then stable
  warehouse identity. R1's preference for requesting destinations still applies.
- Directed replenishment (providing to normal, providing to requesting, and normal to
  requesting) stops once present stock plus accepted incoming reaches the receiver's
  target of `4A`. R5 allows normal-to-normal balancing to use receiving buffer above
  target. For a requester with multiple ready sources, the implemented preference is the
  nearest center regardless of source role, with stable warehouse identity for ties.

## Dispatch interval

Every warehouse has the same minimum interval of **one simulation second** between
successful inter-warehouse dispatches, regardless of its total or active pallet count.
All destinations share that interval. An eligible first dispatch can start immediately.
Each successful dispatch sets the earliest next departure to one second after its actual
acceptance time. Idle time earns no extra departures. Preserve this deadline across
pallet and role changes, Stop/Enable and save/reopen. Quarry and builder deliveries use
their existing admission rules.

With continuous supply and sufficient receiving demand and space, dispatching once per
second on a 20 m horizontal route sustains about ten blocks in flight. A 200 m route
takes 100 seconds and can sustain about 100. An enabled normal warehouse with zero active
pallets can drain its remaining physical stock at the same rate. It accepts no new
balancing cargo. The worldwide active-job ceiling still applies.

## Acceptance Criteria

- AC1: GIVEN two compatible warehouses 5,000 m apart by the shortest displacement across
  the X seam WHEN a transfer is considered THEN the range test passes without a road;
  just over 5,000 m it fails, even for providing-to-requesting deliveries.
- AC2: GIVEN three enabled normal warehouses for stone on a line at 0, 2,500 and 5,000 m
  WHEN checking the ends THEN the middle warehouse suppresses their direct link even
  when temporarily empty. If the middle stops, changes material or sets `A = 0`, the ends
  can connect directly. An enabled zero-active middle with stock can still supply either end.
- AC3: GIVEN two identical one-pallet normal warehouses with stock `6 / 4` and free
  receiving room WHEN a block is dispatched THEN their projected counts are `5 / 5`
  immediately. At `4 / 3`, dispatch would merely produce `3 / 4` and must not start.
- AC4: GIVEN an idle pair with targets 100 each and projected stocks `50 / 40` WHEN
  checked THEN the 10-point gap does not activate it. At `51 / 40` it can start; after
  three units are sent in total the projected `48 / 43` reaches the 5-point stop boundary.
- AC5: GIVEN a chain of equal-target normal warehouses with stocks `1 / 0 / 0` and a
  requester in range of only the last warehouse WHEN no other supply or demand exists
  THEN the first step would merely swap the imbalance, so the block stays at its source
  and the requester waits. No order is propagated.
- AC6: GIVEN a balance delivery accepted before the receiver sets `A = 0` or Stops WHEN
  the world saves, reopens and the cargo arrives THEN it credits the original warehouse
  once using the existing promise; the change disallows new incoming balancing work.
- AC7: GIVEN two normal warehouses with targets 4 and 8, the first with 2 in stock and
  the second with 1 in stock and 3 on the way, WHEN balancing runs THEN both are at 50%;
  no transfer is started and the second warehouse can supply at most its 1 physical block.
- AC8: GIVEN one source gains one block on four successive occasions and the same site
  and requesting warehouse are the only known, ready contenders throughout WHEN Q1's
  rotation is used THEN each receives two blocks, even if the site has ten ready cells.
  If one cannot start at a restock, the other can take that block immediately.
- AC9: GIVEN one missing block and a ready quarry that can extract and deliver in 20 s
  WHEN a ready provider can deliver in 50 s THEN dispatch the provider. At 51 s for the
  provider, dispatch the quarry. Measure both offers from the same simulation time.
  If the provider already departed before the quarry became ready, its promise stands;
  no second dispatch starts for that deficit.
- AC10: GIVEN a normal warehouse with one accepted incoming delivery and one accepted
  outgoing delivery WHEN changed to requesting while both are in flight THEN each original
  one-block delivery completes once. The new role forbids further inter-warehouse exports.
- AC11: GIVEN a client joins during a transfer or no client observes it WHEN loading,
  flight and unloading pass THEN stock and reservations follow the same accepted one-block
  delivery; no client phase transition triggers a debit or credit.
- AC12: GIVEN a requesting warehouse with target 4, two blocks on hand and one already
  promised WHEN its suppliers offer two more blocks THEN accept only one. The fourth
  projected block satisfies demand even while physical buffer space remains free.
- AC13: GIVEN a valid pallet base WHEN its creation dialog opens THEN Normal is selected.
  Selecting Clay and Providing and confirming successfully creates a providing warehouse
  for clay. Closing the dialog before submission creates no warehouse.
- AC14: GIVEN a zero-active normal source with stock and eligible normal receivers at
  projected fills of 3/4 and 4/8 WHEN choosing a receiver for balancing THEN choose the
  4/8 warehouse even if it is farther away. At equal fill, choose the nearer center.
- AC15: GIVEN an enabled normal source with stock dispatches at simulation time 0 WHEN
  another eligible destination is ready at 400 ms THEN the earliest second departure is
  at 1,000 ms. This applies at 0, 1 and 25 active pallets, including when the player
  disables the last pallet between the two departures.
- AC16: GIVEN two normal warehouses with targets 100 and projected stock `51 / 40` WHEN
  one block is dispatched and handed over, leaving `50 / 41` with no live delivery,
  and the world saves and reopens THEN the active direction survives and may dispatch
  another block once its source deadline permits. An otherwise identical idle pair at
  `50 / 41` cannot start. At a projected gap of exactly 5 points, the active pair becomes
  idle and stays idle after save/reopen.
- AC17: GIVEN an active normal pair at a 9-point projected gap WHEN either endpoint's
  role, material, enabled state or active pallet count changes, or a new relay suppresses
  their direct neighbor link, THEN its active direction is cleared. Restoring the prior
  settings or removing the relay leaves the pair idle at 9 points; it needs a gap above
  10 points for a new start. Accepted cargo and dispatch deadlines survive these changes.
- AC18: GIVEN an eligible source and receiver share a side-halo cell WHEN the minimum-time
  endpoint pair uses that same cell at simulation time T THEN a one-block dispatch has
  handover due at T, with one source debit, one destination credit and no remaining incoming
  reservation after completion. Retrying acceptance or completion, including across a
  save/reopen boundary, cannot repeat either effect. No flight or handling gesture is
  required, and the source cannot dispatch again before T plus one simulation second.
- AC19: GIVEN an eligible warehouse pair whose minimum-time side-halo endpoint pair lacks
  a walkable floor or lies behind walls, and a longer pair has road access, WHEN a v1
  transfer starts THEN choose the minimum-time pair without a terrain or connectivity
  check. Equal-time pairs use R2's canonical tuple tie-break.

## Constraints

Bound discovery and matching work independently of player presence. At 5 km a dense area
can contain many candidates; ordinary stock changes must not rebuild geometric links. When
evaluating the design, measure dense layouts, topology changes and long-flight observation
cost, including clients that see only the middle of a flight. Keep the existing
[haul-time formula](../../docs/simulation-notes.md#extraction-duration-travel-and-food),
straight flight through terrain, and save/restore contracts. A horizontal 5,000 m journey
between pickup and drop-off cells takes 2,500 simulation seconds. Each accepted
trip pays the directional food tariff at its sender. Food uses the same links and
departure intervals with an edible arrival reservation. Its normal balancing check
includes cargo removal, both endpoints' actual payment and the predicted edible
arrival, and requires a smaller fill gap. [Food freight rules](food.md#deliveries)

## Out of Scope

Road-aware routing, end-to-end orders through a chain, Retire evacuation,
backpack upgrades and production mechanics. The roadless radius does not select a later road-network policy.

## Implementation and evidence

- [x] Roles and creation/management controls preserve accepted work across configuration edits.
- [x] Canonical 5,000 m geometry, all-witness neighbors, projected fill and durable hysteresis.
- [x] One-block timed cargo, shared 1,000 ms source deadline, zero-duration handover and reopen.
- [x] Retained bounded matching, Q1 object turns and Q2's strict 30-second arrival comparison.
- [x] Regional middle-only observation, loading/unloading and ordinary cargo rendering.
- [x] AC1–AC19 have automated evidence in the [acceptance mapping](../../docs/validation/warehouse-balancing.md#acceptance-evidence).
- [x] Measure dense discovery, scarce-source tracking and allocated transit/index/client CPU costs.

The [performance evidence](../../docs/validation/warehouse-balancing.md#component-performance)
includes 100,000 concurrent mixed indexed jobs and measured 5 km routes. It does not establish
sustainable throughput for a full live economy or require 100,000 simultaneously visible
client objects. Target-PC whole-frame, GPU, many-client and sustained save-pressure work
remains the broader warehouse validation task.
