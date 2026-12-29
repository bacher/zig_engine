# Voxel world, streaming, and editing

The voxel application combines deterministic terrain generation, world-data terrain and simulation-owned construction, warehouse, and extraction-zone state on a shared service executor, a composed main-thread cache, and GPU geometry for a larger neighborhood. Persistent worlds capture these records and player inventory together. The engine's voxel grid handles upload/residency; it does not own the world's block contents or command protocol.

## Space and contents

The [construction state ownership spec](../specs/features/construction-state-ownership.md)
defines the static/dynamic split: simulation owns active targets, while base terrain stays
air at those cells until materialization. Chunk references and immutable blueprint definitions
resolve membership without ownership-marker blocks. Clients compose terrain with separately
subscribed progress and switch each visible portion only when matching static geometry is
installed for display, retaining dynamic geometry through build/upload delays. Collision and
interaction may adopt coherent chunk data before that visual handoff.
Physical queries, collision, and constructed-cell enumeration compose both sources too.
The representations and service behavior below describe the current implementation.

Chunks remain fixed at 32 by 32 by 32 blocks. The application chooses world dimensions at scene creation; its current preset is 2048 by 1024 by 32 chunks: 65536 by 32768 by 1024 blocks. Each block occupies one world-coordinate unit, defined as one metre. X wrapping is always enabled by the application's compile-time engine configuration. Positions beyond y/z storage boundaries cannot index terrain; outer faces at those boundaries remain exposed, and the player treats those edges as collision walls.

Natural-world generation currently supports X:Y = 2:1, targeting three chunk-size
profiles: 1024 × 512 × 16, the default 2048 × 1024 × 32, and 4096 × 2048 × 64.
The smaller and larger profiles scale every axis by one half or two and should
retain comparable generation quality; recorded broad validation currently covers
the default, while fixed-seed mountain/spawn/oracle checks cover all three profiles.
Other shapes and sizes remain experimental. See [supported sizes](world-configuration.md#creating-a-world).

World coordinates are centered using the immutable layout's half-dimension `origin_chunk`. With the current preset, world position zero corresponds to stored block coordinates (32768, 16384, 512). Spatial chunk coordinates are signed vectors; normalize x and validate y/z before encoding a storage ID through that world's layout. Its dimension exponents determine the packed ID widths: the current preset uses 11/10/5 bits, or 26 of the available 32 bits. The cache and service retain immutable copies of the scene's validated layout. A compile-time guard rejects an engine configuration with wrapping disabled. See [world configuration](world-configuration.md) and [coordinates](coordinates.md).

`WorldChunkData.blocks` is indexed `[z][y][x]` and contains one `BlockType` per block. Types include air, natural/crushed stone, bare/grass-covered soil, trunks, foliage, planks, rebar, plain and reinforced concrete, cement, water, sand, snow, metal ore, limestone, clay, coal, and deeprock. Current occupancy tests treat every non-air type as solid; water does not have a separate transparent/fluid occupancy rule. Custom cells use value 255 and sparse metadata; country roads save their formed slope ownership there. Occupancy, face occlusion, and collision are separate: custom cells stay occupied, expose neighboring ordinary faces, and use their recorded collision shape. Provenance of materialized construction blocks and ordered time events live in chunk metadata; active untransferred targets live in simulation state. Legacy packed-soil value 7 is reserved and rejected by the current save format. See [block placement and transformations](block-placement.md).

`WorldChunk` contains block content, solid count, flags, own boundary masks, and authoritative chunk revision. Content is either allocation-free `empty` or a dense block array. A solid chunk still stores individual blocks; there is no separate uniform-solid representation. Removing the final solid block releases the dense allocation.

The six solid-face flags describe whether every block of one of the chunk's own boundary planes is solid. `is_unreachable` instead describes enclosure by neighboring chunks. It is not an empty-content marker.

## Terrain generation

Playable generator ID 2/version 2 has seeded `natural` and `flat` profiles. The voxel app
uses natural seed 12345 by default. Both profiles require save format 30. Natural trees
use the versioned shape catalog and are generated with their chunk-local descriptors on
demand. Flat terrain starts without trees. Player-planted trees in both profiles use the
same catalog and advance on world time. [Tree lifecycle](../specs/features/tree-lifecycle.md)

`WorldDataService.create` prepares immutable world data before starting workers. Preparation
validates configuration, builds a bounded coarse continental map and feature data, selects a
safe temperate start, and prepares finite deposits. Allocation-free climate point and 32×32
map queries share the same periodic field used for generation and rendering. The prepared
generator borrows its layout and is owned by the service; columns and render clients must
not outlive it.

New players start near the local center of a temperate belt. Selection follows the
curved climate boundaries, tries their midpoints first, and only expands within the
middle half of each belt, away from steppe and desert. Existing dry-mainland, gentle
meadow, and starter-resource access checks still apply. Saved player positions retain
their existing restoration behavior.

Direct and allocating natural-world preparation use the same settings/memory preflight and
failure reporting before candidate attempts. Chunk filling evaluates deeprock thickness and
the deposit-index candidate slice once per horizontal column, then reuses those inputs for
its vertical cells. These inputs live only during filling; persistent column-cache sizes
are unchanged. The slow point oracle computes its own inputs afresh.

```zig
var prepared = try generator.prepare(allocator, layout);
defer prepared.deinit(allocator);
const column = ColumnGenerator.init(&prepared, .{ chunk_x, chunk_y });
```

Natural worlds have 3–5 connected continents, detached islands, a shared sea level,
cave-free terrain, climate belts, mountain ranges, finite geological deposits, and forests
separated by meadows. The north-to-south belts occupy approximately 10/10/25/10/25/10/10%
of the whole map. Each column has one climate, independent of chunk boundaries. Desert
lowlands have sand cover; higher or steeper desert mountain surfaces expose stone. Other
covered soil renders green, yellow, or snowy according to climate.
Soil types and timers are saved unchanged. Water and foliage render opaque cubes and retain
full-cube collision.

Natural sea level is exactly half the world depth. The unchanged 32-chunk default is
1024 blocks deep, with sea level 512; the high mountain target is
`floor(depth_in_blocks * 95 / 100)`, or absolute storage Z=972 at default,
roughly 460 metres above sea level.

Land has a soft 35% target: roughly 95% of default-profile seeds within 25–45% is sufficient.
Weighted macro growth stops at a cost horizon, so coherent regional costs can form uneven
lobes and bays without filling to an exact area quota. Only topology and feature validity
cause candidate rejection; land coverage is measured offline and never gates regeneration.
Climate boundaries combine broad periodic bends and smaller irregularities. Their default
amplitude scales with world height (1310 blocks at the default size); centered fields retain
the agreed belt areas. In natural settings, zero `climate_displacement` selects this
automatic amplitude, while nonzero values specify an explicit block amplitude.
Mountain uplift tapers before both displaced frozen boundaries, reaching zero on the
adjoining nonfrozen rows. Classification and uplift use the same climate-boundary sample.

The mountain refinement uses overlapping peak bodies with varying heights and base widths;
taller mountains are usually wider. Their connected saddles and gorges produce an irregular,
lobed footprint. Mountains have clear pointed peaks, predominantly rocky upper/steeper
surfaces, and asymmetric slopes that grow steeper from gentle feet to some nearly vertical
faces. Gentle feet retain soil in temperate/steppe climate and sand in desert; higher or
steeper faces expose stone independently of the mountain classification threshold.
Geometric passes do not yet guarantee a traversable route. Coast and frozen-climate masks
can separate exposed segments; no mountain connection is forced through ocean or frozen land.

`generation_mountains.zig` stores 32 peak slots per continent in fixed inline arrays,
with at most 160 slots overall and at most five nearby kernels sampled per column.
Precomputed `previous_bins` and `next_bins` locate the anchors of a shared piecewise-linear
centerline, which bends the separate bodies without a continuous ridge uplift or a
descriptor scan. The module allocates no memory. Seeded anisotropic, faceted rational
profiles give smooth feet, pointed cusps, and directional steepness; body heights combine
by maximum. Mountain influence and nonlinear height profiles remain separate inputs to
classification and other environmental fields. Cover uses body profile magnitude and
analytic body grade; that grade excludes lowland and taper derivatives and is a cover
heuristic, not a final terrain-gradient bound. Queries require no runtime world census
or per-visit feature preparation. Inline descriptor and index arrays already count in
`@sizeOf(NaturalWorld)` and are not added again as external preparation allocations.

Hills remain deferred: they would be soil-covered, rounded forms with a broad fairly flat
top, no clear peak, and at most a one-block cardinal rise (about 45 degrees). This refinement
adds neither hill generation nor a hill relief enum.

Desert lowlands split into coherent dune and gently rolling flat regions with an approximate
50/50 target. A seeded regional selector produces arbitrary boundaries across chunks;
preparation does not count biome areas, impose quotas, or retry for their proportions.
Dunes have moderate relief and usually rise one block per two or more horizontal blocks.
Desert terrain outside mountain influence has at most a one-block rise between cardinal
neighbors. Interior flats target roughly one block of height change per 30–40 horizontal
blocks, allowing quantized terraces. Shore transitions may be steeper within the one-block
cardinal limit. Continuous blending joins the lowland regions and reaches the older rolling
terrain within a 256-block temperate collar outside the desert.
Near shores, lowland height is capped by coast proximity rather than multiplied by a ramp.
Mountain uplift remains separate and is excluded from the lowland slope cap; higher or
steeper desert mountain surfaces are stone, while gentle feet may retain sand independently
of the mountain classification threshold.

`ColumnEnvironment.desert_biome` returns `.dunes` or `.flats` only for dry desert columns
with zero mountain strength, and `null` elsewhere. This derived location query shares the
generation fields and does not require resident chunks. Climate and mountain relief remain
independent properties. The desert and mountain refinements' acceptance checks are tracked
in the [generation spec](../specs/features/world-generation.md). Executed checks, seed maps,
geometry profiles, and their limits are recorded in the
[validation report](validation/world-generation/README.md).

Mainland shore proximity combines a capped distance to conservative coastal rectangles
with a shared bilinear inland field. It crosses internal macro-cell boundaries without
resetting and uses a fixed `3 × 3` record query. The approximation can flatten up to 16
extra blocks beside a shore; islands retain their analytic taper. This coordinate describes
original geography and does not track player edits to water.

Every playable profile has contiguous seeded deeprock from storage z=0 through an irregular
1–3-block thickness. The same pure mask protects prediction, authority, indirect edits,
and lazy saved-chunk restoration. Invalid floor data is rejected rather than regenerated.
Flat profiles skip natural features, use temperate climate and zero polar inset, and retain
a simple dimension-derived surface. Natural worlds reserve the outer two Y chunk rows at
each pole as an invisible player wall. The finite lower-Z collision boundary is independent
of terrain residency.

Untouched chunks can be discarded and deterministically regenerated from the compact identity;
only modified chunks need persistence. The world-data worker retains up to 128 immutable
generated chunks used by physical reads, independently of subscriptions and individual
operations. This avoids regenerating the same support chunk for successive blueprint fills.
Lookup and round-robin eviction use a bounded chunk index; hits do not update an LRU list.
The default retains at most 4 MiB of block arrays plus bounded index/header storage, with one
incoming generated chunk temporarily overlapping a full cache. This is a separate cache
allowance through the service allocator, outside persistence's `live_bytes` accounting.

Modified residents take precedence, and every nonresident access checks saved ownership
before consulting generated data. Pending or failed saved-chunk reads remain unknown. Cached
chunks never join save sources, timers, source holds, or resident-authority counts. Promotion
reuses generated data: move ownership when the live and cache allocators match, otherwise
clone through the live-state budget before releasing the cache entry. A failed promotion
keeps its cached owner. Installing saved data removes any generated entry for that ID.
Disabled caching or index-allocation failure falls back to operation-local generated data.

Generation order, cache eviction, and restart do not advance a shared random stream. See the
[generation spec](../specs/features/world-generation.md) for feature bounds, failure
categories, and validation requirements, and the
[generated-support cache report](validation/generated-support-cache.md) for the cold-support
workload and measured scope.

## Authoritative service and client protocol

`WorldDataService` runs one worker that serializes requests from all clients. Each client endpoint belongs to one producer/consumer thread and has its own request-ID sequence and response mailbox. External producers use distinct endpoints; automatic quarry work uses executor-local transitions without a client endpoint.

| Request | Meaning |
| --- | --- |
| Load a column/range in block mode | Subscribe each chunk to full block snapshots and neighbor occupancy planes. |
| Load a column/range in surface mode | Subscribe each chunk to exposed-face geometry or unreachable status. |
| Evict a chunk with its token | End that subscription only if the supplied token is still current. |
| Submit a block operation | Apply one `put(type)` or `remove` at validated global storage block coordinates. |
| Submit up to 64 block operations | Admit the entire packet and execute its individually identified operations in order. |

The two representations are `blocks` and `surface`. `ChunkSurfaceData` payloads contain local block
coordinates and render materials for exposed faces, grouped by the six outward sides;
fully occluded ordinary blocks are omitted. Custom blocks travel as separate draw records.
The voxel shader generates face vertices from these compact records, reducing GPU storage
and upload bandwidth. Surface data cannot reconstruct the full block contents for queries
or edits.

A load is a continuing subscription, not just a one-time fetch. Its request ID becomes the subscription token for the requested chunks. Loading a different representation or reloading replaces the token; delayed replies and eviction requests from an older generation must not affect the new subscription.

Commands carry intent, never replacement chunk snapshots. A put requires air and valid structural support; a remove requires an occupied cell and must preserve constructed blocks' support. Status is `success`, `already_exists`, `already_removed`, `constraint_violation`, `missing_data`, `resource_exhausted`, `inventory_mismatch`, or `target_changed`. Results include structured failure diagnostics and the mined material where applicable. Each command gets an acknowledgment, including conflicts. Commands from one endpoint preserve submission order; commands from different endpoints are ordered by the shared request queue, without a separate cross-client ordering promise. Simulation-time advancement shares this queue.

Construction discovery accompanies terrain subscriptions, while shared immutable definitions
and per-instance progress have their own publications. Initial/resync snapshots use the typed
`construction_stream.Snapshot` descriptor with read-only progress/grouping arrays; later index
deltas name exact base/result revisions. This is currently an in-process representation, not
a fixed network encoding. Snapshot installation creates client-owned state and resets local
cleanup progress. See [transport and payload validation](validation/construction-transport.md).

External Save, Apply, player resource operations, and ordinary edits share a bounded
live-session command ledger. Typed identities bind the complete intent; pending
duplicates add no work, completed retries return scalar outcomes, and acknowledged
retired identities are stale. Local result collection acknowledges ownership transfer.
Automatic simulation work bypasses this ledger. See the [command API and retry
contract](validation/construction-commands.md) for explicit submission, acknowledgment,
session rotation, ownership, and shared memory limits.

Structural validation reads only the inclusive 28-cell cube around the edited target. Recursive support searches keep that center, and revalidated dependents must also stay within their own 28-cell cubes. Construction indices are collected from at most 27 intersecting chunk IDs in deterministic target-relative order. Support outside the bounds cannot justify approval; edits are rejected conservatively if no remaining route can be proved inside them. This requires no persistent support/dependency metadata. See [placement windows](block-placement.md#fixed-support-window).

The service sends independently owned snapshots/face arrays. Consumers must free rejected or unused payloads. Client endpoints remain owned by the service until it is destroyed. The underlying request/reply mailboxes are unbounded and transfer queued buffers by swapping. Operation and terrain-load submission retain their `pending_commands` admission limits; an operation slot remains held until the client collects its result.

Mutations deferred by loading, capture, blueprint admission, or journal pressure stay in a worker-owned `std.Deque` FIFO. Removing or retrying its head does not shift later request payloads. This retains the existing admission, per-command ordering, save-prefix, and payload ownership rules; see the [queue measurements](validation/retained-command-queue.md).

### Bounded operation submission

`Client.trySubmitOperations([]const BlockOperation)` copies **1–64** intents into
the shared request mailbox under one lock, reserves one slot for every operation,
and signals the consumer once. `Client.max_operation_batch` exposes the bound.
It returns `SubmittedOperations { first_request_id, count }`; `requestId(index)`
selects the corresponding per-operation result. Existing single submission stays
available and uses the same enqueue helper. The endpoint still belongs to one
producer/consumer thread.

Enqueue admission is all-or-nothing. `Busy`, `OutOfMemory`, and `ServiceStopped`
leave all requests, slots, and request IDs unchanged, so the same input may be
retried after the condition clears. Empty input returns `EmptyBatch`, more than
64 operations returns `BatchTooLarge`, and an unrepresentable next request ID
returns `RequestIdExhausted`. Size/ID validation precedes service admission checks;
ordinary block-coordinate/material preconditions remain required. Single
submission retains its checked request-ID exhaustion precondition.

A successful return admits the intents for processing; it does not promise that
all edits will succeed. Commands validate against current accepted physical state,
including preceding successful commands, and return individual success/conflict
results. Do not retry an already submitted packet as a new submission merely
because its results are still pending: that creates new command identities.
Each operation holds its admission slot until its result is collected. The last
batch ID gates subsequent player checkpoints; existing save fences, loading,
journal retries, snapshot/surface publication, and shutdown rules apply per command.
The caller may immediately reuse/free its input slice after submission.

This optional transport path reduces producer synchronization and counter work.
It does not provide an atomic gameplay transaction or implement simulation task
acceptance, payment, logistics, or scheduling. Future exclusive mutation access
remains a separate option. See [submission validation and measurements](validation/world-command-batches.md).

## Revisions and invalidation

| Value | What it identifies |
| --- | --- |
| `subscription_id` | Current request/subscription generation and representation. |
| `chunk_revision` (`u32`) | Authoritative block contents and flags; advances on successful edits and permanent reveals. Optimistic edits do not advance it. |
| `surface_revision` (`u64`) | Invalidation of surface extraction inputs, including neighbor changes. Zero means untouched inputs; later values come from the service's increasing invalidation sequence. |

An interior edit changes its own chunk/surface. A face/edge/corner edit additionally invalidates the one/two/three touched face neighbors. A neighbor's surface revision may change without its block contents or chunk revision changing. This is why chunk revision alone cannot certify reusable geometry.

When replacing cached blocks with a snapshot, the render client compares the old and reconciled boundary occupancy masks. It rebuilds face neighbors only for changed planes; interior edits and material-only changes rebuild the edited chunk. The first accepted block snapshot in each subscription, including a promotion that still retains old blocks, conservatively invalidates all loaded face neighbors. Removing a local surface extraction dependency does the same.

The worker batches currently queued requests, coalesces affected surface builds, builds once for the relevant final state, and distributes owned copies to surface subscribers. It sends unchanged blocks again only when needed for a block snapshot, such as a flag-changing reveal; neighbor-only occupancy updates use boundary payloads.

Extraction zones use chunk subscriptions as their delivery boundary. Near players receive a
baseline for the zone-owned cells in each subscribed chunk. Cell updates refer to the revision
they extend, and several edits can share one update. The physical view used for rendering,
targeting and collision includes both sources. A failed revision check requests a fresh baseline
for the affected chunk. Distant subscriptions receive the complete surface assembled from both
owners. An edit next to a chunk face can change the neighboring chunk's surface even if all
its blocks retain their original material. [Extraction zones](../specs/features/resource-extraction-zones.md)

For each client, related snapshots, boundary updates, surface results, and command acknowledgments are placed in one `ResponsePackage`. Final block snapshots are certified against final neighbor inputs before publication. Render consumers apply whole packages before any local rebuild/upload, so related updates cannot be partly applied across rendered frames. Several packages may be consumed in one frame before the one local rebuild phase.

Initial distant surface loads are queued. The worker performs at most one between request batches, checking for newly queued edits/block loads again afterward. A surface build is synchronous on that worker; this is prioritization between builds, not preemption inside a build.

## Optimistic cache and frame reconciliation

`Client.findStandingSpace` requests a supported surface directly from the authority. Callers specify a preferred x/y, an empty clearance volume, a separate real contact footprint, and a horizontal search radius of up to fifteen blocks per axis. The worker reads current chunk contents through its normal authoritative block reader, preferring retained edits. It returns the nearest fitting surface as a position or error through a separate value-only mailbox. Searches create no terrain subscriptions, transfer no chunks, and preserve existing chunk packages. `requestStandingSpace` and `waitStandingSpace` expose the same operation separately. Only one search should be outstanding per client; cancellation abandons the wait, and later waits filter late replies by request ID. A result is not a reservation against subsequent edits.

`World` on the main thread holds authoritative snapshots with outstanding local operations replayed on top. A locally valid edit changes that cache immediately and appends a pending operation. Conflicting local edits are no-ops. The next world update submits unsubmitted commands in their original order and records request IDs.

The world update sequence is:

1. Submit pending local operations.
2. Refresh camera-driven subscriptions and chunks pinned by pending operations.
3. Take complete response packages.
4. For each package, retire all acknowledged commands first, including failed commands, then accept payloads with current tokens/modes/revisions.
5. Replace accepted block snapshots and replay remaining pending operations over them.
6. Advance local player movement/recovery against the resulting cache, then refresh streaming/pinning again.
7. Rebuild dirty local surfaces once from the resulting cache and neighbor inputs.
8. Preflight and upload queued face geometry.

A failed operation's snapshot rolls back that edit without losing later pending edits. An acknowledgment remains useful even after the corresponding subscription was evicted: it retires pending work, but its stale payload cannot resurrect the evicted chunk. Older chunk/surface/boundary revisions are rejected within their relevant cache paths.

This is asynchronous reconciliation. Local cached blocks may temporarily differ from the service because they include pending edits. GPU geometry represents the state available to the last completed upload.

## Streaming and representation handoffs

The normal camera neighborhood uses Chebyshev distance: the largest axis chunk delta, with the shortest wrapped x delta. Chunks at distance at most 1 are requested as blocks (a 3-by-3-by-3 core); distance at most 3 is the total display neighborhood (7 by 7 by 7), with the rest requested as surfaces. Neighborhoods are clipped at y/z storage boundaries. Requests proceed from nearest shells outward.

27 block chunks is a steady-state target around each relevant position. The player's 3-by-3-by-3 collision neighborhood is pinned in block mode, including while its camera is detached for spectating. Outstanding edits also pin the edited chunk and any touched face neighbors until acknowledgment. Pins can extend beyond the current display box. A distant spectator camera therefore retains both its display/block neighborhood and the player's collision neighborhood. In-flight representation changes can retain more CPU blocks temporarily.

For demotion from blocks to surface, the old blocks, masks, and display remain available until the new surface/unreachable response arrives. Then the CPU blocks and fallback masks are released. Retained demoted blocks no longer override authoritative neighbor planes because their block subscription has ended.

For promotion from surface to blocks, the old display remains until blocks and neighbor masks arrive. The application can reuse the authoritative geometry if both revisions match and there are no pending edits affecting its own or neighboring surface extraction inputs. Otherwise it rebuilds locally. Surface-mode state on the main thread retains version metadata; received face arrays and separate custom block descriptors move directly to the upload queue.

A chunk with zero extracted faces still has a live subscription. It may contain solid blocks, and later edits can expose geometry. Empty chunks, zero-face chunks, and unreachable chunks are different states.

## Neighbor masks and face extraction

The service and local cache use the same face extractor. It walks solid blocks and emits each outward face whose adjacent block is air. Interior neighbors come from the block array; cross-chunk neighbors come from boundary occupancy masks.

A boundary plane has one bit per block, represented as 32 rows of 32 bits: 128 bytes per plane and 768 bytes for six planes. Opposite faces use matching, unmirrored coordinates. Own masks update at most three bits per block edit and also derive the six solid-face flags. Masks stay on the CPU.

Block subscriptions receive authoritative neighbor masks with their initial snapshot and coalesced updates when neighbor boundary occupancy changes, even if the changed neighbor lies outside the client's requested box. For local surface extraction, a loaded block-mode neighbor's own masks take precedence, including optimistic edits. Other neighbors use the service's fallback masks. Missing dependencies temporarily count as air and expose faces.

Every accepted fallback update is retained, even when it currently changes no geometry. The application rebuilds only if changed occupancy meets a solid boundary block and that plane is not overridden by a loaded optimistic neighbor. This preserves inputs for later placements/handoffs without needless rebuilds.

The extractor does not depend on camera position or merge adjacent faces into larger quads. It emits individual block faces grouped by six directions. The visible pass selects directional subsets; the shadow pass covers all six directions from the same resident records. See [rendering](rendering.md).

## Unreachable chunks

A generated chunk can be marked unreachable when all six neighboring walls enclosing it are fully solid. Terrain certification uses the column heightmap plus a one-block strip beyond each horizontal face. Outer y/z boundary chunks remain reachable, since an enclosing wall is absent; x is periodic.

Unreachable block-mode chunks still receive full blocks but skip rendering. Unreachable surface-mode chunks receive status and revisions without face arrays/GPU uploads. Both remain subscribed. Opening a neighboring wall reveals the chunk locally immediately and authoritatively when the edit commits, triggering the appropriate payload for each subscriber.

Reveals are permanent: rebuilding the enclosing wall does not set the unreachable flag again. The service increments the revealed chunk's revision and retains that state even if it had not previously been subscribed.

This optimization depends on cave-free, solid generated terrain. It is not general visibility testing. The noclip spectator camera can enter enclosed chunks; rendering from inside them would require an exception or a different policy.

## GPU storage and capacity

`VoxelGrid` owns a face buffer of 4 MiB and a separate chunk-metadata buffer with 4096 slots. Faces use four-byte local-coordinate/type records; chunk metadata uses 112 bytes. GPU vertices are generated from those records in WGSL. Custom blocks use another 4 MiB buffer of 48-byte records and instanced draws; custom-only chunks do not require ordinary face slots. See [country roads](country-roads.md).

Face allocations use power-of-two multiples of a 1024-byte slot. Sixty-four spans each contain 64 slots; a span uses one allocation size at a time until emptied. The maximum per-chunk allocation is 64 KiB, or 16384 face records. Total free bytes alone do not establish capacity because rounding, size classes, and fragmentation matter.

`hasUploadCapacity` copies both allocator states and simulates the actual queued allocation sequence before any upload writes. The voxel app reduces the outer radius from 3 to 2 (5 by 5 by 5) on capacity pressure. If the remaining batch still cannot fit, it retains pending uploads and prints a diagnostic; it does not partially upload the batch or expand the buffer. Radius is not automatically restored to 3 in the current code. This policy also applies when one chunk exceeds the per-chunk allocation limit.

Replacing/removing a chunk releases its resident slots and frees any superseded queued face arrays. After successful upload, all queued arrays are freed. Zero-face uploads consume no GPU residency slot. Capacity checks do not make arbitrary voxel patterns fit the fixed per-chunk and total limits.

## Deferred capacity and lifetime work

The ordinary scene-object mutation work leaves voxel code and behavior unchanged. Voxels already reclaim residency slots when chunks are replaced or removed; they do not use `Scene.removeObject`, `Scene.removeGroup`, or the ordinary instance free list. The voxel metadata limit of 4096 is independent of the removed ordinary-object cap.

Follow-up work should address these separate decisions and implementation tasks:

- Define a voxel memory budget bounded by device buffer/storage-binding limits and CPU memory allocation. Decide whether to grow the current 4 MiB face buffer and 4096-entry metadata buffer or use explicit budgets with eviction. Available bytes alone are insufficient because the face allocator also has size classes and fragmentation.
- Define how to handle chunks exceeding the current 64 KiB face-allocation limit: split their geometry across allocations or revise the allocation scheme. Shrinking the visible neighborhood cannot make a single oversized chunk fit.
- Define recovery after temporary capacity pressure. The current radius reduction from 3 to 2 is permanent for that run; consider restoring the requested radius once sufficient capacity returns, without repeated shrink/grow oscillation.
- If buffers grow, replace voxel bindings together with both residency allocators, preserve resident face records and metadata, and retain resources needed by submitted frames. Keep the existing queued-batch preflight guarantee so failure preserves resident geometry and pending uploads.
- Extend tests for repeated chunk load/replace/evict cycles, pending uploads for removed chunks, fragmentation, oversized chunks, budget exhaustion/recovery, and GPU readback after any future buffer replacement. Preserve token/revision checks so delayed worker responses cannot resurrect evicted data.

All GPU residency mutation must continue on the application thread; the world-data worker must not manipulate GPU resources. Scene-group deletion does not affect voxel chunks. Changes to authoritative modified-world retention or persistence need their own policy and are outside ordinary instance removal.

## Persistence, caches, and shutdown

The service executor mutates separate world-data and simulation state domains. World-data owns ordinary blocks, materialized construction/road metadata, block timers, reveal flags and persistent chunk revisions. Simulation owns active target contents, progress and lifecycle. Persistent worlds capture both domains together with logical time and player inventory/checkpoints. See [persistence](persistence.md) for startup selection, storage, failure handling, and test commands; the normative contracts remain in the [feature spec](../specs/features/world-persistence.md) and [binary format](../specs/formats/world-persistence-v1.md).

Capture pauses simulation dispatch and block-timer passes. The encoder reads restricted frozen views with copied identities and borrowed immutable buffers; it releases each source when an independent encoded record exists. Player conflicts stay pending with optimistic visuals and prioritize encoding. Normal wait deadlines request safe cancellation; an overdue save can instead prioritize completion and show a saving status. Source release allows mutation before WAL synchronization completes. There is no persistence COW.

Runtime reload uses the installed base. A modified chunk can unload only when its current persistent revision equals the installed base revision and other ownership pins clear; a WAL acknowledgement alone is insufficient. All-lazy timer queues do not independently pin residency. Ordinary loading restores and registers their original deadlines; the next eligible bounded block-timer pass catches up against current local state. Players may observe or edit the old state first. Timer preparation revalidates material/event identity and executes through a fixed logical cutoff. Grass exposure uses composed cover, including the chunk above; unavailable required data defers the original deadline. No offline elapsed time is added.

Existing allocators provide block and metadata storage. Local persistence limits and bounded queues do not establish a process-wide RAM limit. Accumulated dirty chunks retained until compaction must be measured separately from encoded capture output. Custom pools, selective COW, and the global [resource-budgeting controller](../specs/features/resource-budgeting.md) remain follow-ups.

Shutdown stops producers, admits remaining local intents, publishes their dependent player checkpoint, and drains authoritative work before the final save. The render loop continues while saving. Ordinary gameplay capture deadlines do not cancel the final save; delayed or failed completion exposes wait/retry, cancel-exit, and explicit unsaved-exit choices. Worker and file ownership remains alive until safe completion or process exit.

<a id="tools-and-simulation-example"></a>

## Tools and automatic quarry work

In player mode, an empty one-slot inventory selects extraction; carrying a block selects placement. Hold E or mouse1 on the same target for its material's extraction duration, or one second to place. The shared [timing table](../specs/features/resource-extraction-zones.md#material-yields-and-extraction-duration) ranges from 0.5 seconds for foliage to six seconds for natural stone and both types of concrete. It uses the source material before mining conversions; crushed stone takes 1.5 seconds. Timed actions share the progress bar. Releasing the initiating control cancels immediately, including release/repress events between frames. Looking away, leaving reach, losing target data, a changed target cell/material, loss of focus, changing control mode, or beginning exit cancels unfinished work. No world edit is submitted until the hold completes. Controls must be released before another press can start work; presses while awaiting acknowledgment are consumed.

Completion predicts the effective world and inventory together; construction prediction leaves raw terrain unchanged. Soil has no compaction action. One action may be pending at a time, including queue-admission retries. The service validates the player's slot and material for transfers, and extraction also checks the target cell's edit history captured at hold start. Each chunk keeps the last 16 material/occupancy changes in a transient ring, so unrelated edits do not cancel work and removing/replacing the same material is detected. A hold older than that bounded history is conservatively canceled. Snapshots carry the history; saves omit it because partial holds never survive loading. Accepted transfers update the owning terrain, construction, or extraction-zone state together with inventory in the same service turn; rejected transfers return authoritative inventory alongside the existing terrain reconciliation. Results apply even after a terrain subscription expires. Movement checkpoints cannot overwrite inventory. Mining conversions remain unchanged. Save snapshots capture authoritative inventory and terrain together, and loading restores inventory without restoring partial holds.

Metal ore, limestone, clay, and coal yield one same-type item and can be carried, placed,
or stored in a matching warehouse. Placement takes one second. The actual raw type remains
in terrain, inventory, cargo, rendering, and saves. Placed raw blocks retain the same
structural behavior as before mining: ore, limestone, and coal use natural-rock support,
and clay uses soil-platform support without grass timers. Re-mining a placed raw block keeps its type and its source-material
duration: 6, 4.5, 1.5, or 3 seconds respectively. Blueprint capture still excludes these types.

Cement and plain concrete can be carried, placed, and transferred to matching warehouses.
Recovering one block takes three seconds for cement and six for plain concrete. A placed
cement block needs an eligible floor directly below. Blueprint capture retains plain concrete
and toolboxes. Each target uses one block of its material. A toolbox target requires an
eligible real floor directly below, just as in ordinary placement.

In observer mode, keys 1-9 select bare soil, crushed stone, trunk, planks, rebar, reinforced concrete, solid country road, adaptive country road, and pallets. Press 0 for cement or minus for plain concrete. Tab toggles putting/removing, with removing selected initially. This observer block mode persists across Q excursions independently of player inventory. Left click performs the active action instantly; E places only in putting mode, and X mines only in removing mode. A voxel-boundary raycast finds the first occupied block under the crosshair before checking reach. Removal measures that cube; placement measures the cube adjacent to its hit face. The inclusive four-metre limit uses distance to the nearest of the edited cube's eight vertices. Highlighting and actual edits share this targeting check. Traversal extends to four metres plus one cube diagonal so a reachable candidate can use a backing face beyond four metres. It follows the current frame’s camera view, crosses chunk boundaries and the wrapped x seam, and stops at unreceived chunks. Empty air produces no edit. Each observer press edits once. Observer keyboard and mouse presses share an ordered queue and retain their action and selected material from press time, including presses separated by Tab switches; all queued commands run after the camera update. Ctrl+E and Ctrl+R retain their SSAO shortcuts. Actual edits still pass structural validation, and placements check player overlap, including while spectating. Removing mode shows green, three-pixel-wide edges around the focused block and skips placement validation entirely during targeting. Putting mode hides green focus edges. The outlines have a separate render pass; material selection still has no UI.

In putting mode a translucent cyan outline previews allowed placement; red marks rejection, and orange
marks involved constructions or missing support cells. Hints hidden by terrain remain
faintly visible. The preview uses the shared validator without editing the world and caches
its structural result until the target, material, or world data changes. Player overlap is
checked each frame. Rejected placement shows small orange text at the bottom centre on a
translucent rounded background. Actual edit failures show medium red text at the top centre
without a background for four seconds, independently of the preview hint. Both overlays use
zgui and can appear together. See [placement diagnostics](block-placement.md#edits-and-diagnostics).

### Simulation feedback

Persistent and ephemeral gameplay show measured global simulation speed in a passive
bottom-left chip, separate from debug FPS. The independent common clock measures
approximately four running seconds after a one-second warm-up; rendering and clients
do not drive it. Pause and remeasurement have explicit labels. The usual first
visible unpaused state measures fresh samples; a draw before the first update has
a starting fallback. One persistent amber warning marks sustained overload and
stays through full-speed recovery probes;
there are no repeating notifications or recovery popups. Placement hints and the map
reserve the chip's bottom lane, and all dimensions follow the current DPI scale. It captures
no input. The [clock contract](world-clock.md#measured-speed-and-player-feedback)
documents measurement, episode semantics and prototype tuning.

### Warehouse interactions

Right-click a loose pallet to open a registration dialog, or registered pallets/goods to manage
their warehouse. The dialog blocks controls while simulation and player physics continue. Its
reach and lifecycle availability follow current state. Player Mouse1/E transfers one item after
about 100 ms and requires a fresh press; one pending player transfer is shared with ordinary
mining/placement. Observer operations are instant and preserve the selected-material mismatch
check. Exact targeted cargo position does not choose the slot added/removed: shared deterministic
layout and count choose it. Warehouse actions carry owner identity and captured command viewpoint,
use the common retry ledger, and reconcile stock/inventory against evaluated-command fences.

`warehouse_client` retains object snapshots independently of terrain representations. Identity-only
chunk discovery covers the whole reserved envelope; functional pins keep needed objects through
visual eviction. Missing nearby object data blocks cargo-dependent queries. Packed geometry uses
all member chunks reconstructed from known bounds, even if only one discovery chunk is resident.
Block and surface replies carry complete auxiliary pallet lists, so cargo/empty base/icons can change
without rebuilding terrain surfaces. See [packed blocks](packed-blocks.md) and
[warehouse rendering validation](validation/warehouse-rendering.md).

Enabled registered quarries now offer retained top-layer sources to enabled warehouses
with matching replenishment demand and capacity. The service schedules bounded, rotating
admission turns and calls the same atomic source-removal/reservation transition used by
accounting tests. A failed cold preparation leaves the source untouched and lets unrelated
ready work continue. Both extraction and haul use the common clock, and accepted jobs finish
after Stop. Source edits and warehouse stock still arrive through ordinary subscriptions;
[regional task data](validation/regional-quarry-jobs.md) now accompanies normal chunk
subscriptions and reaches the game's task cache. Independent common-time references,
bounded change history and revision checks let clients recover ongoing jobs and distinguish
authoritative completion from leaving or resynchronizing their interest. Startup, pause and exit fence new starts as
well as time. See [automatic scheduling](validation/automatic-quarry-scheduling.md) for the
normal G/warehouse flow, wake indexes and headless regression command.

An applied blueprint draws materials from enabled warehouses in range. For each
ready cell, the site chooses the nearest stocked warehouse relative to that cell.
Stock leaves the warehouse at dispatch. Until the builder finishes mounting, the
target remains empty for collision and support. A quarry delivery can supply a
waiting site as soon as its material reaches the warehouse. The same sequence runs
in an unobserved region. [Construction delivery and installation](simulation-notes.md#automatic-delivery-and-installation-at-a-construction-site)

## Sources and regression coverage

| Source/test file | Behavior to inspect |
| --- | --- |
| [`world.zig`](../src/voxel_app/world.zig) | Contents, edit preconditions, replay/rollback, stale snapshots, and reveals. |
| [`world_data_service.zig`](../src/voxel_app/world_data_service.zig) | Queue ordering, conflicts, tokens, broadcasts/packages, revisions, masks, eviction, caches, and shutdown. |
| [`standing_space.zig`](../src/voxel_app/standing_space.zig), [`block_collision.zig`](../src/voxel_app/block_collision.zig) | Supported-space search, clearance versus real support, finite bounds, nearest offsets, and shared collision geometry. |
| [`main.zig`](../src/voxel_app/main.zig) | Streaming/pinning, handoffs, package application, surface reuse, mask precedence, camera tools, and capacity fallback. |
| [`block_targeting.zig`](../src/voxel_app/block_targeting.zig) | Camera rays, candidate cube reach by nearest vertex, hit faces, bounds, missing chunks, and wrapped seams. |
| [`world_generator.zig`](../src/voxel_app/world_generator.zig), [`natural_generator.zig`](../src/voxel_app/natural_generator.zig), [`generation_tests.zig`](../src/voxel_app/generation_tests.zig) | Natural/flat profiles, deterministic geography, material oracle, periodic X, and enclosure certification. |
| [`generation_desert.zig`](../src/voxel_app/generation_desert.zig), [`generation_geography.zig`](../src/voxel_app/generation_geography.zig) | Dunes/flats fields, lowland slopes and shore transitions, mountain integration, and climate-appropriate feet versus exposed upper/steeper stone. |
| [`generation_mountains.zig`](../src/voxel_app/generation_mountains.zig) | Fixed peak slots, bounded nearby kernels, shared centerline, asymmetric pointed bodies, saddles, and separate influence/profile/grade samples. |
| [`boundary_mask.zig`](../src/voxel_app/boundary_mask.zig), [`world_engine_glue.zig`](../src/voxel_app/world_engine_glue.zig) | Mask coordinates/sizes and cross-chunk face extraction. |
| [`quarry_scheduler.zig`](../src/voxel_app/quarry_scheduler.zig), [`quarry_jobs.zig`](../src/voxel_app/quarry_jobs.zig) | Bounded event-driven source matching, fair turns, blocked-read isolation, accepted phases and deadlines. |
| [`voxel_tests.zig`](../src/engine/voxel_tests.zig), [`voxel_grid.zig`](../src/engine/voxel/voxel_grid.zig), [`voxel/`](../src/engine/voxel) | GPU data preparation, slot allocation/reuse, exact preflight, and fixed limits. |

Run `zig build test` for the root build's registered tests. Runtime-layout regressions cover
two differently sized services, periodic terrain, and streaming/edits across each X seam.
The [generation validation report](validation/world-generation/README.md) records executed
CPU/GPU tests, natural save/reopen checks, maps, regeneration measurements, and visual inspection.
