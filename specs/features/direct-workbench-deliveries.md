---
service: zig_engine
created: 2026-12-11
status: implemented
---

# Deliver workbench products directly to nearby workbenches and construction sites

## Intent

Let a plank maker feed a pallet maker or a building site without an intermediate
warehouse. Players can arrange short production lines by placing benches near
each other. Warehouses supply missing ingredients and collect surplus output.

## Context

[Workbench logistics](workbenches.md#requirements) use the same buffers for
direct and warehouse freight. [Construction](../../docs/simulation-notes.md#automatic-delivery-and-installation-at-a-construction-site)
claims a particular supported blueprint cell. Warehouse builders reserve a
refund place at dispatch. Bench builders use a free output slot at cancellation.
The routes use [material rotation](warehouse-balancing.md#clarifications) and
[local food payment](food.md#payment-and-scheduling).

## Requirements

### Reach and travel

- R1: An enabled workbench may send one finished block to another enabled
  workbench's input or to an active construction site. Both routes work with
  or without a matching warehouse. Measure reach from each bench's middle
  plank center. Use the shortest wrapped X displacement for reach and travel.
- R2: Two distinct benches are in range at a 3D Euclidean center distance
  of at most 50 m. Apply no size adjustment. Rotating a bench about its middle
  plank preserves reach.
- R3: For a site use its original, rotated blueprint box with full dimensions
  `w, l, h` in metres and center `S`. Unwrap the box locally before finding
  its center. A producer with center `P` can serve the entire site when
  `max(0, distance(P, S) - sqrt(w² + l² + h²) / 2) <= 50 m`.
  Apply no bench radius. Every target shares the same range result throughout
  construction. Keep the [100 m warehouse rules](../../docs/simulation-notes.md#supply-reach-and-actual-haul-distance).
- R4: Pick up at the base aisle cell in front of the output pallet. Deliver to
  the equivalent input handover cell or the actual blueprint target cell.
  Use the existing wrapped haul from pickup to destination. With
  `H = abs(dx) + abs(dy)` and `dz = destinationZ - pickupZ`, travel takes
  `0.5 × (H + 2 × abs(dz))` world seconds and costs
  `2H + 10 × max(dz, 0) + 4 × max(-dz, 0)` food. Coincident handovers
  have zero travel time and cost. Site work adds 20 food and three world
  seconds of mounting after arrival.

### Choosing a shipment

- R5: Consider only shipments that can start now. Require actual output,
  an enabled source ready to depart, reachable eligible demand, legal
  capacity, available job slots and full payment. Check support and an
  unclaimed target for construction. Ignore future production, pending
  product releases, future food and future departures. Recheck at dispatch.
- R6: Prefer direct delivery at both ends. A producer considers direct demand
  across **all** output materials before any warehouse destination, including
  stock left by a previous recipe. A consumer prefers an available direct
  allocation over a warehouse even when the warehouse could deliver sooner.
  For construction, compare suppliers only for the same target cell. The
  existing construction scheduler selects among different ready cells
  regardless of supplier type, including when only one builder slot remains.
  Keep the existing warehouse choice within the fallback tier. Stock can
  remain in output when no destination qualifies. Sustained direct demand
  can consume the entire output.
- R7: Give each producer one rotating queue of eligible consuming objects.
  A site and a bench have equal priority. Count a site once across its cells
  and a bench once across its ingredients. Give one block per successful turn,
  skip infeasible requests and retain position through empty stock. A lone
  consumer may take successive turns. Use the shortest actual travel time for
  an initial choice among simultaneous equals, then stable object identity.
  As with warehouse turns, the rotation cursor may restart on reopen.
- R8: Among offers available to the same request after producer turns, prefer
  the earliest direct arrival. Break equal arrivals by stable producer
  identity. Release losing offers for other eligible consumers. A single unit,
  departure opportunity, input need or site slot cannot win twice. Only the
  winning demand is covered. Other ready requests may use other benches or
  warehouses immediately, without waiting for the winner to arrive. Never
  revoke an accepted shipment when a better route appears. If the provisional
  winner cannot commit, reopen the unmet request to all still-eligible
  direct suppliers before allowing warehouse fallback. Preserve any other
  shipment that has already committed.
- R9: A bench sends at most one block per world second across all materials
  and all three destination kinds combined. Allow the first departure
  immediately. No saved-up departures. Independent producers may dispatch
  concurrently. Earlier cargo may still be in flight. Keep manual pickup
  independent of this limit.
- R10: Retain one-batch automatic ingredient demand. For each material request
  `max(0, recipe quantity - present - accepted incoming)` using both supplier
  types. Apply workbench R6 to manual deposits and reservations together.
  Only delivered ingredients can start a batch. Consumption can open the next
  order while production runs.

### Ownership and recovery

- R11: Pay the full haul and any mounting fee at the sending bench's middle
  plank using food R12–R15. Count the receiving bench or site as the waiting
  object for a direct input or building request under food Q3. Apply material
  rotation before food turns. Keep production fees separate. A shortage on
  one route leaves affordable alternatives eligible. When food is the limiting
  condition, the sending bench and the recipient can each show the cost of a
  pending route and the available food at its sender under food R22. Retain one
  representative shortage per object for inspection. Each sender's inspection
  can show its own costs when several benches offer the same input or serve
  different targets of a site.
- R12: At acceptance atomically debit one product and food, claim the source
  departure, record obligations and cargo, and reserve either the ingredient
  or the site cell and job slot. Use the same site claims and concurrency
  limit as warehouse builders. Advance the successful turn only on commit.
  A failed attempt spends nothing. A committed withdrawal may unblock a
  waiting complete batch under the usual whole-batch release rule.
- R13: Stop prevents new shipments at that endpoint. Accepted jobs finish
  on their original schedules even after Stop or food loss. Keep both
  participating benches subject to the existing recipe-change and unregister
  restrictions until their obligations end. Settle an arriving input once
  against its reservation, including at a stopped bench.
- R14: Check physical support again at the installation deadline. On success
  place the claimed block once. On confirmed support loss cancel the job,
  release its claims and immediately return one product to the original
  bench's output if a slot is free, even after Stop. Reserve no return slot.
  Discard that one block if output is full or the original registration is
  gone. Never credit a replacement, create a return trip or refund food.
  Loss of the original sender alone cannot cancel installation of supported
  cargo. A return uses the output space available at the definitive decision.
  The pending cell can request again after support recovers. Keep guaranteed
  warehouse refunds unchanged. Missing data, temporary service failures and
  save pressure defer the decision and preserve the cargo.
- R15: Save and restore both routes with endpoint lifetimes, cargo, paid
  status, departure interval, timestamps, input promises, site claims and
  outstanding obligations. Restore a coherent cut without double spending,
  duplicate settlement or lost cargo. Preserve regional observation of
  travel, mounting and terminal outcomes even with both endpoints off camera.
  Simulation proceeds without observers.
- R16: Show the English text `Direct delivery: 50 m` and
  `Warehouse delivery: 100 m` in the workbench dialog. These are the base
  ranges. Retain existing controls and food overlays. Add no delivery overlay
  or routing toggle.

## Clarifications

- Q1: A has one plank, B and C each need one, and a warehouse has stock.
  Who supplies C if B wins A's turn?
  A1: The warehouse can serve C in the same scheduling round. A's one plank
  cannot exclude both requests from warehouse matching.
- Q2: A has two planks but only one departure available now. Must C wait a second?
  A2: No. The second plank is unavailable for immediate departure. C can use
  another supplier. If C accepts a warehouse trip, A cannot reclaim the order.
- Q3: Can a supplier bypass its next eligible consumer to minimize total flight time?
  A3: No. Fairness at the producer takes precedence. The consumer compares
  the offers it actually receives. Crossing routes are acceptable.
- Q4: Can a construction shipment travel farther than 50 m?
  A4: Yes. Whole-site reach can admit a far target. Travel and payment use
  the full actual displacement to that cell.
- Q5: What if two directions compete for the same food?
  A5: Apply the existing food turn to eligible offers. Recheck the losing
  operation against the remaining balance and release obsolete alternatives.
  A provisional offer does not debit food or hold a claim across a failed start.
- Q6: A site has one builder slot left. A bench can supply a plank to one
  cell and a warehouse can supply stone to another. Which job gets the slot?
  A6: Follow the site's existing order. If the stone cell is next, the
  warehouse gets the slot even when the plank is ready. If both suppliers
  offer a plank for the same selected cell, the eligible direct offer wins.
  With two slots and sufficient resources, both distinct cells can start.
  Existing claims always stand.

## Acceptance Criteria

- AC1: GIVEN a log-fed plank maker and a stocked food source near a pallet
  maker with no plank warehouse WHEN the first plank arrives THEN the pallet
  maker can produce four pallets using that plank.
- AC2: GIVEN middle planks separated by (30, 40, 0) m across the X seam
  WHEN checking reach THEN the link qualifies in every orientation.
- AC3: GIVEN a (30, 40, 1) m offset WHEN checking reach THEN the link fails
  even if the handover cells are closer than 50 m.
- AC4: GIVEN synthetic centers 63 m apart and a 6 × 8 × 24 m site box
  WHEN selecting a supplier THEN its farthest supported target qualifies.
- AC5: GIVEN the same synthetic box at a center distance of 64 m WHEN the near end
  is completed THEN the bench remains out of range for the entire site.
- AC6: GIVEN a ready direct trip of 40 horizontal metres and an available
  warehouse 5 m away WHEN both can serve one input THEN the direct trip wins.
- AC7: GIVEN a producer with planks requested only by a warehouse and a
  basket requested by a site WHEN both trips can start THEN the basket leaves
  first regardless of output order.
- AC8: GIVEN a stopped, cooling, empty or underfunded producer WHEN a warehouse
  can serve the same request THEN the warehouse can start immediately in each case.
- AC9: GIVEN two consumers and one available departure WHEN the first wins
  the direct turn THEN warehouse supply to the second remains eligible even
  if the producer holds another unit.
- AC10: GIVEN two direct offers to the same input WHEN the faster wins THEN
  the other producer can serve a different request without spending a turn on the loss.
- AC11: GIVEN one site with many ready cells and one continuously requesting
  bench WHEN they compete for the same output THEN they alternate successful
  one-block turns while both remain eligible.
- AC12: GIVEN a direct departure at time zero WHEN another consumer and a
  warehouse request stock THEN neither can receive a second departure before
  1 s and the next eligible trip can leave at 1 s with the first still flying.
- AC13: GIVEN a concrete bench with two crushed stone present and one promised
  by a warehouse WHEN a cement maker offers a block THEN the bench requests
  only cement and the warehouse's third stone remains committed.
- AC14: GIVEN an incoming plank for the next batch WHEN a second supplier
  offers a plank THEN it cannot duplicate the order. Consuming the first
  plank opens a new request.
- AC15: GIVEN coincident buffer handovers WHEN a transfer commits THEN one
  block arrives with no travel charge and the departure interval still starts.
- AC16: GIVEN a site target 20 horizontal metres and 5 m uphill from pickup
  WHEN dispatched THEN 110 food is paid at the bench and the installation
  deadline is 18 s after dispatch.
- AC17: GIVEN that job with only 109 food in range and no fallback WHEN
  dispatch is attempted THEN no inventory, turn, claim or cooldown changes
  and the site reports a 110-unit need.
- AC18: GIVEN a direct builder, a warehouse builder and a player competing
  for one target WHEN the direct job commits first THEN only it owns the cell
  and the player's block stays in hand.
- AC19: GIVEN a stopped receiver and sender after a direct dispatch WHEN
  the shipment arrives THEN the input receives exactly one unit and no
  automatic batch starts while stopped.
- AC20: GIVEN lost support and a stopped original bench with one output slot
  free WHEN mounting ends THEN one product returns immediately and the
  original food charge stands.
- AC21: GIVEN lost support and output refilled to four during travel WHEN
  cancellation commits THEN one cargo unit is discarded and the site can
  request again once support returns.
- AC22: GIVEN a test that forcibly replaces the source registration after
  dispatch despite R13 WHEN support is lost THEN discard the product once
  without crediting the replacement.
- AC23: GIVEN unavailable support data at the deadline WHEN processing retries
  THEN the cargo and claim survive until a definitive result.
- AC24: GIVEN a warehouse-sourced builder that loses support WHEN cancelled
  THEN its reserved refund still succeeds even after the warehouse stops.
- AC25: GIVEN both direct routes in flight and a builder mounting WHEN the
  save is reopened and completions replayed THEN original deadlines and
  obligations survive and each job settles once without a second charge.
- AC26: GIVEN a client observing only the middle of a route WHEN it joins
  during travel THEN it can render that shipment and later retire it once.
- AC27: GIVEN a workbench dialog WHEN opened THEN both base distances appear
  in English with no new delivery overlay or manual routing control.
- AC28: GIVEN eligible contenders for the same request WHEN discovery is split over
  several service turns THEN a warehouse cannot win solely because its
  search completed first.
- AC29: GIVEN a blocked workshop with no relevant changes WHEN world time
  advances past all pending deadlines THEN idle route discovery does no
  repeated work until a relevant event.
- AC30: GIVEN a producer with a direct consumer waiting for food WHEN payment
  becomes available, the input fills manually or the producer stops THEN
  eligibility and the displayed wait reflect the new condition.
- AC31: GIVEN a dense workshop and a distant independent route WHEN local
  demand changes in bulk THEN the distant route and already accepted jobs
  continue to progress within the shared scheduling budget.
- AC32: GIVEN a faster and a slower bench with separate food supplies offering
  the same plank, plus a warehouse WHEN an older job spends the faster bench's
  food before dispatch THEN the slower funded offer beats the warehouse even
  with one examination per pass. The failed choice spends no turn or stock.
- AC33: GIVEN a producer serving a site needing baskets and planks and a
  pallet maker needing planks WHEN the site takes a basket first and both
  consumers qualify for the next plank THEN the maker gets that plank.
  Exercise both leftover plank stock and a new batch after output ran empty.
- AC34: GIVEN the forced registration replacement in AC22 WHEN support remains
  valid THEN the paid cargo installs once without touching the replacement.
- AC35: GIVEN a builder waiting for missing support data at its deadline WHEN
  the source output refills to four, the world reopens and retries confirm
  lost support THEN discard one block exactly once, return none and release
  the site slot and claim without a second food debit.
- AC36: GIVEN many unfunded senders and consumers within mutual reach WHEN
  all sources replenish together THEN the scheduler resumes across bounded
  passes without retaining one food watch per possible route.
- AC37: GIVEN one free builder slot and both a workbench and a warehouse
  ready to supply the same plank cell WHEN the site selects that cell THEN
  the workbench gets the delivery in either order of supplier discovery.
- AC38: GIVEN one free slot and two ready cells supplied respectively by a
  warehouse and a workbench WHEN either route is discovered first THEN the
  next cell in the existing construction order gets the slot. Exercise both
  stone-first and plank-first orders from Q6.
- AC39: GIVEN the two distinct cells from AC38, two free slots and sufficient
  resources WHEN both routes are ready THEN both jobs can start without
  waiting for either installation to finish.

## Constraints

- Follow [design principles](../../DESIGN_PRINCIPLES.md). Keep all decisions
  authoritative, camera independent and driven by world time. Preserve
  simulation precedence over conflicting manual commands.
- Bound discovery, comparison and wake processing per service turn. Retain
  progress across slices. Avoid world scans, recurring all-pairs polling,
  persistent edges for every possible producer/consumer pair and per-cell
  subscriptions to every potential supplier.
- Revalidate stale information before commitment. Incomplete discovery is
  distinct from an empty result. Avoid indefinite mutual waits between direct
  matching, warehouse rotation and food scheduling.
- Treat R14 discard as a deliberate terminal outcome. Account separately for
  returns and discards in validation. Preserve accepted ownership through
  transient failures and reject corrupt or incompatible saved states explicitly.

## Out of Scope

- Manual route configuration, dedicated links, new warehouse roles, delivery
  radius overlays and changes to existing food coverage visualization.
- New recipes, multi-block cargo, extra buffer capacity, reserving future
  production, global route optimization and direct quarry-to-bench supply.
- Changes to existing warehouse reach, role priorities, guaranteed construction
  refunds, production timing, food tariffs or automatic batch size.

---

## Plan

### Approach

1. Reuse the existing handover geometry and construction checks. Give a direct
   offer one source lifetime, output material, recipient lifetime and specific
   need. For construction, preserve the site's target selection order and
   key supplier comparisons by site lifetime and target index. A proposal
   for another cell cannot reserve a shared slot or delay warehouse fallback
   for the selected cell. Compare actual travel times within each request
   after the common eligibility check.
2. Extend spatial buckets with material-specific ready output and open input
   demand. Link ready construction demand through the existing site queues
   and whole-site range. Cover large sites even when their center is outside
   a 50 m lookup. Filter conservative candidates with R2–R3 and deduplicate
   wrapped images.
3. Let producers propose one feasible next departure in rotation order.
   Resolve competing proposals per open need by arrival time. Advance losing
   searches to other needs without spending a turn. A proposal is provisional
   until the authority checks the winning route and commits it. Skip rejected
   alternatives only while that comparison remains valid. If its winner
   fails, invalidate the result for that need, exclude the failed route until
   its blocking condition changes and reconsider other eligible producers.
4. Gate warehouse pickup and delivery decisions on direct allocation for the
   contested need or producer. Retain a bounded comparison when a pass runs
   out of budget. Once the direct winner uses its departure, allow warehouse
   fallback for remaining demand without waiting for a delivery event.
   Invalidate affected comparisons on changes to stock, recipe, Stop, claims,
   support, job capacity, payment or departure readiness. Apply the same
   rule when a warehouse scheduler discovers an opportunity first.
5. Commit cargo through the existing delivery ledger. Reuse construction
   target checks, slots, arrival and installation phases. Distinguish
   guaranteed warehouse refunds from conditional workbench returns by source
   kind. Check output capacity at the terminal decision and retire a failed
   job once, including when no product is returned.
6. Wake only affected material and spatial buckets. Coalesce duplicate
   notifications without losing pending work, including newly available food.
   Charge candidate inspections and resumed comparisons to the existing
   shared examination budget (currently 256 per service pass across schedulers).
   Compare cheap eligibility and geometry before expensive payment checks.
   Index local food changes by producer and share a pending recheck per
   producer and output material. Walk changed spatial buckets incrementally,
   saving the position even inside a dense bucket. Budget the notification
   traversal itself as well as processing queued work. Rediscover consumers
   locally on resume. Preserve the consumer's food turn and a representative
   shortage for each producer and consumer without registering a separate
   `food_availability.zig` location for every consumer and producer pair.

### Affected Components

Paths below are relative to `src/voxel_app/`.

| Area | Existing integration points |
| --- | --- |
| Geometry and input promises | `workbench_jobs.zig`, `supply_geometry.zig`, `workbench_production.zig` |
| Local matching and rotation | `workbench_freight_scheduler.zig`, `warehouse_stock_turns.zig`, `construction_scheduler.zig` |
| Payment and acceptance | `food_payment.zig`, `food_turns.zig`, `food_availability.zig`, `world_data_service.zig` |
| Claims, obligations and outcomes | `construction_jobs.zig`, `warehouse_deliveries.zig`, `warehouse_state.zig`, `workbench_registration.zig` |
| Durable capture and restore | `persistence/warehouses.zig`, `persistence/workbenches.zig`, `persistence/storage.zig` |
| Client and presentation | `regional_job_stream.zig`, `regional_job_client.zig`, `cargo_presentation.zig`, `main.zig` |

### Data Model Changes

Give accepted jobs an unambiguous route kind and endpoint identities. Reuse
the departure deadline on the sending bench. Preserve one incoming material
promise for bench inputs or a claimed cell and slot for builders. Rebuild
derived indexes from live objects and accepted jobs. Version changed wire
records and validate both endpoints, schedules, claims and amounts. Exercise
loading existing saves with warehouse freight and older recipes before
writing a save with both new kinds.

### API Changes

Extend internal offers, admission, cancellation results and regional job
descriptions to accept a workbench origin without a warehouse surrogate.
Carry the actual payment location into shortage inspection. Reuse the
existing workbench dialog and controls. No new player command is needed.

### Risks

- **Unfair fallback.** Vary object order, schedule slice size and simultaneous
  wake order. Compare results with a small exhaustive eligibility oracle.
- **Excess work in dense areas.** Measure 20 + 20, 100 + 100 and 500 + 500
  producer/consumer layouts. Exercise mixed materials, simultaneous releases,
  absent ingredients, full outputs, no food, synchronized replenishment and
  competition with warehouses. Include an idle control and a distant active
  route. Repeat with observers detached.
- **Hidden backlog.** Report actual accepted deliveries, candidate inspections,
  payment previews, notification references visited, retained watch locations,
  queued wakes, retained and peak memory, publication volume,
  service-turn latency, time to drain and simulation speed. Separate setup,
  idle time and active bursts. Compare with the warehouse-only baseline on
  the same machine. Report regressions before increasing budget or reducing reach.
- **Double ownership.** Force stale commands, interrupted saves, retries,
  concurrent manual transfers and lost support. Reconcile each accepted
  cargo unit against exactly one live, delivered, installed, returned or
  explicitly discarded outcome.

## Tasks

### Phase 1 — Route contracts and local discovery

- [x] T1: Add direct geometry, timing and tariff helpers with boundary,
  orientation, wrapping and coincident-handover tests.
- [x] T2: Add material-specific spatial discovery, resumable comparisons and
  producer rotation tests. Keep live dispatch on existing routes in this phase.

The route helpers use exact wrapped reach from middle planks and the original
rotated site bounds. Both routes reuse the workbench aisle handover and the
existing haul tariff. The construction schedule includes the mounting fee and
sets completion three seconds after arrival.

Bench discovery indexes ready output and open input by material. Each step
visits at most one bucket or member, and unrelated revisions preserve the
cursor. Producer rotation uses consumer identity across materials and cells.
Provisional allocation keeps one offer per producer, releases losing offers
and reopens a request through a local search after a failed winner.
Readiness changes, food payment and dispatch rechecks connect to the authority
in Phase 2. Live construction candidates join in T5.

Run `zig build test-direct-workbench` for the route, discovery, rotation and
allocation tests. `zig build test-quarry-supply` covers the shared range and haul
helpers used by existing warehouse routes.

### Phase 2 — Direct bench inputs

- [x] T3: Add the bench-to-bench ledger route, save migration, obligation
  validation, regional presentation and recovery tests.
- [x] T4: Enable atomic input reservations, local food payment, shared departure
  limits, two-sided warehouse fallback and wakeups. Verify AC1–AC3, AC6,
  AC8–AC10, AC12–AC15, AC19, AC28 and AC32 before enabling construction delivery.

An accepted shipment owns one product and its receiving reservation. The
departure uses the existing producer cooldown and holds both registrations
until handover. Reopen restores the paid schedule, both endpoint lifetimes and
the exact cooldown. Regional observation publishes the stored route and ends
it when the ledger retires the cargo.

The authority compares direct shipments and rechecks stock, demand and local
food before committing. Warehouse freight waits for the applicable direct
comparison, including when a producer becomes ready at the exact cooldown
deadline. The receiving bench holds the food turn and can show a representative
shortage at the sending bench. Food changes wake local producers through
bounded work instead of retaining watches for each route.

Run `zig build test-world-service -Dtest-filter='direct workbench'` for the
log-to-pallet chain, mixed reservations, competing suppliers, short-budget
fallback, shared departure deadlines, stopped arrivals and save recovery.
`zig build test-warehouse test-quarry-observation` covers the saved cargo and
middle-of-route observation.

### Phase 3 — Construction and mixed recipients

- [x] T5: Add site candidates to the same producer rotation, apply the site
  radius and claim real cells and slots alongside warehouse builders.
  Verify cell selection and supplier priority under AC37–AC39.
- [x] T6: Implement paid direct installation, support-loss return or discard,
  durable recovery and regional outcomes. Exercise AC4–AC5, AC7, AC11,
  AC16–AC18, AC20–AC26 and AC33–AC35 with both source kinds as applicable.

The construction scheduler selects the next ready cell and retains that
selection while direct matching runs. A site participates once in the
producer's rotation, alongside bench input requests. Parked demand is
indexed by site and material using the original rotated bounds. Output,
departure, food and support changes wake affected work.

Bench builders claim the same target and slots as warehouse builders and
pay travel and mounting food at dispatch. Reopen restores the paid schedule,
claim and producer obligation. The completion check can defer for missing
support data. A cancellation returns one product to the original bench
when there is room, or retires the unit as discarded. The regional job
records the actual source and terminal outcome.

`zig build test-world-service -Dtest-filter='direct construction'` covers
site order in one-examination passes, shared producer rotation, food payment,
player and warehouse contention, cancellation, and save recovery.
`zig build test-direct-workbench test-construction-scheduler test-warehouse
test-regional-observation` covers the component paths.

### Phase 4 — Feedback and validation

- [x] T7: Show both base ranges in the English workbench dialog and check
  shortage details, dismissal and stale replies for both new routes.
- [x] T8: Run and document the workload matrix. Update the workbench,
  construction, food and persistence references to match the shipped rules.
- [x] T-val: Verify AC1–AC39, including small-budget and idle regressions.
  Run relevant application, world-service, scheduler, persistence, regional
  observation and GPU tests. Record results, skipped coverage and limitations.

The workbench menu shows both base ranges. Sending benches and receiving
benches or sites can inspect the food cost of an eligible route and available
food at the source. Delayed replies from a dismissed dialog are ignored. The
scripted app checks cover Mouse2, Escape, and the workbench glyphs at 100% and
200% DPI. [Acceptance evidence](../../docs/validation/direct-workbench-deliveries.md)

`zig build bench-direct-workload -Doptimize=ReleaseFast` runs the headless
20 + 20, 100 + 100 and 500 + 500 bench workloads, including warehouse-only
baselines and runs with observation attached or detached. All 18 controlled
replenishment cuts drained runnable work. One observed 500-pair competing
follow-up reached the 12 s wall-clock limit after 32 world seconds. A repeat
with a longer limit completed all 40 world seconds in 11.87 s. Live samples
showed variation in when the first direct plank deliveries left.
[Workload measurements](../../docs/validation/direct-delivery-workloads.md)

The acceptance record maps all 39 criteria to automated checks and records
the combined Debug, application build and headless GPU results.
[Validation results](../../docs/validation/direct-workbench-deliveries.md#test-runs)
