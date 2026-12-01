# Quarry support for new ordinary placements

Implemented 2026-12-01 for the new ordinary placement portion of R19/AC28.

The shared ordinary validator has an explicit support view per instance. New puts use
quarry claims as virtual air in both physical-world and completed-world support passes.
Preflight occupancy and immutable guards keep physical reads. Removal validators,
blueprint application/fulfillment, existing pallet-warehouse registration, road composition,
and packed cargo retain their existing paths. This adds no certificate or save-format field.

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
- A legacy permissive save with water, foliage, and immutable-floor claims. Restore keeps
  its saved bytes and ownership, manual mining remains ordinary, and new outside pallet
  placement rejects quarry support before and after another save/reopen.
- Existing physical removal behavior: dependent pallets still protect their floor, while
  an outside support removal can still use a surviving quarry support route. General
  destructive-edit proof maintenance remains separate work.
- 1,024 distant claims with zero claim-bounds probes, unchanged physical-read work, and an
  unchanged local validation window for an unrelated placement.

Focused commands passed:

```sh
zig build test-world -Dtest-filter='ordinary quarry placement'
zig build test-world-service -Dtest-filter='ordinary quarry placement'
zig build test-app -Dtest-filter='ordinary quarry placement'
zig build test-world-service -Dtest-filter='extraction legacy permissive'
```

The broader full-extraction proof, internal and interleaved removal safety, future
blueprint and destructive-edit guards, certification, and automatic work remain unimplemented.
