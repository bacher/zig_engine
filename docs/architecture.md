# Architecture as implemented

This is an initial description extracted from the source and existing documentation on 2026-10-06. It records current behavior for review; it is not a specification of the intended final engine. The review points below distinguish observations from decisions that still need the owner's input. The extraction used static source inspection, not a new visual or performance validation run.

Construction ownership, transport and soil descriptions were reconciled with PR #66 on
2026-11-15. Validation scope and outstanding measurements are recorded in the linked reports.

## System overview

The project is a Zig 3D engine with two executable applications. The engine supplies a window integration, scene objects, camera controls, asset loading, GPU resources, and a fixed sequence of rendering passes. The demo application assembles a scene to exercise those facilities. The voxel application adds generated terrain, asynchronous world access, streaming, optimistic editing, and automatic quarry-to-warehouse jobs on the service executor.

The voxel world has four distinct kinds of state:

1. World-data-owned terrain and player inventory.
2. Simulation-owned construction targets and lifecycle, warehouse stock and deliveries, and extraction zone claims and blocks.
3. The main thread’s cache of terrain, construction targets, and extraction-zone blocks, with unacknowledged local edits applied on top of authoritative snapshots.
4. The engine's GPU geometry, which represents exposed faces rather than complete block contents.

Changes flow from application commands to the service and back through subscriptions. Rendering consumes the resulting geometry; it does not decide whether a block edit is valid.

```mermaid
flowchart TD
    Demo[Demo application] --> Engine
    Main[Voxel application main thread] --> Engine
    Main -->|load, evict, edit| Service[World-data service worker]
    Clock[Common world clock] -->|coalesced time| Service
    Service -->|executor-local admissions and phases| Quarry[Quarry scheduler and accepted jobs]
    Service -->|frozen borrowed sources| Capture[Persistence encoder]
    Capture -->|bounded encoded output| Writer[WAL writer]
    Service -->|async generation-safe reads| Base[Installed base]
    Writer --> Disk[Durable WAL and base compaction]
    Service --> Generator[Deterministic terrain generator]
    Service -->|terrain blocks, masks, or faces| Main
    Service -->|construction snapshots and progress deltas| Main
    Service -->|extraction zone snapshots and changed cells| Main
    Main --> Cache[Composed optimistic world cache]
    Cache -->|local face extraction| Upload[GPU upload queue]
    Main --> Upload
    Engine --> Scene[Active scene]
    Scene --> Grid[VoxelGrid]
    Upload --> Grid
    Engine --> GPU[WebGPU rendering and presentation]
    Grid --> GPU
```

The arrows show responsibilities and data flow, not separate processes. Construction,
warehouse and quarry state use the same service executor and coordinated capture while
retaining separate authority. The common clock has an independent producer; automatic
quarry admission and phase completion run locally on the executor.

## Code map

| Location | Responsibility |
| --- | --- |
| [`build.zig`](../build.zig) | Per-application configured engine libraries, demo and voxel executables, content installation, run steps, and test aggregation. |
| [`src/engine/root.zig`](../src/engine/root.zig) | Public engine exports and selected third-party library exports. |
| [`engine.zig`](../src/engine/engine.zig) | Initialization, model registry, active scene, callbacks, render passes, and main loop. |
| [`scene.zig`](../src/engine/scene.zig) | Immutable world layout, reference to shared world pipelines, objects, groups, one directional light, camera/controller, instance buffer, and voxel grid. |
| [`world_layout.zig`](../src/engine/world_layout.zig) | Runtime dimension validation, coordinates, storage IDs, compile-time wrapping, and shader specialization. |
| [`world_pipeline_cache.zig`](../src/engine/world_pipeline_cache.zig) | Engine-owned world pipeline sharing, shader compatibility keys, reference counting, and final-release eviction. |
| [`game_object.zig`](../src/engine/game_object.zig), [`game_object_group.zig`](../src/engine/game_object_group.zig) | Transform hierarchy and per-object animation state. |
| [`pipelines/`](../src/engine/pipelines), [`bind_group_layouts/`](../src/engine/bind_group_layouts), [`shaders/`](../src/engine/shaders) | GPU pipeline construction, binding layouts, and WGSL behavior. |
| [`voxel/`](../src/engine/voxel) | Face records, upload queues, GPU residency, and slot allocation. |
| [`src/demo_app/main.zig`](../src/demo_app/main.zig) | Example scene construction, object updates, and GUI integration. |
| [`src/voxel_app/main.zig`](../src/voxel_app/main.zig) | Streaming policy, response reconciliation, tools, surface extraction, and upload coordination. |
| [`world.zig`](../src/voxel_app/world.zig) | Block contents, operations, local cache, and optimistic replay. |
| [`world_data_service.zig`](../src/voxel_app/world_data_service.zig) | Command ordering, authoritative revisions, subscriptions, batching, and retained modifications. |
| [`world_service_client.zig`](../src/voxel_app/world_service_client.zig) | Per-client request IDs, command submission, checkpoints, and reply consumption. |
| [`world_service_protocol.zig`](../src/voxel_app/world_service_protocol.zig), [`world_service_mailbox.zig`](../src/voxel_app/world_service_mailbox.zig) | In-process request and reply types, payload cleanup, and synchronized batch transfer. |
| [`world_service_publication.zig`](../src/voxel_app/world_service_publication.zig) | Worker-side chunk discovery and extraction projections, partial batches under publication limits, and mailbox handoff. |
| [`world_service_regional_publication.zig`](../src/voxel_app/world_service_regional_publication.zig) | Bounded regional job pages, revision checks, and time references for each observer. |
| [`world_service_restore.zig`](../src/voxel_app/world_service_restore.zig) | Saved-world readers and validation across records and terrain. |
| [`automatic_work.zig`](../src/voxel_app/automatic_work.zig) | Shared pause, shutdown, and final-save gate and rotating budget shares for automatic NPC work. |
| [`world_save_capacity.zig`](../src/voxel_app/world_save_capacity.zig) | Read-only save admission checks and capture memory bounds. |
| [`tree_lifecycle.zig`](../src/voxel_app/tree_lifecycle.zig) | Planting and growth validation, tree inspections, pile placement checks, and spatial growth wakes. |
| [`tree_terrain_plan.zig`](../src/voxel_app/tree_terrain_plan.zig), [`tree_felling.zig`](../src/voxel_app/tree_felling.zig) | Staged tree ownership, block and grass changes for planting, uprooting and growth, and exact outgoing membership and terrain edits for felling. |
| [`world_generator.zig`](../src/voxel_app/world_generator.zig), [`perlin_noise.zig`](../src/voxel_app/perlin_noise.zig) | Deterministic heightmap terrain and flat test terrain. |
| [`persistence/`](../src/voxel_app/persistence) | Versioned codecs, bounded encoding, WAL, recovery, compaction, macOS durability adapter, and crash model. |
| [`timer_kernel.zig`](../src/voxel_app/timer_kernel.zig) | Fallible local block-timer planning and allocation-free commit through a fixed cutoff. |
| [`blueprint_runtime.zig`](../src/voxel_app/blueprint_runtime.zig) | Simulation-owned construction progress, membership and lifecycle. |
| [`construction_stream.zig`](../src/voxel_app/construction_stream.zig), [`construction_client.zig`](../src/voxel_app/construction_client.zig) | Typed construction publications, replicas, resync and handoff. |
| [`construction_commands.zig`](../src/voxel_app/construction_commands.zig) | Shared external-intent ledger with bounded replay/acknowledgment. |
| [`construction_geometry.zig`](../src/voxel_app/construction_geometry.zig) | Separate culled geometry for fulfilled targets. |
| [`quarry_scheduler.zig`](../src/voxel_app/quarry_scheduler.zig), [`quarry_jobs.zig`](../src/voxel_app/quarry_jobs.zig) | Retained layer/material opportunities, bounded demand wakes, accepted phases and deadlines. |
| [`player_controller.zig`](../src/voxel_app/player_controller.zig), [`terrain_collision.zig`](../src/voxel_app/terrain_collision.zig) | Application-owned player body, gravity, jumping/climbing, terrain sweeps, and recovery against the local block cache. |
| [`gltf_loader/`](../gltf_loader) | Local glTF JSON, geometry, texture, skin, and animation input support. |

## Build and dependencies

`build.zig.zon` declares Zig 0.16.0 as the minimum version and pins the external dependencies. `zglfw` supplies window/input integration; `zgpu` supplies WebGPU/Dawn; `zgui` supplies the GLFW/WebGPU GUI backend; `zmath` supplies float matrix/vector operations; and `zstbi` supplies image decoding. The glTF loader is a local package.

Each application owns an `engine_config.zig` module injected into its engine build. X wrapping is enabled for the voxel app and disabled for the demo, with coordinate choices evaluated at compile time. The two engine libraries share dependency modules and artifacts. World dimensions remain runtime settings selected at scene creation.

| Command | Build step |
| --- | --- |
| `zig build` | Install both configured engine libraries, applications, and content. |
| `zig build run` | Build/install, then run the demo. |
| `zig build run_voxel` | Build/install, then run the voxel application. |
| `zig build test` | Run registered CPU tests, including coordinates/hierarchy under both wrapping configurations. |
| `zig build test-gpu` | Validate world pipelines, cache sharing/lifetimes, allocation cleanup, and GPU coordinate arithmetic through readback under both configurations with headless Dawn. |

The voxel app resolves its save path against the launch directory and opens/recovers the selected world before creating a window. Saved dimensions and generator settings define the reopened world. Both applications change their working directory to the executable directory before loading assets. The build installs `content/` alongside the binaries. Asset lookup still mixes paths relative to the configured content directory with explicit `content/...` paths.

## Initialization and frame order

The application creates `WindowContext`, its own game state, and `Engine`, then loads models and creates a scene with explicit `WorldSettings`. The scene owns a validated immutable layout and acquires a reference to world pipelines in the engine cache. Unwrapped scenes share one set; wrapped scenes share when their x widths match. The first scene created becomes active. Other scenes can be allocated, but update and draw use only `engine.active_scene`. The caller must destroy all scenes before `Engine.deinit`; the final scene reference releases its pipeline set.

`Engine.init` enforces one live engine instance. It uses the graphics context supplied by `WindowContext`, creates pipelines and shared GPU resources, initializes image loading, and installs an input controller. Both example applications separately initialize and deinitialize the GUI backend.

Before entering its render loop, the voxel application starts the world-data service and requests a supported standing space on its existing client. The service searches current blocks on its worker and returns only a position or error, without creating terrain subscriptions. The application sets the player's feet and camera there, then resumes the common simulation clock and normal neighborhood streaming. Automatic
quarry scheduling runs on the service executor. Regional job snapshots and changes reach
the game through ordinary chunk subscriptions and `ResponsePackage`, alongside a common
time reference; no NPC rendering is required. See [regional task observation](validation/regional-quarry-jobs.md).

`Engine.runLoop` prepares the initial active scene's instance buffer, then repeats:

1. Poll GLFW events. Key-press callbacks can execute application logic here.
2. Handle window close through the optional application close callback. The application handles Escape in `onUIKeyPress` and owns its menu state and rendering; its Exit action calls `Engine.requestExit`, which invokes the same close callback. The voxel app can defer exit while it drains and saves, continuing the render loop.
3. Sample monotonic elapsed time independently of GPU statistics, advance gameplay time and frame delta unless paused, reset frame statistics, and poll mouse state/cursor capture. Storage and shutdown deadlines use a separate monotonic real-time clock.
4. Update the active scene's camera aspect ratio and its optional spectator controller. The spectator controller is inactive while paused or gameplay input is blocked.
5. Call the application's `onUpdate` callback. The voxel app receives block updates, advances the player against the resulting local cache, refreshes streaming, rebuilds surfaces, and uploads geometry here.
6. Draw the active scene, post-process, and invoke `onRender` for overlays.
7. Submit GPU commands and present. Handle a reported swapchain resize.
8. Remove released keys from the held-key state.

Rendering, camera orientation, and local movement consume monotonic frame elapsed time. The player splits the complete elapsed interval into steps no larger than 1/120 second, consuming the final fractional step immediately; this is a numerical stability bound, not a 120 Hz input/update limit. There is no time clamp or dependency on world-worker progress. Loss of window focus freezes controls, and the first focused frame consumes no paused movement interval. Skeletal animation evaluation remains draw-driven and derives visual time from the gameplay clock. The single-player menu freezes that clock, player movement, world ticks, and background simulation dispatch, while rendering, accepted edit reconciliation, streaming, and persistence continue.

The engine exposes independent `setPaused` and `setGameplayInputBlocked` methods. Pause transitions discard the transition frame interval so the paused interval never becomes movement; input transitions release/restore cursor capture and reset mouse deltas without changing simulation time. The voxel app cancels holds and queued controls in `onGameplayInputChanged` and gates background simulation in `onPauseChanged`. Its menu policy can disable pausing for future multiplayer sessions while still blocking input. The application draws its menu after its other UI and dispatches Resume/Exit actions itself; the engine contains no menu state or rendering.

The warehouse implementation shares the world-service executor while retaining separate world-data and simulation state domains. The full economy's scaling topology and processing cadence remain open. A separate worker at 20 or 40 steps/s was an exploratory option, not a requirement; the [simulation timing rules](simulation-notes.md#world-time-and-no-offline-progress) do not require fixed processing ticks. The service now interleaves client commands with bounded event-driven quarry admission and due job phases; [automatic scheduling](validation/automatic-quarry-scheduling.md) replaces the block-edit example. [Warehouse Q22](../specs/features/warehouses.md#q22--initial-execution-of-simulation-owned-warehouses) records this initial execution, its load-validation requirement, and retained independent/partitioned alternatives. Warehouse stock and accepted deliveries use local bounded transitions on that executor, with the same transaction used by normal gameplay and controlled headless tests. Main-thread render/surface extraction stalls can still delay visible feedback. Player collisions use the latest delivered cache state, including optimistic edits, rather than waiting for authoritative worker state.

## Ownership and concurrency boundaries

| State/resource | Current controlling owner |
| --- | --- |
| Window and graphics context | Application's `WindowContext`. |
| Common pipelines, shared world pipeline cache, engine input controller, all models created by engine helpers | `Engine`. World pipeline sets are evicted on final reference release; models remain until engine teardown. |
| World layout, reference to cached pipelines, scene objects, cameras, groups, one directional light, instance buffer, voxel grid | `Scene`, which the application must destroy. |
| Special model pointers returned by loading helpers | Borrowed from `Engine`; tracked separately from regular model IDs. |
| Standalone textures returned by `loadTexture` | Caller; destroy after every borrowing model (normally after engine teardown). |
| Authoritative world state, client endpoints, request/reply queues | `WorldDataService`. Only its worker accesses authoritative state while running. |
| Local block cache, outstanding commands, streaming state, player/controller and five-second position history | Voxel application's main thread. |
| Face arrays in a received surface | Receiver, until ownership transfers to `VoxelGrid`'s upload queue. |

GPU operations run on the application thread. The service generates data and face records without accessing GPU resources.

For a saved world, `WorldDataService` owns startup and installs restored state before launching any background tasks. The restore module reads terrain on demand and checks saved records against terrain and the records they depend on. Startup restores construction claims before quarries and warehouses, then checks log-pile and tree state and restores workbench and gatherer registrations before completing delivery validation. Chunk loads validate the protected floor and tree-growth records before installing the chunk.

Save capacity checks borrow state from the executor. Admission reserves capacity for planned records, including unreturned construction baskets and reserved log piles, and uses conservative terrain bounds where possible. After applying eligible player checkpoints, the service checks the terrain and final working memory requirements and sets the encoder queue budget. The service applies admitted mutations, freezes sources, starts the persistence job, and tracks its completion.

Tree validation borrows the worker's terrain reads, spatial claims, and eligible player bodies. An inspection can report known mask blockers while a saved chunk is still loading. The worker owns read and capture waits and save admission. Once all preparation succeeds, it commits tree terrain, inventory, growth records, log piles, cut progress and workbench changes together as required by the edit.

The executor wakes food-dependent work, samples the nine admission classes, and uses `automatic_work.zig` to divide 256 examinations and 16 starts among the ready classes. The first position rotates each turn. The service keeps each scheduler's readiness and commit checks close to the live state and clock. Blueprint authority also gates tree growth and paid cut completion, while logistics admissions also wait for retained capture sources. Food turns and stock turns still arbitrate individual objects during scheduler work.

Each producer/consumer thread uses its own `Client` endpoint and controls its request-ID counter. The service owns the endpoint and its queued replies until teardown. The worker owns subscription state and packages under construction. Client methods use the shared request mailbox for submission and command-ledger accounting, and the worker uses that same queue to order requests with helper completions. The service allocator must support concurrent allocation.

Submission transfers owned request payloads to the queue on acceptance. The worker publishes owned reply packages, which move to the caller when it takes or waits for them. The caller then consumes or frees them using the service allocator. This ownership includes publication leases until their corresponding payloads are released. The service cleans up unclaimed replies after callers stop using the endpoints and the worker exits.

The service orders publication to observers before operation acknowledgments and resolves terrain dependencies and retry deadlines. The publication modules borrow the worker's current state to assemble terrain and discovery replies and project regional jobs. A partial batch can send a complete terrain and extraction pair while keeping operation acknowledgments queued. The mailbox handoff advances sent revisions and regional job cursors for matching subscription tokens after the mailbox accepts the package.

The blueprint capture workflow follows these ownership boundaries:

- The main thread owns selection/UI state and captures the player's predicted real+planned view,
  including effective pending edits, into detached immutable data. Later source changes or
  prediction rebases do not alter it.
- A bounded helper validates detached contents in isolation, without live world pointers or
  source coordinates. The client owns the checked candidate until Save is submitted.
- WorldDataService receives the checked definition for persistence. A submitted operation owns
  its payload independently of UI cleanup; unconfirmed candidates never enter autosave.

Capture uses ordinary full-block subscriptions rather than persistence mutation-freezing holds.
Jobs, memory, source retention, and cancellation/shutdown cleanup must remain bounded, and stale
results must not affect a newer draft. Large application admission prepares a versioned dependency
snapshot and resources before atomic publication. Blueprint dialogs block controls while simulation
and service processing continue. These responsibilities are implemented by the capture helper, runtime indexes, and service admission pipeline.

The [feature plan](../specs/features/blueprints.md#plan) defines the detailed capture/helper/Save
protocol and retains the rejected service-owned capture alternative. Selection geometry and
horizontal limits belong to the [capture rules](../specs/features/blueprints.md#capture-and-input) and
[R54/Q25](../specs/features/blueprints.md#horizontal-size-and-wrapped-target-uniqueness).
The [resource accounting](../specs/features/blueprints.md#reference-workload-and-resource-accounting)
defines the supported workload, memory considerations, and required measurements.

The [construction ownership implementation](../specs/features/construction-state-ownership.md)
keeps separate simulation and terrain state domains on the current service executor initially.
Simulation owns active targets; world-data keeps ordinary terrain and player inventory. Chunk
references and immutable definitions replace the proposed in-cell markers. Separate construction
subscriptions carry progress, and bounded per-chunk materialization returns cells to terrain
before releasing site restrictions. Composed reads, safe immutable snapshots, and shared capture
span both domains. `blueprint_runtime.State` holds progress and target-bearing chunk groups;
`construction_stream` and `construction_client` carry typed snapshots, batched index deltas,
discovery and per-portion handoff state. Filled targets use a separate culled voxel surface;
pending targets retain miniature rendering. Full snapshots use a dedicated payload with
read-only arrays; executor-local cleanup cursors never cross that boundary. Compact payloads
and client grouping reuse remain [measured follow-ups](validation/construction-transport.md#snapshot-payload-boundary).
[Warehouses follow construction](../specs/features/construction-state-ownership.md#q8--construction-first-then-warehouse-integration)
and extend that simulation-state/capture boundary with distinct inventory records and full-object
snapshots. Common identity and query paths must distinguish real built targets from packed cargo;
a construction's completion must never materialize or retire a warehouse in its cavity.
`warehouse_state` owns stock, active capacity, lifecycle, derived layouts and envelope claims;
`warehouse_deliveries` retains accepted cargo and destination promises. `warehouse_commands`
extends the shared external-command ledger, while automatic batches use executor-local APIs.
`warehouse_stream` and `warehouse_client` provide identity-only chunk discovery, independently
subscribed scalar snapshots, evaluated-command fences and optimistic reconciliation. Movement
reads packed occupancy separately from support/capture reads. The persistence transaction
captures terrain, construction, warehouse and delivery records, extraction zones, and player
inventory together.
Native evidence and remaining workload limits are in [warehouse validation](validation/warehouses.md).

Packed rendering is independent of terrain surface residency and shaders. Cube goods use flat
explicit-direction exposed-face records; irregular goods and full packaging use separate
instanced batches. Sources retain chunk-relative coordinates and update on relevant logical
changes. Loose pallets use an auxiliary source for both block and surface subscriptions, allowing
cargo and the free-base pallet/icon to switch without rebuilding terrain surfaces. See
[packed blocks](packed-blocks.md) for shared appearance and physics contracts.

The general [save compatibility policy](persistence.md#save-compatibility) applies to the
whole world, including blueprints. There is one current game logic; blueprint definitions
and unfinished instances do not select historical rules. Before the first release,
incompatible development saves are rejected through world-save version gates rather than
preserved through compatibility work. Any future migration policy between released game
versions will be designed separately.

The voxel app fences the common clock and new automatic starts, submits remaining local commands, and destroys the service before destroying its game state and engine. Accepted quarry jobs are saved at their current phase and resume from that cut. Service shutdown commits already submitted edits, skips pending generation work, and frees unconsumed replies. Persistent worlds drain admitted actions and player checkpoints before final capture, while unfinished road work is saved as typed chunk obligations and resumes after loading. A delayed or failed save keeps the loop responsive and offers wait/retry, cancel exit, and explicit quit without saving. See [persistence](persistence.md) for the storage lifecycle.

## Read next

- [Scenes, objects, and input](scenes.md): object model, transforms, ownership, and controls.
- [Rendering](rendering.md): passes, geometry paths, shadows, and post-processing.
- [Assets and animation](assets-animation.md): asset import, model instances, playback, and resource limitations.
- [Voxel world](voxel-world.md): generation, protocol, cache reconciliation, streaming, and GPU capacity.
- [World change notifications](world-change-notifications.md): executor-local spatial and logistics wakes.
- [Spatial claims](spatial-claims.md) describes executor-local cell, region, and shape queries.
- [Coordinates and rendering precision](coordinates.md): CPU/GPU conversion rules and range guarantees.
- [World configuration](world-configuration.md): runtime dimensions, compile-time topology, validation, immutable ownership, and specialized pipelines.

## Review points

These are questions raised by the current implementation. Resolved decisions and investigated proposals are marked explicitly:

1. **Engine/application boundary (resolved).** Applications choose runtime dimensions at scene creation and optional x wrapping at compile time. The layout remains immutable, chunks stay fixed at 32³, and the engine shares specialized GPU pipelines across compatible scenes. The voxel app always wraps x. See [world configuration](world-configuration.md) and the [original research](world-configuration-options.md).
2. **Scene lifetime (resolved).** Applications own scenes; the engine owns all models created through its helpers, including its built-in debug wireframe cube. Objects borrow models and own their instance/animation state. Scene teardown clears the active pointer and releases instance resources; engine teardown asserts that all scenes are gone and releases shared assets and GPU resources. Standalone textures remain caller-owned. See [scene and model lifetime](scene-lifetime-options.md) for the ownership contract, retention tradeoff, and verification limits.
3. **Scene mutation (resolved).** Scenes support object creation and deletion during gameplay through scene-owned removal APIs. Deleting a group removes its current transform descendants; reparented-out objects/groups survive. Deleted instance slots are reused, and CPU/GPU storage grows subject to allocation success and device buffer/binding limits, replacing the arbitrary 4096-object cap. Mutations run on the application thread before drawing; removal invalidates borrowed object/group pointers and preserves shared models. See the [scene mutation contract](scenes.md#scene-mutation-contract). Voxel residency and upload behavior is unchanged; [voxel follow-ups](voxel-world.md#deferred-capacity-and-lifetime-work) are deferred.
4. **Lighting (resolved).** The current renderer supports one directional light per rendered scene. The scene stores it by value, rejects a second addition, and uses its three cascades consistently in shadow and forward passes. Future lighting will allow at most one directional light alongside multiple point and spot lights; local lights are deferred and will require light accumulation and independent shadow allocation. Color and intensity remain unused by current shading. See the [lighting contract and extension plan](rendering.md#lighting-contract-and-extension-plan).
5. **Simulation timing (resolved).** Local player/camera controls consume monotonic wall time every frame, independently of world-worker progress or tick rate. Player integration subdivides the full frame interval for collision/gravity stability without an artificial update-rate cap. Future world gameplay has an independent configurable fixed step around 20–40 ticks/s; its exact rate and scheduler remain deferred until that simulation is introduced. Cosmetic animation remains tied to presentation time; future gameplay timers/events belong to simulation time. See [player controls and timing](scenes.md#player-controls-and-timing).
6. **Optimization policy.** Ordinary scene objects use independent camera/cascade frustum queries over [sparse occupied cells](scene-object-visibility.md), with a flat small-scene path. Voxel streaming still has fixed boxes, permanent reveal flags, and a one-way radius reduction under capacity pressure. Which of those streaming policies are acceptable lasting behavior, and which are temporary measures?

## Evidence and verification limits

The source links identify the implementing modules. The subsystem documents link to the relevant test files and describe what they cover. `agent-sessions/` contains historical session logs; those logs may explain past work but do not override current source behavior.

CPU tests do not establish full GPU rendering, resize, or multi-light correctness. The scene/model lifetime changes are additionally covered by headless Dawn resource-count and allocation-failure checks under both wrapping configurations. These exercise real teardown paths with the graphics context still alive, but do not validate window initialization, input callback behavior, or interactive appearance. Review corrections can distinguish a documentation error, an implementation bug, and a desired design change.
