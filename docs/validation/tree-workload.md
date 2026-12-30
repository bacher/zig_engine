# Forest authority workloads

```sh
zig build bench-tree-workload
zig build bench-tree-workload -Doptimize=ReleaseFast -Dtree-workload-rounds=5
```

The target runs three rounds per case by default. Set
`-Dtree-workload-rounds=1` for a smoke run. Each round starts with an empty save
in a temporary directory. The target prints counters and wall times for each
round, then medians for each case. Each invocation runs the workloads again,
including when the compiled benchmark is cached. The benchmark target is
opt-in.

## Cuts, growth, delivery and observation

`forest_lifecycle` runs on a flat 4×4×4-chunk world. It funds 24 compact adult
cuts, plants eight saplings and places one stone blocker in each adult mask.
One case has a regional client subscribed to four surface regions that drains
and applies updates. Both cases request a regular save at 570 world seconds
and wait for the authority to publish its capture sequence before advancing
the clock to 600 seconds. The saved clock must be 570 seconds, with 24 paid
cuts due at 600 seconds, eight saplings that have yet to attempt growth, and
zero log piles. The writer and deadline work can run concurrently after
capture. Their completion order can vary.

Both cases must commit 24 cuts and dispatch 24 log trips, complete the save
with modified chunks, and park all eight saplings on their stone blockers.
After those eight cells are cleared and the clock advances to 620 seconds,
all eight saplings must reach the young stage and all 24 logs must reach the
receiver. The target checks eight growth attempts in each phase and checks the
peak cut batch against the service's completion budget. The observer must see
the initial order and 24 accepted lumberjack jobs and eventually see them
retire. The regional row-update count can vary with publication and polling.

`capture_ms` runs from the save request to observation of the authority's
capture sequence. `cut_save_ms` runs from that request through cut, dispatch,
growth parking and save completion. `elapsed_ms` also includes blocker
removal, growth retries and delivery. Saved-state validation and the final
observer verification happen after sampling the end-to-end time. The
historical probe requested the save and advanced the clock back to back, so
its timing samples could include a snapshot at either world time.

## Cutting orders and shared food

`forest_contention` uses the same 24 adults in each case, with six rooted in
each 10×10 quadrant. A single food warehouse serves either one 20×20 order
or four 10×10 orders. Both select the same vertical range. In scarce cases
the fixture supplies another 1,800 food after the first deadline via the
normal crate-deposit path.

| Orders | Initial food | First starts by order | Waiting for food after first starts | Cuts at 30 s | All 24 cut at |
| --- | ---: | --- | ---: | ---: | ---: |
| One | 4,600 | 14 | 0 | 14 | 60 s |
| Four | 4,600 | 6, 6, 6, 6 | 0 | 24 | 30 s |
| One | 1,800 | 12 | 12 | 12 | 60 s |
| Four | 1,800 | 3, 3, 3, 3 | 12 | 12 | 60 s |

The clock stays at each deadline while the authority finishes due work and
admits the next wave. These rounds have no log receiver, so the 24 resulting
piles remain in the world. The fixture checks food use at 150 per cut and stock
decay at the 30-second boundaries. All orders must finish with zero pending
targets.

`admission_ms` includes seeding terrain, registering the warehouse, confirming
orders and waiting for initial paid starts. The other two durations measure
from the same start through the first cut deadline and all cuts, respectively.

## Generated forest save and reload

`forest_reload` uses a 2048×1024×32-chunk natural world, seed 12345, with
beaches disabled. The worker reads 16 chunks at X 113–116, Y 353–356, Z 16.
The fixture records file lengths for the base and all journal segments on
creation, after the visits, after a regular save, after advancing 15 world
seconds and saving, after a final save and compaction, and after recovery
opens the next journal segment.

Visits must leave disk size unchanged. Each save must capture zero modified
chunks, and recovery must yield zero terrain overrides and preserve the
clock. Both the original and reopened authorities must generate 16 chunks
from a cold service cache. Reopened block data and tree records must match
the originals exactly.

`first_visit_ms` includes cloning all 16 original chunks for comparison.
`open_prepare_ms` measures opening the compacted store and starting the new
authority. `reload_ms` includes comparison with the original records. The
benchmark uses the current generator and save format, printed on each run.

All timings include worker synchronization and can reflect polling and file
I/O. The benchmark enforces bounded progress and correctness. Timings cover
headless service work with an explicitly advanced clock.

The historical measurements and the comparison with the prior generator and
save format are in the [tree lifecycle validation report](tree-lifecycle.md).
