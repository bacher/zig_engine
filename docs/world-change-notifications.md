# World change notifications

The world-data executor reports committed spatial changes through
[`world_change.zig`](../src/voxel_app/world_change.zig). Emit once at the
existing commit or publication boundary, after validation and reservation.
The route runs synchronously and the consumers mark their existing dependency
indexes and scheduler queues. They resume work on their normal turns. The
producer owns mutation, scheduling permissions, saves and client publication.

| Change | Consumers and scope |
| --- | --- |
| Certified physical edit | Wake tree growth on the edited cell, then construction targets at the cell, at its four horizontal neighbors and directly above. Wake quarry opportunities for the quarry at the edited cell, using the existing block reply policy. |
| Construction fulfillment | Wake tree growth and construction in the same cell and neighbor scopes as a physical edit. |
| Tree terrain writes or felling removals | Apply the tree-growth and construction routes for each cell, in the producer's order. The route borrows the prepared cell slice for the duration of the call. |
| Occupancy release | Wake tree growth for the finished blueprint instance, the released warehouse envelope or workbench requirements, the gatherer cell and its support, the vacated log slot and any released support, or cells vacated by the moving or replaced player body. |

Routes use compile-time calls with no notification allocation, registration or
retained event data. A failed or deferred mutation produces no notification.
Existing work queues coalesce wakes and recheck their dependencies before
acting. Terrain reads, capture releases, clock deadlines and logistics keep
their own wake paths.
