# Production worldwide active-job capacity

The measurements below describe the format-15 capacity campaign. Current format 19
preserves the 131,072-task and 4,096-warehouse limits, adds durable pair directions,
and permits an 18 MiB warehouse image within the same 64 MiB save working limit.
See [current persistence measurements](../persistence-validation.md#format-19-normal-pair-verification)
for the full timed-task and all-participating-endpoint fixtures.

The production delivery ledger now admits **131,072 simultaneously active jobs**
and its canonical image permits **16 MiB**, using the existing format **15**.
The normal live service sustained at least **129,660 global active quarry jobs**
through each of two measured three-minute 1× windows on the local M4 Max, with
actual turnover, ordinary saves and exact paused reopen. No benchmark capacity
override was used.

This measures the quarry proxy for the design's **100,000 simultaneous operations
across the entire world**, counting eventual extraction, hauling, production and
building together. One quarry job counts once across extraction and hauling.
The local client receives its interested chunks; there is no per-client job quota
or receive/render target. These local, headless measurements do not establish
capacity on the proposed 4–8-core / 32-GB reference PC or for the full mixed economy.

## Production bounds

The earlier [capture](warehouse-task-capture.md) and
[regional publication](bounded-regional-publication.md) changes removed two
prerequisites independently. Their production limits stayed at 4,096 active jobs /
2 MiB. Their 100,000-job live probe reached the cap but dropped below 50,000 during
synchronized replacement waves. The new 131,072 ceiling leaves 31,072 active slots
above the design target; the wire cap accommodates that ceiling at the full
warehouse count:

```text
48-byte header + 51 * 4,096 warehouses + 122 * 131,072 active jobs
    = 16,199,728 bytes
16 MiB - 16,199,728 = 577,488 bytes of wire headroom
```

The shared delivery default applies to normal controlled, live, headless and
nonpersistent authority. Persistent creation and reopen obtain the same default
through the storage limits. Containers grow with actual rows rather than the
ceiling. Empty production images validate and restore with an allocator that
rejects its first allocation.

The warehouse cap remains **4,096**. Scheduler examinations/starts remain
**256/16 per pass**, with **128 due events per pass**, **256 pending commands**,
the existing **512 MiB terrain/zone live allowance**, **64 MiB save working
maximum** and **32 MiB output maximum**. The existing capture preflight can reduce
its output queue to fit that working maximum. Regional task leases retain their
independent 190,912-byte native maximum. No overload controller or HUD is added.

The production-count fixture uses 4,096 legal warehouses and 131,072 accepted
warehouse deliveries. The next start leaves stock, promises, obligations, revision
and issued IDs unchanged. Retiring a younger ID releases one slot immediately;
the replacement remains at the ceiling through encode, validation and restore.
It checks exact resource totals and a one-byte-too-small image rejection.

On this native build the fixture retains **53,649,504 requested bytes** for its
warehouse/ledger state, versus a 53,649,408-byte container estimate. Its two images
plus streaming validation peak at **33,251,424 bytes**, within the admitted
**33,480,800 bytes**. That fixture has warehouse cargo, so quarry deadline/source
and publication indexes are additional; the complete workload measurements below
include them. The historical 4,096-delivery native/capture fixtures now select
their old limits explicitly and retain their old byte expectations.

## Offered work and measurement

The staggered evidence was refreshed on `63e0d53` plus the executor-time warmup
fix. The synchronized, historical and setup-pressure cases do not use staggered
enables and retain their original runs. All cases use Zig **0.16.0**, native
arm64 **macOS 26.7.3**, ReleaseFast, on **Mac16,5, Apple M4 Max, 16 physical cores
(12 performance / 4 efficiency), 64 GB RAM**, without rendering. No reference PC
is available in this session. Compilation is outside every benchmark interval;
its separate RSS is present in the raw build summaries.

The same 2,304 real dense sites occupy a 48×48 grid at 32 m spacing. Each retains
the historical 16×16×4 stone geometry, 1,024 distinct source cells, 51 extraction
places, 18-second extraction and ordinary destination selection. Each supported
5×5 warehouse has the normal 100-unit replenishment target and 150-unit physical
capacity. The finite offered source total is **2,359,296 cells**. Accepted hauls
have their normal displacement-derived duration and food cost under the existing
unlimited-food model. This is a global ledger workload over the sites' chunk
regions, not 100,000 jobs in each region or a uniform sample of every world area.

The default synchronized case remains available with zero warmup/stagger. The
steady case adds a benchmark-only **45-second causal warmup**, spreading ordinary
quarry enables over its first **30 seconds** using a fixed hash of site ordinal.
The first site enables at zero. The enable callback compares its own executor
time to the warmup origin and selected delay; an admitted clock ahead of the
executor cannot enable a site early. A regression holds the admitted clock beyond
a site's deadline while executor time is before the origin, just before the
deadline, and exactly at it. No accepted task, timestamp, phase, cargo, reservation
or result is injected. Ordinary scheduling and varied accepted hauls give sites
different ages. Warmup admissions, handovers, consumed source and drained stock
remain in the cumulative resource accounting but outside measured turnover rates.
The local-observer run actually warms for 45.011 simulation seconds in 45.014 wall
seconds, making 169 samples and draining 64,771 handed-over units.

A counted downstream consumer takes only handed-over warehouse stock through the
real aggregate API and wakes ordinary demand. It runs at the sample cadence,
including warmup; source cells are never replenished or cargo reused. Full checks
scan every live job/source hole every five simulation seconds, with aggregate
checks between them. Every explicit capture and restored cut gets full checks.
All sample and consumer work stays in process CPU.

The three-minute live window uses the independent normal 1× clock, offers ten
ordinary client edits per simulation second plus an initial 512-edit burst, and
requests the normal save path every 60 wall seconds. The burst exceeds ordinary
256-slot ingress and retains first-attempt latency across `Busy` retries.
The observed run uses one client interested in **four adjacent chunk regions**;
the control uses zero task observers. Both retain the ordinary editor endpoint.
Joining and the filled capture happen paused, outside turnover timing.

Occupancy samples are independent of the cheap worker-owned extrema recorded at
**every accepted start and handover**, including the filled starting count and
the final paused/drained boundary. This exact minimum covers that measured
window only. The local run makes 671 coarse samples at **3.726 per simulation
second**, with actual interval min/mean/max **105/268.380/275 ms**,
versus 250 ms requested. The zero-observer control makes 672 samples at
**3.732/s**, with min/mean/max intervals **110/267.960/276 ms**.
The final interval can be shorter than the requested cadence. Both runs make
36 full checks during turnover. Transition extrema cover changes between all samples.

## Live results

| Measured turnover | One local observer | Zero observers |
| --- | ---: | ---: |
| Simulation / wall seconds | 180.101 / 180.114 | 180.100 / 180.114 |
| Process / sampling CPU seconds | 53.914 / 0.706 | 53.417 / 0.751 |
| Exact live minimum / maximum | 129,860 / 131,072 | 129,660 / 131,072 |
| Sampled live minimum / median / maximum | 130,117 / 131,015 / 131,072 | 130,568 / 131,020 / 131,072 |
| Samples at least 100,000 / total | 671 / 671 | 672 / 672 |
| New starts / extraction finishes / handovers | 808,938 / 792,609 / 809,479 | 808,422 / 791,530 / 808,948 |
| Starts / handovers per simulation second | 4,491.58 / 4,494.58 | 4,488.74 / 4,491.66 |
| Maximum processed-event age | 105 ms | 109 ms |
| Sampled due backlog / oldest age | 982 / 51 ms | 811 / 54 ms |
| Sampled pending commands / ingress maximum | 0 / 2 | 0 / 2 |
| Save requests during turnover | 3 | 3 |
| Final live / remaining source cells | 130,531 / 1,354,515 | 130,404 / 1,355,150 |
| Tracked peak through reopen | 607,150,262 B | 605,520,583 B |
| Test runner MaxRSS, as reported by Zig | 747M | 736M |

The local run records **1,618,417 live transitions**. Its exact minimum
occurs 60.137 simulation seconds into turnover. The control records
**1,617,370 transitions**, reaching its minimum at 60.175 seconds.
The exact minima and sampled minima are distinct populations: samples can miss
lower troughs. No occupancy below 100,000 occurs anywhere in either instrumented
window. This is stronger evidence than a filled count or coarse samples alone;
it is not an unmeasured long-duration guarantee. The local window accepts
new jobs equal to 6.17 times the configured ceiling and covers ten 18-second
extraction periods. Accepted haul maxima reach 82.5 seconds. Jobs continue to
finish and deliver useful output.

The work still pays for capacity wakes: the local run makes **52,415,915
scheduler examinations**, **23,487,806 attempts** and **22,675,491
capacity blocks**, with zero preparation failures. The control makes
52,311,641 examinations, 23,400,232 attempts and 22,587,216 capacity blocks.
Sampled waiting-at-capacity quarries peak at 2,253/2,192. Sampled due
backlogs clear rather than accumulate; the maximum client backlog of 512 is the
initial offered burst. This measured CPU does not by itself set an acceptable
target-PC processing delay or CPU budget. Repeated capacity wakes remain a
concrete future tuning opportunity: the local run performs
28.01 capacity blocks per handover. They measure hard-cap admission churn while
the common clock ran at 1× in this capacity measurement. The subsequent
[overload controller](world-clock-overload.md) distinguishes that churn from
sustained runnable/deadline lag and leaves healthy full-ledger waiting at 1×.

All **2,312 local-run client edits** complete, with **256 Busy retries**.
Admission p95/p99 is **7.293/7.563 ms** and authoritative-response p95/p99 is
**14.649/14.651 ms**, including retry and response-collection delay. The four-chunk
client initially has **415** unique current jobs and exactly converges to **519**
at the final paused cut. Its lifetime installed peak is **587**, including any
temporarily stale presentation state. These are actual local-view counts, not a
share assigned from the global target. It processes 8,992 task rows /
3,340,640 used-envelope bytes during turnover, with **0 resyncs**,
**98.597 ms pump CPU** and a largest allocated task packet of **95,600 bytes**.
The control completes 2,312 edits / 256 retries; admission p95/p99 is
7.330/7.572 ms and response p95/p99 is 14.450/14.452 ms. These fresh live
runs have timing-dependent outcomes and host variation. Their CPU/latency samples
do not isolate a causal observer cost; the historical controlled matrix checks
equal resource outcomes under identical controlled scheduling.

## Capture, reopen and accounting

The local filled cut has 131,072 live jobs and a **16,108,336-byte** image.
Its capture uses **97.264 ms executor CPU** and **198.675 ms through durable
ACK**, at exactly 64 MiB admitted working memory, with the output queue reduced to
**18,843,137 bytes**. No working or output maximum is raised.

All three periodic requests complete. Before its final explicit capture the
local run accounts for tracked prior intent 5, taking **70.367 ms** in the prior-save
wait, then commits durable sequence **6**. That wait is separate from its
**18.422 ms capture CPU / 51.878 ms through ACK**. The final codec image is
**16,042,334 bytes**; actual captured warehouse bytes are 16,042,334. The capture contains
one newly dirty terrain source and no new zone image after the last periodic
capture. Store open and complete service restore take **4,115.242 / 438.047
ms wall time**, respectively.

The normally reopened service starts paused with exact saved time
**225,127 ms + 394,458 ns**, all 130,531 active jobs and the same source
cells, phases, cargo, promises, extraction slots, obligations and stock.
Re-encoding must equal stored canonical task bytes, including every accepted
schedule, while renewed runtime sessions stay outside that encoding. Reopen and
verification earn no offline progress. The control also reaches sequence
6, restoring 130,404 jobs and 1,355,150 remaining cells at exactly
225,137 ms + 603,792 ns. Its capture/open/restore timings are in the raw log.

At every checked cut:

```text
remaining source + distinct accepted cargo = initial source
stock + drained handed-over stock = cumulative handovers
incoming = cargo = promises = live jobs = quarry/warehouse obligations
occupied extraction places = jobs still extracting
```

The local final cut has **1,004,781 distinct accepted units**, **874,182 drained**,
**68 stock**, **130,531 incoming/live cargo** and **1,354,515 unmined cells**.
Each retained source is physically absent. No cargo becomes stock before handover.
Tracked allocations include spare capacity, source/phase/publication indexes,
fixture, service, clients, stores and captures. They exclude allocator metadata,
cached heap pages, stacks and OS objects, so they are not RSS. The narrower
terrain/zone live allowance peaks at **322,170,240 bytes** in this run.

## Synchronized and setup pressure

The synchronized workload remains separate from steady-state measurement: omit
both warmup/stagger options. Its phase waves exercise burst admission and
replacement. The 2,304-site live replay fills **117,504** initial jobs and advances
**65.057 simulation seconds in 65.078 wall seconds**, using **7.002 process CPU
seconds**. Its exact live minimum/maximum is **117,504/131,072**, with sampled
minimum/median/maximum **117,504/130,980/131,072**. All **244** samples exceed
100,000 during this shorter window. It accepts **259,695** new jobs, processes
**259,695 extraction finishes** and **248,138 handovers**, with **10,800** sampled
due events at the largest wave and **78 ms** maximum processed-event age.

That case completes its one periodic save, captures/reopens **129,061 live jobs**
and **1,982,097 unmined cells**, and retains zero cargo/accounting error. Its 126
quiet probes cause zero scheduler examinations. Its actual sampling frequency is
**3.751/s**, with min/mean/max intervals **55/266.607/278 ms**; tracked peak through
reopen is **599,594,680 bytes**. This 65-second burst result does not establish
uninterrupted occupancy beyond that measured interval. The longer warmed windows
exercise repeated replacement separately.

An optional **4,096-paired-site** setup exceeds the unchanged 512 MiB terrain/zone
allowance before any task admission or seed capture. The failure-only diagnostic
records **4,096 registered warehouses**, **3,743 registered quarries**,
**536,771,028 live used bytes**, **536,804,412 peak bytes**, the **536,870,912-byte
limit**, and one allocation rejection. The `OutOfMemory` refusal releases the
disposable fixture and all tracked allocations; it is an expected failed pressure
probe, separate from passing performance runs. No budget is enlarged to admit it.
Independent source/terrain admission still applies alongside the larger ledger
and wire limits. The full-count native/codec test separately covers all 4,096
warehouses with 131,072 valid delivery records.

## Reproduction and checks

Raw output: [controlled warmup pilot](worldwide-active-capacity-controlled.txt),
[normal live local client](worldwide-active-capacity-live-local.txt), and
[normal live zero-observer control](worldwide-active-capacity-live-none.txt).
The [synchronized live stress](worldwide-active-capacity-live-synchronized.txt)
omits warmup/stagger, selects 65,000 ms turnover and zero observers, and retains
the other live sampling/edit options.
The [setup pressure refusal](worldwide-active-capacity-setup-boundary.txt) retains
the expected failing command and its diagnostic.
Each log records its command; capacity override fields are both zero for these runs.
The [explicit historical matrix](worldwide-active-capacity-historical.txt) retains
4,096 / 2 MiB limits and zero warmup. Its zero/four-active/four-slow 128-site dense
cases still agree on **20,444 distinct accepted units**, **16,348 handovers**,
**4,096 live jobs** and **110,628 remaining cells**, matching the preceding
retirement/capture results. Every matrix cut reopens and both observer modes
converge exactly.

```sh
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-sites=2304 -Dquarry-warmup-ms=45000 -Dquarry-stagger-ms=30000 \
  -Dquarry-duration-ms=180000 -Dquarry-step-ms=250 \
  -Dquarry-report-ms=10000 -Dquarry-full-sample-ms=5000 \
  -Dquarry-observers=active -Dquarry-clients=1 -Dquarry-observer-sites=4 \
  -Dquarry-realtime=true -Dquarry-client-period-ms=100 -Dquarry-client-burst=512 \
  -j3 --summary all
# Repeat with -Dquarry-observers=none for the same global load without task observers.

# Explicit historical workload; no warmup or staggering.
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-suite=true -Dquarry-clients=4 \
  -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 -j3 --summary all
```

An isolated writable global cache can be supplied as
`--global-cache-dir /private/tmp/zig-engine-worldwide-capacity-cache`.
The controlled pilot covers 45 warmup / 60 turnover simulation seconds at the
same production caps: 291,401 handovers, exact minimum 129,038 live jobs, 240/240
samples at 131,072, and successful capture/reopen. Its 6.799× controlled-time ratio
is not a real-time or reference-PC result.

Focused checks cover the production boundary and resource-preserving refusal,
younger-ID retirement/reuse, exact image size and preparation bound, empty-state
lazy allocation, causal staggered enables, light/full scan agreement, a live trough
deliberately hidden between coarse samples, and executor/admitted-clock separation
at staggered enable deadlines. Existing clock, failed-save,
held-writer, publication and coherent-reopen checks remain in place. Large
performance runs remain opt-in.

At the code/evidence freeze:

```sh
zig build test-warehouse test-persistence test-world-service \
  -Doptimize=ReleaseSafe -Dtest-filter=warehouse -j3 --summary all
zig build test-quarry-scheduler test-quarry-supply test-quarry-observation \
  test-quarry-workload -Doptimize=ReleaseSafe -j3 --summary all
zig build test-world-service -Doptimize=ReleaseSafe \
  -Dtest-filter='durable quarry' -j3 --summary all
zig build test-quarry-workload -Doptimize=ReleaseSafe -j3 --summary all
zig build -j3 --summary all
zig build test -j3 --summary all
```

The focused runs pass **155 checks with one expected ReleaseFast measurement
skip**, **785/785 checks**, **18/18 durable-quarry checks**, and a final
**18/18 checks in the harness run**, respectively.
Imported checks overlap and should not be summed. The normal Debug build passes
**25/25 steps**. The default Debug full suite passes **64/64 steps**, with
**5,677 tests passed and 8 skipped** (5,685 total). Formatting, `git diff --check`,
all changed-document local links and exactly one EOF newline in each new measured
log are checked.

Mixed production/building, rendering and streaming pressure, longer world growth,
compaction and reference-hardware measurements remain follow-up work; this capacity
change does not close those requirements. Subsequent slices implement
[quarry overload control](world-clock-overload.md) and
[measured-speed feedback](simulation-speed-indicator.md).
