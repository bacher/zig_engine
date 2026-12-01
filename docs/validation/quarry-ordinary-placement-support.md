# Quarry support for new ordinary placements

This report records the implementation before the format-10 cutover on 2026-12-01.
Current certification, client prediction, persistence rules, and replacements for permissive-save fixtures are in
[certified quarry extraction](certified-quarry-extraction.md). Historical validation totals
and behavior below describe that earlier stage.

Implemented 2026-12-01 for new ordinary placements and warehouse registration under R19/AC28.

The shared ordinary validator has an explicit support view per instance. New puts use
quarry claims as virtual air in both physical-world and completed-world support passes.
New warehouses on existing pallets use the same support reader for every member's floor.
Preflight occupancy, pallet recognition, clearance, and immutable guards keep physical reads.
Existing warehouse restoration, road composition, and packed cargo retain their existing
paths. Blueprint support and [outside destructive edits](quarry-outside-removal-support.md)
have since added their own guards. Ordinary removal retains its first physical proof.
This adds no certificate or save-format field.

Focused regressions cover:

- Soil, sand, wood, crushed stone, reinforced materials, both road choices, and new pallets
  above occupied quarry terrain through ordinary client entry points. The no-site,
  distant-site, and nearby-pending-site paths all enforce the rule.
- Two quarry claims across wrapped X whose combined absence removes the last route, with
  acceptance while one independent route survives. Public service placement also builds a
  legal lateral route toward a quarry and retains it through save/reopen and manual mining.
- Unknown claim discovery without fallback to physical support, including the completed
  reader's separately bound mask context. Missing/invalid extraction sources report missing
  data; invalidation and paired reload change the affected validation window.
- Stationary player and observer previews after a streamed handoff. Both actual tool paths
  reject placement while quarry blocks retain physical collision and targeting.
- A stale player prediction submitted after authority registered the quarry. The normal
  service and Game reconciliation restore the empty cell and carried item on refusal.
- Public authority and composed client refusal of a new pallet before and after reload,
  unchanged source/target revisions on refusal, retained inventory, and a successful pallet
  placement on an independent outside floor.
- Authoritative warehouse registration rejects an occupied permissive quarry floor beneath
  either end of a multi-pallet base, including across chunk boundaries; a quarry below only
  the air halo remains valid. Replaying a refusal retains warehouse IDs, claims, revisions,
  physical blocks, quarry contents, and player inventory. Client confirmation rechecks the
  farthest member's floor and reports missing floor residency or invalidated discovery.
  The production confirmation action queues one registration for valid floors; stale or
  unknown floors leave the command queue, command sequence, and pending dialog unchanged.
- Save/reopen retains an already registered warehouse on a permissive quarry floor, while
  refusing a new warehouse on another occupied floor in the same saved zone.
- A legacy permissive save with water, foliage, and immutable-floor claims. Restore keeps
  its saved bytes and ownership, manual mining remains ordinary, and new outside pallet
  placement rejects quarry support before and after another save/reopen.
- Physical removal behavior: dependent pallets still protect their floor. The later
  outside-removal guard also refuses to replace the final real support route with quarry
  contents, while retaining ordinary mining within current uncertified zones.
- 1,024 distant claims with zero claim-bounds probes, unchanged physical-read work, and an
  unchanged local validation window for an unrelated placement.

Focused commands passed:

```sh
zig build test-world -Dtest-filter='ordinary quarry placement'
zig build test-world-service -Dtest-filter='ordinary quarry placement'
zig build test-app -Dtest-filter='ordinary quarry placement'
zig build test-world-service -Dtest-filter='extraction legacy permissive'
zig build test-world-service test-app -Dtest-filter='warehouse quarry support'
```

The broader full-extraction proof, internal and interleaved extraction guarantees,
certification, and automatic work remain unimplemented.
