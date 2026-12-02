# Completed delivery retirement

The active delivery ledger now holds only live cargo. Successful handover removes
that record immediately, even when an older delivery is still extracting or
hauling. This #96 experiment kept the shipping limit at **4,096 simultaneously
active deliveries**. The later [production capacity report](worldwide-active-capacity.md)
records the current larger defaults; the measurements below retain #96's limits.
Warehouse count, image-byte limit, scheduler examinations/starts, deadline budget,
consumer interval and regional interests are unchanged.

This is the next isolated experiment after [#95's workload baseline](quarry-workload.md).
It removes the completed-ID admission stall; it does not raise production limits
or establish a 100,000-task, target-PC or mixed-economy budget.
The following [warehouse/task capture prerequisite](warehouse-task-capture.md)
keeps these shipping limits while probing larger active populations explicitly.

## Authority and replay

`warehouse_deliveries.Store` contains a sparse map, a monotonic `next_id` and a
cumulative `retired_count`. Every successful start inserts exactly the next ID;
a failed start changes no cargo, source, payment, promise, obligation or issued ID.
Every handover consumes its own cargo/promise and endpoint obligations, credits
stock, removes its record and increments the retired count in the same infallible
commit. There is no terminal-ID collection, contiguous-prefix walk or work
proportional to the highest ID. Native map capacity is bounded by the active cap.

Validation requires `next_id - 1 == live_count + retired_count`, checks every live
ID and custody record, then reproduces warehouse incoming/obligation aggregates.
A missing active row cannot silently become retired; even an adjusted retired
count cannot remove a still-outstanding warehouse promise. Source/destination
identity, material and quantity validation applies to both warehouse transfers
and quarry jobs. Quarry restore also retains the source-hole, unique source,
phase/time, extraction-place, original supply range, endpoint and fixed-cost checks.
Capture/load may inspect all active records; ordinary registration, admission and
phase processing add no scan of the live ledger.

Missing nonzero IDs below `next_id` are retired. Due phase retries and handover
retries for those IDs replay without resource effects. Live starts still replay
only their original intent; a changed intent conflicts. Zero is invalid, a future
start cannot skip an ID, and handover of an unissued ID remains `MissingDelivery`.
Phase processing still checks `NotDue` before replay recognition.

There is one observable timing change: completion immediately loses its retained
start intent. In format 14, a completed record pinned by an older live ID could
return `replayed` for a matching start or `ConflictingDelivery` for a changed
start. Both now return `RetiredDelivery` as soon as handover succeeds, the same
contract that previously applied when its contiguous prefix finally retired.
Neither result permits another effect. The automatic scheduler offers the current
`next_id`; the queued internal quarry request and warehouse simulation batch are
the stable-ID retry callers. The external player-command ledger is independent.

Quarry extraction still releases only its extraction place. Cargo, destination
promise and fixed deadlines/cost remain live until arrival, including after
quarry/destination Stop or capacity reduction. Each retirement wakes existing
capacity waiters. Observation completion copies the complete payload from its
own bounded derived index before removing that derived row; it does not read a
deleted authority record. Its regional history and resync behavior are unchanged.

## Durable format

World format **15** and `ZGWARE03` encode the sparse ledger. The 48-byte header
stores the retired count where format 14 stored a contiguous frontier. Active
records are 122 bytes, removing the obsolete terminal byte; warehouse rows remain
51 bytes. A full 4,096-warehouse / 4,096-active-job image is 708,656 bytes, below
the unchanged 2 MiB limit. See the [format contract](../../specs/formats/world-persistence-v1.md#warehouse-registrations-and-accepted-cargo).

Formats 1–14, including existing format-14 saves, are rejected through the normal
base/WAL compatibility gates without migration, truncation or rewriting. The
warehouse image remains covered by the enclosing base/anchor/WAL integrity checks.
Its source removal, world time, phases, cargo, reservations, stock and retirement
metadata still belong to the same durable transaction. An incomplete append
cannot install just retirement or just stock credit; ordinary rollback/retry
semantics remain in force.

## ReleaseFast replay against #95

Three complete matrices ran at `4c46683` (#95) before edits, followed by three
complete matrices on the final implementation. Zig 0.16.0, native arm64 macOS,
Apple M4 Max / 64 GiB, tracked SMP allocator, no rendering. Compilation is outside
all recorded intervals. The final builds used a writable temporary Zig global
cache; it changes no simulation setting. Raw output, including every run and its
build summary: [six matrices](completed-delivery-retirement-benchmark.txt).

```sh
zig build bench-quarry-workload -Doptimize=ReleaseFast \
  -Dquarry-suite=true -Dquarry-clients=4 \
  -Dquarry-active-limit=4096 -Dquarry-image-bytes=2097152 -j3 --summary all
```

The original harness offers and historical baseline files are preserved.
The sole recorder adaptation replaces `!job.complete` with `job.cargo != 0` after
removing the terminal field. Retained row counts, owned cargo, promises, both
endpoint obligation counts, extraction slots and independent start/finish/handover
event counters still cross-check each cut. Geometry, seed 1364008998, 1,000 ms
steps, 120 simulation seconds, downstream consumer and four-client interests are
identical. No realtime/autosave or CPU-saturation claim follows from these short
controlled replays.

The following counts are deterministic across repetitions. CPU values are
three-run medians of total process time, including sampling. CPU per new start is
a normalization of the whole interval, including initially filled jobs and client
work; it is not isolated admission CPU. Before/after intervals finish different
amounts of work once retention pressure disappears.

| Case | New starts, before → after | Handovers, before → after | Process CPU ms, before → after | µs / new start, before → after |
| --- | ---: | ---: | ---: | ---: |
| 1 dense, none | 306 → 306 | 273 → 273 | 6.83 → 7.14 | 22.31 → 23.34 |
| 1 dispersed, none | 306 → 306 | 273 → 273 | 8.79 → 8.77 | 28.73 → 28.65 |
| 16 dense, none | 4,827 → 4,827 | 4,043 → 4,043 | 50.58 → 50.61 | 10.48 → 10.48 |
| 16 dispersed, none | 4,896 → 4,896 | 4,368 → 4,368 | 41.97 → 33.21 | 8.57 → 6.78 |
| 64 dense, none | 12,368 → 15,279 | 12,281 → 14,447 | 99.90 → 130.70 | 8.08 → 8.55 |
| 64 dispersed, none | 13,120 → 14,498 | 12,288 → 13,666 | 74.39 → 101.48 | 5.67 → 7.00 |
| 128 dense, none | 12,291 → 16,348 | 12,300 → 16,348 | 116.56 → 170.19 | 9.48 → 10.41 |
| 128 dispersed, none | 12,288 → 14,978 | 12,288 → 14,978 | 72.49 → 104.97 | 5.90 → 7.01 |
| 128 long, none | 4,096 → 4,096 | 4,096 → 4,096 | 39.27 → 40.83 | 9.59 → 9.97 |
| 128 pinned, none | 4,127 → 16,300 | 7,933 → 16,300 | 63.61 → 171.06 | 15.41 → 10.49 |
| 128 dense, active | 12,291 → 16,348 | 12,300 → 16,348 | 250.12 → 399.37 | 20.35 → 24.43 |
| 128 dense, slow | 12,291 → 16,348 | 12,300 → 16,348 | 189.45 → 272.19 | 15.41 → 16.65 |

| Final cut | Live / stored rows | Task bytes | Codec CPU ms | Capture CPU ms | Durable wall ms | Store-open wall ms | Service-restore wall ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 dense, before | 84 / 101 | 12,522 | 0.013 | 0.066 | 4.869 | 25.443 | 0.384 |
| 1 dense, after | 84 / 84 | 10,347 | 0.011 | 0.067 | 4.653 | 25.230 | 0.384 |
| 128 dense, before | 4087 / 4096 | 510,384 | 0.403 | 4.023 | 13.570 | 192.160 | 36.797 |
| 128 dense, after | 4096 / 4096 | 506,288 | 0.465 | 4.589 | 15.434 | 165.390 | 37.918 |
| 128 pinned, before | 290 / 4096 | 510,384 | 0.366 | 4.245 | 13.625 | 162.948 | 34.342 |
| 128 pinned, after | 4096 / 4096 | 506,288 | 0.485 | 4.523 | 14.718 | 173.984 | 38.714 |
| 128 long, before | 4096 / 4096 | 510,384 | 0.422 | 4.191 | 14.215 | 224.440 | 45.569 |
| 128 long, after | 4096 / 4096 | 506,288 | 0.456 | 4.544 | 13.771 | 231.030 | 41.267 |

All large cases retain the 4,096 live peak. Peak completed retention becomes zero
in every case; the pinned baseline previously reached 4,095 at 35 seconds while
ID 1 remained live until its 89.5-second deadline. The pinned workload now accepts
16,300 new jobs in the interval versus 4,127, and performs 16,300 handovers versus
7,933. These are turnover counts, not concurrent task counts.

This change has a measured CPU tradeoff. Dense 128-site CPU rises from 116.56 to
170.19 ms for 33% more new starts; CPU per new start rises from 9.48 to 10.41 µs.
The dispersed and observed rows also show higher normalized CPU. Dense admission
attempts rise from 93,345 to 149,129, with capacity refusals rising from 81,054 to
132,781 under the unchanged scheduler. These counters show additional work;
they do not isolate its CPU attribution. The 16-site dense control has the same
starts/handovers and a 50.58 → 50.61 ms median (ranges 43.81–60.62 and
45.80–61.02 ms). This report makes no uniform CPU-improvement claim. Capacity
wake fanout, candidate filtering and observation remain separate experiments.

Zero/active/slow 128-site dense cases still agree on resource outcomes: 20,444
distinct accepted cargo units, 16,348 handovers/drained units, 4,096 live promises
and 110,628 remaining source blocks. Every restored cut is verified and paused.
All quiet-step probes still record zero additional scheduler examinations.

The final capture/restore table above reports medians at each workload's own
saved cut. The pinned after-cut contains 4,096 live jobs versus only 290 before;
it is not an equal-live restore comparison. The one-site cut does keep 84 live
jobs on both sides and drops 17 completed rows. The codec regression separately
holds two live jobs fixed while changing next ID from 4 to `u64` maximum: encoded
length, restore allocation count and allocated bytes remain equal, with exactly
two reconstructed quarry deadlines. Restore never walks the historical ID gap.

## Focused checks before the review freeze

```sh
zig build test-warehouse test-persistence -Doptimize=ReleaseSafe -Dtest-filter=warehouse -j3 --summary all
zig build test-quarry-scheduler test-quarry-supply test-quarry-observation test-quarry-workload -Doptimize=ReleaseSafe -j3 --summary all
zig build test-world-service -Doptimize=ReleaseSafe -Dtest-filter=sparse -j3 --summary all
zig build test-world-service -Doptimize=ReleaseSafe -Dtest-filter='quarry job' -j3 --summary all
zig build test-world-service -Doptimize=ReleaseSafe -Dtest-filter='automatic quarry' -j3 --summary all
zig build test-persistence -Doptimize=ReleaseSafe -Dtest-filter='sparse delivery' -j3 --summary all
```

These runs passed 63/63, 579/579, 20/20, 21/21, 28/28 and 4/4 checks respectively,
including imported checks; their totals overlap. A writable global cache may be
specified with `--global-cache-dir /private/tmp/zig-engine-quarry-cache` in a
restricted workspace.

The focused regressions cover a long old ID with repeated out-of-order warehouse
completions, old-ID retries with both matching and changed intents, future/zero
IDs, all 4,096 simultaneous live deliveries plus refusal/reuse of the next slot,
full-cap encode/restore memory admission, sparse restore after endpoint unregister,
near-exhausted issuance, missing rows/cargo and malformed schedules. The real
automatic two-slot case proves that a short job retires and wakes another start
behind an older haul, restores that gap, then completes accepted cargo once after
Stop and zero active columns. Existing authority regressions exercise every
precommit allocation failure, cold-read retries, source/cost/time corruption,
observation terminal payloads and partial WAL writes at start, extraction and
handover. Format-14 rejection checks both base and WAL read-only gates.

The normal build and full-suite results are reported with the change after the
code/documentation review freeze.
