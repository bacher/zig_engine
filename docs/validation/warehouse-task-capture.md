# Warehouse task capture headroom

Larger active-task and image limits alone were insufficient for the next quarry
scale experiment. A real automatic workload admitted **100,000 live jobs**, but
its filled-state capture failed `WorkingCapacityExceeded` under the ordinary
**64 MiB working budget**. Store validation was constructing another live ledger,
warehouse discovery index and quarry deadline heap just to check the byte image.

Store now validates the canonical task rows in one streaming pass, using sorted
warehouse records for endpoint lookup and aggregate accounting. It retains no
second task ledger or deadline heap. The same 100,000-job filled cut captures and
reopens under the unchanged working budget.

This report records #97's capture prerequisite. At that revision the production
defaults remained **4,096 active deliveries, 4,096 warehouses and
2 MiB warehouse-image bytes**. Format **15**, the admission rules, scheduler and
deadline budgets, regional publication, common clock and overload behavior stay
the same in that experiment. Larger populations below use explicit benchmark-only
overrides. The later [production capacity report](worldwide-active-capacity.md)
records the new defaults and normal-path live measurements.

## Validation and memory contract

Capture, base creation/open and WAL recovery share the image validator. It uses
the same header, warehouse and task readers as service restore, and the same
per-delivery custody checks as the live ledger. It checks exact image length,
supported tags/materials, sorted nonzero IDs, issuance/retirement accounting,
warehouse geometry and stock capacity, endpoint lifetimes and materials, cargo
and promises, schedules/phases, and all warehouse incoming/obligation totals.

Warehouse envelope checks use the existing symmetric compatibility rule. One
exact array of warehouse records and aggregates is retained while a second array
of at most eight chunk references per warehouse is sorted and checked. There are
no growing scratch maps, historical-ID walks or per-task scratch allocations.
Endpoint lookup is a binary search of sorted warehouse IDs. On this native build
the warehouse/aggregate entry is 80 bytes and a claim reference is 16 bytes.
The maximum comes from `warehouse_claims.max_chunks_per_warehouse`, shared by the
geometry containers, validator allocation, scratch reservation and boundary tests.

Service restore still builds the actual live ledger, extraction counts and
deadline heap once. It still checks the saved tasks against the coherent world:
removed source cells, source uniqueness/layer, extraction places, phase versus
world time, supply reach, selected endpoint and travel cost. Those terrain/zone
checks belong to service restoration and were never Store byte-image checks.
Derived deadlines remain reconstructed data, not an independently saved field.

The additional preparation reservation is the maximum of three non-overlapping
phases:

```text
live aggregate validation: 512 + 4 * warehouses * (8-byte key + 8-byte counts + metadata byte)
encoding sorted IDs:        8 * (warehouses + active deliveries)
image validation:          warehouses * (80 + 8 * 16) bytes on this native build
```

The aggregate-table allowance covers its once-reserved 80%-load hash table,
power-of-two rounding, minimum capacity, header and alignment. Encoding frees
that table before allocating its two sorted ID arrays. The reservation separately
retains the existing **two encoded images** for frozen capture and Store
replacement. Terrain, zones, construction, manifests, writer output and pending
work retain their existing accounting; no global budget was raised or borrowed.
Arrays follow actual counts, including zero counts, rather than configured caps.

At #97's shipping full-count fixture (4,096 warehouses, 4,096 live tasks and eight
claim chunks per warehouse), the image remains **708,656 bytes**. The allocation
meter measures **774,192 bytes** of extra encoding peak and **2,269,280 bytes**
for two images plus validation, exactly within the new admitted bound. The prior
reservation was 14,000,736 bytes. These are requested allocation bytes, excluding
allocator headers, cached heap pages, stacks, OS objects and process RSS.

## Controlled capacity probes

Zig 0.16.0, ReleaseFast, native arm64 macOS on the **16-core Apple M4 Max / 64 GiB**
development host, without rendering. This exceeds the proposed 4–8-core / 32-GB
whole-machine reference. Compilation and its separate RSS are outside benchmark
intervals. Single runs are samples, not percentile CPU budgets or a performance
threshold.

All probes use the real persistent service, certified quarries, automatic
admission, physical source removal, extraction and handover, warehouse demand,
client endpoint and coherent save/reopen. Each ordinary site offers 1,024 distinct
natural-stone cells and 51 extraction places. A counted downstream consumer takes
only handed-over stock at the sample interval and wakes normal demand. No accepted
task, deadline, promise or completion is injected. Full resource checks run at
each sample and each restored cut. Disposable worlds and all tracked allocations
are released after each case.

The before probes ran at `3793990` with only benchmark cap overrides and reporting
added. With 2,048 dense sites and limits of 100,000 active tasks / 16 MiB image bytes,
automatic admission filled exactly 100,000 live jobs. The **12,304,496-byte** image
fit its explicit byte cap. Its former warehouse-only working reservation was:

```text
2 * 12,304,496 + 512 + 2048 * 2048 + 100000 * 1024
    = 131,203,808 bytes
```

That already exceeded 64 MiB before terrain, zone or output memory. The failure
preceded turnover, so it established neither useful 100,000-task throughput nor
successful durable capture.

After this change the same filled shape needs an **816,384-byte** preparation
allowance. Capture reserves exactly 64 MiB by applying the already-existing
bounded output-queue reduction, from 32 MiB to **28,047,407 bytes**. Filled capture
takes **75.041 ms executor CPU**, **158.094 ms to durability**, then proceeds
normally. At the final cut it saves and restores the same 100,000 jobs and
1,598,718 remaining source cells. Final capture takes 68.652 ms executor CPU;
store open and complete service restore take 2,121.159 and 393.608 ms wall time.

| Probe | Initial live | Peak live | Final live | New starts / handovers in 120 sim s | Turnover process CPU s | Tracked peak through reopen |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Before, 128 dense, explicit 4,096 / 2 MiB | 4,096 | 4,096 | 4,096 | 16,348 / 16,348 | 0.175 | 33,076,338 B |
| After, 128 dense, explicit 4,096 / 2 MiB | 4,096 | 4,096 | 4,096 | 16,348 / 16,348 | 0.155 | 31,950,394 B |
| Before, 512 dense, explicit 100,000 / 16 MiB | 26,112 | 51,200 | 46,988 | 155,461 / 134,585 | 1.148 | 167,457,313 B |
| After, 512 dense, explicit 100,000 / 16 MiB | 26,112 | 51,200 | 46,988 | 155,461 / 134,585 | 1.245 | 157,917,034 B |
| After, 2,048 dense, explicit 100,000 / 16 MiB | 100,000 | 100,000 | 100,000 | 398,434 / 398,434 | 43.659 | 500,568,519 B |

All 120 one-second settled samples in the after case contain 100,000 live jobs.
This is sustained **controlled-time** concurrency, not a real-time result. Its
120 simulation seconds take 43.600 wall seconds. The 500 ms maximum processed
event age is the one-second driver's deadline quantization. Settled samples have
no overdue events. The many capacity wakeups remain a separate cost: 6,434,595
scheduler examinations and 3,460,680 admission attempts in this interval.

The 512-site before case captures 46,988 live jobs at its final cut; its 51,200
peak is not a measured 51,200-job capture. Distinct starts/handovers are turnover
counts and are separate from the live population. Tracked allocation totals
include fixture, service, clients, stores and capture buffers, and are not RSS.

The historical 1/16/64/128-site matrix still covers sparse and dense layouts,
long-haul and pinned jobs, zero-job seed captures, and zero/four-active/four-slow
observers. All three 128-site dense observer cases agree on 20,444 distinct cargo
units, 16,348 handovers, 4,096 live jobs and 110,628 remaining cells. All quiet
probes perform zero extra scheduler examinations. Every saved cut reopens.

Matched unobserved final-cut capture samples show the tradeoff without claiming a
uniform CPU improvement:

| Matched cut | Live tasks | Image bytes | Capture CPU ms, before → after | Durable wall ms, before → after | Store-open wall ms, before → after | Service-restore wall ms, before → after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 128 dense sites | 4,096 | 506,288 | 4.210 → 3.955 | 13.401 → 13.188 | 214.848 → 122.083 | 46.256 → 24.151 |
| 512 dense sites | 46,988 | 5,758,696 | 17.318 → 18.275 | 49.205 → 51.907 | 633.954 → 499.946 | 139.977 → 125.004 |

These single-run timings include storage and host variation. Capture's synchronous
encoder still checks the authoritative state; the memory reduction removes the
writer's disposable live reconstruction. The harness also adds an empty-heap
measurement fast path and optional light sampling, so these results are not an
isolated simulation-CPU comparison.

## Live-clock probe and remaining limits

The live probe offers 2,048 dense sites, a 100,000-active / 16-MiB experimental
cap, one client watching **four adjacent site chunks**, ten ordinary edits per
simulation second and an initial 512-edit retry burst. Its independent live clock
runs for 125 simulation seconds. Handed-over stock is withdrawn every nominal
250 ms sample; accepted cargo is never withdrawn. The finite 2,097,152 source
cells are not replenished, and ample unmined source remains throughout the run.
There is no warm-up or staggered population: the initial synchronized cohort is
retained as an admission/phase stress case.

Two runs separate heavy monitoring from service work. The first independently
checks every live cargo and source hole at every sample. The second uses fixed
start/finish/handover counters and the warehouse/quarry aggregates between full
checks every five seconds; filled, final and restored cuts always get full checks.
Heap pressure counts skip the scan when the earliest event is in the future.
All sampling CPU remains included in process CPU and is separately reported.
Occupancy min/median/max, sample count and at-cap count all describe turnover
samples only; the filled cut is separate. An empty turnover population reports
`null` for all three occupancy values and zero counts. The retained runs below
actually sampled their published extrema, so the review correction aligning
these populations does not change their recorded values.

| Measurement | Full validation each sample | Full validation every 5 s |
| --- | ---: | ---: |
| Simulation / wall seconds | 125.249 / 125.255 | 125.046 / 125.052 |
| Measured clock ratio | 1.000× | 1.000× |
| Process CPU / sample CPU seconds | 48.385 / 7.638 | 37.273 / 0.362 |
| Live jobs, sampled min / median / max | 49,603 / 100,000 / 100,000 | 49,184 / 100,000 / 100,000 |
| Samples at cap / total | 325 / 465 | 329 / 467 |
| New starts / extraction finishes / handovers | 358,646 / 402,045 / 399,749 | 357,597 / 402,116 / 399,891 |
| Final live / extracting / hauling | 58,897 / 56,601 / 2,296 | 57,706 / 55,481 / 2,225 |
| Maximum processed-event age | 535 ms | 162 ms |
| Sampled max due events / oldest age | 9,712 / 119 ms | 8,336 / 75 ms |
| Completed edits / Busy retries | 1,763 / 256 | 1,762 / 256 |
| Edit admission p95 / p99 | 7.291 / 7.444 ms | 7.289 / 7.456 ms |
| Edit response p95 / p99 | 31.374 / 45.184 ms | 19.332 / 29.812 ms |
| Tracked peak through reopen | 503,902,828 B | 503,663,805 B |

**Neither run sustains 100,000 continuously active jobs at 1×.** In the lighter
run, 329 of 467 samples reach the cap, but the population falls below 50,000 near
the final synchronized handover wave. At 117.154 seconds it has 50,540 live jobs;
at 122.372 seconds it has 53,673 and is refilling. The clock still runs at 1×.
Source availability is not the limiting count: 1,639,555 source cells remain at
the end, with zero stock after the counted downstream drain. The 100,000 cap
itself leaves no population headroom during replacement, and event/scheduler
processing adds delay. The low-overhead run still performs 11,924,982 scheduler
examinations and 4,782,210 admission attempts; this report does not attribute all
of that CPU or the late refill deficit to one cause. A future capacity experiment
can compare warm-up/staggering and additional cap headroom while retaining this
burst case. No scheduler change is bundled here.

The lighter run delivers **3,197.95 handovers per simulation second** over the
window, including its initially filled cohort, and accepts 2,859.72 new starts per
simulation second. Its due backlog clears between bursts. Sampled pending
commands peak at zero and ingress at three, with no accumulating client-edit
backlog after the initial burst. Response tails include retry and result-collection
delay. The local observer consumes 1,257,000 task-owned bytes / 4,980 rows during
turnover, with 21 resyncs and 34.121 ms of client-pump CPU. The all-sites historical
client interests are a separate adversarial observation shape at large scale.

Both runs complete the ordinary 60- and 120-wall-second saves (durable sequences
3 and 4). Final capture first accounts for periodic intent 4 and commits sequence
5. In the lighter run that final cut contains 57,706 live cargo/promises and
1,639,555 remaining cells; reopening restores exactly that paused cut. Final
capture takes 70.885 ms executor CPU / 158.999 ms to durability; store open takes
2,747.290 ms and full service restore 397.584 ms wall time. There is no lost cargo,
offline progress or stock credited before handover.

At the time of these historical capture probes, regional baselines still copied
every active row in a subscribed region, retaining the shipping cap's roughly
1.6-MiB maximum task package. The separate
[bounded regional publication prerequisite](bounded-regional-publication.md)
now replaces that path and measures both ordinary local interests and protocol
stress. Neither prerequisite raised its production active-task cap. The design's 100,000
simultaneous operations are collective activity across the entire world, with
quarry work as this harness's proxy; no single-client receive/render minimum is
implied. There is still no overload controller, HUD or reference-PC capacity claim.

## Reproduction

The benchmark-only limits default to the current shipping values; explicit zero
selects those defaults. Use explicit values to preserve the historical replay:

```sh
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-suite=true -Dquarry-clients=4 \
  -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 -j3 --summary all

zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-sites=2048 -Dquarry-duration-ms=120000 \
  -Dquarry-active-limit=100000 -Dquarry-image-bytes=16777216 -j3 --summary all

zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-sites=2048 -Dquarry-active-limit=100000 -Dquarry-image-bytes=16777216 \
  -Dquarry-observers=active -Dquarry-clients=1 -Dquarry-observer-sites=4 \
  -Dquarry-realtime=true -Dquarry-duration-ms=125000 -Dquarry-step-ms=250 \
  -Dquarry-report-ms=5000 -Dquarry-full-sample-ms=5000 \
  -Dquarry-client-period-ms=100 -Dquarry-client-burst=512 \
  -j3 --summary all
```

`quarry-observer-sites=0` retains the historical all-sites subscriptions. At large
shapes that is an adversarial observation workload; the live probe limits one
client to four adjacent dense-site chunks. `quarry-report-ms` adds cumulative
interval rows; min/median/max live samples and sample counts distinguish a filled
peak from maintained activity. `quarry-full-sample-ms=0` keeps the historical full
checks at every sample; a positive period uses light aggregate samples between
those checks and still fully validates every capture/reopen cut. Active-record/image overrides do not change the
warehouse cap, working/output maxima, live terrain budget or other production
limits. An isolated writable global Zig cache can be supplied with
`--global-cache-dir /private/tmp/zig-engine-quarry-capacity-cache`.

Raw commands, all samples and build summaries are retained in
[the benchmark record](warehouse-task-capture-benchmark.txt).

An image-byte refusal is reported from the codec probe before capture, including
its cut label, warehouse/active counts, required wire bytes and configured image
limit. The fast retry regression emits, for example:

```text
quarry_image_refused pattern=dense sites=1 label=image_refusal_probe warehouses=1 active=0 required_bytes=99 image_limit_bytes=98 error=Capacity
```

This remains separate from `quarry_capture_refused`, which reports a working
budget refusal after the image probe succeeds. The image refusal consumes no
capture intent, and both failures preserve the preceding durable cut.

## Focused checks before the review freeze

```sh
zig build test-warehouse test-persistence test-world-service \
  -Doptimize=ReleaseSafe -Dtest-filter=warehouse -j3 --summary all
zig build test-quarry-scheduler test-quarry-supply test-quarry-observation \
  test-quarry-workload -Doptimize=ReleaseSafe -j3 --summary all
zig build test-persistence -Doptimize=ReleaseSafe -Dtest-filter=warehouse -j3 --summary all
```

These runs pass 152 checks with one skipped ReleaseFast workload, 586/586 checks,
and 37/37 checks respectively; imported checks overlap. The last run includes the
explicit zero-count/high-cap allocation check. The fast harness tests include
light/full sample agreement during extraction, hauling and retirement, with one
small real quarry rather than a large workload.

The new validator checks valid mixed warehouse/quarry cargo, stopped and reduced
destinations, both phases, wrapped/eight-chunk geometry and retired-ID gaps. Its
acceptance agrees with complete restore under single-byte mutations, every
truncation, duplicate warehouse/task IDs and conflicting claims. Both scratch
allocations are exercised under allocation failure; one byte below the exact
streaming scratch requirement fails and releases everything, while the exact
requirement succeeds. Byte/count gates reject before the first allocation, and
an empty image under a 100,000-task configured cap needs no allocation. Native
aggregate hash rounding is tested at capacity boundaries and at the full shipping
capacity. Existing authority, torn-write, failed-writer, retry and coherent-reopen
regressions remain in the focused runs.

Review follow-up adds a focused occupancy regression in which every turnover
sample is below the filled cap, an even-sized sample set with two at-cap values,
and an empty sample set. Min/max, lower-median, count and at-cap count now share
that exact population. A codec image-limit regression checks the cut-specific
diagnostic, unchanged intent/durable sequence on refusal and successful retry.
The shared claim-entry maximum leaves the measured native sizes and scratch
reservation unchanged. The review-focused warehouse/persistence/harness run
passes 84/84 checks, and the final harness-only rerun passes 15/15 checks:

```sh
zig build test-quarry-workload test-warehouse test-persistence \
  -Doptimize=ReleaseSafe -Dtest-filter=warehouse -j3 --summary all
zig build test-quarry-workload -Doptimize=ReleaseSafe -j3 --summary all
```

The normal build and full-suite results are reported with the change after the
code/documentation freeze. The heavy benchmarks remain opt-in and outside normal
tests.
