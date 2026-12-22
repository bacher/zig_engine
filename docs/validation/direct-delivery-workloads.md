# Direct workbench delivery workloads

Run the headless world-data service with Zig 0.17.1.

```sh
zig build bench-direct-workload -Doptimize=ReleaseFast -j3
zig build bench-direct-workload -Doptimize=ReleaseFast -Ddirect-workload-size=100 -j3
zig build bench-direct-workload -Doptimize=ReleaseFast -Ddirect-workload-live-competing-ms=30000 -j3
zig build bench-direct-workload -Doptimize=ReleaseFast -Ddirect-workload-observed-followup-ms=30000 -j3
```

The default runs 20, 100 and 500 producers paired with the same number of
consumers. The largest case also runs the live clock. No graphics device,
existing save or game assets are required. Measurements below use an Apple
M4 Max with 12 performance cores, 4 efficiency cores and 64 GB of RAM,
running macOS 26.7.3.

The third command runs the 500-pair competing live fixture and samples it at
six-second wall intervals. The fourth runs the observed 500-pair controlled
competing fixture with a 30 s wall-clock limit for its follow-up.

## Fixtures and measurements

- The grid places sender and receiver aisles 2 m apart, with 5 m column spacing,
  4 m between pairs by row and 5 m between decks. Adjacent pairs have overlapping
  50 m direct reach. All four producer output slots begin full. Two thirds of
  the pairs supply planks to pallet makers. The others supply cement to concrete
  makers that still lack crushed stone. Producers lack their upstream inputs.
- Initially the dense workshop lacks food. Ten 100 ms clock cuts after it
  settles measure idle discovery. Four separate food sources then replenish at
  the same cut, and every eighth receiver starts requesting. The controlled
  clock reaches that cut inside the same worker callback as the supply and
  demand changes. The workload checks the earliest dispatch timestamp against
  the cut. The next 40 world seconds exercise arrival, cooldown and production
  deadlines through the ordinary executor.
- The competing run adds four normal material warehouses with eight units each.
  The warehouse-only baseline has exactly these warehouses and local benches,
  with the direct scheduler disabled by a test-only switch. Transfers can need
  both a warehouse intake and a separate warehouse dispatch. The two cargo legs
  count as separate jobs.
- Two extra pairs beyond the dense workshop use distant food in the direct and
  competing cases. The first pair pays for a haul before the dense release.
  The second pair’s producer enables at the release. The cut tracks the first accepted
  haul's settlement and records the dense starts and scheduling steps preceding
  the new distant departure. Each controlled layout runs with and without one
  client observing local chunks and the distant route.
- The fixture restores valid registrations and seeds output buffers without writing terrain.
  Admission, local food debit, obligations, delivery retirement and regional
  publication use the world service's normal worker. The workload exercises
  bench inputs. The mixed-receiver, construction and recovery workload remains
  covered by the [authority tests](direct-workbench-deliveries.md).

`replenish` measures from the synchronized mutation until all work runnable at
the clock cut drains. Each sample reconciles accepted trips against completed
trips and live cargo. Each phase uses a 12 s wall-clock cutoff by default.
The follow-up can finish with cargo whose paid arrival deadline is still in
the future.
`quiet=false` at a controlled cut indicates unfinished runnable work.

Counters distinguish candidate visits from all bounded scheduler steps.
Candidates count material-index records examined during scope collection and
offer searches, including repeated visits to the same pair. Warehouse counters
include the separate freight scheduler's steps, the stock and balance scheduler's
candidate visits, payment previews and warehouse wake references. Direct payer
references count producers visited during food notifications. Watch locations
count retained food wait locations. Recipient and producer shortfalls, payer
rows and watched spatial epochs are reported separately. The admission and
deadline budgets use their shipping values.

The turn latency measures the worker after it acquires pending requests through
deadlines, scheduling and publication. It excludes wait-for-work sleep and the
fixture and snapshot callbacks. The 95th percentile is the upper bound of a
power-of-two microsecond bucket. Memory counts all allocations owned by the
service and observer through its allocator, including container capacity. Peak
starts fresh at each timed phase. Publication counts workbench snapshots and
regional job updates by owned payload size. It includes repeated snapshots and
excludes terrain, process memory, and GPU work. Controlled-time throughput
describes how much artificial clock stepping the fixture sustained. The live
case measures the independent clock driver for six real seconds.

## Initial comparison

Each number is one ReleaseFast run before the dense-matching optimization and
the workbench-freight stall fix. The original controlled driver submitted the
12 s clock cut just after the release callback, so an eligible trip could begin
at the preceding 1 s cut. These results describe the earlier driver. The final
controlled cuts below use the single worker callback. The paid distant trips
are counted separately from the dispatches below. Warehouse columns show
inbound and outbound legs relative to the bench.

| Pairs | Mode | Detached starts direct / warehouse in / warehouse out | Detached wall ms | Observed wall ms | Observed publication |
| ---: | --- | ---: | ---: | ---: | ---: |
| 20 | Direct | 19 / 0 / 0 | 3.94 | 3.95 | 149 kB |
| 20 | Competing | 19 / 1 / 1 | 6.53 | 5.38 | 165 kB |
| 20 | Warehouse-only | 0 / 11 / 20 | ≥12,000 | ≥12,000 | 262 kB |
| 100 | Direct | 96 / 0 / 0 | 178 | 189 | 3.50 MB |
| 100 | Competing | 96 / 4 / 4 | 320 | 340 | 3.79 MB |
| 100 | Warehouse-only | 0 / 32 / 100 | 50.0 | 58.6 | 4.80 MB |
| 500 | Direct | 167 / 0 / 0 | ≥12,000 | ≥12,000 | 30.11 MB |
| 500 | Competing | 167 / 0 / 0 | ≥12,000 | ≥12,000 | 30.11 MB |
| 500 | Warehouse-only | 0 / 32 / 367 | 1,264 | 1,413 | 71.61 MB |

The detached 20, 100 and 500 direct setups took 0.38, 0.28 and 1.62 ms.
The initial blocked comparisons drained in 1.56 ms, 16.68 ms and 1,337 ms,
respectively, with 712, 25,838 and 1,380,914 candidate visits. At 500 pairs,
501 payment previews covered the dense senders and the distant route. The
blocked run retained 437 shortfall reports, four payer rows and 16 spatial
epochs, with no per-candidate food watch locations. Competition retained 1,374
ordinary warehouse workbench wait locations at this cut. Across every layout,
all ten idle cuts had zero scheduler examinations and no pending direct wakes.

| Pairs | Direct burst steps | Candidate visits | Payment previews | Payer references | Peak queued wakes | Retained / peak allocation | p95 / max turn μs |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 20 | 23,192 | 5,738 | 200 | 461 | 3 | 14.25 / 14.36 MB | <64 / 91 |
| 100 | 1,981,279 | 719,137 | 4,203 | 10,001 | 12 | 15.14 / 15.87 MB | <64 / 146 |
| 500 | 125,441,736 | 17,724,868 | 22,351 | 85,501 | 67 | 20.46 / 23.76 MB | <64 / 1,598 |

The 100 direct and competing bursts drained in 179 and 322 ms of process CPU
with 918 and 647 ms of CPU, respectively, across their next 40 world seconds.
The warehouse baseline used 50 and 56 ms of CPU for the corresponding phases.
The 500 warehouse-only cuts drained 40 world seconds in 4.36 s detached
with 295 handovers, 479 cargo units still in flight and no runnable opportunity
left at the final cut. The 500 direct modes had unfinished matching at the
first cut and did not proceed to the 40-second follow-up.

The direct and competing cases completed the already paid distant shipment and
accepted the newly eligible distant shipment before the first local dispatch.
After bulk food and demand changes at 500 pairs, the new distant dispatch
needed 23,299 direct steps or 37,215 competing steps within the shared budget.
At 20 and 100 pairs, direct matching left one and four requests open at the
first cut. The exhaustive quiet-cut check found a cooling producer for each
and no ready, funded producer within reach.

At the 500-pair live cut, a six-second direct run consumed 6.00 s of process
CPU, accepted 19 local deliveries and retained runnable matching work. The
warehouse baseline accepted 32 inbound and 400 outbound jobs and drained
admission work in the same interval with 1.44 s of CPU. Both simulation clocks
reported 1.000× with no reductions. Direct admission fell behind while the
clock continued to advance at the requested rate.

The 20-pair warehouse-only run exposed a workbench-freight loop after its first
31 trips. Over 63 million freight steps ran without accepting more cargo in
12 s, with four material depots and the same global budget. One observed
competing follow-up reached the same 12 s cutoff after 32 world seconds with
approximately 22 million freight steps. The analogous detached competing run
completed its 40 world seconds. A scheduler cutoff is evidence of unresolved
work even when the stored wake count is zero.

## Scheduler changes measured

The intermediate controlled runs in this section used the earlier driver.

The workbench-freight fix keeps the shared supplier verifier available while
verified routes await their food turn. Both 20-pair warehouse-only runs drained
their immediate backlog with 20 inbound and 20 outbound starts. The observed
20-pair competing case also finished all 40 follow-up seconds.

The direct scheduler preserves a completed bench-only matching when an accepted
departure closes a pair and its remaining offers still validate. The 100-pair
direct burst fell from 1.98 million to 188,155 scheduling steps, with 96 starts
in each run. At 500 pairs the direct-only burst reached 483 dispatches and
drained in 2.73 s detached. The remaining 17 requests all had cooling senders
and no ready funded direct source. The next 40 world seconds took 5.66 s wall
with 673 more local dispatches and eight remaining live cargo units.

The first matching change still left the 500-pair competing burst runnable
after the 12 s cutoff. It admitted all 167 cement routes, no direct plank
routes, and ten warehouse outbound shipments in the detached run. The held
plank matching could be invalidated by a warehouse departure for an unmatched
sender. This workload reproduces repeated reconsideration of the dense
matching even with no queued seed left.

The follow-up matching change also preserves held offers through an authorized
warehouse withdrawal from an unassigned sender. It checks every surviving offer
for affordability before dispatch or further fallback. Both 500-pair competing
bursts drained with 483 direct starts, including 316 planks and 167 cement, plus
15 warehouse inbound, 17 warehouse outbound and one rebalance trip.

## Final controlled cuts

Counts exclude the two distant trips and warehouse-to-warehouse rebalancing.
The timings show wall time and process CPU through the first replenishment cut.
Publication counts workbench and regional payloads sent to the observer.

| Pairs | Mode | Detached direct / in / out | Observed direct / in / out | Detached wall / CPU ms | Observed wall / CPU ms | Observed publication |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 20 | Direct | 19 / 0 / 0 | 19 / 0 / 0 | 1.32 / 1.02 | 1.35 / 1.35 | 144 kB |
| 20 | Competing | 19 / 1 / 1 | 19 / 1 / 1 | 2.61 / 1.41 | 2.76 / 1.92 | 161 kB |
| 20 | Warehouse-only | 0 / 20 / 20 | 0 / 20 / 20 | 2.62 / 1.51 | 2.79 / 2.71 | 294 kB |
| 100 | Direct | 96 / 0 / 0 | 96 / 0 / 0 | 17.95 / 17.54 | 24.90 / 25.06 | 3.48 MB |
| 100 | Competing | 96 / 4 / 4 | 96 / 4 / 4 | 29.07 / 28.57 | 38.45 / 37.96 | 3.77 MB |
| 100 | Warehouse-only | 0 / 32 / 100 | 0 / 32 / 100 | 32.01 / 31.37 | 41.60 / 41.57 | 4.80 MB |
| 500 | Direct | 483 / 0 / 0 | 483 / 0 / 0 | 2,763 / 2,770 | 2,972 / 2,988 | 86.54 MB |
| 500 | Competing | 483 / 15 / 17 | 483 / 15 / 17 | 3,734 / 3,754 | 4,193 / 4,193 | 92.46 MB |
| 500 | Warehouse-only | 0 / 32 / 367 | 0 / 32 / 367 | 724 / 727 | 984 / 987 | 71.61 MB |

At 500 pairs, the detached direct and competing bursts used 24.74 million
and 32.19 million direct scheduler steps. They examined 4.20 million and 5.08
million candidates and made 64,522 and 64,838 payment previews. They visited
238,001 and 254,501 payer references across repeated dispatches, with 68 and
426 peak queued wakes and four payer rows each. Their retained and peak
allocation were 21.18 / 24.08 MB and 22.29 / 27.27 MB, versus 18.33 /
18.38 MB in the warehouse-only burst. All three detached bursts had a p95
service turn below 64 μs. The maxima were 0.36 ms, 1.46 ms and 0.27 ms for
direct, competing and warehouse-only. The blocked direct and competing cuts
held 437 recipient and 500 producer shortfall representatives at this size.
No discovery steps ran during the idle cuts.

| 500-pair follow-up | Detached wall s | Observed wall s | Completed trips detached / observed | Live cargo detached / observed | Observed publication |
| --- | ---: | ---: | ---: | ---: | ---: |
| Direct | 5.69 | 6.38 | 1,149 / 1,149 | 8 / 8 | 239.66 MB |
| Competing | 11.08 | ≥12.00 | 1,362 / 925 | 157 / 279 | 236.95 MB |
| Warehouse-only | 3.56 | 3.78 | 295 / 295 | 480 / 480 | 71.73 MB |

All 18 controlled layouts drained their replenishment cuts and admitted their
earliest new dispatch at the target world time. The warehouse-only cuts began
at 1 s. Across direct and competing layouts, the paid distant cargo completed
at the 12 s cut, and the new distant trip started at 12 s before the first
local dispatch. The detached 500-pair matching used 23,260 scheduler steps to
reach the new distant start without competing warehouses and 37,083 with them.
Both trips progressed with and without the observer.

The observed 500-pair competing follow-up hit the 12 s wall-clock cutoff
after advancing 32 world seconds. The completed trips, live cargo and
publication figures in its row describe that partial cut. The other 17
follow-ups completed all 40 world seconds.

An independent observed repeat with the 30 s follow-up limit completed all
40 world seconds in 11.87 s wall time and 11.86 s process CPU. It completed
1,362 trips, with 157 paid deliveries still in flight and runnable work
drained. The follow-up published 296.75 MB. Only the benchmark's wall-clock
cutoff differed in this repeat. The two samples put this case close to the
default 12 s limit.

## Final live-clock samples

Each sample runs six wall seconds with no observer. Dispatch counts omit the
distant trips and warehouse rebalance. The completion and live counts cover the
whole service.

| 500-pair mode | Direct / in / out | Completed | Live | Process CPU s | Measured clock | Runnable at endpoint |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| Direct | 500 / 0 / 0 | 470 | 32 | 4.76 | 1.000× | Yes |
| Competing | 483 / 15 / 201 | 167 | 536 | 5.88 | 1.000× | No |
| Warehouse-only | 0 / 32 / 400 | 0 | 432 | 0.75 | 1.000× | No |

The competing live run used 50.63 million direct steps and 8.44 million
candidate visits. Its 483 direct trips included 167 cement and 316 plank
dispatches. An earlier six-second sample had 167 direct cement starts and no
direct plank starts at the endpoint. In the current samples all three clocks
reported no reductions, while the direct-only run still had runnable work. Clock
speed measurements alone cannot establish timely admission.

Timing and publication counts are single runs on the listed machine. Repeated
workbench snapshots account for most of the observed payload. CPU, publication
volume and the timing of the live competing bursts limit what the controlled
results establish. The 100,000-active-job target, sustained worldwide load,
persistence and rendering cost remain outside this workload.

### Longer competing run

An earlier independent 30-second live run used the same fixture. The table reports
cumulative trips. Warehouse outbound columns split the same route by material.

| Wall s | World s | Direct cement | Direct planks | Warehouse inbound | Warehouse outbound cement | Warehouse outbound planks | Completed | Live | CPU s | Runnable |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 6.01 | 5.985 | 167 | 316 | 15 | 184 | 17 | 167 | 536 | 5.82 | No |
| 12.01 | 11.982 | 167 | 318 | 15 | 184 | 199 | 475 | 412 | 11.60 | Yes |
| 18.02 | 17.993 | 167 | 627 | 15 | 184 | 199 | 783 | 413 | 13.78 | No |
| 24.02 | 24.034 | 167 | 628 | 15 | 184 | 199 | 794 | 403 | 13.79 | No |
| 30.03 | 30.041 | 167 | 632 | 15 | 184 | 199 | 851 | 350 | 13.87 | No |

This run admitted 316 direct plank trips in its first six seconds. It admitted
two more in the next six seconds while another 182 plank trips left benches for
warehouses. It had runnable work at 12 seconds and had drained that backlog by
18 seconds, with 627 direct plank starts. Warehouse outbound cement stayed at
184 after the first sample. The clock measured 1.000× at all five cuts and
maximum processed arrival lateness was 53 ms. At 30 seconds, 350 deliveries
still had future deadlines, and the active scheduler had drained its runnable
work.

The six-second cuts across runs show substantial variation in the timing of the
first direct plank allocations. The longer run demonstrates progress through
this finite burst. Sustained competing demand remains unmeasured.
