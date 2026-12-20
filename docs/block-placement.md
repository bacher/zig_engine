# Block placement and timed soil changes

The client and `WorldDataService` use the same structural validator. The client previews an
edit against received blocks; the service checks it again against authoritative contents
within the same fixed support window. Missing
client data produces `missing_data`, never an assumption that the missing cells are air.

## Materials and mining

| Material | Origin and behavior |
| --- | --- |
| Natural stone (`stone`) | Generated rock; cannot be placed. Mining yields `crushed_stone`. |
| Crushed stone | Placeable masonry; cannot become natural stone. |
| Bare soil (`dirt`) | The soil placement/mining item. Needs at least six supports in its 3×3 footprint, including the center, with any gaps along one outer edge. Supplies soil support immediately. |
| Grass-covered soil (`grass`) | Surface cover on the same structural soil material, never a separate placeable item. Mining yields `dirt`. |
| Tree trunk | Vertically supported wood. |
| Planks | Wood with limited horizontal support propagation. |
| Rebar and reinforced concrete | Share horizontal support and the mineral height group. |
| Plain concrete | Shares the mineral height count with reinforced concrete, spans one horizontal step from a directly supported plain concrete block, and yields one plain concrete block when mined. Blueprint targets use plain concrete. |
| Cement | Colliding package that needs a real floor and protects it from removal or incompatible replacement. Mining recovers one cement block. Warehouses can store it. |
| Solid country road | Ordinary cube; requires solid support directly below. |
| Adaptive country road | Custom cell (255); full-cube collision until a supported 4–12-section run forms a slope. |
| Toolbox | Red metal case with a lid, latches and a handle. It collides as a full cube and supplies no structural support. Mining returns one toolbox, and matching warehouses can store it. Ordinary placement and blueprint fulfillment require an eligible real floor directly below. |
| Pallet | Walk-through, approximately 0.2 blocks high; needs an eligible real block directly below, cannot support construction or another pallet. Recoverable, but excluded from blueprint capture. |
| Sand | Placeable/minable; retains a filled 3×3 footprint, has no soil timers, and fills soil/sand footprints without providing construction support. |
| Leaves | Opaque colliding foliage; removable without an item, with no structural support or decay. |
| Ore, limestone, coal | Provide natural-rock support before mining and after placement. Mining yields one same-type item. |
| Clay | Provides soil-platform support without grass timers before mining and after placement. Mining yields one clay item. |
| Deeprock | Immutable seeded bottom formation; one exposed top supplies a direct stable foundation. |

Water and standalone snow may be placed above sand, air, or other materials. They require
no structural support and cannot supply earth/sand footprints or stable platforms. Construction materials and unformed adaptive roads have full-cube collision;
formed roads follow their inclined surfaces. See [country roads](country-roads.md).

`BlockType.miningPolicy()` is the shared explicit allowlist used by prediction and authority:
forbidden, remove without an item, or yield a configured inventory item. New unconfigured
resources default to forbidden mining. `mined_type` is optional even on success; clearing
leaves keeps an empty player slot empty. An occupied slot still rejects all player mining.
Deeprock has an independent mutation guard covering all direct and indirect writes.

### Placed raw resources

Metal ore, limestone, clay, and coal can be carried, placed, and transferred through a
matching warehouse. Placement takes one second and consumes the carried item. The actual
block type, appearance, stored identity, and subsequent mining yield remain the raw material.
Structural behavior follows that actual material throughout the cycle. Ore, limestone,
and coal retain their natural-rock foundation semantics; clay retains its soil-platform
support without grass timers. Mining and re-placement preserve these material rules.
Ordinary constructed provenance continues to be recorded for placed blocks.

These rules permit placing all four raw materials without support underneath, including
in mid-air. Ore, limestone, and coal also start a fresh wood/mineral height budget for
construction above them. Inserting another such raw-rock block can restart that budget
again, so the 12-level wood and 20-level mineral limits do not cap the total height of
an alternating raw-rock/construction column. This is permitted by the current R22 material
rules. Clay retains its full-platform requirements for supporting wood/mineral construction
and does not provide the same single-block height reset.

Blueprint capture still rejects all four raw types.
Extraction timing always uses the actual raw source: metal ore 6 seconds, limestone 4.5,
clay 1.5, and coal 3, including after placement. The shared NPC duration is three times the
player duration; automatic quarry jobs use this same source-material timing.

### Pallets and packed warehouse cargo

A loose pallet needs a direct floor from `canSupportPallet()`: natural rock, soil with or
without grass, clay, crushed stone, trunk, planks, rebar/concrete or solid country-road blocks.
Adaptive roads, water, sand, snow, leaves, air, pallets, toolboxes and cement cannot support it. Eligible fulfilled construction
targets count as real floor; miniatures and packed cargo do not. Ordinary dependency checks
protect that floor while a pallet survives, including after warehouse unregister. Pallets
supply no structural support, so pallet-on-pallet placement is rejected.

A toolbox uses the same eligible direct floor and protects it from removal or an incompatible
replacement. Toolboxes cannot rest on air or another toolbox. They provide no road, ordinary
construction or blueprint-fulfillment support. Planks above a toolbox may still be placed or
fulfilled when already-real lateral planks independently satisfy that path's support rules.
Toolboxes collide as full cubes and share the same red case artwork in hand, terrain and
warehouse goods.

Cement uses the same floor requirement and protection, including when placed from the
carried slot away from a warehouse. It cannot stack or supply structural support, and
its recoverable block can be carried or transferred to a matching warehouse. Plain
concrete can also be stored in a matching warehouse.

Registered warehouses protect member pallets and their reserved air against ordinary edits
and future construction targets. Empty clearance halos may share a one-cell aisle. Registration
and mutation guards use the same compatibility policy; unregister releases only that owner's
claims. A construction can coexist with a warehouse in its empty cavity and later hand back
only its own targets, preserving the warehouse and its support.

Packed stock has full-cell movement collision and targeting regardless of visual shape, but
is absent from support and blueprint-capture material views. Warehouse transfers change stock
and inventory, not terrain cells. See the [warehouse spec](../specs/features/warehouses.md)
for material eligibility, fast interaction, capacity and lifecycle rules.

### Quarry support for new ordinary placement

New ordinary outside placements, including loose pallets, toolboxes and cement, treat every designated quarry
volume as air for structural support while its physical blocks remain. Player and observer
tools, client prediction, and authoritative service submissions share this rule. A legal
independent support route still permits placement. Occupancy, collision, targeting, visual
chunk composition, and cargo accounting retain physical reads.

Support probes use chunk claim indexes within the same 28-cell window. Unknown support or
incomplete near discovery cannot confirm placement. Previously saved permissive zones retain
their claims, contents, and ordinary manual mining; new ordinary placements and warehouse
registrations after load use the same support view. Blueprint applications also require
their complete stable bottom platforms outside all quarry claims, including legacy floor
claims. Blueprint fills apply that mask to their five support neighbors, while keeping target
occupancy physical. Existing sites keep progress and can resume with eligible independent
support. Outside destructive-edit proof maintenance remains separate work. See the
[quarry specification](../specs/features/resource-extraction-zones.md#implemented-support-for-new-ordinary-placements).

### Blueprint normalization

The [blueprint specification](../specs/features/blueprints.md) describes capture and
construction behavior. Captured materials are normalized into supported
construction materials, then the completed design is certified under the ordinary rules in this
document, with assumed stable platforms beneath its globally lowest occupied cells. Source blocks
outside the box supply no support. Normalization changes only the saved design, not source terrain
or general construction rules.

Natural stone and crushed stone are **not structurally interchangeable**. Natural stone
provides direct wood/mineral support through a full stable platform; crushed stone also
has mineral/column/bridge limits and does not
directly support rebar/concrete outside the existing platform and lateral-support routes.
Blueprint validation must examine the converted arrangement. The feature spec defines the
material allowlist and initial conversions in [R19](../specs/features/blueprints.md#full-validation-and-portability),
the narrowly gated reinforced-support fallback and height diagnostics in
[R47/R49/Q21](../specs/features/blueprints.md#conditional-concrete-support-conversion), and
selection/definition limits in [R54/Q25](../specs/features/blueprints.md#horizontal-size-and-wrapped-target-uniqueness).

### Blueprint fulfillment

Full designs are validated at creation and composed with the destination at application.
Subsequent blueprint-directed structural approval must inspect no more than the real block
directly below and four immediate XY neighbors, treating every quarry volume as air for support.
To fulfill a toolbox target, use one toolbox and an eligible real floor directly below it.
The toolbox's proof uses only that one cell. For other targets, an eligible real block
below passes the cheap rule. Where the cell below is known to supply no support, an
eligible real XY neighbor is required. This deliberately permits temporarily
unsupported intermediate states without repeating ordinary height/span or dependent searches.

For targets that can use lateral support, an eligible real XY neighbor is a matching logical
material, either reinforced type for a rebar or reinforced-concrete target, or natural rock for a
crushed-stone target. Reuse the ordinary `isNaturalRock()` family: stone, metal_ore,
limestone, coal, and deeprock; clay is not in that family. This directed support exception
matches ordinary crushed-bridge routes and prevents a legal foundation removal from
stranding a crushed miniature between real stone sides. It uses the same four XY reads,
adds no recursive validation, and does not change the target's required inventory material.
Bare and grassy soil share the same blueprint resource identity; capture normalizes grass to bare soil.
Miniatures never count as real support. Filling a target and completing the last target require
no full-design scan; the detailed structural/performance contract is in
[R27–R32 and R51](../specs/features/blueprints.md#assembly-and-completion).

Application handles soil covering once, before construction starts. For every new miniature,
it turns real grass immediately below into bare soil and cancels any grass-growth timer
there. This includes elevated targets over internal cavities, not just the design's bottom
layer. Empty blueprint cells and the frame do not cover soil. Clearing cover preserves
structural support. These terrain updates and publication of the instance commit atomically.

A fill changes only its simulation-owned target and progress, plus the associated inventory.
It may read the block below for support, but never changes that block or its timers.
Pending targets count as cover for ordinary terrain grass. Physical cover uses the composed
view, so a fulfilled simulation-owned block also prevents growth below it. Soil targets
remain bare with no timers while building or materializing, including transferred portions.
After the whole site completes, world-data initializes exposed target soil using completion
time plus the ordinary grass delay. This grass rule grants miniatures no collision or
structural support.

Blueprint fills queue coalesced adaptive-road work by chunk. Road shapes may update after
a short delay. Formation/reversion preserve structural capabilities, so shape-only updates
need no completed-world target/dependent validation or queries above the road. Planning still
checks the road pattern and section support, preserving ownership and immutable-write guards.
Saving persists unfinished road obligations without waiting for the queue to drain. Road
planning does not run inside the five-neighbor structural approval path.

### Blueprint extraction view

Extraction remains forbidden throughout an unfinished blueprint's box, including preexisting
blocks in nontarget cells. Outside all such boxes, the general extraction check sees
pending miniature targets as if they were completed blocks. It uses the same ordinary
support rules and fixed windows, with all affected planned cells included as constructions.
Checking only real construction metadata would miss an instance whose blocks are still
miniatures.

There is no extra foundation lock. Actual full 3×3×3 platforms are an application requirement;
later ordinary extraction may remove their cells when the completed logical arrangement
still has valid support. Collision, mining/item transfers, and cheap blueprint fulfillment
use real terrain; miniatures cannot be mined and never count as real support for filling
another target. Replacing a miniature with its required real block leaves the completed
logical view unchanged, so that operation needs no dependent revalidation.

Application reuses the current compiler's portable certificate and verifies physical target
emptiness, immutability, overlap and real bottom platforms. Existing valid real/planned cells
retain their support witnesses under a finite batch of empty-cell additions, so application
performs no structural target searches or old-dependent scan. Its versioned chunk input covers
the rotated box expanded by one cell horizontally and three cells downward, with no upward
extension; whole box chunks remain publication sources through cavities. The spec gives the
[certificate proof](../specs/features/blueprints.md#portable-certificate-admission) and
[batch argument](../specs/features/blueprints.md#monotone-batch-admission). An ordinary placement first
validates its new target against physical terrain,
then validates that target in the completed logical view. Physical approval ensures miniatures
supply no real support; completed approval establishes the new block's completed-world
validity. Both views include the proposed placement. Insertion preserves already-valid
constructions by the additive contract below, so ordinary placements collect no dependent
candidates and perform no dependent revalidation. Removals still discover and check real and
planned dependents using the actual support predicates of every world material, including
types excluded from capture. Water/snow have no support dependencies. [R39/R40](../specs/features/blueprints.md#assembly-and-completion)
record composition examples, and the [constraints](../specs/features/blueprints.md#constraints)
define cache separation and safe approval reuse. These checks add no work to blueprint fulfillment.

Ordinary edits far from pending targets reuse one physical-world validation. Target identity
and active-box extraction guards run first, followed by shared physical preflight for
immutable cells, unknown target data, occupancy and mining policy. Refused edits return
before the locality query or structural allocations. Successful preflight carries the
resolved edit into either structural path without repeating its physical reads. Then
inspect pending-target occupancy in the chunks
intersecting the edit's inclusive ±28-cell cube: at most 27 chunk-index lookups, without
scanning target lists or sites. Every structural read is bounded by this edit cube, including
reads made while checking dependents; dependent roots only intersect that bound. When all
these chunks have no pending targets, physical and completed reads coincide throughout the
check, so removals also reuse ordinary real-dependent validation. A target anywhere in an
intersecting chunk conservatively retains completed-world validation. Wrapped X and finite
Y/Z bounds use the same chunk window as construction collection; custom readers with a
different topology retain the completed path. Empty active-box cavities remain protected.

### Blueprint world-mutation invariant

Every gameplay world modification must preserve ordinary structural validity of affected
real and planned constructions in the resulting logical world where all pending targets
are completed. This applies to player/NPC actions, blueprint application, simulation,
timers, debug/service commands, batch edits, and indirect side effects. A modification that
would invalidate that resulting arrangement must not commit. Preserve ordinary
generated-terrain exemptions and bounded affected-region checks; this does not require
scanning the whole world or repeating validation for a proven logical no-op.

Unfinished construction may temporarily violate ordinary physical construction rules both
internally and in its surroundings. This includes partially built structures and already
completed buildings affected by the unfinished work. Finishing one blueprint removes its
own frame and restrictions; it does not promise ordinary physical validity while nearby
targets from other sites remain pending.

Each fulfillment replaces one planned type with an equivalent real type, leaving the
completed logical arrangement unchanged. Once a constructed cell's ordinary
support window contains no pending target from any active site, physical and completed
reads coincide and its ordinary physical validity follows. The current window is an
inclusive cube of ±28 cells on each axis, using shortest wrapped-X displacement; recursive
support checks do not move its center. For a whole completed building, the sufficient
condition applies around every constructed cell, not just its origin or former box center.

Eventual physical validity is a consequence of the mutation admission invariant. It adds no
completion check, repair operation, per-fill search for neighboring sites, or persistent
stability flag. A new nearby site may introduce temporary physical invalidity again while
preserving the completed logical arrangement. [R50/Q22](../specs/features/blueprints.md#world-mutation-invariant-and-eventual-physical-validity)
record the invariant and examples. Future cancellation and its effects on remaining or surrounding
structures are excluded from this contract and require separate design.

### Blueprint global completion order

All active sites must remain structurally completable in some shared order. Placements may
interleave sites: after a legal removal below plank target A, A may rely on a neighboring
site's plank target B being filled first. Cross-site dependencies are accepted. Independent
completion of each site is deferred as a potential improvement. This is a structural guarantee;
materials, data, access, and scheduling are separate conditions. The spec contains the
[completion-order argument](../specs/features/blueprints.md#global-completion-order-argument)
and the preferred deferred [per-instance-reader alternative](../specs/features/blueprints.md#deferred-preferred-alternative-per-instance-logical-readers)
to a support-component graph. The current guarantee adds no runtime graph, reachability scan,
or final validation pass; the five-neighbor bound remains.

## Stable platforms

A stable platform is a completely filled 3x3x3 cube immediately below a candidate block.
The cube covers x/y offsets -1 through +1 and z offsets -1 through -3. The candidate must
be directly above the center of the cube's top layer. Every cell must contain bare or grassy soil,
natural or crushed stone, rebar, plain concrete, or reinforced concrete. Mixtures are allowed;
ore, limestone, coal, clay, and deeprock also qualify; wood, water, sand, snow, foliage, and air do not qualify.

A single exposed deeprock cell is also a direct foundation, without requiring a surrounding platform. A stable platform supplies a foundation and resets height counters. It can be constructed;
it does not require natural stone underneath it. Repeatedly building a new platform to
restart the counters is an intentional building compromise. This also resets the counted
crushed-stone run at the platform, rather than counting through it.

## Local support and height

Soil needs a qualifying block directly below it and at least five more in the surrounding
3×3 footprint. All gaps must lie in the same outer row or outer column. A qualifying cell
can separate gaps along that edge. Sand needs all nine qualifying blocks in the same layer.

Bare or grassy soil, stone, geological resources, rebar/concrete, trunks, planks, and sand
can fill footprint cells. Water, standalone snow, foliage, and air cannot. Sand remains
nonstructural despite filling a footprint. Removal must preserve the footprint of each
affected constructed soil or sand block. Generated terrain is exempt from building
validation; natural cliffs and hills remain mineable.

Bare and grassy soil have identical structural capabilities: they fill footprints, stable
platforms, and road foundations. Additional soil layers can be placed immediately. Grass
clearing and growth change only cover and cannot weaken or strengthen an existing structure.

Trunks and planks can rest on structural materials. Crushed stone can rest on crushed
stone. Rebar, reinforced concrete and plain concrete can rest on one another. A stable platform is
an additional valid foundation for all these materials. Literal natural `stone`, soil
and clay provide direct support only through the centered full 3x3x3 stable platform.
Stone remains a qualifying platform material, and mixtures are allowed. Ore, limestone,
coal and deeprock retain their single-block natural-foundation shortcut. Wood retains
its existing direct support on mineral construction.
An incompatible occupied block underneath supplies no direct support; an independently
valid lateral route can still support the target.

### Independent support routes

Downward-support eligibility is distinct from occupancy.
Failure of the direct route does not veto another support route already permitted for the
material. In particular, laterally supported planks may have bare or grassy soil directly
below without requiring that earth to form a stable platform. The same independent-route
principle applies to materials with their own lateral support mechanisms; it grants no new
lateral mechanism to trunks, soil, sand, or roads.

Keep the actual block below in the reader and test the alternative route, rather than
globally reporting that cell as air. Preserve footprint, span, height, crushed-column, and
bridge-side restrictions. Unknown cells remain unknown. A valid lateral route accepts the
block without treating the unsuitable below material as its foundation; absence of any
valid route still rejects it. This changes general construction validation, including
ordinary placement/removal and blueprint certification/composed admission, not just the
blueprint shortcut.

| Construction group | Maximum height | Horizontal reach from a vertically supported block |
| --- | --- | --- |
| Trunks and planks | 12 levels | Planks: 2 steps; trunks: none |
| Crushed stone, rebar, reinforced concrete, plain concrete | 20 levels | Rebar/reinforced concrete: 4 steps. Plain concrete: 1 step. |
| Crushed stone alone | At most 6 consecutive cells before a foundation or independently supported bridge | One-cell bridge exception below |
| Natural stone | Unrestricted | Generated terrain |

Wood starts a fresh 12-level count above an eligible non-wood foundation. Rebar, reinforced
concrete and plain concrete
inherit the shared mineral counter across material changes. Vertical moves increment the
relevant counter; horizontal moves inherit it. Air does not reset height: an overhang must
inherit a valid foundation through its horizontal supports. When several routes exist, a
valid route within the span limit can support the block. Choose the minimum supported
height across the direct route and all eligible lateral routes, including both crushed-bridge
orientations; adding another route cannot replace a better existing route.

Horizontal transmission stays in the same z layer. Planks transmit to planks, plain concrete
to plain concrete, and rebar and reinforced concrete to either reinforced material. A reinforced
slab can span four steps from a directly supported block bearing on a plain concrete wall.
Face-neighbor steps cost one. A
diagonal also costs one, but both intermediate face-neighbor cells must fill the corner
with that family. A face-connected two-step route can still work when only one intermediate
cell is present; it does not receive the diagonal discount.

This gives a 5x5 plank platform or a 9x9 reinforced platform on a central support. A span
with two vertically supported endpoints can contain 4 unsupported plank cells (6 cells
including endpoints), or 8 unsupported reinforced cells (10 including endpoints).

Crushed stone can fill one unsupported cell between two opposite horizontal stone
neighbors. Both neighbors must have direct vertical support; another unsupported bridge
cell cannot act as one of these sides. This exception does not permit an unlimited stone
bridge. Multi-cell gaps need temporary supports, which are a separate future feature.

Natural-rock bridge sides retain their separate immediate-below support predicate;
the platform-only direct-stone rule does not require a full cube beneath each side.
Such a cube would also fill the cell below the middle gap. Roads keep their immediate-below
predicate, and blueprint fulfillment keeps its five-neighbor path.

An independently supported bridge stops the downward six-cell run count, including when
crushed stone is subsequently placed below it. Seven vertically adjacent crushed cells are
therefore legal if a suitable bridge or foundation interrupts that count. A narrow seven-cell
column with no such support still rejects. This is independent of the mineral-height proof:
a bridge does not itself reset the 20-level counter, which inherits the best eligible route.
The bridge-side predicate and the one-cell gap limit remain unchanged.

### Additive validity

With unchanged source data apart from the insertion, adding a block into an empty cell preserves
the support witnesses of every previously valid constructed cell, including cells on the
same level and below the insertion. Each cell retains its own fixed support window. Direct
and lateral routes remain available, platform/footprint occupancy can only improve, and
newly available routes cannot increase the minimum height. The bridge run reset preserves the independent support
of a crushed bridge when a lower column grows into it.

Same-level connections can only gain eligible routes; lower cells do not read upwards,
so their support data is unchanged. This guarantee preserves already-valid cells and does
not repair any construction that was invalid before the insertion.

Formation and reversion of adaptive roads also preserve these support witnesses: structural
rules use the road material, independently of its shape. A road above a slope receives the
same support as above an unformed adaptive block. Other material-support families stay as
specified above. Shape changes still update collision/render geometry and preserve road
ownership, immutable writes, and instance progress.

The property does not validate the new block or permit occupied-cell replacement. Removals
and material replacements retain their normal checks. Blueprint fulfillment can place
temporarily unsupported new cells and keeps its existing five-neighbor rule. Ordinary
insertions validate only their new target, retaining both physical/completed checks when
sites exist. Removals retain dependent checks. Application uses the finite-batch witness
argument and target-only read envelope [described above](#blueprint-extraction-view), with
its existing version barriers and publication guards. The original
[additive-validity feature](../specs/features/monotone-block-additions.md) left Apply unchanged;
the target-only follow-up applies that rule property to admission.

## Fixed support window

The new block's structural support check has a fixed inclusive read envelope centered on
that block: `abs(dx) <= 28`, `abs(dy) <= 28`, and `-28 <= dz <= 0` (Z is vertical).
The horizontal limit uses Chebyshev distance, so an offset `(28, 28)` is inside it. This is
an invariant for current and future support rules, including platform corners and diagonal
intermediate cells. The check needs no cells above its root. Searches do not recenter on
intermediate supports: stacked overhangs accumulate horizontal displacement across floors.
Stable platforms reset height counters, but do not reset the window.

This envelope describes structural approval of the new target. It does not bound whole-chunk
loading/copying, diagnostics, soil state bookkeeping, road discovery, or the removal-dependent
checks below. Those are separate from the new target's support proof.

Each revalidated dependent also keeps a 28-cell cube centered on itself. Its support must
be proved within the intersection of that cube and the edit's cube. Validation accepts any
known legal route in these bounds. It never queries cells outside them or treats those
cells as air. If remaining support cannot be proved without looking outside, the edit is
rejected conservatively, even when a farther alternative foundation actually exists.

The window uses block coordinates, independently of chunk boundaries, with shortest x
displacements across the wrapped seam. Translating the same construction and its foundation
does not change the result, provided the translated construction fits the finite y/z world
bounds. Loading extra chunks cannot extend a legal support route or change the decision.

With 32-cell chunks, a target within four cells of the player's cell on each axis has its
whole window inside the player's loaded 3x3x3 chunk neighborhood. This assumes those chunks
have arrived; missing cells inside the window still produce `missing_data`. Camera reach
measures the edited cube as described below. At an exact cell boundary, nearest-vertex
reach can include a cube whose lower cell coordinate is five indices away, so its support
window may extend beyond that loaded neighborhood. Edits still require every cell used
by their support checks to have arrived.

## Camera reach

Reach is inclusive: at least one of the edited cube's eight vertices must be within
four metres of the camera.

Both modes first find the first occupied cube under the crosshair. Removing measures that
cube; putting measures the face-adjacent candidate cube. The hit face itself is not subject
to the four-metre check. Ray traversal is bounded by four metres plus one cube diagonal,
which includes every potentially reachable candidate. Unknown chunks
still stop the ray. Cube distances use the nearest wrapped x copy.

Highlighting and actual keyboard/mouse edits call the same targeting function and
nearest-vertex reach check in player and spectator control. The world service checks
occupancy and building rules; it has no camera state and does not independently check reach.

Removing a reachable cube and aiming at a block directly behind it allows placement into
the same slot without moving: removal and placement measure the same cube. Replacement
still requires a face-adjacent target, received support data, valid construction, and no
player overlap. An isolated removed cube is not remembered as an empty-air target.

## Edits and diagnostics

Validation evaluates hypothetical contents before mutation. Empty-cell placements check
the new target and preserve existing validity by monotonicity, without collecting or checking
dependents. Removals revalidate potentially affected constructions, including changes to
platform cubes away from a vertical support column, and reject atomically if required
support would be lost. Occupied-cell replacement still requires removal followed by placement.
An unsuitable new block below a valid overhang cannot suppress its independent lateral support.
Natural terrain cells are not themselves revalidated as constructions.

Operation results carry status, an optional mined material, and an optional failure:
reason, underlying cause, affected cell, measured value, limit, and up to 32 involved cell
coordinates with an explicit truncation flag. The client retains the latest preview/result.
In putting mode, while aiming at a face with a reachable adjacent candidate, an opaque cyan cube outline previews an allowed
placement; an opaque red outline marks a rejected placement. Both match the green removal
target's three-pixel width and opacity. Translucent orange outlines show the affected
construction and involved cells, including empty spaces that need support. Putting mode
hides green focus edges. Missing cells beyond finite world edges retain
their signed positions, while x coordinates wrap across the seam. Diagnostics show at most
32 involved cells plus the affected cell and candidate; truncation is reported in the error text.

Hints reuse the focus outline's procedural edges and instance buffer. They retain all twelve
edges. Occupied diagnostic cells correct the depth of camera-facing edges to preserve full
stroke width over their own tilted surfaces; rear edges and empty/unknown hints retain their
actual edge depth. Visible strokes use alpha blending; strokes hidden behind
scene geometry use 30% of that opacity, so buried support remains identifiable. Neither
pass writes scene depth. Diagnostics use two instanced draws, with all hidden strokes before
all visible strokes and one upload of the active cell records. There is no solid ghost mesh.

`World.previewOperation` checks hypothetical placement without changing blocks, pending
commands, or the latest actual edit result. Its result is cached by target, selected material,
and the contents/availability of chunks intersecting the 28-cell support window (at most
27 distinct chunks). Each update compares their local validation stamps; this allocates
nothing and runs no support searches. Missing chunks also participate, so their arrival
invalidates a missing-data result. Accepted snapshots, eviction, and optimistic block
changes within the window invalidate it; changes outside it preserve the cached result.
Quarry claim publication and extraction-source invalidation or replacement also invalidate
the affected window. Local stamps are independent of authoritative revisions, so same-revision snapshots and
eviction/reload between updates cannot retain stale previews. Rejected stale snapshots and
no-op edits preserve the cache. Invalidation is conservative at chunk granularity.
Changing the target or material still runs full synchronous validation; actual edits always
validate independently of preview caching. Player overlap is checked every frame, including
the frozen player while spectating. Removing mode only targets and highlights the focused
block: it does not
call placement validation. Switching modes clears cached previews and hints. Losing focus,
reaching empty air, or losing targeting data also clears the hints.
The zgui overlay shows the current rejection reason, underlying cause, measured/required
values, and diagnostic truncation in small orange text at the bottom centre, below the aim
point. Its dark background is translucent and rounded. Allowed placement, lost targeting,
lost focus, and switching to removing mode immediately clear this hint.

Actual edit failures, including player overlap and authoritative service rejections, show
medium red text with a dark 1.5px outline at the top centre, with no background, for four
seconds. The outline follows the text's wrapping and DPI scale. A new failure
replaces the previous message and restarts its timer. Successful edits and preview changes
do not erase this feedback; both messages can appear together. Text wraps to the viewport
width and follows the existing zgui DPI scale. These gameplay diagnostics no longer print
to the console; other debug output is unchanged.

`support_search_limit` reports the 28-cell limit and an attempted cell outside the window.
For a dependent edit rejection it appears as the underlying cause of `would_remove_support`
or `would_invalidate_structure`. This distinguishes an unproved remaining foundation from
a definite height or span violation.

The implementation visits construction indices only in chunks intersecting the edit window
(at most 27 chunk IDs), filters cells to the window, and sorts them in target-relative z/y/x
order for deterministic diagnostics. Conservative downward support envelopes skip unrelated
cells. Soil depends
only on its immediate 3x3 footprint; wood and mineral envelopes include horizontal routes
at each lower level and off-center platform cells. Missing data within an affected envelope
still blocks client approval; incomplete constructions outside it do not veto edits. Grass events
do not run structural validation because bare and grassy soil have the same support properties.
Support states and memoization exist only during validation; no support graph or dependency
information is added to stored chunk metadata. A dependency index could be a separate future
optimization, but is not required for correctness.

Within one edit, each cached evaluation records a bounding box of all consulted cells,
including nested reads, absent neighbors, platform corners, and diagonal intermediates.
A successful result can be reused for another dependent only if the search had no missing
or out-of-window reads and the entire box fits the new dependent's window. Rejected and
incomplete results remain scoped to their original root. This preserves the window and
lowest-height rules while avoiding repeated overlapping searches during synchronous previews.

## Simulation time and transformations

The [construction soil model](../specs/features/construction-state-ownership.md#q6--soil-and-compact-physical-state)
uses one structural soil material with optional grass cover. There is no loose/compacted
state, manual compaction action, or compaction timer. The old `packed_dirt` numeric slot is
reserved; the format/ruleset gate rejects saves from the earlier model.

Simulation time uses 60 ticks per second. The application advances it from frame elapsed
time; the service processes monotonic `advanceTo` requests in the same queue as edits.
Stopping game-time advancement pauses deadlines. Subscription eviction has no effect.

- Placing exposed bare soil schedules grass 30 minutes later. Covered soil receives no timer.
- Covering soil clears grass to bare soil and cancels its pending surface timer.
- Applying a blueprint performs these covering updates below every new miniature, including elevated targets. Filling a miniature performs no covering writes to neighboring soil.
- Exposing bare soil schedules grass 30 minutes after exposure. Growth requires physical air in the composed view and no pending target directly above. Blueprint-empty cells and the frame alone do not block growth. Unknown dependencies defer growth with the original deadline.
- Site targets stay bare with no grass timers through building and materialization. Growth initialization starts only when the whole site completes, with deadlines measured from completion rather than fulfillment. World-data retains unfinished initialization and its original completion time across saves/restarts.
- Late initialization rechecks cell identity, cover, and newer edit/timer state. It cannot recreate removed soil or replace a newer exposure deadline.
- Generated soil uses bare soil internally and climate grass cover on exposed surfaces immediately. Generation schedules no transformations, regardless of when a chunk is discovered.
- The saved `grass` state renders green in temperate/desert columns, yellow in steppe, and snowy on top in frozen columns. Bare soil retains its ordinary appearance until cover grows.
- Grass may grow underground. Light and sky access are not checked.

Each chunk has sparse, independently owned metadata for constructed indices and a sorted
array of pending grass deadlines. Each event stores a cell index, kind, and deadline tick;
block cells carry no timestamps. A cell has at most one pending event. Removing/replacing
it cancels its event, and a new placement receives a fresh deadline.

Time processing examines a sorted due prefix and applies one terminal grass transition per
event. Unknown exposure retains the original deadline. Type changes advance chunk and surface
revisions and reach both block and surface subscribers in complete update packages.

Pending grass deadlines and unfinished completion initialization persist with the world's
simulation tick and construction metadata. See [persistence](persistence.md).

## Tools and validation

In observer mode, keys 1–9 select soil, crushed stone, trunk, planks, rebar, reinforced
concrete, solid country road, adaptive country road and pallets. Press 0 for cement or
minus for plain concrete.
In spectator control, Tab toggles removing (the initial mode) and putting. The spectator
keeps its edit mode across control changes. In player control, Tab opens hand crafting
for the carried block.

In spectator control, left click performs the active mode's action. E places against the
hit face of the first occupied block in putting mode only. X mines that block in removing
mode only. Reach is four metres to the edited cube's nearest vertex, and each press edits once.
Unknown chunks and empty air produce no edit. Player-overlap checks and structural validation
still apply to actual edits. Green edges show focus only in removing mode; putting mode
shows colored translucent outlines for placement and
support diagnostics and on-screen error text. Material selection UI remains a follow-up.

`zig build test` covers footprints, centered platforms, diagonal connectivity, square
platforms, span limits, inherited/group heights, protected platform edits, crushed-stone
bridges, mining conversions, timer ordering, covering/exposure, chunk boundaries, eviction,
time catch-up, inclusive support windows, stacked overhangs, conservative dependent edits,
root-specific caches, translated/wrapped constructions, and client/service agreement with
only a 3x3x3 neighborhood. Preview tests count actual validation invocations to verify reuse,
relevant invalidation, distant streaming changes, and per-frame player-overlap updates.
Targeting tests cover the inclusive boundary at every vertex, aimed-face independence,
backing faces beyond reach, the full traversal bound, wrapped distances, and unchanged-camera
removal and replacement. Game tests check preview/action agreement in player and spectator
control.
`zig build test-gpu` checks the shared voxel shader pipelines when a graphics adapter is available.

`zig build bench-outlines -Doptimize=ReleaseFast` measures CPU instance preparation for one
focused outline and 20/34 diagnostic cells, including occupied-cell classification. With a
graphics adapter, it also compares individual and instanced CPU command encoding for 1,
20, 34, and 64 cells. It excludes structural validation, uploads, queue submission, and GPU
execution. See [rendering costs and benchmark scope](rendering.md#voxel-rendering).

`zig build bench-placement -Doptimize=ReleaseFast` also measures allocation-free cache checks
for the benchmark's support window and a full 27-chunk window (11 samples of 10,000 checks),
excluding raycast, structural validation, and rendering. It reports reader calls and the
median/minimum time for ten `World.previewOperation` calls beside a 200-block (5x5x8) plank
building over natural stone. The CPU suite enforces a reader-call budget for that reproduction, also at
a translated position across the wrapped seam; elapsed time is reported rather than asserted
because it depends on the machine and build mode.

On the local Apple M4 Max, ReleaseFast cache checks measured median times of 0.009 µs for
8 chunks and 0.050 µs for the maximum 27 chunks. Full validation beside the 200-block building
measured 2.64 ms in that run. These are CPU microbenchmarks, not full-frame timings. Window
invalidation avoids rerunning validation after distant updates; a new target or material,
or a change anywhere in an intersecting chunk, can still incur full synchronous validation.

## Potential performance follow-ups

Asynchronous preview validation and per-frame work budgets may help if synchronous validation
causes gameplay hitches. Both require investigation; neither is a committed implementation
plan. First measure ReleaseFast full-frame times and preview completion latency, including
tail latency, around large, deep, and branching constructions while aiming, changing materials,
and streaming chunks. Record validation frequency, CPU time, and allocation/memory costs.
The existing microbenchmark shows potential cost but does not establish in-game frame spikes.

- **Asynchronous validation:** investigate moving preview searches to a worker using immutable,
  thread-safe world snapshots. Coalesce or cancel obsolete requests, bound the worker queue,
  and verify target, material, and chunk content/availability stamps before applying results.
  Measure whether snapshot and scheduling costs are justified by reduced frame spikes, and
  how quickly useful results arrive during continuous aim changes.
- **Per-frame work budgets:** investigate resumable searches with elapsed-time, reader-call,
  or visited-node limits. Preserve the validation snapshot, memoization, and root-specific
  rules across yields, and discard stale work. Measure budget overshoot, retained memory,
  and completion latency; continuous aim changes must not leave useful previews perpetually
  unfinished. A reader-call or node limit alone does not guarantee a frame-time limit.

Either approach needs defined pending-preview behavior: incomplete work must remain unknown,
never imply approval or a definite rejection. Player overlap must still be checked every frame,
and actual edits must remain independently fully validated. Adopt either approach only if
measured frame spikes or preview delays justify the added state and scheduling complexity.
