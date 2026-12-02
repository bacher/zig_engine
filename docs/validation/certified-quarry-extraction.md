# Certified quarry extraction

Format 10 activates the manual portion of R18–R21 / AC26–AC29 after the admission and
maintenance work in #78–#86. Every admitted quarry supports every top-down order. Automatic
quarry jobs, reservations, phase deadlines, and their recovery remain T7.

## Authoritative entry points

`WorldDataService.dependenciesReady` checks whether a removal targets a real owned source
in the quarry's highest occupied layer. It skips the ordinary structural preload for that
case. `WorkerState.tryApplyOperationWithReply` checks the source and frontier again on every
attempt, before dependent enumeration or validation. A queued decision and client claim do
not authorize the branch. Missing/exhausted sources and manual lower-layer edits retain the
ordinary path. Lower edits also retain #86's proof of every remaining permitted order.

`world.validateExtractionSource` establishes physical source eligibility only. Authority
calls it under the complete admitted-zone invariant above; calling it does not certify a
box. It preserves immutable/material and owner guards, supported mining outcome, blueprint
ownership exclusion, and source reads. The ordinary direct pallet-above probe is unnecessary
for an authoritative top source: admission and subsequent writers already exclude such a
surviving dependency. Warehouse claims and immutable guards remain active.

After validation, both paths share the existing prepared commit. Player sequence/inventory
checks, capture holds, fallible preparation, terrain revision checks, road geometry, soil
deadlines, source tombstones, command replay, chunk/zone publication, and durable capture
retain one atomic service turn. A refusal never advances the frontier or credits inventory.

Zero outside structural searches does not mean zero physical I/O. Road discovery shares
nine bounded seeds with the road planner: the target, plus four XY neighbors on the edit
layer and layer above. It resolves persisted metadata before treating a seed as unformed,
then fetches/gates a run only for its removed section or matching high/low endpoint. An
unrelated neighboring run contributes no distant member dependencies. The common commit may
also need raw target/below chunks and boundary updates. These reads preserve physical side
effects without loading the external structural
validation envelope.

## Derived frontier

`extraction_zone_state.State` stores an occupied count per Z layer and its highest nonempty
layer, alongside each zone's immutable record. Registration and sparse restore build it from
occupied cells. A real physical removal decrements the count in the same allocation-free
commit as the tombstone. Removing one peer leaves the layer current until its last source is
gone; a harmless lower hole does not move it. Empty layers are skipped as the frontier descends,
with at most the zone depth traversed over its lifetime. Queries are constant-time and allocate
nothing. Empty and exhausted quarries keep their permanent claim. Counts/frontiers are derived,
not saved or streamed as certification fields.

## Client behavior

A partial chunk snapshot cannot establish a global quarry frontier. `World.previewOperation`
therefore predicts a known current local quarry source optimistically. A known occupied cell
directly above proves a lower edit and permits the ordinary local check; missing distant data
cannot establish that condition. Targeting and timed keyboard/mouse submission can proceed
without outside structural support data. Invalidated/missing local source data still defers,
and immutable/owner/physical-outcome guards still apply.

The service alone selects simplified top-layer validation or ordinary below-layer validation.
An authoritative refusal rolls the predicted cell and carried item back through the existing
command reconciliation. No global frontier fanout or new client protocol is required.

## Persistence boundary

Certification was introduced in format 10. The current writer and minimum reader require
version 11 for [incremental zone persistence](extraction-zone-persistence.md). The base and WAL
readers report `UnsupportedFormat` for versions 9 and 10 before world effects, preserving the
rejected files.
WAL classification follows recognizable-envelope, world-identity, and header-digest checks;
a damaged version byte with a stale digest reports `Corruption` instead of incompatibility.
The format-10 full base/initial zone image used `ZGEXTR02`, storing 24-byte bounds
with creation order determining identity. Current format 15 retains `ZGEXTR03` and format 14's
enabled/stopped mode and its metadata revision; [mode changes](quarry-stop-enable.md)
retain the same certification guarantee. The historical resource mask is removed. There is no per-zone
certificate, migration, background recertification, or legacy manual mode. Format-11 WAL
updates append bounds and replace only changed chunks; this retains the same certified
registration and mutation history guarantee.

Decode/restore validate schema fields, supported cargo outcomes, unique ownership, terrain
holes, canonical immutable-floor exclusion (including exhausted claims), and ordinary
checksum/coherent-cut rules. Restored warehouse floors cannot belong to a quarry. Restore
rebuilds frontiers without rerunning structural admission. The guarantee comes from the
checked authoritative writer history behind format 10; checksums are not authentication of
arbitrary handcrafted geometry.

The historical blueprint snapshot mask for immutable-floor quarry claims has been removed:
supported quarries cannot cover those cells. Invalid old-style floor records now fail restore.

## Regressions

- A real public top removal succeeds after reopen with nearby saved pallet/support metadata
  cold and explicitly unavailable. Each attempt reads only the target twice during source
  validation (immutable-material protection and source identity), with zero extra owner-guard
  reads, ordinary validation calls, or dependent collections. The unavailable outside chunk
  is never fetched. Inventory mismatch, retained replay, retired commands, and coherent
  inventory/source recovery keep their previous behavior.
- Public removals drain multiple layers, including a prior lower hole, and advance the frontier
  at physical removal. Competing commands for the last source yield one success and one
  already-removed result. Sparse/exhausted state and permanent bounds survive reopen.
- A cold maximum-length, twelve-section road across wrapped X reverts after its quarry-owned
  endpoint is removed. The surviving sections and exhausted quarry agree after save/reopen.
- Actual keyboard and mouse holds submit and reconcile a valid top removal with distant zone
  chunks and an external support route absent from the local snapshot. The ordinary validator
  is inconclusive on that snapshot; the certified prediction remains usable.
- #86's public cold lower-layer refusal/replay and harmless lower-hole/independent-route tests
  remain active. Raw-resource foundation tests now admit the real dependent inside the box
  and test a lower-layer refusal, preserving inventory and durable revisions through reopen.
- Codec allocation-failure coverage rebuilds frontiers. Unsupported source records and the old
  zone schema fail decode; checksum-valid immutable overlaps and invalid warehouse floors
  fail restore without changing saved data. Version-9 base/WAL rejection preserves file bytes.

Initial cutover verified at `1e86389` on 2026-12-01 with Zig 0.16.0 in Debug:

| Command | Result |
| --- | --- |
| `zig build test-world test-world-service test-app -Dtest-filter=quarry --summary all -j3` | 209/209 passed |
| `zig build test-world-service -Dtest-filter=extraction --summary all -j3` | 73/73 passed |
| `zig build test-persistence -Dtest-filter='version nine' --summary all -j3` | 4/4 passed |
| `zig build --summary all -j3` | 25/25 steps succeeded |
| `zig build test --summary all -j3` | 58/58 steps succeeded; 3,966 passed, 8 skipped |

The complete run includes the codec allocation-failure sweeps and the persistence, construction,
streaming, source-identity, road, soil, and raw-resource integration suites. No automatic quarry
job or its phase recovery is claimed by these checks.

## Review follow-up for #87

Road dependency discovery now shares `roads.removalSeeds` and `Context.removalRevertsRun`
with the commit planner. It retains the removed section's run and any run whose high/low
endpoint is the target; a neighboring unrelated run cannot add distant member read/write
dependencies. A public certified-stone command beside a formed twelve-section road succeeds
with another member chunk cold and explicitly unavailable. Both stored road chunks remain
byte-identical. Existing own-section, endpoint, wrapped-road, capture, and replay checks pass.

WAL compatibility classification now follows envelope/world-identity and header-digest
validation. The existing checksum-valid version-9 fixture still returns `UnsupportedFormat`.
New old/future version-byte damage with a stale digest returns `Corruption`, with both the
WAL header and base file unchanged after rejection.

Follow-up verification in Debug:

| Command | Result |
| --- | --- |
| `zig build test-world-service -Dtest-filter='unrelated formed road' --summary all -j3` | 9/9 passed |
| `zig build test-persistence -Dtest-filter=WAL --summary all -j3` | 10/10 passed |
| `zig build test-app -Dtest-filter=quarry --summary all -j3` | 87/87 passed |
| `zig build test-world test-world-service test-persistence --summary all -j3` | 22/22 steps succeeded; 1,582 passed, 3 skipped |
| `zig build --summary all -j3` | 25/25 steps succeeded |
