# Spatial claims

On the world-data executor, [`space_queries.zig`](../src/voxel_app/space_queries.zig)
borrows the existing indexes for single-cell checks. The same indexes serve
admission, edits, and staged restore. Callers own terrain reads, physical
support rules, accepted-job protections, and error reporting.

- A quarry claims its bounds even where terrain has been removed. A warehouse
  claims its envelope, including clearances. A registered workbench claims its
  geometry requirements. A gatherer claims its basket and the floor directly
  beneath it.
- An active blueprint member is a nonempty cell in the definition. Membership
  lasts through fulfillment and chunk transfer until the site retires. The
  pending target lookup ends at fulfillment. Grass checks use that lookup and
  occupied log slots to detect cover that may be absent from raw terrain.
- A log pile claims its occupied slots and each supporting floor cell. The
  mutation guard distinguishes cargo from support so a floor replacement that
  can still support the pile remains eligible.
- Tree checks report the first claim in quarry, blueprint, warehouse,
  workbench, gatherer, and log-pile order. Terrain reads still determine
  whether soil can support a root and which materials occupy the tree's cells.
  Blueprint admission checks warehouse, workbench, gatherer, and pile claims
  per target. Site overlap and quarry bounds are checked separately.

Restore validates piles against the loaded quarry, blueprint, and warehouse
indexes. Gatherer restore checks quarry and pile claims at both the basket and
its floor, and blueprint and warehouse claims at the basket. The floor
material may come from a composed blueprint read.
