# Regional quarry jobs and first prototype acceptance

Ordinary game chunk subscriptions now deliver automatic quarry tasks through
`ResponsePackage` into `Game.regional_jobs`. This completes T7's client data boundary:
real designation and warehouse demand produce extraction, hauling and one stock
handover, with recovery during either phase. Save format 15 introduced
[immediate active-ledger retirement](completed-delivery-retirement.md); observation
still receives the complete terminal payload from its own bounded derived index.
Later food freight uses the same regional client boundary. NPC graphics,
pathfinding and axis order remain future work. [Food acceptance evidence](food.md)

## Construction deliveries

Applying a blueprint in range of a stocked warehouse also produces observable work.
Each accepted builder carries one block from a specific warehouse pickup cell to a
reserved blueprint cell. Its record includes the warehouse and site registration
identities, target index, material, quantity and both endpoint coordinates. Every chunk
crossed by the flight can publish the job, including pickup and target. A client watching only
the middle of the route can discover it. Watching several of those chunks yields one
client job identity.

The builder's schedule records dispatch, arrival and the installation deadline on the
common simulation clock. Before arrival the cargo is in transit. From arrival until
the deadline the builder mounts the block. If the deadline has passed and the authority
is still waiting for a support chunk, the client can show the task awaiting confirmation.
The target becomes solid when installation commits. Losing the final support instead
cancels the task. The terminal record distinguishes a refund to the original warehouse
from discarded cargo when that registration is gone. An observer that leaves the
area or resynchronizes can forget a task without receiving its terminal outcome.

Reopening a save during travel or mounting reconstructs the regional view from the
active delivery. Reconnecting observers receive the original timestamps and can see
the cube at its current position during travel or mounting.

## Authority and membership

`warehouse_deliveries.Delivery` remains the authority for identity, cargo and saved
phase/schedule. The quarry variant of `regional_job_stream.Record` contains the
world-session/job ID, quarry registration/bounds, original source cell and physical
material, warehouse identity/geometry, actual endpoint, yielded material, accepted
quantity, current cargo, authoritative status, actual/assigned starts, extraction
end and arrival deadline. The destination geometry retains its registration origin.
Completion carries the same identity, original quantity and zero current cargo.

Quarry and construction deliveries follow the straight segment from the center of the
pickup cell to the center of the delivery cell. The shortest wrapped X displacement
chooses positive X at a half-world tie. Both endpoints and every chunk containing a
positive-length part of the centerline support discovery. A stationary delivery belongs
to its single chunk. The same regional subscriptions serve players who arrive during
a delivery and clients reopening a save. Their task records carry the original schedule.

Each job has one active record. A traversed chunk stores an eight-byte job ID in its
page, and the job retains the region and page needed for retirement. Quarry phase
changes reuse the accepted route. Publication resolves the IDs on the requested page.

`zig build bench-cargo-transit -Doptimize=ReleaseFast` measures the derived index
separately from the simulation and clients. On arm64 macOS, 100,000 synthetic local
flights crossed five to seven chunks each, giving 575,000 memberships across 499,339
distinct chunks. The filled index used 236,120,720 bytes and peaked at 262,049,464
bytes during construction. In a separate long-route fixture, 1,024 flights crossed
2,078 chunks each. With 100,000 simultaneous routes of that extreme length, the
eight-byte job IDs and eight-byte reverse memberships alone would require about
3.32 GB. This last figure is an extrapolation. Memory depends on route length and
geographic concentration as well as the worldwide job count.

The disposable index maps job IDs to memberships and region keys to stable pages of at most 64 actual jobs, allocated through a vacancy list without relying on job-ID distribution.
Initial restore/recovery builds it once from accepted delivery records and current
interests. Ordinary publication reads the observed region's page or history and
looks up the specific job IDs it contains. Starts and phase transitions update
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

Each update has an index epoch, regional revision, independent page revision,
subscription-local packet sequence and monotonic observation cut. The cut is
independent of simulation time and survives index rebuilds within a world session.
A 56-byte server cursor walks a region's shared page directory, remembering only
its starting revision. It retains no observer-specific row snapshot. Pages install
independently; a new or slow observer can see stable work while another page keeps
changing. After the last page, bounded shared history replays changes since the
starting revision. A history gap starts another sweep without clearing installed
stable pages. A partially overlapping history skips the prefix already included
in a page baseline. Each historical active identity is checked against the valid
active index at envelope construction; retired payloads become no-op revision
slots, never false membership departures or revived jobs. A proven-new page with
base revision zero initializes empty only within a contiguous, established epoch
stream, preserving accepted-change provenance. Once activity settles and packets are consumed, this converges
to every current row and membership, including newly allocated and emptied pages.

The shared directory reuses vacant slots and keeps versions for empty slots.
There are at most as many slots as the region's peak simultaneous population
requires, rounded to 64-job pages; lifetime job-ID growth does not allocate new
slots while vacancies remain. Empty pages release their row allocations. The last
unwatch releases history; a region with no jobs or observers is removed. A region
that remains sparse after a dense burst retains its shared directory until that
retirement. Every empty slot consumes a normal bounded publication slot, so a new
watcher never scans all holes in one turn. See the measured memory and hole cost
in [the bounded publication report](bounded-regional-publication.md).

A page baseline means already-running work; accepted and phase deltas retain
first-seen provenance and original schedules. Absence means forgotten state
(`resync`), never successful completion. Only an explicit terminal record claims
completion. A missing sequence, page revision gap or quiet check mismatch requests
a bounded sweep while retaining the other installed pages temporarily. Duplicate,
stale-token, older-epoch, older-cut and older-sequence updates cannot clear that
repair. An index epoch change replaces pages independently and retires at most
one old page per envelope, including check envelopes, rather than clearing a dense
replica in one update. Explicit interest replacement, leave and destruction still
release that interest's complete visible set.

Completions fence identity across overlapping endpoints and pages. The client
retains at most 128 tombstones plus one 32-change batch. Before retiring identities
it raises a minimum accepted packet cut. Completions retain their original event
cut, so a newly wrapped old terminal cannot regain a fresh deduplication lifetime.
An already-visible active job still receives its first truthful completion even
if an unrelated floor advanced first. Installed terminal identities keep their
completed status; every older active packet is rejected, and freshly constructed
history cannot reintroduce an identity absent from the active index. Raising this floor does
not discard unrelated stable pages or restart a dense join. New interests inherit
the floor. Neither deadlines nor a missing baseline row invent a completion.
The presentation queue retains the latest 64 departures in a ring. Callers read them
oldest first and can check the overflow flag. Each new departure writes one slot.
The maximum number of notification writes per publication envelope is 160.

Each client owns at most one unconsumed task publication through an independent
lease. Changes and checks rotate across interests. Up to eight slots remain
available for due quiet checks before otherwise unused slots take more pages;
successive pages of a single dense interest can fill the 16-envelope package.
Checks run at a 250 ms simulation-time cadence or paused-world wall watchdog, and
detect even a dropped final publication in a region that never changes again.
Each common-time sample has a session-local serial, a pause flag and the current
simulation rate. The client advances its display between samples at that rate
for up to 500 ms of wall time. The local pause menu freezes the display immediately.
Controlled clocks advance the display on explicit steps.
Holding a packet returns before scanning subscriptions. Failed envelope or page
allocation uses the existing 100 ms retry deadline even with an overdue heartbeat;
it cannot arm a synchronous release wake. Observation failures never hold cargo,
extraction places or warehouse handovers.

## Independent publication bounds

A baseline reads one directory slot and looks up at most 64 job IDs to copy their
current records. A delta examines at most 32 shared history entries and makes up
to 32 active-identity lookups for the changes on one page. A task lease contains
at most 16 envelopes, including empty page slots.
On arm64, a record for either job type is 200 bytes and a change is 216 bytes.
The 144-byte envelope and 192-byte `ResponsePackage` header retain their previous
sizes. The maximum native task package, including reserved envelope storage, is

```text
192 + 16 * (144 + max(64 * 200, 32 * 216)) = 207,296 bytes
```

The previous quarry-only ceiling was 190,912 bytes. Both kinds share the same
per-client lease. The separate per-client gate is 104 bytes. These are native owned values/arrays,
not an encoded network size or allocator/RSS accounting. `ownedBytes()` counts a
used envelope and its rows; the benchmark separately counts reserved unused
envelope capacity and the package header.

On 2026-12-08, `zig build bench-quarry-publication -Doptimize=ReleaseFast`
exercised the shared record with 100,000 synthetic quarry jobs concentrated in two
subscribed endpoint chunks. Joining both took 196 packages. The largest carried
1,024 rows in 16 envelopes and occupied 207,296 bytes. The client deduplicated
the two memberships. A one-row update occupied 360 bytes. In normal gameplay each
client subscribes to its local terrain chunks.

The client clones and replaces at most one 64-row page, plus one old-epoch page
cleanup, per envelope. Provenance, terminal retirement and the existing bounded
notification queue also have explicit constant work limits. Ordinary hash-table
and directory growth can still reallocate/rehash their existing containers;
measured join tails include this amortized growth. The bound is on payload and
intentional publication work, not a hard CPU-time deadline. Service scheduling
also traverses subscribed interests, independently of authoritative world-job
count. No ordinary publication scans world jobs or copies an entire regional
replica. Initial restore/rebuild still constructs the shared derived index once.

The #98 publication change kept the shipping 4,096 active-delivery cap and save
format 15. The later [production capacity report](worldwide-active-capacity.md)
records current defaults and local live measurements. The
100,000-operation target describes all kinds of simultaneous work across the
entire world. It establishes no per-client receive/render minimum. The synthetic
100,000-job/two-membership probe is protocol stress; four observers watching every
site are fan-out stress. Matched ordinary one-client/four-site measurements,
exact convergence, memory, timing tails and reproduction commands are in
[the bounded publication report](bounded-regional-publication.md).

## Automated evidence

Run the feature regressions through the normal registered build:

```sh
zig build test -Dtest-filter='regional quarry'
zig build test-world-service test-quarry-scheduler -Dtest-filter='automatic quarry'
zig build test-app -Dtest-filter='cargo render Game'
zig build test-gpu -Doptimize=ReleaseSafe -Dtest-filter='flying cargo'
zig build
zig build test
```

The regional cases exercise:

- The actual `Game` warehouse registration and quarry draft confirmation actions, using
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
- Five-region membership extension, bounded dense pages/history overflow, 65-region
  fairness under hot updates and interest renewal, and allocation failure sweeps.
- Both endpoint completion/baseline arrival orders, more than 128 competing
  completions with bounded terminal retirement, old data after rejoin, and continued
  progress for fresh work in the lagging region.
- Dense single-interest lease filling, bounded empty slots after a 4,096-job
  burst, new pages and missing middle/final packets, shorter index epochs, stable
  page progress through hot overflow and terminal-floor advancement, overlapping
  history replay, separate-page terminal fencing and client page-allocation retries.
  Review regressions cover freshly constructed historical active rows after terminal
  retirement, split/dropped follow-ups, late first versus duplicate completions,
  valid old running jobs, and accepted provenance on new and reused pages.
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
3. Press X, choose Quarry, select an eligible nearby natural-stone footprint, fix the depth,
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
6. Watch a haul from an unobstructed spot near the middle of the trip in player
   and spectator modes. Open Escape during flight, resume, then leave the area
   and return. The cube follows the current simulation time. This nearby setup
   can keep both endpoints subscribed. The regional construction Game regression
   separately subscribes a client to only the middle chunk and checks that the
   cube appears at its current position.

## Sparse subscribed-interest measurement (2026-12-08)

The scale benchmark also calls the actual service packet constructor and mailbox
commit with one 4,096-job dirty region and many already-clean chunk subscriptions.
The dirty region occupies the 75% position in the subscription iterator. Sixteen
warmed sweeps exercise continuing publication cursors and resumed watermark
cursors. Test-only counters count every yielded subscription entry, including
entries skipped before a cursor, separately for the dirty probe, change selection
and watermark checks. They exclude empty hash buckets; CPU timings include that
iterator work. Preparation timings exclude setup, mailbox commit and client work.

The former selector repeatedly walked all subscriptions to fill a 16-envelope
lease. The new selector shares its first fair sweep across the two append phases,
then revisits at most 16 unfinished interests kept on the stack. It adds no
persistent client index. A compact test-only copy of the former selection loop
allows the same invocation to reproduce both paths through the shared constructor.

On Zig 0.16.0, aarch64 macOS, the measured maximum entries per packet and CPU
preparation p50/p99 in microseconds were:

| Clean subscriptions | Checks due | Entries, before → after | CPU p50/p99, before → after |
| ---: | :---: | ---: | ---: |
| 256 | No | 8,353 → 643 | 48/88 → 6/21 |
| 4,096 | No | 133,153 → 10,243 | 1,048/1,212 → 45/51 |
| 65,536 | No | 2,129,953 → 163,843 | 20,788/21,216 → 1,508/1,821 |
| 256 | Yes | 4,498 → 900 | 21/28 → 4/6 |
| 4,096 | Yes | 70,738 → 13,380 | 438/565 → 50/86 |
| 65,536 | Yes | 1,130,578 → 213,060 | 10,396/10,722 → 1,741/1,995 |

Each row includes one additional dirty subscription. The 257-interest case is
near an ordinary view's interest count; the larger cases are synthetic extremes.
With checks due, eight page slots and eight watermark slots were retained; quiet
packets held 16 pages. Both paths produced identical row/page totals and retained
the 207,296-byte, 1,024-row and 16-envelope ceilings. Subscription traversal still
scales linearly with the observer's interests; this is no hard CPU-time deadline.

Reproduce with `zig build bench-quarry-publication -Doptimize=ReleaseFast
--global-cache-dir /private/tmp/zig-engine-overload-cache -j3 --summary all`.
The `regional_service_sparse` lines report both algorithms, cursor skips and the
separate bounded stack-interest visits. `zig build test-world-service
-Dtest-filter='regional publication'` compares complete packets and committed
cursors against the former selector for 1, 5 and 32 competing dirty interests,
with and without watermark reservations, including later terminal deltas. The
combined regional service/application/protocol regression run passed 100 tests.
