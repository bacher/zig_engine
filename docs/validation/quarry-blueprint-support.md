# Quarry support for blueprint applications and fills

This report records the implementation before the format-10 cutover on 2026-12-01.
Current certification, client prediction, persistence rules, and replacements for permissive-save fixtures are in
[certified quarry extraction](certified-quarry-extraction.md). Historical validation totals
and behavior below describe that earlier stage.

Implemented 2026-12-01 from `c08b8ac` (merged #81) for R19/AC28.

Application snapshots copy raw terrain, which omits quarry-owned contents, and retain
fulfilled construction contents. Old permissive claims can leave canonical deeprock in
raw terrain. Admission masks those floor strata through source-chunk claim intersections,
using wrapped row clears in the existing block copy. It adds no block array, snapshot
field, or per-foundation-cell claim lookup. The existing snapshot and preparation byte
ceilings remain unchanged. Whole rotated-box exclusion keeps target occupancy physical;
quarry-covered soil cannot reach surface preparation after successful platform admission.
Other physical readers and restore validation retain their contracts.

Quarry registration advances every touched terrain chunk revision, including air-only
claims. Existing dependency and overlap rechecks reject stale detached work before atomic
publication. An unrelated registration requires no global invalidation. The portable
certificate still requires no per-target structural validation at application.

Fulfillment uses the shared support mask only in its below/four-XY probes. Player,
simulation, and client prediction use the same path. Target identity, occupancy, ownership,
inventory, and write guards retain their existing checks. Eligible independent support
still works; unknown discovery cannot authorize a fill. Existing sites and fulfilled
progress restore without recertification or cancellation. A quarry-dependent legacy site
keeps its pending obligation and resumes when eligible independent support exists.

Focused regressions cover:

- Two occupied quarry supports across a chunk boundary; independent matching, soil,
  reinforced-pair, and natural-rock alternatives; unchanged physical collision and capture
  material views. Client fills perform no ordinary validation or road planning.
- Invalidated extraction discovery, reload, and physical target occupancy independent of
  the support mask. Authority player and simulation fills preserve progress, inventory,
  source materials, and terrain revisions on refusal, with at most five support reads.
- An actual registered grass/dirt foundation rejects application before grass, growth
  timers, terrain revisions, or blueprint publication change. A low off-center platform
  corner registered during detached work makes the old result stale and fresh work fail.
- An air-only cavity claim invalidates prepared work and blocks the whole instance box.
  A distant quarry leaves admission valid and preserves ordinary covered-soil effects.
- Actual application-preview submission receives an authoritative foundation diagnostic,
  retains its adjustable preview, and succeeds after retargeting to an independent platform.
  The preview does not independently validate floors.
- Legacy save/reopen retains fulfilled progress and the pending target, refuses quarry-only
  support, and accepts a subsequent fill using a newly placed independent rock. Restored
  wrapped claims over immutable deeprock cannot supply platform support; the physical floor
  and its immutable protection remain, and an independent control application succeeds.

Focused Debug command passed, 43 tests across the three entry-point suites:

```sh
zig build test-world test-world-service test-app -Dtest-filter='blueprint quarry support' --summary all -j2
```

Ordinary/manual removal retains its physical proof; [outside destructive edits](quarry-outside-removal-support.md)
now also preserve virtual-air support. Internal/interleaved extraction proof, certification,
and simplified/automatic mining remain separate work. No save-format change is introduced.
