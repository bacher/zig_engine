# Automatic quarry workload baseline

The first scaling limit is the existing **4,096 retained-delivery records**, before
this quarry workload saturates the measured CPU. Completed records count against
that limit while an earlier delivery remains unfinished. A long first delivery
left **4,095 completed records behind one live cargo** at 35 simulation seconds;
the first delivery was due at 89.5 seconds. Raising the offered source count above
100,000 blocks did not produce 100,000 simultaneous tasks.

This is the first workload/baseline part of milestone 6. It measures the automatic
quarry prototype and identifies the next experiment. Clock slowdown, overload UI,
retirement changes and larger production limits remain separate changes.

## Reproduction

Use Zig 0.16.0 and an otherwise idle machine. The benchmark is opt-in and requires
`ReleaseFast`; it is excluded from `zig build test`. Each case creates and removes
a disposable current-format world. It needs no window, GPU, assets or existing save.

```sh
# One modest case, or the complete controlled-time matrix.
zig build bench-quarry-workload -Doptimize=ReleaseFast
zig build bench-quarry-workload -Doptimize=ReleaseFast -Dquarry-suite=true -Dquarry-clients=4 -j3 --summary all

# Select geometry, observation and offered work independently.
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-sites=128 -Dquarry-pattern=pinned -Dquarry-duration-ms=120000
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-sites=128 -Dquarry-observers=slow -Dquarry-clients=4

# Ordinary independent live driver, 1x time, a real 60-second autosave,
# ten offered client edits per simulation second, and an initial retry burst.
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-sites=128 -Dquarry-observers=active -Dquarry-realtime=true \
  -Dquarry-duration-ms=65000 -Dquarry-step-ms=250 \
  -Dquarry-client-period-ms=100 -Dquarry-client-burst=512 -j3 --summary all
```

`-Dquarry-pattern` accepts `dense`, `dispersed`, `long`, or `pinned`.
`-Dquarry-observers` accepts `none`, `active`, or `slow`; `-Dquarry-clients`
selects 1–16 consumers when enabled. The default is 16 dense sites, no consumers,
120,000 simulation milliseconds and a 1,000 ms controlled step. The default
`-Dquarry-seed=1364008998` fixes the flat generator's floor. Geometry, source
ordering, material and offers are deterministic; the disposable world/session IDs
are random and do not select work. `-Dquarry-suite=true` runs 1/16/64/128 sites for
both density patterns, 128 long-haul and pinned sites, then active/slow clients.
The suite checks the observed cases against the unobserved resource outcome.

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

The only terrain setup shortcut places constructed pallets directly in generated
air, supported by the generated stone floor. Real warehouse recognition, clearance
and support checks run afterward. All quarries pass real authority certification
and transfer physical contents into simulation ownership. Setup is saved before
measurement. The timed path uses the ordinary persistent service, automatic
scheduler, physical source removal, extraction/arrival heap, cargo custody,
warehouse incoming reservations and stock handovers, with all shipping limits.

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
  warehouses and retained completed IDs. Synchronous capture CPU/wall time,
  terrain/zone payloads and time through durable acknowledgement are distinct.
- `quarry_restore`: store open and complete service construction are timed
  separately. The ordinary game constructor restores paused. The durable time,
  source count, job phases, retained records, cargo/promises, slots, obligations
  and stock are checked against the saved cut, without offline progress.

Controlled time runs as fast as completed work permits and waits for both
scheduler quiescence and due obligations before advancing again. A 1,000 ms step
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

## Initial result and next experiments

The measured host is **Mac16,5, Apple M4 Max, 16 physical cores, 64 GiB RAM**, native
arm64 macOS, using the tracked SMP allocator. This exceeds the proposed **4–8-core,
32-GiB whole-machine** reference and has no rendering load. The benchmark does not
establish a target-PC budget, a mixed-economy result or 100,000 simultaneously
active tasks at 1x. Its high controlled-time `sim_per_wall` values cannot establish
that claim either.

The recorded runs were made on 2026-12-02 in a worktree based on `1ee816f` (#94).
Raw output: [controlled matrix](quarry-workload-release-fast.txt) and
[live driver](quarry-workload-realtime.txt). Build compilation and its separate
compiler RSS are outside all reported benchmark intervals.

Each controlled row covers 120 simulation seconds after the separate fill. CPU is
aggregate process time, not elapsed wall time. The allocation peak is the case's
high-water mark through turnover, including earlier setup/capture; final capture
and restore can increase it further. These runs never approach CPU saturation.

| Sites | Geometry | Regional clients | Fill live | Peak live | New starts / sim s | Handovers / sim s | CPU ms | Tracked peak MiB |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | dense | 0 | 51 | 100 | 2.55 | 2.28 | 18 | 2.51 |
| 1 | dispersed | 0 | 51 | 100 | 2.55 | 2.28 | 8 | 2.51 |
| 16 | dense | 0 | 816 | 1,600 | 40.23 | 33.69 | 52 | 8.26 |
| 16 | dispersed | 0 | 816 | 1,600 | 40.80 | 36.40 | 33 | 6.18 |
| 64 | dense | 0 | 3,264 | 4,096 | 103.07 | 102.34 | 97 | 18.28 |
| 64 | dispersed | 0 | 3,264 | 4,096 | 109.33 | 102.40 | 77 | 18.12 |
| 128 | dense | 0 | 4,096 | 4,096 | 102.43 | 102.50 | 113 | 30.01 |
| 128 | dispersed | 0 | 4,096 | 4,096 | 102.40 | 102.40 | 72 | 29.73 |
| 128 | long | 0 | 4,096 | 4,096 | 34.13 | 34.13 | 37 | 35.51 |
| 128 | pinned | 0 | 4,096 | 4,096 | 34.39 | 66.11 | 66 | 29.88 |
| 128 | dense | 4 active | 4,096 | 4,096 | 102.43 | 102.50 | 249 | 52.16 |
| 128 | dense | 4 slow | 4,096 | 4,096 | 102.43 | 102.50 | 190 | 103.73 |

Zero/four-active/four-slow dense cases finish with the same 16,387 distinct cargo
units, 12,300 handovers, 4,087 live jobs and 114,685 remaining source blocks. This
equality is checked by the suite, independently of the observer cache's freshness.
The four active clients generated 5,163 resyncs and 47,628,536 task-owned bytes;
the four slow clients generated zero resync requests and 11,859,232 such bytes.
Coalescing and fewer consumed intermediate changes can make a slow client cheaper
in CPU while retaining more memory. These counts are observations of this matrix,
not an attribution of which transport mechanism caused each difference.

Representative final-cut capture/restore samples, with no regional clients:

| Case | Live / retained jobs | Task image bytes | Task codec CPU ms | Capture CPU ms | Durable wall ms | Store open wall ms | Service restore wall ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 dense site | 84 / 101 | 12,522 | 0.034 | 0.110 | 6.067 | 27.030 | 0.387 |
| 128 dense sites | 4,087 / 4,096 | 510,384 | 0.447 | 3.764 | 13.052 | 170.701 | 35.887 |
| 128 pinned sites | 290 / 4,096 | 510,384 | 0.377 | 3.875 | 13.067 | 152.709 | 23.125 |

The pinned case's small live count does not shrink its retained task image. The
matrix runner reported `MaxRSS:195M` for its whole process; its separate compiler
reported `MaxRSS:1G`. Neither is a simulation-only allocation measurement.

The live sample advanced **65.019 simulation seconds in 65.020 wall seconds**,
using **1.163 process CPU seconds**, including 0.298 seconds in sampling and 0.106
seconds in client task-package pumping. Its measured clock ratio was 1.000x.
After a separate 4,096-job fill, that window accepted **4,200 new jobs**, finished
**8,192 extractions**, and performed **8,073 stock handovers**. Its window averages
were 64.60 starts and 124.16 handovers per simulation second; handovers include
the initially accepted cohort. There were 8,296 distinct accepted cargo units in
total, 223 still live, 122,776 unmined blocks, and no undelivered cargo credited as
stock. The normal 60-second autosave completed: one request and durable sequence 3
after the two setup/fill captures. Maximum processed-event age was 54 ms, and the
sampled due-event backlog reached 256.

All **1,162 client edits** completed. The 512-edit initial burst generated 256
`Busy` retries. First-attempt-to-enqueue p95/p99 was **7.428/7.554 ms**; response
p95/p99 was **14.626/14.627 ms**. These are this offer pattern's samples, including
retry delay; they do not establish latency under a CPU-saturated economy.

The normally pumped regional client requested **2,033 resyncs**, received 75,637
task rows and 14,549,704 task-owned bytes, and still had a sampled 275 replicas
against 223 authoritative live jobs at the final cut. Further convergence was not
timed. This is a material scaling cost despite low CPU and correct resource
outcomes. The small terminal cache advancing the global cut across many regions
is a possible cause; that attribution is a hypothesis, not an isolated measurement.
Publication construction, cache application, baseline replacement and resync traffic
are included in process CPU, but there is no publication-only CPU attribution.
Fixes to the observation transport belong in a separate PR with this workload.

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

The next independently reviewable experiment should address completed-ID retention
while preserving duplicate recognition and coherent saves, then repeat this exact
offered work, consumer interval and client interests. Raising just the record cap
would conceal the pinned-completion problem. Other unchanged bounds will also
matter: the warehouse/task image is limited to 2 MiB, with 123 encoded bytes per
quarry job plus 51 bytes per warehouse and a 48-byte header. One hundred thousand
jobs alone would require 12,300,048 encoded bytes before warehouse records.

After resolving that bound, sweep actual simultaneous jobs under the live driver
on a 4–8-core/32-GiB reference with rendering/streaming headroom. Profile candidate
filtering, retention-wake fanout, regional publication/cache resyncs and full task
capture under the same workload before selecting a different index or partitioned
executor. Long runs with world growth, mixed production/construction, client motion
and compaction remain follow-up workloads.
