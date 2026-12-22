# Direct workbench delivery workloads

Run the headless world-data service with Zig 0.17.1.

```sh
zig build bench-direct-workload -Doptimize=ReleaseFast -j3
zig build bench-direct-workload -Doptimize=ReleaseFast -Ddirect-workload-size=100 -j3
zig build bench-direct-workload -Doptimize=ReleaseFast -Ddirect-workload-live-competing-ms=30000 -j3
```

The default runs 20, 100 and 500 producers paired with the same number of
consumers. The largest case also runs the live clock. No graphics device,
existing save or game assets are required. Measurements below use an Apple
M4 Max with 12 performance cores, 4 efficiency cores and 64 GB of RAM,
running macOS 26.7.3.

The last command runs only the 500-pair competing live fixture. It samples
cumulative results at six-second wall intervals and at the requested endpoint.

## Fixtures and measurements

- The grid places sender and receiver aisles 2 m apart, with 5 m column spacing,
  4 m between pairs by row and 5 m between decks. Adjacent pairs have overlapping
  50 m direct reach. All four producer output slots begin full. Two thirds of
  the pairs supply planks to pallet makers. The others supply cement to concrete
  makers that still lack crushed stone. Producers lack their upstream inputs.
- Initially the dense workshop lacks food. Ten 100 ms clock cuts after it
  settles measure idle discovery. Four separate food sources then replenish at
  the same cut, and every eighth receiver starts requesting. The next 40 world
  seconds exercise actual arrival, cooldown and production deadlines through the
  ordinary executor.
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
trips and live cargo. Each phase has a 12 s wall-clock cutoff. The follow-up
can finish with cargo whose paid arrival deadline is still in the future.
`quiet=false` at a controlled cut indicates unfinished runnable work.

Counters distinguish candidate visits from all bounded scheduler steps.
Candidates count material-index records examined during scope collection and
offer searches, including repeated visits to the same pair. Warehouse counters
include the separate freight scheduler's steps, the stock and balance scheduler's
candidate visits, payment previews and warehouse wake references. Direct payer
references count producers visited during food notifications. Watch locations
count retained food wait locations. Shortfalls, payer rows and watched spatial
epochs are reported separately. The admission and deadline budgets use their
shipping values.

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
the workbench-freight stall fix. Replenishment accepts jobs and drains the
runnable opportunity queues at the cut. The paid distant trips are counted
separately from the dispatches below. Warehouse columns show inbound and outbound legs relative to the bench.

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
| 20 | Direct | 19 / 0 / 0 | 19 / 0 / 0 | 1.32 / 1.16 | 2.64 / 1.46 | 150 kB |
| 20 | Competing | 19 / 1 / 1 | 19 / 1 / 1 | 2.67 / 1.65 | 2.69 / 1.98 | 162 kB |
| 20 | Warehouse-only | 0 / 20 / 20 | 0 / 20 / 20 | 2.60 / 1.63 | 2.67 / 2.19 | 295 kB |
| 100 | Direct | 96 / 0 / 0 | 96 / 0 / 0 | 18.81 / 18.92 | 26.17 / 25.84 | 3.49 MB |
| 100 | Competing | 96 / 4 / 4 | 96 / 4 / 4 | 28.19 / 27.19 | 36.66 / 36.29 | 3.77 MB |
| 100 | Warehouse-only | 0 / 32 / 100 | 0 / 32 / 100 | 31.59 / 31.06 | 41.27 / 41.31 | 4.80 MB |
| 500 | Direct | 483 / 0 / 0 | 483 / 0 / 0 | 2,847 / 2,859 | 2,979 / 2,997 | 86.54 MB |
| 500 | Competing | 483 / 15 / 17 | 483 / 15 / 17 | 3,349 / 3,348 | 3,546 / 3,564 | 92.46 MB |
| 500 | Warehouse-only | 0 / 32 / 367 | 0 / 32 / 367 | 726 / 729 | 923 / 925 | 71.61 MB |

At 500 pairs, the detached direct and competing bursts used 24.74 million
and 27.90 million direct scheduler steps. They examined 4.20 million and 4.65
million candidates and made 64,522 and 64,838 payment previews. They visited
238,001 and 255,001 payer references across repeated dispatches, with 67 and
416 peak queued wakes and four payer rows each. Their retained and peak
allocation were 20.87 / 23.81 MB and 21.97 / 26.89 MB, versus 18.33 /
18.38 MB in the warehouse-only burst. All three detached bursts had a p95
service turn below 64 μs. The maxima were 1.15 ms, 1.46 ms and 0.14 ms for
direct, competing and warehouse-only.

| 500-pair follow-up | Detached wall s | Observed wall s | Completed trips detached / observed | Live cargo detached / observed | Observed publication |
| --- | ---: | ---: | ---: | ---: | ---: |
| Direct | 5.77 | 6.29 | 1,149 / 1,149 | 8 / 8 | 239.66 MB |
| Competing | 10.77 | 11.76 | 1,371 / 1,371 | 148 / 148 | 296.78 MB |
| Warehouse-only | 3.59 | 4.00 | 295 / 295 | 480 / 480 | 71.72 MB |

All 18 controlled layouts drained every measured cut. Across the direct and
competing layouts, paid distant cargo completed at its scheduled cut and the
new distant trip started before the first local dispatch. The detached
500-pair matching used 23,299 scheduler steps to reach the new distant start
without competing warehouses and 37,207 with them. No observer was required for
either trip to progress.

## Final live-clock samples

Each sample runs six wall seconds with no observer. Dispatch counts omit the
distant trips and warehouse rebalance. The completion and live counts cover the
whole service.

| 500-pair mode | Direct / in / out | Completed | Live | Process CPU s | Measured clock | Runnable at endpoint |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| Direct | 500 / 0 / 0 | 469 | 33 | 4.72 | 1.000× | Yes |
| Competing | 167 / 0 / 184 | 167 | 187 | 5.73 | 1.000× | Yes |
| Warehouse-only | 0 / 32 / 400 | 0 | 432 | 0.86 | 1.000× | No |

The competing live run used 44.23 million direct steps and 7.11 million
candidate visits, with all 167 direct shipments carrying cement. Its next
plank matches were still pending while warehouse outflow used the shared food
and departure budgets. The same workshop drained the controlled cut in 3.35 s
with simulation time held during admission. Clock
speed measurements alone cannot establish timely admission. The live clock
reported no slowdown in any mode despite runnable direct backlog.

Timing and publication counts are single runs on the listed machine. The largest
observed follow-up sent 296.78 MB of payload in 11.76 s across its subscribed
neighborhood, with repeated workbench snapshots accounting for most of the
volume. CPU, publication volume and the timing of the live competing bursts limit
what the controlled results establish. The 100,000-active-job target, sustained
worldwide load, persistence and rendering cost remain outside this workload.

### Longer competing run

An independent 30-second live run used the same fixture. The table reports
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

The two six-second cuts show substantial variation in the timing of the first
direct plank allocations. The longer run demonstrates progress through this
finite burst. Sustained competing demand remains unmeasured.
