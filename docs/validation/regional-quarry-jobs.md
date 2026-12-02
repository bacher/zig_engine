# Regional quarry jobs and first prototype acceptance

Ordinary game chunk subscriptions now deliver automatic quarry tasks through
`ResponsePackage` into `Game.quarry_jobs`. This completes T7's client data boundary:
real designation and warehouse demand produce extraction, hauling and one stock
handover, with recovery during either phase. Current save format 15 adds
[immediate active-ledger retirement](completed-delivery-retirement.md); observation
still receives the complete terminal payload from its own bounded derived index.
NPC graphics, object task panels,
pathfinding, axis order and finite food remain future work.

## Authority and membership

`warehouse_deliveries.Delivery` remains the authority for identity, cargo and saved
phase/schedule. `quarry_job_stream.Record` is a value projection containing the
world-session/job ID, quarry registration/bounds, original source cell and physical
material, warehouse identity/geometry, actual endpoint, yielded material, accepted
quantity, current cargo, authoritative status, actual/assigned starts, extraction
end and arrival deadline. The destination geometry retains its registration origin.
Completion carries the same identity, original quantity and zero current cargo.

V1 membership is the deduplicated source-cell and actual destination-endpoint chunk
set. On 2026-12-02 the user deferred discovery by transit-only chunks until NPC
visualization. `endpointRegions` is the isolated policy. `Index.upsert` accepts any
number of region keys; moving membership emits explicit `left` changes. The
five-region test changes membership to two keys using the same task data and
schedule. Future traversed chunks or scheduled movement can call that API without
changing saved tasks, the DTO, job lifetime, cargo custody, resource accounting or
clock rules. This change does not choose an axis order or a graphical route.

The disposable index maps job IDs to memberships and region keys to active jobs.
Initial restore/recovery builds it once from accepted delivery records and current
interests. Ordinary publication reads only an observed region's map/history; it
never scans the world's jobs for each client. Starts and phase transitions update
the index on the executor. Regions without observers keep no change history;
regions with neither jobs nor observers are removed. There is no per-job frame tick.

Index maintenance follows successful gameplay commits. An allocation failure
invalidates the entire observation epoch and discards partial rows. Authority
continues; clients receive `unavailable` or a new-epoch baseline while reconstruction
retries through the existing bounded allocator-pressure watchdog. Observation never
adds a failure point between physical source removal and the cargo/reservation
commit, and cannot hold an extraction place or prevent handover.

## Publications and convergence

A chunk load installs a task subscription with the same token, including surface
subscriptions. A newer terrain token replaces the previous task view. Unsubscribe
and resync controls only affect a matching current token. The game invalidates a
superseded view immediately, rejects old-token payloads and deduplicates jobs shared
by several subscribed regions. Leaving one region preserves other references;
leaving the last removes the client replica without claiming completion.

Each regional update has an index epoch, regional revision and monotonic observation
cut sequence. The cut is independent of simulation time and survives index rebuilds
within a world session. The client retains advertised epoch/revision/cut fences
separately from installed rows, including after invalidation. A delayed baseline
older than a mismatching check or missed delta cannot clear the resync request. The first publication or a
history gap supplies a complete baseline. Otherwise it supplies accepted, phase,
completed or leaving changes with an explicit base revision. Duplicate/stale
revisions are ignored. Baselines identify ongoing work, while accepted changes
identify newly accepted work; both retain the original schedule. The client records
how a job was first seen and the observation time, so later visual policy can treat
late baselines separately from a new compensated start.

Each client owns at most one unconsumed task publication. It uses an independent
lease, so a slow task consumer cannot exhaust the gameplay publication budget.
The release wake is armed only after an owned packet is committed. Failed envelope
or baseline allocation leaves no synchronous self-wake: a per-client 100 ms retry
deadline overrides even an already-due heartbeat. Holding a packet or waiting for
that retry returns before scanning subscriptions; `quarry_scan_passes` exposes those
attempts for the regression.

Further changes coalesce in the regional history, capped at 32 entries per observed
region. Overflow falls back to a current baseline. A missing baseline row means
forgotten state (`resync`), rather than successful completion. An explicit completion
is the only completion claim; elapsed extraction/arrival deadlines never mutate
client task status. Explicit completions also install terminal identity fences across regions. The
client retains up to 128 tombstones plus the current bounded batch (at most 32
changes). Before reclaiming them it advances a minimum observation cut and
invalidates/fences lagging regional views. New subscriptions inherit that cut. No
older active baseline or delta can revive a completed job after the last reference
has gone, even after tombstone retirement; genuinely newer jobs continue to install.
Retirement scans the subscribed region fences once per bounded tombstone batch;
it does not scan authoritative world jobs. This needs no unbounded history or
simulation-time assumption.

Presentation departure notifications are capped at 64 with an
explicit overflow flag; the current job set remains the reconstruction source.

Common time is refreshed separately from task rows, with a session-local serial
that also rejects stale pause samples at the same simulation time. Revision checks
rotate through quiet interests at a 250 ms cadence, triggered by simulation progress
or a wall-time watchdog even when the world is paused. The watchdog never advances
simulation time. A held task packet suppresses polling until consumption wakes the
worker. Checks detect a dropped final completion even when that region never changes
again; the client invalidates it and requests a current baseline. Checks have their
own reserved envelope share, so hot regions cannot starve loss detection elsewhere.
Changes also rotate: the 65-region regression keeps 32 regions continuously dirty
while quiet baselines and renewed in-flight interests all converge.

These are eventual convergence guarantees once packets are consumed and an
interest remains stable. More subscribed regions require more batches; the check
sweep is proportional to subscribed region count, not world job count. There is no
claim of fixed join latency under continuous interest replacement or client stalls.

## Bounds and dense join measurement

The default active-delivery cap is 4,096; [completed records retire immediately](completed-delivery-retirement.md). At most 16 regional envelopes are
prepared per client package, with eight change slots reserved when revision checks
are due. A full dense baseline still copies all active rows in that region; its
work and bytes scale with regional job count. Each update exposes `ownedBytes()`
for payload accounting, and the targeted test prints native row sizes and timings.

On this native build, a task record is 184 bytes, a change is 192 bytes and a regional
envelope is 72 bytes. One dense 4,096-job baseline is 753,736 bytes including its
envelope. A job can occur at both endpoints, so a fresh package can carry 8,192
baseline rows: 1,508,480 bytes including all 16 reserved envelopes. The maximum
mixed payload at this cap is 1,594,496 bytes: two full endpoint baselines, fourteen
32-change histories and sixteen envelopes. The fixed `ResponsePackage` header is 192 bytes, making the maximum task package
1,594,688 bytes; its 104-byte per-client gate is separate. These are native value
and owned-array sizes; allocator headers, service indexes and
client replica hash maps are not payload bytes. A raised delivery cap or a future
mapper with more memberships increases these bounds and must be measured again.

A single ReleaseFast sample on the development machine copied the 4,096-row baseline
in 78 microseconds and installed it in the client cache in 389 microseconds. This is
a synthetic maximum-size observation fixture, not 4,096 resource admissions into one
warehouse, a full-economy throughput result or a target-PC budget. The test also
proves history overflow convergence and no row resend for unchanged revision checks.

Reproduce the sample and native size/bound output with:

```sh
zig build test-quarry-observation -Dtest-filter='regional quarry dense' -Doptimize=ReleaseFast
zig build test-world-service -Dtest-filter='regional quarry rotating'
```

Scaling follow-up under SIM-02/SIM-03: measure repeated dense joins and observer
churn alongside actual starts, phase events, handovers, terrain publication and
save capture. Record p50/p95/p99 copy/install time, duplicated endpoint rows, gate
occupancy, resync/overflow frequency, index/cache memory and aggregate observer
bytes. The 4,096-job cap and a per-client lease do not establish the 100,000-task
workload target or an aggregate server-wide observer budget. A dense initial copy
is finite but materially larger than a small incremental update; use those
measurements before choosing pagination, a different transport or larger caps.

## Automated evidence

Run the feature regressions through the normal registered build:

```sh
zig build test -Dtest-filter='regional quarry'
zig build test-world-service test-quarry-scheduler -Dtest-filter='automatic quarry'
zig build
zig build test
```

The regional cases exercise:

- The actual `Game` warehouse registration and G draft confirmation actions, using
  the real player/client/service, followed by both phases, physical source removal,
  a superseded task/terrain view and real warehouse stock/incoming reconciliation.
- Automatic source/demand matching, overlapping source and endpoint subscriptions,
  leaving one versus the last interest, current baselines on rejoin, and save/reopen
  with new world-session identity during extraction and hauling.
- Common time refresh without all jobs being republished; stale/duplicate tokens,
  old control intents and equal-time stale pause samples; delayed baselines after
  newer revision/epoch checks and missed deltas without losing the observed fence.
- A dropped final publication followed by revision detection and resync in a quiet,
  paused world, with no invented completion and no simulation-time advancement.
- The same source, cargo, incoming, obligations, slot and stock outcomes with zero
  and deliberately slow observers; one outstanding task payload despite 100 clock
  advances; an unrelated distant subscription receiving no task rows.
- A failure in the exact post-acceptance observation path, successful authoritative
  handover while that projection is invalid, and a complete index rebuild.
- Five-region membership extension, dense baseline/history overflow, 65-region
  fairness under hot updates and interest renewal, and allocation failure sweeps.
- Both endpoint completion/baseline arrival orders, more than 128 competing
  completions with bounded terminal retirement, old data after rejoin, and continued
  progress for fresh work in the lagging region.
- Envelope and baseline OOM while the heartbeat is already due, repeated retry
  attempts under the failing allocator, no self-wake or subscription scan during
  backoff, and authoritative handover while observation cannot allocate.
- The existing terrain/GPU-upload harness now waits for its requested block state;
  an unrelated task/time-only mailbox item is not treated as that terrain result.

The Game acceptance case uses the existing CPU application/scene harness and its
ordinary package application and warehouse caches. No native window, GPU image or
human-played interactive smoke was inspected for this change. The following manual
checklist is reproducible but is not recorded as an executed interactive pass.

## Reproducible gameplay checklist

1. Run `zig build run_voxel -- --create-world /tmp/regional-quarry-prototype` with a
   new disposable world; use the normal flat-world preset for predictable stone.
   Keep the ordinary player/renderer path. In debug spectator mode (Q), put a pallet
   on a supported floor with a clear one-block halo and five cells above it, then
   return to player mode.
2. Right-click the pallet and register crushed-stone storage with an active column,
   stock below its four-item target and automatic work enabled. For one handover,
   designate a one-block quarry. For a longer flow, use a larger supported box.
3. Press G, select an eligible nearby natural-stone block/footprint, fix the depth,
   press Enter and confirm. Keep the warehouse's floor outside the quarry. The
   physical source disappears at acceptance. A natural-stone extraction lasts
   18 simulation seconds; arrival also includes the accepted displacement haul.
4. During extraction, save and exit through the normal menu, reopen the disposable
   world with `--world`, and return to the source or destination area. The original
   job resumes without a second source removal or offline progress. Repeat during
   hauling after extraction has ended and before stock arrives.
5. Wait for the handover and inspect ordinary warehouse stock: exactly one item is
   added for the one-block quarry, with no remaining incoming promise. Taking stock
   from a larger quarry opens fresh demand. Stop either endpoint after acceptance
   and confirm already accepted cargo still arrives.
6. Move away from source and destination, then return during either phase. Where
   their endpoint chunks differ, retaining either one continues observation. NPCs
   and per-task panels are absent; the automated Game test checks task identity,
   phase, timing and completion directly in the normal client cache. Use the loss,
   overlap and slow-client regressions above for fault injection rather than adding
   a visible debugging UI.
