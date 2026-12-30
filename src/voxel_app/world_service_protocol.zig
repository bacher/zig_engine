//! In-process messages shared by the client endpoint and the world-data worker.

const std = @import("std");
const Io = std.Io;
const Client = @import("world_service_client.zig").Client;
const WorldDataService = @import("world_data_service.zig").WorldDataService;
const engine = @import("engine");
const ChunkCoords = engine.ChunkCoords;
const ChunkSurfaceData = engine.voxel_chunk.ChunkSurfaceData;
const ChunkId = @import("consts.zig").ChunkId;
const world = @import("world.zig");
const WorldChunk = world.WorldChunk;
const BlockOperation = world.BlockOperation;
const OperationStatus = world.OperationStatus;
const persistence = @import("persistence/coordinator.zig");
const format = @import("persistence/format.zig");
const CompactionTask = @import("persistence/compaction.zig").Task;
const blueprint = @import("blueprint.zig");
const blueprint_runtime = @import("blueprint_runtime.zig");
const commands = @import("construction_commands.zig");
const construction_jobs = @import("construction_jobs.zig");
const construction_stream = @import("construction_stream.zig");
const extraction_zone_commands = @import("extraction_zone_commands.zig");
const extraction_zone_state = @import("extraction_zone_state.zig");
const extraction_zone_stream = @import("extraction_zone_stream.zig");
const food_items = @import("food.zig");
const food_payment = @import("food_payment.zig");
const FoodWork = @import("food_availability.zig").Work;
const gatherer_commands = @import("gatherer_commands.zig");
const gatherer_stream = @import("gatherer_stream.zig");
const hand_crafting = @import("hand_crafting.zig");
const log_pile = @import("log_pile.zig");
const PublicationBudget = @import("construction_publication_budget.zig").Budget;
const quarry_jobs = @import("quarry_jobs.zig");
const regional_job_stream = @import("regional_job_stream.zig");
const rules = @import("block_rules.zig");
const standing_space = @import("standing_space.zig");
const tree_commands = @import("tree_commands.zig");
const tree_cut_order_commands = @import("tree_cut_order_commands.zig");
const tree_cut_orders = @import("tree_cut_orders.zig");
const tree_edits = @import("tree_edits.zig");
const warehouse_commands = @import("warehouse_commands.zig");
const warehouse_haul_jobs = @import("warehouse_haul_jobs.zig");
const warehouse_state = @import("warehouse_state.zig");
const warehouse_stream = @import("warehouse_stream.zig");
const workbench_commands = @import("workbench_commands.zig");
const workbench_stream = @import("workbench_stream.zig");

pub const WarehouseControl = struct { client: *Client, identity: warehouse_stream.Identity, token: u64, counted: bool = false };
pub const WarehouseRequest = struct { client: *Client, request_id: u64, payload: warehouse_commands.Payload, command: ?commands.Identity = null };
pub const WorkbenchRequest = struct { client: *Client, request_id: u64, payload: workbench_commands.Payload, command: ?commands.Identity = null, counted: bool = false };
pub const GathererRequest = struct { client: *Client, request_id: u64, payload: gatherer_commands.Payload, command: ?commands.Identity = null, counted: bool = false };
pub const ExtractionZoneRequest = struct { client: *Client, request_id: u64, registration: extraction_zone_commands.Registration, command: ?commands.Identity = null, counted: bool = false };
pub const QuarryModeRequest = struct { client: *Client, request_id: u64, payload: extraction_zone_commands.SetEnabled, command: ?commands.Identity = null, counted: bool = false };
pub const TreeCutOrderRequest = struct { client: *Client, request_id: u64, payload: tree_cut_order_commands.Payload, command: ?commands.Identity = null, counted: bool = false };
pub const TreeCutPreviewRequest = struct { client: *Client, selection: tree_cut_orders.Selection };

pub const LoadedChunk = struct { id: u32, revision: u64, result: anyerror!WorldChunk };
pub const BlueprintApplyRequest = struct {
    client: *Client,
    request_id: u64,
    owner: u64,
    definition_id: u64,
    origin: [3]u32,
    rotation: u2,
    command: ?commands.Identity = null,
};
const ConstructionSiteRequest = struct {
    client: *Client,
    identity: construction_stream.Identity,
    counted: bool = false,
};

const JobStartResult = anyerror!warehouse_state.Transition;
pub const JobStartCompletion = struct { ready: Io.Event = .unset, result: JobStartResult = error.Busy };
/// Internal simulation request, with an owned completion supplied by its caller.
/// This is deliberately absent from Client and the external command protocol.
const QuarryStartRequest = struct {
    start: quarry_jobs.Start,
    completion: *JobStartCompletion,
};

const ConstructionStartRequest = struct {
    start: construction_jobs.Start,
    completion: *JobStartCompletion,
};

const WarehouseHaulStartRequest = struct {
    start: warehouse_haul_jobs.Start,
    completion: *JobStartCompletion,
};

/// The single ingress queue orders client requests and worker completions.
pub const Request = union(enum) {
    register: *Client,
    register_player: struct { player: format.Player, client: ?*Client = null },
    blueprint_save: struct {
        client: *Client,
        request_id: u64,
        idempotency_key: ?u64 = null,
        owner: u64,
        name: []const u8,
        candidate: blueprint.CertifiedDefinition,
        command: ?commands.Identity = null,
    },
    blueprint_apply: BlueprintApplyRequest,
    // The helper and its lifetime stay with the service. Derive its pointer
    // type from the active task field without exporting the task declaration.
    blueprint_prepared: std.meta.Child(@FieldType(WorldDataService, "blueprint_task")),
    blueprint_definition: struct { client: *Client, id: u64, counted: bool = false },
    warehouse: WarehouseRequest,
    workbench: WorkbenchRequest,
    gatherer: GathererRequest,
    register_extraction_zone: ExtractionZoneRequest,
    quarry_mode: QuarryModeRequest,
    quarry_start: QuarryStartRequest,
    construction_start: ConstructionStartRequest,
    warehouse_haul_start: WarehouseHaulStartRequest,
    regional_jobs_resync: struct { client: *Client, region: ChunkId, token: u64, counted: bool = false },
    warehouse_subscribe: WarehouseControl,
    warehouse_resync: WarehouseControl,
    warehouse_unsubscribe: WarehouseControl,
    construction_subscribe: ConstructionSiteRequest,
    construction_resync: ConstructionSiteRequest,
    construction_unsubscribe: ConstructionSiteRequest,
    load_chunks: struct {
        client: *Client,
        request_id: u64,
        column: @Vector(2, i32),
        z_start: i32,
        z_end: i32,
        mode: Representation,
        counted: bool = false,
    },
    evict_chunk: struct { client: *Client, position: ChunkId, subscription_id: u64 },
    operation: struct { client: *Client, request_id: u64, operation: BlockOperation, counted: bool = false, command: ?commands.Identity = null, target: ?construction_stream.Identity = null },
    tree_action: struct { client: *Client, request_id: u64, payload: tree_commands.Payload, counted: bool = false, command: ?commands.Identity = null },
    inspect_tree: struct { client: *Client, target: tree_edits.InspectionTarget },
    tree_cut_preview: TreeCutPreviewRequest,
    tree_cut_order: TreeCutOrderRequest,
    standing_space: struct { client: *Client, request_id: u64, query: StandingSpaceRequest },
    inspect_food_wait: struct { client: *Client, request_id: u64, object: warehouse_state.Identity },
    restore_position: struct { client: *Client, request_id: u64, feet: [3]f64, body: @import("terrain_collision.zig").Body },
    checkpoint: *Client,
    hand_craft: struct { client: *Client, request_id: u64, command: ?commands.Identity = null, payload: hand_crafting.Payload, counted: bool = false },
    save: struct { id: u64, final: bool },
    cancel_save: u64,
    persistence_event: persistence.Event,
    watchdog,
    compact,
    compaction_done: *CompactionTask,
    chunk_loaded: LoadedChunk,
};

pub const StandingSpaceRequest = standing_space.Request;
pub const StandingSpaceError = standing_space.Error || error{ServiceStopped};
pub const StandingSpaceResponse = struct {
    request_id: u64,
    result: StandingSpaceError!standing_space.Position,
};
pub const FoodWait = struct {
    kind: FoodWork.Kind,
    shortage: food_payment.Shortage,
    from_workbench: bool = false,
};
pub const FoodWaitResponse = struct {
    request_id: u64,
    object: warehouse_state.Identity,
    wait: ?FoodWait,
};

pub const OperationResult = struct {
    request_id: u64,
    command: ?commands.Identity = null,
    status: OperationStatus,
    failure: ?rules.Failure = null,
    tree_blocker: ?tree_edits.Blocker = null,
    tree_terrain: ?tree_commands.TerrainRevision = null,
    mined_type: ?@import("engine").voxel_chunk.BlockType = null,
    mined_crate: ?food_items.CrateState = null,
    counted: bool = false,
    player_inventory: ?hand_crafting.Inventory = null,
};

pub const Representation = enum {
    /// Complete block contents and metadata for local queries and edits.
    blocks,
    /// Exposed block faces grouped by side, plus custom block draw records.
    surface,
};
pub const BoundaryMasks = @import("boundary_mask.zig").BoundaryMasks;

pub const BlockSnapshot = struct {
    chunk: WorldChunk,
    /// Final authoritative neighbor planes, attached when the package is published.
    /// Absent for unsubscribed operation replies and superseded snapshots in a batch.
    neighbors: ?BoundaryMasks = null,
};

pub const ChunkResponse = struct {
    subscription_id: ?u64,
    coords: ChunkCoords,
    operation: ?OperationResult = null,
    chunk_revision: u64 = 0,
    surface_revision: u64 = 0,
    warehouse_refs: ?[]warehouse_stream.Reference = null,
    workbench_refs: ?[]workbench_stream.Snapshot = null,
    workbench_revision: u64 = 0,
    gatherer_refs: ?[]gatherer_stream.Snapshot = null,
    gatherer_revision: u64 = 0,
    gatherer_budget: ?*PublicationBudget = null,
    extraction_zone_refs: ?[]extraction_zone_state.Record = null,
    zone_modes_revision: u64 = 0,
    zone_modes_only: bool = false,
    extraction_zone: ?extraction_zone_stream.Update = null,
    zone_cell_changes: ?@import("cell_changes.zig").History = null,
    zone_budget: ?*PublicationBudget = null,
    zone_bytes: usize = 0,
    warehouse_revision: u64 = 0,
    /// Complete independent base-pallet source for this chunk, including loose
    /// pallets. Indices use the canonical x + 32*y + 1024*z block ordering.
    /// A present empty slice clears the source; null carries no replacement.
    pallet_visuals: ?[]const u16 = null,
    pallet_visual_revision: u64 = 0,
    /// Current pile projection for this subscription. A present empty slice
    /// clears retired claims and cargo independently of the terrain revision.
    log_piles: ?[]const log_pile.Record = null,
    log_pile_revision: u64 = 0,
    composition: ?construction_stream.ChunkComposition = null,
    composition_budget: ?*PublicationBudget = null,
    composition_bytes: usize = 0,
    /// Owned by the receiver. A zero-face surface does not imply empty block contents.
    data: union(enum) {
        blocks: BlockSnapshot,
        boundaries: BoundaryMasks,
        surface: ChunkSurfaceData,
        /// Surface subscription is current, but enclosure makes geometry unnecessary.
        unreachable_chunk,
        acknowledgement,
    },

    pub fn deinit(self: ChunkResponse, allocator: std.mem.Allocator) void {
        if (self.warehouse_refs) |refs| allocator.free(refs);
        if (self.workbench_refs) |refs| allocator.free(refs);
        if (self.extraction_zone_refs) |refs| allocator.free(refs);
        var owned_zone = self;
        clearGatherers(&owned_zone, allocator);
        clearExtraction(&owned_zone, allocator);
        if (self.pallet_visuals) |cells| allocator.free(cells);
        if (self.log_piles) |piles| allocator.free(piles);
        if (self.composition) |value| {
            var owned = value;
            owned.deinit(allocator);
        }
        if (self.composition_budget) |budget| {
            budget.releaseBytes(self.composition_bytes);
            budget.release();
        }
        switch (self.data) {
            .blocks => |snapshot| snapshot.chunk.deinit(allocator),
            .surface => |surface| {
                var owned = surface;
                owned.deinit(allocator);
            },
            .boundaries, .unreachable_chunk, .acknowledgement => {},
        }
    }

    pub fn takeGathererRefs(self: *ChunkResponse) ?[]gatherer_stream.Snapshot {
        const refs = self.gatherer_refs orelse return null;
        if (self.gatherer_budget) |budget| {
            budget.releaseBytes(refs.len * @sizeOf(gatherer_stream.Snapshot));
            budget.release();
        }
        self.gatherer_refs = null;
        self.gatherer_budget = null;
        return refs;
    }
};

/// One mailbox item is an indivisible update. The renderer applies every response before
/// rebuilding/uploading, so an edit and its neighboring surfaces cannot straddle frames.
pub const ResponsePackage = struct {
    world_session: u64 = 0,
    responses: std.ArrayList(ChunkResponse) = .empty,
    blueprint_changes: std.ArrayList(blueprint_runtime.Change) = .empty,
    construction_updates: std.ArrayList(construction_stream.Update) = .empty,
    warehouse_updates: std.ArrayList(warehouse_stream.Update) = .empty,
    regional_jobs: std.ArrayList(regional_job_stream.Update) = .empty,
    regional_time: ?regional_job_stream.TimeReference = null,
    /// A separate one-package lease per observer. Slow task consumption never
    /// reserves gameplay/terrain publication capacity or gates a transition.
    regional_gate: ?*PublicationBudget = null,
    publication_budget: ?*PublicationBudget = null,
    publication_bytes: usize = 0,

    pub fn deinit(self: *ResponsePackage, allocator: std.mem.Allocator) void {
        for (self.responses.items) |response| response.deinit(allocator);
        self.responses.deinit(allocator);
        for (self.blueprint_changes.items) |*change| change.deinit(allocator);
        self.blueprint_changes.deinit(allocator);
        for (self.construction_updates.items) |*update| update.deinit(allocator);
        self.construction_updates.deinit(allocator);
        self.warehouse_updates.deinit(allocator);
        self.releaseRegionalJobs(allocator);
        self.releasePublication();
    }

    pub fn releaseRegionalJobs(self: *ResponsePackage, allocator: std.mem.Allocator) void {
        for (self.regional_jobs.items) |update| update.deinit(allocator);
        self.regional_jobs.deinit(allocator);
        self.regional_jobs = .empty;
        self.regional_time = null;
        if (self.regional_gate) |gate| {
            gate.releaseLease();
            gate.release();
        }
        self.regional_gate = null;
    }

    /// Release publication accounting after a consumer has moved or destroyed
    /// every definition/update payload. Chunk discovery has separate ownership.
    pub fn releasePublication(self: *ResponsePackage) void {
        if (self.publication_budget) |budget| {
            budget.releaseBytes(self.publication_bytes);
            budget.release();
        }
        self.publication_budget = null;
        self.publication_bytes = 0;
    }
};

pub fn clearGatherers(self: *ChunkResponse, allocator: std.mem.Allocator) void {
    if (self.takeGathererRefs()) |refs| allocator.free(refs);
}

pub fn clearExtraction(self: *ChunkResponse, allocator: std.mem.Allocator) void {
    if (self.extraction_zone) |*update| update.deinit(allocator);
    self.extraction_zone = null;
    self.zone_cell_changes = null;
    if (self.zone_budget) |budget| {
        budget.releaseBytes(self.zone_bytes);
        budget.release();
    }
    self.zone_budget = null;
    self.zone_bytes = 0;
}
