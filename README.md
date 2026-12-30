# zig-engine

A Zig 3D engine with a demo application and a voxel-world application. The engine renders scene objects, animated meshes, terrain, skyboxes, and voxels through WebGPU, with cascaded directional shadows and screen-space ambient occlusion (SSAO).

## Build and run

This migration branch targets Zig 0.17.1. Both applications build and GPU validation passes. A local array adapter in the cancellation regression test works around a known standard-library allocation bug; see the [migration report and standalone reproducer](docs/validation/zig-017-migration.md) for validation status.

Dependencies are pinned in `build.zig.zon`, including temporary `bacher/zgpu` and `bacher/zgui` forks. The glTF loader uses the ported local `gltf_loader/` package. No external checkout or `--fork` option is required. `upgrade-deps.sh` refreshes these explicit pins; change revisions deliberately after validation.

```shell
zig build             # Build/install the library, both applications, and content
zig build run         # Run the demo application
zig build run_voxel -- --create-world saves/my-world # Create a saved voxel world
zig build run_voxel -- --world saves/my-world        # Reopen it
zig build run_voxel -- --ephemeral                   # Run without saving
zig build test        # Run registered unit/regression tests
zig build test-render # Run CPU scene visibility, coordinate and hierarchy tests
zig build test-persistence # Run CPU persistence format/storage tests
zig build test-world-service # Run world authority, construction and command protocol tests
zig build test-construction-client test-construction-geometry # Run construction streaming and surface extraction tests
zig build test-warehouse test-warehouse-client test-packed-geometry # Run warehouse state, client and geometry tests
zig build test-world-service -Dtest-filter='automatic workbench freight' # Run automatic production and warehouse delivery scenarios
zig build test-direct-workbench # Check direct route geometry, discovery and allocation
zig build test-world-service -Dtest-filter='direct workbench' # Exercise direct inputs and save recovery
zig build test-world-service -Dtest-filter='direct construction' # Exercise direct builders and site order
zig build bench-direct-workload -Doptimize=ReleaseFast # Measure direct delivery, warehouse competition and idle scheduling
zig build bench-tree-workload -Doptimize=ReleaseFast # Measure forest simulation, food contention and save/reload
zig build test-quarry-supply # Run whole-quarry supply geometry and live destination selection tests
zig build test-quarry-scheduler # Run bounded opportunity matching and fairness tests
zig build test-construction-scheduler # Check warehouse matching and construction work scheduling
zig build test-world-service -Dtest-filter='automatic construction' # Exercise automatic deliveries to applied blueprints
zig build test-regional-observation # Check regional quarry/construction task data and client recovery
zig build bench-quarry-publication -Doptimize=ReleaseFast # Opt-in synthetic packet/page/delta limits; docs/validation/bounded-regional-publication.md
zig build test -Dtest-filter='regional quarry' # Run real service and Game prototype observation acceptance
zig build test-app -Dtest-filter='regional construction' # Check delivery and mounting through the game client
zig build test-world-service test-quarry-scheduler -Dtest-filter='automatic quarry' # Run normal automatic quarry delivery headlessly
zig build bench-quarry-workload -Doptimize=ReleaseFast -Dquarry-suite=true # Opt-in real automatic workload, capture and restore; docs/validation/quarry-workload.md
zig build test-quarry-workload -Doptimize=ReleaseSafe # Fast workload harness clock, save and geometry regressions
zig build test-generation # Run geography/topology/regeneration regressions
zig build generation-map -Doptimize=ReleaseFast -- /tmp/world.ppm 12345 3
zig build benchmark-generation -Doptimize=ReleaseFast -- 12345 3
zig build test-gpu    # Optional headless Dawn GPU checks (requires graphics adapter)
```

The applications load installed content relative to the executable directory. See [architecture](docs/architecture.md) for the build and startup flow. For headless authority scenarios, see [world service test fixtures](docs/world-service-testing.md).

The voxel app requires world save format 30 and generator ID 2, version 2 for both
natural and flat worlds. Earlier worlds are rejected without migration.
[Save compatibility](docs/persistence.md#current-version-gates)

## Documentation

The [design principles](DESIGN_PRINCIPLES.md) prioritize throughput for world simulation and the world-data service, allow low-latency client behavior that preserves overall performance, and define consistency and simplification tradeoffs for a massive automated world.

The game vision describes the long-term direction and open design questions that should inform technical and gameplay decisions. It is a living reference, not a final requirements specification or a release plan.

The subsystem documents describe the current implementation, extracted from existing docs and source. The initial extraction is for review; it does not establish that every implementation choice is intended behavior.

| Document | Contents |
| --- | --- |
| [Design principles](DESIGN_PRINCIPLES.md) | Shared priorities and tradeoffs for feature design and integration, including consistency and acceptable loopholes. |
| [Game vision](docs/game-vision.md) | Long-term gameplay, world, logistics, construction, progression, simulation direction, and open decisions. Start here for intent. |
| [Simulation notes](docs/simulation-notes.md) | Intent and constraints for the upcoming simulation, selected warehouse architecture, gameplay examples, and scaling alternatives. |
| [Simulation open questions](docs/simulation-open-questions.md) | Resolved warehouse contracts, remaining simulation decisions, and feature-specific follow-ups. |
| [Blueprint specification](specs/features/blueprints.md) | Capture/application, isolated and composed validation, five-neighbor assembly, and the 100×100×32 workload; see [implementation validation](docs/blueprints-validation.md). |
| [Extraction zone specification](specs/features/resource-extraction-zones.md) | Quarry designation, automatic delivery, manual mining, streaming, and persistence. |
| [Tree lifecycle specification](specs/features/tree-lifecycle.md) | Natural trees, planting, player felling, one-time NPC cutting orders and automatic log pickup. [Validation](docs/validation/tree-lifecycle.md) · [Workload benchmark](docs/validation/tree-workload.md) |
| [Warehouse specification](specs/features/warehouses.md) | Pallet-storage behavior, implementation contracts, acceptance criteria, rendering choices and remaining validation. |
| [Food specification](specs/features/food.md) | Gatherers, perishable stock, local NPC payment and food freight. See the [acceptance evidence](docs/validation/food.md) and [workload measurements](docs/food-workloads.md). |
| [Direct workbench deliveries](specs/features/direct-workbench-deliveries.md) | Workbench output deliveries to nearby benches and construction sites, with warehouse fallback. [Acceptance evidence](docs/validation/direct-workbench-deliveries.md) · [Workload measurements](docs/validation/direct-delivery-workloads.md) |
| [Construction state ownership](specs/features/construction-state-ownership.md) | Core construction ownership and streaming implemented; spec partially complete pending broader performance validation. Warehouse integration extends the same state/capture boundary. Includes remaining follow-ups and evidence. |
| [Packed blocks](docs/packed-blocks.md) | Reusable cube/irregular cargo rendering, collision, support and transfer contracts. |
| [Multiblock structures](docs/multiblock-structures.md) | Shared vocabulary for registration, claims, lifecycle, and visual substitution. |
| [Architecture and review points](docs/architecture.md) | Subsystem map, engine/application boundaries, state ownership, concurrency, startup, and frame order. Start here for implementation. |
| [Scenes, objects, and input](docs/scenes.md) | Scene contents, transform hierarchy, instance updates, current visibility index, controls, and lifetime. |
| [Rendering](docs/rendering.md) | Pass sequence, geometry paths, shadows, SSAO, GPU layouts, and current rendering limitations. |
| [Assets and animation](docs/assets-animation.md) | glTF subset, shared models, textures, per-object playback, and resource ownership. |
| [Persistence](docs/persistence.md) | Save selection, lifecycle, durability, memory, and validation commands. |
| [Voxel world](docs/voxel-world.md) | Generation, service protocol, optimistic edits, streaming, masks, revisions, persistence, and capacity. |
| [Coordinates and rendering precision](docs/coordinates.md) | f64 CPU positions, signed chunks, camera-relative GPU coordinates, wrapping, and regression coverage. |
| [World configuration](docs/world-configuration.md) | Runtime dimensions, compile-time optional x wrapping, immutable layouts, shader specialization, and validation. |
| [World configuration research](docs/world-configuration-options.md) | Original tradeoff analysis and isolated compiler measurements. |

The [world generation specification](specs/features/world-generation.md) defines the natural
world: 2048×1024×32 chunks, connected continents and islands, climate belts, mountain ranges,
finite deposits, forests, and an immutable deeprock floor. Climate queries are shared by
generation, rendering, and future simulation. Old saves using generator IDs 0/1 are rejected.
Current support targets X:Y = 2:1 at the default size and at half/double every dimension;
[world configuration](docs/world-configuration.md#creating-a-world) lists all three sizes
and their validation status.
The [validation report](docs/validation/world-generation/README.md) records seed maps,
regeneration benchmarks, memory bounds, and CPU/GPU results.

The subsystem docs link to implementing modules and existing tests. The [Zig/WGSL type naming agreement](docs/rendering.md#zigwgsl-type-naming-agreement) requires `GPU_` for Zig shader payload types. [TODO.md](TODO.md) is a task list. [Agent session logs](agent-sessions/README.md) are historical records.

## Controls

The voxel app starts in player mode: W/A/S/D walk, mouse movement looks around, and Space jumps up to 1.05 blocks to cross holes or reach a one-block elevation. Holding Space for 0.25 seconds enables automatic climbing of one-block steps and catching nearby hole edges without ground support. Pressing Space while airborne enables climbing immediately, only while held; releasing Space or movement cancels an ascent and resumes gravity. Grounded ascents ease over 0.25 seconds while moving forward, and small airborne lip catches use shorter ascents to preserve walking speed. A hole with a far edge one block higher requires jumping first; keep holding Space to enable climbing after 0.25 seconds, or release and press it again in flight to enable climbing immediately. Terrain blocks stop movement, gravity is 10 m/s², and one block is one metre.

Q switches between player and debug spectator modes. Each spectator excursion starts at the player's eyes; the player freezes and returning restores its position and view. Spectator controls are W/A/S/D, Space/C for up/down, and looking by moving the mouse without holding a button, as in player mode. The demo app uses these spectator controls by default. Escape opens or closes the in-game menu. Resume closes the menu; Exit quits through the normal save-on-exit flow. The menu pauses single-player gameplay, including world time and automatic quarry and construction starts, and releases the cursor. Ctrl+E toggles SSAO, Ctrl+R toggles its debug view, and Ctrl+B toggles blur; B opens the blueprint chooser.

In debug builds of either app, press F3 during gameplay to release the cursor and use the debug panels. Gameplay controls are blocked while the simulation continues. Press F3 again or Escape to return to gameplay.

Expand **Lighting** and choose **Natural**, **Cozy**, **Stylized**, or **Graphic** under **Presets**. To keep the current lighting and color grading, enter a name and click **Save preset**. Use **Load saved preset** to switch looks. Both apps use `lighting-presets/` in the launch directory. Debug builds restore the last selected or saved preset on startup. Release builds start with the default Natural look. [Lighting presets](docs/rendering.md#lighting-presets)

In the voxel app, M toggles the [world map](docs/world-map.md). The inset map shows the whole world's terrain and a gold directional player marker. Spectator mode adds a cyan directional marker and dims the original player marker. While the map is open, movement, camera look, and block tools are blocked; simulation continues. M, Escape, or the Close button returns to the game. Escape closes the map before opening the game menu.

Debug builds let you teleport the active player or spectator by clicking the map with Mouse1. A successful teleport closes the map. Player destinations use the current safe standing surface; spectator destinations are four metres above the generated land or water. Release builds keep the map view-only.

In player mode, inventory holds one block. Hold E or the left mouse button to extract a block with empty hands, or for one second to place the carried block. Extraction takes 0.5–6 seconds depending on the source material: sand takes one second, soil and crushed stone 1.5 seconds, and natural stone six seconds. The [material timing table](specs/features/resource-extraction-zones.md#material-yields-and-extraction-duration) lists the initial values. Bare and grassy soil provide the same support. Soil needs at least six supports in the layer of 3×3 cells below it, including the center. Any gaps must share one outer edge. Exposed ordinary soil grows grass after 30 minutes. Construction soil stays bare until the whole site has materialized. Releasing early, changing target, or moving out of reach cancels work. Each action requires a fresh press, and the next action waits for the world service's acknowledgment. Leaves can be cleared without receiving an item. Metal ore, limestone, clay, and coal each yield one item of their own type, can be stored in warehouses, and can be placed with their original structural rules. Their material, mining yield, and geological support behavior remain the same before mining and after placement. Deeprock cannot be changed. Mining preserves material conversions: stone yields crushed stone, earth yields dirt, and adaptive roads yield their placeable item. Ordinary single-block edits update inventory and terrain optimistically and restore them together on rejection.

Hold E or Mouse1 for one second with a sapling in hand to plant it on top of bare or
grassy soil in a temperate or steppe region. The preview warns about obstacles in the
future crown. A sapling grows into a young tree after 10 world minutes and becomes an
adult 20 world minutes later. Aim at the tree to see its stage, remaining time and any
obstruction delaying its growth. Hold extraction with an empty hand for half a second
to recover a sapling.

With empty hands, hold extraction on a living trunk for 10 seconds to fell a young or
adult tree. The logs collect at the root and, when there is room, on one adjacent column.
Aim at a packed log and hold extraction to take one. Couriers can collect from every
pile automatically for eligible workbenches and log warehouses. Placed logs take
three seconds to extract. [Tree lifecycle](specs/features/tree-lifecycle.md)

Press Tab in ordinary player control to craft the carried block. A log makes one block of
planks or one sapling in 10 world seconds, or one toolbox in 20. One block of planks makes
one pallet or one toolbox in 10 world seconds, or one basket in 20. Recipes wait for a newly acquired
block to be confirmed. Selecting a recipe closes the dialog. You can keep walking, looking
around and using the input while the long bottom bar advances.
Tab reopens the active craft with its remaining time and **Cancel**. Cancellation discards
progress and returns to the recipes; Escape only dismisses the dialog. Spending the input
cancels its craft, and a completed craft replaces it once. The map allows crafting to
continue; the single-player menu pauses it. Saves retain remaining world time, with no
progress while closed. Empty hands show `You need a block in your hands to craft.`;
other carried materials show `No recipes for this block.`
See [hand crafting](specs/features/hand-crafting.md).

In debug spectator mode, Tab switches between removing (the initial mode) and putting. Left click performs the active mode's action instantly; X also removes in removing mode, and E also places in putting mode. Keys 1-9 select soil, crushed stone, trunk, planks, rebar, reinforced concrete, solid country road, adaptive country road, and pallets. Press 0 for cement or minus for plain concrete. Supported straight runs of 4–12 adaptive road cells form walkable slopes between solid endpoints one level apart; see [country roads](docs/country-roads.md). Reach is four metres from the camera to the edited cube's nearest vertex. Removal measures the first block under the crosshair; placement measures the empty cube adjacent to its hit face, even if that face is beyond four metres. Highlighting and actual actions share the reach check. Removing mode shows green focus edges and skips placement previews. Putting mode shows an opaque cyan outline for allowed placement or red for rejection, matching the green focus outline's width and opacity, with translucent orange outlines around problematic blocks or missing support cells; it hides green focus edges. Hidden hints remain faintly visible through terrain. Rejected placement shows small orange error text at the bottom centre on a translucent rounded background. Actual edit failures show medium red text at the top centre without a background for four seconds; both messages can appear together. Observer presses edit once, and the observer block mode persists across Q excursions. Switching control mode cancels an unfinished player hold; the player inventory is preserved. Placement overlapping the player is rejected, including during spectating. There is no material selection UI yet. See [block placement rules](docs/block-placement.md), [scenes and input](docs/scenes.md), and [voxel tools](docs/voxel-world.md#tools-and-automatic-quarry-work).

Press X in player mode and choose **Quarry** to designate an extraction zone. Click a surface block and the opposite corner of the footprint. Move the mouse down to dig deeper or up to select fewer layers, then click to fix the depth. Keep walking and jumping while selecting; mouse look resumes once the depth is fixed. Press Enter to review the quarry and confirm its bounds. The confirmation dialog releases the cursor and blocks movement and look. Every occupied block must have a mining yield that warehouses support; a box containing leaves, water, or immutable deeprock is rejected in full. Registration also rejects a box whose removal would undermine affected outside or surviving internal constructions or accepted blueprint targets, accounting for existing quarries and every permitted top-down order. No existing warehouse is required. Confirming permanently reserves the entire box against placement, even after it is empty. Certified mining in the highest occupied layer skips outside structural searches. A manual lower-layer removal separately proves immediate safety and all remaining top-down orders. New quarries are enabled. Press Shift+X to manage discovered quarries within 30 m of their permanent bounds, including empty ones. Stop closes new automatic starts while accepted extraction and delivery finish; Enable reopens admission. Manual mining and permanent placement protection remain in force. An enabled quarry automatically extracts its current top layer when a nearby enabled warehouse needs the yielded material and has room; accepted jobs finish extraction and haul on the common clock. [Extraction zone specification](specs/features/resource-extraction-zones.md)

Choose **Cut trees** from X to assign a one-time lumberjack order. Your first click
sets the XY corner. Click the ground to start one layer above it, or click a living
tree to start at its root height. Click the opposite XY corner, then move the mouse
up or down to extend the box above or below the first layer. Click again to fix the
height, even for a single layer. Press Enter to review the
box, the count of eligible adult roots, and the worker limit. Confirm to use the current
eligible count. Escape backs out of review or cancels the draft. Shift+X also lists nearby
cutting orders with remaining trees, working lumberjacks, and food waits. Stop prevents
new starts, Enable resumes them, and Cancel order releases unstarted targets. Paid
cuts finish in either case. [Tree lifecycle](specs/features/tree-lifecycle.md)

Confirmed quarries have yellow striped frames and cutting orders have green striped
frames during ordinary play. Stopped work has gray stripes. Quarry bounds remain after
exhaustion, while cutting order frames disappear when the order completes or is canceled.

Warehouses use a rectangular 1–5 by 1–5 pallet base on an eligible floor, with a clear one-block
border and five empty cells above the pallet layer. Right-click a pallet within four metres
to select the stored material and register the warehouse. The dialog closes when registration
succeeds. Right-click a registered base or its goods to manage capacity, stop/enable automatic
work, or change material/unregister when stopped, empty and free of obligations. Each fresh
player Mouse1/E press transfers one item after about 100 ms. Observer transfers are instant
and require the selected material to match when adding.
Capacity changes repack stock and may displace an overlapping player. Craft pallets from
planks by hand or at a workbench, or select them in debug spectator mode with 9.
Toolbox is the sixteenth warehouse material. A toolbox is a solid red case that can be
recovered and stored. It needs an eligible floor directly below and supplies no structural
support. See the [warehouse spec](specs/features/warehouses.md).

Place a basket on real floor to start a gatherer's hut. Its first harvest takes 60 world
seconds in temperate terrain without competing baskets. Right-click the basket to see stock,
efficiency, progress and its local food coverage. Aim at the basket with empty hands and
use Mouse1/E to take its food as one crate. A food warehouse also shows its exact stock and
coverage. Food in crates, warehouses and stopped baskets spoils at common 30-second
world-time boundaries. Stopped baskets and food warehouses still supply nearby work.
[Food specification](specs/features/food.md)

A workbench forms when two planks and a toolbox, in that order from the working aisle, have
a clear 5×2×4 envelope and an eligible real floor under the full footprint. Right-click a member,
display pallet or stored block within four metres to manage the bench. Choose a recipe and
click **Apply recipe**. The dialog closes when the recipe is applied.
Aim at the left buffer to deposit a matching carried ingredient. With empty hands,
aim at an item in the right buffer to take it. Hold Mouse1 or E for about 100 ms and release
between items. The debug spectator uses the usual instant remove/place controls on buffers
with the selected material for deposits.

An enabled bench orders ingredients for one batch at a time and starts production
once the ingredients arrive and it can pay for work. Select the planks recipe at one
bench and the pallet recipe at another within 50 m between middle planks. Put a log
in the plank bench's input or stock a nearby log warehouse. Place a basket within
food coverage of both benches and the log warehouse if you use one. After 30 world
seconds of production the first bench releases two planks and can send one directly
to the pallet bench. Workbenches also supply ready construction cells. They prefer
ready direct shipments and can use warehouse fallback for ingredients and surplus.
All three warehouse roles can supply or receive workbench cargo when stock and
demand allow. Each bench sends one block at a time with at least one world second
between departures across all destinations.
The pallet recipe makes four pallets from one block of planks in 10 world seconds for the
player or 30 for an NPC. The basket recipe makes one basket in the same time.
One log makes one toolbox or one sapling in 10 world seconds for the player or 30 for an NPC.
One block of planks makes one toolbox in 5 world seconds for the player or 15 for an NPC. Each
of these NPC batches costs 50 food. Carry saplings by hand or let workbenches deliver them
to matching warehouses.

The menu shows the two base ranges, `Direct delivery: 50 m` and `Warehouse delivery: 100 m`,
along with buffer contents, recipe quantities, duration, batch progress and output waits.
**Work one batch** lets the player use the stocked bench when
nearby food falls short of the NPC batch cost. **Stop** suspends new orders, batches and departures while
accepted trips and batches finish. While stopped, take unused ingredients from the left buffer
with empty hands. To change an existing recipe, empty the stopped bench's input and wait for
accepted work to finish. To unregister it, also empty the output. Escape closes the menu.
[Workbench specification](specs/features/workbenches.md) · [Direct delivery rules](specs/features/direct-workbench-deliveries.md)

To try automatic delivery, press Q for the debug spectator, select pallets with 9, switch to
putting with Tab, and place a pallet on an eligible floor with the clearance described above.
Return to player mode with Q and right-click it to register an enabled warehouse for the
quarry's yield: crushed stone for natural stone, or dirt for soil. Leave at least one active
column and stock below its replenishment target of four items per active column. Press X
and choose **Quarry** to designate a nearby eligible box beside the warehouse, keeping its
floor outside the quarry. Supply range is 100 m after whole-box compensation. Place a basket close enough
to supply food to the quarry box, and wait for a harvest. The source disappears when
the job starts. Once extraction finishes, a half-size cube of the yielded material flies
straight to the warehouse. The cube can pass through terrain and disappears from view
behind solid blocks. You can watch it from the middle of the route in player or spectator
mode, even with both endpoints out of view. Taking stock reopens demand. Shift+X manages
Stop/Enable, and Escape pauses both the simulation and the flight.
[Automatic scheduling](docs/validation/automatic-quarry-scheduling.md) ·
[Regional task data](docs/validation/regional-quarry-jobs.md)

To try automatic construction, stock planks in an enabled workbench's output or in an
enabled warehouse that stores planks. With empty hands, press Z and select a box around
a separate plank on a supported floor. After validation, press Enter, name the blueprint
and confirm. Press B, select the blueprint, point at a clear supported spot near the supplier
and press Mouse1 or E to apply it. The supplier releases one block when the builder claims
the target.
Watch the plank cube fly to that cell and stay there through three simulation seconds
of mounting. Successful installation puts a full block in the world. If the target
loses its support and installation is cancelled, the cube disappears. Leaving the
area and returning, or saving and reopening mid-trip, shows the current position.
For a quarry-fed site, use a crushed-stone blueprint and have a
nearby quarry supply a crushed-stone warehouse. [Construction delivery rules](docs/simulation-notes.md#automatic-delivery-and-installation-at-a-construction-site)

Ordinary saved and ephemeral gameplay show `Simulation speed: 100%` at
the bottom left, averaged over approximately four running seconds and separate from
rendering FPS. Unpaused gameplay normally first shows `Simulation speed: measuring...`
while samples warm up; paused worlds are labelled explicitly. Sustained
overload adds one persistent amber warning through recovery probes, including 100%,
and clears after sustained recovery. See the [clock and feedback contract](docs/world-clock.md#measured-speed-and-player-feedback).

The player's carried block, or the observer's selected block in putting mode, is displayed at the bottom centre of the camera view, tilted as a held item and partially clipped by the viewport's bottom edge. Adaptive road items use the same uneven model as unformed placed blocks. It stays visible over nearby terrain even without a placement target. Empty player inventory shows two boxy arms at the lower left and right, textured with the arm regions of `content/default-skin.png`. Observer removing mode hides the held item. The block's resting position, rotation, and scale are shared by player and spectator modes; carrying a block hides the empty hands.

Held items and empty hands use Hybrid animation: walking bob, acceleration lag, jump/landing response, and look sway from actual camera movement. Looking down smoothly raises them to reveal more; looking up lowers them. This pitch offset persists while holding the angle, and looking straight ahead restores the resting pose after motion settles. Picking up or placing a block and changing material preserve the animation. Both player and spectator modes follow their active camera, with motion scaling with speed. See [held-item motion and tuning](docs/rendering.md#held-item-motion).

The voxel app displays a small white circular crosshair with a black outline at the centre of the screen in both player and spectator modes. While the player holds to extract or place a block, a white progress bar fills below the crosshair over the material's extraction duration or the one-second placement duration. It disappears when the action completes or is canceled. The crosshair, progress bar, error-message fonts and layout, and debug window follow the current display's DPI when the window moves between monitors.

## Voxel app

The player starts standing on the current block surface. Before the first frame, the world-data service finds a supported position near the preferred spawn point using current blocks, including committed edits. It checks an empty 2×2×3 volume and support under the player's actual feet.

The world-data service owns ordinary terrain and player inventory; simulation owns active construction targets, warehouses, and extraction zones on the same service executor. Clients compose shared blueprint definitions and progress with terrain, then switch to ordinary chunks as completed sites materialize. The main thread applies edits optimistically and reconciles them against subscribed snapshots. The normal neighborhood retains blocks in a 3×3×3 core and requests surrounding geometry within a 7×7×7 box; outstanding edits pin chunks during reconciliation. Both local and service surfaces use neighbor boundary masks and the same exposed-face extractor.

The fixed GPU face buffer is 4 MiB. Capacity pressure reduces the outer box to 5×5×5; uploads remain pending if that still cannot fit. Saved worlds retain modified blocks, historical reveal flags, construction/road metadata, lazy block timers, world time, player checkpoints, and each player's carried block. Autosave attempts run every 60 seconds, with base compaction every 10 minutes and a final save on exit. See [persistence](docs/persistence.md) for explicit world creation/opening and failure behavior. Quarries supply warehouses and warehouses supply construction sites even when no player is nearby. A save captures accepted jobs, reservations and their schedules together with the affected blocks.

See [voxel world, streaming, and editing](docs/voxel-world.md) for the full protocol, handoff, surface extraction, and shutdown behavior.

## Large-world rendering

CPU positions and accumulated parent/child transforms use f64. GPU transforms remove a chunk origin before narrowing translation to f32. Camera and directional-shadow matrices use the same local frame. Applications choose immutable world dimensions per scene and optional x wrapping at compile time; the voxel app always wraps x. Skyboxes use camera rotation only.

Scene objects use cached conservative bounds and a flat frustum query for the camera and each shadow cascade. Skinned assets must keep every animated vertex inside their static bounds' sphere with a 1.5× radius and unchanged center. Voxel shadows include only resident GPU geometry. See [coordinates](docs/coordinates.md), [scenes](docs/scenes.md#visibility-behavior), and [rendering](docs/rendering.md).

## Versions

### v0.0.3

* Billboard render mode added

![v0.0.3](screenshots/2026-04-09.png)

### v0.0.2

* Cascade shadow maps added

![v0.0.2](screenshots/2026-03-22.png)

### v0.0.1

![v0.0.1](screenshots/2025-06-05.jpg)

### v0.0.0

![v0.0.0](screenshots/2025-06-04.jpg)

## Funny glitches

![matrix glitch](screenshots/zig-engine-glitch.gif)
