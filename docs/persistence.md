# World persistence

The voxel application saves world overrides and player checkpoints using the v1 [feature contract](../specs/features/world-persistence.md) and [binary format](../specs/formats/world-persistence-v1.md). The demo application has no persistent world.

## Select a world

```sh
zig build run_voxel -- --create-world saves/my-world
zig build run_voxel -- --world saves/my-world
zig build run_voxel -- --world saves/my-world --player-id 2
zig build run_voxel -- --ephemeral
```

Opening never implicitly creates or replaces a world. Without arguments, the app opens `saves/default`; create it explicitly first. Paths are relative to the launch directory, before asset startup changes the working directory. Creation creates missing parent directories and refuses an existing save or orphaned persistence artifacts. Existing parent-directory aliases such as macOS `/tmp` work normally; the world directory itself cannot be a symlink. Creation succeeds only after the new directory entries and initial base pass their required durability barriers. A failure can leave empty directories or recovery evidence, which creation preserves. `--ephemeral` deliberately keeps changes only in memory. Player identity is a local u64 (default 1); networking, authentication, and Steam identity are deferred.

Opening takes exclusive ownership through `world.lock`, validates and recovers storage, and uses the saved world dimensions/generator settings. Invalid or incompatible saves report an error with the selected path. Do not delete or edit journals to work around an error: they may contain the only recoverable version. Back up a world while its owning process is closed.

## Save compatibility

### Development and release policy

The game has not had its first release. Until then, do not spend development effort
implementing or maintaining backward compatibility or save migrations between development
builds. Incompatible development saves may be rejected, and starting a new world is
acceptable. Existing support for older encodings describes current behavior, not a commitment
to preserve that support through further development.

After the first release, aim to minimize changes to gameplay logic. Save migrations may be
needed between released game versions; their policy, supported transitions, and implementation
will be discussed and designed separately. That future migration scope covers released game
versions only, not intermediate development builds, including builds between releases.

### Current version gates

The base and every WAL segment must use format 30. Both playable profiles use generator
ID 2, version 2. The loader rejects older save formats and unsupported generator descriptors
before gameplay. Create a new world to play after this change.

Each saved chunk includes an explicit tree descriptor list, which can be empty. The service
generates natural trees only for requested terrain. Viewing and evicting an untouched forest
chunk creates no persistent override. A cut saves each affected chunk, including unloaded
crown chunks, together with its new log pile and lifetime counter. The same save
captures growing trees, ordered targets, paid cuts, and pile stock. Reopen restores
growth and paid cut deadlines against the saved world clock. Each remaining pile
offers logs again at its saved departure deadline. Paid deliveries keep their cargo
and destination reservation after the source pile is collected.
Saplings use item ID 31 in player inventory, workbench output and paid batches,
warehouse stock and freight.
[Tree lifecycle](../specs/features/tree-lifecycle.md) ·
[Tree save records](../specs/formats/world-persistence-v1.md#metadata-semantics-and-size-bounds) ·
[Lifecycle validation](validation/tree-lifecycle.md)

Under the current pre-release policy, a sufficiently incompatible gameplay or data
interpretation change advances the write version and raises the minimum readable version to
exclude incompatible older worlds. Raising only the write version would leave those old
saves readable. This applies even when the byte layout has not changed, and covers terrain,
saved blueprint libraries, and unfinished construction sites together. Generator
identity/version guards likewise reject unsupported algorithms. All accepted saves use the
current game logic.

### Component format history

Metal ore, limestone, clay, and coal use their existing IDs 16–19 in the one-slot
inventory, warehouse stock, and accepted delivery cargo. This extends the allowed material
values without changing inventory schema 1. The extension originally landed in format 9;
format 15 keeps those IDs and their ordinary placement/support rules.

Toolbox uses ID 24 in terrain, the carried slot and warehouse cargo. Its addition extends
material allowlists. Format 20 advances the writer for the toolbox material and inventory
schema 2. Format 21 adds cement (25) and plain
concrete (26) to material storage, including quarry cells. Quarry cells retain the adaptive-road
code 24 and now encode toolboxes as 27.

Version 22 uses `ZGWARE08` for warehouse-to-workbench ingredients and
workbench-to-warehouse products. Both directions share the existing 122-byte
delivery record and preserve the paid route, cargo and destination promise.
Global schema 5 (`WB03`) saves workbench registrations, selected recipes,
operating state, input and output buffers, freight reservations, the next
outbound departure, and paid batches including batches waiting for output space.
It preserves the arrival timing of a single ingredient that can set the next NPC
batch's assigned start, including a handover awaiting processing at the save cut.
Global schema 2 restores an empty workbench state. Schema 3 restores workbench
registrations with empty buffers, no selected recipe, and no accepted work.
Schema 4 (`WB02`) restores production and rebuilds arrival eligibility at the saved clock.
[Binary format and compatibility](../specs/formats/world-persistence-v1.md#warehouse-registrations-and-accepted-cargo)

Format 23 adds ordinary baskets (material 27) and food crates (28). A held crate
uses inventory schema 3. A placed crate adds a sparse metadata row with actual
units, the last settled spoilage boundary and the placement lifetime. Format 24
adds registered gatherers to global schema 6, preserving identity, stock, enabled
state and progress. A basket without a registration in a save stays ordinary terrain.
Format 25 adds perishable warehouse balances and edible incoming units. Format 26
uses `ZGWARE10` for the new tariff. Older accepted jobs keep their cargo, deadlines
and obligations. The reader verifies the old route cost before updating its
annotation and does not debit food on restore. Format 27 uses `ZGWARE11` for food
freight and active food warehouse pairs, preserving the post-payment load,
scheduled handover and edible promise. Format 28 adds direct bench-to-bench
freight in `ZGWARE12`. Format 29 adds workbench-sourced construction in `ZGWARE13`.
Both carry their paid schedules, sender lifetimes and destination claims or promises
in the same 122-byte delivery records. [Food save records](../specs/formats/world-persistence-v1.md#global-and-player-records) ·
[Delivery save records](../specs/formats/world-persistence-v1.md#warehouse-registrations-and-accepted-cargo)

Version 19 uses `ZGWARE07` to retain active Normal-pair directions after cargo
arrives. A reopened pair whose fill gap remains above five and at most ten percentage
points continues its active direction; absent pairs and warehouse images from before pair directions begin
idle. Pair references bind current warehouse IDs and lifetimes through the sorted
registration table. Sparse saves store only actual active pairs; a two-bit dense
fallback bounds exceptionally dense state. The image cap is 18 MiB; the save
working/output maxima stay 64/32 MiB. Full tasks plus every modeled pair need
18,333,237 encoded bytes before sparse food extensions.

Version 18 uses `ZGWARE06` to save timed warehouse hauls with fixed pickup, dropoff,
dispatch, arrival and paid travel cost, plus each source's next dispatch time.
The cooldown remains saved after handover. Reopen rebuilds arrival deadlines from
live jobs and retains cargo, destination promises and obligations in the same
terrain, player, construction and clock cut. Older `ZGWARE04`/`ZGWARE05` images
restore zero cooldown and preserve their unscheduled transfers. No offline time
is added. The full-count image is 16,236,592 bytes within the existing 16 MiB
image and 64 MiB save budgets.

Version 17 introduced `ZGWARE05` to save warehouse roles as Normal, Requesting or Providing.
Role changes preserve Stop, material, stock and accepted work. The reader restores
format 16's `ZGWARE04` registrations as Normal; unchanged older images may remain
inside newer snapshots. The extra byte per warehouse fits the existing 16 MiB image
and 64 MiB save budgets.

Version 16 introduced `ZGWARE04` to store accepted construction deliveries with their target,
pickup, dispatch, arrival and installation deadline. Reopening restores the target claim
and the source's physical refund capacity from the job.

Version 15 introduced `ZGWARE03` for a sparse active-delivery ledger. Each handover
retires its ID immediately; monotonic issuance and a cumulative retired count
recognize old retries without terminal records or scans through historical IDs.
Its shared snapshot still accounts for every live cargo, promise and obligation.
[Retirement validation and workload replay](validation/completed-delivery-retirement.md).

Version 14 adds each quarry's enabled/stopped mode and metadata revision. `ZGEXTR03`
base records retain bounds and mode; `ZGEXDL02` updates carry appended records,
changed modes and occupied-chunk replacements separately. Mode-only saves leave
occupied buffers untouched. Capture acknowledgments compare mode revisions so an
older save cannot clear a later toggle. The shared cut also preserves job phases,
reservations and manual edits. [Quarry Stop/Enable validation](validation/quarry-stop-enable.md).

Version 13 introduced one quarry extraction/haul job in the accepted-delivery image,
including cargo, both start timestamps, deadlines, endpoint and fixed travel cost.
The shared WAL captures the removed source, terrain/zone effects, reservation and
job phase together. Recovery validates the source and destination relationships and
rebuilds local extraction places, obligations and deadlines. See
[durable quarry job validation](validation/durable-quarry-jobs.md).

Version 12 introduced the common millisecond world clock and its sub-millisecond remainder in
global schema 2. Terrain still derives 60 Hz deadlines from that same timeline. The clock
shares the existing terrain/inventory capture and WAL boundary, resumes without offline
progress, and preserves fractional terrain boundaries through compaction and reopen.
[Clock drivers, suspension policy and validation](world-clock.md).

Version 10 introduced certified quarry extraction. All supported quarries were admitted and
maintained under the full extraction guarantee; no per-zone certificate or legacy manual
mode is saved. Its initial `ZGEXTR02` zone schema removed the obsolete resource mask. Restore validates
supported outcomes, unique ownership, terrain holes, and exclusion of immutable floor cells,
then rebuilds layer counts/frontiers from sparse occupied cells. It preserves certification
through the coherent writer history without replaying structural admission. Base and journal
version mismatches both return `UnsupportedFormat`, and rejected worlds remain unchanged.
[Entry points and validation](validation/certified-quarry-extraction.md)

Version 9 introduced extraction zone bounds, occupied cells, road slopes, and
soil deadlines to the shared save transaction. Version 11 journals appended permanent bounds
and changed zone chunks alongside terrain and player inventory. Empty-chunk updates remove
previous occupied data while permanent bounds keep empty cells protected after reload.
[Incremental persistence and measurements](validation/extraction-zone-persistence.md).

Version 8 added simulation-owned warehouses and
accepted delivery cargo. Pallet material has explicit ID 23. Version 7 introduced
construction lifecycle, target-chunk ownership transfers, and pending
post-completion grass initialization. Bare and grassy soil share support rules; legacy
packed-soil value 7 and compaction events are rejected.
Platform-only direct stone foundations and portable blueprint certification remain.

## External command sessions

[Warehouse Q23](../specs/features/warehouses.md#q23--command-identity-and-retry-lifetime)
selects duplicate recognition within a live server/world and client session, without requiring
save records for every user command's response. Restart/reload uses fresh sessions and an
authoritative state refresh; uncertain old requests are not automatically replayed as new
commands. A command may be present in the saved state even if its reply was not received.
This preserves the shared coherent save boundary and does not relax persistent delivery/task
recovery. Construction establishes this boundary for external Save/Apply and block operations;
warehouses use the same boundary for registration, stock transfers, configuration and lifecycle.
The service retains at most `pending_commands`
unacknowledged records globally, under a separate 32 MiB command-storage budget. In-process
result collection acknowledges receipt; a future wire adapter uses explicit acknowledgment.
An acknowledged sequence stays below the endpoint's retirement frontier and cannot execute
again. Warehouse results retain their evaluated stock/inventory cut with a resolved command
prefix; client reconciliation uses that fence so a late result cannot overwrite newer state.
Terrain operation retries retain scalar outcomes and immutable IDs. Automatic simulation operations use their own lifecycle and bypass
the external-command ledger.

## Saving and exit

The [construction ownership implementation](../specs/features/construction-state-ownership.md)
moves canonical active-target progress into simulation, with immutable definitions, lifecycle,
and per-target-chunk transfer state in the shared coherent save boundary. Admission/handback
capture matching discovery, resources, and terrain. A fully filled but materializing site
remains saved; recovery resumes untransferred portions without repeating accepted effects.
World-data grass timers and unfinished post-completion initialization share that capture, retaining
completion-based deadlines without duplicate scheduling or resets after restart.
No ownership-marker blocks or independently committed simulation saves are used. Transferred
soil carries a non-executable `initialize_grass` marker whose token identifies the construction;
a later ordinary replacement cancels it. Deferred initialization only converts matching markers,
so an older obligation cannot replace a newer exposure deadline, including after restart.

Autosave attempts run every 60 seconds of monotonic real time, including while paused, and compaction is requested every 10 minutes. The current overdue-save threshold is 180 seconds since the last durable acknowledgement while unsaved work exists. It raises save priority under the existing capture policy; it does not establish a hard crash-loss window. Only a durable WAL commit establishes saved progress, and that save represents its capture cut rather than the later acknowledgement time. The first simulation prototype [retains this policy](simulation-notes.md#save-cadence-and-crash-recovery). Base compaction allows exact-version dirty chunks to unload and retires covered journals after durable installation.

Saved blueprints belong to the selected world's player identity. Immutable definitions are
shared by active construction instances and retained while referenced. Definitions, instance
creation, and individual target completions enter the same WAL transaction as changed real
blocks and player inventory. A fulfillment record occupies 13 bytes; ordinary saves do not
rewrite the definition or fulfillment bitmap for every placed target. Checkpoints encode
the full library, remaining progress, lifecycle and accepted portions, then rebuild derived
runtime indexes after load. Transfer and site-completion records each occupy 21 bytes; a
grass-initialization retirement occupies 13 bytes. Restore verifies transferred revisions
against saved terrain before making the composed world available.
Temporary capture selections, helper jobs, diagnostics, and unconfirmed names have no save
representation. In-memory library acceptance is distinct from a durable save acknowledgment;
storage failures leave accepted state dirty for retry. Ephemeral worlds remain session-only.
Library capacity and exhausted IDs reject a new definition with a terminal resource result.
When the uncommitted journal fills, the service retains the submitted definition, saves
the already accepted prefix, and retries publication after that writer finishes. Ephemeral
worlds allocate no persistence journal.

Zone captures freeze appended permanent bounds and only changed zone chunks. Each occupied
chunk is replaced completely; a zero-cell update explicitly removes its former cells while
keeping permanent claims. All-air registration writes only its new bounds, including when the
claim shares a chunk with an older quarry. A pre-reserved dirty list tracks cell, road-shape,
and soil-deadline changes independently of client delta history. Commit acknowledges captured
chunk revisions and the captured bounds prefix; newer edits and failed saves remain dirty.
The writer prepares and applies changed encoded buffers in the same WAL transaction as terrain,
players, warehouses, and globals. It does not reconstruct a full zone image per WAL update.
Base creation, compaction and save-as still encode full images; reopen still compacts and checks
all claimed terrain. [Measurements and recovery checks](validation/extraction-zone-persistence.md)

Every durable capture saves the complete set of unfinished world-work obligations with
terrain, blueprint progress, inventory, and global state. The initial kind is road-shape
reconciliation, keyed by chunk; the queue deduplicates at most 4,096 keys. This replaces
the former requirement to drain every adaptive-road update before ordinary/autosave,
overdue, final, or internal journal-prefix capture. Saving no longer holds later mutations
solely to finish the road queue. Selected command prefixes and normal source holds remain.

A fill reserves its road-work marks before committing material, inventory, and progress.
A completed pass clears its key only when no coalesced repeat remains. Marks and clears
are captured with the corresponding world state, and membership-only changes remain dirty
until their captured generation is committed. Each save owns one canonical full key set;
newer changes remain unsaved after an older writer completes.

Saved road shapes and ownership remain chunk metadata. Runtime cursors, revision
observations, and repeat flags are discarded on restart. The service restores fresh queue
entries directly from saved keys before it is ready, then reconciles current world state
without a whole-world scan or preload. Repeated work preserves valid ownership and current
edits. Processing keeps the 16-work-unit budget, counting seeds and completion/requeue,
with fair repeat passes and immediate yield on dependency, source-hold, or error waits.
See [unfinished world work](../specs/features/deferred-world-work.md).

Warehouse capture freezes one complete compact record set only when the warehouse domain
has changed since its last durable capture. The set includes registration IDs/lifetimes,
geometry, material, roles, enabled/active configuration, stock, incoming capacity promises, obligations,
active cargo and schedules, source cooldowns, monotonic task issuance and the cumulative retired count. An unchanged domain writes an eight-byte
retention marker. Its full snapshot shares the terrain, construction, player and global WAL
footer; there is no disk synchronization per transfer or delivery item. Manual transfers commit
stock and the authoritative player slot together. Automatic work uses bounded local batches
on the same service executor, with coherent individual outcomes and ordinary batched publication.

Each warehouse mutation preflights its generation before changing resources. Capture records
that generation; only its durable commit acknowledges it. Later mutations remain dirty when
an older writer finishes, and preparation/write failure leaves the changed generation dirty.
Capture admits the encoded snapshot and conservative validation/replacement memory before
allocating it. Defaults bound records to 4,096 warehouses, 131,072 simultaneously active delivery tasks
worldwide and 18 MiB encoded bytes; these limits are separate from terrain manifests and native state.
The full-count warehouse image is 16,236,597 bytes without pair directions. Its
conservative all-pair bound is 18,406,965 bytes with 4,096 food warehouse extensions.
The save working/output maxima remain
64/32 MiB; capture can reduce its output queue within those existing bounds. See
[production capacity and measurement](validation/worldwide-active-capacity.md).

Recovery renews the world session, validates warehouse and delivery accounting, rebuilds
derived layouts and spatial claims, and checks actual member pallets, the whole reserved
envelope and real support. Support reads compose simulation-owned construction targets with
terrain, including partially materialized sites. Conflicting targets, missing members or
support, obstructions, and inconsistent cargo or promises fail before the service starts.
Recovery matches accepted freight to both endpoint registrations and their reservations.
For a direct builder, it restores the claimed cell and site slot and binds the source
obligation to the original workbench lifetime if present. A cancelled workbench builder
uses output space available when the cancellation commits. Recovery checks outbound
pacing across all three workbench routes against the saved departure deadline.
It rebuilds live deadlines and regional cargo
from the paid schedules. Stopped benches retain their pending arrivals and paid batches.
Runtime claims, client subscriptions, visual pallet sources, command responses and GPU
caches are derived.
An accepted delivery retains cargo and its reserved capacity across restart; repeated handover
cannot duplicate stock. [Automatic quarry scheduling](validation/automatic-quarry-scheduling.md)
now reconstructs retained opportunities from registered objects and job-derived slots.
Recovery rebuilds gatherer overlap, placed-crate expiry and food freight deadlines
from sparse state and the captured world clock. It retains accepted export
obligations, payment and arrival reservations. Handover settles transit separately,
decays existing stock through the scheduled arrival, merges once, then applies
later storage ticks. Time with the game closed does not advance spoilage.
[Food persistence evidence](validation/food.md)

New automatic quarry starts and terrain timer mutations wait while snapshot sources are held. The encoder releases sources as independent records become available, allowing gameplay to resume before disk synchronization. Accepted extraction/haul phase changes and warehouse-local transitions can continue against their frozen byte snapshot. Conflicting player edits remain pending. Ordinary waits can cancel capture safely; saving that falls sufficiently behind can prioritize completion with visible status. UI/rendering continue, but world-changing actions may wait. Actual disk errors cannot be solved by prioritization; unsaved state stays dirty for retry.

Closing the window or choosing Exit from the Escape menu stops producers and drains existing edits before publishing the final player checkpoint and save. The final capture is exempt from ordinary gameplay wait deadlines. After a failure or five seconds without meaningful progress, the dialog provides retry/wait, cancel exit, or explicit quit without saving. Quitting without saving may lose changes since the last durable snapshot. A durable WAL remains recoverable if final compaction fails.

The exit drain includes submitted blueprint applications while their detached admission is
pending, and preserves their order with later mutations. A failed application resolves its
command fence without publishing an instance.

Saved player state includes identity, feet position, yaw, pitch, the material and revision of the one-slot inventory, and any accepted hand-crafting schedule. Inventory changes belong to authoritative transfers, including coherent construction fulfillment across the world-data inventory and simulation target owners, and are captured in the same snapshot. Movement checkpoints preserve the service-owned inventory. Velocity, climbing state, partial interaction holds, pending client predictions, and transient movement history are reset on startup. Inventory schema 1 stores material only. Schema 2 stores the revision and craft schedule once either has a generation. Schema 3 also stores units and the spoilage anchor for a held food crate. Untouched legacy-equivalent players retain the compact schema 1 record. Legacy players restore revision zero with no accepted craft. Restored collision is checked against authoritative terrain before gameplay starts.

## Storage and ownership

`format.zig` owns explicit versioned little-endian records and checksum domains. `storage.zig` implements framed WAL transactions, startup verification/recovery, indexed base reads, and compaction. `io.zig` provides stable exclusive locking and checked positional I/O with macOS `F_FULLFSYNC` and directory synchronization. `io_model.zig` models separate content and namespace durability for crash tests. `coordinator.zig` connects restricted source views to bounded encoded output; the service alone mutates live chunks.

`blueprints.zig` owns bounded definition/instance wire records and transaction preflight.
It prepares allocations and validates progress changes before commit authorization, then
publishes them after the same durable footer as terrain/inventory. The loader checks
definition dimensions/materials, ownership/references, progress bits/counts, box overlap,
and stable-ID highwaters. The authority must also verify restored fulfilled and pending
targets against real generated/overridden terrain before exposing rebuilt instances.
Capture computes the exact encoded journal size before its working-memory check, then
allocates that buffer once. A successful durable commit retires only its captured operation
prefix; changes accepted while it was writing remain dirty for the next transaction.

`warehouses.zig` owns the canonical warehouse/delivery codec and its count-based memory
preflight. Store owns the last committed encoded image; an active capture owns a separate
immutable image and the writer prepares its replacement before commit authorization. The
base stores the complete image; WAL uses either a replacement image or the retention marker.
Compaction freezes its own generation while later commits can update the live Store image.

`save_lifecycle.zig` owns save policy on the service thread: the active attempt, a queued drain's command fence and retry allowance, cancellation policy, and watchdog deadlines. An older attempt can still be writing while a newer request drains. The service supplies observations of its source holds, pending reads, queries, and compactor, then executes the lifecycle's decisions. The lifecycle allocates no buffers, starts no workers, and performs no I/O.

The service retains chunk ownership, dependency discovery, revision bookkeeping, and status metrics. Source release resumes simulation independently of durable completion. The encoder/writer still arbitrates cancellation against commit authorization; only its result establishes whether an attempt was cancelled. Application exit retains its existing wait, retry, cancel-exit, and quit choices. The shared typed work-key representation supplies the initial road obligation only; future NPC state and scheduling need their own semantics and handlers.

The durability contract is local APFS on macOS. Network filesystems, other platforms/filesystems, and devices that lie about synchronization are outside that contract. Fault-model tests check the required barrier semantics; native tests exercise the actual adapter. Neither substitutes for a physical power-cut campaign.

Live chunks, temporary preparation, source pins, and encoded output have different ownership lifetimes. A pin does not allocate a second block array. Empty blocks/metadata stay allocation-free; allocated capacities and temporary overlaps matter more than used lengths. Process RSS includes allocator overhead, graphics, client copies, and other storage beyond persistence counters. The separate resource-budgeting feature will provide global policy.

Lazy grass-growth timers and non-executable construction initialization markers may unload once exact-version base and pin rules permit it. Loading registers executable timers; catch-up runs in the next eligible block-timer pass using original deadlines and current composed cover. Unknown cover defers growth. Initialization markers instead wait for construction completion work. No elapsed offline time is added. Economy and cross-chunk NPC scheduling remain separate future work.

## Validation and measurements

```sh
zig build test-persistence
zig build test-world-service -Dtest-filter=warehouse -Doptimize=ReleaseSafe
zig build test-world-service -Dtest-filter='warehouse authority representative' -Doptimize=ReleaseFast
zig build test-blueprint-service
zig build test-capture
zig test src/voxel_app/persistence/save_lifecycle.zig
zig build test
zig build
zig build bench-persistence -Doptimize=ReleaseSafe -- /tmp/new-benchmark-world 10000 4000 5 8 1024 raw
```

Benchmark positional arguments are a **new** save directory, active chunks, changed chunks, cycles, output MiB, working MiB, workload (`terrain`, `raw`, or `heavy`), optional first-write/first-commit-sync delays in milliseconds, and an optional separate capture-working cap in MiB. The earlier working-MiB argument bounds the synthetic workspace including resident block arrays. JSON is emitted on stderr. It uses the production encoder, output queue, WAL, and compactor with reproducible synthetic sources. Its update microbenchmark does not measure the service mutation gate or player/frame latency. Compare repeated runs on the same machine and filesystem; retain workload/capacity settings with reports.

`zig build bench-extraction-save -Doptimize=ReleaseFast` measures capture and reopen after
one edit in a saved world containing extraction zones. [Extraction zone benchmark](validation/extraction-zone-persistence.md)

The [validation report](persistence-validation.md) records tested contracts, measurements, tuning evidence, and remaining validation limits. Advanced capture policies, allocator pools, and a larger hardware campaign should reuse these tests and workloads.

## Hand crafting authority

`Client.tryHandCraft` and `tryHandCraftCommand` submit start/cancel intents through the
shared bounded command ledger. Start names the observed inventory revision and recipe;
cancel names the accepted craft generation. Retries return the recorded result without
restarting or canceling newer work. Start keeps the input usable. Successful terrain
placement, player construction fulfillment and warehouse put/take all check the captured
inventory revision and commit any input cancellation with the destination transfer.
Rejected uses preserve the original schedule. The service tracks encoded record growth in constant time and rejects a start or use before changing inventory or its destination if the resulting player records cannot fit the store limit. Game holds capture the revision when the
press begins; item replacement clears an obsolete hold while preserving its pressed-key
latch. Delayed operation and warehouse replies cannot overwrite a newer inventory revision.

One log makes one block of planks in 10 world seconds or one toolbox in 20.
One block of planks makes one pallet or one toolbox in 10 world seconds, or one basket in 20.
The schedule uses the full common clock, including its nanosecond remainder. Due crafting
wins before a use or cancellation evaluated at the same timestamp. One indexed heap entry
per active craft supplies event-driven completion; cancel/spend removes it immediately.
Each executor pass drains at most 128 entries, and an individual player's command settles
its own due entry before validation even behind a backlog. Idle players have no deadline
work. Save capture waits for the bounded due passes to finish, then captures clock, slot,
revision and accepted schedule together. Restore never adds wall time or offline progress.

`Client.playerState()` reads a coalesced local replica with world session, observation
revision, authority time, slot revision and craft schedule. It creates no terrain
subscription and sends no synchronous request to the owner. Start/cancel/inventory
transitions publish it without a rendering observer. The immutable accepted schedule
and `WorldDataService.worldTime()` provide countdown inputs; observation does not drive
time. Old result states must be compared by world session and observation revision.
The legacy tokenless player-use form is accepted only before that player's first craft;
once a craft has been accepted every use requires an explicit inventory revision.
