# Bounded regional quarry publication

Regional task publication now uses shared pages containing at most **64 actual
jobs**, independent page revisions and a 56-byte cursor per subscription. A slow
or new client installs current pages independently. A lease contains at most 16
envelopes, so the native maximum task package is **190,912 bytes**, independently
of the global active-job limit and job-ID distribution. Small client deltas clone
one page instead of the entire regional map.

This report records #98. Its production limit stayed **4,096 active deliveries**
and its save format stayed **15**. The subsequent
[production capacity report](worldwide-active-capacity.md) records the larger
shipping defaults and local live workload. Authority, cargo, admission, accepted schedules, endpoint mapping, clock
and overload behavior do not change. The design target is 100,000 simultaneous
operations collectively across the whole economy and world. This quarry workload
is today's proxy; there is no per-client receive/render minimum. The 100,000-job
concentrated fixture below is protocol stress, and the four-client/all-sites
matrix is fan-out stress. Ordinary local observation is measured separately.

## Selected tradeoff and convergence

The index packs memberships through a vacancy list into stable, capacity-bounded
pages. No assumption about uniform hashes or job IDs sets a page bound. All
memberships accepted by `Index.upsert` remain supported, including future transit
mapping; endpoint discovery still uses only source and actual destination chunks.
A job never changes page while that regional membership remains active.

A region shares a 32-transition log. Normal publication sends a contiguous run of
changes from one page. New interests, history overflow and resync start a sweep
through the shared page directory, remembering its starting regional revision.
Each baseline reads only its current page. After the sweep, history replays from
that starting revision; already-installed prefixes are skipped. Another overflow
starts another sweep without clearing stable installed pages. Under continued
churn stable pages remain visible; after activity settles, continued consumption
produces the exact current rows and references. No observer owns a full frozen
regional snapshot, and no page request scans world jobs or the region directory.

Empty pages keep versioned shared directory slots, release row allocations and
remain recoverable through a sweep. Vacancies are reused before another slot is
created. Thus slot count follows peak simultaneous regional membership, rounded
up to 64, rather than cumulative job IDs. History is freed after the last unwatch;
the entire region retires when it has neither jobs nor watchers. A long-lived
one-job region after a dense burst keeps its shared directory until retirement.
Every empty slot consumes a normal publication slot: joining a sparse historical
region spreads the directory walk across packets instead of hiding an unbounded
search in one query.

Sequence, page revision, epoch, cut, session and subscription fences reject old or
missing updates. Repair retains other installed pages temporarily; a missing row
is a resync departure, never a completed delivery. Only explicit completion
records install terminal identity. Retiring the bounded terminal collection raises
the accepted packet-cut floor without discarding unrelated installed pages.
This preserves progress during dense joins and removes the previous global-view
invalidation on every terminal batch. An epoch rebuild replaces pages gradually,
with one additional old-page cleanup per envelope, including paused-world checks.

Historical active DTOs are gated at envelope construction by an exact-identity
lookup in the valid disposable active index, at most 32 lookups per envelope.
If the identity has retired, a `superseded` no-op keeps its original revision slot;
it emits no active row, membership departure or completion claim. Authoritative
job IDs never reopen within a world session. A packet constructed before a known
completion is older than the eventual terminal floor; one constructed afterward
cannot contain that retired active DTO. This closes the fresh-envelope replay
hole while preserving original accepted/phase payloads for genuinely running jobs.

Explicit completions retain their original event cut instead of taking the newer
envelope cut. Duplicate old terminals to absent/already-completed entries cannot
regain a fresh notification lifetime after tombstone retirement. A visible active
entry still receives its first truthful completion even when that first terminal
arrives after an unrelated cut-floor advance. A contiguous established stream can
also initialize the next proven-new page from base zero, preserving
`accepted_change`; gaps, missing nonzero bases and new epochs still repair through
baselines. Reused page slots retain their nonzero version fence.

The service first gives each dirty interest a rotating opportunity, reserves due
quiet-check opportunities, then fills unused slots with more pages. A single dense
interest can use all 16 slots instead of taking one page per frame. The existing
one-owned-packet lease, independent gameplay publication budget, 100 ms OOM retry,
no-self-wake behavior and fair 250 ms quiet checks remain in force. Explicit leave,
interest replacement and destruction still release that complete local view.

## Work and memory contract

For each envelope the publisher examines one directory slot and copies at most
64 rows, or examines at most 32 log entries, performs at most 32 active-identity
lookups and copies at most 32 changes.
Checks copy no rows. A lease has at most 16 envelopes, including holes, at most
1,024 copied records or 512 changes. Native sizes are 184-byte records, 200-byte
changes, 144-byte envelopes and a 192-byte package header:

```text
192 + 16 * (144 + max(64 * 184, 32 * 200)) = 190,912 bytes
```

The 104-byte lease gate is separate. Payload measurements exclude allocator
headers, server indexes, replica maps and RSS. `ownedBytes()` counts used
envelopes and row arrays; `task_allocated_bytes` additionally counts reserved
unused envelope capacity and the package header. The synthetic packet driver
uses actual `ResponsePackage` storage, including all 16 reserved envelopes.

Client page operations and old-epoch cleanup touch at most two pages per envelope.
The asserted conservative limits are 352 page-record visits/copies, 2,048
first-seen provenance comparisons, 10,240 copies in the existing 64-notification
queue, and 160 terminal-cut entries. These bounds are independent of regional
and global job count. Empty slots are counted explicitly. Ordinary hash-table
probes and occasional container growth/rehash remain separate; the authority's
aggregate jobs map, shared directory and client's aggregate/page maps can retain
spare capacity after a peak. Timing tails include those allocations. This is a
bound on intentional publication work and payload, not a hard CPU-time deadline.
Subscription scheduling/check sweeps remain proportional to interested regions.
Total index/replica memory still follows actual memberships and observed jobs; this
slice adds no aggregate observer controller, renderer or overload feature.

Requested allocation measurements, including container spare capacity:

| Synthetic shape | Shared index bytes | Existing client bytes | Fresh client bytes |
| --- | ---: | ---: | ---: |
| One job, one index membership / two client memberships | 4,040 | 7,200 | 7,200 |
| 100,000 jobs, filled | 46,658,376 (one membership) | 111,178,776 (two memberships) | — |
| 100,000 peak, one remaining job | 27,471,440 (one membership) | 33,906,888 (two memberships) | 223,440 (two memberships) |

The sparse index's 1,563 logical directory slots occupy 63,600 bytes at its
1,590-slot allocated capacity. Most retained index memory is the existing
131,072-capacity aggregate jobs hash table. Empty page payloads have been released;
the one partially occupied page retains 32 row slots. The old client also retains
its 131,072-capacity aggregate hash table; a fresh sparse client needs capacity
eight. Client page-map capacity is 2,048 per endpoint. These are deliberately
reported high-water costs, not a claim that every sparse region retains only one
job's memory. Region/interest retirement releases its page and directory allocations; destroying
the containing index/cache releases all measured allocations.

## Matched ordinary local observation

Zig 0.16.0, ReleaseFast, native arm64 macOS on the 16-core Apple M4 Max / 64 GiB
host, without rendering. This exceeds the 4–8-core / 32-GB reference. Compilation
is outside benchmark intervals. Single runs are samples, not CPU-budget or
percentile guarantees. The merged baseline is `43f45e2`, with reporting-only
instrumentation in a separate scratch tree.

Both versions offer 128 real dense quarry/warehouse sites over the **same global
world**, shipping 4,096 / 2-MiB limits, 120 controlled simulation seconds and the
same downstream consumer. The ordinary observer is one client interested in the
nearest four sites, actually **four chunk regions**, rather than every site. It
initially observes **160 unique active jobs / 212 endpoint rows**, reaches before/after peak
replica counts of 256/254 during turnover and converges exactly to **230** final jobs.
Peak replica count includes temporarily stale records; it is not an authoritative
simultaneous visible-job count.

| Same global workload | Before | After |
| --- | ---: | ---: |
| Zero-observer turnover process CPU, matrix control | 175.783 ms | 169.794 ms |
| One local observer turnover process CPU, two fresh runs | 168.106–178.056 ms | 173.272–191.499 ms |
| Local client pump CPU during turnover | 3.483–3.719 ms | 3.263–3.464 ms |
| Used-envelope task bytes during turnover | 800,656–833,360 B | 807,704–810,584 B |
| Task rows during turnover | 3,920–4,089 | 3,307 |
| Baseline / delta / quiet-check queries | 11 / 518–530 / 219 | 0 / 797–817 / 219 |
| Requested resyncs | 14 | 0 |
| Initial join wall / process CPU | 1.378–1.382 / 0.606–0.678 ms | 1.329–1.380 / 0.617–0.703 ms |

The service harness includes polling and scheduling in its join times. The initial used-envelope bytes are
39,296 → 39,584. The after runs' actual maximum task packet is **41,504 B**,
including reserved slots and its package header; they allocate 1,145,624–1,160,600
task bytes during turnover and make 2,233 active-identity checks. There is no
unavailable projection in either version. The increase in page-local delta
envelopes is a real framing/query tradeoff despite nearly equal payload bytes.
The two process-CPU ranges overlap; the higher after sample is retained rather
than attributed to the filter or presented as a uniform throughput improvement. The zero-observer controls are the
same 128-site dense cases from the full matrix, with the same seed and global
coverage. They make no task-publication queries.

Zero and local observers finish with identical authority: 20,444 distinct cargo
units, 16,348 starts and handovers during turnover, 4,096 live incoming cargo,
zero stock after the counted drain, and 110,628 unmined source cells. Every capture
reopens to the same paused cut. The after run additionally verifies exact client
rows, DTOs and deduplicated reference counts after draining. The small local publication cost
and absence of a measured zero-observer regression justify retaining the page boundary; no
100,000-visible-job requirement or optimization target is adopted.

## Isolated concentration and fan-out stress

Synthetic jobs share endpoints and deliberately clustered IDs (`i * 2^20 + 1`).
They are DTO projections, not legal admissions of 100,000 jobs to one warehouse.
The old two-region join copies every row in two envelopes. At 4,096 it takes
114 microseconds of copy CPU / 767 microseconds of install CPU; at 100,000,
2,849 / 21,904 microseconds. Those used-envelope totals are 1,507,472 and
36,800,144 bytes. A fully reserved old 16-envelope package adds unused envelope
storage and its header; the 100,000-row-per-endpoint shape would own 36,801,344 B.

| Synthetic population | New join packets / rows | Native max packet | New join wall / CPU | New copy / install CPU |
| --- | ---: | ---: | ---: | ---: |
| 4,096, two memberships | 8 / 8,192 | 190,912 B | 2.133 / 2.128 ms | 0.115 / 2.005 ms |
| 100,000, two memberships | 196 / 200,000 | 190,912 B | 29.459 / 29.408 ms | 2.117 / 27.235 ms |
| 100,000 peak → one job, two memberships | 196 / 2 | 2,864 B | 0.263 / 0.262 ms | 0.068 / 0.168 ms |

These synchronous-driver join times exclude frame/network waits. At one lease
consumed per 60-Hz frame, 196 packets alone imply about 3.27 seconds; there is no
fixed join-latency promise under stalls or continuing churn. An empty historical
directory retains that packet count. Its total task bytes are 489,584, versus
37,289,216 for the fully dense join. The ordinary local case above is much smaller.
The dense 100,000-job install packet p50/p95/p99/max is
98 / 193 / 1,936 / 3,337 microseconds, including ordinary container growth.

| One-row delta, 64 samples | Before install p50 / p95 / p99 | After install p50 / p95 / p99 | Used-envelope bytes before → after |
| --- | ---: | ---: | ---: |
| 4,096 regional jobs | 176 / 194 / 253 µs | 3 / 3 / 16 µs | 264 → 344 |
| 100,000 regional jobs | 9,131 / 9,501 / 9,740 µs | 1 / 1 / 11 µs | 264 → 344 |

The new one-row path visits 193 page records regardless of those populations.
Join cost and replica memory increase from smaller maps/framing; this change
selects bounded service/client work and incremental progress, not lower total
join CPU or bytes. Sub-microsecond copy samples print zero at this resolution.

The historical four-all-site-client stress still produces the same normal
resource outcome for zero, active and slow observers. The before active turnover
uses 0.408 process CPU seconds, 107.9 MB of used-envelope task bytes and 10,712
resyncs. The after active run uses 0.355 process CPU seconds, 60.4 MB of used-envelope
task bytes and zero resyncs. After the ordinary drain it reaches exact paused
convergence in another 4 ms. The slow case uses 0.268 CPU seconds / 11.4 MB / zero
resyncs, then reaches exact convergence in another 16 ms. These clients' coverage is deliberately broader than ordinary play.

## Reproduction and checks

```sh
zig build bench-quarry-publication -Doptimize=ReleaseFast -j3 --summary all
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-sites=128 -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 \
  -Dquarry-observers=active -Dquarry-clients=1 -Dquarry-observer-sites=4 \
  -j3 --summary all
# Same global source/resource work, zero observers:
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-sites=128 -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 \
  -Dquarry-observers=none -j3 --summary all
# Separate fan-out stress; it also checks equal resource outcomes:
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-suite=true -Dquarry-clients=4 \
  -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 -j3 --summary all

zig build test-quarry-observation test-world-service \
  -Doptimize=ReleaseSafe -Dtest-filter='regional quarry' -j3 --summary all
zig build test -Dtest-filter='regional quarry' -j3 --summary all
zig build
zig build test
```

All heavy probes are opt-in and excluded from the normal suite. Both opt-in
benchmark run steps are marked side-effecting so repeated invocations execute
fresh measurements instead of replaying Zig's cached test output. An isolated
writable global cache can be set with `--global-cache-dir
/private/tmp/zig-engine-bounded-publication-cache`. The scratch baseline needed
an approved sandbox retry for Zig cache-manifest creation; its absolute local and
global cache directories and exact commands are recorded with the logs.

To reproduce before: extract `43f45e2` into a separate disposable checkout, run
[the reporting/fresh-run instrumentation](bounded-regional-publication-instrument-baseline.py)
against that checkout and use the same local workload command. The synthetic
before probe is the [append-only test fragment](bounded-regional-publication-before-probe.zig)
for that version's client file, selected with
`-Dtest-filter='regional quarry scale probe before' -Doptimize=ReleaseFast`.

Raw output: [before concentration](bounded-regional-publication-before.txt),
[after concentration and memory](bounded-regional-publication-after.txt),
[before fan-out matrix](bounded-regional-publication-service-before.txt),
[after fan-out matrix](bounded-regional-publication-service-after.txt),
[ordinary local before](bounded-regional-publication-local-before.txt) and
[ordinary local after](bounded-regional-publication-local-after.txt).

Focused cases retain real `Game` designation/warehouse actions, both phases and
save/reopen; loss/reorder/session/token/epoch fences; arbitrary membership moves
and endpoint deduplication; history overflow, first-seen provenance and terminal
versus absence; 65-interest fairness; one held lease; and OOM retry/backoff with
unchanged cargo. Added cases check a single dense interest fills the lease, holes
consume bounded slots, shorter-epoch cleanup stays bounded, new/deleted pages and
lost middle/final updates recover, stable pages survive churn and terminal-floor
advancement, overlapping replay installs its suffix, and page-level allocation
failures retry without changing other pages.

Review follow-up adds exact split-page regressions with no target revival after
each envelope, including a dropped middle update, old valid running work, a known
active delayed phase, and first/duplicate completion notifications across floor
retirement. New-page tests cover 64→65 acceptance, true sequence/nonzero-base gaps,
a new epoch, empty-slot reuse and allocation retries without losing provenance.
The completion event cut raises native `Change` size from 192 to 200 bytes; the
64-row baseline still determines the same 190,912-byte maximum lease.
