# Sparse scene-object visibility

Ordinary client scene objects use [`scene_object_visibility.Index`](../src/engine/scene_object_visibility.zig). It indexes occupied 32 m origin cells independently of world dimensions and camera position. The camera and each of the three shadow cascades query it independently through the existing chunk-relative `View` and conservative `Frustum` classifier. The flat implementation remains the exact predicate and test oracle in [`flat_object_visibility.zig`](../src/engine/flat_object_visibility.zig).

This index covers ordinary meshes, billboards, skinned meshes, height-map terrain, and the ordinary skybox path. Voxel chunks, instanced flying cargo, warehouses, and other packed layers retain their own collection paths. Bounds and the [skinned-asset contract](scenes.md#visibility-behavior), including the unchanged center and exactly 1.5 radius multiplier, are unchanged.

## Occupied cells and bounded mutation

Each registered object has one leaf. Its spatial key contains 96 interleaved signed origin-chunk coordinate bits, followed by three within-cell bits and a stable 32-bit node ID. Comparing the cached bound's center with 16 m on each axis selects one of eight groups inside its origin cell. A large or off-center bound keeps its origin cell; it is never replicated into all touched cells. The three group bits affect ordering and pruning, while the full bounds determine visibility.

A compressed binary radix tree stores only the branches that separate live keys. Unary paths and empty world cells take no nodes. For `n > 0` objects the active tree has `n` leaves and `n - 1` branches. The fixed 131-bit key bounds tree depth, insertion, removal, and relocation even at signed coordinate limits. The tree does not require a balancing pass, sorting, camera movement, or a world-sized directory.

The flat object registry and its swap-removal handle remain separate from spatial ordering. Each registry entry records a leaf node ID. Backing-array growth cannot invalidate node IDs. Removing an object patches its two neighboring leaf links, replaces its parent with its sibling, returns nodes to a free list, and repairs the moved registry entry's handle. Moving to another cell or within-cell group detaches and reinserts the same leaf using reserved nodes. Other transform changes only replace cached bounds and refit ancestors. Refitting stops as soon as an ancestor's aggregate is unchanged. Object and group setters preserve registry order.

Fallible object creation reserves registry pointers, result pointers, registry-to-leaf IDs, and at most two nodes per object before publishing membership. A failed reservation therefore cannot leave a registered half-object. Queries, transform propagation, removal, and arbitrary teleports allocate no memory. Removed nodes and array capacity remain available for reuse until scene teardown, so retained storage follows the scene's reservation high-water mark.

## Conservative queries and periodic images

Every branch caches componentwise minima/maxima of its descendants' origin chunks and their origin-local bound intervals. A query converts the origin interval to the pass's chunk frame before adding the local interval. This encloses every descendant's exact cached AABB without narrowing an absolute world position to f32.

For wrapped x, origins are canonicalized when their leaves are inserted. A branch crossing the pass origin's antipodal cut encloses the full `[-width/2, +width/2]` origin interval, then adds its local extrema. This order matters: an off-center object's geometry can lie beyond the antipode of its origin. Selecting a periodic image from the bound center, or wrapping its touched cells independently, would disagree with the shader. Finite worlds use the same signed coordinate bounds without periodic arithmetic; ordinary objects outside voxel storage bounds remain queryable.

Outside branches are skipped. Fully inside branches emit their threaded leaf range without repeating per-object plane tests. Intersecting spatial branches descend to occupied cells and their eight groups. Intersecting groups scan their leaf range with the exact flat predicate; the remaining ID bits maintain bounded updates but do not justify more spatial classification. Backgrounds bypass finite bounds for the camera and are excluded from shadows. Candidate order is unspecified. While grouping the same candidate list, the forward encoder gathers registered backgrounds in the unused tail of its reserved rest-object buffer; foreground objects occupy the front. Their combined count is bounded by candidate count. It sorts only the background pointers by their current visibility-registry indices and draws every background before all foreground geometry. This preserves the flat reference's relative background order even after swap-removal and across the query threshold, with no extra collection or allocation. Sorting costs `O(b log b)` for `b` backgrounds. The dedicated cubemap keeps its separate first draw.

The query cost is proportional to the tested branches and candidate objects, with unavoidable output work for visible objects. A crowded intersecting group can still require a linear scan. Large bounds also widen ancestors and can reduce pruning. Each query borrows preallocated result storage, which the renderer copies before the next pass. Camera movement and teleports change only the view: they never rebuild membership, aggregates, or a camera ring cache.

Scenes with at most **64 objects** use the exact flat predicate. The index stays current so crossing that threshold requires no build. The debug HUD reports candidates, exact object-bound tests, and hierarchy-bound tests summed over the camera and three cascade queries; collection resets these counters every time.

## Storage and update tradeoffs

On the measured 64-bit target, a node occupies **72 bytes**. Ignoring array capacity slack and the fixed owner struct, the worst active-node budget plus the registry, result pointers, and leaf IDs is approximately `2 × 72 + 8 + 8 + 4 = 164 bytes/object`. The former flat registry and result storage used 16 bytes/object. At 65,536 objects the measured geometric array capacities retain **16,122,312 bytes** for the index versus **1,573,120 bytes** for the equivalent flat pointer arrays. Object records and cached bounds are excluded from both figures. Tiny scenes still reserve the hierarchy even when their queries take the flat path.

Spatial updates are more expensive than refreshing a flat cached bound. The benchmark's cheap fixed-asset bounds refresh costs about 6 ns/object. With 65,536 objects, indexed within-cell updates cost about 27–29 ns/object, cell crossings about 169–214 ns/object, and long teleports about 164–207 ns/object. Reserved removal plus reinsertion costs about 155–191 ns/object versus about 5 ns/object for the flat registry. These measurements include the same cached-bound refresh on both update paths; they exclude parent matrix propagation, dirty instance preparation, and GPU work. Moving every object each frame can consume the query savings; this structure favors scenes whose queries greatly outnumber relocations.

## Reproducible CPU comparison

Run the opt-in comparison sequentially so the two compiled topologies do not compete for CPU time:

```sh
zig build bench-object-visibility -Doptimize=ReleaseFast -j1
```

[`object_visibility_benchmark.zig`](../src/engine/object_visibility_benchmark.zig) refuses other optimization modes. Before timing each fixture, every prepared camera/cascade view checks the forced index, whole-cell ablation, and selected production path against the exact flat set, with duplicate detection on every path. All paths use the same cached `Bounds.visible`/`View` predicate and prepared camera/cascade matrices. Results are medians of nine samples after warmup, rotating path order. Each frame queries one camera and all three cascades; eight camera poses alternate over each sample. Camera-teleport scenarios move all four views to a distant empty location without rebuilding the index. The benchmark also reports candidate counts, exact object tests, hierarchy tests, retained storage, cached-bound updates, relocation, and reserved remove/add costs.

The `flat` path scans the same registry. `indexed` forces the sparse path at every size; `selected` uses the production 64-object fallback. `cells` is an ablation that stops at whole 32 m cells instead of using their eight groups. Its storage and update hierarchy stay identical, isolating the query effect of subdivision.

Fixtures are synthetic. Sizes 5 and 338 cover the initial voxel-client and demo-scene object counts, but their synthetic transforms and simple static bounds do not replay those applications. Sparse fixtures place objects 96 m apart. Dense fixtures use a 0.5 m grid. The adverse `one_cell` fixture permutes registration order for thousands of small objects inside one 32 m cell. Models use the same fixed rotation and small static bound; this deliberately makes flat cache updates cheap. Query timing excludes bounds construction, insertion, view preparation, rendering, and GPU submission. These are CPU component timings, not frame-rate measurements.

Measured on an aarch64 macOS host (Darwin 25.6.0), Zig 0.16.0, ReleaseFast. Full output is in [`scene-object-visibility-2026-12-09.txt`](benchmarks/scene-object-visibility-2026-12-09.txt). Times below are microseconds for one camera plus three cascades while the camera pans; `indexed` is forced so the fallback's tradeoff remains visible.

| Objects / fixture | Finite flat / indexed (µs) | Wrapped flat / indexed (µs) | Indexed / flat candidates |
| --- | ---: | ---: | ---: |
| 5, dense | 0.225 / 0.164 | 0.289 / 0.194 | 20 / 20 |
| 5, shuffled within one cell | 0.142 / 0.352 | 0.181 / 0.414 | 15.5 / 20 |
| 32, shuffled within one cell | 0.789 / 0.993 | 1.058 / 1.241 | 96 / 128 |
| 64, shuffled within one cell | 1.618 / 1.647 | 2.136 / 2.075 | 196 / 256 |
| 338, dense | 13.886 / 5.445 | 18.306 / 6.377 | 1,352 / 1,352 |
| 338, shuffled within one cell | 8.985 / 8.133 | 12.091 / 10.578 | 1,189 / 1,352 |
| 65,536, sparse | 869.521 / 4.724 | 1,263.174 / 5.552 | 70 / 262,144 |
| 65,536, dense | 1,812.495 / 1,405.964 | 2,530.081 / 1,689.836 | 151,808 / 262,144 |
| 16,384, shuffled within one cell | 464.938 / 688.006 | 614.846 / 767.751 | 60,932 / 65,536 |

The sparse 65,536-object fixture tests about 359 branches and 52 individual bounds across four passes. After a camera teleport, every large fixture is rejected by four root tests, with no object candidates. A high visible count still requires emitting objects: the dense 65,536-object fixture returns about 126,792 object/pass pairs.

Keeping eight groups reduces the dense 65,536-object exact tests from 102,912 to 53,376 per four-pass frame. In that fixture whole-cell query times were 1.751 ms finite / 2.109 ms wrapped, versus 1.406 / 1.690 ms with the groups. The adverse one-cell case still regresses against the flat registry by roughly **25–48%** in this run because it prunes few objects and follows leaf links. The fixed cell granularity keeps index complexity bounded and leaves this distribution as a known limitation.

The 64-object fallback avoids the measured regressions at 5, 16, and 32 shuffled objects and the near tie at 64. It gives up a small absolute gain for five fully visible objects. Large dense and sparse gains therefore do not imply every small query or every object distribution improves.

## Verification

`zig build test-render` runs both finite and wrapped configurations. The new differential tests force both sparse query variants even below the fallback threshold and compare exact sets with the flat oracle. They cover independent camera/cascade results, several world widths, large coordinates, signed chunk limits, exact plane tangencies, origin-image wrapping on both sides of the seam, off-center bounds moving across cells, backgrounds, registry reallocation, stable handles, repeated remove/reinsert cycles, distant teleports, and allocation failure after reservation. A sparse fixture asserts bounded candidate/node counts and unchanged tree identity under camera motion. Existing hierarchy tests exercise group propagation, reparenting, failure rollback, dirty instance preservation, billboard and terrain behavior.

The focused command `zig build test-render -Dtest-filter=visibility -j4` passed 52 tests across both configurations. The optional `test-gpu` resource suite uses the production forward encoder and skybox/primitive pipelines to read back blue A and green B backgrounds plus red foreground in a negative Z chunk. It registers a disposable foreground before A and B, then removes it so B swaps ahead of A in the registry and adds replacement foreground. Readback checks both the original and swapped three-object scenes, then 64 and 65 registrations: raw background candidates reverse from B,A to A,B, while rendering keeps the blue A result and red foreground. Adding another green background at 66 verifies that every registered background still participates. The test reproduced the green-instead-of-blue failure on Metal in both topologies before the fix, then passed with registry ordering. Forward grouping also runs with a failing engine allocator after reservation. GPU rendering and application integration are validated separately from the CPU comparison.
