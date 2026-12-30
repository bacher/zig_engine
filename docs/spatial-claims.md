# Spatial claims

On the world-data executor, [`space_queries.zig`](../src/voxel_app/space_queries.zig)
borrows the existing indexes for cell, region, and shape checks. The same
indexes serve admission, edits, and staged restore. Region queries walk the
relevant chunk references and use world wrapping when comparing bounds. Callers
own terrain reads, physical support rules, accepted-job protections, and error
reporting.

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

Quarry admission validates budgets and existing quarry claims before checking
registered workbenches, gatherer baskets and floors, and pile claims in that
order. The gatherer search includes baskets in the chunk above the queried floor.
For each remaining chunk, admission checks active blueprint footprints, including
cavities, before warehouse envelopes. Missing blueprint records or definitions
encountered in that scan produce `MissingData`.

Warehouse recognition checks neighboring warehouses and registered workbenches
before reading the candidate's supports and clearances. Registration checks the
envelope against quarries and registered workbenches. Warehouse restore checks
quarry overlap and terrain before workbenches load. The warehouse and workbench
queries share the rule that a workbench aisle may overlap warehouse clearance.

Workbench compatibility checks a proposed pile before it is indexed and uses a
withdrawn pile's remaining cargo and support claims in place of its indexed
record. Active site footprints defer matching workbench patterns through
handback. Completion excludes the site being handed back from the deferral
check. Restoring a registered workbench checks for nonempty blueprint members
in its bounds.

Restore validates piles against the loaded quarry, blueprint, and warehouse
indexes. Gatherer restore checks quarry and pile claims at both the basket and
its floor, and blueprint and warehouse claims at the basket. The floor
material may come from a composed blueprint read.
