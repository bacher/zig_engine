---
service: zig_engine
created: 2026-11-21
status: implemented
---

# Designate resource extraction zones

## Intent

A player marks a volume of ground as a quarry for materials that can yield warehouse cargo.
Confirmation creates a persistent simulation object. The ground stays in place until
individual extractions succeed.

## Context

Blueprint capture already has a staged box selection, a striped frame, and control hints.
For mining, the top layer is the surface block the player points at. The bottom can be
buried throughout the interaction. [Blueprint capture](blueprints.md)

Construction sites already transfer cell authority to simulation while exposing a composed
world to terrain readers. Warehouses reserve cells, including air. Both precedents matter
here because a mining zone holds real terrain and continues to reserve the space after
a block is removed. [Construction ownership](construction-state-ownership.md) · [Warehouse claims](warehouses.md)

## Requirements

R1–R14 describe the implemented designation foundation; R23 adds quarry Stop/Enable. New registrations also enforce
R18's material/outcome screen, AC26's admission-time external support check, and internal
top-down intermediate-state proofs for the candidate and affected earlier quarries. New ordinary
outside placements, warehouse registrations, blueprint applications/fills, and destructive
edits enforce R19's virtual-air support rule. Destructive block edits also preserve the
remaining internal top-down orders, including manual mining below the upper layer.
Format 10 introduced certified top-layer mining without per-block outside support searches.
Manual below-layer edits retain the immediate and remaining-order proofs. Enabled quarries
automatically seek current warehouse demand, commit a real extraction/haul task, and
recover both phases. Regional task publication is implemented under [T7](../../docs/validation/regional-quarry-jobs.md).

- R1. In player mode, open the non-pausing work menu with X and choose Quarry to enter
  extraction selection. Use the blueprint-style frame and show the current step and its
  controls in the upper-right HUD. Opening the menu cancels unfinished ordinary mining
  or placement holds. W/A/S/D walking, Space jumping and held
  climbing remain available throughout selection, including after the box is fixed.
  Canceling the in-world draft with Escape preserves held movement and pending jump presses.
  Mouse look remains available except during depth selection, which owns mouse motion.
  The draft owns editing and other tool shortcuts (including E). On exit a held editing
  control must be released and pressed again before it can start an ordinary edit.
  Already submitted commands still receive their authoritative result.
- R2. Click a surface block to anchor the first corner. Move the pointer to extend an
  inclusive XY rectangle in either direction on the anchor's horizontal plane. Click to
  fix the opposite corner. Choose the shorter wrapped X displacement from the anchor
  as blueprint capture does. An exact half-period tie is invalid. Keep the last valid
  frame and disable confirmation until the endpoint is valid again. The frame, stored
  bounds and claim lookups use the same inclusive interval. Uneven terrain does not
  change the top Z.
- R3. Start at one layer deep. Vertical mouse movement increases or decreases depth in
  whole blocks while XY and top Z stay fixed. The HUD shows width × length × depth.
  The bottom is top Z − depth + 1. Clamp at the world boundary. Depth selection works
  without a ray hit, a visible bottom face, or a camera move. Click to fix the depth.
- R4. Enter opens the quarry confirmation dialog. Every occupied cell must yield a material
  a warehouse can store; the quarry has no material filter.
  Tell the player that placement stays blocked throughout the box after exhaustion and that v1
  has no action to remove the zone. The dialog releases the cursor and blocks movement,
  look, and tools while player physics continue. Jump presses and mouse motion captured
  by the dialog must not replay when it closes. Escape returns to the box. Canceling
  leaves the world untouched.
- R5. On confirmation the authority validates the current bounds, claims, and every
  nonair physical block's ordinary mining outcome, warehouse cargo eligibility, and shared
  NPC extraction duration. Reject the whole selection for unsupported contents, including
  leaves (no item), water (no warehouse cargo), and canonical immutable deeprock. Apply the
  same screen to generated and previously placed blocks, including stored adaptive roads.
  Current warehouse availability, demand, capacity, and player inventory do not affect this screen.
  Only then commit the zone identity, bounds, and occupied-cell transfer to simulation together.
  Retain material, generated/constructed provenance, support participation, and applicable
  soil timers. A failed registration leaves every cell and claim with its original owner
  and makes no inventory change. Material rejection also leaves queued construction-soil
  initialization untouched. Format 10 excludes earlier permissive saves through the normal
  incompatible-version error. Decoding validates the supported outcomes and terrain ownership.
  New registrations also enforce the external and candidate/earlier-quarry internal support checks below before soil
  initialization or ownership transfer.
- R6. Reserve the entire box against placement for the zone's lifetime, including original
  air, occupied cells, and excavated cells. Enforce this on ordinary placement, blueprint
  admission, and other writers at the authority. Reject a box that
  intersects another zone, an active construction box, or any registered warehouse claim.
  Reject a conflicting registration in the reverse order as well. Face adjacency is allowed.
- R7. Collision, targeting, rendering, and ordinary removal checks observe the same physical
  blocks before and after handoff. New outside placement uses the separate support view
  described below. Direct all subsequent edits to the current owner. Save/load
  restores the zone, remaining blocks and protected air coherently. An excavation
  must not reveal a second terrain copy or regenerate a mined block on reload.
- R8. For each requested extraction, check the current physical source, supported mining
  outcome, ownership, immutable/owner guards, and inventory. Authority uses the admitted
  guarantee for a source in the highest occupied layer, without dependent enumeration or
  outside structural searches. Manual below-layer mining must separately prove immediate
  safety and every remaining permitted extraction order. A refusal leaves the cell and
  inventory unchanged. Client prediction may optimistically submit a known quarry source
  when chunk snapshots cannot establish the global layer; authority resolves it.
- R9. Preview and authority independently check the inclusive volume (including air) and
  number of distinct intersected source chunks, accounting for alignment and wrapped X.
  Use checked arithmetic and the shared blueprint capture budgets as initial limits
  (1,048,576 cells and 256 chunks). Reject overflow or either excess before zone-specific
  chunk acquisition, retention, or cell copying. Preview reports the exceeded limit and
  disables confirmation. Authority rejects the whole request without acquiring a claim.
- R10. Transfer each formed adaptive road section's slope descriptor with its cell. The
  road planner reads the composed run and routes shape updates to each section's current
  owner, including surviving sections across a zone boundary. Shape changes on occupied
  road cells are permitted under the placement restriction. [Country roads](country-roads.md)
- R11. The soil cell's owner schedules, cancels, and executes grass growth. Transfer each
  outstanding deadline exactly once at handoff. Subsequent exposure, cover, and removal
  notify the affected owner across zone boundaries. Use composed physical occupancy and
  pending target cover: exposure schedules growth after 30 simulation minutes, cover
  cancels the timer and clears grass, and removal cancels the old cell's timer. At expiry
  recheck soil identity and cover. Unknown cover defers evaluation with the original
  deadline. Persist the deadline with its owning cell.

  A completed construction can release its box before world-data initializes its grass.
  If registration encounters an `initialize_grass` marker, its `due_tick` identifies the
  construction instance. Before handoff, let world-data finish the existing initialization
  for that instance and chunk using the queued completion tick and current composed cover.
  Exposed, still-marked dirt gets a deadline of completion tick plus the ordinary growth
  delay. Covered dirt gets no timer, and a newer edit or timer takes precedence. While
  initialization is pending, keep the cells with world-data and defer registration. Recheck
  bounds, claims and current cell state before committing the transfer. [Timed soil rules](../../docs/block-placement.md)
- R12. Commit manual removal of a zone cell and its inventory effect in one authoritative
  operation. Every durable capture includes both effects or neither. A same-session retry with
  the same identity and intent replays a completed result only while the ledger retains
  that record. Once the acknowledged
  sequence retires, the retry returns `StaleCommand`. Neither path edits the cell or slot.
  After restart, resynchronize from saved state under the existing command contract. [Persistence and inventory](../../docs/persistence.md)

- R13. Near block subscriptions receive the terrain and a baseline for the extraction-owned
  portion of that chunk. The client installs both before exposing the handoff to readers.
  During normal mining, send changed zone cells once per worker publication batch to interested
  near observers. The miner also receives the command result and slot outcome. Reject stale
  tokens and recover a missing base revision for the affected chunk. An unrelated zone portion
  outside the subscription generates no client updates.
- R14. Distant surface subscriptions receive complete geometry for affected chunks. Coalesce
  multiple excavations in a worker batch and rebuild from the final physical state. A removal at
  a chunk face can expose a neighbor's face regardless of which side owns the removed cell.
  Surface visibility here means exposure to air, including enclosed cavities.

- R23. New quarries are enabled. Shift+X opens nearby quarry and cutting order management.
  A discovered permanent quarry box within 30 m remains manageable after exhaustion.
  Stop prevents new automatic job commitments, including stale queued candidates; accepted
  extraction and transport finish through handover with their reservations. Enable reopens
  admission. Manual mining, permanent claims and structural guarantees apply in both modes.
  Retain the mode through save/reopen and chunk leave/rejoin. Same-session retries use the
  existing command ledger; replaying an older Stop cannot undo a subsequent Enable.
  Publish current modes without recopying occupied cells for a current observer.
  [Cutting orders and confirmed frames](tree-lifecycle.md#npc-orders-and-feedback)

## Clarifications

- Q1. **What happens to a vertical shaft?** A temporary Zig test against the current
  `block_rules.Validator` excavated a 5×5 shaft top-down through four layers of soil
  over four layers of natural stone, accepting all 200 removals. The fixture surrounded
  the cut with solid terrain and registered the adjoining soil walls as constructed.
  Beside a straight wall, six of nine cells below remain, including the center. All three
  gaps lie on the shaft-facing edge. At an outside corner only one diagonal cell is
  missing. Each soil course uses the course immediately beneath it, so a fourth course
  adds no wall-height restriction. Generated natural stone is mineable and is not indexed
  as a constructed dependent. The full stone platform rule matters when a construction
  relies on that platform. In the negative control, removing the floor under a pallet
  returned `would_remove_support`. These are structural-validator results for this
  geometry. [Ordinary removal rules](../../docs/block-placement.md)

  A second validator test excavated a 5×5 shaft through 32 layers of natural stone.
  All 800 top-down removals succeeded, leaving the surrounding walls and floor intact.
  A pallet on the rim retained its floor, and a separate attempt to mine that floor
  returned `would_remove_support`. The 20-level limit governs the supported height of
  crushed stone, rebar, and reinforced concrete. Natural stone has no shaft-depth limit
  above the immutable world floor.
- Q2. **What can a quarry yield?** Mining uses the ordinary outcome for each block, including
  dirt for grass and crushed stone for natural stone. Metal ore, limestone, clay, and coal
  each yield one block of their own type. The [material extension](#material-yields-and-extraction-duration)
  supports their manual mining, placement, inventory, warehouse transfers, and persistence.
- Q3. **Who can extract in the implemented foundation?** Players can manually extract any ordinarily mineable block in the
  zone, including previously placed materials. The usual
  reach, timing, inventory, and authoritative structural guarantee apply. Designating ground grants no
  inventory items and starts no work. Zone retirement and handback are deferred, so even
  an exhausted zone keeps its placement restriction in this first version.

<a id="planned-quarry-support-rules"></a>

## Quarry support rules

**Agreed 2026-11-30; material screen, external admission check, ordinary placement, new
warehouse registration, blueprint support, outside destructive edits, and internal
admission proofs for candidate and affected earlier quarries implemented 2026-12-01.
Destructive block edits maintain those internal proofs. Format 10 introduced certified
manual extraction; automatic jobs now use the same certified path.** Every accepted quarry is fully extractable
and uses simplified mining for its highest occupied layer. This replaces the earlier
safe-upper-prefix and ordinary-check fallback proposal.

The workbench design also excludes overlap between a quarry and either a registered
bench's 5×2×4 envelope or its 5×2 floor. The first registered object keeps its claim.
[Workbench specification](workbenches.md)

- R18. Before registering the zone, establish that its entire selected volume can be
  emptied under every extraction order that v1 permits. Include surviving constructions
  outside and inside the box and accepted blueprint targets in the completed logical view.
  A safe final empty box alone does not prove safe intermediate removals, including between
  constructed cells in the same layer. A nonempty cell without a supported v1 automatic
  removal outcome prevents admission; immutable deeprock cannot be silently left behind.
  Reject the whole selection when full extraction is impossible or cannot be established
  within the supported proof. Missing dependencies may defer validation; they never grant
  simplified admission. No ownership, claim, or inventory effect precedes successful admission.
- R19. From admission onward, the whole quarry is air for structural support of every
  construction outside it, even while physical blocks remain. Enforce this on new
  placements, warehouse registrations, blueprints, and subsequent outside changes. Include
  already designated quarries in the hypothetical view, and preserve their extraction
  guarantees when admitting another zone. Protect still-existing internal constructions during allowed intermediate
  states. Generated terrain retains its exemption from construction validation.
- R20. Accepted quarries use the simplified top-down layer scheme throughout their full
  depth. There is no excluded lower level, partial admission, or ordinary support-check
  mining mode. Mining must not repeat outside structural searches per block. Per-task
  checks still establish the current source identity/ownership, supported outcome, resource
  accounting, demand, and destination reservation. Lack of current warehouse availability,
  demand, free capacity, or food is an operational wait, not a structural admission failure.
- R21. Every later mutation, including manual extraction, an outside support edit, or
  another quarry's registration, must preserve the full-extraction guarantee and the
  ordering assumptions it relies on. Reject or defer a mutation if this cannot be established
  before commit. Committing a damaging change and switching the quarry to ordinary checks
  is not a recovery policy. New-format save/load must preserve the guarantee before simplified
  work resumes, including saves during extraction and delivery. Activation raises the required
  save version and rejects older worlds through the normal version error. No old-save migration,
  recertification, or legacy manual mode is required. Certification was introduced in format 10
  and is implicit in supported saves and the checked authoritative registration/mutation paths,
  with no per-zone certificate bit.

Admission may be conservative: reject cases outside the supported validation strategy
instead of searching all possible removal schedules. The guarantee covers the orders
actually allowed by the simplified scheme.

**Internal admission and maintenance:** a quarry may contain a construction whose
support is outside the box, such as a pallet resting on stone just beneath its floor.
The implemented proof permits it when every internal root passes and preserves that support
or a valid alternative when admitting another quarry. A new quarry over the pallet's stone
floor is refused until the pallet is mined. After the dependent is removed, that support no
longer has this obligation. Later destructive block edits preserve the same root-specific
proof before commit, even when physical peers currently provide another route.

**Manual mining in certified zones:** a player may mine below the current
automatic layer only when a separate pre-commit proof establishes that the immediate
removal and all remaining permitted extraction orders stay safe. This check is implemented
alongside ordinary per-cell destruction. Automatic work remains top-down.

Physical blocks still govern movement, targeting, and rendering until removed. Supported
quarries use R8's certified top-layer path and separately prove manual lower-layer edits.
The [simulation notes](../../docs/simulation-notes.md#automated-extraction-and-delivery-to-storage)
record the full task, timing, and layer-transition contracts.

### Certified extraction and recovery

The authoritative zone state retains occupied counts by Z layer and the highest occupied
layer. Registration and sparse restore derive this index from bounded zone contents.
Physical removal decrements it in the same allocation-free commit as the source tombstone;
empty layers are skipped as the frontier descends. Queries never rescan the volume or allocate,
and exhausted zones retain their claims. Every retry checks the current source and frontier.

The public service command branches before ordinary dependency preloading, dependent
enumeration, and structural validation. A real source in the highest layer uses physical
source/outcome and mutation guards, then the common inventory, road/soil, revision, capture,
publication, and replay path. It fetches only needed physical road seeds/run members and
commit dependencies, with zero outside support searches. Other manual removals retain the
ordinary immediate proof and remaining-order proof.

A client normally has only some chunks of a quarry. A known occupied cell directly above
can identify a lower-layer edit and retain ordinary prediction. Otherwise a current local
quarry source is predicted optimistically without proving the global frontier or consulting
outside structural data. Initial targeting and timed submission remain available; authority
refusal restores the cell and carried item through ordinary reconciliation. Missing or
invalidated target/source data still defers. Client claims never authorize the service fast path.

Current format 16 is required for both base files and WAL headers. It stores only active
deliveries with monotonic issuance and a cumulative retired count. It retains format 10's
certification semantics, format 11's incremental occupied chunks, format 13's durable jobs,
and format 14’s persistent enabled/stopped modes with separate incremental mode updates. Old worlds are rejected before
world effects and left unchanged. Recovery validates current schema fields, supported cargo
outcomes, unique ownership, terrain holes, immutable-floor exclusion, checksums, and the
coherent save cut, then rebuilds the frontier. It trusts the checked writer history for the
structural guarantee and does not replay admission on startup. The format is an integrity
boundary, not authentication of arbitrarily hand-forged worlds. No migration, background
certification, or per-zone manual-only mode exists.

[Entry points and validation](../../docs/validation/certified-quarry-extraction.md)

### Implemented external support admission

Before a new registration commits, validate affected external constructed cells, registered
warehouse base pallets, and accepted blueprint targets in the completed logical world with
the candidate and every existing quarry volume treated as air. A legal independent support
route permits admission. Generated terrain is not enumerated as a constructed dependent.
Physical material reads for the outcome screen, ownership, collision, and rendering remain
separate from this hypothetical support view. Every quarry in a supported save was admitted
under the current guarantee; earlier permissive formats are incompatible.

Discovery uses chunk indexes in the reverse ordinary support envelope: XY expanded by 28
cells, from the candidate bottom through 28 cells above its top. Normalize wrapped X and
clip finite Y/Z. Load persisted metadata before enumerating roots, including fulfilled
simulation-owned targets. Each root uses its own ordinary 28-cell support window. Support
reads are fetched on demand. The request has at most 1,024 distinct dependency chunks and
16,777,216 support reads; its root ceiling reuses the configured selection cell ceiling
(1,048,576 by default), and each root retains at most 8,192 validator cache entries.
These limits do not enlarge the independent selection-volume or source-chunk budgets.

A known all-air selection skips external proof. A failure whose check reads no changed
nonair candidate cell does not invalidate an unrelated registration. For a relevant failure,
compare the same completed view with existing quarries still air and the candidate present;
an already unsupported outcome does not become a new support-loss refusal. Missing or clipped
baseline evidence remains unknown or inconclusive. The support-read ceiling is one command's
total across both views and cold-data retries, with cumulative work counters. Unknown
data still defers or returns a retryable data diagnostic. Actual support loss, an inconclusive
or budget-limited check, and resource exhaustion have distinct results. Refusals precede
queued soil initialization, claims, cell transfer, inventory, and durable revisions. A
bounded dependency set survives data waits and releases evictable sources on termination.

This external pass establishes the final-empty external condition in AC26. Candidate and earlier-quarry
internal admission checks and later destructive-edit maintenance are described below.
These checks establish admission; the format-10 authoritative path uses that guarantee
for simplified manual extraction. Automatic jobs now use the same certified path; regional task publication is implemented under [T7](../../docs/validation/regional-quarry-jobs.md).
[Validation](../../docs/validation/quarry-external-support-admission.md)

### Implemented internal support admission

The same indexed discovery validates each constructed root inside the candidate or an
affected earlier quarry in a root-specific completed world: preserve that cell, mask every
other cell in its own quarry at or above its layer, retain its quarry's lower cells, and
treat every other quarry as air. For an earlier root, this also empties the new candidate. Ordinary
top-down orders can remove same-layer peers in either order and reach a lower layer once
the upper layer is physically empty, even while upper extraction phases are running.
The check therefore proves support for each still-existing internal construction through
those orders at admission time. Natural geology is exempt; placed raw materials retain
their actual ordinary support rules and constructed provenance. An independent outside
support route is allowed. Earlier roots come from per-chunk zone constructed indexes inside
the reverse envelope; discovery never walks a whole neighboring quarry or all zones.

This uses ordinary support predicates and fresh bounded root caches, with no schedule
enumeration or extra source-volume scan. Internal passes, external comparisons, and retries
share the same cumulative root, read, and dependency ceilings. Unsupported or inconclusive
roots reject before soil initialization or transfer. The [proof and differential tests](../../docs/validation/quarry-intermediate-support-admission.md)
cover same-layer routes and independently progressing neighboring quarries, including
crushed-column resets. Existing internal roots require a positive proof without a legacy
baseline exception. The destructive-edit guard below maintains the proof after admission.
Current-format saves restore without structural readmission and rebuild their frontier;
the format-10 cutoff excludes worlds written before that invariant was enforced.

### Implemented support for new ordinary placements

Every new ordinary outside placement, including a new pallet, uses the shared structural
validator with every designated quarry volume treated as air. This applies to player,
observer, and service submissions and client prediction. A valid alternative support route
outside the quarries remains eligible. Nearby quarries contribute air together, including
claims that cross wrapped X. The ordinary 28-cell support window remains unchanged; support
probes consult the existing chunk claim indexes instead of scanning every zone.

Occupancy, immutable-cell checks, collision, targeting, rendering, road composition, and
cargo accounting retain their physical reads. Missing support or incomplete near discovery
cannot confirm a placement. Claim publication and invalidated or replaced extraction sources
invalidate the affected cached previews, including while the camera is stationary. Authority
checks the placement again before changing terrain or inventory; a rejection reconciles the
prediction and retains the carried item.

New warehouses on existing pallets check every member's directly supporting floor through
that view. Restored registrations cannot have quarry floors either. Authority
rechecks before registration; client dialog opening and confirmation use the same rule and
cannot accept missing floor or discovery data. Pallet recognition and clearance keep their
physical reads, and previously registered warehouses keep their restoration rules. A refusal
creates no warehouse or claim and changes no terrain, quarry contents, or inventory.

[Validation](../../docs/validation/quarry-ordinary-placement-support.md)

### Implemented blueprint support

New applications require every cell of each certified bottom platform to be outside all
quarry claims. Detached admission copies raw terrain, where quarry-owned cells are air,
and restores fulfilled construction contents. Canonical deeprock cannot belong to or be
covered by a supported quarry claim.
The whole rotated instance box remains excluded from quarries, including cavities, so
target occupancy and admitted soil effects keep their physical semantics. Registration
advances every touched terrain revision, including air-only claims; the existing source
version and whole-box overlap gates reject stale preparations before publication. Distant
claims add no global invalidation, second world copy, or per-target support search.

Every new fulfillment, including player, simulation, and client prediction paths, masks
quarry claims during its existing below/four-XY support probes. Target occupancy, identity,
and write guards remain physical. The below cell must be known before checking XY support:
unknown below discovery defers the fill with missing data, even beside a known eligible
neighbor. When below is known air (including quarry-masked air) or a pallet, an eligible
independent real XY neighbor permits the fill. Unknown XY data supplies no support but
does not veto another known eligible XY neighbor. Previously applied sites and fulfilled
progress restore with their existing independent support and paid progress. Physical capture,
collision, targeting, and rendering retain their existing views. [Validation](../../docs/validation/quarry-blueprint-support.md)

### Implemented support for outside destructive edits

Outside ordinary removals retain their existing physical destruction proof. They also
check affected outside constructed cells and accepted blueprint targets in the completed
logical view with every quarry claim treated as air. Removing the final independent
support route is refused while a real alternative permits it. Fulfilled simulation-owned
roots use the same rule before their provenance transfers to terrain. Generated terrain
retains its exemption. Ordinary physical checks still protect surviving internal
constructed roots; the internal-order guard below additionally protects their future orders.

For a failing virtual root, compare the same world with only the edited cell restored.
A definite unsupported outcome in both views remains an existing legacy defect. Missing,
clipped, or otherwise incomplete evidence cannot establish that exception, even when the
ordinary diagnostic selects a material failure. Both views retain the edit's and each
root's intersected 28-cell support windows, with at most 8,192 cache entries per added
validator. Local chunk claim indexes skip the extra structural pass when no claim can
intersect the window; support reads inspect claims only in their own chunk.

Authority, client prediction, observer, and legacy producer submissions share the guard.
Cold persisted dependent metadata resolves through the existing bounded edit dependencies;
unknown data defers validation before commit. Refusals retain physical blocks, claims,
provenance, inventory, and revisions, and stale predictions reconcile through the existing
command result. The supported format preserves this invariant across reload; automatic jobs use the same proof and authority path.
[Validation](../../docs/validation/quarry-outside-removal-support.md)

### Implemented maintenance across destructive block edits

After the ordinary physical proof, a removal rechecks affected surviving constructed roots
inside quarries in the same least-support world as admission: keep the root and its own
quarry's lower cells, mask its own same-layer peers and upper cells, and treat every other
quarry as air. The outside world includes accepted blueprint targets and fulfilled
simulation-owned construction. An independent external route is legal and remains
protected only while a surviving root needs it. Physical peers or another quarry's contents
cannot hide the loss of that route. Internal roots require a positive proof; there is no
existing-defect exception for them.

Inside a claim, only constructed roots strictly above the edited cell in that same quarry
can lose retained support. Other quarries already mask it, and roots at or below its layer
already mask it or do not read above themselves. Ordinary top-down mining therefore adds
no internal structural searches. A harmless lower-layer hole can pass, while one that
would leave a future top-down order unsafe refuses before commit. Certified top-layer
removals skip both proofs because admission and later writers already establish their safety.

Authority uses this guard before roads, terrain, inventory, or publication. Client prediction
uses it when a local source is known to be below-layer; otherwise quarry mining can be
optimistic and is reconciled by authority. Observer and service commands use the same dispatch. Root
enumeration uses existing constructed indexes in the edit's bounded chunk window; support
reads retain the intersection of the edit's and root's 28-cell windows, with a fresh cache
capped at 8,192 entries for each internal root. There is no whole-quarry scan, repeated
admission, or expanded dependency region. Unknown owner bounds or physical support defer;
clipped or incomplete failed proofs refuse. Known complete alternatives still pass.

Indirect dirt/grass changes preserve every structural material predicate. Road slope
updates retain the occupied `custom` material, and structural support ignores slope
metadata. Blueprint boxes remain disjoint from quarry claims, while fulfillment and
ownership transfer preserve their existing completed-world and physical semantics. No
additional material-removal writer bypass was found in these paths. Future material
replacements with different support semantics will need the same pre-commit protection.
Current saves retain this guard after restoration for outside and below-layer removals.
The certified top-layer path introduced in format 10 remains active; automatic jobs use the same certified path.
[Validation](../../docs/validation/quarry-removal-orders.md)

## Automated prototype

The [first simulation prototype](../../docs/simulation-notes.md#first-simulation-prototype)
extends the existing zones with automatic extraction and warehouse delivery as one task,
including coherent save/reopen during either phase. It uses local food and
terrain-independent transport with the agreed timing formula. NPC rendering and animation
are deferred, while client access to task identities, source/yield/destination, authoritative
phase/status, and timing is required in that prototype. Automatic gameplay scheduling, durable jobs and regional task publication through the
normal client boundary are implemented.
See [prototype validation](../../docs/validation/regional-quarry-jobs.md).

Placed food crates block quarry designation.
Registered baskets and their required floors remain protected even after Stop.
After `Unregister`, a basket yields one empty basket at the toolbox extraction
rate of 3 s for a player or 9 s for a quarry, plus any haul time.
Each automatic extraction costs 30 food plus the full haul at acceptance. The quarry box determines
access to local food, while the extracted cell determines the actual haul. A quarry
waiting for food shows mining and delivery costs and its available nearby units.
[Food specification](food.md)

The isolated [quarry supply selector](../../src/voxel_app/quarry_supply.zig) now reads
registered zone bounds and current source yields, reuses whole-object warehouse candidates,
and filters current warehouse demand, material, capacity and lifecycle before ranking from
the actual source cell. It also supplies the chosen side-halo endpoint and integer haul
milliseconds/food under the [resolved geometry and timing rules](../../docs/simulation-notes.md#supply-reach-and-actual-haul-distance).
The selector itself creates no reservation or task. The internal durable job authority
accepts extraction/haul for the [automatic scheduler](../../docs/validation/automatic-quarry-scheduling.md),
which retains top-layer opportunities and wakes them on relevant changes. [Regional task
publication](../../docs/validation/regional-quarry-jobs.md) is implemented. [Quarry Stop/Enable](../../docs/validation/quarry-stop-enable.md) now controls
new admission and leaves accepted work intact.

## Material yields and extraction duration

**Yield/timing agreed 2026-11-26; raw placement selected 2026-12-01.** Manual same-type
mining, inventory/warehouse transfers, placement, and persistence are implemented alongside
the shared timing definition. Automatic quarry jobs use those same outcomes and durations. This replaces
the four resources' temporary mining prohibition in the world-generation delivery. No
processing recipe is required for these yields.

- R15. Make `metal_ore`, `limestone`, `clay`, and `coal` explicitly mineable. Removing one
  source block yields exactly one carried or delivered block with that same `BlockType`.
  The source cell becomes air under the applicable manual or automated extraction rules;
  keeping the type refers to the yield. Preserve grass-to-dirt and natural-stone-to-crushed-stone
  conversions. Deeprock remains immutable, and other unconfigured materials retain
  default-deny mining.
- R16. Use a shared extraction-speed definition for each source material. Relative to a
  three-second base, `player_seconds = 3 / speed_modifier` and
  `npc_seconds = 3 * player_seconds`. These are initial balance values, independent of
  the haul duration. Placement remains one second. Observer edits remain instant.
- R17. Integrate all four same-type yields with the one-block inventory, matching-material
  warehouse selection and stock, delivery cargo, acknowledgments, and coherent save/load.
  A warehouse unit of a raw resource uses the existing one-block stock/capacity rules.
  Players can empty the carried slot by ordinary placement under R22 or by a warehouse put.
  Stored and accepted-cargo identities remain raw. This item flow does not implement
  automatic extraction or grant blueprint-capture permission.
- R22. All four raw materials may be placed in one second and retain the same material
  and structural behavior before mining and after placement. Preserve their actual
  `BlockType`, appearance, item identity, mining yield, and source-material extraction
  duration. Structural rules use the actual raw material: ore, limestone, and coal keep
  their natural-rock foundation semantics; clay keeps its soil-platform support without
  grass timers. Preserve these rules through ownership transfer, client composition,
  and save/reload. Ordinary placement still records constructed provenance. Blueprint
  capture continues to reject all four raw types.

  Under the current material rules, all four may be placed in mid-air. Ore, limestone,
  and coal provide single-block foundations that restart wood/mineral height budgets;
  repeatedly inserting such foundations can extend a structure beyond a single budget.
  These consequences are permitted by R22. Clay still needs its ordinary complete platform
  to support wood/mineral construction; it does not supply the same single-block reset.

| Source material | Speed modifier | Player extraction | NPC extraction |
| --- | --- | --- | --- |
| Leaves | 6× | 0.5 s | 1.5 s |
| Water, snow, sand | 3× | 1 s | 3 s |
| Dirt, grass-covered dirt, crushed stone, clay | 2× | 1.5 s | 4.5 s |
| Planks | 1.5× | 2 s | 6 s |
| Tree trunk, rebar, both country-road forms, pallet, toolbox, cement, coal | 1× | 3 s | 9 s |
| Limestone | 2/3× | 4.5 s | 13.5 s |
| Natural stone, plain concrete, reinforced concrete, metal ore | 0.5× | 6 s | 18 s |

Formed adaptive roads use their stored `custom` source's ordinary adaptive-road yield and
duration. Leaves still yield no item, and water cannot be stored in warehouses, so both
prevent new quarry admission despite their configured durations. The NPC column alone
does not add automatic foliage clearing or water logistics.
Read the source material before any mining conversion, so natural stone takes six player
seconds while previously stored or placed crushed stone takes 1.5 seconds.
The shared values live in [extraction_timing.zig](../../src/voxel_app/extraction_timing.zig).

## Acceptance Criteria

- AC1. GIVEN gameplay WHEN the player chooses Quarry from X and selects opposite corners in either
  XY direction THEN the frame encloses the inclusive footprint at the first block's Z and
  the upper-right hint advances to depth selection.
- AC2. GIVEN a 5×5 footprint WHEN the player moves the mouse to depth 8 with the bottom
  fully buried THEN the frame spans eight layers, the top stays fixed, and the HUD shows
  5×5×8. Reversing mouse movement can reduce it to one layer.
- AC3. GIVEN a fixed box WHEN Enter opens confirmation THEN the player can submit a quarry
  whose occupied blocks yield warehouse cargo or return to the box. Canceling leaves no claim.
  Walking and quick-tap or held Space jumps work in every in-world selection stage;
  mouse look also works before and after depth selection. The confirmation dialog blocks
  those controls while gravity and collisions continue, without replaying captured input.
- AC4. GIVEN a box containing grass, sand, stone, ore, placed planks, and air WHEN confirmed
  THEN simulation owns every occupied cell and the physical view stays identical. If any
  selected block instead has an unsupported outcome, including leaves, water, or canonical
  deeprock, reject the entire box with a material diagnostic before ownership, claim, inventory,
  or queued soil-initialization effects. Cover generated/constructed cells and wrapped/chunk
  boundaries. Replaying the rejected command repeats its result without effects. A supported
  box requires no existing warehouse or demand. Older permissive saves are rejected through
  the version gate; unsupported sources and immutable overlaps are invalid current-format data.
- AC5. GIVEN a zone WHEN placement targets original air or a mined cell, including via a
  blueprint, THEN authority rejects it. An otherwise legal placement just outside succeeds.
- AC6. GIVEN intersecting zone and construction or warehouse claims, or two intersecting
  zone requests WHEN registration is attempted THEN only the first compatible registration
  commits. A failed or retried request cannot leave partial ownership or duplicate zones.
- AC7. GIVEN the Q1 shaft WHEN ordinary, authorized removals proceed one cell at a time from
  the top THEN the full 5×5×8 interior becomes air, all surrounding wall blocks survive,
  and natural stone yields crushed stone.
- AC8. GIVEN a below-layer in-zone cell supplying the only required support for a surviving
  construction in that quarry WHEN manual removal is attempted THEN the authority rejects
  that cell, preserves its material, and issues no item. An independent legal cell in the
  same zone can still be removed.
- AC9. GIVEN a partially mined zone crossing a chunk boundary WHEN chunks unload and the
  world is saved and reloaded THEN the same zone is present, mined cells stay
  empty and protected, and remaining cells still have exactly one authority.
- AC10. GIVEN a quarry containing exposed natural stone and planks WHEN the player manually mines
  each under ordinary valid conditions THEN the removals yield crushed stone and planks respectively.
  Both cells remain protected against placement.
- AC11. GIVEN independently configurable cell and chunk ceilings WHEN a box meets both
  limits THEN budget admission succeeds. WHEN a box exceeds either ceiling by one while
  inside the other, or its volume arithmetic overflows, THEN preview disables confirmation
  and an independently submitted request fails before source acquisition or copying. No
  claim or ownership change survives.
- AC12. GIVEN a formed road with an interior section inside the box and endpoints outside
  WHEN the zone is confirmed and reloaded THEN the section retains its rendered slope and
  collision. WHEN an outside endpoint is mined THEN all surviving sections on both sides
  revert to unformed road geometry and collision, and the endpoint stays empty.
- AC13. GIVEN buried zone-owned dirt WHEN the covering block is mined and the world is
  saved and reloaded before grass grows THEN the original deadline fires once and the
  soil becomes grass. Placing cover just above the zone before expiry cancels growth;
  placing it after expiry clears grass. Repeat with a timer already pending at handoff.
- AC14. GIVEN a manual extraction of natural stone into an empty slot has committed and its
  acknowledgment was lost, WHEN the same command is retried while
  the completed record is retained THEN it returns the original result. After save and
  reload the cell is protected air and the slot holds exactly one crushed stone.
- AC15. GIVEN a world of width W WHEN the player selects X from W−1 to 0 THEN the frame
  covers exactly two columns and, after reload, claims at either column conflict while
  an adjacent column remains free. An endpoint exactly W/2 from the anchor cannot commit.
- AC16. GIVEN an unfinished E hold WHEN the player opens X, holds E through cancellation
  and returns to gameplay THEN no ordinary edit is submitted until release and a fresh
  press. Repeat for Mouse1 and for a press that begins inside the confirmation dialog.
- AC17. GIVEN a 5×5 footprint in natural stone with a pallet on the rim WHEN 32 layers
  are removed top-down THEN all 800 removals succeed, the walls and floor remain intact,
  and mining the pallet's own support still fails.
- AC18. GIVEN a finished box WHEN the confirmation dialog opens THEN the player can see
  the permanent v1 placement restriction and cancel before any claim is created.
- AC19. GIVEN exposed construction dirt still marked for initialization after its box is
  released WHEN a zone registration reaches the cell before the initialization pass,
  commits after initialization, and the world is saved and reloaded before growth THEN
  the zone owns the dirt and its single deadline. It stays bare until completion tick
  plus the growth delay, then grows once. Use distinct completion and registration ticks.
- AC20. GIVEN AC14's command has been acknowledged and retired, and the player has since
  emptied the slot WHEN the identical command arrives again in the same session THEN it
  returns `StaleCommand`, the cell remains protected air, and the slot remains empty.

- AC21. GIVEN two near clients watching one extraction chunk WHEN ten zone cells are mined
  in one publication batch THEN the observer receives one update containing the ten changes,
  the miner receives its command results, and the batch sends neither client a whole block
  chunk for those removals. A newly subscribed client sees the same final physical state.
- AC22. GIVEN a distant observer at a shared chunk face WHEN ten zone cells are removed in a
  batch THEN one complete surface per affected subscribed chunk exposes the adjoining terrain.
  Mining terrain on the other side exposes the surviving zone cells in the same way.

### Material integration and planned follow-ups

AC1–AC22 cover the implemented designation foundation, including AC4's material screen.
AC23, the manual portion of AC25, and AC30–AC31 cover the raw-resource item/placement extension.
AC26's final-empty external support check and AC27's unsupported-content and candidate
internal intermediate-state checks are implemented, as is AC28 for new ordinary placements,
warehouse registrations, blueprint applications/fills and outside destructive edits.
AC28 also preserves affected existing internal roots during another admission and later
destructive block edits, including below-layer manual mining. Certification, simplified manual
extraction, and coherent recovery have been implemented since format 10. Format 13 adds the
durable extraction/haul authority transition and recovery. Automatic matching now runs in
normal gameplay and headless worlds. [Regional task publication](../../docs/validation/regional-quarry-jobs.md) completes the client portion of AC24 and AC29.

- AC23. GIVEN an otherwise legal manual extraction of any of the four raw resources, inside
  or outside a quarry, WHEN it succeeds THEN the source becomes air and the initially empty
  inventory holds exactly one item of the original type. A rejected or retried operation
  cannot duplicate the item or partially remove the source. Save/reopen preserves the
  coherent cell/slot outcome and lets the player subsequently empty the slot.
- AC24. GIVEN an enabled matching warehouse with demand and the other prerequisites WHEN
  automated quarry extraction of one of the four raw resources starts THEN it reserves
  capacity for that same type, removes the source once, and delivers one unit. Save/load
  during either phase retains the yield, reservation, and progress without duplicate cargo
  or payment; warehouse stock and carried items also round-trip with the same type.
- AC25. GIVEN a source material in the table WHEN timed extraction runs THEN manual work
  uses its player duration and NPC work takes three times as long. Manual work submits no
  removal before that duration; its progress bar and cancellation use the same duration.
  Material conversions do not change the source duration, placement stays one second,
  and no timing change makes deeprock mineable.
- AC26. GIVEN existing or accepted planned constructions that lose required support when
  the proposed quarry is fully empty WHEN registration is checked THEN reject the whole
  selection before transferring any cells or acquiring claims. An independently supported
  surrounding construction does not by itself prevent registration.
- AC27. GIVEN an unsafe intermediate removal, a blocker in a lower layer, or an occupied
  cell without a supported automatic removal outcome WHEN registration is checked THEN
  no partial quarry or ordinary-mode lower portion is accepted. Cover immutable deeprock
  and missing/inconclusive proof data explicitly.
- AC28. GIVEN an accepted quarry whose physical blocks remain WHEN a new outside placement,
  warehouse registration, blueprint, or destructive edit would rely on those blocks THEN reject
  that dependency. Cover two nearby quarries whose combined removal would lose an alternative
  support and still-existing constructed cells inside either zone.
- AC29. GIVEN an accepted quarry WHEN simplified work runs through every layer, resumes
  after save/load, or interleaves with manual edits and nearby changes THEN the admitted
  extraction guarantee remains valid without per-block outside support searches. A mutation
  that would invalidate it is rejected or deferred before commit. Economic waiting preserves
  admission. Activation requires a new save version, rejects older worlds through the normal
  version error, and preserves new-format task progress across save/reopen during either phase.
- AC30. GIVEN any of the four carried raw materials WHEN it is legally placed THEN one
  second of work consumes the item and creates that raw type with constructed provenance.
  Its material support behavior remains the same as before mining. Re-mining yields the
  raw type at its own extraction duration.
- AC31. GIVEN natural and placed blocks of the same raw type WHEN streamed, transferred
  into a zone, saved, and reloaded THEN their material identities remain equal while
  both retain that raw type's geological support rules and ordinary provenance metadata.
  Capturing either raw block in a blueprint still rejects it.


## Constraints

Use the existing world topology, including wrapped X, finite Y/Z, and unique canonical cells
within a box. Preserve bounded structural checks and generated-terrain exemptions. Ownership
transfer must never turn natural shaft walls into constructed dependents. Missing or stale
data requires authoritative resolution before a mutation commits.

## Out of Scope

The original zone-designation scope excludes worker assignment, task ordering,
accessibility and hauling. The material extension above adds manual raw-resource mining,
placement, storage, persistence, and the shared timing definition. Production
recipes, advanced extraction methods, collapse physics, and UI for editing or retiring a
confirmed zone remain outside this specification.

## Plan

1. Extend the selection UI using the blueprint frame and hints. Keep the surface anchor and
   screen-space depth calculation in an extraction draft alongside `blueprint_tool.zig`.
2. Define a simulation-owned zone with stable ID, canonical bounds and
   chunk-addressable cell state. Coordinate registration with `world_data_service.zig`,
   existing construction ownership, and `warehouse_claims.zig`. Preserve the physical
   view and soil deadlines across the handoff and durable capture.
3. Route placements and removals in `world.zig` through claim and ownership lookup.
   Reuse the ordinary mining outcome and completed-world dependency validator. Include
   zone-owned constructed cells in dependent discovery for edits on either side of the
   boundary. Expose refusal reasons through the existing interaction feedback.

## Tasks

- [x] T1. Implement selection, depth adjustment, HUD and confirmation dialog (AC1–AC3, AC11, AC15, AC16, AC18).
- [x] T2. Implement atomic registration, overlap checks, composed reads and persistence
  (AC4, AC6, AC9, AC11–AC15, AC19).
- [x] T3. Integrate placement protection and support-safe single-cell extraction
  with manual interaction and the authoritative edit path (AC4, AC5, AC7, AC8, AC10, AC12–AC14, AC17, AC20).
- [x] T4. Deliver near zone snapshots and deltas, and coalesce distant surfaces (AC21–AC22).
- [x] T-val. Verify AC1–AC22 through client and service entry points, including shafts, protected
  supports, reload after partial excavation, and near and distant publication.
- [x] T5. Implement the shared per-material extraction durations and manual progress/cancellation
  integration; provide the NPC 3× duration for later simulation integration (R16, manual portion of AC25).
- [x] T6. Enable the four same-type manual mining yields with inventory use/transfer, warehouse
  material eligibility, and coherent persistence (R15–R17, AC23). This landed in format 9/schema 1
  with the explicit material-value extension. Automatic matching is implemented and regional task publication implements T7/AC24. [Current save compatibility](../../docs/persistence.md#current-version-gates)
- [x] T7. Implement the agreed automatic quarry-to-warehouse prototype with save/recovery
  during both phases and client task-state publication, before adding NPC visualization.
  [Implementation, gameplay checklist and validation](../../docs/validation/regional-quarry-jobs.md).
- [x] T8. Implement strict full-volume quarry admission, the external virtual-air support
  view, and preservation of the simplified-mining guarantee across all writers and reload
  (R18–R21, AC26–AC29). Format 10 activates the certified manual top-layer path, implicit
  certification, derived frontier, and coherent recovery; verified validation is recorded in
  [the activation report](../../docs/validation/certified-quarry-extraction.md). Automatic
  matching is implemented; regional task publication is implemented under [T7](../../docs/validation/regional-quarry-jobs.md).
- [x] T10. Implement a manually driven durable quarry extraction/haul job on the real
  authority: atomic source removal/reservation, one persistent cargo owner/identity,
  extraction-place release, timed handover and recovery through both phases.
  [Implementation and validation](../../docs/validation/durable-quarry-jobs.md).
- [x] T11. Add persistent player-accessible quarry Stop/Enable, lightweight mode publication,
  retry semantics and an authoritative new-start gate while accepted jobs finish (R23).
  [Implementation and validation](../../docs/validation/quarry-stop-enable.md).
- [x] T12. Schedule quarry-to-warehouse jobs from ordinary registration and demand,
  retaining bounded event-driven opportunities, fair turns, cold-read isolation,
  pause/exit fencing and normal-mode headless recovery.
  [Implementation and validation](../../docs/validation/automatic-quarry-scheduling.md).
- [x] T9. Permit all four raw materials to be placed with their unchanged actual-material
  support behavior and mining yield (R22, AC30–AC31).

### Validation

Manual timing tests exercise keyboard and mouse extraction before and at each selected
deadline, the shared HUD progress calculation, source-to-yield conversions, and cancellation.
The timing table also checks the 3× NPC duration. Raw-resource integration tests cover
manual mining and one-second placement with keyboard and mouse, unchanged support behavior,
warehouse transfers, command retries, and coherent persistence inside and outside zones.
Review regressions cover floating placement, repeated raw-rock height-budget resets,
and failed extraction beneath actual construction, including complete clay platforms and
zone-owned foundations after reload. Rejected extraction preserves terrain, inventory,
and revisions. An exhaustive cross-layer test compares every `BlockType`'s carried-item
capability with player-save encoding and decoding eligibility.
Known forbidden materials show the ordinary
rejection immediately without starting a hold; the rejected press must be released before
another attempt can begin. Automatic quarry jobs use the shared outcome and timing rules;
regional task publication is implemented under [T7](../../docs/validation/regional-quarry-jobs.md). Strict admission and certified
manual extraction are covered by the activation report above.

Raw-resource verification on 2026-12-01:

- Initial implementation: `zig build test --summary all -j3`: 58/58 steps succeeded;
  3,486 passed and 8 skipped.
- `zig build test-world-service -Dtest-filter='raw resource' --summary all -j2`:
  16/16 tests passed after review follow-ups, including actual supported foundations,
  warehouse/placement save/reopen, and repeated cargo handover.
- `zig build test-persistence -Dtest-filter=inventory --summary all -j2`:
  7/7 tests passed after review follow-ups.
- Initial implementation: `zig build --summary all -j2`: 25/25 steps succeeded.

The current zone codec rejects the old schema and sources without a supported cargo outcome.
Its allocation-failure sweep also checks sparse ownership, frontier reconstruction, roads,
and soil deadlines. The obsolete resource-mask byte has been absent since format 10.

The game tests exercise quarry designation from a surface hit through the confirmation dialog,
including a buried 5×5×8 preview, walking and jumping during selection, stage-specific
mouse controls, modal input capture, release of held editing controls, and confirmation
through the world service. The service tests excavate a 5×5×8 mixed shaft and a 5×5×32 natural-stone
shaft, inspect the resulting walls and floor, and reject mining the pallet's support.

Restart tests cover a partially mined zone spanning the wrapped X seam, a road slope
whose endpoint belongs to terrain, and grass deadlines inherited from terrain or a
completed construction. The inventory test replays a mining command before acknowledgment,
spends the item, rejects the retired command, and reopens the earlier save with the item
and the corresponding hole. Run the full suite with `zig build test`.

The near transport test submits ten removals together to a miner and an observer. Both
receive one exact-base update with ten tombstones. The miner also receives ten command
results. The adjoining near chunk receives its neighbor occupancy update, and fresh
interest in the exhausted zone receives the claim with no occupied cells.

The distant transport workload places the zone along a shared chunk face. Ten batches
remove zone stone, and ten remove adjoining terrain stone. One observer receives 40
complete surfaces for 200 removals. The native face and custom-block arrays total
264,240 bytes, averaging 13,212 bytes per ten-removal batch. At one such batch per second
the geometry payload would average 13.2 kB/s per observer. This excludes metadata, any
future network framing, and the initial load. A ReleaseFast run took 13.0 ms of service
wall time across all 20 batches for building and copying the surfaces. To repeat, run
`zig build test-world-service -Doptimize=ReleaseFast -Dtest-filter='extraction far surfaces'`.

### Incremental persistence

Format 11 introduced capture of appended permanent bounds and only changed zone chunks in the same WAL
transaction as terrain, inventory, warehouses and globals. Empty chunks explicitly remove
the previous occupied image; exhausted and all-air claims retain their bounds and stable IDs.
An all-air registration can append metadata without rewriting occupied cells already in the
same chunk. Durable dirty revisions remain separate from client history, including when that
history overflows or another edit arrives during background I/O. Failed writes acknowledge
nothing; retries and compaction preserve the newer dirty state. Format 14 introduced each
quarry's captured mode to appended records and journals existing-mode changes separately.
Mode revisions preserve later toggles through older capture acknowledgments without reading
or replacing unchanged occupied images.

Base creation, save-as, compaction and reopening still assemble or validate complete state.
The executor cost, actual WAL bytes, writer CPU/full-sync completion, sparse/dense/exhausted
workloads, and remaining reopen costs are recorded in
[measurements and reproduction](../../docs/validation/extraction-zone-persistence.md).
