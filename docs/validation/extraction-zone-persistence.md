# Extraction zone save and reopen benchmark

```sh
zig build bench-extraction-save -Doptimize=ReleaseFast --summary all -j3
```

Format 11 captures appended permanent bounds and only changed zone chunks in the real
`WorldDataService.beginCapture` path used by public saves/autosaves. A changed chunk carries
its complete occupied image; a zero-cell image removes its old cells. Bounds and one-based
IDs remain permanent, including all-air/exhausted claims. The writer prepares/applies only
changed encoded buffers inside the existing terrain/player/warehouse/global WAL transaction.
The benchmark below records format 11 and its `ZGEXTR02` base image. Current
format 15 retains format 14’s incremental occupied chunks and separate changed-mode
entries in `ZGEXDL02`; compaction and save-as assemble `ZGEXTR03`. Ordinary
Stop/Enable captures no occupied chunks. [Mode validation](quarry-stop-enable.md).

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
resource-mask byte was removed in format 10, making the format-11 full images below one
byte smaller per zone than that earlier table. Format 14 adds nine bytes of mode metadata
to each base record and four bytes to the incremental header; these recorded timings and
byte counts remain the historical format-11 measurements.

## Final post-review format 11 measurements

Run on 2026-12-01, macOS 26.7.3 (25G342), arm64, Zig 0.16.0, `ReleaseFast`. Times are
medians of three independent samples; byte counts agree within each case and with the
initial submitted implementation. [Final post-review raw samples](extraction-zone-incremental-review-benchmark.txt)

| Zones | Bounds per zone | Occupancy | Remaining cells | Capture wall ms | Capture CPU ms | Zone update bytes | Full-zone bytes | WAL bytes | Full WAL model |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | — | control | 0 | 0.112 | 0.110 | 0 | 0 | 502 | 502 |
| 1 | 16×16×4 | occupied | 1,023 | 0.205 | 0.204 | 3,119 | 3,131 | 3,855 | 3,867 |
| 1 | 16×16×4 | partial | 511 | 0.262 | 0.261 | 1,583 | 1,595 | 2,319 | 2,331 |
| 1 | 16×16×4 | exhausted | 0 | 0.204 | 0.200 | 50 | 48 | 786 | 784 |
| 32 | 16×16×4 | occupied | 32,767 | 0.218 | 0.206 | 3,119 | 99,541 | 3,855 | 100,277 |
| 32 | 16×16×4 | partial | 16,383 | 0.072 | 0.072 | 1,583 | 50,389 | 2,319 | 51,125 |
| 32 | 16×16×4 | exhausted | 0 | 0.093 | 0.092 | 50 | 792 | 786 | 1,528 |
| 256 | 16×16×4 | occupied | 262,143 | 0.239 | 0.237 | 3,119 | 796,181 | 3,855 | 796,917 |
| 256 | 16×16×4 | partial | 131,071 | 0.213 | 0.211 | 1,583 | 402,965 | 2,319 | 403,701 |
| 256 | 16×16×4 | exhausted | 0 | 0.136 | 0.134 | 50 | 6,168 | 786 | 6,904 |
| 1 | 128×128×64 | occupied | 1,048,575 | 3.716 | 3.716 | 98,351 | 3,146,221 | 98,591 | 3,146,461 |
| 1 | 128×128×64 | partial | 524,287 | 1.851 | 1.842 | 49,199 | 1,573,357 | 49,439 | 1,573,597 |
| 1 | 128×128×64 | exhausted | 0 | 0.076 | 0.075 | 50 | 48 | 290 | 288 |

| Zones | Bounds per zone | Occupancy | Capture-to-finish ms | Writer CPU ms | Preparation CPU ms | Store open ms | Service restore ms | Reopen ms | Base bytes |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 | — | control | 13.509 | 0.881 | 0.739 | 25.738 | 0.211 | 25.949 | 568 |
| 1 | 16×16×4 | occupied | 13.853 | 1.247 | 0.996 | 26.496 | 1.102 | 27.365 | 3,933 |
| 1 | 16×16×4 | partial | 12.813 | 1.160 | 0.930 | 29.696 | 1.410 | 30.109 | 2,397 |
| 1 | 16×16×4 | exhausted | 14.615 | 1.456 | 1.220 | 25.442 | 0.620 | 26.061 | 850 |
| 32 | 16×16×4 | occupied | 14.033 | 0.704 | 0.572 | 38.836 | 12.347 | 50.774 | 117,889 |
| 32 | 16×16×4 | partial | 13.761 | 0.554 | 0.477 | 33.269 | 10.735 | 44.004 | 68,737 |
| 32 | 16×16×4 | exhausted | 13.890 | 0.728 | 0.603 | 33.877 | 5.625 | 39.977 | 19,140 |
| 256 | 16×16×4 | occupied | 13.784 | 0.855 | 0.700 | 89.121 | 68.229 | 156.496 | 941,313 |
| 256 | 16×16×4 | partial | 13.833 | 0.907 | 0.754 | 99.078 | 60.890 | 158.370 | 548,097 |
| 256 | 16×16×4 | exhausted | 13.804 | 0.871 | 0.729 | 94.710 | 34.602 | 128.799 | 151,300 |
| 1 | 128×128×64 | occupied | 17.567 | 0.954 | 0.784 | 91.999 | 97.637 | 189.636 | 3,148,697 |
| 1 | 128×128×64 | partial | 16.868 | 0.852 | 0.667 | 62.351 | 59.015 | 121.366 | 1,575,833 |
| 1 | 128×128×64 | exhausted | 13.890 | 0.559 | 0.467 | 33.551 | 12.416 | 45.967 | 2,524 |

### Initial submitted versus final post-review medians

Both runs use the workload/settings above on the same OS/Zig installation. Initial values
refer to the submitted `6afd6d4` implementation; final values include reused capture preflight,
one-pass update preparation/applied replay, early raw-base release and reopened export checks.
[Initial submitted raw samples](extraction-zone-incremental-benchmark.txt) remain available.
Microsecond-scale and full-sync timings vary between runs, including the zero-zone control;
the comparison does not imply that every case becomes faster.

| Workload | Metric | Initial submitted | Final post-review |
| --- | --- | ---: | ---: |
| 1 × 128×128×64 occupied | Capture CPU ms | 4.606 | 3.716 |
| 1 × 128×128×64 occupied | Preparation CPU ms | 1.239 | 0.784 |
| 1 × 128×128×64 occupied | Writer CPU ms | 1.449 | 0.954 |
| 1 × 128×128×64 occupied | Capture-to-finish ms | 19.749 | 17.567 |
| 1 × 128×128×64 occupied | Store open ms | 94.497 | 91.999 |
| 256 × 16×16×4 occupied | Capture CPU ms | 0.430 | 0.237 |
| 1 × 128×128×64 partial | Capture CPU ms | 1.994 | 1.842 |
| 1 × 128×128×64 exhausted | Service restore ms | 12.738 | 12.416 |

A dense 128×128×64 quarry now freezes 98,351 zone bytes in 3.716 ms executor CPU and
commits 98,591 WAL bytes. The historical full capture was about 82–85 ms and 3,146,462 WAL
bytes. Only one of its 32 zone chunks is rewritten. For 256 small occupied zones, one
changed chunk produces the same 3,119 zone bytes as a single small zone rather than the
796,181-byte complete image. Times vary across machines and OS revisions; the common
fixture/settings and exact byte counts make the compared work explicit.

A final-cell tombstone costs 50 bytes even when its complete exhausted claim would fit in
48 bytes; the two-byte difference avoids rewriting other claims. An unchanged zone domain
writes no update. Appending one all-air claim writes 60 bytes (36-byte update header plus
24-byte bounds), without recapturing occupied chunks that share its space.

Capture sizes every occupied cell in each dirty chunk (up to 32,768 cells), then reuses that
preflight when sorting/serializing them; it also copies dirty descriptors and appended bounds.
The plan checks revision/counts and rejects stale reuse without another occupied-cell walk. Terrain capture still builds its ordinary
resident-dirty manifest. The dirty zone directory is bounded by claimed chunks and reserved
on registration; cell/timer/road commits allocate nothing for durable tracking. Dirty revisions
are independent of the 64-entry client history. Writer preparation retains changed buffers,
checks resulting full-image capacity arithmetically, and reserves native table growth before
the footer; it never scans or concatenates the unchanged zone payloads for an ordinary WAL cut.
Update-header counts/minimum extents are checked before native arrays are allocated, and fields
are validated during one preparation pass with exact consumption required before publication.
Applied replay prepares after footer/digest verification. Verification-only/already-applied
history and complete zone payloads with torn final framing retain strict field checks.

Reopen remains a whole-state operation: retained WAL sections are verified, the current base
is compacted fully, claim/frontier/deadline indexes are rebuilt, and all claimed terrain is
checked. The large exhausted case still spends 12.416 ms in service restore despite a 50-byte
update. Frozen compaction generations also copy complete encoded zone state. The raw base
zone image is released after decode/anchor hashing, so its up-to-32-MiB allocation no longer
overlaps replay/compaction. This change improves incremental save work; it does not make
startup or compaction incremental.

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
  the older base preserves the newer live cut and WAL. Save-as closes/reopens the actual export
  directory and compares its canonical zone bytes before restoring it. An allocation monitor
  verifies that the raw base read and recovery-compaction encoding never overlap.
- Reused capture plans reject intervening edits or durable acknowledgment. One-pass preparation
  still rejects impossible counts before allocation, partial/trailing bytes, duplicate cells,
  and late invalid materials. Applied replay, already-applied verification and complete-payload
  torn tails reject invalid cells without publishing a partial zone cut.
- Version-9/10 base and checksum-valid WAL files are rejected read-only. Damaged version bytes
  with stale header digests still report corruption. Format-10 quarry certification semantics
  and immutable-floor, warehouse-floor, cargo, terrain-hole and frontier checks remain active.

## Verification

Post-review validation on 2026-12-01:

| Command | Result |
| --- | --- |
| `zig build --summary all -j3` | 25/25 steps succeeded |
| `zig build test-world-service test-persistence -Dtest-filter=extraction --summary all -j3` | 106/106 passed, including allocation failure, raw-image lifetime, reopened export, stale-plan and single-pass parsing regressions |
| `zig build bench-extraction-save -Doptimize=ReleaseFast --summary all -j3` | 39 final measured samples completed; 9/9 benchmark/imported tests passed |

The initial submitted implementation (`6afd6d4`) also passed the complete Debug suite:
`zig build test --summary all -j3`, 58/58 steps, 3,993 passed and 8 skipped. This is the
pre-review full-suite result, separate from the post-review focused and benchmark runs above.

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
