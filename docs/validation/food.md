# Food acceptance evidence

The final normal build completed all 50 steps. The latest broad CPU run completed
all 118 steps with 10,920 tests passed and 34 skipped. An earlier run reported
11,084 passed and 34 skipped. Reported test totals vary with cache reuse.

The final food-filtered application, authority, payment and warehouse haul run
passed all 279 tests. An earlier food-filtered application run passed all 111
tests. The headless GPU suite passed 144 with two skipped. The ReleaseSafe
workload and freight check completed all 44 build steps. The application tests
drive the game's input, dialog, replica and render-preparation code. Interactive
live play remains unverified.

```sh
zig build -j5
zig build test test-food test-gatherers test-app test-warehouse test-warehouse-client test-packed-geometry \
  test-world-service test-persistence test-regional-observation test-quarry-supply test-quarry-scheduler \
  test-construction-scheduler test-warehouse-haul-scheduler test-food-payment test-food-freight \
  test-construction-client test-construction-geometry -j6
zig build test-app test-world-service test-food-payment test-warehouse-haul-scheduler -Dtest-filter=food -j5
zig build test-app -Dtest-filter=food
zig build test-gpu
zig build test-food-workload test-food-freight -Doptimize=ReleaseSafe -j3 --summary all
zig build test-world-service test-food-payment test-construction-scheduler test-warehouse-haul-scheduler -Dtest-filter=food -j3
zig build test-world-service -Dtest-filter='gatherer stopped basket' -j3
```

The table maps the [food acceptance criteria](../../specs/features/food.md#acceptance-criteria)
to the assertions and fixtures that exercise them. Linked files contain the named
tests or the tests with the described setup. Separate fixtures are identified
where they verify different parts of the same scenario.

| Criterion | Evidence |
| --- | --- |
| AC1 | Hand crafting checks recipes at the exact fractional deadline. The workbench catalog checks the manual and NPC basket timings, one basket output and the NPC fee. [World service](../../src/voxel_app/world_data_service.zig) · [Workbench catalog](../../src/voxel_app/workbench_production.zig) |
| AC2 | Public basket placement starts empty and enabled, then protects the basket and its floor. Construction handback registers both baskets once using held lifetime slots. Fixture support checks reject load on a basket. [World service](../../src/voxel_app/world_data_service.zig) · [Support rules](../../src/voxel_app/block_rules.zig) |
| AC3 | `food freight resumes a paid basket departure and gates unregister across reopen` submits the public unregister command before and after reopening with an outstanding trip. It rejects both attempts, succeeds after handover, and reopens the ordinary basket with no registration or food. [World service](../../src/voxel_app/world_data_service.zig) |
| AC4 | `gatherer rounds the entire climate-weighted cycle once` checks 60, 120, stalled and 79 seconds. [Gatherer tests](../../src/voxel_app/gatherer_state.zig) |
| AC5 | The climate row oracle checks direct cell classification, including water at its climate's rate. The rate test checks the 0.375 share. The overlap test uses different elevations and checks immediate competition release on Stop. [Gatherer tests](../../src/voxel_app/gatherer_state.zig) |
| AC6 | `gatherers preserve overlap progress across the seam and elevations` checks 50% preserved progress and 60 seconds left after a second basket registers. [Gatherer tests](../../src/voxel_app/gatherer_state.zig) |
| AC7 | `gatherer freezes stopped progress and decays only after the stop boundary` takes 1,000 with progress intact and verifies that a 250-unit remainder is replaced by 1,000 at the next harvest. [Gatherer tests](../../src/voxel_app/gatherer_state.zig) |
| AC8 | A normal-warehouse trip with 499 units is blocked before and at 80%. With 500 units it retries one nanosecond before 80% and admits 482 delivered at the exact threshold. The stopped-basket scheduler test exercises export with collection stopped. [Freight tests](../../src/voxel_app/food_freight.zig) |
| AC9 | The stopped progress test checks two stopped ticks deducting 100, and resuming at the same fraction. The public harvest test also verifies protected food through enabled time and decay immediately after Stop. [Gatherer tests](../../src/voxel_app/gatherer_state.zig) · [World service](../../src/voxel_app/world_data_service.zig) |
| AC10 | `food crate transfers settle exact boundaries and reconcile stale requests and saves` exercises quantity 51 through placement at the boundary, one unit surviving, then expiry. [World service](../../src/voxel_app/world_data_service.zig) |
| AC11 | A quarry waiting beside a 1,000-unit crate sees zero available while it is held and after placement. Placing a basket above the crate fails for incompatible support, quarry designation rejects the crate as unsupported material, and the blueprint compiler rejects the contents. [Headless service scenario](../../src/voxel_app/food_workload_benchmark.zig) |
| AC12 | The food arithmetic test checks seven full crates and a 500-unit remainder from 7,500, then 7,100 on the next tick. Packed-geometry tests confirm crate layout and repacking. [Food accounting](../../src/voxel_app/food.zig) · [Packed geometry](../../src/voxel_app/packed_geometry.zig) |
| AC13 | The warehouse oracle checks one tick for every supported balance, including 1,000 and 1,001, and every subsequent tick up to extinction of the maximum balance. [Food accounting](../../src/voxel_app/food.zig) |
| AC14 | The demand test compares projected 3,500 and 3,501 and checks room for 900. The reservation test exercises admission above target and survival through active-capacity reduction. [Food accounting](../../src/voxel_app/food.zig) · [Warehouse state](../../src/voxel_app/warehouse_state.zig) |
| AC15 | The basket retry test stops its receiver and reduces active pallets to zero, then settles the accepted arrival and later spoilage once. Separate tests confirm stopped local supply and dispatch exclusion. [World service](../../src/voxel_app/world_data_service.zig) · [Payment planner](../../src/voxel_app/food_payment.zig) · [Freight tests](../../src/voxel_app/food_freight.zig) |
| AC16 | `food coverage includes seam corners at sixty metres and clips finite axes` checks inclusive 60 m gaps in all axes, including Z. [Coverage tests](../../src/voxel_app/food_coverage.zig) |
| AC17 | Signed tariff tests check a level 20 m trip and both 5 m height changes. Quarry wait inspection shows the real 70-unit extraction start, and construction pickup tests check signed travel at the sending warehouse. [Food accounting](../../src/voxel_app/food.zig) · [World service](../../src/voxel_app/world_data_service.zig) · [Supply geometry](../../src/voxel_app/supply_geometry.zig) |
| AC18 | The real-batch test rejects the 199-unit start without changing stock or ingredients. It then debits the warehouse, nearby basket and farther basket in order and leaves 50. The planner verifies stopped warehouse and basket participation and a zero-debit rejected plan. [World service](../../src/voxel_app/world_data_service.zig) · [Payment planner](../../src/voxel_app/food_payment.zig) |
| AC19 | The manual concrete fixture uses all inputs and no food at 199, finishes after 60 seconds and rejects a duplicate start. The NPC fixture charges 200 and completes after 180 seconds. Workbench production tests keep accepted batches through Stop. [World service](../../src/voxel_app/world_data_service.zig) · [Workbench tests](../../src/voxel_app/workbench_production.zig) |
| AC20 | The mixed authority fixture starts one quarry job, then construction and bench work, before a second quarry start. The clay workload starts multiple jobs per uncontended quarry in one cut. [World service](../../src/voxel_app/world_data_service.zig) · [Workload measurements](../food-workloads.md) |
| AC21 | The same mixed fixture starts the cheaper bench first when the older quarry cannot pay, then gives the quarry the first new turn after harvest. [World service](../../src/voxel_app/world_data_service.zig) |
| AC22 | `food shipment admission conserves units for full and partial outside payment` checks 850 delivered with outside payment and 450 from the load, with the requester-only threshold. [Food accounting](../../src/voxel_app/food.zig) |
| AC23 | The shipment threshold test rejects normal equality, admits requesting equality and rejects one unit delivered for 999. [Food accounting](../../src/voxel_app/food.zig) |
| AC24 | The payment planner spends the 100 outside a set-aside crate, then 100 from cargo, leaves zero at origin and projects 850 at 50 seconds. [Payment planner](../../src/voxel_app/food_payment.zig) |
| AC25 | The normal fill test rejects the 2,400/1,700 overshoot and accepts a shrinking gap with above-target stock. The favorable 3,200/1,600 example follows the same absolute-gap comparison. [Freight tests](../../src/voxel_app/food_freight.zig) |
| AC26 | The 50-second basket trip evaluated at 10 s fails with its 550 stock intact, retries at 30 s and projects 300 edible units. The service integration independently verifies dispatch on the queued wake. [Freight tests](../../src/voxel_app/food_freight.zig) · [World service](../../src/voxel_app/world_data_service.zig) |
| AC27 | The normal pair arrives on the 30 s boundary and is processed at 60 s. The codec fixture reloads fields at one cut and separates transit from storage decay. The workload compares scheduled and 41-second-late service replay after reopen. [World service](../../src/voxel_app/world_data_service.zig) · [Food codec](../../src/voxel_app/persistence/food.zig) · [Workload measurements](../food-workloads.md) |
| AC28 | A successful payment fences a stale duplicate plan. The authority quarry test replays a paid start, saves and reopens it, then hands over once. [Payment planner](../../src/voxel_app/food_payment.zig) · [World service](../../src/voxel_app/world_data_service.zig) |
| AC29 | `regional food freight stays visible from the middle and projects fill through scheduled arrival` exercises distant endpoints. The app verifies in-flight fill change at a boundary. The save workload completes all deliveries without observers. [Regional observation](../../src/voxel_app/regional_job_client.zig) · [App tests](../../src/voxel_app/main.zig) · [Workload measurements](../food-workloads.md) |
| AC30 | Real Mouse2 and Escape paths build and remove the overlay for stopped sources. The warehouse test crosses the seam, checks clipping, and removes the frame on lost target or retirement. Separate rail tests check full-width wrapping and end caps. [App tests](../../src/voxel_app/main.zig) · [Frame tests](../../src/engine/blueprint_renderer.zig) |
| AC31 | Quarry inspection returns 30 mining, 40 delivery, 70 required and 55 nearby, then clears on payment. The ImGui fixture checks those rendered labels and drops stale replies. [World service](../../src/voxel_app/world_data_service.zig) · [App tests](../../src/voxel_app/main.zig) |
| AC32 | A stopped basket 62 m from the sender's center and 60 m from its warehouse body pays the full outgoing tariff. The same route preserves its 1,000-unit departing cargo with 25, one or zero active pallets. Moving the tested point one metre farther puts it outside coverage. [Freight tests](../../src/voxel_app/food_freight.zig) |
| AC33 | `food crate expiry recognizes a workbench with no clients after opening its cold terrain` starts with an obstructed aisle. Related expiry tests cover cold reads, retries, clearing claims and recognition across chunk edges. [World service](../../src/voxel_app/world_data_service.zig) |
| AC34 | The freight test verifies a zero-active normal can drain without becoming a relay and rejects delivery to a zero-active receiver. Warehouse accounting retains stock for local payment with no active pallets. [Freight tests](../../src/voxel_app/food_freight.zig) · [Warehouse state](../../src/voxel_app/warehouse_state.zig) |
| AC35 | `food mixed save restores the hand, harvest, freight, and paid construction at the same cut` compares the 575-unit hand crate, half-complete harvest, 922 units in transit with 872 reserved, and the paid construction job at 138 s before and after reopening. It also compares deadlines, the target claim, material refund room and the payer balance. [World service](../../src/voxel_app/world_data_service.zig) |
| AC36 | `gatherer stopped basket refuses the return of its 650-unit crate` takes the full balance and attempts to place the held crate back into the basket after a decay boundary. The basket remains empty at the same progress and the player keeps the surviving 600 units. [World service](../../src/voxel_app/world_data_service.zig) |
| AC37 | The two-warehouse planner fixture charges 550, leaves 550 in the second warehouse and leaves the closer 1,000-unit basket untouched. It tests equal warehouse distance with a stable identity tie, with one warehouse stopped. [Payment planner](../../src/voxel_app/food_payment.zig) |
| AC38 | The 4×4-chunk corner fixture deduplicates all 16 columns across wrap and clipping and uses a 60-second cycle. [Gatherer tests](../../src/voxel_app/gatherer_state.zig) |
| AC39 | The authority deposit test rejects 800 units into a warehouse at 5,700 and preserves both balances and the inventory revision. The app independently tests prediction of full-crate rejection. [World service](../../src/voxel_app/world_data_service.zig) · [App tests](../../src/voxel_app/main.zig) |
| AC40 | The manual warehouse replay test combines 1,000 and 300 and makes a 1,000-unit withdrawal while leaving 300. [World service](../../src/voxel_app/world_data_service.zig) |
| AC41 | `food freight and other work share the oldest feasible food turn` checks a ready production job winning against a later food trip. [World service](../../src/voxel_app/world_data_service.zig) |
| AC42 | The wrapped center radius test checks both squared distances in half-cell coordinates, exact 100 m inclusion with synthetic centers, and side-cell selection and tariff. [Freight tests](../../src/voxel_app/food_freight.zig) |
| AC43 | The normal pair authority test waits from 19 s to 20 s, promises 950 at 30 s, leaves 1,260 at the sender and commits the late handover in time order. [World service](../../src/voxel_app/world_data_service.zig) |
| AC44 | Public management tests reject mining and quarry overlap while stopped, then recover the empty basket after unregister and reopen. The player extraction duration is 3 s. A separate headless scenario unregisters and designates the basket, acquires payment at 60 s, starts hauling at 69 s and hands over one empty basket at 79 s. [World service](../../src/voxel_app/world_data_service.zig) · [Extraction timing](../../src/voxel_app/extraction_timing.zig) · [Headless service scenario](../../src/voxel_app/food_workload_benchmark.zig) |
| AC45 | `local worker food honors the first site's material turn unless only the older site can pay` gives two construction sites one block and opposing material and food turns. The first site gets it when both can pay. The older site gets it when only its delivery is affordable. Both cases debit once and retain one refund reservation. [World service](../../src/voxel_app/world_data_service.zig) |
| AC46 | The requesting-payer freight evaluator runs the 60 m vertical trip with 600 paid, rejects contributions of 600 and 400, then projects 400 delivered after accepting a 399-unit receiver payment. The arithmetic test independently checks conservation for all three cases. [Freight tests](../../src/voxel_app/food_freight.zig) · [Food accounting](../../src/voxel_app/food.zig) |

The offscreen GPU food case checks fill visibility through crate walls and top,
basket fill, cargo depth and shadows. It reads back the wood and contents of a
placed basket and a held food crate at −1 and +1 EV, verifies the expected
exposure gain on the fill, and checks tone mapping and depth at both exposures.
The CPU rendering and scripted application
tests also check hand units and packed and flying fill transitions. [GPU tests](../../src/engine/world_shader_tests.zig)

Timed results use controlled world time on an Apple M4 Max. The report records
idle versus active work, overlap, simultaneous quarry starts, blocked routes,
publication, capture and late completion. Its recipe and travel budgets are
separate from measured throughput. A live bootstrap playthrough, sustained
mixed-economy throughput at 1× on the reference PC and the 100,000-task target
remain unverified. [Workload measurements](../food-workloads.md)
