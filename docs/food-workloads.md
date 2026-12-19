# Food workload measurements

## Reproduce

Run the opt-in target with Zig 0.17.1. It opens a disposable save for the persistence case and uses the real world-data executor with a controlled clock. It needs no window, assets or existing save.

```sh
zig build bench-food-workload -Doptimize=ReleaseFast -j3 --summary all
```

The fixtures use a temperate flat world with 512 × 512 × 4 chunks. Basket and clay placement go through the ordinary edit queue. The setup installs warehouse stock and expiry entries on the service thread. The clay and retry fixtures lay physical pallets. The clay receivers use ordinary recognition and the clay quarries use ordinary certification. Per-lane stock and the geometry make the workloads reproducible. Session IDs are assigned by the service.

The timer measures elapsed wall time and process CPU through a quiescent executor cut. The process includes the caller, service and any save workers. The benchmark reports its own probe wakeups separately from food deadlines and scheduler examinations. A probe is a mailbox round trip and the caller may sample several times while the executor drains a burst. It therefore affects both timing and the exact number of observed packages. Timings exclude fixture setup unless the row measures placement. The active and idle rows use the same controlled clock mode.

Tracked memory is the requested live and peak allocation size charged to the fixture, including service baseline, container capacity and tracked persistence working buffers. It excludes thread stacks and allocator metadata. Peak is cumulative within one fixture, so the save and reopen cases retain the peak from earlier phases. Publication bytes count food-related owned payloads and regional job updates delivered to the stated observers. Initial subscriptions, terrain snapshots and unrelated engine payloads are excluded from each measured window.

## Workloads

- The idle comparison advances every 30-second boundary before 6,000 units would expire. The stocked world has 1,024 stopped one-pallet warehouses spread 128 m apart and one subscribed warehouse panel. The empty world has no food objects. The next boundary expires all stocked warehouses together.
- All 256 dense baskets share 49 temperate columns. Four edit batches create them in one chunk. Each cycle takes 15,360 world seconds. The harvest cut publishes to one chunk observer.
- Each permanently blocked providing warehouse has 1,000 units and a set of requesting warehouses more than 2 km away. Even a full crate with all travel paid externally expires en route. The clock advances another 19 boundaries before origin stock expires.
- The normal-pair case uses a 20 m level leg and balances of 2,300 and 1,300. A departure at 19 s would widen the gap from 1,000 to 1,040 units. At 20 s the arrival crosses the 30 s boundary, so the 40-unit tariff and 950-unit arrival narrow the projected gap to 990. The recipient holds 2,000 projected units at 60 s after both the arrival and the next stored tick.
- Sixteen isolated 5 × 5 clay quarries have five extraction places each, a five-pallet clay receiver and 1,000 local food units. The clock services the first three admission windows at 0, 4.5 and 9 s. Each trip pays the real cost from its cell. The mixed quarry, workbench and construction order is covered separately by the service regression `local worker food gives an older quarry its turn after a cheaper bench, then yields to a waiting site and bench`.
- Sixty-four basket lanes offer 550 units to normal food warehouses. A second basket in each lane shares the gathering columns. At 227 s a 49 s trip crosses two boundaries and fails the majority test. At 240 s the same journey crosses one boundary and starts. The 196-unit tariff leaves 354 in transit and each warehouse reserves 304. One observer joins a middle-route chunk and one warehouse panel.
- The service durably captures all 64 paid trips at 240 s, then opens that cut twice. The first replay processes harvests and the 289 s arrivals at their scheduled times. The second advances straight to 330 s, 41 seconds after the arrivals were due. Both end at the same world time, with all reservations cleared and the same projected warehouse balances. Both run without observers.

## Results

Apple M4 Max, 12 performance and 4 efficiency cores, 64 GB, arm64 macOS 26.7.3, ReleaseFast. Timings and probe counts are medians of three consecutive invocations of the built test binary. The build target and all three invocations passed 10 tests. The fixture tests exercised the normal service at discrete world times. Sustained 1× throughput, mixed-economy production rate tolerances and capacity at the 100,000-task design target remain unmeasured. [Design principles](../DESIGN_PRINCIPLES.md#make-scale-measurable-from-the-first-simulation-prototype)

| Measured phase | Wall ms | Process CPU ms | Peak tracked bytes | Probe wakes | Freight examinations | Published bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 47 quiet boundaries, empty world | 0.295 | 0.313 | 13,052,944 | 47 | 0 | 0 |
| 47 quiet boundaries, 1,024 stocked warehouses | 0.270 | 0.281 | 14,280,944 | 47 | 0 | 0 |
| Expire all 1,024 warehouses | 2.004 | 2.492 | 14,434,648 | 256 | 97,408 | 224 |
| Place 256 dense baskets | 8.959 | 8.965 | 15,898,280 | 0 | | 0 |
| Harvest all 256 dense baskets | 0.222 | 0.235 | 15,898,280 | 2 | 512 | 37,008 |
| Rule out permanently blocked freight | 0.079 | 0.096 | 13,201,528 | 9 | 2,160 | 0 |
| 19 later boundaries with blocked origins | 0.123 | 0.131 | 13,201,528 | 19 | 0 | 0 |
| Normal pair retry, start and late handover | 0.061 | 0.069 | 13,064,720 | 4 | 105 | 0 |
| Clay quarry admissions and extraction through 9 s | 1.958 | 2.368 | 16,228,542 | 187 | 0 | 0 |
| Dispatch 64 previously blocked basket trips | 5.815 | 7.140 | 18,984,413 | 513 | 120,510 | 728 |
| First store open and service restore | 57.862 | 31.750 | 19,091,459 | 0 | | 0 |
| Scheduled handover replay through 330 s | 6.940 | 8.515 | 19,091,459 | 584 | 159,230 | 0 |
| Second store open and service restore | 35.767 | 15.753 | 19,091,459 | 0 | | 0 |
| 41 s late handover replay through 330 s | 6.639 | 8.282 | 19,091,459 | 586 | 159,942 | 0 |

- The 256 harvests created 256,000 units. The observed chunk received 256 gatherer records and one regional update. The harvest did no delivery or spoilage work. The stopped warehouse expiry sent one observed warehouse snapshot.
- Permanently blocked origins took zero full payment previews and retained zero retry deadlines. The normal pair had eight previews and one accepted shipment. The basket burst woke 64 due origins and took 1,699 previews to accept 64 trips. Its observer got one warehouse snapshot and two regional updates. The 120,510 burst examinations also include discovery of alternative normal warehouse lanes around each changed stock and reservation.
- The clay quarries started 80 jobs at time zero and 224 by 9 s. At 9 s they had completed 160 extractions and still had 224 paid deliveries live. Actual haul times ranged from 9 to 11 s. Mining and travel consumed 15,744 units and left 256 across 16 waiting quarries.
- The synchronous save capture took 0.069 ms wall and 0.070 ms executor CPU. From capture start to durable WAL acknowledgement took 9.009 ms wall. The warehouse and task image occupied 12,853 bytes, alongside 128 terrain sources. Capture reserved 33,689,675 bytes of working capacity and the measured output peak was 33,263 bytes.
- Both restored cuts retained the 64 paid departures, 22,656 departing units and 19,456 promised units. Each replay handed over all 64 loads, scheduled no additional trips through 330 s and retained zero reservations. The second open followed the first replay on the same save and may benefit from warm filesystem caches. Restore timings include store open and index rebuild.

## Idle readiness and synchronized expiry

Warehouse readiness checks the first expiry in an indexed deadline heap. Stock between meaningful events keeps its original decay anchor. Gatherer and freight readiness also sample indexed deadlines and retained queues. The 47 quiet boundary advances leave the warehouses' authoritative revisions and freight counters unchanged in both worlds. The subscribed warehouse receives no food update before expiry. A read can project remaining stock from the original anchor. [Service deadline processing](../src/voxel_app/world_data_service.zig) · [Food projections](../src/voxel_app/food.zig) · [Freight readiness](../src/voxel_app/food_freight.zig)

A preliminary run queued both 5 km destination discovery and 128 m payer discovery for each stopped warehouse at expiry. Destination discovery visited nearby topology before filtering stopped or requesting entries, producing 536,192 scheduler examinations for 1,024 expiries. The batch cost 7.496 ms wall and 10.364 ms process CPU in that run. The stopped expiry now retains the local payer wake because a lower external contribution can change a nearby normal pair's projected balances. A stopped warehouse's stock change does not affect eligibility for automatic incoming or outgoing routes. Each service turn grants up to 256 scheduler examinations across the runnable classes. The expiry itself is processed in bounded passes, so elapsed time to drain the whole burst includes many turns. [Service scheduling](../src/voxel_app/world_data_service.zig) · [Topology discovery](../src/voxel_app/food_freight.zig)

## Food budgets

A flat 20 m delivery costs 40 units and takes 10 s. Clay extraction with delivery costs 70 for that exact leg. Four installed planks use 720 units over 12 trips from two mined logs. Four installed concrete use 1,170 over 18 trips, including cement. At full final-bench utilization the worked examples consume 720 and 390 units per world minute. Combining both lines needs 1,110 units per minute before food freight, spoilage or surplus work, while an ideal unobstructed basket replaces up to 1,000 units per minute. These are recipe and leg budgets. [Food specification](../specs/features/food.md)

In the timed retry workload each accepted basket shipment uses `550 = 304 delivered + 196 paid + 50 lost in transit`. The receiver starts at 1,300 units at the 210 s decay anchor and has 1,100 at the scheduled 289 s handover. Merging 304 makes 1,404 and the 300 s and 330 s ticks leave 1,204. The late replay applies the same arrears before and after handover, yielding 77,056 projected units across 64 receivers.
