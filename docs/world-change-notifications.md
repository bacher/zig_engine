# World change notifications

The world-data executor reports spatial and logistics changes through
[`world_change.zig`](../src/voxel_app/world_change.zig). Emit at the existing
commit or publication boundary, after validation and reservation. A committed
operation can report several distinct changes in order. Routes run synchronously
and update existing dependency indexes and scheduler queues. Consumers resume
work on their normal turns. The producer owns mutation, scheduling permissions,
saves and client publication.

| Change | Consumers and scope |
| --- | --- |
| Certified physical edit | Wake tree growth on the edited cell, then construction targets at the cell, at its four horizontal neighbors and directly above. Wake quarry opportunities for the quarry at the edited cell, using the existing block reply policy. |
| Construction fulfillment | Wake tree growth and construction in the same cell and neighbor scopes as a physical edit. |
| Tree terrain writes or felling removals | Apply the tree-growth and construction routes for each cell, in the producer's order. The route borrows the prepared cell slice for the duration of the call. |
| Occupancy release | Wake tree growth for the finished blueprint instance, the released warehouse envelope or workbench requirements, the gatherer cell and its support, the vacated log slot and any released support, or cells vacated by the moving or replaced player body. |
| Warehouse stock, reservation or configuration | Wake nearby log piles for an enabled log warehouse with admission room, then update warehouse work. Material warehouses update the provider arrival lookup, quarry, construction, workbench freight and warehouse haul. Food warehouses update food freight and its payment wait bookkeeping. |
| Log-pile delivery reservation or handover at a warehouse | Update warehouse work only. A reservation uses space and a handover turns incoming cargo into stock, so both leave nearby pile searches current. |
| Warehouse removal or material replacement | Retire the associated food or material work. Material retirement also releases shared delivery capacity. A material replacement updates the new endpoint after retiring the old work when switching between food and material freight. |
| Regional food balance | Update direct workbench and food freight payers, then mark nearby observed workbench discovery. Replenishment also wakes overlapping payment locations before marking discovery. Waits for construction, warehouse hauls and workbench inputs update the affected warehouse's stock turn and scheduler queues. Tree-cut waits coalesce by order for regional publication. A food warehouse updates its freight endpoint first if enabled. Stopped warehouses can still fund local work. The fixture food path uses its own thresholds. |
| Basket harvest settled during payment | Wake overlapping payment locations at the existing payment checkpoint. The ordinary payer and discovery updates follow the debit. |
| Workbench log receiver availability | Wake log piles around the workbench's middle when an enable/stop transition affects an eligible receiver, an eligible receiver is unregistered, or production opens inbound space. Initial registration has no recipe and publishes discovery. |
| Shared delivery capacity release | Wake capacity waiters in log piles, quarry, construction, warehouse haul, workbench freight, direct workbench and food freight, in that order. The encoded warehouse footprint can release capacity as well as a retired delivery. Workbench unregister and WAL commit have a separate log-pile-only capacity wake. |

Routes use compile-time calls with no notification allocation, registration or
retained event data. Existing consumers retain their own queue and index
storage. A failed or deferred mutation produces no notification for that
mutation. Existing work queues coalesce wakes and recheck their dependencies
before acting. Terrain reads, capture releases and clock deadlines keep their
own wake paths.
