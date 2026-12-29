---
service: zig_engine
created: 2026-12-11
status: approved
---

# Supply NPC work with locally gathered food

## Intent

Let players bootstrap automation with a basket, then support larger settlements with food
warehouses and deliveries. Players should be able to tell how much food a job needs, where
it can get it and why it is waiting. Food is measured in integer units throughout.

## Context

[Hand crafting](hand-crafting.md) can produce the materials for the first
[workbench](workbenches.md) without NPCs. A basket must be equally accessible.
This feature replaces unlimited NPC food and the old travel multiplier across extraction,
construction, workbench production and freight, and [warehouse transfers](warehouse-balancing.md).
It keeps the common [world clock](../../docs/world-clock.md), cargo ownership, accepted
work guarantees and [warehouse lifecycle](warehouses.md), with explicit exceptions below.
The [game vision](../../docs/game-vision.md#food-as-the-cost-of-labor-and-delivery)
also describes later dispensers and preservation. This document records the food
rules and their implementation phases. [Acceptance evidence](../../docs/validation/food.md)

## Requirements

### Gathering

- R1: One plank makes one basket. Hand crafting takes 20 world seconds, a player batch
  at a workbench takes 10 s and an NPC batch takes 30 s and costs 50 food. Keep the
  existing conditions for `Work one batch`. Baskets can be stored, transported and
  assembled from blueprints. Like a toolbox, a basket needs real floor directly below
  and provides no support.
- R2: Register a gatherer's hut on committed basket placement, including automatic
  construction at the existing site finalization boundary. The basket alone suffices.
  Start enabled with zero stock and zero progress. Protect the basket and its floor
  while registered, even when stopped. Mouse2 opens the English management dialog.
  `Unregister` requires Stop and no outstanding trips. Discard stock and progress
  without a warning. Leave the ordinary empty basket available for removal. Loading
  or observing it cannot register it again. Fresh placement starts a new lifetime.
  A registered basket and its required floor remain protected from quarry designation.
  After `Unregister`, extraction yields one empty basket. A player takes 3 world
  seconds to extract it. A quarry takes 9 world seconds before hauling it.
- R3: Sample the basket's horizontal chunk column and three columns in each direction
  (7×7). Each 32×32 column contributes its mean climate weight over all 1,024 XY
  positions. Temperate counts as 1, steppe 0.5, frozen and desert 0. Use the world's
  fixed climate field, including water at its climate's rate. Fish and seafood are
  implicit. Flat test worlds use temperate climate. Terrain edits, Z and loaded chunks
  have no effect. Wrap X, clip Y and count each remaining column exactly once.
  Divide by the actual number of distinct columns, including at world edges.
- R4: Divide each column's contribution by the count of enabled baskets sharing it,
  including this basket and baskets at other elevations. Efficiency is the mean of
  these shares. At positive efficiency `e` a cycle takes `round(60 / e)` world seconds.
  Round once for the whole cycle. At zero, progress stalls. On a change, accrue through
  the change time at the old rate and preserve the completed fraction. Recompute all
  affected rates on registration, Stop and Enable. Stop freezes progress and releases
  the basket's share immediately.
- R5: Each completed cycle sets stock to exactly 1,000, replacing any remainder.
  Start the next cycle immediately, even if full. Spending, pickup and export leave
  progress unchanged. A player with empty hands can take the entire positive balance
  as one crate, including while stopped. Never accept a deposit into a basket.
- R6: An enabled basket may automatically export its current stock at or above 80%
  progress toward the next harvest. A stopped basket may export immediately. Both
  require at least 500 units before payment, an eligible recipient and a valid trip.
  Both supply nearby NPC work. A stopped basket's food spoils. On Enable settle all
  elapsed spoilage before resuming protection and collection.

### Food and storage

- R7: A food crate holds 1–1,000 units. Preserve actual contents in hand, in the
  world, during transfers and in transit. Allow placement on real floor and pickup
  of the surviving amount. At zero the crate disappears and releases the hand or
  cell. A food crate provides no support, cannot enter a blueprint and prevents
  quarry designation while present. Loose and held crates never pay for NPC work.
  A basket captured in a blueprint contributes only its basket material.

  Expiry of a placed crate counts as a committed removal at its expiry boundary.
  Clearing the last obstruction triggers the usual local [workbench recognition
  rules](workbenches.md#requirements), even without an observer. Revalidate the
  cell's identity before applying deferred work so it cannot remove a replacement.
- R8: Use global 30-second world-time boundaries. A crate loses 50 per boundary,
  clamped at zero. Only food inside an enabled registered basket is exempt.
  Settle the old owner through the boundary before a transfer at that time.
  For a crate moving from time `s` to `t` in seconds, charge
  `floor(t / 30) - floor(s / 30)` ticks. Never reset the clock by moving food.
  Time with the world closed does not advance the simulation.
- R9: Store one aggregate food balance `F` per food warehouse. Pack full crates
  first and at most one remainder in the ordinary pallet order. Every boundary
  applies the following transition once, then repacks. Repeat for elapsed ticks
  before using a stale balance. The remainder cannot lose more than it contains.

  ```text
  next(F) = 950 * floor(F / 1000) + max(0, (F mod 1000) - 50)
  ```

  Couriers and players take `min(F, 1000)` before any travel payment. Preserve fast
  manual transfers. Accept a deposit only when all surviving units fit after accounting
  for reservations. On failure keep the entire surviving amount in hand.
- R10: With `A` active pallets the target is `4000 × A` and admission capacity is
  `6000 × A`, subject to physical capacity and all existing commitments. For directed
  restocking, require a deficit of at least 500 after counting accepted incoming food
  at its predicted arrival amount. Check this deficit before deducting any payment
  for the proposed trip. A delivery may exceed target within capacity.
  Reserve that arrival amount atomically and exchange the reservation for stock
  exactly once at handover. A reduction in active pallets cannot revoke arrivals.
  Incoming food is unavailable to pay for work until it arrives.
- R11: All food warehouse roles supply NPCs. Stop prevents new automatic incoming
  and outgoing journeys. Continue local payment, manual access, spoilage and completion
  of accepted trips. Ordinary warehouse management and emptying requirements still
  apply. Neither role nor active pallet count protects existing food from consumption.

### Payment and scheduling

- R12: Pay at the object starting work. Food coverage uses inclusive Chebyshev
  distance of 60 m between the closest points of the two shapes below, using the
  shortest wrapped X distance. Use the same geometry for source ranking and display.
  A source can pay anywhere within a covered quarry. No trip is needed to feed a job.

  | Operation or source | Shape |
  | --- | --- |
  | Basket supply or departure | Basket block center |
  | Warehouse supply or departure, including construction pickup | Registered footprint × six levels, excluding the clearance halo |
  | Workbench production or outbound trip | Middle plank center |
  | Mining and hauling the yield | Entire designated quarry box |
  | Lumberjack cut or departure from a log pile | Tree or pile root under the [tree lifecycle rules](tree-lifecycle.md#requirements) |

  This changes payment coverage only. Keep existing freight reach, endpoint selection
  and actual travel distance for established routes.
- R13: For a trip use absolute horizontal cell displacement `h = |dx| + |dy|` after
  wrapping X, and signed `dz = destinationZ - sourceZ`. Duration remains
  `0.5 × (h + 2 × |dz|)` seconds. Charge `C = 2h + 10 × max(dz, 0) + 4 × max(-dz, 0)`
  units for **every** automatic trip, including food. Pay the following totals once.

  | Accepted job | Food | Payment location |
  | --- | ---: | --- |
  | Quarry extraction with delivery, any material | 30 + C | Quarry |
  | Construction delivery with installation | C + 20 | Source warehouse or sending bench's middle plank |
  | Workbench NPC batch | Recipe cost, 50 or 200 | Workbench |
  | Any other automatic freight | C | Sending object |
  | Player labor or manual transfer | 0 | None |

  The construction site and the delivery destination incur no second charge.
  A stocked idle bench with insufficient local food can use the established
  `Work one batch` path. It pays no NPC fee, uses player time and grants one batch.
- R14: Combine eligible balances in range. Draw from food warehouses first, then
  baskets. Within each group use the nearest source first, breaking distance ties by
  stable identity. Stop and Enable leave this order unchanged. Even the closest
  basket contributes only after all eligible warehouse stock has been spent.
  This keeps more harvests above the 500-unit export threshold.

  For food freight set aside the intended load before computing available balances.
  Include any remaining stock at the origin in its ordinary group. Pay from the
  load only for a shortfall after both groups. Prove affordability, arrival, room,
  eligibility and all effects before committing. Debit ingredients, food and stock,
  claim job slots and create the job, cargo and reservations in one acceptance.
  Failure leaves no partial debit or commitment.
  A later food shortage cannot interrupt an accepted job. Food stays spent when
  confirmed support loss cancels a builder. The cargo uses the reserved warehouse
  refund place or the sending bench's available output space according to the
  [construction recovery rules](direct-workbench-deliveries.md#ownership-and-recovery).
- R15: When several jobs need the same scarce item, use the sender's material
  rotation first. Skip jobs unable to pay in full. Only the selected offer for
  that item competes for food alongside other feasible work. Consider the longest
  waiting object first. Allow one successful start per object per pass. Skip an
  unaffordable object without losing its wait age or reserving food. Requeue a
  successful object with more work at the tail. A lone eligible object may start
  more immediately, subject to ordinary concurrency and departure limits.
  Count a quarry or site once regardless of ready cells. Track the material and
  food turns separately. Only successful starts spend a turn.
  Q6 describes arbitration when the two queues disagree.
  Food freight takes ordinary turns alongside other work without priority.
  This cannot guarantee a start for a job whose full cost is never available.

### Deliveries

- R16: Treat baskets as production sources for all enabled food warehouse roles
  within 100 m inclusive, measured in a straight line from basket center to warehouse
  center using the shortest wrapped X displacement. Calculate the actual haul from
  the basket cell to the warehouse side handover cell with the shortest travel time,
  using existing endpoint tie-breaking. Preserve existing producer matching
  and the warehouse role matrix. Only normal and providing warehouses may send
  to other warehouses, only normal and requesting warehouses may receive from
  another warehouse. Retain the 5,000 m reach, one-second inter-warehouse departure
  interval, normal relay links and preferences from [warehouse balancing](warehouse-balancing.md).
  Every trip carries at most one crate.
- R17: Evaluate the actual payment plan and scheduled arrival before dispatch.
  Let `Q` be the intended load, `E` the portion of `C` paid outside that load,
  `L = Q - (C - E)` the departing cargo, `n` the crossed boundaries from R8,
  `D = max(0, L - 50n)` the delivered amount and `P = L - D` the spoilage.
  Reject unaffordable trips, empty loads and zero delivery. Count every loss once.
  The identity `Q + E = D + C + P` must hold for each accepted trip.

  | Destination | Admission test | Delivered share of total expenditure |
  | --- | --- | --- |
  | Normal or providing | `D > C + P` | Strictly above 1/2 |
  | Requesting | `2D >= C + P` | At least 1/3 |

  Apply the same tests when paying out of cargo. If the receiver contributes
  `B` units toward payment under R14, also require `D > B`. Reject a tie or loss
  without debiting any source or reserving capacity. The receiver's contribution
  is already part of `E` and counts only once in `C`. Zero-duration trips cross
  no boundary.
- R18: For normal neighbors use projected units `F + incoming` divided by target,
  including over-target stock. Preserve the existing start gap above 10 percentage
  points and stop gap at or below 5 points. Simulate source removal, actual debits
  at both endpoints and the new incoming `D`. Require a strictly smaller absolute
  fill gap and R17. This pairwise rule permits redistribution above target. The
  500-unit directed deficit in R10 does not gate normal balancing. A zero-active
  normal source drains under the existing special rule, without a ratio or a relay
  role. It cannot receive new balancing shipments. Preserve pair state on save.
- R19: Reconsider affected work on harvest, stock changes, arrivals, configuration,
  relevant spoilage, export eligibility and capacity changes. For a candidate
  departing at time `t` with duration `T`, the number of spoilage ticks in transit
  can change when **either** `t` **or** `t + T` reaches a 30-second boundary.
  Evaluate coincident crossings together. For a blocked candidate, schedule the
  earliest future change that can permit dispatch. Fewer ticks can satisfy R17.
  One more tick can make the projected load fit or reduce the fill gap under R18.
  Recheck all conditions at actual acceptance. Never delay an eligible trip to
  optimize its arrival. Avoid retry loops for permanently impossible routes.

  Use scheduled arrival to split in-transit and stored spoilage even when
  processing is late. Before spending, packing or publishing authoritative stock
  at a later time, settle that warehouse's earlier due arrivals and intervening
  ticks in order. At a shared boundary decay existing stock and cargo separately,
  then merge the arriving amount once. Never retroactively change a paid start.

### Player feedback and persistence

- R20: Use English throughout the UI. The basket dialog shows current food
  out of 1,000, efficiency, expected yield per world minute, cycle progress,
  remaining time or stalled state, `Stop`/`Enable` and `Unregister`. Show a
  fixed-bottom green fill in the basket reflecting available units only.
  Show food crates with ten nonempty fill levels through the open top and sides,
  including packed goods and flying cargo. Display exact units in the hand and
  food warehouse UI. Preserve visibility of journeys crossing the view even
  when both endpoints are distant.
- R21: While a basket or food warehouse dialog is open, draw the R12 coverage
  boundary in the existing spatial overlay style, including stopped sources.
  Expand the actual supply shape by 60 m on each axis. Match seam wrapping and
  world clipping. Hide the overlay on close, loss of target or removal.
  This boundary shows where a job's shape can touch supply. Keep the 7×7 gathering
  area and freight limits separate.
- R22: Explain a food shortfall in the affected object's UI. Show `Waiting for food`,
  the required total and `Available nearby` at the payment location. Break out
  `Mining` or `Installation` and `Delivery` when applicable. Use a real pending
  operation when costs differ. For direct inputs and building cargo, report the
  actual haul and any mounting fee at the sending workbench. A paused object,
  missing material, full output or inefficient route alone must not appear as a
  food shortage. Update when the limiting condition changes.
- R23: Restore a coherent world time, basket lifetimes, progress and status,
  all food quantities and decay anchors, accepted loads, obligations, reservations,
  payment status and schedules. Rebuild derived indexes and pending wakeups without
  loading all terrain. Loading twice, duplicate commands and retries cannot duplicate
  a harvest, debit, crate or delivery. Active areas progress without observers.
  Validate saves against the new tariffs and unit limits.

## Clarifications

- Q1: How do edges affect the 49-column average?
  A1: An entirely temperate area still yields a full-rate basket near a finite
  boundary. Repeated wrapped images never compete with themselves.
- Q2: What if the player holds 800 units but only 300 fit?
  A2: Reject the deposit and leave 800 in hand. When taking food from a warehouse
  with 1,300 units, the player receives 1,000 and leaves 300.
- Q3: Does food freight have priority?
  A3: No. Use the same fair turns for food and other work in v1. Production
  and freight from one object share a turn. For incoming construction and
  workbench supply, count the requesting site or bench as the waiting object
  and pay where the warehouse or workbench sends the block. Count a dispatch
  to another warehouse against the sender. Keep the oldest feasible candidate per object.
- Q4: Does the warehouse box extend the 100 m basket link?
  A4: No. The box determines local payment coverage. Freight eligibility uses
  centers, while actual endpoints determine travel time, cost and spoilage.
- Q5: Can a quarry extract an unregistered basket?
  A5: Yes. Use the [toolbox extraction timing](resource-extraction-zones.md#material-yields-and-extraction-duration)
  and the usual quarry support, demand and payment checks. Stop alone leaves
  the basket protected.
- Q6: What if a sender's scarce-material turn and the food queue disagree?
  A6: [Warehouse rotation](warehouse-balancing.md#clarifications) or
  [workbench rotation](direct-workbench-deliveries.md#choosing-a-shipment) decides who
  may request payment for the last block. An older food wait at another site cannot
  veto that offer. Selection reserves nothing. Revalidate on acceptance and
  reconsider alternatives on a failed start without advancing either cursor.
- Q7: Can a requesting warehouse receive a shipment that costs more than it delivers?
  A7: Yes, if it meets the one-third threshold and the receiver itself gains food.
  Compare the edible arrival with the receiver's own payment. For example, 400
  delivered for a 600-unit fee can qualify if the receiver pays 399 and another
  source pays 201. A 400-unit contribution by the receiver leaves it no gain.

## Acceptance Criteria

- AC1: GIVEN one plank WHEN crafted in hand, at a manual bench or by an NPC THEN
  one basket results after 20, 10 or 30 s respectively and only the NPC spends 50.
- AC2: GIVEN a basket placed by hand or completed in a blueprint WHEN registration
  commits THEN one empty enabled hut protects its block and floor and supplies no support.
- AC3: GIVEN a stopped basket with a trip outstanding WHEN unregister is retried
  after handover THEN only the latter attempt succeeds and reopening preserves an
  ordinary basket with no food, progress or warning.
- AC4: GIVEN uniform temperate, steppe, barren or 76% productive areas WHEN a lone
  basket gathers THEN cycles take 60 s, 120 s, indefinitely or 79 s respectively.
- AC5: GIVEN one column split equally between temperate water and steppe land WHEN
  two enabled baskets at different heights cover it THEN each gets 0.375 from it
  before averaging. A stopped neighbor contributes no competition.
- AC6: GIVEN 30 s elapsed at full rate WHEN a second basket joins the same column
  in uniform temperate terrain THEN the first retains 50% and needs another 60 s.
- AC7: GIVEN 250 left at harvest WHEN the cycle completes THEN stock becomes 1,000
  and the next cycle begins immediately. Taking 1,000 does not reset progress.
- AC8: GIVEN a warehouse in range with demand and an efficient route WHEN progress
  moves from 79% to 80% THEN 500 can leave but 499 cannot. Stop waives only progress.
- AC9: GIVEN an enabled basket with 750 WHEN two ticks pass enabled and two more
  stopped without spending THEN 650 remains, and Enable preserves the frozen progress.
- AC10: GIVEN 51 food taken at 29 s WHEN the player places it at 30 s and waits
  until 60 s THEN one survives placement and the empty crate disappears at 60 s.
- AC11: GIVEN a placed food crate WHEN checked for support, blueprint capture,
  quarry designation or local payment THEN it qualifies for none of them.
- AC12: GIVEN ten deposits of 750 without intervening ticks WHEN stored THEN seven
  full crates and one half crate represent 7,500. The next tick leaves 7,100.
- AC13: GIVEN warehouse balances of 1,001 and 1,000 WHEN one tick elapses THEN
  both become 950. Repeated lazy evaluation matches eager repacking at every tick.
- AC14: GIVEN one active pallet and projected stock of 3,500 WHEN a valid delivery
  promises 900 THEN 4,400 is allowed. Starting at 3,501 blocks directed restocking.
- AC15: GIVEN a stopped food warehouse WHEN a paid trip arrives THEN it accepts
  the reservation, continues spoilage and local supply, and starts no new trips.
- AC16: GIVEN the closest shape gaps are (60,60,60) across the X seam WHEN checking
  coverage THEN supply succeeds. Any gap above 60 fails, including vertically.
- AC17: GIVEN a 20 m horizontal haul WHEN accepted for mining or installation THEN
  it takes 10 s of travel and costs 70 at the quarry or 60 at the sending warehouse.
  A further 5 m ascent adds 50 food and 5 s. A 5 m descent adds 20 food and 5 s.
- AC18: GIVEN a 200-unit job with 100 in a warehouse, 90 in a nearer basket
  and 60 in a farther basket WHEN accepted THEN the warehouse and nearer
  basket empty and 50 remains in the farther basket. Swapping which basket is
  stopped gives the same result. With 199 total, no resource, slot or reservation
  changes.
- AC19: GIVEN an idle concrete bench with inputs and 199 nearby WHEN the player
  starts one batch THEN it completes after 60 s without food. At 200 the ordinary
  NPC start takes 180 s, charges once and survives a later loss of all sources.
- AC20: GIVEN a quarry with twenty free slots, a ready bench and a construction
  site waiting on shared food WHEN enough arrives for one operation each THEN
  each gets a turn before the quarry starts a second job. A lone quarry can use
  multiple free slots immediately.
- AC21: GIVEN an older unaffordable job WHEN a cheaper job can start THEN it may
  proceed. The older job keeps its place for the next replenishment.
- AC22: GIVEN a 1,000-unit load traveling 200 m horizontally at time zero WHEN
  400 is paid externally THEN 850 arrives after three ticks. Paying from the
  load instead leaves 450, eligible only for a requesting destination.
- AC23: GIVEN a candidate with `D = C + P` WHEN checking normal admission THEN
  reject it. At `2D = C + P` a requester accepts. Shipping one unit at a cost of
  999 fails even for a requester.
- AC24: GIVEN one source with 1,100 and no other payer WHEN it sends 1,000 over
  100 horizontal metres at time zero THEN 100 comes from its remaining stock and
  100 from cargo. It has zero left and 850 arrives at 50 s.
- AC25: GIVEN two equal targets of 4,000 and balances 2,400 and 1,700 WHEN
  a shipment removes 1,000 and promises 750 with no other endpoint debits THEN
  reject it because the gap grows from 700 to 1,050. With 3,200 and 1,600
  the same shipment reduces the gap to 150 and passes this check.
- AC26: GIVEN an enabled basket offering 550 to a normal warehouse, a 100 m
  horizontal haul, no other payer and no harvest before 31 s WHEN departure at
  10 s would cross two ticks THEN 250 delivered fails without a debit. Retry at
  30 s without an unrelated event. One tick leaves 300 and the trip can start.
- AC27: GIVEN an arriving load due exactly on a boundary WHEN completion is
  processed late or after reload THEN count that boundary once in transit and
  apply subsequent storage ticks to the repacked balance.
- AC28: GIVEN two workers contend for the last payment WHEN one starts and a
  stale command or save retry follows THEN exactly one debit and one job survive.
- AC29: GIVEN a visible food trip whose endpoints are outside the view WHEN a
  boundary passes THEN its projected fill changes consistently with the cargo.
  Closing the view has no effect on delivery.
- AC30: GIVEN the basket or warehouse dialog WHEN opened near the seam and
  then closed THEN the displayed coverage agrees with R12 and disappears on close.
- AC31: GIVEN a quarry job costing 30 plus 40 with 55 nearby WHEN the player
  inspects the wait THEN the UI shows both costs, total 70 and available 55.
  A later affordable start clears this reason.
- AC32: GIVEN a stopped basket outside a warehouse's center-based 60 m cube
  but 60 m from the warehouse box WHEN a courier departs that warehouse THEN
  the basket can pay. Changing the active pallets leaves that result unchanged.
- AC33: GIVEN a placed crate with 50 food blocking an otherwise valid workbench
  aisle WHEN the next boundary passes without observers THEN the crate expires
  and the bench registers once without player input. The aisle is now protected.
  Outside any claim the expired cell is free on the next edit, read or load.
- AC34: GIVEN a normal source with no active pallets and remaining food WHEN
  matching neighbors THEN it may fund work and drain to an eligible receiver
  but cannot relay, divide by zero or accept new balancing deliveries.
- AC35: GIVEN a save with a partial hand crate, a half-complete harvest, food
  in flight and a paid construction job WHEN reopened at the same world time
  THEN all four resume with identical quantities, reservations and deadlines.
- AC36: GIVEN a stopped basket with 650 units WHEN the player takes its contents
  and attempts to return the crate THEN the basket stays empty, its progress
  stays frozen and the player keeps the surviving units.
- AC37: GIVEN a full basket 1 m away, a stopped food warehouse with 300 at 10 m
  and an enabled one with 800 at 40 m WHEN a job spends 550 THEN the nearer
  warehouse empties, the farther retains 550 and the basket keeps all 1,000
  for export. Swapping the warehouses' enabled states gives the same result.
- AC38: GIVEN an all-temperate narrow world near a Y edge WHEN a basket's 7×7
  area crosses that edge and wraps onto itself THEN each valid column contributes
  once and a lone basket still completes a cycle in 60 s.
- AC39: GIVEN one active pallet with 5,700 units and a held crate of 800 WHEN
  the player tries to deposit it THEN storage and hand remain unchanged.
- AC40: GIVEN 1,300 in a warehouse WHEN the player takes food with empty hands
  THEN the hand holds 1,000 and storage contains 300.
- AC41: GIVEN an earlier affordable non-food job and a later food trip competing
  for the same balance WHEN only one can start THEN the earlier job goes first.
- AC42: GIVEN a basket and a 1×1 warehouse with wrapped center offsets in metres
  WHEN testing `(99, 14, 0.5)` and `(100, 0, 0.5)` THEN the first link passes
  (9,997.25 m²) and the second fails (10,000.25 m²) even if a side cell is closer.
  Use the chosen side cell for the first haul's cost and time. Test equality at
  100 m separately with synthetic centers. Real center heights differ by a
  half-integer because the warehouse spans six levels.
- AC43: GIVEN normal neighbors with one active pallet each, 2,300 and 1,300
  units, no promises and a 20 m level haul paid from the sender's remaining stock
  WHEN evaluated at 19 s THEN a 1,000-unit arrival would increase the gap from
  1,000 to 1,040. Retry at 20 s without any other change. Arrival at 30 s
  delivers 950 and the projected balances of 1,260 and 2,250 reduce the gap
  to 990. The trip now passes both R17 and R18.
- AC44: GIVEN a stopped, registered basket WHEN a player tries to extract it or
  include it in a quarry THEN both actions fail. After `Unregister`, a player
  takes one empty basket in 3 s. In a separate run, an eligible quarry extracts
  one empty basket in 9 s and then begins hauling it.
- AC45: GIVEN a single block, the material turn at site A and an older food wait
  at site B WHEN either site could pay for its delivery THEN A gets the block.
  If only B can pay, B gets it. Neither case can stall on opposing queue choices.
- AC46: GIVEN a basket shipping 500 units vertically up 60 m to a requesting
  warehouse that would pay all 600 units WHEN the 60 s journey would lose 100
  in transit THEN 400 delivered passes the one-third threshold but fails the
  receiver gain test. Nothing is charged or reserved. If a nearer warehouse
  pays 200 and the receiver pays 400, reject the tie. If it pays 201 and the
  receiver pays 399, accept the trip with a one-unit gain for the receiver.

## Constraints

- Follow [design principles](../../DESIGN_PRINCIPLES.md). Authoritative arithmetic
  uses world time and exact integer food. Clients may predict fills and times.
  Revalidate balances, lifetimes, geometry and permissions at acceptance. Preserve
  simulation precedence over a conflicting player action.
- Avoid global inventory scans, per-crate timers and synchronized publication at each
  tick. Derive quantities lazily. Schedule meaningful transitions such as expiry,
  newly eligible demand, a changed balancing decision or a route retry. An expired
  world crate must cease blocking edits and selection even in an unloaded chunk.
- Keep new spatial queries local, bound scheduler work per service turn and preserve
  progress through budget exhaustion. Measure active work and idle cost independently.
  Pairwise balance tests require constant arithmetic after choosing the pair and payers.
  Revisit food balancing if measured cost is excessive before considering its removal.
- Follow the existing [persistence policy](world-persistence.md). Reject incompatible
  saves explicitly if the new representation cannot read them safely. Never silently
  reinterpret a block count as food units or charge a previously accepted job again.

## Out of Scope

Wooden hut recognition, additional food sources, individual diets, food quality tiers,
refrigeration, climate surcharges, dispenser buildings and player-configured rationing,
new NPC models, pathfinding, backpack upgrades, automatic food use from loose crates,
and changes to existing commodity reach or warehouse topology.

## Plan

### Approach

Build the unit accounting and local source model before requiring payment for
existing automatic work. Switch the job families together once gathering, storage
and the manual bootstrap are usable. Keep each phase independently testable.

- Use a pure balance projection shared by authority and presentation. For a single
  crate use saturated subtraction. For a warehouse iterate the exact R9 transition
  until current or empty. With no intervening stock changes, 150,000 units reach
  zero in 109 ticks. The transition is monotone over all 150,001 balances, so
  this also bounds catch-up for smaller stores. Derive the bound from current
  tuning and compare against a per-crate oracle. Never skip a transfer or payment
  inside the elapsed interval.
- Cache column weights on demand from the saved world's climate function. Count
  climate spans from the six boundaries per X, comparing samples to direct cell
  classification. Maintain an inverse column-to-baskets index and update affected
  progress at one effective world time. Coalesce dense overlap changes. Keep timestamps
  and fractional progress precise enough that repeated Stop/Enable cannot earn food.
- Index local sources and affected jobs by wrapped spatial bounds. Query the
  expanded shape once, filter by exact gap and deduplicate by registration lifetime.
  Retain waiting age across failed attempts. Merge wakeups for a job reached by
  multiple sources. Do not let a disabled or distant object stall independent work.
- Build one proposed payment with per-source deltas and its exact projected trip.
  Check stock, task slots, destination, item claims and revision validity under the
  existing authoritative commit protocol. Apply each affected balance once even
  if a payer is also a freight endpoint. Publish and save only coherent results.
- Index placed-crate expiry by chunk and earliest due boundary, preserving pending
  removals through save/load. Process due cells in bounded batches with ordinary
  terrain invalidation and recognition. A stale deadline cannot remove a newer crate.
  Avoid a repeating timer for each crate.
- Derive route wakeups from the next meaningful crossing of either endpoint
  in time (R19). Before evaluating a late arrival,
  settle older changes to that stock in world-time order. Handle equal-time spoilage
  before transfers. Save and recover outstanding transitions without replaying paid
  starts. Limit catch-up work per turn without skipping an intervening payment.

### Affected components

Paths below are relative to [the voxel application](../../src/voxel_app/).

| Area | Existing integration points | Change |
| --- | --- | --- |
| Materials and hands | [Block types](../../src/engine/voxel/voxel_chunk.zig), `hand_crafting.zig`, `player_interaction.zig`, `block_rules.zig` | Add materials, recipes and quantity-aware edits |
| World and gathering | `world_environment.zig`, `world_chunk_data.zig`, `world_data_service.zig`, construction finalization | Climate weights, registration, expiry, command validation |
| Storage | `warehouse_state.zig`, `warehouse_layout.zig`, `warehouse_commands.zig`, `warehouse_deliveries.zig` | Unit balances, incoming amounts, derived packed slots |
| Jobs | `supply_geometry.zig`, quarry and construction jobs and schedulers, `workbench_production.zig`, freight schedulers | Coverage, tariffs, fair turns, admission and wakeups |
| Transfers | `warehouse_balance.zig`, `warehouse_haul_scheduler.zig`, `workbench_jobs.zig` | Producer match, economic checks, projected pair comparison |
| Persistence | `persistence/`, `chunk_metadata.zig`, `world_clock.zig` | Versioning, bounded capture, validation, recovery |
| Presentation | `simulation_hud.zig`, object tools and streams, `packed_geometry.zig`, `regional_job_client.zig` | Dialogs, coverage, fill levels and moving cargo |

### Data model changes

World-data owns hand contents and sparse placed-crate state tied to real terrain.
Simulation owns registered baskets, warehouse balances, jobs, accepted amounts
and obligations. A delivery owns its departing payload through scheduled handover.
Avoid allocating per-block food fields for ordinary terrain. Keep ordinary block
counts distinct from food units. Use widths that cover 150,000 units and widened
intermediates for fill comparisons, time arithmetic and costs. Store a food amount
and settled tick where needed. Save the fraction and time basis of a basket's cycle.
Rebuild spatial indexes, packed layout, derived rates and client projections.

### API changes

Carry food state through inventory acknowledgments, terrain edits, manual transfers,
storage snapshots and regional cargo. Add lifetime-checked basket commands, selection
and inspection. Include a world-time anchor and enough information to project stock,
progress and expiry locally. Publish the selected wait reason, amount needed, travel
component and available local payment for inspected objects. Refresh authoritative
decisions at execution even if the client has a stale preview.

### Risks and balance checks

- Empty settlements must reach the first harvest entirely by hand. Verify that
  food shortages leave manual play and workbench recovery available.
- A 5×5 clay quarry can request 14 jobs within nine seconds from 1,000 units
  at 70 per job. Exercise competition during that burst. Check that a saturated
  quarry does not claim all turns before a ready site and bench.
- With level 20 m legs, producing and installing four planks from two mined logs
  costs 720 food across 12 trips. Four concrete from raw rock and clay cost 1,170
  across 18 trips including cement. At one fully utilized final bench each, average
  consumption is 720 + 390 per world minute, above a single ideal basket's 1,000.
  These are budget examples excluding storage decay and surplus production.
- Compare inactive worlds, dense basket overlap, many 30-second boundaries,
  blocked long routes, concurrent starts, save capture and late completion.
  Report work completed, wakeups, memory, publication volume and service time.
  Check that idle cost does not scale with every food item in the world.

## Tasks

### Phase 1 — Food arithmetic and persistence

- [x] T1: Add typed quantities, projections, boundary arithmetic and conservation
  tests for R7–R10 and R17, including exhaustive remainders and long elapsed times.
- [x] T2: Add versioned item, cargo and storage encodings with capacity and
  lifetime validation. Cover malformed saves and coherent reloads.

Phase 1 adds shared projections in `food.zig` and versioned field encodings in
`persistence/food.zig`. The player and chunk records will embed the item fields in
T3, and the warehouse and delivery records will embed the stock and cargo fields in
T7 and T10. Those integrations establish the containing schemas and the save
version gates. Run `zig build test-food` for accounting and
`zig build test-persistence -Dtest-filter="food "` for the food codecs.

### Phase 2 — Player items and recipes

- [x] T3: Add basket and crate materials, both basket recipes, placement and
  quantity-preserving hand operations. Implement expiry, blueprint and quarry rules.
- [x] T4: Add hand and placed-crate rendering, predicted fill and reconciliation.

World saves v23 store optional crate contents with the held item or sparse real
terrain cell. Opening the save rebuilds the next expiry for each affected chunk
from its records. Expiry uses the committed removal path and can recognize a
workbench in a chunk with no clients. Chunk and hand snapshots carry the
settled quantity and tick for local fill prediction between authority updates.

### Phase 3 — Gatherers

- [x] T5: Implement climate weighting, overlap indexing, harvest deadlines and
  persisted progress with change-time settlement.
- [x] T6: Register baskets at committed placement and site completion. Add claims,
  Stop, Enable, Unregister, pickup and the English dialog with separate progress.

World saves v24 store registered basket lifetimes, stock and cycle progress with
the world clock. Overlap and harvest scheduling rebuild from those records and
the fixed climate field. Existing loose baskets stay ordinary. The world holds
up to 100,000 registrations and reserves slots at site acceptance for each basket
the site will install. Use `zig build test-gatherers` for gathering rules and
`zig build test-world-service -Dtest-filter=gatherer` for placement, pickup and reopening.

### Phase 4 — Food storage

- [x] T7: Implement aggregated food stock, manual transfers, reservation accounting,
  projected demand, spoilage wakeups and packed storage presentation.

World saves v25 carry sparse food warehouse balances and decay anchors. Manual
transfers use the player's current inventory and the warehouse's material revision.
Deposits fit in full after reservations, and withdrawals take a full crate first.
The service settles a warehouse when it is used and schedules one expiry for each
nonempty store. Replicas project intermediate changes in stock and packed fills
from their snapshots. `zig build test-world-service -Dtest-filter='food warehouse'`
covers transfer rejection, command replay, save and reopen, and expiry publication.

### Phase 5 — Local supply and fair payment

- [x] T8: Add the shared coverage query, payment planner, fair object turns,
  availability notifications and shortage diagnostics. Test overlapping payers.
- [x] T9: Integrate atomic payment and new tariffs across every job family,
  including manual workbench fallback and saved job validation.

The service indexes food waits by payment shape. A harvest or deposit queues
only overlapping waits, coalesces repeated notifications and rechecks at most
128 queued wakes per executor turn. The notification visits references in the
source's covered chunks. A site or bench can have several payment locations
and keeps its remaining watches after a successful start. A shortage retains
the proposed labor and delivery cost and the combined available units for later
display.

Material arbitration selects its claimant before the food turn. A claimant
that cannot pay releases its provisional material offer and retains its wait
age. A feasible offer is retried through its ordinary scheduler when its
object takes the oldest turn. This uses a separate bounded admission pass and
revalidates routes and stock before debiting either. Bench production and both
freight directions share one object turn. The transient queues rebuild on
reopen. `zig build test-world-service -Dtest-filter='local worker food'` checks
payer order, manual recovery, shared turns, scarce material selection, and
paid job replay across save and reopen.

World saves v26 use `ZGWARE10` for warehouse and accepted delivery records.
Older accepted jobs retain their cargo, claims and deadlines. The loader checks
their travel annotations against the original tariff before converting them to
the current price. Reloading does not replay acceptance or debit food.

### Phase 6 — Food freight and balancing

- [x] T10: Add basket exports, shipment projections, admission by destination,
  retry deadlines, regional observation and exact handover accounting.
- [x] T11: Integrate food into warehouse matching, pair state and normal balancing.
  Test role changes, stopped endpoints, zero active pallets and existing non-food flows.

Food freight uses the existing warehouse topology and the shared food turn. The
executor revalidates the selected leg and its entire payment plan before committing
the debit, cargo, endpoint obligations and edible arrival reservation together.
The scheduler retains a retry deadline per sender, with local wakes for stock,
configuration and payment changes. Regional observation uses the accepted cargo
and dispatch schedule to project transit spoilage at the common boundaries.

The delivery ledger indexes due food by destination. Handover settles the old
stock through the scheduled arrival tick, merges the promised units and retires
the job in one transition. Later stock reads use the resulting decay anchor.
Version 27 saves with food trips or food balance pairs use `ZGWARE11`. Loading
rebuilds arrival deadlines and basket export obligations from live deliveries.
`zig build test-world-service -Dtest-filter='food freight'` covers both transit
crossings, contention with ordinary work, stopped endpoints and reopening a paid
trip.

### Phase 7 — Feedback and validation

- [x] T12: Add coverage overlays and English wait details. Verify clipped and
  wrapped bounds, stale views, distant trips and dialog dismissal in game.
- [x] T13: Measure the workloads above. Update the simulation, game vision,
  warehouse, workbench and persistence documentation with the implemented rules.
- [x] T-val: Run acceptance criteria verification for AC1–AC46. Run the relevant
  [build test targets](../../README.md), including persistence, world service,
  schedulers, warehouse clients, packed geometry and regional observation.
  Record results, remaining gaps and actual performance separately from estimates.

Scripted game-client tests exercise Mouse2 management, wrapped and clipped
coverage, Escape, lost targets, stale wait responses and in-flight fill. The
acceptance report maps each criterion to its evidence and records the remaining
interactive live-play checks. [Acceptance evidence](../../docs/validation/food.md)

Controlled executor workloads measure idle boundaries, expiry, dense overlap,
blocked freight, quarry starts, capture and late handover. The timings apply to
the measured fixtures. Sustained throughput at the reference-PC task target
remains open. [Workload measurements](../../docs/food-workloads.md)
