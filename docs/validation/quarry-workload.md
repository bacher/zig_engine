# Automatic quarry workload baseline

The historical #95 baseline below exposed **4,096 retained-delivery records** as
the first scaling limit, before this quarry workload saturated the measured CPU.
A long first delivery left **4,095 completed records behind one live cargo** at
35 simulation seconds; the first delivery was due at 89.5 seconds.
[Immediate retirement and its measured replay](completed-delivery-retirement.md)
remove completed records independently of ID order; that #96 change preserved the
limit of **4,096 simultaneously active deliveries** and the same admission budgets.
Offering more than 100,000 source blocks still does not establish 100,000 concurrent tasks.
The next [capture-headroom experiment](warehouse-task-capture.md) uses explicit
benchmark-only larger caps. [Bounded regional publication](bounded-regional-publication.md)
is a separate prerequisite. The later [production capacity report](worldwide-active-capacity.md)
records shipping activation at 131,072 active jobs / 16 MiB, causal warmup and live measurements.

The 100,000-operation design target is collective world activity across extraction,
hauling, production and building. This quarry-only harness is a proxy. It sets no
minimum receive/render count for a client. Four all-site observers in the
historical matrix are fan-out stress; the bounded publication report measures a
normal single observer of the nearest four sites at the same global coverage.

This is the first workload/baseline part of milestone 6. It measures the automatic
quarry prototype and identifies the next experiments. Subsequent changes implement
[clock slowdown](world-clock-overload.md) and the
[measured-speed overload HUD](simulation-speed-indicator.md). Historical output and tables
below retain their original measurements; the retirement report replays the same workload.

## Reproduction

Use Zig 0.16.0 and an otherwise idle machine. The benchmark is opt-in and requires
`ReleaseFast`; it is excluded from `zig build test`. Each case creates and removes
a disposable current-format world. It needs no window, GPU, assets or existing save.

```sh
# Fast harness regressions; no large world or performance run.
zig build test-quarry-workload -Doptimize=ReleaseSafe -j3 --summary all

# One modest case, or the complete controlled-time matrix.
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152
zig build bench-quarry-workload -Doptimize=ReleaseFast -Dquarry-suite=true \
  -Dquarry-clients=4 -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 -j3 --summary all

# Select geometry, observation and offered work independently.
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 \
  -Dquarry-sites=128 -Dquarry-pattern=pinned -Dquarry-duration-ms=120000
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 \
  -Dquarry-sites=128 -Dquarry-observers=slow -Dquarry-clients=4

# Ordinary independent live driver, 1x time, a real 60-second autosave,
# ten offered client edits per simulation second, and an initial retry burst.
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 \
  -Dquarry-sites=128 -Dquarry-observers=active -Dquarry-realtime=true \
  -Dquarry-duration-ms=65000 -Dquarry-step-ms=250 \
  -Dquarry-client-period-ms=100 -Dquarry-client-burst=512 -j3 --summary all
```

For the autosave-boundary run, repeat the live command with
`-Dquarry-duration-ms=60000`. Its final measured capture must wait for the just
requested periodic intent, then create and verify a new durable cut.

`-Dquarry-pattern` accepts `dense`, `dispersed`, `long`, or `pinned`.
`-Dquarry-observers` accepts `none`, `active`, or `slow`; `-Dquarry-clients`
selects 1–16 consumers when enabled. The default is 16 dense sites, no consumers,
120,000 simulation milliseconds and a 1,000 ms controlled step. Production capacity
defaults now come from [the capacity change](worldwide-active-capacity.md); the
explicit limits in these commands preserve the historical workload. The default
`-Dquarry-seed=1364008998` fixes the flat generator's floor. Geometry, source
ordering, material and offers are deterministic; the disposable world/session IDs
are random and do not select work. `-Dquarry-suite=true` runs 1/16/64/128 sites for
both density patterns, 128 long-haul and pinned sites, then active/slow clients.
The suite checks the observed cases against the unobserved resource outcome.

For the separate [capture-headroom probes](warehouse-task-capture.md),
`-Dquarry-active-limit` and `-Dquarry-image-bytes` override only the disposable
benchmark world's delivery/image caps; zero or omission uses shipping defaults.
An explicit `4096` / `2097152` preserves this historical workload. A positive
`-Dquarry-observer-sites` limits clients to the first adjacent sites; zero retains
all-site interests. Optional `-Dquarry-report-ms` prints cumulative interval
samples, and `-Dquarry-full-sample-ms` selects periodic full source/cargo scans
with lighter aggregate samples between them. Its zero default preserves full
checks at every sample. Each capture and restored cut is always fully checked.
Benchmark-only `-Dquarry-warmup-ms` advances genuine work before the measured
turnover. `-Dquarry-stagger-ms` spreads ordinary site enables through that warmup,
giving sites different causal ages; both default to zero to retain the synchronized
stress case. The capacity report describes their measurement boundaries.

Repeat whole commands for timing comparisons. The checked-in runs are initial
single-pass samples, not percentile CPU budgets or a regression threshold.

## Workload and measurement boundaries

Every ordinary site is a 16×16×4 natural-stone quarry, with 1,024 distinct source
blocks and the normal **51 extraction places**. Its supported 5×5 warehouse has
25 active columns, a normal replenishment target of **100** and physical capacity
150. No food depletion or terrain-aware routing is added. Every extraction takes
the ordinary 18 simulation seconds, followed by its accepted displacement haul.

Dense sites are 32 m apart; dispersed sites are 256 m apart. Their local warehouse
starts 22 cells from the site's origin. Dense suppliers can select neighboring
warehouses when nearer demand fills, so their actual hauls can be longer than the
local short haul; the output records min/max accepted haul and candidates scanned
per accepted start. `long` uses dispersed sites with warehouses 98 cells from the
origin. `pinned` first enables a legitimate 1×1×1 quarry and its distant warehouse,
waits for **automatic** admission of ID 1, then enables the remaining dense sites.
It injects no accepted task, reservation, phase or completion.
The 64-column maximum grid uses a smaller, chunk-aligned origin so its quarry
boxes, pallets, clearance halos and endpoints remain canonical. Pure geometry
regressions cover 3,969, 3,970 and 4,096 sites without allocating their terrain.
The client edit patch occupies a separate validated corner of the world.

The only terrain setup shortcut places constructed pallets directly in generated
air, supported by the generated stone floor. Real warehouse recognition, clearance
and support checks run afterward. All quarries pass real authority certification
and transfer physical contents into simulation ownership. Setup is saved before
measurement. The timed path uses the ordinary persistent service, automatic
scheduler, physical source removal, extraction/arrival heap, cargo custody,
warehouse incoming reservations and stock handovers. The historical replay uses
its explicit old capacity limits; omitted capacity options use today's shipping limits.

The output separates these phases:

- `quarry_fill`: initial admissions with no deliberate controlled-clock advance.
  This is a burst measurement, separate from the turnover rate. The live driver
  can advance slightly during its fill. Joining regional clients is timed
  separately, after those tasks exist, and includes real block subscriptions and
  client task-cache installation.
- `quarry_turnover`: resumed execution for the requested common-time interval.
  A counted **synthetic downstream consumer** drains only handed-over warehouse
  stock through the real aggregate `take` API, then issues the normal demand wake.
  It runs once per sample interval. Nothing is returned to the source or reused
  as new cargo. `total_distinct_cargo`, `drained`, `stock`, `incoming` and
  `remaining` show exactly how much finite work circulated.
- `quarry_capture`: a separate warehouse/task codec sample and a real coherent
  service capture at the seed, filled and final cuts. Task-image bytes include
  warehouses and active delivery IDs (the historical baseline also retained completed IDs). Synchronous capture CPU/wall time,
  terrain/zone payloads and time through durable acknowledgement are distinct.
  The extra codec probe and its buffer free finish before the real capture's
  durable stopwatch begins. `durable_wall_ms` runs from immediately before
  `beginCapture` to its authoritative WAL acknowledgement; it excludes dispatch,
  the extra codec probe, and waiting for an earlier periodic save. Actual captured
  `warehouse_bytes` is separate from the full codec probe's `task_image_bytes`.
  `capture_process_cpu_ms` covers the capture through observed job completion.
  The final capture first waits for the tracked periodic intent to complete and
  surfaces its failure; `prior_intent` and `prior_save_wait_ms` record that wait.
- `quarry_restore`: store open and complete service construction are timed
  separately. The ordinary game constructor restores paused. The durable time,
  source count, job phases, retained records, cargo/promises, slots, obligations
  and stock are checked against the saved cut, without offline progress.

Controlled time runs as fast as completed work permits. Each quiescence probe
carries the admitted common-time target, including its fractional remainder, and
requires the worker to reach it and finish due obligations and ready admissions
before the next advance. Readiness at an older worker time is insufficient.
A 1,000 ms step
quantizes half-second haul deadlines by up to 500 ms. Those event ages are
**virtual-time discretization**, not measured real-time overload. The independent
live driver receives no such quiescence pacing; its `sim_per_wall` is the actual
common-clock speed. Ordinary autosave is offered every 60 seconds of wall time,
and compaction every 600 seconds, independently of virtual-time advancement.
The short controlled runs therefore exercise the explicit capture cuts, not 120
wall seconds of periodic autosave.

Active clients consume packages while work progresses. Slow clients keep the
ordinary bounded gate occupied and consume only every ten simulation seconds.
Both apply the real regional protocol and request normal cache resyncs. The final
reported replica count is a sampled presentation view and may still be converging;
it is not used to authorize or validate resource handovers.
`quarry_observers window=turnover` subtracts counters at the same boundaries as
the turnover process CPU/wall timer. `window=join_through_drain` separately includes
subscription/join and final response draining, with its own process CPU/wall
denominator. Task bytes/rows, packages, resyncs and pump CPU use those respective
windows; replica count is sampled at each window's end. Join-through-drain CPU is
never attributed as a component of turnover CPU.

Client edit probes use a separate ordinary endpoint and physically put/remove snow
on an unrelated supported floor. They retain each operation's first actual attempt,
retry `Busy` without changing its order, and report first-attempt-to-successful
enqueue and first-attempt-to-authoritative-response p50/p95/p99. The latter includes
response collection delay and is an upper bound on executor commit latency.
Controlled-time offers arrive in batches at clock steps; the live run offers at
the requested cadence. An initial burst deliberately exceeds the normal 256-slot
ingress cap. Final response draining is outside the turnover timing window, but
remains included in the latency samples.

The test-only bridge runs setup and sampling between complete executor turns.
Fixed-size event counters record exact live/retained peaks and maximum processed
event age. Full state scans occur once per sample, never per start; their own CPU
time is reported and remains included in total process CPU. Queue/deadline ages
and counts are explicitly labeled sampled. Resource checks require, at each cut:

```text
remaining source blocks + distinct accepted cargo = initial source blocks
stock + drained = handovers
incoming = cargo = promises = live jobs = quarry/warehouse obligations
occupied extraction places = jobs still extracting
```

Retained source cells must also be physically absent. All tracked fixture/service
allocations must be released after each case. `tracked_*` measures requested live
allocation bytes, including spare container capacity, clients, service, stores and
capture buffers; it excludes allocator metadata, cached heap pages, stacks, OS
objects and graphics. The separately reported production live budget covers a
narrower terrain/zone domain. Neither number is process RSS.

## Historical #95 result and next experiments

The measured host is **Mac16,5, Apple M4 Max, 16 physical cores, 64 GiB RAM**, native
arm64 macOS, using the tracked SMP allocator. This exceeds the proposed **4–8-core,
32-GiB whole-machine** reference and has no rendering load. The benchmark does not
establish a target-PC budget, a mixed-economy result or 100,000 simultaneously
active tasks at 1x. Its high controlled-time `sim_per_wall` values cannot establish
that claim either.

The version 2 recorded runs were made on 2026-12-02 in a worktree based on
`1ee816f` (#94). Raw output: [controlled matrix](quarry-workload-release-fast.txt),
[live driver](quarry-workload-realtime.txt) and
[60-second autosave boundary](quarry-workload-autosave-edge.txt). Build compilation
and its separate compiler RSS are outside all reported benchmark intervals.

Each controlled row covers 120 simulation seconds after the separate fill. CPU is
aggregate process time, not elapsed wall time. The allocation peak is the case's
high-water mark through turnover, including earlier setup/capture; final capture
and restore can increase it further. These runs never approach CPU saturation.

| Sites | Geometry | Regional clients | Fill live | Peak live | New starts / sim s | Handovers / sim s | CPU ms | Tracked peak MiB |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | dense | 0 | 51 | 100 | 2.55 | 2.28 | 14 | 2.51 |
| 1 | dispersed | 0 | 51 | 100 | 2.55 | 2.28 | 14 | 2.51 |
| 16 | dense | 0 | 816 | 1,600 | 40.23 | 33.69 | 60 | 8.26 |
| 16 | dispersed | 0 | 816 | 1,600 | 40.80 | 36.40 | 42 | 6.18 |
| 64 | dense | 0 | 3,264 | 4,096 | 103.07 | 102.34 | 101 | 18.28 |
| 64 | dispersed | 0 | 3,264 | 4,096 | 109.33 | 102.40 | 73 | 18.12 |
| 128 | dense | 0 | 4,096 | 4,096 | 102.43 | 102.50 | 107 | 30.01 |
| 128 | dispersed | 0 | 4,096 | 4,096 | 102.40 | 102.40 | 69 | 29.73 |
| 128 | long | 0 | 4,096 | 4,096 | 34.13 | 34.13 | 39 | 35.51 |
| 128 | pinned | 0 | 4,096 | 4,096 | 34.39 | 66.11 | 61 | 29.88 |
| 128 | dense | 4 active | 4,096 | 4,096 | 102.43 | 102.50 | 253 | 56.08 |
| 128 | dense | 4 slow | 4,096 | 4,096 | 102.43 | 102.50 | 181 | 103.72 |

Zero/four-active/four-slow dense cases finish with the same 16,387 distinct cargo
units, 12,300 handovers, 4,087 live jobs and 114,685 remaining source blocks. This
equality is checked by the suite, independently of the observer cache's freshness.
Observer consumption is measured in both matching windows:

| Clients | Window | Process CPU ms | Pump CPU ms | Task rows | Task-owned bytes | Resyncs |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 4 active | turnover | 252.789 | 61.683 | 221,249 | 42,728,864 | 5,009 |
| 4 active | join through drain | 297.219 | 65.811 | 247,100 | 47,528,848 | 5,009 |
| 4 slow | turnover | 181.452 | 21.093 | 37,824 | 7,040,752 | 0 |
| 4 slow | join through drain | 225.328 | 25.514 | 63,789 | 11,859,784 | 0 |

Coalescing and fewer consumed intermediate changes can make a slow client cheaper
in CPU while retaining more memory. These counts are observations of this matrix,
not an attribution of which transport mechanism caused each difference.

Representative final-cut capture/restore samples, with no regional clients:

| Case | Live / retained jobs | Task image bytes | Task codec CPU ms | Capture CPU ms | Durable wall ms | Store open wall ms | Service restore wall ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 dense site | 84 / 101 | 12,522 | 0.022 | 0.121 | 4.658 | 25.276 | 0.790 |
| 128 dense sites | 4,087 / 4,096 | 510,384 | 0.365 | 3.838 | 12.422 | 135.423 | 24.272 |
| 128 pinned sites | 290 / 4,096 | 510,384 | 0.351 | 4.238 | 14.611 | 138.231 | 24.444 |

The pinned case's small live count does not shrink its retained task image. The
matrix runner reported `MaxRSS:187M` for its whole process; its separate compiler
reported `MaxRSS:1G`. Neither is a simulation-only allocation measurement.

The live sample advanced **65.040 simulation seconds in 65.043 wall seconds**,
using **1.045 process CPU seconds**, including 0.255 seconds in sampling and 0.100
seconds in client task-package pumping during that same turnover window. Its
measured clock ratio was 1.000x.
After a separate 4,096-job fill, that window accepted **4,192 new jobs**, finished
**8,192 extractions**, and performed **8,073 stock handovers**. Its window averages
were 64.45 starts and 124.12 handovers per simulation second; handovers include
the initially accepted cohort. There were 8,288 distinct accepted cargo units in
total, 215 still live, 122,784 unmined blocks, and no undelivered cargo credited as
stock. The normal 60-second autosave completed: one request and durable sequence 3
after the two setup/fill captures. Maximum processed-event age was 55 ms; the
sampled due-event backlog reached 118, with 21 ms as the oldest sampled age.

All **1,162 client edits** completed. The 512-edit initial burst generated 256
`Busy` retries. First-attempt-to-enqueue p95/p99 was **7.338/7.457 ms**; response
p95/p99 was **13.779/13.780 ms**. These are this offer pattern's samples, including
retry delay; they do not establish latency under a CPU-saturated economy.

The normally pumped regional client requested **2,035 resyncs** during turnover.
Both observer windows are reported without mixing their CPU or traffic counters:

| Window | Wall s | Process CPU s | Pump CPU ms | Task rows | Task-owned bytes | Replica jobs at end |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| turnover | 65.043 | 1.045122 | 100.253 | 70,391 | 13,569,496 | 270 |
| join through drain | 65.082 | 1.074631 | 101.681 | 76,195 | 14,648,160 | 266 |

Both sampled replica counts still exceed the 215 authoritative live jobs. Further
convergence was not timed. Resync is a material scaling cost despite low CPU and
correct resource outcomes. The small terminal cache advancing the global cut across many regions
is a possible cause; that attribution is a hypothesis, not an isolated measurement.
Publication construction, cache application, baseline replacement and resync traffic
are included in process CPU, but there is no publication-only CPU attribution.
Fixes to the observation transport belong in a separate PR with this workload.

The separate 60-second autosave-boundary run advanced 60.059 simulation seconds
in 60.060 wall seconds and made one periodic request. The final measured capture
accounted for prior intent 3, reached durable sequence 4, and restored the same
4,007 live jobs, 4,096 retained records and 122,880 remaining blocks. That periodic
acknowledgement had already arrived by the final wait (0.001 ms). The deterministic
writer-gate regression separately keeps the prior save in flight, proves the final
capture waits for it, then verifies both durable sequences. An injected full-sync
failure proves the earlier save error is surfaced before any new capture intent.

The four fast harness regressions passed with `ReleaseSafe` (12/12 tests including
imported unnamed checks). They cover the admitted-time/fractional fence, held writer,
failed periodic save and pure maximum-grid geometry. They run through
`test-quarry-workload` and do not instantiate a 4,096-site world.

At 64 sites the normal ledger already reaches 4,096 retained records. At 128 sites,
4,096 initial live jobs are admitted despite 131,072 available physical source
blocks and 6,528 potential extraction places. The pinned case reaches 4,095 retained
completed records at 35 seconds while one cargo remains live; the head job's
89.5-second deadline is the first point when those IDs can retire (processed at
90 seconds by the 1-second controlled driver). Its final 8,223
distinct accepted units across 120 virtual seconds are turnover, not 8,223
concurrent tasks. No source, reservation or cargo is discarded by that pressure.

Across quiet controlled steps, clock changes and unrelated client edits caused
zero additional scheduler examinations. Dense matching examines up to 39 cached
warehouse candidates per accepted start in this matrix, versus one in the
dispersed layouts. Dense runs also produce many capacity-blocked attempts at
obligation/demand wakes. Their CPU is measured; the quiet-step result distinguishes
this bounded event work from continuous idle matching.

The completed-ID retention experiment is recorded in
[the retirement report](completed-delivery-retirement.md), preserving duplicate
recognition and coherent saves with this exact offered work, consumer interval and
client interests. At this baseline the active record cap remained 4,096 and the
warehouse/task image was limited to 2 MiB. Current format 15 uses
122 encoded bytes per quarry job plus 51 bytes per warehouse and a 48-byte header;
the historical format-14 baseline used 123 bytes per job. One hundred thousand
current jobs alone would require 12,200,048 encoded bytes before warehouse records.

The subsequent [production capacity report](worldwide-active-capacity.md) resolves
those count/wire bounds and measures ordinary local-host 1× execution. Sweep actual simultaneous jobs under the live driver
on a 4–8-core/32-GiB reference with rendering/streaming headroom. Profile candidate
filtering, retention-wake fanout, regional publication/cache resyncs and full task
capture under the same workload before selecting a different index or partitioned
executor. Long runs with world growth, mixed production/construction, client motion
and compaction remain follow-up workloads.
