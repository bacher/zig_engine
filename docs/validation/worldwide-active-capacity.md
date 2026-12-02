# Production worldwide active-job capacity

The production delivery ledger now admits **131,072 simultaneously active jobs**
and its canonical image permits **16 MiB**, using the existing format **15**.
The normal live service sustained more than **129,400 global active quarry jobs**
through each of two measured three-minute 1× windows on the local M4 Max, with actual turnover,
ordinary saves and exact paused reopen. No benchmark capacity override was used.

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

Runs are based on `c3b0118` (#98) plus this capacity change, Zig **0.16.0**, native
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
The first site enables at zero; the others enable at the first sampling turn
after their selected delay. No accepted task, timestamp, phase, cargo, reservation
or result is injected. Ordinary scheduling and varied accepted hauls give sites
different ages. Warmup admissions, handovers, consumed source and drained stock
remain in the cumulative resource accounting but outside measured turnover rates.
The local-observer run actually warms for 45.013 simulation seconds in 45.019 wall
seconds, making 169 samples and draining 64,706 handed-over units.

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
window only. The local run makes 672 coarse samples: **3.732 samples per simulation
second**, actual interval mean/max **267.930/279 ms**, versus 250 ms requested.
Its minimum interval is **0 ms**, a repeated worker-time sample while the separate
clock sample is ahead; this does not establish an additional elapsed interval.
The transition extrema cover changes between all these samples.
The zero-observer control makes 634 samples at **3.521 per simulation second**,
with actual interval min/mean/max **116/284.038/301 ms**; its final interval can be
shorter than the requested cadence. Both runs make 36 full checks during turnover.

## Live results

| Measured turnover | One local observer | Zero observers |
| --- | ---: | ---: |
| Simulation / wall seconds | 180.098 / 180.112 | 180.096 / 180.109 |
| Process / sampling CPU seconds | 53.284 / 0.679 | 52.609 / 0.757 |
| Exact live minimum / maximum | 129,903 / 131,072 | 129,434 / 131,072 |
| Sampled live minimum / median / maximum | 129,903 / 131,012 / 131,072 | 130,242 / 131,049 / 131,072 |
| Samples at least 100,000 / total | 672 / 672 | 634 / 634 |
| New starts / extraction finishes / handovers | 808,698 / 792,090 / 809,123 | 808,567 / 791,822 / 809,119 |
| Starts / handovers per simulation second | 4,490.32 / 4,492.68 | 4,489.64 / 4,492.71 |
| Maximum processed-event age | 100 ms | 113 ms |
| Sampled due backlog / oldest age | 591 / 54 ms | 709 / 58 ms |
| Sampled pending commands / ingress maximum | 0 / 2 | 0 / 2 |
| Save requests during turnover | 3 | 3 |
| Final live / remaining source cells | 130,545 / 1,354,820 | 130,520 / 1,354,819 |
| Tracked peak through reopen | 607,006,574 B | 605,866,672 B |
| Test runner MaxRSS, as reported by Zig | 721M | 744M |

The local run records **1,617,821 live transitions**. Its exact minimum occurs
60.159 simulation seconds into turnover, close to the first periodic capture.
The control records **1,617,686 live transitions** and reaches its minimum at
60.193 seconds; the samples miss that lower trough. No occupancy below 100,000
occurs anywhere in either instrumented window. This is
stronger evidence than a filled count or coarse samples alone. It is not an
unmeasured long-duration guarantee. The window completes more than six ledger-sized
cohorts and ten 18-second extraction periods. Accepted haul maxima reach 82.5
seconds; this is real ongoing useful work rather than permanently retained cargo.

The work still pays for capacity wakes: the local run makes **52,387,197 scheduler
examinations**, **23,538,981 attempts** and **22,725,200 capacity blocks**, with zero
preparation failures. The control makes 51,243,301 examinations, 23,073,440 attempts
and 22,260,759 capacity blocks. Sampled waiting-at-capacity quarries peak at
2,240/2,208. Sampled due backlogs clear rather than accumulate; the
maximum client backlog of 512 is its initial offered burst. This measured CPU
does not by itself set an acceptable target-PC processing delay or CPU budget.
Repeated capacity wakes are a concrete future tuning opportunity: roughly 22
million capacity blocks accompany only 809,000 handovers. They measure hard-cap
admission churn while the common clock still runs at 1×. A future overload
controller must distinguish that pressure from actual clock slowdown or event lag.

All **2,312 local-run client edits** complete, with **256 Busy retries**.
Admission p95/p99 is **7.213/7.448 ms** and authoritative-response p95/p99 is
**14.521/14.523 ms**, including retry and response-collection delay. The four-chunk
client initially has **419** unique current jobs and exactly converges to **623**
at the final paused cut. Its lifetime installed peak is **655**, including any
temporarily stale presentation state. These are actual local-view counts, not a
share assigned from the global target. It processes 9,168 task rows / 3,370,944
used-envelope bytes during turnover, with **zero resyncs**, **98.530 ms pump CPU**
and a largest allocated task packet of **95,968 bytes**.
The zero-observer control also completes 2,312 edits / 256 retries; its admission
p95/p99 is 8.411/8.612 ms and response p95/p99 is 16.953/23.655 ms. These fresh live
runs have timing-dependent outcomes and host variation. Their CPU/latency samples
do not isolate a causal observer cost; the historical controlled matrix checks
equal resource outcomes under identical controlled scheduling.

## Capture, reopen and accounting

The local filled cut has 130,970 live jobs and a **16,095,892-byte** image. Its
capture uses **95.630 ms executor CPU** and **193.306 ms through durable ACK**,
at exactly 64 MiB admitted working memory, with the output queue reduced to
**18,868,451 bytes**. No working or output maximum is raised.

All three periodic requests are checked. At turnover end the third save is still
finishing; the final explicit capture waits **66.342 ms** for prior intent 5,
then commits durable sequence **6**. That waiting time is separate from its
**17.828 ms capture CPU / 39.882 ms through ACK**. The final task image is
**16,044,042 bytes**, with only one newly dirty terrain source and no new zone
image after the just-completed periodic capture. Store open and complete service
restore take **4,633.238 / 439.251 ms wall time**, respectively.

The normally reopened service starts paused with the exact saved time
**225,120 ms + 848,542 ns**, all 130,545 active jobs and the same source cells,
phases, cargo, promises, extraction slots, obligations and stock. Re-encoding its
task state must equal the stored canonical bytes, including every accepted
schedule, while renewed runtime sessions stay outside that encoding. Reopen and
verification earn no offline progress.
The control likewise waits for prior intent 5 and reaches sequence 6; it restores
130,520 live jobs and 1,354,819 remaining cells at exactly 225,154 ms + 310,208 ns.
Its final capture/open/restore samples are in the raw log.

At every checked cut:

```text
remaining source + distinct accepted cargo = initial source
stock + drained handed-over stock = cumulative handovers
incoming = cargo = promises = live jobs = quarry/warehouse obligations
occupied extraction places = jobs still extracting
```

The local final cut has **1,004,476 distinct accepted units**, **873,667 drained**,
**264 stock**, **130,545 incoming/live cargo** and **1,354,820 unmined cells**.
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
samples at 131,072, and successful capture/reopen. Its 7.420× controlled-time ratio
is not a real-time or reference-PC result.

Focused checks cover the production boundary and resource-preserving refusal,
younger-ID retirement/reuse, exact image size and preparation bound, empty-state
lazy allocation, causal staggered enables, light/full scan agreement and a live
trough deliberately hidden between coarse samples. Existing clock, failed-save,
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
zig build -j3 --summary all
zig build test -j3 --summary all
```

The focused runs pass **155 checks with one expected ReleaseFast measurement
skip**, **784/784 checks**, and **18/18 durable-quarry checks**, respectively.
Imported checks overlap and should not be summed. The normal Debug build passes
**25/25 steps**. Formatting, `git diff --check`, all changed-document local links
and exactly one EOF newline in each new measured log are checked. The default
full suite runs after this freeze and its result is recorded before delivery.

Mixed production/building, rendering and streaming pressure, longer world growth,
compaction, overload control and reference-hardware measurements remain follow-up
work; this capacity change does not close those requirements.
