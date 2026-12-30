# Tree lifecycle validation

The acceptance criteria are defined in [the feature specification](../../specs/features/tree-lifecycle.md#acceptance-criteria).

## Acceptance evidence

Each row names the fixtures that exercise the criteria. Rows with a narrower fixture
state the remaining verification gap. World service links point to the source
revision used for this report.

| Criteria | Evidence |
| --- | --- |
| AC1–AC3, AC52, AC57 | Enumerate every rotated mask and reconstruct it across XYZ faces and the X seam. Generate a natural forest crown-first and root-first and compare blocks and records. Fail descriptor allocation, verify cleanup, and regenerate. [Catalog tests][catalog] · [Generation tests][generation] |
| AC4–AC5, AC29 | The service distinguishes built logs from living wood for mining, support and quarry admission. Blueprint capture rejects living wood at the selected cell. Cold saved roots protect their supporting soil even when the trunk is above the box. [Tree support fixture][support] · [Blueprint capture][capture] · [Cold root fixture][cold-root] |
| AC6 | Hand crafting produces one sapling in ten seconds. The player bench waits for output room before producing one sapling. An NPC batch reopens with its paid schedule and completes one delivery to matching stock. [Hand crafting][crafting] · [Player bench][player-bench] · [NPC bench][npc-bench] |
| AC7–AC12, AC26 | Planting fences the hand and clears grass. Tests run growth without observers at both deadlines and exercise future-mask obstructions, body exit, competing crowns, wakeup after the last obstacle, and stale or canceled recovery. [Growth transactions][growth] · [Cold growth][cold-growth] |
| AC13–AC14, AC28, AC47, AC50 | The Game cuts a seam branch while the root chunk is absent. It verifies leaf removal, aim cancellation, no submission at 9.999 seconds, one submission at 10 seconds, empty hands and all nine logs. Ordinary log timings remain three and nine seconds. [Game felling][game-fell] · [Timing][timing] |
| AC15, AC67–AC69, AC96 | Zero legal neighboring columns leaves six logs with no second pile. The NPC ledge case reopens through the original paid deadline and saves six logs. Layout fixtures verify 5+5, 6+4, two-log young trees and exclusion of a quarry-claimed floor at the seam. [Layout][pile] · [NPC ledge][ledge] · [Quarry floor][quarry-floor] · [Recovery][game-plant] |
| AC16–AC17 | Piles expose withdrawal only. The Game rejects an occupied-hand deposit and draws released slots from the latest stock. Authority fixtures exercise both winners for a last-log conflict and verify one recipient, immediate claim release and no fallback credit. [Game pile][game-fell] · [Withdrawal][withdrawal] · [Departure][depart] |
| AC18–AC19, AC30, AC87–AC88 | Game input tests exercise X, G inactivity, modal capture and height confirmation. Authority confirmation reviews wrapped bounds, two adults with the same XY at different heights, inclusive Z endpoints and exclusion of already assigned targets. [Game designation][menu] · [Authority discovery][discovery] |
| AC20, AC33–AC34, AC36, AC41, AC53 | A manual seam cut resolves the only assigned target without a cutting fee. Its two-column pile straddles a later order. Confirming, stopping and canceling that order preserve stock and the reserved trip. After the pile is drained, a replacement at the same root reopens through WAL and the compacted base. The replacement and a second newly mature tree stay outside the confirmed targets, and the latter supplies the warehouse after a manual cut. [Order and pile independence][independent] · [Snapshot race][snapshot-race] |
| AC21, AC31, AC48–AC49, AC78 | At 149 food the ledge target waits. Adding one food starts one protected cut and debits 150. Stop preserves the paid job, which remains at 29,999 ms and creates one six-log pile at 30,000 ms after saving at 12,000 ms. [Paid cut][ledge] |
| AC22, AC32, AC35 | The ledge order finishes with no destination. Separate pile fixtures use a manually felled tree, preserve stock with full or reserved warehouse slots across reopen, then refill the freed slot without a cutting order. [Paid cut completion][ledge] · [Automatic collection][pickup] |
| AC23, AC74 | Client frame fixtures verify yellow and green confirmed bounds, gray stopped bounds, culling, unobstructed targeting and removal. The wrapped stopped order resubscribes and reopens, and the exhausted quarry's bounds are retained by its own subscription. [Frame drawing][frames] · [Cut resubscription][regional] · [Exhausted quarry][quarry-resubscribe] |
| AC24 | A single save captures an overdue blocked sapling, a 12-second-old paid cut, a young tree's partially emptied pile and its reserved cargo in flight. Reopen restores exact world time, IDs, deadlines, food debit, stock and slot. The cargo arrives once, the cut completes once, and those results survive a second save and compaction. [Combined reopen][combined] |
| AC25, AC27, AC37, AC51, AC54–AC60 | Natural creation persists no terrain. Exploring a forest does not dirty it. A cut updates unloaded crowns, and crown-first reopen omits the removed tree. Other fixtures keep cleared leaves and placed logs through WAL recovery and eviction, compare flat-grown and natural records, and reject invalid geometry and old formats. Stale felling is tested independently of replanting at the same root. [Natural save][natural-save] · [Edited crown][pruned] · [Flat growth][cold-growth] · [Chunk codec][codec] · [Format gates][gates] |
| AC38–AC40, AC43–AC44, AC46 | Growth fills a pruned neighbor cell; felling the original tree keeps it. Cleanup preserves replacement blocks and shared occupied leaves until the last crown and leaves empty holes alone. A local probe also cut the later-grown tree first and verified the shared leaf across reopen. [Crown growth][shared-grow] · [Cleanup][shared-cut] · [Edited crown after reload][pruned] |
| AC42, AC45, AC79–AC84, AC91 | Warehouse and bench routes share one deadline and account for promised slots across piles and suppliers. Tests exercise immediate dispatch, cadence, fresh stock arriving independently, full slots, stopped/ineligible benches, and one last log arriving after reopening. The saved cooldown is checked at 300 and 999 ms in regression tests. A local probe also verified dispatch at exactly 1,000 ms after reopen. [Authority dispatch][dispatch] · [Automatic cadence][matching] · [Restored cooldown][cooldown] · [Last cargo][last-cargo] |
| AC61–AC66, AC86, AC92–AC95 | Discovery scans cold images without claiming unseen space. Growth fixtures cover a temperate cave, climate rejection, a blocked adult crown on the first deadline, targeting feedback, and wakeup into a full 20-minute interval. Wrapped aliases choose the same variant. Placement refuses a root with no fitting variant or supported soil inside a quarry. Uprooting rejects a changed stage or lifetime. A local probe also verified that two roots five blocks apart with disjoint masks both matured. [Cold discovery][discovery] · [Natural climate][climate] · [Growth][growth] · [Game planting][game-plant] · [Catalog][catalog] |
| AC70 | The player climbs and stands on the living stem of a pruned young tree. A pallet placement on the same stem fails structural validation. [Movement][movement] · [Tree support][support] |
| AC71–AC73, AC75–AC77, AC89–AC90 | Run the real scheduler at the exact area limits up to 50. Restore six paid cuts without another debit. Publish nine remaining, six working and a limit of six. Cancellation releases pending targets. Two cuts contend for one pallet while a third waits for capture. A wrapped sweep reverses with its first corner, survives reopen, and reconsiders unfunded targets as food arrives. [Concurrency][concurrency] · [Publication][regional] · [Sweep and contention][sweep] |
| AC85 | The Game recomputes pile clearance when the player steps onto the only second pallet position and commits a six-log pile. The absence of a loss notice was checked in the UI path. [Player overflow][game-overflow] · [NPC overflow][ledge] |

## Supplemental local probes

Two temporary world-service tests exercised three additional scenarios in a separate
source copy. These probes passed alongside the test root's 10 module tests. They
supplement the committed regression tests.

- Saved an active pile's deadline at 300 ms. After reopening, the first log arrived
  at 500 ms, no second trip departed at 999 ms, and a new trip departed exactly at
  1,000 ms.
- Planted at storage roots (38, 31, 64) and (43, 31, 64). Both deterministic adult
  masks fit and both trees reached adulthood at 30 world minutes.
- Pruned the first tree to clear growth for the second tree, then cut the second tree
  first. The shared leaf at (39, 29, 70) remained after WAL reopen. Cutting the first
  tree cleared it.

## Forest generation workload

The [forest authority benchmark](tree-workload.md) reproduces the matched save
and reload with the current generator and format, the forest simulation with
and without an observer, and the order subdivision and food contention cases.

Seed 12345, three rounds, beaches disabled, using the same 16 XY columns for the
generator comparison. Column time sums cold column initialization. Snapshot time
sums chunk and surface extraction. Tree memory is retained descriptor storage,
including list capacity. The version 2 run used the default world dimensions and a
64-column cache. Each prepared column occupies 31,296 bytes, up to 2,002,944 bytes
for the full cache. Across 32 vertical chunks per cached column, median time was
8.809 ms and p95 was 9.246 ms.

| Generator | Roots | Column time | Snapshot time | Surface faces | Peak face bytes | Retained tree bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Version 1 | 124 | 5.981 ms | 54.159 ms | 31,427 | 9,252 | 0 |
| Version 2 | 110 | 6.809 ms | 59.552 ms | 36,751 | 11,424 | 5,328 |

The current benchmark selects its representative forest using version 2. In this
separate sample, 16 columns cover 31 chunks and 92 adult roots, with mean height
11.18 blocks, 34,577 exposed faces and 8,208 retained metadata bytes. Peak retained
metadata is 360 bytes per chunk. Eviction and reopen preserved derived surface,
boundary and climate digests at all 17 representative sites. A format-30 service
test records zero changed chunks and zero persisted terrain overrides after
viewing untouched forest. [Benchmark][benchmark] · [Clean save][natural-save]

### Matched save size and cold reload

A temporary service probe ran three times for each production version using the
same seed, beach setting, and 16 forest chunks (X 113–116, Y 353–356, Z 16).
The probe read each chunk once on the authority, requested Save, advanced 15
world seconds and saved the clock, then compacted and reopened the save. It
compared all regenerated block and tree records with their original values.
Format 29 ran on the last version 1 revision, `c8f7487`. Format 30 ran with
version 2. Each version reopened its own save.

| Generator and save format | New | After visits | After Save | After clock Save | Compacted | Open and prepare median | Regenerate 16 chunks median |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Version 1, format 29 | 368 B | 368 B | 554 B | 740 B | 248 B | 246.010 ms | 95.900 ms |
| Version 2, format 30 | 368 B | 368 B | 554 B | 740 B | 248 B | 249.175 ms | 107.590 ms |

Sizes sum the base and journal file lengths. Both versions generated 16 chunks
after reopening and wrote zero terrain overrides. The additional journal bytes
came from the two explicit saves. The timings measure authority reads and world
preparation in Debug on arm64 macOS.

## Forest simulation workload

The controlled-clock workload used the same flat 4×4×4-chunk fixture in three runs
per mode on arm64 macOS in Debug. It funded 24 compact adult cuts, planted eight
saplings with one removable adult-mask blocker each, and provided 24 warehouse slots
for logs. The observer subscribed to four surface regions and drained regional
updates. Each run requested a normal save immediately before advancing to the shared
cut and growth deadline, then cleared the eight blockers and advanced 20 world seconds.
The [reproducible benchmark](tree-workload.md#cuts-growth-delivery-and-observation)
waits until the authority captures the 570-second snapshot before advancing
to the deadline.

| Mode | Cuts | Departures and handovers | Cut, dispatch and save median wall time | End-to-end median wall time |
| --- | ---: | ---: | ---: | ---: |
| No observer | 24 | 24 each | 216.460 ms | 224.134 ms |
| One regional observer | 24 | 24 each | 244.937 ms | 254.534 ms |

The largest service batch committed eight cuts in every run. Each of the eight
changed blocker cells triggered one growth attempt, and all eight saplings advanced.
The observer consumed 42–45 regional baselines and deltas. Wall times include
test polling and filesystem work. The warehouse filled in 20 simulated seconds,
equivalent to 1.2 handovers per world second over the measured delivery window.
[Cut scheduler][concurrency] · [Publication][regional] · [Growth batch fixture][growth-batch]

### Subdivision and food contention

A separate temporary probe used the same 24 compact adults in all four
configurations, with six rooted in each 10×10 quadrant and one shared food
warehouse. It compared one 20×20 order with four 10×10 orders, each selecting the
same vertical span. The ample cases started with 4,600 food. The scarce cases
started with 1,800 food, enough for 12 cuts, and received another 1,800 at the
first cut deadline. There was no log receiver in this probe.

| Orders | Food | First starts per order | Completed at 30 world seconds | All 24 complete at | Median wall time |
| --- | --- | --- | ---: | ---: | ---: |
| One 20×20 | Ample | 14 | 14 | 60 s | 205.456 ms |
| Four 10×10 | Ample | 6, 6, 6, 6 | 24 | 30 s | 206.900 ms |
| One 20×20 | Scarce | 12 | 12 | 60 s | 208.911 ms |
| Four 10×10 | Scarce | 3, 3, 3, 3 | 12 | 60 s | 206.892 ms |

Each configuration ran three times in Debug with a controlled clock. Under
scarcity both configurations spent the initial food exactly once and waited for
replenishment. The four orders each obtained three of the first 12 starts.
The largest completion batch was eight in every configuration.

## Manual walkthrough

Opened a format-30 flat save in the macOS voxel app at 2560×1704 pixels (1280×852
logical). In ordinary play, a green cutting frame and a yellow quarry frame
remained visible with the tool closed. X opened both work choices, G did not open a
tool, and spectator X retained removal. With the crosshair on the adult trunk,
the HUD reported its stage. Holding E for about 11 seconds cleared the trunk and
crown and produced a strapped two-column pile with empty hands. A fresh E hold
moved one log to the hand, and Tab offered the 10-second sapling recipe.

Shift+X listed both orders. The cutting row showed one tree remaining,
zero of two lumberjacks and one tree waiting for food. After reopening, the two
frames, the partially emptied pile and the carried log returned. The shortcut
hint appeared in the lower-right corner, clear of the Color Grading panel. Stop
and Cancel were visible in the UI. Their effects are exercised by the automated
order, publication and frame tests. [HUD regression][hud] · [Frame drawing][frames]

The HUD regression also verifies that the work shortcut yields to placement and
tree feedback, that the held-food chip stays below placement feedback, and that
explicit work status remains visible. [Narrow-screen feedback][targeting-hud]

At 360×240 with empty hands, the full shortcut and the simulation warmup label
fit in separate lanes. The narrow-screen regression also exercises scaled
viewports, held food during the overload warning, and crafting. The shortcut
yields during crafting and when a short viewport leaves insufficient room below
the crosshair. [Simulation and shortcut layout][simulation-shortcut]

## Automated suites

```sh
zig build -j3 install test test-generation test-world test-world-service test-food-payment test-direct-workbench test-regional-observation test-persistence test-app --summary all
```

The initial integration run succeeded at all 119 steps, with 13,353 tests passed
and 36 skipped. The follow-up shortcut regressions passed 15 tests in their filtered
run.

The Metal GPU suite passed 178 tests and skipped two. Capture, warehouse, warehouse
client, warehouse haul scheduling and packed geometry suites passed 2,503 tests
and skipped five.

[catalog]: ../../src/voxel_app/tree_shapes_tests.zig
[generation]: ../../src/voxel_app/generation_tree_pipeline_tests.zig#L94
[support]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L22432
[capture]: ../../src/voxel_app/blueprint.zig#L466
[cold-root]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L22347
[crafting]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L44229
[player-bench]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L45064
[npc-bench]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L47211
[growth]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L20742
[cold-growth]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L21236
[game-fell]: ../../src/voxel_app/main.zig#L14812
[game-overflow]: ../../src/voxel_app/main.zig#L14942
[game-plant]: ../../src/voxel_app/main.zig#L14662
[timing]: ../../src/voxel_app/extraction_timing.zig#L35
[pile]: ../../src/voxel_app/log_pile_tests.zig
[ledge]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L19751
[quarry-floor]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L19017
[withdrawal]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L22520
[depart]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L22701
[menu]: ../../src/voxel_app/main.zig#L16072
[discovery]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L19149
[snapshot-race]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L19228
[pickup]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L22788
[frames]: ../../src/voxel_app/main.zig#L11771
[regional]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L19956
[quarry-resubscribe]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L37440
[independent]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L23458
[hud]: ../../src/voxel_app/main.zig#L15847
[targeting-hud]: ../../src/voxel_app/main.zig#L15907
[simulation-shortcut]: ../../src/voxel_app/main.zig#L15983
[combined]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L23310
[natural-save]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L18834
[pruned]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L18920
[codec]: ../../src/voxel_app/persistence/format.zig#L1079
[gates]: ../../src/voxel_app/persistence/storage.zig#L3182
[shared-grow]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L20858
[shared-cut]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L20333
[dispatch]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L22613
[matching]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L22899
[cooldown]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L23174
[last-cargo]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L23117
[climate]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L21066
[movement]: ../../src/voxel_app/player_climb_tests.zig#L116
[concurrency]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L19887
[sweep]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L20066
[benchmark]: ../../src/voxel_app/generation_benchmark.zig
[growth-batch]: https://github.com/bacher/zig_engine/blob/70500e1888492c2ff6c3428d33903be12113ad88/src/voxel_app/world_data_service.zig#L21391
