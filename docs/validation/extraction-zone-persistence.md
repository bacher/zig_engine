# Extraction zone save and reopen benchmark

```sh
zig build bench-extraction-save -Doptimize=ReleaseFast --summary all -j3
```

Format 11 captures appended permanent bounds and only changed zone chunks in the real
`WorldDataService.beginCapture` path used by public saves/autosaves. A changed chunk carries
its complete occupied image; a zero-cell image removes its old cells. Bounds and one-based
IDs remain permanent, including all-air/exhausted claims. The writer prepares/applies only
changed encoded buffers inside the existing terrain/player/warehouse/global WAL transaction.
Compaction and save-as still construct a canonical full `ZGEXTR02` base image.

The benchmark uses the default capture/store limits, the Zig test allocator, and the flat
generator with seed zero in a 512×256×8-chunk world. Every case creates three disposable
worlds under `.zig-cache/tmp`, registers its zones, prepares starting occupancy, saves, and
compacts that initial world. It removes one stone through the ordinary authority edit, then
measures the second capture. Every measured capture has exactly one dirty terrain chunk;
all zone cases also have exactly one dirty zone chunk. Registration, setup excavation,
that removal, and teardown are outside the measured intervals.

Occupied cases start filled. Partial cases retain alternating X columns. Exhausted cases
start with one cell across all claims, then remove it. The zero-zone control removes the
same ordinary terrain cell. Reopened worlds are checked for claim count, remaining cell
count, protected air and the target removal. Public integration tests also exercise player
inventory, stalled background I/O, and failed/retried saves through `requestSave`.

Capture wall and CPU time cover the synchronous executor call, including changed-zone
encoding and writer startup. Capture-to-finish wall time waits for the actual writer,
including segment establishment, preparation, zone/terrain writes and full-sync commit.
Writer CPU covers its entire task; preparation CPU covers `beginSnapshotWithZones`, including
zone validation, changed-buffer preparation, and prefix writes. These are not just codec
function timings. Store open includes WAL recovery and full base compaction. Service restore
then rebuilds authoritative state and validates every reserved terrain cell, including the
full volume of exhausted claims. Reopen timings leave the OS page cache intact.

Zone/WAL byte counts are actual encoded update and transaction file sizes, excluding the
120-byte segment header and including terrain and the commit footer. Full-zone bytes are the
same current state encoded canonically. “Full WAL model” substitutes that complete zone
image for the incremental bytes under the same framing; it is a size comparison, not a
second measured write. The historical full-image WAL measurements remain below. The old
resource-mask byte was removed in format 10, making current full images one byte smaller
per zone than that historical table.

## Format 11 measurements

Run on 2026-12-01, macOS 26.7.3 (25G342), arm64, Zig 0.16.0, `ReleaseFast`. Times are
medians of three independent samples; byte counts agree within each case.
[Raw samples](extraction-zone-incremental-benchmark.txt)

| Zones | Bounds per zone | Occupancy | Remaining cells | Capture wall ms | Capture CPU ms | Zone update bytes | Full-zone bytes | WAL bytes | Full WAL model |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | — | control | 0 | 0.040 | 0.039 | 0 | 0 | 502 | 502 |
| 1 | 16×16×4 | occupied | 1,023 | 0.165 | 0.164 | 3,119 | 3,131 | 3,855 | 3,867 |
| 1 | 16×16×4 | partial | 511 | 0.333 | 0.332 | 1,583 | 1,595 | 2,319 | 2,331 |
| 1 | 16×16×4 | exhausted | 0 | 0.204 | 0.203 | 50 | 48 | 786 | 784 |
| 32 | 16×16×4 | occupied | 32,767 | 0.187 | 0.187 | 3,119 | 99,541 | 3,855 | 100,277 |
| 32 | 16×16×4 | partial | 16,383 | 0.142 | 0.141 | 1,583 | 50,389 | 2,319 | 51,125 |
| 32 | 16×16×4 | exhausted | 0 | 0.107 | 0.106 | 50 | 792 | 786 | 1,528 |
| 256 | 16×16×4 | occupied | 262,143 | 0.440 | 0.430 | 3,119 | 796,181 | 3,855 | 796,917 |
| 256 | 16×16×4 | partial | 131,071 | 0.271 | 0.270 | 1,583 | 402,965 | 2,319 | 403,701 |
| 256 | 16×16×4 | exhausted | 0 | 0.122 | 0.121 | 50 | 6,168 | 786 | 6,904 |
| 1 | 128×128×64 | occupied | 1,048,575 | 4.618 | 4.606 | 98,351 | 3,146,221 | 98,591 | 3,146,461 |
| 1 | 128×128×64 | partial | 524,287 | 2.011 | 1.994 | 49,199 | 1,573,357 | 49,439 | 1,573,597 |
| 1 | 128×128×64 | exhausted | 0 | 0.096 | 0.096 | 50 | 48 | 290 | 288 |

| Zones | Bounds per zone | Occupancy | Capture-to-finish ms | Writer CPU ms | Preparation CPU ms | Store open ms | Service restore ms | Reopen ms | Base bytes |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | — | control | 12.550 | 0.427 | 0.354 | 23.855 | 0.081 | 23.917 | 568 |
| 1 | 16×16×4 | occupied | 14.806 | 0.720 | 0.597 | 28.384 | 0.894 | 29.451 | 3,933 |
| 1 | 16×16×4 | partial | 15.443 | 1.658 | 1.312 | 29.239 | 1.540 | 30.779 | 2,397 |
| 1 | 16×16×4 | exhausted | 15.541 | 1.515 | 1.207 | 29.319 | 0.883 | 29.786 | 850 |
| 32 | 16×16×4 | occupied | 14.464 | 0.601 | 0.495 | 37.924 | 13.978 | 51.169 | 117,889 |
| 32 | 16×16×4 | partial | 13.929 | 0.569 | 0.456 | 36.113 | 11.041 | 47.154 | 68,737 |
| 32 | 16×16×4 | exhausted | 13.900 | 0.569 | 0.455 | 35.039 | 6.249 | 41.288 | 19,140 |
| 256 | 16×16×4 | occupied | 15.980 | 1.764 | 1.391 | 119.938 | 74.616 | 194.554 | 941,313 |
| 256 | 16×16×4 | partial | 14.664 | 1.517 | 1.168 | 102.799 | 63.472 | 166.271 | 548,097 |
| 256 | 16×16×4 | exhausted | 13.859 | 1.158 | 0.892 | 99.994 | 39.589 | 139.578 | 151,300 |
| 1 | 128×128×64 | occupied | 19.749 | 1.449 | 1.239 | 94.497 | 99.782 | 194.279 | 3,148,697 |
| 1 | 128×128×64 | partial | 16.737 | 0.891 | 0.704 | 64.683 | 60.408 | 125.091 | 1,575,833 |
| 1 | 128×128×64 | exhausted | 12.815 | 0.483 | 0.395 | 32.689 | 12.738 | 45.427 | 2,524 |

A dense 128×128×64 quarry now freezes 98,351 zone bytes in 4.606 ms executor CPU and
commits 98,591 WAL bytes. The historical full capture was about 82–85 ms and 3,146,462 WAL
bytes. Only one of its 32 zone chunks is rewritten. For 256 small occupied zones, one
changed chunk produces the same 3,119 zone bytes as a single small zone rather than the
796,181-byte complete image. Times vary across machines and OS revisions; the common
fixture/settings and exact byte counts make the compared work explicit.

A final-cell tombstone costs 50 bytes even when its complete exhausted claim would fit in
48 bytes; the two-byte difference avoids rewriting other claims. An unchanged zone domain
writes no update. Appending one all-air claim writes 60 bytes (36-byte update header plus
24-byte bounds), without recapturing occupied chunks that share its space.

Capture still walks/sorts every occupied cell in each dirty chunk (up to 32,768 cells),
plus dirty chunk descriptors and appended bounds. Terrain capture still builds its ordinary
resident-dirty manifest. The dirty zone directory is bounded by claimed chunks and reserved
on registration; cell/timer/road commits allocate nothing for durable tracking. Dirty revisions
are independent of the 64-entry client history. Writer preparation retains changed buffers,
checks resulting full-image capacity arithmetically, and reserves native table growth before
the footer; it never scans or concatenates the unchanged zone payloads for an ordinary WAL cut.

Reopen remains a whole-state operation: retained WAL sections are verified, the current base
is compacted fully, claim/frontier/deadline indexes are rebuilt, and all claimed terrain is
checked. The large exhausted case still spends 12.738 ms in service restore despite a 50-byte
update. Frozen compaction generations also copy complete encoded zone state. This change
improves incremental save work; it does not make startup or compaction incremental.

## Recovery and lifetime checks

- Public saves keep the old source/inventory cut while another removal in the same chunk
  completes during blocked WAL I/O. The next save includes that later removal and inventory.
- A failed public save of the last source retries its explicit empty-chunk update. Reopen
  retains permanent bounds and credits the item once.
- Every WAL prefix write and its footer are interrupted with a partial write, then reopened
  without repair. The previous zone/player/global cut survives; retry succeeds, and stale
  reapplication is rejected.
- Allocation-failure sweeps cover capture, incremental preparation, empty claims/chunks,
  timer and slope updates, frozen generations, full export and restore. More than 64 later
  client changes cannot retire durable work. Later metadata appends remain pending as well.
- An unchanged live chunk is deliberately poisoned so a full capture would reject it. The
  incremental capture succeeds, and Store retains that chunk's existing encoded buffer.
- Compaction holds old buffers while a newer transaction replaces/removes chunks; installing
  the older base preserves the newer live cut and WAL. Save-as exports complete current state.
- Version-9/10 base and checksum-valid WAL files are rejected read-only. Damaged version bytes
  with stale header digests still report corruption. Format-10 quarry certification semantics
  and immutable-floor, warehouse-floor, cargo, terrain-hole and frontier checks remain active.

## Verification

Final Debug validation on 2026-12-01 includes the unchanged-chunk locality regression:

| Command | Result |
| --- | --- |
| `zig build --summary all -j3` | 25/25 steps succeeded |
| `zig build test --summary all -j3` | 58/58 steps succeeded; 3,993 passed, 8 skipped |
| `zig build test-world-service test-persistence -Dtest-filter=extraction --summary all -j3` | Earlier focused run: 96/96 passed; the final full suite includes the additional locality case |
| `zig build bench-extraction-save -Doptimize=ReleaseFast --summary all -j3` | 39 measured samples completed; 9/9 benchmark/imported tests passed |

## Historical full-image measurements

Run on macOS 26.7.1 (25G241), arm64, with Zig 0.16.0 and `ReleaseFast`.
Times are medians of three independent samples. Byte counts were identical within each case.

| Zones | Bounds per zone | Occupancy case | Cells remaining | Capture wall ms | Capture CPU ms | Store open ms | Service restore ms | Reopen ms | Zone bytes | WAL bytes | Base bytes |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | — | control | 0 | 0.057 | 0.057 | 22.759 | 0.109 | 22.875 | 0 | 502 | 568 |
| 1 | 16×16×4 | occupied | 1,023 | 0.216 | 0.215 | 26.983 | 0.669 | 27.672 | 3,132 | 3,868 | 3,934 |
| 1 | 16×16×4 | partial | 511 | 0.178 | 0.177 | 27.099 | 0.726 | 27.697 | 1,596 | 2,332 | 2,398 |
| 1 | 16×16×4 | exhausted | 0 | 0.107 | 0.105 | 25.470 | 0.487 | 25.957 | 49 | 785 | 851 |
| 32 | 16×16×4 | occupied | 32,767 | 1.299 | 1.298 | 32.552 | 11.080 | 43.680 | 99,573 | 100,309 | 117,921 |
| 32 | 16×16×4 | partial | 16,383 | 0.939 | 0.926 | 29.588 | 9.019 | 38.463 | 50,421 | 51,157 | 68,769 |
| 32 | 16×16×4 | exhausted | 0 | 0.095 | 0.093 | 28.948 | 4.360 | 33.308 | 824 | 1,560 | 19,172 |
| 256 | 16×16×4 | occupied | 262,143 | 9.464 | 9.463 | 71.222 | 63.234 | 135.089 | 796,437 | 797,173 | 941,569 |
| 256 | 16×16×4 | partial | 131,071 | 5.016 | 5.008 | 63.869 | 54.076 | 117.322 | 403,221 | 403,957 | 548,353 |
| 256 | 16×16×4 | exhausted | 0 | 0.077 | 0.076 | 56.426 | 26.878 | 83.080 | 6,424 | 7,160 | 151,556 |
| 1 | 128×128×64 | occupied | 1,048,575 | 81.765 | 81.746 | 85.597 | 93.897 | 179.147 | 3,146,222 | 3,146,462 | 3,148,698 |
| 1 | 128×128×64 | partial | 524,287 | 42.811 | 42.793 | 58.889 | 53.548 | 112.250 | 1,573,358 | 1,573,598 | 1,575,834 |
| 1 | 128×128×64 | exhausted | 0 | 0.045 | 0.044 | 25.317 | 11.684 | 37.001 | 49 | 289 | 2,525 |

Service restore validates world-data for every reserved cell, including the full
volume of an exhausted zone.
[World-data recovery](../../src/voxel_app/world_data_service.zig)
