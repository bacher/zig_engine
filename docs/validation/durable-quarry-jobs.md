# Durable quarry extraction and haul

This implements milestone 3 of the simulation prototype: a manually driven internal
start on the real world-data-service executor, followed by common-clock extraction
and handover with no observers. [Quarry Stop/Enable](quarry-stop-enable.md) now
controls admission through the player command path. [Automatic scheduling](automatic-quarry-scheduling.md)
now calls the same transition in gameplay. [Regional task publication](regional-quarry-jobs.md)
is implemented. This report describes the original prototype timings and save
checks. Local food payment was added later. [Food acceptance evidence](food.md)

`WorldDataService.tryStartQuarryJob` is the executor transition. The private
`QuarryStartRequest` supplies a stable delivery ID, quarry ID, and source cell;
it is absent from `Client` and the external command protocol. The authority tests
submit this internal request through the actual worker queue in explicit manual fixture
mode. Normal constructors enable the automatic scheduler on this same executor transition.

At every new acceptance the authority checks the permanent quarry identity, enabled mode, physical
source, highest occupied layer, and `max(1, round(width * length / 5))` extraction
limit. The maintained supply cache selects against current yield, destination
lifecycle, demand and room. Geometry is reused until its generation changes.
It then prepares the destination promise, delivery table, per-quarry counters,
deadline heap, and persistence size admission before invoking the existing
certified physical edit. That edit prepares all terrain, road, timer, zone and
publication changes before removal. Successful removal and job installation have
no intervening failure point. No player inventory participates.

The accepted delivery owns exactly one yielded item from the removed source.
Its record retains source quarry/cell/material, yielded cargo, destination identity,
base-level side endpoint, actual and assigned world starts, extraction and arrival
deadlines, fixed haul duration and food cost. Ordinary starts use the current
processing millisecond for both starts. The prototype recorded a directional
travel cost. Current starts pay 30 units for mining plus the haul tariff once.
[Food payment rules](../../specs/features/food.md#payment-and-scheduling)

Physical removal immediately updates the quarry frontier but occupies an extraction
place until the extraction deadline is processed. That event releases exactly one
place; the same job keeps its cargo, destination promise and endpoint obligations
through haul. Arrival consumes its own promise and credits stock once, including
after destination Stop or reduction to zero active columns. Absolute deadlines
preserve accepted duration and cost under late processing. At an equal extraction
and arrival timestamp, extraction is processed first. The pure accounting test
also covers zero-duration haul, although valid disjoint quarry/warehouse claims
normally imply positive travel.

New starts defer during terrain capture holds or cold required reads. Deferred
requests retain their intent and recheck current state at retry. Failure to retain
a request completes its preowned waiter with an ordinary allocation error and
changes no resource. A known failed dependency completes the retained attempt with
its read error and releases the FIFO head; a later repaired attempt rechecks the
same job ID. Shutdown releases retained internal waiters. Existing
warehouse-to-warehouse start and handover APIs retain their accounting; they cannot
prematurely hand over a timed quarry job.

Format 13 introduced `ZGWARE02`; format 14 added quarry modes in the zone image.
Format 15 introduced `ZGWARE03` with only active deliveries, monotonic issuance
and a cumulative retired count. Development formats 1–14 are refused without
migration or rewriting them. The existing shared WAL transaction captures job/warehouse accounting,
source/terrain/zone changes, phase and world time together. Later phase changes
keep a frozen older warehouse image dirty until another save captures them.
Recovery validates the source claim and physical hole, unique retained sources,
phase/time relationships, slot limit, original whole-quarry supply range,
destination endpoint and travel cost, in
addition to warehouse promise/obligation checks. It rebuilds local quarry counters
and the deadline heap from unfinished jobs, and lazily rebuilds supply caches.
Existing full-volume zone validation still runs at reopen; this change makes no
new claim about that cost.

At the #96 retirement revision the limit remained 4,096 simultaneously active
deliveries; [production capacity](worldwide-active-capacity.md) subsequently raises
that default. Each successful handover
retires its record immediately, so older unfinished work cannot pin completed IDs.
Retired starts return `RetiredDelivery`; retired handover/phase retries remain harmless.
See [sparse retirement validation and measured replay](completed-delivery-retirement.md).
Exhaustion refuses new starts while preserving accepted cargo. This slice does not
establish the sustainable workload.

Validation uses the warm Zig cache:

```sh
zig build test -Doptimize=ReleaseSafe -Dtest-filter='quarry job' -j3 --summary all
zig build install test -Doptimize=ReleaseSafe -j3 --summary all
```

The focused authority scenarios exercise cold reopen before acceptance, during
extraction, during haul and after handover; zero subscribers; replay and competing
starts; player interference; demand, Stop and record-cap refusal; exact and late
deadlines; lower-layer work during older hauls; physical wrapped-road side effects;
every allocation failure before commit; failed deferral/shutdown waiters; and
partial WAL writes at acceptance, extraction and handover, with both retry and
rollback to the preceding durable cut. Codec checks cover allocation failure,
typed custody, malformed schedules and fresh-session identities. Recovery rejects
occupied/missing sources, invalid phase times and altered travel obligations.
They also reject an otherwise coherent active job targeting a real out-of-range
warehouse, while the terminal-read regression proves that a queued warehouse
command behind the failed start proceeds and a repaired start still commits once.
Storage checks reject older base/WAL formats, including format 14, without rewriting them.
