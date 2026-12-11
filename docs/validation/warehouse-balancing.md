# Warehouse balancing validation

The [feature contract](../../specs/features/warehouse-balancing.md) is implemented across
role selection, durable cargo and dispatch deadlines, normal-pair geometry and hysteresis,
retained matching, scarce-source turns, arrival preference, and regional cargo observation.
This record maps the contract to automated tests and records component costs on 2026-12-11.
It does not claim sustained full-economy throughput or a completed interactive GPU pass.

## Accepted work and client presentation

A successful automatic warehouse dispatch transfers one physical block into cargo and one
incoming reservation together. Every destination shares the source's next-departure deadline:
actual acceptance plus 1,000 simulation milliseconds, at every active pallet count, including
zero. Idle time earns no extra departures. Role, pallet and Stop/Enable edits, and reopen,
preserve accepted work and that deadline. A zero-active normal warehouse can drain stock,
including stock supplied by an earlier accepted arrival, but cannot accept new balancing
cargo or suppress a neighbor link as a relay.

Normal-pair hysteresis is durable independently of live cargo. A new pair starts idle;
above 10 percentage points it may activate, and at or below 5 points it becomes idle.
A whole block must reduce the projected gap. Configuration and eligible-neighbor changes
clear the active direction; stock availability alone does not. Rebuilding derived indexes
on reopen preserves saved pair directions.

Q1 uses source-local turns over retained construction-site and requesting-warehouse links.
It advances the saved in-session position only after successful dispatch and retains it
through empty stock. The cursor is disposable and restarts on reopen; cargo and obligations
do not. Q2 compares ready offers from the same simulation time: a quarry wins only when its
extraction plus haul arrives more than 30 seconds before a provider. Exactly 30 seconds keeps
the provider. A later offer cannot replace an accepted promise.

The common regional stream publishes accepted warehouse endpoints and timestamps. Clients
can join only a middle chunk, lose endpoint interest, resync or pause without changing stock.
Loading and unloading each hold for `min(100 ms, duration / 4)` inside the accepted interval;
travel uses the remaining interval. At the accepted arrival time, cargo remains at the
endpoint until committed handover is observed. This is presentation only. A zero-duration
shared-cell delivery has no visible flight or gesture and still completes exactly once and
sets the ordinary source deadline.

The current range remains inclusive 5,000 m between fixed envelope centers with shortest
wrapped X. The minimum-time base-level side-halo pair and canonical tuple tie-break do not
read terrain or require roads, floors or walking access. The existing whole-object 100 m
quarry/construction supply rule is separate. Road-aware logistics, production allocation,
Retire and finite food remain later features.

## Acceptance evidence

The named tests below are in the existing native test targets. Shared tests cover several
criteria where they exercise the same coherent transition; counts across targets overlap.

| Criteria | Automated evidence |
| --- | --- |
| AC1: inclusive wrapped 5 km | [supply_geometry.zig](../../src/voxel_app/supply_geometry.zig): `warehouse haul geometry uses inclusive 5000 metre wrapped center range`; [warehouse_balance.zig](../../src/voxel_app/warehouse_balance.zig): `warehouse balance range is inclusive wrapped full 3D envelope center distance`. |
| AC2: stock-independent relay and zero-active exclusion | [warehouse_balance.zig](../../src/voxel_app/warehouse_balance.zig): `warehouse balance witnesses ignore stock and exclude disabled zero-active role and material`; [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `automatic warehouse haul follows normal relay neighbors and handover stock through a real chain`. |
| AC3, AC5, AC7: whole-block improvement, local propagation and projected incoming | [warehouse_balance.zig](../../src/voxel_app/warehouse_balance.zig): `warehouse balance exact fractions preserve whole blocks surplus and incoming promises`; [warehouse_haul_scheduler.zig](../../src/voxel_app/warehouse_haul_scheduler.zig): `warehouse haul scheduler one-block fill hysteresis and no indivisible swap`. |
| AC4: exact 10/5 boundaries | [warehouse_balance.zig](../../src/voxel_app/warehouse_balance.zig): `warehouse balance idle activation and active stop boundaries are explicit`; [warehouse_state.zig](../../src/voxel_app/warehouse_state.zig): `warehouse balance retains active direction between flights and stops at five points`. |
| AC6, AC10: accepted arrivals survive Stop, capacity and role edits/reopen | [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `warehouse haul real executor saves pause and midway restart and preserves paid Stop role edits without observers`; [persistence/warehouses.zig](../../src/voxel_app/persistence/warehouses.zig): `warehouse haul codec restores in-flight promises and post-handover cooldown exactly once under allocation failure`. |
| AC8: object turns across scarce restocks | [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `automatic shared stock gives a ten cell site and requester two of four separate scarce restocks`, `automatic shared stock skips unsupported stopped removed and satisfied contenders immediately`, and `automatic shared stock preserves the actual nearest supplier with overlapping sources`. |
| AC9: strict 30-second arrival comparison and accepted promise | [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `automatic arrival preference uses actual twenty second quarry and strict thirty second savings in either caller order` and `automatic arrival preference ordinary late enable and restock preserve the accepted last deficit`. |
| AC11: observation has no resource authority | [regional_job_client.zig](../../src/voxel_app/regional_job_client.zig): `regional warehouse haul middle-only joins resyncs and arbitrary endpoint interest retire only on committed handover`; [cargo_presentation.zig](../../src/voxel_app/cargo_presentation.zig): `cargo presentation warehouse haul fits endpoint handling and direct flight inside acceptance then holds for authority`; [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `regional warehouse haul automatic middle observers unload rejoin and restore paid Stop role edits before exactly one handover` and `regional warehouse haul slow observer preserves identical paced automatic inventory and promise outcomes`. |
| AC12: directed replenishment stops at projected target | [warehouse_state.zig](../../src/voxel_app/warehouse_state.zig): `warehouse haul allowed role directions and directed target preserve normal buffer admissions`; [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `automatic warehouse haul selects known requesters and nearest admissible suppliers with role policy`. |
| AC13: creation role selection/default/cancel | [main.zig](../../src/voxel_app/main.zig): `warehouse creation defaults each candidate to Normal and submits the chosen material and role`; [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `warehouse role commands atomically register edit stopped obligations and replay outcomes`. |
| AC14: zero-active receiver fill ranking | [warehouse_balance.zig](../../src/voxel_app/warehouse_balance.zig): `warehouse balance zero-active drain ranks fraction then distance then stable identity`; [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `automatic warehouse haul zero active normal source drains to lower fill before distance`. |
| AC15: shared 1,000 ms deadline at 0/1/25 active pallets | [warehouse_state.zig](../../src/voxel_app/warehouse_state.zig): `warehouse haul shared source cooldown commits only successful one-block dispatches`; [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `automatic warehouse haul paces overlapping routes and manual stock wakes across idle without catchup credit`. |
| AC16: durable direction between flights | [persistence/warehouses.zig](../../src/voxel_app/persistence/warehouses.zig): `warehouse balance codec preserves active ten point gap without cargo and defaults idle under allocation failure`; [warehouse_state.zig](../../src/voxel_app/warehouse_state.zig): `warehouse balance retains active direction between flights and stops at five points`. |
| AC17: configuration/topology reset | [warehouse_state.zig](../../src/voxel_app/warehouse_state.zig): `warehouse balance configuration toggles clear directions and preserve the departure clock` and `warehouse balance topology toggles reset suppressed pairs while far topology preserves them`. |
| AC18: same-cell handover/retry/deadline | [warehouse_state.zig](../../src/voxel_app/warehouse_state.zig): `warehouse haul shared side cell is due at dispatch and retains cooldown without live cargo`; [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `warehouse haul zero duration completes once at dispatch time and successful departures alone set source cooldown`; [cargo_presentation.zig](../../src/voxel_app/cargo_presentation.zig): `cargo presentation warehouse short trips scale handling without adding duration and empty shared halos stay invisible`. |
| AC19: terrain-independent minimum-time endpoint pair/ties | [supply_geometry.zig](../../src/voxel_app/supply_geometry.zig): `warehouse haul geometry globally minimizes side pair and canonical wrapped tuple`; [world_data_service.zig](../../src/voxel_app/world_data_service.zig): `warehouse haul explicit requests cannot bypass authoritative normal relay geometry`. The endpoint selector accepts geometry alone; there is no terrain/floor/road reader. |

The [main.zig](../../src/voxel_app/main.zig) regression `cargo render Game time-only projection respects slowdown pause and late construction or warehouse handovers in both control modes`
additionally exercises
ordinary package application, shared cargo batch preparation, controlled simulation time
and local pause. These CPU fixtures do not stand in for human-played smoke testing, a GPU
capture or target-PC frame timing.

## Component performance

Measurements below use Zig 0.16.0, aarch64 macOS and the shipping wrapped world dimensions
65,536 × 32,768 × 1,024 cells. CPU timings use the thread CPU clock and are single-invocation
observations, not hardware budgets. The opt-in benchmark calls the actual flight index,
regional publication, client cache, cargo interpolation, cube packing, frustum culling and
warmed batch append helpers. It does not run live resource admission, persistence, a whole
economy, GPU upload or draw calls. Synthetic routes may overlap and use placeholder object
identities; the world-diagonal route deliberately exceeds the warehouse dispatch range.

### Index allocation and route references

The worldwide case holds **100,000 concurrent indexed jobs**: 33,333 quarry jobs, 33,334
construction jobs and 33,333 warehouse hauls. Each 4,096-job case holds 1,365 quarry,
1,366 construction and 1,365 warehouse-haul jobs. The extreme case holds 1,024 jobs, not
100,000. Every reported acceptance, refresh and retirement is actually executed.

| Route shape | Live jobs | Memberships | Regions/job | Distinct regions | Owned bytes after fill | Peak allocated bytes | Accept / refresh / retire CPU ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| Scattered short local | 100,000 | 575,000 | 5–7 | 499,339 | 236,120,720 | 262,049,464 | 112.121 / 39.676 / 76.257 |
| Existing regional | 4,096 | 397,312 | 97 | 212,112 | 97,164,848 | 118,874,488 | 35.406 / 18.391 / 24.188 |
| Existing extreme world diagonal | 1,024 | 2,127,872 | 2,078 | 2,078 | 36,450,624 | 36,450,624 | 59.593 / 3,085.377 / 43.332 |
| Scattered horizontal 5,000 m | 4,096 | 644,096 | 157–158 | 644,096 | 240,468,016 | 240,468,016 | 93.063 / 1,075.671 / 90.243 |
| Overlapping horizontal 5,000 m | 4,096 | 643,072 | 157 | 157 | 12,753,496 | 12,753,496 | 13.683 / 200.919 / 11.565 |

Refresh counts are 100,000 except the existing regional case, which executes 4,096. Refreshes
retain endpoints; quarry status advances to hauling, construction finish metadata changes,
and warehouse-haul accepted metadata is republished unchanged. They allocate no memory and
leave owned bytes unchanged. This measures index maintenance, not authoritative rescheduling.

Owned/peak bytes come from the allocator below all containers, including hash and list spare
capacity. The DTO is retained once per live job; regional pages retain 8-byte IDs, and each
membership stores its region/page location in 8 bytes. A page directory slot is 40 bytes.
In the scattered 5 km case, membership arrays use 5,152,768 bytes, reference capacity uses
41,222,144 and directory capacity uses 103,055,360. One small reference list per distinct
region and hash capacity make this shape expensive. The dense 5 km case instead uses
5,144,576 membership bytes, 5,144,576 reference-capacity bytes and 533,800 directory bytes.
There is no measured 100,000-job all-long-route or world-diagonal memory claim and no
extrapolation presented as a live workload. All index allocations return to zero on deinit.

### Middle-only publication and CPU render preparation

Each case subscribes one client to the physical middle chunk of job 1, asserts that neither
endpoint chunk is subscribed, and installs every page through the actual cache. The table
reports the observed subset, not all worldwide jobs. No data-map or terrain residency is
required for this cargo preparation.

| Route shape | Cached jobs | Join envelopes | Max rows/envelope | Max owned bytes/envelope | Total publication / client apply CPU µs | Client allocated bytes | 256 CPU preparation frames µs | Warm batch bytes | Visible on last frame |
| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: |
| Short local, 100,000 worldwide | 1 | 1 | 1 | 344 | <1 / 6 | 5,440 | 9 | 16 | 1 |
| Existing regional | 1 | 1 | 1 | 344 | <1 / 1 | 5,440 | 11 | 16 | 1 |
| Existing world diagonal | 1,024 | 16 | 64 | 12,944 | 22 / 220 | 990,352 | 5,484 | 16,384 | 683 |
| Scattered 5 km | 1 | 1 | 1 | 344 | <1 / 1 | 5,440 | 8 | 16 | 1 |
| Dense 5 km | 4,096 | 64 | 64 | 12,944 | 60 / 763 | 3,958,000 | 24,545 | 65,536 | 4,096 |

A baseline resolves at most one directory slot and 64 IDs per envelope; measured cache
record visits are at most 128 per envelope. The existing package ceiling is 16 envelopes
and 207,104 task-payload bytes before the outer package header. A dense join therefore
continues across bounded pages. The benchmark measures individual envelopes, not service
mailbox throughput. CPU preparation visits only cached jobs and allocates nothing after
batch capacity is reserved. It includes frustum rejection, which explains the smaller
visible subset in the diagonal fixture; it does not imply all cached cargo is on screen.

### Retained discovery and scarce-source allocation

The existing 4,096-warehouse dense scheduler fixture completes cold discovery in 322,467
examinations, with at most 17 examinations and one start per turn. It retains 7,430,912
estimated owned bytes. There are 4,097 candidate examinations and one competitor examination;
a new stock departure reuses geometry and examines one competitor. The idle scheduler's
counters remain unchanged over 100 turns. Enumerating 4,095 requester objects takes 4,159
examinations (including 64 bitset words), a 56-byte query and no additional edge storage.

The steady-flight fixture has 64 sources, 128 receivers and 128 live flights. Completing
64 handovers causes zero matching examinations, wake visits or notification-word visits;
the next wave starts 64 jobs. The source-turn fixture visits 256 unsupported sites in
256 claimant examinations over six scheduler turns before one ready requester dispatches.
That ReleaseSafe run takes 1,857 µs of thread CPU and wall time from restock through
successful dispatch, after cold link discovery.

The Q1 source table uses 232 bytes per source entry and an estimated 1,974,304 bytes at the
4,096-source reserved capacity. Construction-side retained stock links add
`8T + 232S + 8W + 296` bytes for T discovered target references, S linked sources and W
active watches; the representative fixture uses 80,680 bytes. This tracking preserves the
agreed object turns; it did not require the construction-first fallback.

## Reproduction

```sh
zig build bench-cargo-transit -Doptimize=ReleaseFast \
  --global-cache-dir /private/tmp/zig-engine-global-cache -j3 --summary all
zig build test-warehouse-haul-scheduler -Doptimize=ReleaseFast \
  -Dtest-filter='warehouse haul scheduler dense 4096' \
  --global-cache-dir /private/tmp/zig-engine-global-cache -j3 --summary all
zig build test-warehouse-haul-scheduler -Doptimize=ReleaseFast \
  -Dtest-filter='dense in flight handovers' \
  --global-cache-dir /private/tmp/zig-engine-global-cache -j3 --summary all
zig build test-world-service -Doptimize=ReleaseSafe \
  -Dtest-filter='automatic shared stock visits 256 unsupported' \
  --global-cache-dir /private/tmp/zig-engine-global-cache -j3 --summary all
```

The cargo benchmark passed its one opt-in test. Each scheduler command passed both
selected/imported tests; the scarce-stock service command passed nine. Broader feature
regression results belong to the final combined
run; these component measurements leave target-PC whole-frame/GPU, sustained mixed economy,
many clients and save-pressure validation open.
