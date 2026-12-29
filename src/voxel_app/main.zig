const ChunkCoords = @import("engine").ChunkCoords;
const std = @import("std");
const math = std.math;
const zgpu = @import("engine").zgpu;
const wgpu = zgpu.wgpu;
const zgui = @import("engine").zgui;
const zglfw = @import("engine").zglfw;
const gltf_loader = @import("gltf_loader");
const content_dir = @import("build_options").content_dir;
const zmath = @import("zmath");

const debug = @import("debug");
const WindowContext = @import("engine").WindowContext;
const Engine = @import("engine").Engine;
const KeyParams = @import("engine").KeyParams;
const MouseButtonParams = @import("engine").MouseButtonParams;
const GameObject = @import("engine").GameObject;
const GameObjectGroup = @import("engine").GameObjectGroup;
const Scene = @import("engine").Scene;
const Camera = std.meta.Child(@TypeOf(@as(Scene, undefined).camera));
const voxel_chunk_module = @import("engine").voxel_chunk;
const Side = @import("engine").voxel_chunk.Side;
const tube = @import("engine").tube;
const utils = @import("engine").utils;
const zgui_utils = @import("engine").zgui_utils;
const Position = @import("engine").world_math.Position;

const world_module = @import("world.zig");
const World = @import("world.zig").World;
const WorldLayout = @import("engine").WorldLayout;
const test_layout = @import("test_world.zig").layout;
const WorldChunk = @import("world.zig").WorldChunk;
const world_generator = @import("./world_generator.zig");
const world_data_service = @import("./world_data_service.zig");
const WorldDataService = world_data_service.WorldDataService;
const ChunkResponse = world_data_service.ChunkResponse;
const player_module = @import("player_controller.zig");
const PlayerController = player_module.PlayerController;
const player_interaction = @import("player_interaction.zig");
const tree_commands = @import("tree_commands.zig");
const tree_tool = @import("tree_tool.zig");
const tree_cut_orders = @import("tree_cut_orders.zig");
const tree_cut_order_commands = @import("tree_cut_order_commands.zig");
const hand_crafting = @import("hand_crafting.zig");
const food = @import("food.zig");
const food_coverage = @import("food_coverage.zig");
const food_presentation = @import("food_presentation.zig");
const ObjectIdentity = @import("construction_state.zig").Identity;
const gatherer_commands = @import("gatherer_commands.zig");
const gatherer_stream = @import("gatherer_stream.zig");
const terrain_collision = @import("terrain_collision.zig");
const consts = @import("./consts.zig");
const world_engine = @import("./world_engine_glue.zig");
const transformations = @import("block_transformations.zig");
const block_targeting = @import("block_targeting.zig");
const block_coordinates = @import("block_coordinates.zig");
const block_rules = @import("block_rules.zig");
const blueprint = @import("blueprint.zig");
const blueprint_capture = @import("blueprint_capture.zig");
const blueprint_runtime = @import("blueprint_runtime.zig");
const BlueprintTool = @import("blueprint_tool.zig").BlueprintTool;
const blueprint_renderer = @import("engine").blueprint_renderer;
const cargo_renderer = @import("engine").cargo_renderer;
const cargo_presentation = @import("cargo_presentation.zig");
const ExtractionDraft = @import("extraction_tool.zig").Draft;
const extraction_zone = @import("extraction_zone.zig");
const extraction_commands = @import("extraction_zone_commands.zig");
const extraction_stream = @import("extraction_zone_stream.zig");
const construction_stream = @import("construction_stream.zig");
const construction_client = @import("construction_client.zig");
const construction_geometry = @import("construction_geometry.zig");
const placement_preview = @import("placement_preview.zig");
const warehouse_stream = @import("warehouse_stream.zig");
const regional_job_client = @import("regional_job_client.zig");
const warehouse_commands = @import("warehouse_commands.zig");
const warehouse_tool_module = @import("warehouse_tool.zig");
const warehouse_layout = @import("warehouse_layout.zig");
const warehouse_reach = @import("warehouse_reach.zig");
const warehouse_recognition = @import("warehouse_recognition.zig");
const workbench_commands = @import("workbench_commands.zig");
const workbench_stream = @import("workbench_stream.zig");
const workbench_tool_module = @import("workbench_tool.zig");
const workbench_production = @import("workbench_production.zig");
const packed_geometry = @import("packed_geometry.zig");
const block_diagnostics = @import("block_diagnostics.zig");
const block_messages = @import("block_messages.zig");
const simulation_hud = @import("simulation_hud.zig");
const held_block = @import("engine").held_block;
const empty_hands = @import("engine").empty_hands;
const held_item_motion = @import("engine").held_item_motion;
const persistence_format = @import("persistence/format.zig");
const persistence_storage = @import("persistence/storage.zig");
const persistence_launch = @import("persistence/launch.zig");

// Shared camera-space held pose for player and spectator modes.
const held_block_pose: held_block.Pose = .{};
const held_container_pose: held_block.Pose = .{ .screen_position = .{ 0, -0.88 }, .rotation_degrees = .{ 28, 36, -0.1 } };

const DEBUG = true;
const debug_cursor_enabled = @import("builtin").mode == .debug;

/// Chunks within this distance are requested; reachable chunks are uploaded to the GPU.
const CHUNK_LOAD_RADIUS = 3;
const BLOCK_LOAD_RADIUS = 1;

const menu = @import("menu.zig");
const world_map = @import("world_map.zig");

const Game = struct {
    const SurfaceVersion = struct { chunk_revision: u64, surface_revision: u64 };
    const BoundarySnapshot = struct { masks: world_engine.BoundaryMasks, surface_revision: u64 };
    const Overlay = enum { none, menu, world_map };
    const GathererDialog = struct {
        target: gatherer_commands.Target,
        pending: ?struct {
            request_id: u64,
            wait_revision: ?u64 = null,
        } = null,
        error_message: ?[]const u8 = null,
    };
    const ConstructionInspection = struct { identity: ObjectIdentity, cell: [3]u32 };
    const FoodWaitView = struct {
        identity: ObjectIdentity,
        request_id: ?u64 = null,
        wait: ?world_data_service.FoodWait = null,
        last_viewed: f64 = 0,
        next_request: f64 = 0,
        expires: f64 = 0,
    };
    const map_teleport_timeout_seconds: f64 = 30;
    allocator: std.mem.Allocator,
    engine: *Engine,
    world: ?World = null,
    world_data: ?*WorldDataService = null,
    world_clock_ready: bool = false,
    world_client: ?*world_data_service.Client = null,
    persistence_store: ?*persistence_storage.Store = null,
    player_id: u64 = 1,
    next_autosave_at: f64 = 60,
    next_compaction_at: f64 = 600,
    overlay: Overlay = .none,
    debug_cursor: if (debug_cursor_enabled) bool else void = if (debug_cursor_enabled) false else {},
    map_state: world_map.State = .{},
    map_teleport: ?struct { xy: [2]f64, deadline: f64, request_id: ?u64 = null } = null,
    map_teleport_error: ?[]const u8 = null,
    /// Future multiplayer sessions leave simulation running behind the menu.
    menu_pauses_game: bool = true,
    exit_requested: bool = false,
    exit_intent: ?u64 = null,
    close_ready: bool = false,
    exit_progress: u64 = 0,
    exit_progress_at: f64 = 0,
    player: ?PlayerController = null,
    control_mode: enum { player, spectator } = .player,
    block_mode: block_targeting.Mode = .removing,
    block_interaction: player_interaction.Interaction = .{},
    hand_craft_open: bool = false,
    hand_craft_error: ?[]const u8 = null,
    hand_craft_state: ?hand_crafting.State = null,
    hand_craft_pending: ?struct {
        request_id: u64,
        command: @import("construction_commands.zig").Identity,
        payload: hand_crafting.Payload,
        retry_at: f64,
    } = null,
    hand_craft_results: std.ArrayList(hand_crafting.Result) = .empty,
    jump_requested: bool = false,
    /// Keyboard and mouse presses retain their order and material until the camera updates.
    tool_commands: std.ArrayList(BlockAction) = .empty,
    last_missing_collision: ?ChunkCoords = null,
    recovery_warning: bool = false,
    selected_material: voxel_chunk_module.BlockType = .dirt,
    held_block_renderer: ?held_block.Renderer = null,
    empty_hands_renderer: ?empty_hands.Renderer = null,
    player_skin: ?@import("engine").TextureDescriptor = null,
    held_motion: held_item_motion.Motion = .{},
    placement_validation: ?struct {
        block: [3]u32,
        material: voxel_chunk_module.BlockType,
        crate: ?food.CrateState,
        window: world_module.ValidationWindow,
        result: world_module.EditResult,
    } = null,
    current_placement_preview: ?placement_preview.Preview = null,
    tree_focus: ?tree_tool.Focus = null,
    tree_inspection: tree_tool.Inspector = .{},
    block_action_error: block_messages.TimedError = .{},
    blueprint_tool: BlueprintTool = .{},
    extraction_draft: ExtractionDraft = .{},
    extraction_menu_open: bool = false,
    extraction_click: bool = false,
    extraction_key_needs_release: bool = false,
    extraction_mouse_needs_release: bool = false,
    work_dialog_mouse_held: bool = false,
    extraction_pending: ?struct { request_id: u64, generation: u64 } = null,
    extraction_results: std.ArrayList(extraction_commands.Result) = .empty,
    extraction_status: ?[]const u8 = null,
    extraction_status_until: f64 = 0,
    cut_status_buffer: [128]u8 = undefined,
    cut_preview_generation: ?u64 = null,
    cut_review: ?tree_cut_order_commands.Review = null,
    cut_pending: ?struct { request_id: u64, generation: ?u64 = null } = null,
    cut_results: std.ArrayList(tree_cut_order_commands.Result) = .empty,
    work_management_open: bool = false,
    quarry_mode_pending: ?struct { request_id: u64, id: u64 } = null,
    construction_cache: construction_client.Cache = .{},
    /// Terrain interest owns the lifetime of regional replicas for tasks and
    /// cutting orders. The service owns their schedules, counts and outcomes.
    regional_jobs: regional_job_client.Cache = .{},
    cargo_clock: cargo_presentation.Clock = .{},
    cargo_renderer: ?cargo_renderer.Renderer = null,
    cargo_render_instances: std.ArrayList(cargo_renderer.GPU_Instance) = .empty,
    cargo_render_warning: bool = false,
    food_container_renderer: ?cargo_renderer.Renderer = null,
    food_render_instances: std.ArrayList(cargo_renderer.GPU_Instance) = .empty,
    flying_food_instances: usize = 0,
    food_render_warning: bool = false,
    warehouse_tool: warehouse_tool_module.Tool = .{},
    workbench_tool: workbench_tool_module.Tool = .{},
    gatherer_dialog: ?GathererDialog = null,
    gatherer_pending_take: ?u64 = null,
    construction_inspection: ?ConstructionInspection = null,
    // Enough slots for the visible quarry rows or a single management dialog.
    food_wait_views: [16]?FoodWaitView = @splat(null),
    food_wait_poll_until: f64 = 0,
    warehouse_subscriptions_dirty: bool = false,
    packed_cache: packed_geometry.Cache = .{},
    packed_extra_pallets: std.ArrayList(u16) = .empty,
    packed_capacity_warning: bool = false,
    blueprint_renderer: ?blueprint_renderer.Renderer = null,
    blueprint_render_instances: std.ArrayList(blueprint_renderer.Instance) = .empty,
    blueprint_render_preview: ?blueprint_renderer.Preview = null,
    blueprint_selection_frame_start: ?u32 = null,
    food_coverage_frame: ?blueprint_renderer.FrameDraw = null,
    confirmed_work_frames: ?blueprint_renderer.FrameDraw = null,
    visible_quarry_frames: std.AutoHashMapUnmanaged(u64, void) = .empty,
    blueprint_visible_chunks: std.ArrayList(u32) = .empty,
    blueprint_visible_miniatures: u32 = 0,
    miniature_cells: std.ArrayList(blueprint_renderer.MiniatureCell) = .empty,
    /// Latest source revision for each loaded chunk requiring a cache update.
    miniature_dirty_chunks: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    construction_dirty_chunks: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    construction_evictions: std.AutoHashMapUnmanaged(u64, bool) = .empty,
    construction_eviction_order: std.ArrayList(u64) = .empty,
    construction_eviction_head: usize = 0,
    construction_handoff_stamps: std.AutoHashMapUnmanaged(u32, construction_stream.GeometryStamp) = .empty,
    miniature_revision: u64 = 0,
    package_pending_cells: std.ArrayList(struct { block: [3]u32, material: ?voxel_chunk_module.BlockType, crate: ?food.CrateState }) = .empty,
    /// Active subscriptions, including loads still in flight. Kept until cache eviction.
    chunk_subscriptions: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    /// Last accepted block snapshot's subscription; retained blocks may predate a promotion.
    block_snapshot_tokens: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    chunk_packages: std.ArrayList(world_data_service.ResponsePackage) = .empty,
    chunk_modes: std.AutoHashMapUnmanaged(u32, world_data_service.Representation) = .empty,
    /// Metadata only: CPU surface arrays transfer directly to the GPU upload queue.
    surface_versions: std.AutoHashMapUnmanaged(u32, SurfaceVersion) = .empty,
    /// Authoritative fallback planes for block subscriptions, including retained demotions.
    boundary_snapshots: std.AutoHashMapUnmanaged(u32, BoundarySnapshot) = .empty,
    pinned_chunks: std.AutoHashMapUnmanaged(u32, void) = .empty,
    render_radius: i32 = CHUNK_LOAD_RADIUS,
    gpu_capacity_warning: bool = false,

    loaded_chunk_ids: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Loaded chunks whose surfaces must be rebuilt at the end of this frame's world update.
    dirty_chunk_ids: std.AutoHashMapUnmanaged(u32, void) = .empty,
    last_camera_chunk_coords: ?ChunkCoords = null,
    saved_game_objects: std.StringHashMapUnmanaged(*GameObject) = .empty,
    saved_game_object_groups: std.StringHashMapUnmanaged(*GameObjectGroup) = .empty,

    fn clearEditInputs(game: *Game) void {
        game.block_interaction.loseFocus();
        game.blueprint_tool.press.loseFocus();
        game.extraction_click = false;
        game.warehouse_tool.cancelHold();
        game.workbench_tool.hold = null;
        game.tool_commands.clearRetainingCapacity();
        game.clearBlockFocus();
    }

    fn clearToolInputs(game: *Game) void {
        game.clearEditInputs();
        game.jump_requested = false;
        game.engine.input_controller.cursor_position_delta = .{ 0, 0 };
        if (game.player) |*player| player.resetJumpInput();
    }

    fn updateBlueprintInputBlock(game: *Game) void {
        game.clearToolInputs();
        game.food_wait_views = @splat(null);
        if (game.food_coverage_frame) |frame| {
            game.blueprint_render_instances.shrinkRetainingCapacity(frame.start);
            game.food_coverage_frame = null;
        }
        game.updateGameplayInputBlock();
    }

    fn updateGameplayInputBlock(game: *Game) void {
        const overlay_blocks_input = game.hand_craft_open or game.overlay != .none or
            game.blueprint_tool.controlsBlocked() or game.warehouse_tool.dialog != null or
            game.workbench_tool.dialog != null or game.gatherer_dialog != null or
            game.construction_inspection != null or game.extraction_draft.stage == .confirmation or
            game.extraction_menu_open or game.work_management_open;
        if (comptime debug_cursor_enabled) {
            if (overlay_blocks_input) game.debug_cursor = false;
            game.engine.debug_panels_interactive = game.debug_cursor or game.overlay == .menu;
            game.engine.setGameplayInputBlocked(overlay_blocks_input or game.debug_cursor);
        } else game.engine.setGameplayInputBlocked(overlay_blocks_input);
    }

    fn foodWait(game: *Game, identity: ObjectIdentity, visible: bool) ?world_data_service.FoodWait {
        const now = game.engine.real_time;
        var replace: *?FoodWaitView = &game.food_wait_views[0];
        const view = for (&game.food_wait_views) |*slot| {
            if (slot.*) |*current| {
                if (current.identity.eql(identity)) break current;
                if (replace.* != null and current.last_viewed < replace.*.?.last_viewed) replace = slot;
            } else replace = slot;
        } else new: {
            if (!visible or (replace.* != null and replace.*.?.last_viewed == now)) return null;
            replace.* = .{ .identity = identity };
            break :new &replace.*.?;
        };
        if (!visible) return if (now < view.expires) view.wait else null;
        view.last_viewed = now;
        if (now >= view.next_request) if (game.world_client) |client| {
            // Keep inspections off the simulation's per-frame update path.
            view.next_request = now + 0.5;
            if (client.tryInspectFoodWait(identity)) |request_id| {
                view.request_id = request_id;
                view.next_request = now + 2;
                game.food_wait_poll_until = view.next_request;
            } else |_| {}
        };
        return if (now < view.expires) view.wait else null;
    }

    fn receiveFoodWaitResponses(game: *Game) void {
        if (game.engine.real_time >= game.food_wait_poll_until) return;
        const client = game.world_client orelse return;
        var responses: std.ArrayList(world_data_service.FoodWaitResponse) = .empty;
        defer responses.deinit(game.allocator);
        client.takeFoodWaitResponses(&responses);
        for (responses.items) |response| game.acceptFoodWait(response);
    }

    fn acceptFoodWait(game: *Game, response: world_data_service.FoodWaitResponse) void {
        for (&game.food_wait_views) |*slot| if (slot.*) |*view| {
            if (!view.identity.eql(response.object) or view.request_id != response.request_id) continue;
            view.request_id = null;
            view.wait = response.wait;
            view.next_request = game.engine.real_time + 0.5;
            view.expires = game.engine.real_time + 2;
            break;
        };
    }

    fn forgetFoodWait(game: *Game, identity: ObjectIdentity) void {
        for (&game.food_wait_views) |*slot| if (slot.* != null and slot.*.?.identity.eql(identity)) {
            slot.* = null;
            break;
        };
    }

    fn drawFoodWait(wait: world_data_service.FoodWait) void {
        const shortage = wait.shortage;
        zgui.textUnformatted("Waiting for food");
        zgui.text("Required total   {d} units", .{shortage.cost.total()});
        zgui.text("Available nearby   {d} units", .{shortage.available});
        if (shortage.cost.labor != 0) zgui.text("{s}   {d} units", .{ switch (wait.kind) {
            .quarry => @as([]const u8, "Mining"),
            .construction => "Installation",
            else => "Production",
        }, shortage.cost.labor });
        if (shortage.cost.delivery != 0 or wait.kind == .quarry or wait.kind == .construction) zgui.text("Delivery   {d} units", .{shortage.cost.delivery});
        if (wait.from_workbench or wait.kind == .workbench_direct) {
            zgui.textUnformatted("Payment location   Source workbench");
        } else if (wait.kind == .construction or wait.kind == .workbench_inbound) {
            zgui.textUnformatted("Payment location   Source warehouse");
        }
    }

    fn openHandCraft(game: *Game) void {
        game.updateHandCraft();
        if (game.block_interaction.inventory == null) {
            game.block_action_error.show(hand_craft_empty_message, game.engine.time);
            return;
        }
        game.clearHandCraftError();
        game.hand_craft_open = true;
        game.updateBlueprintInputBlock();
    }

    fn closeHandCraft(game: *Game) void {
        game.hand_craft_open = false;
        game.updateBlueprintInputBlock();
    }

    fn clearHandCraftError(game: *Game) void {
        game.hand_craft_error = null;
        if (game.block_action_error.message(game.engine.time)) |message| {
            if (std.mem.eql(u8, message, hand_craft_unavailable_message)) game.block_action_error.len = 0;
        }
    }

    fn showHandCraftError(game: *Game) void {
        game.hand_craft_error = hand_craft_unavailable_message;
        if (!game.hand_craft_open) game.block_action_error.show(hand_craft_unavailable_message, game.engine.time);
    }

    fn acceptHandCraftState(game: *Game, state: hand_crafting.State) void {
        const client = game.world_client orelse return;
        if (state.world_session != client.service.world_session or state.player_id != game.player_id or state.inventory_revision < game.block_interaction.inventory_revision) return;
        // Publish a tree action's inventory with its chunk reply, even if
        // the general player state arrives first.
        if (game.block_interaction.pending) |pending| if (pending.tree_action != null) return;
        if (game.hand_craft_state) |previous| {
            if (previous.world_session == state.world_session and previous.revision >= state.revision) return;
        }
        game.hand_craft_state = state;
        if (state.inventory_revision > game.block_interaction.inventory_revision) {
            game.block_interaction.observeInventory(.{ .player_id = state.player_id, .material = state.inventory, .revision = state.inventory_revision, .crate = state.crate });
            game.warehouse_tool.cancelHold();
            game.workbench_tool.hold = null;
        }
    }

    fn acceptHandCraftResult(game: *Game, result: hand_crafting.Result) void {
        if (!game.commandResultCurrent(result.command)) return;
        if (result.state) |state| game.acceptHandCraftState(state);
        const pending = game.hand_craft_pending orelse return;
        if (result.request_id != pending.request_id or !std.meta.eql(result.command, @as(?@import("construction_commands.zig").Identity, pending.command))) return;
        game.hand_craft_pending = null;
        // A reply updates values only. Escape and replacement foreground input
        // remain final even when delivery was delayed or the command was retried.
        if (result.status != .success) game.showHandCraftError();
    }

    fn updateHandCraft(game: *Game) void {
        const client = game.world_client orelse return;
        client.takeHandCraftResults(&game.hand_craft_results);
        for (game.hand_craft_results.items) |result| game.acceptHandCraftResult(result);
        game.hand_craft_results.clearRetainingCapacity();
        if (client.playerState()) |state| game.acceptHandCraftState(state);
        const pending = game.hand_craft_pending orelse return;
        if (game.engine.real_time < pending.retry_at) return;
        game.hand_craft_pending.?.retry_at = game.engine.real_time + 0.25;
        const submission = client.tryHandCraftCommand(pending.command, pending.payload) catch |err| {
            if (err == error.Busy or err == error.OutOfMemory) return;
            game.hand_craft_pending = null;
            game.showHandCraftError();
            return;
        };
        if (submission.outcome) |outcome| {
            game.acceptHandCraftResult(outcome.hand_craft);
            _ = client.acknowledgeExternalCommand(submission.command);
        }
    }

    fn submitHandCraft(game: *Game, action: @FieldType(hand_crafting.Payload, "action")) bool {
        if (game.hand_craft_pending != null) return false;
        game.clearHandCraftError();
        const client = game.world_client orelse {
            game.showHandCraftError();
            return false;
        };
        const payload: hand_crafting.Payload = .{ .player_id = game.player_id, .action = action };
        const submission = client.tryHandCraft(payload) catch {
            game.showHandCraftError();
            return false;
        };
        game.hand_craft_pending = .{ .request_id = submission.request_id, .command = submission.command, .payload = payload, .retry_at = game.engine.real_time + 0.25 };
        return true;
    }

    fn handCraftInventoryReady(game: *const Game) bool {
        const state = game.hand_craft_state orelse return false;
        return game.block_interaction.pending == null and game.warehouse_tool.pending_player == null and
            state.inventory == game.block_interaction.inventory and
            state.inventory_revision == game.block_interaction.inventory_revision;
    }

    fn selectHandRecipe(game: *Game, recipe: hand_crafting.Recipe) void {
        if (!game.hand_craft_open or game.block_interaction.inventory != recipe.input() or !game.handCraftInventoryReady()) return;
        if (game.submitHandCraft(.{ .start = .{ .recipe = recipe, .inventory_revision = game.block_interaction.inventory_revision } })) game.closeHandCraft();
    }

    fn cancelHandCraft(game: *Game) void {
        if (!game.hand_craft_open) return;
        const state = game.hand_craft_state orelse return;
        const craft = state.craft orelse return;
        _ = game.submitHandCraft(.{ .cancel = .{ .generation = craft.generation } });
    }

    const HandCraftProgress = struct { fraction: f32, remaining: f64 };

    fn handCraftProgress(game: *const Game) ?HandCraftProgress {
        const state = game.hand_craft_state orelse return null;
        const craft = state.craft orelse return null;
        const now_ns = if (game.world_data) |service|
            @as(u128, service.presentationMilliseconds()) * std.time.ns_per_ms
        else
            @as(u128, state.time.milliseconds) * std.time.ns_per_ms + state.time.sub_ms_ns;
        const start_ns = @as(u128, craft.started.milliseconds) * std.time.ns_per_ms + craft.started.sub_ms_ns;
        const due_ns = @as(u128, craft.deadline.milliseconds) * std.time.ns_per_ms + craft.deadline.sub_ms_ns;
        const duration_ns = craft.recipe.durationMilliseconds() * std.time.ns_per_ms;
        return .{
            .fraction = @floatCast(@min(1, @as(f64, @floatFromInt(now_ns -| start_ns)) / @as(f64, @floatFromInt(duration_ns)))),
            .remaining = @as(f64, @floatFromInt(due_ns -| now_ns)) / std.time.ns_per_s,
        };
    }

    fn drawHandCraftUI(game: *Game, progress: ?HandCraftProgress) void {
        if (!game.hand_craft_open) return;
        const screen = zgui.io.getDisplaySize();
        const scale = zgui.getStyle().font_scale_dpi;
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
        // Keep both views wide enough during the very first frame after Cancel;
        // auto-fit otherwise uses the narrower active view's previous contents.
        zgui.setNextWindowSize(.{ .w = @min(376 * scale, @max(1, screen[0] - 32 * scale)), .h = 0 });
        _ = zgui.begin(hand_craft_title, .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
        defer zgui.end();
        const content_width = @max(1, zgui.getContentRegionAvail()[0]);
        zgui.pushTextWrapPos(zgui.getCursorPosX() + content_width);
        defer zgui.popTextWrapPos();
        const cancelling = if (game.hand_craft_pending) |pending| pending.payload.action == .cancel else false;
        const craft = if (!cancelling) (if (game.hand_craft_state) |state| state.craft else null) else null;
        if (craft) |active| {
            zgui.text("Crafting: {s}", .{handRecipeName(active.recipe)});
            if (progress) |current| zgui.text("{d:.1} s remaining", .{current.remaining});
            zgui.beginDisabled(.{ .disabled = game.hand_craft_pending != null });
            if (zgui.button("Cancel", .{ .w = @min(160 * scale, content_width) })) game.cancelHandCraft();
            zgui.endDisabled();
        } else {
            const input = game.block_interaction.inventory orelse .none;
            const recipes = std.enums.values(hand_crafting.Recipe);
            var recipe_buffer: [recipes.len]hand_crafting.Recipe = undefined;
            var matches = std.ArrayList(hand_crafting.Recipe).initBuffer(&recipe_buffer);
            for (recipes) |recipe| {
                if (recipe.input() == input) matches.appendAssumeCapacity(recipe);
            }
            if (matches.items.len == 0) {
                zgui.textUnformatted(hand_craft_no_recipes_message);
            } else {
                zgui.textUnformatted(switch (input) {
                    .tree_trunk => "One log makes one item:",
                    .planks => "One plank makes one item:",
                    else => "Choose a recipe.",
                });
                const ready = game.handCraftInventoryReady();
                if (!ready) zgui.textUnformatted(hand_craft_inventory_wait_message);
                zgui.beginDisabled(.{ .disabled = game.hand_craft_pending != null or !ready });
                for (matches.items) |recipe| {
                    if (handRecipeButton(recipe, content_width)) game.selectHandRecipe(recipe);
                }
                zgui.endDisabled();
            }
        }
        if (game.hand_craft_pending != null) zgui.textUnformatted("Waiting...");
        if (game.hand_craft_error) |message| zgui.textUnformattedColored(.{ 1, 0.35, 0.25, 1 }, message);
        zgui.textDisabled("Escape to close", .{});
    }

    fn handRecipeButton(recipe: hand_crafting.Recipe, width: f32) bool {
        var label: [160]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&label, "{s} — {d} s", .{ handRecipeName(recipe), recipe.durationMilliseconds() / 1000 }, 0) catch unreachable;
        const style = zgui.getStyle();
        const text_width = @max(1, width - 2 * style.frame_padding[0]);
        const size = zgui.calcTextSize(text, .{ .wrap_width = text_width });
        zgui.pushStrId(@tagName(recipe));
        defer zgui.popId();
        const pressed = zgui.button("##hand-recipe", .{ .w = width, .h = size[1] + 2 * style.frame_padding[1] });
        const min = zgui.getItemRectMin();
        var color = style.getColor(.text);
        color[3] *= style.alpha;
        zgui.getWindowDrawList().addTextExtendedUnformatted(.{ min[0] + (width - @min(size[0], text_width)) / 2, min[1] + style.frame_padding[1] }, zgui.colorConvertFloat4ToU32(color), text, .{ .font = zgui.getFont(), .font_size = zgui.getFontSize(), .wrap_width = text_width });
        return pressed;
    }

    fn drawHandCraftProgress(progress: ?HandCraftProgress, bottom_inset: f32) void {
        const current = progress orelse return;
        const screen = zgui.io.getDisplaySize();
        if (screen[0] <= 0 or screen[1] <= 0) return;
        const scale = zgui.getStyle().font_scale_dpi;
        const width = @min(440 * scale, screen[0] - 32 * scale);
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] - bottom_inset - 20 * scale, .pivot_x = 0.5, .pivot_y = 1 });
        zgui.setNextWindowSize(.{ .w = width, .h = 32 * scale });
        zgui.pushStyleColor4f(.{ .idx = .plot_histogram, .c = .{ 1, 1, 1, 1 } });
        defer zgui.popStyleColor(.{});
        _ = zgui.begin("##hand-craft-progress", .{ .flags = .{ .no_scrollbar = true, .no_scroll_with_mouse = true, .no_title_bar = true, .no_resize = true, .no_move = true, .no_collapse = true, .no_saved_settings = true, .no_mouse_inputs = true, .no_nav_inputs = true, .no_nav_focus = true, .no_focus_on_appearing = true, .no_bring_to_front_on_focus = true } });
        defer zgui.end();
        zgui.progressBar(.{ .fraction = current.fraction, .w = -1, .h = 10 * scale, .overlay = "" });
    }

    fn canOpenWorkTools(game: *const Game) bool {
        return game.world != null and game.control_mode == .player and !game.engine.paused and
            !game.engine.gameplay_input_blocked and game.overlay == .none and
            game.blueprint_tool.mode == .none and !game.extraction_draft.active();
    }

    fn captureWorkInputs(game: *Game) void {
        // Unfinished ordinary edits stop here. Physical controls retain their
        // release requirement even when opening or closing a dialog clears inputs.
        game.extraction_key_needs_release = game.extraction_key_needs_release or game.block_interaction.key_down;
        game.extraction_mouse_needs_release = game.extraction_mouse_needs_release or game.block_interaction.mouse_down;
        game.work_dialog_mouse_held = game.extraction_mouse_needs_release;
        game.extraction_status = null;
        game.updateBlueprintInputBlock();
    }

    fn openExtractionMenu(game: *Game) void {
        if (!game.canOpenWorkTools()) return;
        game.extraction_menu_open = true;
        game.captureWorkInputs();
    }

    fn closeExtractionMenu(game: *Game) void {
        game.extraction_menu_open = false;
        game.updateBlueprintInputBlock();
    }

    fn selectExtractionTool(game: *Game, kind: ExtractionDraft.Kind) void {
        if (!game.extraction_menu_open) return;
        game.extraction_draft.enter(kind);
        game.cut_review = null;
        game.closeExtractionMenu();
    }

    fn leaveExtractionDraft(game: *Game) void {
        game.extraction_draft.leave();
        game.cut_review = null;
        game.clearEditInputs();
        game.updateGameplayInputBlock();
    }

    fn backToExtractionBox(game: *Game) void {
        game.extraction_draft.stage = .ready;
        game.updateBlueprintInputBlock();
    }

    fn reviewExtractionDraft(game: *Game) void {
        if (!game.extraction_draft.openConfirmation(game.layout().size_in_blocks)) return;
        game.work_dialog_mouse_held = game.extraction_mouse_needs_release;
        game.updateBlueprintInputBlock();
    }

    fn updateExtractionTool(game: *Game) void {
        if (game.world_client) |client| {
            client.takeExtractionZoneResults(&game.extraction_results);
            if (game.cut_pending != null) client.takeTreeCutOrderResults(&game.cut_results) catch {
                game.showExtractionStatus("Could not read the cutting order reply. Retrying.");
            };
        }
        for (game.extraction_results.items) |result| game.acceptExtractionResult(result);
        game.extraction_results.clearRetainingCapacity();
        for (game.cut_results.items) |result| game.acceptCutOrderResult(result);
        game.cut_results.clearRetainingCapacity();
        game.updateExtractionDraft();
        game.updateCutPreview();
    }

    fn updateExtractionDraft(game: *Game) void {
        if (!game.extraction_draft.active()) return;

        const input = game.engine.input_controller;
        if (!input.focused or input.focus_changed) {
            game.extraction_click = false;
            return;
        }
        const draft = &game.extraction_draft;
        const world_size: [3]u32 = game.layout().size_in_blocks;
        switch (draft.stage) {
            .anchor => draft.updateAnchor(game.extractionAnchor(draft.kind)),
            .footprint => draft.updateFootprint(world_size, game.extractionEndpoint(draft.anchor.?)),
            .depth => draft.adjustHeight(world_size, input.cursor_position_delta[1]),
            else => {},
        }
        if (game.extraction_click) {
            game.extraction_click = false;
            draft.confirmClick(world_size);
        }
    }

    fn extractionSurfaceTarget(game: *Game) ?[3]u32 {
        const scene = game.engine.active_scene orelse return null;
        const world = if (game.world) |*world| world else return null;
        const camera = scene.camera;
        return block_targeting.findTargetWithReach(world, camera.position, camera.forwardDirection(), .removing, @sqrt(blueprint_capture.range_squared)) catch null;
    }

    fn extractionAnchor(game: *Game, kind: ExtractionDraft.Kind) ?[3]u32 {
        const hit = game.extractionSurfaceTarget() orelse return null;
        if (kind == .quarry) return hit;
        if (game.world.?.livingTreeAt(hit)) |tree| return .{ hit[0], hit[1], tree.descriptor.root[2] };
        if (hit[2] == game.layout().size_in_blocks[2] - 1) return null;
        return .{ hit[0], hit[1], hit[2] + 1 };
    }

    fn extractionEndpoint(game: *Game, anchor: [3]u32) ?[2]i64 {
        if (game.extractionSurfaceTarget()) |hit| return .{ hit[0], hit[1] };
        // A ray that misses terrain can still reach the anchor's top plane.
        const scene = game.engine.active_scene orelse return null;
        const camera = scene.camera;
        const direction = camera.forwardDirection();
        if (direction[2] == 0) return null;
        const origin: Position = @floatFromInt(game.layout().origin_chunk);
        const eye = camera.position + origin * @as(Position, @splat(consts.CHUNK_SIZE));
        const top: f64 = @floatFromInt(@as(u64, anchor[2]) + 1);
        const distance = (top - eye[2]) / direction[2];
        if (!std.math.isFinite(distance) or distance < 0 or distance > @sqrt(blueprint_capture.range_squared)) return null;
        const hit = eye + direction * @as(Position, @splat(distance));
        const width: f64 = @floatFromInt(game.layout().size_in_blocks[0]);
        const length: f64 = @floatFromInt(game.layout().size_in_blocks[1]);
        if (!std.math.isFinite(hit[0]) or !std.math.isFinite(hit[1]) or hit[1] < 0 or hit[1] >= length) return null;
        return .{ @intFromFloat(@floor(@mod(hit[0], width))), @intFromFloat(@floor(hit[1])) };
    }

    fn submitExtractionZone(game: *Game) void {
        const draft = &game.extraction_draft;
        draft.checkBudget(game.layout().size_in_blocks);
        if (draft.kind != .quarry or !draft.canSubmit() or game.extraction_pending != null) return;
        const client = game.world_client orelse return;
        const submitted = client.tryRegisterExtractionZone(.{ .bounds = draft.bounds.? }) catch {
            game.showExtractionStatus("Could not submit the extraction zone. Try again.");
            return;
        };
        game.extraction_status = null;
        game.extraction_pending = .{ .request_id = submitted.request_id, .generation = draft.generation };
    }

    fn acceptExtractionResult(game: *Game, result: extraction_commands.Result) void {
        if (!game.commandResultCurrent(result.command)) return;
        if (game.quarry_mode_pending) |pending| if (pending.request_id == result.request_id) {
            game.quarry_mode_pending = null;
            if (result.zone) |record| if (game.world) |*world| world.acceptQuarryRecord(record);
            game.showExtractionStatus(switch (result.status) {
                .success => if (result.zone != null and result.zone.?.enabled) "Quarry automatic work enabled." else "Quarry stopped. Accepted work will finish.",
                .invalid_quarry => "This quarry is no longer available. Refresh nearby world data.",
                .out_of_reach => "Move within 30 m of the quarry bounds to manage it.",
                else => "Could not change the quarry mode. Try again.",
            });
            return;
        };
        const pending = game.extraction_pending orelse return;
        if (pending.request_id != result.request_id) return;
        game.extraction_pending = null;
        game.showExtractionStatus(switch (result.status) {
            .success => "Extraction zone created.",
            .invalid_bounds => "The authority rejected the extraction box bounds.",
            .cell_budget => "The authority rejected the box because it exceeds the cell limit.",
            .chunk_budget => "The authority rejected the box because it exceeds the source chunk limit.",
            .overlap => "The box overlaps an extraction zone, construction site, or warehouse.",
            .unsupported_material => "The box contains material that cannot be mined into warehouse cargo. Choose a different box.",
            .would_remove_support => "An allowed quarry removal would leave an existing or planned construction unsupported. Choose a different box.",
            .support_unproven => "Quarry support could not be proved within the validation limits. Choose a smaller or different box.",
            .missing_data => "The authority could not load the ground or its support dependencies. Try again.",
            .resource_exhausted => "The authority ran out of resources while creating the zone. Try again.",
            .invalid_quarry, .out_of_reach => "The authority rejected the extraction zone.",
        });
        if (result.status == .success and game.extraction_draft.active() and game.extraction_draft.generation == pending.generation) game.leaveExtractionDraft();
    }

    fn showExtractionStatus(game: *Game, message: []const u8) void {
        game.extraction_status = message;
        game.extraction_status_until = game.engine.real_time + block_messages.action_error_duration;
    }

    fn currentCutReview(game: *const Game) ?tree_cut_order_commands.Review {
        const selection = game.extraction_draft.cutSelection() orelse return null;
        const review = game.cut_review orelse return null;
        return if (std.meta.eql(selection, review.selection)) review else null;
    }

    fn acceptCutPreview(game: *Game, generation: u64, reply: tree_cut_order_commands.Review) void {
        const selection = game.extraction_draft.cutSelection() orelse return;
        if (generation == game.extraction_draft.generation and std.meta.eql(selection, reply.selection)) game.cut_review = reply;
    }

    fn updateCutPreview(game: *Game) void {
        if (game.currentCutReview() == null) game.cut_review = null;
        const client = game.world_client orelse return;
        if (game.cut_preview_generation) |generation| {
            const reply = client.pollTreeCutOrderPreview() orelse return;
            game.cut_preview_generation = null;
            game.acceptCutPreview(generation, reply);
        }
        if (!game.engine.input_controller.focused or game.engine.input_controller.focus_changed) return;
        const draft = &game.extraction_draft;
        const selection = draft.cutSelection() orelse return;
        if (game.currentCutReview() != null or game.cut_pending != null) return;
        client.tryPreviewTreeCutOrder(selection) catch |err| {
            if (err != error.Busy) game.cut_review = .{
                .selection = selection,
                .status = if (err == error.ServiceStopped) .service_stopped else .resource_exhausted,
            };
            return;
        };
        game.cut_preview_generation = draft.generation;
    }

    fn submitCutOrder(game: *Game) void {
        const draft = &game.extraction_draft;
        draft.checkBudget(game.layout().size_in_blocks);
        if (!draft.canSubmit() or game.cut_pending != null) return;
        const review = game.currentCutReview() orelse return;
        const count = review.eligible orelse return;
        if (review.status != .success or count == 0) return;
        const client = game.world_client orelse return;
        const submission = client.tryTreeCutOrder(.{ .confirm = .{ .selection = review.selection, .reviewed_count = count } }) catch {
            game.showExtractionStatus("Could not submit the cutting order. Try again.");
            return;
        };
        game.extraction_status = null;
        game.cut_pending = .{ .request_id = submission.request_id, .generation = draft.generation };
    }

    fn acceptCutOrderResult(game: *Game, result: tree_cut_order_commands.Result) void {
        if (!game.commandResultCurrent(result.command)) return;
        const pending = game.cut_pending orelse return;
        if (pending.request_id != result.request_id) return;
        game.cut_pending = null;
        if (pending.generation) |generation| {
            const current = game.extraction_draft.active() and generation == game.extraction_draft.generation;
            if (current and result.status == .success) game.leaveExtractionDraft();
            if (current and (result.status == .no_eligible_trees or result.status == .selection_changed)) game.cut_review = null;
            if (result.eligible) |count| {
                const change = result.count_change orelse 0;
                if (change != 0 and (result.status == .success or result.status == .no_eligible_trees)) {
                    const previous = @as(i32, count) - change;
                    const message = if (result.status == .success)
                        std.fmt.bufPrint(&game.cut_status_buffer, "Cutting order created. Reviewed {d}, confirmed {d} eligible trees.", .{ previous, count })
                    else
                        std.fmt.bufPrint(&game.cut_status_buffer, "No eligible trees at confirmation. Reviewed {d}, confirmed 0.", .{previous});
                    game.showExtractionStatus(message catch unreachable);
                    return;
                }
            }
        }
        game.showExtractionStatus(switch (result.status) {
            .success => if (pending.generation != null) "Cutting order created." else switch (result.mode orelse unreachable) {
                .enabled => "Cutting order enabled.",
                .stopped => "Cutting order stopped. Paid cuts will finish.",
                .canceled => "Cutting order canceled. Paid cuts will finish.",
            },
            else => cutOrderStatusMessage(result.status),
        });
    }

    fn cutOrderStatusMessage(status: tree_cut_order_commands.Status) []const u8 {
        return switch (status) {
            .success => unreachable,
            .invalid_bounds => "The authority rejected the cutting box bounds.",
            .cell_budget => "The cutting box exceeds the cell limit.",
            .chunk_budget => "The cutting box exceeds the source chunk limit.",
            .too_many_targets => "Too many eligible trees. Choose a smaller box.",
            .no_eligible_trees => "No eligible adult trees in the box.",
            .selection_changed => "The trees changed during confirmation. Review the current count and try again.",
            .missing_data => "The authority could not load the selected area. Try again.",
            .resource_exhausted => "The authority ran out of resources. Try again.",
            .invalid_order => "This cutting order is no longer available.",
            .out_of_reach => "Move within 30 m of the cutting order bounds to manage it.",
            .service_stopped => "The world service is stopping.",
        };
    }

    fn openWorkManagement(game: *Game) void {
        if (!game.canOpenWorkTools()) return;
        game.work_management_open = true;
        game.captureWorkInputs();
    }

    fn closeWorkManagement(game: *Game) void {
        game.work_management_open = false;
        game.updateBlueprintInputBlock();
    }

    fn nearbyQuarries(game: *Game, out: *std.ArrayList(extraction_stream.Record)) !void {
        const world = if (game.world) |*world| world else return;
        const scene = game.engine.active_scene orelse return;
        var chunks = world.extraction_claims.valueIterator();
        while (chunks.next()) |claims| for (claims.*) |record| {
            if (!extraction_zone.withinManagementReach(game.layout(), record.bounds, scene.camera.position)) continue;
            const duplicate = for (out.items) |*known| {
                if (known.id == record.id) {
                    if (record.mode_revision > known.mode_revision) known.* = record;
                    break true;
                }
            } else false;
            if (!duplicate) try out.append(game.allocator, record);
        };
        std.mem.sort(extraction_stream.Record, out.items, {}, struct {
            fn less(_: void, a: extraction_stream.Record, b: extraction_stream.Record) bool {
                return a.id < b.id;
            }
        }.less);
    }

    fn submitQuarryMode(game: *Game, id: u64, enabled: bool) void {
        if (!game.work_management_open or game.quarry_mode_pending != null or game.control_mode != .player) return;
        const world = if (game.world) |*world| world else return;
        const record = world.quarryRecord(id) orelse return;
        const scene = game.engine.active_scene orelse return;
        if (!extraction_zone.withinManagementReach(game.layout(), record.bounds, scene.camera.position)) return;
        const client = game.world_client orelse return;
        const position = scene.camera.position;
        const submitted = client.trySetQuarryEnabled(.{ .identity = .{ .world_session = client.service.world_session, .kind = .quarry, .id = id, .lifetime = id }, .viewpoint = .{ position[0], position[1], position[2] }, .enabled = enabled }) catch {
            game.showExtractionStatus("Could not submit the quarry mode. Try again.");
            return;
        };
        game.quarry_mode_pending = .{ .request_id = submitted.request_id, .id = id };
        game.forgetFoodWait(.{ .world_session = client.service.world_session, .kind = .quarry, .id = id, .lifetime = id });
    }

    fn submitCutManagement(game: *Game, identity: regional_job_client.stream.Identity, action: @FieldType(tree_cut_order_commands.Management, "action")) void {
        if (!game.work_management_open or game.cut_pending != null or game.control_mode != .player) return;
        const entry = game.regional_jobs.jobs.get(identity) orelse return;
        const order = entry.activeCutOrder() orelse return;
        const scene = game.engine.active_scene orelse return;
        const position = scene.camera.position;
        if (!extraction_zone.withinManagementReach(game.layout(), order.bounds, position)) return;
        const client = game.world_client orelse return;
        const submission = client.tryTreeCutOrder(.{ .manage = .{
            .world_session = identity.world_session,
            .id = identity.id,
            .viewpoint = .{ position[0], position[1], position[2] },
            .action = action,
        } }) catch {
            game.showExtractionStatus("Could not submit the cutting order change. Try again.");
            return;
        };
        game.extraction_status = null;
        game.cut_pending = .{ .request_id = submission.request_id };
    }

    fn discardBlueprintDraft(game: *Game) void {
        game.blueprint_tool.resetDraft(game.allocator);
        game.updateBlueprintInputBlock();
    }

    fn leaveBlueprintTool(game: *Game) void {
        game.blueprint_tool.leave(game.allocator);
        game.blueprint_render_preview = null;
        game.updateBlueprintInputBlock();
    }

    fn enterBlueprintCapture(game: *Game) void {
        if (game.control_mode != .player) {
            game.block_action_error.show("Blueprint tools require player control.", game.engine.time);
            return;
        }
        if (game.block_interaction.inventory != null) {
            game.block_action_error.show("Cannot enter blueprint capture while holding a block.", game.engine.time);
            return;
        }
        game.blueprint_tool.enterCapture(game.allocator);
        game.updateBlueprintInputBlock();
    }

    fn openBlueprintChooser(game: *Game) void {
        if (game.overlay != .none or !game.blueprint_tool.canOpenChooser()) return;
        if (game.control_mode != .player) {
            game.block_action_error.show("Blueprint tools require player control.", game.engine.time);
            return;
        }
        const world = if (game.world) |*world| world else return;
        var definitions = world.blueprints.definitions.valueIterator();
        while (definitions.next()) |saved| {
            if (saved.owner != game.player_id) continue;
            game.blueprint_tool.openChooser();
            game.updateBlueprintInputBlock();
            return;
        }
        game.block_action_error.show("You do not have any blueprints yet.", game.engine.time);
    }

    fn cancelBlueprintChooser(game: *Game) void {
        game.blueprint_tool.cancelChooser();
        game.updateBlueprintInputBlock();
    }

    fn selectBlueprint(game: *Game, definition_id: u64) void {
        if (!game.blueprint_tool.chooser_open) return;
        const world = if (game.world) |*world| world else return;
        const saved = world.blueprints.definitions.get(definition_id) orelse return;
        if (saved.owner != game.player_id) return;
        game.blueprint_tool.select(game.allocator, definition_id);
        game.updateBlueprintInputBlock();
    }

    fn blueprintAnchorTarget(game: *Game) ?[3]u32 {
        const scene = game.engine.active_scene orelse return null;
        const world = if (game.world) |*world| world else return null;
        const camera = scene.camera;
        return block_targeting.findTargetWithReach(world, camera.position, camera.forwardDirection(), .putting, @sqrt(blueprint_capture.range_squared)) catch null;
    }

    fn updateBlueprintRay(game: *Game) void {
        const scene = game.engine.active_scene orelse return;
        const player = game.player orelse return;
        const selection = &game.blueprint_tool.selection;
        const camera = scene.camera;
        const direction = camera.forwardDirection();
        const heading: Position = .{ -@sin(player.yaw), @cos(player.yaw), 0 };
        if (selection.usesPlacementTarget(game.layout(), camera.position)) {
            var target: ?blueprint_capture.PlacementTarget = null;
            if (game.world) |*world| {
                const length = @sqrt(@reduce(.Add, direction * direction));
                if (std.math.isFinite(length) and length > 0) {
                    const eye_offset = camera.position - player.position;
                    // Traverse far enough for every hit within 30 m of the feet;
                    // selection validates the raw hit before projecting to anchor Z.
                    const query_reach = @sqrt(blueprint_capture.range_squared) + @sqrt(@reduce(.Add, eye_offset * eye_offset));
                    if (block_targeting.castWithReach(world, camera.position, direction, query_reach) catch null) |hit| if (hit.placement) |cell| {
                        target = .{ .cell = cell, .hit = camera.position + direction * @as(Position, @splat(hit.distance / length)) };
                    };
                }
            }
            selection.updatePlacementTarget(game.layout(), player.position, camera.position, heading, target);
        } else {
            selection.updateRay(game.layout(), player.position, camera.position, direction, heading);
        }
    }

    fn prepareBlueprintSource(game: *Game) void {
        game.blueprint_tool.prepareSource(game.allocator, game.layout());
    }

    fn updateBlueprintTool(game: *Game) void {
        game.blueprint_tool.pollCapture(game.allocator);
        if (game.world_client) |client| {
            // Success can reach its mailbox before the matching ordered package.
            // Keep that result until the package has passed local atomic preflight.
            if (game.blueprint_tool.results.items.len == 0) client.takeBlueprintResults(&game.blueprint_tool.results);
            game.resolveBlueprintResults();
        }
        if (game.blueprint_tool.mode == .capture) {
            game.updateBlueprintRay();
            if (game.blueprint_tool.selection.stage == .loading) {
                const world = if (game.world) |*world| world else return;
                for (game.blueprint_tool.source_chunks.items) |id| if (!world.hasChunk(game.layout().decodeChunkId(id))) return;
                if (game.blueprint_tool.helper == null) game.blueprint_tool.helper = blueprint_capture.Helper.create(game.allocator, game.engine.io) catch {
                    game.blueprint_tool.error_message = "Could not start the blueprint validation helper.";
                    game.blueprint_tool.selection.stage = .invalid;
                    game.blueprint_tool.source_chunks.clearRetainingCapacity();
                    return;
                };
                const helper = game.blueprint_tool.helper.?;
                // A cancelled job retains its one slot until its immutable input is released.
                if (!helper.isIdle()) return;
                const box = game.blueprint_tool.selection.bounds.?;
                const size = box.size();
                const count = box.volume() catch unreachable;
                const cells = game.allocator.alloc(voxel_chunk_module.BlockType, count) catch {
                    game.blueprint_tool.error_message = "Not enough memory for the blueprint snapshot.";
                    game.blueprint_tool.selection.stage = .invalid;
                    game.blueprint_tool.source_chunks.clearRetainingCapacity();
                    return;
                };
                const started = std.Io.Clock.awake.now(game.engine.io);
                // This is the sole snapshot pass. No replies or edits are processed midway.
                for (cells, 0..) |*material, index| {
                    const local = blueprint.cellAtIndex(size, index);
                    const source = box.min + blueprint_capture.Cell{ local[0], local[1], local[2] };
                    const block = block_coordinates.fromStorage(game.layout(), source) orelse unreachable;
                    if (world.logPileAt(block) != null) {
                        game.allocator.free(cells);
                        game.blueprint_tool.diagnostics = blueprint.Diagnostics.invalidContentsAt(local);
                        game.blueprint_tool.error_message = "The selection contains a log pile.";
                        game.blueprint_tool.selection.stage = .invalid;
                        game.blueprint_tool.source_chunks.clearRetainingCapacity();
                        return;
                    }
                    material.* = world.plannedBlock(block) orelse {
                        game.allocator.free(cells);
                        game.blueprint_tool.error_message = "Blueprint source data is unknown.";
                        game.blueprint_tool.selection.stage = .invalid;
                        game.blueprint_tool.source_chunks.clearRetainingCapacity();
                        return;
                    };
                }
                game.blueprint_tool.copy_ns = @intCast(started.durationTo(std.Io.Clock.awake.now(game.engine.io)).nanoseconds);
                game.blueprint_tool.snapshot_bytes = count * @sizeOf(voxel_chunk_module.BlockType);
                game.blueprint_tool.source_peak = @max(game.blueprint_tool.source_peak, game.blueprint_tool.source_chunks.items.len);
                game.blueprint_tool.source_chunks.clearRetainingCapacity();
                helper.submit(.{ .generation = game.blueprint_tool.selection.generation, .size = size, .cells = cells, .horizontal_limit = blueprint_capture.horizontalLimit(game.layout()), .max_cells = game.blueprint_tool.budgets.max_cells }) catch {
                    game.allocator.free(cells);
                    return;
                };
                game.blueprint_tool.selection.stage = .validating;
            }
        }
        if (game.blueprint_tool.mode == .preview and game.blueprint_tool.preview != null and game.blueprint_tool.canRetarget()) {
            const world = if (game.world) |*world| world else return;
            const camera = game.engine.active_scene.?.camera;
            game.blueprint_tool.updatePreviewOrigin(block_targeting.findTarget(world, camera.position, camera.forwardDirection(), .putting) catch null);
        }
        const input = game.engine.input_controller;
        if (!input.focused or input.focus_changed) {
            game.blueprint_tool.press.loseFocus();
            return;
        }
        if (game.blueprint_tool.press.requested != null) {
            game.blueprint_tool.press.requested = null;
            game.confirmBlueprintTool();
        }
    }

    fn blueprintResultReady(game: *const Game, result: world_data_service.BlueprintResult) bool {
        if (!game.commandResultCurrent(result.command)) return true;
        const published: BlueprintTool.Publication = if (game.world) |world| .{
            .definition_present = if (result.definition_id) |id| world.blueprints.definitions.contains(id) else false,
            .max_instance_id = world.blueprints.max_instance_id,
        } else .{};
        return game.blueprint_tool.resultReady(result, published);
    }

    fn resolveBlueprintResults(game: *Game) void {
        var retained: usize = 0;
        for (game.blueprint_tool.results.items) |result| {
            if (game.blueprintResultReady(result)) {
                game.acceptBlueprintResult(result);
            } else {
                game.blueprint_tool.results.items[retained] = result;
                retained += 1;
            }
        }
        game.blueprint_tool.results.items.len = retained;
    }

    fn acceptBlueprintResult(game: *Game, result: world_data_service.BlueprintResult) void {
        if (!game.commandResultCurrent(result.command)) return;
        if (game.blueprint_tool.acceptResult(game.allocator, result, .{ .now = game.engine.real_time, .persistent = game.persistence_store != null, .status_duration = block_messages.action_error_duration })) {
            if (game.blueprint_tool.mode == .none) game.blueprint_render_preview = null;
            game.updateBlueprintInputBlock();
        }
    }

    fn commandResultCurrent(game: *const Game, identity: ?@import("construction_state.zig").CommandIdentity) bool {
        const command = identity orelse return true;
        if (command.world_session == 0 or command.client_session == 0 or command.sequence == 0) return false;
        if (game.construction_cache.world_session != 0 and command.world_session != game.construction_cache.world_session) return false;
        if (game.world_client) |client| {
            if (client.service.world_session != 0 and command.world_session != client.service.world_session) return false;
            if (client.client_session != 0 and command.client_session != client.client_session) return false;
        }
        return true;
    }

    fn confirmBlueprintTool(game: *Game) void {
        if (game.blueprint_tool.chooser_open) return;
        if (game.blueprint_tool.mode == .capture) {
            const selection = &game.blueprint_tool.selection;
            if (selection.stage == .anchor) {
                const target = game.blueprintAnchorTarget() orelse return;
                const camera = game.engine.active_scene.?.camera;
                selection.setAnchor(game.layout(), target, camera.position);
                game.updateBlueprintRay();
            } else {
                game.updateBlueprintRay();
                if (selection.confirmExtent() and selection.stage == .loading) game.prepareBlueprintSource();
            }
        } else if (game.blueprint_tool.mode == .preview and game.blueprint_tool.apply == null) {
            const preview = game.blueprint_tool.preview orelse return;
            const origin = preview.origin orelse return;
            const client = game.world_client orelse return;
            const saved = game.world.?.blueprints.definitions.get(preview.definition_id) orelse return;
            const size = blueprint.rotatedSize(saved.definition.size, preview.rotation);
            if (size[0] > blueprint_capture.horizontalLimit(game.layout()) or size[1] > blueprint_capture.horizontalLimit(game.layout())) {
                game.blueprint_tool.error_message = "Rotated blueprint exceeds the horizontal size limit.";
                return;
            }
            const request_id = client.tryApplyBlueprint(game.player_id, preview.definition_id, origin, preview.rotation) catch {
                game.blueprint_tool.error_message = "Could not submit blueprint application. Try again.";
                return;
            };
            game.blueprint_tool.didSubmitApply(request_id, preview.generation, game.engine.real_time);
        }
    }

    fn submitBlueprintName(game: *Game) void {
        const name = game.blueprint_tool.nameForSave() orelse return;
        const candidate = if (game.blueprint_tool.candidate) |*candidate| candidate else return;
        const client = game.world_client orelse return;
        const request_id = client.trySaveBlueprint(game.player_id, name, candidate) catch {
            game.blueprint_tool.error_message = "Could not submit blueprint save. The checked draft is retained; try again.";
            return;
        };
        game.blueprint_tool.didSubmitSave(request_id, game.engine.real_time);
        game.updateBlueprintInputBlock();
    }

    fn blueprintChoiceButton(id: u64, name: []const u8) bool {
        var id_buffer: [40]u8 = undefined;
        const label = std.mem.printSentinel(&id_buffer, "##blueprint-{d}", .{id}, 0) catch unreachable;
        const style = zgui.getStyle();
        const size = zgui.calcTextSize(name, .{ .hide_text_after_double_hash = false });
        const pressed = zgui.button(label, .{
            .w = size[0] + 2 * style.frame_padding[0],
            .h = size[1] + 2 * style.frame_padding[1],
        });
        // User names are literal text; ImGui label syntax belongs only to the ID.
        const min = zgui.getItemRectMin();
        var color = style.getColor(.text);
        color[3] *= style.alpha;
        zgui.getWindowDrawList().addTextUnformatted(
            .{ min[0] + style.frame_padding[0], min[1] + style.frame_padding[1] },
            zgui.colorConvertFloat4ToU32(color),
            name,
        );
        return pressed;
    }

    fn blockHitInReach(game: *Game) ?block_targeting.Hit {
        const world = if (game.world) |*world| world else return null;
        const camera = (game.engine.active_scene orelse return null).camera;
        return game.reachableContainerHit(block_targeting.cast(world, camera.position, camera.forwardDirection()) catch null);
    }

    fn reachableContainerHit(game: *Game, aim: ?block_targeting.Hit) ?block_targeting.Hit {
        const hit = aim orelse return null;
        const camera = game.engine.active_scene.?.camera;
        return if (!hit.planned and block_targeting.withinReach(game.layout(), camera.position, hit.block)) hit else null;
    }

    fn warehouseActor(game: *Game) warehouse_commands.Actor {
        const position = game.engine.active_scene.?.camera.position;
        return .{ .player_id = if (game.control_mode == .player) game.player_id else null, .inventory_revision = if (game.control_mode == .player) game.block_interaction.inventory_revision else null, .viewpoint = .{ position[0], position[1], position[2] } };
    }

    fn warehousePallet(context: *const anyopaque, cell: [3]u32) ?bool {
        const world: *const World = @ptrCast(@alignCast(context));
        return (world.physicalBlock(cell) orelse return null) == .pallet;
    }

    fn warehouseWithinReach(game: *Game, geometry: warehouse_layout.Geometry, order: ?*const warehouse_layout.Layout, stock: u16, active: u8) bool {
        const camera = game.engine.active_scene.?.camera;
        return warehouse_reach.withinReach(game.layout(), geometry, order, stock, active, camera.position);
    }

    fn closeWarehouseDialog(game: *Game) void {
        if (game.warehouse_tool.dialog) |dialog| if (dialog == .management) {
            game.world.?.warehouses.pin(dialog.management, .dialog, false);
            game.warehouse_subscriptions_dirty = true;
        };
        game.warehouse_tool.close();
        game.updateBlueprintInputBlock();
    }

    fn openWarehouseInView(game: *Game) void {
        const world = if (game.world) |*world| world else return;
        const hit = game.blockHitInReach() orelse return;
        if (hit.log_pile != null) return;
        switch (world.warehouseOccupancy(hit.block)) {
            .cargo, .member => |record| {
                game.warehouse_tool.dialog = .{ .management = record.identity };
                game.warehouse_tool.selected_material = record.material;
                game.warehouse_tool.active_columns = record.active;
                world.warehouses.pin(record.identity, .dialog, true);
            },
            .unknown => {
                game.block_action_error.show("Waiting for warehouse data.", game.engine.time);
                return;
            },
            else => {
                if (world.physicalBlock(hit.block) != .pallet) return;
                const geometry = warehouse_recognition.recognize(world.layout.size_in_blocks, hit.block, .{ .context = world, .pallet = warehousePallet }) catch {
                    game.block_action_error.show(warehouse_tool_module.message(.invalid_base), game.engine.time);
                    return;
                };
                if (!game.warehousePreviewValid(geometry)) return;
                game.warehouse_tool.dialog = .{ .creation = .{ .aim_cell = hit.block, .geometry = geometry } };
            },
        }
        game.warehouse_tool.error_message = null;
        game.warehouse_subscriptions_dirty = true;
        game.updateBlueprintInputBlock();
    }

    fn warehousePreviewValid(game: *Game, geometry: warehouse_layout.Geometry) bool {
        const world = &game.world.?;
        const chunks = @import("warehouse_claims.zig").chunks(world.layout.size_in_blocks, geometry) catch return false;
        for (chunks.coords[0..chunks.count]) |coords| {
            const id = world.layout.encodeChunkCoords(.{ @intCast(coords[0]), @intCast(coords[1]), @intCast(coords[2]) });
            for (world.warehouses.chunkReferences(id)) |reference| {
                const entry = world.warehouses.objects.get(reference.identity) orelse {
                    game.block_action_error.show(warehouse_tool_module.message(.missing_data), game.engine.time);
                    return false;
                };
                if (entry.retired) continue;
                if (!@import("warehouse_claims.zig").compatible(world.layout.size_in_blocks, geometry, reference.geometry)) {
                    game.block_action_error.show(warehouse_tool_module.message(.conflicting_claim), game.engine.time);
                    return false;
                }
            }
        }
        var z: i8 = 0;
        while (z < 6) : (z += 1) {
            var y = geometry.bounds.ymin - 1;
            while (y <= geometry.bounds.ymax + 1) : (y += 1) {
                var x = geometry.bounds.xmin - 1;
                while (x <= geometry.bounds.xmax + 1) : (x += 1) {
                    const cell = geometry.worldCell(world.layout.size_in_blocks, .{ x, y, z }) orelse return false;
                    const material = world.physicalBlock(cell) orelse {
                        game.block_action_error.show(warehouse_tool_module.message(.missing_data), game.engine.time);
                        return false;
                    };
                    if (world.blueprints.memberAt(cell) != null or world.logPileClaims(cell)) {
                        game.block_action_error.show(warehouse_tool_module.message(.conflicting_claim), game.engine.time);
                        return false;
                    }
                    if (geometry.containsMember(.{ x, y, z })) {
                        if (material != .pallet) return false;
                        const below = geometry.worldCell(world.layout.size_in_blocks, .{ x, y, -1 }) orelse return false;
                        if (world.logPileClaims(below)) {
                            game.block_action_error.show(warehouse_tool_module.message(.conflicting_claim), game.engine.time);
                            return false;
                        }
                        const floor = world.reader().getSupport(below) orelse {
                            game.block_action_error.show(warehouse_tool_module.message(.missing_data), game.engine.time);
                            return false;
                        };
                        if (!floor.canSupportPallet()) {
                            game.block_action_error.show(warehouse_tool_module.message(.invalid_support), game.engine.time);
                            return false;
                        }
                    } else if (material != .none) {
                        game.block_action_error.show(warehouse_tool_module.message(.obstructed), game.engine.time);
                        return false;
                    }
                }
            }
        }
        return true;
    }

    fn submitWarehouseAction(game: *Game, action: warehouse_commands.Action) ?@import("construction_commands.zig").Submission {
        const client = game.world_client orelse return null;
        const submission = client.trySubmitWarehouse(.{ .actor = game.warehouseActor(), .action = action }) catch {
            game.warehouse_tool.error_message = warehouse_tool_module.message(.busy);
            return null;
        };
        game.food_wait_views = @splat(null);
        return submission;
    }

    fn confirmWarehouseCreation(game: *Game) void {
        const dialog = game.warehouse_tool.dialog orelse return;
        if (dialog != .creation or game.warehouse_tool.pending_dialog != null) return;
        const world = if (game.world) |*world| world else return;
        const candidate = dialog.creation;
        const current = warehouse_recognition.recognize(world.layout.size_in_blocks, candidate.aim_cell, .{ .context = world, .pallet = warehousePallet }) catch {
            game.warehouse_tool.error_message = warehouse_tool_module.message(.invalid_base);
            return;
        };
        if (!game.warehouseWithinReach(current, null, 0, 0) or !game.warehousePreviewValid(current)) return;
        const submission = game.submitWarehouseAction(.{ .register = .{ .aim_cell = candidate.aim_cell, .material = game.warehouse_tool.selected_material, .role = candidate.role } }) orelse return;
        game.warehouse_tool.pending_dialog = submission.request_id;
    }

    fn changeWarehouseRole(game: *Game, role: @import("warehouse_state.zig").Role) void {
        const dialog = game.warehouse_tool.dialog orelse return;
        if (dialog != .management or game.warehouse_tool.pending_dialog != null) return;
        const world = if (game.world) |*world| world else return;
        const record = world.warehouses.record(dialog.management) orelse return;
        if (record.role == role) return;
        const order = &world.warehouses.objects.getPtr(record.identity).?.derived_layout;
        if (!game.warehouseWithinReach(record.geometry, order, record.packedStock(), record.active)) return;
        const submission = game.submitWarehouseAction(.{ .set_role = .{ .identity = record.identity, .role = role } }) orelse return;
        game.warehouse_tool.pending_dialog = submission.request_id;
        game.warehouse_tool.pending_role_change = record.identity;
        game.warehouse_tool.error_message = null;
    }

    fn beginWarehouseTransfer(game: *Game, record: @import("warehouse_state.zig").Record, transfer: warehouse_commands.Transfer, inventory_revision: ?u64) bool {
        const player = game.control_mode == .player;
        const putting = transfer.direction == .put;
        var food_item: ?food.CrateState = null;
        const rejection: ?warehouse_commands.Rejection = check: {
            if (transfer.material != record.material) break :check .wrong_material;
            if (transfer.material == .food_crate) {
                if (!player and putting) {
                    game.block_action_error.show("Use your player's hands to deposit food.", game.engine.time);
                    return false;
                }
                if (transfer.material_revision != record.balance_configuration_revision) break :check .wrong_material;
                if (player and inventory_revision != game.block_interaction.inventory_revision) break :check .inventory_mismatch;
                const held = if (putting) game.block_interaction.crate else null;
                const held_tick = if (held) |item| item.settled_tick else food.Tick.zero;
                const tick: food.Tick = @fromBackingInt(@max(@backingInt(game.foodTick()), @backingInt(record.food_stock.settled_tick), @backingInt(held_tick)));
                var projected = record;
                projected.food_stock = projected.food_stock.project(tick);
                if (putting) {
                    const item = game.heldFood(tick) orelse break :check .inventory_mismatch;
                    if (item.crate.units.count() > projected.foodAdmissionRoom().count()) break :check .full;
                    food_item = .{ .crate = item.crate, .settled_tick = tick };
                } else {
                    const crate = projected.food_stock.crateAt(0) orelse break :check .empty;
                    food_item = .{ .crate = crate, .settled_tick = tick };
                }
            } else if (putting and !record.canAdd(1)) {
                break :check .full;
            } else if (!putting and record.stock == 0) {
                break :check .empty;
            }
            break :check null;
        };
        if (rejection) |reason| {
            game.block_action_error.show(warehouse_tool_module.message(reason), game.engine.time);
            return false;
        }
        // Reserve all client fallible prediction storage before admitting authority.
        const cache = &game.world.?.warehouses;
        if (cache.pending.items.len >= cache.limits.pending) return false;
        cache.pending.ensureUnusedCapacity(game.allocator, 1) catch return false;
        const client = game.world_client orelse return false;
        var actor = game.warehouseActor();
        actor.inventory_revision = inventory_revision;
        const submission = client.trySubmitWarehouse(.{ .actor = actor, .action = .{ .transfer = transfer } }) catch return false;
        cache.predict(game.allocator, .{
            .request_id = submission.request_id,
            .command = submission.command,
            .identity = record.identity,
            .delta = if (putting) 1 else -1,
            .material = record.material,
            .food_transfer = if (food_item) |item| .{ .item = item, .material_revision = transfer.material_revision.?, .inventory_revision = inventory_revision } else null,
        }) catch unreachable;
        if (player) {
            game.block_interaction.inventory = if (putting) null else record.material;
            game.block_interaction.crate = if (putting) null else food_item;
            game.block_interaction.pending = .{ .request_id = submission.request_id };
            game.warehouse_tool.pending_player = submission.request_id;
            game.warehouse_tool.pending_player_sequence = submission.command.sequence;
            game.warehouse_tool.inventory_fence = 0;
        }
        if (game.player) |*body| body.terrainChanged();
        game.clearBlockFocus();
        return true;
    }

    fn updatePlayerWarehouseTool(game: *Game, hit: ?block_targeting.Hit) bool {
        const world = &game.world.?;
        const interaction = &game.block_interaction;
        if (game.warehouse_tool.pending_player != null) return true;
        const record: ?@import("warehouse_state.zig").Record = if (hit != null and hit.?.log_pile == null) switch (world.warehouseOccupancy(hit.?.block)) {
            .cargo, .member => |record| record,
            else => null,
        } else null;
        if (game.warehouse_tool.hold) |*hold| {
            const current_material_revision: ?u64 = if (record != null and record.?.material == .food_crate) record.?.balance_configuration_revision else null;
            if (hit == null or record == null or !std.meta.eql(hold.identity, record.?.identity) or !std.meta.eql(hold.aim_cell, hit.?.block) or hold.material_revision != current_material_revision) {
                game.warehouse_tool.cancelHold();
                return true;
            }
            if (std.math.isFinite(game.engine.frame_delta) and game.engine.frame_delta > 0) hold.elapsed += game.engine.frame_delta;
            if (hold.elapsed >= warehouse_tool_module.transfer_seconds) {
                const captured = hold.*;
                game.warehouse_tool.hold = null;
                _ = game.beginWarehouseTransfer(record.?, .{
                    .identity = captured.identity,
                    .aim_cell = captured.aim_cell,
                    .material = captured.material,
                    .direction = if (captured.putting) .put else .take,
                    .material_revision = captured.material_revision,
                }, captured.inventory_revision);
            }
            return true;
        }
        if (record) |value| {
            interaction.holding = null;
            if (interaction.requested) |source| {
                interaction.requested = null;
                if (interaction.pending != null or world.pending_operations.items.len != 0) return true;
                game.warehouse_tool.hold = .{
                    .source = source,
                    .identity = value.identity,
                    .aim_cell = hit.?.block,
                    .material = interaction.inventory orelse value.material,
                    .putting = interaction.inventory != null,
                    .inventory_revision = interaction.inventory_revision,
                    .material_revision = if (value.material == .food_crate) value.balance_configuration_revision else null,
                };
            }
            return true;
        }
        return false;
    }

    fn editWarehouseInView(game: *Game, hit: block_targeting.Hit, action: BlockAction) bool {
        if (hit.log_pile != null) return false;
        const record = switch (game.world.?.warehouseOccupancy(hit.block)) {
            .cargo, .member => |value| value,
            .unknown => return true,
            else => return false,
        };
        _ = game.beginWarehouseTransfer(record, .{
            .identity = record.identity,
            .aim_cell = hit.block,
            .material = if (action == .place) action.place else record.material,
            .direction = if (action == .place) .put else .take,
            .material_revision = if (record.material == .food_crate) record.balance_configuration_revision else null,
        }, null);
        return true;
    }

    fn flushWarehouseSubscriptions(game: *Game) void {
        if (!game.warehouse_subscriptions_dirty) return;
        const client = game.world_client orelse return;
        const cache = &game.world.?.warehouses;
        var index: usize = 0;
        while (index < cache.controls.items.len) {
            const identity = cache.controls.items[index];
            const entry = cache.objects.getPtr(identity) orelse {
                _ = cache.controls.swapRemove(index);
                continue;
            };
            if (!entry.needed()) {
                if (entry.subscription_id != 0) client.tryUnsubscribeWarehouse(entry.identity, entry.subscription_id) catch {
                    index += 1;
                    continue;
                };
                game.packed_cache.releaseObject(game.layout(), .{ .identity = identity, .geometry = entry.geometry });
                cache.forget(identity);
            } else {
                if (!entry.retired and entry.subscription_id == 0) {
                    const token = client.trySubscribeWarehouse(entry.identity) catch {
                        index += 1;
                        continue;
                    };
                    cache.subscribed(entry.identity, token);
                } else if (!entry.retired and entry.resync) {
                    client.tryResyncWarehouse(entry.identity, entry.subscription_id) catch {
                        index += 1;
                        continue;
                    };
                    // Keep the old cut as a monotonicity guard while resync
                    // keeps logical occupancy unknown until a full reply.
                }
                entry.control_queued = false;
            }
            _ = cache.controls.swapRemove(index);
        }
        game.warehouse_subscriptions_dirty = cache.controls.items.len != 0;
    }

    fn receiveWarehouseResults(game: *Game) void {
        const client = game.world_client orelse return;
        var results: std.ArrayList(warehouse_commands.Result) = .empty;
        defer results.deinit(game.allocator);
        client.takeWarehouseResults(&results);
        for (results.items) |result| {
            if (!game.commandResultCurrent(result.command)) continue;
            const cache = &game.world.?.warehouses;
            const matched = cache.resolveResult(result.request_id, result.warehouse, result.retired, result.resolved_sequence);
            var logical_changed = matched;
            _ = game.warehouse_tool.acknowledgePlayer(result, game.player_id, &game.block_interaction);
            if (game.warehouse_tool.pending_dialog == result.request_id) {
                if (result.registration_discovery_revision) |revision| if (result.warehouse) |record| {
                    cache.awaitRegistration(game.allocator, game.layout(), record, revision) catch @panic("Could not retain confirmed warehouse registration");
                };
                const dialog_active = game.warehouse_tool.dialog != null and !game.warehouse_tool.pending_dialog_closed;
                const preserve_drafts = if (game.warehouse_tool.pending_role_change) |identity| preserve: {
                    if (!dialog_active or result.retired != null) break :preserve false;
                    const dialog = game.warehouse_tool.dialog.?;
                    const record = result.warehouse orelse break :preserve false;
                    break :preserve dialog == .management and std.meta.eql(dialog.management, identity) and std.meta.eql(record.identity, identity);
                } else false;
                game.warehouse_tool.pending_dialog = null;
                game.warehouse_tool.pending_role_change = null;
                game.warehouse_tool.pending_dialog_closed = false;
                if (result.status == .success and dialog_active) {
                    const reopen_management = game.warehouse_tool.dialog.? == .management and !preserve_drafts;
                    if (!preserve_drafts) game.closeWarehouseDialog();
                    if (result.retired) |identity| if (cache.objects.getPtr(identity)) |entry| {
                        entry.retired = true;
                        entry.record = null;
                        entry.resync = false;
                        cache.queueVisual(identity);
                        cache.revision +%= 1;
                        logical_changed = true;
                    };
                    if (result.warehouse) |record| {
                        logical_changed = cache.acceptResultRecord(record, result.resolved_sequence) or logical_changed;
                        if (reopen_management) if (cache.record(record.identity)) |current| {
                            game.warehouse_tool.dialog = .{ .management = record.identity };
                            game.warehouse_tool.selected_material = current.material;
                            game.warehouse_tool.active_columns = current.active;
                            cache.pin(record.identity, .dialog, true);
                            game.updateBlueprintInputBlock();
                        };
                    }
                }
            }
            if (logical_changed) if (game.player) |*player| player.terrainChanged();
            if (result.rejection) |reason| {
                game.warehouse_tool.error_message = warehouse_tool_module.message(reason);
                game.block_action_error.show(warehouse_tool_module.message(reason), game.engine.time);
            }
            game.warehouse_subscriptions_dirty = true;
        }
    }

    fn drawWarehouseUI(game: *Game) void {
        const dialog = game.warehouse_tool.dialog orelse return;
        const screen = zgui.io.getDisplaySize();
        const scale = zgui.getStyle().font_scale_dpi;
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
        zgui.setNextWindowSize(.{ .w = @min(475 * scale, @max(1, screen[0] - 32 * scale)), .h = 0 });
        _ = zgui.begin("Warehouse", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
        defer zgui.end();
        zgui.pushTextWrapPos(zgui.getCursorPosX() + @max(1, zgui.getContentRegionAvail()[0]));
        defer zgui.popTextWrapPos();
        const busy = game.warehouse_tool.pending_dialog != null;
        switch (dialog) {
            .creation => |candidate| {
                zgui.text("Pallet base: {d} by {d}", .{ candidate.geometry.bounds.width(), candidate.geometry.bounds.height() });
                zgui.beginDisabled(.{ .disabled = busy });
                zgui.textUnformatted("Warehouse role:");
                for (warehouse_tool_module.roles) |role| {
                    if (zgui.radioButton(warehouse_tool_module.roleLabel(role), .{ .active = candidate.role == role })) game.warehouse_tool.dialog.?.creation.role = role;
                }
                zgui.textUnformatted("Choose the material to store:");
                for (warehouse_tool_module.materials) |material| {
                    if (zgui.radioButton(warehouse_tool_module.materialLabel(material), .{ .active = game.warehouse_tool.selected_material == material })) game.warehouse_tool.selected_material = material;
                }
                const nearby = game.warehouseWithinReach(candidate.geometry, null, 0, 0);
                zgui.beginDisabled(.{ .disabled = !nearby });
                if (zgui.button("Register warehouse", .{})) game.confirmWarehouseCreation();
                zgui.endDisabled();
                if (!nearby) zgui.textUnformatted(warehouse_tool_module.message(.out_of_reach));
                zgui.endDisabled();
            },
            .management => |identity| {
                if (game.world.?.warehouses.record(identity)) |record| {
                    zgui.text("Material: {s}", .{warehouse_tool_module.materialLabel(record.material)});
                    if (record.material == .food_crate) {
                        const capacity = record.foodCapacity();
                        zgui.text("Food: {d} units  Incoming: {d} units", .{ record.food_stock.units.count(), record.food_incoming.count() });
                        zgui.text("Target: {d}  Active capacity: {d}  Physical capacity: {d}", .{ capacity.target().count(), @as(u32, record.activeCapacity()) * food.units_per_crate, capacity.physical().count() });
                    } else {
                        zgui.text("Stock: {d}  Incoming: {d}", .{ record.stock, record.incoming });
                        zgui.text("Target: {d}  Active capacity: {d}  Physical capacity: {d}", .{ @as(u16, record.active) * 4, record.activeCapacity(), record.physicalCapacity() });
                    }
                    zgui.text("Automatic work: {s}  Obligations: {d}", .{ if (record.enabled) @as([]const u8, "Enabled") else "Stopped", record.obligations });
                    const order = &game.world.?.warehouses.objects.getPtr(identity).?.derived_layout;
                    const nearby = game.warehouseWithinReach(record.geometry, order, record.packedStock(), record.active);
                    if (record.enabled and nearby and !busy) if (game.foodWait(identity, true)) |wait| drawFoodWait(wait);
                    zgui.beginDisabled(.{ .disabled = busy or !nearby });
                    zgui.textUnformatted("Warehouse role (applies immediately):");
                    for (warehouse_tool_module.roles) |role| {
                        if (zgui.radioButton(warehouse_tool_module.roleLabel(role), .{ .active = record.role == role })) game.changeWarehouseRole(role);
                    }
                    if (zgui.button(if (record.enabled) "Stop automatic work" else "Enable automatic work", .{})) {
                        if (game.submitWarehouseAction(if (record.enabled) .{ .stop = identity } else .{ .enable = identity })) |submission| game.warehouse_tool.pending_dialog = submission.request_id;
                    }
                    _ = zgui.sliderInt("Active columns", .{ .v = &game.warehouse_tool.active_columns, .min = 0, .max = record.geometry.bounds.count() });
                    if (zgui.button("Apply capacity", .{})) if (game.submitWarehouseAction(.{ .configure = .{ .identity = identity, .active_columns = @intCast(game.warehouse_tool.active_columns) } })) |submission| {
                        game.warehouse_tool.pending_dialog = submission.request_id;
                    };
                    zgui.beginDisabled(.{ .disabled = !record.canManage() });
                    for (warehouse_tool_module.materials) |material| {
                        if (zgui.radioButton(warehouse_tool_module.materialLabel(material), .{ .active = game.warehouse_tool.selected_material == material })) game.warehouse_tool.selected_material = material;
                    }
                    if (zgui.button("Change material", .{})) if (game.submitWarehouseAction(.{ .material = .{ .identity = identity, .material = game.warehouse_tool.selected_material } })) |submission| {
                        game.warehouse_tool.pending_dialog = submission.request_id;
                    };
                    if (zgui.button("Unregister warehouse", .{})) if (game.submitWarehouseAction(.{ .unregister = identity })) |submission| {
                        game.warehouse_tool.pending_dialog = submission.request_id;
                    };
                    zgui.endDisabled();
                    zgui.endDisabled();
                    if (!nearby) zgui.textUnformatted(warehouse_tool_module.message(.out_of_reach));
                    if (!record.canManage()) zgui.textUnformatted("Material changes and unregister require stopped, empty, obligation-free storage.");
                } else zgui.textUnformatted("Waiting for current warehouse data.");
            },
        }
        if (game.warehouse_tool.error_message) |message| zgui.textUnformatted(message);
        if (busy) zgui.textUnformatted("Waiting for authority...");
        if (zgui.button("Close", .{})) game.closeWarehouseDialog();
    }

    fn gathererTarget(game: *const Game, hit: ?block_targeting.Hit) ?gatherer_stream.Snapshot {
        const target = hit orelse return null;
        const world = if (game.world) |*world| world else return null;
        if (target.planned or target.log_pile != null or world.physicalBlock(target.block) != .basket) return null;
        return world.gathererAt(target.block);
    }

    fn openGatherer(game: *Game, snapshot: gatherer_stream.Snapshot) void {
        game.gatherer_dialog = .{ .target = .{ .identity = snapshot.identity, .aim_cell = snapshot.record.position } };
        game.updateBlueprintInputBlock();
    }

    fn closeGatherer(game: *Game) void {
        game.gatherer_dialog = null;
        game.updateBlueprintInputBlock();
    }

    fn gathererTime(game: *const Game) food.Time {
        return if (game.world_data) |service|
            .{ .milliseconds = service.presentationMilliseconds() }
        else if (game.regional_jobs.time_reference) |reference|
            reference.time
        else
            .{};
    }

    fn gathererMessage(reason: gatherer_commands.Rejection) []const u8 {
        return switch (reason) {
            .unknown_gatherer, .invalid_target => "This gatherer's hut is no longer available.",
            .out_of_reach => "The basket is out of reach.",
            .invalid_actor => "The current player is unavailable.",
            .inventory_mismatch => "You need empty hands to take food.",
            .empty => "The basket is empty.",
            .enabled => "Stop gathering before unregistering.",
            .obligations => "Wait for outgoing trips to finish before unregistering.",
            .busy => "The world is busy. Try again shortly.",
        };
    }

    fn canTakeGathererFood(game: *const Game) bool {
        const carried = &game.block_interaction;
        return game.control_mode == .player and carried.inventory == null and carried.pending == null and
            game.gatherer_pending_take == null and game.world.?.pending_operations.items.len == 0;
    }

    fn submitGathererAction(game: *Game, action: gatherer_commands.Action) ?u64 {
        const taking = action == .take;
        if (taking and !game.canTakeGathererFood()) return null;
        const client = game.world_client orelse return null;
        const camera = (game.engine.active_scene orelse return null).camera;
        const submission = client.trySubmitGatherer(.{
            .actor = .{
                .player_id = if (game.control_mode == .player) game.player_id else null,
                .inventory_revision = if (taking) game.block_interaction.inventory_revision else null,
                .viewpoint = .{ camera.position[0], camera.position[1], camera.position[2] },
            },
            .action = action,
        }) catch return null;
        if (taking) {
            game.block_interaction.pending = .{ .request_id = submission.request_id };
            game.gatherer_pending_take = submission.request_id;
            game.clearBlockFocus();
        }
        return submission.request_id;
    }

    fn submitGathererManagement(game: *Game, action: gatherer_commands.Action) void {
        const dialog = if (game.gatherer_dialog) |*dialog| dialog else return;
        if (dialog.pending != null) return;
        const request_id = game.submitGathererAction(action) orelse {
            dialog.error_message = gathererMessage(.busy);
            return;
        };
        dialog.pending = .{ .request_id = request_id };
        dialog.error_message = null;
        game.food_wait_views = @splat(null);
    }

    fn updatePlayerGathererTool(game: *Game, hit: ?block_targeting.Hit) bool {
        const carried = &game.block_interaction;
        if (game.gatherer_pending_take != null) return true;
        if (carried.inventory != null) return false;
        const snapshot = game.gathererTarget(hit) orelse return false;
        carried.holding = null;
        _ = carried.requested orelse return true;
        carried.requested = null;
        if (!game.canTakeGathererFood()) return true;
        const stock = snapshot.project(game.gathererTime()).units;
        if (stock == .zero) {
            game.block_action_error.show(gathererMessage(.empty), game.engine.time);
            return true;
        }
        const target: gatherer_commands.Target = .{ .identity = snapshot.identity, .aim_cell = snapshot.record.position };
        if (game.submitGathererAction(.{ .take = target }) == null) game.block_action_error.show(gathererMessage(.busy), game.engine.time);
        return true;
    }

    fn gathererSnapshot(game: *const Game, target: gatherer_commands.Target) ?gatherer_stream.Snapshot {
        const world = if (game.world) |*world| world else return null;
        const snapshot = world.gathererAt(target.aim_cell) orelse return null;
        return if (std.meta.eql(snapshot.identity, target.identity)) snapshot else null;
    }

    fn receiveGathererResults(game: *Game) void {
        const client = game.world_client orelse return;
        var results: std.ArrayList(gatherer_commands.Result) = .empty;
        defer results.deinit(game.allocator);
        client.takeGathererResults(&results);
        for (results.items) |result| {
            if (!game.commandResultCurrent(result.command)) continue;
            const dialog = if (game.gatherer_dialog) |*dialog| dialog else null;
            const matched_dialog = dialog != null and dialog.?.pending != null and dialog.?.pending.?.request_id == result.request_id;
            const took_food = game.gatherer_pending_take == result.request_id;
            if (took_food) {
                const carried = &game.block_interaction;
                if (result.player_inventory) |inventory| if (inventory.player_id == game.player_id) {
                    carried.observeInventory(inventory);
                };
                if (carried.pending) |pending| if (pending.request_id == result.request_id) {
                    carried.pending = null;
                };
                game.gatherer_pending_take = null;
                if (!matched_dialog and result.rejection != null) game.block_action_error.show(gathererMessage(result.rejection.?), game.engine.time);
            }
            if (!matched_dialog) continue;
            const current = dialog.?;
            current.pending = null;
            if (result.rejection) |reason| {
                current.error_message = gathererMessage(reason);
                continue;
            }
            if (result.retired) |identity| if (std.meta.eql(identity, current.target.identity)) {
                current.pending = .{ .request_id = result.request_id, .wait_revision = result.revision };
                continue;
            };
            // A command reply can arrive ahead of its chunk cut. Keep its controls
            // gated only while the cut differs, including no-op command replies.
            if (result.gatherer) |authoritative| if (game.gathererSnapshot(current.target)) |visible| {
                if (visible.record.enabled != authoritative.record.enabled or (took_food and !std.meta.eql(visible.record, authoritative.record)))
                    current.pending = .{ .request_id = result.request_id, .wait_revision = result.revision };
            };
        }
    }

    fn updateGathererDialog(game: *Game) void {
        const dialog = if (game.gatherer_dialog) |*dialog| dialog else return;
        const world = &game.world.?;
        const camera = (game.engine.active_scene orelse return).camera;
        const cell = dialog.target.aim_cell;
        if (game.gathererSnapshot(dialog.target) == null or world.physicalBlock(cell) != .basket or !block_targeting.withinReach(world.layout, camera.position, cell)) {
            game.closeGatherer();
            return;
        }
        const pending = dialog.pending orelse return;
        const revision = pending.wait_revision orelse return;
        const coords, _ = world_module.splitBlockCoords(cell);
        if (world.gatherers.revisionAt(world.layout.encodeChunkCoords(coords)) >= revision) dialog.pending = null;
    }

    fn drawGathererUI(game: *Game) void {
        const dialog = game.gatherer_dialog orelse return;
        const snapshot = game.gathererSnapshot(dialog.target) orelse return;
        const projected = snapshot.project(game.gathererTime());
        const screen = zgui.io.getDisplaySize();
        const scale = zgui.getStyle().font_scale_dpi;
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
        zgui.setNextWindowSize(.{ .w = @min(360 * scale, @max(1, screen[0] - 32 * scale)), .h = 0 });
        const visible = zgui.begin("Gatherer's hut", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
        defer zgui.end();
        if (!visible) return;
        zgui.pushTextWrapPos(zgui.getCursorPosX() + @max(1, zgui.getContentRegionAvail()[0]));
        defer zgui.popTextWrapPos();

        zgui.text("Food   {d}/{d}", .{ projected.units.count(), food.units_per_crate });
        zgui.text("Efficiency   {d:.2}%", .{projected.efficiency * 100});
        const enabled = snapshot.record.enabled;
        const yield_rate: f64 = if (projected.cycle_seconds) |seconds| @as(f64, food.units_per_crate * 60) / @as(f64, @floatFromInt(seconds)) else 0;
        zgui.text("Expected yield   {d:.1} per world minute", .{yield_rate});
        zgui.separator();
        zgui.textUnformatted("Harvest progress");
        zgui.progressBar(.{ .fraction = @floatCast(projected.progress), .w = -1 });
        if (projected.remaining_ms) |ms| {
            zgui.text("{d:.1} world seconds remaining", .{@as(f64, @floatFromInt(ms)) / 1000});
        } else zgui.textUnformatted(if (enabled) "Stalled" else "Stopped");
        if (dialog.pending == null) {
            const identity = dialog.target.identity;
            if (game.foodWait(.{ .world_session = identity.world_session, .kind = .gatherer, .id = identity.id, .lifetime = identity.id }, true)) |wait| drawFoodWait(wait);
        }
        zgui.separator();

        zgui.beginDisabled(.{ .disabled = dialog.pending != null });
        if (zgui.button(if (enabled) "Stop" else "Enable", .{})) game.submitGathererManagement(if (enabled) .{ .stop = dialog.target } else .{ .enable = dialog.target });
        zgui.sameLine(.{});
        zgui.beginDisabled(.{ .disabled = enabled or snapshot.record.outstanding_trips != 0 });
        if (zgui.button("Unregister", .{})) game.submitGathererManagement(.{ .unregister = dialog.target });
        zgui.endDisabled();
        zgui.sameLine(.{});
        zgui.beginDisabled(.{ .disabled = projected.units == .zero or !game.canTakeGathererFood() });
        if (zgui.button("Take food", .{})) game.submitGathererManagement(.{ .take = dialog.target });
        zgui.endDisabled();
        zgui.endDisabled();
        if (dialog.error_message) |message| zgui.textUnformatted(message);
        if (dialog.pending != null) zgui.textUnformatted("Waiting for authority...");
        if (zgui.button("Close", .{})) game.closeGatherer();
    }

    fn workbenchTarget(game: *Game, hit: ?block_targeting.Hit) ?workbench_commands.Target {
        const aim = hit orelse return null;
        if (aim.log_pile != null) return null;
        const world = if (game.world) |*world| world else return null;
        const target = world.workbenchOccupancy(aim.block).target() orelse return null;
        return .{ .identity = target.identity, .aim_cell = aim.block };
    }

    fn openWorkbench(game: *Game, target: workbench_commands.Target) void {
        const tool = &game.workbench_tool;
        const record = game.world.?.workbenches.record(target.identity) orelse return;
        tool.dialog = target;
        tool.recipe_choice = record.production.recipe orelse .planks;
        tool.error_message = null;
        game.updateBlueprintInputBlock();
    }

    fn closeWorkbench(game: *Game) void {
        game.workbench_tool.close();
        game.updateBlueprintInputBlock();
    }

    fn constructionInspectionTarget(game: *Game) ?ConstructionInspection {
        const world = if (game.world) |*world| world else return null;
        const scene = game.engine.active_scene orelse return null;
        const hit = (block_targeting.castForMode(world, scene.camera.position, scene.camera.forwardDirection(), .putting) catch return null) orelse return null;
        if (!block_targeting.withinReach(world.layout, scene.camera.position, hit.block)) return null;
        const member = world.blueprints.memberAt(hit.block) orelse return null;
        const instance = world.blueprints.instances.get(member.target.instance_id) orelse return null;
        return .{
            .identity = .{ .world_session = game.construction_cache.world_session, .id = instance.id, .lifetime = instance.lifetime },
            .cell = hit.block,
        };
    }

    fn constructionInspected(game: *Game) ?blueprint_runtime.Instance {
        const target = game.construction_inspection orelse return null;
        if (target.identity.world_session != game.construction_cache.world_session) return null;
        const world = if (game.world) |*world| world else return null;
        const scene = game.engine.active_scene orelse return null;
        if (!block_targeting.withinReach(world.layout, scene.camera.position, target.cell)) return null;
        const instance = world.blueprints.instances.get(target.identity.id) orelse return null;
        if (!instance.active or instance.lifetime != target.identity.lifetime) return null;
        return instance;
    }

    fn closeConstructionInspection(game: *Game) void {
        game.construction_inspection = null;
        game.updateBlueprintInputBlock();
    }

    fn drawConstructionInspection(game: *Game) void {
        const instance = game.constructionInspected() orelse return;
        const screen = zgui.io.getDisplaySize();
        const scale = zgui.getStyle().font_scale_dpi;
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
        zgui.setNextWindowSize(.{ .w = @min(360 * scale, @max(1, screen[0] - 32 * scale)), .h = 0 });
        _ = zgui.begin("Construction site", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
        defer zgui.end();
        zgui.pushTextWrapPos(zgui.getCursorPosX() + @max(1, zgui.getContentRegionAvail()[0]));
        defer zgui.popTextWrapPos();
        if (instance.phase == .building) {
            zgui.text("{d} blocks remaining", .{instance.remaining});
            if (game.foodWait(game.construction_inspection.?.identity, true)) |wait| drawFoodWait(wait);
        } else zgui.textUnformatted("Finishing construction");
        if (zgui.button("Close", .{})) game.closeConstructionInspection();
    }

    fn submitWorkbenchAction(game: *Game, action: workbench_commands.Action, inventory_revision: ?u64) ?u64 {
        const client = game.world_client orelse return null;
        const camera = (game.engine.active_scene orelse return null).camera;
        const submission = client.trySubmitWorkbench(.{
            .actor = .{
                .player_id = if (game.control_mode == .player) game.player_id else null,
                .inventory_revision = inventory_revision,
                .viewpoint = .{ camera.position[0], camera.position[1], camera.position[2] },
            },
            .action = action,
        }) catch return null;
        return submission.request_id;
    }

    fn submitWorkbenchManagement(game: *Game, action: workbench_commands.Action) void {
        const tool = &game.workbench_tool;
        if (tool.dialog == null or tool.pending_dialog != null) return;
        const request_id = game.submitWorkbenchAction(action, null) orelse {
            tool.error_message = workbench_tool_module.message(.busy);
            return;
        };
        tool.pending_dialog = .{ .request_id = request_id, .close_on_success = action == .select_recipe };
        tool.error_message = null;
        game.food_wait_views = @splat(null);
    }

    fn previewWorkbenchTransfer(game: *Game, target: workbench_commands.Target, material: ?voxel_chunk_module.BlockType) ?workbench_commands.Transfer {
        const snapshot = game.world.?.workbenches.snapshot(target.identity) orelse return null;
        switch (workbench_tool_module.previewTransfer(game.layout(), snapshot, target.aim_cell, material)) {
            .available => |transfer| return transfer,
            .rejected => |reason| {
                game.block_action_error.show(workbench_tool_module.message(reason), game.engine.time);
                return null;
            },
        }
    }

    fn submitWorkbenchTransfer(game: *Game, transfer: workbench_commands.Transfer, inventory_revision: ?u64) void {
        const request_id = game.submitWorkbenchAction(.{ .transfer = transfer }, inventory_revision) orelse {
            game.block_action_error.show(workbench_tool_module.message(.busy), game.engine.time);
            return;
        };
        if (game.control_mode == .player) {
            game.block_interaction.pending = .{ .request_id = request_id };
            game.workbench_tool.pending_player = request_id;
        }
        game.clearBlockFocus();
    }

    fn updatePlayerWorkbenchTool(game: *Game, hit: ?block_targeting.Hit) bool {
        const tool = &game.workbench_tool;
        const interaction = &game.block_interaction;
        if (tool.pending_player != null) return true;
        const target = game.workbenchTarget(hit);
        if (tool.hold) |*hold| {
            if (target == null or !std.meta.eql(target.?, hold.transfer.target) or interaction.inventory_revision != hold.inventory_revision) {
                tool.hold = null;
                return true;
            }
            if (std.math.isFinite(game.engine.frame_delta) and game.engine.frame_delta > 0) hold.elapsed += game.engine.frame_delta;
            if (hold.elapsed >= workbench_tool_module.transfer_seconds) {
                const captured = hold.*;
                tool.hold = null;
                const current = game.previewWorkbenchTransfer(target.?, interaction.inventory) orelse return true;
                if (!std.meta.eql(current, captured.transfer)) {
                    game.block_action_error.show("The workbench contents changed. Try again.", game.engine.time);
                    return true;
                }
                game.submitWorkbenchTransfer(captured.transfer, captured.inventory_revision);
            }
            return true;
        }
        const aim = target orelse return false;
        interaction.holding = null;
        const source = interaction.requested orelse return true;
        interaction.requested = null;
        if (interaction.pending != null or game.world.?.pending_operations.items.len != 0) return true;
        const transfer = game.previewWorkbenchTransfer(aim, interaction.inventory) orelse return true;
        tool.hold = .{ .source = source, .transfer = transfer, .inventory_revision = interaction.inventory_revision };
        return true;
    }

    fn receiveWorkbenchResults(game: *Game) void {
        const client = game.world_client orelse return;
        var results: std.ArrayList(workbench_commands.Result) = .empty;
        defer results.deinit(game.allocator);
        client.takeWorkbenchResults(&results);
        for (results.items) |result| {
            if (!game.commandResultCurrent(result.command)) continue;
            const cache = &game.world.?.workbenches;
            const tool = &game.workbench_tool;
            tool.acknowledgePlayer(result, game.player_id, &game.block_interaction);
            if (tool.pending_dialog) |pending| if (pending.request_id == result.request_id) {
                tool.pending_dialog = null;
                if (pending.active) {
                    if (result.rejection) |reason| {
                        tool.error_message = workbench_tool_module.message(reason);
                    } else if (result.status == .success and pending.close_on_success) {
                        game.closeWorkbench();
                    }
                }
            };
            var changed = false;
            if (result.workbench) |snapshot| changed = cache.acceptResult(snapshot);
            if (result.retired) |identity| {
                changed = cache.retire(identity, result.revision) or changed;
                if (tool.dialog) |target| if (std.meta.eql(target.identity, identity) and cache.record(identity) == null) {
                    game.closeWorkbench();
                };
            }
            if (changed) {
                if (game.player) |*player| player.terrainChanged();
                game.clearBlockFocus();
            }
            if (result.rejection) |reason| game.block_action_error.show(workbench_tool_module.message(reason), game.engine.time);
        }
    }

    fn drawWorkbenchBuffer(title: []const u8, buffer: *const workbench_production.Buffer) void {
        zgui.text("{s} ({d}/{d})", .{ title, buffer.len, workbench_production.buffer_capacity });
        if (buffer.len == 0) zgui.textUnformatted("Empty");
        for (buffer.items(), 0..) |material, index| {
            if (std.mem.indexOfScalar(voxel_chunk_module.BlockType, buffer.items()[0..index], material) != null) continue;
            zgui.text("{d} x {s}", .{ buffer.count(material), workbench_tool_module.materialLabel(material) });
        }
    }

    fn drawWorkbenchRun(game: *Game, snapshot: workbench_stream.Snapshot, wait: ?world_data_service.FoodWait) void {
        const production = &snapshot.record.production;
        if (production.batch) |batch| {
            if (batch.waiting_for_output) {
                zgui.textUnformatted("Waiting for output space");
                const slots_needed = batch.products.len + production.output.len - workbench_production.buffer_capacity;
                zgui.text("Output slots needed   {d}", .{slots_needed});
                return;
            }
            const now = if (game.world_data) |service|
                @import("world_clock.zig").Time{ .milliseconds = service.presentationMilliseconds() }
            else
                game.cargo_clock.sample(game.engine.real_time, game.engine.paused) orelse batch.started;
            const progress = workbench_tool_module.batchProgress(batch, now);
            zgui.text("{s} batch of {s} • {d:.1} s remaining", .{ if (batch.worker == .player) @as([]const u8, "Player") else "NPC", workbench_tool_module.recipeLabel(batch.recipe), progress.remaining });
            zgui.progressBar(.{ .fraction = progress.fraction, .w = -1 });
        } else if (snapshot.record.phase == .enabled and production.recipe != null) {
            if (production.eligibleWorker(true, .unlimited) == null) {
                zgui.textUnformatted("Waiting for ingredients");
            } else if (snapshot.npc_food_available and (wait == null or wait.?.kind != .workbench_batch)) zgui.textUnformatted("Ready for automatic production");
        }
    }

    fn drawWorkbenchUI(game: *Game) void {
        const tool = &game.workbench_tool;
        const target = tool.dialog orelse return;
        const screen = zgui.io.getDisplaySize();
        const scale = zgui.getStyle().font_scale_dpi;
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
        zgui.setNextWindowSize(.{ .w = @min(415 * scale, @max(1, screen[0] - 32 * scale)), .h = 0 });
        _ = zgui.begin("Workbench", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
        defer zgui.end();
        zgui.pushTextWrapPos(zgui.getCursorPosX() + @max(1, zgui.getContentRegionAvail()[0]));
        defer zgui.popTextWrapPos();

        const busy = tool.pending_dialog != null;
        if (game.world.?.workbenches.snapshot(target.identity)) |snapshot| {
            const record = snapshot.record;
            const production = &record.production;
            const enabled = record.phase == .enabled;
            const camera = game.engine.active_scene.?.camera;
            const nearby = workbench_stream.withinReach(game.layout(), record, camera.position);
            zgui.textUnformatted(if (enabled) "Automatic work enabled" else "Automatic work stopped");
            if (production.recipe) |recipe| zgui.text("Current recipe   {s}", .{workbench_tool_module.recipeLabel(recipe)}) else zgui.textUnformatted("No recipe selected");
            const wait = if (enabled and nearby and !busy) wait: {
                const identity = target.identity;
                break :wait game.foodWait(.{ .world_session = identity.world_session, .kind = .workbench, .id = identity.id, .lifetime = identity.id }, true);
            } else null;
            game.drawWorkbenchRun(snapshot, wait);
            if (wait) |details| drawFoodWait(details);
            zgui.separator();
            zgui.text("Direct delivery: {d} m", .{@import("direct_workbench_geometry.zig").reach_metres});
            zgui.text("Warehouse delivery: {d} m", .{@import("supply_geometry.zig").warehouse_reach_metres});
            drawWorkbenchBuffer("Input on the left", &production.input);
            if (production.inbound.len != 0) zgui.text("{d} incoming", .{production.inbound.len});
            drawWorkbenchBuffer("Output on the right", &production.output);
            if (production.outbound_count != 0) zgui.text("{d} outgoing", .{production.outbound_count});
            zgui.separator();

            if (zgui.beginCombo("Recipe", .{ .preview_value = workbench_tool_module.recipeLabel(tool.recipe_choice) })) {
                defer zgui.endCombo();
                for (std.enums.values(workbench_production.RecipeId)) |recipe| {
                    if (zgui.selectable(workbench_tool_module.recipeLabel(recipe), .{ .selected = recipe == tool.recipe_choice })) tool.recipe_choice = recipe;
                }
            }
            const recipe = tool.recipe_choice.recipe();
            for (recipe.inputs) |quantity| zgui.text("Use {d} x {s}", .{ quantity.count, workbench_tool_module.materialLabel(quantity.material) });
            for (recipe.products) |quantity| zgui.text("Make {d} x {s}", .{ quantity.count, workbench_tool_module.materialLabel(quantity.material) });
            zgui.text("NPC {d} s and {d} food • Player {d} s", .{ recipe.durationMilliseconds(.npc) / 1000, recipe.npc_food, recipe.durationMilliseconds(.player) / 1000 });

            zgui.beginDisabled(.{ .disabled = busy or !nearby });
            var recipe_preview = production.*;
            const can_change = recipe_preview.selectRecipe(enabled, tool.recipe_choice) catch false;
            zgui.beginDisabled(.{ .disabled = !can_change });
            if (zgui.button("Apply recipe", .{})) game.submitWorkbenchManagement(.{ .select_recipe = .{ .target = target, .recipe = tool.recipe_choice } });
            zgui.endDisabled();
            if (production.recipe != tool.recipe_choice and !can_change) zgui.textUnformatted("To change recipe, stop the workbench, empty its input and let accepted work finish.");

            if (zgui.button(if (enabled) "Stop automatic work" else "Enable automatic work", .{})) game.submitWorkbenchManagement(if (enabled) .{ .stop = target } else .{ .enable = target });
            const can_work = game.control_mode == .player and workbench_tool_module.workOneBatchAvailable(snapshot);
            zgui.beginDisabled(.{ .disabled = !can_work });
            if (zgui.button("Work one batch", .{})) game.submitWorkbenchManagement(.{ .work_one_batch = target });
            zgui.endDisabled();
            if (game.control_mode == .spectator) {
                zgui.textUnformatted("Switch to player control to work a batch.");
            } else if (!can_work) {
                zgui.textUnformatted("Manual work is available when the batch is ready and NPC food is short.");
            }

            const can_unregister = production.canUnregister(enabled);
            zgui.beginDisabled(.{ .disabled = !can_unregister });
            if (zgui.button("Unregister workbench", .{})) game.submitWorkbenchManagement(.{ .unregister = target });
            zgui.endDisabled();
            if (!can_unregister) zgui.textUnformatted("To unregister, stop the workbench, empty both buffers and let accepted work finish.");
            zgui.endDisabled();
            if (!nearby) zgui.textUnformatted(workbench_tool_module.message(.out_of_reach));
        } else zgui.textUnformatted("Workbench data is unavailable.");
        if (tool.error_message) |message| zgui.textUnformatted(message);
        if (busy) zgui.textUnformatted("Waiting for the world to confirm.");
        if (zgui.button("Close", .{})) game.closeWorkbench();
    }

    fn drawBlueprintUI(game: *Game) ?f32 {
        const screen = zgui.io.getDisplaySize();
        const status = game.blueprint_tool.statusMessage(game.engine.real_time);
        var status_bottom: ?f32 = null;
        if (game.blueprint_tool.mode == .capture or game.blueprint_tool.mode == .preview or status != null) {
            zgui.setNextWindowPos(.{ .x = screen[0] - 16, .y = 16, .pivot_x = 1 });
            _ = zgui.begin("Blueprint status", .{ .flags = .{ .always_auto_resize = true, .no_title_bar = true, .no_collapse = true, .no_saved_settings = true, .no_focus_on_appearing = true, .no_mouse_inputs = true, .no_nav_inputs = true, .no_nav_focus = true } });
            if (game.blueprint_tool.mode == .capture) {
                zgui.textUnformatted("Blueprint capture");
                zgui.textUnformatted(switch (game.blueprint_tool.selection.stage) {
                    .anchor => "Mouse1 / E: select anchor (30 m)",
                    .xy => if (game.engine.active_scene != null and game.blueprint_tool.selection.usesPlacementTarget(game.layout(), game.engine.active_scene.?.camera.position)) "Mouse1 / E: confirm XY (aim next to a block, 30 m)" else "Mouse1 / E: confirm XY extent",
                    .height => "Mouse1 / E: confirm height",
                    .loading => "Loading selected blocks...",
                    .validating => if (game.blueprint_tool.save != null) "Saving..." else "Validating frozen snapshot...",
                    .ready => "Press Enter to create a blueprint.",
                    .naming => "Enter a blueprint name.",
                    .invalid => "Blueprint rejected. Escape: start again",
                });
                if (game.blueprint_tool.selection.target_error) |reason| if (game.blueprint_tool.selection.stage == .xy or game.blueprint_tool.selection.stage == .height) zgui.textUnformatted(blueprint_capture.targetMessage(reason));
                if (game.blueprint_tool.diagnostics) |diagnostics| {
                    const mineral_height_failure = if (diagnostics.failure) |failure| failure.reason == .mineral_height else false;
                    if (mineral_height_failure and diagnostics.actual > 0 and diagnostics.limit > 0) zgui.text("Blueprint mineral height {d} exceeds the limit of {d}.", .{ diagnostics.actual, diagnostics.limit }) else zgui.text("Blueprint rejected: {s}.", .{@tagName(diagnostics.code)});
                    if (diagnostics.failure) |failure| {
                        var buffer: [block_diagnostics.message_capacity]u8 = undefined;
                        if (block_diagnostics.errorMessageForResult(.{ .status = .constraint_violation, .failure = failure }, &buffer)) |message| zgui.textUnformatted(message);
                    }
                }
            } else if (game.blueprint_tool.mode == .preview) {
                zgui.textUnformatted("Blueprint placement");
                zgui.textUnformatted(if (game.blueprint_tool.apply != null) "Checking destination..." else "R: rotate   Mouse1 / E: apply   B / Escape: cancel");
                if (game.blueprint_tool.preview) |preview| if (preview.rejection) |rejection| if (rejection.failure) |failure| {
                    var buffer: [block_diagnostics.message_capacity]u8 = undefined;
                    if (block_diagnostics.errorMessageForResult(.{ .status = .constraint_violation, .failure = failure }, &buffer)) |message| zgui.textUnformatted(message);
                };
            }
            if (game.blueprint_tool.error_message) |message| zgui.textUnformatted(message);
            if (status) |message| zgui.textUnformatted(message);
            status_bottom = zgui.getWindowPos()[1] + zgui.getWindowSize()[1];
            zgui.end();
        }
        if (game.blueprint_tool.chooser_open) {
            zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
            _ = zgui.begin("Choose a blueprint", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
            // Auto-sized windows ignore WindowMinSize; reserve the content width instead.
            const style = zgui.getStyle();
            zgui.dummy(.{ .w = @max(0, 300 * style.font_scale_dpi - 2 * style.window_padding[0]), .h = 0 });
            if (game.world) |*world| {
                var definitions = world.blueprints.definitions.valueIterator();
                while (definitions.next()) |saved| {
                    if (saved.owner != game.player_id) continue;
                    if (blueprintChoiceButton(saved.id, saved.name)) game.selectBlueprint(saved.id);
                }
            }
            if (zgui.button("Cancel", .{})) game.cancelBlueprintChooser();
            zgui.end();
        } else if (game.blueprint_tool.mode == .capture and game.blueprint_tool.selection.stage == .naming) {
            zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
            _ = zgui.begin("Name blueprint", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
            const opening = game.blueprint_tool.name_focus;
            // Wait for the opening key's release so ImGui cannot also submit or
            // deactivate the new field with that same press (including repeats).
            if (opening and !zgui.isKeyDown(.enter) and !zgui.isKeyDown(.keypad_enter)) {
                zgui.setKeyboardFocusHere(0);
                game.blueprint_tool.name_focus = false;
            }
            const enter = zgui.inputText("Name", .{ .buf = &game.blueprint_tool.name, .flags = .{ .enter_returns_true = true } });
            if (zgui.button("Save", .{}) or (enter and !opening)) game.submitBlueprintName();
            zgui.sameLine(.{});
            if (zgui.button("Cancel capture", .{})) game.discardBlueprintDraft();
            zgui.end();
        }
        return status_bottom;
    }

    fn workDialogAwaitsMouseRelease(game: *Game) bool {
        // ImGui may consume the press and release in different frames even
        // when both callbacks ran before this dialog was first drawn.
        if (!game.extraction_mouse_needs_release and !zgui.isMouseDown(.left)) game.work_dialog_mouse_held = false;
        return game.work_dialog_mouse_held;
    }

    fn drawExtractionMenu(game: *Game) void {
        if (!game.extraction_menu_open) return;
        const screen = zgui.io.getDisplaySize();
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
        _ = zgui.begin("Designate work", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
        defer zgui.end();
        zgui.beginDisabled(.{ .disabled = game.workDialogAwaitsMouseRelease() });
        defer zgui.endDisabled();
        if (zgui.button("Quarry", .{})) game.selectExtractionTool(.quarry);
        if (zgui.button("Cut trees", .{})) game.selectExtractionTool(.cut_trees);
    }

    fn drawExtractionUI(game: *Game, blueprint_status_bottom: ?f32, simulation: ?simulation_hud.Placement, held_food_top: ?f32, hide_shortcut: bool) void {
        const draft = &game.extraction_draft;
        const cutting = draft.kind == .cut_trees;
        const pending = if (cutting) game.cut_pending != null else game.extraction_pending != null;
        const creating_cut = if (game.cut_pending) |cut| cut.generation != null else false;
        const status = if (game.engine.real_time < game.extraction_status_until) game.extraction_status else null;
        const creating_quarry = game.extraction_pending != null;
        const hint = !hide_shortcut and blueprint_status_bottom == null and status == null and !creating_cut and !creating_quarry and
            game.world_client != null and game.canOpenWorkTools();
        if (!draft.active() and !creating_quarry and !creating_cut and status == null and !hint) return;

        const screen = zgui.io.getDisplaySize();
        const style = zgui.getStyle();
        const shortcut = "X to designate work   Shift+X to manage nearby orders";
        const wrap_width = @max(1, screen[0] / 2 - 2 * style.window_padding[0]);
        if (hint) zgui.pushFont(null, 14);
        defer if (hint) zgui.popFont();
        if (hint) {
            const margin = 16 * style.font_scale_dpi;
            const text_size = zgui.calcTextSize(shortcut, .{ .wrap_width = wrap_width });
            const width = @max(style.window_min_size[0], text_size[0] + 2 * style.window_padding[0]);
            const height = @max(style.window_min_size[1], text_size[1] + 2 * style.window_padding[1]);
            var bottom = rightHudBottom(screen, width, margin, simulation);
            if (held_food_top) |top| bottom = @min(bottom, top - style.item_spacing[1]);
            if (bottom - height <= screen[1] / 2 + crosshair_radius * style.font_scale_dpi + 2) return;
            zgui.setNextWindowPos(.{ .x = screen[0] - margin, .y = bottom, .pivot_x = 1, .pivot_y = 1 });
            zgui.setNextWindowSize(.{ .w = width, .h = height });
        } else {
            const top = if (blueprint_status_bottom) |bottom| bottom + style.item_spacing[1] else 16;
            zgui.setNextWindowPos(.{ .x = screen[0] - 16, .y = top, .pivot_x = 1 });
        }
        _ = zgui.begin("Extraction zone status", .{ .flags = .{ .always_auto_resize = true, .no_title_bar = true, .no_collapse = true, .no_saved_settings = true, .no_focus_on_appearing = true, .no_mouse_inputs = true, .no_nav_inputs = true, .no_nav_focus = true } });
        if (draft.active()) {
            zgui.textUnformatted(if (cutting) "Cut trees" else "Quarry");
            zgui.textUnformatted(switch (draft.stage) {
                .anchor => if (cutting) "Click the ground or a living tree" else "Mouse1 selects the first corner",
                .footprint => "Aim at the opposite corner and click Mouse1",
                .depth => if (cutting) "Move the mouse up or down. Click to fix the height." else "Mouse up/down adjusts depth. Mouse1 fixes it.",
                .ready => if (cutting) "Enter reviews the cutting order" else "Enter reviews the quarry",
                .confirmation => if (cutting) "Confirm the cutting order" else "Confirm the quarry bounds",
                .inactive => unreachable,
            });
            if (cutting) {
                if (draft.stage != .confirmation) game.drawCutSelectionDetails();
            } else {
                if (draft.bounds) |bounds| zgui.text("{d} × {d} × {d}", .{ bounds.size[0], bounds.size[1], bounds.size[2] });
                if (draft.issue) |issue| zgui.textUnformatted(issue.message());
            }
            zgui.textUnformatted(if (draft.stage == .confirmation) "Esc returns to the box" else "Esc cancels the draft");
        }
        if (creating_quarry) zgui.textUnformatted("Creating extraction zone…");
        if (creating_cut) zgui.textUnformatted("Confirming cutting order…");
        if (status) |message| zgui.textUnformatted(message);
        if (hint) {
            zgui.pushTextWrapPos(style.window_padding[0] + wrap_width);
            defer zgui.popTextWrapPos();
            zgui.textUnformatted(shortcut);
        }
        zgui.end();

        if (draft.stage != .confirmation) return;
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
        _ = zgui.begin(if (cutting) "Review cutting order" else "Confirm quarry", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
        defer zgui.end();
        zgui.beginDisabled(.{ .disabled = game.workDialogAwaitsMouseRelease() });
        defer zgui.endDisabled();
        if (cutting) {
            game.drawCutSelectionDetails();
            const review = game.currentCutReview();
            zgui.beginDisabled(.{ .disabled = pending or review == null or (review.?.eligible orelse 0) == 0 });
            if (zgui.button("Create cutting order", .{})) game.submitCutOrder();
            zgui.endDisabled();
            if (!pending and review != null and (review.?.eligible orelse 0) == 0) {
                zgui.sameLine(.{});
                if (zgui.button("Retry preview", .{})) game.cut_review = null;
            }
        } else {
            zgui.textUnformatted("Every block must yield material a warehouse can store.");
            zgui.textUnformatted("Placement stays blocked throughout the box");
            zgui.textUnformatted("even after resources are exhausted.");
            zgui.textUnformatted("This version has no action to remove an extraction zone.");
            zgui.beginDisabled(.{ .disabled = pending or !draft.canSubmit() });
            if (zgui.button("Create quarry", .{})) game.submitExtractionZone();
            zgui.endDisabled();
        }
        zgui.sameLine(.{});
        if (zgui.button("Back to box", .{})) game.backToExtractionBox();
    }

    fn drawCutSelectionDetails(game: *const Game) void {
        const draft = &game.extraction_draft;
        if (draft.bounds) |bounds| {
            zgui.text("{d} × {d} × {d}   Z {d}–{d}", .{ bounds.size[0], bounds.size[1], bounds.size[2], bounds.min[2], bounds.min[2] + bounds.size[2] - 1 });
            const anchor = draft.anchor.?;
            const selection: tree_cut_orders.Selection = .{ .bounds = bounds, .first = .{ anchor[0], anchor[1] } };
            zgui.text("Worker limit   {d}", .{selection.workerLimit()});
        }
        if (draft.issue) |issue| {
            zgui.textUnformatted(if (issue == .no_anchor) "Aim at the ground or a living tree." else issue.message());
        } else if (game.currentCutReview()) |review| {
            if (review.eligible) |count| zgui.text("Eligible adult trees   {d}", .{count}) else zgui.textUnformatted(cutOrderStatusMessage(review.status));
        } else if (draft.cutSelection() != null) {
            zgui.textUnformatted("Counting eligible adult trees…");
        }
    }

    fn drawWorkManagement(game: *Game) void {
        if (!game.work_management_open) return;
        const screen = zgui.io.getDisplaySize();
        const scale = zgui.getStyle().font_scale_dpi;
        zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
        zgui.setNextWindowSize(.{ .w = @min(520 * scale, @max(1, screen[0] - 24 * scale)), .h = @min(420 * scale, @max(1, screen[1] - 24 * scale)) });
        _ = zgui.begin("Nearby work orders", .{ .flags = .{ .no_collapse = true, .no_saved_settings = true } });
        defer zgui.end();
        zgui.beginDisabled(.{ .disabled = game.workDialogAwaitsMouseRelease() });
        defer zgui.endDisabled();
        zgui.pushTextWrapPos(zgui.getCursorPosX() + @max(1, zgui.getContentRegionAvail()[0]));
        defer zgui.popTextWrapPos();
        zgui.textWrapped("Discovered quarries and cutting orders within 30 m of their bounds.", .{});
        zgui.textWrapped("Stop prevents new work. Accepted work finishes.", .{});
        if (zgui.button("Close (Esc / Shift+X)", .{})) game.closeWorkManagement();
        if (game.engine.real_time < game.extraction_status_until) if (game.extraction_status) |status| zgui.textWrapped("{s}", .{status});
        if (game.quarry_mode_pending != null or game.cut_pending != null) zgui.textUnformatted("Waiting for authority…");
        var records: std.ArrayList(extraction_stream.Record) = .empty;
        defer records.deinit(game.allocator);
        game.nearbyQuarries(&records) catch {
            zgui.textUnformatted("Could not read nearby quarry data. Try again.");
            return;
        };
        if (records.items.len > 0) zgui.textWrapped("Quarry claims stay reserved. Manual mining remains available.", .{});
        for (records.items) |record| {
            zgui.separator();
            zgui.text("Quarry #{d}: {s}", .{ record.id, if (record.enabled) @as([]const u8, "Enabled") else "Stopped" });
            const visible = zgui.isItemVisible();
            zgui.text("At {d}, {d}, {d}; size {d} x {d} x {d}", .{ record.bounds.min[0], record.bounds.min[1], record.bounds.min[2], record.bounds.size[0], record.bounds.size[1], record.bounds.size[2] });
            if (record.enabled and (game.quarry_mode_pending == null or game.quarry_mode_pending.?.id != record.id)) {
                const session = game.construction_cache.world_session;
                if (game.foodWait(.{ .world_session = session, .kind = .quarry, .id = record.id, .lifetime = record.id }, visible or zgui.isItemVisible())) |wait| drawFoodWait(wait);
            }
            game.drawQuarryModeButton(record);
        }
        const scene = game.engine.active_scene orelse return;
        var cuts: std.ArrayList(regional_job_client.Entry) = .empty;
        defer cuts.deinit(game.allocator);
        var entries = game.regional_jobs.jobs.valueIterator();
        while (entries.next()) |entry| {
            const order = entry.activeCutOrder() orelse continue;
            if (extraction_zone.withinManagementReach(game.layout(), order.bounds, scene.camera.position)) cuts.append(game.allocator, entry.*) catch {
                zgui.textUnformatted("Could not read nearby cutting orders. Try again.");
                return;
            };
        }
        std.mem.sort(regional_job_client.Entry, cuts.items, {}, struct {
            fn less(_: void, a: regional_job_client.Entry, b: regional_job_client.Entry) bool {
                return a.record.identity.id < b.record.identity.id;
            }
        }.less);
        for (cuts.items) |entry| game.drawCutManagementRow(entry.record.identity, entry.record.work.cut_order);
        if (records.items.len == 0 and cuts.items.len == 0) zgui.textUnformatted("No nearby work orders discovered.");
    }

    fn drawQuarryModeButton(game: *Game, record: extraction_stream.Record) void {
        var label_buffer: [80]u8 = undefined;
        const label = std.mem.printSentinel(&label_buffer, "{s} automatic work##quarry-{d}", .{ if (record.enabled) @as([]const u8, "Stop") else "Enable", record.id }, 0) catch unreachable;
        zgui.beginDisabled(.{ .disabled = game.quarry_mode_pending != null });
        if (zgui.button(label, .{})) game.submitQuarryMode(record.id, !record.enabled);
        zgui.endDisabled();
    }

    fn drawCutManagementRow(game: *Game, identity: regional_job_client.stream.Identity, order: regional_job_client.stream.CutOrder) void {
        zgui.separator();
        zgui.text("Cutting order #{d}: {s}", .{ identity.id, if (order.stopped) @as([]const u8, "Stopped") else "Enabled" });
        const bounds = order.bounds;
        zgui.text("At {d}, {d}, {d}   {d} × {d} × {d}", .{ bounds.min[0], bounds.min[1], bounds.min[2], bounds.size[0], bounds.size[1], bounds.size[2] });
        zgui.text("Trees remaining   {d}", .{order.remaining});
        zgui.text("Working lumberjacks   {d} / {d}", .{ order.working, order.limit });
        if (order.waiting_for_food != 0) zgui.text("Waiting for food   {d} {s}", .{ order.waiting_for_food, if (order.waiting_for_food == 1) @as([]const u8, "tree") else "trees" });
        var id_buffer: [24]u8 = undefined;
        zgui.pushStrId(std.fmt.bufPrint(&id_buffer, "{d}", .{identity.id}) catch unreachable);
        defer zgui.popId();
        zgui.beginDisabled(.{ .disabled = game.cut_pending != null });
        defer zgui.endDisabled();
        if (zgui.button(if (order.stopped) "Enable cuts" else "Stop cuts", .{})) game.submitCutManagement(identity, if (order.stopped) .enable else .stop);
        zgui.sameLine(.{});
        if (zgui.button("Cancel order", .{})) game.submitCutManagement(identity, .cancel);
    }

    fn appendSiteFrames(game: *Game, camera: *const Camera, capacity: usize) !void {
        const sites = &game.world.?.blueprints;
        if (sites.chunks.count() == 0) return;
        var visible_frames: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer visible_frames.deinit(game.allocator);
        // Frames can extend beyond a chunk. Include every loaded footprint chunk in range.
        const side: usize = @intCast(2 * game.render_radius + 1);
        // The iterator scans every bucket, including empty buckets retained after eviction.
        if (sites.chunks.capacity() < side * side * side) {
            var it = sites.chunks.iterator();
            while (it.next()) |entry| {
                const id = entry.key_ptr.*;
                if (!game.loaded_chunk_ids.contains(id) or getChunkDistance(game.layout(), id, camera.chunk) > game.render_radius) continue;
                try game.appendChunkSiteFrames(camera, capacity, entry.value_ptr.instances.items, &visible_frames);
            }
        } else {
            for (0..side) |z| for (0..side) |y| for (0..side) |x| {
                const offset = ChunkCoords{ @intCast(x), @intCast(y), @intCast(z) } - @as(ChunkCoords, @splat(game.render_radius));
                const coords = game.layout().normalizeChunkCoords(camera.chunk +| offset) orelse continue;
                const id = game.layout().encodeChunkCoords(coords);
                if (game.loaded_chunk_ids.contains(id)) try game.appendChunkSiteFrames(camera, capacity, sites.chunkInstances(id), &visible_frames);
            };
        }
    }

    fn appendChunkSiteFrames(game: *Game, camera: *const Camera, capacity: usize, instance_ids: []const u64, visible_frames: *std.AutoHashMapUnmanaged(u64, void)) !void {
        const sites = &game.world.?.blueprints;
        for (instance_ids) |id| {
            const instance = sites.instances.get(id) orelse continue;
            if (!instance.active or (try visible_frames.getOrPut(game.allocator, id)).found_existing) continue;
            const saved = sites.definitions.get(instance.definition_id) orelse continue;
            if (game.blueprint_render_instances.items.len + blueprint_renderer.frame_instance_count > capacity) return error.MiniatureCapacityExceeded;
            try blueprint_renderer.appendFrame(&game.blueprint_render_instances, game.allocator, camera, .{ instance.origin[0], instance.origin[1], instance.origin[2] }, blueprint.rotatedSize(saved.definition.size, instance.rotation));
        }
    }

    fn buildCargoRenderInstances(game: *Game) void {
        const list = &game.cargo_render_instances;
        list.clearRetainingCapacity();
        game.food_render_instances.clearRetainingCapacity();
        game.flying_food_instances = 0;
        const scene = game.engine.active_scene orelse return;
        if (game.world == null) return;
        if (game.regional_jobs.time_reference) |reference| game.cargo_clock.accept(reference, game.engine.real_time, game.engine.paused);
        const time = game.cargo_clock.sample(game.engine.real_time, game.engine.paused) orelse return;
        const frustum = @import("engine").frustum.Frustum.init(scene.camera.clip_from_world_chunked);
        // Aggregate cache entries already deduplicate overlapping subscriptions.
        // Iterate only that locally observed set; the authority owns all routes.
        var jobs = game.regional_jobs.jobs.valueIterator();
        while (jobs.next()) |entry| {
            const center = cargo_presentation.positionAt(entry.record, game.layout().size_in_blocks, time) orelse continue;
            if (entry.record.work == .food_haul) {
                const crate = entry.record.foodAt(time) orelse continue;
                const instance = cargo_renderer.foodContainerInstance(scene.camera, center, .food_crate, food_presentation.fillLevel(crate.units));
                if (!cargo_renderer.foodContainerVisible(&frustum, instance)) continue;
                game.food_render_instances.append(game.allocator, instance) catch {
                    game.cargoRenderLimit();
                    continue;
                };
                game.flying_food_instances += 1;
                continue;
            }
            const instance = cargo_renderer.cubeInstance(scene.camera, center, entry.record.material);
            if (!cargo_renderer.visibleInFrustum(&frustum, instance)) continue;
            list.append(game.allocator, instance) catch {
                list.clearRetainingCapacity();
                game.cargoRenderLimit();
                return;
            };
        }
    }

    fn cargoRenderLimit(game: *Game) void {
        if (game.cargo_render_warning) return;
        game.cargo_render_warning = true;
        std.debug.print("Could not allocate the visible cargo cube batch.\n", .{});
    }

    fn buildFoodRenderInstances(game: *Game, scene: *Scene, now: food.Tick) !void {
        const list = &game.food_render_instances;
        list.shrinkRetainingCapacity(game.flying_food_instances);
        const gatherer_time = game.gathererTime();
        const view = @import("engine").chunk_visibility.View.init(scene.layout, scene.camera.chunk, scene.camera.clip_from_world_chunked);
        const frustum = @import("engine").frustum.Frustum.init(scene.camera.clip_from_world_chunked);
        const grid = scene.voxel_grid;
        for (grid.visibleChunks(&view)) |slot| {
            const chunk = &grid.chunks.items[slot];
            const chunk_id = scene.layout.encodeChunkCoords(chunk.chunk_origin);
            for (chunk.food_containers.items) |container| {
                var draw = container;
                if (draw.material == .basket and chunk.layer == .terrain) if (game.world) |*world| {
                    const local: [3]u5 = .{ @intCast(draw.coords[0]), @intCast(draw.coords[1]), @intCast(draw.coords[2]) };
                    if (world.gatherers.at(chunk_id, local)) |snapshot| {
                        const stock = snapshot.project(gatherer_time).units;
                        draw.units = @intCast(stock.count());
                    }
                };
                const fill = food_presentation.placedFill(draw, now) orelse continue;
                var center: [3]f64 = undefined;
                inline for (0..3) |axis| {
                    const origin: f64 = @floatFromInt(chunk.chunk_origin[axis]);
                    const local: f64 = @floatFromInt(draw.coords[axis]);
                    center[axis] = origin * consts.CHUNK_SIZE + local + 0.5;
                }
                const instance = cargo_renderer.foodContainerInstance(scene.camera, center, draw.material, fill);
                if (cargo_renderer.foodContainerVisible(&frustum, instance)) try list.append(game.allocator, instance);
            }
        }
    }

    fn drawFoodContainers(game: *Game, scene: *Scene, pass: wgpu.RenderPassEncoder) !void {
        const renderer = if (game.food_container_renderer) |*renderer| renderer else return;
        try game.buildFoodRenderInstances(scene, game.foodTick());
        try renderer.drawWithDisplay(game.engine.gctx, pass, game.engine.bind_group_minecraft_texture.wgpu_bind_group, scene.camera, game.food_render_instances.items, game.engine.displaySettings());
    }

    fn foodCoverageShape(game: *Game) ?food_coverage.Shape {
        if (game.overlay != .none or game.exit_requested) return null;
        const world = if (game.world) |*world| world else return null;
        const scene = game.engine.active_scene orelse return null;
        const size = world.layout.size_in_blocks;
        const supply: food_coverage.Shape = if (game.gatherer_dialog) |dialog| shape: {
            const cell = dialog.target.aim_cell;
            if (game.gathererSnapshot(dialog.target) == null or world.physicalBlock(cell) != .basket or !block_targeting.withinReach(world.layout, scene.camera.position, cell)) return null;
            break :shape .point(cell);
        } else if (game.warehouse_tool.dialog) |dialog| shape: {
            if (dialog != .management) return null;
            const identity = dialog.management;
            const record = world.warehouses.record(identity) orelse return null;
            if (record.material != .food_crate) return null;
            const order = &world.warehouses.objects.getPtr(identity).?.derived_layout;
            if (!game.warehouseWithinReach(record.geometry, order, record.packedStock(), record.active)) return null;
            break :shape .warehouse(size, record.geometry);
        } else return null;
        return supply.expanded(size, food_coverage.radius);
    }

    fn buildBlueprintRenderInstances(game: *Game) void {
        game.blueprint_selection_frame_start = null;
        game.food_coverage_frame = null;
        game.confirmed_work_frames = null;
        game.blueprint_render_preview = null;
        const list = &game.blueprint_render_instances;
        list.clearRetainingCapacity();
        const scene = game.engine.active_scene orelse return;
        const world = if (game.world) |*world| world else return;
        defer game.appendWorldIndicators(scene.camera);
        game.blueprint_visible_chunks.clearRetainingCapacity();
        game.blueprint_visible_miniatures = 0;
        if (game.blueprint_renderer) |*renderer| {
            const visible = renderer.visibleMiniatures(scene.camera) catch return game.blueprintRenderLimit();
            for (visible) |id| {
                if (!game.loaded_chunk_ids.contains(id) or getChunkDistance(game.layout(), id, scene.camera.chunk) > game.render_radius) continue;
                game.blueprint_visible_chunks.append(game.allocator, id) catch return game.blueprintRenderLimit();
                game.blueprint_visible_miniatures += renderer.miniatureChunkCount(id);
            }
        }
        const extraction = &game.extraction_draft;
        const anchor_frame: ?extraction_zone.Bounds = if (extraction.target) |target| .{ .min = target, .size = .{ 1, 1, 1 } } else null;
        const draft_frame = if (extraction.active()) extraction.bounds orelse anchor_frame else null;
        const reserve_draft = if (draft_frame != null or game.blueprint_tool.mode == .capture) blueprint_renderer.frame_instance_count else 0;
        const total_capacity: usize = blueprint_renderer.capacity;
        const dynamic_capacity = @max(reserve_draft, total_capacity -| game.blueprint_visible_miniatures);
        game.appendSiteFrames(scene.camera, dynamic_capacity -| reserve_draft) catch game.blueprintRenderLimit();
        if (draft_frame) |frame| {
            if (list.items.len + blueprint_renderer.frame_instance_count > dynamic_capacity) return game.showExtractionStatus("The extraction frame exceeds the rendering budget.");
            blueprint_renderer.appendStyledFrame(list, game.allocator, scene.camera, .{ frame.min[0], frame.min[1], frame.min[2] }, frame.size, .draft) catch return game.showExtractionStatus("Could not draw the extraction frame.");
            game.blueprint_selection_frame_start = @intCast(list.items.len - blueprint_renderer.frame_instance_count);
        }
        if (game.blueprint_tool.mode == .capture) {
            if (game.blueprint_tool.selection.stage == .anchor) {
                if (game.blueprintAnchorTarget()) |target| {
                    if (list.items.len + 12 > dynamic_capacity) return game.blueprintRenderLimit();
                    blueprint_renderer.appendFrame(list, game.allocator, scene.camera, .{ target[0], target[1], target[2] }, .{ 1, 1, 1 }) catch return game.blueprintRenderLimit();
                    game.blueprint_selection_frame_start = @intCast(list.items.len - blueprint_renderer.frame_instance_count);
                }
            } else if (game.blueprint_tool.selection.bounds) |box| {
                if (list.items.len + 12 > dynamic_capacity) return game.blueprintRenderLimit();
                blueprint_renderer.appendFrame(list, game.allocator, scene.camera, box.min, box.size()) catch return game.blueprintRenderLimit();
                game.blueprint_selection_frame_start = @intCast(list.items.len - blueprint_renderer.frame_instance_count);
                if (game.blueprint_tool.diagnostics) |diagnostics| for (diagnostics.highlightedCells()) |local| {
                    if (list.items.len >= dynamic_capacity) return game.blueprintRenderLimit();
                    const cell = box.min + blueprint_capture.Cell{ local[0], local[1], local[2] };
                    list.append(game.allocator, blueprint_renderer.blockInstance(scene.camera, cell, .dirt, false, true)) catch return game.blueprintRenderLimit();
                };
            }
        }
        if (game.blueprint_tool.mode == .preview) if (game.blueprint_tool.preview) |preview| {
            const saved = world.blueprints.definitions.get(preview.definition_id) orelse return;
            if (preview.origin) |origin| {
                // The cached draw shares the existing total visible-instance budget.
                if (list.items.len + blueprint_renderer.frame_instance_count + saved.definition.target_count > dynamic_capacity) return game.blueprintRenderLimit();
                blueprint_renderer.appendFrame(list, game.allocator, scene.camera, .{ origin[0], origin[1], origin[2] }, blueprint.rotatedSize(saved.definition.size, preview.rotation)) catch return game.blueprintRenderLimit();
            }
            if (preview.rejection) |rejection| if (rejection.cell) |cell| {
                if (list.items.len + saved.definition.target_count >= dynamic_capacity) return game.blueprintRenderLimit();
                var marker = blueprint_renderer.blockInstance(scene.camera, .{ cell[0], cell[1], cell[2] }, .dirt, false, true);
                // Extend past the preview and existing block faces so their
                // later equal-depth draw cannot hide the diagnostic.
                inline for (0..3) |axis| {
                    marker.position[axis] -= 0.01;
                    marker.scale[axis] += 0.02;
                }
                list.append(game.allocator, marker) catch return game.blueprintRenderLimit();
            };
            // Borrow immutable source data only until this frame's renderer upload.
            // Missing targeting hides the draw without invalidating its GPU cache.
            game.blueprint_render_preview = .{
                .definition_id = saved.id,
                .generation = preview.generation,
                .size = saved.definition.size,
                .cells = saved.definition.cells,
                .target_count = saved.definition.target_count,
                .origin = preview.origin,
                .rotation = preview.rotation,
            };
        };
    }

    fn appendWorldIndicators(game: *Game, camera: *const Camera) void {
        const list = &game.blueprint_render_instances;
        const total_capacity: usize = blueprint_renderer.capacity;
        const coverage = game.foodCoverageShape();
        const preview_count = if (game.blueprint_render_preview) |preview| if (preview.origin != null) preview.target_count else 0 else 0;
        const coverage_reserve = if (coverage != null) blueprint_renderer.coverage_frame_max_instances else 0;
        defer if (game.blueprint_renderer) |*renderer| {
            const miniature_capacity = total_capacity -| list.items.len -| preview_count;
            if (game.blueprint_visible_miniatures > miniature_capacity) {
                const retained = renderer.fitMiniatureChunks(game.blueprint_visible_chunks.items, miniature_capacity);
                game.blueprint_visible_chunks.shrinkRetainingCapacity(retained.len);
                game.blueprintRenderLimit();
            }
        };
        // Preserve the draft and visible work indicators under miniature pressure.
        // The miniature draw uses only the capacity left after these batches.
        game.appendConfirmedWork(camera, total_capacity -| preview_count -| coverage_reserve) catch game.blueprintRenderLimit();
        if (coverage) |shape| {
            if (list.items.len + preview_count + blueprint_renderer.coverage_frame_max_instances > total_capacity) return game.blueprintRenderLimit();
            game.food_coverage_frame = blueprint_renderer.appendCoverageFrame(list, game.allocator, camera, shape.min, shape.max) catch return game.blueprintRenderLimit();
        }
    }
    fn appendConfirmedWork(game: *Game, camera: *const Camera, capacity: usize) !void {
        const list = &game.blueprint_render_instances;
        const start: u32 = @intCast(list.items.len);
        const frustum = @import("engine").frustum.Frustum.init(camera.clip_from_world_chunked);
        const range: f32 = @floatFromInt((game.render_radius + 1) * @import("engine").chunk_utils.CHUNK_SIZE);
        {
            defer if (list.items.len > start) {
                game.confirmed_work_frames = .{ .start = start, .count = @as(u32, @intCast(list.items.len)) - start };
            };
            const seen = &game.visible_quarry_frames;
            seen.clearRetainingCapacity();
            var chunks = game.world.?.extraction_claims.valueIterator();
            while (chunks.next()) |records| for (records.*) |quarry| {
                if (list.items.len + blueprint_renderer.frame_instance_count > capacity) return error.FrameCapacityExceeded;
                if (seen.contains(quarry.id)) continue;
                const min = quarry.bounds.min;
                if (!blueprint_renderer.frameVisible(camera, &frustum, .{ min[0], min[1], min[2] }, quarry.bounds.size, range)) continue;
                try seen.put(game.allocator, quarry.id, {});
                try blueprint_renderer.appendStyledFrame(list, game.allocator, camera, .{ min[0], min[1], min[2] }, quarry.bounds.size, if (quarry.enabled) .yellow else .gray);
            };
            var jobs = game.regional_jobs.jobs.valueIterator();
            while (jobs.next()) |entry| {
                const order = entry.activeCutOrder() orelse continue;
                if (list.items.len + blueprint_renderer.frame_instance_count > capacity) return error.FrameCapacityExceeded;
                const min = order.bounds.min;
                if (!blueprint_renderer.frameVisible(camera, &frustum, .{ min[0], min[1], min[2] }, order.bounds.size, range)) continue;
                try blueprint_renderer.appendStyledFrame(list, game.allocator, camera, .{ min[0], min[1], min[2] }, order.bounds.size, if (order.stopped) .gray else .green);
            }
        }
        const time = game.cargo_clock.sample(game.engine.real_time, game.engine.paused) orelse return;
        var jobs = game.regional_jobs.jobs.valueIterator();
        while (jobs.next()) |entry| {
            if (entry.record.work != .lumberjack or entry.record.terminal()) continue;
            if (list.items.len + blueprint_renderer.lumberjack_max_instances > capacity) return error.FrameCapacityExceeded;
            const worker = entry.record.work.lumberjack;
            try blueprint_renderer.appendLumberjack(list, game.allocator, camera, &frustum, .{ worker.root[0], worker.root[1], worker.root[2] }, worker.progressAt(time), range);
        }
    }

    fn blueprintRenderLimit(game: *Game) void {
        game.blueprint_tool.error_message = "Visible blueprints exceed the rendering resource budget; some previews are unavailable.";
    }

    fn setOverlay(game: *Game, overlay: Overlay) void {
        if (game.exit_requested or overlay == game.overlay) return;
        if ((game.blueprint_tool.chooser_open or game.blueprint_tool.mode != .none or game.extraction_draft.active() or game.extraction_menu_open or game.work_management_open) and overlay != .none) return;
        if (game.overlay == .world_map and game.map_teleport != null) return;
        if (game.overlay == .world_map) game.cancelMapTeleport();
        if (overlay != .none) game.hand_craft_open = false;
        game.overlay = overlay;
        game.engine.setPaused(overlay == .menu and game.menu_pauses_game);
        game.updateGameplayInputBlock();
    }

    fn cancelMapTeleport(game: *Game) void {
        // Abandoned reads can finish after shutdown or a timeout. Request IDs
        // keep their late replies from being applied to a new teleport.
        game.map_teleport = null;
        game.map_teleport_error = null;
    }

    fn mapView(game: *const Game, scene: *const Scene) world_map.View {
        return .{
            .player = if (game.player) |player| .{ .position = player.position, .yaw = player.yaw } else null,
            .spectator = if (game.control_mode == .spectator) .{
                .position = scene.camera.position,
                .yaw = scene.spectator_camera.yaw,
            } else null,
            .teleport_pending = game.map_teleport != null,
            .teleport_status = game.map_teleport_error orelse if (game.map_teleport != null) "Finding a safe surface..." else null,
        };
    }

    fn handleMapAction(game: *Game, action: world_map.Action) void {
        if (game.overlay != .world_map or game.exit_requested) return;
        if (action.close) {
            game.setOverlay(.none);
            return;
        }
        // Keep the map locked to one active teleport destination at a time.
        if (game.map_teleport != null) return;
        if (comptime !world_map.debug_teleport_enabled) return;
        const xy = action.teleport_xy orelse return;
        for (xy) |coordinate| if (!std.math.isFinite(coordinate)) return;
        const scene = game.engine.active_scene orelse return;
        const size = scene.layout.size_in_blocks;
        const width: f64 = @floatFromInt(size[0]);
        const height: f64 = @floatFromInt(size[1]);
        if (xy[0] < -width / 2 or xy[0] >= width / 2 or xy[1] < -height / 2 or xy[1] >= height / 2) return;
        game.map_teleport_error = null;
        if (game.control_mode == .spectator) {
            const service = game.world_data orelse return;
            const environment = service.preparedGenerator().columnEnvironmentAt(@intFromFloat(@floor(xy[0] + width / 2)), @intFromFloat(@floor(xy[1] + height / 2)));
            const surface = @max(environment.terrain_height, if (environment.water_present) environment.sea_level else 0);
            const z = @as(f64, @floatFromInt(surface)) - @as(f64, @floatFromInt(scene.layout.origin_chunk[2])) * consts.CHUNK_SIZE + 4;
            scene.camera.updatePosition(.{ xy[0], xy[1], z });
            game.resetAfterMapTeleport();
        } else {
            if (game.player == null or game.world_client == null) return;
            game.map_teleport = .{ .xy = xy, .deadline = game.engine.real_time + map_teleport_timeout_seconds };
        }
    }

    fn updateMapTeleport(game: *Game) void {
        if (comptime !world_map.debug_teleport_enabled) return;
        const pending = game.map_teleport orelse return;
        if (game.engine.real_time >= pending.deadline) {
            game.map_teleport = null;
            game.map_teleport_error = "Teleport timed out; try again";
            return;
        }
        const client = game.world_client orelse return;
        if (pending.request_id == null) {
            // Submitted edits can still be delayed by persistence capture. Wait
            // for acknowledgments so the lookup sees their final terrain state.
            if (game.world.?.pending_operations.items.len != 0) {
                // A failed dependency can retain an edit without acknowledging
                // it. Release the map controls without dropping that edit.
                if (game.world_data) |service| if (service.persistenceStatus().phase == .failed) {
                    game.map_teleport = null;
                    game.map_teleport_error = "Teleport unavailable while terrain edits are blocked";
                };
                return;
            }
            const player = if (game.player) |*player| player else return;
            game.map_teleport.?.request_id = client.requestStandingSpace(.{
                .preferred_xy = pending.xy,
                .clearance_size = .{ player.body.half_width * 2, player.body.half_width * 2, player.body.height },
                .support_size = .{ player.body.half_width * 2, player.body.half_width * 2 },
            });
            return;
        }
        const response = client.pollStandingSpace(pending.request_id.?) orelse return;
        game.map_teleport = null;
        if (game.overlay != .world_map or game.exit_requested or game.control_mode != .player) return;
        const position = response.result catch |err| {
            game.map_teleport_error = switch (err) {
                error.NoSpace, error.NoSurface => "No safe surface at this point",
                else => "Teleport unavailable; try another point",
            };
            std.log.warn("map teleport: {s}", .{@errorName(err)});
            return;
        };
        const player = if (game.player) |*player| player else return;
        player.teleport(position);
        player.applyCamera(game.engine.active_scene.?.camera);
        game.resetAfterMapTeleport();
    }

    fn resetAfterMapTeleport(game: *Game) void {
        game.block_interaction.loseFocus();
        game.tool_commands.clearRetainingCapacity();
        game.jump_requested = false;
        game.clearBlockFocus();
        game.held_motion.reset();
        game.last_missing_collision = null;
        game.recovery_warning = false;
        game.setOverlay(.none);
    }

    fn handleMenuAction(game: *Game, action: menu.Action) void {
        if (game.overlay != .menu) return;
        switch (action) {
            .resume_game => game.setOverlay(.none),
            .exit_game => game.engine.requestExit(),
        }
    }

    fn heldMaterial(game: *const Game) ?voxel_chunk_module.BlockType {
        return game.heldMaterialAt(game.foodTick());
    }

    fn heldMaterialAt(game: *const Game, now: food.Tick) ?voxel_chunk_module.BlockType {
        if (game.control_mode == .player) {
            if (game.heldFood(now) != null) return .food_crate;
            const material = game.block_interaction.inventory orelse return null;
            if (material == .food_crate) return null;
            return material;
        }
        return if (game.block_mode == .putting) game.selected_material else null;
    }

    fn foodTick(game: *const Game) food.Tick {
        const time: food.Time = if (game.world_data) |service|
            .{ .milliseconds = service.presentationMilliseconds() }
        else if (game.hand_craft_state) |state| state.time else .{};
        return .at(time);
    }

    fn heldFood(game: *const Game, now: food.Tick) ?food.CrateState {
        if (game.control_mode != .player) return null;
        if (game.warehouse_tool.pending_player) |request| if (game.world) |*world| {
            if (world.warehouses.predictedFoodHand(request, game.block_interaction.inventory_revision)) |prediction| {
                return (prediction.item orelse return null).project(now);
            }
        };
        if (game.block_interaction.inventory != .food_crate) return null;
        const crate = game.block_interaction.crate orelse return null;
        return crate.project(now);
    }

    fn blockMode(game: *const Game) block_targeting.Mode {
        if (game.control_mode == .spectator) return game.block_mode;
        return if (game.block_interaction.inventory == null) .removing else .putting;
    }

    fn updateHeldMotion(game: *Game) void {
        const scene = game.engine.active_scene orelse return;
        const input = game.engine.input_controller;
        const spectator = game.control_mode == .spectator;
        const player = if (game.player) |*player| player else null;
        game.held_motion.update(.{
            .position = scene.camera.position,
            .view_from_world = scene.camera.view_from_camera,
            .look_angles = if (spectator) .{ scene.spectator_camera.yaw, scene.spectator_camera.pitch } else if (player) |p| .{ p.yaw, p.pitch } else .{ 0, 0 },
            .grounded = !spectator and if (player) |p| p.grounded else false,
            .gait_enabled = spectator or if (player) |p| p.grounded and p.climb == null else false,
            .active = input.focused and !input.focus_changed and !game.engine.gameplay_input_blocked and !game.exit_requested,
        }, game.engine.frame_delta);
    }

    fn layout(game: *const Game) *const WorldLayout {
        return game.world.?.layout;
    }

    pub fn init(allocator: std.mem.Allocator) !*Game {
        const game = try allocator.create(Game);
        game.* = .{
            .allocator = allocator,
            .engine = undefined,
        };
        return game;
    }

    fn stopWorkers(game: *Game) void {
        game.blueprint_tool.stopCapture(game.allocator);
        if (game.world_data) |world_data| {
            world_data.setClockPaused(true);
            // Setup can fail before both world and client have been initialized.
            if (game.world != null and game.world_client != null) game.flushBlockOperations();
            // The floor callback borrows the service's immutable prepared generator.
            if (game.world) |*world| world.immutable_floor = null;
            world_data.destroy();
        }
        game.world_data = null;
        game.world_client = null;
        game.hand_craft_open = false;
        game.hand_craft_state = null;
        game.hand_craft_pending = null;
        game.gatherer_dialog = null;
        game.gatherer_pending_take = null;
        game.construction_inspection = null;
        game.food_wait_views = @splat(null);
        game.food_wait_poll_until = 0;
    }

    fn startWorldClock(game: *Game) void {
        if (game.world_clock_ready or game.world_data == null) return;
        game.world_clock_ready = true;
        onPauseChanged(game.engine, game);
    }

    pub fn deinit(game: *Game) void {
        game.stopWorkers();
        game.map_state.deinit(game.engine.gctx);
        game.tool_commands.deinit(game.allocator);
        game.blueprint_tool.deinit(game.allocator);
        game.extraction_results.deinit(game.allocator);
        game.cut_results.deinit(game.allocator);
        game.hand_craft_results.deinit(game.allocator);
        game.blueprint_render_instances.deinit(game.allocator);
        game.visible_quarry_frames.deinit(game.allocator);
        game.deinitMiniatureState();
        if (game.blueprint_renderer) |renderer| renderer.deinit(game.engine.gctx);
        if (game.cargo_renderer) |renderer| renderer.deinit(game.engine.gctx);
        if (game.food_container_renderer) |renderer| renderer.deinit(game.engine.gctx);
        if (game.player) |*player| player.deinit();
        game.chunk_subscriptions.deinit(game.allocator);
        game.block_snapshot_tokens.deinit(game.allocator);
        for (game.chunk_packages.items) |*package| package.deinit(game.allocator);
        game.chunk_packages.deinit(game.allocator);
        game.chunk_modes.deinit(game.allocator);
        game.surface_versions.deinit(game.allocator);
        game.boundary_snapshots.deinit(game.allocator);
        game.pinned_chunks.deinit(game.allocator);
        game.loaded_chunk_ids.deinit(game.allocator);
        game.dirty_chunk_ids.deinit(game.allocator);

        game.saved_game_objects.deinit(game.allocator);
        game.saved_game_object_groups.deinit(game.allocator);
        if (game.world) |*world| {
            world.deinit();
        }
        if (game.held_block_renderer) |renderer| renderer.deinit(game.engine.gctx);
        if (game.empty_hands_renderer) |renderer| renderer.deinit(game.engine.gctx);
        if (game.player_skin) |skin| skin.deinit(game.engine.gctx);
        game.engine.deinit();
        game.allocator.destroy(game);
    }

    pub fn updateWorld(game: *Game) void {
        if (game.world == null) {
            return;
        }
        defer game.buildBlueprintRenderInstances();
        defer game.buildCargoRenderInstances();
        defer game.retireConstructionSources();

        if (game.world.?.warehouses.advanceFoodTick(game.foodTick())) {
            if (game.player) |*player| player.terrainChanged();
        }
        game.flushBlockOperations();
        game.updateMapTeleport();
        game.updateChunksAroundCamera(false);
        const has_new_chunks = game.receiveChunks();
        game.flushRegionalJobResyncs();
        game.flushConstructionRequests();
        game.receiveWarehouseResults();
        game.receiveWorkbenchResults();
        game.receiveGathererResults();
        game.updateGathererDialog();
        if (game.warehouse_tool.dialog) |dialog| if (dialog == .management) {
            const entry = game.world.?.warehouses.objects.get(dialog.management);
            if (entry == null or entry.?.retired) game.closeWarehouseDialog();
        };
        if (game.construction_inspection != null and game.constructionInspected() == null) game.closeConstructionInspection();
        game.receiveFoodWaitResponses();
        game.updateHandCraft();
        game.flushWarehouseSubscriptions();
        // Synchronize blocks first, then resolve local movement against that cache.
        // Player input remains independent of surface work and GPU upload capacity.
        game.updateGameplay(has_new_chunks);
        game.updateBlueprintTool();
        game.updateExtractionTool();
        game.flushBlockOperations();
        game.updatePersistence();
        game.updateChunksAroundCamera(has_new_chunks);
        game.evictConstructionSources();
        if (!game.engine.gameplay_input_blocked and game.blueprint_tool.mode == .none and !game.extraction_draft.active()) game.updateBlockFocus();
        game.rebuildDirtyChunks();
        game.rebuildPackedChunks();
        if (!game.rebuildConstructionChunks()) return;
        const grid = game.engine.active_scene.?.voxel_grid;
        if (!grid.hasUploadCapacity() and game.render_radius > 2) {
            std.debug.print("voxel buffer capacity reached; reducing the visible box to 5x5x5\n", .{});
            game.render_radius = 2;
            game.updateChunksAroundCamera(false);
        }
        if (!grid.hasUploadCapacity()) {
            if (!game.gpu_capacity_warning) std.debug.print("voxel uploads exceed buffer capacity even at 5x5x5; retaining pending uploads\n", .{});
            game.gpu_capacity_warning = true;
            return;
        }
        game.gpu_capacity_warning = false;
        if (!grid.tryUploadToGPU(game.engine.gctx)) return;
        game.finishConstructionGeometry();
        game.rebuildMiniatureChunks();
    }

    fn checkpoint(game: *Game) void {
        // Position may depend on optimistic terrain. Do not publish it ahead of
        // an edit that has not entered the authority's command prefix yet.
        for (game.world.?.pending_operations.items) |pending| {
            if (pending.request_id == null) return;
        }
        const player = if (game.player) |player| player else return;
        game.world_client.?.publishCheckpoint(.{
            .id = game.player_id,
            .feet = .{ player.position[0], player.position[1], player.position[2] },
            .yaw = player.yaw,
            .pitch = player.pitch,
        });
    }

    fn updatePersistence(game: *Game) void {
        // Register/update player movement even in ephemeral worlds. Inventory is
        // changed only by authoritative transfers, never by these checkpoints.
        if (!game.exit_requested) game.checkpoint();
        if (game.persistence_store == null) return;
        const service = game.world_data.?;
        if (game.exit_requested and game.exit_intent == null) {
            // Admission can be bounded while a prior capture is in flight. Keep
            // pumping completions until every existing optimistic intent is sent.
            for (game.world.?.pending_operations.items) |pending| {
                if (pending.request_id == null) return;
            }
            if (game.block_interaction.pending) |pending| {
                if (pending.tree_action != null and pending.request_id == null) return;
            }
            game.checkpoint();
            game.exit_intent = service.requestSave(true);
        }
        if (game.exit_intent) |intent| {
            const status = service.persistenceStatus();
            if (status.intent_id != intent) return;
            if (status.progress_generation != game.exit_progress) {
                game.exit_progress = status.progress_generation;
                game.exit_progress_at = game.engine.real_time;
            }
            const saved_but_finalization_failed = status.phase == .failed and !status.active and
                status.target_sequence != 0 and status.durable_sequence >= status.target_sequence;
            if (status.phase == .complete or saved_but_finalization_failed) {
                if (saved_but_finalization_failed) std.debug.print("Final snapshot is durable; base finalization failed ({s}). WAL retained for recovery.\n", .{status.error_name orelse "unknown"});
                game.close_ready = true;
                game.engine.window_context.window.setShouldClose(true);
            }
            return;
        }
        if (game.engine.real_time >= game.next_autosave_at) {
            _ = service.requestSave(false);
            game.next_autosave_at = game.engine.real_time + 60;
        }
        if (game.engine.real_time >= game.next_compaction_at) {
            service.requestCompaction();
            game.next_compaction_at = game.engine.real_time + 600;
        }
    }

    fn beginExit(game: *Game) void {
        if (game.exit_requested) return;
        if (comptime debug_cursor_enabled) game.debug_cursor = false;
        game.extraction_draft.leave();
        game.extraction_menu_open = false;
        game.work_management_open = false;
        game.hand_craft_open = false;
        game.gatherer_dialog = null;
        game.leaveBlueprintTool();
        game.exit_requested = true;
        game.overlay = .none;
        if (comptime debug_cursor_enabled) game.engine.debug_panels_interactive = false;
        game.cancelMapTeleport();
        game.engine.setPaused(true);
        game.engine.setGameplayInputBlocked(true);
        game.block_interaction.cancelHold();
        // Fence automatic starts and time before enqueueing the final save.
        if (game.world_data) |service| service.setClockPaused(true);
        game.flushBlockOperations();
        // updatePersistence publishes the final checkpoint after all local intents
        // have entered the authority's ordered queue.
        game.updatePersistence();
        game.exit_progress = 0;
        game.exit_progress_at = game.engine.real_time;
        game.engine.active_scene.?.spectator_enabled = false;
        game.jump_requested = false;
        if (game.player) |*player| player.resetJumpInput();
    }

    fn cancelExit(game: *Game) void {
        if (game.exit_intent) |intent| game.world_data.?.cancelSaveIntent(intent);
        game.exit_intent = null;
        game.exit_requested = false;
        game.close_ready = false;
        game.engine.setPaused(false);
        game.engine.setGameplayInputBlocked(false);
        game.engine.active_scene.?.spectator_enabled = game.control_mode == .spectator;
    }

    fn updateGameplay(game: *Game, terrain_changed: bool) void {
        if (game.exit_requested or game.engine.paused) return;
        if (game.player != null) game.updatePlayer(terrain_changed);
        if (!game.engine.gameplay_input_blocked and game.blueprint_tool.mode == .none and !game.extraction_draft.active()) game.updateBlockTool();
    }

    fn updatePlayer(game: *Game, terrain_changed: bool) void {
        const player = &game.player.?;
        const engine = game.engine;
        if (terrain_changed) player.terrainChanged();
        player.expireHistory(engine.time);
        if (game.control_mode == .spectator) return;
        const input = engine.input_controller;
        if (!input.focused) {
            game.jump_requested = false;
            player.resetJumpInput();
            return;
        }
        const elapsed = if (input.focus_changed) 0 else engine.frame_delta;
        if (input.focus_changed) game.jump_requested = false;
        // UI captures controls without suspending gravity or terrain collisions.
        var player_input: player_module.Input = .{};
        if (!engine.gameplay_input_blocked) {
            // Vertical adjustment owns mouse motion while the player sets the span.
            if (game.extraction_draft.stage != .depth) player.look(input.cursor_position_delta);
            const forward = @as(i8, @intFromBool(input.isKeyPressed(.w))) - @as(i8, @intFromBool(input.isKeyPressed(.s)));
            const right = @as(i8, @intFromBool(input.isKeyPressed(.d))) - @as(i8, @intFromBool(input.isKeyPressed(.a)));
            player_input = .{
                .forward = @floatFromInt(forward),
                .right = @floatFromInt(right),
                .jump_pressed = game.jump_requested,
                .jump_down = input.isKeyPressed(.space),
            };
        }
        const result = player.update(&game.world.?, player_input, elapsed, engine.time) catch |err| {
            std.debug.print("player update failed: {}\n", .{err});
            game.jump_requested = false;
            player.applyCamera(engine.active_scene.?.camera);
            return;
        };
        game.jump_requested = false;
        if (result.missing_chunk) |chunk| {
            if (game.last_missing_collision == null or !@reduce(.And, game.last_missing_collision.? == chunk)) {
                std.debug.print("warning: player collision with missing chunk {d}; treating it as fully solid\n", .{chunk});
            }
        }
        game.last_missing_collision = result.missing_chunk;
        if (result.recovery_failed and !game.recovery_warning) {
            std.debug.print("warning: player embedded in terrain; no clear history or space within {d}m; movement frozen (see TODO.md)\n", .{player_module.recovery_radius});
        }
        game.recovery_warning = result.recovery_failed;
        if (result.recovered) {
            game.held_motion.reset();
            std.debug.print("player recovered to {d}\n", .{player.position});
        }
        player.applyCamera(engine.active_scene.?.camera);
    }

    fn toggleControlMode(game: *Game) void {
        const player = if (game.player) |*player| player else return;
        const scene = game.engine.active_scene.?;
        game.held_motion.reset();
        game.block_interaction.cancelHold();
        game.warehouse_tool.cancelHold();
        game.workbench_tool.hold = null;
        game.clearBlockFocus();
        game.jump_requested = false;
        player.resetJumpInput();
        if (game.control_mode == .player) {
            // Every excursion starts at the player's current eyes and orientation.
            player.applyCamera(scene.camera);
            scene.spectator_camera.yaw = player.yaw;
            scene.spectator_camera.pitch = player.pitch;
            game.control_mode = .spectator;
            scene.spectator_enabled = true;
            game.engine.input_controller.cursor_capture = .always;
        } else {
            if (game.world) |*world| {
                var query: terrain_collision.Query = .{ .world = world, .body = player.body };
                switch (query.overlap(player.position, false)) {
                    .clear => {},
                    .solid => if (!player.recover(&query, game.engine.time)) return,
                    .missing => return,
                }
            }
            game.control_mode = .player;
            scene.spectator_enabled = false;
            game.engine.input_controller.cursor_capture = .always;
            player.terrainChanged();
            player.applyCamera(scene.camera);
        }
        std.debug.print("control mode: {s}\n", .{@tagName(game.control_mode)});
    }

    /// Submit commands in optimistic edit order; no chunk data crosses in this direction.
    fn flushBlockOperations(game: *Game) void {
        const world = &game.world.?;
        const client = game.world_client orelse return;
        for (world.pending_operations.items) |*pending| {
            if (pending.request_id == null) {
                pending.request_id = client.trySubmitOperation(pending.operation) catch {
                    // Preserve the original optimistic order and retry admission
                    // after completions free capacity. No identity was assigned.
                    return;
                };
                if (pending.operation.player != null) {
                    game.block_interaction.markSubmitted(pending.request_id.?);
                }
            }
        }
        const pending = game.block_interaction.pending orelse return;
        if (pending.request_id != null) return;
        var action = pending.tree_action orelse return;
        // Movement continues while admission is busy. Refresh only the body
        // witness, then freeze it with the original aimed hit on admission.
        if (action.action == .fell) if (game.player) |body| {
            action.body_position = .{ .player_id = game.player_id, .feet = body.position };
        };
        const submission = client.trySubmitTreeAction(action) catch return;
        game.block_interaction.pending.?.tree_action = action;
        game.block_interaction.markSubmitted(submission.request_id);
    }

    /// A package is consumed in full before any surface rebuild or GPU upload. Retire all
    /// acknowledgments first, then replay only commands not represented by these snapshots.
    fn receiveChunks(game: *Game) bool {
        // Preserve the entire ordered package after a failed blueprint preflight.
        if (game.chunk_packages.items.len == 0) game.world_client.?.takePackages(&game.chunk_packages);
        var consumed: usize = 0;
        while (consumed < game.chunk_packages.items.len) : (consumed += 1) {
            const package = &game.chunk_packages.items[consumed];
            if (!game.applyPackage(package)) break;
            package.responses.deinit(game.allocator);
        }
        if (consumed != 0) {
            const remaining = game.chunk_packages.items.len - consumed;
            std.mem.copyForwards(world_data_service.ResponsePackage, game.chunk_packages.items[0..remaining], game.chunk_packages.items[consumed..]);
            game.chunk_packages.items.len = remaining;
        }
        return consumed != 0;
    }

    fn observeBlueprintInstance(context: *anyopaque, ids: []const u32) void {
        const game: *Game = @ptrCast(@alignCast(context));
        for (ids) |id| {
            game.markMiniatureChunkDirty(id);
            game.markConstructionChunkAndNeighborsDirty(game.layout().decodeChunkId(id));
        }
    }

    fn observeBlueprintFulfilled(context: *anyopaque, cell: [3]u32) void {
        const game: *Game = @ptrCast(@alignCast(context));
        game.markMiniatureChunkDirty(game.layout().encodeChunkCoords(world_module.splitBlockCoords(cell)[0]));
        game.markConstructionChunkAndNeighborsDirty(world_module.splitBlockCoords(cell)[0]);
    }

    fn flushRegionalJobResyncs(game: *Game) void {
        const client = game.world_client orelse return;
        var regions = game.regional_jobs.regions.iterator();
        while (regions.next()) |entry| {
            if (!entry.value_ptr.resync) continue;
            const current = game.chunk_subscriptions.get(entry.key_ptr.*) orelse continue;
            if (current != entry.value_ptr.token) continue;
            client.tryResyncRegionalJobs(entry.key_ptr.*, current) catch continue;
            entry.value_ptr.resync = false;
        }
    }

    fn applyPackage(game: *Game, package: *world_data_service.ResponsePackage) bool {
        const world = &game.world.?;
        if (!game.construction_cache.acceptSession(package.world_session)) {
            package.deinit(game.allocator);
            package.* = .{};
            return true;
        }
        _ = world.warehouses.acceptSession(package.world_session);
        _ = world.workbenches.acceptSession(package.world_session);
        _ = game.regional_jobs.acceptSession(package.world_session);
        world.construction_availability = .{ .context = game, .chunk_available = constructionChunkAvailable, .read_revision = constructionReadRevision };
        world.construction_terrain_owner = .{ .context = &game.construction_cache, .terrain_revision = construction_client.Cache.terrainRevision };
        // Reconciliation can roll back a later prediction in a chunk with no
        // response. Remember its effective cell, then compare the final replay.
        game.package_pending_cells.clearRetainingCapacity();
        game.package_pending_cells.ensureTotalCapacity(game.allocator, world.pending_operations.items.len) catch return false;
        for (world.pending_operations.items) |pending| {
            const block = pending.operation.block;
            const material = world.reader().get(.{ block[0], block[1], block[2] });
            game.package_pending_cells.appendAssumeCapacity(.{
                .block = block,
                .material = material,
                .crate = if (material == .food_crate) world.placedFood(block) else null,
            });
        }
        world.applyBlueprintChangesObserved(package.blueprint_changes.items, .{
            .context = game,
            .instance_published = observeBlueprintInstance,
            .fulfilled = observeBlueprintFulfilled,
        }) catch return false;
        for (package.blueprint_changes.items) |change| if (change == .definition) {
            game.construction_cache.definitionInstalled(game.allocator, change.definition.id) catch return false;
        };
        for (package.blueprint_changes.items) |*change| change.deinit(game.allocator);
        package.blueprint_changes.deinit(game.allocator);
        package.blueprint_changes = .empty;
        // Declare current subscription interest before consuming the snapshots
        // in this same package. Unsolicited delayed object updates cannot revive
        // a source evicted after its last interested chunk disappeared.
        for (package.responses.items) |response| {
            const id = game.layout().encodeChunkCoords(response.coords);
            const token = game.chunk_subscriptions.get(id) orelse continue;
            if (token != response.subscription_id) continue;
            if (response.composition) |composition| for (composition.sites) |reference| {
                game.construction_cache.discover(game.allocator, id, reference) catch return false;
            };
        }
        for (package.responses.items) |*response| {
            const id = game.layout().encodeChunkCoords(response.coords);
            const token = game.chunk_subscriptions.get(id) orelse continue;
            if (token != response.subscription_id) continue;
            if (response.extraction_zone_refs) |records| {
                world.installExtractionClaims(id, records) catch return false;
                game.allocator.free(records);
                response.extraction_zone_refs = null;
            }
            if (response.warehouse_refs) |references| {
                _ = world.warehouses.installChunk(game.allocator, id, token, response.warehouse_revision, references) catch return false;
                game.markPackedChunkDirty(id);
                game.allocator.free(references);
                response.warehouse_refs = null;
                game.warehouse_subscriptions_dirty = true;
            }
            if (response.workbench_refs) |snapshots| {
                const changed = world.workbenches.installChunk(game.allocator, world.layout, id, token, response.workbench_revision, snapshots) catch return false;
                game.allocator.free(snapshots);
                response.workbench_refs = null;
                if (changed) if (game.player) |*player| player.terrainChanged();
            }
            if (response.gatherer_refs) |snapshots| {
                const installed = world.gatherers.install(game.allocator, id, token, response.gatherer_revision, snapshots) catch return false;
                if (installed) _ = response.takeGathererRefs();
            }
            if (response.pallet_visuals) |indices| {
                _ = game.packed_cache.installPallets(game.allocator, id, token, response.pallet_visual_revision, indices) catch return false;
                game.allocator.free(indices);
                response.pallet_visuals = null;
            }
            if (response.log_piles) |piles| {
                const changed = world.installLogPiles(id, token, response.log_pile_revision, piles) catch return false;
                if (changed) {
                    game.markPackedChunkDirty(id);
                    if (game.player) |*player| player.terrainChanged();
                }
                game.allocator.free(piles);
                response.log_piles = null;
            }
        }
        for (package.warehouse_updates.items) |update| {
            if (world.warehouses.apply(update)) {
                if (update == .snapshot) game.warehouse_tool.rebaseInventory(update.snapshot, game.player_id, &game.block_interaction);
                game.warehouse_subscriptions_dirty = true;
                if (game.player) |*player| player.terrainChanged();
            }
        }
        package.warehouse_updates.deinit(game.allocator);
        package.warehouse_updates = .empty;
        if (package.regional_time) |reference| {
            game.regional_jobs.acceptTime(reference);
            if (game.regional_jobs.time_reference) |accepted| game.cargo_clock.accept(accepted, game.engine.real_time, game.engine.paused);
        }
        for (package.regional_jobs.items) |update| {
            const current = game.chunk_subscriptions.get(update.region) orelse continue;
            if (current != update.subscription_id) continue;
            game.regional_jobs.subscribe(game.allocator, update.region, current) catch return false;
            _ = game.regional_jobs.apply(game.allocator, update) catch return false;
        }
        package.releaseRegionalJobs(game.allocator);
        for (package.construction_updates.items) |update| {
            game.applyConstructionUpdate(update) catch return false;
        }
        for (package.construction_updates.items) |*update| update.deinit(game.allocator);
        package.construction_updates.deinit(game.allocator);
        package.construction_updates = .empty;
        package.releasePublication();
        for (package.responses.items) |response| {
            if (response.operation) |result| {
                if (!game.commandResultCurrent(result.command)) continue;
                // Rejection now restores material before snapshots are installed.
                // Invalidate its face dependencies before the old boundary is lost.
                if (result.status != .success) {
                    for (world.pending_operations.items) |pending| if (pending.request_id == result.request_id) {
                        game.markChunksAroundBlockDirty(pending.operation.block);
                        break;
                    };
                }
                world.acknowledgeOperationResult(result.request_id, result.status);
                if (game.block_interaction.acknowledge(game.player_id, result)) {
                    game.clearBlockFocus();
                }
                world.last_edit_result = .{ .status = result.status, .failure = result.failure, .mined_type = result.mined_type };
                if (result.tree_blocker) |blocker| {
                    var buffer: [block_diagnostics.message_capacity]u8 = undefined;
                    game.block_action_error.show(tree_tool.blockerMessage(blocker, &buffer), game.engine.time);
                } else game.showBlockEditError(world.last_edit_result.?);
            }
        }
        for (package.responses.items) |*owned_response| {
            var response = owned_response.*;
            defer response.deinit(game.allocator);
            const id = game.layout().encodeChunkCoords(response.coords);
            const token = game.chunk_subscriptions.get(id);
            if (token == null or token != response.subscription_id) continue;
            if (response.composition) |composition| {
                for (game.construction_cache.chunkReferences(id)) |reference| game.queueConstructionEviction(reference.identity.id);
                const stamp: construction_stream.GeometryStamp = .{
                    .subscription_id = token.?,
                    .chunk_revision = response.chunk_revision,
                    .surface_revision = response.surface_revision,
                    .composition_revision = composition.revision,
                };
                const installed = game.construction_cache.installChunk(game.allocator, id, stamp, composition) catch {
                    if (game.chunk_modes.remove(id)) game.construction_cache.invalidateReadView();
                    continue;
                };
                if (!installed) continue;
                var owned = composition;
                owned.deinit(game.allocator);
                response.composition = null;
                owned_response.composition = null;
                if (response.composition_budget) |budget| {
                    budget.releaseBytes(response.composition_bytes);
                    budget.release();
                }
                response.composition_budget = null;
                response.composition_bytes = 0;
                owned_response.composition_budget = null;
                owned_response.composition_bytes = 0;
                game.markConstructionChunkAndNeighborsDirty(response.coords);
            }
            switch (response.data) {
                .acknowledgement => if (response.extraction_zone) |update| {
                    if (game.chunk_modes.get(id) != .blocks) continue;
                    if (game.block_snapshot_tokens.get(id) != token or update != .delta) {
                        game.invalidateExtractionChunk(id);
                        continue;
                    }
                    const previous = if (world.getChunk(response.coords)) |chunk| chunk.boundaries else null;
                    const installed = world.applyExtractionDelta(response.coords, token.?, response.chunk_revision, update.delta, response.zone_cell_changes) catch {
                        game.invalidateExtractionChunk(id);
                        continue;
                    };
                    if (installed) {
                        game.markChunkSnapshotDirty(response.coords, previous);
                        if (game.construction_cache.chunks.getPtr(id)) |chunk| {
                            chunk.data.chunk_revision = @max(chunk.data.chunk_revision, response.chunk_revision);
                            chunk.data.surface_revision = @max(chunk.data.surface_revision, response.surface_revision);
                        }
                    }
                },
                .blocks => |*snapshot| {
                    if ((game.chunk_modes.get(id) orelse .blocks) != .blocks) continue;
                    // Re-promotion can retain blocks while neighbors were prepared with
                    // fallback planes. Its first accepted snapshot reloads that dependency.
                    const previous_boundaries: ?world_engine.BoundaryMasks = if (game.block_snapshot_tokens.get(id) == token)
                        (if (world.getChunk(response.coords)) |chunk| chunk.boundaries else null)
                    else
                        null;
                    if (response.zone_cell_changes) |history| snapshot.chunk.cell_changes = history;
                    world.insertStreamedTerrain(response.coords, &snapshot.chunk, token.?, response.chunk_revision, response.extraction_zone) catch |err| {
                        if (err == error.ZoneResyncRequired) {
                            game.invalidateExtractionChunk(id);
                        } else if (err == error.OutOfMemory) {
                            // Keep the subscription identity for normal eviction, but
                            // invalidate its mode so the next streaming pass requests
                            // a fresh authoritative snapshot. No payload or extra queue
                            // survives the failed rebase, and acknowledgments stay retired.
                            if (game.chunk_modes.remove(id)) game.construction_cache.invalidateReadView();
                            _ = game.block_snapshot_tokens.remove(id);
                        }
                        continue;
                    };
                    game.block_snapshot_tokens.put(game.allocator, id, token.?) catch @panic("OOM");
                    game.loadChunkIfNeeded(response.coords[0], response.coords[1], response.coords[2]);
                    if (snapshot.neighbors) |masks| game.installBoundaries(response.coords, masks, response.surface_revision);
                    game.markChunkSnapshotDirty(response.coords, previous_boundaries);
                    response.data = .acknowledgement;
                },
                .boundaries => |masks| {
                    if (game.chunk_modes.get(id) != .blocks) continue;
                    game.installBoundaries(response.coords, masks, response.surface_revision);
                },
                .surface, .unreachable_chunk => {
                    if (game.chunk_modes.get(id) != .surface) continue;
                    if (game.surface_versions.get(id)) |old| {
                        if (response.surface_revision < old.surface_revision) continue;
                    }
                    game.engine.active_scene.?.voxel_grid.appendChunk(.{
                        .chunk_coords = response.coords,
                        .chunk_surface_data = if (response.data == .surface) response.data.surface else .{},
                        .geometry_stamp = game.construction_cache.geometryStamp(id) orelse .{},
                    });
                    response.data = .acknowledgement;
                    game.loaded_chunk_ids.put(game.allocator, id, {}) catch @panic("OOM");
                    game.surface_versions.put(game.allocator, id, .{ .chunk_revision = response.chunk_revision, .surface_revision = response.surface_revision }) catch @panic("OOM");
                    _ = game.dirty_chunk_ids.remove(id);
                    _ = game.block_snapshot_tokens.remove(id);
                    if (world.hasChunk(response.coords)) {
                        world.removeChunk(response.coords);
                        game.markChunkAndNeighborsDirty(response.coords);
                        _ = game.dirty_chunk_ids.remove(id);
                    }
                    _ = game.boundary_snapshots.remove(id);
                    game.markMiniatureChunkDirty(id);
                    game.markPackedChunkDirty(id);
                    game.markConstructionChunkAndNeighborsDirty(response.coords);
                },
            }
        }
        game.finishBlockReconciliation();
        // Reuse only an authoritative surface certified by the final block snapshot and with
        // no outstanding local edit in any of its face dependencies.
        for (package.responses.items) |response| {
            if (response.data != .blocks) continue;
            const id = game.layout().encodeChunkCoords(response.coords);
            const token = game.chunk_subscriptions.get(id);
            if (token == null or token != response.subscription_id or (game.chunk_modes.get(id) orelse .blocks) != .blocks) continue;
            const chunk = world.getChunk(response.coords) orelse continue;
            const installed = game.surface_versions.get(id) orelse continue;
            if (game.construction_cache.world_session != 0) {
                const displayed = game.engine.active_scene.?.voxel_grid.installedGeometry(response.coords, .terrain) orelse continue;
                if (displayed.subscription_id != token.?) continue;
            }
            if (game.boundary_snapshots.get(id)) |boundary| {
                if (boundary.surface_revision != response.surface_revision) continue;
            }
            if (chunk.chunk_revision == response.chunk_revision and
                installed.chunk_revision == response.chunk_revision and installed.surface_revision == response.surface_revision and
                !world.hasPendingSurfaceDependency(response.coords))
                _ = game.dirty_chunk_ids.remove(id);
        }
        for (game.package_pending_cells.items) |before| {
            const block = before.block;
            const material = world.reader().get(.{ block[0], block[1], block[2] });
            if (material != before.material or (material == .food_crate and !std.meta.eql(world.placedFood(block), before.crate)))
                game.markChunksAroundBlockDirty(block);
        }
        return true;
    }

    fn invalidateExtractionChunk(game: *Game, id: u32) void {
        game.world.?.invalidateExtractionSource(id);
        _ = game.block_snapshot_tokens.remove(id);
        // Normal near streaming asks for a new token and paired baseline.
        if (game.chunk_modes.remove(id)) game.construction_cache.invalidateReadView();
    }

    fn applyConstructionUpdate(game: *Game, update: construction_stream.Update) !void {
        const world = &game.world.?;
        switch (update) {
            .snapshot => |snapshot| {
                if (try game.construction_cache.checkSnapshot(game.allocator, snapshot) != .apply) return;
                try world.applyConstructionSnapshot(snapshot);
                game.construction_cache.snapshotInstalled(snapshot);
                game.observeConstructionFootprint(snapshot.box_chunks);
            },
            .delta => |delta| {
                if (try game.construction_cache.checkDelta(game.allocator, delta) != .apply) return;
                const instance = world.blueprints.instances.get(delta.identity.id) orelse {
                    try game.construction_cache.invalidate(game.allocator, delta.identity);
                    return;
                };
                const definition = world.blueprints.definitions.get(instance.definition_id) orelse {
                    try game.construction_cache.invalidate(game.allocator, delta.identity);
                    return;
                };
                if (!try validConstructionDelta(game.allocator, delta, instance, definition.definition)) {
                    try game.construction_cache.invalidate(game.allocator, delta.identity);
                    return;
                }
                var changes: std.ArrayList(@import("blueprint_runtime.zig").Change) = .empty;
                defer changes.deinit(game.allocator);
                try changes.ensureTotalCapacity(game.allocator, delta.fulfilled_indices.len + delta.transfers.len + 1);
                for (delta.fulfilled_indices) |index| changes.appendAssumeCapacity(.{ .fulfill = .{ .instance_id = delta.identity.id, .cell_index = index } });
                for (delta.transfers) |transfer| changes.appendAssumeCapacity(.{ .transfer = transfer });
                if (delta.phase == .complete) changes.appendAssumeCapacity(.{ .complete = .{ .instance_id = delta.identity.id } });
                try world.applyBlueprintChangesObserved(changes.items, .{
                    .context = game,
                    .instance_published = observeBlueprintInstance,
                    .fulfilled = observeBlueprintFulfilled,
                });
                const installed = world.blueprints.instances.getPtr(delta.identity.id).?;
                if (delta.phase) |phase| if (installed.phase != phase) {
                    try game.construction_cache.invalidate(game.allocator, delta.identity);
                    return;
                };
                installed.revision = delta.revision;
                game.construction_cache.deltaInstalled(delta);
                for (delta.transfers) |transfer| game.markConstructionChunkAndNeighborsDirty(game.layout().decodeChunkId(transfer.chunk_id));
                // A delta may restate the current phase. Fulfillment observers
                // already invalidate its local cells; only an actual lifecycle
                // transition changes presentation across the site's footprint.
                if (installed.phase != instance.phase) game.observeConstructionFootprint(installed.box_chunks);
            },
            .retired => |retired| {
                const retained = world.blueprints.instances.getPtr(retired.identity.id);
                if (retained) |instance| if (instance.lifetime == retired.identity.lifetime) {
                    if (std.mem.indexOfScalar(u64, world.blueprints.cleanup_queue.items[world.blueprints.cleanup_head..], instance.id) == null)
                        try world.blueprints.cleanup_queue.ensureUnusedCapacity(game.allocator, 1);
                    for (instance.box_chunks) |id| if (game.loaded_chunk_ids.contains(id)) try game.construction_cache.requestChunk(game.allocator, id);
                };
                if (try game.construction_cache.retire(game.allocator, retired) != .apply) return;
                // A completion/retirement notice does not remove display data.
                // Each selected portion waits for a matching installed surface.
                if (retained) |instance| {
                    if (instance.lifetime != retired.identity.lifetime) return;
                    if (std.mem.indexOfScalar(u64, world.blueprints.cleanup_queue.items[world.blueprints.cleanup_head..], instance.id) == null) {
                        world.blueprints.cleanup_queue.appendAssumeCapacity(instance.id);
                    }
                    instance.active = false;
                    instance.phase = .complete;
                    instance.revision = @max(instance.revision, retired.revision);
                    game.observeConstructionFootprint(instance.box_chunks);
                }
            },
        }
    }

    fn validConstructionDelta(allocator: std.mem.Allocator, delta: construction_stream.Delta, instance: @import("blueprint_runtime.zig").Instance, definition: blueprint.Definition) !bool {
        var fulfilled: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer fulfilled.deinit(allocator);
        var remaining = instance.remaining;
        for (delta.fulfilled_indices) |index| {
            if (index >= definition.cells.len or definition.cells[index] == .none) return false;
            if (instance.isFulfilled(index)) continue;
            if (instance.phase != .building) return false;
            const entry = try fulfilled.getOrPut(allocator, index);
            if (!entry.found_existing) {
                if (remaining == 0) return false;
                remaining -= 1;
            }
        }
        const phase = if (instance.phase == .building and remaining == 0) .materializing else instance.phase;
        var transfers: std.AutoHashMapUnmanaged(u32, u64) = .empty;
        defer transfers.deinit(allocator);
        for (delta.transfers) |transfer| {
            if (transfer.instance_id != instance.id or transfer.terrain_revision == 0) return false;
            const slot = instance.groupIndex(transfer.chunk_id) orelse return false;
            const group = instance.target_groups[slot];
            if (group.transferred) {
                if (group.terrain_revision != transfer.terrain_revision) return false;
                continue;
            }
            if (phase != .materializing) return false;
            const entry = try transfers.getOrPut(allocator, transfer.chunk_id);
            if (entry.found_existing and entry.value_ptr.* != transfer.terrain_revision) return false;
            entry.value_ptr.* = transfer.terrain_revision;
        }
        if (transfers.count() > instance.remaining_groups) return false;
        if (delta.phase) |requested| {
            if (requested == .complete) return phase == .complete or (phase == .materializing and transfers.count() == instance.remaining_groups);
            if (requested != phase) return false;
        }
        return true;
    }

    fn constructionReadRevision(context: *const anyopaque) u64 {
        const game: *const Game = @ptrCast(@alignCast(context));
        return game.construction_cache.read_revision;
    }

    fn constructionChunkAvailable(context: *const anyopaque, id: u32) bool {
        const game: *const Game = @ptrCast(@alignCast(context));
        if (game.construction_cache.world_session != 0) if (game.chunk_subscriptions.get(id)) |subscription| {
            const data = game.construction_cache.geometryStamp(id) orelse return false;
            if (data.subscription_id != subscription or !game.chunk_modes.contains(id)) return false;
        };
        if (!construction_client.Cache.chunkAvailable(&game.construction_cache, id)) return false;
        const world = if (game.world) |*value| value else return false;
        for (world.blueprints.chunkInstances(id)) |instance_id| {
            const instance = world.blueprints.instances.get(instance_id) orelse return false;
            if (!game.construction_cache.instanceAvailable(id, instance)) return false;
        }
        return true;
    }

    fn observeConstructionFootprint(game: *Game, chunks: []const u32) void {
        for (chunks) |id| {
            game.markMiniatureChunkDirty(id);
            game.markConstructionChunkAndNeighborsDirty(game.layout().decodeChunkId(id));
        }
    }

    fn flushConstructionRequests(game: *Game) void {
        const client = game.world_client orelse return;
        var consumed: usize = 0;
        while (consumed < game.construction_cache.requests.items.len) : (consumed += 1) {
            switch (game.construction_cache.requests.items[consumed]) {
                .definition => |id| client.tryRequestBlueprintDefinition(id) catch break,
                .snapshot => |identity| client.tryResyncConstruction(identity) catch break,
                .chunk => |id| {
                    if (!game.chunk_subscriptions.contains(id)) continue;
                    const mode = game.chunk_modes.get(id) orelse .blocks;
                    if (game.chunk_modes.remove(id)) game.construction_cache.invalidateReadView();
                    game.requestChunkMode(game.layout().decodeChunkId(id), mode);
                    if (!game.chunk_modes.contains(id)) break;
                },
            }
        }
        if (consumed != 0) {
            const remaining = game.construction_cache.requests.items.len - consumed;
            std.mem.copyForwards(construction_stream.Request, game.construction_cache.requests.items[0..remaining], game.construction_cache.requests.items[consumed..]);
            game.construction_cache.requests.items.len = remaining;
        }
    }

    fn installBoundaries(game: *Game, coords: ChunkCoords, masks: world_engine.BoundaryMasks, revision: u64) void {
        const id = game.layout().encodeChunkCoords(coords);
        if (game.boundary_snapshots.getPtr(id)) |old| {
            if (revision < old.surface_revision) return;
            old.surface_revision = revision;
            if (std.meta.eql(old.masks, masks)) return;
            const previous = old.masks;
            old.masks = masks;
            // Keep every accepted plane for future edits and handoffs, even when no
            // currently rendered boundary face depends on the changed occupancy.
            if (!game.boundaryVisibilityChanged(coords, previous, masks)) return;
        } else {
            game.boundary_snapshots.put(game.allocator, id, .{ .masks = masks, .surface_revision = revision }) catch @panic("OOM");
        }
        game.markChunkDirtyIfLoaded(coords);
    }

    fn boundaryVisibilityChanged(game: *const Game, coords: ChunkCoords, previous: world_engine.BoundaryMasks, updated: world_engine.BoundaryMasks) bool {
        // A promotion can retain a service surface before its blocks arrive. Without
        // those blocks, keep invalidation conservative until the snapshot certifies it.
        const chunk = game.world.?.chunks.getPtr(game.layout().encodeChunkCoords(coords)) orelse return true;
        if (chunk.flags.is_unreachable) return false;
        for (std.enums.values(Side)) |side| {
            if (game.localSurfaceNeighbor(coords, side) != null) continue;
            const i = @backingInt(side);
            for (chunk.boundaries[i].rows, previous[i].rows, updated[i].rows) |own, before, after| {
                if (own & (before ^ after) != 0) return true;
            }
        }
        return false;
    }

    fn requestChunkMode(game: *Game, coords: ChunkCoords, mode: world_data_service.Representation) void {
        const id = game.layout().encodeChunkCoords(coords);
        if (game.chunk_subscriptions.contains(id) and game.chunk_modes.get(id) == mode) return;
        const token = game.world_client.?.tryRequestChunksInMode(.{ coords[0], coords[1] }, coords[2], coords[2] + 1, mode) catch return;
        game.world.?.invalidateExtractionSource(id);
        game.world.?.gatherers.remove(game.allocator, id);
        game.engine.active_scene.?.voxel_grid.cancelPendingChunkLayer(coords, .terrain);
        game.engine.active_scene.?.voxel_grid.cancelPendingChunkLayer(coords, .construction);
        game.chunk_subscriptions.put(game.allocator, id, token) catch @panic("OOM");
        game.regional_jobs.subscribe(game.allocator, id, token) catch @panic("OOM");
        game.chunk_modes.put(game.allocator, id, mode) catch @panic("OOM");
        game.construction_cache.invalidateReadView();
    }

    fn wantsBlocks(game: *const Game, coords: ChunkCoords) bool {
        const id = game.layout().encodeChunkCoords(coords);
        return game.pinned_chunks.contains(id) or if (game.last_camera_chunk_coords) |camera| getChunkDistance(game.layout(), id, camera) <= BLOCK_LOAD_RADIUS else true;
    }

    fn refreshPinnedChunks(game: *Game) void {
        game.pinned_chunks.clearRetainingCapacity();
        for (game.blueprint_tool.source_chunks.items) |id| game.pinned_chunks.put(game.allocator, id, {}) catch @panic("OOM");
        if (game.warehouse_tool.dialog) |dialog| if (dialog == .creation) {
            const geometry = dialog.creation.geometry;
            if (@import("warehouse_claims.zig").chunks(game.layout().size_in_blocks, geometry)) |sources| {
                for (sources.coords[0..sources.count]) |coords| game.pinned_chunks.put(game.allocator, game.layout().encodeChunkCoords(.{ @intCast(coords[0]), @intCast(coords[1]), @intCast(coords[2]) }), {}) catch @panic("OOM");
            } else |_| {}
            // A base at a vertical chunk edge also needs its real floor source.
            var y = geometry.bounds.ymin;
            while (y <= geometry.bounds.ymax) : (y += 1) {
                var x = geometry.bounds.xmin;
                while (x <= geometry.bounds.xmax) : (x += 1) {
                    const floor = geometry.worldCell(game.layout().size_in_blocks, .{ x, y, -1 }) orelse continue;
                    game.pinned_chunks.put(game.allocator, game.layout().encodeChunkCoords(world_module.splitBlockCoords(floor)[0]), {}) catch @panic("OOM");
                }
            }
        };
        // A detached debug camera must not evict the frozen player's collision data.
        if (game.player) |*player| {
            const centre = game.layout().getChunkCoords(player.position);
            var dz: i32 = -BLOCK_LOAD_RADIUS;
            while (dz <= BLOCK_LOAD_RADIUS) : (dz += 1) {
                var dy: i32 = -BLOCK_LOAD_RADIUS;
                while (dy <= BLOCK_LOAD_RADIUS) : (dy += 1) {
                    var dx: i32 = -BLOCK_LOAD_RADIUS;
                    while (dx <= BLOCK_LOAD_RADIUS) : (dx += 1) {
                        const coords = game.layout().normalizeChunkCoords(centre +| ChunkCoords{ dx, dy, dz }) orelse continue;
                        game.pinned_chunks.put(game.allocator, game.layout().encodeChunkCoords(coords), {}) catch @panic("OOM");
                    }
                }
            }
        }
        for (game.world.?.pending_operations.items) |pending| {
            for (pending.road_undo.items) |entry| {
                const road_coords, _ = world_module.splitBlockCoords(entry.block);
                game.pinned_chunks.put(game.allocator, game.layout().encodeChunkCoords(road_coords), {}) catch @panic("OOM");
            }
            const coords, const local = world_module.splitBlockCoords(pending.operation.block);
            game.pinned_chunks.put(game.allocator, game.layout().encodeChunkCoords(coords), {}) catch @panic("OOM");
            for (std.enums.values(Side)) |side| {
                const i = @backingInt(side);
                if (local[i / 2] != (if (i % 2 == 0) @as(u5, 0) else consts.CHUNK_SIZE - 1)) continue;
                const neighbor = world_module.adjacentChunk(game.layout(), coords, side) orelse continue;
                game.pinned_chunks.put(game.allocator, game.layout().encodeChunkCoords(neighbor), {}) catch @panic("OOM");
            }
        }
    }

    pub fn updateChunksAroundCamera(game: *Game, _: bool) void {
        const camera = game.layout().getChunkCoords(game.engine.active_scene.?.camera.position);
        game.last_camera_chunk_coords = camera;
        game.refreshPinnedChunks();

        // Retain pending commands and their affected face neighbors even after movement.
        var pins = game.pinned_chunks.keyIterator();
        while (pins.next()) |id| game.requestChunkMode(game.layout().decodeChunkId(id.*), .blocks);
        // Closest shells first: all block requests precede new distant surface requests.
        var radius: i32 = 0;
        while (radius <= game.render_radius) : (radius += 1) {
            var dz = -radius;
            while (dz <= radius) : (dz += 1) {
                var dy = -radius;
                while (dy <= radius) : (dy += 1) {
                    var dx = -radius;
                    while (dx <= radius) : (dx += 1) {
                        if (@max(@abs(dx), @abs(dy), @abs(dz)) != radius) continue;
                        const coords = game.layout().normalizeChunkCoords(camera +| @as(ChunkCoords, .{ dx, dy, dz })) orelse continue;
                        game.requestChunkMode(coords, if (game.wantsBlocks(coords)) .blocks else .surface);
                    }
                }
            }
        }
        var evicted: std.ArrayList(u32) = .empty;
        defer evicted.deinit(game.allocator);
        var subscriptions = game.chunk_subscriptions.keyIterator();
        while (subscriptions.next()) |id| {
            if (getChunkDistance(game.layout(), id.*, camera) > game.render_radius and !game.pinned_chunks.contains(id.*))
                evicted.append(game.allocator, id.*) catch @panic("OOM");
        }
        for (evicted.items) |id| {
            const token = game.chunk_subscriptions.fetchRemove(id).?.value;
            game.regional_jobs.leave(game.allocator, id, token);
            game.world_client.?.evictChunk(id, token);
            _ = game.chunk_modes.remove(id);
            game.removeChunkByIdIfNeeded(id);
            const coords = game.layout().decodeChunkId(id);
            if (game.world.?.hasChunk(coords)) game.world.?.removeChunk(coords);
            game.markChunkAndNeighborsDirty(coords);
        }
    }

    fn loadChunkIfNeeded(game: *Game, chunk_x: i32, chunk_y: i32, chunk_z: i32) void {
        const world = &game.world.?;

        const chunk_coords = game.layout().normalizeChunkCoords(.{ chunk_x, chunk_y, chunk_z }) orelse return;
        const chunk_id = game.layout().encodeChunkCoords(chunk_coords);

        if (game.loaded_chunk_ids.contains(chunk_id)) {
            return;
        }

        if (!world.hasChunk(chunk_coords)) return;

        game.loaded_chunk_ids.put(game.allocator, chunk_id, {}) catch @panic("OOM");
        game.markMiniatureChunkDirty(chunk_id);
        game.markPackedChunkDirty(chunk_id);
        game.markConstructionChunkAndNeighborsDirty(chunk_coords);
        game.markChunkDirtyIfLoaded(chunk_coords);
    }

    fn removeChunkIfNeeded(game: *Game, chunk_coords: ChunkCoords) void {
        game.removeChunkByIdIfNeeded(game.layout().encodeChunkCoords(chunk_coords));
    }

    fn removeChunkByIdIfNeeded(game: *Game, chunk_id: u32) void {
        for (game.world.?.blueprints.chunkInstances(chunk_id)) |instance_id| game.queueConstructionEviction(instance_id);
        for (game.construction_cache.chunkReferences(chunk_id)) |reference| game.queueConstructionEviction(reference.identity.id);
        _ = game.miniature_dirty_chunks.remove(chunk_id);
        _ = game.construction_dirty_chunks.remove(chunk_id);
        game.construction_cache.evictChunk(game.allocator, chunk_id);
        game.world.?.warehouses.removeChunk(game.allocator, chunk_id);
        game.world.?.workbenches.removeChunk(game.allocator, chunk_id);
        game.world.?.gatherers.remove(game.allocator, chunk_id);
        game.world.?.forgetExtractionClaims(chunk_id);
        game.world.?.forgetLogPiles(chunk_id);
        game.packed_cache.releaseTerrain(game.allocator, chunk_id);
        game.warehouse_subscriptions_dirty = true;
        if (game.blueprint_renderer) |*renderer| renderer.removeMiniatureChunk(game.engine.gctx, chunk_id);
        _ = game.block_snapshot_tokens.remove(chunk_id);
        _ = game.dirty_chunk_ids.remove(chunk_id);
        _ = game.surface_versions.remove(chunk_id);
        _ = game.boundary_snapshots.remove(chunk_id);
        if (game.loaded_chunk_ids.contains(chunk_id)) {
            _ = game.loaded_chunk_ids.remove(chunk_id);
            game.engine.active_scene.?.voxel_grid.removeChunk(game.layout().decodeChunkId(chunk_id));
        }
    }

    fn updateBlockTool(game: *Game) void {
        const input = game.engine.input_controller;
        defer game.tool_commands.clearRetainingCapacity();
        if (!input.focused or input.focus_changed) {
            game.block_interaction.loseFocus();
            game.warehouse_tool.cancelHold();
            game.workbench_tool.hold = null;
            return;
        }
        if (game.control_mode == .player) {
            game.updatePlayerBlockTool();
            return;
        }
        for (game.tool_commands.items) |command| game.editBlockInView(command);
    }

    fn treeActionAt(world: *const world_module.World, hit: ?block_targeting.Hit) ?tree_commands.Action {
        const target = hit orelse return null;
        if (target.log_pile) |pile| return .{ .take = .{ .pile = pile, .hit = target.block } };
        if (target.living_trunk) |tree| return .{ .fell = tree };
        if (world.physicalBlock(target.block) == .sapling) {
            if (world.livingTreeAt(target.block)) |tree| return .{ .uproot = tree.instance() };
        }
        return null;
    }

    fn finishBlockReconciliation(game: *Game) void {
        const world = &game.world.?;
        const interaction = &game.block_interaction;
        if (interaction.pending) |*pending| if (pending.tree_terrain) |terrain| {
            const coords, _ = world_module.splitBlockCoords(terrain.root);
            // An evicted replica cannot authorize another action at this root.
            if (world.getChunk(coords) == null or world.getChunk(coords).?.chunk_revision >= terrain.revision) pending.tree_terrain = null;
        };
        interaction.finishReconciliation(world.pending_operations.items);
    }

    fn queueTreeAction(game: *Game, action: tree_commands.Action, inventory_revision: ?u64) void {
        const position = game.engine.active_scene.?.camera.position;
        game.block_interaction.queueTreeAction(.{
            .action = action,
            .viewpoint = .{ position[0], position[1], position[2] },
            .player = if (inventory_revision) |revision| .{ .id = game.player_id, .inventory_revision = revision } else null,
        });
        game.clearBlockFocus();
    }

    fn updatePlayerBlockTool(game: *Game) void {
        const interaction = &game.block_interaction;
        const world = if (game.world) |*world| world else return;
        game.finishBlockReconciliation();
        const camera = game.engine.active_scene.?.camera;
        const mode = game.blockMode();
        const aim = block_targeting.castForMode(world, camera.position, camera.forwardDirection(), mode) catch null;
        const hit = game.reachableContainerHit(aim);
        const tree_action: ?tree_commands.Action = if (interaction.inventory == .sapling)
            (if (aim) |value| (if (value.plantingTarget(world.layout, camera.position)) |root| .{ .plant = root } else null) else null)
        else
            treeActionAt(world, hit);
        // An existing hold owns the press until completion or cancellation.
        if (interaction.holding) |*hold| if (hold.operation == .tree) {
            const tree = hold.operation.tree;
            if (interaction.inventory != tree.action.expectedHand() or interaction.inventory_revision != tree.inventory_revision or tree_action == null or !std.meta.eql(tree.action, tree_action.?)) {
                interaction.cancelHold();
                return;
            }
            if (hold.advance(game.engine.frame_delta)) game.queueTreeAction(tree.action, tree.inventory_revision);
            return;
        };
        if (game.warehouse_tool.hold != null and game.updatePlayerWarehouseTool(hit)) return;
        if (game.updatePlayerWorkbenchTool(hit) or game.updatePlayerWarehouseTool(hit)) return;
        if (game.updatePlayerGathererTool(hit)) return;
        if (tree_action != null and tree_action.? == .take and interaction.inventory != null) {
            interaction.cancelHold();
            return;
        }
        const target = if (aim) |value| value.terrainTarget(world.layout, camera.position, mode, block_targeting.reach) else null;
        if (interaction.inventory != null and target != null and world.logPileAt(target.?) != null) {
            interaction.cancelHold();
            return;
        }
        if (interaction.requested) |source| {
            interaction.requested = null;
            // Observer edits may still be reconciling when returning to the player.
            if (interaction.pending != null or world.pending_operations.items.len != 0) return;
            if (tree_action) |action| {
                if (interaction.inventory == action.expectedHand()) {
                    interaction.holding = .{
                        .source = source,
                        .operation = .{ .tree = .{ .action = action, .inventory_revision = interaction.inventory_revision } },
                    };
                    return;
                }
            }
            if (interaction.inventory == .sapling) {
                if (hit != null) game.block_action_error.show(tree_tool.aim_at_soil, game.engine.time);
                return;
            }
            const block = target orelse return;
            const coords, const local = world_module.splitBlockCoords(block);
            const chunk = world.getChunk(coords) orelse return;
            _ = local;
            const physical = world.reader().get(.{ block[0], block[1], block[2] }) orelse return;
            if (interaction.inventory == null and physical.miningPolicy() == .forbidden) {
                const cell: block_rules.Cell = .{ block[0], block[1], block[2] };
                game.showBlockEditError(.{ .status = .constraint_violation, .failure = .{
                    .reason = if (world.reader().isImmutable(cell)) .immutable_cell else .mining_forbidden,
                    .subject = cell,
                } });
                return;
            }
            interaction.holding = .{
                .source = source,
                .operation = .{ .terrain = .{
                    .block = block,
                    .action = if (interaction.inventory) |material| .{ .put = material } else .remove,
                    .blueprint = if (interaction.inventory != null) (if (world.blueprints.targetAt(block)) |planned_target| .{ .instance_id = planned_target.instance_id, .cell_index = planned_target.cell_index } else null) else null,
                    .player = .{ .id = game.player_id, .expected_sequence = chunk.cell_changes.sequence, .inventory_revision = interaction.inventory_revision },
                } },
                .material = physical,
            };
            // The press happened during this frame; its preceding delta is not work.
            return;
        }
        const hold = if (interaction.holding) |*hold| hold else return;
        var operation = hold.operation.terrain;
        if (target == null or !std.meta.eql(target.?, operation.block)) {
            interaction.cancelHold();
            return;
        }
        const coords, const local = world_module.splitBlockCoords(operation.block);
        const chunk = world.getChunk(coords) orelse {
            interaction.cancelHold();
            return;
        };
        const held_cell = operation.block;
        const physical = world.reader().get(.{ held_cell[0], held_cell[1], held_cell[2] });
        if (!chunk.cell_changes.unchangedSince(transformations.index(local), operation.player.?.expected_sequence) or physical == null or physical.? != hold.material) {
            interaction.cancelHold();
            return;
        }
        if (operation.action == .put) if (game.player) |*player| {
            if (terrain_collision.overlapsBlock(player.body, player.position, game.layout(), operation.block)) {
                interaction.cancelHold();
                return;
            }
        };
        if (!hold.advance(game.engine.frame_delta)) return;

        if (operation.action == .put and operation.action.put == .food_crate) {
            operation.crate = game.heldFood(game.foodTick()) orelse {
                interaction.cancelHold();
                return;
            };
        }
        const result = world.tryOperation(operation);
        interaction.completePrediction(result);
        if (result.status != .success) {
            game.showBlockEditError(result);
            return;
        }
        if (game.player) |*player| player.terrainChanged();
        game.clearBlockFocus();
        game.markChunksAroundBlockDirty(operation.block);
    }

    fn toggleBlockMode(game: *Game) void {
        game.block_mode = if (game.block_mode == .removing) .putting else .removing;
        game.clearBlockFocus();
        std.debug.print("block mode: {s}\n", .{@tagName(game.block_mode)});
    }

    fn clearBlockFocus(game: *Game) void {
        game.placement_validation = null;
        game.current_placement_preview = null;
        game.tree_focus = null;
        if (game.engine.active_scene) |scene| {
            scene.highlighted_block = null;
            scene.block_overlays = .{};
        }
    }

    fn updateBlockFocus(game: *Game) void {
        const scene = game.engine.active_scene orelse return;
        scene.highlighted_block = null;
        scene.block_overlays = .{};
        game.tree_focus = null;
        var preview: ?placement_preview.Preview = null;
        defer {
            if (game.world_client) |client| game.tree_inspection.update(client, if (game.tree_focus) |focus| focus.target() else null, game.engine.real_time);
            if (preview) |current| {
                scene.block_overlays = current.overlays(&game.world.?);
            } else {
                game.placement_validation = null;
            }
            if (game.tree_focus) |focus| {
                scene.block_overlays = focus.overlays(if (game.tree_inspection.reply) |*reply| reply else null, &game.world.?);
            }
            game.current_placement_preview = preview;
        }
        const input = game.engine.input_controller;
        if (!input.focused or input.focus_changed) return;
        const world = if (game.world) |*world| world else return;
        const camera = scene.camera;
        const mode = game.blockMode();
        const aim = (block_targeting.castForMode(world, camera.position, camera.forwardDirection(), mode) catch return) orelse return;
        if (game.reachableContainerHit(aim)) |hit| {
            const warehouse = world.warehouseOccupancy(hit.block);
            if (hit.log_pile != null or world.workbenchOccupancy(hit.block).target() != null or warehouse == .cargo or warehouse == .member) {
                scene.highlighted_block = hit.block;
                return;
            }
        }
        if (game.control_mode == .player and game.block_interaction.inventory == .sapling) {
            game.tree_focus = if (aim.plantingTarget(world.layout, camera.position)) |root|
                .{ .planting = root }
            else if (game.reachableContainerHit(aim) != null)
                .invalid_face
            else
                null;
            return;
        }
        const block = aim.terrainTarget(world.layout, camera.position, mode, block_targeting.reach) orelse return;
        if (mode == .removing) {
            scene.highlighted_block = block;
            if (world.livingTreeAt(block)) |record| game.tree_focus = tree_tool.Focus.tree(record);
            return;
        }
        const now = game.foodTick();
        const material = game.heldMaterialAt(now) orelse return;
        const crate = game.heldFood(now);
        if (game.placement_validation == null or
            !std.meta.eql(game.placement_validation.?.block, block) or
            game.placement_validation.?.material != material or
            !std.meta.eql(game.placement_validation.?.crate, crate) or
            !game.placement_validation.?.window.isCurrent(world))
        {
            game.placement_validation = .{
                .block = block,
                .material = material,
                .crate = crate,
                .window = world.validationWindow(block),
                .result = world.previewOperation(.{
                    .block = block,
                    .action = .{ .put = material },
                    .crate = crate,
                    .blueprint = if (world.blueprints.targetAt(block)) |target| .{ .instance_id = target.instance_id, .cell_index = target.cell_index } else null,
                }),
            };
        }
        preview = .{ .block = block, .material = material, .result = game.placement_validation.?.result };
        if (game.player) |*player| preview.?.overlaps_player = terrain_collision.overlapsBlock(player.body, player.position, game.layout(), block);
    }

    fn queueBlockAction(game: *Game, action: BlockAction) void {
        if (game.control_mode != .spectator) return;
        // Commands capture the active mode at press time, like their material.
        if ((action == .place) != (game.block_mode == .putting)) return;
        if (game.tool_commands.items.len >= 64) {
            game.block_action_error.show("Too many pending edits. Try again shortly.", game.engine.time);
            return;
        }
        game.tool_commands.append(game.allocator, action) catch |err| {
            std.debug.print("can't queue block edit: {s}\n", .{@errorName(err)});
        };
    }

    fn editBlockInView(game: *Game, action: BlockAction) void {
        const world = if (game.world) |*world| world else return;
        if (game.block_interaction.pending) |pending| {
            if (pending.tree_action != null and pending.request_id == null) return;
        }
        world.last_edit_result = null;
        const camera = game.engine.active_scene.?.camera;
        const mode: block_targeting.Mode = if (action == .place) .putting else .removing;
        const aim = (block_targeting.castForMode(world, camera.position, camera.forwardDirection(), mode) catch {
            if (DEBUG) std.debug.print("can't target block: chunks aren't received yet\n", .{});
            return;
        }) orelse return;
        if (game.reachableContainerHit(aim)) |hit| {
            if (hit.log_pile != null) return;
            if (action == .remove) if (hit.living_trunk) |tree| {
                if (game.block_interaction.pending == null and game.world_client != null) {
                    game.queueTreeAction(.{ .fell = tree }, null);
                    game.flushBlockOperations();
                }
                return;
            };
            if (game.workbenchTarget(hit)) |target| {
                const transfer = game.previewWorkbenchTransfer(target, if (action == .place) action.place else null) orelse return;
                game.submitWorkbenchTransfer(transfer, null);
                return;
            }
            if (game.editWarehouseInView(hit, action)) return;
        }
        const edited_block = aim.terrainTarget(world.layout, camera.position, mode, block_targeting.reach) orelse return;
        if (action == .place) if (game.player) |*player| {
            if (terrain_collision.overlapsBlock(player.body, player.position, game.layout(), edited_block)) {
                game.block_action_error.show(block_diagnostics.player_overlap_message, game.engine.time);
                return;
            }
        };
        const result = world.tryOperation(.{ .block = edited_block, .blueprint = if (action == .place) (if (world.blueprints.targetAt(edited_block)) |target| .{ .instance_id = target.instance_id, .cell_index = target.cell_index } else null) else null, .action = switch (action) {
            .remove => .remove,
            .place => |material| .{ .put = material },
        } });
        if (result.status != .success) {
            game.showBlockEditError(result);
            return;
        }
        if (game.player) |*player| player.terrainChanged();

        if (DEBUG) {
            std.debug.print("{s} block {any}\n", .{ @tagName(action), edited_block });
        }

        game.markChunksAroundBlockDirty(edited_block);
    }

    fn showBlockEditError(game: *Game, result: world_module.EditResult) void {
        var buffer: [block_diagnostics.message_capacity]u8 = undefined;
        if (block_diagnostics.errorMessageForResult(result, &buffer)) |message| {
            game.block_action_error.show(message, game.engine.time);
        }
    }

    /// Invalidates the edited chunk and face neighbors touched by a boundary edit.
    fn markChunksAroundBlockDirty(game: *Game, block: [3]u32) void {
        const chunk_coords, const local = world_module.splitBlockCoords(block);

        game.markMiniatureChunkDirty(game.layout().encodeChunkCoords(chunk_coords));
        game.markPackedChunkDirty(game.layout().encodeChunkCoords(chunk_coords));
        game.markConstructionChunkAndNeighborsDirty(chunk_coords);
        game.markChunkDirtyIfLoaded(chunk_coords);

        for (std.enums.values(Side)) |side| {
            const i = @backingInt(side);
            if (local[i / 2] != (if (i % 2 == 0) @as(u5, 0) else consts.CHUNK_SIZE - 1)) continue;
            const neighbor = world_module.adjacentChunk(game.layout(), chunk_coords, side) orelse continue;
            game.markChunkDirtyIfLoaded(neighbor);
        }
    }

    /// Compare the reconciled occupancy, including pending local edits. A snapshot
    /// without changed boundary planes cannot change a neighboring chunk's faces.
    fn markChunkSnapshotDirty(game: *Game, chunk_coords: ChunkCoords, previous: ?world_engine.BoundaryMasks) void {
        game.markMiniatureChunkDirty(game.layout().encodeChunkCoords(chunk_coords));
        game.markPackedChunkDirty(game.layout().encodeChunkCoords(chunk_coords));
        game.markConstructionChunkAndNeighborsDirty(chunk_coords);
        game.markChunkDirtyIfLoaded(chunk_coords);
        const updated = game.world.?.getChunk(chunk_coords).?.boundaries;
        for (std.enums.values(Side)) |side| {
            const i = @backingInt(side);
            if (previous) |masks| {
                if (std.meta.eql(masks[i], updated[i])) continue;
            }
            if (world_module.adjacentChunk(game.layout(), chunk_coords, side)) |coords| game.markChunkDirtyIfLoaded(coords);
        }
    }

    /// Loading or dropping a local surface extraction dependency can affect every face neighbor.
    fn markChunkAndNeighborsDirty(game: *Game, chunk_coords: ChunkCoords) void {
        game.markChunkDirtyIfLoaded(chunk_coords);
        for (std.enums.values(Side)) |side| {
            if (world_module.adjacentChunk(game.layout(), chunk_coords, side)) |coords| game.markChunkDirtyIfLoaded(coords);
        }
    }

    fn markChunkDirtyIfLoaded(game: *Game, chunk_coords: ChunkCoords) void {
        const chunk_id = game.layout().encodeChunkCoords(chunk_coords);
        if (game.loaded_chunk_ids.contains(chunk_id)) {
            game.dirty_chunk_ids.put(game.allocator, chunk_id, {}) catch @panic("OOM");
        }
    }

    fn markMiniatureChunkDirty(game: *Game, id: u32) void {
        if (!game.loaded_chunk_ids.contains(id)) return;
        game.miniature_revision +%= 1;
        game.miniature_dirty_chunks.put(game.allocator, id, game.miniature_revision) catch @panic("OOM");
    }

    fn markConstructionChunkAndNeighborsDirty(game: *Game, coords: ChunkCoords) void {
        game.markConstructionChunkDirty(game.layout().encodeChunkCoords(coords));
        for (std.enums.values(Side)) |side| {
            if (world_module.adjacentChunk(game.layout(), coords, side)) |neighbor| game.markConstructionChunkDirty(game.layout().encodeChunkCoords(neighbor));
        }
    }

    fn markConstructionChunkDirty(game: *Game, id: u32) void {
        if (!game.loaded_chunk_ids.contains(id)) return;
        game.miniature_revision +%= 1;
        game.construction_dirty_chunks.put(game.allocator, id, game.miniature_revision) catch @panic("OOM");
    }

    fn includeConstructionPortion(context: *const anyopaque, id: u32, instance: @import("blueprint_runtime.zig").Instance) bool {
        const game: *const Game = @ptrCast(@alignCast(context));
        if (!game.loaded_chunk_ids.contains(id)) return false;
        const group_slot = instance.groupIndex(id) orelse return false;
        const group = instance.target_groups[group_slot];
        if (game.construction_cache.portionReady(id, instance, group.terrain_revision)) return false;
        // Prepare dynamic removal in the same upload batch as the matching
        // static replacement. Neither layer changes if preparation/upload fails.
        if (game.construction_handoff_stamps.get(id)) |stamp| if (game.construction_cache.portionReadyForGeometry(id, instance, group.terrain_revision, stamp)) return false;
        return true;
    }

    fn rebuildConstructionChunks(game: *Game) bool {
        const grid = game.engine.active_scene.?.voxel_grid;
        var selection_count: usize = 0;
        var loaded = game.loaded_chunk_ids.keyIterator();
        while (loaded.next()) |id| {
            for (game.world.?.blueprints.chunkInstances(id.*)) |instance_id| {
                const instance = game.world.?.blueprints.instances.get(instance_id) orelse continue;
                if (instance.groupIndex(id.*) != null and !game.construction_cache.hasStaticSelection(id.*, instance)) selection_count += 1;
            }
            const coords = game.layout().decodeChunkId(id.*);
            const current = game.construction_cache.geometryStamp(id.*) orelse continue;
            if (game.world.?.hasPendingSurfaceDependency(coords)) continue;
            if (grid.certifyInstalledGeometry(coords, .terrain, current)) _ = game.construction_cache.geometryInstalled(id.*, current);
        }
        game.construction_cache.reserveStaticSelections(game.allocator, selection_count) catch return false;
        game.construction_handoff_stamps.clearRetainingCapacity();
        game.construction_handoff_stamps.ensureTotalCapacity(game.allocator, @intCast(grid.chunks_to_upload.items.len)) catch return false;
        for (grid.chunks_to_upload.items) |upload| {
            if (upload.layer != .terrain) continue;
            const id = game.layout().encodeChunkCoords(upload.chunk_coords);
            const current = game.construction_cache.geometryStamp(id) orelse continue;
            if (std.meta.eql(current, upload.geometry_stamp)) game.construction_handoff_stamps.putAssumeCapacity(id, current);
        }
        var ready = true;
        var iterator = game.construction_dirty_chunks.iterator();
        while (iterator.next()) |entry| {
            const id = entry.key_ptr.*;
            if (!game.loaded_chunk_ids.contains(id)) {
                _ = game.construction_dirty_chunks.remove(id);
                continue;
            }
            if (!constructionChunkAvailable(game, id)) {
                ready = false;
                continue;
            }
            var surface = construction_geometry.buildChunk(game.allocator, &game.world.?, id, .{ .context = game, .include = includeConstructionPortion }) catch {
                ready = false;
                continue;
            };
            const stamp: construction_stream.GeometryStamp = .{
                .subscription_id = game.chunk_subscriptions.get(id) orelse 0,
                .surface_revision = entry.value_ptr.*,
                .composition_revision = if (game.construction_cache.geometryStamp(id)) |data| data.composition_revision else 0,
            };
            grid.tryAppendChunk(.{ .chunk_coords = game.layout().decodeChunkId(id), .layer = .construction, .geometry_stamp = stamp, .chunk_surface_data = surface }) catch {
                surface.deinit(game.allocator);
                ready = false;
                continue;
            };
            _ = game.construction_dirty_chunks.remove(id);
        }
        return ready;
    }

    fn finishConstructionGeometry(game: *Game) void {
        const grid = game.engine.active_scene.?.voxel_grid;
        var loaded = game.loaded_chunk_ids.keyIterator();
        while (loaded.next()) |id| {
            if (grid.installedGeometry(game.layout().decodeChunkId(id.*), .terrain)) |stamp| {
                _ = game.construction_cache.geometryInstalled(id.*, stamp);
            }
            for (game.world.?.blueprints.chunkInstances(id.*)) |instance_id| {
                const instance = game.world.?.blueprints.instances.get(instance_id) orelse continue;
                if (instance.groupIndex(id.*)) |slot| if (game.construction_cache.portionReady(id.*, instance, instance.target_groups[slot].terrain_revision)) {
                    game.construction_cache.selectStaticAssumeCapacity(id.*, instance);
                };
            }
        }
    }

    fn retireConstructionSources(game: *Game) void {
        const state = &game.world.?.blueprints;
        if (state.cleanup_head >= state.cleanup_queue.items.len) return;
        const instance_id = state.cleanup_queue.items[state.cleanup_head];
        const instance = state.instances.get(instance_id) orelse {
            state.cleanup_head += 1;
            return;
        };
        for (instance.box_chunks) |id| {
            if (!game.loaded_chunk_ids.contains(id)) continue;
            if (!game.construction_cache.instanceAvailable(id, instance)) return;
            const visible = getChunkDistance(game.layout(), id, game.engine.active_scene.?.camera.chunk) <= game.render_radius;
            if (visible) if (instance.groupIndex(id)) |slot| {
                if (!game.construction_cache.portionReady(id, instance, instance.target_groups[slot].terrain_revision)) return;
            };
        }
        const budget = @min(@as(usize, 4), instance.box_chunks.len - instance.cleanup_cursor);
        // Cleanup may remove pending entries when retirement skipped final
        // progress. Refresh only the sources in this bounded cleanup batch.
        if (instance.remaining != 0) for (instance.box_chunks[instance.cleanup_cursor..][0..budget]) |id| game.markMiniatureChunkDirty(id);
        state.cleanup(game.allocator, budget);
        if (!state.instances.contains(instance_id)) _ = game.construction_cache.forgetSite(instance_id);
    }

    fn queueConstructionEviction(game: *Game, id: u64) void {
        if (game.construction_evictions.contains(id)) return;
        game.construction_eviction_order.ensureUnusedCapacity(game.allocator, 1) catch @panic("OOM");
        const entry = game.construction_evictions.getOrPut(game.allocator, id) catch @panic("OOM");
        entry.value_ptr.* = false;
        game.construction_eviction_order.appendAssumeCapacity(id);
    }

    fn needsConstructionSource(game: *const Game, instance: @import("blueprint_runtime.zig").Instance) bool {
        for (instance.box_chunks) |id| if (game.chunk_subscriptions.contains(id) or game.loaded_chunk_ids.contains(id)) return true;
        for (game.world.?.pending_operations.items) |pending| if (pending.operation.blueprint) |target| {
            if (target.instance_id == instance.id) return true;
        };
        return false;
    }

    fn evictConstructionSources(game: *Game) void {
        if (game.construction_eviction_head >= game.construction_eviction_order.items.len) return;
        const id = game.construction_eviction_order.items[game.construction_eviction_head];
        const started = game.construction_evictions.getPtr(id).?;
        const state = &game.world.?.blueprints;
        const instance = state.instances.get(id) orelse {
            _ = game.construction_cache.forgetSite(id);
            game.finishConstructionEviction(id);
            return;
        };
        const needed = game.needsConstructionSource(instance);
        if (!started.* and needed) {
            game.finishConstructionEviction(id);
            return;
        }
        started.* = true;
        game.construction_cache.beginEviction(id);
        const identity = game.construction_cache.siteIdentity(id);
        // A dependency can arrive while a large source is being evicted. Queue
        // its resync before the final allocation-free removal, so queue pressure
        // cannot lose the only retained descriptor needed to retry afterward.
        if (needed and instance.box_chunks.len - instance.cleanup_cursor <= 4) {
            if (identity) |value| game.construction_cache.requestSnapshot(game.allocator, value) catch return;
        }
        if (state.evictCachedInstance(game.allocator, id, 4)) {
            if (identity) |value| game.construction_cache.endEviction(game.allocator, value, needed) catch return;
            game.finishConstructionEviction(id);
        }
    }

    fn finishConstructionEviction(game: *Game, id: u64) void {
        _ = game.construction_evictions.remove(id);
        game.construction_eviction_head += 1;
        if (game.construction_eviction_head == game.construction_eviction_order.items.len) {
            game.construction_eviction_order.clearRetainingCapacity();
            game.construction_eviction_head = 0;
        }
    }

    /// Camera-independent source resolution only runs for changed chunks.
    fn collectMiniatureCells(game: *Game, id: u32) ![]const blueprint_renderer.MiniatureCell {
        game.miniature_cells.clearRetainingCapacity();
        const world = &game.world.?;
        const targets = world.blueprints.chunkTargets(id);
        try game.miniature_cells.ensureTotalCapacity(game.allocator, targets.len);
        for (targets) |block| {
            const target = world.blueprints.targetAt(block) orelse continue;
            if (world.isBlockSolid(block) catch false) continue;
            const local = world_module.splitBlockCoords(block)[1];
            game.miniature_cells.appendAssumeCapacity(.{ .local = .{ local[0], local[1], local[2] }, .material = @backingInt(target.material) });
        }
        return game.miniature_cells.items;
    }

    fn updateMiniatureChunks(game: *Game, updater: anytype) void {
        if (game.miniature_dirty_chunks.count() == 0) return;
        var iterator = game.miniature_dirty_chunks.iterator();
        while (iterator.next()) |entry| {
            const id = entry.key_ptr.*;
            const revision = entry.value_ptr.*;
            if (!game.loaded_chunk_ids.contains(id)) {
                _ = game.miniature_dirty_chunks.remove(id);
                continue;
            }
            const cells = game.collectMiniatureCells(id) catch {
                game.blueprintRenderLimit();
                continue;
            };
            updater.replace(id, game.layout().decodeChunkId(id), revision, cells) catch {
                // Keep this latest obligation, but allow other shrinking sources
                // to release capacity. Retry failures on the next world update.
                game.blueprintRenderLimit();
                continue;
            };
            _ = game.miniature_dirty_chunks.remove(id);
        }
    }

    fn rebuildMiniatureChunks(game: *Game) void {
        if (game.blueprint_renderer) |*renderer| {
            const Upload = struct {
                renderer: *blueprint_renderer.Renderer,
                gctx: *@import("engine").zgpu.GraphicsContext,

                fn replace(self: @This(), id: u32, coords: ChunkCoords, revision: u64, cells: []const blueprint_renderer.MiniatureCell) !void {
                    try self.renderer.replaceMiniatureChunk(self.gctx, id, coords, revision, cells);
                }
            };
            game.updateMiniatureChunks(Upload{ .renderer = renderer, .gctx = game.engine.gctx });
        }
    }

    fn markPackedChunkDirty(game: *Game, id: u32) void {
        if (!game.loaded_chunk_ids.contains(id)) return;
        if (!game.packed_cache.chunks.contains(id)) {
            _ = game.packed_cache.installPallets(game.allocator, id, game.chunk_subscriptions.get(id) orelse 0, 0, &.{}) catch return;
        }
        game.packed_cache.mark(id);
    }

    fn packedPalletMaterial(context: ?*const anyopaque, cell: [3]u32) ?voxel_chunk_module.BlockType {
        const world: *const World = @ptrCast(@alignCast(context.?));
        const coords, const local = world_module.splitBlockCoords(cell);
        const chunk = world.getChunk(coords) orelse return null;
        return chunk.content.getBlock(local);
    }

    fn flushPackedChanges(game: *Game) void {
        const cache = &game.world.?.warehouses;
        var index: usize = 0;
        while (index < cache.visual_changes.items.len) {
            const identity = cache.visual_changes.items[index];
            const entry = cache.objects.getPtr(identity) orelse {
                _ = cache.visual_changes.swapRemove(index);
                continue;
            };
            const reference: warehouse_stream.Reference = .{ .identity = identity, .geometry = entry.geometry };
            if (entry.needed() and !entry.retired) {
                game.packed_cache.retainObject(game.allocator, game.layout(), reference) catch {
                    index += 1;
                    continue;
                };
            } else game.packed_cache.releaseObject(game.layout(), reference);
            entry.visual_queued = false;
            _ = cache.visual_changes.swapRemove(index);
        }
    }

    fn updatePackedChunks(game: *Game, updater: anytype) void {
        const world = &game.world.?;
        game.flushPackedChanges();
        game.packed_cache.syncWorkbenches(game.allocator, game.layout(), &world.workbenches);
        game.packed_extra_pallets.ensureTotalCapacity(game.allocator, world.pending_operations.items.len) catch return;
        var iterator = game.packed_cache.chunks.iterator();
        while (iterator.next()) |entry| {
            const id = entry.key_ptr.*;
            const chunk = entry.value_ptr;
            if (!chunk.hasSources() and world.logPilesInChunk(id).len == 0) {
                if (chunk.uploaded) updater.remove(@as(u64, id) + 1);
                game.packed_cache.remove(game.allocator, id);
                continue;
            }
            if (!chunk.dirty) continue;
            const piles = world.logPilesInChunk(id);
            game.packed_extra_pallets.clearRetainingCapacity();
            for (world.pending_operations.items) |pending| {
                if (pending.operation.action != .put or pending.operation.action.put != .pallet) continue;
                const coords, const local = world_module.splitBlockCoords(pending.operation.block);
                if (game.layout().encodeChunkCoords(coords) != id) continue;
                game.packed_extra_pallets.appendAssumeCapacity(transformations.index(local));
            }
            var geometry = packed_geometry.buildSources(game.allocator, &world.warehouses, &world.workbenches, chunk, game.layout(), id, game.packed_extra_pallets.items, .{ .context = world, .material_at = packedPalletMaterial }, piles) catch continue;
            defer geometry.deinit(game.allocator);
            if (geometry.bytes() == 0) {
                if (chunk.uploaded) updater.remove(@as(u64, id) + 1);
                chunk.uploaded = false;
                chunk.dirty = false;
                continue;
            }
            updater.replace(@as(u64, id) + 1, geometry.source(game.layout().decodeChunkId(id), chunk.revision)) catch {
                if (!game.packed_capacity_warning) std.debug.print("packed cargo source capacity reached; retaining latest source for retry\n", .{});
                game.packed_capacity_warning = true;
                continue;
            };
            chunk.dirty = false;
            chunk.uploaded = true;
        }
    }

    fn rebuildPackedChunks(game: *Game) void {
        const Upload = struct {
            scene: *Scene,
            gctx: *zgpu.GraphicsContext,

            fn replace(self: @This(), id: u64, source: @import("engine").packed_renderer.Source) !void {
                try self.scene.packed_renderer.upsertSource(self.gctx, id, source);
            }

            fn remove(self: @This(), id: u64) void {
                self.scene.packed_renderer.removeSource(self.gctx, id);
            }
        };
        game.updatePackedChunks(Upload{ .scene = game.engine.active_scene.?, .gctx = game.engine.gctx });
    }

    fn deinitMiniatureState(game: *Game) void {
        game.packed_cache.deinit(game.allocator);
        game.packed_extra_pallets.deinit(game.allocator);
        game.construction_cache.deinit(game.allocator);
        game.regional_jobs.deinit(game.allocator);
        game.cargo_render_instances.deinit(game.allocator);
        game.food_render_instances.deinit(game.allocator);
        game.blueprint_visible_chunks.deinit(game.allocator);
        game.miniature_cells.deinit(game.allocator);
        game.miniature_dirty_chunks.deinit(game.allocator);
        game.construction_dirty_chunks.deinit(game.allocator);
        game.construction_evictions.deinit(game.allocator);
        game.construction_eviction_order.deinit(game.allocator);
        game.construction_handoff_stamps.deinit(game.allocator);
        game.package_pending_cells.deinit(game.allocator);
    }

    /// Run once after edits, responses, and camera loading, before the frame's GPU upload.
    fn rebuildDirtyChunks(game: *Game) void {
        for (game.world.?.changed_road_chunks.items) |id| game.markChunkDirtyIfLoaded(game.layout().decodeChunkId(id));
        game.world.?.changed_road_chunks.clearRetainingCapacity();
        const voxel_grid = game.engine.active_scene.?.voxel_grid;
        const world = &game.world.?;
        var iterator = game.dirty_chunk_ids.keyIterator();
        while (iterator.next()) |chunk_id| {
            const coords = game.layout().decodeChunkId(chunk_id.*);
            const chunk = world.getChunk(coords) orelse {
                _ = game.dirty_chunk_ids.remove(chunk_id.*);
                continue;
            };
            // Retained blocks may still receive neighbor changes during a handoff.
            _ = game.surface_versions.remove(chunk_id.*);
            var geometry: voxel_chunk_module.ChunkSurfaceData = .{};
            if (chunk.content == .blocks and !chunk.flags.is_unreachable) {
                var climate: world_engine.ClimateMap = @splat(@splat(.temperate));
                if (game.world_data) |service| service.preparedGenerator().fillClimateMap(.{ coords[0], coords[1] }, &climate);
                geometry = world_engine.tryExtractChunkGeometryWithClimate(game.allocator, chunk, game.surfaceNeighbors(coords), &climate) catch continue;
            }
            voxel_grid.tryAppendChunk(.{
                .chunk_coords = coords,
                .chunk_surface_data = geometry,
                .geometry_stamp = game.construction_cache.geometryStamp(chunk_id.*) orelse .{},
            }) catch {
                geometry.deinit(game.allocator);
                continue;
            };
            _ = game.dirty_chunk_ids.remove(chunk_id.*);
        }
    }
    fn surfaceNeighbors(game: *const Game, coords: ChunkCoords) world_engine.BoundaryMasks {
        const cached = game.boundary_snapshots.get(game.layout().encodeChunkCoords(coords));
        // A missing dependency is temporarily air. Service snapshots normally supply
        // every plane with the blocks, including neighbors beyond the local core.
        var neighbors: world_engine.BoundaryMasks = if (cached) |snapshot| snapshot.masks else @splat(.{});
        for (std.enums.values(Side)) |side| {
            if (game.localSurfaceNeighbor(coords, side)) |neighbor| {
                neighbors[@backingInt(side)] = neighbor.boundaries[@backingInt(side.getOpposite())];
            }
        }
        return neighbors;
    }

    fn localSurfaceNeighbor(game: *const Game, coords: ChunkCoords, side: Side) ?*const WorldChunk {
        const adjacent = world_module.adjacentChunk(game.layout(), coords, side) orelse return null;
        const adjacent_id = game.layout().encodeChunkCoords(adjacent);
        // A demoted neighbor may retain blocks for its display, but those blocks
        // no longer receive updates. Its authoritative fallback plane is newer.
        if (game.chunk_modes.get(adjacent_id) == .surface or !game.world.?.extractionSourceValid(adjacent_id)) return null;
        return game.world.?.chunks.getPtr(adjacent_id);
    }
};

/// Consumes the response, including stale and evicted snapshots. Acknowledgements are
/// independent of subscription lifetime so pending edits can always be retired.
fn applyChunkResponse(world: *World, subscriptions: *const std.AutoHashMapUnmanaged(u32, u64), response: ChunkResponse) bool {
    if (response.operation) |result| world.acknowledgeOperationResult(result.request_id, result.status);
    const token = subscriptions.get(world.layout.encodeChunkCoords(response.coords));
    if (token == null or token != response.subscription_id) {
        response.deinit(world.allocator);
        return false;
    }
    if (response.data != .blocks) {
        response.deinit(world.allocator);
        return false;
    }
    world.insertChunk(response.coords, response.data.blocks.chunk) catch {
        response.deinit(world.allocator);
        return false;
    };
    var consumed = response;
    consumed.data = .acknowledgement;
    consumed.deinit(world.allocator);
    return true;
}

const BlockAction = union(enum) {
    remove,
    place: voxel_chunk_module.BlockType,
};

fn initWorld(game: *Game) !void {
    const generator = if (game.persistence_store) |store| try savedGenerator(store.descriptor) else world_generator.WorldGenerator{ .natural = .{ .seed = 12345 } };
    game.world_data = if (game.persistence_store) |store|
        try WorldDataService.createPersistentRealtime(game.engine.io, game.allocator, game.engine.active_scene.?.layout, generator, store, .{})
    else
        try WorldDataService.createRealtime(game.engine.io, game.allocator, game.engine.active_scene.?.layout, generator);
    game.world = try World.init(game.allocator, game.engine.active_scene.?.layout);
    game.world.?.playable_y_inset = game.world_data.?.preparedGenerator().playableYInset();
    game.world.?.immutable_floor = .{ .context = game.world_data.?.preparedGenerator(), .immutable_at = canonicalFloorAt };
    game.world.?.pending_operation_limit = 256;
    game.world_client = try game.world_data.?.createClient();
}

fn canonicalFloorAt(context: *const anyopaque, block: [3]u32) bool {
    const generator: *const world_generator.PreparedWorldGenerator = @ptrCast(@alignCast(context));
    return block[2] < generator.deeprockThickness(block[0], block[1]);
}

fn savedGenerator(bytes: []const u8) !world_generator.WorldGenerator {
    const descriptor = try persistence_format.decodeDescriptor(bytes);
    return switch (descriptor.generator_id) {
        persistence_format.generator_id => switch (descriptor.generator_version) {
            persistence_format.generator_version => switch (try persistence_format.decodeGeneratorSettings(descriptor.settings)) {
                .flat => .{ .flat_seeded = descriptor.seed },
                .natural => |settings| .{ .natural = .{ .seed = descriptor.seed, .settings = settings } },
            },
            else => error.UnsupportedVersion,
        },
        else => error.UnsupportedGenerator,
    };
}

fn openSelectedWorld(init: std.process.Init, options: persistence_launch.Options, path: [:0]const u8) !persistence_storage.Store {
    if (options.mode == .open) return persistence_storage.Store.open(init.gpa, path, .{});
    var uuid: [16]u8 = undefined;
    try init.io.randomSecure(&uuid);
    const settings = persistence_format.encodeNaturalSettings(.{});
    const descriptor = try persistence_format.encodeDescriptor(init.gpa, .{
        .dimensions = consts.WORLD_SETTINGS.size_in_chunks,
        .generator_id = persistence_format.generator_id,
        .generator_version = persistence_format.generator_version,
        .seed = 12345,
        .settings = &settings,
    });
    defer init.gpa.free(descriptor);
    const global = persistence_format.encodeGlobal(.{});
    return persistence_storage.Store.create(init.gpa, path, .{
        .world_uuid = uuid,
        .descriptor = descriptor,
        .global = &global,
        .players = &.{},
        .player_count = 0,
    }, .{});
}

/// Chebyshev distance between the chunk and the camera chunk, in chunks. The x axis wraps.
fn getChunkDistance(layout: *const WorldLayout, chunk_id: u32, camera_chunk_coords: ChunkCoords) u64 {
    const delta = layout.getChunkDelta(layout.decodeChunkId(chunk_id), camera_chunk_coords);
    return @reduce(.Max, @abs(delta));
}

/// Returns neighbors indexed by Side; null items are outside the stored world.
/// Returns null if a neighbor has not been received from the world-data thread yet.
fn getSurroundingChunks(world: *const World, coords: ChunkCoords) ?[6]?WorldChunk {
    var result: [6]?WorldChunk = @splat(null);
    for (std.enums.values(Side)) |side| {
        const neighbor = world_module.adjacentChunk(world.layout, coords, side) orelse continue;
        result[@backingInt(side)] = world.getChunk(neighbor) orelse return null;
    }
    return result;
}

const ChunkBox = struct {
    start: ChunkCoords,
    end: ChunkCoords, // end is inclusive

    pub fn isContainingChunk(self: *const ChunkBox, chunk: ChunkCoords) bool {
        return @reduce(.And, chunk >= self.start) and
            @reduce(.And, chunk <= self.end);
    }
};

fn getBoxAroundChunk(chunk_coords: ChunkCoords, radius: i32) ChunkBox {
    std.debug.assert(radius >= 0);
    const delta: ChunkCoords = @splat(radius);
    // Query only representable coordinates when the camera reaches a signed limit.
    return .{
        .start = chunk_coords -| delta,
        .end = chunk_coords +| delta,
    };
}

fn fitBoxIntoWorld(layout: *const WorldLayout, box: ChunkBox) ChunkBox {
    // X wraps, so only y/z are clipped to the stored world.
    return .{
        .start = @max(box.start, ChunkCoords{ std.math.minInt(i32), 0, 0 }),
        .end = @min(box.end, ChunkCoords{ std.math.maxInt(i32), layout.size_in_chunks[1] - 1, layout.size_in_chunks[2] - 1 }),
    };
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = persistence_launch.parse(args[1..]) catch |err| {
        std.debug.print("Invalid arguments: {s}\n{s}\n", .{ @errorName(err), persistence_launch.usage });
        return err;
    };
    if (options.help) {
        std.debug.print("{s}\n", .{persistence_launch.usage});
        return;
    }
    // Resolve before asset startup changes cwd; opening and creation remain distinct.
    const original_cwd = try std.process.currentPathAlloc(init.io, allocator);
    defer allocator.free(original_cwd);
    const resolved_path = try std.fs.path.resolve(allocator, &.{ original_cwd, options.path });
    defer allocator.free(resolved_path);
    const save_path = try allocator.dupeSentinel(u8, resolved_path, 0);
    defer allocator.free(save_path);
    var store: ?persistence_storage.Store = if (options.mode == .ephemeral) null else openSelectedWorld(init, options, save_path) catch |err| {
        std.debug.print("Cannot {s} world at {s}: {s}. Existing save files are retained.\nUse --create-world PATH only to create a new world.\n", .{ if (options.mode == .create) "create" else "open", save_path, @errorName(err) });
        return err;
    };
    defer if (store) |*saved| saved.deinit();
    if (options.mode == .ephemeral) std.debug.print("Ephemeral world: changes will not be saved.\n", .{});

    const lighting_preset_dir = if (debug_cursor_enabled)
        std.Io.Dir.cwd().openDir(init.io, ".", .{}) catch null
    else
        null;
    defer if (lighting_preset_dir) |directory| directory.close(init.io);

    // Change current working directory to where the executable is located.
    {
        const path = std.process.executableDirPathAlloc(init.io, allocator) catch ".";
        defer allocator.free(path);
        const pathz = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(pathz);
        const result = std.posix.system.chdir(pathz);
        if (result != 0) {
            std.debug.print("Failed to change directory to {s}: {}\n", .{ pathz, result });
            // ignoring error and trying to continue work in the current directory
        }
    }

    var window_context = try WindowContext.init(allocator);
    defer window_context.deinit();

    const game: *Game = try .init(allocator);
    defer game.deinit();
    game.player_id = options.player_id;
    game.persistence_store = if (store) |*saved| saved else null;

    const engine = Engine.init(
        init.io,
        allocator,
        .{
            .window_context = window_context,
            .content_dir = content_dir,
            .zgui = true,
            .lighting_preset_dir = lighting_preset_dir,
        },
        .{
            .argument = game,
            .onUpdate = onUpdate,
            .onRender = onRender,
            .onRenderOverlay3D = onRenderOverlay3D,
            .onRenderWorldOverlay3D = onRenderWorldOverlay3D,
            .onUIKeyPress = onUIKeyPress,
            .onUIMouseButtonPress = onUIMouseButtonPress,
            .onKeyPress = onKeyPress,
            .onKeyRelease = onKeyRelease,
            .onMouseButtonPress = onMouseButtonPress,
            .onMouseButtonRelease = onMouseButtonRelease,
            .onCloseRequest = onCloseRequest,
            .onPauseChanged = onPauseChanged,
            .onGameplayInputChanged = onGameplayInputChanged,
        },
    );
    game.engine = engine;
    game.blueprint_renderer = blueprint_renderer.Renderer.init(engine.gctx, engine.bind_group_layouts.regular.bind_group_layout_handle, engine.gctx.swapchain_descriptor.format);
    game.cargo_renderer = cargo_renderer.Renderer.init(engine.gctx, engine.bind_group_layouts.regular.bind_group_layout_handle, engine.gctx.swapchain_descriptor.format);
    game.food_container_renderer = cargo_renderer.Renderer.initFoodContainers(engine.gctx, engine.bind_group_layouts.regular.bind_group_layout_handle, engine.gctx.swapchain_descriptor.format);
    game.held_block_renderer = held_block.Renderer.init(
        engine.gctx,
        engine.bind_group_layouts.regular.bind_group_layout_handle,
        engine.gctx.swapchain_descriptor.format,
    );
    game.player_skin = try engine.loadTexture(content_dir ++ "/default-skin.png", .{ .srgb = true });
    game.empty_hands_renderer = empty_hands.Renderer.init(
        engine.gctx,
        engine.bind_group_layouts.regular,
        game.player_skin.?,
        engine.texture_sampler,
        engine.gctx.swapchain_descriptor.format,
    );

    const man_model_id = id: {
        const loader = try engine.initLoader("man/man.gltf");
        defer loader.deinit();

        const object = loader.findFirstObjectWithMesh().?;
        break :id try engine.loadModel(&loader, object, .{
            .mesh_y_up = true,
            .animations = &.{"walkLikeMan"},
        });
    };

    const settings: @import("engine").WorldSettings = if (store) |*saved|
        .{ .size_in_chunks = (try persistence_format.decodeDescriptor(saved.descriptor)).dimensions }
    else
        consts.WORLD_SETTINGS;
    const scene = try engine.createScene(settings);
    defer scene.deinit();
    defer game.stopWorkers();

    try initWorld(game);
    const body: terrain_collision.Body = .{};
    const saved_player = game.world_data.?.restoredPlayer(game.player_id);
    const initial_xy: [2]f64 = if (game.world_data.?.preparedGenerator().firstStart()) |start| .{
        @as(f64, @floatFromInt(start[0])) - @as(f64, @floatFromInt(scene.layout.origin_chunk[0])) * consts.CHUNK_SIZE + 0.5,
        @as(f64, @floatFromInt(start[1])) - @as(f64, @floatFromInt(scene.layout.origin_chunk[1])) * consts.CHUNK_SIZE + 0.5,
    } else .{ -2.06, -2.96 };
    const spawn = if (saved_player) |saved|
        try game.world_client.?.resolveRestoredPosition(saved.feet, body)
    else
        try game.world_client.?.findStandingSpace(.{
            .preferred_xy = initial_xy,
            .clearance_size = .{ 2, 2, 3 },
            .support_size = .{ 2 * body.half_width, 2 * body.half_width },
            .search_radius = 8,
        });
    game.player = PlayerController.init(allocator, spawn);
    if (saved_player) |saved| {
        game.player.?.yaw = saved.yaw;
        game.player.?.pitch = saved.pitch;
        game.block_interaction.inventory_revision = saved.inventory_revision;
        game.block_interaction.inventory = if (saved.inventory) |raw| @fromBackingInt(@intCast(raw)) else null;
        game.block_interaction.crate = saved.crate;
        // Fresh controller state discards velocity, climbing, and transient history.
    } else game.player.?.grounded = true;
    game.checkpoint();
    scene.spectator_enabled = false;
    engine.input_controller.cursor_capture = .always;
    game.player.?.applyCamera(scene.camera);
    // edge of the world:
    // scene.camera.updatePosition(.{ -8192.0, -4096.0, 0 });

    // -- Skybox (old) --

    // const skybox_model = try engine.loadSkyBoxModel("skybox/cubemaps_skybox.png");

    // _ = try scene.addSkyBoxObject(.{
    //     .model = skybox_model,
    // });

    // -- Skybox (cubemap) --

    const skybox_cubemap_model = try engine.loadSkyBoxCubemapModel(.{
        "skybox/skybox/right.jpg",
        "skybox/skybox/left.jpg",
        "skybox/skybox/top.jpg",
        "skybox/skybox/bottom.jpg",
        "skybox/skybox/front.jpg",
        "skybox/skybox/back.jpg",
    });

    _ = try scene.setSkyBoxCubemapObject(.{
        .model = skybox_cubemap_model,
    });

    // ---

    const window_block_model = try engine.loadWindowBoxModel("window-block/wb-texture.png");
    _ = window_block_model; // The window-box placement example below is disabled.

    // _ = man_model_id;
    try game.saved_game_objects.put(allocator, "man_1", try scene.addObject(.{
        .model_id = man_model_id,
        .position = .{ -2, 0, 6 },
        .parent = null,
        .animation_name = "walkLikeMan",
    }));

    try game.saved_game_objects.put(allocator, "man_2", try scene.addObject(.{
        .model_id = man_model_id,
        .position = .{ 4, 0, 8 },
        .parent = null,
        .animation_name = "walkLikeMan",
    }));

    // -- Tube data for coordinates --

    var tube_data = try tube.initUnitTube(allocator);
    defer tube_data.deinit(allocator);
    const tube_model = try engine.loadPrimitive(tube_data);

    // -- Coordinates --

    {
        const group = try scene.addGroup();

        try game.saved_game_object_groups.put(allocator, "coordinates", group);

        group.setPosition(.{ 0, 0, 0 });

        const tube_x = try scene.addPrimitiveObject(.{
            .model = tube_model,
            .position = .{ 0.5 + tube.M, 0, 0 },
        });
        tube_x.debug.color = .{ 1, 0, 0, 1 };

        const tube_y = try scene.addPrimitiveObject(.{
            .model = tube_model,
            .position = .{ 0, 0.5 + tube.M, 0 },
        });
        tube_y.setRotation(zmath.quatFromAxisAngle(.{ 0, 0, 1, 0 }, math.pi / 2.0));
        tube_y.debug.color = .{ 0, 1, 0, 1 };

        const tube_z = try scene.addPrimitiveObject(.{
            .model = tube_model,
            .position = .{ 0, 0, 0.5 + tube.M },
        });
        tube_z.setRotation(zmath.quatFromAxisAngle(.{ 0, 1, 0, 0 }, math.pi / 2.0));
        tube_z.debug.color = .{ 0, 0, 1, 1 };

        try group.addObject(tube_x);
        try group.addObject(tube_y);
        try group.addObject(tube_z);
    }

    // -- Light --

    try scene.addDirectionalLight(@import("engine").default_directional_light);
    engine.restoreLightingPreset();

    // -- ZGui --

    zgui_utils.zguiInit(allocator, window_context.window, engine.gctx.device, content_dir);
    defer zgui_utils.zguiDeinit();

    // -- Game loop --

    try engine.runLoop();
}

fn onCloseRequest(_: *Engine, game_opaque: *anyopaque) bool {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    if (game.persistence_store == null or game.close_ready) return true;
    game.beginExit();
    return false;
}

fn onGameplayInputChanged(engine: *Engine, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    game.clearEditInputs();
    game.jump_requested = false;
    if (game.player) |*player| {
        player.resetJumpInput();
        if (!engine.gameplay_input_blocked) player.terrainChanged();
    }
}

fn onPauseChanged(engine: *Engine, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    _ = game.cargo_clock.sample(engine.real_time, engine.paused);
    if (game.world_data) |service| service.setClockPaused(!game.world_clock_ready or engine.paused or game.exit_requested);
}

fn onUpdate(engine: *Engine, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    // The engine prepares initial scene resources before its first update.
    game.startWorldClock();

    if (game.saved_game_objects.get("man_1")) |obj| {
        obj.setRotation(zmath.quatFromRollPitchYaw(0, 0, @floatCast(engine.time)));
    }
    if (game.saved_game_objects.get("man_2")) |obj| {
        obj.setRotation(zmath.quatFromRollPitchYaw(0, 0, @floatCast(-engine.time)));
    }
    // if (game.saved_game_object_groups.get("coordinates")) |group| {
    //     group.setPosition(.{ 0, 0, math.sin(engine.time) * 10 });
    // }

    game.updateWorld();
    game.updateHeldMotion();
}

fn onKeyPress(engine: *Engine, key_params: KeyParams, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    if (!engine.window_context.window.getAttribute(.focused)) return;

    handleKeyPress(game, key_params);
}

fn onUIKeyPress(engine: *Engine, key_params: KeyParams, game_opaque: *anyopaque) bool {
    if (!engine.input_controller.focused or !engine.window_context.window.getAttribute(.focused)) return false;
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    return handleUIKeyPress(game, key_params);
}

fn handleUIKeyPress(game: *Game, key_params: KeyParams) bool {
    if (game.exit_requested) return true;
    if (comptime debug_cursor_enabled) {
        if (game.debug_cursor) {
            if (key_params.key == .F3 or key_params.key == .escape) {
                game.debug_cursor = false;
                game.updateGameplayInputBlock();
            }
            return true;
        }
        if (key_params.key == .F3) {
            if (!game.engine.gameplay_input_blocked and !game.engine.paused and
                game.blueprint_tool.mode == .none and !game.extraction_draft.active())
            {
                game.debug_cursor = true;
                game.updateGameplayInputBlock();
            }
            return true;
        }
    }
    if (game.hand_craft_open) {
        if (key_params.key == .escape) game.closeHandCraft();
        return true;
    }
    const work_shortcut = key_params.key == .x and !key_params.mods.control and !key_params.mods.alt and !key_params.mods.super;
    if (game.extraction_menu_open) {
        if (key_params.key == .escape or (work_shortcut and !key_params.mods.shift)) game.closeExtractionMenu();
        if (key_params.key == .e) game.extraction_key_needs_release = true;
        return true;
    }
    if (game.work_management_open) {
        if (key_params.key == .escape or (work_shortcut and key_params.mods.shift)) game.closeWorkManagement();
        if (key_params.key == .e) game.extraction_key_needs_release = true;
        return true;
    }
    if (game.extraction_draft.active()) {
        switch (key_params.key) {
            .escape => if (game.extraction_draft.stage == .confirmation) game.backToExtractionBox() else game.leaveExtractionDraft(),
            .e => game.extraction_key_needs_release = true,
            .enter, .kp_enter => game.reviewExtractionDraft(),
            .w, .a, .s, .d, .space => return game.extraction_draft.stage == .confirmation,
            else => {},
        }
        return true;
    }
    if (key_params.key == .e and game.extraction_key_needs_release) return true;
    if (game.warehouse_tool.dialog != null) {
        if (key_params.key == .escape) game.closeWarehouseDialog();
        return true;
    }
    if (game.workbench_tool.dialog != null) {
        if (key_params.key == .escape) game.closeWorkbench();
        return true;
    }
    if (game.gatherer_dialog != null) {
        if (key_params.key == .escape) game.closeGatherer();
        return true;
    }
    if (game.construction_inspection != null) {
        if (key_params.key == .escape) game.closeConstructionInspection();
        return true;
    }
    const action: BlueprintTool.Action = switch (key_params.key) {
        .escape => .escape,
        .z => .capture,
        .b => if (key_params.mods.control) .other else .chooser,
        .enter, .kp_enter => .name,
        .r => if (key_params.mods.control) .other else .rotate,
        .e => if (key_params.mods.control) .other else .interact,
        .q => .control,
        .m => .map,
        else => .other,
    };
    switch (game.blueprint_tool.handleAction(game.allocator, action, game.overlay != .none)) {
        .unhandled => {},
        .consumed => return true,
        .capture => {
            game.enterBlueprintCapture();
            return true;
        },
        .chooser => {
            game.openBlueprintChooser();
            return true;
        },
        .reset_inputs, .menu, .control => |effect| {
            if (game.blueprint_tool.mode == .none) game.blueprint_render_preview = null;
            game.updateBlueprintInputBlock();
            if (effect == .menu) game.setOverlay(.menu);
            if (effect == .control) game.toggleControlMode();
            return true;
        },
    }
    switch (key_params.key) {
        .tab => {
            if (game.overlay != .none or game.blueprint_tool.mode != .none or game.control_mode != .player or key_params.mods.control or key_params.mods.alt or key_params.mods.super) return false;
            game.openHandCraft();
            return true;
        },
        .x => {
            if (!work_shortcut or game.control_mode != .player) return false;
            if (key_params.mods.shift) game.openWorkManagement() else game.openExtractionMenu();
            return true;
        },
        .escape => {
            game.setOverlay(if (game.overlay == .none) .menu else .none);
            return true;
        },
        .m => {
            if (game.overlay != .menu) game.setOverlay(if (game.overlay == .world_map) .none else .world_map);
            return true;
        },
        else => return false,
    }
}

fn handleKeyPress(game: *Game, key_params: KeyParams) void {
    if (game.exit_requested or game.engine.gameplay_input_blocked) return;
    if ((game.blueprint_tool.mode != .none or game.extraction_draft.active()) and key_params.key != .space) return;
    switch (key_params.key) {
        .x => if (game.control_mode == .spectator) game.queueBlockAction(.remove),
        .e => if (!key_params.mods.control and !game.extraction_key_needs_release) {
            if (game.control_mode == .player) game.block_interaction.press(.key) else game.queueBlockAction(.{ .place = game.selected_material });
        },
        .one, .two, .three, .four, .five, .six, .seven, .eight, .nine, .zero, .minus => {
            if (game.control_mode != .spectator) return;
            game.selected_material = switch (key_params.key) {
                .one => .dirt,
                .two => .crushed_stone,
                .three => .tree_trunk,
                .four => .planks,
                .five => .rebar,
                .six => .reinforced_concrete,
                .seven => .country_road_solid,
                .eight => .country_road_adaptive,
                .nine => .pallet,
                .zero => .cement,
                .minus => .plain_concrete,
                else => unreachable,
            };
            std.debug.print("selected material: {s}\n", .{@tagName(game.selected_material)});
        },
        .q => game.toggleControlMode(),
        .tab => if (game.control_mode == .spectator) game.toggleBlockMode(),
        // A press/release occurring between frames must still produce one jump.
        .space => if (game.control_mode == .player) {
            game.jump_requested = true;
        },
        else => {},
    }
}

fn onKeyRelease(_: *Engine, params: KeyParams, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    handleKeyRelease(game, params);
}

fn handleKeyRelease(game: *Game, params: KeyParams) void {
    if (params.key == .e) {
        game.extraction_key_needs_release = false;
        game.block_interaction.release(.key);
        game.warehouse_tool.release(.key);
        game.workbench_tool.release(.key);
        // Capture uses immediate presses, so a release before the next frame
        // ends the held source without cancelling its queued confirmation.
        game.blueprint_tool.press.key_down = false;
    }
}

fn onMouseButtonRelease(_: *Engine, params: MouseButtonParams, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    handleMouseButtonRelease(game, params);
}

fn handleMouseButtonRelease(game: *Game, params: MouseButtonParams) void {
    if (params.button == .left) {
        game.extraction_mouse_needs_release = false;
        game.block_interaction.release(.mouse);
        game.warehouse_tool.release(.mouse);
        game.workbench_tool.release(.mouse);
        game.blueprint_tool.press.mouse_down = false;
    }
}

fn onUIMouseButtonPress(engine: *Engine, params: MouseButtonParams, game_opaque: *anyopaque) bool {
    if (!engine.gameplay_input_blocked or !engine.window_context.window.getAttribute(.focused)) return false;
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    return handleExtractionMousePress(game, params);
}

fn handleExtractionMousePress(game: *Game, params: MouseButtonParams) bool {
    // The GLFW backend still forwards this click to ImGui after this callback.
    if (comptime debug_cursor_enabled) {
        if (game.debug_cursor) return true;
    }
    const active = game.extraction_draft.active() or game.extraction_menu_open or game.work_management_open;
    if (params.button != .left) return active;
    if (active) {
        const stage = game.extraction_draft.stage;
        if (!game.extraction_mouse_needs_release and (stage == .anchor or stage == .footprint or stage == .depth)) game.extraction_click = true;
        game.extraction_mouse_needs_release = true;
    }
    return active or game.extraction_mouse_needs_release;
}

fn onMouseButtonPress(engine: *Engine, params: MouseButtonParams, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    if (!engine.window_context.window.getAttribute(.focused)) return;
    handleMouseButtonPress(game, params);
}

fn handleMouseButtonPress(game: *Game, params: MouseButtonParams) void {
    if (handleExtractionMousePress(game, params)) return;
    if (game.exit_requested or game.engine.gameplay_input_blocked) return;
    if (game.blueprint_tool.mode != .none) {
        if (params.button == .left and (game.blueprint_tool.mode == .capture or game.blueprint_tool.mode == .preview)) game.blueprint_tool.press.press(.mouse);
        return;
    }
    if (params.button == .right) {
        const hit = game.blockHitInReach();
        if (game.gathererTarget(hit)) |snapshot| {
            game.openGatherer(snapshot);
        } else if (game.workbenchTarget(hit)) |target| {
            game.openWorkbench(target);
        } else if (game.constructionInspectionTarget()) |target| {
            game.construction_inspection = target;
            game.updateBlueprintInputBlock();
        } else game.openWarehouseInView();
        return;
    }
    if (game.control_mode == .player) {
        if (params.button == .left) game.block_interaction.press(.mouse);
        return;
    }
    if (params.button == .left) game.queueBlockAction(switch (game.block_mode) {
        .putting => .{ .place = game.selected_material },
        .removing => .remove,
    });
}

fn onRenderWorldOverlay3D(engine: *Engine, pass: wgpu.RenderPassEncoder, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    if (engine.active_scene) |scene| game.drawFoodContainers(scene, pass) catch {
        if (!game.food_render_warning) std.debug.print("Could not allocate the visible food container batch.\n", .{});
        game.food_render_warning = true;
    };
    if (game.cargo_renderer) |*renderer| if (engine.active_scene) |scene| {
        renderer.draw(engine.gctx, pass, engine.bind_group_minecraft_texture.wgpu_bind_group, scene.camera, game.cargo_render_instances.items) catch game.cargoRenderLimit();
    };
    if (game.blueprint_renderer) |*renderer| if (engine.active_scene) |scene| {
        const selection: ?blueprint_renderer.FrameDraw = if (game.blueprint_selection_frame_start) |start| .{ .start = start, .count = blueprint_renderer.frame_instance_count } else null;
        renderer.drawWithFrames(engine.gctx, pass, engine.bind_group_minecraft_texture.wgpu_bind_group, scene.camera, game.blueprint_render_instances.items, &.{ game.confirmed_work_frames, selection, game.food_coverage_frame }, game.allocator, game.blueprint_render_preview) catch game.blueprintRenderLimit();
        const preview_count = if (game.blueprint_render_preview) |preview| (if (preview.origin != null) preview.target_count else @as(u32, 0)) else @as(u32, 0);
        renderer.drawMiniatures(engine.gctx, pass, engine.bind_group_minecraft_texture.wgpu_bind_group, scene.camera, game.blueprint_visible_chunks.items, @intCast(@as(usize, blueprint_renderer.capacity) -| game.blueprint_render_instances.items.len -| preview_count)) catch game.blueprintRenderLimit();
    };
}

fn onRenderOverlay3D(engine: *Engine, pass: wgpu.RenderPassEncoder, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    const now = game.foodTick();
    if (game.heldMaterialAt(now)) |material| {
        const fill = if (game.heldFood(now)) |item| food_presentation.fillLevel(item.crate.units) else 0;
        const pose = if (material == .basket or material == .food_crate) held_container_pose else held_block_pose;
        if (game.held_block_renderer) |*renderer| {
            if (engine.active_scene) |scene| renderer.drawWithFillAndDisplay(
                engine.gctx,
                pass,
                engine.bind_group_minecraft_texture.wgpu_bind_group,
                scene.camera.clip_from_view,
                material,
                fill,
                pose.withMotion(game.held_motion.offset),
                engine.displaySettings(),
            );
        }
    } else if (game.control_mode == .player) {
        if (game.empty_hands_renderer) |*renderer| {
            if (engine.active_scene) |scene| renderer.draw(engine.gctx, pass, scene.camera.clip_from_view, game.held_motion.offset);
        }
    }
}

fn rightHudBottom(screen: [2]f32, width: f32, margin: f32, simulation: ?simulation_hud.Placement) f32 {
    const bottom = screen[1] - margin;
    const chip = simulation orelse return bottom;
    const gap = zgui.getStyle().item_spacing;
    if (screen[0] - margin - width < chip.right + gap[0]) return @min(bottom, chip.top - gap[1]);
    return bottom;
}

fn drawHeldFood(game: *const Game, simulation: ?simulation_hud.Placement) ?f32 {
    const held = game.heldFood(game.foodTick()) orelse return null;
    const screen = zgui.io.getDisplaySize();
    const style = zgui.getStyle();
    const margin = 16 * style.font_scale_dpi;
    var buffer: [32]u8 = undefined;
    const label = std.fmt.bufPrint(&buffer, "{d} / {d} food", .{ held.crate.units.count(), food.units_per_crate }) catch unreachable;
    const text_size = zgui.calcTextSize(label, .{});
    const width = @max(style.window_min_size[0], text_size[0] + 2 * style.window_padding[0]);
    const height = @max(style.window_min_size[1], text_size[1] + 2 * style.window_padding[1]);
    zgui.setNextWindowPos(.{ .x = screen[0] - margin, .y = rightHudBottom(screen, width, margin, simulation), .pivot_x = 1, .pivot_y = 1 });
    zgui.setNextWindowSize(.{ .w = width, .h = height });
    _ = zgui.begin("##held-food", .{ .flags = .{
        .always_auto_resize = true,
        .no_title_bar = true,
        .no_move = true,
        .no_saved_settings = true,
        .no_mouse_inputs = true,
        .no_nav_inputs = true,
        .no_nav_focus = true,
        .no_focus_on_appearing = true,
        .no_bring_to_front_on_focus = true,
    } });
    defer zgui.end();
    zgui.textUnformatted(label);
    return zgui.getWindowPos()[1];
}

fn onRender(engine: *Engine, _: wgpu.RenderPassEncoder, game_opaque: *anyopaque) void {
    const game: *Game = @ptrCast(@alignCast(game_opaque));
    const simulation = if (game.world_data) |service| simulation_hud.draw(service.clockView(), !game.world_clock_ready) else null;
    const simulation_inset = if (simulation) |chip| chip.height else 0;
    const craft_progress = game.handCraftProgress();
    const crafting_inset: f32 = if (craft_progress != null) 40 * zgui.getStyle().font_scale_dpi else 0;
    const held_food_top = if (game.overlay == .none) drawHeldFood(game, simulation) else null;
    const targeting_feedback = if (game.overlay == .none and (!engine.gameplay_input_blocked or game.extraction_draft.active())) feedback: {
        var hint_buffer: [block_diagnostics.message_capacity]u8 = undefined;
        const hint = if (game.tree_focus) |focus| focus.message(
            if (game.tree_inspection.reply) |*reply| reply else null,
            if (game.world_data) |service| service.presentationMilliseconds() else 0,
            &hint_buffer,
        ) else null;
        const held_food_inset = if (held_food_top) |top| zgui.io.getDisplaySize()[1] - top else 0;
        break :feedback block_messages.drawWithHint(game.current_placement_preview, hint, &game.block_action_error, engine.time, @max(simulation_inset + crafting_inset, held_food_inset));
    } else false;
    if (game.overlay == .none and !engine.gameplay_input_blocked) {
        if (game.extraction_draft.active()) {
            if (game.extraction_draft.aims()) drawCrosshair();
        } else {
            drawCrosshair();
            if (game.control_mode == .player) {
                if (game.workbench_tool.hold) |hold| {
                    drawBlockActionProgress(hold.progress());
                } else if (game.block_interaction.holding) |hold| {
                    drawBlockActionProgress(@floatCast(hold.progress()));
                }
            }
        }
    }
    if (game.overlay == .world_map) if (game.world_data) |service| if (engine.active_scene) |scene| {
        var view = game.mapView(scene);
        view.bottom_inset = simulation_inset;
        game.handleMapAction(game.map_state.draw(game.allocator, engine.gctx, service.preparedGenerator(), view));
    };
    const blueprint_status_bottom = game.drawBlueprintUI();
    game.drawExtractionMenu();
    game.drawExtractionUI(blueprint_status_bottom, simulation, held_food_top, targeting_feedback or craft_progress != null);
    game.drawWorkManagement();
    game.drawWarehouseUI();
    game.drawWorkbenchUI();
    game.drawGathererUI();
    game.drawConstructionInspection();
    if (game.overlay == .none) {
        Game.drawHandCraftProgress(craft_progress, simulation_inset);
    }
    game.drawHandCraftUI(craft_progress);
    drawPersistence(game);
    if (game.overlay == .menu) if (menu.draw(engine.paused)) |action| game.handleMenuAction(action);
}

fn drawPersistence(game: *Game) void {
    if (game.persistence_store == null) return;
    const status = game.world_data.?.persistenceStatus();
    if (!game.exit_requested and !status.overdue and status.phase != .failed) return;
    const screen = zgui.io.getDisplaySize();
    zgui.setNextWindowPos(.{ .x = screen[0] / 2, .y = screen[1] / 2, .pivot_x = 0.5, .pivot_y = 0.5 });
    _ = zgui.begin("World saving", .{ .flags = .{ .always_auto_resize = true, .no_collapse = true, .no_saved_settings = true } });
    defer zgui.end();
    if (game.exit_requested) {
        zgui.textUnformatted(if (game.exit_intent == null or status.pending_commands != 0) "Finishing pending actions..." else if (status.phase == .compacting) "Finalizing save..." else "Saving...");
        const delayed = game.engine.real_time - game.exit_progress_at >= 5;
        if (status.phase == .failed or delayed) {
            if (status.error_name) |name| zgui.text("Save failed: {s}", .{name}) else zgui.textUnformatted("Still waiting for storage or pending actions...");
            if (game.exit_intent != null and status.phase == .failed and !status.active) {
                if (zgui.button("Retry", .{})) {
                    game.exit_intent = game.world_data.?.requestSave(true);
                    game.exit_progress_at = game.engine.real_time;
                }
            } else if (zgui.button("Keep waiting", .{})) game.exit_progress_at = game.engine.real_time;
            zgui.sameLine(.{});
            if (zgui.button("Cancel exit", .{})) game.cancelExit();
            zgui.textUnformatted("Quitting now may lose changes since the last durable save.");
            if (zgui.button("Quit without saving", .{})) {
                // Explicit user choice: do not join a potentially stalled disk worker
                // or recycle memory it owns. Recovery uses the crash-safe WAL contract.
                std.process.exit(0);
            }
        }
    } else if (status.error_name) |name| {
        zgui.text("Saving failed: {s}", .{name});
        zgui.textUnformatted("Unsaved changes remain in memory.");
        if (zgui.button("Retry saving world", .{})) _ = game.world_data.?.requestSave(false);
    } else {
        zgui.textUnformatted("Saving is behind. World-changing actions may wait while saving catches up.");
    }
}

const SimulationHudTest = struct {
    const Bounds = struct {
        min: [2]f32 = @splat(std.math.inf(f32)),
        max: [2]f32 = @splat(-std.math.inf(f32)),
        vertices: usize = 0,

        fn add(self: *@This(), position: [2]f32) void {
            self.vertices += 1;
            for (0..2) |axis| {
                self.min[axis] = @min(self.min[axis], position[axis]);
                self.max[axis] = @max(self.max[axis], position[axis]);
            }
        }

        fn expectDrawn(self: @This()) !void {
            try std.testing.expect(self.vertices > 0);
        }
    };

    fn glyphVertices(text: []const u8) usize {
        var count: usize = 0;
        for (text) |byte| if (byte != ' ' and byte != '\n') {
            count += 4;
        };
        return count;
    }
};

test "simulation HUD ordinary render preserves measured warning pause and recovery without input capture" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    zgui.io.setDisplaySize(1280, 720);
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    var dpi = zgui_utils.DpiScaling.init();
    dpi.update(.{ 1, 1 });
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    var service: WorldDataService = .{ .layout = &test_layout, .io = std.testing.io, .allocator = std.testing.allocator, .worker = undefined, .worker_state = undefined };
    fixture.game.world_data = &service;
    const Case = struct { view: world_data_service.world_clock.View, starting: bool = false };
    for ([_]Case{
        .{ .view = .{ .state = .paused }, .starting = true },
        .{ .view = .{ .state = .warming } },
        .{ .view = .{ .state = .running, .measured_per_mille = 1_000 } },
        .{ .view = .{ .state = .running, .measured_per_mille = 1_000, .overloaded = true } },
        .{ .view = .{ .state = .running, .measured_per_mille = 750, .overloaded = true } },
        .{ .view = .{ .state = .paused, .overloaded = true } },
        .{ .view = .{ .state = .warming, .overloaded = true } },
        .{ .view = .{ .state = .running, .measured_per_mille = 1_000, .overloaded = true } },
        .{ .view = .{ .state = .running, .measured_per_mille = 750, .overloaded = true } },
        .{ .view = .{ .state = .running, .measured_per_mille = 1_000, .overloaded = true } },
        .{ .view = .{ .state = .running, .measured_per_mille = 1_000 } },
        .{ .view = .{} },
    }) |case| {
        service.clock_view.store(@bitCast(case.view), .monotonic);
        fixture.game.world_clock_ready = !case.starting;
        for (0..3) |frame| {
            zgui.io.addMousePositionEvent(80, 685);
            zgui.io.addMouseButtonEvent(.left, frame == 1);
            zgui.io.addKeyEvent(.space, frame == 1);
            zgui.newFrame();
            onRender(&fixture.engine, undefined, &fixture.game);
            zgui.render();
            var windows: usize = 0;
            var text_vertices: usize = 0;
            var warning_vertices: usize = 0;
            var crosshair_vertices: usize = 0;
            const data = zgui.getDrawData();
            for (data.cmd_lists.items[0..@intCast(data.cmd_lists.len)]) |list| {
                const name = std.mem.span(list.getOwnerName().?);
                if (std.mem.eql(u8, name, "##simulation-speed")) {
                    windows += 1;
                    for (list.getVertexBuffer()) |vertex| {
                        if (vertex.color == zgui.colorConvertFloat4ToU32(simulation_hud.text_color)) text_vertices += 1;
                        if (vertex.color == zgui.colorConvertFloat4ToU32(simulation_hud.warning_color)) warning_vertices += 1;
                    }
                } else {
                    try std.testing.expect(std.mem.eql(u8, name, "##Foreground"));
                    crosshair_vertices += list.getVertexBuffer().len;
                }
            }
            var buffer: [96]u8 = undefined;
            try std.testing.expectEqual(@as(usize, 1), windows);
            try std.testing.expect(crosshair_vertices > 0);
            try std.testing.expectEqual(SimulationHudTest.glyphVertices(simulation_hud.label(case.view, case.starting, &buffer)), text_vertices);
            try std.testing.expectEqual(if (case.view.overloaded and !case.starting) SimulationHudTest.glyphVertices(simulation_hud.warning) else 0, warning_vertices);
            try std.testing.expect(!zgui.io.getWantCaptureMouse());
            try std.testing.expect(!zgui.io.getWantCaptureKeyboard());
            try std.testing.expect(!zgui.io.getWantTextInput());
            try std.testing.expect(!fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
        }
    }
}

test "simulation HUD bottom lane clears placement feedback tools and crosshair across DPI changes" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    var dpi = zgui_utils.DpiScaling.init();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    var service: WorldDataService = .{ .layout = &test_layout, .io = std.testing.io, .allocator = std.testing.allocator, .worker = undefined, .worker_state = undefined };
    service.clock_view.store(@bitCast(world_data_service.world_clock.View{ .state = .running, .measured_per_mille = 1_000, .overloaded = true }), .monotonic);
    const game = &fixture.game;
    game.world_data = &service;
    game.blueprint_tool.mode = .capture;
    game.blueprint_tool.selection.stage = .anchor;
    game.current_placement_preview = .{
        .block = .{ 0, 0, 0 },
        .material = .dirt,
        .result = .{ .status = .constraint_violation, .failure = .{
            .reason = .would_invalidate_structure,
            .cause = .earth_footprint,
            .subject = .{ 0, 0, 0 },
            .actual = 1,
            .limit = 9,
        } },
    };
    game.block_action_error.show("This action would leave another structure unsupported.", 0);
    for ([_]struct { screen: [2]f32, scale: f32 }{
        .{ .screen = .{ 960, 540 }, .scale = 1 },
        .{ .screen = .{ 1280, 720 }, .scale = 1 },
        .{ .screen = .{ 2560, 1440 }, .scale = 2 },
        .{ .screen = .{ 1600, 900 }, .scale = 1.25 },
        .{ .screen = .{ 1280, 720 }, .scale = 1 },
    }) |viewport| {
        dpi.update(.{ viewport.scale, viewport.scale });
        zgui.io.setDisplaySize(viewport.screen[0], viewport.screen[1]);
        // Existing tool windows auto-size after their first measurement.
        for (0..2) |_| {
            zgui.newFrame();
            onRender(&fixture.engine, undefined, game);
            zgui.render();
        }
        var hud: SimulationHudTest.Bounds = .{};
        var preview: SimulationHudTest.Bounds = .{};
        var action: SimulationHudTest.Bounds = .{};
        var tools: SimulationHudTest.Bounds = .{};
        var crosshair: SimulationHudTest.Bounds = .{};
        var glyph_height: f32 = 0;
        var glyph_top: f32 = 0;
        var glyph_vertices: usize = 0;
        const data = zgui.getDrawData();
        for (data.cmd_lists.items[0..@intCast(data.cmd_lists.len)]) |list| {
            const name = std.mem.span(list.getOwnerName().?);
            const is_hud = std.mem.eql(u8, name, "##simulation-speed");
            const is_preview = std.mem.eql(u8, name, "##placement-preview-error");
            const is_action = std.mem.eql(u8, name, "##block-action-error");
            const is_tools = std.mem.eql(u8, name, "Blueprint status");
            const is_crosshair = std.mem.eql(u8, name, "##Foreground");
            for (list.getVertexBuffer()) |vertex| {
                if (is_hud) hud.add(vertex.pos) else if (is_preview) preview.add(vertex.pos) else if (is_action) action.add(vertex.pos) else if (is_tools) tools.add(vertex.pos) else if (is_crosshair) crosshair.add(vertex.pos);
                if (is_hud and vertex.color == zgui.colorConvertFloat4ToU32(simulation_hud.text_color)) {
                    if (glyph_vertices % 4 == 0) glyph_top = vertex.pos[1];
                    glyph_height = @max(glyph_height, vertex.pos[1] - glyph_top);
                    glyph_vertices += 1;
                }
            }
            if (!is_hud) continue;
            // Every submitted HUD glyph remains within its actual ImGui clip.
            const vertices = list.getVertexBuffer();
            const indices = list.getIndexBuffer();
            for (list.getCmdBuffer()) |command| for (indices[command.idx_offset..][0..command.elem_count]) |index| {
                const vertex = vertices[command.vtx_offset + index];
                if (vertex.color != zgui.colorConvertFloat4ToU32(simulation_hud.text_color) and vertex.color != zgui.colorConvertFloat4ToU32(simulation_hud.warning_color)) continue;
                try std.testing.expect(vertex.pos[0] >= command.clip_rect[0] and vertex.pos[0] <= command.clip_rect[2]);
                try std.testing.expect(vertex.pos[1] >= command.clip_rect[1] and vertex.pos[1] <= command.clip_rect[3]);
            };
        }
        try hud.expectDrawn();
        try preview.expectDrawn();
        try action.expectDrawn();
        try tools.expectDrawn();
        try crosshair.expectDrawn();
        try std.testing.expect(hud.min[0] >= 0 and hud.max[0] <= viewport.screen[0] / 2);
        try std.testing.expect(hud.min[1] >= 0 and hud.max[1] <= viewport.screen[1]);
        try std.testing.expect(preview.max[1] < hud.min[1]);
        try std.testing.expect(action.max[1] < hud.min[1]);
        try std.testing.expect(tools.max[1] < hud.min[1]);
        try std.testing.expect(crosshair.max[1] < hud.min[1]);
        try std.testing.expect(glyph_height >= 14 * viewport.scale * 0.6 and glyph_height <= 14 * viewport.scale);
    }
}

test "simulation HUD normal game setup measures ephemeral persistent and reopened worlds without render callbacks" {
    const allocator = std.testing.allocator;
    var uuid: [16]u8 = undefined;
    std.c.arc4random_buf(&uuid, uuid.len);
    const path = try std.fmt.allocPrintSentinel(allocator, "/private/tmp/simulation-hud-game-{x}", .{uuid}, 0);
    defer allocator.free(path);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
    const descriptor = try persistence_format.encodeDescriptor(allocator, .{
        .dimensions = test_layout.size_in_chunks,
        .generator_id = 2,
        .seed = 0,
        .settings = &persistence_format.flat_settings,
    });
    defer allocator.free(descriptor);
    const saved_time: world_data_service.world_clock.Time = .{ .milliseconds = 42_000, .sub_ms_ns = 321 };
    const global = persistence_format.encodeGlobal(saved_time);
    var store = try persistence_storage.Store.create(allocator, path, .{
        .world_uuid = uuid,
        .descriptor = descriptor,
        .global = &global,
        .players = &.{},
        .player_count = 0,
    }, .{});
    defer store.deinit();
    zgui.init(allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    zgui.io.setDisplaySize(1280, 720);
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    for ([_]bool{ false, true, true }) |persistent| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        game.world.?.deinit();
        game.world = null;
        game.world_clock_ready = false;
        game.persistence_store = if (persistent) &store else null;
        // The production entry point selects the two real-time constructors.
        try initWorld(game);
        defer game.stopWorkers();
        const service = game.world_data.?;
        try std.testing.expectEqual(.paused, service.clockView().state);
        const initial = service.worldTime();
        try std.testing.expectEqual(if (persistent) saved_time else world_data_service.world_clock.Time{}, initial);
        zgui.newFrame();
        onRender(&fixture.engine, undefined, game);
        zgui.render();
        game.startWorldClock();
        try std.testing.expectEqual(.warming, service.clockView().state);
        // No engine update, client polling or rendering supplies elapsed time.
        const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 5 * std.time.ns_per_s;
        while (service.clockView().state != .running and std.Io.Clock.awake.now(std.testing.io).nanoseconds < deadline)
            try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
        try std.testing.expectEqual(.running, service.clockView().state);
        try std.testing.expectEqual(@as(u10, 1_000), service.clockView().measured_per_mille);
        try std.testing.expect(service.worldTime().milliseconds >= initial.milliseconds + 1_000);
        try std.testing.expect(!service.clockView().overloaded);
        zgui.newFrame();
        onRender(&fixture.engine, undefined, game);
        zgui.render();
        fixture.engine.setPaused(true);
        try std.testing.expectEqual(.paused, service.clockView().state);
        fixture.engine.setPaused(false);
        try std.testing.expectEqual(.warming, service.clockView().state);
    }
}

test "simulation HUD remains clear of the normal map and paused menu at ordinary resolutions" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    var dpi = zgui_utils.DpiScaling.init();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    const game = &fixture.game;
    game.world_data = service;
    game.map_state.failed = true; // Real panel's unavailable-texture path needs no GPU.
    for ([_]struct { screen: [2]f32, scale: f32 }{
        .{ .screen = .{ 960, 540 }, .scale = 1 },
        .{ .screen = .{ 1280, 720 }, .scale = 1 },
        .{ .screen = .{ 2560, 1440 }, .scale = 2 },
        .{ .screen = .{ 1600, 900 }, .scale = 1.25 },
    }) |viewport| {
        dpi.update(.{ viewport.scale, viewport.scale });
        zgui.io.setDisplaySize(viewport.screen[0], viewport.screen[1]);
        for ([_]Game.Overlay{ .menu, .world_map }) |overlay| {
            game.overlay = overlay;
            fixture.engine.paused = overlay == .menu;
            service.clock_view.store(@bitCast(world_data_service.world_clock.View{
                .state = if (fixture.engine.paused) .paused else .running,
                .measured_per_mille = 1_000,
                .overloaded = true,
            }), .monotonic);
            for (0..2) |_| {
                zgui.newFrame();
                onRender(&fixture.engine, undefined, game);
                zgui.render();
            }
            var hud: SimulationHudTest.Bounds = .{};
            var panel: SimulationHudTest.Bounds = .{};
            const data = zgui.getDrawData();
            for (data.cmd_lists.items[0..@intCast(data.cmd_lists.len)]) |list| {
                const name = std.mem.span(list.getOwnerName().?);
                if (std.mem.eql(u8, name, "##simulation-speed")) {
                    for (list.getVertexBuffer()) |vertex| hud.add(vertex.pos);
                } else if (std.mem.eql(u8, name, if (overlay == .menu) "Game menu" else "World map")) {
                    for (list.getVertexBuffer()) |vertex| panel.add(vertex.pos);
                }
            }
            try hud.expectDrawn();
            try panel.expectDrawn();
            try std.testing.expect(panel.max[1] < hud.min[1]);
        }
    }
}

test "world clock starts after initial scene preparation and respects an existing pause" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const service = try WorldDataService.createRealtime(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    game.world_data = service;
    game.world_clock_ready = false;
    fixture.engine.setPaused(true);
    game.startWorldClock();
    try std.testing.expect(game.world_clock_ready);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake);
    try std.testing.expectEqual(world_data_service.world_clock.Time{}, service.worldTime());
    fixture.engine.setPaused(false);
    const deadline = @import("persistence/coordinator.zig").now(std.testing.io) + 5 * std.time.ns_per_s;
    while (service.worldTime().milliseconds == 0 and @import("persistence/coordinator.zig").now(std.testing.io) < deadline)
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    try std.testing.expect(service.worldTime().milliseconds > 0);
}

test "menu cancels pending controls and pauses world time and background simulation" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    try fixture.preparePlayerToolTest();
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    game.world_data = service;
    game.player = PlayerController.init(std.testing.allocator, .{ 0, 0, 0 });
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expect(game.block_interaction.holding != null);
    // Pausing alone gates simulation without opening UI or canceling controls.
    fixture.engine.setPaused(true);
    try std.testing.expect(service.automaticStartsPaused());
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expect(game.block_interaction.holding != null);
    fixture.engine.setPaused(false);
    try std.testing.expect(!service.automaticStartsPaused());
    game.jump_requested = true;
    fixture.engine.frame_delta = 0.125;
    try service.advanceBy(@intFromFloat(fixture.engine.frame_delta * std.time.ns_per_s));
    const tick = service.worldTime().terrainTick();
    const fraction = service.worldTime().sub_ms_ns;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.menu, game.overlay);
    try std.testing.expect(fixture.engine.paused);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    try std.testing.expect(service.automaticStartsPaused());
    try std.testing.expectEqual(null, game.block_interaction.holding);
    try std.testing.expect(!game.jump_requested);
    handleKeyPress(game, .{ .key = .space, .mods = .{} });
    handleKeyPress(game, .{ .key = .q, .mods = .{} });
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    try std.testing.expect(!game.jump_requested);
    try std.testing.expectEqual(.player, game.control_mode);
    try std.testing.expectEqual(null, game.block_interaction.requested);
    // Even an elapsed sample provided by a caller cannot advance paused timers.
    fixture.engine.frame_delta = 120;
    try service.advanceBy(@intFromFloat(fixture.engine.frame_delta * std.time.ns_per_s));
    try std.testing.expectEqual(tick, service.worldTime().terrainTick());
    try std.testing.expectEqual(fraction, service.worldTime().sub_ms_ns);
    game.handleMenuAction(.resume_game);
    try std.testing.expect(!service.automaticStartsPaused());
    try service.advanceBy(@intFromFloat(fixture.engine.frame_delta * std.time.ns_per_s));
    try std.testing.expectEqual(tick, service.worldTime().terrainTick());
    fixture.engine.frame_delta = 0.125;
    try service.advanceBy(@intFromFloat(fixture.engine.frame_delta * std.time.ns_per_s));
    try std.testing.expect(service.worldTime().terrainTick() > tick);
    // Future multiplayer sessions continue world timers and NPC admission.
    game.menu_pauses_game = false;
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.jump_requested = true;
    try game.tool_commands.append(game.allocator, .remove);
    const frame_delta = fixture.engine.frame_delta;
    game.setOverlay(.menu);
    try std.testing.expect(!fixture.engine.paused);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(null, game.block_interaction.requested);
    try std.testing.expect(!game.jump_requested);
    try std.testing.expectEqual(0, game.tool_commands.items.len);
    try std.testing.expectEqual(frame_delta, fixture.engine.frame_delta);
    try std.testing.expect(!service.automaticStartsPaused());
    fixture.engine.frame_delta = 1;
    try service.advanceBy(@intFromFloat(fixture.engine.frame_delta * std.time.ns_per_s));
    try std.testing.expect(service.worldTime().terrainTick() > tick + transformations.ticks_per_second / 2);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(1, fixture.engine.frame_delta);
}

test "world map captures gameplay and pending controls while simulation keeps running" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    try fixture.preparePlayerToolTest();
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    game.world_data = service;
    game.player = PlayerController.init(std.testing.allocator, .{ 0, 0, 0 });
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expect(game.block_interaction.holding != null);
    game.jump_requested = true;
    try game.tool_commands.append(game.allocator, .remove);
    fixture.input.cursor_position_delta = .{ 20, -10 };
    fixture.engine.frame_delta = 0.125;
    const tick = service.worldTime().terrainTick();

    try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
    try std.testing.expectEqual(.world_map, game.overlay);
    try std.testing.expect(!fixture.engine.paused);
    try std.testing.expect(!service.automaticStartsPaused());
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.never, fixture.input.cursor_capture);
    try std.testing.expectEqualDeep([2]f32{ 0, 0 }, fixture.input.cursor_position_delta);
    try std.testing.expectEqual(null, game.block_interaction.holding);
    try std.testing.expect(!game.jump_requested);
    try std.testing.expectEqual(0, game.tool_commands.items.len);

    handleKeyPress(game, .{ .key = .space, .mods = .{} });
    handleKeyPress(game, .{ .key = .q, .mods = .{} });
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    try std.testing.expect(!game.jump_requested);
    try std.testing.expectEqual(.player, game.control_mode);
    try std.testing.expectEqual(null, game.block_interaction.requested);
    try service.advanceBy(@intFromFloat(fixture.engine.frame_delta * std.time.ns_per_s));
    try std.testing.expect(service.worldTime().terrainTick() > tick);

    // The click that closes the map can remain physically held without starting a tool.
    fixture.input.cursor_left_button_pressed = true;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.always, fixture.input.cursor_capture);
    try std.testing.expectEqual(0.125, fixture.engine.frame_delta);
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    try std.testing.expectEqual(null, game.block_interaction.requested);
    handleMouseButtonRelease(game, .{ .button = .left, .mods = .{} });
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expect(game.block_interaction.holding != null);
}

test "world map keeps jump physics and terrain collisions running while capturing controls" {
    const coordinates = @import("block_coordinates.zig");
    for ([_]f64{ 0.1, 0.6 }) |jump_elapsed| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        try game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
        try game.world.?.insertChunk(test_layout.origin_chunk - ChunkCoords{ 0, 0, 1 }, WorldChunk.initEmpty());
        const floor = coordinates.fromWorld(&test_layout, .{ 0, 0, -1 }).?;
        game.world.?.setBlockUnchecked(floor, .stone);
        game.control_mode = .player;
        game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
        try fixture.input.pressed_keys.put(.space, {});
        handleKeyPress(game, .{ .key = .space, .mods = .{} });
        fixture.engine.frame_delta = jump_elapsed;
        fixture.engine.time = jump_elapsed;
        game.updateGameplay(false);
        const position = game.player.?.position;
        const velocity = game.player.?.vertical_velocity;
        try std.testing.expect(position[2] > 0);
        try std.testing.expect(!game.player.?.grounded);
        try std.testing.expect(if (jump_elapsed < 0.5) velocity > 0 else velocity < 0);

        try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
        // Held controls and mouse motion must not alter the jump or view.
        try fixture.input.pressed_keys.put(.w, {});
        try fixture.input.pressed_keys.put(.d, {});
        fixture.input.cursor_position_delta = .{ 20, -10 };
        handleKeyPress(game, .{ .key = .space, .mods = .{} });
        fixture.engine.frame_delta = 0.1;
        fixture.engine.time += fixture.engine.frame_delta;
        game.updateGameplay(false);
        try std.testing.expectApproxEqAbs(position[2] + velocity * 0.1 - 0.5 * player_module.gravity * 0.1 * 0.1, game.player.?.position[2], 0.000001);
        try std.testing.expectApproxEqAbs(velocity - player_module.gravity * 0.1, game.player.?.vertical_velocity, 0.000001);
        try std.testing.expectEqual(position[0], game.player.?.position[0]);
        try std.testing.expectEqual(position[1], game.player.?.position[1]);
        try std.testing.expectEqual(@as(f32, 0), game.player.?.yaw);
        try std.testing.expectEqual(@as(f32, 0), game.player.?.pitch);
        try std.testing.expectEqualDeep(game.player.?.position + Position{ 0, 0, game.player.?.body.eye_height }, fixture.camera.position);
        try std.testing.expectEqualDeep(game.player.?.position, game.mapView(&fixture.scene).player.?.position);

        // Land while the map is still open, without jumping again from held Space.
        for (0..20) |_| {
            fixture.engine.time += fixture.engine.frame_delta;
            game.updateGameplay(false);
        }
        try std.testing.expectEqual(.world_map, game.overlay);
        try std.testing.expect(game.player.?.grounded);
        try std.testing.expectApproxEqAbs(@as(f64, 0), game.player.?.position[2], 0.000001);
        try std.testing.expectEqual(@as(f64, 0), game.player.?.vertical_velocity);
        try std.testing.expect(!game.player.?.auto_climb);

        // Terrain changes under the player also take effect behind the map.
        game.world.?.setBlockUnchecked(floor, .none);
        fixture.engine.time += fixture.engine.frame_delta;
        game.updateGameplay(true);
        try std.testing.expect(game.player.?.position[2] < 0);
        try std.testing.expect(game.player.?.vertical_velocity < 0);

        // The game menu retains its actual pause, even with an elapsed sample.
        game.setOverlay(.menu);
        const paused_position = game.player.?.position;
        const paused_velocity = game.player.?.vertical_velocity;
        fixture.engine.frame_delta = 0.1;
        game.updateGameplay(false);
        try std.testing.expectEqualDeep(paused_position, game.player.?.position);
        try std.testing.expectEqual(paused_velocity, game.player.?.vertical_velocity);
    }
}

fn finishMapTeleport(game: *Game) !void {
    for (0..5000) |_| {
        game.updateMapTeleport();
        if (game.map_teleport == null) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.TeleportTimedOut;
}

test "debug map teleport waits for edit acknowledgment and keeps player view and inventory" {
    if (comptime !world_map.debug_teleport_enabled) return error.SkipZigTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 2 } });
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    game.world_client = try service.createClient();
    game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, -16 });
    game.player.?.yaw = 0.7;
    game.player.?.pitch = -0.2;
    game.player.?.vertical_velocity = -30;
    game.block_interaction.inventory = .planks;
    const block = [3]u32{ 234, 42, 16 };
    const coords, const local = world_module.splitBlockCoords(block);
    const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
    try fixture.subscribe(coords, token, .blocks);
    while (!fixture.settled()) try fixture.waitAndApplyPackages();
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, game.world.?.getChunk(coords).?.content.getBlock(local));
    try std.testing.expectEqual(.success, game.world.?.tryOperation(.{ .block = block, .action = .{ .put = .dirt } }).status);
    try std.testing.expectEqual(1, game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(null, game.world.?.pending_operations.items[0].request_id);
    game.setOverlay(.world_map);
    game.handleMapAction(.{ .teleport_xy = .{ 106.5, -85.5 } });
    game.updateMapTeleport();
    try std.testing.expectEqual(null, game.map_teleport.?.request_id);
    game.flushBlockOperations();
    try std.testing.expect(game.world.?.pending_operations.items[0].request_id != null);
    // Even a completed worker edit must be reconciled before the lookup starts.
    for (0..5000) |_| {
        game.updateMapTeleport();
        try std.testing.expectEqual(null, game.map_teleport.?.request_id);
        try std.testing.expectEqual(Position{ 0.5, 0.5, -16 }, game.player.?.position);
        try std.testing.expectEqual(.world_map, game.overlay);
        _ = game.receiveChunks();
        if (game.world.?.pending_operations.items.len == 0) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(.success, game.world.?.last_edit_result.?.status);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.dirt, game.world.?.getChunk(coords).?.content.getBlock(local));
    game.updateMapTeleport();
    const request_id = game.map_teleport.?.request_id.?;
    // Repeated presses cannot enqueue an unbounded series of terrain searches.
    game.handleMapAction(.{ .teleport_xy = .{ -96.5, 96.5 } });
    try std.testing.expectEqual(request_id, game.map_teleport.?.request_id.?);
    try std.testing.expectEqualDeep([2]f64{ 106.5, -85.5 }, game.map_teleport.?.xy);
    try finishMapTeleport(game);
    try std.testing.expectEqual(Position{ 106.5, -85.5, -15 }, game.player.?.position);
    try std.testing.expectEqual(Position{ 106.5, -85.5, -13.4 }, fixture.camera.position);
    try std.testing.expectEqual(@as(f32, 0.7), game.player.?.yaw);
    try std.testing.expectEqual(@as(f32, -0.2), game.player.?.pitch);
    try std.testing.expectEqual(@as(f64, 0), game.player.?.vertical_velocity);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.block_interaction.inventory.?);
    try std.testing.expect(game.overlay == .none and !fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.always, fixture.input.cursor_capture);
    try std.testing.expectEqual(null, game.map_teleport_error);
    try std.testing.expectEqual(0, game.tool_commands.items.len);
    try std.testing.expectEqual(null, game.block_interaction.holding);
    game.refreshPinnedChunks();
    try std.testing.expect(game.pinned_chunks.contains(layout.encodeChunkCoords(layout.getChunkCoords(game.player.?.position))));
}

test "debug map teleport releases controls when a persisted edit dependency is corrupt" {
    if (comptime !world_map.debug_teleport_enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var uuid: [16]u8 = undefined;
    std.c.arc4random_buf(&uuid, uuid.len);
    const path = try std.fmt.allocPrintSentinel(allocator, "/private/tmp/map-teleport-dependency-{x}", .{uuid}, 0);
    defer allocator.free(path);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
    const descriptor = try persistence_format.encodeDescriptor(allocator, .{
        .dimensions = .{ @intCast(layout.size_in_chunks[0]), @intCast(layout.size_in_chunks[1]), @intCast(layout.size_in_chunks[2]) },
        .generator_id = persistence_format.generator_id,
        .seed = 0,
        .settings = &persistence_format.flat_settings,
    });
    defer allocator.free(descriptor);
    const global = persistence_format.encodeGlobal(.{});
    var store = try persistence_storage.Store.create(allocator, path, .{
        .world_uuid = uuid,
        .descriptor = descriptor,
        .global = &global,
        .players = &.{},
        .player_count = 0,
    }, .{});
    defer store.deinit();
    {
        const service = try WorldDataService.createPersistent(std.testing.io, allocator, &layout, .flat, &store, .{});
        defer service.destroy();
        const client = try service.createClient();
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(client, .{
            .block = .{ 10, 10, 48 },
            .action = .{ .put = .snow },
        })).status);
        const intent = service.requestSave(true);
        var saved = false;
        for (0..5000) |_| {
            const status = service.persistenceStatus();
            if (status.intent_id == intent and !status.active and (status.phase == .complete or status.phase == .failed)) {
                try std.testing.expectEqual(.complete, status.phase);
                saved = true;
                break;
            }
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expect(saved);
    }
    {
        var catalog = try store.snapshotCatalog();
        defer catalog.deinit();
        var read = (try catalog.prepareRead(layout.encodeChunkCoords(.{ 0, 0, 1 }))).?;
        defer read.deinit();
        const record = try read.read(allocator);
        defer allocator.free(record);
        record[record.len - 1] ^= 1;
        try read.file.write(record[record.len - 1 ..], read.offset + record.len - 1);
    }
    const service = try WorldDataService.createPersistent(std.testing.io, allocator, &layout, .flat, &store, .{});
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    game.world_client = try service.createClient();
    game.persistence_store = &store;
    game.player = PlayerController.init(allocator, .{ 0.5, 0.5, -16 });
    game.player.?.yaw = 0.7;
    game.player.?.pitch = -0.2;
    game.player.?.vertical_velocity = -30;
    game.player.?.applyCamera(&fixture.camera);
    game.block_interaction.inventory = .planks;
    const original_camera = fixture.camera.position;

    // Loading this generated chunk uses only face neighbors, excluding the
    // corrupt chunk. Its edit validation later requires the wider +/-2 envelope.
    const coords: ChunkCoords = .{ 2, 2, 1 };
    const block = [3]u32{ 74, 74, 48 };
    const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
    try fixture.subscribe(coords, token, .blocks);
    while (!fixture.settled()) try fixture.waitAndApplyPackages();
    try std.testing.expectEqual(.success, game.world.?.tryOperation(.{ .block = block, .action = .{ .put = .snow } }).status);
    game.flushBlockOperations();
    try std.testing.expectEqual(1, game.world.?.pending_operations.items.len);
    const edit_id = game.world.?.pending_operations.items[0].request_id.?;
    const next_request_id = game.world_client.?.next_request_id;
    var dependency_failed = false;
    for (0..5000) |_| {
        const status = service.persistenceStatus();
        if (status.phase == .failed and status.pending_commands == 1) {
            try std.testing.expectEqualStrings("ChecksumMismatch", status.error_name.?);
            dependency_failed = true;
            break;
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(dependency_failed);
    _ = game.receiveChunks();
    game.setOverlay(.world_map);
    game.handleMapAction(.{ .teleport_xy = .{ 10.5, 10.5 } });
    try std.testing.expect(game.mapView(&fixture.scene).teleport_pending);
    game.updateMapTeleport();
    try std.testing.expectEqual(null, game.map_teleport);
    try std.testing.expectEqualStrings("Teleport unavailable while terrain edits are blocked", game.map_teleport_error.?);
    try std.testing.expect(!game.mapView(&fixture.scene).teleport_pending);
    try std.testing.expectEqual(.world_map, game.overlay);
    try std.testing.expectEqual(Position{ 0.5, 0.5, -16 }, game.player.?.position);
    try std.testing.expectEqualDeep(original_camera, fixture.camera.position);
    try std.testing.expectEqual(@as(f32, 0.7), game.player.?.yaw);
    try std.testing.expectEqual(@as(f32, -0.2), game.player.?.pitch);
    try std.testing.expectEqual(@as(f64, -30), game.player.?.vertical_velocity);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.block_interaction.inventory.?);
    // The unsuccessful teleport neither dispatches a search nor resolves or
    // drops the edit whose authoritative dependency remains unreadable.
    try std.testing.expectEqual(next_request_id, game.world_client.?.next_request_id);
    try std.testing.expectEqual(1, game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(edit_id, game.world.?.pending_operations.items[0].request_id.?);
    try std.testing.expectEqualDeep(block, game.world.?.pending_operations.items[0].operation.block);

    try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
    try std.testing.expectEqual(.none, game.overlay);
    game.setOverlay(.world_map);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.none, game.overlay);
    game.setOverlay(.world_map);
    game.handleMapAction(.{ .close = true });
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.menu, game.overlay);
    try std.testing.expect(fixture.engine.paused);
    try std.testing.expectEqual(edit_id, game.world.?.pending_operations.items[0].request_id.?);
}

test "debug map teleport failure leaves the player at the original position" {
    if (comptime !world_map.debug_teleport_enabled) return error.SkipZigTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .{
        .terrain = .{ .seed = 12345, .params = .{ .base_height = 64, .height_amplitude = 0 } },
    });
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    game.world_client = try service.createClient();
    const original: Position = .{ 0.5, 0.5, -16 };
    game.player = PlayerController.init(std.testing.allocator, original);
    game.setOverlay(.world_map);
    game.handleMapAction(.{ .teleport_xy = .{ 10.5, 10.5 } });
    try finishMapTeleport(game);
    try std.testing.expectEqual(original, game.player.?.position);
    try std.testing.expectEqualStrings("No safe surface at this point", game.map_teleport_error.?);
    try std.testing.expect(game.overlay == .world_map and fixture.engine.gameplay_input_blocked);
    game.handleMapAction(.{ .close = true });
    try std.testing.expect(game.overlay == .none and !fixture.engine.gameplay_input_blocked);
}

test "pending map teleport blocks all close controls and replacement clicks until completion" {
    if (comptime !world_map.debug_teleport_enabled) return error.SkipZigTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    game.world_client = try service.createClient();
    const original: Position = .{ 0.5, 0.5, -16 };
    game.player = PlayerController.init(std.testing.allocator, original);
    game.setOverlay(.world_map);
    game.handleMapAction(.{ .teleport_xy = .{ -10.5, -10.5 } });
    for (0..2) |phase| {
        if (phase == 1) {
            game.updateMapTeleport();
            try std.testing.expect(game.map_teleport.?.request_id != null);
        }
        const pending = game.map_teleport.?;
        for ([_]zglfw.Key{ .m, .escape }) |key| {
            try std.testing.expect(handleUIKeyPress(game, .{ .key = key, .mods = .{} }));
            try std.testing.expectEqual(.world_map, game.overlay);
        }
        game.handleMapAction(.{ .close = true });
        game.setOverlay(.menu);
        try std.testing.expectEqual(.world_map, game.overlay);
        try std.testing.expect(fixture.engine.gameplay_input_blocked);
        try std.testing.expectEqual(.never, fixture.input.cursor_capture);
        game.handleMapAction(.{ .teleport_xy = .{ 10.5, 10.5 } });
        try std.testing.expectEqualDeep(pending, game.map_teleport.?);
        const view = game.mapView(&fixture.scene);
        try std.testing.expect(view.teleport_pending);
        try std.testing.expectEqualStrings("Finding a safe surface...", view.teleport_status.?);
    }
    try finishMapTeleport(game);
    try std.testing.expectEqual(Position{ -10.5, -10.5, -16 }, game.player.?.position);
    try std.testing.expect(game.overlay == .none and !fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(null, game.map_teleport_error);
}

test "map teleport timeout restores controls while preserving edits and ignores late search replies" {
    if (comptime !world_map.debug_teleport_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |submitted| {
        const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
        const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .flat);
        defer service.destroy();
        var fixture: StreamingTest = .{};
        fixture.initWithLayout(&layout);
        defer fixture.deinit();
        const game = &fixture.game;
        game.world_data = service;
        game.world_client = try service.createClient();
        const original: Position = .{ 0.5, 0.5, -16 };
        game.player = PlayerController.init(std.testing.allocator, original);
        game.player.?.applyCamera(&fixture.camera);
        const camera_position = fixture.camera.position;
        game.block_interaction.inventory = .planks;
        const block = [3]u32{ 42, 42, 48 };
        if (!submitted) {
            try game.world.?.insertChunk(layout.origin_chunk, WorldChunk.initEmpty());
            game.world.?.setBlockUnchecked(block, .dirt);
            try std.testing.expectEqual(1, game.world.?.pending_operations.items.len);
        }
        fixture.engine.real_time = 10;
        game.setOverlay(.world_map);
        game.handleMapAction(.{ .teleport_xy = .{ -10.5, -10.5 } });
        const deadline = game.map_teleport.?.deadline;
        try std.testing.expectEqual(@as(f64, 40), deadline);
        fixture.engine.real_time = deadline - 0.001;
        game.updateMapTeleport();
        const request_id = game.map_teleport.?.request_id;
        try std.testing.expectEqual(submitted, request_id != null);
        game.handleMapAction(.{ .close = true });
        try std.testing.expectEqual(.world_map, game.overlay);
        fixture.engine.real_time = deadline;
        game.updateMapTeleport();
        try std.testing.expectEqual(null, game.map_teleport);
        try std.testing.expectEqualStrings("Teleport timed out; try again", game.map_teleport_error.?);
        try std.testing.expect(!game.mapView(&fixture.scene).teleport_pending);
        try std.testing.expectEqual(original, game.player.?.position);
        try std.testing.expectEqual(camera_position, fixture.camera.position);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.block_interaction.inventory.?);
        if (submitted) {
            game.handleMapAction(.{ .teleport_xy = .{ 10.5, 10.5 } });
            game.updateMapTeleport();
            try std.testing.expect(game.map_teleport.?.request_id.? != request_id.?);
            try finishMapTeleport(game);
            try std.testing.expectEqual(Position{ 10.5, 10.5, -16 }, game.player.?.position);
        } else {
            try std.testing.expectEqual(1, game.world.?.pending_operations.items.len);
            try std.testing.expectEqual(null, game.world.?.pending_operations.items[0].request_id);
            try std.testing.expect(try game.world.?.isBlockSolid(block));
            game.handleMapAction(.{ .close = true });
        }
        try std.testing.expect(game.overlay == .none and !fixture.engine.gameplay_input_blocked);
    }
}

test "canceling exit allows a new teleport without applying an abandoned search reply" {
    if (comptime !world_map.debug_teleport_enabled) return error.SkipZigTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    game.world_client = try service.createClient();
    const original: Position = .{ 0.5, 0.5, -16 };
    game.player = PlayerController.init(std.testing.allocator, original);
    game.setOverlay(.world_map);
    game.handleMapAction(.{ .teleport_xy = .{ -10.5, -10.5 } });
    game.updateMapTeleport();
    const old_id = game.map_teleport.?.request_id.?;
    game.beginExit();
    try std.testing.expect(game.exit_requested);
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expectEqual(null, game.map_teleport);
    game.cancelExit();
    game.setOverlay(.world_map);
    game.handleMapAction(.{ .teleport_xy = .{ 10.5, 10.5 } });
    game.updateMapTeleport();
    try std.testing.expect(game.map_teleport.?.request_id.? != old_id);
    try finishMapTeleport(game);
    try std.testing.expectEqual(Position{ 10.5, 10.5, -16 }, game.player.?.position);
    try std.testing.expectEqual(.none, game.overlay);
}

test "debug map spectator teleport preserves the original player and spectator orientation" {
    if (comptime !world_map.debug_teleport_enabled) return error.SkipZigTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    game.control_mode = .spectator;
    var spectator: std.meta.Child(@TypeOf(fixture.scene.spectator_camera)) = .{
        .camera = &fixture.camera,
        .input_controller = @ptrCast(&fixture.input),
        .yaw = 1.2,
        .pitch = -0.3,
    };
    fixture.scene.spectator_camera = &spectator;
    const original: Position = .{ 0.5, 0.5, -16 };
    game.player = PlayerController.init(std.testing.allocator, original);
    game.setOverlay(.world_map);
    game.handleMapAction(.{ .teleport_xy = .{ -31.5, 31.5 } });
    try std.testing.expectEqual(Position{ -31.5, 31.5, -12 }, fixture.camera.position);
    try std.testing.expectEqual(original, game.player.?.position);
    try std.testing.expectEqual(@as(f32, 1.2), spectator.yaw);
    try std.testing.expectEqual(@as(f32, -0.3), spectator.pitch);
    try std.testing.expectEqual(null, game.map_teleport);
    try std.testing.expect(game.overlay == .none and !fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.always, fixture.input.cursor_capture);
}

test "map teleport dispatch rejects closed maps and release builds" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.player = PlayerController.init(std.testing.allocator, .{ 0, 0, 0 });
    fixture.game.handleMapAction(.{ .teleport_xy = .{ 1.5, 1.5 } });
    try std.testing.expectEqual(null, fixture.game.map_teleport);
    if (comptime !world_map.debug_teleport_enabled) {
        fixture.game.setOverlay(.world_map);
        // No service is wired: release dispatch must stop before any lookup.
        fixture.game.handleMapAction(.{ .teleport_xy = .{ 1.5, 1.5 } });
        try std.testing.expectEqual(null, fixture.game.map_teleport);
        try std.testing.expectEqual(Position{ 0, 0, 0 }, fixture.game.player.?.position);
    }
}

test "map Escape, menu, and exit transitions preserve modal input capture" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(!fixture.engine.paused);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);

    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.menu, game.overlay);
    try std.testing.expect(fixture.engine.paused);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
    try std.testing.expectEqual(.menu, game.overlay);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.never, fixture.input.cursor_capture);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));

    game.setOverlay(.world_map);
    game.setOverlay(.menu);
    try std.testing.expectEqual(.menu, game.overlay);
    try std.testing.expect(fixture.engine.paused);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.never, fixture.input.cursor_capture);
    game.handleMenuAction(.resume_game);
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(!fixture.engine.paused);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.always, fixture.input.cursor_capture);

    game.setOverlay(.world_map);
    game.beginExit();
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(fixture.engine.paused);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.none, game.overlay);
    game.cancelExit();
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(!fixture.engine.paused);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.always, fixture.input.cursor_capture);
}

test "debug cursor blocks game controls while preserving simulation and modal input" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const toggle: KeyParams = .{ .key = .F3, .mods = .{} };
    const escape: KeyParams = .{ .key = .escape, .mods = .{} };
    if (comptime !debug_cursor_enabled) {
        try std.testing.expect(!handleUIKeyPress(game, toggle));
        try std.testing.expect(!fixture.engine.gameplay_input_blocked);
        try std.testing.expectEqual(.always, fixture.input.cursor_capture);
        return;
    }

    game.block_interaction.press(.key);
    game.jump_requested = true;
    fixture.input.cursor_position_delta = .{ 5, 10 };
    fixture.engine.previous_update = std.Io.Timestamp.zero;
    fixture.engine.frame_delta = 0.25;
    try std.testing.expect(handleUIKeyPress(game, toggle));
    try std.testing.expect(game.debug_cursor and fixture.engine.gameplay_input_blocked);
    try std.testing.expect(fixture.engine.debug_panels_interactive);
    try std.testing.expect(!fixture.engine.paused and game.overlay == .none);
    try std.testing.expectEqual(std.Io.Timestamp.zero, fixture.engine.previous_update.?);
    try std.testing.expectEqual(0.25, fixture.engine.frame_delta);
    try std.testing.expectEqual(.never, fixture.input.cursor_capture);
    try std.testing.expectEqual([2]f32{ 0, 0 }, fixture.input.cursor_position_delta);
    try std.testing.expectEqual(null, game.block_interaction.requested);
    try std.testing.expect(!game.jump_requested);

    for ([_]zglfw.Key{ .m, .g, .b, .tab, .q, .e, .space }) |key| {
        const params: KeyParams = .{ .key = key, .mods = .{} };
        try std.testing.expect(handleUIKeyPress(game, params));
        handleKeyPress(game, params);
    }
    for ([_]zglfw.Key{ .b, .e, .r }) |key| {
        try std.testing.expect(handleUIKeyPress(game, .{ .key = key, .mods = .{ .control = true } }));
    }
    for ([_]zglfw.MouseButton{ .left, .right }) |button| {
        const params: MouseButtonParams = .{ .button = button, .mods = .{} };
        try std.testing.expect(handleExtractionMousePress(game, params));
        handleMouseButtonPress(game, params);
    }
    try std.testing.expect(!game.jump_requested and !game.extraction_click and !game.extraction_draft.active());
    try std.testing.expect(game.overlay == .none and !game.hand_craft_open and game.blueprint_tool.mode == .none);
    try std.testing.expectEqual(null, game.block_interaction.requested);
    try std.testing.expectEqual(0, game.tool_commands.items.len);
    game.updateGameplayInputBlock();
    try std.testing.expect(fixture.engine.gameplay_input_blocked);

    fixture.input.cursor_position_delta = .{ 20, 30 };
    try std.testing.expect(handleUIKeyPress(game, escape));
    try std.testing.expect(!game.debug_cursor and !fixture.engine.gameplay_input_blocked and game.overlay == .none);
    try std.testing.expect(!fixture.engine.debug_panels_interactive);
    try std.testing.expectEqual(.always, fixture.input.cursor_capture);
    try std.testing.expectEqual([2]f32{ 0, 0 }, fixture.input.cursor_position_delta);
    try std.testing.expect(handleUIKeyPress(game, toggle));
    try std.testing.expect(handleUIKeyPress(game, toggle));
    try std.testing.expect(!game.debug_cursor and !fixture.engine.gameplay_input_blocked);

    try std.testing.expect(handleUIKeyPress(game, toggle));
    game.setOverlay(.world_map);
    try std.testing.expect(!game.debug_cursor and fixture.engine.gameplay_input_blocked);
    try std.testing.expect(!fixture.engine.debug_panels_interactive);
    try std.testing.expect(handleUIKeyPress(game, toggle));
    try std.testing.expect(game.overlay == .world_map and !game.debug_cursor);
    try std.testing.expect(handleUIKeyPress(game, escape));
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expect(handleUIKeyPress(game, escape));
    try std.testing.expect(handleUIKeyPress(game, toggle));
    try std.testing.expect(game.overlay == .menu and !game.debug_cursor and fixture.engine.paused);
    try std.testing.expect(fixture.engine.debug_panels_interactive);
    try std.testing.expect(handleUIKeyPress(game, escape));
    try std.testing.expect(!fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
    try std.testing.expect(!fixture.engine.debug_panels_interactive);

    game.blueprint_tool.mode = .capture;
    try std.testing.expect(handleUIKeyPress(game, toggle));
    try std.testing.expect(game.blueprint_tool.mode == .capture and !game.debug_cursor);
    game.blueprint_tool.mode = .none;
    try StreamingTest.chooseWorkTool(game, .quarry);
    try std.testing.expect(game.extraction_draft.active());
    try std.testing.expect(handleUIKeyPress(game, toggle));
    try std.testing.expect(!game.debug_cursor and game.extraction_draft.active());
    try std.testing.expect(handleUIKeyPress(game, escape));
    try std.testing.expect(!game.extraction_draft.active());

    try std.testing.expect(handleUIKeyPress(game, toggle));
    game.beginExit();
    try std.testing.expect(!game.debug_cursor and fixture.engine.gameplay_input_blocked);
    try std.testing.expect(!fixture.engine.debug_panels_interactive);
    game.cancelExit();
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.always, fixture.input.cursor_capture);
}

test "world map freezes spectator movement and look without replaying mouse deltas" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    var spectator: std.meta.Child(@TypeOf(fixture.scene.spectator_camera)) = .{
        .camera = &fixture.camera,
        .input_controller = @ptrCast(&fixture.input),
        .yaw = 0.7,
        .pitch = -0.2,
    };
    fixture.scene.spectator_camera = &spectator;
    fixture.scene.spectator_enabled = true;
    fixture.scene.engine = &fixture.engine;
    fixture.scene.previous_frame_time = 1;
    fixture.game.control_mode = .spectator;
    try fixture.input.pressed_keys.put(.w, {});
    const position = fixture.camera.position;
    fixture.game.setOverlay(.world_map);
    fixture.input.cursor_position_delta = .{ 10, 20 };
    fixture.scene.update(2);
    try std.testing.expectEqualDeep(position, fixture.camera.position);
    try std.testing.expectEqual(@as(f32, 0.7), spectator.yaw);
    try std.testing.expectEqual(@as(f32, -0.2), spectator.pitch);
    fixture.game.setOverlay(.none);
    fixture.scene.update(2.1);
    try std.testing.expect(!std.meta.eql(position, fixture.camera.position));
    try std.testing.expectEqual(@as(f32, 0.7), spectator.yaw);
    try std.testing.expectEqual(@as(f32, -0.2), spectator.pitch);
}

test "map view retains the original player pose during spectator excursions" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.player = PlayerController.init(std.testing.allocator, .{ 1.5, 2.5, 3 });
    fixture.game.player.?.yaw = 0.5;
    fixture.camera.updatePosition(.{ 100, 101, 102 });
    var spectator: std.meta.Child(@TypeOf(fixture.scene.spectator_camera)) = .{
        .camera = &fixture.camera,
        .input_controller = @ptrCast(&fixture.input),
        .yaw = 2,
    };
    fixture.scene.spectator_camera = &spectator;
    const player_view = fixture.game.mapView(&fixture.scene);
    try std.testing.expectEqualDeep(Position{ 1.5, 2.5, 3 }, player_view.player.?.position);
    try std.testing.expectEqual(@as(f32, 0.5), player_view.player.?.yaw);
    try std.testing.expectEqual(null, player_view.spectator);
    fixture.game.control_mode = .spectator;
    const spectator_view = fixture.game.mapView(&fixture.scene);
    try std.testing.expectEqualDeep(player_view.player, spectator_view.player);
    try std.testing.expectEqualDeep(fixture.camera.position, spectator_view.spectator.?.position);
    try std.testing.expectEqual(@as(f32, 2), spectator_view.spectator.?.yaw);
}

test "held motion sampling uses actual active-camera movement and material selection preserves motion" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    fixture.engine.frame_delta = 1.0 / 60.0;
    game.player = PlayerController.init(std.testing.allocator, .{ 0, 0, 0 });
    game.player.?.grounded = true;
    fixture.camera.updatePosition(.{ 0, 0, 1.6 });
    game.updateHeldMotion();
    // Pushing into an obstacle must not animate a walk in place.
    try fixture.input.pressed_keys.put(.w, {});
    for (0..60) |_| game.updateHeldMotion();
    try std.testing.expectEqualDeep(held_item_motion.Offset{}, game.held_motion.offset);
    for (0..10) |_| {
        fixture.camera.translate(.{ 0, 5.0 / 60.0, 0 });
        game.updateHeldMotion();
    }
    try std.testing.expect(@abs(game.held_motion.offset.translation[1]) + @abs(game.held_motion.offset.translation[2]) > 0.001);
    const previous = game.held_motion.previous;
    game.control_mode = .spectator;
    handleKeyPress(game, .{ .key = .three, .mods = .{} });
    try std.testing.expectEqual(previous, game.held_motion.previous);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.tree_trunk, game.selected_material);
    // Spectator samples its camera, not the frozen player's feet.
    var spectator: std.meta.Child(@TypeOf(@as(Scene, undefined).spectator_camera)) = .{
        .camera = &fixture.camera,
        .input_controller = @ptrCast(&fixture.input),
    };
    fixture.scene.spectator_camera = &spectator;
    game.control_mode = .spectator;
    game.held_motion.reset();
    game.updateHeldMotion();
    for (0..30) |_| {
        fixture.camera.translate(.{ 5.0 / 60.0, 0, 0 });
        game.updateHeldMotion();
    }
    try std.testing.expect(@abs(game.held_motion.offset.translation[0]) > 0.001);
    fixture.input.focused = false;
    game.updateHeldMotion();
    try std.testing.expectEqualDeep(held_item_motion.Offset{}, game.held_motion.offset);
}

test "held pitch shift follows the active controller even when the item is hidden" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    fixture.engine.frame_delta = 1.0 / 60.0;
    game.player = PlayerController.init(std.testing.allocator, .{ 0, 0, 0 });
    game.player.?.grounded = true;
    var spectator: std.meta.Child(@TypeOf(@as(Scene, undefined).spectator_camera)) = .{
        .camera = &fixture.camera,
        .input_controller = @ptrCast(&fixture.input),
    };
    fixture.scene.spectator_camera = &spectator;
    for ([_]@TypeOf(game.control_mode){ .player, .spectator }) |mode| {
        game.control_mode = mode;
        game.player.?.pitch = 0;
        spectator.pitch = 0;
        game.held_motion.reset();
        game.updateHeldMotion();
        for ([_]f32{ -0.6, 0.6 }) |pitch| {
            // The inactive controller deliberately looks in the opposite direction.
            game.player.?.pitch = if (mode == .player) pitch else -pitch;
            spectator.pitch = if (mode == .spectator) pitch else -pitch;
            for (0..300) |_| game.updateHeldMotion();
            const expected = -@sin(pitch) * game.held_motion.tuning.pitch_shift;
            try std.testing.expectApproxEqAbs(expected, game.held_motion.offset.translation[1], 0.000001);
            try std.testing.expectEqualDeep(@as(held_item_motion.Vec3, @splat(0)), game.held_motion.offset.rotation_degrees);
            fixture.input.focus_changed = true;
            game.updateHeldMotion();
            try std.testing.expectApproxEqAbs(expected, game.held_motion.offset.translation[1], 0.000001);
            fixture.input.focus_changed = false;
            fixture.input.focused = false;
            game.updateHeldMotion();
            try std.testing.expectApproxEqAbs(expected, game.held_motion.offset.translation[1], 0.000001);
            fixture.input.focused = true;
            fixture.engine.frame_delta = 0.3;
            game.updateHeldMotion();
            try std.testing.expectApproxEqAbs(expected, game.held_motion.offset.translation[1], 0.000001);
            fixture.engine.frame_delta = 1.0 / 60.0;
            game.updateHeldMotion();
            try std.testing.expectApproxEqAbs(expected, game.held_motion.offset.translation[1], 0.000001);
        }
    }
}

test "held material follows player inventory and observer selection without a target" {
    var game: Game = .{ .allocator = std.testing.allocator, .engine = undefined };
    for ([_]block_targeting.Mode{ .removing, .putting }) |mode| {
        game.block_mode = mode;
        game.block_interaction.inventory = null;
        try std.testing.expectEqual(null, game.heldMaterial());
        game.block_interaction.inventory = .crushed_stone;
        game.selected_material = .tree_trunk;
        try std.testing.expectEqual(voxel_chunk_module.BlockType.crushed_stone, game.heldMaterial().?);
    }
    game.control_mode = .spectator;
    game.block_mode = .putting;
    for ([_]voxel_chunk_module.BlockType{ .dirt, .crushed_stone, .tree_trunk, .planks, .rebar, .reinforced_concrete }) |material| {
        game.selected_material = material;
        try std.testing.expectEqual(material, game.heldMaterial().?);
    }
    game.block_mode = .removing;
    try std.testing.expectEqual(null, game.heldMaterial());
}

const hand_craft_empty_message = "You need a block in your hands to craft.";
const hand_craft_unavailable_message = "Could not craft. Try again.";
const hand_craft_inventory_wait_message = "Waiting for inventory...";
const hand_craft_no_recipes_message = "No recipes for this block.";
const hand_craft_title = "Hand crafting";

fn handRecipeName(recipe: hand_crafting.Recipe) [:0]const u8 {
    return switch (recipe) {
        .planks => "Planks",
        .toolbox, .toolbox_from_planks => "Toolbox",
        .pallet => "Pallet",
        .basket => "Basket",
        .sapling => "Sapling",
    };
}

const HandCraftUITest = struct {
    fn initGUI() void {
        zgui.init(std.testing.allocator);
        zgui.io.setIniFilename(null);
        zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
        zgui.io.setDisplaySize(1280, 720);
        _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
        var dpi = zgui_utils.DpiScaling.init();
        dpi.update(.{ 1, 1 });
    }

    fn frame(game: *Game) void {
        zgui.newFrame();
        onRender(game.engine, undefined, game);
        zgui.render();
    }

    fn window(name: []const u8) ?zgui.DrawList {
        const data = zgui.getDrawData();
        for (data.cmd_lists.items[0..@intCast(data.cmd_lists.len)]) |list| {
            if (std.mem.eql(u8, name, std.mem.span(list.getOwnerName().?))) return list;
        }
        return null;
    }

    // Find the actual rendered buttons; no test-only widget coordinates or action hooks.
    fn click(game: *Game, index: usize, count: usize) !void {
        try clickWindowButton(game, hand_craft_title, index, count);
    }

    fn clickWindowButton(game: *Game, name: []const u8, index: usize, count: usize) !void {
        zgui.io.addMousePositionEvent(-100, -100);
        frame(game);
        frame(game);
        const bounds = try buttonBounds(name);
        const spacing = zgui.getStyle().item_spacing[1];
        const height = (bounds.max[1] - bounds.min[1] - spacing * @as(f32, @floatFromInt(count - 1))) / @as(f32, @floatFromInt(count));
        zgui.io.addMousePositionEvent((bounds.min[0] + bounds.max[0]) / 2, bounds.min[1] + height / 2 + @as(f32, @floatFromInt(index)) * (height + spacing));
        clickAtCursor(game);
    }

    fn buttonBounds(name: []const u8) !SimulationHudTest.Bounds {
        const list = window(name) orelse return error.DialogNotDrawn;
        const color = zgui.colorConvertFloat4ToU32(zgui.getStyle().colors[@backingInt(zgui.StyleCol.button)]);
        var bounds: SimulationHudTest.Bounds = .{};
        for (list.getVertexBuffer()) |vertex| if (vertex.color & 0x00ffffff == color & 0x00ffffff) bounds.add(vertex.pos);
        try bounds.expectDrawn();
        return bounds;
    }

    fn clickAtCursor(game: *Game) void {
        frame(game);
        zgui.io.addMouseButtonEvent(.left, true);
        handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
        frame(game);
        zgui.io.addMouseButtonEvent(.left, false);
        handleMouseButtonRelease(game, .{ .button = .left, .mods = .{} });
        frame(game);
    }

    // Compare the actual Game draw's text glyphs with the expected English text,
    // using the same Dear ImGui font and size. This catches missing/clipped text
    // and unintended labels without testing a separate string-only UI model.
    fn expectDrawnText(name: []const u8, color: [4]f32, expected: []const u8, font_size: f32) !void {
        const list = window(name) orelse return error.TextWindowNotDrawn;
        const packed_color = zgui.colorConvertFloat4ToU32(color);
        const white_pixel = zgui.getFontTexUvWhitePixel();
        var actual: std.ArrayList([2]f32) = .empty;
        defer actual.deinit(std.testing.allocator);
        for (list.getVertexBuffer()) |vertex| if (vertex.color == packed_color and !std.meta.eql(vertex.uv, white_pixel)) {
            try actual.append(std.testing.allocator, vertex.uv);
        };
        const glyphs = (try std.unicode.utf8CountCodepoints(expected)) - std.mem.count(u8, expected, " ") - std.mem.count(u8, expected, "\n");
        try std.testing.expectEqual(glyphs * 4, actual.items.len);
        zgui.newFrame();
        zgui.getForegroundDrawList().addTextExtendedUnformatted(.{ 4, 4 }, packed_color, expected, .{ .font = zgui.getFont(), .font_size = font_size * zgui.getStyle().font_scale_dpi });
        zgui.render();
        const reference = window("##Foreground").?.getVertexBuffer();
        try std.testing.expectEqual(actual.items.len, reference.len);
        for (actual.items, reference) |uv, vertex| try std.testing.expectEqualDeep(uv, vertex.uv);
    }

    fn expectDialogError() !void {
        const list = window(hand_craft_title) orelse return error.DialogNotDrawn;
        const color = zgui.colorConvertFloat4ToU32(.{ 1, 0.35, 0.25, 1 });
        var count: usize = 0;
        for (list.getVertexBuffer()) |vertex| if (vertex.color == color) {
            count += 1;
        };
        const glyphs = (try std.unicode.utf8CountCodepoints(hand_craft_unavailable_message)) - std.mem.count(u8, hand_craft_unavailable_message, " ");
        try std.testing.expectEqual(glyphs * 4, count);
    }

    fn acquire(game: *Game, material: voxel_chunk_module.BlockType) !void {
        const client = game.world_client.?;
        client.publishCheckpoint(.{ .id = game.player_id, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
        const cell: [3]u32 = .{ 10, 10, test_layout.size_in_blocks[2] / 2 - consts.CHUNK_SIZE / 2 };
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(client, .{ .block = cell, .action = .{ .put = material } })).status);
        const coords, _ = world_module.splitBlockCoords(cell);
        const token = client.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
        var replies: std.ArrayList(ChunkResponse) = .empty;
        defer {
            for (replies.items) |reply| reply.deinit(std.testing.allocator);
            replies.deinit(std.testing.allocator);
        }
        var sequence: ?u64 = null;
        while (sequence == null and try client.waitResponses(&replies)) {
            for (replies.items) |reply| if (reply.subscription_id == token and reply.data == .blocks) {
                sequence = reply.data.blocks.chunk.cell_changes.sequence;
            };
            for (replies.items) |reply| reply.deinit(std.testing.allocator);
            replies.clearRetainingCapacity();
        }
        const result = try StreamingTest.serviceOperation(client, .{ .block = cell, .action = .remove, .player = .{ .id = game.player_id, .expected_sequence = sequence.?, .inventory_revision = 0 } });
        try std.testing.expectEqual(.success, result.status);
        game.updateHandCraft();
        try std.testing.expectEqual(material, game.block_interaction.inventory.?);
    }

    fn settle(game: *Game, active: bool) !void {
        for (0..5000) |_| {
            game.updateHandCraft();
            if (game.hand_craft_pending == null and game.hand_craft_state != null and (game.hand_craft_state.?.craft != null) == active) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.CraftUITimeout;
    }

    fn open(game: *Game) !void {
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
        try std.testing.expect(game.hand_craft_open and game.engine.gameplay_input_blocked and !game.engine.paused);
        frame(game);
        frame(game);
    }
};

test "held food crate shows exact projected units and reconciles without double decay" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    game.world_client = try service.createClient();
    const initial: hand_crafting.State = .{
        .world_session = service.world_session,
        .revision = 1,
        .player_id = game.player_id,
        .time = .{},
        .inventory = .food_crate,
        .crate = .{ .crate = .{ .units = .init(151) }, .settled_tick = .zero },
        .inventory_revision = 1,
        .craft_generation = 0,
        .craft = null,
    };
    game.acceptHandCraftState(initial);
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("##held-food", .{ 1, 1, 1, 1 }, "151 / 1000 food", 16);

    try service.advanceTo(.{ .milliseconds = 30_000 });
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("##held-food", .{ 1, 1, 1, 1 }, "101 / 1000 food", 16);
    var settled = initial;
    settled.revision = 2;
    settled.inventory_revision = 2;
    settled.time = .{ .milliseconds = 30_000 };
    settled.crate = initial.crate.?.project(.at(settled.time));
    game.acceptHandCraftState(settled);
    game.acceptHandCraftState(initial);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("##held-food", .{ 1, 1, 1, 1 }, "101 / 1000 food", 16);

    try service.advanceTo(.{ .milliseconds = 120_000 });
    HandCraftUITest.frame(game);
    try std.testing.expectEqual(null, HandCraftUITest.window("##held-food"));
    try std.testing.expectEqual(null, game.heldMaterial());
}

test "food container surface stays visible and changes fill between chunk updates" {
    const allocator = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
    try fixture.grid.chunks.append(allocator, .{ .chunk_origin = fixture.camera.chunk });
    try fixture.grid.chunks.items[0].food_containers.append(allocator, .{
        .coords = .{ 0, 5, 0 },
        .material = .food_crate,
        .units = 151,
        .settled_tick = 3,
    });
    const center: [3]f64 = .{
        @as(f64, @floatFromInt(fixture.camera.chunk[0])) * consts.CHUNK_SIZE + 0.5,
        @as(f64, @floatFromInt(fixture.camera.chunk[1])) * consts.CHUNK_SIZE + 5.5,
        @as(f64, @floatFromInt(fixture.camera.chunk[2])) * consts.CHUNK_SIZE + 0.5,
    };
    const game = &fixture.game;
    try game.buildFoodRenderInstances(&fixture.scene, @fromBackingInt(4));
    try std.testing.expectEqualSlices(cargo_renderer.GPU_Instance, &.{cargo_renderer.foodContainerInstance(&fixture.camera, center, .food_crate, 2)}, game.food_render_instances.items);
    try game.buildFoodRenderInstances(&fixture.scene, @fromBackingInt(5));
    try std.testing.expectEqualSlices(cargo_renderer.GPU_Instance, &.{cargo_renderer.foodContainerInstance(&fixture.camera, center, .food_crate, 1)}, game.food_render_instances.items);
    try game.buildFoodRenderInstances(&fixture.scene, @fromBackingInt(7));
    try std.testing.expectEqual(0, game.food_render_instances.items.len);
}

test "gatherer Mouse2 management and empty-hand pickup use the streamed basket lifetime" {
    const allocator = std.testing.allocator;
    const service = try WorldDataService.create(std.testing.io, allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    game.world_data = service;
    game.world_client = try service.createClient();
    game.world_client.?.publishCheckpoint(.{ .id = game.player_id, .feet = .{ 0, 0, -16 }, .yaw = 0, .pitch = 0 });
    fixture.input.focused = true;
    fixture.camera.updatePosition(.{ 0.5, 0.5, -15.5 });
    const target = StreamingTest.toolTarget();
    const cell: [3]u32 = .{ target[0], target[1], target[2] - consts.CHUNK_SIZE / 2 };
    const coords, const local = world_module.splitBlockCoords(cell);
    const edit = try StreamingTest.serviceOperation(try service.createClient(), .{ .block = cell, .action = .{ .put = .basket } });
    try std.testing.expectEqual(.success, edit.status);
    game.requestChunkMode(coords, .blocks);

    const View = struct {
        const Stage = enum { registered, stopped, picked_up, enabled, retired };

        fn wait(current: *Game, basket: [3]u32, stage: Stage) !void {
            for (0..5000) |_| {
                _ = current.receiveChunks();
                current.receiveGathererResults();
                current.updateGathererDialog();
                const record = if (current.world.?.gathererAt(basket)) |snapshot| snapshot.record else null;
                const settled = switch (stage) {
                    .registered => record != null and current.world.?.physicalBlock(basket) == .basket,
                    .stopped => record != null and !record.?.enabled and current.gatherer_dialog.?.pending == null,
                    .picked_up => record != null and record.?.units == .zero and current.gatherer_pending_take == null,
                    .enabled => record != null and record.?.enabled and current.gatherer_dialog.?.pending == null,
                    .retired => record == null and current.gatherer_dialog == null,
                };
                if (settled) return;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            return error.GathererClientTimeout;
        }
    };
    try View.wait(game, cell, .registered);
    const chunk_id = game.layout().encodeChunkCoords(coords);
    const registration = world.gathererAt(cell).?;
    const registration_revision = world.gatherers.revisionAt(chunk_id);
    const right_click: MouseButtonParams = .{ .button = .right, .mods = .{} };
    handleMouseButtonPress(game, right_click);
    const dialog_target = game.gatherer_dialog.?.target;
    try std.testing.expectEqual(cell, dialog_target.aim_cell);
    try std.testing.expect(game.engine.gameplay_input_blocked);

    try fixture.grid.chunks.append(allocator, .{ .chunk_origin = coords });
    try fixture.grid.chunks.items[0].food_containers.append(allocator, .{ .coords = .{ local[0], local[1], local[2] }, .material = .basket });
    const center: [3]f64 = .{ @as(f64, @floatFromInt(cell[0])) + 0.5, @as(f64, @floatFromInt(cell[1])) + 0.5, @as(f64, @floatFromInt(cell[2])) + 0.5 };
    try service.advanceTo(.{ .milliseconds = 30_000 });
    try game.buildFoodRenderInstances(&fixture.scene, game.foodTick());
    try std.testing.expectEqualSlices(cargo_renderer.GPU_Instance, &.{cargo_renderer.foodContainerInstance(&fixture.camera, center, .basket, 0)}, game.food_render_instances.items);
    try service.advanceTo(.{ .milliseconds = 75_000 });
    try game.buildFoodRenderInstances(&fixture.scene, game.foodTick());
    try std.testing.expectEqualSlices(cargo_renderer.GPU_Instance, &.{cargo_renderer.foodContainerInstance(&fixture.camera, center, .basket, 10)}, game.food_render_instances.items);

    game.submitGathererManagement(.{ .stop = dialog_target });
    try std.testing.expect(game.gatherer_dialog.?.pending != null);
    try View.wait(game, cell, .stopped);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(blueprint_renderer.frame_instance_count, game.food_coverage_frame.?.count);
    const coverage = game.foodCoverageShape().?;
    try std.testing.expectEqual(@as(i64, 240), coverage.max[0] - coverage.min[0]);
    try std.testing.expectEqual(@as(i64, 105), coverage.min[2]);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(null, game.food_coverage_frame);
    try std.testing.expectEqual(0, game.blueprint_render_instances.items.len);
    try service.advanceTo(.{ .milliseconds = 90_000 });
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expect(game.gatherer_pending_take != null);
    handleMouseButtonRelease(game, .{ .button = .left, .mods = .{} });
    try View.wait(game, cell, .picked_up);
    try std.testing.expectEqual(.food_crate, game.block_interaction.inventory.?);
    try std.testing.expectEqual(@as(u32, 950), game.block_interaction.crate.?.crate.units.count());
    try std.testing.expectEqual(null, game.block_interaction.pending);
    try std.testing.expectEqual(@as(f64, 0.25), world.gathererAt(cell).?.record.project(game.gathererTime()).progress);

    handleMouseButtonPress(game, right_click);
    game.submitGathererManagement(.{ .enable = dialog_target });
    try View.wait(game, cell, .enabled);
    game.submitGathererManagement(.{ .stop = dialog_target });
    try View.wait(game, cell, .stopped);
    const removal: world_module.BlockOperation = .{ .block = cell, .action = .remove };
    try std.testing.expectEqual(.gatherer_claim, world.previewOperation(removal).failure.?.reason);
    const floor: world_module.BlockOperation = .{ .block = .{ cell[0], cell[1], cell[2] - 1 }, .action = .remove };
    try std.testing.expectEqual(.gatherer_claim, world.previewOperation(floor).failure.?.reason);
    game.submitGathererManagement(.{ .unregister = dialog_target });
    try View.wait(game, cell, .retired);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(null, game.food_coverage_frame);
    try std.testing.expectEqual(.basket, world.physicalBlock(cell).?);
    try std.testing.expectEqual(.success, world.previewOperation(removal).status);
    try std.testing.expect(!game.engine.gameplay_input_blocked);

    var late: world_data_service.ResponsePackage = .{ .world_session = service.world_session };
    defer late.deinit(allocator);
    try late.responses.append(allocator, .{
        .coords = coords,
        .subscription_id = game.chunk_subscriptions.get(chunk_id),
        .gatherer_refs = try allocator.dupe(gatherer_stream.Snapshot, &.{registration}),
        .gatherer_revision = registration_revision,
        .data = .acknowledgement,
    });
    try std.testing.expect(game.applyPackage(&late));
    late.responses.clearRetainingCapacity();
    try std.testing.expectEqual(null, world.gathererAt(cell));
}

test "food coverage opens with Mouse2 on a stopped wrapped warehouse and follows current data" {
    const allocator = std.testing.allocator;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 4, 4 } });
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const cell: [3]u32 = .{ 0, 2, 122 };
    const coords, _ = world_module.splitBlockCoords(cell);
    try world.insertChunk(coords, WorldChunk.initEmpty());
    world.setBlockUnchecked(cell, .pallet);
    world.pending_operations.clearRetainingCapacity();
    fixture.camera.updatePosition(.{ -127.5, -63.5, 58.1 });
    fixture.camera.updateView(zmath.identity());

    const cache = &world.warehouses;
    const record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 8, .lifetime = 8 },
        .geometry = try warehouse_layout.Geometry.fromMinimum(layout.size_in_blocks, .{ 254, 2, 122 }, .{ 5, 4 }),
        .material = .food_crate,
        .active = 0,
        .enabled = false,
        .revision = 1,
    };
    _ = cache.acceptSession(91);
    _ = try cache.installChunk(allocator, layout.encodeChunkCoords(coords), 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
    cache.subscribed(record.identity, 1);
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } }));
    const mouse2: MouseButtonParams = .{ .button = .right, .mods = .{} };
    handleMouseButtonPress(game, mouse2);
    try std.testing.expectEqual(record.identity, game.warehouse_tool.dialog.?.management);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(blueprint_renderer.FrameDraw{ .start = 0, .count = 12 }, game.food_coverage_frame.?);
    const rail = game.blueprint_render_instances.items[0];
    const half_thickness = rail.scale[1] / 2;
    try std.testing.expectApproxEqAbs(@as(f32, -62), rail.position[0] + half_thickness, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0), rail.position[1] + half_thickness, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, -34), rail.position[2] + half_thickness, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 63), rail.position[0] + rail.scale[0] - half_thickness, 0.0001);
    const opposite = game.blueprint_render_instances.items[3];
    try std.testing.expectApproxEqAbs(@as(f32, 66), opposite.position[1] + half_thickness, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 32), opposite.position[2] + half_thickness, 0.0001);

    fixture.camera.updatePosition(.{ 128.5, -63.5, 58.1 });
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqualDeep(rail, game.blueprint_render_instances.items[0]);
    fixture.camera.updatePosition(.{ -127.5, -46, 58.1 });
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(null, game.food_coverage_frame);
    fixture.camera.updatePosition(.{ -127.5, -63.5, 58.1 });

    try std.testing.expect(cache.apply(.{ .unavailable = .{ .identity = record.identity, .subscription_id = 1 } }));
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(null, game.food_coverage_frame);
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } }));
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqualDeep(rail, game.blueprint_render_instances.items[0]);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(null, game.food_coverage_frame);
    try std.testing.expectEqual(0, game.blueprint_render_instances.items.len);

    handleMouseButtonPress(game, mouse2);
    try std.testing.expectEqual(record.identity, game.warehouse_tool.dialog.?.management);
    try std.testing.expect(cache.apply(.{ .retired = .{ .identity = record.identity, .subscription_id = 1 } }));
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(null, game.food_coverage_frame);
}

test "food wait UI ignores an earlier inspection and draws current construction and quarry costs" {
    const allocator = std.testing.allocator;
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 2);
    const game = &fixture.game;
    const world = &game.world.?;
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = allocator, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(allocator);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.food_wait_responses.items.deinit(allocator);
    game.world_client = &client;
    _ = game.construction_cache.acceptSession(service.world_session);
    const origin: Position = @floatFromInt(game.layout().origin_chunk * @as(ChunkCoords, @splat(consts.CHUNK_SIZE)));
    fixture.camera.updatePosition(Position{ 40.5, 37.5, 40.5 } - origin);
    fixture.camera.updateView(zmath.identity());
    const mouse2: MouseButtonParams = .{ .button = .right, .mods = .{} };
    handleMouseButtonPress(game, mouse2);
    const target = game.construction_inspection orelse return error.ConstructionDialogDidNotOpen;
    try std.testing.expectEqual([3]u32{ 40, 40, 40 }, target.cell);
    try std.testing.expect(game.engine.gameplay_input_blocked);
    HandCraftUITest.frame(game);
    const first = service.requests.items.items[0].inspect_food_wait;
    try std.testing.expect(target.identity.eql(first.object));

    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expect(!game.engine.gameplay_input_blocked);
    handleMouseButtonPress(game, mouse2);
    HandCraftUITest.frame(game);
    const second = service.requests.items.items[1].inspect_food_wait;
    try std.testing.expect(first.request_id != second.request_id);
    const wait: world_data_service.FoodWait = .{ .kind = .construction, .shortage = .{ .cost = .{ .labor = 20, .delivery = 50 }, .available = 55 } };
    var direct_wait = wait;
    direct_wait.from_workbench = true;
    try client.food_wait_responses.items.append(allocator, .{ .request_id = first.request_id, .object = first.object, .wait = direct_wait });
    game.receiveFoodWaitResponses();
    try std.testing.expectEqual(null, game.foodWait(first.object, true));

    try client.food_wait_responses.items.append(allocator, .{ .request_id = second.request_id, .object = second.object, .wait = wait });
    game.receiveFoodWaitResponses();
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("Construction site", .{ 1, 1, 1, 1 }, "Construction site\n2 blocks remaining\nWaiting for food\nRequired total   70 units\nAvailable nearby   55 units\nInstallation   20 units\nDelivery   50 units\nPayment location   Source warehouse\nClose", 16);

    fixture.engine.real_time = 0.5;
    HandCraftUITest.frame(game);
    const refresh = service.requests.items.items[2].inspect_food_wait;
    try client.food_wait_responses.items.append(allocator, .{ .request_id = refresh.request_id, .object = refresh.object, .wait = direct_wait });
    game.receiveFoodWaitResponses();
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("Construction site", .{ 1, 1, 1, 1 }, "Construction site\n2 blocks remaining\nWaiting for food\nRequired total   70 units\nAvailable nearby   55 units\nInstallation   20 units\nDelivery   50 units\nPayment location   Source workbench\nClose", 16);

    fixture.engine.real_time = 1;
    HandCraftUITest.frame(game);
    const paid = service.requests.items.items[3].inspect_food_wait;
    try client.food_wait_responses.items.append(allocator, .{ .request_id = paid.request_id, .object = paid.object, .wait = null });
    game.receiveFoodWaitResponses();
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("Construction site", .{ 1, 1, 1, 1 }, "Construction site\n2 blocks remaining\nClose", 16);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));

    try world.installExtractionClaims(game.layout().encodeChunkCoords(.{ 1, 1, 1 }), &.{.{ .id = 7, .bounds = .{ .min = .{ 40, 40, 40 }, .size = .{ 1, 1, 1 } } }});
    game.control_mode = .player;
    game.openWorkManagement();
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    const quarry = service.requests.items.items[4].inspect_food_wait;
    try std.testing.expectEqual(.quarry, quarry.object.kind);
    try client.food_wait_responses.items.append(allocator, .{
        .request_id = quarry.request_id,
        .object = quarry.object,
        .wait = .{ .kind = .quarry, .shortage = .{ .cost = .{ .labor = 30, .delivery = 40 }, .available = 55 } },
    });
    game.receiveFoodWaitResponses();
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("Nearby work orders", .{ 1, 1, 1, 1 }, "Nearby work orders\nDiscovered quarries and cutting orders within 30 m of their bounds.\nStop prevents new work. Accepted work finishes.\nClose (Esc / Shift+X)\nQuarry claims stay reserved. Manual mining remains available.\nQuarry #7: Enabled\nAt 40, 40, 40; size 1 x 1 x 1\nWaiting for food\nRequired total   70 units\nAvailable nearby   55 units\nMining   30 units\nDelivery   40 units\nStop automatic work", 16);
}

test "direct workbench food wait dialog shows base ranges and ignores dismissed replies" {
    const allocator = std.testing.allocator;
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = allocator, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(allocator);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.food_wait_responses.items.deinit(allocator);
    game.world_client = &client;
    game.control_mode = .spectator;

    const geometry: @import("workbench_registration.zig").Geometry = .{ .middle = .{ 45, 10, 113 }, .front = .south };
    const identity: workbench_stream.Identity = .{ .world_session = service.world_session, .id = 1 };
    const coords, _ = world_module.splitBlockCoords(geometry.middle);
    try world.insertChunk(coords, WorldChunk.initEmpty());
    world.setBlockUnchecked(geometry.middle, .planks);
    _ = world.workbenches.acceptSession(identity.world_session);
    _ = try world.workbenches.installChunk(allocator, game.layout(), game.layout().encodeChunkCoords(coords), 1, 1, &.{.{
        .identity = identity,
        .revision = 1,
        .npc_food_available = false,
        .record = .{
            .id = identity.id,
            .geometry = geometry,
            .phase = .enabled,
            .production = .{ .recipe = .planks, .output = .{ .len = 1, .materials = .{ .planks, .none, .none, .none } } },
        },
    }});
    fixture.camera.updatePosition(RegionalConstructionGameTest.view(game.layout(), geometry.middle) - Position{ 0, 2, 0.35 });
    fixture.camera.updateView(zmath.identity());
    const mouse2: MouseButtonParams = .{ .button = .right, .mods = .{} };
    handleMouseButtonPress(game, mouse2);
    try std.testing.expectEqual(identity, game.workbench_tool.dialog.?.identity);
    try std.testing.expect(game.engine.gameplay_input_blocked);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(0, game.blueprint_render_instances.items.len);
    HandCraftUITest.frame(game);
    const first = service.requests.items.items[0].inspect_food_wait;

    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expect(!game.engine.gameplay_input_blocked);
    HandCraftUITest.frame(game);
    try std.testing.expectEqual(null, HandCraftUITest.window("Workbench"));
    handleMouseButtonPress(game, mouse2);
    HandCraftUITest.frame(game);
    const current = service.requests.items.items[1].inspect_food_wait;
    try std.testing.expect(first.object.eql(current.object));
    try std.testing.expect(first.request_id != current.request_id);
    const wait: world_data_service.FoodWait = .{
        .kind = .workbench_direct,
        .shortage = .{ .cost = .{ .delivery = 32 }, .available = 5 },
        .from_workbench = true,
    };
    try client.food_wait_responses.items.append(allocator, .{ .request_id = first.request_id, .object = first.object, .wait = wait });
    game.receiveFoodWaitResponses();
    HandCraftUITest.frame(game);
    const heading = "Workbench\nAutomatic work enabled\nCurrent recipe   Planks\nWaiting for ingredients\n";
    const contents =
        \\Direct delivery: 50 m
        \\Warehouse delivery: 100 m
        \\Input on the left (0/4)
        \\Empty
        \\Output on the right (1/4)
        \\1 x Planks
        \\Planks Recipe
        \\Use 1 x Log
        \\Make 2 x Planks
        \\NPC 30 s and 50 food • Player 10 s
        \\Stop automatic work
        \\Switch to player control to work a batch.
        \\To unregister, stop the workbench, empty both buffers and let accepted work finish.
        \\Close
    ;
    try HandCraftUITest.expectDrawnText("Workbench", .{ 1, 1, 1, 1 }, heading ++ contents, 16);

    try client.food_wait_responses.items.append(allocator, .{ .request_id = current.request_id, .object = current.object, .wait = wait });
    game.receiveFoodWaitResponses();
    var dpi = zgui_utils.DpiScaling.init();
    for ([_]f32{ 1, 2 }) |scale| {
        dpi.update(.{ scale, scale });
        zgui.io.setDisplaySize(1280 * scale, 720 * scale);
        HandCraftUITest.frame(game);
        HandCraftUITest.frame(game);
        try HandCraftUITest.expectDrawnText("Workbench", .{ 1, 1, 1, 1 }, heading ++
            "Waiting for food\nRequired total   32 units\nAvailable nearby   5 units\nDelivery   32 units\nPayment location   Source workbench\n" ++ contents, 16);
    }

    fixture.engine.real_time = 0.5;
    HandCraftUITest.frame(game);
    const refreshed = service.requests.items.items[2].inspect_food_wait;
    try client.food_wait_responses.items.append(allocator, .{ .request_id = refreshed.request_id, .object = refreshed.object, .wait = null });
    game.receiveFoodWaitResponses();
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("Workbench", .{ 1, 1, 1, 1 }, heading ++ contents, 16);
}

test "food wait UI displays the authority's freight shortage for a stopped basket" {
    const allocator = std.testing.allocator;
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    fixture.changeToolMaterial(.basket);
    const game = &fixture.game;
    const cell = StreamingTest.toolTarget();
    const coords, _ = world_module.splitBlockCoords(cell);
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = allocator, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(allocator);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.food_wait_responses.items.deinit(allocator);
    game.world_client = &client;
    {
        const snapshots = try allocator.dupe(gatherer_stream.Snapshot, &.{.{
            .identity = .{ .world_session = service.world_session, .id = 5 },
            .record = .{ .id = 5, .position = cell, .enabled = false, .units = .init(500) },
            .time = .{},
        }});
        errdefer allocator.free(snapshots);
        try std.testing.expect(try game.world.?.gatherers.install(allocator, game.layout().encodeChunkCoords(coords), 1, 1, snapshots));
    }
    handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
    try std.testing.expectEqual(cell, game.gatherer_dialog.?.target.aim_cell);
    game.gatherer_dialog.?.pending = .{ .request_id = 100 };
    HandCraftUITest.frame(game);
    try std.testing.expectEqual(0, service.requests.items.items.len);
    game.gatherer_dialog.?.pending = null;

    HandCraftUITest.frame(game);
    try std.testing.expectEqual(1, service.requests.items.items.len);
    const inspection = service.requests.items.items[0].inspect_food_wait;
    try std.testing.expectEqual(ObjectIdentity{ .world_session = 91, .kind = .gatherer, .id = 5, .lifetime = 5 }, inspection.object);
    try client.food_wait_responses.items.append(allocator, .{
        .request_id = inspection.request_id,
        .object = inspection.object,
        .wait = .{ .kind = .food_freight, .shortage = .{ .cost = .{ .delivery = 600 }, .available = 500 } },
    });
    game.receiveFoodWaitResponses();
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("Gatherer's hut", .{ 1, 1, 1, 1 }, "Gatherer's hut\nFood   500/1000\nEfficiency   0.00%\nExpected yield   0.0 per world minute\nHarvest progress\n0%\nStopped\nWaiting for food\nRequired total   600 units\nAvailable nearby   500 units\nDelivery   600 units\nEnable\nUnregister\nTake food\nClose", 16);
}

test "hand crafting Tab and ImGui clicks select recipes cancel escape and show progress" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    const plank_recipe_text = "Hand crafting\nOne plank makes one item:\nPallet — 10 s\nBasket — 20 s\nToolbox — 10 s";
    for (std.enums.values(hand_crafting.Recipe)) |recipe| {
        const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
        defer service.destroy();
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        game.world_data = service;
        game.world_client = try service.createClient();
        try fixture.preparePlayerToolTest();
        try HandCraftUITest.acquire(game, recipe.input());
        try HandCraftUITest.open(game);
        const log_recipe = recipe.input() == .tree_trunk;
        const recipe_count = 3;
        const recipe_index: usize = switch (recipe) {
            .planks, .pallet => 0,
            .toolbox, .basket => 1,
            .toolbox_from_planks, .sapling => 2,
        };
        const recipe_text = if (log_recipe)
            "Hand crafting\nOne log makes one item:\nPlanks — 10 s\nToolbox — 20 s\nSapling — 10 s"
        else
            plank_recipe_text;
        try HandCraftUITest.expectDrawnText(hand_craft_title, .{ 1, 1, 1, 1 }, recipe_text, 16);
        try HandCraftUITest.click(game, recipe_index, recipe_count);
        try std.testing.expect(!game.hand_craft_open and !fixture.engine.gameplay_input_blocked);
        try std.testing.expectEqual(null, game.block_interaction.holding);
        try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
        try HandCraftUITest.settle(game, true);
        const first = game.hand_craft_state.?.craft.?;
        try std.testing.expectEqual(recipe, first.recipe);
        try service.advanceTo(.{ .milliseconds = 7_000 });
        try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(recipe.durationMilliseconds() - 7_000)) / 1000, game.handCraftProgress().?.remaining, 0.000001);
        try std.testing.expectEqual(recipe.input(), game.heldMaterial().?);
        game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
        try fixture.input.pressed_keys.put(.w, {});
        fixture.engine.frame_delta = 0.1;
        game.updatePlayer(false);
        try std.testing.expect(game.player.?.position[1] > 0.5);
        _ = fixture.input.pressed_keys.remove(.w);
        fixture.engine.frame_delta = 0;
        fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
        // Placement remains available during production; its separate hold also renders.
        handleKeyPress(game, .{ .key = .e, .mods = .{} });
        game.updateBlockTool();
        try std.testing.expect(game.block_interaction.holding != null);
        HandCraftUITest.frame(game);
        try std.testing.expect(HandCraftUITest.window("##hand-craft-progress") != null);
        const foreground = HandCraftUITest.window("##Foreground").?;
        var hold_vertices: usize = 0;
        for (foreground.getVertexBuffer()) |vertex| if (vertex.pos[1] >= 376 and vertex.pos[1] <= 384) {
            hold_vertices += 1;
        };
        try std.testing.expect(hold_vertices >= 8);
        var bar_bounds: SimulationHudTest.Bounds = .{};
        for (HandCraftUITest.window("##hand-craft-progress").?.getVertexBuffer()) |vertex| bar_bounds.add(vertex.pos);
        try std.testing.expect(bar_bounds.max[0] - bar_bounds.min[0] >= 400);
        try std.testing.expect(bar_bounds.min[1] > 540);
        handleKeyRelease(game, .{ .key = .e, .mods = .{} });
        try HandCraftUITest.open(game);
        var active_text: [192]u8 = undefined;
        const expected_active = try std.fmt.bufPrint(&active_text, "Hand crafting\nCrafting: {s}\n{d:.1} s remaining\nCancel", .{ handRecipeName(recipe), @as(f64, @floatFromInt(recipe.durationMilliseconds() - 7_000)) / 1000 });
        try HandCraftUITest.expectDrawnText(hand_craft_title, .{ 1, 1, 1, 1 }, expected_active, 16);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
        try std.testing.expect(!game.hand_craft_open and game.overlay == .none);
        try std.testing.expectEqualDeep(first, game.hand_craft_state.?.craft.?);
        try HandCraftUITest.open(game);
        try HandCraftUITest.click(game, 0, 1);
        // The admitted cancellation displays disabled recipes before its async reply.
        try std.testing.expect(game.hand_craft_open and game.hand_craft_pending.?.payload.action == .cancel);
        try std.testing.expectEqualDeep(first, game.hand_craft_state.?.craft.?);
        HandCraftUITest.frame(game);
        const cancel_view = HandCraftUITest.window(hand_craft_title).?;
        var cancel_bounds: SimulationHudTest.Bounds = .{};
        for (cancel_view.getVertexBuffer()) |vertex| cancel_bounds.add(vertex.pos);
        try std.testing.expect(cancel_bounds.max[0] - cancel_bounds.min[0] >= 376);
        try HandCraftUITest.settle(game, false);
        try std.testing.expectEqual(recipe.input(), game.heldMaterial().?);
        try HandCraftUITest.click(game, recipe_index, recipe_count);
        try HandCraftUITest.settle(game, true);
        const second = game.hand_craft_state.?.craft.?;
        try std.testing.expect(second.generation > first.generation);
        try std.testing.expectEqual(@as(u64, 7_000), second.started.milliseconds);
        try std.testing.expectEqual(@as(f32, 0), game.handCraftProgress().?.fraction);
        // A non-pausing interface and pause both use the same world schedule.
        game.setOverlay(.world_map);
        try service.advanceTo(.{ .milliseconds = 8_000 });
        try std.testing.expect(game.handCraftProgress().?.fraction > 0);
        game.setOverlay(.none);
        fixture.engine.setPaused(true);
        const paused = service.worldTime();
        try service.advanceBy(10 * std.time.ns_per_s);
        try std.testing.expectEqualDeep(paused, service.worldTime());
        fixture.engine.setPaused(false);
        try HandCraftUITest.open(game);
        try service.advanceTo(second.deadline);
        try HandCraftUITest.settle(game, false);
        try std.testing.expect(game.hand_craft_open);
        try std.testing.expectEqual(recipe.output(), game.heldMaterial().?);
        HandCraftUITest.frame(game);
        try std.testing.expectEqual(null, HandCraftUITest.window("##hand-craft-progress"));
        game.cancelHandCraft();
        try std.testing.expectEqual(null, game.hand_craft_pending);
        try std.testing.expectEqual(recipe.output(), game.heldMaterial().?);
        if (recipe == .planks) {
            const planks_revision = game.block_interaction.inventory_revision;
            try std.testing.expectEqual(second.input_revision + 1, planks_revision);
            try HandCraftUITest.expectDrawnText(hand_craft_title, .{ 1, 1, 1, 1 }, plank_recipe_text, 16);
            try HandCraftUITest.click(game, 0, 3);
            try std.testing.expect(!game.hand_craft_open);
            try HandCraftUITest.settle(game, true);
            const pallet_craft = game.hand_craft_state.?.craft.?;
            try std.testing.expectEqual(.pallet, pallet_craft.recipe);
            try std.testing.expectEqual(planks_revision, pallet_craft.input_revision);
            try service.advanceTo(pallet_craft.deadline);
            try HandCraftUITest.settle(game, false);
            try std.testing.expectEqual(.pallet, game.heldMaterial().?);
        } else {
            try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
            try HandCraftUITest.open(game);
            try std.testing.expectEqual(null, game.hand_craft_state.?.craft);
            game.closeHandCraft();
        }
    }
}

test "hand crafting retained command retries a dropped result without reopening escaped or replaced UI" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    const client = try service.createClient();
    game.world_client = client;
    try HandCraftUITest.acquire(game, .tree_trunk);
    try HandCraftUITest.open(game);
    try HandCraftUITest.click(game, 1, 3);
    const pending = game.hand_craft_pending.?;
    // Lose only the notification, after authority has retained its bounded result.
    for (0..5000) |_| {
        client.craft_results.mutex.lockUncancelable(std.testing.io);
        const delivered = client.craft_results.items.items.len != 0;
        if (delivered) client.craft_results.items.clearRetainingCapacity();
        client.craft_results.mutex.unlock(std.testing.io);
        if (delivered) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    game.updateHandCraft();
    try std.testing.expect(game.hand_craft_pending != null);
    const active = game.hand_craft_state.?.craft.?;
    try HandCraftUITest.open(game);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    game.setOverlay(.world_map);
    fixture.engine.real_time = pending.retry_at - 0.01;
    game.updateHandCraft();
    try std.testing.expect(game.hand_craft_pending != null);
    fixture.engine.real_time = pending.retry_at;
    game.updateHandCraft();
    try std.testing.expectEqual(null, game.hand_craft_pending);
    try std.testing.expect(!game.hand_craft_open and game.overlay == .world_map);
    try std.testing.expectEqualDeep(active, game.hand_craft_state.?.craft.?);
    service.requests.mutex.lockUncancelable(std.testing.io);
    const records = client.command_ledger.records.items.len;
    service.requests.mutex.unlock(std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), records);
    // The accepted schedule also survives a stale value reply after a newer item.
    var obsolete = game.hand_craft_state.?;
    obsolete.revision += 10;
    obsolete.inventory_revision -|= 1;
    game.acceptHandCraftState(obsolete);
    try std.testing.expectEqualDeep(active, game.hand_craft_state.?.craft.?);
}

test "hand crafting failure and rejected cancel remain visible in the open dialog and clear on retry" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_data = service;
    const client = try service.createClient();
    game.world_client = client;
    try HandCraftUITest.acquire(game, .tree_trunk);
    try HandCraftUITest.open(game);
    service.requests.mutex.lockUncancelable(std.testing.io);
    const limit = service.limits.pending_commands;
    service.limits.pending_commands = 0;
    service.requests.mutex.unlock(std.testing.io);
    try HandCraftUITest.click(game, 0, 3);
    try std.testing.expect(game.hand_craft_open and game.hand_craft_pending == null);
    try std.testing.expectEqualStrings(hand_craft_unavailable_message, game.hand_craft_error.?);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDialogError();
    service.requests.mutex.lockUncancelable(std.testing.io);
    service.limits.pending_commands = limit;
    client.command_session_ready = false; // A distinct admission error, requiring session resync.
    service.requests.mutex.unlock(std.testing.io);
    try HandCraftUITest.click(game, 1, 3);
    try std.testing.expect(game.hand_craft_open and game.hand_craft_pending == null);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDialogError();
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try HandCraftUITest.open(game);
    try std.testing.expectEqual(null, game.hand_craft_error);
    service.requests.mutex.lockUncancelable(std.testing.io);
    client.command_session_ready = true;
    service.requests.mutex.unlock(std.testing.io);
    try HandCraftUITest.click(game, 0, 3);
    try std.testing.expectEqual(null, game.hand_craft_error);
    try HandCraftUITest.settle(game, true);
    const deadline = game.hand_craft_state.?.craft.?.deadline;
    try HandCraftUITest.open(game);
    // Completion races the already-visible Cancel, so authority rejects that old generation.
    try service.advanceTo(deadline);
    try HandCraftUITest.click(game, 0, 1);
    try HandCraftUITest.settle(game, false);
    try std.testing.expect(game.hand_craft_open and game.hand_craft_error != null);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.heldMaterial().?);
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDialogError();
    try std.testing.expectEqual(null, game.hand_craft_pending);
}

test "hand crafting predicted terrain and warehouse acquisitions wait for confirmed inventory before a recipe click" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    for ([_]bool{ false, true }) |warehouse| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        if (warehouse) {
            // The ordinary warehouse take prediction shares the carried pending gate.
            game.block_interaction.inventory = .tree_trunk;
            game.block_interaction.pending = .{ .request_id = 7 };
            game.warehouse_tool.pending_player = 7;
        } else {
            fixture.changeToolMaterial(.tree_trunk);
            handleKeyPress(game, .{ .key = .e, .mods = .{} });
            game.updateBlockTool();
            fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
            game.updateBlockTool();
            try std.testing.expectEqual(voxel_chunk_module.BlockType.tree_trunk, game.heldMaterial().?);
            try std.testing.expect(game.block_interaction.pending != null);
        }
        try HandCraftUITest.open(game);
        try std.testing.expect(!game.handCraftInventoryReady());
        try HandCraftUITest.click(game, 0, 3);
        try std.testing.expect(game.hand_craft_open and game.hand_craft_pending == null);
        // Once an actual authority owns the matching item/revision, the same
        // open dialog enables recipes; delayed predicted input was never queued.
        const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
        defer service.destroy();
        game.world_data = service;
        game.world_client = try service.createClient();
        game.block_interaction.inventory = null;
        game.block_interaction.pending = null;
        game.warehouse_tool.pending_player = null;
        game.world.?.pending_operations.clearRetainingCapacity();
        try HandCraftUITest.acquire(game, .tree_trunk);
        try std.testing.expect(game.handCraftInventoryReady());
        try std.testing.expectEqual(null, game.hand_craft_pending);
        try HandCraftUITest.click(game, 0, 3);
        try HandCraftUITest.settle(game, true);
        try std.testing.expect(!game.hand_craft_open);
    }
}

test "hand crafting lower bar clears placement diagnostics and preserves the crosshair hold at both DPIs" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    var dpi = zgui_utils.DpiScaling.init();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    game.block_interaction.inventory = .tree_trunk;
    game.hand_craft_state = .{ .world_session = 1, .revision = 1, .player_id = 1, .time = .{ .milliseconds = 5_000 }, .inventory = .tree_trunk, .inventory_revision = 1, .craft_generation = 1, .craft = .{ .generation = 1, .input_revision = 1, .recipe = .planks, .started = .{}, .deadline = .{ .milliseconds = 10_000 } } };
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expect(game.block_interaction.holding != null);
    game.current_placement_preview = .{ .block = .{ 0, 0, 0 }, .material = .dirt, .result = .{ .status = .constraint_violation, .failure = .{ .reason = .would_invalidate_structure, .cause = .earth_footprint, .subject = .{ 0, 0, 0 }, .actual = 1, .limit = 9 } } };
    for ([_]f32{ 1, 2 }) |scale| {
        dpi.update(.{ scale, scale });
        zgui.io.setDisplaySize(1280 * scale, 720 * scale);
        HandCraftUITest.frame(game);
        HandCraftUITest.frame(game);
        var bar: SimulationHudTest.Bounds = .{};
        var preview: SimulationHudTest.Bounds = .{};
        const bar_list = HandCraftUITest.window("##hand-craft-progress").?;
        const scroll_color = zgui.colorConvertFloat4ToU32(zgui.getStyle().colors[@backingInt(zgui.StyleCol.scrollbar_grab)]);
        for (bar_list.getVertexBuffer()) |vertex| {
            bar.add(vertex.pos);
            try std.testing.expect(vertex.color != scroll_color);
        }
        for (HandCraftUITest.window("##placement-preview-error").?.getVertexBuffer()) |vertex| preview.add(vertex.pos);
        try bar.expectDrawn();
        try preview.expectDrawn();
        try std.testing.expect(preview.max[1] + 8 * scale <= bar.min[1]);
        try std.testing.expect(bar.max[0] - bar.min[0] >= 400 * scale);
        var hold_vertices: usize = 0;
        for (HandCraftUITest.window("##Foreground").?.getVertexBuffer()) |vertex| if (vertex.pos[1] >= 376 * scale and vertex.pos[1] <= 384 * scale) {
            hold_vertices += 1;
        };
        try std.testing.expect(hold_vertices >= 8);
    }
}

test "hand crafting completion clears an obsolete real E placement hold until a fresh press" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    game.world_data = service;
    game.world_client = try service.createClient();
    try HandCraftUITest.acquire(game, .tree_trunk);
    try HandCraftUITest.open(game);
    try HandCraftUITest.click(game, 0, 3);
    try HandCraftUITest.settle(game, true);
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    fixture.engine.frame_delta = 0.75;
    game.updateBlockTool();
    try std.testing.expect(game.block_interaction.holding != null);
    const target = game.block_interaction.holding.?.operation.terrain.block;
    const previous = game.world.?.physicalBlock(target).?;
    try service.advanceTo(game.hand_craft_state.?.craft.?.deadline);
    try HandCraftUITest.settle(game, false);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.heldMaterial().?);
    try std.testing.expect(game.block_interaction.holding == null and game.block_interaction.key_down);
    game.updateBlockTool();
    try std.testing.expectEqual(previous, game.world.?.physicalBlock(target).?);
    try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
    handleKeyRelease(game, .{ .key = .e, .mods = .{} });
    fixture.engine.frame_delta = 0;
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.block_interaction.holding.?.operation.terrain.action.put);
}

test "hand crafting recipes and messages wrap within small dialog click bounds at both DPIs" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    var dpi = zgui_utils.DpiScaling.init();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.block_interaction.inventory = .tree_trunk;
    game.hand_craft_open = true;
    for ([_]f32{ 1, 2 }) |scale| {
        dpi.update(.{ scale, scale });
        zgui.io.setDisplaySize(360 * scale, 260 * scale);
        for ([_]voxel_chunk_module.BlockType{ .tree_trunk, .planks, .pallet }) |material| {
            game.block_interaction.inventory = material;
            game.hand_craft_error = hand_craft_unavailable_message;
            for (0..3) |_| HandCraftUITest.frame(game);
            const list = HandCraftUITest.window(hand_craft_title).?;
            for (list.getCmdBuffer()) |command| {
                const vertices = list.getVertexBuffer();
                const indices = list.getIndexBuffer();
                for (indices[command.idx_offset..][0..command.elem_count]) |index| {
                    const vertex = vertices[command.vtx_offset + index];
                    try std.testing.expect(vertex.pos[0] >= 0 and vertex.pos[0] <= 360 * scale);
                    try std.testing.expect(vertex.pos[1] >= 0 and vertex.pos[1] <= 260 * scale);
                }
            }
        }
    }
}

test "hand crafting English empty error and no recipes render through the game font" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expect(!game.hand_craft_open and !fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqualStrings(hand_craft_empty_message, game.block_action_error.message(0).?);
    HandCraftUITest.frame(game);
    try std.testing.expect(HandCraftUITest.window("##block-action-error") != null);
    try HandCraftUITest.expectDrawnText("##block-action-error", .{ 1, 0.15, 0.1, 1 }, "You need a block in your hands to craft.", 20);
    for ([_]voxel_chunk_module.BlockType{ .pallet, .toolbox }) |material| {
        game.block_interaction.inventory = material;
        try HandCraftUITest.open(game);
        try HandCraftUITest.expectDrawnText(hand_craft_title, .{ 1, 1, 1, 1 }, "Hand crafting\nNo recipes for this block.", 16);
        game.closeHandCraft();
    }
}

test "hand crafting Tab respects all foreground and spectator gates and stale replies cannot reopen" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.block_interaction.inventory = .tree_trunk;
    game.control_mode = .spectator;
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expect(!game.hand_craft_open);
    game.control_mode = .player;
    game.blueprint_tool.mode = .capture;
    game.blueprint_tool.selection.stage = .naming;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expect(!game.hand_craft_open);
    game.blueprint_tool.selection.stage = .anchor;
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    game.blueprint_tool.mode = .none;
    game.overlay = .world_map;
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    game.overlay = .none;
    game.warehouse_tool.dialog = .{ .management = .{ .id = 1, .world_session = 1, .lifetime = 1, .kind = .warehouse } };
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expect(!game.hand_craft_open);
    game.warehouse_tool.dialog = null;
    game.extraction_draft.enter(.quarry);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expect(!game.hand_craft_open);
    game.extraction_draft.leave();
    game.work_management_open = true;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expect(!game.hand_craft_open);
    game.work_management_open = false;
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .f, .mods = .{} }));
    try std.testing.expect(!game.hand_craft_open);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expect(game.hand_craft_open);
    game.setOverlay(.menu);
    game.acceptHandCraftResult(.{ .request_id = 1, .status = .success });
    try std.testing.expect(!game.hand_craft_open and game.overlay == .menu);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.tree_trunk, game.block_interaction.inventory.?);
}

const crosshair_radius: f32 = 5;

fn drawCrosshair() void {
    const screen = zgui.io.getDisplaySize();
    if (screen[0] <= 0 or screen[1] <= 0) return;
    const center: [2]f32 = .{ screen[0] / 2, screen[1] / 2 };
    const scale = zgui.getStyle().font_scale_dpi;
    const list = zgui.getForegroundDrawList();
    list.addCircleFilled(.{
        .p = center,
        .r = crosshair_radius * scale,
        .col = zgui.colorConvertFloat4ToU32(.{ 0, 0, 0, 1 }),
        .num_segments = 32,
    });
    list.addCircleFilled(.{
        .p = center,
        .r = 4 * scale,
        .col = zgui.colorConvertFloat4ToU32(.{ 1, 1, 1, 1 }),
        .num_segments = 32,
    });
}

fn drawBlockActionProgress(progress: f32) void {
    const screen = zgui.io.getDisplaySize();
    if (screen[0] <= 0 or screen[1] <= 0) return;
    const scale = zgui.getStyle().font_scale_dpi;
    const min: [2]f32 = .{ screen[0] / 2 - 32 * scale, screen[1] / 2 + 16 * scale };
    const max: [2]f32 = .{ min[0] + 64 * scale, min[1] + 8 * scale };
    const inner_min: [2]f32 = .{ min[0] + scale, min[1] + scale };
    const inner_max: [2]f32 = .{ max[0] - scale, max[1] - scale };
    const list = zgui.getForegroundDrawList();
    list.addRectFilled(.{
        .pmin = min,
        .pmax = max,
        .col = zgui.colorConvertFloat4ToU32(.{ 0, 0, 0, 1 }),
    });
    list.addRectFilled(.{
        .pmin = inner_min,
        .pmax = inner_max,
        .col = zgui.colorConvertFloat4ToU32(.{ 0.15, 0.15, 0.15, 1 }),
    });
    if (progress > 0) list.addRectFilled(.{
        .pmin = inner_min,
        .pmax = .{ inner_min[0] + (inner_max[0] - inner_min[0]) * progress, inner_max[1] },
        .col = zgui.colorConvertFloat4ToU32(.{ 1, 1, 1, 1 }),
    });
}

test "crosshair and fonts follow DPI changes without accumulating style rounding" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    const base_style = zgui.getStyle().*;
    var dpi = zgui_utils.DpiScaling.init();
    for ([_][2]f32{ .{ 1, 1 }, .{ 1, 2 }, .{ 1.25, 1.25 }, .{ 2, 2 }, .{ 1, 1 } }) |content_scale| {
        dpi.update(content_scale);
        const scale = @max(content_scale[0], content_scale[1]);
        const screen: [2]f32 = .{ 1280 * scale, 720 * scale };
        zgui.io.setDisplaySize(screen[0], screen[1]);
        zgui.newFrame();
        try std.testing.expectEqual(16 * scale, zgui.getFontSize());
        // These are the unscaled sizes used by preview hints and action errors.
        for ([_]f32{ 14, 20 }) |size| {
            zgui.pushFont(null, size);
            try std.testing.expectApproxEqAbs(@floor(size * scale + 0.5), zgui.getFontSize(), 0.01);
            zgui.popFont();
        }
        drawCrosshair();
        zgui.render();
        const data = zgui.getDrawData();
        try std.testing.expectEqual(1, data.cmd_lists_count);
        const vertices = data.cmd_lists.items[0].getVertexBuffer();
        for ([_]struct { color: [4]f32, radius: f32 }{
            .{ .color = .{ 0, 0, 0, 1 }, .radius = 5 },
            .{ .color = .{ 1, 1, 1, 1 }, .radius = 4 },
        }) |circle| {
            const color = zgui.colorConvertFloat4ToU32(circle.color);
            var min: [2]f32 = .{ math.inf(f32), math.inf(f32) };
            var max: [2]f32 = .{ -math.inf(f32), -math.inf(f32) };
            for (vertices) |vertex| {
                if (vertex.color != color) continue;
                for (0..2) |axis| {
                    min[axis] = @min(min[axis], vertex.pos[axis]);
                    max[axis] = @max(max[axis], vertex.pos[axis]);
                }
            }
            for (0..2) |axis| {
                try std.testing.expectApproxEqAbs(screen[axis] / 2, (min[axis] + max[axis]) / 2, 0.01);
                // Opaque vertices exclude a half-pixel antialiasing fringe at each edge.
                try std.testing.expectApproxEqAbs(2 * circle.radius * scale - 1, max[axis] - min[axis], 0.1);
            }
        }
        if (scale == 1) {
            try std.testing.expectEqual(base_style.window_padding, zgui.getStyle().window_padding);
            try std.testing.expectEqual(base_style.item_spacing, zgui.getStyle().item_spacing);
        }
    }
}

test {
    _ = menu;
    _ = warehouse_reach;
    _ = world_map;
    _ = world_module;
    _ = world_generator;
    _ = world_data_service;
    _ = player_module;
    _ = @import("standing_space.zig");
}

test "Q excursions start at player eyes and return to the frozen player position and view" {
    var camera = std.meta.Child(@TypeOf(@as(Scene, undefined).camera)).init(&test_layout, 1);
    var engine: Engine = undefined;
    const InputController = std.meta.Child(@TypeOf(engine.input_controller));
    var input: InputController = .{
        .allocator = std.testing.allocator,
        .window = undefined,
        .callbacks = .{ .context = &engine },
        .pressed_keys = std.AutoHashMap(zglfw.Key, void).init(std.testing.allocator),
        .release_queue = std.AutoHashMap(zglfw.Key, void).init(std.testing.allocator),
        .cursor_position = .{ 0, 0 },
        .cursor_capture = .always,
    };
    defer input.pressed_keys.deinit();
    defer input.release_queue.deinit();
    var spectator: std.meta.Child(@TypeOf(@as(Scene, undefined).spectator_camera)) = .{
        .camera = &camera,
        .input_controller = @ptrCast(&input),
    };
    var scene: Scene = undefined;
    scene.camera = &camera;
    scene.spectator_camera = &spectator;
    scene.spectator_enabled = false;
    engine.active_scene = &scene;
    engine.input_controller = &input;
    var game: Game = .{
        .allocator = std.testing.allocator,
        .engine = &engine,
        .player = PlayerController.init(std.testing.allocator, .{ 1.5, 2.5, 3 }),
    };
    defer game.player.?.deinit();
    try std.testing.expectEqual(.removing, game.block_mode);
    game.player.?.yaw = 0.5;
    game.player.?.pitch = 0.2;
    game.player.?.auto_climb = true;
    game.block_interaction.inventory = .sand;
    game.block_interaction.holding = .{ .source = .key, .operation = .{ .terrain = .{ .block = .{ 0, 0, 0 }, .action = .{ .put = .sand } } }, .elapsed = 0.5 };
    game.toggleControlMode();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.block_interaction.inventory.?);
    try std.testing.expectEqual(.removing, game.block_mode);
    const eyes = camera.position;
    try std.testing.expectEqualDeep(Position{ 1.5, 2.5, 4.6 }, eyes);
    try std.testing.expect(scene.spectator_enabled);
    try std.testing.expectEqual(@as(@TypeOf(input.cursor_capture), .always), input.cursor_capture);
    try std.testing.expectEqual(@as(f32, 0.5), spectator.yaw);
    try std.testing.expectEqual(@as(f32, 0.2), spectator.pitch);
    try std.testing.expect(!game.player.?.auto_climb);
    camera.updatePosition(.{ 100, 100, 100 });
    spectator.yaw = 2;
    game.block_mode = .putting;
    game.toggleControlMode();
    try std.testing.expectEqual(.putting, game.block_mode);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.block_interaction.inventory.?);
    try std.testing.expectEqualDeep(eyes, camera.position);
    try std.testing.expectEqualDeep(Position{ 1.5, 2.5, 3 }, game.player.?.position);
    try std.testing.expect(!scene.spectator_enabled);
    try std.testing.expectEqual(@as(f32, 0.5), game.player.?.yaw);
    try std.testing.expectEqual(@as(@TypeOf(input.cursor_capture), .always), input.cursor_capture);
    game.toggleControlMode();
    try std.testing.expectEqual(.putting, game.block_mode);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.block_interaction.inventory.?);
    try std.testing.expectEqualDeep(eyes, camera.position);
}

test "spectator streaming pins the frozen player's nearby block chunks" {
    var fixture: StreamingTest = undefined;
    fixture.init();
    defer fixture.deinit();
    fixture.game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
    fixture.game.control_mode = .spectator;
    fixture.camera.position = .{ 500, 500, 0 };
    fixture.game.refreshPinnedChunks();
    const player_chunk = test_layout.getChunkCoords(fixture.game.player.?.position);
    try std.testing.expectEqual(@as(u32, 27), fixture.game.pinned_chunks.count());
    try std.testing.expect(fixture.game.pinned_chunks.contains(test_layout.encodeChunkCoords(player_chunk)));
    try std.testing.expect(fixture.game.wantsBlocks(player_chunk));
    try std.testing.expect(!fixture.game.pinned_chunks.contains(test_layout.encodeChunkCoords(test_layout.getChunkCoords(fixture.camera.position))));
}

test "camera placement rejects the player's body before changing the optimistic cache" {
    var fixture: StreamingTest = undefined;
    fixture.init();
    defer fixture.deinit();
    fixture.game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
    fixture.camera.updatePosition(.{ 0.5, 0.5, 1.6 });
    fixture.camera.updateView(zmath.rotationX(math.pi / 2.0));
    const centre = test_layout.getChunkCoords(.{ 0.5, 0.5, 0 });
    try fixture.game.world.?.insertChunk(centre, WorldChunk.initEmpty());
    try fixture.game.world.?.insertChunk(centre - ChunkCoords{ 0, 0, 1 }, WorldChunk.initEmpty());
    const ground: [3]u32 = .{ 8192, 4096, 127 };
    fixture.game.world.?.setBlockUnchecked(ground, .stone);
    fixture.game.world.?.pending_operations.clearRetainingCapacity();
    fixture.game.editBlockInView(.{ .place = fixture.game.selected_material });
    try std.testing.expectEqualStrings(block_diagnostics.player_overlap_message, fixture.game.block_action_error.message(0).?);
    try std.testing.expect(!try fixture.game.world.?.isBlockSolid(.{ 8192, 4096, 128 }));
    try std.testing.expectEqual(@as(usize, 0), fixture.game.world.?.pending_operations.items.len);
    // The same protection applies while the player is frozen in spectator mode.
    fixture.game.control_mode = .spectator;
    fixture.game.editBlockInView(.{ .place = fixture.game.selected_material });
    try std.testing.expectEqual(@as(usize, 0), fixture.game.world.?.pending_operations.items.len);
}

test "tool shortcuts respect Tab mode, edit once and preserve material selection and focus handling" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.control_mode = .spectator;
    const input = &fixture.input;
    fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
    const origin = test_layout.origin_chunk;
    try fixture.game.world.?.insertChunk(origin, WorldChunk.initEmpty());
    const target: [3]u32 = .{
        @intCast(origin[0] * consts.CHUNK_SIZE),
        @intCast(origin[1] * consts.CHUNK_SIZE + 3),
        @intCast(origin[2] * consts.CHUNK_SIZE),
    };
    fixture.game.world.?.setBlockUnchecked(target, .stone);
    try fixture.supportSandPlacement(.{ target[0], target[1] - 1, target[2] });
    fixture.game.world.?.pending_operations.clearRetainingCapacity();

    const materials = [_]voxel_chunk_module.BlockType{ .dirt, .crushed_stone, .tree_trunk, .planks, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive, .pallet, .cement, .plain_concrete };
    for ([_]zglfw.Key{ .one, .two, .three, .four, .five, .six, .seven, .eight, .nine, .zero, .minus }, materials) |key, material| {
        handleKeyPress(&fixture.game, .{ .key = key, .mods = .{} });
        try std.testing.expectEqual(material, fixture.game.selected_material);
    }
    fixture.game.selected_material = .sand;
    try std.testing.expectEqual(.removing, fixture.game.block_mode);
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    try std.testing.expectEqual(0, fixture.game.tool_commands.items.len);
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    try std.testing.expectEqual(.putting, fixture.game.block_mode);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, fixture.game.selected_material);
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{ .control = true } });
    handleKeyPress(&fixture.game, .{ .key = .z, .mods = .{} });
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(1, fixture.game.world.?.pending_operations.items.len);
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(1, fixture.game.world.?.pending_operations.items.len);
    handleKeyPress(&fixture.game, .{ .key = .x, .mods = .{} });
    try std.testing.expectEqual(0, fixture.game.tool_commands.items.len);
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .x, .mods = .{} });
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(2, fixture.game.world.?.pending_operations.items.len);
    try std.testing.expect(fixture.game.world.?.pending_operations.items[1].operation.action == .remove);

    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    handleMouseButtonPress(&fixture.game, .{ .button = .left, .mods = .{} });
    input.cursor_left_button_pressed = true;
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(3, fixture.game.world.?.pending_operations.items.len);
    input.flushQueue();
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(3, fixture.game.world.?.pending_operations.items.len);
    // Focus loss or regain must discard queued edits and mouse presses.
    input.focused = false;
    handleMouseButtonPress(&fixture.game, .{ .button = .left, .mods = .{} });
    fixture.game.updateBlockTool();
    input.focused = true;
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(3, fixture.game.world.?.pending_operations.items.len);
    input.focus_changed = true;
    handleMouseButtonPress(&fixture.game, .{ .button = .left, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    fixture.game.updateBlockTool();
    input.flushQueue();
    input.focus_changed = false;
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(3, fixture.game.world.?.pending_operations.items.len);
}

test "tool presses across a Tab switch retain the action captured at each press" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareSupportedToolTest();
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .x, .mods = .{} });
    fixture.game.updateBlockTool();
    const operations = fixture.game.world.?.pending_operations.items;
    try std.testing.expectEqual(2, operations.len);
    try std.testing.expect(operations[0].operation.action == .put);
    try std.testing.expect(operations[1].operation.action == .remove);
    try std.testing.expectEqual(operations[0].operation.block, operations[1].operation.block);
    try std.testing.expect(try fixture.game.world.?.isBlockSolid(StreamingTest.toolTarget()));
}

test "two keyboard or mouse placement presses before an update both edit the world" {
    for ([_]bool{ false, true }) |mouse| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.prepareSupportedToolTest();
        handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
        for (0..2) |_| {
            if (mouse) {
                handleMouseButtonPress(&fixture.game, .{ .button = .left, .mods = .{} });
            } else {
                handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
            }
        }
        fixture.game.updateBlockTool();
        const operations = fixture.game.world.?.pending_operations.items;
        try std.testing.expectEqual(2, operations.len);
        try std.testing.expectEqual(operations[0].operation.block[1] - 1, operations[1].operation.block[1]);
    }
}

test "a placement press captures its material before the next selection" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareSupportedToolTest();
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    fixture.game.selected_material = .snow;
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, fixture.game.world.?.pending_operations.items[0].operation.action.put);
}

test "mixed keyboard and mouse commands execute in order with each press's material" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareSupportedToolTest();
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    fixture.game.selected_material = .snow;
    handleMouseButtonPress(&fixture.game, .{ .button = .left, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    handleKeyPress(&fixture.game, .{ .key = .x, .mods = .{} });
    handleMouseButtonPress(&fixture.game, .{ .button = .right, .mods = .{} });
    fixture.game.updateBlockTool();
    const operations = fixture.game.world.?.pending_operations.items;
    try std.testing.expectEqual(3, operations.len);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, operations[0].operation.action.put);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.snow, operations[1].operation.action.put);
    try std.testing.expectEqual(operations[0].operation.block[1] - 1, operations[1].operation.block[1]);
    try std.testing.expect(operations[2].operation.action == .remove);
    try std.testing.expectEqual(operations[1].operation.block, operations[2].operation.block);
    try std.testing.expect(try fixture.game.world.?.isBlockSolid(operations[0].operation.block));
    try std.testing.expect(!try fixture.game.world.?.isBlockSolid(operations[1].operation.block));
    try std.testing.expectEqual(0, fixture.game.tool_commands.items.len);
}

test "queued edits use the camera view updated after the press" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareSupportedToolTest();
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    const origin = test_layout.origin_chunk;
    try fixture.game.world.?.insertChunk(origin - ChunkCoords{ 0, 0, 1 }, WorldChunk.initEmpty());
    const target = StreamingTest.toolTarget();
    const placement: [3]u32 = .{ target[0], target[1] - 3, target[2] };
    try fixture.supportSandPlacement(placement);
    fixture.game.world.?.pending_operations.clearRetainingCapacity();
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
    fixture.camera.updateView(zmath.rotationX(math.pi / 2.0));
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(placement, fixture.game.world.?.pending_operations.items[0].operation.block);
    try std.testing.expect(try fixture.game.world.?.isBlockSolid(target));
}

test "mouse look without holding a button and removal in the same frame use the new player and spectator aim" {
    for ([_]bool{ false, true }) |spectating| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        fixture.engine.time = 1;
        fixture.engine.frame_delta = 0.016;
        fixture.game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
        fixture.game.player.?.applyCamera(&fixture.camera);
        try fixture.game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
        try fixture.game.world.?.insertChunk(test_layout.origin_chunk - ChunkCoords{ 0, 0, 1 }, WorldChunk.initEmpty());
        const coordinates = @import("block_coordinates.zig");
        const old_target = coordinates.fromWorld(&test_layout, .{ 0, 3, 1 }).?;
        const new_target = coordinates.fromWorld(&test_layout, .{ 3, 0, 1 }).?;
        fixture.game.world.?.setBlockUnchecked(coordinates.fromWorld(&test_layout, .{ 0, 0, -1 }).?, .stone);
        fixture.game.world.?.setBlockUnchecked(old_target, .stone);
        fixture.game.world.?.setBlockUnchecked(new_target, .stone);
        fixture.game.world.?.pending_operations.clearRetainingCapacity();

        var spectator: std.meta.Child(@TypeOf(fixture.scene.spectator_camera)) = .{
            .camera = &fixture.camera,
            .input_controller = @ptrCast(&fixture.input),
        };
        if (spectating) fixture.game.control_mode = .spectator;
        // Event polling queues X while the view still points along +y. The mouse
        // delta turns it toward +x during the current frame's camera update.
        handleKeyPress(&fixture.game, .{ .key = if (spectating) .x else .e, .mods = .{} });
        try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
        fixture.input.cursor_position_delta = .{ math.pi / 0.01, 0 };
        fixture.input.cursor_left_button_pressed = false;
        if (spectating) spectator.update(0.016);
        fixture.game.updatePlayer(false);
        fixture.game.updateBlockTool();
        if (!spectating) {
            fixture.engine.frame_delta = fixture.game.block_interaction.holding.?.duration();
            fixture.game.updateBlockTool();
        }

        const operations = fixture.game.world.?.pending_operations.items;
        try std.testing.expectEqual(1, operations.len);
        try std.testing.expectEqual(new_target, operations[0].operation.block);
        try std.testing.expect(operations[0].operation.action == .remove);
        try std.testing.expect(try fixture.game.world.?.isBlockSolid(old_target));
        try std.testing.expect(!try fixture.game.world.?.isBlockSolid(new_target));
    }
}

test "block focus tracks the editable target after camera changes and optimistic edits" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    const target = StreamingTest.toolTarget();
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(target, fixture.scene.highlighted_block.?);
    handleKeyPress(&fixture.game, .{ .key = .x, .mods = .{} });
    fixture.game.updateBlockTool();
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual([3]u32{ target[0], target[1] + 1, target[2] }, fixture.scene.highlighted_block.?);
    fixture.camera.updateView(zmath.rotationY(math.pi / 2.0));
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
    fixture.camera.updateView(zmath.identity());
    fixture.game.updateBlockFocus();
    try std.testing.expect(fixture.scene.highlighted_block != null);
    // The further block remains solid, but moving back puts it beyond reach.
    try fixture.game.world.?.insertChunk(test_layout.origin_chunk - ChunkCoords{ 0, 1, 0 }, WorldChunk.initEmpty());
    fixture.camera.updatePosition(.{ 0.5, -0.5, 0.5 });
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
}

test "block focus clears on focus transitions or missing terrain" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    fixture.game.updateBlockFocus();
    try std.testing.expect(fixture.scene.highlighted_block != null);
    fixture.input.focused = false;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
    try std.testing.expectEqual(0, fixture.scene.block_overlays.count);
    try std.testing.expectEqual(null, fixture.game.current_placement_preview);
    fixture.input.focused = true;
    fixture.input.focus_changed = true;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
    try std.testing.expectEqual(0, fixture.scene.block_overlays.count);
    fixture.input.focus_changed = false;
    fixture.game.updateBlockFocus();
    try std.testing.expect(fixture.scene.highlighted_block != null);
    fixture.game.world.?.removeChunk(test_layout.origin_chunk);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
    try std.testing.expectEqual(0, fixture.scene.block_overlays.count);
}

test "nearest-vertex previews and actions agree in both block and control modes and ignore R" {
    const coordinates = @import("block_coordinates.zig");
    for ([_]block_targeting.Mode{ .removing, .putting }) |mode| {
        for ([_]bool{ false, true }) |spectating| {
            var fixture: StreamingTest = .{};
            fixture.init();
            defer fixture.deinit();
            fixture.game.control_mode = if (spectating) .spectator else .player;
            fixture.game.block_mode = mode;
            if (!spectating and mode == .putting) fixture.game.block_interaction.inventory = .sand;
            fixture.game.selected_material = .sand;
            fixture.camera.updatePosition(.{ 0.5, 0.25, 0.5 });
            try fixture.game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
            const candidate = coordinates.fromWorld(&test_layout, .{ 0, 4, 0 }).?;
            const backing = coordinates.fromWorld(&test_layout, .{ 0, 5, 0 }).?;
            fixture.game.world.?.setBlockUnchecked(if (mode == .removing) candidate else backing, .stone);
            if (mode == .putting) try fixture.supportSandPlacement(candidate);
            fixture.game.world.?.pending_operations.clearRetainingCapacity();
            fixture.game.updateBlockFocus();
            // Plain R has no block-tool action; Ctrl+R belongs to the engine's SSAO debug view.
            handleKeyPress(&fixture.game, .{ .key = .r, .mods = .{} });
            handleKeyPress(&fixture.game, .{ .key = .r, .mods = .{ .control = true } });
            try std.testing.expectEqual(0, fixture.game.tool_commands.items.len);
            if (mode == .removing) {
                try std.testing.expectEqual(candidate, fixture.scene.highlighted_block.?);
            } else {
                try std.testing.expectEqual(candidate, fixture.game.current_placement_preview.?.block);
                try std.testing.expectEqual(world_module.OperationStatus.success, fixture.game.current_placement_preview.?.result.status);
            }
            fixture.camera.updatePosition(.{ 0.5, 0, 0.5 });
            fixture.game.updateBlockFocus();
            try std.testing.expectEqual(null, fixture.scene.highlighted_block);
            try std.testing.expectEqual(null, fixture.game.current_placement_preview);
            try std.testing.expectEqual(null, fixture.game.placement_validation);
            try std.testing.expectEqual(0, fixture.scene.block_overlays.count);
            handleMouseButtonPress(&fixture.game, .{ .button = .left, .mods = .{} });
            fixture.game.updateBlockTool();
            try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
            handleMouseButtonRelease(&fixture.game, .{ .button = .left, .mods = .{} });
            fixture.camera.updatePosition(.{ 0.5, 0.25, 0.5 });
            fixture.game.updateBlockFocus();
            handleMouseButtonPress(&fixture.game, .{ .button = .left, .mods = .{} });
            fixture.game.updateBlockTool();
            if (!spectating) {
                fixture.engine.frame_delta = fixture.game.block_interaction.holding.?.duration();
                fixture.game.updateBlockTool();
            }
            try std.testing.expectEqual(1, fixture.game.world.?.pending_operations.items.len);
            try std.testing.expectEqual(candidate, fixture.game.world.?.pending_operations.items[0].operation.block);
            try std.testing.expectEqual(mode == .putting, try fixture.game.world.?.isBlockSolid(candidate));
        }
    }
}

test "observer removes and replaces the same slot without camera movement" {
    const coordinates = @import("block_coordinates.zig");
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.control_mode = .spectator;
    fixture.game.selected_material = .sand;
    fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
    try fixture.game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
    const candidate = coordinates.fromWorld(&test_layout, .{ 0, 4, 0 }).?;
    const backing = coordinates.fromWorld(&test_layout, .{ 0, 5, 0 }).?;
    fixture.game.world.?.setBlockUnchecked(candidate, .stone);
    fixture.game.world.?.setBlockUnchecked(backing, .stone);
    try fixture.supportSandPlacement(candidate);
    fixture.game.world.?.pending_operations.clearRetainingCapacity();
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(candidate, fixture.scene.highlighted_block.?);
    handleKeyPress(&fixture.game, .{ .key = .x, .mods = .{} });
    fixture.game.updateBlockTool();
    fixture.game.updateBlockFocus();
    // The backing face is 4.5 m away and its cube is not removable.
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(candidate, fixture.game.current_placement_preview.?.block);
    try std.testing.expectEqual(world_module.OperationStatus.success, fixture.game.current_placement_preview.?.result.status);
    try std.testing.expectEqualDeep(placement_preview.allowed_color, fixture.scene.block_overlays.cells[0].color);
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(2, fixture.game.world.?.pending_operations.items.len);
    for (fixture.game.world.?.pending_operations.items) |pending| try std.testing.expectEqual(candidate, pending.operation.block);
    try std.testing.expect(try fixture.game.world.?.isBlockSolid(candidate));
    try std.testing.expect(try fixture.game.world.?.isBlockSolid(backing));
}

test "observer Tab separates focus and placement previews and skips removal validation" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    fixture.game.control_mode = .spectator;
    fixture.game.selected_material = .tree_trunk;
    const target = StreamingTest.toolTarget();
    const below_chunk = test_layout.origin_chunk - ChunkCoords{ 0, 0, 1 };
    try fixture.game.world.?.insertChunk(below_chunk, WorldChunk.initEmpty());
    // Keep this focus/cache fixture's single-cell geological foundation; literal
    // stone platform diagnostics are covered by the structural-rule fixtures.
    fixture.game.world.?.setBlockUnchecked(.{ target[0], target[1] - 1, target[2] - 1 }, .limestone);
    fixture.game.world.?.pending_operations.clearRetainingCapacity();

    var validation_calls: usize = 0;
    fixture.game.world.?.preview_call_counter = &validation_calls;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(target, fixture.scene.highlighted_block.?);
    try std.testing.expectEqual(0, fixture.scene.block_overlays.count);
    try std.testing.expectEqual(null, fixture.game.placement_validation);
    try std.testing.expectEqual(null, fixture.game.current_placement_preview);
    try std.testing.expectEqual(0, validation_calls);

    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
    try std.testing.expectEqual(1, fixture.scene.block_overlays.count);
    try std.testing.expectEqual(world_module.OperationStatus.success, fixture.game.current_placement_preview.?.result.status);
    try std.testing.expectEqual(1, validation_calls);

    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    try std.testing.expectEqual(0, fixture.scene.block_overlays.count);
    try std.testing.expectEqual(null, fixture.game.placement_validation);
    try std.testing.expectEqual(null, fixture.game.current_placement_preview);
    fixture.game.world.?.removeChunk(below_chunk);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(target, fixture.scene.highlighted_block.?);
    try std.testing.expectEqual(1, validation_calls);

    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
    try std.testing.expectEqual(world_module.OperationStatus.missing_data, fixture.game.current_placement_preview.?.result.status);
    try std.testing.expectEqual(2, validation_calls);
    fixture.input.focused = false;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.scene.highlighted_block);
    try std.testing.expectEqual(0, fixture.scene.block_overlays.count);
    try std.testing.expectEqual(null, fixture.game.placement_validation);
    try std.testing.expectEqual(null, fixture.game.current_placement_preview);
}

test "observer left click removes instantly once per press" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    fixture.game.control_mode = .spectator;
    handleKeyPress(&fixture.game, .{ .key = .e, .mods = .{} });
    handleMouseButtonPress(&fixture.game, .{ .button = .right, .mods = .{} });
    try std.testing.expectEqual(0, fixture.game.tool_commands.items.len);
    for (0..2) |_| handleMouseButtonPress(&fixture.game, .{ .button = .left, .mods = .{} });
    fixture.game.updateBlockTool();
    const operations = fixture.game.world.?.pending_operations.items;
    try std.testing.expectEqual(2, operations.len);
    try std.testing.expect(operations[0].operation.action == .remove);
    try std.testing.expect(operations[1].operation.action == .remove);
    try std.testing.expectEqual(StreamingTest.toolTarget(), operations[0].operation.block);
    try std.testing.expectEqual(operations[0].operation.block[1] + 1, operations[1].operation.block[1]);
    fixture.game.updateBlockTool();
    try std.testing.expectEqual(2, fixture.game.world.?.pending_operations.items.len);
}

test "placement preview shows missing footprint cells and refreshes after edits, snapshots and material selection" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    const origin = test_layout.origin_chunk;
    for ([_]ChunkCoords{ origin - ChunkCoords{ 1, 0, 0 }, origin - ChunkCoords{ 0, 0, 1 }, origin - ChunkCoords{ 1, 0, 1 } }) |chunk|
        try fixture.game.world.?.insertChunk(chunk, WorldChunk.initEmpty());
    fixture.game.selected_material = .dirt;
    var validation_calls: usize = 0;
    fixture.game.world.?.preview_call_counter = &validation_calls;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(1, validation_calls);
    const preview = fixture.game.current_placement_preview.?;
    try std.testing.expectEqual(@import("block_rules.zig").Reason.earth_footprint, preview.result.failure.?.reason);
    var message_buffer: [block_diagnostics.message_capacity]u8 = undefined;
    try std.testing.expectEqualStrings("Soil needs at least six supports in the 3x3 layer below.\nActual: 0; required/limit: 6.", preview.errorMessage(&message_buffer).?);
    try std.testing.expectEqual(10, fixture.scene.block_overlays.count);
    try std.testing.expectEqualDeep(placement_preview.rejected_color, fixture.scene.block_overlays.cells[0].color);
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(null, fixture.game.world.?.last_edit_result);
    try std.testing.expect(!try fixture.game.world.?.isBlockSolid(preview.block));
    for (fixture.scene.block_overlays.cells[1..10]) |hint| {
        try std.testing.expectEqualDeep(placement_preview.problem_color, hint.color);
        try std.testing.expectEqual(@as(i64, preview.block[2]) - 1, hint.cell[2]);
        if (hint.cell[1] == @as(i64, preview.block[1]) - 1) continue;
        fixture.game.world.?.setBlockUnchecked(.{ @intCast(hint.cell[0]), @intCast(hint.cell[1]), @intCast(hint.cell[2]) }, .stone);
    }
    fixture.game.world.?.pending_operations.clearRetainingCapacity();
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(world_module.OperationStatus.success, fixture.game.current_placement_preview.?.result.status);
    try std.testing.expectEqual(1, fixture.scene.block_overlays.count);
    try std.testing.expectEqualDeep(placement_preview.allowed_color, fixture.scene.block_overlays.cells[0].color);
    try std.testing.expectEqual(2, validation_calls);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(2, validation_calls);

    // A received replacement can remove support without a local tool command.
    const below_chunk = origin - ChunkCoords{ 0, 0, 1 };
    var replacement = WorldChunk.initEmpty();
    replacement.chunk_revision = fixture.game.world.?.getChunk(below_chunk).?.chunk_revision + 1;
    try fixture.game.world.?.insertChunk(below_chunk, replacement);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(3, validation_calls);
    try std.testing.expectEqual(@import("block_rules.zig").Reason.earth_footprint, fixture.game.current_placement_preview.?.result.failure.?.reason);
    try std.testing.expect(fixture.scene.block_overlays.count > 1);
    fixture.game.selected_material = .snow;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(4, validation_calls);
    try std.testing.expectEqual(world_module.OperationStatus.success, fixture.game.current_placement_preview.?.result.status);
    try std.testing.expectEqual(1, fixture.scene.block_overlays.count);
    fixture.game.selected_material = .dirt;
    fixture.game.world.?.removeChunk(below_chunk);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(5, validation_calls);
    try std.testing.expectEqual(world_module.OperationStatus.missing_data, fixture.game.current_placement_preview.?.result.status);
    try std.testing.expect(fixture.scene.block_overlays.count > 1);
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
}

test "preview errors and timed edit feedback coexist and clear independently" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    const origin = test_layout.origin_chunk;
    for ([_]ChunkCoords{ origin - ChunkCoords{ 1, 0, 0 }, origin - ChunkCoords{ 0, 0, 1 }, origin - ChunkCoords{ 1, 0, 1 } }) |chunk|
        try fixture.game.world.?.insertChunk(chunk, WorldChunk.initEmpty());
    fixture.game.toggleBlockMode();
    fixture.game.selected_material = .dirt;
    fixture.game.updateBlockFocus();
    var buffer: [block_diagnostics.message_capacity]u8 = undefined;
    try std.testing.expect(fixture.game.current_placement_preview.?.errorMessage(&buffer) != null);
    try std.testing.expectEqual(null, fixture.game.block_action_error.message(0));

    fixture.game.editBlockInView(.{ .place = .dirt });
    fixture.game.updateBlockFocus();
    try std.testing.expectEqualStrings(fixture.game.current_placement_preview.?.errorMessage(&buffer).?, fixture.game.block_action_error.message(0).?);
    try std.testing.expectEqual(null, fixture.game.block_action_error.message(block_messages.action_error_duration));
    try std.testing.expect(fixture.game.current_placement_preview.?.errorMessage(&buffer) != null);

    fixture.engine.time = 5;
    fixture.game.editBlockInView(.{ .place = .dirt });
    // A valid preview immediately removes the hint without erasing action feedback.
    fixture.game.selected_material = .snow;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.game.current_placement_preview.?.errorMessage(&buffer));
    try std.testing.expect(fixture.game.block_action_error.message(5) != null);
    fixture.game.editBlockInView(.{ .place = .snow });
    try std.testing.expect(fixture.game.block_action_error.message(5) != null);

    fixture.game.selected_material = .dirt;
    fixture.game.updateBlockFocus();
    fixture.input.focused = false;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(null, fixture.game.current_placement_preview);
    try std.testing.expect(fixture.game.block_action_error.message(5) != null);
    fixture.input.focused = true;
    fixture.game.updateBlockFocus();
    fixture.game.toggleBlockMode();
    try std.testing.expectEqual(null, fixture.game.current_placement_preview);
    try std.testing.expect(fixture.game.block_action_error.message(5) != null);
}

test "authoritative rejection shows owned diagnostics even after a subscription expires" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    fixture.game.editBlockInView(.remove);
    fixture.game.world.?.pending_operations.items[0].request_id = 42;
    fixture.engine.time = 10;
    try fixture.apply(&.{.{
        .coords = test_layout.origin_chunk,
        .subscription_id = null,
        .operation = .{ .request_id = 42, .status = .constraint_violation, .failure = .{
            .reason = .would_remove_support,
            .cause = .earth_split_gaps,
            .subject = .{ 0, 0, 0 },
            .actual = 7,
        } },
        .data = .acknowledgement,
    }});
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
    try std.testing.expectEqualStrings("Removal would leave an existing construction unsupported.\nCause: Gaps in the soil's 3x3 support layer must lie along one outer edge.", fixture.game.block_action_error.message(10).?);
    // Success replies do not erase an error before its timeout.
    try fixture.apply(&.{.{
        .coords = test_layout.origin_chunk,
        .subscription_id = null,
        .operation = .{ .request_id = 43, .status = .success },
        .data = .acknowledgement,
    }});
    try std.testing.expect(fixture.game.block_action_error.message(13.9) != null);
    try std.testing.expectEqual(null, fixture.game.block_action_error.message(14));
}

test "placement cache ignores distant streaming and validates each relevant change once" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareSupportedToolTest();
    const target = StreamingTest.toolTarget();
    fixture.game.world.?.setBlockUnchecked(.{ target[0] + 1, target[1], target[2] }, .stone);
    fixture.game.world.?.pending_operations.clearRetainingCapacity();
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    var validation_calls: usize = 0;
    const world = &fixture.game.world.?;
    world.preview_call_counter = &validation_calls;
    fixture.game.updateBlockFocus();
    const original_block = fixture.game.current_placement_preview.?.block;
    try std.testing.expectEqual(1, validation_calls);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(1, validation_calls);

    const distant = test_layout.origin_chunk + ChunkCoords{ 3, 0, 0 };
    try world.insertChunk(distant, WorldChunk.initEmpty());
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(1, validation_calls);
    world.setBlockUnchecked(.{ @intCast(distant[0] * consts.CHUNK_SIZE), target[1], target[2] }, .stone);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(1, validation_calls);
    try world.insertChunk(distant, WorldChunk.initEmpty());
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(1, validation_calls);
    world.removeChunk(distant);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(1, validation_calls);

    const nearby = test_layout.origin_chunk - ChunkCoords{ 1, 0, 0 };
    try world.insertChunk(nearby, WorldChunk.initEmpty()); // Previously missing.
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(2, validation_calls);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(2, validation_calls);
    const nearby_block = [3]u32{ target[0] - 1, target[1] - 1, target[2] };
    world.setBlockUnchecked(nearby_block, .stone);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(3, validation_calls);
    world.setBlockUnchecked(nearby_block, .stone); // Rejected no-op.
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(3, validation_calls);
    try world.insertChunk(nearby, WorldChunk.initEmpty()); // Same authoritative revision, optimistic replay.
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(4, validation_calls);
    world.removeChunk(nearby);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(5, validation_calls);
    try world.insertChunk(nearby, WorldChunk.initEmpty());
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(6, validation_calls);
    world.removeChunk(nearby);
    try world.insertChunk(nearby, WorldChunk.initEmpty()); // Eviction/reload between two frames.
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(7, validation_calls);
    var replacement = WorldChunk.initEmpty();
    replacement.chunk_revision = 10;
    try world.insertChunk(nearby, replacement);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(8, validation_calls);
    replacement.chunk_revision = 9;
    try std.testing.expectError(error.StaleChunk, world.insertChunk(nearby, replacement));
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(8, validation_calls);

    // A new target validates even when its window has the same chunk stamps.
    fixture.camera.updatePosition(.{ 1.5, 0.5, 0.5 });
    fixture.game.updateBlockFocus();
    try std.testing.expect(!std.meta.eql(original_block, fixture.game.current_placement_preview.?.block));
    try std.testing.expectEqual(9, validation_calls);
    fixture.game.selected_material = .dirt;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(10, validation_calls);
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(10, validation_calls);
    fixture.game.selected_material = .sand;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(11, validation_calls);
    // Actual edits still evaluate the operation, even with a matching cached preview.
    try std.testing.expectEqual(world_module.OperationStatus.success, world.tryOperation(.{ .block = fixture.game.current_placement_preview.?.block, .action = .{ .put = .sand } }).status);
    try std.testing.expectEqual(12, validation_calls);
}

test "placement preview checks the frozen player each frame independently of structural caching" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareSupportedToolTest();
    handleKeyPress(&fixture.game, .{ .key = .tab, .mods = .{} });
    var validation_calls: usize = 0;
    fixture.game.world.?.preview_call_counter = &validation_calls;
    fixture.game.updateBlockFocus();
    try std.testing.expectEqual(1, validation_calls);
    fixture.game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 2.5, 0 });
    fixture.game.control_mode = .spectator;
    fixture.game.updateBlockFocus();
    try std.testing.expect(fixture.game.current_placement_preview.?.overlaps_player);
    try std.testing.expectEqualDeep(placement_preview.rejected_color, fixture.scene.block_overlays.cells[0].color);
    try std.testing.expectEqual(1, validation_calls);
    fixture.game.player.?.position = .{ 10.5, 10.5, 0 };
    fixture.game.updateBlockFocus();
    try std.testing.expect(!fixture.game.current_placement_preview.?.overlaps_player);
    try std.testing.expectEqualDeep(placement_preview.allowed_color, fixture.scene.block_overlays.cells[0].color);
    try std.testing.expectEqual(1, validation_calls);
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
}

test "food crate placement preview agrees with projected placement on a real floor" {
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    game.world_data = service;
    game.block_interaction.inventory = .food_crate;
    game.block_interaction.crate = .{ .crate = .{ .units = .init(151) }, .settled_tick = .zero };

    try service.advanceTo(.{ .milliseconds = 30_000 });
    game.updateBlockFocus();
    const target = StreamingTest.toolTarget();
    const cell = [3]u32{ target[0], target[1] - 1, target[2] };
    const preview = game.current_placement_preview.?;
    try std.testing.expectEqual(cell, preview.block);
    try std.testing.expectEqual(.food_crate, preview.material);
    try std.testing.expectEqual(.success, preview.result.status);
    try std.testing.expectEqualDeep(placement_preview.allowed_color, fixture.scene.block_overlays.cells[0].color);
    try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(101, game.placement_validation.?.crate.?.crate.units.count());

    try service.advanceTo(.{ .milliseconds = 60_000 });
    game.updateBlockFocus();
    try std.testing.expectEqual(.success, game.current_placement_preview.?.result.status);
    const projected = game.placement_validation.?.crate.?;
    try std.testing.expectEqual(51, projected.crate.units.count());
    game.block_interaction.press(.mouse);
    game.updateBlockTool();
    fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
    game.updateBlockTool();
    try std.testing.expectEqual(.food_crate, game.world.?.physicalBlock(cell).?);
    try std.testing.expectEqualDeep(projected, game.world.?.placedFood(cell).?);
}

test "camera placement keeps structural validation and targets no block in empty air" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
    const origin = test_layout.origin_chunk;
    try fixture.game.world.?.insertChunk(origin, WorldChunk.initEmpty());
    try fixture.game.world.?.insertChunk(origin - ChunkCoords{ 1, 0, 0 }, WorldChunk.initEmpty());
    try fixture.game.world.?.insertChunk(origin - ChunkCoords{ 0, 0, 1 }, WorldChunk.initEmpty());
    try fixture.game.world.?.insertChunk(origin - ChunkCoords{ 1, 0, 1 }, WorldChunk.initEmpty());
    const target: [3]u32 = .{
        @intCast(origin[0] * consts.CHUNK_SIZE),
        @intCast(origin[1] * consts.CHUNK_SIZE + 3),
        @intCast(origin[2] * consts.CHUNK_SIZE),
    };
    fixture.game.world.?.setBlockUnchecked(target, .stone);
    fixture.game.world.?.pending_operations.clearRetainingCapacity();
    fixture.game.editBlockInView(.{ .place = fixture.game.selected_material });
    try std.testing.expectEqual(world_module.OperationStatus.constraint_violation, fixture.game.world.?.last_edit_result.?.status);
    try std.testing.expectEqual(@import("block_rules.zig").Reason.earth_footprint, fixture.game.world.?.last_edit_result.?.failure.?.reason);
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
    // Looking away from the existing block targets empty air.
    fixture.game.selected_material = .sand;
    fixture.camera.updateView(zmath.rotationY(-math.pi / 2.0));
    fixture.game.editBlockInView(.{ .place = fixture.game.selected_material });
    fixture.game.editBlockInView(.remove);
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
}

test "chunk loads, edits, and snapshots share one rebuild using the final contents" {
    const allocator = std.testing.allocator;
    // Exercise surface generation and removal without creating a GPU device.
    var grid: @import("engine").VoxelGrid = .{
        .allocator = allocator,
        .gpu_chunk_info_buffer = undefined,
        .gpu_block_buffer = undefined,
    };
    defer {
        grid.clearChunks();
        grid.chunks.deinit(allocator);
        grid.chunks_to_upload.deinit(allocator);
    }
    var scene: Scene = undefined;
    scene.voxel_grid = &grid;
    var engine: Engine = undefined;
    engine.active_scene = &scene;
    var game: Game = .{ .allocator = allocator, .engine = &engine, .world = try World.init(allocator, &test_layout) };
    defer game.world.?.deinit();
    defer game.loaded_chunk_ids.deinit(allocator);
    defer game.dirty_chunk_ids.deinit(allocator);
    defer game.deinitMiniatureState();
    defer game.chunk_subscriptions.deinit(allocator);

    const coords = ChunkCoords{ 1, 1, 1 };
    const chunk_id = test_layout.encodeChunkCoords(coords);
    const block = [3]u32{ consts.CHUNK_SIZE + 2, consts.CHUNK_SIZE + 3, consts.CHUNK_SIZE + 4 };
    var initial = WorldChunk.initEmpty();
    _ = initial.apply(allocator, .{ 2, 3, 4 }, .{ .put = .dirt });
    try game.world.?.insertChunk(coords, initial);
    game.loadChunkIfNeeded(1, 1, 1);
    game.loadChunkIfNeeded(1, 1, 1);

    game.world.?.setBlockUnchecked(block, .none);
    game.markChunksAroundBlockDirty(block);
    game.world.?.setBlockUnchecked(block, .grass);
    game.markChunksAroundBlockDirty(block);

    try game.chunk_subscriptions.put(allocator, chunk_id, 1);
    var snapshot = WorldChunk.initEmpty();
    snapshot.chunk_revision = 1;
    try std.testing.expect(applyChunkResponse(&game.world.?, &game.chunk_subscriptions, .{
        .coords = coords,
        .subscription_id = 1,
        .data = .{ .blocks = .{ .chunk = snapshot } },
    }));
    game.markChunkAndNeighborsDirty(coords);

    try std.testing.expectEqual(0, grid.chunks_to_upload.items.len);
    try std.testing.expectEqual(1, game.dirty_chunk_ids.count());
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(0, game.dirty_chunk_ids.count());
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);
    const upload = grid.chunks_to_upload.items[0];
    try std.testing.expectEqual(coords, upload.chunk_coords);
    for (upload.chunk_surface_data.blocks_grouped_by_side) |side| {
        try std.testing.expectEqual(1, side.items.len);
        try std.testing.expectEqual(voxel_chunk_module.RenderMaterial.grass, side.items[0].block_type);
        try std.testing.expectEqual([3]u8{ 2, 3, 4 }, side.items[0].coords);
    }
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);

    // After the upload, a later frame can dirty the same chunk again. Removing its last
    // block must remove its previous surface even though there is no replacement to upload.
    grid.clearChunks();
    try grid.chunks.append(allocator, voxel_chunk_module.VoxelChunk.init(coords));
    game.world.?.setBlockUnchecked(block, .none);
    game.markChunksAroundBlockDirty(block);
    try std.testing.expectEqual(1, grid.chunks.items.len);
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, grid.chunks.items.len);
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);
    for (grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side) |side| try std.testing.expectEqual(@as(usize, 0), side.items.len);
    try std.testing.expect(game.loaded_chunk_ids.contains(chunk_id));

    // An empty loaded chunk can become visible again in a subsequent frame.
    game.world.?.setBlockUnchecked(block, .stone);
    game.markChunksAroundBlockDirty(block);
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);
    grid.clearChunks();

    // Unloading cancels pending work, and later invalidations don't reload the chunk.
    game.markChunkAndNeighborsDirty(coords);
    game.removeChunkByIdIfNeeded(chunk_id);
    game.markChunksAroundBlockDirty(block);
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(0, game.dirty_chunk_ids.count());
    try std.testing.expectEqual(0, grid.chunks_to_upload.items.len);
    try std.testing.expect(!game.loaded_chunk_ids.contains(chunk_id));
}

test "boundary edits dirty only loaded face neighbors with world wrapping and limits" {
    var game: Game = .{ .allocator = std.testing.allocator, .engine = undefined, .world = try World.init(std.testing.allocator, &test_layout) };
    defer game.world.?.deinit();
    defer game.loaded_chunk_ids.deinit(game.allocator);
    defer game.dirty_chunk_ids.deinit(game.allocator);
    defer game.deinitMiniatureState();
    const neighbors = [_]ChunkCoords{
        .{ 0, 0, 0 },
        .{ test_layout.size_in_chunks[0] - 1, 0, 0 },
        .{ 1, 0, 0 },
        .{ 0, 1, 0 },
        .{ 0, 0, 1 },
        .{ 1, 1, 1 }, // A diagonal neighbor never needs rebuilding.
    };
    for (neighbors) |coords| {
        try game.loaded_chunk_ids.put(game.allocator, test_layout.encodeChunkCoords(coords), {});
    }

    game.markChunksAroundBlockDirty(.{ 0, 0, 0 });
    game.markChunksAroundBlockDirty(.{ 0, 0, 0 });
    try std.testing.expectEqual(2, game.dirty_chunk_ids.count());
    try std.testing.expect(game.dirty_chunk_ids.contains(test_layout.encodeChunkId(0, 0, 0)));
    try std.testing.expect(game.dirty_chunk_ids.contains(test_layout.encodeChunkId(test_layout.size_in_chunks[0] - 1, 0, 0)));

    game.dirty_chunk_ids.clearRetainingCapacity();
    const last = consts.CHUNK_SIZE - 1;
    game.markChunksAroundBlockDirty(.{ last, last, last });
    try std.testing.expectEqual(4, game.dirty_chunk_ids.count());
    for ([_]usize{ 0, 2, 3, 4 }) |i| {
        try std.testing.expect(game.dirty_chunk_ids.contains(test_layout.encodeChunkCoords(neighbors[i])));
    }

    // Full snapshots invalidate all loaded face neighbors, sharing the same dirty set.
    game.markChunkAndNeighborsDirty(.{ 0, 0, 0 });
    try std.testing.expectEqual(5, game.dirty_chunk_ids.count());
    try std.testing.expect(!game.dirty_chunk_ids.contains(test_layout.encodeChunkId(1, 1, 1)));
    game.markChunksAroundBlockDirty(.{ 2 * consts.CHUNK_SIZE + 1, 1, 1 });
    try std.testing.expectEqual(5, game.dirty_chunk_ids.count());
}

test "chunk distance is the largest axis distance and wraps around x" {
    const camera = ChunkCoords{ 0, 10, 2 };
    const world_width: i32 = test_layout.size_in_chunks[0];

    try std.testing.expectEqual(0, getChunkDistance(&test_layout, test_layout.encodeChunkId(0, 10, 2), camera));
    try std.testing.expectEqual(3, getChunkDistance(&test_layout, test_layout.encodeChunkId(3, 10, 2), camera));
    try std.testing.expectEqual(1, getChunkDistance(&test_layout, test_layout.encodeChunkId(test_layout.size_in_chunks[0] - 1, 10, 2), camera));
    try std.testing.expectEqual(1, getChunkDistance(&test_layout, test_layout.encodeChunkId(0, 10, 2), .{ world_width - 1, 10, 2 }));
    try std.testing.expectEqual(1, getChunkDistance(&test_layout, test_layout.encodeChunkId(0, 10, 2), .{ -1, 10, 2 }));
    try std.testing.expectEqual(world_width / 2, getChunkDistance(&test_layout, test_layout.encodeChunkId(test_layout.size_in_chunks[0] / 2, 10, 2), camera));

    try std.testing.expectEqual(4, getChunkDistance(&test_layout, test_layout.encodeChunkId(1, 6, 2), camera));
    try std.testing.expectEqual(10, getChunkDistance(&test_layout, test_layout.encodeChunkId(0, 0, 2), camera));
    try std.testing.expectEqual(test_layout.size_in_chunks[1] - 1 - 10, getChunkDistance(&test_layout, test_layout.encodeChunkId(0, test_layout.size_in_chunks[1] - 1, 2), camera));
    try std.testing.expectEqual(2, getChunkDistance(&test_layout, test_layout.encodeChunkId(1, 11, 0), camera));
    try std.testing.expectEqual(test_layout.size_in_chunks[2] - 1 - 2, getChunkDistance(&test_layout, test_layout.encodeChunkId(1, 11, test_layout.size_in_chunks[2] - 1), camera));
    try std.testing.expectEqual(@as(u64, 2147483658), getChunkDistance(&test_layout, test_layout.encodeChunkId(0, 10, 2), .{ 0, std.math.minInt(i32), 2 }));
}

test "chunk coords wrap around x and are out of the world beyond y and z" {
    const width: i32 = test_layout.size_in_chunks[0];
    const depth: i32 = test_layout.size_in_chunks[1];
    const height: i32 = test_layout.size_in_chunks[2];

    try std.testing.expectEqual(ChunkCoords{ 1, 2, 3 }, test_layout.normalizeChunkCoords(.{ 1, 2, 3 }).?);
    try std.testing.expectEqual(ChunkCoords{ test_layout.size_in_chunks[0] - 1, 0, 0 }, test_layout.normalizeChunkCoords(.{ -1, 0, 0 }).?);
    try std.testing.expectEqual(ChunkCoords{ 0, test_layout.size_in_chunks[1] - 1, test_layout.size_in_chunks[2] - 1 }, test_layout.normalizeChunkCoords(.{ width, depth - 1, height - 1 }).?);
    try std.testing.expectEqual(ChunkCoords{ width - 1, 2, 3 }, test_layout.normalizeChunkCoords(.{ -3 * width - 1, 2, 3 }).?);
    try std.testing.expectEqual(ChunkCoords{ 1, 2, 3 }, test_layout.normalizeChunkCoords(.{ 4 * width + 1, 2, 3 }).?);
    try std.testing.expectEqual(null, test_layout.normalizeChunkCoords(.{ 0, -1, 0 }));
    try std.testing.expectEqual(null, test_layout.normalizeChunkCoords(.{ 0, depth, 0 }));
    try std.testing.expectEqual(null, test_layout.normalizeChunkCoords(.{ 0, 0, -1 }));
    try std.testing.expectEqual(null, test_layout.normalizeChunkCoords(.{ 0, 0, height }));
}

test "box around a chunk is clamped to the world along y and z only" {
    const box = fitBoxIntoWorld(&test_layout, getBoxAroundChunk(.{ 0, 1, test_layout.size_in_chunks[2] - 1 }, 2));
    try std.testing.expectEqual(ChunkCoords{ -2, 0, test_layout.size_in_chunks[2] - 3 }, box.start);
    try std.testing.expectEqual(ChunkCoords{ 2, 3, test_layout.size_in_chunks[2] - 1 }, box.end);
    try std.testing.expect(box.isContainingChunk(.{ -2, 0, test_layout.size_in_chunks[2] - 1 }));
    try std.testing.expect(!box.isContainingChunk(.{ 3, 0, test_layout.size_in_chunks[2] - 1 }));
}

test "camera at signed chunk limits requests no terrain and does not overflow" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    // No request can be issued: the service pointer is deliberately absent.
    fixture.camera.position = .{ 0, (@as(f64, std.math.minInt(i32)) - test_layout.origin_chunk[1]) * consts.CHUNK_SIZE, 0 };
    fixture.game.updateChunksAroundCamera(true);
    try std.testing.expectEqual(0, fixture.game.chunk_subscriptions.count());
    const box = getBoxAroundChunk(.{ 0, std.math.minInt(i32), std.math.maxInt(i32) }, 3);
    try std.testing.expectEqual(std.math.minInt(i32), box.start[1]);
    try std.testing.expectEqual(std.math.maxInt(i32), box.end[2]);
}

test "voxel upload queue retains negative spatial chunks and removes only matching coordinates" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords: ChunkCoords = .{ -1, -2, -3 };
    fixture.grid.appendChunk(.{ .chunk_coords = coords, .chunk_surface_data = .{} });
    fixture.grid.appendChunk(.{ .chunk_coords = .{ -1, -2, -4 }, .chunk_surface_data = .{} });
    try std.testing.expectEqual(coords, fixture.grid.chunks_to_upload.items[0].chunk_coords);
    fixture.grid.removeChunk(coords);
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);
    try std.testing.expectEqual(ChunkCoords{ -1, -2, -4 }, fixture.grid.chunks_to_upload.items[0].chunk_coords);
}

test "evicted edit replies retire pending work without restoring chunks" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    var subscriptions: std.AutoHashMapUnmanaged(u32, u64) = .empty;
    defer subscriptions.deinit(std.testing.allocator);
    const coords = ChunkCoords{ 0, 0, 0 };
    try world.insertChunk(coords, WorldChunk.initEmpty());
    world.setBlockUnchecked(.{ 0, 0, 0 }, .dirt);
    world.pending_operations.items[0].request_id = 7;
    world.removeChunk(coords);
    try std.testing.expect(!applyChunkResponse(&world, &subscriptions, .{
        .coords = coords,
        .subscription_id = 1,
        .operation = .{ .request_id = 7, .status = .already_exists },
        .data = .{ .blocks = .{ .chunk = WorldChunk.initEmpty() } },
    }));
    try std.testing.expect(!world.hasChunk(coords));
    try std.testing.expectEqual(0, world.pending_operations.items.len);
    // A response without a subscription must never be accepted just because both are null.
    try std.testing.expect(!applyChunkResponse(&world, &subscriptions, .{
        .coords = coords,
        .subscription_id = null,
        .data = .{ .blocks = .{ .chunk = WorldChunk.initEmpty() } },
    }));
}

test "new subscription rejects queued snapshots from an evicted generation" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    var subscriptions: std.AutoHashMapUnmanaged(u32, u64) = .empty;
    defer subscriptions.deinit(std.testing.allocator);
    const coords = ChunkCoords{ 0, 0, 0 };
    try subscriptions.put(std.testing.allocator, test_layout.encodeChunkCoords(coords), 2);
    try std.testing.expect(!applyChunkResponse(&world, &subscriptions, .{
        .coords = coords,
        .subscription_id = 1,
        .data = .{ .blocks = .{ .chunk = WorldChunk.initEmpty() } },
    }));
    try std.testing.expect(applyChunkResponse(&world, &subscriptions, .{
        .coords = coords,
        .subscription_id = 2,
        .data = .{ .blocks = .{ .chunk = WorldChunk.initEmpty() } },
    }));
    var update = WorldChunk.initEmpty();
    _ = update.apply(std.testing.allocator, .{ 1, 2, 3 }, .{ .put = .dirt });
    update.chunk_revision = 1;
    try std.testing.expect(applyChunkResponse(&world, &subscriptions, .{
        .coords = coords,
        .subscription_id = 2,
        .data = .{ .blocks = .{ .chunk = update } },
    }));
    try std.testing.expect(try world.isBlockSolid(.{ 1, 2, 3 }));
    try std.testing.expectEqual(2, subscriptions.get(test_layout.encodeChunkCoords(coords)));
}

test "block response ownership releases discovery charges after transfer or metadata discard" {
    const a = std.testing.allocator;
    const Budget = @import("construction_publication_budget.zig").Budget;
    const Wake = struct {
        fn wake(_: *anyopaque) void {}
    };
    var context: u8 = 0;
    const bytes = @sizeOf(construction_stream.SiteRef);
    const budget = try Budget.create(a, std.testing.io, bytes, &context, Wake.wake);
    defer budget.release();
    defer budget.detach();
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    var subscriptions: std.AutoHashMapUnmanaged(u32, u64) = .empty;
    defer subscriptions.deinit(a);
    const coords: ChunkCoords = .{ 0, 0, 0 };
    try subscriptions.put(a, test_layout.encodeChunkCoords(coords), 1);
    for ([_]bool{ true, false }) |blocks| {
        const sites = try a.dupe(construction_stream.SiteRef, &.{.{ .identity = .{ .world_session = 1, .id = 1, .lifetime = 1 }, .site_revision = 1 }});
        try budget.reserve(bytes);
        budget.retain();
        try std.testing.expectEqual(blocks, applyChunkResponse(&world, &subscriptions, .{
            .coords = coords,
            .subscription_id = 1,
            .composition = .{ .revision = 1, .sites = sites },
            .composition_budget = budget,
            .composition_bytes = bytes,
            .data = if (blocks) .{ .blocks = .{ .chunk = WorldChunk.initEmpty() } } else .acknowledgement,
        }));
        try std.testing.expectEqual(@as(usize, 0), budget.used.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 1), budget.references.load(.monotonic));
    }
}

test "unreachable chunks keep CPU blocks and queue a surface immediately after a local reveal" {
    const allocator = std.testing.allocator;
    var grid: @import("engine").VoxelGrid = .{
        .allocator = allocator,
        .gpu_chunk_info_buffer = undefined,
        .gpu_block_buffer = undefined,
    };
    defer {
        grid.clearChunks();
        grid.chunks.deinit(allocator);
        grid.chunks_to_upload.deinit(allocator);
    }
    var scene: Scene = undefined;
    scene.voxel_grid = &grid;
    var engine: Engine = undefined;
    engine.active_scene = &scene;
    var game: Game = .{ .allocator = allocator, .engine = &engine, .world = try World.init(allocator, &test_layout) };
    defer game.world.?.deinit();
    defer game.loaded_chunk_ids.deinit(allocator);
    defer game.dirty_chunk_ids.deinit(allocator);
    defer game.deinitMiniatureState();
    defer game.chunk_subscriptions.deinit(allocator);
    const coords = ChunkCoords{ 1, 1, 2 };
    var prepared = try world_generator.WorldGenerator.prepare(.flat, std.testing.allocator, &test_layout);
    defer prepared.deinit(std.testing.allocator);
    const column = world_generator.ColumnGenerator.init(&prepared, .{ 1, 1 });
    try game.world.?.insertChunk(coords, column.generateChunk(allocator, 2));
    try game.world.?.insertChunk(.{ 1, 1, 3 }, column.generateChunk(allocator, 3));
    game.loadChunkIfNeeded(1, 1, 2);
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);
    for (grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side) |side| try std.testing.expectEqual(@as(usize, 0), side.items.len);
    try std.testing.expect(game.loaded_chunk_ids.contains(test_layout.encodeChunkCoords(coords)));
    try std.testing.expect(game.world.?.getChunk(coords).?.flags.is_unreachable);
    try std.testing.expect(try game.world.?.isBlockSolid(.{ consts.CHUNK_SIZE + 8, consts.CHUNK_SIZE + 8, 2 * consts.CHUNK_SIZE + 31 }));

    // The service has not been contacted. Opening the bottom wall of the surface chunk
    // reveals the chunk below and queues its surface in this same frame.
    const block = [3]u32{ consts.CHUNK_SIZE + 8, consts.CHUNK_SIZE + 8, 3 * consts.CHUNK_SIZE };
    game.world.?.setBlockUnchecked(block, .none);
    game.markChunksAroundBlockDirty(block);
    try std.testing.expectEqual(1, game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(0, game.world.?.getChunk(coords).?.chunk_revision);
    try std.testing.expect(!game.world.?.getChunk(coords).?.flags.is_unreachable);
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);
    try std.testing.expectEqual(coords, grid.chunks_to_upload.items[0].chunk_coords);
    for (grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side, 0..) |side, i| {
        // The neighboring chunk above now exposes only the single removed wall block.
        try std.testing.expectEqual(if (i == @backingInt(Side.top)) @as(usize, 1) else consts.CHUNK_SIZE * consts.CHUNK_SIZE, side.items.len);
    }
    grid.clearChunks();

    // An older in-flight load cannot hide the chunk while the wall edit is outstanding.
    try game.chunk_subscriptions.put(allocator, test_layout.encodeChunkCoords(coords), 1);
    try std.testing.expect(applyChunkResponse(&game.world.?, &game.chunk_subscriptions, .{
        .coords = coords,
        .subscription_id = 1,
        .data = .{ .blocks = .{ .chunk = column.generateChunk(allocator, 2) } },
    }));
    game.markChunkAndNeighborsDirty(coords);
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);
    try std.testing.expectEqual(coords, grid.chunks_to_upload.items[0].chunk_coords);
    grid.clearChunks();

    // A service-only metadata change also invalidates a hidden chunk's GPU state.
    const remote_coords = ChunkCoords{ 5, 5, 2 };
    const remote_column = world_generator.ColumnGenerator.init(&prepared, .{ 5, 5 });
    try game.world.?.insertChunk(remote_coords, remote_column.generateChunk(allocator, 2));
    game.loadChunkIfNeeded(5, 5, 2);
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);
    for (grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side) |side| try std.testing.expectEqual(@as(usize, 0), side.items.len);
    try game.chunk_subscriptions.put(allocator, test_layout.encodeChunkCoords(remote_coords), 2);
    var reveal = remote_column.generateChunk(allocator, 2);
    reveal.flags.is_unreachable = false;
    reveal.chunk_revision = 1;
    try std.testing.expect(applyChunkResponse(&game.world.?, &game.chunk_subscriptions, .{
        .coords = remote_coords,
        .subscription_id = 2,
        .data = .{ .blocks = .{ .chunk = reveal } },
    }));
    game.markChunkAndNeighborsDirty(remote_coords);
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, grid.chunks_to_upload.items.len);
    try std.testing.expectEqual(remote_coords, grid.chunks_to_upload.items[0].chunk_coords);
}

/// Exercises the actual subscription and upload paths without a graphics device.
const StreamingTest = struct {
    input: std.meta.Child(@TypeOf(@as(Engine, undefined).input_controller)) = undefined,
    camera: std.meta.Child(@TypeOf(@as(Scene, undefined).camera)) = undefined,
    grid: @import("engine").VoxelGrid = undefined,
    scene: Scene = undefined,
    engine: Engine = undefined,
    game: Game = undefined,

    fn init(self: *StreamingTest) void {
        self.initWithLayout(&test_layout);
    }

    fn chooseWorkTool(game: *Game, kind: ExtractionDraft.Kind) !void {
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .x, .mods = .{} }));
        try std.testing.expect(game.extraction_menu_open and game.engine.gameplay_input_blocked);
        game.selectExtractionTool(kind);
        try std.testing.expect(game.extraction_draft.active() and !game.extraction_menu_open);
    }

    fn toolTarget() [3]u32 {
        const origin = test_layout.origin_chunk;
        return .{
            @intCast(origin[0] * consts.CHUNK_SIZE),
            @intCast(origin[1] * consts.CHUNK_SIZE + 3),
            @intCast(origin[2] * consts.CHUNK_SIZE),
        };
    }

    fn prepareToolTest(self: *StreamingTest) !void {
        self.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
        self.game.control_mode = .spectator;
        self.game.selected_material = .sand;
        try self.game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
        const target = toolTarget();
        self.game.world.?.setBlockUnchecked(target, .stone);
        self.game.world.?.setBlockUnchecked(.{ target[0], target[1] + 1, target[2] }, .stone);
        self.game.world.?.pending_operations.clearRetainingCapacity();
    }

    fn preparePlayerToolTest(self: *StreamingTest) !void {
        try self.prepareSupportedToolTest();
        self.game.control_mode = .player;
        self.changeToolMaterial(.sand);
        self.engine.frame_delta = 0;
    }

    fn supportSandPlacement(self: *StreamingTest, block: [3]u32) !void {
        var dy: i32 = -1;
        while (dy <= 1) : (dy += 1) {
            var dx: i32 = -1;
            while (dx <= 1) : (dx += 1) {
                const support: [3]u32 = .{ @intCast(@as(i64, block[0]) + dx), @intCast(@as(i64, block[1]) + dy), block[2] - 1 };
                const coords, _ = world_module.splitBlockCoords(support);
                if (!self.game.world.?.hasChunk(coords)) try self.game.world.?.insertChunk(coords, WorldChunk.initEmpty());
                self.game.world.?.setBlockUnchecked(support, .stone);
            }
        }
    }

    fn prepareSupportedToolTest(self: *StreamingTest) !void {
        try self.prepareToolTest();
        const target = toolTarget();
        for (0..4) |offset| for (0..2) |x|
            try self.supportSandPlacement(.{ target[0] + @as(u32, @intCast(x)), target[1] - @as(u32, @intCast(offset)), target[2] });
        self.game.world.?.pending_operations.clearRetainingCapacity();
    }

    fn changeToolMaterial(self: *StreamingTest, material: voxel_chunk_module.BlockType) void {
        const coords, const local = world_module.splitBlockCoords(toolTarget());
        self.game.world.?.chunks.getPtr(self.game.layout().encodeChunkCoords(coords)).?.changeType(local, material);
    }

    fn acknowledgePlayer(self: *StreamingTest, request_id: u64, status: world_module.OperationStatus, inventory: ?voxel_chunk_module.BlockType) !void {
        const pending = &self.game.world.?.pending_operations.items[0];
        pending.request_id = request_id;
        self.game.block_interaction.markSubmitted(request_id);
        const coords, _ = world_module.splitBlockCoords(pending.operation.block);
        try self.apply(&.{.{
            .coords = coords,
            .subscription_id = null,
            .operation = .{ .request_id = request_id, .status = status, .player_inventory = .{ .player_id = self.game.player_id, .material = inventory } },
            .data = .acknowledgement,
        }});
    }

    fn serviceOperation(client: *world_data_service.Client, operation: world_module.BlockOperation) !world_data_service.OperationResult {
        const request_id = try client.trySubmitOperation(operation);
        var responses: std.ArrayList(ChunkResponse) = .empty;
        defer {
            for (responses.items) |response| response.deinit(std.testing.allocator);
            responses.deinit(std.testing.allocator);
        }
        while (try client.waitResponses(&responses)) {
            for (responses.items) |response| if (response.operation) |result| {
                if (result.request_id == request_id) return result;
            };
            for (responses.items) |response| response.deinit(std.testing.allocator);
            responses.clearRetainingCapacity();
        }
        return error.ServiceStopped;
    }

    fn registerZone(client: *world_data_service.Client, registration: extraction_commands.Registration) !void {
        const submitted = try client.tryRegisterExtractionZone(registration);
        for (0..5000) |_| {
            const retry = try client.tryRegisterExtractionZoneCommand(submitted.command, registration);
            if (retry.outcome) |outcome| {
                try std.testing.expectEqual(.success, outcome.extraction_zone.status);
                return;
            }
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestExtractionZoneTimeout;
    }

    fn initWithLayout(self: *StreamingTest, layout: *const WorldLayout) void {
        self.scene.layout = layout;
        self.camera = @TypeOf(self.camera).init(self.scene.layout, 1);
        self.grid = .{ .allocator = std.testing.allocator, .gpu_chunk_info_buffer = undefined, .gpu_block_buffer = undefined };
        self.scene.voxel_grid = &self.grid;
        self.scene.camera = &self.camera;
        self.engine.active_scene = &self.scene;
        self.engine.io = std.testing.io;
        self.engine.time = 0;
        self.engine.real_time = 0;
        self.engine.paused = false;
        self.engine.gameplay_input_blocked = false;
        self.engine.callbacks = .{ .argument = &self.game, .onUpdate = null, .onRender = null, .onPauseChanged = onPauseChanged, .onGameplayInputChanged = onGameplayInputChanged };
        self.engine.frame_delta = 0;
        self.input = .{
            .allocator = std.testing.allocator,
            .window = undefined,
            .callbacks = .{ .context = &self.engine },
            .pressed_keys = std.AutoHashMap(zglfw.Key, void).init(std.testing.allocator),
            .release_queue = std.AutoHashMap(zglfw.Key, void).init(std.testing.allocator),
            .cursor_position = .{ 0, 0 },
        };
        self.engine.input_controller = &self.input;
        self.game = .{ .allocator = std.testing.allocator, .engine = &self.engine, .world_clock_ready = true, .world = World.init(std.testing.allocator, self.scene.layout) catch unreachable };
    }

    fn deinit(self: *StreamingTest) void {
        const allocator = self.game.allocator;
        self.game.tool_commands.deinit(allocator);
        self.game.blueprint_tool.deinit(allocator);
        self.game.extraction_results.deinit(allocator);
        self.game.cut_results.deinit(allocator);
        self.game.hand_craft_results.deinit(allocator);
        self.game.regional_jobs.deinit(allocator);
        self.game.blueprint_render_instances.deinit(allocator);
        self.game.visible_quarry_frames.deinit(allocator);
        self.game.deinitMiniatureState();
        self.input.pressed_keys.deinit();
        self.input.release_queue.deinit();
        self.input.pressed_this_frame.deinit(allocator);
        if (self.game.player) |*player| player.deinit();
        self.game.world.?.deinit();
        self.game.chunk_subscriptions.deinit(allocator);
        self.game.block_snapshot_tokens.deinit(allocator);
        self.game.chunk_modes.deinit(allocator);
        self.game.surface_versions.deinit(allocator);
        self.game.boundary_snapshots.deinit(allocator);
        self.game.pinned_chunks.deinit(allocator);
        self.game.loaded_chunk_ids.deinit(allocator);
        self.game.dirty_chunk_ids.deinit(allocator);
        for (self.game.chunk_packages.items) |*package| package.deinit(allocator);
        self.game.chunk_packages.deinit(allocator);
        self.grid.clearChunks();
        self.grid.visibility_index.deinit(allocator);
        self.grid.chunks.deinit(allocator);
        self.grid.chunks_to_upload.deinit(allocator);
    }

    fn subscribe(self: *StreamingTest, coords: ChunkCoords, token: u64, mode: world_data_service.Representation) !void {
        try self.game.chunk_subscriptions.put(self.game.allocator, self.game.layout().encodeChunkCoords(coords), token);
        try self.game.chunk_modes.put(self.game.allocator, self.game.layout().encodeChunkCoords(coords), mode);
        try self.game.regional_jobs.subscribe(self.game.allocator, self.game.layout().encodeChunkCoords(coords), token);
    }

    fn apply(self: *StreamingTest, responses: []const ChunkResponse) !void {
        var package: world_data_service.ResponsePackage = .{};
        try package.responses.appendSlice(self.game.allocator, responses);
        defer package.responses.deinit(self.game.allocator);
        try std.testing.expect(self.game.applyPackage(&package));
    }

    fn settled(self: *const StreamingTest) bool {
        if (self.game.world.?.pending_operations.items.len != 0) return false;
        var iterator = self.game.chunk_modes.iterator();
        while (iterator.next()) |entry| {
            const coords = self.game.layout().decodeChunkId(entry.key_ptr.*);
            if (!self.game.loaded_chunk_ids.contains(entry.key_ptr.*)) return false;
            if ((entry.value_ptr.* == .blocks) != self.game.world.?.hasChunk(coords)) return false;
        }
        return true;
    }

    fn waitAndApplyPackages(self: *StreamingTest) !void {
        try std.testing.expect(try self.game.world_client.?.waitPackages(&self.game.chunk_packages));
        for (self.game.chunk_packages.items) |*package| {
            try std.testing.expect(self.game.applyPackage(package));
            package.responses.deinit(self.game.allocator);
        }
        self.game.chunk_packages.clearRetainingCapacity();
    }

    fn waitForBlockReconciliation(self: *StreamingTest) !void {
        for (0..5000) |_| {
            _ = self.game.receiveChunks();
            if (self.game.block_interaction.pending == null) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestBlockReconciliationTimeout;
    }

    fn upload(self: *const StreamingTest, coords: ChunkCoords) *const voxel_chunk_module.VoxelChunkUpload {
        for (self.grid.chunks_to_upload.items) |*chunk| {
            if (@reduce(.And, chunk.chunk_coords == coords)) return chunk;
        }
        @panic("Expected a queued upload for this chunk");
    }

    fn drainUntilSettled(self: *StreamingTest) !void {
        while (!self.settled()) {
            try self.waitAndApplyPackages();
            self.game.updateChunksAroundCamera(true);
            self.game.rebuildDirtyChunks();
        }
    }
};

fn singleTestBlock(local: [3]u5, revision: u64) WorldChunk {
    var chunk = WorldChunk.initEmpty();
    _ = chunk.apply(std.testing.allocator, local, .{ .put = .stone });
    chunk.chunk_revision = revision;
    return chunk;
}

test "near extraction composes terrain, preserves optimistic inventory, and recovers a missing delta" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const coords = game.layout().origin_chunk;
    const id = game.layout().encodeChunkCoords(coords);
    const face_local: [3]u5 = .{ 31, 10, 5 };
    const other_local: [3]u5 = .{ 31, 11, 5 };
    const face = @import("extraction_zone_state.zig").worldCell(@bitCast(coords), transformations.index(face_local));
    const other = @import("extraction_zone_state.zig").worldCell(@bitCast(coords), transformations.index(other_local));
    const claim: extraction_stream.Record = .{ .id = 1, .bounds = .{ .min = face, .size = .{ 1, 2, 1 } } };
    const owned = [_]extraction_stream.Cell{
        .{ .index = transformations.index(face_local), .value = .{ .material = .stone } },
        .{ .index = transformations.index(other_local), .value = .{ .material = .dirt, .constructed = true, .grass_due = 123 } },
    };
    try fixture.subscribe(coords, 7, .blocks);
    try fixture.apply(&.{.{
        .coords = coords,
        .subscription_id = 7,
        .chunk_revision = 4,
        .surface_revision = 4,
        .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 25, 10, 5 }, 4) } },
        .extraction_zone = .{ .snapshot = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 4, .revision = 12, .claims = try a.dupe(extraction_stream.Record, &.{claim}), .cells = try a.dupe(extraction_stream.Cell, &owned) } },
    }});
    try std.testing.expectEqual(.stone, world.physicalBlock(face).?);
    try std.testing.expect(try world.isBlockSolid(face));
    try std.testing.expect(world.getChunk(coords).?.boundaries[@backingInt(Side.right)].contains(.right, face_local));
    try std.testing.expectEqualSlices(u15, &.{owned[1].index}, world.getChunk(coords).?.metadata.constructed.items);

    // The next ordinary terrain snapshot excludes all zone-owned material.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 7, .chunk_revision = 5, .surface_revision = 5, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 24, 10, 5 }, 5) } } }});
    try std.testing.expectEqual(.stone, world.physicalBlock(face).?);
    try std.testing.expectEqual(.dirt, world.physicalBlock(other).?);
    try std.testing.expectEqual(@as(u64, 123), world.getChunk(coords).?.metadata.timed.events.items[0].due_tick);

    world.setBlockUnchecked(face, .none);
    world.pending_operations.items[0].request_id = 40;
    game.block_interaction.inventory = .crushed_stone;
    game.block_interaction.pending = .{ .request_id = 40 };
    var history: @import("cell_changes.zig").History = .{};
    history.record(owned[0].index);
    const remove = [_]extraction_stream.Change{.{ .index = owned[0].index, .value = null }};
    try fixture.apply(&.{.{
        .coords = coords,
        .subscription_id = 7,
        .chunk_revision = 6,
        .surface_revision = 6,
        .operation = .{ .request_id = 40, .status = .success, .player_inventory = .{ .player_id = game.player_id, .material = .crushed_stone } },
        .data = .acknowledgement,
        .extraction_zone = .{ .delta = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 5, .base_revision = 12, .revision = 13, .changes = try a.dupe(extraction_stream.Change, &remove) } },
        .zone_cell_changes = history,
    }});
    try std.testing.expectEqual(.crushed_stone, game.block_interaction.inventory.?);
    try std.testing.expectEqual(null, game.block_interaction.pending);
    try std.testing.expect(!try world.isBlockSolid(face));
    try std.testing.expect(!world.getChunk(coords).?.boundaries[@backingInt(Side.right)].contains(.right, face_local));
    try std.testing.expectEqualDeep(history, world.getChunk(coords).?.cell_changes);
    try std.testing.expectEqual(.extraction_zone_claim, world.previewOperation(.{ .block = face, .action = .{ .put = .water } }).failure.?.reason);
    game.rebuildDirtyChunks();
    for (fixture.upload(coords).chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items) |rendered| {
        try std.testing.expect(rendered.coords[0] != 31 or rendered.coords[1] != face_local[1] or rendered.coords[2] != face_local[2]);
    }

    // The aggregate revision may be newer than the paired raw terrain fence.
    history.record(owned[1].index);
    const grow = [_]extraction_stream.Change{.{ .index = owned[1].index, .value = .{ .material = .grass, .constructed = true } }};
    try fixture.apply(&.{.{
        .coords = coords,
        .subscription_id = 7,
        .chunk_revision = 8,
        .surface_revision = 8,
        .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 23, 10, 5 }, 7) } },
        .extraction_zone = .{ .delta = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 7, .base_revision = 13, .revision = 14, .changes = try a.dupe(extraction_stream.Change, &grow) } },
        .zone_cell_changes = history,
    }});
    try std.testing.expectEqual(@as(u64, 7), world.extraction_sources.getPtr(id).?.terrain_revision);
    try std.testing.expectEqual(@as(u64, 8), world.getChunk(coords).?.chunk_revision);
    try std.testing.expectEqualDeep(history, world.getChunk(coords).?.cell_changes);
    try std.testing.expectEqual(.grass, world.physicalBlock(other).?);
    try std.testing.expect(!try world.isBlockSolid(face));

    const missed = [_]extraction_stream.Change{.{ .index = owned[1].index, .value = null }};
    try fixture.apply(&.{.{
        .coords = coords,
        .subscription_id = 7,
        .chunk_revision = 10,
        .surface_revision = 10,
        .data = .acknowledgement,
        .extraction_zone = .{ .delta = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 7, .base_revision = 15, .revision = 16, .changes = try a.dupe(extraction_stream.Change, &missed) } },
    }});
    try std.testing.expectEqual(null, game.chunk_modes.get(id));
    try std.testing.expectError(error.ChunkNotReceived, world.isBlockSolid(other));

    // Resubscribe with a fresh token. A delayed old delta cannot revive the source.
    try fixture.subscribe(coords, 8, .blocks);
    try fixture.apply(&.{.{
        .coords = coords,
        .subscription_id = 8,
        .chunk_revision = 11,
        .surface_revision = 11,
        .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 24, 10, 5 }, 11) } },
        .extraction_zone = .{ .snapshot = .{ .chunk_id = id, .subscription_id = 8, .terrain_revision = 11, .revision = 16, .claims = try a.dupe(extraction_stream.Record, &.{claim}), .cells = try a.dupe(extraction_stream.Cell, owned[1..]) } },
    }});
    try fixture.apply(&.{.{
        .coords = coords,
        .subscription_id = 7,
        .chunk_revision = 12,
        .surface_revision = 12,
        .data = .acknowledgement,
        .extraction_zone = .{ .delta = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 7, .base_revision = 16, .revision = 17, .changes = try a.dupe(extraction_stream.Change, &missed) } },
    }});
    try std.testing.expectEqual(.dirt, world.physicalBlock(other).?);
    try std.testing.expect(!try world.isBlockSolid(face));
    try std.testing.expectEqual(@as(?u64, 8), game.block_snapshot_tokens.get(id));

    const resurrect = [_]extraction_stream.Change{.{ .index = owned[0].index, .value = owned[0].value }};
    try fixture.apply(&.{.{
        .coords = coords,
        .subscription_id = 8,
        .chunk_revision = 12,
        .data = .acknowledgement,
        .extraction_zone = .{ .delta = .{ .chunk_id = id, .subscription_id = 8, .terrain_revision = 11, .base_revision = 16, .revision = 17, .changes = try a.dupe(extraction_stream.Change, &resurrect) } },
    }});
    try std.testing.expectEqual(null, game.chunk_modes.get(id));
    try std.testing.expectEqual(.none, world.getChunk(coords).?.content.getBlock(face_local));

    try fixture.subscribe(coords, 9, .surface);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 9, .chunk_revision = 11, .surface_revision = 11, .data = .{ .surface = .{} } }});
    try std.testing.expect(!world.hasChunk(coords));
    try std.testing.expect(!world.extraction_sources.contains(id));
    try std.testing.expect(!world.extraction_claims.contains(id));
    try std.testing.expectError(error.ChunkNotReceived, world.isBlockSolid(other));

    try fixture.subscribe(coords, 10, .blocks);
    try fixture.apply(&.{.{
        .coords = coords,
        .subscription_id = 10,
        .chunk_revision = 12,
        .data = .acknowledgement,
        .extraction_zone = .{ .delta = .{ .chunk_id = id, .subscription_id = 10, .terrain_revision = 11, .base_revision = 16, .revision = 17, .changes = try a.dupe(extraction_stream.Change, &missed) } },
    }});
    try std.testing.expectEqual(null, game.chunk_modes.get(id));
    try std.testing.expect(!world.hasChunk(coords));
}

test "near extraction service handoff and delta reach the normal Game subscription" {
    const a = std.testing.allocator;
    const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_client = try service.createClient();
    const editor = try service.createClient();
    const block: [3]u32 = .{ 40, 40, test_layout.size_in_blocks[2] / 2 - consts.CHUNK_SIZE / 2 - 1 };
    const coords, const local = world_module.splitBlockCoords(block);
    const id = game.layout().encodeChunkCoords(coords);
    game.requestChunkMode(coords, .blocks);
    for (0..5000) |_| {
        _ = game.receiveChunks();
        if (game.world.?.physicalBlock(block) != null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(.stone, game.world.?.physicalBlock(block) orelse return error.MissingInitialTerrain);

    _ = try editor.tryRegisterExtractionZone(.{ .bounds = .{ .min = block, .size = .{ 1, 1, 1 } } });
    for (0..5000) |_| {
        _ = game.receiveChunks();
        if (game.world.?.extraction_sources.contains(id)) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    const source_before = game.world.?.extraction_sources.getPtr(id) orelse return error.MissingZoneBaseline;
    const terrain_revision = source_before.terrain_revision;
    const zone_revision = source_before.revision;
    try std.testing.expect(try game.world.?.isBlockSolid(block));

    _ = try editor.trySubmitOperation(.{ .block = block, .action = .remove });
    for (0..5000) |_| {
        _ = game.receiveChunks();
        if (game.world.?.physicalBlock(block) == .none) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    const source_after = game.world.?.extraction_sources.getPtr(id) orelse return error.MissingZoneDelta;
    try std.testing.expectEqual(terrain_revision, source_after.terrain_revision);
    try std.testing.expect(source_after.revision > zone_revision);
    try std.testing.expect(!source_after.occupied.isSet(transformations.index(local)));
    try std.testing.expect(!try game.world.?.isBlockSolid(block));
}

test "block snapshots rebuild only the chunk and changed face neighbors" {
    const cases = [_]struct { local: [3]u5, uploads: usize }{
        .{ .local = .{ 16, 16, 16 }, .uploads = 1 },
        .{ .local = .{ 0, 16, 16 }, .uploads = 2 },
        .{ .local = .{ 31, 16, 16 }, .uploads = 2 },
        .{ .local = .{ 16, 0, 16 }, .uploads = 2 },
        .{ .local = .{ 16, 31, 16 }, .uploads = 2 },
        .{ .local = .{ 16, 16, 0 }, .uploads = 2 },
        .{ .local = .{ 16, 16, 31 }, .uploads = 2 },
        .{ .local = .{ 0, 0, 16 }, .uploads = 3 },
        .{ .local = .{ 31, 31, 31 }, .uploads = 4 },
    };
    for (cases) |case| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const coords = ChunkCoords{ 0, 1, 1 }; // Includes a neighbor across the x wrap.
        try fixture.subscribe(coords, 1, .blocks);
        const initial = singleTestBlock(.{ 8, 8, 8 }, 0);
        defer initial.deinit(std.testing.allocator);
        try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .data = .{ .blocks = .{ .chunk = initial.clone(std.testing.allocator) } } }});
        for (std.enums.values(Side)) |side| {
            const neighbor = world_module.adjacentChunk(&test_layout, coords, side).?;
            try fixture.subscribe(neighbor, 2, .blocks);
            try fixture.apply(&.{.{ .coords = neighbor, .subscription_id = 2, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 8, 8, 8 }, 0) } } }});
        }
        fixture.game.rebuildDirtyChunks();
        fixture.grid.clearChunks();

        for (0..4) |step| {
            var snapshot = initial.clone(std.testing.allocator);
            if (step % 2 == 0) _ = snapshot.apply(std.testing.allocator, case.local, .{ .put = .dirt });
            snapshot.chunk_revision = @intCast(step + 1);
            try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .chunk_revision = snapshot.chunk_revision, .data = .{ .blocks = .{ .chunk = snapshot } } }});
            try std.testing.expectEqual(case.uploads, fixture.game.dirty_chunk_ids.count());
            for (std.enums.values(Side)) |side| {
                const i = @backingInt(side);
                const neighbor = world_module.adjacentChunk(&test_layout, coords, side).?;
                const touches = case.local[i / 2] == (if (i % 2 == 0) @as(u5, 0) else consts.CHUNK_SIZE - 1);
                try std.testing.expectEqual(touches, fixture.game.dirty_chunk_ids.contains(test_layout.encodeChunkCoords(neighbor)));
            }
            fixture.game.rebuildDirtyChunks();
            try std.testing.expectEqual(case.uploads, fixture.grid.chunks_to_upload.items.len);
            fixture.grid.clearChunks();
        }
    }
}

test "simulation terrain edits queue one GPU chunk per put and remove" {
    const allocator = std.testing.allocator;
    const generator = world_generator.WorldGenerator{ .terrain = .{ .seed = 12345 } };
    var prepared = try generator.prepare(allocator, &test_layout);
    defer prepared.deinit(allocator);
    const origin = test_layout.origin_chunk;
    const column = world_generator.ColumnGenerator.init(&prepared, .{ origin[0], origin[1] });
    var surface_z: u32 = 0;
    for (0..@as(usize, @intCast(test_layout.size_in_chunks[2]))) |chunk_z| {
        const chunk = column.generateChunk(allocator, @intCast(chunk_z));
        defer chunk.deinit(allocator);
        for (0..consts.CHUNK_SIZE) |z| {
            if (chunk.content.getBlock(.{ 16, 16, @intCast(z) }) != .none)
                surface_z = @intCast(chunk_z * consts.CHUNK_SIZE + z + 1);
        }
    }
    const block = [3]u32{ @as(u32, @intCast(origin[0])) * consts.CHUNK_SIZE + 16, @as(u32, @intCast(origin[1])) * consts.CHUNK_SIZE + 16, surface_z };
    const coords, const local = world_module.splitBlockCoords(block);
    try std.testing.expectEqual([3]u32{ 8208, 4112, 106 }, block);
    try std.testing.expectEqual([3]u5{ 16, 16, 10 }, local);
    for (local) |axis| try std.testing.expect(axis > 0 and axis < consts.CHUNK_SIZE - 1);

    const service = try WorldDataService.create(std.testing.io, allocator, &test_layout, generator);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.world_client = try service.createClient();
    const worker = try service.createClient();
    const body: terrain_collision.Body = .{};
    const spawn = try fixture.game.world_client.?.findStandingSpace(.{
        .preferred_xy = .{ -2.06, -2.96 },
        .clearance_size = .{ 2, 2, 3 },
        .support_size = .{ 2 * body.half_width, 2 * body.half_width },
        .search_radius = 8,
    });
    const camera_chunk = test_layout.getChunkCoords(spawn + Position{ 0, 0, body.eye_height });
    try std.testing.expectEqual(ChunkCoords{ 255, 127, 3 }, camera_chunk);
    // Subscribe to the same 3x3x3 block core as the game's initial player camera.
    for (0..3) |dy| {
        for (0..3) |dx| {
            const x = camera_chunk[0] + @as(i32, @intCast(dx)) - 1;
            const y = camera_chunk[1] + @as(i32, @intCast(dy)) - 1;
            const token = fixture.game.world_client.?.requestChunks(.{ x, y }, camera_chunk[2] - 1, camera_chunk[2] + 2);
            for (0..3) |dz| try fixture.subscribe(.{ x, y, camera_chunk[2] + @as(i32, @intCast(dz)) - 1 }, token, .blocks);
        }
    }
    while (!fixture.settled()) {
        try fixture.waitAndApplyPackages();
    }
    fixture.game.rebuildDirtyChunks();
    fixture.grid.clearChunks();

    for (0..4) |step| {
        _ = worker.submitOperation(.{ .block = block, .action = if (step % 2 == 0) .{ .put = .dirt } else .remove });
        const expected: voxel_chunk_module.BlockType = if (step % 2 == 0) .dirt else .none;
        // A time/task-only package may arrive before the requested edit.
        // Wait for this terrain result before asserting its GPU upload.
        const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 5 * std.time.ns_per_s;
        while (fixture.game.world.?.getChunk(coords).?.content.getBlock(local) != expected) {
            if (std.Io.Clock.awake.now(std.testing.io).nanoseconds >= deadline) return error.TestTerrainResultTimeout;
            try fixture.waitAndApplyPackages();
        }
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);
        try std.testing.expectEqual(coords, fixture.grid.chunks_to_upload.items[0].chunk_coords);
        try std.testing.expectEqual(expected, fixture.game.world.?.getChunk(coords).?.content.getBlock(local));
        fixture.grid.clearChunks();
    }
}

test "material-only boundary snapshots leave neighboring geometry unchanged" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 1, 1, 1 };
    const neighbor = ChunkCoords{ 2, 1, 1 };
    const neighbor_id = test_layout.encodeChunkCoords(neighbor);
    const local = [3]u5{ 31, 8, 8 };
    try fixture.subscribe(coords, 1, .blocks);
    try fixture.subscribe(neighbor, 2, .blocks);
    try fixture.apply(&.{
        .{ .coords = coords, .subscription_id = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(local, 0) } } },
        .{ .coords = neighbor, .subscription_id = 2, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 0, 8, 8 }, 0) } } },
    });
    fixture.game.rebuildDirtyChunks();
    const neighbor_faces = fixture.upload(neighbor).chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.bottom)].items.ptr;
    var snapshot = singleTestBlock(local, 1);
    snapshot.changeType(local, .grass);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .chunk_revision = 1, .data = .{ .blocks = .{ .chunk = snapshot } } }});
    try std.testing.expectEqual(1, fixture.game.dirty_chunk_ids.count());
    try std.testing.expect(!fixture.game.dirty_chunk_ids.contains(neighbor_id));
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(neighbor_faces, fixture.upload(neighbor).chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.bottom)].items.ptr);
    try std.testing.expectEqual(voxel_chunk_module.RenderMaterial.grass, fixture.upload(coords).chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.bottom)].items[0].block_type);
}

test "snapshot boundary invalidation follows optimistic replay and failed edit rollback" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 1, 1, 1 };
    const neighbor = ChunkCoords{ 2, 1, 1 };
    const neighbor_id = test_layout.encodeChunkCoords(neighbor);
    const local = [3]u5{ 31, 8, 8 };
    const block = [3]u32{ 63, 40, 40 };
    try fixture.subscribe(coords, 1, .blocks);
    try fixture.subscribe(neighbor, 2, .blocks);
    try fixture.apply(&.{
        .{ .coords = coords, .subscription_id = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(local, 0) } } },
        .{ .coords = neighbor, .subscription_id = 2, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 0, 8, 8 }, 0) } } },
    });
    fixture.game.rebuildDirtyChunks();
    fixture.game.world.?.setBlockUnchecked(block, .none);
    fixture.game.world.?.pending_operations.items[0].request_id = 7;
    fixture.game.markChunksAroundBlockDirty(block);
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.upload(neighbor).chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.left)].items.len);

    // An older authority snapshot still contains the block; pending removal is replayed.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(local, 0) } } }});
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, fixture.game.world.?.getChunk(coords).?.content.getBlock(local));
    try std.testing.expect(!fixture.game.dirty_chunk_ids.contains(neighbor_id));
    fixture.game.rebuildDirtyChunks();

    // A failed acknowledgment retires the removal and restores boundary occupancy.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .operation = .{ .request_id = 7, .status = .constraint_violation }, .data = .{ .blocks = .{ .chunk = singleTestBlock(local, 0) } } }});
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
    try std.testing.expect(fixture.game.dirty_chunk_ids.contains(neighbor_id));
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(0, fixture.upload(neighbor).chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.left)].items.len);
}

test "canceled demotion and re-promotion reload neighboring surface dependencies" {
    for ([_]bool{ false, true }) |boundaries_first| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const coords = ChunkCoords{ 1, 1, 1 };
        const neighbor = ChunkCoords{ 2, 1, 1 };
        const i = @backingInt(Side.right);
        var solid_masks: world_engine.BoundaryMasks = @splat(.{});
        solid_masks[i].set(.right, .{ 31, 8, 8 }, true);
        try fixture.subscribe(coords, 1, .blocks);
        try fixture.subscribe(neighbor, 2, .blocks);
        try fixture.apply(&.{
            .{ .coords = coords, .subscription_id = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 31, 8, 8 }, 0), .neighbors = solid_masks } } },
            .{ .coords = neighbor, .subscription_id = 2, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 0, 8, 8 }, 0) } } },
        });
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(0, fixture.upload(coords).chunk_surface_data.blocks_grouped_by_side[i].items.len);

        // Reject a remote removal on B's obsolete block subscription, retaining its blocks.
        try fixture.subscribe(neighbor, 3, .surface);
        try fixture.apply(&.{
            .{ .coords = neighbor, .subscription_id = 2, .chunk_revision = 1, .surface_revision = 1, .data = .{ .blocks = .{ .chunk = WorldChunk.initEmpty() } } },
            .{ .coords = coords, .subscription_id = 1, .surface_revision = 1, .data = .{ .boundaries = @splat(.{}) } },
        });
        try std.testing.expectEqual(voxel_chunk_module.BlockType.stone, fixture.game.world.?.getChunk(neighbor).?.content.getBlock(.{ 0, 8, 8 }));
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(1, fixture.upload(coords).chunk_surface_data.blocks_grouped_by_side[i].items.len);

        // Restore B at the authority, then promote before the demotion surface arrives.
        try fixture.subscribe(neighbor, 4, .blocks);
        const snapshot: ChunkResponse = .{ .coords = neighbor, .subscription_id = 4, .chunk_revision = 2, .surface_revision = 2, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 0, 8, 8 }, 2) } } };
        const boundaries: ChunkResponse = .{ .coords = coords, .subscription_id = 1, .surface_revision = 2, .data = .{ .boundaries = solid_masks } };
        try fixture.apply(if (boundaries_first) &.{ boundaries, snapshot } else &.{ snapshot, boundaries });
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(0, fixture.upload(coords).chunk_surface_data.blocks_grouped_by_side[i].items.len);
        // A late demotion surface cannot remove the restored local dependency.
        try fixture.apply(&.{.{ .coords = neighbor, .subscription_id = 3, .chunk_revision = 1, .surface_revision = 1, .data = .{ .surface = .{} } }});
        try std.testing.expect(fixture.game.world.?.hasChunk(neighbor));
    }
}

test "promotion reuses matching authoritative surface but rejects a neighbor-only revision change" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 1, 1, 1 };
    const id = test_layout.encodeChunkCoords(coords);
    const chunk = singleTestBlock(.{ 31, 8, 8 }, 12);
    defer chunk.deinit(std.testing.allocator);
    try fixture.subscribe(coords, 1, .surface);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .chunk_revision = 12, .surface_revision = 20, .data = .{ .surface = world_engine.extractChunkSurfaceData(std.testing.allocator, chunk.content, @splat(.{})) } }});
    try std.testing.expect(!fixture.game.world.?.hasChunk(coords));
    const original_faces = fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[0].items.ptr;
    try fixture.subscribe(coords, 2, .blocks);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .chunk_revision = 12, .surface_revision = 20, .data = .{ .blocks = .{ .chunk = chunk.clone(std.testing.allocator) } } }});
    fixture.game.rebuildDirtyChunks();
    try std.testing.expect(fixture.game.world.?.hasChunk(coords));
    try std.testing.expect(fixture.game.surface_versions.contains(id));
    try std.testing.expectEqual(original_faces, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[0].items.ptr);

    try fixture.game.world.?.insertChunk(.{ 2, 1, 1 }, singleTestBlock(.{ 0, 8, 8 }, 1));
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .chunk_revision = 12, .surface_revision = 21, .data = .{ .blocks = .{ .chunk = chunk.clone(std.testing.allocator) } } }});
    try std.testing.expect(fixture.game.dirty_chunk_ids.contains(id));
    fixture.game.rebuildDirtyChunks();
    try std.testing.expect(!fixture.game.surface_versions.contains(id));
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);
    try std.testing.expectEqual(0, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
}

test "pending neighboring edit prevents canonical surface reuse and mode tokens reject late payloads" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 1, 1, 1 };
    const neighbor = ChunkCoords{ 2, 1, 1 };
    const chunk = singleTestBlock(.{ 31, 8, 8 }, 1);
    defer chunk.deinit(std.testing.allocator);
    try fixture.game.world.?.insertChunk(neighbor, singleTestBlock(.{ 0, 8, 8 }, 1));
    try fixture.subscribe(coords, 1, .surface);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .chunk_revision = 1, .surface_revision = 4, .data = .{ .surface = world_engine.extractChunkSurfaceData(std.testing.allocator, chunk.content, fixture.game.surfaceNeighbors(coords)) } }});
    fixture.game.world.?.setBlockUnchecked(.{ 2 * consts.CHUNK_SIZE, consts.CHUNK_SIZE + 8, consts.CHUNK_SIZE + 8 }, .none);
    try fixture.subscribe(coords, 2, .blocks);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .chunk_revision = 1, .surface_revision = 4, .data = .{ .blocks = .{ .chunk = chunk.clone(std.testing.allocator) } } }});
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
    // Even a numerically newer surface cannot cross an obsolete subscription generation.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .chunk_revision = 100, .surface_revision = 100, .data = .{ .surface = .{} } }});
    try std.testing.expect(fixture.game.world.?.hasChunk(coords));
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);
    try std.testing.expect(!fixture.game.surface_versions.contains(test_layout.encodeChunkCoords(coords)));
}

test "outward faces follow remote masks while local optimistic neighbors take precedence" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 2, 1, 1 };
    fixture.game.last_camera_chunk_coords = .{ 1, 1, 1 };
    var masks: world_engine.BoundaryMasks = @splat(.{});
    masks[@backingInt(Side.right)] = .{ .rows = @splat(std.math.maxInt(u32)) };
    try fixture.subscribe(coords, 1, .blocks);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 31, 8, 8 }, 0), .neighbors = masks } } }});
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(0, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
    // A neighbor-only update exposes this outward face without loading distant blocks.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 1, .data = .{ .boundaries = @splat(.{}) } }});
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
    try std.testing.expect(!fixture.game.world.?.hasChunk(.{ 3, 1, 1 }));
    try fixture.game.world.?.insertChunk(.{ 3, 1, 1 }, singleTestBlock(.{ 0, 8, 8 }, 0));
    fixture.game.markChunkAndNeighborsDirty(.{ 3, 1, 1 });
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(0, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
    const edited = [3]u32{ 3 * consts.CHUNK_SIZE, consts.CHUNK_SIZE + 8, consts.CHUNK_SIZE + 8 };
    fixture.game.world.?.setBlockUnchecked(edited, .none);
    fixture.game.markChunksAroundBlockDirty(edited);
    // The authoritative fallback still contains the block we just removed optimistically.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 2, .data = .{ .boundaries = masks } }});
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
}

test "mixed packages retire all commands and produce one final optimistic surface" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 1, 1, 1 };
    const block = [3]u32{ consts.CHUNK_SIZE + 8, consts.CHUNK_SIZE + 8, consts.CHUNK_SIZE + 8 };
    try fixture.subscribe(coords, 1, .blocks);
    try fixture.game.world.?.insertChunk(coords, singleTestBlock(.{ 8, 8, 8 }, 0));
    fixture.game.loadChunkIfNeeded(1, 1, 1);
    fixture.game.world.?.setBlockUnchecked(block, .none);
    fixture.game.world.?.setBlockUnchecked(block, .sand);
    fixture.game.world.?.pending_operations.items[0].request_id = 10;
    fixture.game.world.?.pending_operations.items[1].request_id = 11;
    var removed = WorldChunk.initEmpty();
    removed.chunk_revision = 1;
    try fixture.apply(&.{
        .{ .coords = coords, .subscription_id = 1, .operation = .{ .request_id = 10, .status = .success }, .chunk_revision = 1, .surface_revision = 1, .data = .{ .blocks = .{ .chunk = removed } } },
        .{ .coords = coords, .subscription_id = 1, .operation = .{ .request_id = 11, .status = .already_exists }, .chunk_revision = 2, .surface_revision = 2, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 8, 8, 8 }, 2) } } },
    });
    try std.testing.expectEqual(0, fixture.game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(0, fixture.grid.chunks_to_upload.items.len);
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);
    for (fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side) |side| try std.testing.expectEqual(voxel_chunk_module.RenderMaterial.stone, side.items[0].block_type);
}

test "streaming holds 27 block chunks, pins edits across movement, and completes surface handoffs" {
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.world_client = try service.createClient();
    fixture.game.updateChunksAroundCamera(false);
    try fixture.drainUntilSettled();
    try std.testing.expectEqual(343, fixture.game.chunk_subscriptions.count());
    try std.testing.expectEqual(27, fixture.game.world.?.chunks.count());
    const origin = test_layout.origin_chunk;
    const block = [3]u32{ origin[0] * consts.CHUNK_SIZE, origin[1] * consts.CHUNK_SIZE + 8, origin[2] * consts.CHUNK_SIZE + 8 };
    fixture.game.world.?.setBlockUnchecked(block, .snow);
    fixture.game.markChunksAroundBlockDirty(block);
    fixture.game.flushBlockOperations();
    fixture.camera.position[0] = 64;
    fixture.game.updateChunksAroundCamera(false);
    try std.testing.expectEqual(2, fixture.game.pinned_chunks.count());
    try std.testing.expectEqual(world_data_service.Representation.blocks, fixture.game.chunk_modes.get(test_layout.encodeChunkCoords(origin)).?);
    try fixture.drainUntilSettled();
    try std.testing.expectEqual(27, fixture.game.world.?.chunks.count());
    try std.testing.expectEqual(343, fixture.game.chunk_subscriptions.count());
    try std.testing.expectEqual(0, fixture.game.pinned_chunks.count());
    try std.testing.expect(!fixture.game.world.?.hasChunk(origin));
    try std.testing.expect(fixture.game.surface_versions.contains(test_layout.encodeChunkCoords(origin)));
    try std.testing.expect(fixture.grid.hasUploadCapacity());

    // Reverse while surface and block requests are still in flight; obsolete tokens must drain.
    fixture.camera.position[0] = 96;
    fixture.game.updateChunksAroundCamera(false);
    fixture.camera.position[0] = 0;
    fixture.game.updateChunksAroundCamera(false);
    try fixture.drainUntilSettled();
    try std.testing.expectEqual(27, fixture.game.world.?.chunks.count());
    try std.testing.expect(try fixture.game.world.?.isBlockSolid(block));
}

test "camera tools place on the hit face and enforce four-metre cube reach" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.selected_material = .sand;
    fixture.camera.updatePosition(.{ 0.5, 0, 0.5 });
    const origin = test_layout.origin_chunk;
    try fixture.game.world.?.insertChunk(origin, WorldChunk.initEmpty());
    const target: [3]u32 = .{
        @intCast(origin[0] * consts.CHUNK_SIZE),
        @intCast(origin[1] * consts.CHUNK_SIZE + 4),
        @intCast(origin[2] * consts.CHUNK_SIZE),
    };
    const placement: [3]u32 = .{ target[0], target[1] - 1, target[2] };
    fixture.game.world.?.setBlockUnchecked(target, .stone);
    try fixture.supportSandPlacement(placement);
    fixture.game.world.?.pending_operations.clearRetainingCapacity();
    fixture.game.editBlockInView(.{ .place = fixture.game.selected_material });
    try std.testing.expect(try fixture.game.world.?.isBlockSolid(placement));
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, fixture.game.world.?.pending_operations.items[0].operation.action.put);
    fixture.game.editBlockInView(.remove);
    try std.testing.expect(!try fixture.game.world.?.isBlockSolid(placement));
    try std.testing.expect(try fixture.game.world.?.isBlockSolid(target));
    try std.testing.expectEqual(2, fixture.game.world.?.pending_operations.items.len);
    fixture.camera.updatePosition(.{ 0.5, -1.01, 0.5 });
    // Load the camera's chunk so failure is caused by reach rather than missing data.
    try fixture.game.world.?.insertChunk(origin - ChunkCoords{ 0, 1, 0 }, WorldChunk.initEmpty());
    fixture.game.editBlockInView(.{ .place = fixture.game.selected_material });
    fixture.game.editBlockInView(.remove);
    try std.testing.expectEqual(2, fixture.game.world.?.pending_operations.items.len);
    fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
    fixture.game.editBlockInView(.remove);
    try std.testing.expect(!try fixture.game.world.?.isBlockSolid(target));
    try std.testing.expectEqual(3, fixture.game.world.?.pending_operations.items.len);
    fixture.game.editBlockInView(.{ .place = fixture.game.selected_material });
    try std.testing.expectEqual(3, fixture.game.world.?.pending_operations.items.len);
}

test "demotion retains complete local geometry and masks until the service surface arrives" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 2, 2, 2 };
    fixture.game.last_camera_chunk_coords = .{ 3, 2, 2 };
    try fixture.game.world.?.insertChunk(coords, singleTestBlock(.{ 0, 8, 8 }, 0));
    fixture.game.loadChunkIfNeeded(2, 2, 2);
    fixture.game.installBoundaries(coords, @splat(.{}), 0);
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.left)].items.len);
    const original_faces = fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[0].items.ptr;
    fixture.game.last_camera_chunk_coords = .{ 0, 2, 2 };
    try fixture.subscribe(coords, 2, .surface);
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(original_faces, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[0].items.ptr);
    try std.testing.expect(fixture.game.boundary_snapshots.contains(test_layout.encodeChunkCoords(coords)));
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.left)].items.len);
    try std.testing.expect(fixture.game.world.?.hasChunk(coords));
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .data = .{ .surface = .{} } }});
    try std.testing.expect(!fixture.game.world.?.hasChunk(coords));
    try std.testing.expect(!fixture.game.boundary_snapshots.contains(test_layout.encodeChunkCoords(coords)));
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);
    for (fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side) |side| try std.testing.expectEqual(0, side.items.len);
}

test "unreachable status queues empty demotion replacement and cannot hide a later reveal" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 2, 2, 2 };
    const id = test_layout.encodeChunkCoords(coords);
    const chunk = singleTestBlock(.{ 8, 8, 8 }, 0);
    defer chunk.deinit(std.testing.allocator);
    try fixture.game.world.?.insertChunk(coords, chunk.clone(std.testing.allocator));
    fixture.game.loadChunkIfNeeded(2, 2, 2);
    fixture.game.rebuildDirtyChunks();
    try fixture.subscribe(coords, 2, .surface);
    fixture.game.markChunkDirtyIfLoaded(coords);
    // A late reply from a previous subscription must preserve the retained display.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .data = .unreachable_chunk }});
    try std.testing.expect(fixture.game.world.?.hasChunk(coords));
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);

    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .chunk_revision = 0, .surface_revision = 4, .data = .unreachable_chunk }});
    try std.testing.expect(!fixture.game.world.?.hasChunk(coords));
    try std.testing.expect(fixture.game.loaded_chunk_ids.contains(id));
    try std.testing.expect(!fixture.game.dirty_chunk_ids.contains(id));
    try std.testing.expectEqual(2, fixture.game.chunk_subscriptions.get(id).?);
    try std.testing.expectEqual(0, fixture.game.surface_versions.get(id).?.chunk_revision);
    try std.testing.expectEqual(4, fixture.game.surface_versions.get(id).?.surface_revision);
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);
    for (fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side) |side| try std.testing.expectEqual(@as(usize, 0), side.items.len);

    // The same subscription resumes surface delivery when its enclosure is opened.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .chunk_revision = 1, .surface_revision = 5, .data = .{ .surface = world_engine.extractChunkSurfaceData(std.testing.allocator, chunk.content, @splat(.{})) } }});
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .chunk_revision = 0, .surface_revision = 4, .data = .unreachable_chunk }});
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items.len);
    try std.testing.expectEqual(5, fixture.game.surface_versions.get(id).?.surface_revision);
    for (fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side) |side| try std.testing.expectEqual(1, side.items.len);
}

test "GPU preflight reduces subscriptions to 5x5x5 without writing a partial upload" {
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.world_client = try service.createClient();
    // Occupy every allocator span. The undefined graphics device must never be accessed.
    for (0..64) |_| _ = try fixture.grid.gpu_block_buffer_manager.occupyBlock(.{ .size_exponent = 6 });
    var surface: voxel_chunk_module.ChunkSurfaceData = .{};
    try surface.blocks_grouped_by_side[0].append(std.testing.allocator, .{ .coords = .{ 8, 8, 8 }, .block_type = .stone });
    fixture.grid.appendChunk(.{ .chunk_coords = .{ 0, 0, 0 }, .chunk_surface_data = surface });
    fixture.game.updateWorld();
    try std.testing.expectEqual(2, fixture.game.render_radius);
    try std.testing.expectEqual(125, fixture.game.chunk_subscriptions.count());
    try std.testing.expect(fixture.game.gpu_capacity_warning);
    try std.testing.expect(fixture.grid.chunks_to_upload.items.len > 0);
}

test "movement retains certified surfaces and remote boundary changes invalidate them without movement" {
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    fixture.game.world_client = try service.createClient();
    const origin = test_layout.origin_chunk;
    const coords = ChunkCoords{ origin[0] + 1, origin[1], origin[2] };
    const id = test_layout.encodeChunkCoords(coords);
    const chunk = singleTestBlock(.{ 31, 8, 8 }, 1);
    defer chunk.deinit(std.testing.allocator);
    var neighbors: world_engine.BoundaryMasks = @splat(.{});
    neighbors[@backingInt(Side.right)] = .{ .rows = @splat(std.math.maxInt(u32)) };
    try fixture.subscribe(coords, 1, .surface);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .chunk_revision = 1, .surface_revision = 1, .data = .{ .surface = world_engine.extractChunkSurfaceData(std.testing.allocator, chunk.content, neighbors) } }});
    try fixture.subscribe(coords, 2, .blocks);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .chunk_revision = 1, .surface_revision = 1, .data = .{ .blocks = .{ .chunk = chunk.clone(std.testing.allocator), .neighbors = neighbors } } }});
    try std.testing.expect(!fixture.game.dirty_chunk_ids.contains(id));
    fixture.game.last_camera_chunk_coords = origin;
    fixture.camera.position[0] = 32;
    fixture.game.updateChunksAroundCamera(false);
    try std.testing.expect(!fixture.game.dirty_chunk_ids.contains(id));
    try std.testing.expect(fixture.game.surface_versions.contains(id));
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .surface_revision = 2, .data = .{ .boundaries = @splat(.{}) } }});
    try std.testing.expect(fixture.game.dirty_chunk_ids.contains(id));
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
}

test "composed service boundary updates retain edited terrain and wait for new geometry" {
    const a = std.testing.allocator;
    const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const coords: ChunkCoords = .{ 2, 2, 3 };
    const id = test_layout.encodeChunkCoords(coords);
    const editor = try service.createClient();
    const edited = try StreamingTest.serviceOperation(editor, .{
        .block = .{ 2 * consts.CHUNK_SIZE + 8, 2 * consts.CHUNK_SIZE + 8, 3 * consts.CHUNK_SIZE + 8 },
        .action = .remove,
    });
    try std.testing.expectEqual(world_module.OperationStatus.success, edited.status);
    game.world_client = try service.createClient();
    const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
    try fixture.subscribe(coords, token, .blocks);
    try fixture.waitAndApplyPackages();
    const previous = game.construction_cache.geometryStamp(id).?;
    try std.testing.expectEqual(@as(u64, 1), previous.chunk_revision);
    try std.testing.expectEqual(@as(u64, 1), previous.surface_revision);
    try std.testing.expect(game.construction_cache.geometryInstalled(id, previous));
    try fixture.grid.chunks.append(a, .{ .chunk_origin = coords, .geometry_stamp = previous });
    game.rebuildDirtyChunks();
    const previous_right_faces = fixture.upload(coords).chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len;
    fixture.grid.cancelPendingChunkLayer(coords, .terrain);

    const neighbor_edit = try StreamingTest.serviceOperation(editor, .{
        .block = .{ 3 * consts.CHUNK_SIZE, 2 * consts.CHUNK_SIZE + 8, 3 * consts.CHUNK_SIZE + 8 },
        .action = .remove,
    });
    try std.testing.expectEqual(world_module.OperationStatus.success, neighbor_edit.status);
    try std.testing.expect(try game.world_client.?.waitPackages(&game.chunk_packages));
    try std.testing.expectEqual(@as(usize, 1), game.chunk_packages.items.len);
    const package = &game.chunk_packages.items[0];
    try std.testing.expectEqual(@as(usize, 1), package.responses.items.len);
    const response = package.responses.items[0];
    try std.testing.expect(response.data == .boundaries);
    try std.testing.expect(response.composition != null);
    try std.testing.expectEqual(@as(usize, 0), response.composition.?.sites.len);
    const terrain_revision = response.chunk_revision;
    try std.testing.expect(game.applyPackage(package));
    package.responses.deinit(a);
    game.chunk_packages.clearRetainingCapacity();

    try std.testing.expectEqual(@as(u64, 2), game.boundary_snapshots.get(id).?.surface_revision);
    try std.testing.expectEqual(previous.chunk_revision, terrain_revision);
    try std.testing.expectEqual(previous.chunk_revision, game.world.?.getChunk(coords).?.chunk_revision);
    try std.testing.expect(!game.boundary_snapshots.get(id).?.masks[@backingInt(Side.right)].contains(.right, .{ 31, 8, 8 }));
    const current = game.construction_cache.geometryStamp(id).?;
    try std.testing.expectEqual(previous.chunk_revision, current.chunk_revision);
    try std.testing.expectEqual(@as(u64, 2), current.surface_revision);
    // New planes update data immediately, but cannot certify the resident surface.
    try std.testing.expectEqual(previous, fixture.grid.installedGeometry(coords, .terrain).?);
    try std.testing.expect(!game.construction_cache.geometryInstalled(id, previous));
    try std.testing.expect(game.dirty_chunk_ids.contains(id));
    game.rebuildDirtyChunks();
    try std.testing.expectEqual(current, fixture.upload(coords).geometry_stamp);
    try std.testing.expectEqual(previous_right_faces + 1, fixture.upload(coords).chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
}

test "newer boundary inputs prevent promotion reuse in either package order and reject stale planes" {
    for ([_]bool{ false, true }) |boundaries_first| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const coords = ChunkCoords{ 1, 1, 1 };
        const id = test_layout.encodeChunkCoords(coords);
        const chunk = singleTestBlock(.{ 31, 8, 8 }, 1);
        defer chunk.deinit(std.testing.allocator);
        try fixture.subscribe(coords, 1, .surface);
        try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .chunk_revision = 1, .surface_revision = 8, .data = .{ .surface = world_engine.extractChunkSurfaceData(std.testing.allocator, chunk.content, @splat(.{})) } }});
        try fixture.subscribe(coords, 2, .blocks);
        var masks: world_engine.BoundaryMasks = @splat(.{});
        masks[@backingInt(Side.right)].set(.right, .{ 31, 8, 8 }, true);
        const block_response: ChunkResponse = .{ .coords = coords, .subscription_id = 2, .chunk_revision = 1, .surface_revision = 8, .data = .{ .blocks = .{ .chunk = chunk.clone(std.testing.allocator), .neighbors = @splat(.{}) } } };
        const mask_response: ChunkResponse = .{ .coords = coords, .subscription_id = 2, .surface_revision = 9, .data = .{ .boundaries = masks } };
        try fixture.apply(if (boundaries_first) &.{ mask_response, block_response } else &.{ block_response, mask_response });
        try std.testing.expectEqual(9, fixture.game.boundary_snapshots.get(id).?.surface_revision);
        try std.testing.expect(fixture.game.dirty_chunk_ids.contains(id));
        // Applying a package never uploads intermediate local geometry.
        try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(0, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
        try fixture.apply(&.{
            .{ .coords = coords, .subscription_id = 2, .surface_revision = 8, .data = .{ .boundaries = @splat(.{}) } },
            .{ .coords = coords, .subscription_id = 1, .surface_revision = 100, .data = .{ .boundaries = @splat(.{}) } },
        });
        try std.testing.expectEqual(9, fixture.game.boundary_snapshots.get(id).?.surface_revision);
        try std.testing.expect(!fixture.game.dirty_chunk_ids.contains(id));
    }
}

test "fresh remote masks override unsubscribed blocks retained during neighbor demotion" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 1, 1, 1 };
    const neighbor = ChunkCoords{ 2, 1, 1 };
    try fixture.subscribe(coords, 1, .blocks);
    try fixture.subscribe(neighbor, 2, .blocks);
    try fixture.game.world.?.insertChunk(coords, singleTestBlock(.{ 31, 8, 8 }, 0));
    try fixture.game.world.?.insertChunk(neighbor, singleTestBlock(.{ 0, 8, 8 }, 0));
    fixture.game.loadChunkIfNeeded(1, 1, 1);
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(0, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
    try fixture.subscribe(neighbor, 3, .surface);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 1, .data = .{ .boundaries = @splat(.{}) } }});
    fixture.game.rebuildDirtyChunks();
    try std.testing.expect(fixture.game.world.?.hasChunk(neighbor));
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[@backingInt(Side.right)].items.len);
}

test "boundary changes opposite air retain masks without rebuilding and affect later optimistic placement" {
    for (std.enums.values(Side)) |side| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const coords = ChunkCoords{ 2, 2, 2 };
        const id = test_layout.encodeChunkCoords(coords);
        const i = @backingInt(side);
        const axis = i / 2;
        var local = [3]u5{ 8, 11, 15 };
        local[axis] = if (i % 2 == 0) 0 else consts.CHUNK_SIZE - 1;
        var opposite_air = local;
        opposite_air[(axis + 1) % 3] = 18;
        var masks: world_engine.BoundaryMasks = @splat(.{});
        masks[i].set(side, opposite_air, true);
        try fixture.subscribe(coords, 1, .blocks);
        try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(local, 0), .neighbors = masks } } }});
        fixture.game.rebuildDirtyChunks();
        const original_faces = fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.ptr;
        try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.len);

        try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 2, .data = .{ .boundaries = @splat(.{}) } }});
        try std.testing.expect(!fixture.game.dirty_chunk_ids.contains(id));
        try std.testing.expectEqual(2, fixture.game.boundary_snapshots.get(id).?.surface_revision);
        try std.testing.expect(!fixture.game.boundary_snapshots.get(id).?.masks[i].contains(side, opposite_air));
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(original_faces, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.ptr);

        // This placement must use the updated plane even though no rebuild accompanied it.
        const block = [3]u32{
            @as(u32, @intCast(coords[0])) * consts.CHUNK_SIZE + opposite_air[0],
            @as(u32, @intCast(coords[1])) * consts.CHUNK_SIZE + opposite_air[1],
            @as(u32, @intCast(coords[2])) * consts.CHUNK_SIZE + opposite_air[2],
        };
        fixture.game.world.?.setBlockUnchecked(block, .sand);
        fixture.game.markChunksAroundBlockDirty(block);
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(2, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.len);

        masks[i].set(side, opposite_air, false);
        masks[i].set(side, local, true);
        try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 3, .data = .{ .boundaries = masks } }});
        try std.testing.expect(fixture.game.dirty_chunk_ids.contains(id));
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.len);
        try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 4, .data = .{ .boundaries = @splat(.{}) } }});
        try std.testing.expect(fixture.game.dirty_chunk_ids.contains(id));
        fixture.game.rebuildDirtyChunks();
        try std.testing.expectEqual(2, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.len);
    }
}

test "authoritative fallback changes do not rebuild faces supplied by an optimistic local neighbor" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const coords = ChunkCoords{ 1, 1, 1 };
    const neighbor = ChunkCoords{ 2, 1, 1 };
    const id = test_layout.encodeChunkCoords(coords);
    const i = @backingInt(Side.right);
    var masks: world_engine.BoundaryMasks = @splat(.{});
    masks[i].set(.right, .{ 31, 8, 8 }, true);
    try fixture.subscribe(coords, 1, .blocks);
    try fixture.subscribe(neighbor, 2, .blocks);
    try fixture.game.world.?.insertChunk(neighbor, singleTestBlock(.{ 0, 8, 8 }, 0));
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 31, 8, 8 }, 0), .neighbors = masks } } }});
    fixture.game.rebuildDirtyChunks();
    const edited = [3]u32{ 2 * consts.CHUNK_SIZE, consts.CHUNK_SIZE + 8, consts.CHUNK_SIZE + 8 };
    fixture.game.world.?.setBlockUnchecked(edited, .none);
    fixture.game.markChunksAroundBlockDirty(edited);
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(1, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.len);
    const original_faces = fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.ptr;
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .surface_revision = 2, .data = .{ .boundaries = @splat(.{}) } }});
    try std.testing.expect(!fixture.game.dirty_chunk_ids.contains(id));
    try std.testing.expect(!fixture.game.boundary_snapshots.get(id).?.masks[i].contains(.right, .{ 31, 8, 8 }));
    fixture.game.rebuildDirtyChunks();
    try std.testing.expectEqual(original_faces, fixture.grid.chunks_to_upload.items[0].chunk_surface_data.blocks_grouped_by_side[i].items.ptr);
}

test "different runtime layouts stream, edit, and evict across their own x seams" {
    const layouts = [_]WorldLayout{
        try WorldLayout.init(.{ .size_in_chunks = .{ 128, 64, 16 } }),
        try WorldLayout.init(.{ .size_in_chunks = .{ 256, 128, 4 } }),
    };
    const first_service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layouts[0], .flat);
    defer first_service.destroy();
    const second_service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layouts[1], .flat);
    defer second_service.destroy();
    for ([_]*WorldDataService{ first_service, second_service }) |service| {
        const layout = service.layout;
        var fixture: StreamingTest = .{};
        fixture.initWithLayout(layout);
        defer fixture.deinit();
        fixture.game.world_client = try service.createClient();
        const half_width: f64 = @floatFromInt(layout.size_in_blocks[0] / 2);
        fixture.camera.position[0] = -half_width + 0.5;
        fixture.game.updateChunksAroundCamera(false);
        try fixture.drainUntilSettled();
        const expected_z: usize = @intCast(@min(layout.size_in_chunks[2], 7));
        try std.testing.expectEqual(49 * expected_z, fixture.game.chunk_subscriptions.count());
        try std.testing.expectEqual(27, fixture.game.world.?.chunks.count());
        const origin = layout.origin_chunk;
        const local = ChunkCoords{ 0, origin[1], origin[2] };
        const neighbor = ChunkCoords{ layout.size_in_chunks[0] - 1, origin[1], origin[2] };
        try std.testing.expect(fixture.game.world.?.hasChunk(local));
        try std.testing.expect(fixture.game.world.?.hasChunk(neighbor));
        const block = [3]u32{ 0, @as(u32, @intCast(origin[1])) * consts.CHUNK_SIZE + 8, @as(u32, @intCast(origin[2])) * consts.CHUNK_SIZE + 8 };
        fixture.game.world.?.setBlockUnchecked(block, .snow);
        fixture.game.markChunksAroundBlockDirty(block);
        fixture.game.flushBlockOperations();
        try std.testing.expect(fixture.game.dirty_chunk_ids.contains(layout.encodeChunkCoords(neighbor)));
        fixture.camera.position[0] -= 1;
        fixture.game.updateChunksAroundCamera(false);
        try std.testing.expectEqual(layout.size_in_chunks[0] - 1, fixture.game.last_camera_chunk_coords.?[0]);
        try fixture.drainUntilSettled();
        try std.testing.expect(try fixture.game.world.?.isBlockSolid(block));
        fixture.camera.position[0] = 0;
        fixture.game.updateChunksAroundCamera(false);
        try fixture.drainUntilSettled();
        try std.testing.expect(!fixture.game.world.?.hasChunk(local));
        try std.testing.expect(!fixture.game.chunk_subscriptions.contains(layout.encodeChunkCoords(neighbor)));
    }
}

test {
    _ = @import("persistence/lifecycle_tests.zig");
    _ = @import("persistence_service_tests.zig");
}

test "shutdown cannot save ahead of optimistic edits that have not been admitted" {
    const allocator = std.testing.allocator;
    var uuid: [16]u8 = undefined;
    std.c.arc4random_buf(&uuid, uuid.len);
    const path = try std.fmt.allocPrintSentinel(allocator, "/private/tmp/persistence-app-drain-{x}", .{uuid}, 0);
    defer allocator.free(path);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
    const descriptor = try persistence_format.encodeDescriptor(allocator, .{
        .dimensions = test_layout.size_in_chunks,
        .generator_id = 2,
        .seed = 0,
        .settings = &persistence_format.flat_settings,
    });
    defer allocator.free(descriptor);
    const global = persistence_format.encodeGlobal(.{});
    var store = try persistence_storage.Store.create(allocator, path, .{
        .world_uuid = uuid,
        .descriptor = descriptor,
        .global = &global,
        .players = &.{},
        .player_count = 0,
    }, .{});
    defer store.deinit();
    // Zero authority slots deterministically exercises the not-admitted state.
    const service = try WorldDataService.createPersistent(std.testing.io, allocator, &test_layout, .flat, &store, .{ .pending_commands = 0 });
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    game.world_client = try service.createClient();
    game.world_data = service;
    game.persistence_store = &store;
    game.player = PlayerController.init(allocator, .{ 0, 0, 0 });
    game.block_interaction.press(.key);
    game.updateBlockTool();
    fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
    game.updateBlockTool();
    game.flushBlockOperations();
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.heldMaterial().?);
    try std.testing.expectEqual(null, game.block_interaction.pending.?.request_id);
    try std.testing.expectEqual(@as(usize, 1), game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(null, game.world.?.pending_operations.items[0].request_id);
    try std.testing.expectEqual(@as(u64, 0), game.world_client.?.last_operation_id);
    fixture.engine.callbacks.onCloseRequest = onCloseRequest;
    game.setOverlay(.menu);
    game.handleMenuAction(.exit_game);
    try std.testing.expect(game.exit_requested);
    try std.testing.expectEqual(.none, game.overlay);
    game.setOverlay(.menu);
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expectEqual(null, game.exit_intent);
    try std.testing.expectEqual(@as(u64, 0), service.persistenceStatus().intent_id);
    // Canceling this drain restores controls without discarding the intent.
    game.cancelExit();
    try std.testing.expect(!game.exit_requested);
    try std.testing.expect(!fixture.engine.paused);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.heldMaterial().?);
    try std.testing.expect(game.block_interaction.pending != null);
    try std.testing.expectEqual(@as(usize, 1), game.world.?.pending_operations.items.len);
}

test "persistent service initialization releases partial ownership at every allocation failure" {
    const allocator = std.testing.allocator;
    var uuid: [16]u8 = undefined;
    std.c.arc4random_buf(&uuid, uuid.len);
    const path = try std.fmt.allocPrintSentinel(allocator, "/private/tmp/persistence-service-init-{x}", .{uuid}, 0);
    defer allocator.free(path);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
    const descriptor = try persistence_format.encodeDescriptor(allocator, .{
        .dimensions = test_layout.size_in_chunks,
        .generator_id = 2,
        .seed = 0,
        .settings = &persistence_format.flat_settings,
    });
    defer allocator.free(descriptor);
    const global = persistence_format.encodeGlobal(.{ .milliseconds = 12 });
    const player = try persistence_format.encodePlayer(.{ .id = 1, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
    var store = try persistence_storage.Store.create(allocator, path, .{
        .world_uuid = uuid,
        .descriptor = descriptor,
        .global = &global,
        .players = &player,
        .player_count = 1,
    }, .{});
    defer store.deinit();
    const Probe = struct {
        fn run(a: std.mem.Allocator, saved: *persistence_storage.Store) !void {
            const service = try WorldDataService.createPersistent(std.testing.io, a, &test_layout, .flat, saved, .{});
            defer service.destroy();
            try std.testing.expectEqual(@as(u64, 12), service.restoredTime().milliseconds);
            try std.testing.expectEqual(@as(u64, 1), service.restoredPlayer(1).?.id);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Probe.run, .{&store});
}

test "snapshot rebase allocation failure renews subscription and accepts replacement" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    game.world_client = try service.createClient();
    const coords = test_layout.origin_chunk;
    const id = test_layout.encodeChunkCoords(coords);
    try fixture.subscribe(coords, 99, .blocks);
    var snapshot = WorldChunk.initEmpty();
    snapshot.chunk_revision = 5;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    game.world.?.allocator = failing.allocator();
    fixture.apply(&.{.{ .coords = coords, .subscription_id = 99, .chunk_revision = 5, .data = .{ .blocks = .{ .chunk = snapshot } } }}) catch |err| {
        game.world.?.allocator = std.testing.allocator;
        return err;
    };
    game.world.?.allocator = std.testing.allocator;
    try std.testing.expect(!game.world.?.hasChunk(coords));
    try std.testing.expectEqual(@as(?u64, 99), game.chunk_subscriptions.get(id));
    try std.testing.expectEqual(@as(?world_data_service.Representation, null), game.chunk_modes.get(id));
    game.requestChunkMode(coords, .blocks);
    const fresh = game.chunk_subscriptions.get(id).?;
    try std.testing.expect(fresh != 99);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = fresh, .chunk_revision = 5, .data = .{ .blocks = .{ .chunk = snapshot } } }});
    try std.testing.expectEqual(@as(u64, 5), game.world.?.getChunk(coords).?.chunk_revision);
    try std.testing.expectEqual(@as(usize, 0), game.world.?.pending_operations.items.len);
}

test "player holds E or mouse for one second to extract sand and one second to place" {
    for ([_]player_interaction.Source{ .key, .mouse }) |source| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        const target = StreamingTest.toolTarget();
        game.block_interaction.press(source);
        game.updateBlockTool();
        fixture.engine.frame_delta = 0.75;
        game.updateBlockTool();
        try std.testing.expect(try game.world.?.isBlockSolid(target));
        try std.testing.expectEqual(null, game.heldMaterial());
        try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
        fixture.engine.frame_delta = 0.25;
        game.updateBlockTool();
        try std.testing.expect(!try game.world.?.isBlockSolid(target));
        try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.heldMaterial().?);
        try std.testing.expectEqual(.putting, game.blockMode());
        try fixture.acknowledgePlayer(1, .success, .sand);
        // Holding through completion and acknowledgement does not start placement.
        fixture.engine.frame_delta = 10;
        game.updateBlockTool();
        try std.testing.expectEqual(null, game.block_interaction.holding);
        try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
        game.block_interaction.release(source);
        game.block_interaction.press(source);
        game.updateBlockTool();
        fixture.engine.frame_delta = 0.75;
        game.updateBlockTool();
        try std.testing.expect(!try game.world.?.isBlockSolid(target));
        try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.heldMaterial().?);
        fixture.engine.frame_delta = 0.25;
        game.updateBlockTool();
        try std.testing.expect(try game.world.?.isBlockSolid(target));
        try std.testing.expectEqual(null, game.heldMaterial());
        try std.testing.expectEqual(.removing, game.blockMode());
        try fixture.acknowledgePlayer(2, .success, null);
        game.updateBlockTool();
        try std.testing.expectEqual(null, game.block_interaction.holding);
    }
}

test "player extraction progress and edits use source material duration" {
    const Case = struct { material: voxel_chunk_module.BlockType, seconds: f64 };
    for ([_]Case{
        .{ .material = .leaves, .seconds = 0.5 },
        .{ .material = .sand, .seconds = 1 },
        .{ .material = .grass, .seconds = 1.5 },
        .{ .material = .crushed_stone, .seconds = 1.5 },
        .{ .material = .planks, .seconds = 2 },
        .{ .material = .tree_trunk, .seconds = 3 },
        .{ .material = .stone, .seconds = 6 },
        .{ .material = .reinforced_concrete, .seconds = 6 },
        .{ .material = .metal_ore, .seconds = 6 },
        .{ .material = .limestone, .seconds = 4.5 },
        .{ .material = .clay, .seconds = 1.5 },
        .{ .material = .coal, .seconds = 3 },
    }) |case| {
        for ([_]player_interaction.Source{ .key, .mouse }) |source| {
            var fixture: StreamingTest = .{};
            fixture.init();
            defer fixture.deinit();
            try fixture.preparePlayerToolTest();
            fixture.changeToolMaterial(case.material);
            const game = &fixture.game;
            const target = StreamingTest.toolTarget();
            game.block_interaction.press(source);
            game.updateBlockTool();
            try std.testing.expectEqual(case.material, game.block_interaction.holding.?.material);
            try std.testing.expectEqual(case.seconds, game.block_interaction.holding.?.duration());
            fixture.engine.frame_delta = case.seconds / 2;
            game.updateBlockTool();
            try std.testing.expectEqual(@as(f64, 0.5), game.block_interaction.holding.?.progress());
            try std.testing.expect(try game.world.?.isBlockSolid(target));
            try std.testing.expectEqual(null, game.heldMaterial());
            try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
            fixture.engine.frame_delta = case.seconds / 2 - 0.125;
            game.updateBlockTool();
            try std.testing.expect(game.block_interaction.holding.?.progress() < 1);
            try std.testing.expect(try game.world.?.isBlockSolid(target));
            try std.testing.expectEqual(null, game.heldMaterial());
            try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
            fixture.engine.frame_delta = 0.125;
            game.updateBlockTool();
            try std.testing.expect(!try game.world.?.isBlockSolid(target));
            try std.testing.expectEqual(case.material.minedType(), game.heldMaterial());
            try std.testing.expectEqual(null, game.block_interaction.holding);
            try std.testing.expectEqual(1, game.world.?.pending_operations.items.len);
        }
    }
}

test "player extraction immediately rejects known forbidden materials and consumes the press" {
    for ([_]voxel_chunk_module.BlockType{ .deeprock, .living_trunk }) |material| {
        for ([_]player_interaction.Source{ .key, .mouse }) |source| {
            var fixture: StreamingTest = .{};
            fixture.init();
            defer fixture.deinit();
            try fixture.preparePlayerToolTest();
            const game = &fixture.game;
            const target = StreamingTest.toolTarget();
            const coords, const local = world_module.splitBlockCoords(target);
            const data = game.world.?.getChunk(coords).?.content.blocks;
            // Seed terrain independently of ordinary edits.
            data.blocks[local[2]][local[1]][local[0]] = material;
            game.block_interaction.press(source);
            game.updateBlockTool();
            try std.testing.expect(game.block_action_error.message(0) != null);
            try std.testing.expectEqualStrings(
                if (material == .deeprock) "Deeprock cannot be changed." else "This material cannot be mined yet.",
                game.block_action_error.message(0).?,
            );
            try std.testing.expectEqual(null, game.block_interaction.holding);
            try std.testing.expectEqual(null, game.block_interaction.requested);
            try std.testing.expectEqual(null, game.block_interaction.pending);
            try std.testing.expectEqual(null, game.heldMaterial());
            try std.testing.expectEqual(material, game.world.?.physicalBlock(target).?);
            try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);

            // Holding the rejected press cannot repeat the error or begin work
            // when the target becomes mineable.
            fixture.engine.time = 10;
            fixture.engine.frame_delta = 10;
            game.updateBlockTool();
            try std.testing.expectEqual(null, game.block_action_error.message(10));
            try std.testing.expectEqual(material, game.world.?.physicalBlock(target).?);
            data.blocks[local[2]][local[1]][local[0]] = .sand;
            game.block_interaction.press(source);
            game.updateBlockTool();
            try std.testing.expectEqual(null, game.block_interaction.holding);
            try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.world.?.physicalBlock(target).?);
            try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);

            game.block_interaction.release(source);
            game.block_interaction.press(source);
            game.updateBlockTool();
            try std.testing.expectEqual(@as(f64, 0), game.block_interaction.holding.?.elapsed);
        }
    }
}

test "raw resource manual mining and one second placement preserve material and source timing" {
    for ([_]voxel_chunk_module.BlockType{ .metal_ore, .limestone, .clay, .coal }) |material| {
        for ([_]player_interaction.Source{ .key, .mouse }) |source| {
            var fixture: StreamingTest = .{};
            fixture.init();
            defer fixture.deinit();
            try fixture.preparePlayerToolTest();
            const game = &fixture.game;
            const target = StreamingTest.toolTarget();
            fixture.changeToolMaterial(material);
            const extraction_seconds = @import("extraction_timing.zig").playerSeconds(material).?;
            game.block_interaction.press(source);
            game.updateBlockTool();
            fixture.engine.frame_delta = extraction_seconds;
            game.updateBlockTool();
            try std.testing.expectEqual(material, game.heldMaterial().?);
            try fixture.acknowledgePlayer(1, .success, material);
            game.block_interaction.release(source);
            game.block_interaction.press(source);
            game.updateBlockTool();
            try std.testing.expectEqual(@as(f64, 1), game.block_interaction.holding.?.duration());
            fixture.engine.frame_delta = 0.75;
            game.updateBlockTool();
            try std.testing.expectEqual(material, game.heldMaterial().?);
            try std.testing.expectEqual(voxel_chunk_module.BlockType.none, game.world.?.physicalBlock(target).?);
            fixture.engine.frame_delta = 0.25;
            game.updateBlockTool();
            try std.testing.expectEqual(null, game.heldMaterial());
            try std.testing.expectEqual(material, game.world.?.physicalBlock(target).?);
            try fixture.acknowledgePlayer(2, .success, null);
            game.block_interaction.release(source);
            game.block_interaction.press(source);
            game.updateBlockTool();
            try std.testing.expectEqual(extraction_seconds, game.block_interaction.holding.?.duration());
            fixture.engine.frame_delta = extraction_seconds;
            game.updateBlockTool();
            try std.testing.expectEqual(material, game.heldMaterial().?);
        }
    }
}

test "mouse2 does not start block work" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    fixture.changeToolMaterial(.dirt);
    handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
    game.updateBlockTool();
    fixture.engine.frame_delta = 10;
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(null, game.block_interaction.inventory);
}

test "early release and same-frame repress restart work without editing terrain or inventory" {
    for ([_]bool{ false, true }) |placing| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        if (placing) game.block_interaction.inventory = .sand;
        handleKeyPress(game, .{ .key = .e, .mods = .{} });
        game.updateBlockTool();
        fixture.engine.frame_delta = 0.75;
        game.updateBlockTool();
        handleKeyRelease(game, .{ .key = .e, .mods = .{} });
        try std.testing.expectEqual(null, game.block_interaction.holding);
        handleKeyPress(game, .{ .key = .e, .mods = .{} });
        game.updateBlockTool();
        try std.testing.expectEqual(@as(f64, 0), game.block_interaction.holding.?.elapsed);
        game.updateBlockTool();
        try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
        try std.testing.expectEqual(if (placing) @as(?voxel_chunk_module.BlockType, .sand) else null, game.heldMaterial());
        handleKeyRelease(game, .{ .key = .e, .mods = .{} });
        handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
        game.updateBlockTool();
        handleMouseButtonRelease(game, .{ .button = .left, .mods = .{} });
        try std.testing.expectEqual(null, game.block_interaction.holding);
    }
}

test "player inventory preserves mining conversions and ignores spectator editing shortcuts" {
    for ([_]voxel_chunk_module.BlockType{ .stone, .grass, .dirt, .sand }) |material| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        fixture.changeToolMaterial(material);
        handleKeyPress(game, .{ .key = .three, .mods = .{} });
        handleKeyPress(game, .{ .key = .x, .mods = .{} });
        handleKeyPress(game, .{ .key = .e, .mods = .{ .control = true } });
        game.updateBlockTool();
        try std.testing.expectEqual(.removing, game.blockMode());
        try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.selected_material);
        try std.testing.expectEqual(null, game.block_interaction.holding);
        handleKeyPress(game, .{ .key = .e, .mods = .{} });
        game.updateBlockTool();
        fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
        game.updateBlockTool();
        try std.testing.expectEqual(material.minedType(), game.heldMaterial().?);
        handleKeyPress(game, .{ .key = .eight, .mods = .{} });
        try std.testing.expectEqual(.putting, game.blockMode());
        try std.testing.expectEqual(material.minedType(), game.heldMaterial().?);
    }
}

test "changing target range terrain or focus cancels player work without automatic restart" {
    for (0..6) |cause| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        handleKeyPress(game, .{ .key = .e, .mods = .{} });
        game.updateBlockTool();
        fixture.engine.frame_delta = 0.5;
        game.updateBlockTool();
        switch (cause) {
            0 => fixture.camera.updateView(zmath.rotationY(math.pi / 2.0)),
            1 => {
                try game.world.?.insertChunk(test_layout.origin_chunk - ChunkCoords{ 0, 1, 0 }, WorldChunk.initEmpty());
                fixture.camera.updatePosition(.{ 0.5, -5, 0.5 });
            },
            2 => fixture.changeToolMaterial(.snow),
            3 => fixture.input.focused = false,
            4 => fixture.input.focus_changed = true,
            5 => game.world.?.removeChunk(test_layout.origin_chunk),
            else => unreachable,
        }
        game.updateBlockTool();
        try std.testing.expectEqual(null, game.block_interaction.holding);
        try std.testing.expectEqual(null, game.block_interaction.inventory);
        try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
        fixture.input.focused = true;
        fixture.input.focus_changed = false;
        game.updateBlockTool();
        try std.testing.expectEqual(null, game.block_interaction.holding);
    }
}

test "inventory waits for acknowledgement and rejection restores extraction and placement" {
    for ([_]bool{ false, true }) |placing| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        if (placing) game.block_interaction.inventory = .sand;
        game.block_interaction.press(.key);
        game.updateBlockTool();
        fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
        game.updateBlockTool();
        try std.testing.expect(game.block_interaction.pending != null);
        const before = if (placing) @as(?voxel_chunk_module.BlockType, .sand) else null;
        try std.testing.expectEqual(if (placing) null else @as(?voxel_chunk_module.BlockType, .sand), game.heldMaterial());
        game.block_interaction.release(.key);
        game.block_interaction.press(.mouse);
        fixture.engine.frame_delta = 100;
        game.updateBlockTool();
        try std.testing.expectEqual(1, game.world.?.pending_operations.items.len);
        try std.testing.expectEqual(null, game.block_interaction.holding);
        // The result is processed even without a matching terrain subscription.
        try fixture.acknowledgePlayer(42, if (placing) .already_exists else .already_removed, before);
        try std.testing.expectEqual(before, game.heldMaterial());
        try std.testing.expectEqual(null, game.block_interaction.pending);
        try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
        game.updateBlockTool();
        try std.testing.expectEqual(null, game.block_interaction.holding);
        game.block_interaction.release(.mouse);
        game.block_interaction.press(.mouse);
        game.updateBlockTool();
        try std.testing.expect(game.block_interaction.holding != null);
    }
}

test "real service reconciles NPC-winning extraction and placement conflicts" {
    for ([_]bool{ false, true }) |placing| {
        const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
        defer service.destroy();
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        game.world_client = try service.createClient();
        const npc = try service.createClient();
        const original = StreamingTest.toolTarget();
        // Use the flat world's natural surface so both authority and prediction
        // see the complete nine-cell footprint for each sand transfer.
        const target: [3]u32 = .{ original[0] + 8, original[1], original[2] - consts.CHUNK_SIZE / 2 };
        const backing = [3]u32{ target[0], target[1] + 1, target[2] };
        _ = try StreamingTest.serviceOperation(npc, .{ .block = target, .action = .{ .put = .sand } });
        _ = try StreamingTest.serviceOperation(npc, .{ .block = backing, .action = .{ .put = .sand } });
        game.world_client.?.publishCheckpoint(.{ .id = game.player_id, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
        const coords, _ = world_module.splitBlockCoords(target);
        const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
        try fixture.subscribe(coords, token, .blocks);
        try fixture.waitAndApplyPackages();
        fixture.camera.updatePosition(.{ 8.5, 0.5, 0.5 - consts.CHUNK_SIZE / 2 });
        if (placing) {
            game.block_interaction.press(.key);
            game.updateBlockTool();
            fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
            game.updateBlockTool();
            game.flushBlockOperations();
            while (game.block_interaction.pending != null) try fixture.waitAndApplyPackages();
            game.block_interaction.release(.key);
            try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.heldMaterial().?);
        }
        // Delay receiving the NPC's update until after the optimistic player commit.
        _ = try StreamingTest.serviceOperation(npc, .{ .block = target, .action = if (placing) .{ .put = .snow } else .remove });
        game.block_interaction.press(.mouse);
        game.updateBlockTool();
        fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
        game.updateBlockTool();
        try std.testing.expectEqual(if (placing) null else @as(?voxel_chunk_module.BlockType, .sand), game.heldMaterial());
        game.flushBlockOperations();
        while (game.block_interaction.pending != null) try fixture.waitAndApplyPackages();
        try std.testing.expectEqual(if (placing) @as(?voxel_chunk_module.BlockType, .sand) else null, game.heldMaterial());
        const chunk = game.world.?.getChunk(coords).?;
        const local = world_module.splitBlockCoords(target)[1];
        try std.testing.expectEqual(if (placing) voxel_chunk_module.BlockType.snow else .none, chunk.content.getBlock(local));
        try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
    }
}

test "invalid local placement retains the carried block without submitting a transfer" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    const target = StreamingTest.toolTarget();
    // The placement cell is one step toward the camera from the targeted block.
    game.world.?.setBlockUnchecked(.{ target[0], target[1] - 1, target[2] - 1 }, .none);
    game.world.?.pending_operations.clearRetainingCapacity();
    game.block_interaction.inventory = .dirt;
    game.block_interaction.press(.mouse);
    game.updateBlockTool();
    fixture.engine.frame_delta = 1;
    game.updateBlockTool();
    try std.testing.expectEqual(@as(?voxel_chunk_module.BlockType, .dirt), game.heldMaterial());
    try std.testing.expectEqual(null, game.block_interaction.pending);
    try std.testing.expectEqual(null, game.block_interaction.holding);
    try std.testing.expectEqual(0, game.world.?.pending_operations.items.len);
    try std.testing.expectEqualStrings("Soil needs a supporting block directly below it.", game.block_action_error.message(0).?);
}

test "ordinary quarry placement refreshes a stationary preview and rejects player and observer edits" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |player| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.prepareSupportedToolTest();
        const game = &fixture.game;
        const world = &game.world.?;
        const focus = StreamingTest.toolTarget();
        const target: [3]u32 = .{ focus[0], focus[1] - 1, focus[2] };
        const support: [3]u32 = .{ target[0], target[1], target[2] - 1 };
        const coords, const local = world_module.splitBlockCoords(support);
        const id = game.layout().encodeChunkCoords(coords);
        const claim: extraction_stream.Record = .{ .id = 1, .bounds = .{ .min = support, .size = .{ 1, 1, 1 } } };
        game.control_mode = if (player) .player else .spectator;
        game.block_mode = .putting;
        game.selected_material = .sand;
        if (player) game.block_interaction.inventory = .sand;
        var calls: usize = 0;
        world.preview_call_counter = &calls;
        game.updateBlockFocus();
        try std.testing.expectEqualDeep(target, game.current_placement_preview.?.block);
        try std.testing.expectEqual(world_module.OperationStatus.success, game.current_placement_preview.?.result.status);
        game.updateBlockFocus();
        try std.testing.expectEqual(@as(usize, 1), calls);

        var raw = world.getChunk(coords).?.clone(a);
        try std.testing.expectEqual(world_module.OperationStatus.success, raw.apply(a, local, .remove));
        raw.chunk_revision = 5;
        try fixture.subscribe(coords, 7, .blocks);
        try fixture.apply(&.{.{
            .coords = coords,
            .subscription_id = 7,
            .chunk_revision = 5,
            .data = .{ .blocks = .{ .chunk = raw } },
            .extraction_zone = .{ .snapshot = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 5, .revision = 1, .claims = try a.dupe(extraction_stream.Record, &.{claim}), .cells = try a.dupe(extraction_stream.Cell, &.{.{ .index = transformations.index(local), .value = .{ .material = .stone } }}) } },
        }});
        game.updateBlockFocus();
        try std.testing.expectEqualDeep(target, game.current_placement_preview.?.block);
        try std.testing.expectEqual(world_module.OperationStatus.constraint_violation, game.current_placement_preview.?.result.status);
        try std.testing.expectEqual(@as(usize, 2), calls);
        game.updateBlockFocus();
        try std.testing.expectEqual(@as(usize, 2), calls);
        try std.testing.expect(try world.isBlockSolid(support));
        try std.testing.expectEqual(focus, (try block_targeting.findTarget(world, fixture.camera.position, fixture.camera.forwardDirection(), .removing)).?);

        if (player) {
            game.block_interaction.press(.key);
            game.updateBlockTool();
            fixture.engine.frame_delta = 1;
        } else handleKeyPress(game, .{ .key = .e, .mods = .{} });
        game.updateBlockTool();
        try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.none, world.physicalBlock(target).?);
        if (player) {
            try std.testing.expectEqual(@as(?voxel_chunk_module.BlockType, .sand), game.block_interaction.inventory);
            try std.testing.expectEqual(null, game.block_interaction.pending);
        }

        game.invalidateExtractionChunk(id);
        game.updateBlockFocus();
        try std.testing.expectEqual(world_module.OperationStatus.missing_data, game.current_placement_preview.?.result.status);
        try std.testing.expectEqual(@as(usize, 4), calls); // One real edit plus the refreshed preview.
        try std.testing.expectEqual(null, world.physicalBlock(support));
    }
}

test "ordinary quarry placement real service refusal rolls prediction back and retains inventory" {
    const a = std.testing.allocator;
    const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_client = try service.createClient();
    const editor = try service.createClient();
    const original = StreamingTest.toolTarget();
    const target: [3]u32 = .{ original[0] + 8, original[1], original[2] - consts.CHUNK_SIZE / 2 };
    const backing: [3]u32 = .{ target[0], target[1] + 1, target[2] };
    try std.testing.expectEqual(world_module.OperationStatus.success, (try StreamingTest.serviceOperation(editor, .{ .block = target, .action = .{ .put = .sand } })).status);
    try std.testing.expectEqual(world_module.OperationStatus.success, (try StreamingTest.serviceOperation(editor, .{ .block = backing, .action = .{ .put = .limestone } })).status);
    game.world_client.?.publishCheckpoint(.{ .id = game.player_id, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
    const coords, _ = world_module.splitBlockCoords(target);
    const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
    try fixture.subscribe(coords, token, .blocks);
    try fixture.waitAndApplyPackages();
    fixture.camera.updatePosition(.{ 8.5, 0.5, 0.5 - consts.CHUNK_SIZE / 2 });
    game.block_interaction.press(.key);
    game.updateBlockTool();
    fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
    game.updateBlockTool();
    game.flushBlockOperations();
    try fixture.waitForBlockReconciliation();
    game.block_interaction.release(.key);
    try std.testing.expectEqual(@as(?voxel_chunk_module.BlockType, .sand), game.heldMaterial());

    const source: [3]u32 = .{ target[0], target[1], target[2] - 1 };
    const registration: extraction_commands.Registration = .{ .bounds = .{ .min = source, .size = .{ 1, 1, 1 } } };
    try StreamingTest.registerZone(editor, registration);
    // Withhold the new baseline until the old, physically supported prediction
    // has been submitted. Authority must independently reject its dependency.
    game.block_interaction.press(.mouse);
    game.updateBlockTool();
    fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.heldMaterial());
    try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.world.?.physicalBlock(target).?);
    game.flushBlockOperations();
    try fixture.waitForBlockReconciliation();
    try std.testing.expectEqual(@as(?voxel_chunk_module.BlockType, .sand), game.heldMaterial());
    try std.testing.expectEqual(@as(usize, 0), game.world.?.pending_operations.items.len);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, game.world.?.physicalBlock(target).?);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.stone, game.world.?.physicalBlock(source).?);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.limestone, game.world.?.physicalBlock(backing).?);
    try std.testing.expect(game.block_action_error.message(0) != null);
}

test "certified quarry player hold submits a valid top removal with distant zone and structural snapshots absent" {
    const a = std.testing.allocator;
    for ([_]player_interaction.Source{ .key, .mouse }) |input_source| {
        const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
        defer service.destroy();
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        game.control_mode = .player;
        game.world_client = try service.createClient();
        const builder = try service.createClient();
        const original = StreamingTest.toolTarget();
        const target: [3]u32 = .{ original[0] + 30, original[1], original[2] - consts.CHUNK_SIZE / 2 };
        const external: [3]u32 = .{ target[0] + 1, target[1], target[2] };
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(builder, .{ .block = .{ external[0], external[1], external[2] - 1 }, .action = .remove })).status);
        const bridge_floor: [3]u32 = .{ external[0] + 1, external[1], external[2] - 1 };
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(builder, .{ .block = bridge_floor, .action = .remove })).status);
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(builder, .{ .block = bridge_floor, .action = .{ .put = .limestone } })).status);
        const source_floor: [3]u32 = .{ target[0], target[1], target[2] - 1 };
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(builder, .{ .block = source_floor, .action = .remove })).status);
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(builder, .{ .block = source_floor, .action = .{ .put = .limestone } })).status);
        for ([_][3]u32{ target, .{ external[0] + 1, external[1], external[2] }, external }) |cell| try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(builder, .{ .block = cell, .action = .{ .put = .planks } })).status);
        try StreamingTest.registerZone(builder, .{ .bounds = .{ .min = .{ target[0] - 64, target[1], target[2] }, .size = .{ 65, 1, 33 } } });
        game.world_client.?.publishCheckpoint(.{ .id = game.player_id, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
        const coords, _ = world_module.splitBlockCoords(target);
        const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
        try fixture.subscribe(coords, token, .blocks);
        try fixture.waitAndApplyPackages();
        const world = &game.world.?;
        try std.testing.expectEqual(@as(u32, 1), world.chunks.count());
        const removal: world_module.BlockOperation = .{ .block = target, .action = .remove };
        const roots = try world_module.tryCollectConstructed(a, &test_layout, &world.chunks, target);
        defer a.free(roots);
        // The visible external plank needs an unavailable neighboring chunk.
        // Current local quarry discovery cannot establish its global top either.
        try std.testing.expectEqual(world_module.OperationStatus.missing_data, world_module.validateCompletedEdit(a, world.reader(), &world.blueprints, roots, removal).status);
        try std.testing.expectEqual(world_module.OperationStatus.success, world.previewOperation(removal).status);
        fixture.camera.updatePosition(.{ 30.5, 0.5, 0.5 - consts.CHUNK_SIZE / 2 });
        game.block_interaction.press(input_source);
        game.updateBlockTool();
        try std.testing.expect(game.block_interaction.holding != null);
        const duration = game.block_interaction.holding.?.duration();
        fixture.engine.frame_delta = duration - 0.01;
        game.updateBlockTool();
        try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
        fixture.engine.frame_delta = 0.01;
        game.updateBlockTool();
        try std.testing.expectEqual(@as(usize, 1), world.pending_operations.items.len);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.none, world.physicalBlock(target).?);
        try std.testing.expectEqual(@as(?voxel_chunk_module.BlockType, .planks), game.heldMaterial());
        game.flushBlockOperations();
        try fixture.waitForBlockReconciliation();
        try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
        try std.testing.expectEqual(@as(?voxel_chunk_module.BlockType, .planks), game.heldMaterial());
        try std.testing.expectEqual(voxel_chunk_module.BlockType.none, world.physicalBlock(target).?);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, world.physicalBlock(external).?);
        try std.testing.expectEqual(null, game.block_action_error.message(0));
    }
}

test "quarry outside removal and quarry removal orders real service roll stale player and observer predictions back" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |internal| for ([_]bool{ false, true }) |player| {
        const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
        defer service.destroy();
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        game.control_mode = if (player) .player else .spectator;
        game.block_mode = .removing;
        game.world_client = try service.createClient();
        const editor = try service.createClient();
        const original = StreamingTest.toolTarget();
        const target: [3]u32 = .{ original[0] + 8, original[1], original[2] - consts.CHUNK_SIZE / 2 };
        const quarry: [3]u32 = .{ target[0] - 2, target[1], target[2] };
        for ([_][3]u32{ target, quarry }) |cell| try std.testing.expectEqual(world_module.OperationStatus.success, (try StreamingTest.serviceOperation(editor, .{ .block = cell, .action = .{ .put = .limestone } })).status);
        if (internal) try std.testing.expectEqual(world_module.OperationStatus.success, (try StreamingTest.serviceOperation(editor, .{ .block = .{ quarry[0] + 1, quarry[1], quarry[2] }, .action = .{ .put = .limestone } })).status);
        for (0..3) |dx| try std.testing.expectEqual(world_module.OperationStatus.success, (try StreamingTest.serviceOperation(editor, .{ .block = .{ quarry[0] + @as(u32, @intCast(dx)), quarry[1], quarry[2] + 1 }, .action = .{ .put = .planks } })).status);
        if (player) game.world_client.?.publishCheckpoint(.{ .id = game.player_id, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
        const coords, _ = world_module.splitBlockCoords(target);
        const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
        try fixture.subscribe(coords, token, .blocks);
        try fixture.waitAndApplyPackages();
        fixture.camera.updatePosition(.{ 8.5, 0.5, 0.5 - consts.CHUNK_SIZE / 2 });
        try std.testing.expectEqual(target, (try block_targeting.findTarget(&game.world.?, fixture.camera.position, fixture.camera.forwardDirection(), .removing)).?);
        try std.testing.expectEqual(world_module.OperationStatus.success, game.world.?.previewOperation(.{ .block = target, .action = .remove }).status);
        const bounds: extraction_zone.Bounds = if (internal)
            .{ .min = .{ quarry[0], quarry[1], quarry[2] + 1 }, .size = .{ 3, 1, 1 } }
        else
            .{ .min = quarry, .size = .{ 1, 1, 1 } };
        try StreamingTest.registerZone(editor, .{ .bounds = bounds });
        // Keep the old baseline through the real tool's optimistic commit.
        if (player) {
            game.block_interaction.press(.key);
            game.updateBlockTool();
            fixture.engine.frame_delta = game.block_interaction.holding.?.duration();
        } else handleKeyPress(game, .{ .key = .x, .mods = .{} });
        game.updateBlockTool();
        try std.testing.expectEqual(voxel_chunk_module.BlockType.none, game.world.?.physicalBlock(target).?);
        try std.testing.expectEqual(@as(usize, 1), game.world.?.pending_operations.items.len);
        if (player) try std.testing.expectEqual(@as(?voxel_chunk_module.BlockType, .limestone), game.heldMaterial());
        game.flushBlockOperations();
        for (0..5000) |_| {
            _ = game.receiveChunks();
            if (game.world.?.pending_operations.items.len == 0 and game.block_interaction.pending == null) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expectEqual(null, game.heldMaterial());
        try std.testing.expectEqual(@as(usize, 0), game.world.?.pending_operations.items.len);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.limestone, game.world.?.physicalBlock(target).?);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.limestone, game.world.?.physicalBlock(quarry).?);
        try std.testing.expect(game.block_action_error.message(0) != null);
        // The installed claim also rejects a subsequent attempt locally.
        try std.testing.expectEqual(world_module.OperationStatus.constraint_violation, game.world.?.previewOperation(.{ .block = target, .action = .remove }).status);
    };
}

test "player work survives unrelated cell edits and cancels a same-material replacement" {
    for ([_]bool{ false, true }) |replace_target| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        const target = StreamingTest.toolTarget();
        game.block_interaction.press(.key);
        game.updateBlockTool();
        fixture.engine.frame_delta = 0.5;
        game.updateBlockTool();
        const coords, const local = world_module.splitBlockCoords(target);
        var snapshot = try game.world.?.getChunk(coords).?.tryClone(std.testing.allocator);
        if (replace_target) {
            try std.testing.expectEqual(world_module.OperationStatus.success, snapshot.apply(std.testing.allocator, local, .remove));
            try std.testing.expectEqual(world_module.OperationStatus.success, snapshot.apply(std.testing.allocator, local, .{ .put = .sand }));
        } else {
            try std.testing.expectEqual(world_module.OperationStatus.success, snapshot.apply(std.testing.allocator, .{ 10, 10, 10 }, .{ .put = .snow }));
        }
        snapshot.chunk_revision += 1;
        try game.world.?.insertChunk(coords, snapshot);
        fixture.engine.frame_delta = 0.5;
        game.updateBlockTool();
        try std.testing.expectEqual(null, game.block_interaction.holding);
        try std.testing.expectEqual(if (replace_target) null else @as(?voxel_chunk_module.BlockType, .sand), game.heldMaterial());
        try std.testing.expectEqual(@as(usize, if (replace_target) 0 else 1), game.world.?.pending_operations.items.len);
    }
}

test "return from spectator waits for a legal player pose above the finite floor" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var fixture: StreamingTest = undefined;
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    var spectator: std.meta.Child(@TypeOf(@as(Scene, undefined).spectator_camera)) = .{
        .camera = &fixture.camera,
        .input_controller = @ptrCast(&fixture.input),
    };
    fixture.scene.spectator_camera = &spectator;
    fixture.scene.spectator_enabled = true;
    fixture.game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, -65 });
    fixture.game.control_mode = .spectator;
    fixture.game.toggleControlMode();
    try std.testing.expectEqual(.spectator, fixture.game.control_mode);
    try fixture.game.world.?.insertChunk(.{ 2, 2, 0 }, WorldChunk.initEmpty());
    fixture.game.toggleControlMode();
    try std.testing.expectEqual(.player, fixture.game.control_mode);
    try std.testing.expect(fixture.game.player.?.position[2] >= -64);
    var query: terrain_collision.Query = .{ .world = &fixture.game.world.?, .body = fixture.game.player.?.body };
    try std.testing.expectEqual(terrain_collision.Overlap.clear, query.overlap(fixture.game.player.?.position, false));
}

test "blueprint capture preserves normal quick-tap and held Space jumps" {
    const coordinates = @import("block_coordinates.zig");
    for ([_]bool{ false, true }) |capture| {
        for ([_]bool{ false, true }) |held| {
            var fixture: StreamingTest = .{};
            fixture.init();
            defer fixture.deinit();
            const game = &fixture.game;
            try game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
            try game.world.?.insertChunk(test_layout.origin_chunk - ChunkCoords{ 0, 0, 1 }, WorldChunk.initEmpty());
            game.world.?.setBlockUnchecked(coordinates.fromWorld(&test_layout, .{ 0, 0, -1 }).?, .stone);
            game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
            if (capture) game.enterBlueprintCapture();
            try std.testing.expect(!handleUIKeyPress(game, .{ .key = .space, .mods = .{} }));
            handleKeyPress(game, .{ .key = .space, .mods = .{} });
            if (held) {
                try fixture.input.pressed_keys.put(.space, {});
            } else {
                // A press and release between frames must still jump once.
                handleKeyRelease(game, .{ .key = .space, .mods = .{} });
            }
            fixture.engine.frame_delta = 0.1;
            fixture.engine.time = fixture.engine.frame_delta;
            game.updateGameplay(false);
            try std.testing.expectApproxEqAbs(player_module.jump_speed * 0.1 - 0.5 * player_module.gravity * 0.1 * 0.1, game.player.?.position[2], 0.000001);
            try std.testing.expectApproxEqAbs(player_module.jump_speed - player_module.gravity * 0.1, game.player.?.vertical_velocity, 0.000001);
            try std.testing.expect(!game.jump_requested);
            for (0..20) |_| {
                fixture.engine.time += fixture.engine.frame_delta;
                game.updateGameplay(false);
            }
            try std.testing.expect(game.player.?.grounded);
            try std.testing.expectApproxEqAbs(@as(f64, 0), game.player.?.position[2], 0.000001);
            try std.testing.expectEqual(@as(f64, 0), game.player.?.vertical_velocity);
        }
    }
}

test "blueprint foreground routing owns capture reset, text, map, and held inputs" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.block_interaction.inventory = .sand;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .z, .mods = .{} }));
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
    try std.testing.expect(game.block_action_error.message(0) != null);
    game.block_interaction.inventory = null;
    game.block_interaction.press(.key);
    game.jump_requested = true;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .z, .mods = .{} }));
    try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
    try std.testing.expectEqual(null, game.block_interaction.requested);
    try std.testing.expect(!game.jump_requested);
    const generation = game.blueprint_tool.selection.generation;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expectEqual(blueprint_capture.Stage.anchor, game.blueprint_tool.selection.stage);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .enter, .mods = .{} }));
    try std.testing.expectEqual(blueprint_capture.Stage.anchor, game.blueprint_tool.selection.stage);
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .b, .mods = .{ .control = true } }));
    const compiled = try blueprint.compile(std.testing.allocator, .{ .size = .{ 1, 1, 1 }, .cells = &.{.dirt} }, .{ .horizontal_limit = blueprint.horizontalLimit(game.layout()) });
    game.blueprint_tool.candidate = compiled.valid;
    game.blueprint_tool.selection.stage = .ready;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expectEqual(blueprint_capture.Stage.ready, game.blueprint_tool.selection.stage);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .enter, .mods = .{} }));
    try std.testing.expectEqual(blueprint_capture.Stage.naming, game.blueprint_tool.selection.stage);
    try std.testing.expect(fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
    inline for (.{ zglfw.Key.m, .z, .tab, .q, .b, .enter, .kp_enter, .r, .e, .space }) |key| {
        try std.testing.expect(handleUIKeyPress(game, .{ .key = key, .mods = .{} }));
        try std.testing.expectEqual(blueprint_capture.Stage.naming, game.blueprint_tool.selection.stage);
        try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
    }
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
    try std.testing.expectEqual(blueprint_capture.Stage.anchor, game.blueprint_tool.selection.stage);
    try std.testing.expect(game.blueprint_tool.selection.generation != generation);
    try std.testing.expectEqual(null, game.blueprint_tool.candidate);
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .z, .mods = .{} }));
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .m, .mods = .{} }));
    try std.testing.expectEqual(.world_map, game.overlay);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .z, .mods = .{} }));
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.none, game.overlay);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expect(!game.hand_craft_open);
    try std.testing.expectEqualStrings(hand_craft_empty_message, game.block_action_error.message(0).?);
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .enter, .mods = .{} }));
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .b, .mods = .{ .control = true } }));
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
    try std.testing.expectEqualStrings("You do not have any blueprints yet.", game.block_action_error.message(0).?);

    const runtime = @import("blueprint_runtime.zig");
    var saved: runtime.SavedDefinition = .{ .id = 1, .owner = game.player_id, .name = try std.testing.allocator.dupe(u8, "Hotkeys"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try std.testing.allocator.dupe(voxel_chunk_module.BlockType, &.{.dirt}), .target_count = 1 } };
    defer saved.deinit(std.testing.allocator);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = saved }});
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expect(game.blueprint_tool.chooser_open);
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expect(!game.blueprint_tool.chooser_open);
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
    game.blueprint_tool.mode = .preview;
    game.updateBlueprintInputBlock();
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .b, .mods = .{ .control = true } }));
    try std.testing.expectEqual(.preview, game.blueprint_tool.mode);
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .tab, .mods = .{} }));
    try std.testing.expectEqual(.preview, game.blueprint_tool.mode);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
}

test "blueprint chooser preserves unanchored capture until a definition is selected" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    const game = &fixture.game;
    game.control_mode = .player;
    game.enterBlueprintCapture();
    const generation = game.blueprint_tool.selection.generation;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expect(!game.blueprint_tool.chooser_open);
    try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
    try std.testing.expectEqual(generation, game.blueprint_tool.selection.generation);
    try std.testing.expectEqualStrings("You do not have any blueprints yet.", game.block_action_error.message(0).?);

    const runtime = @import("blueprint_runtime.zig");
    var saved: runtime.SavedDefinition = .{ .id = 1, .owner = game.player_id, .name = try std.testing.allocator.dupe(u8, "Chooser"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try std.testing.allocator.dupe(voxel_chunk_module.BlockType, &.{.dirt}), .target_count = 1 } };
    defer saved.deinit(std.testing.allocator);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = saved }});
    const Dismissal = enum { button, escape, hotkey };
    for ([_]Dismissal{ .button, .escape, .hotkey }) |dismissal| {
        game.jump_requested = true;
        game.blueprint_tool.press.press(.key);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
        try std.testing.expect(game.blueprint_tool.chooser_open);
        try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
        try std.testing.expectEqual(generation, game.blueprint_tool.selection.generation);
        try std.testing.expect(fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
        try std.testing.expect(!game.jump_requested);
        try std.testing.expectEqual(null, game.blueprint_tool.press.requested);
        inline for (.{ zglfw.Key.m, .z, .enter, .e, .space }) |key| try std.testing.expect(handleUIKeyPress(game, .{ .key = key, .mods = .{} }));
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{ .control = true } }));
        handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
        game.confirmBlueprintTool();
        game.setOverlay(.world_map);
        try std.testing.expectEqual(.none, game.overlay);
        try std.testing.expectEqual(.anchor, game.blueprint_tool.selection.stage);
        try std.testing.expectEqual(null, game.blueprint_tool.selection.bounds);
        try std.testing.expectEqual(null, game.blueprint_tool.press.requested);
        switch (dismissal) {
            .button => game.cancelBlueprintChooser(), // Same action as the dialog's Cancel.
            .escape => try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} })),
            .hotkey => try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} })),
        }
        try std.testing.expect(!game.blueprint_tool.chooser_open);
        try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
        try std.testing.expectEqual(.player, game.control_mode);
        try std.testing.expectEqual(generation, game.blueprint_tool.selection.generation);
        try std.testing.expect(!fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
    }
    game.confirmBlueprintTool();
    try std.testing.expectEqual(.xy, game.blueprint_tool.selection.stage);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    try std.testing.expect(!game.blueprint_tool.chooser_open);
    try std.testing.expectEqual(.xy, game.blueprint_tool.selection.stage);
    game.discardBlueprintDraft();
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    game.selectBlueprint(saved.id);
    try std.testing.expect(!game.blueprint_tool.chooser_open);
    try std.testing.expectEqual(.preview, game.blueprint_tool.mode);
    try std.testing.expectEqual(.player, game.control_mode);
    try std.testing.expectEqual(saved.id, game.blueprint_tool.preview.?.definition_id);
    try std.testing.expect(game.blueprint_tool.preview.?.generation > 0);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
    game.updateBlueprintTool();
    try std.testing.expect(game.blueprint_tool.preview.?.origin != null);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .b, .mods = .{} }));
    game.cancelBlueprintChooser();
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
}

test "Escape opens the game menu before capture starts and after discarding a selection" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    inline for (.{ true, false }) |menu_pauses_game| {
        game.menu_pauses_game = menu_pauses_game;
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .z, .mods = .{} }));
        game.blueprint_tool.press.press(.key);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
        try std.testing.expectEqual(.menu, game.overlay);
        try std.testing.expectEqual(.none, game.blueprint_tool.mode);
        try std.testing.expectEqual(null, game.blueprint_tool.press.requested);
        try std.testing.expect(fixture.engine.gameplay_input_blocked);
        try std.testing.expectEqual(menu_pauses_game, fixture.engine.paused);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
        try std.testing.expectEqual(.none, game.overlay);
        try std.testing.expect(!fixture.engine.gameplay_input_blocked and !fixture.engine.paused);

        try std.testing.expect(handleUIKeyPress(game, .{ .key = .z, .mods = .{} }));
        game.blueprint_tool.selection.setAnchor(game.layout(), StreamingTest.toolTarget(), fixture.camera.position);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
        try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
        try std.testing.expectEqual(.anchor, game.blueprint_tool.selection.stage);
        try std.testing.expectEqual(null, game.blueprint_tool.selection.bounds);
        try std.testing.expectEqual(.none, game.overlay);
        try std.testing.expect(!fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
        try std.testing.expectEqual(.menu, game.overlay);
        try std.testing.expectEqual(.none, game.blueprint_tool.mode);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    }
}

test "opening blueprint name entry with held Enter waits for release before accepting another Enter" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    zgui.io.setDisplaySize(1280, 720);
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    inline for (.{ zglfw.Key.enter, .kp_enter }) |key| {
        const gui_key: zgui.Key = if (key == .enter) .enter else .keypad_enter;
        game.enterBlueprintCapture();
        const compiled = try blueprint.compile(std.testing.allocator, .{ .size = .{ 1, 1, 1 }, .cells = &.{.dirt} }, .{ .horizontal_limit = blueprint.horizontalLimit(game.layout()) });
        game.blueprint_tool.candidate = compiled.valid;
        game.blueprint_tool.selection.stage = .ready;
        try std.testing.expect(handleUIKeyPress(game, .{ .key = key, .mods = .{} }));
        zgui.io.addKeyEvent(gui_key, true);
        // Holding the opening press beyond ImGui's repeat delay must not submit.
        for (0..30) |_| {
            zgui.newFrame();
            _ = game.drawBlueprintUI();
            zgui.render();
            try std.testing.expectEqual(blueprint_capture.Stage.naming, game.blueprint_tool.selection.stage);
            try std.testing.expectEqual(null, game.blueprint_tool.error_message);
        }
        zgui.io.addKeyEvent(gui_key, false);
        for (0..2) |_| {
            zgui.newFrame();
            _ = game.drawBlueprintUI();
            zgui.render();
        }
        try std.testing.expect(!game.blueprint_tool.name_focus);
        zgui.io.addKeyEvent(gui_key, true);
        zgui.newFrame();
        _ = game.drawBlueprintUI();
        zgui.render();
        // A separate Enter now submits the name through the dialog normally.
        try std.testing.expectEqualStrings("Enter a nonempty blueprint name.", game.blueprint_tool.error_message.?);
        zgui.io.addKeyEvent(gui_key, false);
        game.leaveBlueprintTool();
        zgui.newFrame();
        zgui.render();
    }
}

test "late blueprint save and apply results cannot reset a newer tool or close map" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.enterBlueprintCapture();
    const old_generation = game.blueprint_tool.selection.generation;
    game.blueprint_tool.save = .{ .request_id = 77, .generation = old_generation };
    game.discardBlueprintDraft();
    const current_generation = game.blueprint_tool.selection.generation;
    game.acceptBlueprintResult(.{ .request_id = 77, .kind = .save, .status = .success });
    try std.testing.expectEqual(current_generation, game.blueprint_tool.selection.generation);
    try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
    try std.testing.expectEqual(null, game.blueprint_tool.save);
    game.blueprint_tool.apply = .{ .request_id = 78, .generation = 10 };
    game.leaveBlueprintTool();
    game.setOverlay(.world_map);
    game.acceptBlueprintResult(.{ .request_id = 78, .kind = .apply, .status = .success });
    try std.testing.expectEqual(.world_map, game.overlay);
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
    try std.testing.expectEqual(null, game.blueprint_tool.apply);
    try std.testing.expect(game.blueprint_tool.status != null);
}

test "terminal blueprint save rejection retains its error and allows capture restart" {
    for ([_]@FieldType(world_data_service.BlueprintResult, "status"){ .resource_exhausted, .invalid }) |status| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        game.enterBlueprintCapture();
        game.blueprint_tool.selection.anchor = .{ 1, 1, 5 };
        game.blueprint_tool.selection.bounds = .{ .min = .{ 1, 1, 5 }, .max = .{ 2, 1, 5 } };
        // Successful submission has transferred the candidate and left no helper job.
        game.blueprint_tool.selection.stage = .validating;
        const selection = game.blueprint_tool.selection;
        game.blueprint_tool.save = .{ .request_id = 77, .generation = selection.generation };
        game.blueprint_tool.setStatus(game.engine.real_time, "Saving blueprint...", math.inf(f64));
        // An unrelated response must not end the tracked save or change its draft.
        game.acceptBlueprintResult(.{ .request_id = 76, .kind = .save, .status = status });
        try std.testing.expectEqual(@as(u64, 77), game.blueprint_tool.save.?.request_id);
        try std.testing.expectEqualDeep(selection, game.blueprint_tool.selection);
        try std.testing.expectEqual(null, game.blueprint_tool.error_message);
        try game.blueprint_tool.results.append(std.testing.allocator, .{ .request_id = 77, .kind = .save, .status = status });
        game.resolveBlueprintResults();
        const message = if (status == .resource_exhausted) "Blueprint library capacity was reached; this blueprint was not saved." else "Blueprint save was rejected; no blueprint was published.";
        try std.testing.expectEqual(@as(usize, 0), game.blueprint_tool.results.items.len);
        try std.testing.expectEqual(null, game.blueprint_tool.save);
        try std.testing.expectEqual(null, game.blueprint_tool.candidate);
        try std.testing.expectEqual(null, game.blueprint_tool.helper);
        try std.testing.expectEqual(blueprint_capture.Stage.invalid, game.blueprint_tool.selection.stage);
        try std.testing.expectEqual(selection.generation, game.blueprint_tool.selection.generation);
        try std.testing.expectEqualDeep(selection.bounds, game.blueprint_tool.selection.bounds);
        try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
        try std.testing.expectEqualStrings(message, game.blueprint_tool.error_message.?);
        try std.testing.expect(!fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
        fixture.engine.real_time += block_messages.action_error_duration;
        try std.testing.expectEqual(null, game.blueprint_tool.statusMessage(game.engine.real_time));
        game.updateBlueprintTool();
        try std.testing.expectEqual(blueprint_capture.Stage.invalid, game.blueprint_tool.selection.stage);
        try std.testing.expectEqualStrings(message, game.blueprint_tool.error_message.?);
        // A duplicate completion cannot erase the persistent failure or reset the tool.
        game.acceptBlueprintResult(.{ .request_id = 77, .kind = .save, .status = .success });
        try std.testing.expectEqual(blueprint_capture.Stage.invalid, game.blueprint_tool.selection.stage);
        try std.testing.expectEqualStrings(message, game.blueprint_tool.error_message.?);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
        try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
        try std.testing.expectEqual(.none, game.overlay);
        try std.testing.expectEqual(blueprint_capture.Stage.anchor, game.blueprint_tool.selection.stage);
        try std.testing.expect(game.blueprint_tool.selection.generation != selection.generation);
        try std.testing.expectEqual(null, game.blueprint_tool.selection.anchor);
        try std.testing.expectEqual(null, game.blueprint_tool.selection.bounds);
        try std.testing.expectEqual(null, game.blueprint_tool.error_message);
    }
}

test "late rejected blueprint saves preserve a newer name dialog and unrelated overlays" {
    for ([_]@FieldType(world_data_service.BlueprintResult, "status"){ .resource_exhausted, .invalid }) |status| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        game.enterBlueprintCapture();
        game.blueprint_tool.save = .{ .request_id = 77, .generation = game.blueprint_tool.selection.generation };
        game.discardBlueprintDraft();
        const compiled = try blueprint.compile(std.testing.allocator, .{ .size = .{ 1, 1, 1 }, .cells = &.{.dirt} }, .{ .horizontal_limit = blueprint.horizontalLimit(game.layout()) });
        game.blueprint_tool.candidate = compiled.valid;
        game.blueprint_tool.selection.stage = .naming;
        @memcpy(game.blueprint_tool.name[0..9], "New draft");
        game.blueprint_tool.error_message = "Keep this dialog error.";
        game.updateBlueprintInputBlock();
        const selection = game.blueprint_tool.selection;
        const name = game.blueprint_tool.name;
        const cells = game.blueprint_tool.candidate.?.definition.cells.ptr;
        game.acceptBlueprintResult(.{ .request_id = 77, .kind = .save, .status = status });
        try std.testing.expectEqual(null, game.blueprint_tool.save);
        try std.testing.expectEqualDeep(selection, game.blueprint_tool.selection);
        try std.testing.expectEqual(.capture, game.blueprint_tool.mode);
        try std.testing.expectEqualSlices(u8, &name, &game.blueprint_tool.name);
        try std.testing.expectEqual(cells, game.blueprint_tool.candidate.?.definition.cells.ptr);
        try std.testing.expectEqualStrings("Keep this dialog error.", game.blueprint_tool.error_message.?);
        try std.testing.expect(fixture.engine.gameplay_input_blocked);

        game.blueprint_tool.save = .{ .request_id = 78, .generation = selection.generation };
        game.leaveBlueprintTool();
        game.setOverlay(.world_map);
        game.acceptBlueprintResult(.{ .request_id = 78, .kind = .save, .status = status });
        try std.testing.expectEqual(null, game.blueprint_tool.save);
        try std.testing.expectEqual(.none, game.blueprint_tool.mode);
        try std.testing.expectEqual(.world_map, game.overlay);
        try std.testing.expectEqual(blueprint_capture.Stage.anchor, game.blueprint_tool.selection.stage);
        try std.testing.expectEqual(null, game.blueprint_tool.error_message);
        try std.testing.expect(fixture.engine.gameplay_input_blocked);
    }
}

test "client capture pins full source chunks and freezes optimistic view before helper" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const block = StreamingTest.toolTarget();
    const coords, _ = world_module.splitBlockCoords(block);
    try game.world.?.insertChunk(coords, WorldChunk.initEmpty());
    game.world.?.setBlockUnchecked(block, .stone);
    game.blueprint_tool.mode = .capture;
    game.blueprint_tool.selection.bounds = .{ .min = .{ block[0], block[1], block[2] }, .max = .{ block[0], block[1], block[2] } };
    game.blueprint_tool.selection.stage = .loading;
    game.prepareBlueprintSource();
    try std.testing.expectEqual(@as(usize, 1), game.blueprint_tool.source_chunks.items.len);
    game.refreshPinnedChunks();
    try std.testing.expect(game.pinned_chunks.contains(game.layout().encodeChunkCoords(coords)));
    game.updateBlueprintTool();
    try std.testing.expectEqual(blueprint_capture.Stage.validating, game.blueprint_tool.selection.stage);
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_tool.source_chunks.items.len);
    game.world.?.setBlockUnchecked(block, .sand);
    while (game.blueprint_tool.selection.stage == .validating) {
        game.updateBlueprintTool();
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(blueprint_capture.Stage.ready, game.blueprint_tool.selection.stage);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.crushed_stone, game.blueprint_tool.candidate.?.definition.cells[0]);
    try std.testing.expectEqual(@as(usize, 1), game.blueprint_tool.snapshot_bytes);
}

test "reference capture copies 320000 predicted cells with fifty retained source chunks" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 4 } });
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.blueprint_tool.mode = .capture;
    game.blueprint_tool.selection.bounds = .{ .min = .{ 31, 31, 31 }, .max = .{ 130, 130, 62 } };
    game.blueprint_tool.selection.stage = .loading;
    game.prepareBlueprintSource();
    try std.testing.expectEqual(@as(usize, 50), game.blueprint_tool.source_chunks.items.len);
    for (game.blueprint_tool.source_chunks.items) |id| try game.world.?.insertChunk(layout.decodeChunkId(id), WorldChunk.initEmpty());
    game.world.?.setBlockUnchecked(.{ 31, 31, 31 }, .stone);
    game.updateBlueprintTool();
    try std.testing.expectEqual(blueprint_capture.Stage.validating, game.blueprint_tool.selection.stage);
    try std.testing.expectEqual(@as(usize, 320_000), game.blueprint_tool.snapshot_bytes);
    try std.testing.expectEqual(@as(usize, 50), game.blueprint_tool.source_peak);
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_tool.source_chunks.items.len);
    while (game.blueprint_tool.selection.stage == .validating) {
        game.updateBlueprintTool();
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(blueprint_capture.Stage.ready, game.blueprint_tool.selection.stage);
    std.debug.print("blueprint client reference: cells=320000 source_chunks=50 one_pass_copy_ms={d:.3} snapshot_bytes={d} mode={s}\n", .{ @as(f64, @floatFromInt(game.blueprint_tool.copy_ns)) / std.time.ns_per_ms, game.blueprint_tool.snapshot_bytes, @tagName(@import("builtin").mode) });
}

test "blueprint success waits for matching authoritative package publication" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.enterBlueprintCapture();
    game.blueprint_tool.selection.stage = .validating;
    game.blueprint_tool.save = .{ .request_id = 77, .generation = game.blueprint_tool.selection.generation };
    try game.blueprint_tool.results.append(std.testing.allocator, .{ .request_id = 77, .kind = .save, .status = .success, .definition_id = 41 });
    game.resolveBlueprintResults();
    try std.testing.expectEqual(@as(usize, 1), game.blueprint_tool.results.items.len);
    try std.testing.expect(game.blueprint_tool.save != null);
    try std.testing.expectEqual(blueprint_capture.Stage.validating, game.blueprint_tool.selection.stage);
    const runtime = @import("blueprint_runtime.zig");
    var definition: runtime.SavedDefinition = .{ .id = 41, .owner = 1, .name = try std.testing.allocator.dupe(u8, "Ordered"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try std.testing.allocator.dupe(voxel_chunk_module.BlockType, &.{.dirt}), .target_count = 1 } };
    defer definition.deinit(std.testing.allocator);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = definition }});
    game.resolveBlueprintResults();
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_tool.results.items.len);
    try std.testing.expectEqual(null, game.blueprint_tool.save);
    try std.testing.expectEqual(blueprint_capture.Stage.anchor, game.blueprint_tool.selection.stage);

    game.blueprint_tool.mode = .preview;
    game.blueprint_tool.preview = .{ .definition_id = 41, .generation = 10 };
    game.blueprint_tool.apply = .{ .request_id = 78, .generation = 10 };
    try game.blueprint_tool.results.append(std.testing.allocator, .{ .request_id = 78, .kind = .apply, .status = .success, .definition_id = 41, .instance_id = 45 });
    game.resolveBlueprintResults();
    try std.testing.expectEqual(@as(usize, 1), game.blueprint_tool.results.items.len);
    try std.testing.expectEqual(.preview, game.blueprint_tool.mode);
    var instance = try game.world.?.blueprints.prepareInstance(std.testing.allocator, game.layout(), 45, 41, 1, .{ 3, 3, 3 }, 0);
    defer instance.deinit(std.testing.allocator);
    try game.world.?.applyBlueprintChanges(&.{.{ .instance = instance }});
    game.resolveBlueprintResults();
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_tool.results.items.len);
    try std.testing.expectEqual(null, game.blueprint_tool.apply);
    try std.testing.expectEqual(.none, game.blueprint_tool.mode);
}

test "quick blueprint key and mouse presses survive release before the next frame" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.enterBlueprintCapture();
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .e, .mods = .{} }));
    handleKeyRelease(game, .{ .key = .e, .mods = .{} });
    try std.testing.expectEqual(BlueprintTool.Press.Source.key, game.blueprint_tool.press.requested.?);
    try std.testing.expect(!game.blueprint_tool.press.key_down);
    game.blueprint_tool.press.requested = null;
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    handleMouseButtonRelease(game, .{ .button = .left, .mods = .{} });
    try std.testing.expectEqual(BlueprintTool.Press.Source.mouse, game.blueprint_tool.press.requested.?);
    try std.testing.expect(!game.blueprint_tool.press.mouse_down);
    game.discardBlueprintDraft();
    try std.testing.expectEqual(null, game.blueprint_tool.press.requested);
}

test "work frames draw ordinary quarry and wrapped cut bounds alongside the active draft" {
    const a = std.testing.allocator;
    const stream = regional_job_client.stream;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const camera = &fixture.camera;
    camera.updatePosition(.{ -127.5, 0.5, 0.5 });
    camera.clip_from_world_chunked = zmath.identity();
    camera.clip_from_world_chunked[0][0] = 0.15;
    camera.clip_from_world_chunked[1] = .{ 0, 0.02, 0.01, 0 };
    camera.clip_from_world_chunked[2] = .{ 0, 0.12, 0, 0 };
    camera.clip_from_world_chunked[3] = .{ 0, 0, 0.5, 1 };
    const clip = camera.clip_from_world_chunked;
    const quarry: extraction_stream.Record = .{ .id = 1, .bounds = .{ .min = .{ 4, 136, 128 }, .size = .{ 2, 2, 2 } } };
    const coords: ChunkCoords = .{ 0, 4, 4 };
    const region = layout.encodeChunkCoords(coords);
    const west: ChunkCoords = .{ 7, 4, 4 };
    const duplicate = layout.encodeChunkCoords(west);
    // Permanent quarry metadata with no extraction cells, as for exhaustion.
    try world.installExtractionClaims(region, &.{quarry});
    try world.installExtractionClaims(duplicate, &.{quarry});
    const target: [3]u32 = .{ 0, 132, 128 };
    try world.insertChunk(coords, WorldChunk.initEmpty());
    world.setBlockUnchecked(target, .stone);
    const hit_before = game.blockHitInReach() orelse return error.MissingBlockHit;
    try std.testing.expectEqual(target, hit_before.block);
    const cut_box: extraction_zone.Bounds = .{ .min = .{ 254, 129, 64 }, .size = .{ 5, 4, 128 } };
    const order: world_data_service.tree_cut_orders.Order = .{
        .id = 1,
        .selection = .{ .bounds = cut_box, .first = .{ 254, 129 } },
        .targets = &.{},
        .limit = 2,
        .pending = 1,
        .active = 1,
        .food_waiters = 1,
    };
    const root: [3]u32 = .{ 1, 132, 128 };
    const paid: world_data_service.tree_cut_orders.PaidCut = .{
        .ref = .{ .order = 1, .rank = 0 },
        .instance = .{ .root = root, .lifetime = 1 },
        .timing = try .at(.{}),
    };
    var index: stream.Index = .{};
    defer index.deinit(a);
    try index.watch(a, region);
    try index.watch(a, duplicate);
    try index.upsertCutOrder(a, &layout, .fromCutOrder(7, order));
    try index.upsertFlight(a, &layout, .fromLumberjack(7, paid));
    const Feed = struct {
        fn send(g: *Game, from: *const stream.Index, key: u32, token: u64, cursor: *stream.Cursor) !void {
            var package: world_data_service.ResponsePackage = .{
                .world_session = 7,
                .regional_time = .{ .time = .{ .milliseconds = 15_000 }, .paused = true },
            };
            defer package.deinit(g.allocator);
            const update = try from.publication(g.allocator, key, token, cursor.*);
            package.regional_jobs.append(g.allocator, update) catch |err| {
                update.deinit(g.allocator);
                return err;
            };
            cursor.* = update.cursor;
            try std.testing.expect(g.applyPackage(&package));
        }
    };
    try fixture.subscribe(coords, 7, .blocks);
    const stamp: construction_stream.GeometryStamp = .{ .subscription_id = 7, .composition_revision = 1 };
    try std.testing.expect(try game.construction_cache.installChunk(a, region, stamp, .{ .revision = 1 }));
    try fixture.subscribe(west, 8, .surface);
    var cursor: stream.Cursor = .{};
    var west_cursor: stream.Cursor = .{};
    try Feed.send(game, &index, region, 7, &cursor);
    try Feed.send(game, &index, duplicate, 8, &west_cursor);
    game.buildBlueprintRenderInstances();
    const rail_count = blueprint_renderer.frame_instance_count;
    try std.testing.expectEqual(blueprint_renderer.FrameDraw{ .start = 0, .count = 2 * rail_count }, game.confirmed_work_frames.?);
    const instances = game.blueprint_render_instances.items;
    try std.testing.expectEqual(@backingInt(blueprint_renderer.FrameStyle.yellow), instances[0].material[1]);
    try std.testing.expectEqual(@backingInt(blueprint_renderer.FrameStyle.green), instances[rail_count].material[1]);
    try std.testing.expectApproxEqAbs(@as(f32, -2), instances[rail_count].position[0], 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 128), instances[2 * rail_count - 1].scale[2], 0.05);
    try std.testing.expectEqual(2 * rail_count + blueprint_renderer.lumberjack_max_instances, instances.len);
    try std.testing.expectEqual(@as(?block_targeting.Hit, hit_before), game.blockHitInReach());
    const frustum = @import("engine").frustum.Frustum.init(camera.clip_from_world_chunked);
    try std.testing.expect(!blueprint_renderer.frameVisible(camera, &frustum, .{ 4, 136, 128 }, quarry.bounds.size, 1));
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), instances[instances.len - 1].scale[2], 0.001);

    game.extraction_draft.stage = .ready;
    game.extraction_draft.bounds = .{ .min = .{ 1, 132, 129 }, .size = .{ 1, 1, 1 } };
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(?u32, 0), game.blueprint_selection_frame_start);
    try std.testing.expectEqual(@backingInt(blueprint_renderer.FrameStyle.draft), game.blueprint_render_instances.items[0].material[1]);
    try std.testing.expectEqual(blueprint_renderer.FrameDraw{ .start = rail_count, .count = 2 * rail_count }, game.confirmed_work_frames.?);
    try std.testing.expect(game.blueprint_render_instances.items[0].scale[1] > game.blueprint_render_instances.items[rail_count].scale[1]);

    var stopped = order;
    stopped.mode = .stopped;
    try index.upsertCutOrder(a, &layout, .fromCutOrder(7, stopped));
    var stopped_quarry = quarry;
    stopped_quarry.enabled = false;
    stopped_quarry.mode_revision += 1;
    world.acceptQuarryRecord(stopped_quarry);
    try Feed.send(game, &index, region, 7, &cursor);
    game.extraction_draft.leave();
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(2 * rail_count, game.confirmed_work_frames.?.count);
    for (game.blueprint_render_instances.items[0 .. 2 * rail_count]) |rail| {
        try std.testing.expectEqual(@backingInt(blueprint_renderer.FrameStyle.gray), rail.material[1]);
    }
    camera.clip_from_world_chunked[3][0] = -100;
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(null, game.confirmed_work_frames);
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_render_instances.items.len);

    camera.clip_from_world_chunked = clip;
    const cut_identity: stream.Identity = .{ .world_session = 7, .id = 1, .kind = .cut_order };
    try index.cancelCutOrder(a, cut_identity);
    try Feed.send(game, &index, region, 7, &cursor);
    const cut_row = game.regional_jobs.jobs.get(cut_identity).?;
    try std.testing.expectEqual(@as(usize, 1), cut_row.references);
    try std.testing.expectEqual(null, cut_row.activeCutOrder());
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(rail_count, game.confirmed_work_frames.?.count);
    try std.testing.expectEqual(rail_count + blueprint_renderer.lumberjack_max_instances, game.blueprint_render_instances.items.len);
}

test "extraction draft targets the surface, keeps anchor height, and renders buried depth" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    const left: MouseButtonParams = .{ .button = .left, .mods = .{} };
    const anchor = StreamingTest.toolTarget();
    const endpoint = [3]u32{ anchor[0] + 4, anchor[1] + 4, anchor[2] + 2 };
    try StreamingTest.chooseWorkTool(game, .quarry);
    handleMouseButtonPress(game, left);
    handleMouseButtonRelease(game, left);
    game.updateExtractionTool();
    try std.testing.expectEqual(anchor, game.extraction_draft.anchor.?);

    fixture.camera.updatePosition(.{ 4.5, 7.5, 5 });
    fixture.camera.updateView(zmath.rotationX(math.pi / 2.0));
    try std.testing.expectEqual(null, game.extractionSurfaceTarget());
    try std.testing.expectEqual([2]i64{ endpoint[0], endpoint[1] }, game.extractionEndpoint(anchor).?);
    game.world.?.setBlockUnchecked(endpoint, .stone);
    try std.testing.expectEqual(endpoint, game.extractionSurfaceTarget().?);
    handleMouseButtonPress(game, left);
    handleMouseButtonRelease(game, left);
    game.updateExtractionTool();
    try std.testing.expectEqual(.depth, game.extraction_draft.stage);
    try std.testing.expectEqualDeep(extraction_zone.Bounds{ .min = anchor, .size = .{ 5, 5, 1 } }, game.extraction_draft.bounds.?);

    // Depth changes independently of a target or any look movement.
    game.player = PlayerController.init(std.testing.allocator, .{ 4.5, 7.5, 5 });
    const pitch = game.player.?.pitch;
    fixture.input.cursor_position_delta = .{ 25, 7 * ExtractionDraft.pixels_per_block };
    game.updateGameplay(false);
    game.updateExtractionTool();
    try std.testing.expectEqual(pitch, game.player.?.pitch);
    try std.testing.expectEqual(@as(f32, 0), game.player.?.yaw);
    const buried = game.extraction_draft.bounds.?;
    try std.testing.expectEqual([3]u32{ 5, 5, 8 }, buried.size);
    try std.testing.expectEqual(anchor[2], buried.min[2] + buried.size[2] - 1);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(?u32, 0), game.blueprint_selection_frame_start);
    try std.testing.expectEqual(blueprint_renderer.frame_instance_count, game.blueprint_render_instances.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 8.065), game.blueprint_render_instances.items[8].scale[2], 0.001);
    fixture.input.cursor_position_delta = .{ 0, -7 * ExtractionDraft.pixels_per_block };
    handleMouseButtonPress(game, left);
    handleMouseButtonRelease(game, left);
    game.updateExtractionTool();
    try std.testing.expectEqual(.ready, game.extraction_draft.stage);
    try std.testing.expectEqual(@as(u32, 1), game.extraction_draft.bounds.?.size[2]);
}

test "extraction draft keeps WASD movement and stage-specific mouse controls through normal input" {
    const left: MouseButtonParams = .{ .button = .left, .mods = .{} };
    for ([_]ExtractionDraft.Stage{ .anchor, .footprint, .depth, .ready }, 0..) |stage, clicks| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        try StreamingTest.chooseWorkTool(game, .quarry);
        for (0..clicks) |_| {
            handleMouseButtonPress(game, left);
            handleMouseButtonRelease(game, left);
            game.updateExtractionTool();
        }
        try std.testing.expectEqual(stage, game.extraction_draft.stage);
        game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
        game.player.?.applyCamera(&fixture.camera);
        fixture.engine.frame_delta = 0.1;
        for ([_]struct { key: zglfw.Key, axis: usize, direction: f64 }{
            .{ .key = .w, .axis = 1, .direction = 1 },
            .{ .key = .s, .axis = 1, .direction = -1 },
            .{ .key = .d, .axis = 0, .direction = 1 },
            .{ .key = .a, .axis = 0, .direction = -1 },
        }) |movement| {
            const before = game.player.?.position;
            const key: KeyParams = .{ .key = movement.key, .mods = .{} };
            try fixture.input.pressed_keys.put(key.key, {});
            try std.testing.expect(!handleUIKeyPress(game, key));
            handleKeyPress(game, key);
            fixture.engine.time += fixture.engine.frame_delta;
            game.updateGameplay(false);
            game.updateExtractionTool();
            var expected: [3]f64 = before;
            expected[movement.axis] += movement.direction * player_module.walk_speed * fixture.engine.frame_delta;
            inline for (0..3) |axis| try std.testing.expectApproxEqAbs(expected[axis], game.player.?.position[axis], 0.000001);
            try fixture.input.release_queue.put(key.key, {});
            handleKeyRelease(game, key);
            fixture.input.flushQueue();
        }
        try std.testing.expect(!fixture.engine.gameplay_input_blocked);
        try std.testing.expectEqual(.always, fixture.input.cursor_capture);

        const bounds = game.extraction_draft.bounds;
        fixture.engine.frame_delta = 0;
        fixture.input.cursor_position_delta = .{ 12, 24 };
        game.updateGameplay(false);
        game.updateExtractionTool();
        if (stage == .depth) {
            try std.testing.expectEqual(@as(f32, 0), game.player.?.yaw);
            try std.testing.expectEqual(@as(f32, 0), game.player.?.pitch);
            const deeper = game.extraction_draft.bounds.?;
            try std.testing.expectEqual(@as(u32, 3), deeper.size[2]);
            try std.testing.expectEqual(bounds.?.min[2], deeper.min[2] + deeper.size[2] - 1);
            try std.testing.expectEqual(bounds.?.size[0], deeper.size[0]);
            try std.testing.expectEqual(bounds.?.size[1], deeper.size[1]);
        } else {
            try std.testing.expect(game.player.?.yaw != 0 and game.player.?.pitch != 0);
            if (stage == .ready) try std.testing.expectEqualDeep(bounds, game.extraction_draft.bounds);
        }

        // Selection continues to own tools and mode/overlay changes.
        for ([_]zglfw.Key{ .e, .q, .m, .z, .b, .tab, .x, .one }) |key| {
            const params: KeyParams = .{ .key = key, .mods = .{} };
            try std.testing.expect(handleUIKeyPress(game, params));
            handleKeyPress(game, params);
        }
        handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
        try std.testing.expectEqual(.player, game.control_mode);
        try std.testing.expectEqual(.none, game.overlay);
        try std.testing.expectEqual(.none, game.blueprint_tool.mode);
        try std.testing.expectEqual(null, game.warehouse_tool.dialog);
        try std.testing.expectEqual(null, game.block_interaction.requested);
        try std.testing.expectEqual(null, game.block_interaction.holding);
        try std.testing.expectEqual(@as(usize, 0), game.tool_commands.items.len);
        try std.testing.expectEqual(@as(usize, 0), game.world.?.pending_operations.items.len);
    }
}

test "extraction draft preserves quick-tap and held Space jumps and discards edges on focus loss" {
    const left: MouseButtonParams = .{ .button = .left, .mods = .{} };
    for ([_]ExtractionDraft.Stage{ .anchor, .footprint, .depth, .ready }, 0..) |stage, clicks| {
        for ([_]bool{ false, true }) |held| {
            var fixture: StreamingTest = .{};
            fixture.init();
            defer fixture.deinit();
            try fixture.preparePlayerToolTest();
            const game = &fixture.game;
            try StreamingTest.chooseWorkTool(game, .quarry);
            for (0..clicks) |_| {
                handleMouseButtonPress(game, left);
                handleMouseButtonRelease(game, left);
                game.updateExtractionTool();
            }
            try std.testing.expectEqual(stage, game.extraction_draft.stage);
            game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
            const space: KeyParams = .{ .key = .space, .mods = .{} };
            try std.testing.expect(!handleUIKeyPress(game, space));
            handleKeyPress(game, space);
            if (held) try fixture.input.pressed_keys.put(.space, {}) else handleKeyRelease(game, space);
            fixture.engine.frame_delta = 0.1;
            fixture.engine.time = fixture.engine.frame_delta;
            game.updateGameplay(false);
            try std.testing.expectApproxEqAbs(player_module.jump_speed * 0.1 - 0.5 * player_module.gravity * 0.1 * 0.1, game.player.?.position[2], 0.000001);
            try std.testing.expect(!game.jump_requested);
            const jumped = game.player.?.position;
            handleKeyPress(game, space);
            fixture.input.focused = false;
            game.updateGameplay(false);
            try std.testing.expect(!game.jump_requested);
            try std.testing.expectEqualDeep(jumped, game.player.?.position);
            fixture.input.focused = true;
            fixture.input.focus_changed = true;
            game.updateGameplay(false);
            try std.testing.expectEqualDeep(jumped, game.player.?.position);
            fixture.input.focus_changed = false;
            for (0..20) |_| {
                fixture.engine.time += fixture.engine.frame_delta;
                game.updateGameplay(false);
            }
            try std.testing.expect(game.player.?.grounded);
            try std.testing.expectApproxEqAbs(@as(f64, 0), game.player.?.position[2], 0.000001);
            try std.testing.expectEqual(@as(f64, 0), game.player.?.vertical_velocity);
        }
    }
}

test "extraction draft cancellation preserves held walking climbing and a queued jump" {
    for ([_]bool{ false, true }) |held| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        const game = &fixture.game;
        try StreamingTest.chooseWorkTool(game, .quarry);
        game.player = PlayerController.init(std.testing.allocator, .{ 1.5, 0.5, 0 });
        try fixture.input.pressed_keys.put(.w, {});
        const space: KeyParams = .{ .key = .space, .mods = .{} };
        try std.testing.expect(!handleUIKeyPress(game, space));
        handleKeyPress(game, space);
        if (held) {
            try fixture.input.pressed_keys.put(.space, {});
            fixture.engine.frame_delta = player_module.climb_hold_seconds + 0.05;
            fixture.engine.time = fixture.engine.frame_delta;
            game.updateGameplay(false);
            try std.testing.expect(game.player.?.auto_climb);
        } else handleKeyRelease(game, space);
        const before = game.player.?.position;
        const velocity = if (held) game.player.?.vertical_velocity else player_module.jump_speed;
        const held_seconds = game.player.?.space_held_seconds;
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
        try std.testing.expect(!game.extraction_draft.active());
        try std.testing.expectEqual(!held, game.jump_requested);
        try std.testing.expectEqual(held, game.player.?.auto_climb);
        try std.testing.expectEqual(held_seconds, game.player.?.space_held_seconds);
        fixture.engine.frame_delta = 0.1;
        fixture.engine.time += fixture.engine.frame_delta;
        game.updateGameplay(false);
        try std.testing.expectApproxEqAbs(before[1] + player_module.walk_speed * 0.1, game.player.?.position[1], 0.000001);
        try std.testing.expectApproxEqAbs(before[2] + velocity * 0.1 - 0.5 * player_module.gravity * 0.1 * 0.1, game.player.?.position[2], 0.000001);
        if (held) {
            try std.testing.expect(game.player.?.auto_climb);
            try std.testing.expectApproxEqAbs(held_seconds + 0.1, game.player.?.space_held_seconds, 0.000001);
        }
    }
}

test "extraction confirmation captures movement and jump edges while physics continues without replay" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    const space: KeyParams = .{ .key = .space, .mods = .{} };
    const escape: KeyParams = .{ .key = .escape, .mods = .{} };
    try StreamingTest.chooseWorkTool(game, .quarry);
    game.extraction_draft.stage = .ready;
    game.extraction_draft.bounds = .{ .min = StreamingTest.toolTarget(), .size = .{ 1, 1, 1 } };
    const bounds = game.extraction_draft.bounds;
    game.player = PlayerController.init(std.testing.allocator, .{ 0.5, 0.5, 0 });
    try fixture.input.pressed_keys.put(.w, {});
    try fixture.input.pressed_keys.put(.space, {});
    try std.testing.expect(!handleUIKeyPress(game, space));
    handleKeyPress(game, space);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .enter, .mods = .{} }));
    try std.testing.expect(fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
    try std.testing.expectEqual(.never, fixture.input.cursor_capture);
    try std.testing.expect(!game.jump_requested);
    for ([_]zglfw.Key{ .w, .a, .s, .d, .space }) |key| {
        const params: KeyParams = .{ .key = key, .mods = .{} };
        try std.testing.expect(handleUIKeyPress(game, params));
        handleKeyPress(game, params);
    }
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    handleMouseButtonRelease(game, .{ .button = .left, .mods = .{} });
    fixture.input.cursor_position_delta = .{ 20, 30 };
    fixture.engine.frame_delta = 0.1;
    fixture.engine.time = fixture.engine.frame_delta;
    game.updateGameplay(false);
    game.updateExtractionTool();
    try std.testing.expectEqualDeep(Position{ 0.5, 0.5, 0 }, game.player.?.position);
    try std.testing.expectEqual(@as(f32, 0), game.player.?.yaw);
    try std.testing.expectEqual(@as(f32, 0), game.player.?.pitch);
    try std.testing.expectEqualDeep(bounds, game.extraction_draft.bounds);
    // Releasing movement inside the dialog must take effect on return to the box.
    try fixture.input.release_queue.put(.w, {});
    try fixture.input.release_queue.put(.space, {});
    handleKeyRelease(game, space);
    try std.testing.expect(handleUIKeyPress(game, escape));
    try std.testing.expectEqual(.ready, game.extraction_draft.stage);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    try std.testing.expectEqual(.always, fixture.input.cursor_capture);
    try std.testing.expectEqualDeep([2]f32{ 0, 0 }, fixture.input.cursor_position_delta);
    fixture.engine.time += fixture.engine.frame_delta;
    game.updateGameplay(false);
    try std.testing.expectEqualDeep(Position{ 0.5, 0.5, 0 }, game.player.?.position);
    try std.testing.expect(!game.jump_requested);
    // Gravity remains live while confirmation owns the controls.
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .enter, .mods = .{} }));
    game.player.?.position[2] = 0.5;
    fixture.engine.time += fixture.engine.frame_delta;
    game.updateGameplay(false);
    try std.testing.expectApproxEqAbs(@as(f64, 0.45), game.player.?.position[2], 0.000001);
    try std.testing.expectEqual(null, game.block_interaction.holding);
    try std.testing.expectEqual(@as(usize, 0), game.world.?.pending_operations.items.len);
}

test "extraction draft cancels ordinary holds and consumes E and Mouse1 until release" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    const e: KeyParams = .{ .key = .e, .mods = .{} };
    const escape: KeyParams = .{ .key = .escape, .mods = .{} };
    const left: MouseButtonParams = .{ .button = .left, .mods = .{} };
    for ([_]player_interaction.Source{ .key, .mouse }) |source| {
        if (source == .key) handleKeyPress(game, e) else handleMouseButtonPress(game, left);
        game.updateBlockTool();
        try std.testing.expect(game.block_interaction.holding != null);
        try StreamingTest.chooseWorkTool(game, .quarry);
        try std.testing.expectEqual(null, game.block_interaction.holding);
        try std.testing.expect(handleUIKeyPress(game, escape));
        if (source == .key) handleKeyPress(game, e) else handleMouseButtonPress(game, left);
        game.updateBlockTool();
        try std.testing.expectEqual(null, game.block_interaction.holding);
        try std.testing.expectEqual(null, game.block_interaction.pending);
        if (source == .key) {
            handleKeyRelease(game, e);
            handleKeyPress(game, e);
        } else {
            handleMouseButtonRelease(game, left);
            handleMouseButtonPress(game, left);
        }
        game.updateBlockTool();
        try std.testing.expect(game.block_interaction.holding != null);
        handleKeyRelease(game, e);
        handleMouseButtonRelease(game, left);
    }

    game.block_interaction.pending = .{ .request_id = 77 };
    try StreamingTest.chooseWorkTool(game, .quarry);
    game.extraction_draft.stage = .ready;
    game.extraction_draft.bounds = .{ .min = StreamingTest.toolTarget(), .size = .{ 1, 1, 1 } };
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .enter, .mods = .{} }));
    try std.testing.expect(game.engine.gameplay_input_blocked);
    try std.testing.expect(handleUIKeyPress(game, e));
    try std.testing.expect(handleExtractionMousePress(game, left));
    try fixture.apply(&.{.{
        .coords = game.layout().origin_chunk,
        .subscription_id = 0,
        .operation = .{ .request_id = 77, .status = .success, .player_inventory = .{ .player_id = game.player_id, .material = .dirt } },
        .data = .acknowledgement,
    }});
    try std.testing.expectEqual(.dirt, game.block_interaction.inventory.?);
    try std.testing.expectEqual(null, game.block_interaction.pending);
    try std.testing.expect(handleUIKeyPress(game, escape));
    try std.testing.expectEqual(.ready, game.extraction_draft.stage);
    try std.testing.expect(!game.engine.gameplay_input_blocked);
    try std.testing.expect(handleUIKeyPress(game, escape));
    handleKeyPress(game, e);
    handleMouseButtonPress(game, left);
    try std.testing.expectEqual(null, game.block_interaction.requested);
    handleMouseButtonRelease(game, left);
    handleMouseButtonPress(game, left);
    try std.testing.expectEqual(.mouse, game.block_interaction.requested.?);
}

test "extraction draft stays unavailable to the spectator and confirmation draws within the display" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    zgui.io.setDisplaySize(560, 480);
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.control_mode = .spectator;
    const x: KeyParams = .{ .key = .x, .mods = .{} };
    try std.testing.expect(!handleUIKeyPress(game, x));
    handleKeyPress(game, x);
    try std.testing.expect(!game.extraction_menu_open and !game.extraction_draft.active());
    try std.testing.expectEqualDeep(BlockAction.remove, game.tool_commands.items[0]);
    game.control_mode = .player;
    try StreamingTest.chooseWorkTool(game, .quarry);
    game.extraction_draft.stage = .ready;
    game.extraction_draft.bounds = .{ .min = StreamingTest.toolTarget(), .size = .{ 5, 5, 8 } };
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .enter, .mods = .{} }));
    try std.testing.expect(game.extraction_draft.canSubmit());
    try std.testing.expectEqual(null, game.extraction_pending);
    for (0..2) |frame| {
        zgui.newFrame();
        game.drawExtractionUI(null, null, null, false);
        if (frame > 0) {
            _ = zgui.begin("Confirm quarry", .{});
            const position = zgui.getWindowPos();
            const size = zgui.getWindowSize();
            const screen = zgui.io.getDisplaySize();
            try std.testing.expect(position[0] >= 0 and position[1] >= 0);
            try std.testing.expect(position[0] + size[0] <= screen[0]);
            try std.testing.expect(position[1] + size[1] <= screen[1]);
            zgui.end();
        }
        zgui.render();
    }
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.ready, game.extraction_draft.stage);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expect(!game.extraction_draft.active());
    try std.testing.expectEqual(@as(usize, 0), game.world.?.pending_operations.items.len);
}

test "extraction draft submits only a confirmed selection and handles authority results" {
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_client = try service.createClient();
    const enter: KeyParams = .{ .key = .enter, .mods = .{} };
    const escape: KeyParams = .{ .key = .escape, .mods = .{} };
    const bounds: extraction_zone.Bounds = .{ .min = StreamingTest.toolTarget(), .size = .{ 5, 5, 8 } };
    for ([_]bool{ false, true }) |confirm| {
        try StreamingTest.chooseWorkTool(game, .quarry);
        game.extraction_draft.stage = .ready;
        game.extraction_draft.bounds = bounds;
        try std.testing.expect(handleUIKeyPress(game, enter));
        try std.testing.expectEqual(.confirmation, game.extraction_draft.stage);
        game.extraction_draft.budgets.max_cells = 199;
        game.submitExtractionZone();
        try std.testing.expectEqual(null, game.extraction_pending);
        try std.testing.expectEqual(.cell_budget, game.extraction_draft.issue.?);
        game.extraction_draft.budgets.max_cells = 200;
        if (!confirm) {
            try std.testing.expectEqual(null, game.extraction_pending);
            try std.testing.expect(handleUIKeyPress(game, escape));
            try std.testing.expect(handleUIKeyPress(game, escape));
            continue;
        }
        game.submitExtractionZone();
        try std.testing.expect(game.extraction_pending != null);
        for (0..5000) |_| {
            game.updateExtractionTool();
            if (game.extraction_pending == null) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expectEqual(null, game.extraction_pending);
        try std.testing.expectEqualStrings("Extraction zone created.", game.extraction_status.?);
        try std.testing.expectEqual(.inactive, game.extraction_draft.stage);
    }
}

test "extraction material rejection keeps the selected box and explains warehouse cargo" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const bounds: extraction_zone.Bounds = .{ .min = StreamingTest.toolTarget(), .size = .{ 2, 2, 2 } };
    game.extraction_draft.enter(.quarry);
    game.extraction_draft.stage = .confirmation;
    game.extraction_draft.bounds = bounds;
    game.extraction_pending = .{ .request_id = 17, .generation = game.extraction_draft.generation };
    game.acceptExtractionResult(.{ .request_id = 17, .status = .unsupported_material });
    try std.testing.expectEqual(null, game.extraction_pending);
    try std.testing.expectEqual(.confirmation, game.extraction_draft.stage);
    try std.testing.expectEqualDeep(bounds, game.extraction_draft.bounds.?);
    try std.testing.expectEqualStrings("The box contains material that cannot be mined into warehouse cargo. Choose a different box.", game.extraction_status.?);
}

test "extraction support refusal and inconclusive data outcomes keep the box with distinct diagnostics" {
    const Case = struct { status: @import("extraction_zone_commands.zig").Status, text: []const u8 };
    for ([_]Case{
        .{ .status = .would_remove_support, .text = "would leave an existing or planned construction unsupported" },
        .{ .status = .support_unproven, .text = "could not be proved within the validation limits" },
        .{ .status = .missing_data, .text = "support dependencies. Try again" },
        .{ .status = .resource_exhausted, .text = "ran out of resources" },
    }) |case| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        const bounds: extraction_zone.Bounds = .{ .min = StreamingTest.toolTarget(), .size = .{ 2, 2, 2 } };
        game.extraction_draft.enter(.quarry);
        game.extraction_draft.stage = .confirmation;
        game.extraction_draft.bounds = bounds;
        game.extraction_pending = .{ .request_id = 17, .generation = game.extraction_draft.generation };
        game.acceptExtractionResult(.{ .request_id = 17, .status = case.status });
        try std.testing.expectEqual(null, game.extraction_pending);
        try std.testing.expectEqual(.confirmation, game.extraction_draft.stage);
        try std.testing.expectEqualDeep(bounds, game.extraction_draft.bounds.?);
        try std.testing.expect(std.mem.indexOf(u8, game.extraction_status.?, case.text) != null);
    }
}

test "pending target placement preview uses the dedicated fulfillment identity" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareSupportedToolTest();
    const game = &fixture.game;
    const target = StreamingTest.toolTarget();
    const pending_cell = [3]u32{ target[0], target[1] - 1, target[2] };
    const runtime = @import("blueprint_runtime.zig");
    var definition: runtime.SavedDefinition = .{ .id = 1, .owner = 1, .name = try std.testing.allocator.dupe(u8, "Preview"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try std.testing.allocator.dupe(voxel_chunk_module.BlockType, &.{.planks}), .target_count = 1 } };
    defer definition.deinit(std.testing.allocator);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = definition }});
    var instance = try game.world.?.blueprints.prepareInstance(std.testing.allocator, game.layout(), 1, 1, 1, pending_cell, 0);
    defer instance.deinit(std.testing.allocator);
    try game.world.?.applyBlueprintChanges(&.{.{ .instance = instance }});
    var ordinary_calls: usize = 0;
    game.world.?.ordinary_preview_counter = &ordinary_calls;
    game.block_mode = .putting;
    game.selected_material = .planks;
    game.updateBlockFocus();
    try std.testing.expectEqualDeep(pending_cell, game.current_placement_preview.?.block);
    try std.testing.expectEqual(world_module.OperationStatus.success, game.current_placement_preview.?.result.status);
    try std.testing.expectEqual(@as(usize, 0), ordinary_calls);
    game.selected_material = .sand;
    game.updateBlockFocus();
    try std.testing.expectEqual(world_module.OperationStatus.inventory_mismatch, game.current_placement_preview.?.result.status);
    try std.testing.expectEqual(@as(usize, 0), ordinary_calls);
}

test "pending blueprint cell in front of a workbench wins placement in both control modes" {
    const a = std.testing.allocator;
    const runtime = @import("blueprint_runtime.zig");
    for ([_]bool{ true, false }) |is_player| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        const world = &game.world.?;
        const input = StreamingTest.toolTarget();
        const planned_cell = [3]u32{ input[0], input[1] - 2, input[2] };
        fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
        try world.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
        try fixture.supportSandPlacement(planned_cell);
        world.pending_operations.clearRetainingCapacity();
        const bench: workbench_stream.Identity = .{ .world_session = 91, .id = 1 };
        var buffer_state: workbench_production.State = .{ .recipe = .planks };
        try std.testing.expect(buffer_state.depositInput(.tree_trunk));
        _ = world.workbenches.acceptSession(bench.world_session);
        const coords, _ = world_module.splitBlockCoords(input);
        _ = try world.workbenches.installChunk(a, game.layout(), game.layout().encodeChunkCoords(coords), 1, 1, &.{.{
            .identity = bench,
            .revision = 1,
            .npc_food_available = true,
            .record = .{
                .id = bench.id,
                .geometry = .{ .middle = .{ input[0] + 2, input[1], input[2] }, .front = .south },
                .phase = .stopped,
                .production = buffer_state,
            },
        }});
        var definition: runtime.SavedDefinition = .{
            .id = 1,
            .owner = game.player_id,
            .name = try a.dupe(u8, "Log placement"),
            .definition = .{ .size = .{ 1, 1, 1 }, .cells = try a.dupe(voxel_chunk_module.BlockType, &.{.tree_trunk}), .target_count = 1 },
        };
        defer definition.deinit(a);
        try world.applyBlueprintChanges(&.{.{ .definition = definition }});
        var instance = try world.blueprints.prepareInstance(a, game.layout(), 1, 1, game.player_id, planned_cell, 0);
        defer instance.deinit(a);
        try world.applyBlueprintChanges(&.{.{ .instance = instance }});

        game.control_mode = if (is_player) .player else .spectator;
        game.block_mode = .removing;
        game.updateBlockFocus();
        try std.testing.expectEqual(input, fixture.scene.highlighted_block.?);
        handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
        try std.testing.expectEqual(bench, game.workbench_tool.dialog.?.identity);
        try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));

        game.block_mode = .putting;
        game.selected_material = .tree_trunk;
        if (is_player) game.block_interaction.inventory = .tree_trunk;
        game.updateBlockFocus();
        try std.testing.expectEqual(planned_cell, game.current_placement_preview.?.block);
        try std.testing.expectEqual(.success, game.current_placement_preview.?.result.status);
        handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
        game.updateBlockTool();
        if (is_player) {
            try std.testing.expectEqual(null, game.workbench_tool.hold);
            const hold = game.block_interaction.holding orelse return error.BlueprintPlacementHoldMissing;
            try std.testing.expectEqual(planned_cell, hold.operation.terrain.block);
            fixture.engine.frame_delta = player_interaction.placement_seconds;
            game.updateBlockTool();
            try std.testing.expectEqual(null, game.heldMaterial());
        }
        try std.testing.expectEqual(@as(usize, 1), world.pending_operations.items.len);
        const operation = world.pending_operations.items[0].operation;
        try std.testing.expectEqual(planned_cell, operation.block);
        try std.testing.expectEqual(instance.id, operation.blueprint.?.instance_id);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.tree_trunk, world.physicalBlock(planned_cell).?);
        try std.testing.expectEqualDeep(buffer_state, world.workbenches.record(bench).?.production);
    }
}

test "construction support gap invalidates cached placement success while its target remains known" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareSupportedToolTest();
    const game = &fixture.game;
    const world = &game.world.?;
    const target = StreamingTest.toolTarget();
    const placement = [3]u32{ target[0], target[1] - 1, target[2] };
    const support_coords = world_module.splitBlockCoords(.{ placement[0], placement[1], placement[2] - 1 })[0];
    const support_id = game.layout().encodeChunkCoords(support_coords);
    const runtime = @import("blueprint_runtime.zig");
    var saved: runtime.SavedDefinition = .{ .id = 1, .owner = 1, .name = try a.dupe(u8, "Support discovery"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try a.dupe(voxel_chunk_module.BlockType, &.{.planks}), .target_count = 1 } };
    defer saved.deinit(a);
    try world.applyBlueprintChanges(&.{.{ .definition = saved }});
    // The site is away from the ray and placement footprint, but shares the
    // lower support chunk whose completeness the physical reader requires.
    var instance = try world.blueprints.prepareInstance(a, game.layout(), 1, 1, 1, .{ target[0] + 8, target[1] + 8, target[2] - 1 }, 0);
    defer instance.deinit(a);
    try world.applyBlueprintChanges(&.{.{ .instance = instance }});
    const identity: construction_stream.Identity = .{ .world_session = 91, .id = 1, .lifetime = instance.lifetime };
    const cache = &game.construction_cache;
    _ = cache.acceptSession(91);
    try cache.definitionInstalled(a, 1);
    try cache.requestSnapshot(a, identity);
    cache.snapshotInstalled(construction_stream.Snapshot.borrow(identity, instance));
    try fixture.subscribe(support_coords, 77, .blocks);
    try std.testing.expect(try cache.installChunk(a, support_id, .{ .subscription_id = 77, .composition_revision = 1 }, .{ .revision = 1, .sites = &.{.{ .identity = identity, .site_revision = instance.revision }} }));
    var package: world_data_service.ResponsePackage = .{ .world_session = 91 };
    try std.testing.expect(game.applyPackage(&package));
    var preview_calls: usize = 0;
    world.preview_call_counter = &preview_calls;
    game.block_mode = .putting;
    game.selected_material = .sand;
    game.updateBlockFocus();
    try std.testing.expectEqualDeep(placement, game.current_placement_preview.?.block);
    try std.testing.expectEqual(world_module.OperationStatus.success, game.current_placement_preview.?.result.status);
    const previous = game.placement_validation.?.window;
    const support_revision = world.getChunk(support_coords).?.validation_revision;
    game.updateBlockFocus();
    try std.testing.expectEqual(@as(usize, 1), preview_calls);

    try game.applyConstructionUpdate(.{ .delta = .{ .identity = identity, .base_revision = instance.revision + 1, .revision = instance.revision + 2 } });
    try std.testing.expectEqual(previous.blueprint_revision, world.blueprints.revision);
    try std.testing.expectEqual(support_revision, world.getChunk(support_coords).?.validation_revision);
    try std.testing.expect(!previous.isCurrent(world));
    try std.testing.expect(world.physicalBlock(placement) != null);
    try std.testing.expect(!Game.constructionChunkAvailable(game, support_id));
    game.updateBlockFocus();
    try std.testing.expectEqualDeep(placement, game.current_placement_preview.?.block);
    try std.testing.expectEqual(world_module.OperationStatus.missing_data, game.current_placement_preview.?.result.status);
    try std.testing.expectEqual(@as(usize, 2), preview_calls);
}

test "blueprint rejection highlights the failed destination and clears on retarget or rotation" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const runtime = @import("blueprint_runtime.zig");
    const origin = @import("block_coordinates.zig").fromWorld(&test_layout, .{ 8, 8, 1 }).?;
    var saved: runtime.SavedDefinition = .{ .id = 1, .owner = game.player_id, .name = try a.dupe(u8, "Rejected"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try a.dupe(voxel_chunk_module.BlockType, &.{.planks}), .target_count = 1 } };
    defer saved.deinit(a);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = saved }});
    game.blueprint_tool.mode = .preview;
    game.blueprint_tool.preview = .{ .definition_id = 1, .generation = 10, .origin = origin };
    game.blueprint_tool.apply = .{ .request_id = 77, .generation = 10 };
    const rejection: world_data_service.BlueprintRejection = .{ .code = .occupied, .cell = origin };
    game.acceptBlueprintResult(.{ .request_id = 77, .kind = .apply, .status = .invalid, .rejection = rejection });
    try std.testing.expectEqual(null, game.blueprint_tool.apply);
    try std.testing.expectEqualDeep(rejection, game.blueprint_tool.preview.?.rejection.?);
    try std.testing.expectEqualStrings("A required blueprint cell is already occupied. Clear it or move the blueprint.", game.blueprint_tool.error_message.?);
    fixture.engine.real_time += block_messages.action_error_duration;
    try std.testing.expectEqual(null, game.blueprint_tool.statusMessage(game.engine.real_time));
    try std.testing.expect(game.blueprint_tool.error_message != null);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(usize, 13), game.blueprint_render_instances.items.len);
    const marker = game.blueprint_render_instances.items[12];
    const block = blueprint_renderer.blockInstance(&fixture.camera, .{ origin[0], origin[1], origin[2] }, .planks, false, false);
    try std.testing.expectEqual(@as(u32, 2), marker.material[1]);
    inline for (0..3) |axis| {
        try std.testing.expect(marker.position[axis] < block.position[axis]);
        try std.testing.expect(marker.position[axis] + marker.scale[axis] > block.position[axis] + block.scale[axis]);
    }
    game.blueprint_tool.updatePreviewOrigin(origin);
    try std.testing.expect(game.blueprint_tool.preview.?.rejection != null);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .r, .mods = .{} }));
    try std.testing.expectEqual(@as(u2, 1), game.blueprint_tool.preview.?.rotation);
    try std.testing.expectEqual(null, game.blueprint_tool.preview.?.rejection);
    try std.testing.expectEqual(null, game.blueprint_tool.error_message);
    game.blueprint_tool.preview.?.rejection = rejection;
    game.blueprint_tool.updatePreviewOrigin(null);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(null, game.blueprint_tool.preview.?.rejection);
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_render_instances.items.len);
}

test "blueprint dialogs hide the crosshair and chooser has a DPI-scaled width floor" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    var dpi = zgui_utils.DpiScaling.init();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;

    for ([_]f32{ 1, 2 }) |scale| {
        dpi.update(.{ scale, scale });
        zgui.io.setDisplaySize(1280 * scale, 720 * scale);
        for ([_]struct { mode: @FieldType(BlueprintTool, "mode"), naming: bool = false, chooser: bool = false }{
            .{ .mode = .capture, .naming = true },
            .{ .mode = .none, .chooser = true },
            .{ .mode = .capture, .chooser = true },
            .{ .mode = .capture },
            .{ .mode = .preview },
            .{ .mode = .none },
        }) |state| {
            game.blueprint_tool.mode = state.mode;
            game.blueprint_tool.chooser_open = state.chooser;
            game.blueprint_tool.selection.stage = if (state.naming) .naming else .anchor;
            game.updateBlueprintInputBlock();
            // Auto-sized windows settle after their first content measurement.
            for (0..2) |frame| {
                zgui.newFrame();
                onRender(&fixture.engine, undefined, game);
                try std.testing.expectEqual(!game.blueprint_tool.controlsBlocked(), zgui.getForegroundDrawList().getVertexBuffer().len > 0);
                if (state.chooser and frame > 0) {
                    _ = zgui.begin("Choose a blueprint", .{});
                    try std.testing.expect(zgui.getWindowSize()[0] >= 300 * scale);
                    zgui.end();
                }
                zgui.render();
            }
        }
    }
}

test "blueprint choice buttons render embedded and leading hashes literally" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    var dpi = zgui_utils.DpiScaling.init();

    for ([_]f32{ 1, 2 }) |scale| {
        dpi.update(.{ scale, scale });
        zgui.io.setDisplaySize(1280 * scale, 720 * scale);
        // The second frame also checks that literal text follows style opacity.
        for ([_]f32{ 1, 0.6 }) |alpha| {
            zgui.getStyle().alpha = alpha;
            zgui.newFrame();
            zgui.setNextWindowPos(.{ .x = 20, .y = 20 });
            zgui.setNextWindowSize(.{ .w = 600 * scale, .h = 320 * scale });
            _ = zgui.begin("Literal blueprint names", .{ .flags = .{ .no_title_bar = true, .no_saved_settings = true } });
            const list = zgui.getWindowDrawList();
            const style = zgui.getStyle();
            var text_color = style.getColor(.text);
            text_color[3] *= style.alpha;
            const color = zgui.colorConvertFloat4ToU32(text_color);
            for ([_][]const u8{ "House", "House##west", "##Tower", "House###west", "###" }, 1..) |name, id| {
                try std.testing.expectEqualStrings(name, try blueprint_capture.checkedName(name));
                const start = list.getVertexBuffer().len;
                _ = Game.blueprintChoiceButton(id, name);
                var text_vertices: usize = 0;
                for (list.getVertexBuffer()[start..]) |vertex| {
                    if (vertex.color == color) text_vertices += 1;
                }
                // Every non-space ASCII glyph contributes a quad. Truncated names
                // and accidentally visible hidden IDs produce a different count.
                try std.testing.expectEqual(4 * name.len, text_vertices);
                const min = zgui.getItemRectMin();
                const max = zgui.getItemRectMax();
                const text_size = zgui.calcTextSize(name, .{});
                try std.testing.expectApproxEqAbs(text_size[0] + 2 * style.frame_padding[0], max[0] - min[0], 0.01);
            }
            zgui.end();
            zgui.render();
        }
    }
}

test "blueprint choice buttons keep duplicate names and full-width IDs distinct" {
    zgui.init(std.testing.allocator);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    zgui.io.setDisplaySize(1280, 720);
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const ids = [_]u64{ 1, 1 + (@as(u64, 1) << 32) };
    for (ids) |id| {
        var saved: @import("blueprint_runtime.zig").SavedDefinition = .{
            .id = id,
            .owner = game.player_id,
            .name = try std.testing.allocator.dupe(u8, "House##west"),
            .definition = .{ .size = .{ 1, 1, 1 }, .cells = try std.testing.allocator.dupe(voxel_chunk_module.BlockType, &.{.dirt}), .target_count = 1 },
        };
        defer saved.deinit(std.testing.allocator);
        try game.world.?.blueprints.insertDefinition(std.testing.allocator, try saved.clone(std.testing.allocator));
    }
    game.blueprint_tool.chooser_open = true;
    var second_center: [2]f32 = undefined;
    var presses: usize = 0;
    // Settle layout, move the mouse, then press and release on the second item.
    for (0..5) |frame| {
        if (frame == 2) zgui.io.addMousePositionEvent(second_center[0], second_center[1]);
        if (frame == 3) zgui.io.addMouseButtonEvent(.left, true);
        if (frame == 4) zgui.io.addMouseButtonEvent(.left, false);
        zgui.newFrame();
        zgui.setNextWindowPos(.{ .x = 20, .y = 20 });
        zgui.setNextWindowSize(.{ .w = 600, .h = 320 });
        _ = zgui.begin("Blueprint identity", .{ .flags = .{ .no_title_bar = true, .no_saved_settings = true } });
        for (ids) |id| {
            if (Game.blueprintChoiceButton(id, "House##west")) {
                presses += 1;
                game.selectBlueprint(id);
            }
            if (id == ids[1]) {
                const min = zgui.getItemRectMin();
                const max = zgui.getItemRectMax();
                second_center = .{ (min[0] + max[0]) / 2, (min[1] + max[1]) / 2 };
            }
        }
        zgui.end();
        zgui.render();
    }
    try std.testing.expectEqual(@as(usize, 1), presses);
    try std.testing.expectEqual(.preview, game.blueprint_tool.mode);
    try std.testing.expectEqual(ids[1], game.blueprint_tool.preview.?.definition_id);
}

test "occluded capture frame selects only its own rails among site and preview instances" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    fixture.camera.updatePosition(.{ 0, 0, 0 });
    try game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
    try game.loaded_chunk_ids.put(std.testing.allocator, test_layout.encodeChunkCoords(test_layout.origin_chunk), {});
    const runtime = @import("blueprint_runtime.zig");
    const coordinates = @import("block_coordinates.zig");
    var saved: runtime.SavedDefinition = .{ .id = 1, .owner = game.player_id, .name = try std.testing.allocator.dupe(u8, "Frame"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try std.testing.allocator.dupe(voxel_chunk_module.BlockType, &.{.dirt}), .target_count = 1 } };
    defer saved.deinit(std.testing.allocator);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = saved }});
    const origin = coordinates.fromWorld(&test_layout, .{ 8, 8, 1 }).?;
    var site = try game.world.?.blueprints.prepareInstance(std.testing.allocator, game.layout(), 1, 1, game.player_id, origin, 0);
    defer site.deinit(std.testing.allocator);
    try game.world.?.applyBlueprintChanges(&.{.{ .instance = site }});

    game.enterBlueprintCapture();
    game.blueprint_tool.selection.setAnchor(game.layout(), coordinates.fromWorld(&test_layout, .{ 0, 0, 1 }).?, fixture.camera.position);
    game.buildBlueprintRenderInstances();
    // Cached miniatures are separate; the site rails precede the capture rails.
    try std.testing.expectEqual(@as(usize, 24), game.blueprint_render_instances.items.len);
    try std.testing.expectEqual(@as(?u32, 12), game.blueprint_selection_frame_start);
    for (game.blueprint_render_instances.items[12..]) |rail| try std.testing.expectEqual(@as(u32, 1), rail.material[1]);

    game.leaveBlueprintTool();
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(usize, 12), game.blueprint_render_instances.items.len);
    try std.testing.expectEqual(null, game.blueprint_selection_frame_start);
    game.blueprint_tool.mode = .preview;
    game.blueprint_tool.preview = .{ .definition_id = saved.id, .origin = origin, .generation = 1 };
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(usize, 24), game.blueprint_render_instances.items.len);
    try std.testing.expectEqual(saved.id, game.blueprint_render_preview.?.definition_id);
    try std.testing.expectEqual(null, game.blueprint_selection_frame_start);
}

test "large blueprint preview collection borrows local geometry and keeps only dynamic rails" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const allocator = std.testing.allocator;
    var saved: @import("blueprint_runtime.zig").SavedDefinition = .{
        .id = 1,
        .owner = game.player_id,
        .name = try allocator.dupe(u8, "Dense preview"),
        .definition = .{ .size = .{ 100, 100, 32 }, .cells = try allocator.alloc(voxel_chunk_module.BlockType, 320_000), .target_count = 320_000 },
    };
    defer saved.deinit(allocator);
    @memset(@constCast(saved.definition.cells), .planks);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = saved }});
    const cells = game.world.?.blueprints.definitions.get(saved.id).?.definition.cells;
    game.blueprint_tool.mode = .preview;
    game.blueprint_tool.preview = .{ .definition_id = saved.id, .origin = .{ 31, 31, 31 }, .generation = 7 };
    for (0..4) |rotation| {
        game.blueprint_tool.preview.?.rotation = @intCast(rotation);
        game.blueprint_tool.preview.?.origin = .{ @as(u32, @intCast(rotation)) + 31, 31, 31 };
        fixture.camera.updatePosition(.{ @as(f64, @floatFromInt(rotation)) * 32, 0, 0 });
        game.buildBlueprintRenderInstances();
        const source = game.blueprint_render_preview.?;
        try std.testing.expectEqual(@as(usize, 12), game.blueprint_render_instances.items.len);
        try std.testing.expectEqual(cells.ptr, source.cells.ptr);
        try std.testing.expectEqual(@as(u32, 320_000), source.target_count);
        try std.testing.expectEqual(@as(u64, 7), source.generation);
        try std.testing.expectEqual(rotation, source.rotation);
        try std.testing.expectEqualDeep(game.blueprint_tool.preview.?.origin, source.origin);
        try std.testing.expectEqual(null, game.blueprint_selection_frame_start);
    }
    game.blueprint_tool.preview.?.origin = null;
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_render_instances.items.len);
    try std.testing.expectEqual(null, game.blueprint_render_preview.?.origin);
    try std.testing.expectEqual(cells.ptr, game.blueprint_render_preview.?.cells.ptr);
    game.leaveBlueprintTool();
    try std.testing.expectEqual(null, game.blueprint_render_preview);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(null, game.blueprint_render_preview);
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_render_instances.items.len);
}

test "capture previews an unconfirmed anchor at thirty metres and rechecks it on click" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const coordinates = @import("block_coordinates.zig");
    try game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
    try game.world.?.insertChunk(test_layout.origin_chunk - ChunkCoords{ 0, 1, 0 }, WorldChunk.initEmpty());
    try game.world.?.insertChunk(test_layout.origin_chunk + ChunkCoords{ 0, 1, 0 }, WorldChunk.initEmpty());
    fixture.camera.updatePosition(.{ 0, 0, 0 });
    const backing = coordinates.fromWorld(&test_layout, .{ 0, 31, 0 }).?;
    const target = coordinates.fromWorld(&test_layout, .{ 0, 30, 0 }).?;
    game.world.?.setBlockUnchecked(backing, .stone);
    try std.testing.expectEqual(null, try block_targeting.findTarget(&game.world.?, fixture.camera.position, fixture.camera.forwardDirection(), .putting));
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .z, .mods = .{} }));
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(usize, 12), game.blueprint_render_instances.items.len);
    try std.testing.expectEqual(@as(?u32, 0), game.blueprint_selection_frame_start);
    // The frame surrounds the adjacent placement cell, not its backing block.
    try std.testing.expectApproxEqAbs(@as(f32, 30.0 - 0.035 / 2.0), game.blueprint_render_instances.items[0].position[1], 0.00001);
    try std.testing.expectEqual(.anchor, game.blueprint_tool.selection.stage);
    try std.testing.expectEqual(null, game.blueprint_tool.selection.anchor);
    try std.testing.expectEqual(null, game.blueprint_tool.selection.bounds);
    // Hovering has not started a selection: Escape still opens the menu.
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expectEqual(.menu, game.overlay);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    game.enterBlueprintCapture();

    fixture.camera.updatePosition(.{ 0, -0.000001, 0 });
    try std.testing.expectEqual(null, try block_targeting.findTargetWithReach(&game.world.?, fixture.camera.position, fixture.camera.forwardDirection(), .putting, 30));
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_render_instances.items.len);
    try std.testing.expectEqual(null, game.blueprint_selection_frame_start);
    game.confirmBlueprintTool();
    try std.testing.expectEqual(.anchor, game.blueprint_tool.selection.stage);
    fixture.camera.updatePosition(.{ 0, 0, 0 });
    game.confirmBlueprintTool();
    try std.testing.expectEqual(.xy, game.blueprint_tool.selection.stage);
    try std.testing.expectEqualDeep(blueprint_capture.Cell{ target[0], target[1], target[2] }, game.blueprint_tool.selection.anchor.?);
    try std.testing.expectEqual([3]u32{ 1, 1, 1 }, game.blueprint_tool.selection.bounds.?.size());

    game.discardBlueprintDraft();
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(usize, 12), game.blueprint_render_instances.items.len);
    game.world.?.setBlockUnchecked(backing, .none);
    game.buildBlueprintRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), game.blueprint_render_instances.items.len);
    game.confirmBlueprintTool();
    try std.testing.expectEqual(.anchor, game.blueprint_tool.selection.stage);
    game.world.?.setBlockUnchecked(backing, .stone);
    game.buildBlueprintRenderInstances();
    const nearer_backing = coordinates.fromWorld(&test_layout, .{ 0, 20, 0 }).?;
    const nearer_target = coordinates.fromWorld(&test_layout, .{ 0, 19, 0 }).?;
    game.world.?.setBlockUnchecked(nearer_backing, .stone);
    // Click before another render must use the new nearest target, not old preview.
    game.confirmBlueprintTool();
    try std.testing.expectEqualDeep(blueprint_capture.Cell{ nearer_target[0], nearer_target[1], nearer_target[2] }, game.blueprint_tool.selection.anchor.?);
}

test "same-height blueprint XY uses distant adjacent placement then absolute height" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const coordinates = @import("block_coordinates.zig");
    try game.world.?.insertChunk(test_layout.origin_chunk, WorldChunk.initEmpty());
    try game.world.?.insertChunk(test_layout.origin_chunk + ChunkCoords{ 0, 1, 0 }, WorldChunk.initEmpty());
    game.player = PlayerController.init(std.testing.allocator, .{ 0.25, 0.25, 0 });
    game.player.?.applyCamera(&fixture.camera);
    game.enterBlueprintCapture();
    const anchor = coordinates.fromWorld(&test_layout, .{ 0, 0, 1 }).?;
    game.blueprint_tool.selection.setAnchor(&test_layout, anchor, fixture.camera.position);
    const first_backing = coordinates.fromWorld(&test_layout, .{ 0, 20, 1 }).?;
    game.world.?.setBlockUnchecked(first_backing, .stone);
    game.updateBlueprintRay();
    try std.testing.expect(game.blueprint_tool.selection.target_valid);
    try std.testing.expectEqual([3]u32{ 1, 20, 1 }, game.blueprint_tool.selection.bounds.?.size());
    try std.testing.expectEqual(null, try block_targeting.findTarget(&game.world.?, fixture.camera.position, fixture.camera.forwardDirection(), .putting));

    game.world.?.setBlockUnchecked(first_backing, .none);
    const distant_backing = coordinates.fromWorld(&test_layout, .{ 0, 30, 1 }).?;
    game.world.?.setBlockUnchecked(distant_backing, .stone);
    game.updateBlueprintRay();
    try std.testing.expect(game.blueprint_tool.selection.target_valid);
    try std.testing.expectEqual([3]u32{ 1, 30, 1 }, game.blueprint_tool.selection.bounds.?.size());
    const last_valid = game.blueprint_tool.selection.bounds.?;

    game.world.?.setBlockUnchecked(distant_backing, .none);
    const too_far = coordinates.fromWorld(&test_layout, .{ 0, 31, 1 }).?;
    game.world.?.setBlockUnchecked(too_far, .stone);
    game.updateBlueprintRay();
    try std.testing.expectEqual(blueprint_capture.TargetError.out_of_range, game.blueprint_tool.selection.target_error.?);
    try std.testing.expectEqualDeep(last_valid, game.blueprint_tool.selection.bounds.?);
    try std.testing.expect(!game.blueprint_tool.selection.confirmExtent());

    game.world.?.setBlockUnchecked(too_far, .none);
    game.updateBlueprintRay();
    try std.testing.expectEqual(blueprint_capture.TargetError.no_placement_target, game.blueprint_tool.selection.target_error.?);
    try std.testing.expectEqualDeep(last_valid, game.blueprint_tool.selection.bounds.?);
    try std.testing.expect(!game.blueprint_tool.selection.confirmExtent());

    const elevated_backing = coordinates.fromWorld(&test_layout, .{ 0, 20, 3 }).?;
    game.world.?.setBlockUnchecked(elevated_backing, .stone);
    game.player.?.pitch = @floatCast(std.math.atan((3.5 - fixture.camera.position[2]) / (20 - fixture.camera.position[1])));
    game.player.?.applyCamera(&fixture.camera);
    game.updateBlueprintRay();
    try std.testing.expect(game.blueprint_tool.selection.target_valid);
    try std.testing.expectEqual(@as(u32, 1), game.blueprint_tool.selection.bounds.?.size()[2]);
    game.confirmBlueprintTool();
    try std.testing.expectEqual(blueprint_capture.Stage.height, game.blueprint_tool.selection.stage);
    game.updateBlueprintRay();
    try std.testing.expect(game.blueprint_tool.selection.target_valid);
    try std.testing.expectEqual(@as(i64, anchor[2]) + 2, game.blueprint_tool.selection.bounds.?.max[2]);
    try std.testing.expectEqual(@as(u32, 3), game.blueprint_tool.selection.bounds.?.size()[2]);
    game.player.?.pitch = 0.2;
    game.player.?.applyCamera(&fixture.camera);
    game.updateBlueprintRay();
    try std.testing.expect(game.blueprint_tool.selection.target_valid);
    try std.testing.expect(game.blueprint_tool.selection.bounds.?.max[2] > anchor[2]);
}

const BlueprintCleanupFrameTest = struct {
    streaming: StreamingTest = .{},
    service: WorldDataService = undefined,
    client: world_data_service.Client = undefined,

    fn init(self: *@This()) !void {
        const a = std.testing.allocator;
        self.streaming.init();
        self.service = .{ .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
        self.client = .{ .service = &self.service };
        errdefer self.deinit();
        self.streaming.game.world_client = &self.client;
        self.streaming.game.render_radius = 0;
        self.streaming.engine.paused = true;
        self.streaming.engine.gameplay_input_blocked = true;
        // Match GPU preflight's occupied-grid guard: actual updateWorld must
        // finish before touching the fixture's undefined graphics device.
        for (0..64) |_| _ = try self.streaming.grid.gpu_block_buffer_manager.occupyBlock(.{ .size_exponent = 6 });
        var surface: voxel_chunk_module.ChunkSurfaceData = .{};
        try surface.blocks_grouped_by_side[0].append(a, .{ .coords = .{ 8, 8, 8 }, .block_type = .stone });
        self.streaming.grid.appendChunk(.{ .chunk_coords = .{ 0, 0, 0 }, .chunk_surface_data = surface });
    }

    fn deinit(self: *@This()) void {
        self.streaming.deinit();
        self.service.requests.items.deinit(std.testing.allocator);
        self.client.responses.items.deinit(std.testing.allocator);
        self.client.blueprint_results.items.deinit(std.testing.allocator);
    }

    fn frame(self: *@This()) !void {
        try std.testing.expectEqual(@as(usize, 0), self.client.responses.items.items.len);
        try std.testing.expectEqual(@as(usize, 0), self.streaming.game.chunk_packages.items.len);
        self.streaming.game.updateWorld();
        try std.testing.expectEqual(@as(usize, 0), self.client.responses.items.items.len);
        try std.testing.expectEqual(@as(usize, 0), self.streaming.game.chunk_packages.items.len);
    }
};

fn completeCachedSiteForTest(world: *World, id: u64) !void {
    const groups = world.blueprints.instances.get(id).?.target_groups;
    for (groups) |group| try world.applyBlueprintChanges(&.{.{ .transfer = .{ .instance_id = id, .chunk_id = group.chunk_id, .terrain_revision = 1 } }});
    try world.applyBlueprintChanges(&.{.{ .complete = .{ .instance_id = id } }});
}

test "world update retires a completed client site without packages and ignores late replay" {
    const a = std.testing.allocator;
    const runtime = @import("blueprint_runtime.zig");
    var f: BlueprintCleanupFrameTest = .{};
    try f.init();
    defer f.deinit();
    const world = &f.streaming.game.world.?;
    var saved: runtime.SavedDefinition = .{ .id = 1, .owner = 1, .name = try a.dupe(u8, "Completed"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try a.dupe(voxel_chunk_module.BlockType, &.{.planks}), .target_count = 1 } };
    defer saved.deinit(a);
    try world.applyBlueprintChanges(&.{.{ .definition = saved }});
    var site = try world.blueprints.prepareInstance(a, &test_layout, 17, 1, 1, .{ 10, 10, 10 }, 0);
    defer site.deinit(a);
    try world.applyBlueprintChanges(&.{.{ .instance = site }});
    try world.applyBlueprintChanges(&.{.{ .fulfill = .{ .instance_id = 17, .cell_index = 0 } }});
    try std.testing.expect(world.blueprints.instances.get(17).?.active);
    try std.testing.expectEqual(runtime.Phase.materializing, world.blueprints.instances.get(17).?.phase);
    try completeCachedSiteForTest(world, 17);
    try std.testing.expect(!world.blueprints.instances.get(17).?.active);
    try std.testing.expectEqual(@as(usize, 1), world.blueprints.cleanup_queue.items.len);
    try std.testing.expectEqual(@as(u32, 1), world.blueprints.chunks.count());
    try f.frame();
    try std.testing.expectEqual(@as(u32, 0), world.blueprints.instances.count());
    try std.testing.expectEqual(@as(u32, 0), world.blueprints.chunks.count());
    try std.testing.expectEqual(@as(usize, 0), world.blueprints.cleanup_queue.items.len);
    try std.testing.expectEqual(@as(usize, 0), world.blueprints.cleanup_head);
    try std.testing.expectEqual(@as(u64, 17), world.blueprints.max_instance_id);
    try std.testing.expectEqual(@as(u32, 1), world.blueprints.definitions.count());
    const retired_revision = world.blueprints.revision;
    try world.applyBlueprintChanges(&.{ .{ .instance = site }, .{ .fulfill = .{ .instance_id = 17, .cell_index = 0 } } });
    try f.frame();
    try std.testing.expectEqual(retired_revision, world.blueprints.revision);
    try std.testing.expectEqual(@as(u32, 0), world.blueprints.instances.count());
    try std.testing.expectEqual(@as(u32, 0), world.blueprints.chunks.count());
    try std.testing.expectEqual(@as(usize, 0), world.blueprints.cleanup_queue.items.len);

    // A retained library alone must return ordinary edits to exactly the
    // physical-world validation path after the last site is reclaimed.
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    const data = try world.chunks.getPtr(test_layout.encodeChunkCoords(.{ 0, 0, 0 })).?.tryEnsureData(a);
    for (0..4) |z| @memset(std.mem.asBytes(&data.blocks[z]), @backingInt(voxel_chunk_module.BlockType.stone));
    const operation: world_module.BlockOperation = .{ .block = .{ 10, 10, 4 }, .action = .{ .put = .planks } };
    var reads: usize = 0;
    world.physical_read_counter = &reads;
    var ordinary = std.testing.FailingAllocator.init(a, .{});
    const expected = world_module.validateEdit(ordinary.allocator(), world.reader(), &.{}, operation);
    const ordinary_reads = reads;
    try std.testing.expectEqual(world_module.OperationStatus.success, expected.status);
    try std.testing.expect(ordinary_reads > 1);
    reads = 0;
    var completed = std.testing.FailingAllocator.init(a, .{});
    const actual = world_module.validateCompletedEdit(completed.allocator(), world.reader(), &world.blueprints, &.{}, operation);
    try std.testing.expectEqualDeep(expected, actual);
    try std.testing.expectEqual(ordinary_reads, reads);
    try std.testing.expectEqual(ordinary.allocations, completed.allocations);
    try std.testing.expectEqual(ordinary.allocated_bytes, completed.allocated_bytes);
}

test "world update retires at most four footprint chunks while preserving a shared live site" {
    const a = std.testing.allocator;
    const runtime = @import("blueprint_runtime.zig");
    var f: BlueprintCleanupFrameTest = .{};
    try f.init();
    defer f.deinit();
    const world = &f.streaming.game.world.?;
    const cells = try a.alloc(voxel_chunk_module.BlockType, 129);
    @memset(cells, .none);
    cells[0] = .planks;
    cells[128] = .planks;
    var wide: runtime.SavedDefinition = .{ .id = 1, .owner = 1, .name = try a.dupe(u8, "Five chunks"), .definition = .{ .size = .{ 129, 1, 1 }, .cells = cells, .target_count = 2 } };
    defer wide.deinit(a);
    var small: runtime.SavedDefinition = .{ .id = 2, .owner = 1, .name = try a.dupe(u8, "Still live"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try a.dupe(voxel_chunk_module.BlockType, &.{.planks}), .target_count = 1 } };
    defer small.deinit(a);
    try world.applyBlueprintChanges(&.{ .{ .definition = wide }, .{ .definition = small } });
    var retired = try world.blueprints.prepareInstance(a, &test_layout, 1, 1, 1, .{ 31, 10, 10 }, 0);
    defer retired.deinit(a);
    var live = try world.blueprints.prepareInstance(a, &test_layout, 2, 2, 1, .{ 30, 10, 10 }, 0);
    defer live.deinit(a);
    try std.testing.expectEqual(@as(usize, 5), retired.box_chunks.len);
    try world.applyBlueprintChanges(&.{ .{ .instance = retired }, .{ .instance = live } });
    try world.applyBlueprintChanges(&.{ .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } }, .{ .fulfill = .{ .instance_id = 1, .cell_index = 128 } } });
    try completeCachedSiteForTest(world, 1);
    const revision = world.blueprints.revision;
    try f.frame();
    try std.testing.expectEqual(revision + 4, world.blueprints.revision);
    try std.testing.expectEqual(@as(usize, 4), world.blueprints.instances.get(1).?.cleanup_cursor);
    try std.testing.expectEqual(@as(u32, 2), world.blueprints.instances.count());
    try std.testing.expectEqual(@as(u32, 2), world.blueprints.chunks.count());
    const shared = world.blueprints.chunks.get(live.box_chunks[0]).?;
    try std.testing.expectEqualSlices(u64, &.{2}, shared.instances.items);
    try std.testing.expectEqual(@as(usize, 1), shared.targets.items.len);
    try std.testing.expectEqual(@as(u64, 2), world.blueprints.targetAt(live.origin).?.instance_id);
    try std.testing.expect(world.blueprints.instances.get(2).?.active);
    try f.frame();
    try std.testing.expectEqual(revision + 5, world.blueprints.revision);
    try std.testing.expect(world.blueprints.instances.get(1) == null);
    try std.testing.expectEqual(@as(u32, 1), world.blueprints.instances.count());
    try std.testing.expectEqual(@as(u32, 1), world.blueprints.chunks.count());
    try std.testing.expectEqual(@as(usize, 0), world.blueprints.cleanup_queue.items.len);
    try std.testing.expectEqual(@as(u64, 2), world.blueprints.targetAt(live.origin).?.instance_id);
    try world.applyBlueprintChanges(&.{.{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } }});
    try completeCachedSiteForTest(world, 2);
    try f.frame();
    try std.testing.expectEqual(@as(u32, 0), world.blueprints.instances.count());
    try std.testing.expectEqual(@as(u32, 0), world.blueprints.chunks.count());
    try std.testing.expectEqual(@as(usize, 0), world.blueprints.cleanup_queue.items.len);
    try std.testing.expectEqual(@as(usize, 0), world.blueprints.cleanup_head);
    try std.testing.expectEqual(@as(u64, 2), world.blueprints.max_instance_id);
    try std.testing.expectEqual(@as(u32, 2), world.blueprints.definitions.count());
}

fn prepareMiniatureSite(fixture: *StreamingTest, width: u32) !void {
    const a = std.testing.allocator;
    const game = &fixture.game;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    try fixture.subscribe(coords, 1, .blocks);
    try game.world.?.insertChunk(coords, WorldChunk.initEmpty());
    game.loadChunkIfNeeded(coords[0], coords[1], coords[2]);
    const name = try a.dupe(u8, "Miniature cache");
    const cells = a.alloc(voxel_chunk_module.BlockType, width) catch |err| {
        a.free(name);
        return err;
    };
    @memset(cells, .planks);
    var saved: @import("blueprint_runtime.zig").SavedDefinition = .{
        .id = 1,
        .owner = 1,
        .name = name,
        .definition = .{ .size = .{ width, 1, 1 }, .cells = cells, .target_count = width },
    };
    defer saved.deinit(a);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = saved }});
    var instance = try game.world.?.blueprints.prepareInstance(a, game.layout(), 1, 1, 1, .{ 40, 40, 40 }, 0);
    defer instance.deinit(a);
    try game.world.?.applyBlueprintChanges(&.{.{ .instance = instance }});
}

fn applyConstructionChunkForTest(fixture: *StreamingTest, chunk: WorldChunk, stamp: construction_stream.GeometryStamp, references: []const construction_stream.SiteRef) !void {
    const a = std.testing.allocator;
    var package: world_data_service.ResponsePackage = .{ .world_session = 91 };
    defer package.responses.deinit(a);
    var snapshot = chunk;
    snapshot.chunk_revision = stamp.chunk_revision;
    try package.responses.append(a, .{
        .coords = .{ 1, 1, 1 },
        .subscription_id = stamp.subscription_id,
        .chunk_revision = stamp.chunk_revision,
        .surface_revision = stamp.surface_revision,
        .composition = try (construction_stream.ChunkComposition{ .revision = stamp.composition_revision, .sites = references }).clone(a),
        .data = .{ .blocks = .{ .chunk = snapshot } },
    });
    try std.testing.expect(fixture.game.applyPackage(&package));
}

fn testConstructionRetirementWithoutProgress(early_replacement: bool) !void {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const cache = &game.construction_cache;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const cell: [3]u32 = .{ 40, 40, 40 };
    const id = game.layout().encodeChunkCoords(coords);
    fixture.camera.chunk = coords;
    try fixture.subscribe(coords, 1, .blocks);
    try world.insertChunk(coords, .initEmpty());
    game.loadChunkIfNeeded(coords[0], coords[1], coords[2]);
    var saved: @import("blueprint_runtime.zig").SavedDefinition = .{ .id = 1, .owner = 1, .name = try a.dupe(u8, "Missed progress"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try a.dupe(voxel_chunk_module.BlockType, &.{.planks}), .target_count = 1 } };
    defer saved.deinit(a);
    try world.applyBlueprintChanges(&.{.{ .definition = saved }});
    var first = try world.blueprints.prepareInstance(a, game.layout(), 1, 1, 1, cell, 0);
    defer first.deinit(a);
    const identity: construction_stream.Identity = .{ .world_session = 91, .id = 1, .lifetime = first.lifetime };
    _ = cache.acceptSession(91);
    try cache.definitionInstalled(a, 1);
    try cache.requestSnapshot(a, identity);
    var package: world_data_service.ResponsePackage = .{ .world_session = 91 };
    defer package.deinit(a);
    try package.construction_updates.append(a, .{ .snapshot = try construction_stream.Snapshot.borrow(identity, first).clone(a) });
    try std.testing.expect(game.applyPackage(&package));
    var stamp: construction_stream.GeometryStamp = .{ .subscription_id = 1, .surface_revision = 1, .composition_revision = 1 };
    try applyConstructionChunkForTest(&fixture, .initEmpty(), stamp, &.{.{ .identity = identity, .site_revision = first.revision }});
    try std.testing.expect(cache.geometryInstalled(id, stamp));
    try fixture.grid.chunks.append(a, .{ .chunk_origin = coords, .geometry_stamp = stamp });
    const source_stamp: construction_stream.GeometryStamp = .{ .surface_revision = 2 };
    try fixture.grid.chunks.append(a, .{ .chunk_origin = coords, .layer = .construction, .geometry_stamp = source_stamp });
    var miniatures: MiniatureUpdateTest = .{};
    game.updateMiniatureChunks(&miniatures);
    try std.testing.expectEqual(@as(usize, 1), miniatures.records[0].count);

    // Terminal retirement is all that remains once the server source/history
    // has gone. No fulfillment or complete snapshot reaches this client.
    try package.construction_updates.append(a, .{ .retired = .{ .identity = identity, .revision = std.math.maxInt(u64), .composition_revision = 2 } });
    try std.testing.expect(game.applyPackage(&package));
    game.retireConstructionSources();
    try std.testing.expect(world.blueprints.instances.contains(1));
    try std.testing.expectEqual(@as(u64, 1), world.blueprints.targetAt(cell).?.instance_id);
    try std.testing.expectEqual(source_stamp, fixture.grid.installedGeometry(coords, .construction).?);
    var second = try world.blueprints.prepareInstance(a, game.layout(), 2, 1, 1, cell, 0);
    defer second.deinit(a);
    const second_identity: construction_stream.Identity = .{ .world_session = 91, .id = 2, .lifetime = second.lifetime };
    stamp.surface_revision += 1;
    stamp.composition_revision = 2;
    if (early_replacement) {
        // Updates are applied before response composition. The new snapshot
        // must not block the very response needed to release the old source.
        try package.construction_updates.append(a, .{ .snapshot = try construction_stream.Snapshot.borrow(second_identity, second).clone(a) });
        try package.responses.append(a, .{
            .coords = coords,
            .subscription_id = 1,
            .surface_revision = stamp.surface_revision,
            .composition = try (construction_stream.ChunkComposition{ .revision = stamp.composition_revision, .sites = &.{.{ .identity = second_identity, .site_revision = second.revision }} }).clone(a),
            .data = .{ .blocks = .{ .chunk = .initEmpty() } },
        });
        try std.testing.expect(game.applyPackage(&package));
        package.responses.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u64, 2), world.blueprints.targetAt(cell).?.instance_id);
    } else try applyConstructionChunkForTest(&fixture, .initEmpty(), stamp, &.{});
    // Coherent air has arrived, but selected display cannot be dropped until
    // the replacement geometry is installed successfully.
    game.retireConstructionSources();
    try std.testing.expect(world.blueprints.instances.contains(1));
    try std.testing.expectEqual(source_stamp, fixture.grid.installedGeometry(coords, .construction).?);
    game.rebuildDirtyChunks();
    try std.testing.expect(game.rebuildConstructionChunks());
    try std.testing.expect(fixture.grid.tryUploadToGPU(undefined));
    game.finishConstructionGeometry();
    try std.testing.expect(cache.hasStaticSelection(id, world.blueprints.instances.get(1).?));
    // Cache a miniature over the coherent air before deferred cleanup. Removing
    // its lookup must also invalidate this source on the next source update.
    miniatures.count = 0;
    game.updateMiniatureChunks(&miniatures);
    try std.testing.expectEqual(@as(usize, 1), miniatures.records[0].count);
    game.retireConstructionSources();
    try std.testing.expect(!world.blueprints.instances.contains(1));
    try std.testing.expect(game.miniature_dirty_chunks.contains(id));
    miniatures.count = 0;
    game.updateMiniatureChunks(&miniatures);
    try std.testing.expectEqual(@as(usize, 1), miniatures.count);
    try std.testing.expectEqual(@intFromBool(early_replacement), miniatures.records[0].count);
    if (!early_replacement) {
        try std.testing.expect(world.blueprints.targetAt(cell) == null);
        try cache.requestSnapshot(a, second_identity);
        try package.construction_updates.append(a, .{ .snapshot = try construction_stream.Snapshot.borrow(second_identity, second).clone(a) });
        try std.testing.expect(game.applyPackage(&package));
    }
    try std.testing.expectEqual(@as(u64, 2), world.blueprints.targetAt(cell).?.instance_id);
    try std.testing.expect(world.blueprints.instances.get(2).?.active);
}

test "construction retirement without final progress removes pending miniatures and admits a later site" {
    try testConstructionRetirementWithoutProgress(false);
}

test "construction retirement without final progress admits a replacement before retained source cleanup" {
    try testConstructionRetirementWithoutProgress(true);
}

test "construction data precedes lifecycle and failed geometry handoff retains the displayed source" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 1);
    const game = &fixture.game;
    const world = &game.world.?;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const id = game.layout().encodeChunkCoords(coords);
    try world.applyBlueprintChanges(&.{.{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } }});
    const instance = world.blueprints.instances.get(1).?;
    const identity: construction_stream.Identity = .{ .world_session = 91, .id = 1, .lifetime = instance.lifetime };
    const cache = &game.construction_cache;
    _ = cache.acceptSession(91);
    try cache.definitionInstalled(a, 1);
    try cache.requestSnapshot(a, identity);
    cache.snapshotInstalled(construction_stream.Snapshot.borrow(identity, instance));
    var stamp: construction_stream.GeometryStamp = .{ .subscription_id = 1, .surface_revision = 1, .composition_revision = 1 };
    try applyConstructionChunkForTest(&fixture, .initEmpty(), stamp, &.{.{ .identity = identity, .site_revision = instance.revision }});
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, world.physicalBlock(.{ 40, 40, 40 }).?);
    const origin: Position = @floatFromInt(game.layout().origin_chunk * @as(ChunkCoords, @splat(consts.CHUNK_SIZE)));
    const feet = Position{ 40.5, 40.5, 40.1 } - origin;
    var query: terrain_collision.Query = .{ .world = world, .body = .{ .half_width = 0.2, .height = 0.5 } };
    try std.testing.expectEqual(terrain_collision.Overlap.solid, query.overlap(feet, true));
    try std.testing.expect((try block_targeting.cast(world, feet, .{ 1, 0, 0 })) != null);
    // Represent an already drawn construction layer. Preparing a replacement
    // never changes this resident stamp, including allocation and GPU failures.
    try fixture.grid.chunks.append(a, .{ .chunk_origin = coords, .geometry_stamp = stamp });
    const source_stamp: construction_stream.GeometryStamp = .{ .surface_revision = 2 };
    try fixture.grid.chunks.append(a, .{ .chunk_origin = coords, .layer = .construction, .geometry_stamp = source_stamp });
    stamp.chunk_revision = 12;
    stamp.surface_revision = 13;
    stamp.composition_revision = 2;
    var materialized = WorldChunk.initEmpty();
    _ = materialized.apply(a, .{ 8, 8, 8 }, .{ .put = .planks });
    try applyConstructionChunkForTest(&fixture, materialized, stamp, &.{.{ .identity = identity, .site_revision = instance.revision + 5, .transferred = true, .terrain_revision = 12 }});
    // A subsequent ordinary removal and discovery retirement also arrive before
    // the separate progress stream. The old filled source cannot hide the edit.
    stamp.chunk_revision = 13;
    stamp.surface_revision = 14;
    stamp.composition_revision = 3;
    try applyConstructionChunkForTest(&fixture, .initEmpty(), stamp, &.{});
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, world.physicalBlock(.{ 40, 40, 40 }).?);
    try std.testing.expectEqual(terrain_collision.Overlap.clear, query.overlap(feet, true));
    try std.testing.expectEqual(@as(?block_targeting.Hit, null), try block_targeting.cast(world, feet, .{ 1, 0, 0 }));
    try std.testing.expectEqual(@import("blueprint_runtime.zig").Phase.materializing, world.blueprints.instances.get(1).?.phase);
    try std.testing.expect(!cache.portionReady(id, instance, 0));
    game.rebuildDirtyChunks();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    game.allocator = failing.allocator();
    try std.testing.expect(!game.rebuildConstructionChunks());
    game.allocator = a;
    try std.testing.expectEqual(source_stamp, fixture.grid.installedGeometry(coords, .construction).?);
    try std.testing.expect(game.rebuildConstructionChunks());
    try std.testing.expectEqual(@as(usize, 2), fixture.grid.chunks_to_upload.items.len);
    for (fixture.grid.chunks_to_upload.items) |upload| for (upload.chunk_surface_data.blocks_grouped_by_side) |side| try std.testing.expectEqual(@as(usize, 0), side.items.len);
    // An unrelated queued upload exhausts the same GPU budget. Both replacement
    // layers stay queued and the displayed source stays resident for retry.
    for (0..64) |_| _ = try fixture.grid.gpu_block_buffer_manager.occupyBlock(.{ .size_exponent = 6 });
    var blocked: voxel_chunk_module.ChunkSurfaceData = .{};
    try blocked.blocks_grouped_by_side[0].append(a, .{ .coords = .{ 1, 1, 1 }, .block_type = .stone });
    try fixture.grid.tryAppendChunk(.{ .chunk_coords = .{ 3, 3, 3 }, .chunk_surface_data = blocked });
    try std.testing.expect(!fixture.grid.tryUploadToGPU(undefined));
    try std.testing.expectEqual(source_stamp, fixture.grid.installedGeometry(coords, .construction).?);
    try std.testing.expect(!cache.portionReady(id, instance, 0));
    fixture.grid.cancelPendingChunkLayer(.{ 3, 3, 3 }, .terrain);
    fixture.grid.gpu_block_buffer_manager.clear();
    // These replacements are empty after the ordinary removal, so no graphics
    // device is needed to exercise the real successful atomic install path.
    try std.testing.expect(fixture.grid.tryUploadToGPU(undefined));
    game.finishConstructionGeometry();
    try std.testing.expectEqual(stamp, fixture.grid.installedGeometry(coords, .terrain).?);
    try std.testing.expect(!std.meta.eql(source_stamp, fixture.grid.installedGeometry(coords, .construction).?));
    try std.testing.expect(cache.hasStaticSelection(id, instance));
    stamp.chunk_revision += 1;
    stamp.surface_revision += 1;
    try applyConstructionChunkForTest(&fixture, .initEmpty(), stamp, &.{});
    try std.testing.expect(!Game.includeConstructionPortion(game, id, instance));
}

fn testCurrentConstructionOwner(optimistic: bool) !void {
    const a = std.testing.allocator;
    const runtime = @import("blueprint_runtime.zig");
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 1);
    const game = &fixture.game;
    const world = &game.world.?;
    const cache = &game.construction_cache;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const id = game.layout().encodeChunkCoords(coords);
    const cell: [3]u32 = .{ 40, 40, 40 };
    const first = world.blueprints.instances.get(1).?;
    const first_identity: construction_stream.Identity = .{ .world_session = 91, .id = 1, .lifetime = first.lifetime };
    _ = cache.acceptSession(91);
    try cache.definitionInstalled(a, 1);
    try cache.requestSnapshot(a, first_identity);
    var package: world_data_service.ResponsePackage = .{ .world_session = 91 };
    defer package.deinit(a);
    try package.construction_updates.append(a, .{ .snapshot = try construction_stream.Snapshot.borrow(first_identity, first).clone(a) });
    try std.testing.expect(game.applyPackage(&package));
    var base = WorldChunk.initEmpty();
    defer base.deinit(a);
    _ = base.apply(a, .{ 8, 8, 7 }, .{ .put = .sand });
    var stamp: construction_stream.GeometryStamp = .{ .subscription_id = 1, .surface_revision = 1, .composition_revision = 1 };
    try applyConstructionChunkForTest(&fixture, base.clone(a), stamp, &.{.{ .identity = first_identity, .site_revision = first.revision }});
    try std.testing.expect(cache.geometryInstalled(id, stamp));
    try fixture.grid.chunks.append(a, .{ .chunk_origin = coords, .geometry_stamp = stamp });
    const source_stamp: construction_stream.GeometryStamp = .{ .surface_revision = 1 };
    try fixture.grid.chunks.append(a, .{ .chunk_origin = coords, .layer = .construction, .geometry_stamp = source_stamp });
    const first_complete: construction_stream.Delta = .{ .identity = first_identity, .base_revision = first.revision, .revision = first.revision + 3, .fulfilled_indices = &.{0}, .transfers = &.{.{ .instance_id = 1, .chunk_id = id, .terrain_revision = 1 }}, .phase = .complete };
    try package.construction_updates.append(a, .{ .delta = try first_complete.clone(a) });
    try std.testing.expect(game.applyPackage(&package));
    // Completion alone cannot authorize the pre-materialization terrain data.
    try std.testing.expectEqual(null, world.physicalBlock(cell));
    var materialized = base.clone(a);
    defer materialized.deinit(a);
    _ = materialized.apply(a, .{ 8, 8, 8 }, .{ .put = .planks });
    stamp = .{ .subscription_id = 1, .chunk_revision = 1, .surface_revision = 2, .composition_revision = 2 };
    try applyConstructionChunkForTest(&fixture, materialized.clone(a), stamp, &.{.{ .identity = first_identity, .site_revision = first_complete.revision, .transferred = true, .terrain_revision = 1 }});
    stamp = .{ .subscription_id = 1, .chunk_revision = 2, .surface_revision = 3, .composition_revision = 3 };
    try applyConstructionChunkForTest(&fixture, base.clone(a), stamp, &.{});
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, world.physicalBlock(cell).?);

    // The old source remains for display while a new site owns the same target.
    var second = try world.blueprints.prepareInstance(a, game.layout(), 2, 1, 1, cell, 0);
    defer second.deinit(a);
    const second_identity: construction_stream.Identity = .{ .world_session = 91, .id = 2, .lifetime = second.lifetime };
    try cache.requestSnapshot(a, second_identity);
    try package.construction_updates.append(a, .{ .snapshot = try construction_stream.Snapshot.borrow(second_identity, second).clone(a) });
    try std.testing.expect(game.applyPackage(&package));
    stamp.surface_revision += 1;
    stamp.composition_revision += 1;
    try applyConstructionChunkForTest(&fixture, base.clone(a), stamp, &.{.{ .identity = second_identity, .site_revision = second.revision }});
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, world.physicalBlock(cell).?);
    if (optimistic) {
        const operation: world_module.BlockOperation = .{ .block = cell, .action = .{ .put = .planks }, .blueprint = .{ .instance_id = 2, .cell_index = 0 } };
        try std.testing.expectEqual(world_module.OperationStatus.success, world.tryOperation(operation).status);
        world.pending_operations.items[0].request_id = 77;
        try std.testing.expect(!world.blueprints.instances.get(2).?.isFulfilled(0));
        try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, world.physicalBlock(cell).?);
        world.acknowledgeOperation(77);
    }
    const second_fill: construction_stream.Delta = .{ .identity = second_identity, .base_revision = second.revision, .revision = second.revision + 1, .fulfilled_indices = &.{0}, .phase = .materializing };
    try package.construction_updates.append(a, .{ .delta = try second_fill.clone(a) });
    try std.testing.expect(game.applyPackage(&package));
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, world.blueprints.physicalAt(cell).material);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, world.physicalBlock(cell).?);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, world.getChunk(coords).?.content.getBlock(.{ 8, 8, 8 }));
    const retained = world.blueprints.instances.get(1).?;
    try std.testing.expectEqual(runtime.Phase.complete, retained.phase);
    try std.testing.expect(!cache.portionReady(id, retained, 1));
    try std.testing.expectEqual(source_stamp, fixture.grid.installedGeometry(coords, .construction).?);

    // The current owner's own terrain proof still guards data before its
    // lifecycle update, including metadata for a subsequent ordinary removal.
    stamp = .{ .subscription_id = 1, .chunk_revision = 3, .surface_revision = 5, .composition_revision = 5 };
    try applyConstructionChunkForTest(&fixture, materialized.clone(a), stamp, &.{.{ .identity = second_identity, .site_revision = second_fill.revision + 1, .transferred = true, .terrain_revision = 3 }});
    stamp = .{ .subscription_id = 1, .chunk_revision = 4, .surface_revision = 6, .composition_revision = 6 };
    try package.responses.append(a, .{
        .coords = coords,
        .subscription_id = 1,
        .chunk_revision = stamp.chunk_revision,
        .surface_revision = stamp.surface_revision,
        .composition = try (construction_stream.ChunkComposition{ .revision = stamp.composition_revision }).clone(a),
        .data = .{ .boundaries = @splat(.{}) },
    });
    try std.testing.expect(game.applyPackage(&package));
    try std.testing.expectEqual(null, world.physicalBlock(cell));
    package.responses.clearRetainingCapacity();
    const second_complete: construction_stream.Delta = .{ .identity = second_identity, .base_revision = second_fill.revision, .revision = second_fill.revision + 2, .transfers = &.{.{ .instance_id = 2, .chunk_id = id, .terrain_revision = 3 }}, .phase = .complete };
    try package.construction_updates.append(a, .{ .delta = try second_complete.clone(a) });
    try std.testing.expect(game.applyPackage(&package));
    // With both sources complete, every retained terrain barrier still applies:
    // the first source's v2 proof cannot authorize data older than B's v4 proof.
    try std.testing.expectEqual(null, world.physicalBlock(cell));
    try applyConstructionChunkForTest(&fixture, base.clone(a), stamp, &.{});
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, world.physicalBlock(cell).?);
}

test "construction current target takes precedence over retained sources after fulfillment" {
    try testCurrentConstructionOwner(false);
}

test "construction current target takes precedence over retained sources during optimistic fulfillment" {
    try testCurrentConstructionOwner(true);
}

test "construction discovery outside the visible set blocks collision and targeting until resync" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 1);
    const game = &fixture.game;
    const world = &game.world.?;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const instance = world.blueprints.instances.get(1).?;
    const identity: construction_stream.Identity = .{ .world_session = 91, .id = 1, .lifetime = instance.lifetime };
    try fixture.subscribe(coords, 2, .surface);
    var package: world_data_service.ResponsePackage = .{ .world_session = 91 };
    defer package.responses.deinit(a);
    try package.responses.append(a, .{
        .coords = coords,
        .subscription_id = 2,
        .composition = try (construction_stream.ChunkComposition{ .revision = 1, .sites = &.{.{ .identity = identity, .site_revision = instance.revision }} }).clone(a),
        .data = .unreachable_chunk,
    });
    try std.testing.expect(game.applyPackage(&package));
    try std.testing.expect(!world.hasChunk(coords));
    try std.testing.expectEqual(null, world.physicalBlock(.{ 40, 40, 40 }));
    const origin: Position = @floatFromInt(game.layout().origin_chunk * @as(ChunkCoords, @splat(consts.CHUNK_SIZE)));
    const feet = Position{ 40.5, 40.5, 40.1 } - origin;
    var query: terrain_collision.Query = .{ .world = world, .body = .{ .half_width = 0.2, .height = 0.5 } };
    try std.testing.expectEqual(terrain_collision.Overlap.missing, query.overlap(feet, true));
    try std.testing.expectError(error.ChunkNotReceived, block_targeting.cast(world, feet, .{ 1, 0, 0 }));
    try std.testing.expect(game.construction_cache.requests.items.len != 0);
}

test "construction invalid delta lifecycle resynchronizes before changing cached progress" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 2);
    const game = &fixture.game;
    const instance = game.world.?.blueprints.instances.get(1).?;
    const identity: construction_stream.Identity = .{ .world_session = 91, .id = 1, .lifetime = instance.lifetime };
    const snapshot = construction_stream.Snapshot.borrow(identity, instance);
    _ = game.construction_cache.acceptSession(91);
    try game.construction_cache.definitionInstalled(a, 1);
    try game.construction_cache.requestSnapshot(a, identity);
    game.construction_cache.snapshotInstalled(snapshot);
    try game.applyConstructionUpdate(.{ .delta = .{ .identity = identity, .base_revision = instance.revision, .revision = instance.revision + 1, .fulfilled_indices = &.{0}, .phase = .complete } });
    try std.testing.expect(!game.world.?.blueprints.instances.get(1).?.isFulfilled(0));
    try std.testing.expectEqual(instance.revision, game.world.?.blueprints.instances.get(1).?.revision);
    try game.applyConstructionUpdate(.{ .snapshot = snapshot });
    try game.applyConstructionUpdate(.{ .delta = .{
        .identity = identity,
        .base_revision = instance.revision,
        .revision = instance.revision + 1,
        .fulfilled_indices = &.{ 0, 1 },
        .phase = .complete,
        .transfers = &.{.{ .instance_id = 1, .chunk_id = instance.target_groups[0].chunk_id, .terrain_revision = 0 }},
    } });
    try std.testing.expectEqual(@as(u32, 2), game.world.?.blueprints.instances.get(1).?.remaining);
    try std.testing.expect(!game.world.?.blueprints.instances.get(1).?.target_groups[0].transferred);
    try game.applyConstructionUpdate(.{ .snapshot = snapshot });
    try game.applyConstructionUpdate(.{ .delta = .{ .identity = identity, .base_revision = instance.revision, .revision = instance.revision + 1, .fulfilled_indices = &.{0}, .phase = .building } });
    try std.testing.expect(game.world.?.blueprints.instances.get(1).?.isFulfilled(0));
    try std.testing.expectEqual(@as(u32, 1), game.world.?.blueprints.instances.get(1).?.remaining);
}

test "construction renewed dependency survives resync allocation failure during bounded eviction" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 129);
    const game = &fixture.game;
    const instance = game.world.?.blueprints.instances.get(1).?;
    const identity: construction_stream.Identity = .{ .world_session = 91, .id = 1, .lifetime = instance.lifetime };
    const cache = &game.construction_cache;
    _ = cache.acceptSession(91);
    try cache.definitionInstalled(a, 1);
    try cache.requestSnapshot(a, identity);
    cache.snapshotInstalled(construction_stream.Snapshot.borrow(identity, instance));
    game.removeChunkByIdIfNeeded(game.layout().encodeChunkCoords(.{ 1, 1, 1 }));
    _ = game.chunk_subscriptions.remove(game.layout().encodeChunkCoords(.{ 1, 1, 1 }));
    game.evictConstructionSources();
    try std.testing.expectEqual(@as(usize, 4), game.world.?.blueprints.instances.get(1).?.cleanup_cursor);
    try fixture.subscribe(.{ 2, 1, 1 }, 2, .blocks);
    cache.requests.clearAndFree(a);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    game.allocator = failing.allocator();
    game.evictConstructionSources();
    game.allocator = a;
    try std.testing.expectEqual(@as(usize, 4), game.world.?.blueprints.instances.get(1).?.cleanup_cursor);
    try std.testing.expect(game.construction_evictions.contains(1));
    game.evictConstructionSources();
    try std.testing.expect(!game.world.?.blueprints.instances.contains(1));
    try std.testing.expect(!game.construction_evictions.contains(1));
    try std.testing.expectEqual(@as(usize, 1), cache.requests.items.len);
    try std.testing.expectEqual(identity, cache.requests.items[0].snapshot);
}

test "external command results from old world or client sessions cannot change player or blueprint state" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    game.world_client = &client;
    game.block_interaction.inventory = .sand;
    game.block_interaction.pending = .{ .request_id = 77 };
    game.blueprint_tool.mode = .capture;
    game.blueprint_tool.save = .{ .request_id = 78, .generation = game.blueprint_tool.selection.generation };
    const CommandIdentity = @import("construction_state.zig").CommandIdentity;
    for ([_]CommandIdentity{
        .{ .world_session = 90, .client_session = 12, .sequence = 1 },
        .{ .world_session = 91, .client_session = 11, .sequence = 1 },
    }) |command| {
        var package: world_data_service.ResponsePackage = .{ .world_session = 91 };
        defer package.responses.deinit(a);
        try package.responses.append(a, .{ .subscription_id = null, .coords = .{ 0, 0, 0 }, .operation = .{ .request_id = 77, .command = command, .status = .success, .player_inventory = .{ .player_id = game.player_id, .material = .dirt } }, .data = .acknowledgement });
        try std.testing.expect(game.applyPackage(&package));
        try std.testing.expectEqual(voxel_chunk_module.BlockType.sand, game.block_interaction.inventory.?);
        try std.testing.expect(!game.block_interaction.pending.?.resolved);
        const stale_blueprint: world_data_service.BlueprintResult = .{ .request_id = 78, .command = command, .kind = .save, .status = .success, .definition_id = 1 };
        try std.testing.expect(game.blueprintResultReady(stale_blueprint));
        game.acceptBlueprintResult(stale_blueprint);
        try std.testing.expectEqual(BlueprintTool.Mode.capture, game.blueprint_tool.mode);
        try std.testing.expectEqual(@as(u64, 78), game.blueprint_tool.save.?.request_id);
    }
    try std.testing.expect(game.commandResultCurrent(.{ .world_session = 91, .client_session = 12, .sequence = 2 }));
}

test "visual reconciliation dirties a later prediction invalidated in another chunk" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const a = std.testing.allocator;
    const game = &fixture.game;
    const rejected_coords: ChunkCoords = .{ 1, 1, 1 };
    const later_coords: ChunkCoords = .{ 2, 1, 1 };
    const unrelated_coords: ChunkCoords = .{ 3, 1, 1 };
    for ([_]ChunkCoords{ rejected_coords, later_coords, unrelated_coords }, 1..) |coords, token| {
        try fixture.subscribe(coords, token, .blocks);
        try game.world.?.insertChunk(coords, WorldChunk.initEmpty());
        game.loadChunkIfNeeded(coords[0], coords[1], coords[2]);
    }
    const rejected_block = [3]u32{ 40, 40, 40 };
    const later_block = [3]u32{ 72, 40, 40 };
    game.world.?.setBlockUnchecked(rejected_block, .dirt);
    game.world.?.pending_operations.items[0].request_id = 1;
    game.world.?.setBlockUnchecked(later_block, .dirt);
    game.world.?.pending_operations.items[1].request_id = 2;
    try std.testing.expect(try game.world.?.isBlockSolid(later_block));

    var saved: @import("blueprint_runtime.zig").SavedDefinition = .{
        .id = 1,
        .owner = 1,
        .name = try a.dupe(u8, "Conflicting later prediction"),
        .definition = .{ .size = .{ 1, 1, 1 }, .cells = try a.dupe(voxel_chunk_module.BlockType, &.{.planks}), .target_count = 1 },
    };
    defer saved.deinit(a);
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = saved }});
    var site = try game.world.?.blueprints.prepareInstance(a, game.layout(), 1, 1, 1, later_block, 0);
    defer site.deinit(a);
    game.dirty_chunk_ids.clearRetainingCapacity();
    game.miniature_dirty_chunks.clearRetainingCapacity();
    var package: world_data_service.ResponsePackage = .{};
    defer package.responses.deinit(a);
    defer {
        for (package.blueprint_changes.items) |*change| change.deinit(a);
        package.blueprint_changes.deinit(a);
    }
    try package.blueprint_changes.append(a, .{ .instance = try site.clone(a) });
    try package.responses.append(a, .{
        .coords = rejected_coords,
        .subscription_id = 1,
        .operation = .{ .request_id = 1, .status = .already_exists },
        .data = .acknowledgement,
    });
    try std.testing.expect(game.applyPackage(&package));
    // Publishing the authoritative site makes the later ordinary placement
    // invalid during rollback/replay, despite that chunk having no response.
    try std.testing.expect(!(try game.world.?.isBlockSolid(later_block)));
    try std.testing.expectEqual(@as(usize, 1), game.world.?.pending_operations.items.len);
    const later_id = game.layout().encodeChunkCoords(later_coords);
    try std.testing.expect(game.miniature_dirty_chunks.contains(later_id));
    try std.testing.expect(game.dirty_chunk_ids.contains(later_id));
    const unrelated_id = game.layout().encodeChunkCoords(unrelated_coords);
    try std.testing.expect(!game.miniature_dirty_chunks.contains(unrelated_id));
    try std.testing.expect(!game.dirty_chunk_ids.contains(unrelated_id));
}

test "visual miniature source follows prediction rejection and fulfillment" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const a = std.testing.allocator;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const id = game.layout().encodeChunkCoords(coords);
    const cell: [3]u32 = .{ 40, 40, 40 };
    try world.insertChunk(coords, WorldChunk.initEmpty());
    try fixture.supportSandPlacement(cell);
    world.pending_operations.clearRetainingCapacity();
    game.loadChunkIfNeeded(coords[0], coords[1], coords[2]);
    const runtime = @import("blueprint_runtime.zig");
    var saved: runtime.SavedDefinition = .{
        .id = 1,
        .owner = game.player_id,
        .name = try a.dupe(u8, "Prediction"),
        .definition = .{ .size = .{ 2, 1, 1 }, .cells = try a.dupe(voxel_chunk_module.BlockType, &.{ .sand, .sand }), .target_count = 2 },
    };
    defer saved.deinit(a);
    try world.applyBlueprintChanges(&.{.{ .definition = saved }});
    var site = try world.blueprints.prepareInstance(a, game.layout(), 1, 1, game.player_id, cell, 0);
    defer site.deinit(a);
    try world.applyBlueprintChanges(&.{.{ .instance = site }});
    try std.testing.expectEqual(@as(usize, 2), (try game.collectMiniatureCells(id)).len);
    const operation: world_module.BlockOperation = .{ .block = cell, .action = .{ .put = .sand }, .blueprint = .{ .instance_id = 1, .cell_index = 0 } };
    try std.testing.expectEqual(.success, world.tryOperation(operation).status);
    world.pending_operations.items[0].request_id = 77;
    const predicted = try game.collectMiniatureCells(id);
    try std.testing.expectEqual(@as(usize, 1), predicted.len);
    try std.testing.expectEqual([3]u32{ 9, 8, 8 }, predicted[0].local);

    // Rejection immediately restores logical occupancy and queues both visual
    // representations; the next source must restore the predicted-away target.
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = null, .operation = .{ .request_id = 77, .status = .constraint_violation }, .data = .acknowledgement }});
    try std.testing.expect(!try world.isBlockSolid(cell));
    try std.testing.expect(game.dirty_chunk_ids.contains(id));
    try std.testing.expect(game.miniature_dirty_chunks.contains(id));
    try std.testing.expectEqual(@as(usize, 2), (try game.collectMiniatureCells(id)).len);

    try std.testing.expectEqual(.success, world.tryOperation(operation).status);
    try world.applyBlueprintChanges(&.{.{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } }});
    try std.testing.expectEqual(@as(usize, 1), (try game.collectMiniatureCells(id)).len);
}

const MiniatureUpdateTest = struct {
    const Record = struct { id: u32, revision: u64, count: usize };
    records: [32]Record = undefined,
    count: usize = 0,
    failed_id: ?u32 = null,

    fn replace(self: *MiniatureUpdateTest, id: u32, _: ChunkCoords, revision: u64, cells: []const blueprint_renderer.MiniatureCell) !void {
        if (self.failed_id == id) return error.OutOfMemory;
        self.records[self.count] = .{ .id = id, .revision = revision, .count = cells.len };
        self.count += 1;
    }
};

fn waitBlueprintForTest(client: *world_data_service.Client, request_id: u64) !world_data_service.BlueprintResult {
    var results: std.ArrayList(world_data_service.BlueprintResult) = .empty;
    defer results.deinit(std.testing.allocator);
    for (0..10_000) |_| {
        client.takeBlueprintResults(&results);
        for (results.items) |result| if (result.request_id == request_id) return result;
        results.clearRetainingCapacity();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.TestBlueprintTimeout;
}

test "blueprint quarry support application preview submits to authority and retains foundation rejection" {
    const a = std.testing.allocator;
    const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const editor = try service.createClient();
    game.world_client = try service.createClient();
    editor.publishCheckpoint(.{ .id = game.player_id, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
    const compiled = try blueprint.compile(a, .{ .size = .{ 1, 1, 1 }, .cells = &.{.planks} }, .{ .horizontal_limit = blueprint.horizontalLimit(&test_layout) });
    try std.testing.expect(compiled == .valid);
    var candidate = compiled.valid;
    // Preview borrows a client library entry; floor validation is asynchronous
    // and belongs to authority, rather than the render/retarget path.
    try game.world.?.applyBlueprintChanges(&.{.{ .definition = .{ .id = 1, .owner = game.player_id, .name = "Quarry floor", .definition = candidate.definition } }});
    const save_id = editor.trySaveBlueprint(game.player_id, "Quarry floor", &candidate) catch |err| {
        candidate.deinit(a);
        return err;
    };
    const saved = try waitBlueprintForTest(editor, save_id);
    try std.testing.expectEqual(.success, saved.status);
    const origin: [3]u32 = .{ 40, 40, test_layout.size_in_blocks[2] / 2 - consts.CHUNK_SIZE / 2 };
    const corner: [3]u32 = .{ 39, 39, origin[2] - 3 };
    const registration: extraction_commands.Registration = .{ .bounds = .{ .min = corner, .size = .{ 1, 1, 1 } } };
    try StreamingTest.registerZone(editor, registration);
    game.blueprint_tool.mode = .preview;
    game.blueprint_tool.preview = .{ .definition_id = saved.definition_id.?, .generation = 1, .origin = origin };
    game.confirmBlueprintTool();
    const pending = game.blueprint_tool.apply.?;
    const result = try waitBlueprintForTest(game.world_client.?, pending.request_id);
    try std.testing.expectEqual(.invalid, result.status);
    try std.testing.expectEqual(.foundation, result.rejection.?.code);
    try std.testing.expectEqualDeep(corner, result.rejection.?.cell.?);
    game.acceptBlueprintResult(result);
    try std.testing.expectEqual(.preview, game.blueprint_tool.mode);
    try std.testing.expectEqualDeep(result.rejection.?, game.blueprint_tool.preview.?.rejection.?);
    try std.testing.expect(game.blueprint_tool.error_message != null);
    try std.testing.expectEqual(@as(usize, 0), game.world.?.pending_operations.items.len);
    game.blueprint_tool.updatePreviewOrigin(.{ origin[0] + 4, origin[1], origin[2] });
    game.confirmBlueprintTool();
    const independent = try waitBlueprintForTest(game.world_client.?, game.blueprint_tool.apply.?.request_id);
    try std.testing.expectEqual(.success, independent.status);
}

test "construction progress stays local through actual service packages and resync refreshes the footprint" {
    const a = std.testing.allocator;
    const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
    defer service.destroy();
    const editor = try service.createClient();
    editor.publishCheckpoint(.{ .id = 1, .feet = .{ 64.5, 72.5, 112 }, .yaw = 0, .pitch = 0 });
    var cells = @as([129]voxel_chunk_module.BlockType, @splat(.none));
    @memset(cells[0..4], .planks);
    cells[128] = .planks;
    const compiled = try blueprint.compile(a, .{ .size = .{ 129, 1, 1 }, .cells = &cells }, .{ .horizontal_limit = blueprint.horizontalLimit(&test_layout) });
    try std.testing.expect(compiled == .valid);
    var candidate = compiled.valid;
    const saved_request = editor.trySaveBlueprint(1, "Local progress", &candidate) catch |err| {
        candidate.deinit(a);
        return err;
    };
    const saved = try waitBlueprintForTest(editor, saved_request);
    try std.testing.expectEqual(.success, saved.status);
    const origin: [3]u32 = .{ 64, 72, 112 };
    const applied = try waitBlueprintForTest(editor, try editor.tryApplyBlueprint(1, saved.definition_id.?, origin, 0));
    try std.testing.expectEqual(@as(?world_data_service.BlueprintRejection, null), applied.rejection);
    try std.testing.expectEqual(.success, applied.status);

    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    game.world_client = try service.createClient();
    for (2..7) |x| {
        const coords: ChunkCoords = .{ @intCast(x), 2, 3 };
        const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, 3, 4);
        try fixture.subscribe(coords, token, .blocks);
    }
    while (!fixture.settled() or !world.blueprints.instances.contains(applied.instance_id.?)) try fixture.waitAndApplyPackages();
    const initial = world.blueprints.instances.get(applied.instance_id.?).?;
    try std.testing.expectEqual(@as(usize, 5), initial.box_chunks.len);
    var miniatures: MiniatureUpdateTest = .{};
    game.updateMiniatureChunks(&miniatures);
    try std.testing.expectEqual(@as(usize, 5), miniatures.count);
    try std.testing.expect(game.rebuildConstructionChunks());
    try std.testing.expectEqual(@as(usize, 5), fixture.grid.chunks_to_upload.items.len);
    // All targets are pending, so the actual empty-layer install needs no GPU.
    try std.testing.expect(fixture.grid.tryUploadToGPU(undefined));
    const distant_coords: ChunkCoords = .{ 6, 2, 3 };
    const distant_id = test_layout.encodeChunkCoords(distant_coords);
    const distant_stamp = fixture.grid.installedGeometry(distant_coords, .construction).?;
    game.dirty_chunk_ids.clearRetainingCapacity();

    var construction_rebuilds: usize = 0;
    for (0..4) |index| {
        const result = try StreamingTest.serviceOperation(editor, .{
            .block = .{ origin[0] + @as(u32, @intCast(index)), origin[1], origin[2] },
            .action = .{ .put = .planks },
            .blueprint = .{ .instance_id = initial.id, .cell_index = @intCast(index) },
        });
        try std.testing.expectEqual(world_module.OperationStatus.success, result.status);
        try std.testing.expect(try game.world_client.?.waitPackages(&game.chunk_packages));
        for (game.chunk_packages.items) |*package| {
            // This observer gets the real progress delta, without terrain or
            // whole-box metadata acknowledgments generated solely by the fill.
            try std.testing.expectEqual(@as(usize, 0), package.responses.items.len);
            try std.testing.expectEqual(@as(usize, 1), package.construction_updates.items.len);
            try std.testing.expectEqual(@import("blueprint_runtime.zig").Phase.building, package.construction_updates.items[0].delta.phase.?);
            try std.testing.expect(game.applyPackage(package));
            package.responses.deinit(a);
        }
        game.chunk_packages.clearRetainingCapacity();
        try std.testing.expect(world.blueprints.instances.get(initial.id).?.isFulfilled(@intCast(index)));
        try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, world.physicalBlock(.{ origin[0] + @as(u32, @intCast(index)), origin[1], origin[2] }).?);
        try std.testing.expectEqual(@as(usize, 1), game.miniature_dirty_chunks.count());
        try std.testing.expectEqual(@as(usize, 2), game.construction_dirty_chunks.count());
        try std.testing.expect(!game.miniature_dirty_chunks.contains(distant_id));
        try std.testing.expect(!game.construction_dirty_chunks.contains(distant_id));
        game.updateMiniatureChunks(&miniatures);
        try std.testing.expectEqual(@as(usize, 6) + index, miniatures.count);
        try std.testing.expectEqual(test_layout.encodeChunkCoords(.{ 2, 2, 3 }), miniatures.records[miniatures.count - 1].id);
        try std.testing.expect(game.rebuildConstructionChunks());
        construction_rebuilds += fixture.grid.chunks_to_upload.items.len;
        try std.testing.expectEqual(@as(usize, 2), fixture.grid.chunks_to_upload.items.len);
        for (fixture.grid.chunks_to_upload.items) |upload| try std.testing.expect(upload.chunk_coords[0] == 2 or upload.chunk_coords[0] == 3);
        try std.testing.expectEqual(distant_stamp, fixture.grid.installedGeometry(distant_coords, .construction).?);
        fixture.grid.cancelPendingChunkLayer(.{ 2, 2, 3 }, .construction);
        fixture.grid.cancelPendingChunkLayer(.{ 3, 2, 3 }, .construction);
    }
    try std.testing.expectEqual(@as(usize, 8), construction_rebuilds);
    try std.testing.expectEqual(@as(usize, 9), miniatures.count); // Five initial sources, four changed sources.

    const identity = game.construction_cache.siteIdentity(initial.id).?;
    try game.construction_cache.invalidate(a, identity);
    game.flushConstructionRequests();
    try fixture.waitAndApplyPackages();
    try std.testing.expectEqual(@as(usize, 5), game.construction_dirty_chunks.count());
    try std.testing.expectEqual(@as(usize, 5), game.miniature_dirty_chunks.count());
    game.updateMiniatureChunks(&miniatures);
    try std.testing.expectEqual(@as(usize, 14), miniatures.count);
    try std.testing.expectEqual(@as(u32, 1), world.blueprints.instances.get(initial.id).?.remaining);

    // The last fill is a lifecycle change and still refreshes every source.
    const last = try StreamingTest.serviceOperation(editor, .{
        .block = .{ origin[0] + 128, origin[1], origin[2] },
        .action = .{ .put = .planks },
        .blueprint = .{ .instance_id = initial.id, .cell_index = 128 },
    });
    try std.testing.expectEqual(world_module.OperationStatus.success, last.status);
    try fixture.waitAndApplyPackages();
    try std.testing.expectEqual(@as(u32, 0), world.blueprints.instances.get(initial.id).?.remaining);
    try std.testing.expect(world.blueprints.instances.get(initial.id).?.phase != .building);
    try std.testing.expectEqual(@as(usize, 5), game.miniature_dirty_chunks.count());
}

test "miniature cache resolves own changes once and reuses sources for camera and neighbor terrain" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 2);
    const game = &fixture.game;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const id = game.layout().encodeChunkCoords(coords);
    const camera_origin = @as(@Vector(3, f64), @floatFromInt(coords - game.layout().origin_chunk)) * @as(@Vector(3, f64), @splat(consts.CHUNK_SIZE));
    const neighbor: ChunkCoords = .{ 2, 1, 1 };
    try game.world.?.insertChunk(neighbor, WorldChunk.initEmpty());
    game.loadChunkIfNeeded(neighbor[0], neighbor[1], neighbor[2]);
    var updates: MiniatureUpdateTest = .{};
    game.updateMiniatureChunks(&updates);
    try std.testing.expectEqual(@as(usize, 2), updates.count);
    try std.testing.expectEqual(@as(usize, 0), game.miniature_dirty_chunks.count());
    for (0..4) |frame| {
        fixture.camera.updatePosition(camera_origin + @Vector(3, f64){ @floatFromInt(frame), 0, 0 });
        game.buildBlueprintRenderInstances();
        game.markChunkDirtyIfLoaded(neighbor);
        game.updateMiniatureChunks(&updates);
    }
    try std.testing.expectEqual(@as(usize, 2), updates.count);
    try std.testing.expectEqual(@as(usize, 12), game.blueprint_render_instances.items.len);
    // This source changes; only its face neighbor's terrain is invalidated.
    game.markChunksAroundBlockDirty(.{ 63, 40, 40 });
    try std.testing.expect(game.miniature_dirty_chunks.contains(id));
    try std.testing.expect(!game.miniature_dirty_chunks.contains(game.layout().encodeChunkCoords(neighbor)));
    game.updateMiniatureChunks(&updates);
    try std.testing.expectEqual(@as(usize, 3), updates.count);
    try std.testing.expectEqual(id, updates.records[2].id);
    try std.testing.expectEqual(@as(usize, 2), updates.records[2].count);
}

test "site frame discovery covers sparse and dense chunk directories" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 25); // One site spans two chunk records.
    const game = &fixture.game;
    const neighbor: ChunkCoords = .{ 2, 1, 1 };
    try game.world.?.insertChunk(neighbor, WorldChunk.initEmpty());
    game.loadChunkIfNeeded(neighbor[0], neighbor[1], neighbor[2]);
    const origin: @Vector(3, f64) = @floatFromInt(neighbor - game.layout().origin_chunk);
    const camera_pos = origin * @as(@Vector(3, f64), @splat(consts.CHUNK_SIZE));
    for ([_]i32{ 3, 0 }) |radius| {
        game.render_radius = radius;
        fixture.camera.updatePosition(camera_pos);
        game.buildBlueprintRenderInstances();
        try std.testing.expectEqual(blueprint_renderer.frame_instance_count, game.blueprint_render_instances.items.len);
        fixture.camera.updatePosition(camera_pos + @Vector(3, f64){ 0, 160, 0 });
        game.buildBlueprintRenderInstances();
        try std.testing.expectEqual(0, game.blueprint_render_instances.items.len);
    }
}

test "miniature cache failures retain the latest source while shrinking chunks progress" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    // The twenty-fifth target crosses into the next chunk, giving it a live
    // miniature source that fulfillment must shrink to zero.
    try prepareMiniatureSite(&fixture, 25);
    const game = &fixture.game;
    const growing_id = game.layout().encodeChunkId(1, 1, 1);
    const shrinking: ChunkCoords = .{ 2, 1, 1 };
    const shrinking_id = game.layout().encodeChunkCoords(shrinking);
    try game.world.?.insertChunk(shrinking, WorldChunk.initEmpty());
    game.loadChunkIfNeeded(shrinking[0], shrinking[1], shrinking[2]);
    var updates: MiniatureUpdateTest = .{};
    game.updateMiniatureChunks(&updates);
    try std.testing.expectEqual(@as(usize, 2), updates.count);
    game.markMiniatureChunkDirty(growing_id);
    try game.world.?.applyBlueprintChangesObserved(&.{.{ .fulfill = .{ .instance_id = 1, .cell_index = 24 } }}, .{
        .context = game,
        .instance_published = Game.observeBlueprintInstance,
        .fulfilled = Game.observeBlueprintFulfilled,
    });
    updates.failed_id = growing_id;
    game.updateMiniatureChunks(&updates);
    try std.testing.expectEqual(@as(usize, 3), updates.count);
    try std.testing.expectEqual(shrinking_id, updates.records[2].id);
    try std.testing.expectEqual(@as(usize, 0), updates.records[2].count);
    try std.testing.expectEqual(@as(usize, 1), game.miniature_dirty_chunks.count());
    const failed_revision = game.miniature_dirty_chunks.get(growing_id).?;
    var package: world_data_service.ResponsePackage = .{};
    defer package.responses.deinit(game.allocator);
    defer {
        for (package.blueprint_changes.items) |*change| change.deinit(game.allocator);
        package.blueprint_changes.deinit(game.allocator);
    }
    try package.blueprint_changes.append(game.allocator, .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } });
    try std.testing.expect(game.applyPackage(&package));
    try std.testing.expect(game.miniature_dirty_chunks.get(growing_id).? != failed_revision);
    updates.failed_id = null;
    game.updateMiniatureChunks(&updates);
    try std.testing.expectEqual(@as(usize, 4), updates.count);
    try std.testing.expectEqual(growing_id, updates.records[3].id);
    try std.testing.expectEqual(@as(usize, 23), updates.records[3].count);
    try std.testing.expectEqual(@as(usize, 0), game.miniature_dirty_chunks.count());
}

test "miniature cache accepts surface-only fulfillment immediately without terrain publication waiting" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 1);
    const game = &fixture.game;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const id = game.layout().encodeChunkCoords(coords);
    var updates: MiniatureUpdateTest = .{};
    game.updateMiniatureChunks(&updates);
    try fixture.subscribe(coords, 2, .surface);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 2, .chunk_revision = 1, .surface_revision = 1, .data = .{ .surface = .{} } }});
    try std.testing.expect(!game.world.?.hasChunk(coords));
    try std.testing.expect(game.miniature_dirty_chunks.contains(id));
    try std.testing.expectEqual(@as(usize, 1), fixture.grid.chunks_to_upload.items.len);
    game.updateMiniatureChunks(&updates);
    try std.testing.expectEqual(@as(usize, 1), updates.records[1].count);
    var package: world_data_service.ResponsePackage = .{};
    defer package.responses.deinit(game.allocator);
    defer {
        for (package.blueprint_changes.items) |*change| change.deinit(game.allocator);
        package.blueprint_changes.deinit(game.allocator);
    }
    try package.blueprint_changes.append(game.allocator, .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } });
    try std.testing.expect(game.applyPackage(&package));
    game.updateMiniatureChunks(&updates);
    try std.testing.expectEqual(@as(usize, 0), updates.records[2].count);
    try std.testing.expectEqual(@as(usize, 0), game.miniature_dirty_chunks.count());
}

test "miniature cache invalidates accepted snapshots and clears obligations on eviction" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 1);
    const game = &fixture.game;
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const id = game.layout().encodeChunkCoords(coords);
    var updates: MiniatureUpdateTest = .{};
    game.updateMiniatureChunks(&updates);
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 99, .chunk_revision = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 8, 8, 8 }, 1) } } }});
    try std.testing.expect(!game.miniature_dirty_chunks.contains(id));
    try fixture.apply(&.{.{ .coords = coords, .subscription_id = 1, .chunk_revision = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(.{ 8, 8, 8 }, 1) } } }});
    try std.testing.expect(game.miniature_dirty_chunks.contains(id));
    game.updateMiniatureChunks(&updates);
    // Raw terrain cannot fulfill a simulation-owned target without progress or
    // transfer metadata. Its pending miniature remains the selected source.
    try std.testing.expectEqual(@as(usize, 1), updates.records[1].count);
    game.markMiniatureChunkDirty(id);
    game.removeChunkByIdIfNeeded(id);
    try std.testing.expect(!game.miniature_dirty_chunks.contains(id));
    game.loadChunkIfNeeded(coords[0], coords[1], coords[2]);
    try std.testing.expect(game.miniature_dirty_chunks.contains(id));
    game.updateMiniatureChunks(&updates);
    try std.testing.expectEqual(@as(usize, 3), updates.count);
}

test "warehouse modal consumes Escape without pausing or replaying a held action" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    // Also compile the current dialog rendering path without requiring a GPU.
    game.drawWarehouseUI();
    const origin = StreamingTest.toolTarget();
    game.block_interaction.press(.key);
    game.warehouse_tool.dialog = .{ .creation = .{ .aim_cell = origin, .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, origin, .{ 1, 1 }) } };
    game.updateBlueprintInputBlock();
    try std.testing.expect(!fixture.engine.paused);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    try std.testing.expect(game.block_interaction.requested == null);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .e, .mods = .{} }));
    try std.testing.expect(game.block_interaction.requested == null);
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try std.testing.expect(game.warehouse_tool.dialog == null);
    try std.testing.expectEqual(Game.Overlay.none, game.overlay);
    try std.testing.expect(!fixture.engine.paused and !fixture.engine.gameplay_input_blocked);
    try std.testing.expect(game.block_interaction.requested == null);
}

test "warehouse creation preview allows shared unknown halos but rejects body conflicts" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const minimum = [3]u32{ 40, 40, 40 };
    const candidate = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, minimum, .{ 1, 1 });
    try world.insertChunk(.{ 1, 1, 1 }, WorldChunk.initEmpty());
    world.setBlockUnchecked(.{ 40, 40, 39 }, .stone);
    world.setBlockUnchecked(minimum, .pallet);
    world.pending_operations.clearRetainingCapacity();
    const identity: warehouse_stream.Identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 };
    _ = world.warehouses.acceptSession(91);
    const id = game.layout().encodeChunkCoords(.{ 1, 1, 1 });
    const other = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, .{ 42, 40, 40 }, .{ 1, 1 });
    _ = try world.warehouses.installChunk(game.allocator, id, 1, 1, &.{.{ .identity = identity, .geometry = other }});
    // Its object snapshot is unknown; immutable geometry still proves halo sharing.
    try std.testing.expect(world.warehouses.record(identity) == null);
    try std.testing.expect(game.warehousePreviewValid(candidate));
    world.warehouses.removeChunk(game.allocator, id);
    world.warehouses.forget(identity);
    const adjacent = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, .{ 41, 40, 40 }, .{ 1, 1 });
    _ = try world.warehouses.installChunk(game.allocator, id, 1, 2, &.{.{ .identity = identity, .geometry = adjacent }});
    try std.testing.expect(!game.warehousePreviewValid(candidate));
}

test "warehouse creation submits the chosen material and role and closes after registration" {
    for ([_]bool{ true, false }) |discovery_first| try testWarehouseCreation(discovery_first);
}

fn testWarehouseCreation(discovery_first: bool) !void {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const pallet: [3]u32 = .{ 40, 40, 40 };
    const coords: ChunkCoords = .{ 1, 1, 1 };
    try fixture.subscribe(coords, 1, .blocks);
    try world.insertChunk(coords, WorldChunk.initEmpty());
    try std.testing.expect(world.warehouses.acceptSession(91));
    const chunk_id = game.layout().encodeChunkCoords(coords);
    _ = try world.warehouses.installChunk(a, chunk_id, 1, 0, &.{});
    world.setBlockUnchecked(.{ 40, 40, 39 }, .stone);
    world.setBlockUnchecked(pallet, .pallet);
    world.pending_operations.clearRetainingCapacity();
    var viewpoint: Position = undefined;
    inline for (0..3) |axis| viewpoint[axis] = @as(f64, @floatFromInt(pallet[axis])) - @as(f64, @floatFromInt(game.layout().origin_chunk[axis] * consts.CHUNK_SIZE)) + 0.5;
    viewpoint[1] -= 3;
    viewpoint[2] -= 0.4;
    fixture.camera.updatePosition(viewpoint);
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(a);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.command_ledger.deinit(a, &service.command_budget);
    defer client.warehouse_results.items.deinit(a);
    game.world_client = &client;

    try std.testing.expect(game.blockHitInReach() != null);
    try std.testing.expectEqualDeep(pallet, game.blockHitInReach().?.block);
    try std.testing.expect(game.warehousePreviewValid(try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, pallet, .{ 1, 1 })));
    game.openWarehouseInView();
    try std.testing.expectEqual(.normal, game.warehouse_tool.dialog.?.creation.role);
    game.warehouse_tool.dialog.?.creation.role = .requesting;
    game.closeWarehouseDialog();
    game.confirmWarehouseCreation();
    try std.testing.expectEqual(@as(usize, 0), service.requests.items.items.len);
    try std.testing.expectEqual(@as(u32, 0), world.warehouses.objects.count());
    try std.testing.expectEqual(voxel_chunk_module.BlockType.pallet, world.physicalBlock(pallet).?);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);

    game.openWarehouseInView();
    try std.testing.expectEqual(.normal, game.warehouse_tool.dialog.?.creation.role);
    game.warehouse_tool.selected_material = .plain_concrete;
    game.warehouse_tool.dialog.?.creation.role = .providing;
    game.confirmWarehouseCreation();
    try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
    const request = service.requests.items.items[0].warehouse;
    try std.testing.expectEqualDeep(pallet, request.payload.action.register.aim_cell);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.plain_concrete, request.payload.action.register.material);
    try std.testing.expectEqual(.providing, request.payload.action.register.role);
    try std.testing.expectEqual(request.request_id, game.warehouse_tool.pending_dialog.?);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
    game.confirmWarehouseCreation();
    try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
    const created: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
        .geometry = game.warehouse_tool.dialog.?.creation.geometry,
        .material = .plain_concrete,
        .role = .providing,
        .active = 1,
        .revision = 1,
    };
    var discovery: world_data_service.ResponsePackage = .{ .world_session = 91 };
    defer discovery.deinit(a);
    try discovery.responses.append(a, .{
        .coords = coords,
        .subscription_id = 1,
        .warehouse_revision = 1,
        .warehouse_refs = try a.dupe(warehouse_stream.Reference, &.{.{ .identity = created.identity, .geometry = created.geometry }}),
        .composition = .{ .revision = 1, .sites = &.{} },
        .data = .acknowledgement,
    });
    if (discovery_first) try std.testing.expect(game.applyPackage(&discovery));
    try client.warehouse_results.items.append(a, .{
        .request_id = request.request_id,
        .resolved_sequence = 1,
        .status = .success,
        .warehouse = created,
        .registration_discovery_revision = 1,
    });
    game.receiveWarehouseResults();
    try std.testing.expect(game.warehouse_tool.pending_dialog == null);
    try std.testing.expect(game.warehouse_tool.dialog == null);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);
    if (discovery_first) {
        try std.testing.expectEqualDeep(created, world.warehouses.record(created.identity).?);
    } else {
        try std.testing.expectEqual(.unknown, std.meta.activeTag(world.warehouseOccupancy(pallet)));
        handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
        try std.testing.expectEqual(null, game.warehouse_tool.dialog);
        try std.testing.expect(game.applyPackage(&discovery));
    }
    game.flushWarehouseSubscriptions();
    try std.testing.expectEqual(@as(usize, 2), service.requests.items.items.len);
    const subscription = service.requests.items.items[1].warehouse_subscribe;
    try std.testing.expectEqual(created.identity, subscription.identity);
    try std.testing.expectEqual(.unknown, std.meta.activeTag(world.warehouseOccupancy(pallet)));
    var snapshot: world_data_service.ResponsePackage = .{ .world_session = 91 };
    defer snapshot.deinit(a);
    try snapshot.warehouse_updates.append(a, .{ .snapshot = .{
        .identity = created.identity,
        .record = created,
        .subscription_id = subscription.token,
        .resolved_sequence = 1,
    } });
    try std.testing.expect(game.applyPackage(&snapshot));
    try std.testing.expectEqualDeep(created, world.warehouses.record(created.identity).?);
    handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
    const dialog = game.warehouse_tool.dialog orelse return error.WarehouseManagementDidNotOpen;
    try std.testing.expectEqual(.management, std.meta.activeTag(dialog));
    try std.testing.expectEqual(created.identity, dialog.management);
}

test "warehouse quarry support confirmation submits only with current known floors" {
    const a = std.testing.allocator;
    const Floor = enum { valid, missing, quarry, invalidated };
    for (std.enums.values(Floor)) |floor_state| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        const world = &game.world.?;
        const minimum: [3]u32 = .{ 40, 40, 32 };
        const candidate = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, minimum, .{ 2, 2 });
        const floor_coords: ChunkCoords = .{ 1, 1, 0 };
        try world.insertChunk(floor_coords, WorldChunk.initEmpty());
        try world.insertChunk(.{ 1, 1, 1 }, WorldChunk.initEmpty());
        for (40..42) |y| for (40..42) |x| {
            world.setBlockUnchecked(.{ @intCast(x), @intCast(y), 31 }, .stone);
            world.setBlockUnchecked(.{ @intCast(x), @intCast(y), 32 }, .pallet);
        };
        world.pending_operations.clearRetainingCapacity();
        var viewpoint: Position = undefined;
        inline for (0..3) |axis| viewpoint[axis] = @as(f64, @floatFromInt(minimum[axis])) - @as(f64, @floatFromInt(game.layout().origin_chunk[axis] * consts.CHUNK_SIZE)) + 0.5;
        fixture.camera.updatePosition(viewpoint);
        try std.testing.expect(game.warehouseWithinReach(candidate, null, 0, 0));
        try std.testing.expect(game.warehousePreviewValid(candidate));
        game.warehouse_tool.dialog = .{ .creation = .{ .aim_cell = minimum, .geometry = candidate } };
        game.warehouse_tool.selected_material = .limestone;
        var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
        defer service.requests.items.deinit(a);
        var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
        defer client.command_ledger.deinit(a, &service.command_budget);
        game.world_client = &client;

        const floor: [3]u32 = .{ 41, 41, 31 };
        const local = world_module.splitBlockCoords(floor)[1];
        const id = game.layout().encodeChunkCoords(floor_coords);
        switch (floor_state) {
            .valid => {},
            // Floor residency is independent of the pallet/clearance chunk.
            .missing => world.removeChunk(floor_coords),
            .quarry, .invalidated => {
                // Handoff only the farthest member's floor after the dialog
                // opened. Its physical stone and the pallet base remain.
                var raw = world.getChunk(floor_coords).?.clone(a);
                try std.testing.expectEqual(world_module.OperationStatus.success, raw.apply(a, local, .remove));
                raw.chunk_revision = 5;
                try fixture.subscribe(floor_coords, 7, .blocks);
                try fixture.apply(&.{.{
                    .coords = floor_coords,
                    .subscription_id = 7,
                    .chunk_revision = 5,
                    .data = .{ .blocks = .{ .chunk = raw } },
                    .extraction_zone = .{ .snapshot = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 5, .revision = 1, .claims = try a.dupe(extraction_stream.Record, &.{.{ .id = 1, .bounds = .{ .min = floor, .size = .{ 1, 1, 1 } } }}), .cells = try a.dupe(extraction_stream.Cell, &.{.{ .index = transformations.index(local), .value = .{ .material = .stone } }}) } },
                }});
                try std.testing.expectEqual(voxel_chunk_module.BlockType.stone, world.physicalBlock(floor).?);
                if (floor_state == .invalidated) world.invalidateExtractionSource(id);
            },
        }
        // Exercise the production Register button's action, including command
        // admission and pending-dialog ownership, rather than its preview alone.
        game.confirmWarehouseCreation();
        if (floor_state == .valid) {
            try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
            const request = service.requests.items.items[0].warehouse;
            try std.testing.expectEqualDeep(minimum, request.payload.action.register.aim_cell);
            try std.testing.expectEqual(voxel_chunk_module.BlockType.limestone, request.payload.action.register.material);
            try std.testing.expectEqual(request.request_id, game.warehouse_tool.pending_dialog.?);
            try std.testing.expectEqual(@as(u64, 2), client.next_request_id);
            try std.testing.expectEqual(@as(u64, 2), client.command_ledger.next_sequence);
            game.confirmWarehouseCreation();
            try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
            try std.testing.expectEqual(request.request_id, game.warehouse_tool.pending_dialog.?);
        } else {
            try std.testing.expectEqual(@as(usize, 0), service.requests.items.items.len);
            try std.testing.expect(game.warehouse_tool.pending_dialog == null);
            try std.testing.expectEqual(@as(u64, 1), client.next_request_id);
            try std.testing.expectEqual(@as(u64, 1), client.command_ledger.next_sequence);
            try std.testing.expectEqual(@as(usize, 0), service.command_budget.records);
            try std.testing.expectEqualStrings(warehouse_tool_module.message(if (floor_state == .quarry) .invalid_support else .missing_data), game.block_action_error.message(0).?);
        }
        try std.testing.expect(game.warehouse_tool.dialog.? == .creation);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.pallet, world.physicalBlock(minimum).?);
        try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
        try std.testing.expectEqual(@as(u32, 0), world.warehouses.objects.count());
    }
}

test "warehouse role acknowledgement preserves unapplied management drafts" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(a);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.command_ledger.deinit(a, &service.command_budget);
    defer client.warehouse_results.items.deinit(a);
    game.world_client = &client;
    var record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
        .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, StreamingTest.toolTarget(), .{ 2, 1 }),
        .material = .clay,
        .active = 2,
        .enabled = false,
        .revision = 1,
    };
    const cache = &game.world.?.warehouses;
    try std.testing.expect(cache.acceptSession(91));
    _ = try cache.ensure(a, .{ .identity = record.identity, .geometry = record.geometry });
    cache.subscribed(record.identity, 7);
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } }));
    game.warehouse_tool.dialog = .{ .management = record.identity };
    cache.pin(record.identity, .dialog, true);
    game.updateBlueprintInputBlock();
    game.warehouse_tool.active_columns = 0;
    game.warehouse_tool.selected_material = .coal;

    game.changeWarehouseRole(.providing);
    const request_id = game.warehouse_tool.pending_dialog.?;
    record.role = .providing;
    record.revision = 2;
    try client.warehouse_results.items.append(a, .{ .request_id = request_id, .resolved_sequence = 1, .status = .success, .warehouse = record });
    game.receiveWarehouseResults();

    try std.testing.expectEqual(record.identity, game.warehouse_tool.dialog.?.management);
    try std.testing.expectEqualDeep(record, cache.record(record.identity).?);
    try std.testing.expectEqual(@as(i32, 0), game.warehouse_tool.active_columns);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.coal, game.warehouse_tool.selected_material);
    try std.testing.expect(game.warehouse_tool.pending_dialog == null);
    try std.testing.expect(game.warehouse_tool.pending_role_change == null);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
}

test "warehouse role changes apply immediately while running or stopped and follow live authority" {
    const a = std.testing.allocator;
    for ([_]bool{ true, false }) |enabled| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        const game = &fixture.game;
        fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
        var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
        defer service.requests.items.deinit(a);
        var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
        defer client.command_ledger.deinit(a, &service.command_budget);
        defer client.warehouse_results.items.deinit(a);
        game.world_client = &client;
        var record: @import("warehouse_state.zig").Record = .{
            .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
            .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, StreamingTest.toolTarget(), .{ 1, 1 }),
            .material = .clay,
            .active = 1,
            .stock = 1,
            .incoming = 1,
            .obligations = 2,
            .enabled = enabled,
            .revision = 1,
        };
        const cache = &game.world.?.warehouses;
        try std.testing.expect(cache.acceptSession(91));
        _ = try cache.ensure(a, .{ .identity = record.identity, .geometry = record.geometry });
        cache.subscribed(record.identity, 7);
        try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } }));
        game.warehouse_tool.dialog = .{ .management = record.identity };
        game.warehouse_tool.selected_material = record.material;
        game.warehouse_tool.active_columns = record.active;
        try std.testing.expect(!record.canManage());
        game.changeWarehouseRole(.providing);
        try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
        const request = service.requests.items.items[0].warehouse;
        try std.testing.expectEqual(record.identity, request.payload.action.set_role.identity);
        try std.testing.expectEqual(.providing, request.payload.action.set_role.role);
        try std.testing.expectEqual(request.request_id, game.warehouse_tool.pending_dialog.?);
        try std.testing.expectEqualDeep(record, cache.record(record.identity).?);
        game.changeWarehouseRole(.requesting);
        try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);

        // A newer external change wins over this command's older success cut.
        record.role = .requesting;
        record.revision = 3;
        try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7, .resolved_sequence = 1 } }));
        var earlier = record;
        earlier.role = .providing;
        earlier.revision = 2;
        try client.warehouse_results.items.append(a, .{ .request_id = request.request_id, .resolved_sequence = 1, .status = .success, .warehouse = earlier });
        game.receiveWarehouseResults();
        try std.testing.expect(game.warehouse_tool.pending_dialog == null);
        try std.testing.expect(game.warehouse_tool.pending_role_change == null);
        try std.testing.expectEqual(record.identity, game.warehouse_tool.dialog.?.management);
        try std.testing.expectEqualDeep(record, cache.record(record.identity).?);
        try std.testing.expectEqual(voxel_chunk_module.BlockType.clay, game.warehouse_tool.selected_material);
        game.changeWarehouseRole(.requesting);
        try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);

        game.changeWarehouseRole(.normal);
        const rejected = game.warehouse_tool.pending_dialog.?;
        try client.warehouse_results.items.append(a, .{ .request_id = rejected, .resolved_sequence = 2, .status = .rejected, .rejection = .busy });
        game.receiveWarehouseResults();
        try std.testing.expect(game.warehouse_tool.pending_dialog == null);
        try std.testing.expect(game.warehouse_tool.pending_role_change == null);
        try std.testing.expectEqual(record.identity, game.warehouse_tool.dialog.?.management);
        try std.testing.expectEqualDeep(record, cache.record(record.identity).?);
        try std.testing.expectEqualStrings(warehouse_tool_module.message(.busy), game.warehouse_tool.error_message.?);
        game.changeWarehouseRole(.normal);
        try std.testing.expectEqual(@as(usize, 3), service.requests.items.items.len);
        try std.testing.expect(game.warehouse_tool.error_message == null);
        game.closeWarehouseDialog();
        record.role = .normal;
        record.revision = 4;
        try client.warehouse_results.items.append(a, .{ .request_id = game.warehouse_tool.pending_dialog.?, .resolved_sequence = 3, .status = .success, .warehouse = record });
        game.receiveWarehouseResults();
        try std.testing.expect(game.warehouse_tool.dialog == null);
        try std.testing.expect(game.warehouse_tool.pending_dialog == null);
        try std.testing.expect(game.warehouse_tool.pending_role_change == null);
    }
}

test "workbench Game controls configure produce transfer and unregister through the world service" {
    const T = struct {
        fn aim(fixture: *StreamingTest, cell: [3]u32) void {
            fixture.camera.updatePosition(RegionalConstructionGameTest.view(fixture.game.layout(), cell) - Position{ 0, 2, 0.35 });
        }

        fn pump(game: *Game) void {
            _ = game.receiveChunks();
            game.receiveWorkbenchResults();
            game.updateHandCraft();
        }

        fn transfer(game: *Game, source: player_interaction.Source) void {
            switch (source) {
                .key => handleKeyPress(game, .{ .key = .e, .mods = .{} }),
                .mouse => handleMouseButtonPress(game, .{ .button = .left, .mods = .{} }),
            }
            game.updateBlockTool();
        }

        fn waitForCommand(game: *Game) !void {
            for (0..1000) |_| {
                pump(game);
                if (game.workbench_tool.pending_dialog == null and game.workbench_tool.pending_player == null) return;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            return error.WorkbenchCommandTimedOut;
        }
    };
    const a = std.testing.allocator;
    const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
    defer service.destroy();
    const editor = try service.createClient();
    const geometry: @import("workbench_registration.zig").Geometry = .{ .middle = .{ 45, 10, 113 }, .front = .south };
    for (0..2) |row| for ([_]i8{ -2, -1, 0, 1, 2 }) |right| {
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(editor, .{
            .block = geometry.cell(&test_layout, right, @intCast(row), -1).?,
            .action = .{ .put = .limestone },
        })).status);
    };
    for ([_]i8{ -1, 0, 1 }) |right| {
        try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(editor, .{
            .block = geometry.cell(&test_layout, right, 0, 0).?,
            .action = .{ .put = if (right == 1) .toolbox else .planks },
        })).status);
    }
    try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(editor, .{ .block = .{ 53, 12, 112 }, .action = .{ .put = .limestone } })).status);
    try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(editor, .{ .block = .{ 53, 12, 113 }, .action = .{ .put = .basket } })).status);
    try service.advanceTo(.{ .milliseconds = 60_000 });

    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.control_mode = .player;
    game.world_data = service;
    game.world_client = try service.createClient();
    try HandCraftUITest.acquire(game, .tree_trunk);
    game.openHandCraft();
    game.selectHandRecipe(.planks);
    try HandCraftUITest.settle(game, true);

    const coords, _ = world_module.splitBlockCoords(geometry.middle);
    const input = geometry.input(game.layout());
    const output = geometry.output(game.layout());
    game.requestChunkMode(coords, .blocks);
    for (0..1000) |_| {
        T.pump(game);
        if (game.world.?.getChunk(coords) != null and game.world.?.workbenchOccupancy(input) == .pallet) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(.pallet, std.meta.activeTag(game.world.?.workbenchOccupancy(input)));
    T.aim(&fixture, input);
    handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
    const target = game.workbench_tool.dialog orelse return error.WorkbenchDialogDidNotOpen;
    try std.testing.expectEqual(input, target.aim_cell);
    try std.testing.expect(fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
    const initial = game.world.?.workbenches.snapshot(target.identity).?;
    try std.testing.expectEqual(.enabled, initial.record.phase);
    try std.testing.expectEqual(null, initial.record.production.recipe);
    try std.testing.expect(!workbench_tool_module.workOneBatchAvailable(initial));
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try std.testing.expect(HandCraftUITest.window("Workbench") != null);
    const apply_recipe: workbench_commands.Action = .{ .select_recipe = .{ .target = target, .recipe = .planks } };
    fixture.camera.updatePosition(fixture.camera.position - Position{ 0, 8, 0 });
    game.submitWorkbenchManagement(apply_recipe);
    try T.waitForCommand(game);
    try std.testing.expectEqualDeep(target, game.workbench_tool.dialog.?);
    try std.testing.expectEqualStrings(workbench_tool_module.message(.out_of_reach), game.workbench_tool.error_message.?);
    T.aim(&fixture, input);
    game.submitWorkbenchManagement(apply_recipe);
    try std.testing.expect(game.workbench_tool.pending_dialog != null and fixture.engine.gameplay_input_blocked);
    try T.waitForCommand(game);
    try std.testing.expectEqual(.planks, game.world.?.workbenches.record(target.identity).?.production.recipe.?);
    try std.testing.expectEqual(null, game.workbench_tool.dialog);
    try std.testing.expect(!fixture.engine.gameplay_input_blocked);

    T.aim(&fixture, output);
    T.transfer(game, .key);
    try std.testing.expectEqualStrings(workbench_tool_module.message(.wrong_direction), game.block_action_error.message(0).?);
    handleKeyRelease(game, .{ .key = .e, .mods = .{} });
    T.aim(&fixture, input);
    T.transfer(game, .key);
    try std.testing.expect(game.workbench_tool.hold != null);
    fixture.engine.frame_delta = 0.05;
    game.updateBlockTool();
    handleKeyRelease(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.workbench_tool.pending_player);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.tree_trunk, game.heldMaterial().?);

    T.transfer(game, .mouse);
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.workbench_tool.pending_player);
    game.updateBlockTool();
    try std.testing.expect(game.workbench_tool.pending_player != null);
    try T.waitForCommand(game);
    try std.testing.expectEqual(null, game.heldMaterial());
    try HandCraftUITest.settle(game, false);
    for (0..1000) |_| {
        T.pump(game);
        if (game.world.?.workbenches.record(target.identity).?.production.batch != null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    const batch = game.world.?.workbenches.record(target.identity).?.production.batch orelse return error.WorkbenchBatchDidNotStart;
    try std.testing.expectEqual(.npc, batch.worker);
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.workbench_tool.hold);
    handleMouseButtonRelease(game, .{ .button = .left, .mods = .{} });

    handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
    game.submitWorkbenchManagement(.{ .stop = target });
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    try T.waitForCommand(game);
    try std.testing.expectEqual(null, game.workbench_tool.dialog);
    try std.testing.expectEqual(.stopped, game.world.?.workbenches.record(target.identity).?.phase);
    try std.testing.expectEqualDeep(batch, game.world.?.workbenches.record(target.identity).?.production.batch.?);
    try service.advanceTo(batch.deadline);
    for (0..1000) |_| {
        T.pump(game);
        if (game.world.?.workbenches.record(target.identity).?.production.output.len == 2) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(@as(u8, 2), game.world.?.workbenches.record(target.identity).?.production.output.len);

    T.aim(&fixture, output);
    T.transfer(game, .key);
    fixture.engine.frame_delta = workbench_tool_module.transfer_seconds;
    game.updateBlockTool();
    try std.testing.expect(game.workbench_tool.pending_player != null);
    try T.waitForCommand(game);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.heldMaterial().?);
    try std.testing.expectEqual(@as(u8, 1), game.world.?.workbenches.record(target.identity).?.production.output.len);
    handleKeyRelease(game, .{ .key = .e, .mods = .{} });

    // The debug spectator can take the remaining output without using the player slot.
    game.control_mode = .spectator;
    game.block_mode = .removing;
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    game.updateBlockTool();
    for (0..1000) |_| {
        T.pump(game);
        if (game.world.?.workbenches.record(target.identity).?.production.output.len == 0) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(@as(u8, 0), game.world.?.workbenches.record(target.identity).?.production.output.len);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.block_interaction.inventory.?);

    handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
    const observer_target = game.workbench_tool.dialog orelse return error.WorkbenchDialogDidNotOpen;
    game.submitWorkbenchManagement(.{ .unregister = observer_target });
    try T.waitForCommand(game);
    try std.testing.expectEqual(null, game.workbench_tool.dialog);
    try std.testing.expectEqual(.unowned, std.meta.activeTag(game.world.?.workbenchOccupancy(input)));
    try std.testing.expectEqual(.unowned, std.meta.activeTag(game.world.?.workbenchOccupancy(output)));
    try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, game.world.?.physicalBlock(geometry.middle).?);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.toolbox, game.world.?.physicalBlock(geometry.cell(game.layout(), 1, 0, 0).?).?);
}

test "warehouse Mouse2 management keeps physics live and reads current lifecycle state" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    const target = StreamingTest.toolTarget();
    fixture.changeToolMaterial(.pallet);
    game.player = PlayerController.init(game.allocator, .{ 0.5, 0.5, 2 });
    const cache = &game.world.?.warehouses;
    _ = cache.acceptSession(91);
    var record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
        .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, target, .{ 1, 1 }),
        .material = .sand,
        .active = 1,
        .stock = 1,
        .revision = 1,
    };
    const coords, _ = world_module.splitBlockCoords(target);
    _ = try cache.installChunk(game.allocator, game.layout().encodeChunkCoords(coords), 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
    cache.subscribed(record.identity, 1);
    _ = cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    handleMouseButtonPress(game, .{ .button = .right, .mods = .{} });
    try std.testing.expectEqual(record.identity, game.warehouse_tool.dialog.?.management);
    try std.testing.expect(fixture.engine.gameplay_input_blocked and !fixture.engine.paused);
    try fixture.input.pressed_keys.put(.w, {});
    fixture.input.cursor_position_delta = .{ 20, -10 };
    fixture.engine.frame_delta = 0.1;
    fixture.engine.time = 0.1;
    game.updateGameplay(false);
    try std.testing.expect(game.player.?.position[2] < 2);
    try std.testing.expectEqual(@as(f64, 0.5), game.player.?.position[0]);
    try std.testing.expectEqual(@as(f64, 0.5), game.player.?.position[1]);
    try std.testing.expectEqual(@as(f32, 0), game.player.?.yaw);
    record.enabled = false;
    record.stock = 0;
    record.incoming = 1;
    record.obligations = 1;
    record.revision = 2;
    _ = cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    try std.testing.expect(!cache.record(game.warehouse_tool.dialog.?.management).?.canManage());
    record.incoming = 0;
    record.obligations = 0;
    record.revision = 3;
    _ = cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    try std.testing.expect(cache.record(game.warehouse_tool.dialog.?.management).?.canManage());
    handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
    try std.testing.expect(game.block_interaction.requested == null);
    try std.testing.expectEqual(record.identity, game.warehouse_tool.dialog.?.management);
}

test "warehouse blueprint capture excludes cargo and rejects real registered pallets" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    try world.insertChunk(.{ 1, 1, 1 }, WorldChunk.initEmpty());
    world.setBlockUnchecked(.{ 40, 40, 40 }, .pallet);
    world.pending_operations.clearRetainingCapacity();
    const record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
        .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, .{ 40, 40, 40 }, .{ 1, 1 }),
        .material = .sand,
        .active = 1,
        .stock = 2,
        .revision = 1,
    };
    const cache = &world.warehouses;
    _ = cache.acceptSession(91);
    _ = try cache.installChunk(game.allocator, game.layout().encodeChunkCoords(.{ 1, 1, 1 }), 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
    cache.subscribed(record.identity, 1);
    _ = cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    try std.testing.expect(world.warehouseOccupancy(.{ 40, 40, 41 }) == .cargo);
    const upper = [_]voxel_chunk_module.BlockType{world.plannedBlock(.{ 40, 40, 41 }).?};
    const base = [_]voxel_chunk_module.BlockType{world.plannedBlock(.{ 40, 40, 40 }).?};
    const cargo_only = try blueprint.compile(game.allocator, .{ .size = .{ 1, 1, 1 }, .cells = &upper }, .{ .horizontal_limit = 64 });
    try std.testing.expectEqual(blueprint.DiagnosticCode.empty, cargo_only.invalid.code);
    const with_pallet = try blueprint.compile(game.allocator, .{ .size = .{ 1, 1, 1 }, .cells = &base }, .{ .horizontal_limit = 64 });
    try std.testing.expectEqual(blueprint.DiagnosticCode.invalid_contents, with_pallet.invalid.code);
    try std.testing.expectEqual(@as(u16, 2), cache.record(record.identity).?.stock);
}

const PackedUpdateTest = struct {
    calls: usize = 0,
    removes: usize = 0,
    faces: usize = 0,
    pallets: usize = 0,
    markers: usize = 0,
    failed_id: ?u64 = null,

    fn replace(self: *@This(), id: u64, source: @import("engine").packed_renderer.Source) !void {
        if (self.failed_id == id) return error.TestPackedUploadFailure;
        self.calls += 1;
        self.faces += source.faces.len;
        self.pallets += source.pallets.len;
        self.markers += source.markers.len;
    }

    fn remove(self: *@This(), _: u64) void {
        self.removes += 1;
    }
};

test "Game plants and recovers saplings and shows overdue growth across the seam" {
    const T = world_data_service.TreePlayerFixture;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const root = T.planting_root;
    const wall = try T.seedPlanting(service, game.player_id);
    const client = try service.createClient();
    game.world_client = client;
    const view = RegionalConstructionGameTest.view(&layout, root) + Position{ 0, 0, 2 };
    // Keep the authoritative player's body out of the planting footprint.
    client.publishCheckpoint(.{ .id = game.player_id, .feet = .{ view[0] + 5, view[1], view[2] }, .yaw = 0, .pitch = 0 });
    for ([_][3]u32{ root, wall }) |cell| {
        const coords, _ = world_module.splitBlockCoords(cell);
        const token = client.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
        try fixture.subscribe(coords, token, .blocks);
    }
    while (!fixture.settled()) try fixture.waitAndApplyPackages();
    game.updateHandCraft();
    try std.testing.expectEqual(.sapling, game.heldMaterial().?);
    fixture.camera.updateView(zmath.rotationX(math.pi / 2.0));

    const Controls = struct {
        const key: KeyParams = .{ .key = .e, .mods = .{} };

        fn press(game_: *Game) void {
            handleKeyPress(game_, key);
            game_.updateBlockTool();
        }

        fn inspect(test_fixture: *StreamingTest) !*@import("tree_edits.zig").Inspection {
            test_fixture.engine.real_time += 0.25;
            for (0..5000) |_| {
                test_fixture.game.updateBlockFocus();
                if (test_fixture.game.tree_inspection.reply) |*reply| return reply;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            return error.TestTreeInspectionTimeout;
        }

        fn commit(test_fixture: *StreamingTest, duration: f64) !void {
            test_fixture.engine.frame_delta = duration;
            test_fixture.game.updateBlockTool();
            test_fixture.game.flushBlockOperations();
            try test_fixture.waitForBlockReconciliation();
            handleKeyRelease(&test_fixture.game, key);
        }
    };

    fixture.camera.updatePosition(view + Position{ 2, 0, 0 });
    Controls.press(game);
    try Controls.commit(&fixture, 1);
    try std.testing.expectEqual(.sapling, game.heldMaterial().?);
    try std.testing.expect(std.mem.indexOf(u8, game.block_action_error.message(0).?, "soil beneath") != null);

    fixture.camera.updatePosition(view);
    const preview = (try Controls.inspect(&fixture)).result.planting.allowed;
    try std.testing.expectEqual(root, preview.adult.root);
    try std.testing.expectEqual(wall, preview.future.first_blocker.?.cell.?);
    try std.testing.expect(fixture.scene.block_overlays.contains(@intCast(@as(@Vector(3, u32), wall))));
    Controls.press(game);
    try std.testing.expectEqual(1, game.block_interaction.holding.?.duration());
    fixture.engine.frame_delta = 0.999;
    game.updateBlockTool();
    try std.testing.expect(game.block_interaction.pending == null);
    try Controls.commit(&fixture, 0.001);
    try std.testing.expectEqual(null, game.heldMaterial());
    try std.testing.expectEqual(.dirt, world.physicalBlock(T.planting_floor).?);
    const first = world.livingTreeAt(root).?;
    try std.testing.expectEqual(.sapling, first.descriptor.variant.shape_id);
    const root_coords, const local = world_module.splitBlockCoords(root);
    game.rebuildDirtyChunks();
    const pieces = fixture.upload(root_coords).chunk_surface_data.custom_blocks.items;
    try std.testing.expectEqual(1, pieces.len);
    try std.testing.expectEqual(.sapling, @as(@import("engine").voxel_chunk.custom_block.DrawKind, pieces[0].shape));
    try std.testing.expectEqual([3]u8{ local[0], local[1], local[2] }, pieces[0].coords);

    Controls.press(game);
    try std.testing.expectEqual(0.5, game.block_interaction.holding.?.duration());
    try std.testing.expectEqual(first.instance(), game.block_interaction.holding.?.operation.tree.action.uproot);
    fixture.camera.updatePosition(view + Position{ 1, 0, 0 });
    game.updateBlockTool();
    fixture.camera.updatePosition(view);
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    handleKeyRelease(game, Controls.key);
    Controls.press(game);
    try Controls.commit(&fixture, 0.5);
    try std.testing.expectEqual(.sapling, game.heldMaterial().?);
    try std.testing.expectEqual(.none, world.physicalBlock(root).?);

    try service.advanceTo(.{ .milliseconds = 1 });
    fixture.camera.updatePosition(view - Position{ @floatFromInt(layout.size_in_blocks[0]), 0, 0 });
    try std.testing.expectEqualDeep(preview.adult, (try Controls.inspect(&fixture)).result.planting.allowed.adult);
    Controls.press(game);
    try Controls.commit(&fixture, 1);
    const replanted = world.livingTreeAt(root).?;
    try std.testing.expect(!first.instance().eql(replanted.instance()));
    try std.testing.expectEqual(preview.adult.variant.quarter_turns, replanted.descriptor.variant.quarter_turns);

    const growing = (try Controls.inspect(&fixture)).result.growth.record;
    try std.testing.expectEqualDeep(preview.adult, growing.adultDescriptor());
    var hint: [block_diagnostics.message_capacity]u8 = undefined;
    try std.testing.expectEqualStrings("Sapling · 10:00 to grow", game.tree_focus.?.message(&game.tree_inspection.reply.?, service.presentationMilliseconds(), &hint));
    try service.advanceTo(growing.due);
    game.tree_inspection.reply = null;
    const overdue = try Controls.inspect(&fixture);
    try std.testing.expectEqual(wall, overdue.result.growth.masks.first_blocker.?.cell.?);
    try std.testing.expect(fixture.scene.block_overlays.contains(@intCast(@as(@Vector(3, u32), wall))));
    try std.testing.expectEqualStrings("Sapling · 0:00 · Terrain or a placed block is in the way.", game.tree_focus.?.message(overdue, service.presentationMilliseconds(), &hint));

    // Complete a hold locally, then let a simulation transition beat its
    // admission so the command must reject the formerly valid sapling target.
    Controls.press(game);
    fixture.engine.frame_delta = 0.5;
    game.updateBlockTool();
    try std.testing.expectEqual(replanted.instance(), game.block_interaction.pending.?.tree_action.?.action.uproot);
    const editor = try service.createClient();
    try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(editor, .{ .block = wall, .action = .remove })).status);
    for (0..5000) |_| {
        _ = game.receiveChunks();
        if (world.physicalBlock(root) == .living_trunk) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.TestTreeGrowthTimeout;
    game.flushBlockOperations();
    try fixture.waitForBlockReconciliation();
    try std.testing.expectEqual(.target_changed, world.last_edit_result.?.status);
    try std.testing.expectEqual(null, game.heldMaterial());
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    handleKeyRelease(game, Controls.key);
    const after = (try Controls.inspect(&fixture)).result.growth;
    try std.testing.expectEqual(.young, after.record.stage);
    try std.testing.expectEqualStrings("Young tree · 20:00 to grow", game.tree_focus.?.message(&game.tree_inspection.reply.?, service.presentationMilliseconds(), &hint));
    try service.advanceTo(after.record.due);
    for (0..5000) |_| {
        _ = game.receiveChunks();
        if (world.livingTreeAt(root).?.descriptor.variant.shape_id != .young) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    } else return error.TestTreeGrowthTimeout;
    game.updateBlockFocus();
    try std.testing.expectEqualDeep(preview.adult, world.livingTreeAt(root).?.descriptor);
    try std.testing.expectEqualStrings("Adult tree", game.tree_focus.?.message(null, service.presentationMilliseconds(), &hint));
}

test "Game fells a reachable seam branch after ten seconds and takes one packed log" {
    const T = world_data_service.TreePlayerFixture;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .flat);
    defer service.destroy();
    try T.seed(service);
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const client = try service.createClient();
    game.world_client = client;
    client.publishCheckpoint(.{ .id = game.player_id, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });

    const root = T.tree.descriptor.root;
    const branch = T.branch;
    const branch_coords, _ = world_module.splitBlockCoords(branch);
    const root_coords, _ = world_module.splitBlockCoords(root);
    const token = client.requestChunks(.{ branch_coords[0], branch_coords[1] }, branch_coords[2], branch_coords[2] + 1);
    try fixture.subscribe(branch_coords, token, .blocks);
    try fixture.waitAndApplyPackages();
    const view = RegionalConstructionGameTest.view(&layout, branch) - Position{ @floatFromInt(layout.size_in_blocks[0]), 4, 0 };
    fixture.camera.updatePosition(view);
    game.player = PlayerController.init(game.allocator, view - Position{ 0, 0, 1.6 });
    try std.testing.expect(!world.hasChunk(root_coords));
    try std.testing.expect(!block_targeting.withinReach(&layout, view, root));

    const extract_key: KeyParams = .{ .key = .e, .mods = .{} };
    const left_mouse: MouseButtonParams = .{ .button = .left, .mods = .{} };
    for (14..16) |y| {
        const leaf: [3]u32 = .{ branch[0], @intCast(y), branch[2] };
        try std.testing.expectEqualDeep(leaf, game.blockHitInReach().?.block);
        handleKeyPress(game, extract_key);
        game.updateBlockTool();
        try std.testing.expectEqual(0.5, game.block_interaction.holding.?.duration());
        fixture.engine.frame_delta = 0.5;
        game.updateBlockTool();
        game.flushBlockOperations();
        try fixture.waitForBlockReconciliation();
        handleKeyRelease(game, extract_key);
        try std.testing.expectEqual(.none, world.physicalBlock(leaf).?);
        try std.testing.expectEqual(null, game.heldMaterial());
        try std.testing.expect(world.getChunk(branch_coords).?.metadata.trees.find(T.tree.instance()) != null);
    }
    try std.testing.expectEqualDeep(branch, game.blockHitInReach().?.living_trunk.?.hit);
    const sequence = client.nextExternalCommand().sequence;

    handleMouseButtonPress(game, left_mouse);
    game.updateBlockTool();
    fixture.engine.frame_delta = 5;
    game.updateBlockTool();
    try std.testing.expectEqual(0.5, game.block_interaction.holding.?.progress());
    fixture.camera.updatePosition(view - Position{ 5, 0, 0 });
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    fixture.camera.updatePosition(view);
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    handleMouseButtonRelease(game, left_mouse);
    try std.testing.expectEqual(sequence, client.nextExternalCommand().sequence);

    handleMouseButtonPress(game, left_mouse);
    game.updateBlockTool();
    fixture.engine.paused = true;
    fixture.engine.frame_delta = 10;
    game.updateGameplay(false);
    try std.testing.expectEqual(0, game.block_interaction.holding.?.elapsed);
    fixture.engine.paused = false;
    fixture.engine.frame_delta = 9.999;
    game.updateBlockTool();
    game.flushBlockOperations();
    try std.testing.expectEqual(sequence, client.nextExternalCommand().sequence);
    try std.testing.expect(game.block_interaction.holding.?.progress() < 1);
    try std.testing.expectEqual(.living_trunk, world.physicalBlock(branch).?);
    fixture.engine.frame_delta = 0.001;
    game.updateBlockTool();
    game.flushBlockOperations();
    const cut_body = game.block_interaction.pending.?.tree_action.?.body_position.?;
    try std.testing.expectEqualDeep(@as([3]f64, game.player.?.position), cut_body.feet);
    try std.testing.expectEqual(game.player_id, cut_body.player_id);
    try std.testing.expectEqual(sequence + 1, client.nextExternalCommand().sequence);
    try std.testing.expectEqual(null, game.heldMaterial());
    try std.testing.expectEqual(.living_trunk, world.physicalBlock(branch).?);
    try std.testing.expectEqual(0, world.pending_operations.items.len);
    game.updateBlockTool();
    game.flushBlockOperations();
    try std.testing.expectEqual(sequence + 1, client.nextExternalCommand().sequence);
    try fixture.waitForBlockReconciliation();
    try std.testing.expectEqual(.none, world.physicalBlock(branch).?);
    try std.testing.expectEqual(null, world.getChunk(branch_coords).?.metadata.trees.find(T.tree.instance()));
    try std.testing.expectEqual(null, game.heldMaterial());
    handleMouseButtonRelease(game, left_mouse);

    const root_token = client.requestChunks(.{ root_coords[0], root_coords[1] }, root_coords[2], root_coords[2] + 1);
    try fixture.subscribe(root_coords, root_token, .blocks);
    try fixture.waitAndApplyPackages();
    const pile = world.logPilesInChunk(layout.encodeChunkCoords(root_coords))[0];
    try std.testing.expectEqual(9, pile.stock);
    const west = pile.occupiedColumn(layout.size_in_blocks, .neighbor).?.base;
    const take_view = RegionalConstructionGameTest.view(&layout, west) - Position{ 0, 2, 0 };
    fixture.camera.updatePosition(take_view);
    try std.testing.expectEqual(pile.identity, game.blockHitInReach().?.log_pile.?);
    const take_sequence = client.nextExternalCommand().sequence;
    handleKeyPress(game, extract_key);
    game.updateBlockTool();
    try std.testing.expectEqual(warehouse_tool_module.transfer_seconds, game.block_interaction.holding.?.duration());
    fixture.engine.frame_delta = warehouse_tool_module.transfer_seconds / 2;
    game.updateBlockTool();
    game.flushBlockOperations();
    try std.testing.expectEqual(take_sequence, client.nextExternalCommand().sequence);
    game.updateBlockTool();
    game.flushBlockOperations();
    try std.testing.expectEqual(take_sequence + 1, client.nextExternalCommand().sequence);
    try std.testing.expectEqual(null, game.heldMaterial());
    try std.testing.expectEqual(9, world.logPilesInChunk(layout.encodeChunkCoords(root_coords))[0].stock);
    try fixture.waitForBlockReconciliation();
    try std.testing.expectEqual(.tree_trunk, game.heldMaterial().?);
    try std.testing.expectEqual(8, world.logPilesInChunk(layout.encodeChunkCoords(root_coords))[0].stock);
    try std.testing.expectEqual(null, world.logPileAt(.{ west[0], west[1], west[2] + 3 }));
    handleKeyRelease(game, extract_key);
    handleMouseButtonPress(game, left_mouse);
    game.updateBlockTool();
    game.updateBlockTool();
    game.flushBlockOperations();
    try std.testing.expectEqual(take_sequence + 1, client.nextExternalCommand().sequence);
    try std.testing.expectEqual(.tree_trunk, game.heldMaterial().?);
    try std.testing.expectEqual(8, world.logPilesInChunk(layout.encodeChunkCoords(root_coords))[0].stock);
}

test "Game refreshes cut clearance when the player steps onto the only spare pallet while admission is busy" {
    const T = world_data_service.TreePlayerFixture;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const service = try T.createWithOneCommandSlot(&layout);
    defer service.destroy();
    try T.seed(service);
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    const client = try service.createClient();
    game.world_client = client;

    const root = T.tree.descriptor.root;
    const coords, _ = world_module.splitBlockCoords(root);
    const viewpoint = RegionalConstructionGameTest.view(&layout, root) - Position{ 0, 2, 0 };
    fixture.camera.updatePosition(viewpoint);
    game.player = PlayerController.init(game.allocator, viewpoint - Position{ 0, 0, 1.6 });
    game.checkpoint();
    const token = client.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
    try fixture.subscribe(coords, token, .blocks);
    try fixture.waitAndApplyPackages();
    try std.testing.expectEqualDeep(root, game.blockHitInReach().?.living_trunk.?.hit);

    // Retain the only command slot until the other client consumes its reply.
    const blocker = try service.createClient();
    const blocked_by = try blocker.trySubmitOperation(.{ .block = .{ 12, 12, 90 }, .action = .remove });
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    fixture.engine.frame_delta = @import("extraction_timing.zig").player_felling_seconds;
    game.updateBlockTool();
    game.flushBlockOperations();
    try std.testing.expectEqual(null, game.block_interaction.pending.?.request_id);

    // The checkpoint can advance while this completed cut is still local.
    const west: [3]u32 = .{ layout.size_in_blocks[0] - 1, root[1], root[2] };
    const feet = RegionalConstructionGameTest.view(&layout, west) - Position{ 0, 0, 0.5 };
    game.player.?.position = feet;
    fixture.camera.updatePosition(.{ 0, 0, 100 });
    game.checkpoint();
    var replies: std.ArrayList(ChunkResponse) = .empty;
    defer replies.deinit(std.testing.allocator);
    for (0..5000) |_| {
        blocker.takeResponses(&replies);
        defer {
            for (replies.items) |response| response.deinit(std.testing.allocator);
            replies.clearRetainingCapacity();
        }
        for (replies.items) |response| {
            if (response.operation) |result| {
                if (result.request_id == blocked_by) break;
            }
        } else {
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            continue;
        }
        break;
    } else return error.TestBlockReconciliationTimeout;

    game.flushBlockOperations();
    try std.testing.expect(game.block_interaction.pending.?.request_id != null);
    const admitted = game.block_interaction.pending.?.tree_action.?;
    try std.testing.expectEqualDeep(@as([3]f64, feet), admitted.body_position.?.feet);
    try std.testing.expectEqualDeep(@as([3]f64, viewpoint), admitted.viewpoint);
    try std.testing.expectEqualDeep(root, admitted.action.fell.hit);
    try fixture.waitForBlockReconciliation();
    const world = &game.world.?;
    try std.testing.expectEqual(.none, world.physicalBlock(root).?);
    const pile = world.logPilesInChunk(layout.encodeChunkCoords(coords))[0];
    try std.testing.expectEqual(6, pile.stock);
    try std.testing.expectEqual(null, pile.neighbor);
    try std.testing.expectEqual(null, game.heldMaterial());
}

test "Game spectator shortcut fells a young tree without a hold or inventory transfer" {
    const T = world_data_service.TreePlayerFixture;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &layout, .flat);
    defer service.destroy();
    try T.seedYoung(service);
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.control_mode = .spectator;
    const client = try service.createClient();
    game.world_client = client;
    const root = T.young.descriptor.root;
    const coords, _ = world_module.splitBlockCoords(root);
    const token = client.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
    try fixture.subscribe(coords, token, .blocks);
    try fixture.waitAndApplyPackages();
    fixture.camera.updatePosition(RegionalConstructionGameTest.view(&layout, root) - Position{ 0, 2, 0 });
    try std.testing.expectEqual(T.young.instance(), game.blockHitInReach().?.living_trunk.?.instance);
    const sequence = client.nextExternalCommand().sequence;
    handleKeyPress(game, .{ .key = .x, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    try std.testing.expectEqual(sequence + 1, client.nextExternalCommand().sequence);
    try fixture.waitForBlockReconciliation();
    const world = &game.world.?;
    try std.testing.expectEqual(.none, world.physicalBlock(root).?);
    try std.testing.expectEqual(2, world.logPilesInChunk(layout.encodeChunkCoords(coords))[0].stock);
    try std.testing.expectEqual(null, game.block_interaction.inventory);
    handleKeyPress(game, .{ .key = .x, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expectEqual(sequence + 1, client.nextExternalCommand().sequence);
}

test "log pile Game updates pick collide and clear stock and floors across wrapped chunks" {
    const Pile = @import("log_pile.zig");
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const a = std.testing.allocator;
    const root: Pile.Cell = .{ 0, 37, 64 };
    const west: Pile.Cell = .{ layout.size_in_blocks[0] - 1, root[1], root[2] };
    const root_floor: Pile.Cell = .{ root[0], root[1], root[2] - 1 };
    const west_floor: Pile.Cell = .{ west[0], west[1], west[2] - 1 };
    const Test = struct {
        fn baseline(coords: ChunkCoords, token: u64, revision: u64, records: []const Pile.Record) !ChunkResponse {
            return .{ .coords = coords, .subscription_id = token, .log_piles = try a.dupe(Pile.Record, records), .log_pile_revision = revision, .data = .acknowledgement };
        }
    };
    const root_coords, const root_local = world_module.splitBlockCoords(root);
    const west_coords, _ = world_module.splitBlockCoords(west);
    const root_floor_coords, const root_floor_local = world_module.splitBlockCoords(root_floor);
    const west_floor_coords, const west_floor_local = world_module.splitBlockCoords(west_floor);
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    try fixture.subscribe(root_coords, 1, .blocks);
    try fixture.subscribe(west_coords, 2, .surface);
    try fixture.subscribe(root_floor_coords, 3, .blocks);
    try fixture.subscribe(west_floor_coords, 4, .blocks);

    var root_chunk = WorldChunk.initEmpty();
    const data = try root_chunk.tryEnsureData(a);
    data.blocks[root_local[2]][root_local[1]][root_local[0]] = .living_trunk;
    root_chunk = .initBlocks(data);
    const tree = @import("tree_ownership.zig").Record.generated(.{ .root = root, .variant = .{ .shape_id = .young, .quarter_turns = 0 } });
    try root_chunk.metadata.trees.tryAdd(a, tree);
    try fixture.apply(&.{
        .{ .coords = root_coords, .subscription_id = 1, .data = .{ .blocks = .{ .chunk = root_chunk } } },
        .{ .coords = west_coords, .subscription_id = 2, .data = .{ .surface = .{} } },
        .{ .coords = root_floor_coords, .subscription_id = 3, .chunk_revision = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(root_floor_local, 1) } } },
        .{ .coords = west_floor_coords, .subscription_id = 4, .chunk_revision = 1, .data = .{ .blocks = .{ .chunk = singleTestBlock(west_floor_local, 1) } } },
    });

    const view = RegionalConstructionGameTest.view(&layout, root) - Position{ 0, 2, 0 };
    fixture.camera.updatePosition(view);
    const root_removal: world_module.BlockOperation = .{ .block = root_floor, .action = .remove };
    const west_removal: world_module.BlockOperation = .{ .block = west_floor, .action = .remove };
    try std.testing.expectEqual(tree.instance(), game.blockHitInReach().?.living_trunk.?.instance);
    try std.testing.expectEqual(.would_remove_support, world.previewOperation(root_removal).failure.?.reason);
    try std.testing.expectEqual(.success, world.previewOperation(west_removal).status);
    const floor_preview = world.validationWindow(west_floor);

    var full: Pile.Record = .{ .identity = .{ .root = root, .lifetime = 1 }, .stock = 10, .root_height = 5, .neighbor = .west };
    var cut = try Test.baseline(root_coords, 1, 1, &.{full});
    cut.chunk_revision = 1;
    var air = WorldChunk.initEmpty();
    air.chunk_revision = 1;
    cut.data = .{ .blocks = .{ .chunk = air } };
    try fixture.apply(&.{
        cut,
        try Test.baseline(west_coords, 2, 1, &.{full}),
        try Test.baseline(root_floor_coords, 3, 1, &.{full}),
        try Test.baseline(west_floor_coords, 4, 1, &.{full}),
    });
    try std.testing.expect(!floor_preview.isCurrent(world));
    try std.testing.expectEqual(.none, world.physicalBlock(root));
    try std.testing.expectEqual(full.identity, game.blockHitInReach().?.log_pile.?);
    try std.testing.expectEqual(.would_invalidate_structure, world.previewOperation(.{ .block = root, .action = .{ .put = .stone } }).failure.?.reason);
    try std.testing.expectEqual(.would_remove_support, world.previewOperation(west_removal).failure.?.reason);
    try std.testing.expectEqual(.would_remove_support, world.previewOperation(root_removal).failure.?.reason);
    var query: terrain_collision.Query = .{ .world = world, .body = .{} };
    const root_position = RegionalConstructionGameTest.view(&layout, root);
    try std.testing.expectEqual(.solid, query.overlap(root_position, false));
    game.openWarehouseInView();
    try std.testing.expect(game.warehouse_tool.dialog == null);
    game.control_mode = .player;
    game.block_interaction.press(.mouse);
    game.updatePlayerBlockTool();
    try std.testing.expectEqual(full.identity, game.block_interaction.holding.?.operation.tree.action.take.pile);
    game.block_interaction.release(.mouse);
    try std.testing.expect(game.block_interaction.inventory == null);
    try std.testing.expectEqual(0, world.pending_operations.items.len);

    game.blueprint_tool.mode = .capture;
    game.blueprint_tool.selection.stage = .loading;
    const anchor: blueprint_capture.Cell = .{ root[0], root[1], root[2] };
    game.blueprint_tool.selection.bounds = .{ .min = anchor, .max = anchor };
    try game.blueprint_tool.source_chunks.append(a, layout.encodeChunkCoords(root_coords));
    game.updateBlueprintTool();
    try std.testing.expectEqual(.invalid, game.blueprint_tool.selection.stage);
    try std.testing.expectEqualDeep(&[_]blueprint.LocalCell{.{ 0, 0, 0 }}, game.blueprint_tool.diagnostics.?.highlightedCells());

    var upload: PackedUpdateTest = .{};
    game.updatePackedChunks(&upload);
    try std.testing.expectEqual(2, upload.calls);
    try std.testing.expectEqual(34, upload.faces);
    try std.testing.expectEqual(0, upload.pallets + upload.markers);

    const old = full;
    full.stock = 5;
    try fixture.apply(&.{
        try Test.baseline(root_coords, 1, 6, &.{full}),
        try Test.baseline(west_coords, 2, 6, &.{}),
        try Test.baseline(root_floor_coords, 3, 6, &.{full}),
        try Test.baseline(west_floor_coords, 4, 6, &.{}),
    });
    try std.testing.expectEqual(null, world.logPileAt(west));
    try std.testing.expectEqual(.success, world.previewOperation(west_removal).status);
    try std.testing.expectEqual(.would_remove_support, world.previewOperation(root_removal).failure.?.reason);
    // A delayed same-token update cannot revive the vacated column or its floor.
    try fixture.apply(&.{ try Test.baseline(west_coords, 2, 4, &.{old}), try Test.baseline(west_floor_coords, 4, 4, &.{old}) });
    upload = .{};
    game.updatePackedChunks(&upload);
    try std.testing.expectEqual(1, upload.calls);
    try std.testing.expectEqual(22, upload.faces);
    try std.testing.expectEqual(1, upload.removes);

    try fixture.apply(&.{ try Test.baseline(root_coords, 1, 11, &.{}), try Test.baseline(root_floor_coords, 3, 11, &.{}) });
    upload = .{};
    game.updatePackedChunks(&upload);
    try std.testing.expectEqual(1, upload.removes);
    try std.testing.expectEqual(.success, world.previewOperation(root_removal).status);
    try std.testing.expectEqual(null, world.logPileAt(root));

    const root_id = layout.encodeChunkCoords(root_coords);
    game.removeChunkByIdIfNeeded(root_id);
    try std.testing.expect(!world.log_piles.contains(root_id));
    try fixture.subscribe(root_coords, 5, .surface);
    const replacement: Pile.Record = .{ .identity = .{ .root = root, .lifetime = 2 }, .stock = 2, .root_height = 2 };
    var renewed = try Test.baseline(root_coords, 5, 12, &.{replacement});
    renewed.data = .{ .surface = .{} };
    try fixture.apply(&.{ renewed, try Test.baseline(root_coords, 1, 11, &.{}) });
    upload = .{};
    game.updatePackedChunks(&upload);
    try std.testing.expectEqual(1, upload.calls);
    try std.testing.expectEqual(10, upload.faces);
    try std.testing.expectEqual(replacement.identity, world.logPileAt(root).?);
}

test "warehouse auxiliary data on delayed unsubscribed operation replies cannot recreate sources" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const allocator = game.allocator;
    try fixture.apply(&.{.{
        .coords = .{ 1, 1, 1 },
        .subscription_id = null,
        .operation = .{ .request_id = 1, .status = .success },
        .warehouse_refs = try allocator.dupe(warehouse_stream.Reference, &.{}),
        .pallet_visuals = try allocator.dupe(u16, &.{1}),
        .data = .acknowledgement,
    }});
    try std.testing.expectEqual(@as(u32, 0), game.world.?.warehouses.chunks.count());
    try std.testing.expectEqual(@as(u32, 0), game.packed_cache.chunks.count());
}

test "warehouse full snapshots skip revisions independently of same-ID construction gaps and retirement" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try prepareMiniatureSite(&fixture, 1);
    const game = &fixture.game;
    const allocator = game.allocator;
    const first = game.world.?.blueprints.instances.get(1).?;
    const construction_identity: construction_stream.Identity = .{ .kind = .construction, .world_session = 91, .id = first.id, .lifetime = first.lifetime };
    _ = game.construction_cache.acceptSession(91);
    try game.construction_cache.definitionInstalled(allocator, 1);
    var record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = first.id, .lifetime = first.lifetime },
        .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, .{ 48, 48, 40 }, .{ 1, 1 }),
        .material = .dirt,
        .active = 1,
        .stock = 1,
        .revision = 1,
    };
    const cache = &game.world.?.warehouses;
    _ = cache.acceptSession(91);
    _ = try cache.ensure(allocator, .{ .identity = record.identity, .geometry = record.geometry });
    cache.subscribed(record.identity, 7);
    var package: world_data_service.ResponsePackage = .{ .world_session = 91 };
    defer package.deinit(allocator);
    try package.responses.append(allocator, .{
        .coords = .{ 1, 1, 1 },
        .subscription_id = 1,
        .warehouse_revision = 1,
        .warehouse_refs = try allocator.dupe(warehouse_stream.Reference, &.{.{ .identity = record.identity, .geometry = record.geometry }}),
        .composition = try (construction_stream.ChunkComposition{ .revision = 1, .sites = &.{.{ .identity = construction_identity, .site_revision = first.revision }} }).clone(allocator),
        .data = .acknowledgement,
    });
    try package.construction_updates.append(allocator, .{ .snapshot = try construction_stream.Snapshot.borrow(construction_identity, first).clone(allocator) });
    try package.warehouse_updates.append(allocator, .{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } });
    try std.testing.expect(game.applyPackage(&package));
    package.responses.clearRetainingCapacity();
    try std.testing.expect(!game.construction_cache.sites.get(1).?.needs_snapshot);
    try std.testing.expectEqual(@as(u16, 1), cache.record(record.identity).?.stock);

    record.stock = 4;
    record.revision = 7;
    try package.warehouse_updates.append(allocator, .{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } });
    try package.construction_updates.append(allocator, .{ .delta = try (construction_stream.Delta{ .identity = construction_identity, .base_revision = first.revision + 1, .revision = first.revision + 2, .fulfilled_indices = &.{0} }).clone(allocator) });
    try std.testing.expect(game.applyPackage(&package));
    try std.testing.expect(game.construction_cache.sites.get(1).?.needs_snapshot);
    try std.testing.expectEqual(@as(u32, 1), game.world.?.blueprints.instances.get(1).?.remaining);
    try std.testing.expectEqual(@as(u16, 4), cache.record(record.identity).?.stock);
    try std.testing.expectEqual(@as(u64, 7), cache.record(record.identity).?.revision);
    var updates: PackedUpdateTest = .{};
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(usize, 18), updates.faces);

    try package.construction_updates.append(allocator, .{ .retired = .{ .identity = construction_identity, .revision = 9, .composition_revision = 2 } });
    try std.testing.expect(game.applyPackage(&package));
    try std.testing.expect(game.construction_cache.sites.get(1).?.retired);
    try std.testing.expect(!game.world.?.blueprints.instances.get(1).?.active);
    try std.testing.expectEqual(@as(u16, 4), cache.record(record.identity).?.stock);
    try std.testing.expect(!cache.objects.get(record.identity).?.retired);
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(usize, 1), updates.calls);
    try std.testing.expect(game.world.?.warehouseOccupancy(.{ 48, 48, 40 }) == .cargo);
}

test "warehouse presentation reconstructs full footprint without member terrain and retains functional pins" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const cache = &game.world.?.warehouses;
    _ = cache.acceptSession(91);
    const record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
        .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, .{ 30, 30, 31 }, .{ 5, 5 }),
        .material = .dirt,
        .active = 25,
        .stock = 150,
        .revision = 1,
    };
    const id = game.layout().encodeChunkCoords(.{ 0, 0, 0 });
    _ = try cache.installChunk(game.allocator, id, 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
    var updates: PackedUpdateTest = .{};
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(usize, 25), updates.pallets);
    try std.testing.expectEqual(@as(usize, 0), updates.markers);
    cache.subscribed(record.identity, 1);
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } }));
    updates = .{};
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(usize, 8), updates.calls);
    try std.testing.expectEqual(@as(usize, 170), updates.faces);
    try std.testing.expectEqual(@as(usize, 0), updates.pallets);
    try std.testing.expectEqual(@as(u32, 0), game.world.?.chunks.count());
    try std.testing.expectEqual(@as(u32, 0), game.dirty_chunk_ids.count());
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(usize, 8), updates.calls);
    cache.pin(record.identity, .dialog, true);
    cache.removeChunk(game.allocator, id);
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(u32, 8), game.packed_cache.chunks.count());
    cache.pin(record.identity, .dialog, false);
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(u32, 0), game.packed_cache.chunks.count());
    try std.testing.expectEqual(@as(usize, 8), updates.removes);
}

test "warehouse presentation coalesces latest cuts and retries failed source uploads" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const cache = &game.world.?.warehouses;
    _ = cache.acceptSession(91);
    var record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
        .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, .{ 40, 40, 40 }, .{ 1, 1 }),
        .material = .dirt,
        .active = 1,
        .stock = 1,
        .revision = 1,
    };
    const id = game.layout().encodeChunkCoords(.{ 1, 1, 1 });
    _ = try cache.installChunk(game.allocator, id, 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
    cache.subscribed(record.identity, 1);
    _ = cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    var updates: PackedUpdateTest = .{ .failed_id = @as(u64, id) + 1 };
    game.updatePackedChunks(&updates);
    try std.testing.expect(game.packed_cache.chunks.get(id).?.dirty);
    record.stock = 2;
    record.revision = 2;
    _ = cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    record.stock = 3;
    record.revision = 3;
    _ = cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    updates.failed_id = null;
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(usize, 1), updates.calls);
    try std.testing.expectEqual(@as(usize, 14), updates.faces);
    record.incoming = 1;
    record.revision = 4;
    _ = cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    game.updatePackedChunks(&updates);
    try std.testing.expectEqual(@as(usize, 1), updates.calls);
    try std.testing.expectEqual(@as(u32, 0), game.dirty_chunk_ids.count());
}

test "warehouse commands capture the active player or spectator camera at submission" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(a);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.command_ledger.deinit(a, &service.command_budget);
    const game = &fixture.game;
    game.world_client = &client;
    game.control_mode = .player;
    game.player_id = 77;
    const identity: warehouse_stream.Identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 };
    const player_view = [3]f64{ 12.25, 23.5, 34.75 };
    fixture.camera.updatePosition(player_view);
    _ = game.submitWarehouseAction(.{ .stop = identity }) orelse return error.SubmissionFailed;
    const spectator_view = [3]f64{ -56.25, 67.5, 78.75 };
    fixture.camera.updatePosition(spectator_view);
    game.control_mode = .spectator;
    _ = game.submitWarehouseAction(.{ .enable = identity }) orelse return error.SubmissionFailed;
    fixture.camera.updatePosition(.{ 99, 100, 101 });

    try std.testing.expectEqual(@as(usize, 2), service.requests.items.items.len);
    const player_payload = service.requests.items.items[0].warehouse.payload;
    const spectator_payload = service.requests.items.items[1].warehouse.payload;
    try std.testing.expectEqual(player_view, player_payload.actor.viewpoint);
    try std.testing.expectEqual(@as(?u64, 77), player_payload.actor.player_id);
    try std.testing.expectEqual(spectator_view, spectator_payload.actor.viewpoint);
    try std.testing.expectEqual(@as(?u64, null), spectator_payload.actor.player_id);
    try std.testing.expectEqual(player_payload, client.command_ledger.records.items[0].intent.warehouse);
    try std.testing.expectEqual(spectator_payload, client.command_ledger.records.items[1].intent.warehouse);
}

test "warehouse dialog reach follows current camera and includes member edges and occupied upper cargo" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, StreamingTest.toolTarget(), .{ 5, 5 });
    const order = warehouse_layout.Layout.init(geometry);
    fixture.camera.updatePosition(.{ 7.5, 5.5, 0.5 });
    try std.testing.expect(!block_targeting.withinReach(game.layout(), fixture.camera.position, geometry.origin));
    try std.testing.expect(game.warehouseWithinReach(geometry, null, 0, 0));
    fixture.camera.updatePosition(.{ 2.5, 5.5, 9.5 });
    try std.testing.expect(!game.warehouseWithinReach(geometry, &order, 0, 25));
    try std.testing.expect(game.warehouseWithinReach(geometry, &order, 150, 25));
    fixture.camera.updatePosition(.{ 2.5, 5.5, 12 });
    try std.testing.expect(!game.warehouseWithinReach(geometry, &order, 150, 25));
}

test "food warehouse fast hand transfer predicts exact units and rejects deposits without room" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    fixture.changeToolMaterial(.pallet);
    const game = &fixture.game;
    game.player_id = 77;
    game.block_interaction.inventory_revision = 4;
    const target = StreamingTest.toolTarget();
    var record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
        .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, target, .{ 1, 1 }),
        .material = .food_crate,
        .active = 1,
        .food_stock = .{ .units = .init(1300) },
        .revision = 1,
        .balance_configuration_revision = 8,
        .enabled = false,
    };
    const cache = &game.world.?.warehouses;
    try std.testing.expect(cache.acceptSession(91));
    const coords, _ = world_module.splitBlockCoords(target);
    _ = try cache.installChunk(a, game.layout().encodeChunkCoords(coords), 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
    cache.subscribed(record.identity, 7);
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } }));
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(a);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.command_ledger.deinit(a, &service.command_budget);
    defer client.warehouse_results.items.deinit(a);
    game.world_client = &client;

    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expect(game.warehouse_tool.hold != null);
    fixture.engine.frame_delta = warehouse_tool_module.transfer_seconds;
    game.updateBlockTool();
    handleKeyRelease(game, .{ .key = .e, .mods = .{} });
    try std.testing.expectEqual(@as(u32, 1000), game.heldFood(.zero).?.crate.units.count());
    try std.testing.expectEqual(@as(u32, 300), cache.record(record.identity).?.food_stock.units.count());
    const take = service.requests.items.items[0].warehouse.payload;
    try std.testing.expectEqual(.take, take.action.transfer.direction);
    try std.testing.expectEqual(@as(?u64, 77), take.actor.player_id);
    try std.testing.expectEqual(@as(?u64, 4), take.actor.inventory_revision);
    try std.testing.expectEqual(@as(?u64, 8), take.action.transfer.material_revision);

    const request_id = game.warehouse_tool.pending_player.?;
    const sequence = game.warehouse_tool.pending_player_sequence.?;
    record.revision += 1;
    record.food_stock = .{ .units = .init(200), .settled_tick = @fromBackingInt(1) };
    try client.warehouse_results.items.append(a, .{
        .request_id = request_id,
        .resolved_sequence = sequence,
        .status = .success,
        .warehouse = record,
        .player_inventory = .{ .player_id = 77, .material = .food_crate, .revision = 5, .crate = .{ .crate = .{ .units = .init(950) }, .settled_tick = @fromBackingInt(1) } },
    });
    game.receiveWarehouseResults();
    try std.testing.expectEqual(@as(u32, 950), game.heldFood(@fromBackingInt(1)).?.crate.units.count());
    try std.testing.expectEqual(@as(u32, 200), cache.record(record.identity).?.food_stock.units.count());
    try std.testing.expectEqual(null, game.warehouse_tool.pending_player);

    record.revision += 1;
    record.food_stock.units = .init(5700);
    try std.testing.expect(cache.acceptResultRecord(record, sequence));
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    game.updateBlockTool();
    try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
    try std.testing.expectEqual(@as(u32, 950), game.heldFood(@fromBackingInt(1)).?.crate.units.count());
    try std.testing.expectEqual(@as(u32, 5700), cache.record(record.identity).?.food_stock.units.count());
    try std.testing.expectEqualStrings(warehouse_tool_module.message(.full), game.block_action_error.message(game.engine.time).?);
}

test "food warehouse observer discards packed units and preserves inventory and selection" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    fixture.changeToolMaterial(.pallet);
    fixture.camera.updatePosition(.{ 0.5, 0.5, 0.1 });
    const game = &fixture.game;
    const hand: player_interaction.Interaction = .{
        .inventory = .food_crate,
        .inventory_revision = 4,
        .crate = .{ .crate = .{ .units = .init(777) }, .settled_tick = .zero },
    };
    game.block_interaction = hand;
    const target = StreamingTest.toolTarget();
    const record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
        .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, target, .{ 1, 1 }),
        .material = .food_crate,
        .active = 1,
        .food_stock = .{ .units = .init(1300) },
        .revision = 1,
        .balance_configuration_revision = 8,
    };
    const cache = &game.world.?.warehouses;
    try std.testing.expect(cache.acceptSession(91));
    const coords, _ = world_module.splitBlockCoords(target);
    _ = try cache.installChunk(a, game.layout().encodeChunkCoords(coords), 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
    cache.subscribed(record.identity, 7);
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } }));
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(a);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.command_ledger.deinit(a, &service.command_budget);
    game.world_client = &client;

    game.block_mode = .putting;
    handleKeyPress(game, .{ .key = .e, .mods = .{} });
    game.updateBlockTool();
    try std.testing.expectEqualStrings(warehouse_tool_module.message(.wrong_material), game.block_action_error.message(game.engine.time).?);
    try std.testing.expectEqual(@as(usize, 0), service.requests.items.items.len);
    try std.testing.expectEqual(@as(u32, 1300), cache.record(record.identity).?.food_stock.units.count());

    handleKeyPress(game, .{ .key = .tab, .mods = .{} });
    for ([_]u32{ 300, 0, 0 }) |remaining| {
        handleKeyPress(game, .{ .key = .x, .mods = .{} });
        game.updateBlockTool();
        try std.testing.expectEqual(remaining, cache.record(record.identity).?.food_stock.units.count());
    }
    try std.testing.expectEqualStrings(warehouse_tool_module.message(.empty), game.block_action_error.message(game.engine.time).?);
    try std.testing.expectEqual(@as(usize, 2), service.requests.items.items.len);
    for (service.requests.items.items) |request| {
        const take = request.warehouse.payload;
        try std.testing.expectEqual(.take, take.action.transfer.direction);
        try std.testing.expectEqual(.food_crate, take.action.transfer.material);
        try std.testing.expectEqual(@as(?u64, 8), take.action.transfer.material_revision);
        try std.testing.expectEqual(null, take.actor.player_id);
        try std.testing.expectEqual(null, take.actor.inventory_revision);
    }
    try std.testing.expectEqualDeep(hand, game.block_interaction);
    try std.testing.expectEqual(.sand, game.selected_material);
    try std.testing.expectEqual(.pallet, game.world.?.physicalBlock(target).?);
}

test "warehouse Q mode switches require a fresh transfer press and preserve submitted ownership" {
    const a = std.testing.allocator;
    for ([_]player_interaction.Source{ .key, .mouse }) |source| {
        var fixture: StreamingTest = .{};
        fixture.init();
        defer fixture.deinit();
        try fixture.preparePlayerToolTest();
        fixture.changeToolMaterial(.pallet);
        const game = &fixture.game;
        game.player = PlayerController.init(a, .{ 0.5, 0.5, 0 });
        game.player.?.pitch = -0.35;
        game.player.?.applyCamera(&fixture.camera);
        var spectator: std.meta.Child(@TypeOf(@as(Scene, undefined).spectator_camera)) = .{
            .camera = &fixture.camera,
            .input_controller = @ptrCast(&fixture.input),
        };
        fixture.scene.spectator_camera = &spectator;
        fixture.scene.spectator_enabled = false;
        const target = StreamingTest.toolTarget();
        const record: @import("warehouse_state.zig").Record = .{
            .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 },
            .geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, target, .{ 1, 1 }),
            .material = .dirt,
            .active = 1,
            .stock = 1,
            .revision = 1,
        };
        const cache = &game.world.?.warehouses;
        try std.testing.expect(cache.acceptSession(91));
        const coords, _ = world_module.splitBlockCoords(target);
        _ = try cache.installChunk(a, game.layout().encodeChunkCoords(coords), 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
        cache.subscribed(record.identity, 7);
        try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } }));
        var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
        defer service.requests.items.deinit(a);
        var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
        defer client.command_ledger.deinit(a, &service.command_budget);
        defer client.warehouse_results.items.deinit(a);
        game.world_client = &client;
        switch (source) {
            .key => handleKeyPress(game, .{ .key = .e, .mods = .{} }),
            .mouse => handleMouseButtonPress(game, .{ .button = .left, .mods = .{} }),
        }
        game.updateBlockTool();
        try std.testing.expectEqual(source, game.warehouse_tool.hold.?.source);
        fixture.engine.frame_delta = 0.05;
        game.updateBlockTool();
        try std.testing.expectApproxEqAbs(@as(f64, 0.05), game.warehouse_tool.hold.?.elapsed, 0.000001);
        handleKeyPress(game, .{ .key = .q, .mods = .{} });
        try std.testing.expectEqual(.spectator, game.control_mode);
        try std.testing.expect(game.warehouse_tool.hold == null);
        handleKeyPress(game, .{ .key = .q, .mods = .{} });
        try std.testing.expectEqual(.player, game.control_mode);
        try std.testing.expect(if (source == .key) game.block_interaction.key_down else game.block_interaction.mouse_down);
        fixture.engine.frame_delta = warehouse_tool_module.transfer_seconds;
        game.updateBlockTool();
        game.updateBlockTool();
        try std.testing.expect(game.warehouse_tool.hold == null);
        try std.testing.expect(game.block_interaction.requested == null);
        try std.testing.expect(game.block_interaction.inventory == null);
        try std.testing.expect(game.block_interaction.pending == null);
        try std.testing.expectEqual(@as(usize, 0), service.requests.items.items.len);
        try std.testing.expectEqual(@as(usize, 0), cache.pending.items.len);
        try std.testing.expectEqual(@as(u16, 1), cache.record(record.identity).?.stock);
        // A fresh press starts from zero; the cancelled 50 ms cannot count.
        switch (source) {
            .key => {
                handleKeyRelease(game, .{ .key = .e, .mods = .{} });
                handleKeyPress(game, .{ .key = .e, .mods = .{} });
            },
            .mouse => {
                handleMouseButtonRelease(game, .{ .button = .left, .mods = .{} });
                handleMouseButtonPress(game, .{ .button = .left, .mods = .{} });
            },
        }
        fixture.engine.frame_delta = 0.05;
        game.updateBlockTool();
        try std.testing.expectEqual(@as(f64, 0), game.warehouse_tool.hold.?.elapsed);
        game.updateBlockTool();
        try std.testing.expect(game.warehouse_tool.hold != null);
        try std.testing.expectEqual(@as(usize, 0), service.requests.items.items.len);
        game.updateBlockTool();
        try std.testing.expect(game.warehouse_tool.hold == null);
        const request_id = game.warehouse_tool.pending_player.?;
        const sequence = game.warehouse_tool.pending_player_sequence.?;
        const inventory_fence = game.warehouse_tool.inventory_fence;
        try std.testing.expectEqual(voxel_chunk_module.BlockType.dirt, game.block_interaction.inventory.?);
        try std.testing.expectEqual(@as(u16, 0), cache.record(record.identity).?.stock);
        for (0..2) |index| {
            handleKeyPress(game, .{ .key = .q, .mods = .{} });
            try std.testing.expectEqual(@as(@TypeOf(game.control_mode), if (index == 0) .spectator else .player), game.control_mode);
            try std.testing.expectEqual(request_id, game.warehouse_tool.pending_player.?);
            try std.testing.expectEqual(sequence, game.warehouse_tool.pending_player_sequence.?);
            try std.testing.expectEqual(inventory_fence, game.warehouse_tool.inventory_fence);
            try std.testing.expectEqual(request_id, game.block_interaction.pending.?.request_id.?);
            try std.testing.expectEqual(voxel_chunk_module.BlockType.dirt, game.block_interaction.inventory.?);
            try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
            try std.testing.expectEqual(@as(usize, 1), cache.pending.items.len);
            try std.testing.expectEqual(request_id, cache.pending.items[0].request_id);
        }
        try client.warehouse_results.items.append(a, .{
            .request_id = request_id,
            .resolved_sequence = sequence,
            .status = .rejected,
            .rejection = .inventory_mismatch,
            .warehouse = record,
            .player_inventory = .{ .player_id = game.player_id, .material = null },
        });
        game.receiveWarehouseResults();
        try std.testing.expect(game.warehouse_tool.pending_player == null);
        try std.testing.expect(game.warehouse_tool.pending_player_sequence == null);
        try std.testing.expect(game.block_interaction.pending == null);
        try std.testing.expect(game.block_interaction.inventory == null);
        try std.testing.expectEqual(@as(usize, 0), cache.pending.items.len);
        try std.testing.expectEqual(@as(u16, 1), cache.record(record.identity).?.stock);
        game.updateBlockTool();
        try std.testing.expect(game.warehouse_tool.hold == null);
        try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
    }
}

test "warehouse held transfer requires a fresh press after camera reach or focus loss" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.prepareToolTest();
    const game = &fixture.game;
    const target = StreamingTest.toolTarget();
    game.world.?.setBlockUnchecked(target, .pallet);
    game.world.?.pending_operations.clearRetainingCapacity();
    const geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, target, .{ 1, 1 });
    const record: @import("warehouse_state.zig").Record = .{ .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 }, .geometry = geometry, .material = .dirt, .active = 1, .stock = 1, .revision = 1 };
    const cache = &game.world.?.warehouses;
    try std.testing.expect(cache.acceptSession(91));
    const coords, _ = world_module.splitBlockCoords(target);
    _ = try cache.installChunk(a, game.layout().encodeChunkCoords(coords), 1, 1, &.{.{ .identity = record.identity, .geometry = geometry }});
    cache.subscribed(record.identity, 7);
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } }));
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(a);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.command_ledger.deinit(a, &service.command_budget);
    game.world_client = &client;
    game.control_mode = .player;
    game.block_interaction.press(.key);
    try std.testing.expect(game.updatePlayerWarehouseTool(game.blockHitInReach()));
    try std.testing.expect(game.warehouse_tool.hold != null);
    fixture.camera.updatePosition(.{ 0.5, -10, 0.5 });
    fixture.engine.frame_delta = warehouse_tool_module.transfer_seconds;
    try std.testing.expect(game.updatePlayerWarehouseTool(game.blockHitInReach()));
    try std.testing.expect(game.warehouse_tool.hold == null);
    fixture.camera.updatePosition(.{ 0.5, 0.5, 0.5 });
    game.block_interaction.release(.key);
    game.block_interaction.press(.key);
    try std.testing.expect(game.updatePlayerWarehouseTool(game.blockHitInReach()));
    try std.testing.expect(game.warehouse_tool.hold != null);
    fixture.input.focused = false;
    game.updateBlockTool();
    fixture.input.focused = true;
    game.updateBlockTool();
    try std.testing.expect(game.warehouse_tool.hold == null);
    try std.testing.expect(game.block_interaction.inventory == null);
    try std.testing.expect(game.block_interaction.pending == null);
    try std.testing.expectEqual(@as(usize, 0), service.requests.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), cache.pending.items.len);
    try std.testing.expectEqual(@as(u16, 1), cache.record(record.identity).?.stock);
}

test "warehouse dialog result absorbs an earlier transfer without reviving stale stock during resync" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(a);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.warehouse_results.items.deinit(a);
    game.world_client = &client;
    const geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, StreamingTest.toolTarget(), .{ 1, 1 });
    var record: @import("warehouse_state.zig").Record = .{ .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 }, .geometry = geometry, .material = .dirt, .active = 1, .stock = 2, .revision = 1 };
    const cache = &game.world.?.warehouses;
    try std.testing.expect(cache.acceptSession(91));
    _ = try cache.ensure(a, .{ .identity = record.identity, .geometry = geometry });
    cache.subscribed(record.identity, 7);
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7 } }));
    try cache.predict(a, .{ .request_id = 1, .command = .{ .world_session = 91, .client_session = 12, .sequence = 1 }, .identity = record.identity, .delta = 1, .material = .dirt });
    game.warehouse_tool.dialog = .{ .management = record.identity };
    game.warehouse_tool.pending_dialog = 2;
    record.stock = 3;
    record.revision = 3;
    record.enabled = false;
    try client.warehouse_results.items.append(a, .{ .request_id = 2, .resolved_sequence = 2, .status = .success, .warehouse = record });
    game.receiveWarehouseResults();
    try std.testing.expectEqual(@as(u16, 3), cache.record(record.identity).?.stock);
    try std.testing.expectEqual(@as(usize, 1), cache.pending.items.len);
    try std.testing.expect(game.warehouse_tool.pending_dialog == null);
    try std.testing.expectEqual(record.identity, game.warehouse_tool.dialog.?.management);

    cache.invalidate(record.identity);
    game.flushWarehouseSubscriptions();
    try std.testing.expect(cache.record(record.identity) == null);
    try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
    record.enabled = true;
    record.revision = 2;
    try client.warehouse_results.items.append(a, .{ .request_id = 1, .resolved_sequence = 1, .status = .success, .warehouse = record });
    game.receiveWarehouseResults();
    try std.testing.expectEqual(@as(usize, 0), cache.pending.items.len);
    try std.testing.expect(cache.record(record.identity) == null);
    record.enabled = false;
    record.revision = 3;
    try std.testing.expect(cache.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 7, .resolved_sequence = 2 } }));
    try std.testing.expectEqual(@as(u16, 3), cache.record(record.identity).?.stock);
    try std.testing.expect(!cache.record(record.identity).?.enabled);
}

test "warehouse result after closing its dialog cannot reopen or replace another modal" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    var service: WorldDataService = .{ .world_session = 91, .layout = &test_layout, .io = std.testing.io, .allocator = a, .worker = undefined, .worker_state = undefined };
    defer service.requests.items.deinit(a);
    var client: world_data_service.Client = .{ .service = &service, .client_session = 12 };
    defer client.command_ledger.deinit(a, &service.command_budget);
    defer client.warehouse_results.items.deinit(a);
    game.world_client = &client;
    const geometry = try warehouse_layout.Geometry.fromMinimum(game.layout().size_in_blocks, StreamingTest.toolTarget(), .{ 1, 1 });
    const record: @import("warehouse_state.zig").Record = .{ .identity = .{ .kind = .warehouse, .world_session = 91, .id = 1, .lifetime = 1 }, .geometry = geometry, .material = .dirt, .active = 1, .revision = 2, .enabled = false };
    try std.testing.expect(game.world.?.warehouses.acceptSession(91));
    game.warehouse_tool.dialog = .{ .management = record.identity };
    const submission = game.submitWarehouseAction(.{ .stop = record.identity }) orelse return error.SubmissionFailed;
    game.warehouse_tool.pending_dialog = submission.request_id;
    game.closeWarehouseDialog();
    try std.testing.expectEqual(@as(usize, 1), service.requests.items.items.len);
    try std.testing.expectEqual(submission.request_id, game.warehouse_tool.pending_dialog.?);
    var other = record.identity;
    other.id = 2;
    other.lifetime = 2;
    game.warehouse_tool.dialog = .{ .management = other };
    game.updateBlueprintInputBlock();
    try client.warehouse_results.items.append(a, .{ .request_id = submission.request_id, .resolved_sequence = 1, .status = .success, .warehouse = record });
    game.receiveWarehouseResults();
    try std.testing.expectEqual(other, game.warehouse_tool.dialog.?.management);
    try std.testing.expect(game.warehouse_tool.pending_dialog == null);
    try std.testing.expect(fixture.engine.gameplay_input_blocked);
}

test "quarry mode Shift X modal owns input preserves designation and fences held controls and late results" {
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    try fixture.preparePlayerToolTest();
    const game = &fixture.game;
    const shift_x: KeyParams = .{ .key = .x, .mods = .{ .shift = true } };
    const e: KeyParams = .{ .key = .e, .mods = .{} };
    const escape: KeyParams = .{ .key = .escape, .mods = .{} };
    const left: MouseButtonParams = .{ .button = .left, .mods = .{} };
    handleKeyPress(game, e);
    game.updateBlockTool();
    try std.testing.expect(game.block_interaction.holding != null);
    try std.testing.expect(handleUIKeyPress(game, shift_x));
    try std.testing.expect(game.work_management_open and game.engine.gameplay_input_blocked);
    try std.testing.expect(!game.engine.paused and !game.extraction_draft.active());
    try std.testing.expectEqual(null, game.block_interaction.holding);
    for ([_]KeyParams{ .{ .key = .x, .mods = .{} }, e, .{ .key = .m, .mods = .{} }, .{ .key = .q, .mods = .{} } }) |key| try std.testing.expect(handleUIKeyPress(game, key));
    try std.testing.expect(handleExtractionMousePress(game, left));
    try std.testing.expect(game.work_management_open and !game.extraction_draft.active());
    try std.testing.expectEqual(.player, game.control_mode);
    try std.testing.expect(handleUIKeyPress(game, escape));
    try std.testing.expect(!game.work_management_open and !game.engine.gameplay_input_blocked);
    handleKeyPress(game, e);
    handleMouseButtonPress(game, left);
    game.updateBlockTool();
    try std.testing.expectEqual(null, game.block_interaction.holding);
    handleKeyRelease(game, e);
    handleMouseButtonRelease(game, left);
    handleKeyPress(game, e);
    game.updateBlockTool();
    try std.testing.expect(game.block_interaction.holding != null);
    handleKeyRelease(game, e);
    const record: extraction_stream.Record = .{ .id = 1, .bounds = .{ .min = StreamingTest.toolTarget(), .size = .{ 1, 1, 1 } } };
    const id = game.layout().encodeChunkCoords(game.layout().origin_chunk);
    try game.world.?.installExtractionClaims(id, &.{record});
    game.quarry_mode_pending = .{ .request_id = 77, .id = 1 };
    try StreamingTest.chooseWorkTool(game, .quarry);
    try std.testing.expect(game.extraction_draft.active());
    var stopped = record;
    stopped.enabled = false;
    stopped.mode_revision = 2;
    game.acceptExtractionResult(.{ .request_id = 78, .status = .success, .zone = stopped });
    try std.testing.expect(game.quarry_mode_pending != null);
    game.acceptExtractionResult(.{ .request_id = 77, .status = .success, .zone = stopped });
    try std.testing.expectEqual(null, game.quarry_mode_pending);
    try std.testing.expect(game.extraction_draft.active() and !game.work_management_open);
    try std.testing.expect(!game.world.?.quarryRecord(1).?.enabled);
    try std.testing.expect(handleUIKeyPress(game, escape));
    game.control_mode = .spectator;
    try std.testing.expect(!handleUIKeyPress(game, shift_x));
    try std.testing.expect(!game.work_management_open);
}

test "work order HUD leaves room for blueprint feedback and restores its shortcut hint" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    zgui.io.setDisplaySize(1280, 852);
    zgui.io.setDisplayFramebufferScale(2, 2);
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    game.world_client = try service.createClient();

    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    const shortcut = "X to designate work   Shift+X to manage nearby orders";
    const idle = HandCraftUITest.window("Extraction zone status") orelse return error.WorkHintMissing;
    for (idle.getVertexBuffer()) |vertex| {
        try std.testing.expect(vertex.pos[0] > 640);
        try std.testing.expect(vertex.pos[1] > 760);
    }
    try HandCraftUITest.expectDrawnText("Extraction zone status", .{ 1, 1, 1, 1 }, shortcut, 14);

    game.block_interaction.inventory = .food_crate;
    game.block_interaction.crate = .{ .crate = .{ .units = .init(151) }, .settled_tick = .zero };
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    const above_food = HandCraftUITest.window("Extraction zone status") orelse return error.WorkHintMissing;
    const food_chip = HandCraftUITest.window("##held-food") orelse return error.FoodHintMissing;
    var shortcut_bottom = -std.math.inf(f32);
    for (above_food.getVertexBuffer()) |vertex| shortcut_bottom = @max(shortcut_bottom, vertex.pos[1]);
    var food_top = std.math.inf(f32);
    for (food_chip.getVertexBuffer()) |vertex| food_top = @min(food_top, vertex.pos[1]);
    try std.testing.expect(shortcut_bottom < food_top);

    game.blueprint_tool.setStatus(fixture.engine.real_time, "Construction site created.", block_messages.action_error_duration);
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try std.testing.expect(HandCraftUITest.window("Extraction zone status") == null);
    try HandCraftUITest.expectDrawnText("Blueprint status", .{ 1, 1, 1, 1 }, "Construction site created.", 16);

    game.showExtractionStatus("Cutting order created.");
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    const blueprint_notice = HandCraftUITest.window("Blueprint status") orelse return error.BlueprintNoticeMissing;
    const work_notice = HandCraftUITest.window("Extraction zone status") orelse return error.WorkNoticeMissing;
    var blueprint_bottom = -std.math.inf(f32);
    for (blueprint_notice.getVertexBuffer()) |vertex| blueprint_bottom = @max(blueprint_bottom, vertex.pos[1]);
    var work_top = std.math.inf(f32);
    for (work_notice.getVertexBuffer()) |vertex| work_top = @min(work_top, vertex.pos[1]);
    try std.testing.expect(blueprint_bottom < work_top);
    try HandCraftUITest.expectDrawnText("Extraction zone status", .{ 1, 1, 1, 1 }, "Cutting order created.", 16);

    fixture.engine.real_time += block_messages.action_error_duration;
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try std.testing.expect(HandCraftUITest.window("Blueprint status") == null);
    try HandCraftUITest.expectDrawnText("Extraction zone status", .{ 1, 1, 1, 1 }, shortcut, 14);
}

test "work shortcut yields to placement and tree feedback while holding food" {
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    var dpi = zgui_utils.DpiScaling.init();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    game.world_data = service;
    game.world_client = try service.createClient();
    game.block_interaction.inventory = .food_crate;
    game.block_interaction.crate = .{ .crate = .{ .units = .init(151) }, .settled_tick = .zero };

    for ([_]struct { size: [2]f32, scale: f32 }{
        .{ .size = .{ 960, 540 }, .scale = 1 },
        .{ .size = .{ 360, 240 }, .scale = 1 },
        .{ .size = .{ 540, 320 }, .scale = 1.5 },
    }) |viewport| {
        dpi.update(.{ viewport.scale, viewport.scale });
        zgui.io.setDisplaySize(viewport.size[0], viewport.size[1]);
        HandCraftUITest.frame(game);
        HandCraftUITest.frame(game);
        const idle_shortcut = HandCraftUITest.window("Extraction zone status") != null;
        if (viewport.size[0] == 960) try std.testing.expect(idle_shortcut);

        game.current_placement_preview = .{
            .block = .{ 0, 0, 0 },
            .material = .food_crate,
            .result = .{ .status = .constraint_violation, .failure = .{
                .reason = .would_invalidate_structure,
                .cause = .earth_footprint,
                .subject = .{ 0, 0, 0 },
                .actual = 1,
                .limit = 9,
            } },
        };
        game.block_action_error.show("This action would leave another structure unsupported.", fixture.engine.time);
        HandCraftUITest.frame(game);
        HandCraftUITest.frame(game);
        const placement = HandCraftUITest.window("##placement-preview-error") orelse return error.PlacementFeedbackMissing;
        const food_chip = HandCraftUITest.window("##held-food") orelse return error.FoodHintMissing;
        const simulation = HandCraftUITest.window("##simulation-speed") orelse return error.SimulationHudMissing;
        try std.testing.expect(HandCraftUITest.window("##block-action-error") != null);
        try std.testing.expect(HandCraftUITest.window("Extraction zone status") == null);
        var placement_bounds: SimulationHudTest.Bounds = .{};
        var bottom_bounds: SimulationHudTest.Bounds = .{};
        for (placement.getVertexBuffer()) |vertex| placement_bounds.add(vertex.pos);
        for (food_chip.getVertexBuffer()) |vertex| bottom_bounds.add(vertex.pos);
        for (simulation.getVertexBuffer()) |vertex| bottom_bounds.add(vertex.pos);
        try std.testing.expect(placement_bounds.max[1] < bottom_bounds.min[1]);

        game.showExtractionStatus("Cutting order created.");
        HandCraftUITest.frame(game);
        HandCraftUITest.frame(game);
        try std.testing.expect(HandCraftUITest.window("##placement-preview-error") != null);
        try HandCraftUITest.expectDrawnText("Extraction zone status", .{ 1, 1, 1, 1 }, "Cutting order created.", 16);

        game.extraction_status = null;
        game.block_action_error = .{};
        game.current_placement_preview.?.result = .{ .status = .success };
        game.tree_focus = .adult;
        HandCraftUITest.frame(game);
        HandCraftUITest.frame(game);
        try std.testing.expect(HandCraftUITest.window("##tree-inspection") != null);
        try std.testing.expect(HandCraftUITest.window("##placement-preview-error") == null);
        try std.testing.expect(HandCraftUITest.window("Extraction zone status") == null);

        game.tree_focus = null;
        HandCraftUITest.frame(game);
        HandCraftUITest.frame(game);
        try std.testing.expectEqual(idle_shortcut, HandCraftUITest.window("Extraction zone status") != null);
    }
}

test "work shortcut clears simulation speed and crafting on narrow screens" {
    const Layout = struct {
        fn bounds(name: []const u8) !SimulationHudTest.Bounds {
            const window = HandCraftUITest.window(name) orelse return error.HudWindowMissing;
            var result: SimulationHudTest.Bounds = .{};
            for (window.getVertexBuffer()) |vertex| result.add(vertex.pos);
            try result.expectDrawn();
            return result;
        }

        fn expectSeparate(first: SimulationHudTest.Bounds, second: SimulationHudTest.Bounds) !void {
            try std.testing.expect(first.max[0] < second.min[0] or second.max[0] < first.min[0] or
                first.max[1] < second.min[1] or second.max[1] < first.min[1]);
        }
    };
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    var dpi = zgui_utils.DpiScaling.init();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const service = try WorldDataService.create(std.testing.io, std.testing.allocator, &test_layout, .flat);
    defer service.destroy();
    game.world_data = service;
    game.world_client = try service.createClient();
    service.clock_view.store(@bitCast(world_data_service.world_clock.View{ .state = .warming }), .monotonic);

    for ([_]struct { size: [2]f32, scale: f32 }{
        .{ .size = .{ 360, 240 }, .scale = 1 },
        .{ .size = .{ 960, 540 }, .scale = 1 },
        .{ .size = .{ 540, 360 }, .scale = 1.5 },
    }) |viewport| {
        dpi.update(.{ viewport.scale, viewport.scale });
        zgui.io.setDisplaySize(viewport.size[0], viewport.size[1]);
        HandCraftUITest.frame(game);
        HandCraftUITest.frame(game);
        const shortcut = try Layout.bounds("Extraction zone status");
        const simulation = try Layout.bounds("##simulation-speed");
        const crosshair = try Layout.bounds("##Foreground");
        try std.testing.expect(game.heldMaterial() == null);
        try Layout.expectSeparate(shortcut, simulation);
        try std.testing.expect(shortcut.min[1] > crosshair.max[1]);
        try HandCraftUITest.expectDrawnText("##simulation-speed", simulation_hud.text_color, "Simulation speed: measuring...", 14);
        HandCraftUITest.frame(game);
        try HandCraftUITest.expectDrawnText("Extraction zone status", .{ 1, 1, 1, 1 }, "X to designate work   Shift+X to manage nearby orders", 14);
    }

    dpi.update(.{ 1.5, 1.5 });
    zgui.io.setDisplaySize(420, 320);
    service.clock_view.store(@bitCast(world_data_service.world_clock.View{ .state = .warming, .overloaded = true }), .monotonic);
    game.block_interaction.inventory = .food_crate;
    game.block_interaction.crate = .{ .crate = .{ .units = .init(151) }, .settled_tick = .zero };
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    const food_chip = try Layout.bounds("##held-food");
    const overloaded = try Layout.bounds("##simulation-speed");
    try std.testing.expect(food_chip.max[1] < overloaded.min[1]);

    dpi.update(.{ 1, 1 });
    zgui.io.setDisplaySize(360, 130);
    game.block_interaction.inventory = null;
    game.block_interaction.crate = null;
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try std.testing.expect(HandCraftUITest.window("Extraction zone status") == null);
    _ = try Layout.bounds("##simulation-speed");
    _ = try Layout.bounds("##Foreground");

    zgui.io.setDisplaySize(360, 240);
    game.block_interaction.inventory = .tree_trunk;
    game.hand_craft_state = .{
        .world_session = service.world_session,
        .revision = 1,
        .player_id = game.player_id,
        .time = .{},
        .inventory = .tree_trunk,
        .inventory_revision = 0,
        .craft_generation = 1,
        .craft = .{ .generation = 1, .input_revision = 0, .recipe = .sapling, .started = .{}, .deadline = .{ .milliseconds = 10_000 } },
    };
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    const craft = try Layout.bounds("##hand-craft-progress");
    const simulation = try Layout.bounds("##simulation-speed");
    try Layout.expectSeparate(craft, simulation);
    try std.testing.expect(HandCraftUITest.window("Extraction zone status") == null);
}

test "work order menu captures clicks and a wrapped cutting draft confirms and manages real service state" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    HandCraftUITest.initGUI();
    defer zgui.deinit();
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const service = try WorldDataService.create(io, a, &layout, .flat);
    defer service.destroy();
    service.setClockPaused(true);
    try world_data_service.TreePlayerFixture.seedCuttable(service);
    const root = world_data_service.TreePlayerFixture.tree.descriptor.root;
    const client = try service.createClient();
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.world_client = client;
    const Test = struct {
        const x: KeyParams = .{ .key = .x, .mods = .{} };
        const shift_x: KeyParams = .{ .key = .x, .mods = .{ .shift = true } };
        const enter: KeyParams = .{ .key = .enter, .mods = .{} };
        const left: MouseButtonParams = .{ .button = .left, .mods = .{} };

        fn subscribe(f: *StreamingTest, chunk_x: i32) !void {
            const token = f.game.world_client.?.requestChunks(.{ chunk_x, 0 }, 1, 3);
            try f.subscribe(.{ chunk_x, 0, 1 }, token, .blocks);
            try f.subscribe(.{ chunk_x, 0, 2 }, token, .blocks);
        }

        fn click(g: *Game) void {
            handleMouseButtonPress(g, left);
            handleMouseButtonRelease(g, left);
            g.updateExtractionTool();
        }

        fn preview(g: *Game) !tree_cut_order_commands.Review {
            for (0..5000) |_| {
                g.updateExtractionTool();
                if (g.currentCutReview()) |review| return review;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            return error.TestCutPreviewTimeout;
        }

        fn waitOrder(g: *Game, identity: regional_job_client.stream.Identity, stopped: ?bool) !void {
            for (0..5000) |_| {
                _ = g.receiveChunks();
                g.flushRegionalJobResyncs();
                g.updateExtractionTool();
                const order = if (g.regional_jobs.jobs.get(identity)) |entry| entry.activeCutOrder() else null;
                if (g.cut_pending == null and (if (stopped) |value| order != null and order.?.stopped == value else order == null)) return;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            return error.TestCutOrderTimeout;
        }
    };
    try Test.subscribe(&fixture, 0);
    try Test.subscribe(&fixture, 3);
    while (!fixture.settled()) try fixture.waitAndApplyPackages();
    fixture.camera.updateView(zmath.rotationX(math.pi / 2.0));
    const root_view = RegionalConstructionGameTest.view(&layout, root) + Position{ 0, 0, 16 };
    fixture.camera.updatePosition(root_view + Position{ 10, 0, 0 });
    const ground = game.extractionSurfaceTarget().?;
    try std.testing.expectEqual([3]u32{ ground[0], ground[1], ground[2] + 1 }, game.extractionAnchor(.cut_trees).?);
    fixture.camera.updatePosition(root_view);
    try std.testing.expect(game.extractionSurfaceTarget().?[2] > root[2]);
    try std.testing.expectEqual(root, game.extractionAnchor(.cut_trees).?);
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .g, .mods = .{} }));
    try std.testing.expect(!handleUIKeyPress(game, .{ .key = .g, .mods = .{ .shift = true } }));
    try std.testing.expect(!game.extraction_draft.active() and !game.work_management_open);
    try std.testing.expect(handleUIKeyPress(game, Test.x));
    try std.testing.expect(game.extraction_menu_open and game.engine.gameplay_input_blocked and !game.engine.paused);
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    const choice_buttons = try HandCraftUITest.buttonBounds("Designate work");
    try std.testing.expect(handleUIKeyPress(game, Test.x));
    zgui.io.addMousePositionEvent(choice_buttons.min[0] + 8, choice_buttons.min[1] + 8);
    zgui.io.addMouseButtonEvent(.left, true);
    handleMouseButtonPress(game, Test.left);
    try std.testing.expect(game.block_interaction.requested != null);
    try std.testing.expect(handleUIKeyPress(game, Test.x));
    try std.testing.expect(game.work_dialog_mouse_held and game.block_interaction.requested == null);
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    zgui.io.addMouseButtonEvent(.left, false);
    handleMouseButtonRelease(game, Test.left);
    HandCraftUITest.frame(game);
    try std.testing.expect(game.extraction_menu_open and !game.extraction_draft.active());
    try HandCraftUITest.clickWindowButton(game, "Designate work", 1, 2);
    try std.testing.expectEqual(.cut_trees, game.extraction_draft.kind);
    try std.testing.expectEqual(.anchor, game.extraction_draft.stage);
    try std.testing.expect(!game.extraction_click and !game.engine.gameplay_input_blocked and game.block_interaction.requested == null);
    Test.click(game);
    try std.testing.expectEqual(root, game.extraction_draft.anchor.?);
    fixture.camera.updatePosition(root_view - Position{ 1, 0, 0 });
    Test.click(game);
    const draft = &game.extraction_draft;
    try std.testing.expectEqual(.depth, draft.stage);
    try std.testing.expect(handleUIKeyPress(game, Test.enter));
    try std.testing.expectEqual(.depth, draft.stage);
    const one_layer = try Test.preview(game);
    try std.testing.expectEqualDeep(extraction_zone.Bounds{ .min = .{ 127, 16, root[2] }, .size = .{ 2, 1, 1 } }, one_layer.selection.bounds);
    try std.testing.expectEqual([2]u32{ root[0], root[1] }, one_layer.selection.first);
    try std.testing.expectEqual(1, one_layer.eligible.?);
    try std.testing.expectEqual(1, one_layer.worker_limit.?);
    fixture.input.cursor_position_delta = .{ 0, -2 * ExtractionDraft.pixels_per_block };
    game.updateExtractionTool();
    fixture.input.cursor_position_delta = .{ 0, 0 };
    game.acceptCutPreview(draft.generation, one_layer);
    try std.testing.expectEqual(null, game.currentCutReview());
    const taller = try Test.preview(game);
    try std.testing.expectEqual(3, taller.selection.bounds.size[2]);
    try std.testing.expectEqual(one_layer.worker_limit, taller.worker_limit);
    fixture.input.cursor_position_delta = .{ 0, 2 * ExtractionDraft.pixels_per_block };
    Test.click(game);
    fixture.input.cursor_position_delta = .{ 0, 0 };
    try std.testing.expectEqualDeep(one_layer, try Test.preview(game));
    try std.testing.expect(handleUIKeyPress(game, Test.enter));
    try std.testing.expect(game.engine.gameplay_input_blocked and game.cut_pending == null);
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("Review cutting order", .{ 1, 1, 1, 1 }, "Review cutting order\n2 × 1 × 1   Z 56–56\nWorker limit   1\nEligible adult trees   1\nCreate cutting order\nBack to box", 16);
    HandCraftUITest.frame(game);
    const buttons = try HandCraftUITest.buttonBounds("Review cutting order");
    zgui.io.addMousePositionEvent(buttons.min[0] + 10, (buttons.min[1] + buttons.max[1]) / 2);
    HandCraftUITest.clickAtCursor(game);
    try std.testing.expect(game.cut_pending != null);

    const identity: regional_job_client.stream.Identity = .{ .world_session = service.world_session, .kind = .cut_order, .id = 1 };
    try Test.waitOrder(game, identity, false);
    try std.testing.expect(!game.extraction_draft.active());
    try std.testing.expectEqualDeep(one_layer.selection.bounds, game.regional_jobs.jobs.get(identity).?.activeCutOrder().?.bounds);
    try std.testing.expect(handleUIKeyPress(game, Test.shift_x));
    HandCraftUITest.frame(game);
    HandCraftUITest.frame(game);
    try HandCraftUITest.expectDrawnText("Nearby work orders", .{ 1, 1, 1, 1 }, "Nearby work orders\nDiscovered quarries and cutting orders within 30 m of their bounds.\nStop prevents new work. Accepted work finishes.\nClose (Esc / Shift+X)\nCutting order #1: Enabled\nAt 127, 16, 56   2 × 1 × 1\nTrees remaining   1\nWorking lumberjacks   0 / 1\nStop cuts\nCancel order", 16);
    fixture.camera.updatePosition(root_view + Position{ 32, 0, 0 });
    game.submitCutManagement(identity, .stop);
    try std.testing.expectEqual(null, game.cut_pending);
    fixture.camera.updatePosition(root_view);
    game.submitCutManagement(identity, .stop);
    try std.testing.expect(game.cut_pending != null);
    try Test.waitOrder(game, identity, true);
    try Test.subscribe(&fixture, 0);
    try Test.subscribe(&fixture, 3);
    try std.testing.expectEqual(null, game.regional_jobs.jobs.get(identity));
    try Test.waitOrder(game, identity, true);
    game.submitCutManagement(identity, .enable);
    try std.testing.expect(game.cut_pending != null);
    try Test.waitOrder(game, identity, false);
    game.submitCutManagement(identity, .cancel);
    try std.testing.expect(game.cut_pending != null);
    try Test.waitOrder(game, identity, null);
    try std.testing.expectEqual(.living_trunk, game.world.?.physicalBlock(root).?);
    try std.testing.expect(handleUIKeyPress(game, Test.shift_x));
    try std.testing.expect(!game.work_management_open and !game.engine.gameplay_input_blocked);

    // An off-axis crown hit supplies only the vertical anchor. Clicking the
    // same crown cell for both corners leaves the underlying root outside.
    fixture.camera.updatePosition(root_view + Position{ 2, 0, 0 });
    const leaf = game.extractionSurfaceTarget().?;
    try std.testing.expectEqual(.leaves, game.world.?.physicalBlock(leaf).?);
    try std.testing.expectEqual([2]u32{ root[0] + 2, root[1] }, leaf[0..2].*);
    try StreamingTest.chooseWorkTool(game, .cut_trees);
    Test.click(game);
    Test.click(game);
    Test.click(game);
    try std.testing.expect(handleUIKeyPress(game, Test.enter));
    const crown_review = try Test.preview(game);
    try std.testing.expectEqualDeep(extraction_zone.Bounds{ .min = .{ leaf[0], leaf[1], root[2] }, .size = .{ 1, 1, 1 } }, crown_review.selection.bounds);
    try std.testing.expectEqual(leaf[0..2].*, crown_review.selection.first);
    try std.testing.expectEqual(0, crown_review.eligible.?);
    game.submitCutOrder();
    try std.testing.expectEqual(null, game.cut_pending);
}

test "quarry mode real UI button uses the client command path on an exhausted discovered quarry and does not dirty geometry" {
    const a = std.testing.allocator;
    zgui.init(a);
    defer zgui.deinit();
    zgui.io.setIniFilename(null);
    zgui.io.setBackendFlags(.{ .renderer_has_textures = true });
    zgui.io.setDisplaySize(560, 480);
    _ = zgui.io.addFontFromFile("content/Roboto-Medium.ttf", 16);
    const service = try WorldDataService.create(std.testing.io, a, &test_layout, .flat);
    defer service.destroy();
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    game.control_mode = .player;
    game.world_client = try service.createClient();
    const bounds: extraction_zone.Bounds = .{ .min = StreamingTest.toolTarget(), .size = .{ 1, 1, 1 } };
    // This fixture's camera is above flat terrain; the permanent quarry is empty.
    try StreamingTest.registerZone(try service.createClient(), .{ .bounds = bounds });
    const coords = game.layout().origin_chunk;
    const id = game.layout().encodeChunkCoords(coords);
    const token = game.world_client.?.requestChunks(.{ coords[0], coords[1] }, coords[2], coords[2] + 1);
    try fixture.subscribe(coords, token, .blocks);
    for (0..5000) |_| {
        _ = game.receiveChunks();
        if (game.world.?.quarryRecord(1) != null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(game.world.?.quarryRecord(1).?.enabled);
    try std.testing.expectEqual(null, service.worker_state.zones.highestOccupiedLayer(1));
    const physical_revision = game.world.?.getChunk(coords).?.validation_revision;
    const zone_revision = game.world.?.extraction_sources.get(id).?.revision;
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .x, .mods = .{ .shift = true } }));
    for (0..2) |_| {
        zgui.newFrame();
        game.drawWorkManagement();
        _ = zgui.begin("Nearby work orders", .{});
        const position = zgui.getWindowPos();
        const size = zgui.getWindowSize();
        try std.testing.expect(position[0] >= 0 and position[1] >= 0);
        try std.testing.expect(position[0] + size[0] <= 560 and position[1] + size[1] <= 480);
        zgui.end();
        zgui.render();
    }
    var center: [2]f32 = undefined;
    for (0..5) |frame| {
        if (frame == 2) zgui.io.addMousePositionEvent(center[0], center[1]);
        if (frame == 3) zgui.io.addMouseButtonEvent(.left, true);
        if (frame == 4) zgui.io.addMouseButtonEvent(.left, false);
        zgui.newFrame();
        zgui.setNextWindowPos(.{ .x = 20, .y = 20 });
        zgui.setNextWindowSize(.{ .w = 500, .h = 240 });
        _ = zgui.begin("Quarry control", .{ .flags = .{ .no_title_bar = true, .no_saved_settings = true } });
        game.drawQuarryModeButton(game.world.?.quarryRecord(1).?);
        const minimum = zgui.getItemRectMin();
        const maximum = zgui.getItemRectMax();
        center = .{ (minimum[0] + maximum[0]) / 2, (minimum[1] + maximum[1]) / 2 };
        zgui.end();
        zgui.render();
    }
    try std.testing.expect(game.quarry_mode_pending != null);
    // Closing before receipt leaves the request owned and cannot reopen its modal.
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .escape, .mods = .{} }));
    game.dirty_chunk_ids.clearRetainingCapacity();
    game.miniature_dirty_chunks.clearRetainingCapacity();
    for (0..5000) |_| {
        game.updateExtractionTool();
        _ = game.receiveChunks();
        if (game.quarry_mode_pending == null and game.world.?.extraction_sources.get(id).?.revision > zone_revision) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(null, game.quarry_mode_pending);
    try std.testing.expect(!game.work_management_open and !game.world.?.quarryRecord(1).?.enabled);
    try std.testing.expectEqual(physical_revision, game.world.?.getChunk(coords).?.validation_revision);
    try std.testing.expectEqual(@as(u32, 0), game.dirty_chunk_ids.count());
    try std.testing.expectEqual(@as(u32, 0), game.miniature_dirty_chunks.count());
    try std.testing.expect(handleUIKeyPress(game, .{ .key = .x, .mods = .{ .shift = true } }));
    game.submitQuarryMode(1, true);
    try std.testing.expect(game.quarry_mode_pending != null);
    for (0..5000) |_| {
        game.updateExtractionTool();
        _ = game.receiveChunks();
        if (game.quarry_mode_pending == null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(game.world.?.quarryRecord(1).?.enabled);
    game.world.?.forgetExtractionClaims(id);
    var nearby: std.ArrayList(extraction_stream.Record) = .empty;
    defer nearby.deinit(a);
    try game.nearbyQuarries(&nearby);
    try std.testing.expectEqual(@as(usize, 0), nearby.items.len);
    game.submitQuarryMode(1, false);
    try std.testing.expectEqual(null, game.quarry_mode_pending);
}

test "quarry mode nearby management deduplicates current records without a full claim rescan per quarry" {
    const a = std.testing.allocator;
    var fixture: StreamingTest = .{};
    fixture.init();
    defer fixture.deinit();
    const game = &fixture.game;
    const world = &game.world.?;
    const cell = StreamingTest.toolTarget();
    const origin = game.layout().origin_chunk;
    const first = game.layout().encodeChunkCoords(origin);
    const second = game.layout().encodeChunkCoords(origin + ChunkCoords{ 1, 0, 0 });
    const distant = game.layout().encodeChunkCoords(origin + ChunkCoords{ 3, 0, 0 });
    const across: extraction_stream.Record = .{ .id = 9, .bounds = .{ .min = .{ cell[0] + 31, cell[1], cell[2] }, .size = .{ 2, 1, 1 } } };
    const left: extraction_stream.Record = .{ .id = 2, .bounds = .{ .min = .{ cell[0] + 5, cell[1], cell[2] }, .size = .{ 1, 1, 1 } } };
    const middle: extraction_stream.Record = .{ .id = 7, .bounds = .{ .min = .{ cell[0] + 10, cell[1], cell[2] }, .size = .{ 1, 1, 1 } } };
    const far: extraction_stream.Record = .{ .id = 20, .bounds = .{ .min = .{ cell[0] + 100, cell[1], cell[2] }, .size = .{ 1, 1, 1 } } };
    try world.installExtractionClaims(first, &.{ across, left, middle });
    try world.installExtractionClaims(second, &.{across});
    try world.installExtractionClaims(distant, &.{far});
    var stopped = across;
    stopped.enabled = false;
    stopped.mode_revision = 4;
    world.acceptQuarryRecord(stopped);
    fixture.camera.updatePosition(.{ 16, 3.5, 0.5 });
    var scans: usize = 0;
    world.quarry_record_scan_counter = &scans;
    var records: std.ArrayList(extraction_stream.Record) = .empty;
    defer records.deinit(a);
    for (0..3) |_| {
        records.clearRetainingCapacity();
        try game.nearbyQuarries(&records);
        try std.testing.expectEqual(@as(usize, 3), records.items.len);
        try std.testing.expectEqual(@as(u64, 2), records.items[0].id);
        try std.testing.expectEqual(@as(u64, 7), records.items[1].id);
        try std.testing.expectEqualDeep(stopped, records.items[2]);
    }
    try std.testing.expectEqual(@as(usize, 0), scans);
}

test "regional quarry ordinary Game designation and warehouse client observe automatic phases and real stock handover" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const service = try WorldDataService.create(io, a, &layout, .flat);
    defer service.destroy();
    service.setClockPaused(true);
    const setup = try service.createClient();
    const source: [3]u32 = .{ 10, 10, 47 };
    const pallet: [3]u32 = .{ 25, 10, 49 };
    // Only the physical base is fixture setup. Registration, designation,
    // matching, streaming and stock changes use the ordinary game/client path.
    for ([_]struct { cell: [3]u32, material: voxel_chunk_module.BlockType }{
        .{ .cell = .{ 25, 10, 48 }, .material = .dirt },
        .{ .cell = pallet, .material = .pallet },
        .{ .cell = .{ 16, 15, 48 }, .material = .dirt },
        .{ .cell = .{ 16, 15, 49 }, .material = .basket },
    }) |put| try std.testing.expectEqual(world_module.OperationStatus.success, (try StreamingTest.serviceOperation(setup, .{ .block = put.cell, .action = .{ .put = put.material } })).status);
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    game.control_mode = .player;
    game.world_client = try service.createClient();
    const camera_position: Position = .{ -38.5, -53.5, -13.5 };
    fixture.camera.updatePosition(camera_position);
    game.world_client.?.publishCheckpoint(.{ .id = game.player_id, .feet = .{ -38.5, -53.5, -15 }, .yaw = 0, .pitch = 0 });
    const coords: ChunkCoords = .{ 0, 0, 1 };
    const key = layout.encodeChunkCoords(coords);
    var token = game.world_client.?.requestChunks(.{ 0, 0 }, 1, 2);
    try fixture.subscribe(coords, token, .blocks);
    const Wait = struct {
        fn pump(game_: *Game) void {
            _ = game_.receiveChunks();
            game_.receiveWarehouseResults();
            game_.flushWarehouseSubscriptions();
            game_.flushRegionalJobResyncs();
            game_.updateExtractionTool();
        }
        fn phase(game_: *Game, expected: world_data_service.regional_job_stream.Status) !void {
            for (0..5000) |_| {
                pump(game_);
                var jobs = game_.regional_jobs.jobs.valueIterator();
                if (jobs.next()) |job| if (job.record.status == expected) return;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
            return error.TestGameQuarryPhaseTimeout;
        }
    };
    for (0..5000) |_| {
        Wait.pump(game);
        if (game.world.?.physicalBlock(pallet) == .pallet) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    const geometry = try warehouse_layout.Geometry.fromMinimum(layout.size_in_blocks, pallet, .{ 1, 1 });
    game.warehouse_tool.dialog = .{ .creation = .{ .aim_cell = pallet, .geometry = geometry } };
    game.warehouse_tool.selected_material = .crushed_stone;
    game.confirmWarehouseCreation();
    try std.testing.expect(game.warehouse_tool.pending_dialog != null);
    for (0..5000) |_| {
        Wait.pump(game);
        if (game.warehouse_tool.pending_dialog == null) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(null, game.warehouse_tool.pending_dialog);
    try std.testing.expectEqual(null, game.warehouse_tool.dialog);
    // The same draft transitions and submit action as the quarry confirmation button.
    const draft = &game.extraction_draft;
    draft.enter(.quarry);
    draft.updateAnchor(source);
    draft.confirmClick(layout.size_in_blocks);
    draft.confirmClick(layout.size_in_blocks);
    draft.confirmClick(layout.size_in_blocks);
    try std.testing.expect(draft.openConfirmation(layout.size_in_blocks));
    game.submitExtractionZone();
    try std.testing.expect(game.extraction_pending != null);
    for (0..5000) |_| {
        Wait.pump(game);
        if (game.extraction_pending == null and game.world.?.quarryRecord(1) != null) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(null, game.extraction_pending);
    try std.testing.expect(game.world.?.quarryRecord(1) != null);
    service.setClockPaused(false);
    try service.advanceTo(.{ .milliseconds = 60_000 });
    try Wait.phase(game, .extracting);
    var jobs = game.regional_jobs.jobs.valueIterator();
    const initial = jobs.next().?.*;
    try std.testing.expectEqual(.accepted_change, initial.first_seen);
    try std.testing.expectEqual(source, initial.record.work.quarry.source_cell);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.stone, initial.record.work.quarry.source_material);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.crushed_stone, initial.record.material);
    try std.testing.expectEqual(@as(u16, 1), initial.record.cargo);
    try std.testing.expectEqual(voxel_chunk_module.BlockType.none, game.world.?.physicalBlock(source).?);
    game.buildCargoRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), game.cargo_render_instances.items.len);
    // Superseding the view invalidates its old job membership immediately. An
    // old-token package arriving later must not recreate it in Game.applyPackage.
    token = game.world_client.?.requestChunksInMode(.{ 0, 0 }, 1, 2, .surface);
    try fixture.subscribe(coords, token, .surface);
    try std.testing.expectEqual(@as(u32, 0), game.regional_jobs.jobs.count());
    var stale: world_data_service.ResponsePackage = .{ .world_session = service.world_session };
    defer stale.deinit(a);
    try stale.regional_jobs.append(a, .{ .region = key, .subscription_id = token - 1, .epoch = 99, .revision = 99, .data = .{ .baseline = try a.dupe(world_data_service.regional_job_stream.Record, &.{initial.record}) } });
    try std.testing.expect(game.applyPackage(&stale));
    try std.testing.expectEqual(@as(u32, 0), game.regional_jobs.jobs.count());
    try Wait.phase(game, .extracting);
    try std.testing.expectEqual(.baseline, game.regional_jobs.jobs.get(initial.record.identity).?.first_seen);
    game.buildCargoRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), game.cargo_render_instances.items.len);
    try service.advanceTo(.{ .milliseconds = initial.record.work.quarry.extraction_due_ms });
    try Wait.phase(game, .hauling);
    // A freshly hauled cube uses the produced material, not its stone source.
    try CargoGameTest.expectOnlyAt(game, .crushed_stone, CargoGameTest.center(source));
    const haul = initial.record.work.quarry;
    const halfway = haul.extraction_due_ms + (haul.arrival_due_ms - haul.extraction_due_ms) / 2;
    try service.advanceTo(.{ .milliseconds = halfway });
    try RegionalConstructionGameTest.time(game, halfway);
    const from = CargoGameTest.center(source);
    const to = CargoGameTest.center(haul.endpoint);
    var middle: [3]f64 = undefined;
    inline for (0..3) |axis| middle[axis] = (from[axis] + to[axis]) / 2;
    try CargoGameTest.expectOnlyAt(game, .crushed_stone, middle);
    try service.advanceTo(.{ .milliseconds = initial.record.work.quarry.arrival_due_ms });
    for (0..5000) |_| {
        Wait.pump(game);
        const record = game.world.?.warehouses.record(initial.record.work.quarry.destination);
        if (game.regional_jobs.jobs.count() == 0 and record != null and record.?.stock == 1) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(@as(u32, 0), game.regional_jobs.jobs.count());
    const destination = game.world.?.warehouses.record(initial.record.work.quarry.destination).?;
    try std.testing.expectEqual(@as(u16, 1), destination.stock);
    try std.testing.expectEqual(@as(u16, 0), destination.incoming);
    try std.testing.expectEqual(.completed, game.regional_jobs.departureAt(game.regional_jobs.departure_count - 1).reason);
    try std.testing.expect(game.regional_jobs.time_reference.?.time.milliseconds >= initial.record.work.quarry.arrival_due_ms);
    game.buildCargoRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), game.cargo_render_instances.items.len);
}

const RegionalConstructionGameTest = struct {
    const stream = @import("regional_job_stream.zig");
    const WarehouseRecord = @import("warehouse_state.zig").Record;
    const source_cell: [3]u32 = .{ 90, 10, 49 };
    const origin: [3]u32 = .{ 10, 10, 49 };
    const target: [3]u32 = .{ 11, 10, 49 };
    const source_coords: ChunkCoords = .{ 2, 0, 1 };
    const target_coords: ChunkCoords = .{ 0, 0, 1 };

    fn pump(game: *Game) void {
        _ = game.receiveChunks();
        game.receiveWarehouseResults();
        game.flushWarehouseSubscriptions();
        game.flushConstructionRequests();
        game.flushRegionalJobResyncs();
    }

    fn view(layout: *const WorldLayout, cell: [3]u32) Position {
        var result: Position = undefined;
        inline for (0..3) |axis| result[axis] = @as(f64, @floatFromInt(cell[axis])) - @as(f64, @floatFromInt(layout.origin_chunk[axis] * consts.CHUNK_SIZE)) + 0.5;
        return result;
    }

    fn warehouseCommand(client: *world_data_service.Client, action: warehouse_commands.Action) !warehouse_commands.Result {
        const point = view(client.service.layout, source_cell);
        const payload: warehouse_commands.Payload = .{ .actor = .{ .viewpoint = .{ point[0], point[1], point[2] } }, .action = action };
        const submission = try client.trySubmitWarehouse(payload);
        for (0..5000) |_| {
            const retry = try client.tryWarehouseCommand(submission.command, payload);
            if (retry.outcome) |outcome| {
                try std.testing.expectEqual(.success, outcome.warehouse.status);
                _ = client.acknowledgeExternalCommand(submission.command);
                return outcome.warehouse;
            }
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestGameConstructionWarehouseTimeout;
    }

    fn seed(client: *world_data_service.Client) !struct { source: WarehouseRecord, site: u64 } {
        for ([_]struct { cell: [3]u32, material: voxel_chunk_module.BlockType }{
            .{ .cell = .{ source_cell[0], source_cell[1], source_cell[2] - 1 }, .material = .dirt },
            .{ .cell = source_cell, .material = .pallet },
            .{ .cell = .{ 90, 15, 48 }, .material = .dirt },
            .{ .cell = .{ 90, 15, 49 }, .material = .basket },
        }) |put| try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(client, .{ .block = put.cell, .action = .{ .put = put.material } })).status);
        const source = (try warehouseCommand(client, .{ .register = .{ .aim_cell = source_cell, .material = .planks } })).warehouse.?;
        _ = try warehouseCommand(client, .{ .transfer = .{ .identity = source.identity, .aim_cell = source_cell, .material = .planks, .direction = .put } });
        for (0..3) |y| for (0..5) |x| try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(client, .{
            .block = .{ origin[0] - 1 + @as(u32, @intCast(x)), origin[1] - 1 + @as(u32, @intCast(y)), origin[2] - 1 },
            .action = .{ .put = .limestone },
        })).status);
        client.publishCheckpoint(.{ .id = 1, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
        // Only one plank is paid. Its planned neighbor keeps the completed
        // design supported after floor removal but supplies no physical support
        // to the actual job. The partial site retains its fulfillment bits.
        const compiled = try blueprint.compile(std.testing.allocator, .{ .size = .{ 3, 1, 1 }, .cells = &.{ .rebar, .planks, .planks } }, .{ .horizontal_limit = blueprint.horizontalLimit(client.service.layout) });
        try std.testing.expect(compiled == .valid);
        var candidate = compiled.valid;
        const request = client.trySaveBlueprint(1, "Observed automatic builder", &candidate) catch |err| {
            candidate.deinit(std.testing.allocator);
            return err;
        };
        const saved = try waitBlueprintForTest(client, request);
        try std.testing.expectEqual(.success, saved.status);
        const applied = try waitBlueprintForTest(client, try client.tryApplyBlueprint(1, saved.definition_id.?, origin, 0));
        try std.testing.expectEqual(.success, applied.status);
        return .{ .source = source, .site = applied.instance_id.? };
    }

    fn ready(game: *Game, coords: ChunkCoords) !void {
        const key = game.layout().encodeChunkCoords(coords);
        for (0..5000) |_| {
            pump(game);
            if (game.regional_jobs.regions.get(key)) |region| if (region.revision != null and game.world.?.hasChunk(coords)) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestGameConstructionBaselineTimeout;
    }

    fn job(game: *Game, identity: stream.Identity, references: usize) !stream.Record {
        for (0..5000) |_| {
            pump(game);
            if (game.regional_jobs.jobs.get(identity)) |entry| if (entry.references == references) return entry.record;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestGameConstructionJobTimeout;
    }

    fn time(game: *Game, milliseconds: u64) !void {
        for (0..5000) |_| {
            pump(game);
            if (game.regional_jobs.time_reference) |reference| if (reference.time.milliseconds >= milliseconds) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestGameConstructionTimeTimeout;
    }

    fn stock(game: *Game, identity: warehouse_commands.Identity, quantity: u16, refund: u16) !WarehouseRecord {
        for (0..5000) |_| {
            pump(game);
            if (game.world.?.warehouses.record(identity)) |record| if (record.stock == quantity and record.refund_slots == refund) return record;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestGameConstructionStockTimeout;
    }

    fn departure(game: *Game, identity: stream.Identity) !@import("regional_job_client.zig").Departure {
        for (0..5000) |_| {
            pump(game);
            if (game.regional_jobs.jobs.count() == 0 and game.regional_jobs.departure_count != 0) {
                const result = game.regional_jobs.departureAt(game.regional_jobs.departure_count - 1).*;
                try std.testing.expectEqual(identity, result.identity);
                return result;
            }
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestGameConstructionTerminalTimeout;
    }

    fn physical(game: *Game, expected: voxel_chunk_module.BlockType, site: u64, fulfilled: bool) !void {
        for (0..5000) |_| {
            pump(game);
            if (game.world.?.physicalBlock(target) == expected) if (game.world.?.blueprints.instances.get(site)) |instance| if (instance.isFulfilled(1) == fulfilled) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        return error.TestGameConstructionPhysicalTimeout;
    }
};

test "regional construction ordinary Game observes automatic endpoints overlap mounting reopen and committed success" {
    const T = RegionalConstructionGameTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var uuid: [16]u8 = undefined;
    std.c.arc4random_buf(&uuid, uuid.len);
    const path = try std.fmt.allocPrintSentinel(a, "/private/tmp/regional-construction-game-{x}", .{uuid}, 0);
    defer a.free(path);
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};
    const descriptor = try persistence_format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = persistence_format.generator_id, .seed = 0, .settings = &persistence_format.flat_settings });
    defer a.free(descriptor);
    const global = persistence_format.encodeGlobal(.{});
    var store = try persistence_storage.Store.create(a, path, .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = &.{}, .player_count = 0 }, .{});
    var store_open = true;
    defer if (store_open) store.deinit();
    var initial: T.stream.Record = undefined;
    {
        const service = try WorldDataService.createPersistent(io, a, &layout, .flat, &store, .{});
        defer service.destroy();
        service.setClockPaused(true);
        const seeded = try T.seed(try service.createClient());
        var fixture: StreamingTest = .{};
        fixture.initWithLayout(&layout);
        defer fixture.deinit();
        const game = &fixture.game;
        game.world_client = try service.createClient();
        game.requestChunkMode(T.source_coords, .blocks);
        try T.ready(game, T.source_coords);
        _ = try T.stock(game, seeded.source.identity, 1, 0);
        try std.testing.expectEqual(@as(u32, 0), game.regional_jobs.jobs.count());
        service.setClockPaused(false);
        try service.advanceTo(.{ .milliseconds = 60_000 });
        initial = try T.job(game, .{ .world_session = service.world_session, .id = 1 }, 1);
        try std.testing.expectEqual(.accepted_change, game.regional_jobs.jobs.get(initial.identity).?.first_seen);
        try std.testing.expectEqual(.accepted, initial.status);
        try std.testing.expectEqual(.traveling, initial.phaseAt(initial.work.construction.dispatch_ms));
        try std.testing.expectEqual(voxel_chunk_module.BlockType.planks, initial.material);
        try std.testing.expectEqual(@as(u16, 1), initial.quantity);
        try std.testing.expectEqual(@as(u16, 1), initial.cargo);
        const work = initial.work.construction;
        try std.testing.expectEqual(seeded.source.identity, work.source);
        try std.testing.expectEqual(warehouse_commands.Identity{ .world_session = service.world_session, .kind = .construction, .id = seeded.site, .lifetime = seeded.site }, work.site);
        try std.testing.expectEqual(@as(u32, 1), work.target_index);
        try std.testing.expectEqual([3]u32{ 91, 10, 49 }, work.pickup);
        try std.testing.expectEqual(T.target, work.target);
        try std.testing.expectEqual(work.arrival_ms + 3000, work.finish_ms);
        try std.testing.expectEqual(@as(?u64, null), work.resolved_ms);
        try std.testing.expectEqual(@as(u64, 1), service.constructionSchedulingStats().starts);
        try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(work.pickup));
        const carrying = try T.stock(game, work.source, 0, 1);
        try std.testing.expectEqual(@as(u32, 1), carrying.obligations);
        // Each endpoint independently discovers the same accepted delivery.
        // Loading both keeps one shared job, with two regional references.
        game.requestChunkMode(T.target_coords, .blocks);
        try std.testing.expectEqualDeep(initial, try T.job(game, initial.identity, 2));
        try std.testing.expectEqual(@as(u32, 1), game.regional_jobs.jobs.count());
        try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(work.pickup));
        try T.physical(game, .none, seeded.site, false);
        const middle_coords: ChunkCoords = .{ 3, 0, 1 };
        const halfway = work.dispatch_ms + (work.arrival_ms - work.dispatch_ms) / 2;
        try service.advanceTo(.{ .milliseconds = halfway });
        try T.time(game, halfway);
        // Pickup 91 to target 11 crosses X=128 on the 48m shortest route.
        const middle: [3]f64 = .{ 115.5, 10.5, 49.5 };
        try CargoGameTest.expectOnlyAt(game, .planks, middle);
        var late: StreamingTest = .{};
        late.initWithLayout(&layout);
        defer late.deinit();
        late.game.control_mode = .spectator;
        late.game.world_client = try service.createClient();
        late.game.requestChunkMode(middle_coords, .surface);
        try std.testing.expectEqualDeep(initial, try T.job(&late.game, initial.identity, 1));
        try std.testing.expectEqual(.baseline, late.game.regional_jobs.jobs.get(initial.identity).?.first_seen);
        try std.testing.expectEqual(@as(u32, 1), late.game.chunk_subscriptions.count());
        try std.testing.expect(!late.game.chunk_subscriptions.contains(layout.encodeChunkCoords(T.source_coords)));
        try std.testing.expect(!late.game.chunk_subscriptions.contains(layout.encodeChunkCoords(T.target_coords)));
        try CargoGameTest.expectOnlyAt(&late.game, .planks, middle);
        try service.advanceTo(.{ .milliseconds = work.arrival_ms - 1 });
        try T.time(game, work.arrival_ms - 1);
        try CargoGameTest.expectOnlyAt(game, .planks, .{ 139.5 - 48.0 / @as(f64, @floatFromInt(work.arrival_ms - work.dispatch_ms)), 10.5, 49.5 });
        try T.physical(game, .none, seeded.site, false);
        try service.advanceTo(.{ .milliseconds = work.arrival_ms });
        try T.time(game, work.arrival_ms);
        try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(work.target));
        try T.physical(game, .none, seeded.site, false);
        try service.advanceTo(.{ .milliseconds = work.arrival_ms + 1500 });
        try T.time(game, work.arrival_ms + 1500);
        try std.testing.expectEqualDeep(initial, game.regional_jobs.jobs.get(initial.identity).?.record);
        try std.testing.expectEqual(.mounting, initial.phaseAt(game.regional_jobs.time_reference.?.time.milliseconds));
        try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(work.target));
        try T.physical(game, .none, seeded.site, false);
        fixture.camera.updatePosition(T.view(&layout, T.target));
        game.render_radius = 0;
        game.updateChunksAroundCamera(false);
        try std.testing.expectEqualDeep(initial, try T.job(game, initial.identity, 1));
        try std.testing.expectEqual(@as(usize, 0), game.regional_jobs.departure_count);
        try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(work.target));
        const intent = service.requestSave(true);
        var saved = false;
        for (0..5000) |_| {
            const status = service.persistenceStatus();
            if (status.intent_id == intent and !status.active and (status.phase == .complete or status.phase == .failed)) {
                try std.testing.expectEqual(.complete, status.phase);
                saved = true;
                break;
            }
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expect(saved);
    }
    store.deinit();
    store_open = false;
    store = try persistence_storage.Store.open(a, path, .{});
    store_open = true;
    const service = try WorldDataService.createPersistent(io, a, &layout, .flat, &store, .{});
    defer service.destroy();
    var joined: StreamingTest = .{};
    joined.initWithLayout(&layout);
    defer joined.deinit();
    const game = &joined.game;
    game.world_client = try service.createClient();
    game.requestChunkMode(T.target_coords, .blocks);
    const restored = try T.job(game, .{ .world_session = service.world_session, .id = initial.identity.id }, 1);
    try std.testing.expectEqual(.baseline, game.regional_jobs.jobs.get(restored.identity).?.first_seen);
    try std.testing.expect(initial.identity.world_session != restored.identity.world_session);
    try std.testing.expectEqual(initial.work.construction.dispatch_ms, restored.work.construction.dispatch_ms);
    try std.testing.expectEqual(initial.work.construction.arrival_ms, restored.work.construction.arrival_ms);
    try std.testing.expectEqual(initial.work.construction.finish_ms, restored.work.construction.finish_ms);
    try std.testing.expectEqual(initial.work.construction.site.lifetime, restored.work.construction.site.lifetime);
    try std.testing.expectEqual(initial.work.construction.source.lifetime, restored.work.construction.source.lifetime);
    try std.testing.expectEqual(.mounting, restored.phaseAt(game.regional_jobs.time_reference.?.time.milliseconds));
    try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(restored.work.construction.target));
    try T.physical(game, .none, restored.work.construction.site.id, false);
    try service.advanceTo(.{ .milliseconds = restored.work.construction.finish_ms - 1 });
    try T.time(game, restored.work.construction.finish_ms - 1);
    try T.physical(game, .none, restored.work.construction.site.id, false);
    try std.testing.expectEqual(@as(u32, 1), game.regional_jobs.jobs.count());
    try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(restored.work.construction.target));
    try service.advanceTo(.{ .milliseconds = restored.work.construction.finish_ms });
    const terminal = try T.departure(game, restored.identity);
    try std.testing.expectEqual(.completed, terminal.reason);
    try std.testing.expectEqual(.completed, terminal.record.status);
    try std.testing.expectEqual(@as(u16, 0), terminal.record.cargo);
    try std.testing.expect(terminal.record.work.construction.resolved_ms.? >= restored.work.construction.finish_ms);
    try std.testing.expectEqual(null, terminal.record.work.construction.refund);
    game.buildCargoRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), game.cargo_render_instances.items.len);
    try T.physical(game, .planks, restored.work.construction.site.id, true);
    game.requestChunkMode(T.source_coords, .blocks);
    const finished = try T.stock(game, restored.work.construction.source, 0, 0);
    try std.testing.expectEqual(@as(u32, 0), finished.obligations);
}

test "regional construction Game distinguishes leaving interest from support cancellation and exact source refund" {
    const T = RegionalConstructionGameTest;
    const a = std.testing.allocator;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const service = try WorldDataService.create(std.testing.io, a, &layout, .flat);
    defer service.destroy();
    service.setClockPaused(true);
    const editor = try service.createClient();
    const seeded = try T.seed(editor);
    var source: StreamingTest = .{};
    source.initWithLayout(&layout);
    defer source.deinit();
    var target_view: StreamingTest = .{};
    target_view.initWithLayout(&layout);
    defer target_view.deinit();
    const game = &source.game;
    const leaving = &target_view.game;
    game.world_client = try service.createClient();
    leaving.world_client = try service.createClient();
    game.requestChunkMode(T.source_coords, .blocks);
    leaving.requestChunkMode(T.target_coords, .blocks);
    try T.ready(game, T.source_coords);
    try T.ready(leaving, T.target_coords);
    service.setClockPaused(false);
    try service.advanceTo(.{ .milliseconds = 60_000 });
    const accepted = try T.job(game, .{ .world_session = service.world_session, .id = 1 }, 1);
    try std.testing.expectEqualDeep(accepted, try T.job(leaving, accepted.identity, 1));
    try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(accepted.work.construction.pickup));
    try CargoGameTest.expectOnlyAt(leaving, .planks, CargoGameTest.center(accepted.work.construction.pickup));
    try T.physical(leaving, .none, seeded.site, false);
    _ = try T.warehouseCommand(editor, .{ .configure = .{ .identity = seeded.source.identity, .active_columns = 0 } });
    _ = try T.warehouseCommand(editor, .{ .stop = seeded.source.identity });
    const carrying = try T.stock(game, seeded.source.identity, 0, 1);
    try std.testing.expectEqual(@as(u32, 1), carrying.obligations);
    leaving.regional_jobs.clearDepartures();
    target_view.camera.updatePosition(T.view(&layout, .{ 90, 90, 100 }));
    leaving.render_radius = 0;
    leaving.updateChunksAroundCamera(false);
    const left = try T.departure(leaving, accepted.identity);
    try std.testing.expectEqual(.left_interest, left.reason);
    try std.testing.expectEqual(.accepted, left.record.status);
    leaving.buildCargoRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), leaving.cargo_render_instances.items.len);
    try std.testing.expectEqualDeep(accepted, try T.job(game, accepted.identity, 1));
    _ = try T.stock(game, seeded.source.identity, 0, 1);
    // The final physical support can be removed while the paid target is air.
    try std.testing.expectEqual(.success, (try StreamingTest.serviceOperation(editor, .{ .block = .{ T.target[0], T.target[1], T.target[2] - 1 }, .action = .remove })).status);
    try service.advanceTo(.{ .milliseconds = accepted.work.construction.finish_ms - 1 });
    try T.time(game, accepted.work.construction.finish_ms - 1);
    try CargoGameTest.expectOnlyAt(game, .planks, CargoGameTest.center(accepted.work.construction.target));
    try service.advanceTo(.{ .milliseconds = accepted.work.construction.finish_ms });
    const cancelled = try T.departure(game, accepted.identity);
    try std.testing.expectEqual(.cancelled, cancelled.reason);
    try std.testing.expectEqual(.cancelled, cancelled.record.status);
    try std.testing.expectEqual(.returned_to_source, cancelled.record.work.construction.refund.?);
    try std.testing.expectEqual(@as(u16, 0), cancelled.record.cargo);
    try std.testing.expect(cancelled.record.work.construction.resolved_ms.? >= accepted.work.construction.finish_ms);
    game.buildCargoRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), game.cargo_render_instances.items.len);
    const refunded = try T.stock(game, seeded.source.identity, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), refunded.obligations);
    try std.testing.expectEqual(@as(u8, 0), refunded.active);
    try std.testing.expect(!refunded.enabled);
    T.pump(leaving);
    try std.testing.expectEqual(@as(u32, 0), leaving.regional_jobs.jobs.count());
    try std.testing.expectEqual(@as(usize, 1), leaving.regional_jobs.departure_count);
    try std.testing.expectEqual(.left_interest, leaving.regional_jobs.departureAt(0).reason);
    leaving.requestChunkMode(T.target_coords, .blocks);
    try T.ready(leaving, T.target_coords);
    try T.physical(leaving, .none, seeded.site, false);
    try std.testing.expectEqual(@as(u32, 0), leaving.regional_jobs.jobs.count());
    leaving.buildCargoRenderInstances();
    try std.testing.expectEqual(@as(usize, 0), leaving.cargo_render_instances.items.len);
}

const CargoGameTest = struct {
    const stream = world_data_service.regional_job_stream;

    fn center(cell: [3]u32) [3]f64 {
        var result: [3]f64 = undefined;
        inline for (0..3) |axis| result[axis] = @as(f64, @floatFromInt(cell[axis])) + 0.5;
        return result;
    }

    fn aimAt(game: *Game, storage: [3]f64) void {
        const camera = game.engine.active_scene.?.camera;
        var viewpoint: Position = undefined;
        inline for (0..3) |axis| viewpoint[axis] = storage[axis] - @as(f64, @floatFromInt(game.layout().origin_chunk[axis] * consts.CHUNK_SIZE));
        viewpoint[1] -= 8;
        camera.updatePosition(viewpoint);
        camera.updateView(zmath.identity());
    }

    /// Observe the actual culled draw list with the expected cube eight metres
    /// ahead of the active camera. Expected positions stay in storage metres;
    /// the assertion independently removes the camera's storage-chunk origin.
    fn expectOnlyAt(game: *Game, material: voxel_chunk_module.BlockType, storage: [3]f64) !void {
        aimAt(game, storage);
        const camera = game.engine.active_scene.?.camera;
        game.buildCargoRenderInstances();
        try std.testing.expectEqual(@as(usize, 1), game.cargo_render_instances.items.len);
        const instance = game.cargo_render_instances.items[0];
        try std.testing.expectEqual(@as(u32, @backingInt(material)), instance.material);
        inline for (0..3) |axis| {
            var relative = storage[axis] - @as(f64, @floatFromInt(camera.chunk[axis] * consts.CHUNK_SIZE));
            if (axis == 0 and WorldLayout.wrap_x) {
                const width: f64 = @floatFromInt(game.layout().size_in_blocks[0]);
                relative -= @floor((relative + width / 2) / width) * width;
            }
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(relative)), instance.center[axis], 0.0001);
        }
    }

    fn construction() stream.Record {
        return .{
            .identity = .{ .world_session = 71, .id = 1 },
            .material = .planks,
            .quantity = 1,
            .cargo = 1,
            .status = .accepted,
            .work = .{ .construction = .{
                .source = .{ .world_session = 71, .kind = .warehouse, .id = 2, .lifetime = 2 },
                .site = .{ .world_session = 71, .kind = .construction, .id = 3, .lifetime = 3 },
                .target_index = 1,
                .pickup = .{ 91, 10, 49 },
                .target = .{ 11, 10, 49 },
                .dispatch_ms = 1_000,
                .arrival_ms = 25_000,
                .finish_ms = 28_000,
            } },
        };
    }

    fn baseline(fixture: *StreamingTest, record: stream.Record, reference: stream.TimeReference) !void {
        const game = &fixture.game;
        const coords: ChunkCoords = .{ 3, 0, 1 };
        const key = game.layout().encodeChunkCoords(coords);
        try fixture.subscribe(coords, 1, .surface);
        var package: world_data_service.ResponsePackage = .{ .world_session = record.identity.world_session, .regional_time = reference };
        defer package.deinit(game.allocator);
        try package.regional_jobs.append(game.allocator, .{
            .region = key,
            .subscription_id = 1,
            .epoch = 1,
            .revision = 1,
            .page_revision = 1,
            .cursor = .{ .epoch = 1, .sequence = 1, .revision = 1, .sweep_revision = 1, .sweep_id = 1, .next_page = 1, .end_page = 1 },
            .data = .{ .baseline = try game.allocator.dupe(stream.Record, &.{record}) },
        });
        try std.testing.expect(game.applyPackage(&package));
    }

    fn timePackage(game: *Game, reference: stream.TimeReference) !void {
        var package: world_data_service.ResponsePackage = .{ .world_session = game.regional_jobs.world_session, .regional_time = reference };
        defer package.deinit(game.allocator);
        try std.testing.expect(game.applyPackage(&package));
    }
};

test "cargo render Game time-only projection respects slowdown pause and late construction or warehouse handovers in both control modes" {
    const T = CargoGameTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    for ([_]@FieldType(Game, "control_mode"){ .player, .spectator }) |mode| {
        var fixture: StreamingTest = .{};
        fixture.initWithLayout(&layout);
        defer fixture.deinit();
        const game = &fixture.game;
        game.control_mode = mode;
        fixture.engine.real_time = 10;
        const accepted = T.construction();
        game.setOverlay(.menu);
        try T.baseline(&fixture, accepted, .{ .time = .{ .milliseconds = 12_000 }, .paused = true, .serial = 1, .rate_per_mille = 500 });
        try std.testing.expectEqual(.baseline, game.regional_jobs.jobs.get(accepted.identity).?.first_seen);
        try T.expectOnlyAt(game, .planks, .{ 113.5, 10.5, 49.5 });
        fixture.engine.real_time += 20;
        try T.expectOnlyAt(game, .planks, .{ 113.5, 10.5, 49.5 });
        game.setOverlay(.none);
        try T.expectOnlyAt(game, .planks, .{ 113.5, 10.5, 49.5 });
        try T.timePackage(game, .{ .time = .{ .milliseconds = 13_000 }, .paused = false, .serial = 2, .rate_per_mille = 500 });
        try T.expectOnlyAt(game, .planks, .{ 115.5, 10.5, 49.5 });
        fixture.engine.real_time += 0.4;
        try T.expectOnlyAt(game, .planks, .{ 115.9, 10.5, 49.5 });
        // A quick menu round trip receives no newer authority sample. Keep
        // the extrapolated position and resume from its prior running age.
        game.setOverlay(.menu);
        fixture.engine.real_time += 0.05;
        try T.expectOnlyAt(game, .planks, .{ 115.9, 10.5, 49.5 });
        game.setOverlay(.none);
        try T.expectOnlyAt(game, .planks, .{ 115.9, 10.5, 49.5 });
        fixture.engine.real_time += 0.05;
        try T.expectOnlyAt(game, .planks, .{ 115.95, 10.5, 49.5 });
        try std.testing.expectEqual(@as(u64, 2), game.regional_jobs.time_reference.?.serial);
        // The production menu callback freezes cargo immediately, before a
        // paused authoritative sample can make its way back to the client.
        game.setOverlay(.menu);
        try std.testing.expect(fixture.engine.paused);
        fixture.engine.real_time += 20;
        try T.expectOnlyAt(game, .planks, .{ 115.95, 10.5, 49.5 });
        // The server paused before the extrapolated presentation reached its
        // frozen time. Its late acknowledgement must not move a paused cube.
        try T.timePackage(game, .{ .time = .{ .milliseconds = 13_100 }, .paused = true, .serial = 3, .rate_per_mille = 500 });
        try T.expectOnlyAt(game, .planks, .{ 115.95, 10.5, 49.5 });
        fixture.engine.real_time += 20;
        try T.expectOnlyAt(game, .planks, .{ 115.95, 10.5, 49.5 });
        game.setOverlay(.none);
        try std.testing.expect(!fixture.engine.paused);
        try T.expectOnlyAt(game, .planks, .{ 115.7, 10.5, 49.5 });
        try T.timePackage(game, .{ .time = .{ .milliseconds = 13_100 }, .paused = false, .serial = 4, .rate_per_mille = 250 });
        fixture.engine.real_time += 0.4;
        try T.expectOnlyAt(game, .planks, .{ 115.9, 10.5, 49.5 });
        game.menu_pauses_game = false;
        game.setOverlay(.menu);
        try std.testing.expect(!fixture.engine.paused);
        fixture.engine.real_time += 0.05;
        try T.expectOnlyAt(game, .planks, .{ 115.925, 10.5, 49.5 });
        game.setOverlay(.none);
        fixture.engine.real_time += 20;
        // Extrapolation stops after the bounded wall-time window; a stale
        // heartbeat cannot turn twenty seconds of UI time into job progress.
        try T.expectOnlyAt(game, .planks, .{ 115.95, 10.5, 49.5 });
        try T.timePackage(game, .{ .time = .{ .milliseconds = 24_900 }, .paused = false, .serial = 5, .rate_per_mille = 1_000 });
        try T.expectOnlyAt(game, .planks, .{ 139.3, 10.5, 49.5 });
        fixture.engine.real_time += 0.2;
        try T.expectOnlyAt(game, .planks, T.center(accepted.work.construction.target));
        // Resuming without a newer sample must also keep cargo that reached
        // its endpoint from jumping back into the final part of its flight.
        game.menu_pauses_game = true;
        game.setOverlay(.menu);
        fixture.engine.real_time += 0.05;
        game.setOverlay(.none);
        try T.expectOnlyAt(game, .planks, T.center(accepted.work.construction.target));
        try std.testing.expectEqual(@as(u64, 5), game.regional_jobs.time_reference.?.serial);
        try game.world.?.insertChunk(RegionalConstructionGameTest.target_coords, WorldChunk.initEmpty());
        for ([_]u64{ 25_000, 26_500, 27_999, 28_000, 33_000 }, 6..) |milliseconds, serial| {
            try T.timePackage(game, .{ .time = .{ .milliseconds = milliseconds }, .paused = false, .serial = @intCast(serial), .rate_per_mille = 0 });
            try T.expectOnlyAt(game, .planks, T.center(accepted.work.construction.target));
            try std.testing.expectEqualDeep(accepted, game.regional_jobs.jobs.get(accepted.identity).?.record);
            try std.testing.expectEqual(voxel_chunk_module.BlockType.none, game.world.?.physicalBlock(accepted.work.construction.target).?);
        }
        try std.testing.expectEqual(.awaiting_authority, accepted.phaseAt(game.regional_jobs.time_reference.?.time.milliseconds));
        try std.testing.expectEqual(@as(usize, 0), game.regional_jobs.departure_count);
    }
    for ([_]@FieldType(Game, "control_mode"){ .player, .spectator }) |mode| {
        var fixture: StreamingTest = .{};
        fixture.initWithLayout(&layout);
        defer fixture.deinit();
        const game = &fixture.game;
        game.control_mode = mode;
        fixture.engine.real_time = 10;
        const accepted: T.stream.Record = .{
            .identity = .{ .world_session = 71, .id = 2 },
            .material = .clay,
            .quantity = 1,
            .cargo = 1,
            .status = .accepted,
            .work = .{ .warehouse_haul = .{
                .source = .{ .world_session = 71, .kind = .warehouse, .id = 2, .lifetime = 2 },
                .destination = .{ .world_session = 71, .kind = .warehouse, .id = 3, .lifetime = 3 },
                .pickup = .{ 91, 10, 49 },
                .dropoff = .{ 11, 10, 49 },
                .dispatch_ms = 1_000,
                .arrival_ms = 5_000,
            } },
        };
        // Normal package/cache installation reaches the actual cube batch in
        // either control mode, including the loading hold and controlled time.
        try T.baseline(&fixture, accepted, .{ .time = .{ .milliseconds = 1_050 }, .paused = false, .serial = 1, .rate_per_mille = 0 });
        try std.testing.expectEqualDeep(accepted, game.regional_jobs.jobs.get(accepted.identity).?.record);
        try T.expectOnlyAt(game, .clay, T.center(accepted.work.warehouse_haul.pickup));
        fixture.engine.real_time += 20;
        try T.expectOnlyAt(game, .clay, T.center(accepted.work.warehouse_haul.pickup));
        try T.timePackage(game, .{ .time = .{ .milliseconds = 3_000 }, .paused = false, .serial = 2, .rate_per_mille = 500 });
        try T.expectOnlyAt(game, .clay, .{ 115.5, 10.5, 49.5 });
        fixture.engine.real_time += 0.38;
        try T.expectOnlyAt(game, .clay, .{ 117.9, 10.5, 49.5 });
        for ([_]u64{ 4_900, 5_000, 9_000 }, 3..) |milliseconds, serial| {
            try T.timePackage(game, .{ .time = .{ .milliseconds = milliseconds }, .paused = false, .serial = @intCast(serial), .rate_per_mille = 0 });
            try T.expectOnlyAt(game, .clay, T.center(accepted.work.warehouse_haul.dropoff));
            try std.testing.expectEqualDeep(accepted, game.regional_jobs.jobs.get(accepted.identity).?.record);
        }
        try std.testing.expectEqual(.awaiting_authority, accepted.phaseAt(9_000));
        try std.testing.expectEqual(@as(usize, 0), game.regional_jobs.departure_count);

        // A replacement regional baseline may contain a still-accepted shared
        // halo handover. Its empty schedule never creates a drawable cube.
        var immediate = accepted;
        immediate.identity.id = 3;
        immediate.work.warehouse_haul.pickup = .{ 97, 10, 49 };
        immediate.work.warehouse_haul.dropoff = immediate.work.warehouse_haul.pickup;
        immediate.work.warehouse_haul.dispatch_ms = 9_000;
        immediate.work.warehouse_haul.arrival_ms = 9_000;
        var package: world_data_service.ResponsePackage = .{ .world_session = 71 };
        defer package.deinit(game.allocator);
        try package.regional_jobs.append(game.allocator, .{
            .region = game.layout().encodeChunkCoords(.{ 3, 0, 1 }),
            .subscription_id = 1,
            .epoch = 2,
            .revision = 1,
            .page_revision = 1,
            .cursor = .{ .epoch = 2, .sequence = 1, .revision = 1, .sweep_revision = 1, .sweep_id = 1, .next_page = 1, .end_page = 1 },
            .data = .{ .baseline = try game.allocator.dupe(T.stream.Record, &.{immediate}) },
        });
        try std.testing.expect(game.applyPackage(&package));
        try std.testing.expectEqualDeep(immediate, game.regional_jobs.jobs.get(immediate.identity).?.record);
        game.buildCargoRenderInstances();
        try std.testing.expectEqual(@as(usize, 0), game.cargo_render_instances.items.len);
    }
}

test "cargo render shows both workbench freight materials moving through a middle region of the wrapped route" {
    const T = CargoGameTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const warehouse: T.stream.ObjectIdentity = .{ .world_session = 71, .kind = .warehouse, .id = 2, .lifetime = 20 };
    const bench: T.stream.ObjectIdentity = .{ .world_session = 71, .kind = .workbench, .id = 2, .lifetime = 2 };
    const west: [3]u32 = .{ 91, 10, 49 };
    const east: [3]u32 = .{ 11, 10, 49 };
    for ([_]bool{ true, false }) |inbound| {
        var fixture: StreamingTest = .{};
        fixture.initWithLayout(&layout);
        defer fixture.deinit();
        const game = &fixture.game;
        const material: voxel_chunk_module.BlockType = if (inbound) .crushed_stone else .plain_concrete;
        const record: T.stream.Record = .{
            .identity = .{ .world_session = 71, .id = 1 },
            .material = material,
            .quantity = 1,
            .cargo = 1,
            .status = .accepted,
            .work = .{ .workbench_haul = .{
                .source = if (inbound) warehouse else bench,
                .destination = if (inbound) bench else warehouse,
                .pickup = if (inbound) west else east,
                .dropoff = if (inbound) east else west,
                .dispatch_ms = 1_000,
                .arrival_ms = 25_000,
            } },
        };
        try T.baseline(&fixture, record, .{ .time = .{ .milliseconds = if (inbound) 7_000 else 10_000 }, .paused = true, .serial = 1 });
        try T.expectOnlyAt(game, material, .{ if (inbound) 103.5 else 121.5, 10.5, 49.5 });
        try T.timePackage(game, .{ .time = .{ .milliseconds = if (inbound) 16_000 else 19_000 }, .paused = true, .serial = 2 });
        try T.expectOnlyAt(game, material, .{ if (inbound) 121.5 else 103.5, 10.5, 49.5 });
    }
}

test "cargo render shows direct workbench cargo across the wrapped world seam" {
    const T = CargoGameTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    const record: T.stream.Record = .{
        .identity = .{ .world_session = 71, .id = 1 },
        .material = .planks,
        .quantity = 1,
        .cargo = 1,
        .status = .accepted,
        .work = .{ .direct_workbench_haul = .{
            .source = .{ .world_session = 71, .kind = .workbench, .id = 2, .lifetime = 2 },
            .destination = .{ .world_session = 71, .kind = .workbench, .id = 3, .lifetime = 3 },
            .pickup = .{ 94, 10, 49 },
            .dropoff = .{ 10, 10, 49 },
            .dispatch_ms = 1000,
            .arrival_ms = 23000,
        } },
    };
    try T.baseline(&fixture, record, .{ .time = .{ .milliseconds = 12000 }, .paused = true, .serial = 1 });
    try T.expectOnlyAt(game, .planks, .{ 116.5, 10.5, 49.5 });
    try T.timePackage(game, .{ .time = .{ .milliseconds = 18500 }, .paused = true, .serial = 2 });
    try T.expectOnlyAt(game, .planks, .{ 1.5, 10.5, 49.5 });
}

test "cargo render shows a distant food trip changing fill at the spoilage boundary" {
    const T = CargoGameTest;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var fixture: StreamingTest = .{};
    fixture.initWithLayout(&layout);
    defer fixture.deinit();
    const game = &fixture.game;
    const record: T.stream.Record = .{
        .identity = .{ .world_session = 71, .id = 1 },
        .material = .food_crate,
        .quantity = 1,
        .cargo = 920,
        .status = .accepted,
        .work = .{ .food_haul = .{
            .source = .{ .world_session = 71, .kind = .gatherer, .id = 5, .lifetime = 5 },
            .destination = .{ .world_session = 71, .kind = .warehouse, .id = 2, .lifetime = 20 },
            .pickup = .{ 91, 10, 49 },
            .dropoff = .{ 11, 10, 49 },
            .dispatch_ms = 18_000,
            .arrival_ms = 42_000,
        } },
    };
    const before: food.Time = .{ .milliseconds = 29_999 };
    try T.baseline(&fixture, record, .{ .time = before, .paused = true, .serial = 1 });
    T.aimAt(game, .{ 115.5, 10.5, 49.5 });
    const frustum = @import("engine").frustum.Frustum.init(fixture.camera.clip_from_world_chunked);
    for ([_][3]u32{ record.work.food_haul.pickup, record.work.food_haul.dropoff }) |endpoint| {
        const crate = cargo_renderer.foodContainerInstance(&fixture.camera, T.center(endpoint), .food_crate, 10);
        try std.testing.expect(!cargo_renderer.foodContainerVisible(&frustum, crate));
    }
    game.buildCargoRenderInstances();
    try std.testing.expectEqual(0, game.cargo_render_instances.items.len);
    const center = cargo_presentation.positionAt(record, layout.size_in_blocks, before).?;
    try std.testing.expectEqualSlices(cargo_renderer.GPU_Instance, &.{cargo_renderer.foodContainerInstance(fixture.scene.camera, center, .food_crate, 10)}, game.food_render_instances.items);
    try T.timePackage(game, .{ .time = .{ .milliseconds = 30_000 }, .paused = true, .serial = 2 });
    game.buildCargoRenderInstances();
    try game.buildFoodRenderInstances(&fixture.scene, .at(.{ .milliseconds = 30_000 }));
    try std.testing.expectEqualSlices(cargo_renderer.GPU_Instance, &.{cargo_renderer.foodContainerInstance(fixture.scene.camera, .{ 115.5, 10.5, 49.5 }, .food_crate, 9)}, game.food_render_instances.items);
}
