# Direct workbench delivery validation

The [feature specification](../../specs/features/direct-workbench-deliveries.md)
defines AC1–AC39. Authority tests inspect committed jobs, live cargo, debit and
reservation state. Geometry and scheduler fixtures isolate the range boundaries
and one-examination behavior. App and regional tests cover the dialogs and the
observer's view of accepted cargo.

| Criteria | Evidence |
| --- | --- |
| AC1 | `direct workbench freight turns a real log batch into four pallets without a material warehouse` starts a paid log batch, delivers its plank, and waits for arrival before starting the recipient's four-pallet batch. The only warehouse holds food. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC2, AC3 | `direct workbench reach includes 30 by 40 across the seam in every orientation` checks every pair of orientations, rejects the extra metre of vertical separation, and checks an out-of-range case whose handover points are less than 50 m apart. [Geometry](../../src/voxel_app/direct_workbench_geometry.zig) |
| AC4, AC5 | `direct site reach uses the original rotated box unwrapped across X` checks the exact 63 m and 64 m synthetic center distances for a 6×8×24 m box. It gives the near and far corner routes the same whole-box result and checks the far corner's 46 s haul. The geometry fixture uses the original bounds throughout. [Geometry](../../src/voxel_app/direct_workbench_geometry.zig) |
| AC6, AC8 | `direct workbench freight holds warehouse fallback until a local comparison settles` checks the 40 m direct and 5 m warehouse hauls at equal elevation. Ready direct freight wins. When the sender is stopped, cooling, empty or underfunded, the warehouse can start without advancing world time. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC7, AC33 | `direct construction and bench inputs share the producer turn across materials and empty output` sends a basket to the site ahead of a warehouse-bound plank. The pallet maker gets the next plank ahead of the site, both with a leftover plank and with a fresh batch after output empties. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC9 | `direct workbench freight leaves a losing request open for warehouse stock and shares the departure deadline` commits one direct and one warehouse job before the clock advances, even though a second plank remains at the sender. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC10, AC14 | `direct workbench freight offers a losing producer another consumer with single-step discovery` gives the earlier arrival the contested input and dispatches the other source to the second bench. An in-flight promise prevents a duplicate order until arrival and batch consumption open the next request. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC11 | `direct construction takes one turn per site while a bench keeps requesting` observes four departures alternating bench, site, bench, site. The site starts with eight matching cells, and its two turns claim different cells. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC12 | `direct workbench freight paces another ready input and warehouse while the first trip is flying` checks dispatch at 0 ms, remaining bench demand and zero new starts at 999 ms, then a second direct start at 1,000 ms while the first cargo is still live. The losing-request case also checks a warehouse-bound departure at exactly 1,000 ms. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC13, AC19 | `direct workbench freight combines warehouse promises and settles at stopped endpoints exactly once` keeps the third crushed stone promise, reserves only the missing cement from the bench, and blocks recipe change and unregister until settlement. Handover and replay leave one cement, three crushed stone and no batch at the stopped receiver. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC15 | `direct workbench freight settles coincident handovers without food and retains the departure interval` delivers at the dispatch time with zero food and a 1,000 ms cooldown. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC16–AC18 | `direct construction pays the full 110 food at the sender before claiming the cell` checks 109 available against 90 delivery plus 20 installation, with stock, claims, cooldown, next job ID and source rotation intact. One more food allows the 18 s schedule and advances the turn. The same cell rejects a warehouse builder and a player, who keeps the carried plank. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC20–AC22, AC34 | `direct construction resolves support loss once using the original bench and live output room` compares a stopped sender with space, a full output, a forced replacement and a forced replacement with valid support. It checks one return, one discard or one installation as appropriate, replay, claim release, food and the replacement's sentinel stock. Restored support lets the original pending target claim a new shipment. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC23, AC35 | `direct workbench construction and input cargo reopen with original deadlines and discard an overdue full-buffer return` injects an unreadable support chunk at the installation deadline. The claim and original cargo schedule remain parked while a paid batch fills all four output slots. After reopen, confirmed support loss releases the slot and discards the carried block. A later save/reopen and replay preserve retirement, stock and the original food debit. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC24 | `construction job missing support instantly refunds reserved physical room after Stop and active shrink` retains warehouse refund capacity and returns the one block after support loss. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC25 | The mixed direct recovery test above also reopens a mounting builder alongside a still-traveling input on the success branch. It checks both schedules, the claimed cell and input promise, two outstanding sender obligations, one cooldown and unchanged paid balances. `direct workbench freight restores stopped endpoints exact cooldown and paid cargo` also checks a sub-millisecond cooldown across reopen. Codec tests cover route versions and coexistence with warehouse cargo. [Authority](../../src/voxel_app/world_data_service.zig) · [Delivery codec](../../src/voxel_app/persistence/warehouses.zig) · [Storage](../../src/voxel_app/persistence/storage.zig) |
| AC26 | `regional direct workbench cargo appears to a middle-only observer and retires once` and `regional direct workbench construction shows mounting and explicit outcomes away from both endpoints` check baseline joins during travel, mounting, and one authoritative terminal publication. The construction fixture checks installation, return and discard. `cargo render shows direct workbench cargo across the wrapped world seam` checks client render preparation. [Regional replica](../../src/voxel_app/regional_job_client.zig) · [App](../../src/voxel_app/main.zig) |
| AC27 | `direct workbench food wait dialog shows base ranges and ignores dismissed replies` scripts Mouse2 and Escape, checks both English labels and existing controls in the rendered glyphs at 100% and 200% DPI, and checks zero blueprint overlay instances. [App](../../src/voxel_app/main.zig) |
| AC28 | `direct workbench freight holds warehouse fallback until a local comparison settles` runs warehouse discovery first in one-examination passes. `direct workbench freight guards both warehouse legs at the exact departure deadline` repeats this at 1,000 ms with both inbound warehouse supply and outbound storage eligible. Neither warehouse leg takes the direct shipment. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC29 | `direct workbench food shortage is local and parks until a relevant input or payer changes` advances the parked route past 1,000 ms without making discovery runnable. The dense scheduler fixture advances to 90 s while unfunded and stays idle. The workload's idle interval checks that the examination counters do not increase. [Authority](../../src/voxel_app/world_data_service.zig) · [Scheduler](../../src/voxel_app/direct_workbench_scheduler.zig) · [Workloads](direct-delivery-workloads.md) |
| AC30 | The sender and recipient show the cost of a pending route at the actual payment location. Tests cover refresh on food, material, lifecycle and support changes. [Food wait tests](#food-wait-tests) |
| AC31 | `direct workbench scheduler bounds a dense payment wake and advances a distant comparison` keeps changing a local input while a distant route starts in one-step scheduling. The workload tracks both a previously paid distant handover and a newly enabled distant departure during local replenishment. [Scheduler](../../src/voxel_app/direct_workbench_scheduler.zig) · [Workloads](direct-delivery-workloads.md) |
| AC32 | `direct workbench freight reopens a failed funded comparison before warehouse fallback` spends the faster bench's separate food supply on an older batch after the comparison begins. With one examination per pass the slower direct offer still wins. The faster bench retains its stock, cooldown and rotation and the warehouse keeps its block. [Authority](../../src/voxel_app/world_data_service.zig) |
| AC36 | The dense payment-wake fixture holds many mutually reachable producers and consumers, coalesces simultaneous payer updates, and resumes across bounded steps. It visits each local producer once. The authority shortage fixture checks that it retains no route location in the general food-watch index. The workload reports payer references, retained watch rows and queued work under simultaneous replenishment. [Scheduler](../../src/voxel_app/direct_workbench_scheduler.zig) · [Authority](../../src/voxel_app/world_data_service.zig) · [Workloads](direct-delivery-workloads.md) |
| AC37–AC39 | `direct construction keeps site order across suppliers and prefers a bench for the same cell` runs same-cell, stone-first, plank-first and two-slot scenarios, with either supplier discovered first and one examination per pass. It checks the exact winning cell and supplier, then equal dispatch times for the two distinct targets when both slots are free. [Authority](../../src/voxel_app/world_data_service.zig) |

The save fixture deliberately reports a `ChecksumMismatch` warning while support
is unavailable. The recovery assertions verify that the job remains live until
the authority can decide whether to install or discard it.

The scheduler regressions keep a verified matching across clock cuts and an
unmatched warehouse withdrawal. They also check that another food debit or a
local Stop reopens affected choices. The warehouse freight verifier remains
available for other suppliers while verified routes await a food turn.
[Scheduler](../../src/voxel_app/direct_workbench_scheduler.zig) · [Authority](../../src/voxel_app/world_data_service.zig)

## Food wait tests

- `direct workbench food shortage is local and parks until a relevant input or payer changes` checks that both the sender and receiver see the actual haul cost and nearby supply, then clears both waits on a manual ingredient deposit, sender Stop or replenishment. [Authority](../../src/voxel_app/world_data_service.zig)
- `direct workbench food inspection reports both producers waiting for one input` checks distinct producer costs alongside the receiver's representative wait. After replenishment one producer can fund the trip while the other still has a shortfall. Acceptance clears the remaining wait. [Authority](../../src/voxel_app/world_data_service.zig)
- `direct workbench food inspection skips a filled recipient and a missing product` checks that the sender skips a filled recipient and clears its wait when output empties. [Authority](../../src/voxel_app/world_data_service.zig)
- `direct construction food inspection retains both producers for different cells of one site` checks that support loss and recovery clear and restore each affected producer's wait. When the cell representing the site's displayed shortage loses support, the site switches to the remaining producer's shortage. [Authority](../../src/voxel_app/world_data_service.zig)
- `direct construction pays the full 110 food at the sender before claiming the cell` also gives two plank producers different costs and food balances for the same cell. Stopping the producer shown by the site switches the site to the other shortage. After enabling the first producer again, manually taking its plank while leaving a basket in output triggers the same switch. Restocking that plank restores the original shortage, and funding the shipment clears the alternate wait after the claim. [Authority](../../src/voxel_app/world_data_service.zig)
- `direct workbench harvest at the next clock cut reopens the faster supplier before fallback` uses newly available basket food before its wake is published and lets the faster trip win. [Authority](../../src/voxel_app/world_data_service.zig)
- `direct workbench food wait dialog shows base ranges and ignores dismissed replies` and `food wait UI ignores an earlier inspection and draws current construction and quarry costs` check refresh, dismissal and stale replies. [App](../../src/voxel_app/main.zig)

## Test runs

```sh
zig build test test-direct-workbench test-app test-world-service test-persistence \
  test-regional-observation test-warehouse test-warehouse-client \
  test-warehouse-haul-scheduler test-construction-scheduler test-construction-client \
  test-construction-geometry test-packed-geometry test-food-payment test-food-freight \
  test-quarry-supply test-quarry-scheduler -j6 --summary all
```

| Run | Result |
| --- | --- |
| `zig build test-world-service -Dtest-filter='direct '` | 61 passed in Debug, including imported tests. |
| `zig build test-app test-world-service -Dtest-filter='direct construction'` | 41 passed, including the latest site food-wait assertions. |
| Combined Debug command above | 119/119 build steps succeeded. 11,752 tests passed and 35 skipped across targets, including imports shared by several targets. The app target passed 1,739 with six skips. The world-service target passed 1,473 with six skips. |
| `zig build` | 50 build and install steps succeeded. |
| `zig build test-gpu` | 73 passed in the headless Dawn suite, covering both compiled wrapping modes. |
| `zig build bench-direct-workload -Doptimize=ReleaseFast` | 10 passed, including the workload matrix. All 18 controlled replenishment cuts drained. One follow-up reached the wall-clock limit. |

The Debug test totals include build-conditional skips, including tests gated on
ReleaseFast or benchmark options and checks for specific build configurations.
The scripted UI checks exercise the app's input handlers and rendered ImGui
glyphs. Hands-on testing in a game window remains unverified. The headless
workload measures bench-to-bench logistics with and without warehouse
competition. The construction and save/reopen evidence comes from the
authority tests. [Workload measurements](direct-delivery-workloads.md)

At 500 pairs with competing warehouses, the detached replenishment cut
drained in 3.73 s with 483 direct starts. The observed 40-world-second
follow-up hit the 12 s wall-clock limit at 32 world seconds. An independent
repeat with a longer limit completed all 40 world seconds in 11.87 s and
published 296.75 MB from workbench snapshots and regional jobs.
[Final controlled cuts](direct-delivery-workloads.md#final-controlled-cuts)

The final six-second live sample admitted 316 direct plank trips and drained
its runnable work. An earlier six-second sample still had runnable work and
all 167 direct shipments carried cement. In an earlier independent 30-second
run, the fixture recorded 799 direct starts, including 632 plank trips, and
drained its runnable work. Each timing comes from a single run on an Apple M4
Max. [Live-clock samples](direct-delivery-workloads.md#final-live-clock-samples) ·
[Longer competing run](direct-delivery-workloads.md#longer-competing-run)
