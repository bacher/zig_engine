---
service: zig_engine
created: 2026-12-28
status: approved
---

# Grow, fell and harvest trees

## Intent

Turn one log into a sapling, watch it grow and harvest the whole tree by cutting any
part of its trunk. Players can mark a stand for NPCs to clear once. Every log pile
can supply nearby workbenches and log warehouses, including after a manual cut.
Keep the space between trees usable for building, including the space under a crown.

## Context

[Vegetation](../../src/voxel_app/generation_vegetation.zig) already selects complete
trees deterministically. [Natural generation](../../src/voxel_app/natural_generator.zig)
writes their intersections into 32³ chunks. A trunk then looks like the same
`tree_trunk` that a player can place or a [blueprint](blueprints.md) can build.
A connected-component search would collect somebody's wall. A box claim would block
the path beside the trunk. Both fail even with one tree.

This specification changes [world generation](world-generation.md) R25, R27 and R31
for tree shapes, mining and generator compatibility. It also changes the shortcuts
in [extraction zones](resource-extraction-zones.md) R1/R23 and extends
[hand crafting](hand-crafting.md), [workbenches](workbenches.md) and
[food](food.md). [Warehouses](warehouses.md) keep inventory in simulation,
with derived spatial claims and a shared layout. Their complete six-level envelope
and clearance aisle would often intersect the ground or a building beside a tree.

**Scope.** Generate trees and chunks on demand. Generated trees and trees
grown from saplings share the same metadata and lifecycle.
One-time cutting orders and automatic collection from every pile
are independent. Pile deliveries may fill all six levels of each active pallet.
Growth takes 30 unobstructed world minutes. Felling takes 10 seconds for a player
or 30 seconds and 150 food for an NPC. The exact silhouettes and crafting times
below are initial playtest choices.

## Requirements

### Shape and ownership

- R1: Each living tree has one root at the lowest stem cell and one current shape.
  Generated and planted adults obey the same rules. The intact shape is
  reconstructible from `(rootX, rootY, rootZ, shapeId, quarterTurns)` using a shared,
  versioned catalog. Rotate around vertical Z at the root by 0°, 90°, 180° or 270°.
  The shape ID includes the stage. A distant view without chunk data can draw this
  shape directly, including any leaves since removed. R23 governs actual occupancy.
- R2: A shape enumerates disjoint, unique offsets tagged sapling, trunk or leaf.
  Resolve every sapling and trunk cell to one living instance, including across
  chunk faces and wrapped X. Touching is allowed. For leaves use actual occupancy
  and the current crown shapes under R23.
  A separately placed log remains ordinary wood, even flush against the trunk.
  Picking, movement, collision, placement, support checks and near rendering use the same
  occupied cells. Empty cells inside the bounding box follow ordinary rules.
- R3: Keep the biome, spawn clearance and deterministic candidate selection rules
  for natural generation. Adult trees have a vertical stem 7–10 blocks high, total
  height 9–13 blocks and a crown 5–7 blocks wide. Include several asymmetric shapes
  with lateral branches made of trunk blocks. With the root at level 1, all adult
  leaves have `dz >= 3`, leaving three levels free of foliage beside the stem on
  flat ground. Measure from the root on slopes. Reject incomplete natural shapes
  at terrain, water or finite world edges. Check the rotated shape including branches.
- R4: Living trunks, branches, leaves and piles cannot provide structural support.
  The player can climb and stand on tree blocks and build beside them using
  independent supports. Protect the soil under a root and the floor under occupied
  pile columns. Treat existing quarry cells as air for support, even before
  extraction, under [extraction R19](resource-extraction-zones.md). Reject
  digging, quarry claims and edits that would remove that
  support or take occupied cells. Reject blueprint capture of living members and
  piles with an indicated conflict. A quarry or blueprint may use otherwise legal
  empty space under a crown. Ordinary placed logs retain their support, mining,
  building, quarry and blueprint rules.
- R25: Generate trees on demand with the requested chunk. Emit their blocks and
  metadata together. A naturally generated adult uses the same record format,
  shape catalog and membership rules as a tree grown from a sapling. No growth
  timer is needed for either adult. Creating or opening a world never enumerates
  or saves the whole forest. Flat terrain generates no trees and supports planting
  with supplied saplings. This feature grants no starting inventory.
- R26: Each intersecting chunk can identify the tree by its canonical root, current
  shape ID and rotation even when the root chunk is absent. Repeated generation
  of untouched chunks from the same world inputs must yield matching blocks,
  metadata and logical identity regardless of request order. A saved chunk supplies
  both its blocks and metadata. Never reconstruct missing metadata in a saved
  chunk from the seed or by inspecting the arrangement of logs.

### From log to adult

- R5: Add `Sapling` to the player's Tab recipes and the workbench recipe list.
  Both turn exactly one `tree_trunk` into one sapling. Use 10 world seconds by hand
  or for a player batch and 30 seconds plus 50 food for an NPC batch. Apply existing
  cancellation, payment, input and blocked-output rules. A sapling can be carried,
  taken from a bench, delivered to a matching warehouse and stored there.
- R6: Plant a sapling on the top of bare or grassy soil, including soil placed by
  a player. Permit temperate and steppe locations, including the spawn clearing.
  Reject frozen and desert locations. Underground planting and growth work without
  light or sky access. No minimum distance between planted trees applies.
  Check the sapling cell, support, bounds and existing claims. Derive the adult
  shape and quarter-turn deterministically from the world seed and canonical
  root (X, Y, Z). Use the same choice for preview and planting. Filter only by
  fixed world bounds. Replanting at the same root repeats the choice, regardless
  of player, time, nearby obstacles or visit order. If no variant fits the finite
  Y/Z bounds, reject both preview and placement and keep the sapling. Otherwise
  persist the selected variant through growth.
  Warn about obstacles in the future shape, but allow planting and reserve
  only the current cell. Consume one sapling and clear grass beneath it on success.
  Prevent grass regrowth while covered.
- R7: A sapling occupies one cell. After 10 world minutes it grows into a visibly
  distinct young tree with two trunk cells and a small crown. After another 20 world
  minutes in that stage it becomes an adult. Only a successful transition starts the
  next interval. Growth uses world time, independent of observers and chunk residency.
  Pause and time spent with the world closed contribute nothing.
- R8: Before **each** transition validate the union of the next and final rotated
  masks against the current world after accounting for removal of the old stage
  under R23. A leaf retained for a neighbor remains an obstacle to new growth.
  Terrain, water, buildings, other trees including foliage, stored goods and reserved
  space such as a blueprint target, warehouse aisle or quarry block growth. Check
  the player's body against newly occupied cells. Unknown data delays the decision.
  Replace the old shape as a unit. A block replacing a removed leaf still counts
  as an obstruction. A new stage may grow foliage into an empty cell.
  A mature crown never repairs itself.
  Two competing transitions cannot acquire the same cell.
- R9: When targeted, show the stage and remaining world time until the next
  transition. At maturity show the adult stage without a countdown. If due growth
  is blocked, show the reason and highlight blocking cells. Keep the current shape,
  elapsed time and chosen variant. Retry on relevant changes and advance as soon
  as the last obstruction clears, without repeating the elapsed interval.
  With empty hands, use a 0.5-second extraction hold to recover one sapling
  and clear its timer. At commit verify the expected instance and sapling stage.
  If either has changed, cancel without granting an item or cutting the new stage.
  Replanting starts fresh. A young tree is cut under R10 and yields two logs.

### Felling and collection

- R10: With empty hands, hold extraction on any living trunk or woody branch
  cell for **10 seconds per tree**, regardless of stage, form or trunk count.
  Use the existing player hold clock, progress bar, reach at the hit and
  cancellation rules. Remove the entire tree, clear foliage under R23, retire
  growth and create one pile at the root. Hands stay empty. Count one log for
  each distinct trunk block in the current shape, including every woody branch.
  Leaves contribute zero. R11 is the only yield reduction. Ordinary placed logs
  retain their single-block timings of 3 seconds for players and 9 for quarry NPCs.
- R11: A young tree leaves two logs on one pallet at the root. For an adult,
  try a 2×1 base containing the root and one cardinal neighbor. Each pallet holds
  at most six logs. Require real floor outside quarry claims under both columns.
  Check level floor, headroom, player clearance and claims after
  removing the tree. Try every direction and every feasible split before giving
  up on storing the full yield. Never reserve future pile space or modify neighbors.
  If no second column can accommodate the overflow, felling still succeeds.
  Place six logs on the former stem and permanently discard the rest in the
  same transaction. No dropped items, inventory credit, deferred cargo or second
  pile. Discard overflow silently for both player and NPC cuts. Show no yield
  warning on hover, confirmation prompt or loss notification. See Q2.
- R12: Draw packed logs with the warehouse pallets and straps. Each occupied slot
  blocks movement and edits like warehouse cargo. Packaging is visual and yields
  no materials. Use warehouse targeting and take timing, one log per fresh Mouse1/E
  press with empty hands. Remove the last occupied slot regardless of the hit.
  Reject all puts and inbound deliveries. No configuration, balancing, manual
  dismantling or expiry. Release vacated slots and unneeded floor protection.
  The last withdrawal removes the pile and its claims immediately. Reevaluate
  exposed soil under the normal grass rules.
- R13: Felling, player takes and automatic pickups commit each resource change once.
  A stale click cannot take from a replacement pile or fell a replacement tree at the
  same coordinates. Failed edits never grant a single log as a fallback. Debug removal
  of a living trunk uses the same whole-tree operation without a timed hold.
- R23: Keep the existing single-leaf extraction with empty hands (0.5 world seconds,
  no item). Write air to that one chunk cell and preserve the tree descriptor, growth
  schedule and any cutting assignment. Release the cell for ordinary use immediately.
  Preserve the change across eviction and restart. On felling or a stage change,
  clear an actual leaf in the outgoing crown only if no other living tree's current
  shape includes a leaf there. Never erase a replacement block or recreate a missing
  leaf during cleanup. A distant approximation yields to loaded chunk data.
- R18: Every nonempty pile automatically offers its logs for pickup from creation
  until empty. Apply this to young and adult trees felled manually or by NPCs,
  anywhere in the world. Creating, stopping, completing or canceling a cutting
  order has no effect on collection.
- R24: A pile can send one log to an enabled workbench requesting `tree_trunk`
  for its selected recipe or to an enabled log warehouse with room. Use the
  quarry's 100 m supply geometry for warehouses with the root as a one-cell
  source. Prefer warehouses below their normal target, then use remaining
  capacity up to **six logs per active pallet** (Q8). R29 covers workbenches.
  At departure debit one log, pay the haul cost C at the root, reserve the
  destination and transfer ownership to the trip in one commit. Retain stock
  until a trip is feasible or a player takes it. A trip can outlive the pile.
- R29: Allow direct delivery to a workbench without an intervening warehouse.
  Count only outstanding demand for the next batch under [workbench R6](workbenches.md).
  Reserve one ingredient against present stock and inbound commitments from
  **all** suppliers. Deliver to the input handover cell. Stopped benches and
  recipes without a log input create no demand. Honor trips accepted before Stop.
  Use the routing rules in Q12.
- R30: Use the [warehouse dispatch interval](warehouse-balancing.md#dispatch-interval).
  A new pile can dispatch immediately. Each successful automatic departure
  permits the next one from that pile at least 1,000 world milliseconds later.
  Both columns and all destinations share the limit. No saved-up departures.
  Failed attempts and manual takes never consume the interval. Other piles
  dispatch independently. Preserve the deadline on save/reopen. Earlier trips
  may still be in flight.

### NPC orders and feedback

- R14: In ordinary player control, a fresh X opens a non-pausing menu with two
  choices, `Quarry` and `Cut trees`. Quarry enters the existing footprint, depth
  and confirmation flow. Shift+X opens nearby management for both kinds of work,
  retaining quarry Stop/Enable and reach. Keep spectator X removal. Cancel unfinished
  edit holds, capture menu clicks, suppress held edits until release, and preserve
  the existing draft movement and Escape rules.
- R15: For Cut trees select two opposite XY corners with the quarry's inclusive
  footprint, shortest wrapped X interval and half-world rejection. Then require
  the player to set and confirm the vertical span, even for a single layer.
  Show width × length × height, both Z limits and the striped box. Enter reviews
  the fixed box, eligible adult count and worker limit. Escape backs out without
  creating work. Only adults whose **root cell** lies inside the inclusive XYZ
  box qualify. The rest of a selected tree can extend outside it. Ignore crowns
  and branches of outside trees, saplings, young trees, loose wood and piles.
  Counts remain advisory until confirmation. See Q13 for the controls.
- R16: Each order runs once. On confirmation take a bounded authoritative snapshot
  of eligible adult tree identities. Exclude targets already assigned to an
  unfinished order. Report changed counts and reject an empty result. The box
  grants no terrain claim. Newly grown or replanted trees never enter that order.
  A manual cut before an NPC start resolves that target without paying for NPC
  cutting. Overlapping orders cannot duplicate work. See Q3.
- R17: New orders are enabled. Each NPC starts a separate cut on a distinct adult
  and pays **150 food** at that root once on acceptance, regardless of size or
  eventual yield. Use the 60 m local food and fair-turn rules. Without food leave
  the target pending. Manual felling costs no food. Each accepted cut protects
  its target and takes **30 world seconds**. Preserve each paid deadline across
  pause and save/reopen. No destination is required. Hauling has its own cost and
  schedule. Publish each active worker and progress. Finish under R10–R12 and R23
  even when nobody watches.
- R28: Limit simultaneous NPC cuts per order to `max(1, floor(pow(X * Y, 0.6) * 0.4))`.
  X and Y are the inclusive footprint dimensions in blocks after wrapping.
  Selected height filters roots and never increases the worker limit.
  Use the original confirmed area throughout the order. Each accepted unfinished
  cut occupies one slot. Completed cuts release slots. Haulers and manual cuts
  use none. Food and remaining targets can reduce actual concurrency. Show the
  limit in the review and use the same calculation on the authority. Even a
  1×1 footprint with an eligible adult can be confirmed (Q11).
- R31: Start cuts in a sweep from the first selected XY corner toward the
  opposite one. Give each open slot the earliest remaining target that can pay
  for its cut. Skip unfunded targets temporarily and reconsider them in their
  original order when food becomes available. Keep accepted cuts running. Save
  the selection direction so reversing the first corner reverses the sweep.
- R19: Shift+X lists nearby quarries and cutting orders. For each cutting order
  show remaining trees including in-progress targets, working lumberjacks versus
  limit, missing food and Stop/Enable. Stop blocks new cuts while paid cuts finish.
  Allow cancellation of an unfinished order. Release unstarted targets immediately,
  block new starts and let accepted cuts finish once. Retire the order when it has
  no pending or active cuts. Collection never delays retirement.
- R20: Always draw confirmed frames in view during ordinary play, including outside
  selection mode. Use yellow stripes for enabled quarries, green stripes for enabled
  cutting areas and gray stripes for stopped work of either kind. No visibility
  toggle. Draw permanent quarry bounds even after exhaustion. Keep the full
  selected cutting box at its fixed Z limits through food waits and Stop until
  completion or cancellation. Distinguish drafts visually. Restore bounds and colors after
  resubscription and reopening. Frames never intercept clicks.

### Persistence and publication

- R21: Save only changed chunks, including their tree metadata. Loading or viewing
  an untouched chunk does not dirty it. Capture every affected chunk together
  with growth, inventory, pile stock and dispatch deadlines, ordered targets,
  paid work, cargo and destination reservations. A change of
  shape or removal must update every intersecting chunk, including unloaded
  portions and chunks where only metadata changes. Preserve explicit empty
  overrides. A crown loaded first cannot resurrect a cut tree. A new tree at
  the same root receives a fresh identity.
- R27: Require save format **30** for both writing and minimum readable version
  and generator **ID 2, version 2** for both playable profiles. Reject older base
  files, journals and unsupported generator descriptors before gameplay.
  Reject malformed saved tree metadata before exposing the affected chunk.
  An explicit empty tree list is valid. No migration of earlier worlds.
- R22: Publish coherent changes to all affected near chunks and invalidate chunk-based
  surfaces and exposed neighbor faces. A descriptor-only distant view may omit
  leaf edits. It must still reflect stage changes and whole-tree removal. A stale
  replica cannot authorize an edit.
  Recover missed revisions from a current baseline. Reject an unknown catalog
  version or shape ID before using it for geometry. Preserve the compact R1
  description separately from command identities and subscription revisions.

## Clarifications

- Q1: Must players be able to trim individual leaves?
  A1: Preserve single-leaf removal. A leaf in a reused cell may stay with either
  crown. R23 gives it to the surviving crown so cleanup needs no growth history
  or random choice. A distant view may still show an intact crown.
- Q2: What happens when a second pallet cannot fit?
  A2: CONFIRMED. Felling always succeeds spatially. A full six-block root
  column fits inside every adult stem. Destroy excess logs permanently if none
  of the four neighbors can hold the balance. A young tree always fits.
- Q3: Is a cutting area a one-time order or a continuing forestry zone?
  A3: CONFIRMED. One pass over the adults present on confirmation. A future
  recurring mode could let NPCs replant and wait for full maturity before cutting.
  No such mode or automatic replanting ships in this version.
- Q4: Who collects the logs?
  A4: CONFIRMED. All piles participate in automatic collection. A player can
  also take any log still in stock, including the last one.
- Q5: Should planting fail when a future crown is blocked?
  A5: CONFIRMED. Plant if the sapling fits on eligible soil. Test the next and
  adult shapes before each transition. Preserve progress while blocked.
- Q6: What can the player recover before maturity?
  A6: CONFIRMED. Uproot a sapling for one sapling or cut a young tree for two
  logs. The first stage takes 10 world minutes and the second takes 20 more.
- Q7: Does a new order affect piles already lying inside the footprint?
  A7: RESOLVED by Q4. Existing piles already offer their logs. Designation neither
  enumerates piles nor changes their deliveries. A pile alone cannot start an order.
- Q8: When is a receiving warehouse full for this purpose?
  A8: CONFIRMED. Pile deliveries can fill all six levels per active pallet.
  For one active pallet with four logs, two more fit if there are no reservations.
  Apply [warehouse R12](warehouses.md) and check `canAdd(1)` at departure,
  including incoming cargo and refund commitments. This exception applies only
  to pile collection. Ordinary quarry supply still stops at its normal target.
- Q9: When does a generated tree acquire metadata?
  A9: CONFIRMED. When a chunk needs it, the generator emits the same descriptor
  that growth would produce. Untouched chunks remain reproducible on demand.
  Saved changes take precedence. The version gate removes the need to infer
  metadata for old saves.
- Q10: Which actions use the new durations?
  A10: CONFIRMED. Whole-tree felling takes 10 seconds for players and 30 for
  NPCs. Leaf trimming, taking a packed log, mining construction wood and crafting
  keep their separate timings.
- Q11: What if the area calculation rounds down to zero?
  A11: CONFIRMED. Every valid cutting order allows at least one lumberjack.
  The usual target, food and Stop/Enable rules still apply.
- Q12: Which destination gets the next log when a bench and a warehouse both need it?
  A12: Serve ready workbench demand first, following the existing
  [direct delivery preference](direct-workbench-deliveries.md#choosing-a-shipment).
  Reuse the 100 m warehouse-to-workbench reach test with the root center as
  the supply point. Rotate among eligible benches. A blocked or unfunded offer
  cannot prevent an affordable warehouse trip.
- Q13: How does the player specify height?
  A13: The first corner keeps the clicked XY. On ground, the first layer is
  immediately above the clicked surface. On a living tree use its root Z.
  After fixing XY, vertical mouse movement extends the opposite face above or
  below that layer. A third click fixes the height. A one-layer box is valid. No automatic extension to
  the full height of the world.

## Acceptance Criteria

- AC1: GIVEN each intact shape and turn WHEN reconstructed from R1 alone THEN client and authority agree on every occupied cell and role.
- AC2: GIVEN a fixed forest sample WHEN generated in opposite chunk orders across XYZ boundaries and the X seam THEN the same complete trees appear once, with no shared cells.
- AC3: GIVEN all rotated adult forms WHEN measured from level one THEN stems span 7–10 levels, total heights 9–13, widths 5–7 and the first leaf is at level four or above.
- AC4: GIVEN a supported player log beside a trunk inside its bounding box WHEN either is mined THEN the other remains intact.
- AC5: GIVEN living wood WHEN used as sole support, captured alone in a blueprint or included in a quarry THEN the operation fails while ordinary placed logs retain their rules.
- AC6: GIVEN one log WHEN each crafting path finishes separately THEN it consumes exactly one log and produces one usable sapling, including after a blocked bench output clears.
- AC7: GIVEN a carried sapling WHEN planting succeeds on grass or fails on an occupied root THEN only success consumes the item and clears the grass.
- AC8: GIVEN an unobstructed planting WHEN 10 and then 20 more world minutes elapse unobserved THEN the two successive stages appear with the original adult choice and turn.
- AC9: GIVEN a wall, terrain, claim or neighboring leaf in a future occupied cell WHEN growth is due THEN the current stage survives unchanged and identifies the blocker.
- AC10: GIVEN overdue growth WHEN the last obstruction clears THEN exactly one transition occurs without restarting its wait or leaving old leaves.
- AC11: GIVEN two due crowns sharing one future cell WHEN both try to grow THEN at most one enters that cell and the other remains eligible to retry.
- AC12: GIVEN a recovered sapling WHEN its former deadline passes THEN no ghost tree appears.
- AC13: GIVEN an adult with space for two pallets WHEN a lateral branch is cut THEN the whole tree yields one log per distinct stem and branch block, the player's hands stay empty and its exclusive foliage disappears.
- AC14: GIVEN a living crown WHEN one leaf is removed THEN only that cell becomes air, hands stay empty and the tree descriptor stays unchanged.
- AC15: GIVEN ten wood blocks and no valid second pallet WHEN felled manually or by an NPC THEN six logs remain at the root and four are destroyed permanently, including across save and reopen.
- AC16: GIVEN a partly emptied pile WHEN a player or courier tries to deposit THEN stock and carried material stay unchanged.
- AC17: GIVEN one remaining log WHEN a courier and a player race to take it THEN one succeeds and the pile, packaging and claims disappear once.
- AC18: GIVEN normal player input WHEN X opens either tool or G is pressed THEN only X offers the two choices and Quarry retains depth selection.
- AC19: GIVEN a wrapped hillside selection WHEN confirmed THEN only unassigned adults rooted inside the inclusive XYZ bounds enter the order, including roots on either Z limit.
- AC20: GIVEN a confirmed order WHEN a new adult grows inside or a cut root is replanted THEN neither new tree is targeted by that order.
- AC21: GIVEN one paid cut WHEN Stop or a manual cut arrives THEN the accepted cut finishes once, no extra food is spent and no next cut starts while stopped.
- AC22: GIVEN adequate cutting food and no wood destination WHEN work finishes THEN the frame retires and a later warehouse can collect the remaining stock, one paid trip per log.
- AC23: GIVEN a stopped cut area and an exhausted quarry WHEN leaving and returning to the region THEN both frames return and only completing or canceling the cut order removes its frame.
- AC24: GIVEN blocked growth, a paid cut, a partially emptied pile and cargo in flight WHEN saved and reopened THEN time closed adds no progress and no stock, payment or task is duplicated.
- AC25: GIVEN a felled seam-crossing tree WHEN a crown chunk loads first after eviction or restart THEN no orphan leaves appear and a stale cut cannot affect a replacement.
- AC26: GIVEN a player standing in a future growth cell WHEN growth is due THEN no solid block appears inside the player and growth can resume after they leave.
- AC27: GIVEN an unknown shape or catalog version WHEN a baseline or save is read THEN it fails explicitly before exposing incorrect occupancy.
- AC28: GIVEN a fresh player hold WHEN the aim moves off the trunk before completion THEN the entire tree survives, hands remain empty and no pile appears.
- AC29: GIVEN a planted tree on a quarry's proposed top layer WHEN only the supporting soil would be removed THEN designation fails even though the trunk lies above the box.
- AC30: GIVEN an unfinished hold WHEN opening and dismissing X THEN no edit replays, Shift+X still reaches nearby orders and spectator X keeps its separate action.
- AC31: GIVEN an order waiting for food WHEN exactly 150 food becomes available to its cutters THEN one cut starts without another designation and the full 150 is spent once.
- AC32: GIVEN a world with no cutting orders WHEN the player cuts an isolated tree near a warehouse with room and sufficient food THEN automatic pickup starts.
- AC33: GIVEN one pending adult on a wrapped boundary WHEN the player cuts it before NPC acceptance THEN the order ends, no cutting fee is charged and its pile still gets automatic pickup.
- AC34: GIVEN a pile straddling a cutting boundary WHEN the order stops and is canceled THEN the pile remains a single pickup source with its remaining stock.
- AC35: GIVEN a full warehouse and an eligible pile after order completion WHEN the world reopens and a slot becomes free THEN pickup resumes without a new order.
- AC36: GIVEN a tree that matures after confirmation WHEN a player cuts it inside the unfinished order THEN its pile qualifies for pickup even though NPCs never target that tree.
- AC37: GIVEN a cleared leaf in a different chunk from the root WHEN evicted and reloaded after saving THEN the cell stays empty even though a distant preview may show the complete crown.
- AC38: GIVEN a supported player block replacing a leaf and enough pile space WHEN the tree is felled THEN the block survives and the pile contains the full trunk yield.
- AC39: GIVEN a new leaf of B in a hole cut in A's crown WHEN A is felled first THEN B keeps its leaf.
- AC40: GIVEN a block replacing a young leaf in the future trunk path WHEN adulthood is due THEN growth waits and the replacement stays intact.
- AC41: GIVEN a pile already supplying a warehouse WHEN an order is confirmed around it THEN its stock, pickup registration and in-flight deliveries are unchanged.
- AC42: GIVEN one active pallet with four logs and one incoming reservation WHEN two eligible piles compete for space THEN only one further log can depart.
- AC43: GIVEN a new leaf of B in a hole cut in A's crown WHEN B is felled first and the chunk reloads THEN the existing leaf remains with A.
- AC44: GIVEN an existing leaf covered by two current crowns WHEN both trees are cut in either order THEN the last cut clears the leaf.
- AC45: GIVEN one active pallet with four logs and no reservations WHEN a nearby pile offers three logs with enough food THEN two can depart one second apart and the third waits for space.
- AC46: GIVEN a leaf removed from a cell covered by two crowns WHEN one tree is felled THEN the cell stays empty.
- AC47: GIVEN a reachable living trunk WHEN the player holds extraction THEN no cut is submitted before 10 seconds and the first update reaching 10 seconds submits exactly one cut.
- AC48: GIVEN an accepted NPC cut WHEN 29,999 world milliseconds have elapsed THEN the tree remains and no pile has been created.
- AC49: GIVEN an NPC cut saved after 12 world seconds WHEN it resumes for 18 more world seconds THEN the cut completes once at its original deadline without another payment.
- AC50: GIVEN an ordinary placed log WHEN extracted by a player or quarry NPC THEN its single-block duration remains 3 or 9 seconds respectively.
- AC51: GIVEN a new natural world WHEN created and opened without requesting a remote region THEN no trees in that region are enumerated or written to the initial save.
- AC52: GIVEN an untouched tree across a chunk boundary WHEN its crown chunk is generated before its root THEN both chunks expose the same instance and descriptor as in the reverse request order.
- AC53: GIVEN a tree cut, its pile emptied and another tree planted at the same root WHEN recovering the journal and later reopening the compacted base THEN only the replacement instance survives.
- AC54: GIVEN a format 29 base, an older journal or a generator version 1 descriptor WHEN opening the world THEN the incompatible input is rejected without migration.
- AC55: GIVEN a saved chunk with malformed tree metadata WHEN loading it THEN the loader reports an error without substituting generated trees.
- AC56: GIVEN a flat test world and a player supplied with one sapling WHEN it is planted and matures THEN its adult metadata uses the same schema as a generated adult.
- AC57: GIVEN an allocation failure while producing tree metadata WHEN a chunk request fails THEN no partial blocks or descriptors are published and a retry produces one consistent result.
- AC58: GIVEN an untouched forest chunk WHEN viewed, evicted, saved and requested again THEN viewing creates no persistent override and the regenerated blocks and descriptors agree.
- AC59: GIVEN a tree whose crown reaches an unloaded chunk WHEN felled and saved before the player visits that chunk THEN its first subsequent load shows neither leaves nor a stale tree reference.
- AC60: GIVEN a saved chunk with a pruned tree and a placed log WHEN reopened THEN its stored blocks and descriptors load together without regenerating lost leaves or claiming the log.
- AC61: GIVEN an order spanning loaded and unseen chunks WHEN selecting targets THEN each eligible root is counted once and previously cut trees stay absent.

- AC62: GIVEN bare player-placed soil in an unlit cave with adequate clearance in a temperate region WHEN planted THEN the sapling matures in 30 world minutes without sky access.
- AC63: GIVEN soil in a desert or frozen region WHEN planting is attempted THEN placement fails without consuming the sapling.
- AC64: GIVEN two close roots whose rotated stage masks fit WHEN planted and grown THEN no additional spacing rule prevents either tree from maturing.
- AC65: GIVEN a wall intersecting only the adult crown WHEN the sapling reaches ten minutes THEN the first transition waits and targeting shows its stage, zero time remaining and the highlighted obstruction.
- AC66: GIVEN the same blocked plant WHEN the wall is cleared THEN the young tree appears without another ten-minute wait and its countdown starts at twenty minutes.
- AC67: GIVEN a sapling and a young tree WHEN separately harvested THEN the former returns one sapling to the hand and the latter creates a two-log pile.
- AC68: GIVEN ten wood blocks and a clear adjacent floor WHEN cut THEN the preferred pile contains two five-high columns.
- AC69: GIVEN ten wood blocks and only four levels of clearance on one neighboring pallet WHEN cut THEN the pile uses 6+4 with no discarded logs.
- AC70: GIVEN a living tree WHEN the player climbs and stands on it THEN movement succeeds while a placement relying on that tree for structural support fails.
- AC71: GIVEN ample food and enough distinct targets WHEN orders of 1×5, 3×5, 10×10 and 25×125 run independently THEN at most 1, 2, 6 and 50 cuts respectively can run at once and each limit can be reached.
- AC72: GIVEN a 10×10 order with six simultaneous cuts and 900 food at acceptance WHEN saved and reopened THEN six distinct paid targets resume with their original deadlines and no additional debit.
- AC73: GIVEN an enabled order with active and pending targets WHEN canceled THEN pending assignments are released immediately, accepted cuts finish once and no new cut starts.
- AC74: GIVEN a quarry and a cutting order in view WHEN ordinary play resumes THEN their yellow and green striped frames remain visible without tool selection and each turns gray when stopped.
- AC75: GIVEN a cutting order with six active cuts and three pending targets WHEN Shift+X opens THEN it shows nine trees remaining, six working NPCs and the order limit.
- AC76: GIVEN adjacent cuts competing for one second pallet location WHEN both complete in one batch THEN the second result respects the first pile's claims and neither duplicates stock.
- AC77: GIVEN separate 1×1 and 2×2 cutting drafts with an eligible adult and sufficient food WHEN reviewed and confirmed THEN each shows a limit of one and starts one cut.
- AC78: GIVEN a tree on an isolated ledge and 149 food WHEN an NPC attempts to start THEN no debit or job occurs until 150 is available, and the final six-log yield does not reduce the fee.
- AC79: GIVEN a fresh pile and funded demand at time t WHEN the scheduler runs at t THEN the first trip can depart immediately and the next can depart at t + 1,000 ms, never earlier.
- AC80: GIVEN a two-column pile that just sent a log to a bench WHEN a warehouse requests another 500 ms later THEN neither column can send it yet but a manual take can succeed.
- AC81: GIVEN a pile saved 300 ms after dispatch WHEN reopened THEN it must wait the remaining 700 world milliseconds even if the prior trip has arrived.
- AC82: GIVEN no warehouse and an enabled bench needing one log WHEN a nearby pile supplies the recipe THEN it reserves one input and other suppliers see zero unmet log demand until consumption.
- AC83: GIVEN a stopped bench or a recipe that uses no logs and no eligible warehouse WHEN a pile becomes available THEN no trip starts and the pile remains collectible.
- AC84: GIVEN the last log in a pile WHEN it departs for a bench and the world reopens mid-trip THEN the pile stays gone and one log arrives at the reserved input.
- AC85: GIVEN an adult with no second pallet position WHEN the player targets and cuts it THEN six logs remain without a warning, confirmation or loss notification.
- AC86: GIVEN a seed and canonical root WHEN previewing and replanting from either side of the X seam after unrelated edits THEN the same adult shape and rotation are chosen for each fresh instance.
- AC87: GIVEN two adult roots with identical XY on different floors WHEN a single surface layer is confirmed THEN only the surface tree is selected even if underground foliage enters the box.
- AC88: GIVEN a fixed footprint WHEN the player adjusts height THEN the box and eligible count update, the worker limit stays fixed and submission waits for height confirmation.
- AC89: GIVEN eligible roots on a wrapped row WHEN the player selects the opposite starting corner THEN the start order reverses and is preserved after save/reopen.
- AC90: GIVEN an unfunded first target WHEN a later target is affordable THEN work starts there and the skipped target regains priority on the next free slot once funded.
- AC91: GIVEN two idle piles with sufficient demand WHEN each can send again THEN each may send one log immediately and neither may burst after waiting.
- AC92: GIVEN eligible soil too close to a finite world edge for any adult variant WHEN previewing and attempting placement THEN both reject the location and the sapling stays in hand.
- AC93: GIVEN a sapling that grows during a 0.5-second uprooting hold WHEN the request commits THEN the young tree survives and no item is granted.
- AC94: GIVEN a replacement sapling at the same root WHEN an old uprooting request arrives THEN the replacement and its timer remain unchanged.
- AC95: GIVEN intact soil inside an existing quarry and free space just above it WHEN planting is attempted THEN the support is rejected and the sapling stays in hand.
- AC96: GIVEN only one neighboring pile location with floor inside an existing quarry WHEN the adult tree is cut THEN only the six-log root column remains and the quarry keeps its claim.

## Constraints

- Follow the [design principles](../../DESIGN_PRINCIPLES.md). Simulation wins conflicting
  edits. Recheck exact ownership, stock and occupancy at commit. Visual delay is
  acceptable. R11 explicitly destroys overflow when only one pallet fits. All
  other losses, duplicate credits and partial multi-chunk edits are forbidden.
- Bound work by requested chunks, local generation dependencies, touched shapes,
  active deadlines and selected order footprints. No whole-world vegetation pass
  at creation, save or reopen. No global per-tick scan, permanent timer per mature
  tree or requirement that a player keep the area loaded.
- Follow [development save policy](../../docs/persistence.md#development-and-release-policy).
  Apply R27 in base and journal readers, writer, generator descriptor validation
  and preparation reports. The [format implementation](../../src/voxel_app/persistence/format.zig)
  requires format 30 and generator ID 2, version 2. The Zig package version is
  independent of save compatibility.

## Out of Scope

New species, seasons, recurring forestry, NPC planting, tools and falling-tree physics,
individual branch cuts, leaf regrowth within a stage, exact distant pruning without
chunk data, general warehouse redesign, terrain-aware NPC routes, a multiplayer
transport and migration of pre-feature development worlds.

---

## Plan

### Approach

Keep a logical root record through adulthood and
materialize its exact mask into chunk block arrays. No special block has to be loaded
to look up a remote branch. World-data owns tree identity and geometry. Simulation
owns deadlines, orders, paid cuts, stock and deliveries. Commit their transitions
on the existing service executor.

| Representation | Building beside a tree | Felling and cost |
| --- | --- | --- |
| Virtual tree with exact occupied cells | Works with a sparse mask. A solid box fails R2. | Saves generated voxel writes. Requires composition for lighting, meshing, collision, targeting, support and terrain queries. |
| Root record and materialized cells | Ordinary occupancy checks still work. | The shape bounds the membership checks at felling. Costs local references and a bounded multi-chunk write per transition. |
| Discard the adult record | Ordinary occupancy checks still work. | Adjacent placed logs and touching crowns cannot be assigned reliably. Reconstructing a compact descriptor after edits would require additional provenance. |

**Generate blocks and metadata together.** Keep the existing
`NaturalColumn.init` → `vegetation.collect` → `generateData(chunk_z)` path.
The column already selects complete trees, including candidates rooted just
outside its footprint. For each accepted tree intersecting the requested Z slice,
pass the canonical root, shape and turn through the same descriptor and cell
writer as a grown tree. Emit the local block intersection and a descriptor
reference into the prepared chunk. Publish them together in `tryGenerateChunk`.
No first-load pass over other columns or change to initial world creation is needed.

**One tree across chunk boundaries.** Use the canonical root in this world for
the identity of an untouched generated instance. A planted instance has a distinct
lifetime ID so stale actions cannot hit a replacement. The root chunk owns the
logical record. Other intersecting chunks carry enough immutable information
to resolve hits without loading the root. A crown-first request can therefore
return immediately. Reconcile repeated references by identity. Never create a
second timer, cutting target or yield. Use the same rotated offsets in point
queries, soil cover checks, column height bounds and generation.

**On-demand selection.** Enumerate roots only for XY columns touched by the
requested order. Use the generator's bounded column results for untouched terrain.
For any root chunk with a resident edit or saved override, use its actual root
records instead, including planted trees at other elevations. Read changed chunks
through the existing chunk index. Filter by the inclusive root Z limits, count
roots once and ignore crown references. Run discovery in bounded batches and
revalidate the scanned chunk revisions before confirming. Keep confirmation
in the ordered command prefix for saves. Preview can complete independently
and reports an advisory count and worker limit. Use the quarry's selection
size budgets and limit an order to 4,096 eligible roots. Confirmation reports
the authoritative count and its change from the reviewed count.

**Cutting direction.** Keep the first corner as well as the normalized bounds.
Measure nonnegative horizontal offsets u and v from that corner toward the
opposite corner, unwrapping X along the selected interval. Sort by increasing
`(u + v, v, rootZ, instanceId)`. This clears successive diagonals. For a 3×2
box the local XY order is (0,0), (1,0), (0,1), (2,0), (1,1), (2,1).
Assign the earliest affordable targets in that order. Park unfunded entries
until local food changes, retaining their ranks. Free slots can serve later
targets immediately.

**Planted shape.** Use a dedicated deterministic hash of the world seed and
canonical root coordinates. Select among fitting (shape ID, turn) pairs in
stable catalog order with fixed salts. Use one shared function for preview and
placement. Persist the result and keep the lifetime ID separate from this choice.

**Save local changes.** For a shape change or cut, acquire the chunks touched
by the old and new shapes, including any unloaded portions. Apply the edit to
the latest state, update the corresponding descriptor references and mark each
changed image dirty. A chunk that loses its last tree retains its new image even
when it becomes empty. This lets ordinary chunk persistence prevent regrowth
without a separate global list of felled trees. Discard any late generation result
that would overwrite a committed edit.

**Felling time.** Select the living-trunk action before ordinary material timing.
Share one 10-second duration with the player progress bar and use the existing
3× NPC multiplier for a 30,000 ms job. Keep the base material timing for built
wood. Charge the NPC cutting fee at acceptance and the independent trip cost
only when a log departs.

**One geometry definition.** Precompute rotated occupied offsets, column minima,
bounds and wood counts. Replace the fixed 5×5×8 loops, two-cell search margin
and height shortcuts in point queries, candidate collection and chunk generation.
For natural generation retain the existing one-block gap between horizontal
crown bounds using each shape's actual radius. Planting has no such gap rule.
The largest radius is three. Include roots up to three columns beyond each chunk
face in X and Y and keep the extra candidate border for priority comparisons.

The initial catalog uses the shapes below. Levels start at one. Each side branch is a
horizontal run from the stem on the indicated level. Rotate it with the crown.
Crown widths describe centered square slices from bottom to top. Exclude all
wood cells from leaf slices. Trim corners on width-seven slices. A catalog check
must prove unique cells, connected wood, three clear lower levels beside the
stem, valid dimensions and total wood within two pallets.

| Form | Vertical stem | Branch before rotation | Crown levels | Widths | Logs |
| --- | --- | --- | --- | --- | ---: |
| Sapling | Single planted model | None | — | — | 0 |
| Young | 1–2 | None | 3 | Center and four cardinal neighbors | 2 |
| Compact | 1–7 | None | 4–9 | 3, 5, 5, 5, 3, 1 | 7 |
| Fork | 1–7 | 1 east at level 6 | 5–10 | 3, 5, 5, 5, 3, 1 | 8 |
| Broad | 1–8 | 1 west at level 6 | 5–11 | 3, 5, 7, 7, 5, 3, 1 | 9 |
| Spreading | 1–8 | 1 east at level 7 and 1 north at level 8 | 6–12 | 3, 5, 7, 7, 5, 3, 1 | 10 |
| Tall | 1–10 | None | 7–13 | 3, 5, 5, 5, 5, 3, 1 | 10 |

To vary the silhouette, remove the two east corners of the widest slices of Fork
and the two easternmost cells at Y = ±2 of each width-seven slice of Spreading.
Assign stable IDs. Start with equal adult weights and measure the actual height
distribution after clearance rejection.

**Example of exact occupancy.** On Broad, offset `(+3,+3,+6)` is a trimmed
corner. A supported block there survives growth and felling. At `(+2,+3,+6)` it
would delay growth. At `(+1,0,0)` it affects only the second pile column.

**Pack the yield.** For N logs try a balanced split, giving the root the extra
log when N is odd. Try the four cardinal neighbors in stable order for that split
before raising the root column by one and trying again, up to six. For ten logs
try 5+5, then 6+4. If neither works, keep six and destroy four. Never treat
missing chunk data or an allocation failure as lack of space. Derive the layout
from the chosen root column height and remaining stock. Empty the neighbor first,
then the root. Preserve the split across saves. Commit initial stock and any
loss once. A second cut in the same batch must see the first pile's claims.

**Lookups and edits.** Store a short list of intersecting descriptors for each
resident chunk. Test a hit against inverse-rotated offsets, using the shortest X delta.
Resolve membership before generic mining prediction or support validation. Use an
explicit living-stem material internally where material-only readers would otherwise
grant support or yield a log. Preserve `tree_trunk` for cargo and built wood.

**Edited chunks win.** Follow [world persistence R3–R5](world-persistence.md).
When a saved image exists, load its blocks and descriptors as one revision.
Only a missing override permits ordinary generation. A leaf edit changes the
local block image and normal dependencies such as nearby surfaces and growth
checks. Keep the descriptor intact. Rebuild lookup references without writing
cells. Include the soil below a root in grass invalidation across chunk boundaries.

**Reused leaf cells.** Check only actual leaves at the outgoing shape's leaf
offsets. Use the chunk's intersecting descriptors to test whether any other current
crown covers that offset, including across wrapped X. If so, keep the leaf. Otherwise
clear it. For a batch of removals use the surviving crowns, so two trees removed
together cannot leave orphan foliage. An explicit player leaf edit always clears
the cell once.

For example, B can grow into a hole the player cut in A. After either tree is cut,
the survivor keeps that leaf even if it originally belonged to the other tree.
This small visual discrepancy is acceptable. It cannot create a block from air,
change log yield or outlive both trees. No leaf history or growth-order field is
needed. Growth still checks actual occupancy before writing any new cell.

For each transition prepare the union of old cells, new cells, supports and any pile.
Load missing authoritative data, reserve allocations, revalidate instance and claims,
then commit or discard the whole change. Queue resulting local changes for grass,
recognition, blocked plants and surface publication. A 7×7×13 shape intersects at most
eight 32³ chunks, excluding neighbor invalidations. Treat a missing trunk as a
consistency failure. Missing leaves are ordinary edits.

**Scheduling.** Keep a due queue only for growing plants. On focus, use the
stage deadline and world clock for the countdown. For blocked plants compute
the current conflicts for highlighting on demand. Do not scan every tree for
HUD updates. For a blocked plant,
watch one confirmed obstruction at a time and revalidate the entire mask on wakeup.
Rebuild watches for overdue plants on restore. Use a bounded retry for transient
player overlap or unavailable data. No wakeup may be lost between checking and
waiting. Skip obstructed or unfed work when other targets are ready. Batch local
changes and new starts with existing food turns.

**Concurrent cuts.** Derive the limit once per confirmed footprint. The exact
floor is the largest nonnegative integer k satisfying
`3125 × k⁵ ≤ 32 × (X × Y)³`. Apply `max(1, k)` to obtain the worker limit.
Use checked wide integers to avoid rounding below an integer threshold.
A 25×125 area permits 50 workers.
One order takes one food turn per pass, then requeues while it has open slots
and affordable targets. Reserve one target and pay for one cut atomically.
Do not prepay the full order. Disjoint cuts can finish together. Revalidate
overlapping pile footprints at commit. Keep accepted jobs and their deadlines
independent of the visible NPC models.

The executor shares its admission budget and food rotation with other work.
One order owns one turn, and each waiting root has a local payment watch.
A food change makes the affected ranks eligible again. The scheduler checks the
earliest eligible rank without rescanning the roots still waiting for food.
At most eight paid completions are attempted per executor pass. An individual
cut that needs a cold chunk, a captured image or temporary capacity keeps its
original paid deadline while waiting for a bounded retry. Other due cuts can
proceed.
Reopening rebuilds the ready and deadline queues from the saved order and its
paid jobs. The felling commit registers each new pile in the ordinary pickup
scheduler as it removes the tree and resolves the cut.

**Pickup lifetime.** Register one stock source per pile. Use the existing
`warehouse_haul_jobs.dispatch_interval_ms` interval for all its trips. A new
pile is ready immediately. Set its next departure from the actual accepted
start. Wake blocked piles on deadline, local food, warehouse capacity and
workbench recipe, mode or demand changes. Restore active sources and deadlines
even with no cutting orders. Removing the last log unregisters the source.
Accepted deliveries retain their own cargo, schedule, pickup coordinates and
destination reservation even if the source ID no longer resolves.

**Destinations.** Use the root cell for pickup and local payment. For workbenches
use `workbench_jobs.reach` and the inbound handover cell. Submit offers to the
same ingredient allocation as other direct suppliers, rechecking unsatisfied
demand and input space before committing. For storage reuse `quarry_supply.zig`
geometry with a separate eligibility check. Its normal selector and
`prepareQuarryDelivery` require demand and would strand overflow stock. Only the
winner of a reservation can debit a log, pay food or advance the pile deadline.

The executor gives pickup a share of the existing automatic-start budget. It
scans local bench and warehouse indexes one candidate at a time, and coalesces
destination changes by spatial bucket. Busy areas can take multiple executor
turns to match. Each pile cycles through eligible bench IDs. Within each
warehouse tier it chooses the nearest affordable store by center distance.
Unfunded offers wait on the existing local food index at the pile root.
Recovery rebuilds these lookup cursors and keeps the saved stock, deadline and
paid cargo authoritative.

**Orders and presentation.** Reuse quarry XY selection and the existing
`Bounds` volume and chunk budgets. Extend the draft with a signed height
adjustment for cutting. Set `minZ = min(anchorZ, endZ)` and
`height = abs(endZ - anchorZ) + 1`. Clamp to finite Z limits and validate
before review and again at confirmation. Keep quarry depth controls unchanged.
Cap targets per order (initially 4,096). Reject excess with a smaller-area hint.
Keep target claims separate from spatial claims. Stream confirmed boxes
independently of active workers. Use the same bounds for preview, validation,
management reach and persistent striped frames. Reserve drawing capacity for
the active draft and batch confirmed boxes separately with R20 colors.

The regional job stream publishes cutting-order summaries in every chunk the
confirmed box intersects. Paid lumberjacks have separate identities and attach
to their root chunks. Both use the existing paged baseline, bounded history,
single observer package lease and resync protocol. One summary per order is
visible in the client cache even when several subscribed chunks reference it.
The summary carries the original bounds, remaining targets, paid worker
count, area limit, stopped state and count of pending roots still waiting
after a failed local food check. A food wake makes those roots eligible to
retry. The executor coalesces wakes within a publication turn. Reopening
restores paid schedules, bounds and mode. The scheduler rediscovers food
waits on its next attempts.

Confirmed quarry boxes use permanent claim metadata, including exhausted
claims. The world overlay culls confirmed frames against the nearest periodic
image of the whole box and batches their occluded rails separately from the
draft. A small marker and gauge visualize each paid lumberjack at its root
using the common simulation clock. A full gauge stays visible until the
authority commits completion. Cancellation retires the box immediately from
authority while any paid lumberjack remains observable until completion.

### Affected Components

Paths below are relative to [src/voxel_app](../../src/voxel_app/) unless specified.

| Area | Existing integration points |
| --- | --- |
| Shapes and generation | `generation_preparation.zig`, `generation_settings.zig`, `generation_hash.zig`, `generation_vegetation.zig`, `natural_generator.zig`, `world_generator.zig`, `generation_vegetation_tests.zig` |
| Materials and edits | [voxel_chunk.zig](../../src/engine/voxel/voxel_chunk.zig), `block_rules.zig`, `block_collision.zig`, `blueprint.zig`, `quarry_support.zig`, `extraction_timing.zig`, `player_interaction.zig` |
| Craft and inventory | `hand_crafting.zig`, `workbench_production.zig`, `workbench_jobs.zig`, `workbench_freight_scheduler.zig`, `direct_workbench_allocation.zig` |
| Piles and work | `warehouse_layout.zig`, `warehouse_client.zig`, `warehouse_reach.zig`, `warehouse_state.zig`, `warehouse_haul_jobs.zig`, `quarry_supply.zig`, `food_payment.zig`, `food_turns.zig` |
| Commands, saves and clients | `world_chunk_data.zig`, `world_data_service.zig`, `world.zig`, `persistence/format.zig`, `persistence/storage.zig`, `regional_job_stream.zig`, `regional_job_client.zig` |
| Controls and bounds | `main.zig`, `extraction_tool.zig`, `extraction_zone.zig`, `extraction_zone_stream.zig` |

### Data Model Changes

| Authoritative fact | Representation |
| --- | --- |
| Tree descriptor | Shared by generated and grown trees. Canonical root, current shape ID and quarter-turn. Instance identity is separate from geometry. |
| Chunk metadata | Root records and immutable references for intersecting shapes alongside the blocks. Changed images persist both, including explicit empty results. Untouched chunks remain disposable. |
| Growth | Instance, future adult shape, next due world time and waiting state. Remove on maturity or removal. |
| Log pile | Unique ID, root, optional neighboring direction, initial root column height, stock and earliest next automatic departure. Manual collection depends only on available stock. |
| Cut order | ID, inclusive wrapped XYZ box, first corner, mode, ordered pending target identities and active cuts keyed by target with paid starts and deadlines. Derive the limit from X and Y and active count from jobs. |
| Cargo | Paid delivery with durable pickup position, warehouse slot or workbench input reservation and arrival time, independent of pile lifetime. |

Only immature planted trees occupy growth state. The worker reserves one
timer slot per accepted planting, with scheduling ordered by world deadline.
The new stage starts its full interval at the commit that writes its shape.
Maturity, uprooting and felling release the timer. The world retains one
monotonic next lifetime for all planted trees, including trees already retired.

After testing both masks, the worker can park due growth on one observed
blocker. Use a canonical cell for terrain or claims, a canonical body cell
for player occupancy, and the requested chunk for missing data. The committed
cell or claim change, body exit, or read completion must notify the matching
dependency in the authority. A notification queues all current waiters for
bounded processing. The next attempt tests both masks again and can park on
any blocker that remains. Targeting can retest the masks to show all current
blockers. A restored waiting tree gets one attempt to rebuild its dependency.
[Growth state](../../src/voxel_app/tree_growth.zig)

The client uses a separate read-only query for the aimed planting site or
immature tree. It keeps one inspection outstanding per endpoint, refreshes
at most four times per real second, and drops replies more than a second
old or for a different root, instance or stage. Countdown display uses the
admitted world clock and the sampled deadline. Hovering an immature tree
before its deadline only reads that tree's schedule. At and after the
deadline the worker checks the two masks and returns their blocking cells.
Planting performs the same mask check for the advisory preview. The player
command independently validates the site in its commit turn. Planted
saplings occupy one targetable cell and use the sapling item mesh in both
block and surface views.

### API Changes

The authority prepares planting capacity before spending inventory or writing
terrain. Commit the prepared schedule, inventory and chunk edits in the same
worker turn. A due attempt prepares its successor only after validating the
terrain, claims and player occupancy. Commit the successor with every changed
chunk. Uprooting and felling retire immature schedules by expected lifetime
and stage. Check physical chunks before committing any action.

Use ordinary crafting with a new recipe and material. The ordinary placement
hold submits a tree action with the chosen root and the expected hand revision.
Recovery names a specific instance and requires it to still be a sapling.
Felling names the expected instance and shape. A take names the expected pile.
Planting and recovery wait for the authoritative hand and root-chunk revision.
Add preview, confirm, Stop/Enable and cancel intents for cutting orders. Preview and confirm
carry the full box and first corner. Reuse command deduplication and
world-session guards. Return specific conflicts for blocked growth, protected floor,
claimed tree, stale instance and forbidden deposit. Never predict one log into the
hand for a tree cut. Use ordinary chunk edits for leaf removal. A baseline can deliver
the descriptor for any intersecting chunk. Near clients use actual block images for
picking and await the committed result for whole-tree removal.
The geometry payload stays independent of the revision, instance and removal events
needed to reconcile edits. Sending only descriptors over a future network is deferred.

### Risks

- Tree metadata adds work to cold column generation. Measure chunk generation
  time, cache memory, metadata bytes per forest chunk and save size after visiting
  untouched regions. Check that read-only exploration creates no tree overrides.
- Remote crown data and saved chunk overrides can diverge. Compare generated point
  queries, materialized chunks and restored snapshots after removing and replanting
  on both sides of the X seam. Exercise a root exactly on a vertical chunk boundary.
- Tall trees can overflow old mesh or generation assumptions. Compare face counts,
  generation time, reference memory, save size and reload work on matching forest seeds.
- Many blocked plants or orders may wake together. Measure work with no observers,
  then with regional publication and concurrent save capture. Record completed cuts,
  delivery throughput, wakeups per changed cell and the largest service batch.
- A partial-height pile has no warehouse aisle. Reuse packaged visuals and targeting
  independently of warehouse registration, displacement and inbound supply rules.
- The area formula rewards subdividing large areas. For example, one 20×20
  order allows 14 cuts and four 10×10 orders allow 24 in total. Measure parallel
  workloads and food contention. Keep the specified per-order formula.

---

## Tasks

### Phase 1 — Shape and ownership

- [x] T1: Define the versioned catalog and test rotations, offsets, clearance and yields (AC1–AC3, AC13).
- [x] T2: Emit shared tree descriptors and blocks together on demand from the column generator (AC2–AC3, AC51–AC52, AC56–AC58).
- [x] T3: Resolve cross-chunk membership, support checks and bounded order discovery from current chunk metadata (AC2, AC4–AC5, AC29, AC52, AC61, AC70).
- [x] T4: Raise both save gates to 30 and generator version to 2. Validate saved chunk metadata and generator descriptors (AC25, AC27, AC54–AC56).
- [x] T15: Preserve leaf edits in chunk images and check surviving crowns during cleanup (AC14, AC37–AC40, AC43–AC44, AC46).

### Phase 2 — Player loop

- [x] T5: Add the sapling item, visuals, recipes, inventory codecs and warehouse handling (AC6 and the carried item for AC7).
- [x] T6: Implement planting, deadlines, blocked-growth feedback, wakeups and recovery (AC7–AC12, AC26, AC62–AC67, AC86, AC92–AC95).
- [x] T7: Commit whole-tree removal and create a withdrawal-only pile with protected floor (AC13–AC16, AC28, AC67–AC69, AC76, AC85, AC96).
- [x] T8: Render and target packed stock, reconcile takes and retire empty piles (AC15–AC17).
- [x] T16: Apply 10-second player and 30-second NPC felling times while retaining placed-log timings (AC47–AC50).

### Phase 3 — Automation and publication

- [x] T9: Route X and Shift+X, require height selection and persist the box and first corner (AC18–AC20, AC30, AC75, AC77, AC87–AC88).
- [x] T10: Schedule cuts from the first corner with the area cap, 150-food starts, Stop/Enable and cancellation (AC20–AC22, AC31, AC71–AC73, AC76–AC78, AC89–AC90).
- [x] T11: Register every pile for pickup and reserve warehouse space through level six (AC17, AC22, AC24, AC32–AC36, AC41–AC42, AC45).
- [x] T17: Share one departure deadline across warehouse and direct workbench routes and reserve bench demand atomically (AC79–AC84, AC91).
- [x] T12: Publish worker counts and persistent striped frames with resubscription and culling (AC23, AC25, AC74–AC75).
- [x] T13: Capture and recover changed chunks and tree metadata with growth, piles, orders and in-flight obligations (AC24–AC27, AC35, AC37, AC39, AC49, AC52–AC53, AC58–AC60, AC72, AC81, AC84, AC89).

### Validation

- [x] T14: Update affected specs, controls, generator and save format documentation with the approved behavior.
- [x] T-val: Run acceptance criteria verification for AC1–AC96. Include `zig build test-generation`,
  `zig build test-world test-world-service test-food-payment test-direct-workbench test-regional-observation`,
  `zig build test`, a manual frame and pile walkthrough, and the forest workload above.

[Verification evidence](../../docs/validation/tree-lifecycle.md)
