# Scenes, objects, and input

This document describes the current implementation. For system boundaries and unresolved intent, start with [architecture](architecture.md).

## Scene state

A `Scene` holds ordinary game objects, a flat registry of owned groups, one optional directional-light value, a camera and spectator controller, a voxel grid, and a CPU/GPU instance buffer. It also holds a dedicated cubemap skybox object. Only the engine's active scene is updated and rendered. Configure its directional light with `addDirectionalLight` before drawing; a second addition is rejected. See the [lighting contract](rendering.md#lighting-contract-and-extension-plan) for current requirements and future point/spot support.

Ordinary objects are individually allocated and retained in `scene.game_objects`. A regular object's model is looked up by `LoadedModelId` in the engine's registry. Special objects receive a borrowed engine-owned model pointer from the caller.

Ordinary-object storage starts with up to 64 transform slots and grows as needed. Each slot holds an 80-byte chunk transform entry. The maximum capacity is derived from the device's buffer and storage-binding size limits, bounded by the index representation and CPU address space; CPU allocation can fail earlier. The old arbitrary 4096-object cap has been removed. Deleted objects' indices return to a free list and are reused before more slots are added. Storage retains its capacity for future objects.

Use `Scene.removeObject` for individual removal. It detaches the object from its transform parent and visibility index, removes it from the scene's owning collection, stops animation, releases instance state, and returns its transform slot to the free list. `GameObject.deinit` is low-level teardown for construction rollback and scene cleanup; calling it directly on a scene-owned object bypasses collection and slot bookkeeping.

The cubemap skybox is an exception: it has no instance index, bypasses the visibility index, and is replaced/destroyed through `setSkyBoxCubemapObject`. The older skybox path creates an ordinary scene object with an instance index.

## Object types

`GameObject.model` is a tagged union selecting the render path:

| Type | Data and behavior |
| --- | --- |
| Regular model | Indexed mesh, texture, optional skin and loaded animations. Multiple objects share model data. |
| Colorized primitive | Generated vertex geometry and per-object `debug.color`. |
| Window box | Box geometry and a texture, with camera position supplied in model space. |
| Height-map terrain | GPU bindings for texture-based terrain generation. |
| Skybox | Older textured skybox mesh. |
| Cubemap skybox | Dedicated background object using six texture faces. |

Voxels are held in `scene.voxel_grid`, outside the ordinary object collection. Block contents, revisions, and streaming are application/service responsibilities.

## Scene mutation contract

The owner confirmed the gameplay requirements on 2026-10-09. Applications can create and delete ordinary objects throughout a scene's lifetime. Repeated creation/deletion reuses available slots, so the total number of objects ever created does not impose a capacity limit.

Use `Scene.removeGroup` to delete a group and all of its current transform descendants, including nested groups and their objects. Objects and groups reparented out of that subtree survive; those reparented into it are deleted. Objects and their parents must belong to the same scene. Group creation through `Scene.addGroup` or a scene group's `addGroup` registers every new group with the scene, independently of its parent.

```zig
const enemy = try scene.addObject(.{
    .model_id = enemy_model_id,
    .position = .{ 0, 0, 0 },
    .parent = null,
});
// Later, during gameplay update:
try scene.removeObject(enemy);
try scene.removeGroup(car_group); // Also removes its current parts and subgroups.
```

Mutations run synchronously on the application thread before drawing, including `onUpdate` and key-press callbacks. Addition/removal during drawing returns `SceneMutationDuringDraw`; reparenting during drawing panics because the existing setter API has no error return. Apply changes requested by `onRender` in the next update. Scene teardown during drawing is prohibited. These APIs are not thread-safe.

Successful removal immediately invalidates every application-held pointer to the deleted object/group, including pointers held in application maps. Applications must clear those references and must not use them again. Removal with a live object/group from another scene returns `ObjectNotInScene`/`GroupNotInScene`; creation or attachment with a foreign parent returns `GroupBelongsToAnotherScene`, while the void reparenting setters enforce same-scene parenting as a precondition. Removal does not destroy shared models, which remain engine-owned. The dedicated cubemap skybox uses its replacement API and cannot be attached to an ordinary group.

Deletion does not allocate. Free-list capacity is reserved with instance storage, and freed CPU transform entries are cleared so uploads spanning holes read initialized data. Allocation failures during creation roll back partial object/animation state, parent attachment, visibility registration, and slot reservation. Existing objects remain valid; storage or draw scratch capacity may have grown before a later construction step fails.

Capacity grows geometrically up to the device-derived maximum. Growth allocates CPU transforms and dirty-index tracking, creates a new GPU buffer and binding, and seeds it with existing transforms. The old binding/buffer references are released, allowing submitted GPU work to retain the old buffer. Draw preparation refreshes dirty entries and uploads the affected range. Renderer visibility lists also grow, and their counts use `usize` rather than a 16-bit count. `SceneCapacityReached` reports exhaustion of the supported slot count; CPU storage/scratch allocation failures return `OutOfMemory`. The pinned zgpu resource-creation API does not provide synchronous recovery from GPU out-of-memory or device loss; those remain graphics-context concerns.

CPU tests cover 5,000 create/delete cycles, hierarchy and visibility detachment, recursive deletion after reparenting, foreign membership, drawing guards, allocation-free removal, capacity exhaustion, and visibility lists exceeding 65,535 entries. Headless Dawn tests cover growth past 4096 live regular objects, GPU transform readback after growth and reuse, animation cleanup, shared-model survival, and injected allocation failures in scene and draw storage under both wrapping configurations. These do not replace an interactive rendering check.

Voxel chunks use separate residency and upload allocators. Their behavior is unchanged; see the [deferred voxel capacity and lifetime work](voxel-world.md#deferred-capacity-and-lifetime-work).

## Transform hierarchy

Each object or group has a local position, quaternion rotation, and uniform scalar scale. Root positions are world positions. Child positions are relative to their transform parent.

```text
local = translation(position) * rotation * uniform_scale
aggregated_matrix = parent.aggregated_matrix * local
```

CPU positions and accumulated matrices use `f64`; quaternion and scale inputs use `f32`. The engine derives chunk-local GPU transforms from the accumulated matrix. See [coordinates](coordinates.md) for the exact conversion rules.

Groups can contain objects and other groups. Creating a child group attaches it immediately. Creating an object with a parent registers it for that parent's updates. Setters rebuild accumulated transforms, propagate group changes through descendants, refresh cached object bounds, and mark affected instance entries dirty. Visibility registration remains in place throughout a transform change.

Reparenting preserves the local transform. Consequently, world position may change. It does not implement a keep-world-position operation. Repeated attachment is deduplicated, and group reparenting asserts that the parent chain would not introduce a cycle.

Transform parenting and allocation ownership are separate. A scene owns all its groups in one flat registry, including groups created through other scene groups. Reparenting does not transfer scene ownership. Gameplay group deletion follows current transform descendants; whole-scene teardown releases every registered group, including detached groups. Standalone groups created directly with `GameObjectGroup.init` retain creator-based `owned_groups` cleanup and must not be mixed into a scene hierarchy; `deinit_recursively` is for those standalone groups.

Use setters for changes. Assigning `position`, `rotation`, or `scale` directly bypasses matrix recomputation and GPU invalidation.

## GPU transform updates

Object creation writes the CPU instance entry and marks it dirty. `prepareForRendering` uploads the initial populated range before the loop. Before drawing, objects returned by any camera or cascade query have their dirty entries recomputed. A shadow-only caster therefore receives its current transform. CPU-only `collectSceneObjects` preserves upload-dirty flags, so callers can collect repeatedly before `prepareSceneObjects` or drawing. Preparation clears candidate dirty flags after queuing the GPU upload. Fully culled objects keep their flags even when their stale CPU entries lie inside the contiguous upload range. Billboards are recomputed once per collection for every suitable candidate regardless of the dirty flag because their orientation depends on the camera.

The engine uploads one contiguous range from the lowest updated index to the highest. This can include unchanged entries between dirty objects. The `instances_written_count` statistic counts that range, not just changed objects.

Regular objects can request spherical or cylindrical billboarding. Rendering replaces their rotation using the camera-relative direction while preserving translation and extracted scale. A `mesh_y_up` option then applies the model's Y-up to engine Z-up conversion. These are render-transform adjustments; they do not rewrite the stored local transform.

## Visibility behavior

The active scene imports `scene_object_visibility.zig`, a sparse index of occupied 32 m origin cells with eight within-cell groups. A compressed radix hierarchy prunes those cells using the shared `View`/`Frustum`; scenes with at most 64 objects use the flat predicate. Each camera and directional-light cascade query uses its own pass origin and clip matrix; camera visibility does not restrict shadow casters. Tangent bounds remain candidates. Object creation reserves registry, hierarchy, and result storage, so queries and transform propagation do not allocate.

Construction computes the complete accumulated transform and bounds before registration. An object stores its registry index for deduplication and swap removal. Transform setters refresh its bounds, relocate its cell leaf when needed, and mark GPU state dirty without searching or reordering the registry. Stable node IDs survive backing-array growth. Failed registration or animation construction rolls back parent attachment, visibility membership, and instance ownership.

Bounds use raw mesh-space `min`/`max`, preserving off-center geometry. Static bounds enclose the full accumulated linear transform, including reflections, nonuniform scale or shear inherited through parents, and the render path's optional `mesh_y_up` conversion. Cached intervals live in the object's origin chunk. Each query adds the origin chunk's nearest wrapped delta to the pass origin, matching the shader even when a bound's center crosses the world antipode. Absolute world coordinates never pass through f32.

**Skinned-asset authoring contract:** derive a mesh-space sphere from the static initial/rest-pose position bounds: `center = (min + max) / 2`, `radius = length((max - min) / 2)`. Keep that center unchanged and multiply only the radius by **exactly 1.5**. The asset author guarantees that every fully skinned vertex in every animation, including interpolation and transitions, stays inside that expanded sphere in mesh space, before `mesh_y_up` and scene transforms. The engine uses this envelope whenever a model has skin or loaded skeletal-animation data, including before playback starts and after it stops. It never samples animations to build bounds. Assets that violate this contract can disappear from camera or shadow passes and must be corrected by their author. The transformed sphere is conservatively enclosed in the cached interval, including under shear.

Spherical and cylindrical billboard bounds enclose all camera-dependent rotations about the object's origin, including off-center geometry and the skinned sphere when applicable. Their scale extraction and `mesh_y_up` basis are shared with render-transform preparation. Height-map terrain bounds enclose every procedurally generated strip vertex: x/y are in `[-1, 1]`, and z ranges from zero to the bound uint texture format's maximum sample divided by 65535. For the usual `r16_uint` height map this is `[0, 1]`; uint8 and uint32 views retain their corresponding ranges. Stencil8 views and stencil-only views of combined depth/stencil formats have the uint8 range; depth channels are rejected. Input textures remain borrowed. Skyboxes follow camera rotation and bypass finite bounds; the dedicated cubemap object stays outside the ordinary registry, and neither skybox kind casts shadows. Forward drawing submits the dedicated cubemap first and every registered background next, before every foreground path. Registered backgrounds follow their current visibility-registry indices, including changes from swap-removal, so their relative order matches the flat reference when object counts cross the query threshold.

The exact flat predicate remains in `flat_object_visibility.zig` as the small-scene path and differential/benchmark reference. The obsolete dense `space_tree.zig` and its standalone target have been removed. See [sparse scene-object visibility](scene-object-visibility.md) for storage, bounded updates, periodic bounds, CPU measurements, and their limits.

Voxels use a separate residency loop, chunk visibility index, and directional face selection.

## Input and camera controls

Player-facing interface text is written in English. User-generated names retain their original text.

The camera uses a right-handed view with engine Z as up. Its current projection is a 45-degree vertical field of view, near distance 0.01, and far distance 200. Aspect ratio changes rebuild projection matrices.

The default scene has a spectator controller:

| Input | Behavior |
| --- | --- |
| W / S | Move forward/backward in the camera's orientation. |
| A / D | Strafe left/right. Horizontal diagonal input is normalized. |
| Space / C | Move along world +Z / -Z. |
| Move mouse | Change yaw/pitch without holding a button; pitch stops at +/-90 degrees. The cursor stays captured while the window is focused. |
| Escape | Open or close the in-game menu (Resume / Exit); pause single-player gameplay. |
| Ctrl+E | Toggle SSAO; exits SSAO debug mode if it was active. |
| Ctrl+R | Toggle SSAO debug display, enabling SSAO when entering it. |
| Ctrl+B | Toggle SSAO blur; bare B is reserved for the voxel app's blueprint chooser. |
| B in the voxel app | Open the chooser from ordinary play or unanchored capture; dismiss it back to that mode, or dismiss placement preview. Ignored after anchor selection outside name entry. |
| F in ordinary player control | Open hand recipes or active crafting; Escape dismisses the dialog, and Cancel discards progress and immediately returns to recipes. No binding in spectator control or other foreground tools. |
| Z in the voxel app | Enter blueprint capture with empty hands, or exit capture; type Z normally in the name dialog. |
| Enter in blueprint capture | Open the name dialog only after successful validation; Enter in the dialog confirms the name and saves. |
| 1-6 in the voxel app | Select soil, crushed stone, trunk, planks, rebar, or reinforced concrete. |
| 0 / minus in voxel observer mode | Select cement or plain concrete, respectively. |
| Tab in the voxel app | Toggle putting/removing; initially removing, preserved across player/spectator control changes. |
| Left click in ordinary voxel play | Perform the active block mode's action within four metres. |
| Mouse1 / E in blueprint capture | Confirm the hovered anchor shown by the immediate frame at up to 30 metres, then select XY extent and height under the capture targeting rules. |
| E / X in ordinary voxel play | Place against the hit face in putting mode / mine the focused block in removing mode. Each shortcut is ignored in the other mode. |

Movement uses a base speed of 5 world units per second and elapsed frame time. There is no collision, gravity, or terrain constraint in `SpectatorCamera`; it can move through solid terrain.

`InputController` retains held keys. Press/repeat events update that state, but the application key-press callback fires only for a press. Released keys are excluded from held-key queries immediately and removed from storage at frame end. Press edges survive a same-frame release, so short taps remain visible to frame-based consumers. The application handles Escape through `onUIKeyPress`, which runs before gameplay filtering and can consume the event even while gameplay input is blocked; repeats do not toggle the menu. The menu releases cursor capture and blocks gameplay presses, player movement, and spectator movement. Resume or another Escape restores cursor capture and clears pending tool/jump input. Pausing is separate from blocking input: single-player pause transitions discard the transition frame interval, while future multiplayer menu transitions preserve simulation time. Single-player gameplay time, block timers, and simulation dispatch pause while rendering and asynchronous persistence continue. Exit uses the same close callback as the window close button. Held mouse state is polled each frame; mouse press callbacks run in arrival order, including complete clicks between frames. The voxel app queues keyboard and mouse tool commands together, captures the selected material for each placement, and drains every command after the current camera update. Cursor capture can follow the left button or remain enabled continuously; supported platforms use raw mouse motion while captured. Capture/focus transitions reset cursor deltas, and focus loss clears held keys.

Blueprint input follows the [foreground-state table in Q24](../specs/features/blueprints.md#map-and-blueprint-tool-transitions). Map/menu and blueprint tools are exclusive: tools consume M, map/menu consume Z/B, and name entry treats those letters as text. B opens the saved-blueprint chooser from ordinary play or capture awaiting its first anchor. A chooser over capture keeps its mode/selection/generation: Cancel/Escape/B closes only the chooser, selecting a definition exits capture into placement preview, and an empty library leaves the mode unchanged. Z controls capture, and Enter opens validated capture name entry and then confirms the name. F has no blueprint-tool binding. Ctrl+B retains the SSAO blur debug toggle during ordinary play, capture outside name entry, and placement preview; chooser/name dialogs and map/menu retain their existing input blocking. With the chooser closed, Escape opens the ordinary game menu and leaves capture while awaiting the first anchor, including while an unconfirmed anchor frame is visible or after a draft reset; Resume returns to ordinary play. After an anchor is selected, Escape discards the whole draft and stays in capture awaiting an anchor, so a subsequent fresh Escape with the chooser closed opens the menu. In other foreground states, Escape dismisses chooser/preview, closes the map when its existing teleport policy permits, or uses ordinary menu behavior. Submitted blueprint commands outlive dismissed UI, and late replies cannot restore that UI or change a newer foreground state.

Hand crafting uses a non-pausing dialog: its cursor, movement and world-edit routing follow
other foreground dialogs, and a recipe click cannot also act on terrain. Selecting a recipe
returns to ordinary controls. Its separate long bottom progress bar remains alongside the
crosshair placement hold. The accepted inventory schedule and common world clock drive the
bar, so walking, looking, map use and spectator excursions preserve progress; menu pause
stops it. An admitted cancellation immediately displays disabled recipes until its result
arrives. Admission/rejection errors remain visible in the dialog and clear on retry or reopening.
Predicted terrain and warehouse acquisitions keep recipes disabled until the observed
slot revision agrees with the settled transfer. Every reply updates values without
reopening a dismissed dialog. HUD and active details share one atomic common-time sample
per rendered frame, and placement diagnostics clear the progress bar at both DPIs.
The crafting dialog and action feedback use the game's existing font and Dear ImGui
render path. See the
[crafting contract](../specs/features/hand-crafting.md).

## Player controls and timing

The voxel application owns `PlayerController`; the engine renders its camera and exposes input/time. The voxel app disables the scene's default spectator updates in player mode. Ordinary scene objects and groups have no player colliders.

One block/world unit is one metre. The default body is an upright 0.6m-wide, 1.8m-tall box with eyes 1.6m above its feet. W/A/S/D move horizontally relative to yaw at 5m/s, with normalized diagonal input; pitch only affects the view and is clamped near vertical. Mouse movement controls view continuously without a held button. Gravity is 10m/s² and a grounded Space press gives approximately 4.583m/s upward velocity, reaching 1.05m. Jump speed is derived from the configured jump height and gravity. Regular jumps can cross holes and reach a one-block elevation. A press/release between rendered frames still produces one jump.

Holding Space for 0.25 seconds enables automatic one-block climbing while walking. Pressing Space while already airborne enables climbing immediately, only while the key remains held. This branch experiments with a collision-safe S-shaped approach: a bounded preview finds a step up to 0.25 seconds of walking ahead (1.25 metres at full speed), then the body rises with easing at both ends while moving forward. Grounded step ascents take 0.25 seconds. Airborne lip catches shorten the ascent to target 90% of walking speed, with a minimum duration proportional to the rise so late catches still limit upward speed. The feet reach the top one millimetre before the full box meets the block face, followed by a 0.1-metre level exit onto supporting terrain. Ordinary approaches keep close to walking speed throughout; starting the climb late slows its forward approach, and starting already against the face still requires a vertical rise. The box collider and camera offset remain unchanged, and the body never intentionally overlaps terrain.

Climbing can start without ground support, allowing held Space to catch the far lip of a deep one-metre hole when both sides have the same ground level. The top must be within the horizontal preview range and at most one metre above grounded feet or half a metre above airborne feet. Ascents exceeding half a metre also require footing just before the block face, preventing a grounded preview from carrying the player across a hole onto a raised far edge. A far edge one block higher requires jumping first. Continuing to hold Space enables climbing after 0.25 seconds; releasing and pressing it again in flight enables climbing immediately. Every landing is capped at one metre above the last standing surface, so a jump cannot enable climbing a two-block column. Upward clearance, a clear straight horizontal approach, and a landing are required, and low ceilings still obstruct movement. The remaining path and landing are rechecked against current block data every movement substep, with ordinary axis sweeps also checking the actual ascent. Releasing Space or movement, turning more than 30 degrees away from the planned direction, losing the landing, or encountering an obstruction cancels the ascent and resumes gravity. A canceled climb can restart after ground contact or a fresh airborne Space press. Smaller mouse-look adjustments preserve the short planned path. Missing chunks block the preview and ascent as solid terrain and continue to report missing data. Holding Space does not repeatedly jump. C has no player movement action.

The player consumes the full monotonic frame interval using internal steps at most 1/120 second, including the last partial step. Steps also split at held-Space activation, entry into climb preview range, and climb completion, keeping ascent timing consistent across frame rates and fractional frames. Input therefore updates every frame at any frame rate rather than waiting for a fixed player tick. Axis sweeps stop at cube faces and allow wall sliding, including during long movements/fast falls. World-service replies and GPU geometry do not gate movement. See [simulation timing](architecture.md#initialization-and-frame-order) for the independent future world tick.

Q enters debug spectator mode at the player's current eye position and orientation. The player and its velocity freeze, and its surrounding block chunks remain subscribed. Q returns to that player's position and view; it does not teleport the body to the spectator camera. Every later excursion starts at the player again. Player history continues to expire during spectating. Focus loss freezes controls, releases capture, and clears jump/held input; focus regain resumes without integrating the paused frame interval.

Movement collision is a fixed property of `BlockType` in `block_collision.zig`. Air has none; all current terrain and construction materials use full cubes. Water remains solid pending fluid movement. Future decorative types can map to no collision independently of rendering/occupancy. No per-block instance collision state exists. X wraps using the current world layout; finite y/z storage edges act as walls.

Unknown chunks act as fully solid and stderr reports the encountered chunk, once per continuous contact with that chunk. When the body's starting volume is unknown, movement waits in place until data arrives. Recovery searches only accept known clear body-sized space.

When an optimistic edit, worker snapshot, or reconciliation embeds the body in solid terrain, recovery tries nearby foot cells first, then the newest still-clear position from at most five seconds of history, then the nearest clear candidate within eight metres. History stores foot-cell coordinates and timestamps, deduplicating consecutive visits to the same cell. Restoration centres the body horizontally in that cell with feet on its bottom face and resets vertical velocity. All candidates are checked against current block data and the entire body. If none fits, movement freezes, stderr warns, and recovery retries on delivered terrain changes or once per second. A final failure policy is deferred in `TODO.md`.

Before the first frame, the voxel app asks the world-data service for the nearest supported surface within eight blocks per horizontal axis of its preferred spawn point. The requested empty volume is 2 by 2 by 3 world units, centred horizontally on the feet and extending upward; actual ground contact uses the body's 0.6 by 0.6 footprint. A block under only the spare clearance cannot support the player. Each candidate uses the highest collidable block under the real footprint, and the whole clearance volume must fit within finite world boundaries. Current blocks, including committed edits, determine the result without reading generation heights. Normal collision streaming starts around the returned camera position. If those blocks have not arrived, movement waits in place; later world changes use the existing overlap/recovery policy. Camera-directed placement also checks the player while frozen during spectating.

The generic standing-space query accepts separate clearance and support sizes and a bounded horizontal search radius. It retains the requested fractional x/y coordinates and periodic x image; it chooses the nearest valid integer offset with stable tie ordering. Service searches and movement collision share block properties and epsilon-adjusted cell bounds from `block_collision.zig`. The service replies through a separate value-only mailbox, leaving existing terrain subscriptions and packages untouched. Cancellation stops waiting, while an in-flight worker search can finish; a later query discards an old reply by request ID. No temporary client, terrain subscription, or block payload is created. The result describes the world when the request was processed and does not reserve the space.

CPU regressions cover frame-time movement/gravity, short frames, diagonal/yaw movement, fast falls/wall sliding, jump edges/ceilings, anticipated forward/upward climbing across frame rates, speed during airborne lip catches over deep one-cell holes, jumping before climbing onto raised far edges, immediate airborne Space activation and cancellation on release, climb height limits and rejection of jump-assisted two-block climbs, full-box clearance at every substep, diagonal and consecutive stairs, climb cancellation on input/terrain changes, missing-data blocking, recovery ordering/expiration/bounds, periodic seams, Q transitions, player streaming pins, and placement rejection. Cursor capture and interactive movement still require a windowed check.

## Lifetime

Applications destroy their scenes before the engine. `Scene.deinit` clears `engine.active_scene` if it points to that scene and decrements the engine's live-scene count. It destroys both ordinary objects and the dedicated skybox through `GameObject.deinit`, while parent groups and the visibility index still exist. That path detaches objects, removes their visibility entries, and stops animations; it never destroys borrowed models.

The scene then releases groups, cameras, voxel resources (binding before buffers), instance resources, layout, and its reference to the engine's world pipeline cache. The final scene reference evicts the shared pipeline set. Engine teardown asserts that no scenes remain. Destroying the active scene leaves no active scene; the application can explicitly select another or create a new one.

Models survive scene destruction and are released at engine teardown. For individual gameplay removal, use `Scene.removeObject` or `Scene.removeGroup`, which also update scene ownership and instance-slot bookkeeping.

## Sources and tests

- [`scene.zig`](../src/engine/scene.zig): creation, ownership, instance updates, and scene update.
- [`game_object.zig`](../src/engine/game_object.zig) and [`game_object_group.zig`](../src/engine/game_object_group.zig): transforms, attachment, and animation lifetime.
- [`engine.zig`](../src/engine/engine.zig): `runLoop`, `update`, `draw`, and `getRenderTransform`.
- [`input_controller.zig`](../src/engine/input_controller.zig), [`spectator_camera.zig`](../src/engine/spectator_camera.zig), [`camera.zig`](../src/engine/camera.zig): controls and projection.
- [`player_controller.zig`](../src/voxel_app/player_controller.zig), [`terrain_collision.zig`](../src/voxel_app/terrain_collision.zig): player physics/recovery and terrain collision queries. [`climb_trajectory.zig`](../src/voxel_app/climb_trajectory.zig) plans and evaluates climbs; [`player_climb_tests.zig`](../src/voxel_app/player_climb_tests.zig) covers climb behavior and clearance. [`main.zig`](../src/voxel_app/main.zig) contains Q, streaming-pin, and placement integration tests.
- [`standing_space.zig`](../src/voxel_app/standing_space.zig), [`block_collision.zig`](../src/voxel_app/block_collision.zig): supported-space search, separate clearance/contact footprints, nearest-offset selection, and geometry shared with movement. Service query tests cover edit ordering, package isolation, cancellation, failures, and subscription-free searches.
- [`resource_lifetime_tests.zig`](../src/engine/resource_lifetime_tests.zig): headless shared-model and scene/engine resource lifetime checks, including allocation failures.
- [`hierarchy_tests.zig`](../src/engine/hierarchy_tests.zig): nested transforms, parent updates, reparenting, ownership, and dirty instances at large positions.
- [`render_coordinates_tests.zig`](../src/engine/render_coordinates_tests.zig): camera precision and rendering-frame invariance.
- [`scene_object_visibility.zig`](../src/engine/scene_object_visibility.zig), [`scene_object_visibility_tests.zig`](../src/engine/scene_object_visibility_tests.zig): sparse occupied cells, flat differential checks, allocation-free relocation, registration growth/removal, camera/cascade independence, and teleports.
- [`flat_object_visibility.zig`](../src/engine/flat_object_visibility.zig), [`object_visibility_tests.zig`](../src/engine/object_visibility_tests.zig): registry reference, per-pass homogeneous clipping, conservative bounds, animation envelope, billboards, wrapping, and procedural terrain. `zig build test-render` runs these and the coordinate/hierarchy tests for both topologies.
