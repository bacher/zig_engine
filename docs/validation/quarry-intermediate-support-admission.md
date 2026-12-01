# Quarry internal intermediate-state admission

This report records the implementation before the format-10 cutover on 2026-12-01.
Current certification, client prediction, persistence rules, and replacements for permissive-save fixtures are in
[certified quarry extraction](certified-quarry-extraction.md). Historical validation totals
and behavior below describe that earlier stage.

New registration checks surviving constructed cells inside the candidate and affected earlier
quarries, alongside the material screen and final-empty external check. This preserves their
permitted top-down orders across another admission. The later
[destructive-edit guard](quarry-removal-orders.md) maintains these proofs through block
removals using the same root mask. There is no stored certificate, simplified extraction,
automatic task, or present save-format change.

For each internal root at height Z, `quarry_support.View.checkInternal` preserves that
root, masks every other cell in its own quarry at or above Z, and retains its quarry's lower
cells. Every other quarry, including the new candidate for an earlier root, is air; the outside
world includes completed blueprint targets. Discovery adds the existing per-chunk zone
constructed indexes to the bounded reverse envelope already used by external admission.
It never walks an entire neighboring quarry or all registered zones. Natural geology contributes
no internal roots. Authored ore, limestone, coal and clay retain their actual material
semantics and provenance.

A pallet in quarry A can use a stone floor immediately below A. Designating B over that
stone is refused while the pallet survives, even when B's own contents pass. Once the pallet
is mined, the floor can enter B. An independent route permits admission wherever the
ordinary material rules allow it; a peer that A may remove first is not such a route.

## Why one state per root suffices

While the root survives, top-down removal cannot have removed a lower cell in its own quarry.
Any same-layer peer may already be gone, and every upper layer can be physically empty.
Ordinary support never reads above the root. Extraction phase completion does not restrict
this argument: physical removal permits the next layer while upper phases still occupy
extraction places. Within the root's support reads, every allowed physical state therefore
differs from the checked state only by same-layer candidate peers and retained cells in
other claims.

Same-layer peers in its own quarry can only add routes. Pallet/road floors, earth/sand footprints,
stable platforms, and vertical foundations are below this layer and stay fixed. Plank and
reinforced connectivity gains eligible nodes and filled corners; its direct sources stay
fixed. The validator selects the minimum supported height. Crushed runs and their lower
resets stay fixed, while same-layer peers can add independently supported bridge sides.
They cannot remove an existing bridge or select a worse height instead of a better route.

Other claims may still contain cells at arbitrary lower heights, so the same-layer
argument alone is insufficient. Their retained contents fill cells that were air in the
proof. The ordinary predicates preserve an already established positive support witness
under those additions:

- Footprint membership, required center/adjacent rows, platforms, eligible floors, material
  family links, raw-rock foundations, and bridge-side requirements are positive predicates.
  A successful fixed route remains available and its minimum height cannot increase.
- Ore, limestone and coal are single-block foundation resets even when placed without
  support; clay participates in platforms. Literal stone still requires the ordinary full
  platform for direct wood/mineral support. Nothing is reinterpreted as crushed stone.
- The crushed six-cell limit needs an extra argument. A long run that already passes has
  a foundation/platform reset or independent bridge among its first six cells. Those
  positive witnesses persist. If a short run grows because air below it is filled, ordinary
  support in the original short run must have reached a foundation/platform or independent
  bridge before that air gap: direct crushed support only follows lower crushed cells and
  cannot terminate successfully at air or an incompatible material. That reset lies within
  the original run of at most six cells. The long-run bridge fallback examines it after
  the extension. Both bridge orientations and the direct route retain minimum-height
  selection, so the new column cannot suppress the old supported route.

This uses the actual material predicates; it does not assume the restored cells are legal
new placements. Support recursion descends in Z, and horizontal searches use direct lower
sources, so unsupported same-level cycles supply no witness. Every retained witness stays
in the original root's fixed support window. Unknown or clipped alternatives cannot defeat
a known route; when no complete route is established the normal validator refuses or defers.

Consequently a successful root proof survives every mixture of other-quarry removals and
same-layer own-quarry removals at the admission snapshot. For an earlier root, retained
candidate cells are also additions to this same positive witness. Independently supported external
terrain remains available, including a pallet's stone floor just below the box. Later
mutations of those supports are outside this admission-only result.

## Bounds and refusal

Internal passes share the existing 1,024 dependency-chunk, 16,777,216 read, and configured
selection-cell root ceilings with external comparisons and all cold retries. Each pass
has a fresh cache capped at 8,192 entries. Root enforcement now occurs at each validator
pass, so baselines and repeated cold prefixes consume the same cumulative allowance.
No production removal schedule is enumerated. Natural-only source collections add no
candidate internal work or second source-volume scan. Without nearby constructed roots,
natural terrain still adds zero validator passes.

Every physical support read first retains its canonical chunk, including retained lower
cells in an earlier quarry beyond discovery. An exhausted chunk allowance refuses before
issuing a cold read; repeated reads and retries reuse the command's unique dependency set.

Refusal precedes queued soil initialization, ownership transfer, claims, inventory and
durable revisions. Actual unsupported roots return `would_remove_support`; clipped
searches or exhausted proof ceilings return `support_unproven`; unresolved/failed reads
retain the existing defer/data result. At the shared proof boundary, a rejected validator
outcome with incomplete evidence becomes a missing-data or clipped-search result even when
ordinary material diagnostics hide that evidence. True missing reads take priority over
clipping. A known supported route still passes despite incomplete unused alternatives;
an incomplete baseline cannot establish a pre-existing defect. The UI explains that an allowed removal can
leave a construction unsupported, covering intermediate and final-empty failures.

Existing internal roots require the same positive proof as candidate roots. A prior edit
in a build without destructive-edit maintenance may already have invalidated an
intermediate state. A nearby selection may then be conservatively refused when the bounded
proof fails or is inconclusive. Admission does not repair, migrate, or recertify existing data.

Current-format restoration does not reapply admission. Manual extraction now uses the
destructive-edit guard alongside ordinary checks. When certification activates, the required save version will increase
and older worlds will receive the normal version error. No migration, old-zone
recertification, or legacy manual mode is required. Save/reopen within the new format must
preserve accepted extraction and delivery phases.

## Validation

The small oracle enumerates every top-down physical removal order in up to three independent
claims and rechecks every surviving constructed root in every claim with a fresh ordinary
validator. It compares that result with the one-state admission proof for 14 actual
material families, lower candidate foundations, natural geology, an internal pallet on
external stone, a same-layer plank bridge after upper physical removal, a tempting bridge
side in another claim, and a neighboring claim that extends a crushed column beyond six
cells while an independent bridge remains. The three-claim fixture requires 30 independent
orders and uses each claim's actual ID. Enumeration exists only in tests.

Neighboring-root cases cover the pallet until mined, an older root's retained lower cells,
eight orders through an older same-layer bridge and upper layer, and twelve orders combining
three claims with a tempting crushed bridge and an independent alternative.
Public authority tests cover warm/cold pallet refusal, replay and unchanged durable cells,
claims and inventory, successful admission after mining, fourteen actual material families,
wrapped plank/reinforced alternatives, a completed outside blueprint route, independent
crushed bridges, and the shared read/root/dependency ceilings across an older root's cold retry.
A cold authority regression puts claimed air at Z=63 below a surviving plank at Z=64.
When discovery exhausts the chunk allowance, no lower read is queued. One spare chunk is
retained once across two data waits and the successful completion.
With thirty pallets in one existing quarry, a nearby one-cell natural candidate checks only
one root with two reads and eighteen dependency chunks; moving the candidate one cell beyond
that root's radius checks zero roots with zero reads and twelve dependency chunks, even
though discovery still visits its chunk.

Authority coverage also checks completed outside blueprint support, refusal before queued
soil work and revisions, cold persisted internal provenance, shared read/root/dependency
ceilings over retries, and an inconclusive route beyond the ordinary support radius.
Shared-boundary regressions cover candidate, earlier-zone and external roots with hidden
missing/clipped platform alternatives, including
missing-data priority when both occur, and a 32-step alternating crushed bridge whose
incompatible plank floor previously hid the clipped route. A nearby complete bridge route
still succeeds. An authority regression refuses an incomplete baseline before transfer.
The existing 2,048-cell natural-source work-counter fixture still performs zero root passes
and zero support reads; its independently supported outside-pallet case still uses one
root pass and two reads, with 18 dependency IDs and one generated source chunk in both.

Focused commands:

```sh
zig build test-world-service -Dtest-filter='quarry intermediate' --summary all -j2
zig build test-world-service -Dtest-filter='quarry neighboring' --summary all -j2
zig build test-world-service -Dtest-filter='quarry' --summary all -j2
zig build test-world-service -Dtest-filter='extraction' --summary all -j2
```
