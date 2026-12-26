# TODO

- [ ] Split vertex and index buffer structs
- [x] Add depth texture struct with explicit init/deinit
- [ ] Add spectator view to verify cull logic
- [ ] Do not load the same texture several times.
- [ ] Check the camara max distance, is it too big?
- [x] Rename BindGroupDefinition into BindGroupLayouts
- [x] Move BindGroupLayouts initialization into layouts file (instead of engine.zig)

- [ ] Evaluate LDR sky brightness and independent sky exposure in outdoor views and when looking outdoors from interiors. Review window box exposure as a lower-priority follow-up.
- [ ] Add multiple point and spot lights alongside at most one directional light; implement light accumulation and per-light shadow allocation (deferred; see [lighting plan](docs/rendering.md#lighting-contract-and-extension-plan)).

- [ ] Complete global voxel GPU memory budgets, fragmentation/pressure recovery, and growth/eviction validation (local construction-layer capacity preflight and oversized-chunk handling already exist; see [voxel follow-ups](docs/voxel-world.md#deferred-capacity-and-lifetime-work)).

- [ ] Define a final player recovery policy when adjacent cells, five seconds of position history, and the bounded eight-metre search contain no clear body-sized space. Currently movement freezes, stderr reports the failure, and recovery retries after terrain updates or once per second.

- [ ] Render block placement failures and dependent blocks in a separate 3D overlay pass, using structured CPU diagnostics; add a placement ghost. See [block placement](docs/block-placement.md).
- [ ] Add temporary construction supports/scaffolding for multi-cell masonry gaps.
- [ ] Add an inventory using authoritative `mined_type` results, recipes, and dedicated construction-material textures.
- [ ] Add an incremental construction dependency index and a memory budget for retained timed chunk state when building scale requires it.

- [ ] **P2:** Keep the first world-map opening responsive while generating its raster; preserve caching and bounded memory (see [map generation stall](docs/world-map.md#p2-map-generation-stalls-the-first-frame)).
- [ ] **P3:** Make the world-map header fit narrow windows at high UI scale, and cover actual font scaling in UI tests (see [header overlap](docs/world-map.md#p3-header-overlaps-in-narrow-windows-at-high-ui-scale)).
- [ ] Add natural-world and downsampling regressions for the world-map raster (see [missing test coverage](docs/world-map.md#test-improvement-natural-terrain-and-downsampling)).

- [ ] Complete [construction ownership follow-ups](specs/features/construction-state-ownership.md#follow-ups): end-to-end/target-PC validation, ownership comparison, optional compact snapshots, and mixed workload validation with [warehouses](specs/features/warehouses.md#implementation-evidence-and-remaining-work). Warehouse gameplay is implemented; sustained target-PC and whole-frame validation remain open.
- [ ] Evaluate [saving only changed extraction-zone chunks](specs/features/resource-extraction-zones.md#follow-up-improvements) after a zone edit.
