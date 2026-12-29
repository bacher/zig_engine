const ChunkCoords = @import("engine").ChunkCoords;
const std = @import("std");
const log_pile = @import("log_pile.zig");

const BlockType = @import("engine").voxel_chunk.BlockType;
const Side = @import("engine").voxel_chunk.Side;
const WorldChunkData = @import("./world_chunk_data.zig").WorldChunkData;
const ChunkFlags = @import("./world_chunk_data.zig").ChunkFlags;
const world_generator = @import("./world_generator.zig");
const mutation_guard = @import("mutation_guard.zig");
const ChunkId = @import("./consts.zig").ChunkId;
const CHUNK_SIZE = @import("./consts.zig").CHUNK_SIZE;
const test_layout = @import("test_world.zig").layout;
const WORLD_SIZE = test_layout.size_in_chunks;
const boundary_mask = @import("./boundary_mask.zig");
const WorldLayout = @import("engine").WorldLayout;
const transformations = @import("block_transformations.zig");
const food = @import("food.zig");
const ChunkMetadata = @import("chunk_metadata.zig").Metadata;
const roads = @import("roads.zig");
pub const block_rules = @import("block_rules.zig");
const blueprint = @import("blueprint.zig");
const construction_stream = @import("construction_stream.zig");
const extraction_zone_stream = @import("extraction_zone_stream.zig");
const extraction_zone_state = @import("extraction_zone_state.zig");
const quarry_support = @import("quarry_support.zig");
const quarry_outcome = @import("quarry_outcome.zig");
pub const blueprint_runtime = @import("blueprint_runtime.zig");

/// Synchronous notifications for committed changes only. Footprint slices are
/// borrowed during the callback; observers must not mutate blueprint state.
pub const BlueprintChangeObserver = struct {
    context: *anyopaque,
    instance_published: *const fn (*anyopaque, []const u32) void,
    fulfilled: *const fn (*anyopaque, [3]u32) void,
};

/// Face neighbors wrap around x; missing y/z neighbors leave the world exposed.
pub fn adjacentChunk(layout: *const WorldLayout, coords: ChunkCoords, side: Side) ?ChunkCoords {
    std.debug.assert(@reduce(.And, coords >= @as(ChunkCoords, @splat(0))));
    std.debug.assert(@reduce(.And, coords < layout.size_in_chunks));
    return layout.normalizeChunkCoords(coords + side.getOffset());
}

/// What the chunk consists of. Empty chunks don't store their blocks, so the air above the
/// terrain takes almost no memory.
pub const ChunkContent = union(enum) {
    /// Every block is `.none`. Nothing is allocated and nothing is rendered.
    empty,
    /// Every block is stored individually. Used for any chunk with at least one solid block.
    blocks: *WorldChunkData,

    pub fn deinit(self: ChunkContent, allocator: std.mem.Allocator) void {
        switch (self) {
            .blocks => |world_chunk_data| allocator.destroy(world_chunk_data),
            .empty => {},
        }
    }

    pub fn toData(self: ChunkContent) WorldChunkData {
        return switch (self) {
            .empty => WorldChunkData.initEmpty(),
            .blocks => |world_chunk_data| world_chunk_data.*,
        };
    }

    pub fn getBlock(self: ChunkContent, local: [3]u5) BlockType {
        return switch (self) {
            .empty => .none,
            .blocks => |world_chunk_data| world_chunk_data.blocks[local[2]][local[1]][local[0]],
        };
    }
};

/// Authoritative block contents and flags. Surface extraction additionally consults face neighbors.
pub const WorldChunk = struct {
    content: ChunkContent,
    flags: ChunkFlags,
    /// Number of blocks of the content that aren't `.none`.
    solid_block_count: u16,
    /// Authoritative revision, advanced only by the world-data service for content or flag changes.
    /// Optimistic edits never change it. 0 means no edits have been committed yet.
    chunk_revision: u64 = 0,
    /// Client-cache stamp assigned by World, including optimistic edits and reloads.
    /// Independent of the service's authoritative chunk_revision.
    validation_revision: u64 = 0,
    /// Cached own boundary occupancy, including optimistic edits. Never sent to the GPU.
    boundaries: boundary_mask.BoundaryMasks = @splat(.{}),
    metadata: ChunkMetadata = .{},
    /// Not persisted: old holds are discarded on load. Clones carry this history.
    cell_changes: @import("cell_changes.zig").History = .{},

    pub fn initEmpty() WorldChunk {
        return .{
            .content = .empty,
            .flags = .{},
            .solid_block_count = 0,
        };
    }

    /// Takes ownership of the data.
    pub fn initBlocks(world_chunk_data: *WorldChunkData) WorldChunk {
        const boundaries = boundary_mask.extract(world_chunk_data);
        return .{
            .content = .{ .blocks = world_chunk_data },
            .flags = boundary_mask.getFlags(&boundaries),
            .solid_block_count = world_chunk_data.countSolidBlocks(),
            .boundaries = boundaries,
        };
    }

    pub fn tryClone(self: WorldChunk, allocator: std.mem.Allocator) !WorldChunk {
        var copy = self;
        copy.metadata = try self.metadata.tryClone(allocator);
        errdefer copy.metadata.deinit(allocator);
        if (self.content == .blocks) {
            const data = try allocator.create(WorldChunkData);
            data.* = self.content.blocks.*;
            copy.content = .{ .blocks = data };
        }
        return copy;
    }

    pub fn clone(self: WorldChunk, allocator: std.mem.Allocator) WorldChunk {
        return self.tryClone(allocator) catch @panic("OOM");
    }

    pub fn deinit(self: WorldChunk, allocator: std.mem.Allocator) void {
        self.content.deinit(allocator);
        var metadata = self.metadata;
        metadata.deinit(allocator);
    }

    /// Material-only changes preserve occupancy and enclosure flags.
    pub fn changeType(self: *WorldChunk, local: [3]u5, block_type: BlockType) void {
        std.debug.assert(self.content.getBlock(local) != .none and block_type != .none);
        if (!mutation_guard.allowsMaterialChange(self.content.getBlock(local), block_type)) return;
        if (self.content.getBlock(local) == block_type) return;
        self.content.blocks.blocks[local[2]][local[1]][local[0]] = block_type;
        self.cell_changes.record(transformations.index(local));
    }

    pub fn ensureData(self: *WorldChunk, allocator: std.mem.Allocator) *WorldChunkData {
        return self.tryEnsureData(allocator) catch @panic("OOM");
    }

    pub fn tryEnsureData(self: *WorldChunk, allocator: std.mem.Allocator) !*WorldChunkData {
        if (self.content == .empty) {
            const data = try allocator.create(WorldChunkData);
            data.* = WorldChunkData.initEmpty();
            self.content = .{ .blocks = data };
        }
        return self.content.blocks;
    }

    pub const ZoneCapacity = struct {
        blocks: bool = false,
        roads: usize = 0,
        constructed: usize = 0,
        timers: usize = 0,

        fn add(self: *ZoneCapacity, value: extraction_zone_state.OwnedCell) void {
            self.blocks = true;
            self.roads += @intFromBool(value.material == .custom);
            self.constructed += @intFromBool(value.constructed);
            self.timers += @intFromBool(value.grass_due != null);
        }

        pub fn addOwnedChunk(self: *ZoneCapacity, zone: *const extraction_zone_state.Chunk) void {
            self.blocks = self.blocks or zone.cells.count() != 0;
            self.roads += zone.roads.items.len;
            self.constructed += zone.constructed.items.len;
            self.timers += zone.timed.events.items.len;
        }

        pub fn reserve(self: ZoneCapacity, chunk: *WorldChunk, allocator: std.mem.Allocator) !void {
            try chunk.metadata.reserve(allocator, self.roads, self.constructed, self.timers);
            if (self.blocks) _ = try chunk.tryEnsureData(allocator);
        }
    };

    fn setZoneMaterialPrepared(self: *WorldChunk, index: transformations.BlockIndex, material: BlockType) void {
        const local = transformations.coordinates(index);
        const before = self.content.getBlock(local);
        if (before == material) return;
        self.content.blocks.blocks[local[2]][local[1]][local[0]] = material;
        self.solid_block_count = self.solid_block_count - @intFromBool(before != .none) + @intFromBool(material != .none);
        boundary_mask.update(&self.boundaries, local, material.occludesFaces());
    }

    /// Compose validated cells into a prepared view with no overlapping metadata.
    /// Callers appending deadlines order them afterwards. A caller with an ordered
    /// zone queue can merge that queue separately.
    pub fn applyZoneCellPrepared(self: *WorldChunk, index: transformations.BlockIndex, value: extraction_zone_state.OwnedCell, comptime timers: enum { append, merge }) void {
        self.setZoneMaterialPrepared(index, value.material);
        if (value.material == .custom) self.metadata.roads.appendAssumeCapacity(.{ .index = index, .slope = value.slope });
        if (value.constructed) self.metadata.constructed.appendAssumeCapacity(index);
        if (timers == .append) {
            if (value.grass_due) |due| self.metadata.timed.events.appendAssumeCapacity(.{ .block = index, .kind = .grow_grass, .due_tick = due });
        }
    }

    pub fn refreshZoneFlags(self: *WorldChunk) void {
        const enclosed = self.flags.is_unreachable;
        self.flags = boundary_mask.getFlags(&self.boundaries);
        self.flags.is_unreachable = enclosed;
    }

    /// Applies the same preconditions to authoritative commands and optimistic replay.
    /// Revision assignment belongs to the service, not this data manipulation helper.
    pub fn apply(self: *WorldChunk, allocator: std.mem.Allocator, local: [3]u5, action: BlockAction) OperationStatus {
        return self.tryApply(allocator, local, action) catch @panic("OOM");
    }

    pub fn tryApply(self: *WorldChunk, allocator: std.mem.Allocator, local: [3]u5, action: BlockAction) !OperationStatus {
        const status = try self.prepareApply(allocator, local, action);
        if (status != .success) return status;
        return self.applyPrepared(allocator, local, action);
    }

    /// Reserve every fallible resource before the first semantic write. Call on
    /// detached staging chunks when preparing an authoritative multi-chunk edit.
    pub fn prepareApply(self: *WorldChunk, allocator: std.mem.Allocator, local: [3]u5, action: BlockAction) !OperationStatus {
        const existing = self.content.getBlock(local);
        if (!mutation_guard.allowsMaterialChange(existing, action.replacement())) return .constraint_violation;
        switch (action) {
            .put => |material| {
                std.debug.assert(material != .none);
                if (existing != .none) return .already_exists;
                if (material == .custom or material == .country_road_adaptive)
                    try self.metadata.roads.ensureUnusedCapacity(allocator, 1);
                if (material == .food_crate) try self.metadata.food_crates.ensureUnusedCapacity(allocator, 1);
            },
            .remove => {
                if (existing == .none) return .already_removed;
                if (existing.miningPolicy() == .forbidden) return .constraint_violation;
            },
        }
        _ = try self.tryEnsureData(allocator);
        return .success;
    }

    /// No allocation. The matching prepareApply must have succeeded without an
    /// intervening mutation; allocator is used only to release empty block storage.
    pub fn applyPrepared(self: *WorldChunk, allocator: std.mem.Allocator, local: [3]u5, action: BlockAction) OperationStatus {
        return self.applyPreparedPolicy(allocator, local, action, false);
    }

    fn applyPreparedPolicy(self: *WorldChunk, allocator: std.mem.Allocator, local: [3]u5, action: BlockAction, retain_empty: bool) OperationStatus {
        const existing = self.content.getBlock(local);
        if (!mutation_guard.allowsMaterialChange(existing, action.replacement())) return .constraint_violation;
        const block_type: BlockType = switch (action) {
            .put => |block_type| blk: {
                std.debug.assert(block_type != .none);
                if (existing != .none) return .already_exists;
                break :blk if (block_type == .country_road_adaptive) .custom else block_type;
            },
            .remove => blk: {
                if (existing == .none) return .already_removed;
                if (existing.miningPolicy() == .forbidden) return .constraint_violation;
                break :blk .none;
            },
        };
        self.writePrepared(allocator, local, block_type, retain_empty);
        return .success;
    }

    /// Only the tree authority may remove living wood. It validates the entire
    /// outgoing shape before calling this allocation-free commit.
    pub fn removeTreeMemberPrepared(self: *WorldChunk, allocator: std.mem.Allocator, local: [3]u5) void {
        const existing = self.content.getBlock(local);
        std.debug.assert(existing == .living_trunk or existing == .leaves);
        self.writePrepared(allocator, local, .none, false);
    }

    pub fn writeTreeMemberPrepared(self: *WorldChunk, allocator: std.mem.Allocator, local: [3]u5, material: BlockType) void {
        const before = self.content.getBlock(local);
        std.debug.assert(isTreeMaterial(before) and isTreeMaterial(material));
        if (before != material) self.writePrepared(allocator, local, material, false);
    }

    fn isTreeMaterial(material: BlockType) bool {
        return switch (material) {
            .none, .sapling, .living_trunk, .leaves => true,
            else => false,
        };
    }

    fn writePrepared(self: *WorldChunk, allocator: std.mem.Allocator, local: [3]u5, block_type: BlockType, retain_empty: bool) void {
        std.debug.assert(self.content == .blocks);
        const data = self.content.blocks;
        const was_unreachable = self.flags.is_unreachable;
        const before = data.blocks[local[2]][local[1]][local[0]];
        data.blocks[local[2]][local[1]][local[0]] = block_type;
        self.cell_changes.record(transformations.index(local));
        boundary_mask.update(&self.boundaries, local, block_type.occludesFaces());
        if (block_type == .none) {
            self.metadata.remove(transformations.index(local));
            self.solid_block_count -= 1;
        } else {
            self.solid_block_count += @intFromBool(before == .none);
            if (block_type == .custom) self.metadata.roads.appendAssumeCapacity(.{ .index = transformations.index(local) });
        }
        if (self.solid_block_count == 0) {
            if (!retain_empty) {
                self.content.deinit(allocator);
                self.content = .empty;
            }
            self.flags = .{};
        } else self.flags = boundary_mask.getFlags(&self.boundaries);
        // Face flags describe our blocks; reachability describes neighboring walls.
        self.flags.is_unreachable = was_unreachable;
    }

    /// The service has committed modifications that must be preserved.
    pub fn isDirty(self: WorldChunk) bool {
        return self.chunk_revision > 0;
    }
};

/// Splits global block coordinates into chunk coordinates and coordinates inside of the chunk.
pub fn splitBlockCoords(block: [3]u32) struct { ChunkCoords, [3]u5 } {
    return .{
        .{
            @intCast(block[0] / CHUNK_SIZE),
            @intCast(block[1] / CHUNK_SIZE),
            @intCast(block[2] / CHUNK_SIZE),
        },
        .{
            @intCast(block[0] % CHUNK_SIZE),
            @intCast(block[1] % CHUNK_SIZE),
            @intCast(block[2] % CHUNK_SIZE),
        },
    };
}

pub const ChunksHashMap = std.AutoHashMapUnmanaged(ChunkId, WorldChunk);

pub const ChunkNotReceivedError = error{ChunkNotReceived};

pub const BlockAction = union(enum) {
    put: BlockType,
    remove,

    pub fn replacement(self: BlockAction) BlockType {
        return switch (self) {
            .put => |material| material,
            .remove => .none,
        };
    }
};

pub const OperationStatus = enum { success, already_exists, already_removed, constraint_violation, missing_data, resource_exhausted, inventory_mismatch, target_changed };
pub const EditResult = struct {
    status: OperationStatus,
    failure: ?block_rules.Failure = null,
    mined_type: ?BlockType = null,
    mined_crate: ?food.CrateState = null,
};

/// Commands contain global block coordinates and intent, never chunk snapshots.
pub const BlockOperation = struct {
    block: [3]u32,
    action: BlockAction,
    /// Player transfers are checked by the authority; observer/NPC edits omit this.
    player: ?struct { id: u64, expected_sequence: u64, inventory_revision: ?u64 = null } = null,
    /// Used for optimistic placement. The service derives the amount from the hand.
    crate: ?food.CrateState = null,
    /// Frozen planned-target identity. An ordinary command must never silently
    /// become a fulfillment after a new site appears at its destination.
    blueprint: ?blueprint_runtime.Fulfill = null,

    pub fn validate(self: BlockOperation, layout: *const WorldLayout) void {
        for (0..3) |axis| std.debug.assert(self.block[axis] < layout.size_in_blocks[axis]);
        if (self.action == .put) std.debug.assert(self.action.put != .none);
    }
};

/// Sparse baseline for the one cell a command can change. Road transitions keep
/// their own section undo; together these restore materials AND metadata.
const CellState = struct {
    material: BlockType,
    road: ?@import("road_data.zig").Road,
    timed: ?transformations.Event,
    crate: ?food.PlacedCrate,
    constructed: bool,
    cell_changes: @import("cell_changes.zig").History,

    fn capture(chunk: *const WorldChunk, local: [3]u5) CellState {
        const index = transformations.index(local);
        var timed: ?transformations.Event = null;
        for (chunk.metadata.timed.events.items) |event| if (event.block == index) {
            timed = event;
            break;
        };
        return .{
            .material = chunk.content.getBlock(local),
            .road = chunk.metadata.road(index),
            .timed = timed,
            .crate = chunk.metadata.food_crates.get(index),
            .constructed = std.mem.indexOfScalar(transformations.BlockIndex, chunk.metadata.constructed.items, index) != null,
            .cell_changes = chunk.cell_changes,
        };
    }

    fn restore(self: CellState, allocator: std.mem.Allocator, chunk: *WorldChunk, local: [3]u5) void {
        const existing = chunk.content.getBlock(local);
        if (!mutation_guard.allowsMaterialChange(existing, self.material)) return;
        if (existing != self.material) {
            if (existing != .none) _ = chunk.applyPreparedPolicy(allocator, local, .remove, true);
            if (self.material != .none) _ = chunk.applyPreparedPolicy(allocator, local, .{
                .put = if (self.material == .custom) .country_road_adaptive else self.material,
            }, true);
        }
        const index = transformations.index(local);
        chunk.metadata.remove(index);
        if (self.road) |road| chunk.metadata.roads.appendAssumeCapacity(road);
        if (self.timed) |event| chunk.metadata.timed.scheduleAssumeCapacity(event);
        if (self.crate) |crate| chunk.metadata.food_crates.putAssumeCapacity(index, crate);
        if (self.constructed) chunk.metadata.markConstructedAssumeCapacity(index);
        chunk.cell_changes = self.cell_changes;
    }
};

pub const PendingOperation = struct {
    operation: BlockOperation,
    cell_undo: ?CellState = null,
    mark_constructed: bool = false,
    road_undo: std.ArrayList(roads.Undo) = .empty,
    /// Chosen before later edits can introduce an ambiguous crossing. Unlike undo
    /// baselines, these ownership snapshots survive a rebase until acknowledged.
    road_formations: std.ArrayList(@import("road_data.zig").Slope) = .empty,
    /// Assigned when the command is submitted to the service.
    request_id: ?u64 = null,
    resolved_status: ?OperationStatus = null,
};

/// Includes absent chunks, clipped finite bounds, and deduplicated wrapped IDs.
const ValidationChunks = struct {
    ids: [27]ChunkId = undefined,
    count: usize = 0,
};

fn validationChunks(layout: *const WorldLayout, target: [3]u32) ValidationChunks {
    var result: ValidationChunks = .{};
    const center: block_rules.Cell = .{ target[0], target[1], target[2] };
    var low: ChunkCoords = undefined;
    var high: ChunkCoords = undefined;
    inline for (0..3) |axis| {
        low[axis] = @intCast(@divFloor(center[axis] - block_rules.Limits.support_radius, CHUNK_SIZE));
        high[axis] = @intCast(@divFloor(center[axis] + block_rules.Limits.support_radius, CHUNK_SIZE));
    }
    var z = low[2];
    while (z <= high[2]) : (z += 1) {
        var y = low[1];
        while (y <= high[1]) : (y += 1) {
            var x = low[0];
            while (x <= high[0]) : (x += 1) {
                const coords = layout.normalizeChunkCoords(.{ x, y, z }) orelse continue;
                const id = layout.encodeChunkCoords(coords);
                // A small wrapped world can map multiple coordinates to the same chunk.
                if (std.mem.indexOfScalar(ChunkId, result.ids[0..result.count], id) != null) continue;
                result.ids[result.count] = id;
                result.count += 1;
            }
        }
    }
    return result;
}

/// A conservative snapshot of all chunks the validator can consult for this edit.
/// Matching this bounded set costs at most 27 lookups and never evaluates support.
pub const ValidationWindow = struct {
    chunks: ValidationChunks,
    revisions: [27]?u64 = undefined,
    blueprint_revision: u64 = 0,
    construction_read_revision: u64 = 0,
    warehouse_revision: u64 = 0,
    workbench_revision: u64 = 0,
    gatherer_claim_revision: u64 = 0,

    pub fn isCurrent(self: *const ValidationWindow, world: *const World) bool {
        if (self.blueprint_revision != world.blueprints.revision) return false;
        if (self.warehouse_revision != world.warehouses.revision) return false;
        if (self.workbench_revision != world.workbenches.revision) return false;
        if (self.gatherer_claim_revision != world.gatherers.claim_revision) return false;
        if (self.construction_read_revision != world.constructionReadRevision()) return false;
        for (self.chunks.ids[0..self.chunks.count], 0..) |id, i| {
            const revision = if (world.chunks.get(id)) |chunk| chunk.validation_revision else null;
            if (revision != self.revisions[i]) return false;
        }
        return true;
    }
};

/// Read construction indices only from chunks intersecting the target's fixed window.
/// This visits at most 27 chunk IDs, independently of retained edits elsewhere in the world.
pub fn collectConstructed(allocator: std.mem.Allocator, layout: *const WorldLayout, chunks: *const ChunksHashMap, target: [3]u32) []block_rules.Cell {
    return tryCollectConstructed(allocator, layout, chunks, target) catch @panic("OOM");
}

pub const Testing = if (@import("builtin").is_test) struct {
    pub var constructed_collection_calls: std.atomic.Value(usize) = .init(0);
} else struct {};

pub fn tryCollectConstructed(allocator: std.mem.Allocator, layout: *const WorldLayout, chunks: *const ChunksHashMap, target: [3]u32) ![]block_rules.Cell {
    return tryCollectConstructedWithZones(allocator, layout, chunks, target, null);
}

fn appendConstructed(allocator: std.mem.Allocator, layout: *const WorldLayout, cells: *std.ArrayList(block_rules.Cell), center: block_rules.Cell, coords: ChunkCoords, indices: []const transformations.BlockIndex) !void {
    for (indices) |index| {
        const local = transformations.coordinates(index);
        const cell: block_rules.Cell = .{
            @as(i64, coords[0]) * CHUNK_SIZE + local[0],
            @as(i64, coords[1]) * CHUNK_SIZE + local[1],
            @as(i64, coords[2]) * CHUNK_SIZE + local[2],
        };
        if (block_rules.distance(layout, cell, center) <= block_rules.Limits.support_radius)
            try cells.append(allocator, cell);
    }
}

pub fn tryCollectConstructedWithZones(allocator: std.mem.Allocator, layout: *const WorldLayout, chunks: *const ChunksHashMap, target: [3]u32, zones: ?*const @import("extraction_zone_state.zig").State) ![]block_rules.Cell {
    if (comptime @import("builtin").is_test) _ = Testing.constructed_collection_calls.fetchAdd(1, .monotonic);
    var cells: std.ArrayList(block_rules.Cell) = .empty;
    errdefer cells.deinit(allocator);
    const center: block_rules.Cell = .{ target[0], target[1], target[2] };
    const window = validationChunks(layout, target);
    for (window.ids[0..window.count]) |id| {
        const coords = layout.decodeChunkId(id);
        if (chunks.getPtr(id)) |chunk|
            try appendConstructed(allocator, layout, &cells, center, coords, chunk.metadata.constructed.items);
        if (zones) |state|
            try appendConstructed(allocator, layout, &cells, center, coords, state.constructedInChunk(.{ @intCast(coords[0]), @intCast(coords[1]), @intCast(coords[2]) }));
    }
    const Order = struct {
        layout: *const WorldLayout,
        center: block_rules.Cell,

        fn lessThan(self: @This(), a: block_rules.Cell, b: block_rules.Cell) bool {
            const da = block_rules.displacement(self.layout, a, self.center);
            const db = block_rules.displacement(self.layout, b, self.center);
            inline for (.{ 2, 1, 0 }) |axis| if (da[axis] != db[axis]) return da[axis] < db[axis];
            return false;
        }
    };
    std.mem.sort(block_rules.Cell, cells.items, Order{ .layout = layout, .center = center }, Order.lessThan);
    return try cells.toOwnedSlice(allocator);
}

const PhysicalEdit = struct {
    cell: block_rules.Cell,
    original: BlockType,
    material: BlockType,
    removal: bool,
    mined_type: ?BlockType,
};

/// Resolve physical-only refusals before locality or structural work. The ready
/// edit carries everything needed by either validator without repeating reads.
fn preflightEdit(reader: block_rules.Reader, operation: BlockOperation, ready: *PhysicalEdit) ?EditResult {
    const cell: block_rules.Cell = .{ operation.block[0], operation.block[1], operation.block[2] };
    const replacement = operation.action.replacement();
    if (mutation_guard.validateWrites(reader, &.{.{ .block = operation.block, .material = replacement }})) |failure|
        return .{ .status = .constraint_violation, .failure = failure };
    const existing = reader.get(cell) orelse return .{ .status = .missing_data, .failure = .{ .reason = .missing_data, .subject = cell } };
    const material: BlockType = switch (operation.action) {
        .put => |value| blk: {
            if (existing != .none) return .{ .status = .already_exists };
            break :blk value;
        },
        .remove => blk: {
            if (existing == .none) return .{ .status = .already_removed };
            if (existing.miningPolicy() == .forbidden) return .{ .status = .constraint_violation, .failure = .{ .reason = .mining_forbidden, .subject = cell } };
            if (existing.miningPolicy() == .yields and !existing.miningPolicy().yields.canCarryInInventory())
                return .{ .status = .constraint_violation, .failure = .{ .reason = .mining_forbidden, .subject = cell } };
            break :blk .none;
        },
    };
    ready.* = .{ .cell = cell, .original = existing, .material = material, .removal = operation.action == .remove, .mined_type = if (operation.action == .remove) existing.minedType() else null };
    return null;
}

fn quarryMayAffectEdit(reader: block_rules.Reader, block: [3]u32) bool {
    const air = reader.support_air orelse return false;
    const chunk_may_contain = air.chunk_may_contain orelse return true;
    if (reader.periodic_x != WorldLayout.wrap_x) return true;
    const window = validationChunks(reader.layout, block);
    for (window.ids[0..window.count]) |id| if (chunk_may_contain(air.context, id)) return true;
    return false;
}

fn quarryBoundsAt(air: block_rules.Reader.SupportAir, block: [3]u32) error{MissingData}!?extraction_zone_state.Bounds {
    if (air.quarry_at) |lookup| return lookup(air.context, block);
    // Custom readers without bounds can establish absence, but cannot prove an
    // internal root safe by silently dropping the quarry's ordering assumptions.
    if (air.contains(air.context, block) orelse return error.MissingData) return error.MissingData;
    return null;
}

/// Preserve the remaining permitted orders as well as immediate physical
/// support. Only surviving internal roots whose least-support world changes
/// need another proof; ordinary top-down removals add no structural reads here.
fn validateInternalQuarryRemoval(allocator: std.mem.Allocator, reader: block_rules.Reader, constructed: []const block_rules.Cell, edit: PhysicalEdit, edited_claim: bool) ?EditResult {
    const air = reader.support_air.?;
    const block: [3]u32 = .{ @intCast(edit.cell[0]), @intCast(edit.cell[1]), @intCast(edit.cell[2]) };
    var edited_bounds: ?extraction_zone_state.Bounds = null;
    for (constructed) |cell| {
        if (cell[2] < edit.cell[2] or @reduce(.And, cell == edit.cell)) continue;
        const normalized = reader.normalize(cell) orelse continue;
        const root: [3]u32 = .{ @intCast(normalized[0]), @intCast(normalized[1]), @intCast(normalized[2]) };
        const own_bounds = if (edited_claim) owned: {
            // Another quarry already masks this edit. The same quarry already
            // masks edits at/above this root. Only below-layer holes can change
            // a retained own-quarry foundation, without scanning its volume.
            if (cell[2] <= edit.cell[2]) continue;
            if (edited_bounds == null) edited_bounds = quarryBoundsAt(air, block) catch return .{ .status = .missing_data, .failure = .{ .reason = .missing_data, .subject = edit.cell } };
            const bounds = edited_bounds orelse return .{ .status = .missing_data, .failure = .{ .reason = .missing_data, .subject = edit.cell } };
            if (!bounds.contains(reader.layout.size_in_blocks[0], root)) continue;
            break :owned bounds;
        } else (quarryBoundsAt(air, root) catch return .{ .status = .missing_data, .failure = .{ .reason = .missing_data, .subject = cell } }) orelse continue;
        var view: quarry_support.InternalView = .{ .physical = reader, .outside = reader, .root = .{ .cell = root, .bounds = own_bounds } };
        // A fresh cache belongs to one root's quarry mask and the intersection
        // of its ordinary support window with the original edit window.
        var validator: block_rules.Validator = .{ .allocator = allocator, .reader = view.reader(), .edit = .{ .cell = edit.cell, .material = .none }, .cache_limit = 8192 };
        defer validator.deinit();
        const rejected = validator.checkDependents(&.{cell}, true);
        if (validator.allocation_failed) return .{ .status = .resource_exhausted };
        if (rejected) |failure| {
            var reason = failure;
            if (!validator.check_complete) {
                reason = validator.incompleteFailure(cell);
                reason.cause = reason.reason;
                reason.reason = if (reason.reason == .missing_data) .missing_data else .would_remove_support;
            }
            return .{ .status = if (reason.reason == .missing_data) .missing_data else .constraint_violation, .failure = reason };
        }
    }
    return null;
}

/// Outside roots also preserve the completed world with every quarry absent.
/// Compare like-for-like bounded worlds to retain known outside legacy defects;
/// surviving internal roots instead require the positive per-order proof.
fn validateQuarryRemoval(allocator: std.mem.Allocator, reader: block_rules.Reader, constructed: []const block_rules.Cell, edit: PhysicalEdit) ?EditResult {
    if (constructed.len == 0) return null;
    const block: [3]u32 = .{ @intCast(edit.cell[0]), @intCast(edit.cell[1]), @intCast(edit.cell[2]) };
    if (!quarryMayAffectEdit(reader, block)) return null;
    const air = reader.support_air.?;
    const edited_claim = air.contains(air.context, block) orelse return .{ .status = .missing_data, .failure = .{ .reason = .missing_data, .subject = edit.cell } };
    if (!edited_claim) {
        var after: block_rules.Validator = .{ .allocator = allocator, .reader = reader, .edit = .{ .cell = edit.cell, .material = .none }, .support_view = .virtual_air, .cache_limit = 8192 };
        defer after.deinit();
        var before: block_rules.Validator = .{ .allocator = allocator, .reader = reader, .edit = .{ .cell = edit.cell, .material = edit.original }, .support_view = .virtual_air, .cache_limit = 8192 };
        defer before.deinit();
        const failure = after.checkDependentsPreservingBaseline(constructed, &before);
        if (after.allocation_failed or before.allocation_failed) return .{ .status = .resource_exhausted };
        if (failure) |reason| return .{ .status = if (reason.reason == .missing_data) .missing_data else .constraint_violation, .failure = reason };
    }
    return validateInternalQuarryRemoval(allocator, reader, constructed, edit, edited_claim);
}

fn validatePhysicalEdit(allocator: std.mem.Allocator, reader: block_rules.Reader, constructed: []const block_rules.Cell, edit: PhysicalEdit) EditResult {
    {
        var validator: block_rules.Validator = .{ .allocator = allocator, .reader = reader, .edit = .{ .cell = edit.cell, .material = edit.material }, .support_view = if (edit.removal) .physical else .virtual_air };
        defer validator.deinit();
        var failure = if (edit.material != .none) validator.checkPlacement(edit.cell, edit.material) else null;
        // Legal empty-cell additions preserve existing support; removals still need its proof.
        if (failure == null and edit.removal) failure = validator.checkDependents(constructed, true);
        if (validator.allocation_failed) return .{ .status = .resource_exhausted };
        if (failure) |reason| return .{ .status = if (reason.reason == .missing_data) .missing_data else .constraint_violation, .failure = reason };
    }
    if (edit.removal) if (validateQuarryRemoval(allocator, reader, constructed, edit)) |rejected| return rejected;
    return .{ .status = .success, .mined_type = edit.mined_type };
}

pub fn validateEdit(allocator: std.mem.Allocator, reader: block_rules.Reader, constructed: []const block_rules.Cell, operation: BlockOperation) EditResult {
    var edit: PhysicalEdit = undefined;
    if (preflightEdit(reader, operation, &edit)) |rejected| return rejected;
    return validatePhysicalEdit(allocator, reader, constructed, edit);
}

/// Physical/owner checks only; this function does not establish structural safety.
/// Authority may call it only for a real source in its admitted quarry's current
/// highest occupied layer. Below-layer authority edits use validateCompletedEdit.
/// A client with a current local quarry source may use it optimistically: chunk
/// snapshots do not establish the global frontier, and authority reconciles refusal.
pub fn validateExtractionSource(physical: block_rules.Reader, state: *const blueprint_runtime.State, operation: BlockOperation) EditResult {
    if (operation.action != .remove or operation.blueprint != null or state.memberAt(operation.block) != null) return .{ .status = .target_changed };
    if (state.boxAt(physical.layout, operation.block) != null) return .{ .status = .constraint_violation, .failure = .{ .reason = .would_remove_support, .subject = .{ operation.block[0], operation.block[1], operation.block[2] } } };
    var edit: PhysicalEdit = undefined;
    if (preflightEdit(physical, operation, &edit)) |rejected| return rejected;
    if (quarry_outcome.forSource(edit.original) == null) return .{ .status = .constraint_violation, .failure = .{ .reason = .mining_forbidden, .subject = edit.cell } };
    return .{ .status = .success, .mined_type = edit.mined_type };
}

/// This path exits before dependent enumeration, ordinary validation, and roads.
/// The target occupancy/identity checks are separate from its <=5 support probes.
pub fn validateBlueprintFulfillment(physical: block_rules.Reader, state: *const blueprint_runtime.State, operation: BlockOperation) EditResult {
    const identity = operation.blueprint orelse return .{ .status = .target_changed };
    const target = state.targetAt(operation.block) orelse return .{ .status = .target_changed };
    if (target.instance_id != identity.instance_id or target.cell_index != identity.cell_index or operation.action != .put) return .{ .status = .target_changed };
    if (!operation.action.put.isPlaceable() or !blueprint.materialMatches(target.material, operation.action.put)) return .{ .status = .inventory_mismatch };
    const cell: block_rules.Cell = .{ operation.block[0], operation.block[1], operation.block[2] };
    if (physical.immutable_at) |immutable| if (immutable(physical.context, operation.block)) return .{ .status = .constraint_violation, .failure = .{ .reason = .immutable_cell, .subject = cell } };
    if (physical.mutation_allowed) |allowed| if (allowed(physical.context, operation.block, target.material)) |failure| return .{ .status = if (failure.reason == .missing_data) .missing_data else .constraint_violation, .failure = failure };
    const actual = physical.get(cell) orelse return .{ .status = .missing_data };
    if (actual == .deeprock or operation.action.put == .deeprock) return .{ .status = .constraint_violation, .failure = .{ .reason = .immutable_cell, .subject = cell } };
    if (actual != .none) return .{ .status = .already_exists };
    const Probe = struct {
        physical: block_rules.Reader,
        missing: bool = false,
        fn read(context: *anyopaque, block: [3]u32) ?BlockType {
            const self: *@This() = @ptrCast(@alignCast(context));
            // Quarry claims mask only these five structural neighbors. Target
            // occupancy and write guards above must keep their physical reads.
            const material = self.physical.getSupport(block);
            if (material == null) self.missing = true;
            return material;
        }
    };
    var probe: Probe = .{ .physical = physical };
    var support = physical;
    support.context = &probe;
    support.block_at = Probe.read;
    if (!blueprint.checkFulfillment(support, cell, target.material)) return .{ .status = if (probe.missing) .missing_data else .constraint_violation, .failure = .{ .reason = if (probe.missing) .missing_data else .missing_foundation, .subject = cell } };
    return .{ .status = .success };
}

/// Every structural read, including dependent searches, is bounded by the edit's
/// support cube. Chunk occupancy is a conservative proof: false positives keep
/// completed-world validation, with at most 27 index lookups and no target scan.
fn pendingTargetsMayAffectEdit(physical: block_rules.Reader, state: *const blueprint_runtime.State, target: [3]u32) bool {
    // validationChunks follows the world's compiled topology. A custom reader
    // with another topology must retain the completed-world path.
    if (physical.periodic_x != WorldLayout.wrap_x) return true;
    const window = validationChunks(physical.layout, target);
    for (window.ids[0..window.count]) |id| if (state.chunkTargets(id).len != 0) return true;
    return false;
}

/// Conservative bounded locality check for provenance held outside terrain.
fn simulationConstructionMayAffectEdit(physical: block_rules.Reader, state: *const blueprint_runtime.State, target: [3]u32) bool {
    const window = validationChunks(physical.layout, target);
    for (window.ids[0..window.count]) |id| for (state.chunkInstances(id)) |instance_id| {
        const instance = state.instances.get(instance_id) orelse return true;
        if (!instance.active) continue;
        const group_slot = instance.groupIndex(id) orelse continue;
        if (instance.target_groups[group_slot].transferred) continue;
        const definition = state.definitions.get(instance.definition_id) orelse return true;
        if (instance.remaining < definition.definition.target_count) return true;
    };
    return false;
}

/// Shared client/authority dispatch: when the edit window has no pending targets,
/// the physical and completed views coincide and need only one ordinary check.
/// Otherwise keep physical target approval independent of miniature support.
pub fn validateCompletedEdit(allocator: std.mem.Allocator, physical: block_rules.Reader, state: *const blueprint_runtime.State, constructed: []const block_rules.Cell, operation: BlockOperation) EditResult {
    if (operation.blueprint != null) return validateBlueprintFulfillment(physical, state, operation);
    if (state.instances.count() == 0) return validateEdit(allocator, physical, constructed, operation);
    if (state.memberAt(operation.block) != null) return .{ .status = .target_changed };
    const cell: block_rules.Cell = .{ operation.block[0], operation.block[1], operation.block[2] };
    if (operation.action == .remove and state.boxAt(physical.layout, operation.block) != null) return .{ .status = .constraint_violation, .failure = .{ .reason = .would_remove_support, .subject = cell } };
    var edit: PhysicalEdit = undefined;
    if (preflightEdit(physical, operation, &edit)) |rejected| return rejected;
    if (!pendingTargetsMayAffectEdit(physical, state, operation.block)) {
        if (operation.action != .remove or !simulationConstructionMayAffectEdit(physical, state, operation.block)) return validatePhysicalEdit(allocator, physical, constructed, edit);
        const affected = state.collectAffected(allocator, physical.layout, operation.block, constructed) catch return .{ .status = .resource_exhausted };
        defer allocator.free(affected);
        return validatePhysicalEdit(allocator, physical, affected, edit);
    }
    const material = edit.material;
    if (operation.action == .put) {
        var physical_validator: block_rules.Validator = .{ .allocator = allocator, .reader = physical, .edit = .{ .cell = cell, .material = material }, .support_view = .virtual_air };
        defer physical_validator.deinit();
        const failure = physical_validator.checkPlacement(cell, material);
        if (physical_validator.allocation_failed) return .{ .status = .resource_exhausted };
        if (failure) |reason| return .{ .status = if (reason.reason == .missing_data) .missing_data else .constraint_violation, .failure = reason };
    }
    var completed: blueprint_runtime.CompletedReader = .{ .physical = physical, .state = state };
    if (operation.action == .remove) {
        const affected = state.collectAffected(allocator, physical.layout, operation.block, constructed) catch return .{ .status = .resource_exhausted };
        defer allocator.free(affected);
        return validatePhysicalEdit(allocator, completed.reader(), affected, edit);
    }
    return validatePhysicalEdit(allocator, completed.reader(), &.{}, edit);
}

/// Main-thread cache: authoritative snapshots with unacknowledged local operations replayed
/// on top. Receiving a failed operation's snapshot rolls it back without losing later edits.
pub const World = struct {
    const LogPileSource = struct {
        subscription_id: u64,
        revision: u64,
        records: []const log_pile.Record,
    };
    const ZoneCells = std.StaticBitSet(CHUNK_SIZE * CHUNK_SIZE * CHUNK_SIZE);
    const ZoneSource = struct {
        subscription_id: u64,
        terrain_revision: u64,
        revision: u64,
        valid: bool = true,
        // Material and shapes live in the composed client cache. This mask
        // identifies which baseline cells to retain across raw terrain updates.
        occupied: ZoneCells = .empty,
    };

    layout: *const WorldLayout,
    allocator: std.mem.Allocator,
    chunks: ChunksHashMap = .empty,
    blueprints: blueprint_runtime.State = .{},
    warehouses: @import("warehouse_client.zig").Cache = .{},
    workbenches: @import("workbench_client.zig").Cache = .{},
    gatherers: @import("gatherer_client.zig").Cache = .{},
    log_piles: std.AutoHashMapUnmanaged(ChunkId, LogPileSource) = .empty,
    /// Claim membership only grows during a subscription; mode metadata may change.
    extraction_claims: std.AutoHashMapUnmanaged(ChunkId, []const extraction_zone_state.Record) = .empty,
    extraction_sources: std.AutoHashMapUnmanaged(ChunkId, ZoneSource) = .empty,
    construction_availability: ?struct {
        context: *const anyopaque,
        chunk_available: *const fn (*const anyopaque, ChunkId) bool,
        read_revision: *const fn (*const anyopaque) u64,
    } = null,
    construction_terrain_owner: ?struct {
        context: *const anyopaque,
        terrain_revision: *const fn (*const anyopaque, ChunkId, u64, u64) ?u64,
    } = null,
    pending_operations: std.ArrayList(PendingOperation) = .empty,
    pending_operation_limit: usize = 4096,
    pending_byte_limit: usize = 8 * 1024 * 1024,
    pending_accounted_count: usize = 0,
    pending_dynamic_bytes: usize = 0,
    immutable_floor: ?mutation_guard.CanonicalFloor = null,
    playable_y_inset: u32 = 0,
    last_edit_result: ?EditResult = null,
    /// Assigns distinct local stamps to chunk loads and optimistic block changes.
    validation_revision: u64 = 0,
    changed_road_chunks: std.ArrayList(u32) = .empty,
    /// Tests count actual evaluator calls without adding runtime instrumentation.
    preview_call_counter: if (@import("builtin").is_test) ?*usize else void = if (@import("builtin").is_test) null else {},
    ordinary_preview_counter: if (@import("builtin").is_test) ?*usize else void = if (@import("builtin").is_test) null else {},
    road_plan_counter: if (@import("builtin").is_test) ?*usize else void = if (@import("builtin").is_test) null else {},
    physical_read_counter: if (@import("builtin").is_test) ?*usize else void = if (@import("builtin").is_test) null else {},
    support_claim_probe_counter: if (@import("builtin").is_test) ?*usize else void = if (@import("builtin").is_test) null else {},
    quarry_record_scan_counter: if (@import("builtin").is_test) ?*usize else void = if (@import("builtin").is_test) null else {},

    pub fn init(allocator: std.mem.Allocator, layout: *const WorldLayout) !World {
        const owned_layout = try allocator.create(WorldLayout);
        owned_layout.* = layout.*;
        return .{ .allocator = allocator, .layout = owned_layout, .blueprints = .{ .layout = owned_layout }, .warehouses = .{ .world_size = owned_layout.size_in_blocks } };
    }

    pub fn deinit(self: *World) void {
        var iterator = self.chunks.valueIterator();
        while (iterator.next()) |chunk| chunk.deinit(self.allocator);
        self.chunks.deinit(self.allocator);
        self.blueprints.deinit(self.allocator);
        self.warehouses.deinit(self.allocator);
        self.workbenches.deinit(self.allocator);
        self.gatherers.deinit(self.allocator);
        var piles = self.log_piles.valueIterator();
        while (piles.next()) |source| self.allocator.free(source.records);
        self.log_piles.deinit(self.allocator);
        var claims = self.extraction_claims.valueIterator();
        while (claims.next()) |records| self.allocator.free(records.*);
        self.extraction_claims.deinit(self.allocator);
        self.extraction_sources.deinit(self.allocator);
        for (self.pending_operations.items) |*pending| {
            pending.road_undo.deinit(self.allocator);
            pending.road_formations.deinit(self.allocator);
        }
        self.pending_operations.deinit(self.allocator);
        self.changed_road_chunks.deinit(self.allocator);
        self.allocator.destroy(@constCast(self.layout));
    }

    pub fn hasChunk(self: *const World, coords: ChunkCoords) bool {
        return self.chunks.contains(self.layout.encodeChunkCoords(coords));
    }

    /// Takes ownership on success. Subscription tokens must be checked by the caller first.
    /// Replaces the cache with authoritative data, then replays pending commands in order.
    pub fn insertChunk(self: *World, coords: ChunkCoords, chunk: WorldChunk) !void {
        const position = self.layout.encodeChunkCoords(coords);
        if (self.chunks.get(position)) |previous| {
            if (chunk.chunk_revision < previous.chunk_revision) return error.StaleChunk;
        }
        // Restore the baseline across ALL pending cells/sections, including chunks
        // other than this snapshot's. Later materials must not be visible when an
        // earlier command captures removal ownership or evaluates formation.
        try self.chunks.ensureUnusedCapacity(self.allocator, 1);
        try self.rollbackPending();
        self.retireResolved();
        self.installChunkPrepared(coords, chunk);
        self.replayPending();
    }

    fn installChunkPrepared(self: *World, coords: ChunkCoords, chunk: WorldChunk) void {
        const position = self.layout.encodeChunkCoords(coords);
        var updated = chunk;
        if (self.chunks.getPtr(position)) |previous| {
            // An in-flight snapshot must never undo an optimistic reveal.
            updated.flags.is_unreachable = updated.flags.is_unreachable and previous.flags.is_unreachable;
            previous.deinit(self.allocator);
        }
        // Loads and neighboring snapshots can arrive in either order. Account for walls
        // already opened in the cache, including edits that haven't reached the service.
        for (std.enums.values(Side)) |side| {
            const neighbor_coords = adjacentChunk(self.layout, coords, side) orelse continue;
            const neighbor = self.getChunk(neighbor_coords) orelse continue;
            if (!neighbor.flags.getSideSolidness(side.getOpposite())) updated.flags.is_unreachable = false;
        }
        self.validation_revision +%= 1;
        updated.validation_revision = self.validation_revision;
        self.chunks.putAssumeCapacity(position, updated);
        self.revealNeighbors(coords, updated.flags);
    }

    /// Consumes the incoming terrain on success. A paired zone snapshot replaces
    /// the zone source. An ordinary terrain snapshot retains the existing source.
    pub fn insertStreamedTerrain(self: *World, coords: ChunkCoords, terrain: *WorldChunk, subscription: u64, revision: u64, update: ?extraction_zone_stream.Update) !void {
        const id = self.layout.encodeChunkCoords(coords);
        const source = self.extraction_sources.getPtr(id);
        if (update == null and source == null) return self.insertChunk(coords, terrain.*);
        if (self.chunks.getPtr(id)) |old| if (revision < old.chunk_revision) return error.StaleChunk;
        const raw_revision = terrain.chunk_revision;
        const snapshot = if (update != null and update.? == .snapshot) update.?.snapshot else null;
        const delta = if (update != null and update.? == .delta) update.?.delta else null;
        if (snapshot) |value| {
            if (value.chunk_id != id or value.subscription_id != subscription or value.terrain_revision != raw_revision) return error.ZoneResyncRequired;
            if (source) |old| if (old.subscription_id == subscription and value.revision < old.revision) return error.StaleChunk;
        } else if (source) |old| {
            if (!old.valid or old.subscription_id != subscription or raw_revision < old.terrain_revision) return error.ZoneResyncRequired;
            if (delta) |value| try self.checkZoneDelta(id, subscription, raw_revision, old, value);
        } else if (delta != null) return error.ZoneResyncRequired;

        const claims: []extraction_zone_state.Record = if (snapshot) |value| try self.allocator.dupe(extraction_zone_state.Record, value.claims) else &.{};
        errdefer self.allocator.free(claims);
        for (claims) |*record| record.* = try self.canonicalExtractionRecord(record.*);
        if (snapshot != null) {
            try self.extraction_claims.ensureUnusedCapacity(self.allocator, 1);
            try self.extraction_sources.ensureUnusedCapacity(self.allocator, 1);
        }
        try self.chunks.ensureUnusedCapacity(self.allocator, 1);
        try self.rollbackPending();
        errdefer self.replayPending();

        if (snapshot) |value| {
            var occupied: ZoneCells = .empty;
            var capacity: WorldChunk.ZoneCapacity = .{};
            for (value.cells) |cell| {
                if (occupied.isSet(cell.index) or claims.len == 0 or
                    !cell.value.valid(self.layout.size_in_blocks) or terrain.content.getBlock(transformations.coordinates(cell.index)) != .none)
                    return error.ZoneResyncRequired;
                occupied.set(cell.index);
                capacity.add(cell.value);
            }
            try capacity.reserve(terrain, self.allocator);
            for (value.cells) |cell| terrain.applyZoneCellPrepared(cell.index, cell.value, .append);
            sortZoneTimers(terrain);
            if (self.extraction_claims.fetchRemove(id)) |entry| self.allocator.free(entry.value);
            self.extraction_claims.putAssumeCapacity(id, claims);
            for (claims) |record| self.acceptQuarryRecord(record);
            self.extraction_sources.putAssumeCapacity(id, .{ .subscription_id = subscription, .terrain_revision = raw_revision, .revision = value.revision, .occupied = occupied });
        } else {
            const previous = self.chunks.getPtr(id) orelse return error.ZoneResyncRequired;
            const old = source.?;
            // Rebase ordinary terrain independently while preserving the last
            // settled zone data, including road shapes and growth deadlines.
            try copyZoneOverlay(terrain, self.allocator, previous, &old.occupied);
            if (delta) |value| try self.writeZoneDelta(terrain, old, value);
            old.terrain_revision = raw_revision;
        }
        terrain.refreshZoneFlags();
        terrain.chunk_revision = revision;
        self.retireResolved();
        self.installChunkPrepared(coords, terrain.*);
        self.replayPending();
    }

    pub fn applyExtractionDelta(self: *World, coords: ChunkCoords, subscription: u64, revision: u64, delta: extraction_zone_stream.Delta, history: ?@import("cell_changes.zig").History) !bool {
        const id = self.layout.encodeChunkCoords(coords);
        const source = self.extraction_sources.getPtr(id) orelse return error.ZoneResyncRequired;
        const chunk = self.chunks.getPtr(id) orelse return error.ZoneResyncRequired;
        if (!source.valid or source.subscription_id != subscription or delta.chunk_id != id or delta.subscription_id != subscription) return error.ZoneResyncRequired;
        if (delta.revision <= source.revision) return false;
        try self.checkZoneDelta(id, subscription, source.terrain_revision, source, delta);
        if (delta.changes.len == 0) {
            // Metadata reuses the paired raw terrain cut. Prior zone-cell
            // deltas may already have advanced the composed chunk revision.
            for (delta.claims) |record| self.acceptQuarryRecord(record);
            source.revision = delta.revision;
            return false;
        }
        if (revision < chunk.chunk_revision) return error.ZoneResyncRequired;
        try self.rollbackPending();
        errdefer self.replayPending();
        try self.writeZoneDelta(chunk, source, delta);
        chunk.chunk_revision = revision;
        if (history) |authoritative| chunk.cell_changes = authoritative;
        self.validation_revision +%= 1;
        chunk.validation_revision = self.validation_revision;
        chunk.refreshZoneFlags();
        self.revealNeighbors(coords, chunk.flags);
        self.retireResolved();
        self.replayPending();
        self.releaseEmptyBacking(id);
        return true;
    }

    pub fn invalidateExtractionSource(self: *World, id: ChunkId) void {
        if (self.extraction_sources.getPtr(id)) |source| if (source.valid) {
            source.valid = false;
            if (self.chunks.getPtr(id)) |chunk| {
                self.validation_revision +%= 1;
                chunk.validation_revision = self.validation_revision;
            }
        };
    }

    pub fn extractionSourceValid(self: *const World, id: ChunkId) bool {
        return if (self.extraction_sources.getPtr(id)) |source| source.valid else true;
    }

    fn checkZoneDelta(self: *const World, id: ChunkId, token: u64, terrain_revision: u64, source: *const ZoneSource, delta: extraction_zone_stream.Delta) !void {
        if (delta.chunk_id != id or delta.subscription_id != token or delta.terrain_revision != terrain_revision or
            delta.base_revision != source.revision or delta.revision <= source.revision) return error.ZoneResyncRequired;
        if (delta.claims.len != 0) {
            const previous = self.extraction_claims.get(id) orelse return error.ZoneResyncRequired;
            if (previous.len != delta.claims.len) return error.ZoneResyncRequired;
            for (previous, delta.claims) |old, record| {
                if (old.id != record.id or !std.meta.eql(old.bounds, record.bounds)) return error.ZoneResyncRequired;
                _ = try self.canonicalExtractionRecord(record);
            }
        }
        var previous: ?transformations.BlockIndex = null;
        for (delta.changes) |change| {
            if (previous) |index| if (change.index <= index) return error.ZoneResyncRequired;
            previous = change.index;
            // New claims require a baseline, and excavated cells stay empty.
            if (!source.occupied.isSet(change.index)) return error.ZoneResyncRequired;
            if (change.value) |value| if (!value.valid(self.layout.size_in_blocks)) return error.ZoneResyncRequired;
        }
    }

    fn writeZoneDelta(self: *World, chunk: *WorldChunk, source: *ZoneSource, delta: extraction_zone_stream.Delta) !void {
        var capacity: WorldChunk.ZoneCapacity = .{};
        for (delta.changes) |change| {
            if (change.value) |value| capacity.add(value);
            const previous = chunk.content.getBlock(transformations.coordinates(change.index));
            if (previous == .deeprock) return error.ZoneResyncRequired;
        }
        try capacity.reserve(chunk, self.allocator);
        for (delta.claims) |record| self.acceptQuarryRecord(record);
        for (delta.changes) |change| {
            chunk.metadata.remove(change.index);
            if (change.value) |value| {
                chunk.applyZoneCellPrepared(change.index, value, .append);
            } else {
                chunk.setZoneMaterialPrepared(change.index, .none);
                source.occupied.unset(change.index);
            }
        }
        if (capacity.timers != 0) sortZoneTimers(chunk);
        source.revision = delta.revision;
    }

    fn copyZoneOverlay(terrain: *WorldChunk, allocator: std.mem.Allocator, previous: *const WorldChunk, occupied: *const ZoneCells) !void {
        var capacity: WorldChunk.ZoneCapacity = .{};
        var bits = occupied.iterator(.{});
        while (bits.next()) |index| {
            const local = transformations.coordinates(@intCast(index));
            if (terrain.content.getBlock(local) != .none) return error.ZoneResyncRequired;
            capacity.blocks = capacity.blocks or previous.content.getBlock(local) != .none;
        }
        for (previous.metadata.roads.items) |road| capacity.roads += @intFromBool(occupied.isSet(road.index));
        for (previous.metadata.constructed.items) |index| capacity.constructed += @intFromBool(occupied.isSet(index));
        for (previous.metadata.timed.events.items) |event| capacity.timers += @intFromBool(occupied.isSet(event.block));
        try capacity.reserve(terrain, allocator);
        bits = occupied.iterator(.{});
        while (bits.next()) |index| terrain.setZoneMaterialPrepared(@intCast(index), previous.content.getBlock(transformations.coordinates(@intCast(index))));
        for (previous.metadata.roads.items) |road| if (occupied.isSet(road.index)) terrain.metadata.roads.appendAssumeCapacity(road);
        for (previous.metadata.constructed.items) |index| if (occupied.isSet(index)) terrain.metadata.constructed.appendAssumeCapacity(index);
        for (previous.metadata.timed.events.items) |event| if (occupied.isSet(event.block)) terrain.metadata.timed.events.appendAssumeCapacity(event);
        if (capacity.timers != 0) sortZoneTimers(terrain);
    }

    fn sortZoneTimers(chunk: *WorldChunk) void {
        std.mem.sort(transformations.Event, chunk.metadata.timed.events.items, {}, struct {
            fn less(_: void, a: transformations.Event, b: transformations.Event) bool {
                return a.due_tick < b.due_tick or (a.due_tick == b.due_tick and a.block < b.block);
            }
        }.less);
    }

    /// Restore the current authoritative material/metadata baseline in reverse edit order.
    /// Undo records are regenerated after each snapshot, so none outlive the
    /// baseline they describe. Work is limited to sections changed by pending edits.
    fn rollbackPending(self: *World) !void {
        const Reserve = struct { roads: usize = 0, constructed: usize = 0, timers: usize = 0, crates: usize = 0, blocks: bool = false };
        var required: std.AutoHashMapUnmanaged(u32, Reserve) = .empty;
        defer required.deinit(self.allocator);
        var undo_count: usize = 0;
        for (self.pending_operations.items) |pending| {
            undo_count += pending.road_undo.items.len;
            if (pending.cell_undo) |state| {
                const coords, _ = splitBlockCoords(pending.operation.block);
                const entry = try required.getOrPut(self.allocator, self.layout.encodeChunkCoords(coords));
                if (!entry.found_existing) entry.value_ptr.* = .{};
                entry.value_ptr.roads += @intFromBool(state.road != null);
                entry.value_ptr.constructed += @intFromBool(state.constructed);
                entry.value_ptr.timers += @intFromBool(state.timed != null);
                entry.value_ptr.crates += @intFromBool(state.crate != null);
                entry.value_ptr.blocks = entry.value_ptr.blocks or state.material != .none;
            }
        }
        try self.changed_road_chunks.ensureUnusedCapacity(self.allocator, undo_count);
        var reserves = required.iterator();
        while (reserves.next()) |entry| if (self.chunks.getPtr(entry.key_ptr.*)) |chunk| {
            const need = entry.value_ptr.*;
            try chunk.metadata.reserve(self.allocator, need.roads, need.constructed, need.timers);
            try chunk.metadata.food_crates.ensureUnusedCapacity(self.allocator, need.crates);
            if (need.blocks) _ = try chunk.tryEnsureData(self.allocator);
        };

        var i = self.pending_operations.items.len;
        while (i > 0) {
            i -= 1;
            const pending = &self.pending_operations.items[i];
            for (pending.road_undo.items) |entry| {
                if (self.reader().isImmutable(.{ entry.block[0], entry.block[1], entry.block[2] })) continue;
                const coords, const local = splitBlockCoords(entry.block);
                const id = self.layout.encodeChunkCoords(coords);
                const chunk = self.chunks.getPtr(id) orelse continue;
                const road = chunk.metadata.roadPtr(transformations.index(local)) orelse continue;
                if (std.meta.eql(road.slope, entry.slope)) continue;
                road.slope = entry.slope;
                if (std.mem.indexOfScalar(u32, self.changed_road_chunks.items, id) == null)
                    self.changed_road_chunks.appendAssumeCapacity(id);
            }
            pending.road_undo.clearRetainingCapacity();
            if (pending.cell_undo) |state| {
                const coords, const local = splitBlockCoords(pending.operation.block);
                if (self.chunks.getPtr(self.layout.encodeChunkCoords(coords))) |chunk| {
                    if (!self.reader().isImmutable(.{ pending.operation.block[0], pending.operation.block[1], pending.operation.block[2] }))
                        state.restore(self.allocator, chunk, local);
                }
            }
            pending.cell_undo = null;
        }
    }

    fn replayPending(self: *World) void {
        for (self.pending_operations.items) |*pending| {
            if (pending.resolved_status != null) continue;
            self.tryApplyPending(pending, false) catch {
                self.last_edit_result = .{ .status = .resource_exhausted };
                break;
            };
        }
        self.stampRoadChanges();
        for (self.pending_operations.items) |pending| {
            const coords, _ = splitBlockCoords(pending.operation.block);
            self.releaseEmptyBacking(self.layout.encodeChunkCoords(coords));
        }
    }

    fn releaseEmptyBacking(self: *World, id: u32) void {
        if (self.chunks.getPtr(id)) |chunk| if (chunk.solid_block_count == 0 and chunk.content == .blocks) {
            chunk.content.deinit(self.allocator);
            chunk.content = .empty;
        };
    }

    fn retireResolved(self: *World) void {
        var i: usize = 0;
        while (i < self.pending_operations.items.len) {
            const pending = &self.pending_operations.items[i];
            if (pending.resolved_status == null) {
                i += 1;
                continue;
            }
            const coords, _ = splitBlockCoords(pending.operation.block);
            self.releaseEmptyBacking(self.layout.encodeChunkCoords(coords));
            pending.road_undo.deinit(self.allocator);
            pending.road_formations.deinit(self.allocator);
            _ = self.pending_operations.orderedRemove(i);
            self.pending_accounted_count = std.math.maxInt(usize);
        }
    }

    /// One ordered replay step: capture ownership, mutate material, then restore
    /// saved formations and evaluate the road transition against this exact state.
    fn tryApplyPending(self: *World, pending: *PendingOperation, stamp_material: bool) !void {
        // Predicted construction fills are an overlay of pending intentions.
        // They never write raw terrain or its provenance/timers.
        if (pending.operation.blueprint != null) return;
        if (!self.allowsOperation(pending.operation)) return;
        const coords, const local = splitBlockCoords(pending.operation.block);
        const chunk = self.chunks.getPtr(self.layout.encodeChunkCoords(coords)) orelse return;
        const before = CellState.capture(chunk, local);
        const can_apply = switch (pending.operation.action) {
            .put => before.material == .none,
            .remove => before.material != .none,
        };
        if (comptime @import("builtin").is_test) if (self.road_plan_counter) |counter| {
            counter.* += 1;
        };
        const context: roads.Context = .{ .allocator = self.allocator, .reader = self.reader(), .chunks = &self.chunks, .changed = &self.changed_road_chunks, .virtual_edit = if (can_apply) pending.operation else null, .max_plan_changes = self.pending_byte_limit / @sizeOf(roads.Undo) };
        var plan = try context.planReplay(pending.operation, before.road, pending.road_formations.items);
        defer plan.deinit(self.allocator);
        const undo_capacity = @max(pending.road_undo.capacity, plan.changes.len);
        const formed_capacity = pending.road_formations.items.len + @min(plan.changes.len, 20);
        const projected = self.pendingOperationBytes() - pending.road_undo.capacity * @sizeOf(roads.Undo) - pending.road_formations.capacity * @sizeOf(@import("road_data.zig").Slope) + undo_capacity * @sizeOf(roads.Undo) + @max(pending.road_formations.capacity, formed_capacity) * @sizeOf(@import("road_data.zig").Slope);
        if (projected > self.pending_byte_limit) return error.Capacity;
        defer self.pending_accounted_count = std.math.maxInt(usize);
        try pending.road_undo.ensureTotalCapacityPrecise(self.allocator, plan.changes.len);
        try pending.road_formations.ensureTotalCapacityPrecise(self.allocator, formed_capacity);
        try plan.reserveCommit(context);
        if (can_apply) {
            if (pending.mark_constructed and pending.operation.action == .put) try chunk.metadata.constructed.ensureUnusedCapacity(self.allocator, 1);
            _ = try chunk.prepareApply(self.allocator, local, pending.operation.action);
        }
        pending.road_undo.clearRetainingCapacity();
        for (plan.changes) |change| {
            const block: [3]u32 = .{ @intCast(change.cell[0]), @intCast(change.cell[1]), @intCast(change.cell[2]) };
            const changed_coords, const changed_local = splitBlockCoords(block);
            if (self.chunks.get(self.layout.encodeChunkCoords(changed_coords))) |changed_chunk| {
                if (changed_chunk.metadata.road(transformations.index(changed_local))) |road| pending.road_undo.appendAssumeCapacity(.{ .block = block, .slope = road.slope });
            }
            if (change.slope) |slope| {
                var seen = false;
                for (pending.road_formations.items) |formed| if (std.meta.eql(formed.high_endpoint, slope.high_endpoint) and formed.downhill == slope.downhill and formed.length == slope.length) {
                    seen = true;
                    break;
                };
                if (!seen) pending.road_formations.appendAssumeCapacity(slope);
            }
        }
        if (can_apply) {
            _ = chunk.applyPrepared(self.allocator, local, pending.operation.action);
            if (pending.operation.crate) |crate| if (pending.operation.action.replacement() == .food_crate) {
                chunk.metadata.food_crates.putAssumeCapacity(transformations.index(local), .{ .item = crate, .lifetime = 0 });
            };
            pending.cell_undo = before;
            if (pending.mark_constructed and pending.operation.action == .put) chunk.metadata.markConstructedAssumeCapacity(transformations.index(local));
            if (stamp_material) {
                self.validation_revision +%= 1;
                chunk.validation_revision = self.validation_revision;
            }
            self.revealNeighbors(coords, chunk.flags);
        }
        plan.applyPrepared(context);
    }

    fn stampRoadChanges(self: *World) void {
        for (self.changed_road_chunks.items) |id| if (self.chunks.getPtr(id)) |chunk| {
            self.validation_revision +%= 1;
            chunk.validation_revision = self.validation_revision;
        };
    }

    pub fn customShape(self: *const World, block: [3]u32) ?@import("engine").voxel_chunk.custom_block.Shape {
        const coords, const local = splitBlockCoords(block);
        if (self.extraction_sources.count() != 0 and !self.extractionSourceValid(self.layout.encodeChunkCoords(coords))) return null;
        const chunk = self.getChunk(coords) orelse return null;
        if (chunk.content.getBlock(local) != .custom) return null;
        const road = chunk.metadata.road(transformations.index(local)) orelse return null;
        return road.shape();
    }

    fn readShape(context: *anyopaque, block: [3]u32) ?@import("engine").voxel_chunk.custom_block.Shape {
        const self: *const World = @ptrCast(@alignCast(context));
        return self.customShape(block);
    }

    pub fn reader(self: *const World) block_rules.Reader {
        return .{ .layout = self.layout, .context = @constCast(self), .block_at = readBlock, .custom_shape_at = readShape, .immutable_at = immutableAt, .mutation_allowed = claimedMutationAllowed, .support_air = if (self.extraction_claims.count() == 0) null else .{ .context = self, .contains = placementAirAt, .chunk_may_contain = supportAirInChunk, .quarry_at = supportQuarryAt }, .playable_y_inset = self.playable_y_inset };
    }

    fn supportAirInChunk(context: *const anyopaque, id: ChunkId) bool {
        const self: *const World = @ptrCast(@alignCast(context));
        return if (self.extraction_claims.get(id)) |claims| claims.len != 0 else false;
    }

    fn placementAirAt(context: *const anyopaque, block: [3]u32) ?bool {
        return (supportQuarryAt(context, block) catch return null) != null;
    }

    fn supportQuarryAt(context: *const anyopaque, block: [3]u32) error{MissingData}!?extraction_zone_state.Bounds {
        const self: *const World = @ptrCast(@alignCast(context));
        const coords, _ = splitBlockCoords(block);
        const id = self.layout.encodeChunkCoords(coords);
        const claims = self.extraction_claims.get(id) orelse return null;
        // Chunks without claims retain the physical reader's availability gate.
        if (!self.chunks.contains(id) or !self.extractionSourceValid(id)) return error.MissingData;
        if (self.construction_availability) |availability|
            if (!availability.chunk_available(availability.context, id)) return error.MissingData;
        for (claims) |zone| {
            if (comptime @import("builtin").is_test) if (self.support_claim_probe_counter) |counter| {
                counter.* += 1;
            };
            if (zone.bounds.contains(self.layout.size_in_blocks[0], block)) return zone.bounds;
        }
        return null;
    }

    /// Captures the merged local logical view without treating missing blocks as
    /// air. Optimistic real edits already live in chunks and are read once.
    pub fn plannedBlock(self: *const World, block: [3]u32) ?BlockType {
        const actual = readBlock(@constCast(self), block) orelse return null;
        if (actual != .none) return actual;
        return if (self.blueprints.targetAt(block)) |target| target.material else .none;
    }

    /// Borrowed package payload. Definitions/instances are cloned exactly once;
    /// fulfillment-only packages allocate nothing and never copy a bitmap.
    /// All fallible work is finished before any target/index publication.
    pub fn applyBlueprintChanges(self: *World, changes: []const blueprint_runtime.Change) !void {
        return self.applyBlueprintChangesObserved(changes, null);
    }

    /// Reports only effective changes, in commit order, after all fallible
    /// preflight. Duplicate/unknown changes never notify the observer.
    pub fn applyBlueprintChangesObserved(self: *World, changes: []const blueprint_runtime.Change, observer: ?BlueprintChangeObserver) !void {
        var definition_count: usize = 0;
        var instance_count: usize = 0;
        for (changes) |change| switch (change) {
            .definition => definition_count += 1,
            .instance => instance_count += 1,
            .fulfill, .transfer, .complete => {},
        };
        if (definition_count == 0 and instance_count == 0) {
            for (changes) |change| switch (change) {
                .fulfill => |value| self.fulfillBlueprintObserved(value, observer),
                .transfer => |value| {
                    _ = self.blueprints.acceptTransfer(value);
                },
                .complete => |value| {
                    _ = self.blueprints.complete(value.instance_id);
                },
                else => unreachable,
            };
            return;
        }
        const old_revision = self.blueprints.revision;
        const old_maximum = self.blueprints.max_definition_id;
        var definitions: std.ArrayList(u64) = .empty;
        defer definitions.deinit(self.allocator);
        try definitions.ensureTotalCapacity(self.allocator, definition_count);
        try self.blueprints.definitions.ensureUnusedCapacity(self.allocator, @intCast(definition_count));
        errdefer {
            for (definitions.items) |id| {
                var definition = self.blueprints.definitions.fetchRemove(id).?.value;
                definition.deinit(self.allocator);
            }
            self.blueprints.revision = old_revision;
            self.blueprints.max_definition_id = old_maximum;
        }
        // Temporarily staged definitions are visible only inside this main-thread
        // call. Failure removes them before the caller can observe the state.
        for (changes) |change| if (change == .definition) {
            const value = change.definition;
            if (self.blueprints.definitions.get(value.id)) |existing| {
                if (existing.owner != value.owner or !std.mem.eql(u8, existing.name, value.name) or !std.mem.eql(u32, &existing.definition.size, &value.definition.size) or !std.mem.eql(BlockType, existing.definition.cells, value.definition.cells)) return error.ConflictingBlueprintChange;
                continue;
            }
            const copy = try value.clone(self.allocator);
            self.blueprints.definitions.putAssumeCapacity(copy.id, copy);
            self.blueprints.max_definition_id = @max(self.blueprints.max_definition_id, copy.id);
            definitions.appendAssumeCapacity(copy.id);
        };
        const StagedPublication = struct { change_index: usize, publication: blueprint_runtime.PreparedPublication };
        var publications: std.ArrayList(StagedPublication) = .empty;
        defer {
            for (publications.items) |*staged| staged.publication.deinit(self.allocator);
            publications.deinit(self.allocator);
        }
        try publications.ensureTotalCapacity(self.allocator, instance_count);
        var staged_instances: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        defer staged_instances.deinit(self.allocator);
        try staged_instances.ensureTotalCapacity(self.allocator, @intCast(instance_count));
        var fulfillments: blueprint_runtime.FulfillmentSet = .empty;
        defer fulfillments.deinit(self.allocator);
        // Shallow borrowed footprint entries; each publication clones the entries
        // it extends. Earlier fulfillments filter only the next owned clones;
        // mutating these entries would change live state or an earlier snapshot.
        var shadow: std.AutoHashMapUnmanaged(ChunkId, blueprint_runtime.ChunkIndex) = .empty;
        defer shadow.deinit(self.allocator);
        var remaining_instances = instance_count;
        for (changes, 0..) |change, change_index| switch (change) {
            .definition => {},
            .instance => |value| {
                remaining_instances -= 1;
                if (self.blueprints.instances.get(value.id)) |existing| {
                    if (existing.definition_id != value.definition_id or existing.owner != value.owner or !std.mem.eql(u32, &existing.origin, &value.origin) or existing.rotation != value.rotation) return error.ConflictingBlueprintChange;
                    continue;
                }
                if (value.id <= self.blueprints.max_instance_id) continue; // Retired replay.
                if (staged_instances.contains(value.id)) return error.ConflictingBlueprintChange;
                const saved = self.blueprints.definitions.get(value.definition_id) orelse return error.UnknownDefinition;
                for (value.box_chunks) |id| if (!shadow.contains(id)) {
                    if (self.blueprints.chunks.get(id)) |index| try shadow.put(self.allocator, id, index);
                };
                var copy = try value.clone(self.allocator);
                const publication = blueprint_runtime.buildPublication(self.allocator, self.layout, saved.definition, copy, &shadow, &fulfillments) catch |err| {
                    copy.deinit(self.allocator);
                    return err;
                };
                staged_instances.putAssumeCapacity(value.id, publications.items.len);
                publications.appendAssumeCapacity(.{ .change_index = change_index, .publication = publication });
                var staged = publication.chunks.iterator();
                while (staged.next()) |entry| try shadow.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*);
            },
            .transfer, .complete => {},
            .fulfill => |value| {
                if (remaining_instances == 0 or fulfillments.contains(value)) continue;
                const instance = if (staged_instances.get(value.instance_id)) |slot|
                    publications.items[slot].publication.instance
                else
                    self.blueprints.instances.get(value.instance_id) orelse continue;
                if (!instance.active) continue;
                const saved = self.blueprints.definitions.get(instance.definition_id) orelse continue;
                if (value.cell_index >= saved.definition.cells.len or saved.definition.cells[value.cell_index] == .none or instance.isFulfilled(value.cell_index)) continue;
                const cell = blueprint_runtime.worldCell(self.layout, instance.origin, saved.definition.size, instance.rotation, blueprint.cellAtIndex(saved.definition.size, value.cell_index)) orelse continue;
                const coords, _ = splitBlockCoords(cell);
                const id = self.layout.encodeChunkCoords(coords);
                const index = shadow.get(id) orelse self.blueprints.chunks.get(id) orelse continue;
                const target = index.lookup.get(cell) orelse continue;
                if (target.instance_id != value.instance_id or target.cell_index != value.cell_index) continue;
                try fulfillments.put(self.allocator, value, {});
            },
        };
        try self.blueprints.instances.ensureUnusedCapacity(self.allocator, @intCast(publications.items.len));
        try self.blueprints.chunks.ensureUnusedCapacity(self.allocator, shadow.count());
        try self.blueprints.cleanup_queue.ensureTotalCapacity(self.allocator, self.blueprints.cleanup_queue.items.len + self.blueprints.instances.count() + publications.items.len);
        self.blueprints.layout = self.layout;
        // Commit the same order used to prepare immutable snapshots. In
        // particular, A's fulfillment must update A before B replaces its cell.
        var next_publication: usize = 0;
        for (changes, 0..) |change, change_index| switch (change) {
            .definition => {},
            .instance => {
                if (next_publication < publications.items.len and publications.items[next_publication].change_index == change_index) {
                    const publication = &publications.items[next_publication].publication;
                    self.blueprints.publishPublication(publication);
                    if (observer) |notify| notify.instance_published(notify.context, publication.instance.box_chunks);
                    next_publication += 1;
                }
            },
            .fulfill => |value| self.fulfillBlueprintObserved(value, observer),
            .transfer => |value| {
                _ = self.blueprints.acceptTransfer(value);
            },
            .complete => |value| {
                _ = self.blueprints.complete(value.instance_id);
            },
        };
        if (definitions.items.len != 0) self.blueprints.revision +%= 1;
    }

    fn fulfillBlueprintObserved(self: *World, value: blueprint_runtime.Fulfill, observer: ?BlueprintChangeObserver) void {
        const notify = observer orelse {
            _ = self.blueprints.fulfill(self.layout, value);
            return;
        };
        const instance = self.blueprints.instances.get(value.instance_id) orelse return;
        const saved = self.blueprints.definitions.get(instance.definition_id) orelse return;
        if (value.cell_index >= saved.definition.cells.len) return;
        const cell = blueprint_runtime.worldCell(self.layout, instance.origin, saved.definition.size, instance.rotation, blueprint.cellAtIndex(saved.definition.size, value.cell_index)) orelse return;
        if (self.blueprints.fulfill(self.layout, value)) notify.fulfilled(notify.context, cell);
    }

    fn immutableAt(context: *anyopaque, block: [3]u32) bool {
        const self: *const World = @ptrCast(@alignCast(context));
        return if (self.immutable_floor) |floor| floor.contains(block) else false;
    }

    fn allowsOperation(self: *const World, operation: BlockOperation) bool {
        const material = operation.action.replacement();
        if (mutation_guard.validateWrites(self.reader(), &.{.{ .block = operation.block, .material = material }}) != null) return false;
        if (operation.action == .remove and self.blueprints.boxAt(self.layout, operation.block) != null) return false;
        if (self.blueprints.targetAt(operation.block)) |target| {
            const identity = operation.blueprint orelse return false;
            if (operation.action != .put or identity.instance_id != target.instance_id or identity.cell_index != target.cell_index) return false;
        } else if (operation.blueprint != null) return false;
        if (operation.action == .remove) {
            const existing = self.reader().get(.{ operation.block[0], operation.block[1], operation.block[2] }) orelse return false;
            if (existing != .none and existing.miningPolicy() == .forbidden) return false;
        }
        return true;
    }

    /// Only a performance hint changes locally. No command or revision is needed: the
    /// service independently reveals these neighbors when it commits the block operation.
    fn revealNeighbors(self: *World, coords: ChunkCoords, flags: ChunkFlags) void {
        for (std.enums.values(Side)) |side| {
            if (flags.getSideSolidness(side)) continue;
            const neighbor_coords = adjacentChunk(self.layout, coords, side) orelse continue;
            if (self.chunks.getPtr(self.layout.encodeChunkCoords(neighbor_coords))) |neighbor| {
                neighbor.flags.is_unreachable = false;
            }
        }
    }

    /// Retire both successful and failed commands before incorporating their snapshot.
    pub fn acknowledgeOperation(self: *World, request_id: u64) void {
        self.acknowledgeOperationResult(request_id, .success);
    }

    pub fn acknowledgeOperationResult(self: *World, request_id: u64, status: OperationStatus) void {
        for (self.pending_operations.items, 0..) |*pending, i| {
            if (pending.request_id == request_id) {
                if (status != .success) {
                    pending.resolved_status = status;
                    self.rollbackPending() catch {
                        self.last_edit_result = .{ .status = .resource_exhausted };
                        return;
                    };
                    const coords, _ = splitBlockCoords(pending.operation.block);
                    if (self.chunks.getPtr(self.layout.encodeChunkCoords(coords))) |chunk| {
                        self.validation_revision +%= 1;
                        chunk.validation_revision = self.validation_revision;
                    }
                }
                // The service acknowledges this client's commands in submission
                // order. An accepted prefix is the new baseline; later commands'
                // cell/section undo already includes its effects.
                pending.road_undo.deinit(self.allocator);
                pending.road_formations.deinit(self.allocator);
                _ = self.pending_operations.orderedRemove(i);
                self.pending_accounted_count = std.math.maxInt(usize);
                if (status != .success) self.replayPending();
                return;
            }
        }
    }

    /// Submitted operations survive eviction until acknowledged. Their results must never
    /// resurrect an evicted chunk; the subscription token decides whether to accept the data.
    pub fn removeChunk(self: *World, coords: ChunkCoords) void {
        const id = self.layout.encodeChunkCoords(coords);
        self.chunks.fetchRemove(id).?.value.deinit(self.allocator);
        self.forgetExtractionClaims(id);
    }

    pub fn getChunk(self: *const World, coords: ChunkCoords) ?WorldChunk {
        inline for (0..3) |axis| std.debug.assert(coords[axis] >= 0 and coords[axis] < self.layout.size_in_chunks[axis]);
        return self.chunks.get(self.layout.encodeChunkCoords(coords));
    }

    pub fn placedFood(self: *const World, block: [3]u32) ?food.CrateState {
        const coords, const local = splitBlockCoords(block);
        const chunk = self.chunks.getPtr(self.layout.encodeChunkCoords(coords)) orelse return null;
        return if (chunk.metadata.food_crates.get(transformations.index(local))) |crate| crate.item else null;
    }

    pub fn ensureChunkData(self: *World, coords: ChunkCoords) *WorldChunkData {
        return self.chunks.getPtr(self.layout.encodeChunkCoords(coords)).?.ensureData(self.allocator);
    }

    /// Packed goods have movement/target identity without becoming material for
    /// support, capture, transformations, or construction handback.
    pub fn warehouseOccupancy(self: *const World, block: [3]u32) @import("warehouse_client.zig").Occupancy {
        const coords, _ = splitBlockCoords(block);
        return self.warehouses.occupancy(self.layout.encodeChunkCoords(coords), self.layout.size_in_blocks[0], block);
    }

    pub fn workbenchOccupancy(self: *const World, block: [3]u32) @import("workbench_client.zig").Occupancy {
        const coords, _ = splitBlockCoords(block);
        return self.workbenches.occupancy(self.layout, self.layout.encodeChunkCoords(coords), block);
    }

    pub fn logPilesInChunk(self: *const World, id: ChunkId) []const log_pile.Record {
        return if (self.log_piles.get(id)) |source| source.records else &.{};
    }

    pub fn logPileAt(self: *const World, block: [3]u32) ?log_pile.Instance {
        const coords, _ = splitBlockCoords(block);
        for (self.logPilesInChunk(self.layout.encodeChunkCoords(coords))) |record| {
            if (record.occupies(self.layout.size_in_blocks, block)) return record.identity;
        }
        return null;
    }

    pub fn logPileClaims(self: *const World, block: [3]u32) bool {
        const coords, _ = splitBlockCoords(block);
        for (self.logPilesInChunk(self.layout.encodeChunkCoords(coords))) |record| {
            if (record.occupies(self.layout.size_in_blocks, block) or record.protectsSupport(self.layout.size_in_blocks, block)) return true;
        }
        return false;
    }

    pub fn installLogPiles(self: *World, id: ChunkId, token: u64, revision: u64, records: []const log_pile.Record) !bool {
        const old = self.log_piles.get(id);
        if (old) |source| {
            if (token < source.subscription_id or (token == source.subscription_id and revision <= source.revision)) return false;
        } else if (revision == 0 and records.len == 0) return false;
        if (old) |source| if (source.records.len == records.len) {
            const unchanged = for (source.records, records) |a, b| {
                if (!std.meta.eql(a, b)) break false;
            } else true;
            if (unchanged) {
                self.log_piles.putAssumeCapacity(id, .{ .subscription_id = token, .revision = revision, .records = source.records });
                return false;
            }
        };

        if (old == null and records.len == 0) {
            try self.log_piles.put(self.allocator, id, .{ .subscription_id = token, .revision = revision, .records = &.{} });
            return false;
        }

        const copy = try self.allocator.dupe(log_pile.Record, records);
        errdefer self.allocator.free(copy);
        try self.log_piles.ensureUnusedCapacity(self.allocator, @intFromBool(old == null));
        const rebase = for (self.pending_operations.items) |pending| {
            const coords, _ = splitBlockCoords(pending.operation.block);
            if (self.layout.encodeChunkCoords(coords) == id) break true;
        } else false;
        if (rebase) try self.rollbackPending();
        self.log_piles.putAssumeCapacity(id, .{ .subscription_id = token, .revision = revision, .records = copy });
        if (old) |source| self.allocator.free(source.records);
        if (self.chunks.getPtr(id)) |chunk| {
            self.validation_revision +%= 1;
            chunk.validation_revision = self.validation_revision;
        }
        if (rebase) self.replayPending();
        return true;
    }

    pub fn forgetLogPiles(self: *World, id: ChunkId) void {
        if (self.log_piles.fetchRemove(id)) |entry| self.allocator.free(entry.value.records);
    }

    pub fn livingTrunkAt(self: *const World, block: [3]u32) ?@import("tree_felling.zig").Target {
        if (self.physicalBlock(block) != .living_trunk) return null;
        const coords, _ = splitBlockCoords(block);
        const chunk = self.getChunk(coords) orelse return null;
        const member = chunk.metadata.trees.memberAt(self.layout, block, .trunk) orelse return null;
        return .{ .hit = block, .instance = member.trunk.instance(), .variant = member.trunk.descriptor.variant };
    }

    /// Resolve a visible plant or crown from its own chunk, even if its root
    /// is outside the client's loaded blocks. Shared leaves choose one crown
    /// in root order for inspection and retain their existing mining behavior.
    pub fn livingTreeAt(self: *const World, block: [3]u32) ?@import("tree_ownership.zig").Record {
        const role: @import("tree_shapes.zig").Role = switch (self.physicalBlock(block) orelse return null) {
            .sapling => .sapling,
            .living_trunk => .trunk,
            .leaves => .leaf,
            else => return null,
        };
        const coords, _ = splitBlockCoords(block);
        const chunk = self.getChunk(coords) orelse return null;
        const size = self.layout.size_in_blocks;
        var best: ?@import("tree_ownership.zig").Record = null;
        for (chunk.metadata.trees.entries.items) |tree| {
            if (tree.descriptor.roleAt(size, block[0], block[1], block[2]) != role) continue;
            if (role != .leaf) return tree;
            if (best == null or std.mem.order(u32, &tree.descriptor.root, &best.?.descriptor.root) == .lt) best = tree;
        }
        return best;
    }

    pub fn gathererAt(self: *const World, block: [3]u32) ?@import("gatherer_stream.zig").Snapshot {
        const coords, const local = splitBlockCoords(block);
        return self.gatherers.at(self.layout.encodeChunkCoords(coords), local);
    }

    pub fn installExtractionClaims(self: *World, id: ChunkId, records: []const @import("extraction_zone_state.zig").Record) !void {
        const previous = self.extraction_claims.get(id) orelse &.{};
        for (records) |record| _ = try self.canonicalExtractionRecord(record);
        if (records.len <= previous.len) {
            for (records) |record| self.acceptQuarryRecord(record);
            return;
        }
        const copy = try self.allocator.dupe(@import("extraction_zone_state.zig").Record, records);
        errdefer self.allocator.free(copy);
        for (copy) |*record| record.* = try self.canonicalExtractionRecord(record.*);
        try self.extraction_claims.put(self.allocator, id, copy);
        self.allocator.free(previous);
        for (copy) |record| self.acceptQuarryRecord(record);
        if (self.chunks.getPtr(id)) |chunk| {
            self.validation_revision +%= 1;
            chunk.validation_revision = self.validation_revision;
        }
    }

    pub fn quarryRecord(self: *const World, id: u64) ?extraction_zone_state.Record {
        if (comptime @import("builtin").is_test) {
            if (self.quarry_record_scan_counter) |counter| counter.* += 1;
        }
        var result: ?extraction_zone_state.Record = null;
        var claims = self.extraction_claims.valueIterator();
        while (claims.next()) |records| for (records.*) |record| {
            if (record.id == id and (result == null or record.mode_revision > result.?.mode_revision)) result = record;
        };
        return result;
    }

    fn canonicalExtractionRecord(self: *const World, record: extraction_zone_state.Record) !extraction_zone_state.Record {
        if (record.id == 0 or record.mode_revision == 0) return error.ZoneResyncRequired;
        const known = self.quarryRecord(record.id) orelse return record;
        if (!std.meta.eql(record.bounds, known.bounds) or (record.mode_revision == known.mode_revision and record.enabled != known.enabled)) return error.ZoneResyncRequired;
        return if (known.mode_revision > record.mode_revision) known else record;
    }

    /// Update only already referenced claims. A late result cannot revive an
    /// evicted quarry or let an older chunk overwrite a newer observed mode.
    pub fn acceptQuarryRecord(self: *World, record: extraction_zone_state.Record) void {
        var claims = self.extraction_claims.valueIterator();
        while (claims.next()) |records| for (@constCast(records.*)) |*known| {
            if (known.id == record.id and std.meta.eql(known.bounds, record.bounds) and record.mode_revision > known.mode_revision) {
                known.enabled = record.enabled;
                known.mode_revision = record.mode_revision;
            }
        };
    }

    pub fn forgetExtractionClaims(self: *World, id: ChunkId) void {
        if (self.extraction_claims.fetchRemove(id)) |entry| self.allocator.free(entry.value);
        _ = self.extraction_sources.remove(id);
    }

    fn claimedMutationAllowed(context: *anyopaque, block: [3]u32, replacement: BlockType) ?block_rules.Failure {
        const self: *const World = @ptrCast(@alignCast(context));
        const coords, _ = splitBlockCoords(block);
        const id = self.layout.encodeChunkCoords(coords);
        const cell: block_rules.Cell = .{ block[0], block[1], block[2] };
        for (self.logPilesInChunk(id)) |record| {
            if (record.occupies(self.layout.size_in_blocks, block)) return .{ .reason = .would_invalidate_structure, .subject = cell };
            if (!replacement.canSupportPallet() and record.protectsSupport(self.layout.size_in_blocks, block))
                return .{ .reason = .would_remove_support, .subject = cell };
        }
        if (replacement != .none) {
            for (self.extraction_claims.get(id) orelse &.{}) |zone| {
                if (!zone.bounds.contains(self.layout.size_in_blocks[0], block)) continue;
                // Timers and road shape changes can update an occupied cell.
                const existing = self.physicalBlock(block) orelse return .{ .reason = .missing_data, .subject = .{ block[0], block[1], block[2] } };
                if (existing == .none) return .{ .reason = .extraction_zone_claim, .subject = .{ block[0], block[1], block[2] } };
                break;
            }
        }
        if (self.warehouses.claimed(id, self.layout.size_in_blocks[0], block)) {
            const before = self.physicalBlock(block) orelse return .{ .reason = .missing_data, .subject = .{ block[0], block[1], block[2] } };
            if (before != replacement) return .{ .reason = .warehouse_claim, .subject = .{ block[0], block[1], block[2] } };
        }
        if (self.workbenches.blocksMutation(id, self.layout.size_in_blocks[0], block, replacement))
            return .{ .reason = .workbench_claim, .subject = .{ block[0], block[1], block[2] } };
        const above = [3]u32{ block[0], block[1], block[2] + 1 };
        if (replacement == .none and above[2] < self.layout.size_in_blocks[2]) {
            const above_coords, const above_local = splitBlockCoords(above);
            if (self.chunks.getPtr(self.layout.encodeChunkCoords(above_coords))) |chunk| {
                const material = chunk.content.getBlock(above_local);
                if ((material == .living_trunk or material == .sapling) and chunk.metadata.trees.rootAt(above) != null)
                    return .{ .reason = .would_remove_support, .subject = cell };
            }
        }
        if (self.gathererAt(block) != null or (above[2] < self.layout.size_in_blocks[2] and self.gathererAt(above) != null)) {
            const before = self.physicalBlock(block) orelse return .{ .reason = .missing_data, .subject = .{ block[0], block[1], block[2] } };
            if (before != replacement) return .{ .reason = .gatherer_claim, .subject = .{ block[0], block[1], block[2] } };
        }
        return null;
    }

    pub fn isBlockSolid(self: *const World, block: [3]u32) ChunkNotReceivedError!bool {
        return (self.physicalBlock(block) orelse return error.ChunkNotReceived) != .none;
    }

    pub fn hasPendingSurfaceDependency(self: *const World, coords: ChunkCoords) bool {
        for (self.pending_operations.items) |pending| {
            for (pending.road_undo.items) |entry| {
                const road_coords, _ = splitBlockCoords(entry.block);
                if (@reduce(.And, road_coords == coords)) return true;
            }
            const changed, const local = splitBlockCoords(pending.operation.block);
            if (@reduce(.And, changed == coords)) return true;
            for (std.enums.values(Side)) |side| {
                const i = @backingInt(side);
                if (local[i / 2] != (if (i % 2 == 0) @as(u5, 0) else CHUNK_SIZE - 1)) continue;
                const neighbor = adjacentChunk(self.layout, changed, side) orelse continue;
                if (@reduce(.And, neighbor == coords)) return true;
            }
        }
        return false;
    }

    fn readBlock(context: *anyopaque, block: [3]u32) ?BlockType {
        const self: *const World = @ptrCast(@alignCast(context));
        if (comptime @import("builtin").is_test) if (self.physical_read_counter) |counter| {
            counter.* += 1;
        };
        return self.physicalBlock(block);
    }

    /// Effective material is distinct from raw terrain and from planned support.
    /// Unknown discovery never authorizes movement or mutation through base air.
    pub fn physicalBlock(self: *const World, block: [3]u32) ?BlockType {
        const coords, const local = splitBlockCoords(block);
        const id = self.layout.encodeChunkCoords(coords);
        if (self.extraction_sources.count() != 0 and !self.extractionSourceValid(id)) return null;
        if (self.construction_availability) |availability| {
            if (!availability.chunk_available(availability.context, id)) return null;
        }
        // Display retention may keep several completed sources at a cell now
        // owned by a newer site. Only the current target can select its physical
        // source, including terrain handback received before lifecycle progress.
        const current = self.blueprints.memberAt(block);
        var terrain_owned = false;
        for (self.blueprints.chunkInstances(id)) |instance_id| {
            if (current) |member| if (instance_id != member.target.instance_id) continue;
            const instance = self.blueprints.instances.get(instance_id) orelse return null;
            const definition = self.blueprints.definitions.get(instance.definition_id) orelse return null;
            const index = blueprint_runtime.definitionIndex(self.layout, instance.origin, definition.definition.size, instance.rotation, block) orelse continue;
            if (definition.definition.cells[index] == .none) continue;
            if (self.construction_terrain_owner) |owner| if (owner.terrain_revision(owner.context, id, instance.id, instance.lifetime)) |revision| {
                const chunk = self.getChunk(coords) orelse return null;
                if (chunk.chunk_revision < revision) return null;
                terrain_owned = true;
            };
            const group_slot = instance.groupIndex(id) orelse return null;
            const group = instance.target_groups[group_slot];
            if (group.transferred) {
                const chunk = self.getChunk(coords) orelse return null;
                if (chunk.chunk_revision < group.terrain_revision) return null;
            }
        }
        // Without an active target, every retained matching source still
        // certifies a minimum terrain version before raw data can be used.
        if (terrain_owned) return (self.getChunk(coords) orelse return null).content.getBlock(local);
        for (self.pending_operations.items) |pending| {
            if (pending.resolved_status != null or pending.operation.blueprint == null or !std.mem.eql(u32, &pending.operation.block, &block)) continue;
            const target = self.blueprints.targetAt(block) orelse continue;
            const intent = pending.operation.blueprint.?;
            if (target.instance_id == intent.instance_id and target.cell_index == intent.cell_index)
                return target.material;
        }
        switch (self.blueprints.physicalAt(block)) {
            .unknown => return null,
            .material => |material| return material,
            .unowned => {},
        }
        const chunk = self.getChunk(coords) orelse return null;
        return chunk.content.getBlock(local);
    }

    pub fn applyConstructionSnapshot(self: *World, snapshot: construction_stream.Snapshot) !void {
        const identity = snapshot.identity;
        if (identity.kind != .construction or identity.id != snapshot.id or identity.lifetime != snapshot.lifetime) return error.ConflictingSnapshot;
        if (self.blueprints.instances.get(snapshot.id)) |old| {
            if (old.lifetime != snapshot.lifetime) return error.ConflictingSnapshot;
            if (snapshot.revision <= old.revision) return;
        }
        const definition = self.blueprints.definitions.get(snapshot.definition_id) orelse return error.UnknownDefinition;
        var copy = try snapshot.toInstance(self.allocator);
        var prepared = blueprint_runtime.buildSnapshotPublication(self.allocator, self.layout, definition.definition, copy, &self.blueprints) catch |err| {
            copy.deinit(self.allocator);
            return err;
        };
        defer prepared.deinit(self.allocator);
        try self.blueprints.reserveSnapshotPublication(self.allocator, self.layout, &prepared);
        self.blueprints.publishSnapshotPublication(&prepared);
        self.validation_revision +%= 1;
    }

    pub fn previewOperation(self: *const World, operation: BlockOperation) EditResult {
        if (comptime @import("builtin").is_test) if (self.preview_call_counter) |counter| {
            counter.* += 1;
        };
        operation.validate(self.layout);
        if (operation.action.replacement() == .food_crate and
            (operation.crate == null or !operation.crate.?.crate.isValid()))
            return .{ .status = .inventory_mismatch };
        if (operation.blueprint != null) return validateBlueprintFulfillment(self.reader(), &self.blueprints, operation);
        if (comptime @import("builtin").is_test) if (self.ordinary_preview_counter) |counter| {
            counter.* += 1;
        };
        // A local snapshot cannot know whether distant zone cells still occupy
        // a higher layer. Predict known quarry sources without a support search;
        // the service alone selects top-layer admission or the lower-layer proof.
        const quarry_prediction = self.predictQuarryRemoval(operation);
        const collect = operation.action == .remove and !quarry_prediction;
        const cells: []const block_rules.Cell = if (collect)
            tryCollectConstructed(self.allocator, self.layout, &self.chunks, operation.block) catch return .{ .status = .resource_exhausted }
        else
            &.{};
        defer if (collect) self.allocator.free(cells);
        var result = if (quarry_prediction)
            validateExtractionSource(self.reader(), &self.blueprints, operation)
        else
            validateCompletedEdit(self.allocator, self.reader(), &self.blueprints, cells, operation);
        if (result.status != .success) return result;
        if (result.mined_type == .food_crate)
            result.mined_crate = self.placedFood(operation.block) orelse return .{ .status = .missing_data };
        const coords, const local = splitBlockCoords(operation.block);
        const chunk = self.chunks.get(self.layout.encodeChunkCoords(coords)) orelse return .{ .status = .missing_data };
        var changed: std.ArrayList(u32) = .empty;
        defer changed.deinit(self.allocator);
        const context: roads.Context = .{ .allocator = self.allocator, .reader = self.reader(), .chunks = @constCast(&self.chunks), .changed = &changed, .virtual_edit = operation, .max_plan_changes = self.pending_byte_limit / @sizeOf(roads.Undo) };
        var plan = context.planAfterEdit(operation, chunk.metadata.road(transformations.index(local))) catch return .{ .status = .resource_exhausted };
        defer plan.deinit(self.allocator);
        return result;
    }

    fn predictQuarryRemoval(self: *const World, operation: BlockOperation) bool {
        if (operation.action != .remove) return false;
        const bounds = (supportQuarryAt(self, operation.block) catch return false) orelse return false;
        var above = operation.block;
        above[2] += 1;
        if (bounds.contains(self.layout.size_in_blocks[0], above)) {
            // A known occupied cell above proves this is a lower-layer edit.
            // An absent snapshot cannot establish that: defer the global layer
            // decision to authority instead of refusing a valid top removal.
            if (self.physicalBlock(above)) |material| if (material != .none) return false;
        }
        return true;
    }

    fn constructionReadRevision(self: *const World) u64 {
        return if (self.construction_availability) |availability| availability.read_revision(availability.context) else 0;
    }

    pub fn validationWindow(self: *const World, target: [3]u32) ValidationWindow {
        var window: ValidationWindow = .{ .chunks = validationChunks(self.layout, target), .blueprint_revision = self.blueprints.revision, .construction_read_revision = self.constructionReadRevision(), .warehouse_revision = self.warehouses.revision, .workbench_revision = self.workbenches.revision, .gatherer_claim_revision = self.gatherers.claim_revision };
        for (window.chunks.ids[0..window.chunks.count], 0..) |id, i|
            window.revisions[i] = if (self.chunks.get(id)) |chunk| chunk.validation_revision else null;
        return window;
    }

    /// Gameplay entry point. Preview and authority use the same rules; unknown client
    /// dependencies produce missing_data rather than being interpreted as empty cells.
    pub fn pendingOperationBytes(self: *const World) usize {
        var dynamic = self.pending_dynamic_bytes;
        if (self.pending_accounted_count != self.pending_operations.items.len) {
            dynamic = 0;
            for (self.pending_operations.items) |pending| dynamic += pending.road_undo.capacity * @sizeOf(roads.Undo) + pending.road_formations.capacity * @sizeOf(@import("road_data.zig").Slope);
        }
        return self.pending_operations.capacity * @sizeOf(PendingOperation) + dynamic;
    }

    pub fn canQueueOperation(self: *World) bool {
        if (self.pending_accounted_count != self.pending_operations.items.len) {
            self.pending_dynamic_bytes = self.pendingOperationBytes() - self.pending_operations.capacity * @sizeOf(PendingOperation);
            self.pending_accounted_count = self.pending_operations.items.len;
        }
        return self.pending_operations.items.len < self.pending_operation_limit and self.pendingOperationBytes() < self.pending_byte_limit;
    }

    pub fn tryOperation(self: *World, operation: BlockOperation) EditResult {
        if (!self.canQueueOperation()) {
            const rejected: EditResult = .{ .status = .resource_exhausted };
            self.last_edit_result = rejected;
            return rejected;
        }
        const result = self.previewOperation(operation);
        self.last_edit_result = result;
        if (result.status != .success) return result;
        const status = self.enqueueOptimistic(operation, operation.action == .put) catch .resource_exhausted;
        if (status != .success) {
            const rejected: EditResult = .{ .status = status };
            self.last_edit_result = rejected;
            return rejected;
        }
        return result;
    }

    /// Prepare every allocation and road section change before mutating any
    /// optimistic block, metadata, flag, stamp, or pending command contents.
    fn enqueueOptimistic(self: *World, operation: BlockOperation, mark_constructed: bool) !OperationStatus {
        operation.validate(self.layout);
        if (operation.blueprint != null) return self.enqueueBlueprintFulfillment(operation);
        if (!self.allowsOperation(operation)) return .constraint_violation;
        if (!self.canQueueOperation()) return error.Capacity;
        const coords, const local = splitBlockCoords(operation.block);
        const id = self.layout.encodeChunkCoords(coords);
        const chunk = self.chunks.getPtr(id) orelse return .missing_data;
        const existing = chunk.content.getBlock(local);
        if (operation.action == .put and existing != .none) return .already_exists;
        if (operation.action == .remove and existing == .none) return .already_removed;
        const before = CellState.capture(chunk, local);
        if (comptime @import("builtin").is_test) if (self.road_plan_counter) |counter| {
            counter.* += 1;
        };
        const context: roads.Context = .{ .allocator = self.allocator, .reader = self.reader(), .chunks = &self.chunks, .changed = &self.changed_road_chunks, .virtual_edit = operation, .max_plan_changes = self.pending_byte_limit / @sizeOf(roads.Undo) };
        var plan = try context.planAfterEdit(operation, before.road);
        defer plan.deinit(self.allocator);
        const planned_pending_capacity = @max(self.pending_operations.capacity, self.pending_operations.items.len + 1);
        const predicted_bytes = self.pendingOperationBytes() - self.pending_operations.capacity * @sizeOf(PendingOperation) + planned_pending_capacity * @sizeOf(PendingOperation) + plan.changes.len * @sizeOf(roads.Undo) + @as(usize, @min(plan.changes.len, 20)) * @sizeOf(@import("road_data.zig").Slope);
        if (predicted_bytes > self.pending_byte_limit) return error.Capacity;
        var pending: PendingOperation = .{ .operation = operation, .cell_undo = before, .mark_constructed = mark_constructed };
        errdefer {
            pending.road_undo.deinit(self.allocator);
            pending.road_formations.deinit(self.allocator);
        }
        try pending.road_undo.ensureTotalCapacityPrecise(self.allocator, plan.changes.len);
        try pending.road_formations.ensureTotalCapacityPrecise(self.allocator, @min(plan.changes.len, 20));
        for (plan.changes) |change| {
            const block: [3]u32 = .{ @intCast(change.cell[0]), @intCast(change.cell[1]), @intCast(change.cell[2]) };
            const changed_coords, const changed_local = splitBlockCoords(block);
            if (self.chunks.get(self.layout.encodeChunkCoords(changed_coords))) |changed_chunk| {
                if (changed_chunk.metadata.road(transformations.index(changed_local))) |road|
                    pending.road_undo.appendAssumeCapacity(.{ .block = block, .slope = road.slope });
            }
            if (change.slope) |slope| {
                var seen = false;
                for (pending.road_formations.items) |formed| {
                    if (std.meta.eql(formed.high_endpoint, slope.high_endpoint) and formed.downhill == slope.downhill and formed.length == slope.length) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) pending.road_formations.appendAssumeCapacity(slope);
            }
        }
        const next_capacity = @max(self.pending_operations.capacity, self.pending_operations.items.len + 1);
        const retained = self.pendingOperationBytes() - self.pending_operations.capacity * @sizeOf(PendingOperation) + next_capacity * @sizeOf(PendingOperation) + pending.road_undo.capacity * @sizeOf(roads.Undo) + pending.road_formations.capacity * @sizeOf(@import("road_data.zig").Slope);
        if (retained > self.pending_byte_limit) return error.Capacity;
        try self.pending_operations.ensureTotalCapacityPrecise(self.allocator, self.pending_operations.items.len + 1);
        try plan.reserveCommit(context);
        if (mark_constructed) try chunk.metadata.constructed.ensureUnusedCapacity(self.allocator, 1);
        const status = try chunk.prepareApply(self.allocator, local, operation.action);
        std.debug.assert(status == .success);
        // All remaining operations are allocation-free.
        _ = chunk.applyPrepared(self.allocator, local, operation.action);
        if (operation.action.replacement() == .food_crate) {
            chunk.metadata.food_crates.putAssumeCapacity(transformations.index(local), .{ .item = operation.crate.?, .lifetime = 0 });
        }
        if (mark_constructed) chunk.metadata.markConstructedAssumeCapacity(transformations.index(local));
        plan.applyPrepared(context);
        self.validation_revision +%= 1;
        chunk.validation_revision = self.validation_revision;
        self.revealNeighbors(coords, chunk.flags);
        self.pending_operations.appendAssumeCapacity(pending);
        self.pending_dynamic_bytes += pending.road_undo.capacity * @sizeOf(roads.Undo) + pending.road_formations.capacity * @sizeOf(@import("road_data.zig").Slope);
        self.pending_accounted_count = self.pending_operations.items.len;
        self.stampRoadChanges();
        return .success;
    }

    fn enqueueBlueprintFulfillment(self: *World, operation: BlockOperation) !OperationStatus {
        const coords, _ = splitBlockCoords(operation.block);
        const chunk = self.chunks.getPtr(self.layout.encodeChunkCoords(coords)) orelse return .missing_data;
        const capacity = @max(self.pending_operations.capacity, self.pending_operations.items.len + 1);
        if (self.pendingOperationBytes() - self.pending_operations.capacity * @sizeOf(PendingOperation) + capacity * @sizeOf(PendingOperation) > self.pending_byte_limit) return error.Capacity;
        try self.pending_operations.ensureTotalCapacityPrecise(self.allocator, self.pending_operations.items.len + 1);
        self.pending_operations.appendAssumeCapacity(.{ .operation = operation });
        self.pending_accounted_count = self.pending_operations.items.len;
        self.validation_revision +%= 1;
        chunk.validation_revision = self.validation_revision;
        return .success;
    }

    /// Low-level fixture/replay helper uses the same bounded failure-safe
    /// admission. Gameplay additionally performs placement validation.
    pub fn setBlockUnchecked(self: *World, block: [3]u32, block_type: BlockType) void {
        const operation: BlockOperation = .{ .block = block, .action = if (block_type == .none) .remove else .{ .put = block_type } };
        const status = self.enqueueOptimistic(operation, false) catch .resource_exhausted;
        if (status == .resource_exhausted) self.last_edit_result = .{ .status = status };
    }

    pub fn setBlock(self: *World, block: [3]u32, block_type: BlockType) EditResult {
        return self.tryOperation(.{ .block = block, .action = if (block_type == .none) .remove else .{ .put = block_type } });
    }
};

fn insertGeneratedChunks(
    world: *World,
    generator: world_generator.WorldGenerator,
    column: @Vector(2, i32),
    z_start: i32,
    z_end: i32,
) !void {
    var prepared = try generator.prepare(world.allocator, world.layout);
    defer prepared.deinit(world.allocator);
    const column_generator = world_generator.ColumnGenerator.init(&prepared, column);
    var z = z_start;
    while (z < z_end) : (z += 1) {
        try world.insertChunk(.{ column[0], column[1], z }, column_generator.generateChunk(world.allocator, z));
    }
}

test "normalized signed chunk coordinates round-trip through the shared storage ID" {
    const coords = test_layout.normalizeChunkCoords(.{ -1, 20, 3 }).?;
    const id = test_layout.encodeChunkCoords(coords);
    try std.testing.expectEqual(test_layout.encodeChunkId(WORLD_SIZE[0] - 1, 20, 3), id);
    try std.testing.expectEqual(coords, test_layout.decodeChunkId(id));
    try std.testing.expectEqual(ChunkCoords{ 0, 20, 3 }, adjacentChunk(&test_layout, coords, .right).?);
    try std.testing.expectEqual(null, adjacentChunk(&test_layout, .{ 0, 0, 0 }, .front));
    try std.testing.expectEqual(null, adjacentChunk(&test_layout, .{ 0, 0, 0 }, .bottom));
}

test "chunks are available only after they are inserted" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();

    try std.testing.expectEqual(null, world.getChunk(.{ 3, 7, 4 }));

    try insertGeneratedChunks(&world, .{ .terrain = .{ .seed = 12345 } }, .{ 3, 7 }, 4, 5);
    try std.testing.expect(world.hasChunk(.{ 3, 7, 4 }));
    try std.testing.expectEqual(null, world.getChunk(.{ 3, 7, 3 }));

    world.removeChunk(.{ 3, 7, 4 });
    try std.testing.expectEqual(null, world.getChunk(.{ 3, 7, 4 }));
}

test "removing and replacing a supported block leaves authoritative revisions unchanged" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();

    const surface_chunk_z = WORLD_SIZE[2] / 2 - 1;
    try insertGeneratedChunks(&world, .flat, .{ 0, 0 }, surface_chunk_z, surface_chunk_z + 1);
    const block = [3]u32{ 10, 10, surface_chunk_z * CHUNK_SIZE + CHUNK_SIZE / 2 - 1 };

    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = block, .action = .remove }).status);
    try std.testing.expect(!try world.isBlockSolid(block));
    try std.testing.expect(try world.isBlockSolid(.{ block[0], block[1], block[2] - 1 }));

    const chunk_coords, _ = splitBlockCoords(block);
    try std.testing.expect(!world.getChunk(chunk_coords).?.isDirty());

    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = block, .action = .{ .put = .dirt } }).status);
    try std.testing.expect(try world.isBlockSolid(block));
    try std.testing.expectEqual(0, world.getChunk(chunk_coords).?.chunk_revision);
    try std.testing.expectEqual(2, world.pending_operations.items.len);
}

test "editing a generated stone chunk keeps the rest of its blocks" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    try insertGeneratedChunks(&world, .{ .terrain = .{ .seed = 12345 } }, .{ 0, 0 }, 0, 1);

    const block = [3]u32{ 5, 5, CHUNK_SIZE - 1 };
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = block, .action = .remove }).status);
    try std.testing.expect(!try world.isBlockSolid(block));

    const chunk = world.getChunk(.{ 0, 0, 0 }).?;
    try std.testing.expect(!chunk.isDirty());
    try std.testing.expect(!chunk.flags.solid_top);
    try std.testing.expect(chunk.flags.solid_bottom);
    try std.testing.expectEqual(BlockType.stone, chunk.content.blocks.blocks[0][0][0]);
}

test "editing rejects occupied placements and repeated removals without queueing them" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    try insertGeneratedChunks(&world, .flat, .{ 0, 0 }, 0, 1);

    const interior = [3]u32{ 0, 0, 4 };
    try std.testing.expectEqual(OperationStatus.already_exists, world.tryOperation(.{ .block = interior, .action = .{ .put = .dirt } }).status);
    try std.testing.expectEqual(0, world.pending_operations.items.len);
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = interior, .action = .remove }).status);
    try std.testing.expectEqual(OperationStatus.already_removed, world.tryOperation(.{ .block = interior, .action = .remove }).status);
    try std.testing.expectEqual(1, world.pending_operations.items.len);
}

test "edits to unreceived chunks fail without queueing or changing cached chunks" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    // Cache the air at the top of the world, but not the chunk directly below it.
    try insertGeneratedChunks(&world, .{ .terrain = .{ .seed = 12345 } }, .{ 0, 0 }, WORLD_SIZE[2] - 1, WORLD_SIZE[2]);

    const block = [3]u32{ 5, 5, (WORLD_SIZE[2] - 1) * CHUNK_SIZE - 1 };
    try std.testing.expectEqual(OperationStatus.missing_data, world.tryOperation(.{ .block = block, .action = .remove }).status);
    try std.testing.expectEqual(OperationStatus.missing_data, world.tryOperation(.{ .block = block, .action = .{ .put = .dirt } }).status);
    try std.testing.expectEqual(0, world.pending_operations.items.len);
    try std.testing.expect(!world.hasChunk(.{ 0, 0, WORLD_SIZE[2] - 2 }));
    try std.testing.expect(world.getChunk(.{ 0, 0, WORLD_SIZE[2] - 1 }).?.content == .empty);
    try std.testing.expect(!world.getChunk(.{ 0, 0, WORLD_SIZE[2] - 1 }).?.isDirty());
}

fn createSolidChunk(revision: u64) WorldChunk {
    const world_chunk_data = std.testing.allocator.create(WorldChunkData) catch @panic("OOM");
    world_chunk_data.* = WorldChunkData.initSolid();
    var chunk = WorldChunk.initBlocks(world_chunk_data);
    chunk.chunk_revision = revision;
    return chunk;
}

test "empty chunk has no solid blocks and no solid sides" {
    const empty = WorldChunk.initEmpty();

    inline for (@typeInfo(ChunkFlags).@"struct".field_names) |field_name| {
        try std.testing.expect(!@field(empty.flags, field_name));
    }
    try std.testing.expectEqual(WorldChunkData.initEmpty().getMetaFlags(), empty.flags);
    try std.testing.expect(!empty.isDirty());

    try std.testing.expectEqual(BlockType.none, empty.content.getBlock(.{ 31, 0, 17 }));
    try std.testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&WorldChunkData.initEmpty().blocks),
        std.mem.asBytes(&empty.content.toData().blocks),
    );
}

test "chunk content with blocks is indexed by local x, y, z" {
    var world_chunk_data = WorldChunkData.initEmpty();
    world_chunk_data.blocks[3][2][1] = .dirt;
    const chunk = WorldChunk.initBlocks(&world_chunk_data);

    try std.testing.expectEqual(BlockType.dirt, chunk.content.getBlock(.{ 1, 2, 3 }));
    try std.testing.expectEqual(BlockType.none, chunk.content.getBlock(.{ 3, 2, 1 }));
    try std.testing.expectEqual(world_chunk_data.getMetaFlags(), chunk.flags);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&world_chunk_data.blocks),
        std.mem.asBytes(&chunk.content.toData().blocks),
    );
}

test "materializing an empty chunk fills it with air and isn't a modification" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();

    const coords = ChunkCoords{ 0, 0, 0 };
    try world.insertChunk(coords, WorldChunk.initEmpty());

    const world_chunk_data = world.ensureChunkData(coords);
    try std.testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&WorldChunkData.initEmpty().blocks),
        std.mem.asBytes(&world_chunk_data.blocks),
    );
    try std.testing.expectEqual(world_chunk_data, world.ensureChunkData(coords));

    const chunk = world.getChunk(coords).?;
    try std.testing.expectEqual(world_chunk_data, chunk.content.blocks);
    try std.testing.expectEqual(WorldChunk.initEmpty().flags, chunk.flags);
    try std.testing.expect(!chunk.isDirty());
    try std.testing.expectEqual(0, world.pending_operations.items.len);

    world.removeChunk(coords);
}

test "edits on both sides of a chunk border preserve neighboring contents and revisions" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();

    const lower = ChunkCoords{ 0, 0, WORLD_SIZE[2] - 2 };
    const upper = ChunkCoords{ 0, 0, WORLD_SIZE[2] - 1 };
    try world.insertChunk(lower, createSolidChunk(0));
    try world.insertChunk(upper, WorldChunk.initEmpty());
    const original_upper = world.getChunk(upper).?;

    const lower_top = [3]u32{ 3, 4, upper[2] * CHUNK_SIZE - 1 };
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = lower_top, .action = .remove }).status);
    try std.testing.expect(!try world.isBlockSolid(lower_top));
    try std.testing.expectEqual(0, world.getChunk(lower).?.chunk_revision);
    try std.testing.expectEqual(original_upper, world.getChunk(upper).?);

    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = lower_top, .action = .{ .put = .dirt } }).status);
    const upper_bottom = [3]u32{ 3, 4, upper[2] * CHUNK_SIZE };
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = upper_bottom, .action = .{ .put = .dirt } }).status);

    try std.testing.expectEqual(0, world.getChunk(lower).?.chunk_revision);
    const upper_chunk = world.getChunk(upper).?;
    try std.testing.expectEqual(0, upper_chunk.chunk_revision);
    try std.testing.expectEqual(BlockType.dirt, upper_chunk.content.getBlock(.{ 3, 4, 0 }));
    try std.testing.expectEqual(BlockType.none, upper_chunk.content.getBlock(.{ 3, 4, 1 }));
    try std.testing.expectEqual(3, world.pending_operations.items.len);
}

test "earth placement at the world bottom still needs its footprint" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());

    const result = world.tryOperation(.{ .block = .{ 7, 8, 0 }, .action = .{ .put = .dirt } });
    try std.testing.expectEqual(OperationStatus.constraint_violation, result.status);
    try std.testing.expectEqual(block_rules.Reason.earth_footprint, result.failure.?.reason);
    try std.testing.expectEqual(0, world.pending_operations.items.len);
    try std.testing.expectEqual(0, world.getChunk(.{ 0, 0, 0 }).?.chunk_revision);
}

test "unconfigured resources reject mining before blocks metadata or pending edits change" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const data = try a.create(WorldChunkData);
    data.* = WorldChunkData.initEmpty();
    var source = WorldChunk.initBlocks(data);
    for ([_]BlockType{.packed_dirt}) |resource| {
        data.blocks[3][2][1] = resource;
        try source.metadata.timed.trySchedule(a, .{ .block = transformations.index(.{ 1, 2, 3 }), .kind = .grow_grass, .due_tick = 99 });
        const result = validateEdit(a, .{ .layout = world.layout, .context = &source, .block_at = struct {
            fn read(context: *anyopaque, block: [3]u32) ?BlockType {
                const chunk: *WorldChunk = @ptrCast(@alignCast(context));
                return chunk.content.getBlock(splitBlockCoords(block)[1]);
            }
        }.read }, &.{}, .{ .block = .{ 1, 2, 3 }, .action = .remove });
        try std.testing.expectEqual(OperationStatus.constraint_violation, result.status);
        try std.testing.expectEqual(block_rules.Reason.mining_forbidden, result.failure.?.reason);
        try std.testing.expectEqual(resource, source.content.getBlock(.{ 1, 2, 3 }));
        try std.testing.expectEqual(@as(usize, 1), source.metadata.timed.events.items.len);
        try std.testing.expectEqual(@as(u64, 0), source.chunk_revision);
        try std.testing.expectEqual(@as(u64, 0), source.cell_changes.sequence);
        try std.testing.expectEqual(OperationStatus.constraint_violation, try source.tryApply(a, .{ 1, 2, 3 }, .remove));
    }
    source.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
}

test "raw resource mining yields its own carried item and removes the source only once" {
    for ([_]BlockType{ .metal_ore, .limestone, .clay, .coal }) |material| {
        var world = try World.init(std.testing.allocator, &test_layout);
        defer world.deinit();
        const cell: [3]u32 = .{ 12, 12, 12 };
        try setTestPhysical(&world, cell, material);
        const result = world.tryOperation(.{ .block = cell, .action = .remove });
        try std.testing.expectEqual(OperationStatus.success, result.status);
        try std.testing.expectEqual(material, result.mined_type.?);
        try std.testing.expectEqual(BlockType.none, world.physicalBlock(cell).?);
        try std.testing.expectEqual(@as(usize, 1), world.pending_operations.items.len);
        try std.testing.expectEqual(OperationStatus.already_removed, world.tryOperation(.{ .block = cell, .action = .remove }).status);
        try std.testing.expectEqual(@as(usize, 1), world.pending_operations.items.len);
    }
}

test "raw resource support is identical before extraction and after placement" {
    const supported_materials = [_]BlockType{ .planks, .reinforced_concrete, .crushed_stone, .pallet };
    for ([_]BlockType{ .metal_ore, .limestone, .clay, .coal }) |material| {
        var world = try World.init(std.testing.allocator, &test_layout);
        defer world.deinit();
        const source: [3]u32 = .{ 12, 12, 8 };
        const above: [3]u32 = .{ 12, 12, 9 };
        try setTestPhysical(&world, source, material);
        var before: [supported_materials.len]EditResult = undefined;
        for (supported_materials, &before) |supported, *result| {
            result.* = world.previewOperation(.{ .block = above, .action = .{ .put = supported } });
        }
        try std.testing.expectEqual(material, world.tryOperation(.{ .block = source, .action = .remove }).mined_type.?);
        try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = source, .action = .{ .put = material } }).status);
        const coords, const local = splitBlockCoords(source);
        try std.testing.expect(std.mem.indexOfScalar(transformations.BlockIndex, world.getChunk(coords).?.metadata.constructed.items, transformations.index(local)) != null);
        for (supported_materials, before) |supported, expected| {
            const after = world.previewOperation(.{ .block = above, .action = .{ .put = supported } });
            try std.testing.expectEqualDeep(expected, after);
        }
        try std.testing.expectEqual(material, world.physicalBlock(source).?);
    }
}

test "raw resource placement permits floating blocks under current material rules" {
    for ([_]BlockType{ .metal_ore, .limestone, .clay, .coal }) |material| {
        var world = try World.init(std.testing.allocator, &test_layout);
        defer world.deinit();
        const cell: [3]u32 = .{ 12, 12, 12 };
        try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
        try std.testing.expectEqual(BlockType.none, world.physicalBlock(.{ 12, 12, 11 }).?);
        try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = cell, .action = .{ .put = material } }).status);
        try std.testing.expectEqual(material, world.physicalBlock(cell).?);
    }
}

test "raw resource rock foundations repeatedly restart wood and mineral height budgets" {
    const Case = struct { material: BlockType, limit: u32, reason: block_rules.Reason };
    for ([_]BlockType{ .metal_ore, .limestone, .coal }) |foundation| {
        for ([_]Case{
            .{ .material = .planks, .limit = block_rules.Limits.wood_height, .reason = .wood_height },
            .{ .material = .reinforced_concrete, .limit = block_rules.Limits.mineral_height, .reason = .mineral_height },
        }) |case| {
            var world = try World.init(std.testing.allocator, &test_layout);
            defer world.deinit();
            for (0..3) |z| try world.insertChunk(.{ 0, 0, @intCast(z) }, WorldChunk.initEmpty());
            var base_z: u32 = 8;
            try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = .{ 12, 12, base_z }, .action = .{ .put = foundation } }).status);
            for (0..3) |_| {
                for (1..case.limit + 1) |height| {
                    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = .{ 12, 12, base_z + @as(u32, @intCast(height)) }, .action = .{ .put = case.material } }).status);
                }
                const next_base: [3]u32 = .{ 12, 12, base_z + case.limit + 1 };
                const over_limit = world.tryOperation(.{ .block = next_base, .action = .{ .put = case.material } });
                try std.testing.expectEqual(OperationStatus.constraint_violation, over_limit.status);
                try std.testing.expectEqual(case.reason, over_limit.failure.?.reason);
                try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = next_base, .action = .{ .put = foundation } }).status);
                base_z = next_base[2];
            }
        }
    }
}

test "foliage removal succeeds with no item and ordinary optimistic retirement" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const data = try a.create(WorldChunkData);
    data.* = WorldChunkData.initEmpty();
    data.blocks[3][2][1] = .leaves;
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initBlocks(data));
    const result = world.tryOperation(.{ .block = .{ 1, 2, 3 }, .action = .remove });
    try std.testing.expectEqual(OperationStatus.success, result.status);
    try std.testing.expectEqual(@as(?BlockType, null), result.mined_type);
    try std.testing.expectEqual(@as(usize, 1), world.pending_operations.items.len);
    world.pending_operations.items[0].request_id = 7;
    world.acknowledgeOperation(7);
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
    try std.testing.expectEqual(BlockType.none, world.getChunk(.{ 0, 0, 0 }).?.content.getBlock(.{ 1, 2, 3 }));
}

test "ordinary and unchecked edits preserve living wood beside an extractable placed log" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const data = try a.create(WorldChunkData);
    data.* = WorldChunkData.initEmpty();
    data.blocks[3][2][1] = .living_trunk;
    data.blocks[3][2][2] = .tree_trunk;
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initBlocks(data));

    const living = [3]u32{ 1, 2, 3 };
    const empty = [3]u32{ 0, 2, 3 };
    const removal = world.tryOperation(.{ .block = living, .action = .remove });
    try std.testing.expectEqual(OperationStatus.constraint_violation, removal.status);
    try std.testing.expectEqual(block_rules.Reason.mining_forbidden, removal.failure.?.reason);
    try std.testing.expectEqual(null, removal.mined_type);
    const placement = world.tryOperation(.{ .block = empty, .action = .{ .put = .living_trunk } });
    try std.testing.expectEqual(OperationStatus.constraint_violation, placement.status);
    try std.testing.expectEqual(block_rules.Reason.material_not_placeable, placement.failure.?.reason);
    world.setBlockUnchecked(living, .none);
    world.setBlockUnchecked(empty, .living_trunk);
    try std.testing.expectEqual(BlockType.none, world.physicalBlock(empty).?);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);

    const log_removal = world.tryOperation(.{ .block = .{ 2, 2, 3 }, .action = .remove });
    try std.testing.expectEqual(OperationStatus.success, log_removal.status);
    try std.testing.expectEqual(BlockType.tree_trunk, log_removal.mined_type.?);
    try std.testing.expectEqual(BlockType.living_trunk, world.physicalBlock(living).?);
}

test "deeprock guards low-level material changes debug writes and optimistic replay" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const data = try a.create(WorldChunkData);
    data.* = WorldChunkData.initEmpty();
    data.blocks[0][2][1] = .deeprock;
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initBlocks(data));
    const chunk = world.chunks.getPtr(world.layout.encodeChunkId(0, 0, 0)).?;
    const before = chunk.cell_changes.sequence;
    try std.testing.expectEqual(OperationStatus.constraint_violation, try chunk.tryApply(a, .{ 1, 2, 0 }, .remove));
    try std.testing.expectEqual(OperationStatus.constraint_violation, chunk.applyPrepared(a, .{ 1, 2, 0 }, .{ .put = .sand }));
    chunk.changeType(.{ 1, 2, 0 }, .stone);
    world.setBlockUnchecked(.{ 1, 2, 0 }, .none);
    try std.testing.expectEqual(BlockType.deeprock, data.blocks[0][2][1]);
    try std.testing.expectEqual(before, chunk.cell_changes.sequence);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);

    // A pending edit from an older baseline must not overwrite newly authoritative floor.
    const target = [3]u32{ 7, 8, 2 };
    world.setBlockUnchecked(target, .snow);
    const snapshot_data = try a.create(WorldChunkData);
    snapshot_data.* = WorldChunkData.initEmpty();
    snapshot_data.blocks[2][8][7] = .deeprock;
    var snapshot = WorldChunk.initBlocks(snapshot_data);
    snapshot.chunk_revision = 1;
    try world.insertChunk(.{ 0, 0, 0 }, snapshot);
    try std.testing.expectEqual(BlockType.deeprock, world.getChunk(.{ 0, 0, 0 }).?.content.getBlock(.{ 7, 8, 2 }));
}

test "canonical floor rejects a complete mixed write set independently of loaded material" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    world.immutable_floor = .{ .context = &test_layout, .immutable_at = struct {
        fn contains(_: *const anyopaque, block: [3]u32) bool {
            return block[2] < 2;
        }
    }.contains };
    const writes = [_]mutation_guard.Write{
        .{ .block = .{ 3, 3, 8 }, .material = .none },
        .{ .block = .{ 3, 3, 1 }, .material = .sand },
    };
    const failure = mutation_guard.validateWrites(world.reader(), &writes).?;
    try std.testing.expectEqual(block_rules.Reason.immutable_cell, failure.reason);
    try std.testing.expectEqualDeep(block_rules.Cell{ 3, 3, 1 }, failure.subject);
    // Residency cannot turn a protected coordinate into a mutable one.
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(.{ .block = .{ 3, 3, 1 }, .action = .remove }).status);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
}

test "the default editing API validates before queueing and preserves earth supports" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const data = try std.testing.allocator.create(WorldChunkData);
    data.* = WorldChunkData.initFlat();
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initBlocks(data));
    const target = [3]u32{ 10, 10, 16 };
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.setBlock(target, .stone).status);
    try std.testing.expectEqual(0, world.pending_operations.items.len);
    try std.testing.expectEqual(OperationStatus.success, world.setBlock(target, .dirt).status);
    try std.testing.expectEqual(OperationStatus.success, world.setBlock(.{ 9, 10, 15 }, .none).status);
    const support = [3]u32{ 11, 10, 15 };
    const refused = world.setBlock(support, .none);
    try std.testing.expectEqual(OperationStatus.constraint_violation, refused.status);
    try std.testing.expectEqual(block_rules.Reason.would_remove_support, refused.failure.?.reason);
    try std.testing.expectEqual(block_rules.Reason.earth_split_gaps, refused.failure.?.cause);
    try std.testing.expectEqual(0, refused.failure.?.limit);
    try std.testing.expect(try world.isBlockSolid(support));
    try std.testing.expectEqual(2, world.pending_operations.items.len);
    const removed = world.setBlock(target, .none);
    try std.testing.expectEqual(OperationStatus.success, removed.status);
    try std.testing.expectEqual(BlockType.dirt, removed.mined_type.?);
}

test "placing a block into an empty chunk keeps the rest of it air" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());

    world.setBlockUnchecked(.{ 1, 2, 3 }, .dirt);

    var expected = WorldChunkData.initEmpty();
    expected.blocks[3][2][1] = .dirt;
    const chunk = world.getChunk(.{ 0, 0, 0 }).?;
    try std.testing.expect(chunk.content == .blocks);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected.blocks), std.mem.asBytes(&chunk.content.blocks.blocks));
    try std.testing.expectEqual(expected.getMetaFlags(), chunk.flags);
    try std.testing.expectEqual(1, chunk.solid_block_count);
}

test "solid block count follows block edits" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();

    const coords = ChunkCoords{ 0, 0, 0 };
    const full_count = CHUNK_SIZE * CHUNK_SIZE * CHUNK_SIZE;
    try world.insertChunk(coords, createSolidChunk(0));
    try std.testing.expectEqual(full_count, world.getChunk(coords).?.solid_block_count);

    world.setBlockUnchecked(.{ 1, 2, 3 }, .none);
    try std.testing.expectEqual(full_count - 1, world.getChunk(coords).?.solid_block_count);
    world.setBlockUnchecked(.{ 1, 2, 3 }, .none);
    try std.testing.expectEqual(full_count - 1, world.getChunk(coords).?.solid_block_count);
    world.setBlockUnchecked(.{ 4, 5, 6 }, .dirt);
    try std.testing.expectEqual(full_count - 1, world.getChunk(coords).?.solid_block_count);
    world.setBlockUnchecked(.{ 1, 2, 3 }, .dirt);

    const chunk = world.getChunk(coords).?;
    try std.testing.expectEqual(full_count, chunk.solid_block_count);
    try std.testing.expectEqual(chunk.content.blocks.countSolidBlocks(), chunk.solid_block_count);
    try std.testing.expectEqual(0, chunk.chunk_revision);
}

test "removing the last solid block turns the chunk back into empty" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();

    const coords = ChunkCoords{ 0, 0, 0 };
    try world.insertChunk(coords, WorldChunk.initEmpty());
    world.setBlockUnchecked(.{ 1, 2, 3 }, .dirt);
    world.setBlockUnchecked(.{ 4, 5, 6 }, .stone);

    world.setBlockUnchecked(.{ 1, 2, 3 }, .none);
    try std.testing.expect(world.getChunk(coords).?.content == .blocks);

    world.setBlockUnchecked(.{ 4, 5, 6 }, .none);
    const chunk = world.getChunk(coords).?;
    try std.testing.expect(chunk.content == .empty);
    try std.testing.expectEqual(WorldChunk.initEmpty().flags, chunk.flags);
    try std.testing.expectEqual(0, chunk.solid_block_count);
    // The service has not acknowledged these optimistic changes yet.
    try std.testing.expectEqual(0, chunk.chunk_revision);
}

test "setting air into an empty chunk keeps it empty" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();

    const coords = ChunkCoords{ 0, 0, 0 };
    try world.insertChunk(coords, WorldChunk.initEmpty());
    world.setBlockUnchecked(.{ 1, 2, 3 }, .none);

    const chunk = world.getChunk(coords).?;
    try std.testing.expect(chunk.content == .empty);
    try std.testing.expectEqual(0, chunk.chunk_revision);
}

test "failed optimistic put restores authority while preserving later edits" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const coords = ChunkCoords{ 0, 0, 0 };
    try world.insertChunk(coords, WorldChunk.initEmpty());
    world.setBlockUnchecked(.{ 1, 2, 3 }, .dirt);
    world.pending_operations.items[0].request_id = 10;
    world.setBlockUnchecked(.{ 4, 5, 6 }, .grass);
    world.pending_operations.items[1].request_id = 11;

    // A worker won the race to the first block. Rebase the two pending commands on its push.
    var authority = WorldChunk.initEmpty();
    defer authority.deinit(std.testing.allocator);
    _ = authority.apply(std.testing.allocator, .{ 1, 2, 3 }, .{ .put = .stone });
    authority.chunk_revision = 1;
    try world.insertChunk(coords, authority.clone(std.testing.allocator));
    try std.testing.expectEqual(BlockType.stone, world.getChunk(coords).?.content.getBlock(.{ 1, 2, 3 }));
    try std.testing.expectEqual(BlockType.grass, world.getChunk(coords).?.content.getBlock(.{ 4, 5, 6 }));

    world.acknowledgeOperation(10); // already_exists, same authoritative revision
    try world.insertChunk(coords, authority.clone(std.testing.allocator));
    const reconciled = world.getChunk(coords).?;
    try std.testing.expectEqual(BlockType.stone, reconciled.content.getBlock(.{ 1, 2, 3 }));
    try std.testing.expectEqual(BlockType.grass, reconciled.content.getBlock(.{ 4, 5, 6 }));
    try std.testing.expectEqual(1, reconciled.chunk_revision);
    try std.testing.expectEqual(1, world.pending_operations.items.len);
}

test "food crate predictions preserve quantities when rebasing and undoing pickup" {
    const allocator = std.testing.allocator;
    const coords: ChunkCoords = .{ 0, 0, 0 };
    const local: [3]u5 = .{ 10, 10, 11 };
    const cell: [3]u32 = .{ 10, 10, 11 };
    const index = transformations.index(local);
    var world = try World.init(allocator, &test_layout);
    defer world.deinit();
    var authority = WorldChunk.initEmpty();
    defer authority.deinit(allocator);
    _ = authority.apply(allocator, .{ 10, 10, 10 }, .{ .put = .stone });
    try world.insertChunk(coords, authority.clone(allocator));
    const before: food.CrateState = .{ .crate = .{ .units = .init(51) }, .settled_tick = .zero };
    const placement: BlockOperation = .{ .block = cell, .action = .{ .put = .food_crate }, .crate = before };
    try std.testing.expectEqual(.success, world.tryOperation(placement).status);
    world.pending_operations.items[0].request_id = 1;
    try world.insertChunk(coords, authority.clone(allocator));
    try std.testing.expectEqualDeep(before, world.placedFood(cell).?);

    const after = before.project(.at(.{ .milliseconds = 30_000 })).?;
    _ = authority.apply(allocator, local, .{ .put = .food_crate });
    authority.chunk_revision = 1;
    authority.metadata.food_crates.putAssumeCapacity(index, .{ .item = after, .lifetime = 1 });
    world.acknowledgeOperation(1);
    try world.insertChunk(coords, authority.clone(allocator));
    try std.testing.expectEqualDeep(after, world.placedFood(cell).?);
    const removal: BlockOperation = .{ .block = cell, .action = .remove };
    const picked = world.tryOperation(removal);
    try std.testing.expectEqual(.success, picked.status);
    try std.testing.expectEqualDeep(after, picked.mined_crate.?);
    world.pending_operations.items[0].request_id = 2;
    try std.testing.expectEqual(null, world.placedFood(cell));
    world.acknowledgeOperationResult(2, .target_changed);
    try std.testing.expectEqualDeep(after, world.placedFood(cell).?);
}

test "acknowledging edits in order preserves pending remove and put on the same block" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const coords = ChunkCoords{ 0, 0, 0 };
    try world.insertChunk(coords, WorldChunk.initEmpty());
    world.setBlockUnchecked(.{ 1, 2, 3 }, .dirt);
    world.setBlockUnchecked(.{ 1, 2, 3 }, .none);
    world.setBlockUnchecked(.{ 1, 2, 3 }, .grass);
    for (world.pending_operations.items, 1..) |*pending, id| pending.request_id = id;
    var authority = WorldChunk.initEmpty();
    defer authority.deinit(std.testing.allocator);
    for ([_]BlockAction{ .{ .put = .dirt }, .remove, .{ .put = .grass } }, 1..) |action, id| {
        _ = authority.apply(std.testing.allocator, .{ 1, 2, 3 }, action);
        authority.chunk_revision = @intCast(id);
        world.acknowledgeOperation(id);
        try world.insertChunk(coords, authority.clone(std.testing.allocator));
        try std.testing.expectEqual(BlockType.grass, world.getChunk(coords).?.content.getBlock(.{ 1, 2, 3 }));
        try std.testing.expectEqual(id, world.getChunk(coords).?.chunk_revision);
    }
    try std.testing.expectEqual(0, world.pending_operations.items.len);
}

test "failed remove and unrelated worker edits survive reconciliation" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const coords = ChunkCoords{ 0, 0, 0 };
    var initial = WorldChunk.initEmpty();
    _ = initial.apply(std.testing.allocator, .{ 1, 2, 3 }, .{ .put = .dirt });
    try world.insertChunk(coords, initial);
    world.setBlockUnchecked(.{ 1, 2, 3 }, .none);
    world.pending_operations.items[0].request_id = 1;
    world.setBlockUnchecked(.{ 1, 2, 3 }, .grass);
    world.pending_operations.items[1].request_id = 2;

    var authority = WorldChunk.initEmpty();
    _ = authority.apply(std.testing.allocator, .{ 4, 5, 6 }, .{ .put = .stone });
    authority.chunk_revision = 3;
    world.acknowledgeOperation(1); // already_removed
    try world.insertChunk(coords, authority);
    const chunk = world.getChunk(coords).?;
    try std.testing.expectEqual(BlockType.grass, chunk.content.getBlock(.{ 1, 2, 3 }));
    try std.testing.expectEqual(BlockType.stone, chunk.content.getBlock(.{ 4, 5, 6 }));
    try std.testing.expectEqual(2, chunk.solid_block_count);
}

test "material rollback restores authoritative construction and ordered timers after repeated cell edits" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const coords = ChunkCoords{ 0, 0, 0 };
    const local = [3]u5{ 1, 2, 3 };
    const index = transformations.index(local);
    var authority = WorldChunk.initEmpty();
    defer authority.deinit(std.testing.allocator);
    _ = authority.apply(std.testing.allocator, local, .{ .put = .dirt });
    _ = authority.apply(std.testing.allocator, .{ 4, 5, 6 }, .{ .put = .dirt });
    authority.metadata.markConstructed(std.testing.allocator, index);
    authority.metadata.timed.schedule(std.testing.allocator, .{ .block = index, .kind = .grow_grass, .due_tick = 30 });
    authority.metadata.timed.schedule(std.testing.allocator, .{ .block = transformations.index(.{ 4, 5, 6 }), .kind = .grow_grass, .due_tick = 20 });
    try world.insertChunk(coords, authority.clone(std.testing.allocator));
    world.setBlockUnchecked(.{ 1, 2, 3 }, .none);
    world.pending_operations.items[0].request_id = 1;
    world.setBlockUnchecked(.{ 1, 2, 3 }, .snow);
    world.pending_operations.items[1].request_id = 2;

    // A newer baseline must replace every part of the removed cell's undo,
    // including its timer, while the later put remains visible during replay.
    authority.metadata.timed.schedule(std.testing.allocator, .{ .block = index, .kind = .grow_grass, .due_tick = 10 });
    authority.chunk_revision = 2;
    try world.insertChunk(coords, authority.clone(std.testing.allocator));
    try std.testing.expectEqual(BlockType.snow, world.getChunk(coords).?.content.getBlock(local));
    const window = world.validationWindow(.{ 1, 2, 3 });
    world.acknowledgeOperationResult(1, .constraint_violation);
    try std.testing.expect(!window.isCurrent(&world));
    world.acknowledgeOperationResult(2, .already_exists);
    const chunk = world.getChunk(coords).?;
    try std.testing.expectEqual(BlockType.dirt, chunk.content.getBlock(local));
    try std.testing.expectEqualSlices(transformations.BlockIndex, authority.metadata.constructed.items, chunk.metadata.constructed.items);
    try std.testing.expectEqualDeep(authority.metadata.timed.events.items, chunk.metadata.timed.events.items);
    try std.testing.expectEqualDeep(boundary_mask.extract(chunk.content.blocks), chunk.boundaries);
    try std.testing.expectEqual(chunk.content.blocks.countSolidBlocks(), chunk.solid_block_count);
}

test "older authoritative snapshots cannot undo a newer revision" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const coords = ChunkCoords{ 0, 0, 0 };
    try world.insertChunk(coords, createSolidChunk(3));
    const older = createSolidChunk(2);
    defer older.deinit(std.testing.allocator);
    try std.testing.expectError(error.StaleChunk, world.insertChunk(coords, older));
    try std.testing.expectEqual(3, world.getChunk(coords).?.chunk_revision);
}

test "local conflicts queue no command and do not change metadata" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    world.setBlockUnchecked(.{ 0, 0, 0 }, .none);
    try std.testing.expectEqual(0, world.pending_operations.items.len);
    world.setBlockUnchecked(.{ 0, 0, 0 }, .dirt);
    world.setBlockUnchecked(.{ 0, 0, 0 }, .stone);
    try std.testing.expectEqual(1, world.pending_operations.items.len);
    const chunk = world.getChunk(.{ 0, 0, 0 }).?;
    try std.testing.expectEqual(BlockType.dirt, chunk.content.getBlock(.{ 0, 0, 0 }));
    try std.testing.expectEqual(1, chunk.solid_block_count);
    try std.testing.expectEqual(0, chunk.chunk_revision);
}

test "opening each solid face reveals only its cached neighbor without queuing metadata edits" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const coords = ChunkCoords{ 0, 3, 2 };
    var source = createSolidChunk(3);
    source.flags.is_unreachable = true;
    try world.insertChunk(coords, source);
    for (std.enums.values(Side)) |side| {
        var neighbor = createSolidChunk(4);
        neighbor.flags.is_unreachable = true;
        try world.insertChunk(adjacentChunk(&test_layout, coords, side).?, neighbor);
    }
    // Interior edits preserve the reachability flag and expose no neighbor.
    world.setBlockUnchecked(.{ 16, 3 * CHUNK_SIZE + 16, 2 * CHUNK_SIZE + 16 }, .none);
    try std.testing.expect(world.getChunk(coords).?.flags.is_unreachable);
    for (std.enums.values(Side)) |side| {
        try std.testing.expect(world.getChunk(adjacentChunk(&test_layout, coords, side).?).?.flags.is_unreachable);
    }
    for (std.enums.values(Side), 0..) |side, index| {
        var local = [3]u32{ 8, 8, 8 };
        local[index / 2] = if (index % 2 == 0) 0 else CHUNK_SIZE - 1;
        world.setBlockUnchecked(.{ @as(u32, @intCast(coords[0])) * CHUNK_SIZE + local[0], @as(u32, @intCast(coords[1])) * CHUNK_SIZE + local[1], @as(u32, @intCast(coords[2])) * CHUNK_SIZE + local[2] }, .none);
        for (std.enums.values(Side), 0..) |other_side, other_index| {
            const neighbor = world.getChunk(adjacentChunk(&test_layout, coords, other_side).?).?;
            try std.testing.expectEqual(other_index > index, neighbor.flags.is_unreachable);
            try std.testing.expectEqual(4, neighbor.chunk_revision);
            try std.testing.expectEqual(CHUNK_SIZE * CHUNK_SIZE * CHUNK_SIZE, neighbor.solid_block_count);
        }
        try std.testing.expect(!world.getChunk(coords).?.flags.getSideSolidness(side));
    }
    try std.testing.expectEqual(7, world.pending_operations.items.len);
    try std.testing.expectEqual(3, world.getChunk(coords).?.chunk_revision);
}

test "optimistic reveals survive in-flight snapshots and failed-edit rollback" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const source_coords = ChunkCoords{ 1, 1, 2 };
    const target_coords = ChunkCoords{ 1, 1, 1 };
    const authority = createSolidChunk(0);
    defer authority.deinit(std.testing.allocator);
    var hidden = createSolidChunk(0);
    defer hidden.deinit(std.testing.allocator);
    hidden.flags.is_unreachable = true;
    try world.insertChunk(source_coords, authority.clone(std.testing.allocator));
    try world.insertChunk(target_coords, hidden.clone(std.testing.allocator));
    world.setBlockUnchecked(.{ CHUNK_SIZE + 8, CHUNK_SIZE + 8, 2 * CHUNK_SIZE }, .none);
    world.pending_operations.items[0].request_id = 1;
    try std.testing.expect(!world.getChunk(target_coords).?.flags.is_unreachable);
    try std.testing.expect(!world.getChunk(target_coords).?.isDirty());
    try world.insertChunk(target_coords, hidden.clone(std.testing.allocator));
    try std.testing.expect(!world.getChunk(target_coords).?.flags.is_unreachable);

    world.acknowledgeOperation(1);
    try world.insertChunk(source_coords, authority.clone(std.testing.allocator));
    try world.insertChunk(target_coords, hidden.clone(std.testing.allocator));
    try std.testing.expect(world.getChunk(source_coords).?.flags.solid_bottom);
    try std.testing.expect(!world.getChunk(target_coords).?.flags.is_unreachable);
    try std.testing.expectEqual(0, world.pending_operations.items.len);
}

test "loading an opened wall and hidden neighbor in either order reveals the neighbor" {
    for ([_]bool{ false, true }) |wall_first| {
        var world = try World.init(std.testing.allocator, &test_layout);
        defer world.deinit();
        var wall = createSolidChunk(1);
        _ = wall.apply(std.testing.allocator, .{ 0, 8, 8 }, .remove);
        var hidden = createSolidChunk(0);
        hidden.flags.is_unreachable = true;
        const target_coords = ChunkCoords{ WORLD_SIZE[0] - 1, 2, 1 };
        if (wall_first) {
            try world.insertChunk(.{ 0, 2, 1 }, wall);
            try world.insertChunk(target_coords, hidden);
        } else {
            try world.insertChunk(target_coords, hidden);
            try world.insertChunk(.{ 0, 2, 1 }, wall);
        }
        try std.testing.expect(!world.getChunk(target_coords).?.flags.is_unreachable);
        try std.testing.expectEqual(0, world.getChunk(target_coords).?.chunk_revision);
    }
}

test "cached boundary masks track generation edits clones and optimistic reconciliation" {
    const allocator = std.testing.allocator;
    const data = try allocator.create(WorldChunkData);
    data.* = WorldChunkData.initSolid();
    var chunk = WorldChunk.initBlocks(data);
    defer chunk.deinit(allocator);
    const edits = [_][3]u5{ .{ 8, 8, 8 }, .{ 0, 8, 8 }, .{ 31, 31, 8 }, .{ 0, 0, 0 }, .{ 31, 31, 31 } };
    for (edits) |local| {
        try std.testing.expectEqual(OperationStatus.success, chunk.apply(allocator, local, .remove));
        try std.testing.expectEqualDeep(boundary_mask.extract(chunk.content.blocks), chunk.boundaries);
        try std.testing.expectEqual(chunk.content.blocks.getMetaFlags(), chunk.flags);
    }
    const copy = chunk.clone(allocator);
    defer copy.deinit(allocator);
    try std.testing.expectEqualDeep(copy.boundaries, chunk.boundaries);

    var world = try World.init(allocator, &test_layout);
    defer world.deinit();
    const coords = ChunkCoords{ 1, 1, 1 };
    try world.insertChunk(coords, WorldChunk.initEmpty());
    const block = [3]u32{ CHUNK_SIZE, CHUNK_SIZE + 8, CHUNK_SIZE + 8 };
    world.setBlockUnchecked(block, .stone);
    world.pending_operations.items[0].request_id = 1;
    // Replaying the optimistic put over a fresh snapshot must rebuild its boundary bit.
    try world.insertChunk(coords, WorldChunk.initEmpty());
    try std.testing.expect(world.getChunk(coords).?.boundaries[0].contains(.left, .{ 0, 8, 8 }));
    world.acknowledgeOperation(1);
    try world.insertChunk(coords, WorldChunk.initEmpty());
    try std.testing.expect(!world.getChunk(coords).?.boundaries[0].contains(.left, .{ 0, 8, 8 }));
}

test "streaming incomplete constructions permits unrelated edits but protects affected supports" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const data = try std.testing.allocator.create(WorldChunkData);
    data.* = WorldChunkData.initFlat();
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initBlocks(data));
    const neighbor_data = try std.testing.allocator.create(WorldChunkData);
    neighbor_data.* = WorldChunkData.initFlat();
    try world.insertChunk(.{ 1, 0, 0 }, WorldChunk.initBlocks(neighbor_data));
    // Its footprint spans the neighboring chunk, which later leaves the block cache.
    try std.testing.expectEqual(OperationStatus.success, world.setBlock(.{ 31, 10, 16 }, .dirt).status);
    world.pending_operations.clearRetainingCapacity();
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(.{ .block = .{ 10, 10, 15 }, .action = .remove }).status);
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(.{ .block = .{ 31, 10, 15 }, .action = .remove }).status);
    world.removeChunk(.{ 1, 0, 0 });
    try std.testing.expectEqual(OperationStatus.missing_data, world.tryOperation(.{ .block = .{ 31, 10, 15 }, .action = .remove }).status);
    try std.testing.expectEqual(0, world.pending_operations.items.len);
    const result = world.tryOperation(.{ .block = .{ 10, 10, 15 }, .action = .remove });
    try std.testing.expectEqual(OperationStatus.success, result.status);
    try std.testing.expectEqual(1, world.pending_operations.items.len);
    try std.testing.expect(!try world.isBlockSolid(.{ 10, 10, 15 }));
}

test "validation window covers all 27 chunks and ignores changes outside the window" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    var world = try World.init(std.testing.allocator, &layout);
    defer world.deinit();
    const target = [3]u32{ 80, 80, 80 };
    var window = world.validationWindow(target);
    try std.testing.expectEqual(27, window.chunks.count);
    try std.testing.expect(window.isCurrent(&world));
    for (1..4) |z| for (1..4) |y| {
        for (1..4) |x| {
            try world.insertChunk(.{ @intCast(x), @intCast(y), @intCast(z) }, WorldChunk.initEmpty());
            try std.testing.expect(!window.isCurrent(&world));
            window = world.validationWindow(target);
            try std.testing.expect(window.isCurrent(&world));
        }
    };
    // A changed cell on each face of the inclusive 28-cell boundary invalidates.
    for (0..3) |axis| for ([_]i32{ -28, 28 }) |offset| {
        var block = target;
        block[axis] = @intCast(@as(i64, target[axis]) + offset);
        world.setBlockUnchecked(block, .stone);
        try std.testing.expect(!window.isCurrent(&world));
        window = world.validationWindow(target);
    };
    try world.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    try std.testing.expect(window.isCurrent(&world));
    world.setBlockUnchecked(.{ 0, 0, 0 }, .stone);
    try std.testing.expect(window.isCurrent(&world));
    world.removeChunk(.{ 0, 0, 0 });
    try std.testing.expect(window.isCurrent(&world));
}

test "validation window tracks wrapped missing chunks and clips finite world bounds" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    var world = try World.init(std.testing.allocator, &layout);
    defer world.deinit();
    const target = [3]u32{ 4, 0, 0 };
    var window = world.validationWindow(target);
    try std.testing.expectEqual(if (WorldLayout.wrap_x) @as(usize, 3) else 2, window.chunks.count);
    try world.insertChunk(.{ 7, 0, 0 }, WorldChunk.initEmpty());
    try std.testing.expectEqual(!WorldLayout.wrap_x, window.isCurrent(&world));
    window = world.validationWindow(target);
    try world.insertChunk(.{ 0, 1, 0 }, WorldChunk.initEmpty());
    try world.insertChunk(.{ 0, 0, 1 }, WorldChunk.initEmpty());
    try std.testing.expect(window.isCurrent(&world));
    try world.insertChunk(.{ 1, 0, 0 }, WorldChunk.initEmpty()); // x=32 is exactly 28 cells away.
    try std.testing.expect(!window.isCurrent(&world));

    const small_layout = try WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    var small = try World.init(std.testing.allocator, &small_layout);
    defer small.deinit();
    const small_window = small.validationWindow(.{ 4, 32, 32 });
    try std.testing.expectEqual(8, small_window.chunks.count);
    for (small_window.chunks.ids[0..small_window.chunks.count], 0..) |id, i|
        try std.testing.expect(std.mem.indexOfScalar(ChunkId, small_window.chunks.ids[0..i], id) == null);
}

test "construction collection includes the 28-cell boundary with translation-independent ordering" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const offsets = [_]block_rules.Cell{
        .{ 0, 0, -28 }, .{ -28, -3, 0 }, .{ 28, 1, 0 },
        .{ 0, -28, 1 }, .{ 0, 28, 1 },   .{ 0, 0, 28 },
    };
    for ([_]block_rules.Cell{ .{ 80, 80, 80 }, .{ 95, 95, 95 }, .{ 252, 128, 128 } }) |center| {
        var world = try World.init(std.testing.allocator, &layout);
        defer world.deinit();
        const reader: block_rules.Reader = .{ .layout = world.layout, .context = &world, .block_at = World.readBlock };
        // Deliberately insert in reverse order so hash-map and metadata order cannot
        // affect which dependent is reported first.
        const additional = [_]block_rules.Cell{ .{ 29, 0, 0 }, .{ -29, 0, 0 }, .{ 0, 29, 0 }, .{ 0, 0, 29 }, .{ 70, 70, 70 } };
        const inserted = offsets ++ additional;
        var i = inserted.len;
        while (i > 0) {
            i -= 1;
            const cell = reader.normalize(center + inserted[i]).?;
            const coords, const local = splitBlockCoords(.{ @intCast(cell[0]), @intCast(cell[1]), @intCast(cell[2]) });
            if (!world.hasChunk(coords)) try world.insertChunk(coords, WorldChunk.initEmpty());
            world.chunks.getPtr(layout.encodeChunkCoords(coords)).?.metadata.markConstructed(std.testing.allocator, transformations.index(local));
        }
        const cells = collectConstructed(std.testing.allocator, world.layout, &world.chunks, .{ @intCast(center[0]), @intCast(center[1]), @intCast(center[2]) });
        defer std.testing.allocator.free(cells);
        try std.testing.expectEqual(offsets.len, cells.len);
        for (cells, offsets) |cell, expected| try std.testing.expectEqualDeep(expected, block_rules.displacement(&layout, cell, center));
    }
}

test "construction collection deduplicates chunks in the smallest wrapped world" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    var world = try World.init(std.testing.allocator, &layout);
    defer world.deinit();
    for ([_]ChunkCoords{ .{ 0, 1, 1 }, .{ 1, 1, 1 } }) |coords| {
        var chunk = WorldChunk.initEmpty();
        chunk.metadata.markConstructed(std.testing.allocator, transformations.index(.{ 0, 1, 1 }));
        try world.insertChunk(coords, chunk);
    }
    // The window crosses three signed x chunk coordinates, two of which normalize
    // to the same stored chunk. Each constructed cell must occur exactly once.
    const cells = collectConstructed(std.testing.allocator, &layout, &world.chunks, .{ 4, 32, 32 });
    defer std.testing.allocator.free(cells);
    try std.testing.expectEqual(2, cells.len);
    try std.testing.expectEqualDeep(block_rules.Cell{ 0, 33, 33 }, cells[0]);
    try std.testing.expectEqualDeep(block_rules.Cell{ 32, 33, 33 }, cells[1]);
}

fn exerciseFallibleChunkPreparation(allocator: std.mem.Allocator) !void {
    var source = WorldChunk.initEmpty();
    defer source.deinit(allocator);
    try std.testing.expectEqual(OperationStatus.success, try source.tryApply(allocator, .{ 1, 2, 3 }, .{ .put = .country_road_adaptive }));
    const cell = transformations.index(.{ 1, 2, 3 });
    try source.metadata.tryMarkConstructed(allocator, cell);
    try source.metadata.timed.trySchedule(allocator, .{ .block = cell, .kind = .grow_grass, .due_tick = 44 });
    var staged = try source.tryClone(allocator);
    defer staged.deinit(allocator);
    try staged.metadata.reserve(allocator, 0, 1, 1);
    try std.testing.expectEqual(OperationStatus.success, try staged.prepareApply(allocator, .{ 1, 2, 3 }, .remove));
    try std.testing.expectEqual(OperationStatus.success, staged.applyPrepared(allocator, .{ 1, 2, 3 }, .remove));
    try std.testing.expectEqual(BlockType.custom, source.content.getBlock(.{ 1, 2, 3 }));
    try std.testing.expectEqual(@as(usize, 1), source.metadata.roads.items.len);
    try std.testing.expectEqual(@as(usize, 0), staged.metadata.roads.items.len);
    try std.testing.expectEqual(BlockType.none, staged.content.getBlock(.{ 1, 2, 3 }));
}
test "fallible chunk staging preserves source through every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseFallibleChunkPreparation, .{});
}

test {
    _ = roads;
    _ = block_rules;
    _ = @import("timer_kernel.zig");
    _ = @import("chunk_metadata.zig");
}

fn exerciseOptimisticAdmission(allocator: std.mem.Allocator) !void {
    var client = try World.init(allocator, &test_layout);
    defer client.deinit();
    try client.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    client.allocator = allocator;
    const before_stamp = client.validation_revision;
    const result = client.enqueueOptimistic(.{ .block = .{ 1, 1, 1 }, .action = .{ .put = .country_road_adaptive } }, true) catch |err| {
        const source = client.getChunk(.{ 0, 0, 0 }).?;
        try std.testing.expectEqual(BlockType.none, source.content.getBlock(.{ 1, 1, 1 }));
        try std.testing.expectEqual(@as(usize, 0), source.metadata.roads.items.len);
        try std.testing.expectEqual(@as(usize, 0), source.metadata.constructed.items.len);
        try std.testing.expectEqual(@as(usize, 0), client.pending_operations.items.len);
        try std.testing.expectEqual(before_stamp, client.validation_revision);
        return err;
    };
    try std.testing.expectEqual(OperationStatus.success, result);
    try std.testing.expectEqual(@as(usize, 1), client.pending_operations.items.len);
    try std.testing.expect(client.pendingOperationBytes() <= client.pending_byte_limit);
}
test "optimistic admission prepares every allocation before changing client state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseOptimisticAdmission, .{});
}
test "full optimistic count or byte budget rejects before mutation or validation" {
    var client = try World.init(std.testing.allocator, &test_layout);
    defer client.deinit();
    try client.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    var calls: usize = 0;
    client.preview_call_counter = &calls;
    client.pending_operation_limit = 0;
    const op: BlockOperation = .{ .block = .{ 1, 1, 1 }, .action = .{ .put = .dirt } };
    try std.testing.expectEqual(OperationStatus.resource_exhausted, client.tryOperation(op).status);
    try std.testing.expectEqual(@as(usize, 0), calls);
    client.pending_operation_limit = 1;
    client.pending_byte_limit = 1;
    client.setBlockUnchecked(op.block, .dirt);
    try std.testing.expectEqual(OperationStatus.resource_exhausted, client.last_edit_result.?.status);
    try std.testing.expectEqual(BlockType.none, client.getChunk(.{ 0, 0, 0 }).?.content.getBlock(.{ 1, 1, 1 }));
    try std.testing.expectEqual(@as(usize, 0), client.pending_operations.items.len);
}

test "snapshot rollback allocates before mutating optimistic state" {
    // Only fail the rollback preflight; replay intentionally reports deferred
    // pressure as resource_exhausted rather than discarding received authority.
    var client = try World.init(std.testing.allocator, &test_layout);
    defer client.deinit();
    try client.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    client.setBlockUnchecked(.{ 1, 1, 1 }, .dirt);
    const stamp = client.validation_revision;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    client.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, client.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty()));
    try std.testing.expectEqual(BlockType.dirt, client.getChunk(.{ 0, 0, 0 }).?.content.getBlock(.{ 1, 1, 1 }));
    try std.testing.expectEqual(stamp, client.validation_revision);
    try std.testing.expectEqual(@as(usize, 1), client.pending_operations.items.len);
}
test "rejected optimistic command survives resource pressure then retires on safe rebase" {
    var client = try World.init(std.testing.allocator, &test_layout);
    defer client.deinit();
    try client.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    client.setBlockUnchecked(.{ 1, 1, 1 }, .dirt);
    client.pending_operations.items[0].request_id = 1;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    client.allocator = failing.allocator();
    client.acknowledgeOperationResult(1, .constraint_violation);
    try std.testing.expectEqual(@as(usize, 1), client.pending_operations.items.len);
    try std.testing.expectEqual(OperationStatus.constraint_violation, client.pending_operations.items[0].resolved_status.?);
    client.allocator = std.testing.allocator;
    try client.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    try std.testing.expectEqual(@as(usize, 0), client.pending_operations.items.len);
    try std.testing.expectEqual(BlockType.none, client.getChunk(.{ 0, 0, 0 }).?.content.getBlock(.{ 1, 1, 1 }));
}

fn insertTestBlueprint(world: *World, id: u64, origin: [3]u32, size: blueprint.Size, cells: []const BlockType) !void {
    var count: u32 = 0;
    for (cells) |material| if (material != .none) {
        count += 1;
    };
    var saved: blueprint_runtime.SavedDefinition = .{ .id = id, .owner = 1, .name = try world.allocator.dupe(u8, "Fixture"), .definition = .{ .size = size, .cells = try world.allocator.dupe(BlockType, cells), .target_count = count } };
    world.blueprints.insertDefinition(world.allocator, saved) catch |err| {
        saved.deinit(world.allocator);
        return err;
    };
    var instance = try world.blueprints.prepareInstance(world.allocator, world.layout, id, id, 1, origin, 0);
    world.blueprints.insertInstance(world.allocator, world.layout, instance) catch |err| {
        instance.deinit(world.allocator);
        return err;
    };
}
fn setTestPhysical(world: *World, cell: [3]u32, material: BlockType) !void {
    const coords, const local = splitBlockCoords(cell);
    if (!world.hasChunk(coords)) try world.insertChunk(coords, WorldChunk.initEmpty());
    const chunk = world.chunks.getPtr(world.layout.encodeChunkCoords(coords)).?;
    try std.testing.expectEqual(OperationStatus.success, try chunk.tryApply(world.allocator, local, .{ .put = material }));
}

test "ordinary put preview work is independent of dense construction and pending targets" {
    const Metrics = struct {
        reads: usize,
        allocations: usize,
        bytes: usize,

        fn measure(world: *World, operation: BlockOperation) !@This() {
            var counted = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            const original_allocator = world.allocator;
            world.allocator = counted.allocator();
            defer world.allocator = original_allocator;
            var reads: usize = 0;
            world.physical_read_counter = &reads;
            defer world.physical_read_counter = null;
            try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
            return .{ .reads = reads, .allocations = counted.allocations, .bytes = counted.allocated_bytes };
        }
    };
    const a = std.testing.allocator;
    const target = [3]u32{ 10, 10, 70 };
    const operation: BlockOperation = .{ .block = target, .action = .{ .put = .tree_trunk } };
    for ([_]bool{ false, true }) |with_sites| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        for (67..70) |z| for (9..12) |y| for (9..12) |x| try setTestPhysical(&world, .{ @intCast(x), @intCast(y), @intCast(z) }, .stone);
        if (with_sites) try insertTestBlueprint(&world, 1, .{ 25, 25, 74 }, .{ 1, 1, 1 }, &.{.water});
        const sparse = try Metrics.measure(&world, operation);

        // These valid cells are in the edit window and above the new target.
        // Eager collection costs memory even if dependent checking were skipped.
        for (74..78) |z| for (2..10) |y| for (2..10) |x| {
            const cell: [3]u32 = .{ @intCast(x), @intCast(y), @intCast(z) };
            try setTestPhysical(&world, cell, .water);
            const coords, const local = splitBlockCoords(cell);
            try world.chunks.getPtr(world.layout.encodeChunkCoords(coords)).?.metadata.tryMarkConstructed(a, transformations.index(local));
        };
        if (with_sites) try insertTestBlueprint(&world, 2, .{ 12, 12, 74 }, .{ 8, 8, 4 }, &(@as([256]BlockType, @splat(.water))));
        const dense = try Metrics.measure(&world, operation);
        try std.testing.expectEqualDeep(sparse, dense);
        try std.testing.expectEqual(BlockType.none, world.reader().get(.{ target[0], target[1], target[2] }).?);
        try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
        if (with_sites) {
            try std.testing.expectEqual(@as(u32, 1), world.blueprints.instances.get(1).?.remaining);
            try std.testing.expectEqual(@as(u32, 256), world.blueprints.instances.get(2).?.remaining);
            try std.testing.expectEqual(BlockType.water, world.blueprints.targetAt(.{ 12, 12, 74 }).?.material);
        }
    }
}

test "ordinary puts check physical and completed targets without reading constructions above them" {
    const Probe = struct {
        world: *const World,
        foundation_reads: usize = 0,
        above_reads: usize = 0,

        fn read(context: *anyopaque, block: [3]u32) ?BlockType {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u32, &block, &.{ 10, 10, 69 })) self.foundation_reads += 1;
            if (block[2] > 70) self.above_reads += 1;
            return self.world.reader().get(.{ block[0], block[1], block[2] });
        }
    };
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    // Limestone retains a single-cell reset so each proof has one foundation probe.
    try setTestPhysical(&world, .{ 10, 10, 69 }, .limestone);
    try setTestPhysical(&world, .{ 10, 10, 71 }, .water);
    try insertTestBlueprint(&world, 1, .{ 12, 12, 74 }, .{ 8, 8, 4 }, &(@as([256]BlockType, @splat(.water))));
    const operation: BlockOperation = .{ .block = .{ 10, 10, 70 }, .action = .{ .put = .tree_trunk } };
    const constructed = [_]block_rules.Cell{.{ 10, 10, 71 }};
    var probe: Probe = .{ .world = &world };
    const reader: block_rules.Reader = .{ .layout = world.layout, .context = &probe, .block_at = Probe.read };
    try std.testing.expectEqual(OperationStatus.success, validateEdit(a, reader, &constructed, operation).status);
    try std.testing.expectEqual(@as(usize, 1), probe.foundation_reads);
    try std.testing.expectEqual(@as(usize, 0), probe.above_reads);
    probe.foundation_reads = 0;
    try std.testing.expectEqual(OperationStatus.success, validateCompletedEdit(a, reader, &world.blueprints, &constructed, operation).status);
    // The physical and completed views each perform their own limestone probe.
    try std.testing.expectEqual(@as(usize, 2), probe.foundation_reads);
    try std.testing.expectEqual(@as(usize, 0), probe.above_reads);
    try std.testing.expectEqual(@as(u32, 256), world.blueprints.instances.get(1).?.remaining);
}

test "ordinary put still requires physical support when the completed target is valid" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    for (66..69) |z| for (9..12) |y| for (9..12) |x| try setTestPhysical(&world, .{ @intCast(x), @intCast(y), @intCast(z) }, .stone);
    try insertTestBlueprint(&world, 1, .{ 10, 10, 69 }, .{ 1, 1, 1 }, &.{.tree_trunk});
    const operation: BlockOperation = .{ .block = .{ 10, 10, 70 }, .action = .{ .put = .tree_trunk } };
    var completed: blueprint_runtime.CompletedReader = .{ .physical = world.reader(), .state = &world.blueprints };
    var validator: block_rules.Validator = .{ .allocator = a, .reader = completed.reader(), .edit = .{ .cell = .{ 10, 10, 70 }, .material = .tree_trunk } };
    defer validator.deinit();
    try std.testing.expect(validator.checkPlacement(.{ 10, 10, 70 }, .tree_trunk) == null);
    const result = world.tryOperation(operation);
    try std.testing.expectEqual(OperationStatus.constraint_violation, result.status);
    try std.testing.expectEqual(block_rules.Reason.missing_foundation, result.failure.?.reason);
    try std.testing.expectEqual(BlockType.none, world.reader().get(.{ 10, 10, 70 }).?);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
    try std.testing.expectEqual(@as(u32, 1), world.blueprints.instances.get(1).?.remaining);
    try std.testing.expectEqual(BlockType.tree_trunk, world.blueprints.targetAt(.{ 10, 10, 69 }).?.material);
}

test "blueprint optimistic fulfillment uses at most five support reads and no ordinary or road work" {
    var client = try World.init(std.testing.allocator, &test_layout);
    defer client.deinit();
    const cell: [3]u32 = .{ 10, 10, 10 };
    try client.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    try insertTestBlueprint(&client, 1, cell, .{ 2, 1, 1 }, &.{ .planks, .planks });
    const operation: BlockOperation = .{ .block = cell, .action = .{ .put = .planks }, .blueprint = .{ .instance_id = 1, .cell_index = 0 } };
    var reads: usize = 0;
    var ordinary: usize = 0;
    var roads_count: usize = 0;
    client.physical_read_counter = &reads;
    client.ordinary_preview_counter = &ordinary;
    client.road_plan_counter = &roads_count;
    // The neighboring miniature does not provide real support.
    try std.testing.expectEqual(OperationStatus.constraint_violation, client.tryOperation(operation).status);
    try std.testing.expectEqual(@as(usize, 6), reads); // One occupancy read plus five support reads.
    try std.testing.expectEqual(@as(usize, 0), ordinary);
    try std.testing.expectEqual(@as(usize, 0), roads_count);
    try setTestPhysical(&client, .{ 10, 10, 9 }, .sand);
    reads = 0;
    try std.testing.expectEqual(OperationStatus.success, client.tryOperation(operation).status);
    try std.testing.expectEqual(@as(usize, 2), reads); // Target and any actual block below.
    try std.testing.expectEqual(@as(usize, 0), ordinary);
    try std.testing.expectEqual(@as(usize, 0), roads_count);
    try std.testing.expectEqual(@as(u32, 2), client.blueprints.instances.get(1).?.remaining);
    try std.testing.expect(!client.blueprints.instances.get(1).?.isFulfilled(0));
    try std.testing.expectEqual(BlockType.planks, client.plannedBlock(cell).?);
    client.pending_operations.items[0].request_id = 4;
    client.acknowledgeOperationResult(4, .constraint_violation);
    try std.testing.expectEqual(BlockType.none, client.reader().get(.{ 10, 10, 10 }).?);
    try std.testing.expect(client.blueprints.targetAt(cell) != null);
    try std.testing.expectEqual(@as(u32, 2), client.blueprints.instances.get(1).?.remaining);
    // A repeated optimistic fill can be rebased without changing authoritative progress.
    try std.testing.expectEqual(OperationStatus.success, client.tryOperation(operation).status);
    client.pending_operations.items[0].request_id = 5;
    var baseline = WorldChunk.initEmpty();
    _ = try baseline.tryApply(std.testing.allocator, .{ 10, 10, 9 }, .{ .put = .sand });
    try client.insertChunk(.{ 0, 0, 0 }, baseline);
    try std.testing.expectEqual(BlockType.planks, client.reader().get(.{ 10, 10, 10 }).?);
    try std.testing.expectEqual(@as(u32, 2), client.blueprints.instances.get(1).?.remaining);
    try std.testing.expectEqual(@as(usize, 0), roads_count);
    try client.applyBlueprintChanges(&.{.{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } }});
    client.acknowledgeOperationResult(5, .success);
    try std.testing.expectEqual(@as(u32, 1), client.blueprints.instances.get(1).?.remaining);
    try std.testing.expect(client.blueprints.targetAt(cell) == null);
}

test "blueprint quarry support client masks below and XY while preserving physical occupancy" {
    const a = std.testing.allocator;
    const Occupied = struct {
        fn read(_: *anyopaque, _: [3]u32) ?BlockType {
            return .stone;
        }
        fn air(_: *const anyopaque, _: [3]u32) ?bool {
            return true;
        }
    };
    const cases = [_]struct { target: BlockType, neighbor: BlockType }{
        .{ .target = .planks, .neighbor = .planks },
        .{ .target = .crushed_stone, .neighbor = .limestone },
        .{ .target = .rebar, .neighbor = .reinforced_concrete },
        .{ .target = .dirt, .neighbor = .grass },
    };
    for (cases) |case| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        const cell: [3]u32 = .{ 31, 10, 70 };
        const below: [3]u32 = .{ 31, 10, 69 };
        const right: [3]u32 = .{ 32, 10, 70 };
        const left: [3]u32 = .{ 30, 10, 70 };
        try setTestPhysical(&world, below, .grass);
        try setTestPhysical(&world, right, case.neighbor);
        try insertTestBlueprint(&world, 1, cell, .{ 1, 1, 1 }, &.{case.target});
        const operation: BlockOperation = .{ .block = cell, .action = .{ .put = case.target }, .blueprint = .{ .instance_id = 1, .cell_index = 0 } };
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
        const first: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = below, .size = .{ 1, 1, 1 } } };
        const second: extraction_zone_state.Record = .{ .id = 2, .bounds = .{ .min = right, .size = .{ 1, 1, 1 } } };
        try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(below)[0]), &.{first});
        // The real XY route remains valid until its separate quarry is known.
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
        try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(right)[0]), &.{second});
        var reads: usize = 0;
        var ordinary: usize = 0;
        var road_plans: usize = 0;
        world.physical_read_counter = &reads;
        world.ordinary_preview_counter = &ordinary;
        world.road_plan_counter = &road_plans;
        try std.testing.expectEqual(OperationStatus.constraint_violation, world.tryOperation(operation).status);
        try std.testing.expect(reads <= 6); // Occupancy plus at most five support neighbors.
        try std.testing.expectEqual(@as(usize, 0), ordinary);
        try std.testing.expectEqual(@as(usize, 0), road_plans);
        try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
        try std.testing.expectEqual(@as(u32, 1), world.blueprints.instances.get(1).?.remaining);
        try std.testing.expectEqual(case.neighbor, world.physicalBlock(right).?);
        try std.testing.expectEqual(BlockType.grass, world.plannedBlock(below).?);
        try std.testing.expect(try world.isBlockSolid(below));

        // An independent real neighbor resumes the same legacy obligation.
        try setTestPhysical(&world, left, case.neighbor);
        try std.testing.expectEqual(OperationStatus.success, world.tryOperation(operation).status);
        try std.testing.expectEqual(@as(usize, 1), world.pending_operations.items.len);
        world.pending_operations.items[0].request_id = 1;
        world.acknowledgeOperationResult(1, .constraint_violation);
        // Target occupancy must never be read through the support mask.
        const occupied: block_rules.Reader = .{ .layout = world.layout, .context = &world, .block_at = Occupied.read, .support_air = .{ .context = &world, .contains = Occupied.air } };
        try std.testing.expectEqual(OperationStatus.already_exists, validateBlueprintFulfillment(occupied, &world.blueprints, operation).status);
    }
}

test "blueprint quarry support waits for invalidated discovery without ordinary validation" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const cell: [3]u32 = .{ 10, 10, 64 };
    const below: [3]u32 = .{ 10, 10, 63 };
    const coords, const local = splitBlockCoords(below);
    const id = world.layout.encodeChunkCoords(coords);
    try world.insertChunk(splitBlockCoords(cell)[0], WorldChunk.initEmpty());
    try insertTestBlueprint(&world, 1, cell, .{ 1, 1, 1 }, &.{.planks});
    const record: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = below, .size = .{ 1, 1, 1 } } };
    const snapshot: extraction_zone_stream.Snapshot = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 0, .revision = 1, .claims = &.{record}, .cells = &.{.{ .index = transformations.index(local), .value = .{ .material = .grass } }} };
    var terrain = WorldChunk.initEmpty();
    try world.insertStreamedTerrain(coords, &terrain, 7, 0, .{ .snapshot = snapshot });
    const operation: BlockOperation = .{ .block = cell, .action = .{ .put = .planks }, .blueprint = .{ .instance_id = 1, .cell_index = 0 } };
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(operation).status);
    world.invalidateExtractionSource(id);
    try std.testing.expectEqual(OperationStatus.missing_data, world.tryOperation(operation).status);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
    terrain = WorldChunk.initEmpty();
    try world.insertStreamedTerrain(coords, &terrain, 7, 0, .{ .snapshot = snapshot });
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(operation).status);
    try setTestPhysical(&world, .{ 11, 10, 64 }, .planks);
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
}

test "blueprint target identity, unknown capture data, and whole-box extraction restrictions" {
    var client = try World.init(std.testing.allocator, &test_layout);
    defer client.deinit();
    try insertTestBlueprint(&client, 1, .{ 30, 10, 10 }, .{ 3, 1, 1 }, &.{ .planks, .none, .planks });
    // Definition/progress owns target contents independently of terrain cache
    // residency; the cavity still needs its ordinary terrain source.
    try std.testing.expectEqual(@as(?BlockType, .planks), client.plannedBlock(.{ 32, 10, 10 }));
    try std.testing.expectEqual(@as(?BlockType, null), client.plannedBlock(.{ 31, 10, 10 }));
    try client.insertChunk(.{ 0, 0, 0 }, WorldChunk.initEmpty());
    try std.testing.expectEqual(BlockType.planks, client.plannedBlock(.{ 30, 10, 10 }).?);
    const stale: BlockOperation = .{ .block = .{ 30, 10, 10 }, .action = .{ .put = .planks }, .blueprint = .{ .instance_id = 9, .cell_index = 0 } };
    try std.testing.expectEqual(OperationStatus.target_changed, client.previewOperation(stale).status);
    const wrong: BlockOperation = .{ .block = .{ 30, 10, 10 }, .action = .{ .put = .dirt }, .blueprint = .{ .instance_id = 1, .cell_index = 0 } };
    try std.testing.expectEqual(OperationStatus.inventory_mismatch, client.previewOperation(wrong).status);
    try insertTestBlueprint(&client, 2, .{ 20, 10, 10 }, .{ 1, 1, 1 }, &.{.dirt});
    for ([_]BlockType{ .grass, .packed_dirt }) |unplaceable| {
        const invalid: BlockOperation = .{ .block = .{ 20, 10, 10 }, .action = .{ .put = unplaceable }, .blueprint = .{ .instance_id = 2, .cell_index = 0 } };
        try std.testing.expectEqual(OperationStatus.inventory_mismatch, client.previewOperation(invalid).status);
    }
    try std.testing.expectEqual(OperationStatus.target_changed, client.previewOperation(.{ .block = .{ 30, 10, 10 }, .action = .{ .put = .planks } }).status);
    try setTestPhysical(&client, .{ 31, 10, 10 }, .stone);
    try std.testing.expectEqual(OperationStatus.constraint_violation, client.previewOperation(.{ .block = .{ 31, 10, 10 }, .action = .remove }).status);
}

test "road formation and optimistic replay preserve real and pending overhead roads without a wider construction scan" {
    const a = std.testing.allocator;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    for ([_]bool{ false, true }) |planned| {
        var client = try World.init(a, &layout);
        defer client.deinit();
        for (1..3) |z| for (1..3) |y| for (1..3) |x| try client.insertChunk(.{ @intCast(x), @intCast(y), @intCast(z) }, WorldChunk.initEmpty());
        for (64..69) |x| try setTestPhysical(&client, .{ @intCast(x), 64, 69 }, .stone);
        try setTestPhysical(&client, .{ 69, 64, 68 }, .stone);
        try setTestPhysical(&client, .{ 64, 64, 70 }, .country_road_solid);
        for (65..69) |x| {
            const road: [3]u32 = .{ @intCast(x), 64, 70 };
            try setTestPhysical(&client, road, .country_road_adaptive);
            const road_coords, const road_local = splitBlockCoords(road);
            try client.chunks.getPtr(layout.encodeChunkCoords(road_coords)).?.metadata.tryMarkConstructed(a, transformations.index(road_local));
        }
        const overhead: [3]u32 = .{ 66, 64, 71 };
        if (planned) {
            try insertTestBlueprint(&client, 1, overhead, .{ 1, 1, 1 }, &.{.country_road_solid});
        } else {
            try setTestPhysical(&client, overhead, .country_road_solid);
            const coords, const local = splitBlockCoords(overhead);
            try client.chunks.getPtr(layout.encodeChunkCoords(coords)).?.metadata.tryMarkConstructed(a, transformations.index(local));
        }
        // This invalid block is outside the endpoint's ordinary edit window,
        // but inside the former validation halo around the changed road shapes.
        try setTestPhysical(&client, .{ 38, 64, 70 }, .planks);
        try client.chunks.getPtr(layout.encodeChunkCoords(.{ 1, 2, 2 })).?.metadata.tryMarkConstructed(a, transformations.index(.{ 6, 0, 6 }));
        const coords: ChunkCoords = .{ 2, 2, 2 };
        var baseline = try client.getChunk(coords).?.tryClone(a);
        baseline.chunk_revision = 1;
        const operation: BlockOperation = .{ .block = .{ 69, 64, 69 }, .action = .{ .put = .country_road_solid } };
        try std.testing.expectEqual(OperationStatus.success, client.previewOperation(operation).status);
        try std.testing.expectEqual(OperationStatus.success, client.tryOperation(operation).status);
        client.pending_operations.items[0].request_id = 1;
        // A fresh authoritative baseline replays the intent and its saved formation.
        try client.insertChunk(coords, baseline);
        for (65..69) |x| try std.testing.expect(client.customShape(.{ @intCast(x), 64, 70 }).? == .slope);
        try std.testing.expectEqual(BlockType.country_road_solid, client.reader().get(.{ 69, 64, 69 }).?);
        try std.testing.expectEqual(@as(usize, 1), client.pending_operations.items.len);
        if (planned) {
            try std.testing.expectEqual(@as(u32, 1), client.blueprints.instances.get(1).?.remaining);
            try std.testing.expect(client.blueprints.targetAt(overhead) != null);
            try std.testing.expectEqual(BlockType.none, client.reader().get(.{ 66, 64, 71 }).?);
            try std.testing.expectEqual(OperationStatus.target_changed, client.previewOperation(.{ .block = overhead, .action = .{ .put = .country_road_solid } }).status);
        } else try std.testing.expectEqual(BlockType.country_road_solid, client.reader().get(.{ 66, 64, 71 }).?);
        // Removing an actual foundation remains a material edit with dependents.
        const rejected = client.tryOperation(.{ .block = .{ 66, 64, 69 }, .action = .remove });
        try std.testing.expectEqual(OperationStatus.constraint_violation, rejected.status);
        try std.testing.expectEqual(block_rules.Reason.would_remove_support, rejected.failure.?.reason);
        try std.testing.expectEqual(BlockType.stone, client.reader().get(.{ 66, 64, 69 }).?);
        try std.testing.expectEqual(@as(usize, 1), client.pending_operations.items.len);
    }
}

test "ordinary bridge placement commits above a pending crushed column and protects its side support" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var client = try World.init(std.testing.allocator, &layout);
    defer client.deinit();
    for (1..3) |z| for (1..3) |y| for (1..3) |x| try client.insertChunk(.{ @intCast(x), @intCast(y), @intCast(z) }, WorldChunk.initEmpty());
    try insertTestBlueprint(&client, 1, .{ 64, 64, 60 }, .{ 1, 1, 6 }, &(@as([6]BlockType, @splat(.crushed_stone))));
    for (57..60) |z| for (63..66) |y| for (63..66) |x| try setTestPhysical(&client, .{ @intCast(x), @intCast(y), @intCast(z) }, .stone);
    for ([_]u32{ 63, 65 }) |x| {
        try setTestPhysical(&client, .{ x, 64, 65 }, .stone);
        try setTestPhysical(&client, .{ x, 64, 66 }, .stone);
    }
    const operation: BlockOperation = .{ .block = .{ 64, 64, 66 }, .action = .{ .put = .crushed_stone } };
    try std.testing.expectEqual(OperationStatus.success, validateEdit(std.testing.allocator, client.reader(), &.{}, operation).status);
    try std.testing.expectEqual(OperationStatus.success, client.previewOperation(operation).status);
    try std.testing.expectEqual(OperationStatus.success, client.tryOperation(operation).status);
    try std.testing.expectEqual(BlockType.crushed_stone, client.reader().get(.{ 64, 64, 66 }).?);
    try std.testing.expectEqual(@as(usize, 1), client.pending_operations.items.len);
    try std.testing.expectEqual(@as(u32, 6), client.blueprints.instances.get(1).?.remaining);
    for (60..66) |z| {
        const target = client.blueprints.targetAt(.{ 64, 64, @intCast(z) }).?;
        try std.testing.expectEqual(@as(u64, 1), target.instance_id);
        try std.testing.expectEqual(BlockType.crushed_stone, target.material);
    }
    try std.testing.expectEqual(OperationStatus.target_changed, client.previewOperation(.{ .block = .{ 64, 64, 61 }, .action = .{ .put = .planks } }).status);
    const removal = client.tryOperation(.{ .block = .{ 63, 64, 66 }, .action = .remove });
    try std.testing.expectEqual(OperationStatus.constraint_violation, removal.status);
    try std.testing.expectEqual(block_rules.Reason.would_remove_support, removal.failure.?.reason);
    try std.testing.expectEqual(BlockType.stone, client.reader().get(.{ 63, 64, 66 }).?);
    try std.testing.expectEqual(@as(usize, 1), client.pending_operations.items.len);
    try std.testing.expectEqual(@as(u32, 6), client.blueprints.instances.get(1).?.remaining);
}

test "sand and water or snow commit in either order with and without pending sites" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const sand: [3]u32 = .{ 64, 64, 60 };
    const above: [3]u32 = .{ 64, 64, 61 };
    for ([_]BlockType{ .water, .snow }) |material| {
        for ([_]bool{ false, true }) |sand_first| {
            for ([_]bool{ false, true }) |pending_site| {
                var client = try World.init(std.testing.allocator, &layout);
                defer client.deinit();
                for (1..3) |z| for (1..3) |y| for (1..3) |x| try client.insertChunk(.{ @intCast(x), @intCast(y), @intCast(z) }, WorldChunk.initEmpty());
                for (63..66) |y| for (63..66) |x| try setTestPhysical(&client, .{ @intCast(x), @intCast(y), 59 }, .stone);
                if (pending_site) {
                    try setTestPhysical(&client, .{ 80, 80, 59 }, .stone);
                    try insertTestBlueprint(&client, 1, .{ 80, 80, 60 }, .{ 1, 1, 1 }, &.{.planks});
                }
                const operations = [_]BlockOperation{
                    .{ .block = sand, .action = .{ .put = .sand } },
                    .{ .block = above, .action = .{ .put = material } },
                };
                const first: usize = if (sand_first) 0 else 1;
                for ([_]usize{ first, 1 - first }) |index| {
                    try std.testing.expectEqual(OperationStatus.success, client.previewOperation(operations[index]).status);
                    try std.testing.expectEqual(OperationStatus.success, client.tryOperation(operations[index]).status);
                }
                try std.testing.expectEqual(BlockType.sand, client.reader().get(.{ sand[0], sand[1], sand[2] }).?);
                try std.testing.expectEqual(material, client.reader().get(.{ above[0], above[1], above[2] }).?);
                try std.testing.expectEqual(@as(usize, 2), client.pending_operations.items.len);
                if (pending_site) {
                    try std.testing.expectEqual(@as(u32, 1), client.blueprints.instances.get(1).?.remaining);
                    try std.testing.expectEqual(BlockType.planks, client.blueprints.targetAt(.{ 80, 80, 60 }).?.material);
                    try std.testing.expectEqual(BlockType.none, client.reader().get(.{ 80, 80, 60 }).?);
                }
                // Additive acceptance does not weaken a constructed sand footprint.
                const removal = client.tryOperation(.{ .block = .{ 63, 63, 59 }, .action = .remove });
                try std.testing.expectEqual(OperationStatus.constraint_violation, removal.status);
                try std.testing.expectEqual(block_rules.Reason.would_remove_support, removal.failure.?.reason);
                try std.testing.expectEqual(BlockType.stone, client.reader().get(.{ 63, 63, 59 }).?);
                try std.testing.expectEqual(@as(usize, 2), client.pending_operations.items.len);
            }
        }
    }
}

test "neighboring sites retain a global completion order after safe external support removal" {
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    var client = try World.init(std.testing.allocator, &layout);
    defer client.deinit();
    for (1..3) |z| for (1..3) |y| for (1..3) |x| try client.insertChunk(.{ @intCast(x), @intCast(y), @intCast(z) }, WorldChunk.initEmpty());
    try insertTestBlueprint(&client, 1, .{ 64, 64, 64 }, .{ 1, 1, 1 }, &.{.planks});
    try insertTestBlueprint(&client, 2, .{ 65, 64, 64 }, .{ 1, 1, 1 }, &.{.planks});
    // Each removable mineral source is valid on a full stone platform. The
    // shared platform lies below both sources, so removing A cannot damage B's.
    for (60..63) |z| for (63..66) |y| for (63..67) |x| try setTestPhysical(&client, .{ @intCast(x), @intCast(y), @intCast(z) }, .stone);
    try setTestPhysical(&client, .{ 64, 64, 63 }, .crushed_stone);
    try setTestPhysical(&client, .{ 65, 64, 63 }, .crushed_stone);
    {
        var completed: blueprint_runtime.CompletedReader = .{ .physical = client.reader(), .state = &client.blueprints };
        var initial: block_rules.Validator = .{ .allocator = std.testing.allocator, .reader = completed.reader() };
        defer initial.deinit();
        for ([_]block_rules.Cell{ .{ 64, 64, 63 }, .{ 65, 64, 63 }, .{ 64, 64, 64 }, .{ 65, 64, 64 } }) |cell| {
            try std.testing.expect(initial.checkExisting(cell) == null);
        }
    }
    // A may rely on completed B, but removing their final real support is invalid.
    try std.testing.expectEqual(OperationStatus.success, client.tryOperation(.{ .block = .{ 64, 64, 63 }, .action = .remove }).status);
    try std.testing.expectEqual(OperationStatus.constraint_violation, client.previewOperation(.{ .block = .{ 65, 64, 63 }, .action = .remove }).status);
    const first: BlockOperation = .{ .block = .{ 64, 64, 64 }, .action = .{ .put = .planks }, .blueprint = .{ .instance_id = 1, .cell_index = 0 } };
    const second: BlockOperation = .{ .block = .{ 65, 64, 64 }, .action = .{ .put = .planks }, .blueprint = .{ .instance_id = 2, .cell_index = 0 } };
    try std.testing.expectEqual(OperationStatus.constraint_violation, client.previewOperation(first).status);
    try std.testing.expectEqual(OperationStatus.success, client.tryOperation(second).status);
    try std.testing.expectEqual(OperationStatus.success, client.tryOperation(first).status);
    try client.applyBlueprintChanges(&.{ .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } }, .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } } });
    try std.testing.expectEqual(blueprint_runtime.Phase.materializing, client.blueprints.instances.get(1).?.phase);
    try std.testing.expectEqual(blueprint_runtime.Phase.materializing, client.blueprints.instances.get(2).?.phase);
    var ordinary: block_rules.Validator = .{ .allocator = std.testing.allocator, .reader = client.reader() };
    defer ordinary.deinit();
    try std.testing.expect(ordinary.checkExisting(.{ 64, 64, 64 }) == null);
    try std.testing.expect(ordinary.checkExisting(.{ 65, 64, 64 }) == null);
}

fn blueprintPackageAllocationScenario(a: std.mem.Allocator) !void {
    var client = try World.init(a, &test_layout);
    defer client.deinit();
    var source: blueprint_runtime.State = .{ .layout = client.layout };
    defer source.deinit(a);
    const name = try a.dupe(u8, "Batch");
    const cells = a.dupe(BlockType, &.{ .planks, .planks }) catch |err| {
        a.free(name);
        return err;
    };
    var definition: blueprint_runtime.SavedDefinition = .{ .id = 1, .owner = 1, .name = name, .definition = .{ .size = .{ 2, 1, 1 }, .cells = cells, .target_count = 2 } };
    source.insertDefinition(a, definition) catch |err| {
        definition.deinit(a);
        return err;
    };
    var first = try source.prepareInstance(a, client.layout, 1, 1, 1, .{ 2, 2, 2 }, 0);
    defer first.deinit(a);
    var second = try source.prepareInstance(a, client.layout, 2, 1, 1, .{ 5, 2, 2 }, 0);
    defer second.deinit(a);
    const changes = [_]blueprint_runtime.Change{ .{ .definition = source.definitions.get(1).? }, .{ .instance = first }, .{ .instance = second }, .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } } };
    client.applyBlueprintChanges(&changes) catch |err| {
        try std.testing.expectEqual(@as(u32, 0), client.blueprints.definitions.count());
        try std.testing.expectEqual(@as(u32, 0), client.blueprints.instances.count());
        try std.testing.expectEqual(@as(u32, 0), client.blueprints.chunks.count());
        return err;
    };
    try std.testing.expectEqual(@as(u32, 2), client.blueprints.instances.count());
    try std.testing.expect(client.blueprints.targetAt(.{ 2, 2, 2 }) == null);
    try std.testing.expect(client.blueprints.targetAt(.{ 3, 2, 2 }) != null);
    try std.testing.expect(client.blueprints.targetAt(.{ 5, 2, 2 }) != null);
    try client.applyBlueprintChanges(&changes); // Idempotent replay cannot reset progress.
    try std.testing.expectEqual(@as(u32, 1), client.blueprints.instances.get(1).?.remaining);
}
test "client blueprint package preflight is atomic across all allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, blueprintPackageAllocationScenario, .{});
}

test "ordinary completed validation matches physical work with no local pending targets" {
    const a = std.testing.allocator;
    const Site = enum { none, library_only, distant, retired };
    const AllocationWork = enum { none, structural, exhausted };
    const Case = struct {
        operation: BlockOperation,
        status: OperationStatus,
        failure_reason: ?block_rules.Reason = null,
        failure_subject: ?block_rules.Cell = null,
        exact_failure: bool = false,
        missing_cell: ?block_rules.Cell = null,
        mined_type: ?BlockType = null,
        allocation_work: AllocationWork = .none,
    };
    const placement: BlockOperation = .{ .block = .{ 11, 10, 10 }, .action = .{ .put = .planks } };
    const removal: BlockOperation = .{ .block = .{ 11, 10, 11 }, .action = .remove };
    const cases = [_]Case{
        .{ .operation = placement, .status = .success, .allocation_work = .structural },
        .{ .operation = .{ .block = .{ 10, 10, 9 }, .action = .remove }, .status = .constraint_violation, .failure_reason = .would_remove_support, .failure_subject = .{ 10, 10, 10 }, .allocation_work = .structural },
        .{ .operation = removal, .status = .success, .mined_type = .planks, .allocation_work = .structural },
        .{ .operation = .{ .block = .{ 10, 10, 10 }, .action = .{ .put = .planks } }, .status = .already_exists },
        .{ .operation = .{ .block = .{ 12, 10, 10 }, .action = .remove }, .status = .already_removed },
        .{ .operation = .{ .block = .{ 64, 64, 10 }, .action = .{ .put = .planks } }, .status = .missing_data, .failure_reason = .missing_data, .exact_failure = true },
        .{ .operation = .{ .block = .{ 70, 70, 32 }, .action = .{ .put = .tree_trunk } }, .status = .missing_data, .failure_reason = .missing_data, .missing_cell = .{ 70, 70, 31 }, .allocation_work = .structural },
        .{ .operation = .{ .block = .{ 3, 3, 1 }, .action = .remove }, .status = .constraint_violation, .failure_reason = .immutable_cell, .exact_failure = true },
        .{ .operation = .{ .block = .{ 14, 10, 10 }, .action = .remove }, .status = .constraint_violation, .failure_reason = .mining_forbidden, .exact_failure = true },
        .{ .operation = placement, .status = .resource_exhausted, .allocation_work = .exhausted },
        .{ .operation = removal, .status = .resource_exhausted, .allocation_work = .exhausted },
    };
    for (std.enums.values(Site)) |site| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        for (6..9) |z| for (9..12) |y| for (9..12) |x| try setTestPhysical(&world, .{ @intCast(x), @intCast(y), @intCast(z) }, .stone);
        for (9..13) |z| try setTestPhysical(&world, .{ 10, 10, @intCast(z) }, .planks);
        try setTestPhysical(&world, .{ 11, 10, 11 }, .planks);
        try setTestPhysical(&world, .{ 14, 10, 10 }, .packed_dirt);
        // The edited cell is resident, but the cell directly below it is not.
        try world.insertChunk(.{ 2, 2, 1 }, WorldChunk.initEmpty());
        world.immutable_floor = .{ .context = &test_layout, .immutable_at = struct {
            fn contains(_: *const anyopaque, block: [3]u32) bool {
                return block[2] < 2;
            }
        }.contains };
        const constructed = [_]block_rules.Cell{
            .{ 10, 10, 9 }, .{ 10, 10, 10 }, .{ 10, 10, 11 }, .{ 11, 10, 11 }, .{ 10, 10, 12 },
        };
        var reads: usize = 0;
        world.physical_read_counter = &reads;
        if (site != .none) {
            var saved: blueprint_runtime.SavedDefinition = .{ .id = 1, .owner = 1, .name = try a.dupe(u8, "Unused"), .definition = .{ .size = .{ 1, 1, 1 }, .cells = try a.dupe(BlockType, &.{.planks}), .target_count = 1 } };
            defer saved.deinit(a);
            try world.applyBlueprintChanges(&.{.{ .definition = saved }});
        }
        if (site == .distant or site == .retired) {
            const origin: [3]u32 = if (site == .distant) .{ 160, 160, 10 } else .{ 10, 10, 10 };
            const instance = try world.blueprints.prepareInstance(a, world.layout, 1, 1, 1, origin, 0);
            try world.blueprints.insertInstance(a, world.layout, instance);
            if (site == .retired) {
                try std.testing.expect(world.blueprints.fulfill(world.layout, .{ .instance_id = 1, .cell_index = 0 }));
                for (instance.target_groups) |group| {
                    // The prepared handback's matching static snapshot is ready.
                    world.chunks.getPtr(group.chunk_id).?.chunk_revision = 1;
                    try std.testing.expect(world.blueprints.acceptTransfer(.{ .instance_id = 1, .chunk_id = group.chunk_id, .terrain_revision = 1 }));
                }
                try std.testing.expect(world.blueprints.complete(1));
            }
        }
        for (cases) |case| {
            const fail_index: usize = if (case.allocation_work == .exhausted) 0 else std.math.maxInt(usize);
            reads = 0;
            var ordinary = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
            const expected = validateEdit(ordinary.allocator(), world.reader(), &constructed, case.operation);
            try std.testing.expectEqual(case.status, expected.status);
            try std.testing.expectEqual(case.mined_type, expected.mined_type);
            if (case.failure_reason) |reason| {
                try std.testing.expect(expected.failure != null);
                const subject: block_rules.Cell = case.failure_subject orelse .{ case.operation.block[0], case.operation.block[1], case.operation.block[2] };
                try std.testing.expectEqual(reason, expected.failure.?.reason);
                try std.testing.expectEqualDeep(subject, expected.failure.?.subject);
                if (case.exact_failure) try std.testing.expectEqualDeep(block_rules.Failure{ .reason = reason, .subject = subject }, expected.failure.?);
                if (case.missing_cell) |missing| {
                    var found = false;
                    for (expected.failure.?.involved[0..expected.failure.?.involved_count]) |cell| {
                        found = found or @reduce(.And, cell == missing);
                    }
                    try std.testing.expect(found);
                }
            } else try std.testing.expect(expected.failure == null);
            const ordinary_reads = reads;
            switch (case.allocation_work) {
                .none => {
                    try std.testing.expectEqual(@as(usize, 0), ordinary.allocations);
                    try std.testing.expectEqual(@as(usize, 0), ordinary.allocated_bytes);
                },
                .structural => {
                    try std.testing.expect(ordinary_reads > 2);
                    try std.testing.expect(ordinary.allocations > 0);
                },
                .exhausted => try std.testing.expect(ordinary.has_induced_failure),
            }
            try std.testing.expectEqual(case.allocation_work == .exhausted, ordinary.has_induced_failure);
            reads = 0;
            var shared = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
            const actual = validateCompletedEdit(shared.allocator(), world.reader(), &world.blueprints, &constructed, case.operation);
            try std.testing.expectEqualDeep(expected, actual);
            try std.testing.expectEqual(ordinary_reads, reads);
            try std.testing.expectEqual(ordinary.allocations, shared.allocations);
            try std.testing.expectEqual(ordinary.allocated_bytes, shared.allocated_bytes);
            try std.testing.expectEqual(ordinary.has_induced_failure, shared.has_induced_failure);
        }
    }
}

test "ordinary missing target preserves its diagnostic with nearby pending targets" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    try insertTestBlueprint(&world, 1, .{ 64, 64, 10 }, .{ 1, 1, 1 }, &.{.planks});
    const operation: BlockOperation = .{ .block = .{ 65, 64, 10 }, .action = .{ .put = .planks } };
    try std.testing.expect(pendingTargetsMayAffectEdit(world.reader(), &world.blueprints, operation.block));
    var reads: usize = 0;
    world.physical_read_counter = &reads;
    var ordinary = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const expected = validateEdit(ordinary.allocator(), world.reader(), &.{}, operation);
    try std.testing.expectEqualDeep(EditResult{ .status = .missing_data, .failure = .{ .reason = .missing_data, .subject = .{ 65, 64, 10 } } }, expected);
    const ordinary_reads = reads;
    reads = 0;
    var shared = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const actual = validateCompletedEdit(shared.allocator(), world.reader(), &world.blueprints, &.{}, operation);
    try std.testing.expectEqualDeep(expected, actual);
    try std.testing.expectEqual(ordinary_reads, reads);
    try std.testing.expectEqual(@as(usize, 0), ordinary.allocations);
    try std.testing.expectEqual(@as(usize, 0), ordinary.allocated_bytes);
    try std.testing.expectEqual(ordinary.allocations, shared.allocations);
    try std.testing.expectEqual(ordinary.allocated_bytes, shared.allocated_bytes);
    try std.testing.expect(!ordinary.has_induced_failure);
    try std.testing.expect(!shared.has_induced_failure);
}

test "pending target locality covers the full edit cube without scanning targets" {
    const a = std.testing.allocator;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const center = [3]u32{ 80, 80, 80 };
    for (1..4) |z| for (1..4) |y| for (1..4) |x| {
        var world = try World.init(a, &layout);
        defer world.deinit();
        // Include each of the 27 intersecting chunks, even when the chosen cell
        // is outside the exact cube: chunk-level false positives are intentional.
        try insertTestBlueprint(&world, 1, .{ @intCast(x * CHUNK_SIZE), @intCast(y * CHUNK_SIZE), @intCast(z * CHUNK_SIZE) }, .{ 1, 1, 1 }, &.{.planks});
        try std.testing.expect(pendingTargetsMayAffectEdit(world.reader(), &world.blueprints, center));
    };
    for (0..3) |axis| for ([_]i64{ -28, 28 }) |offset| {
        var world = try World.init(a, &layout);
        defer world.deinit();
        var target = center;
        target[axis] = @intCast(@as(i64, center[axis]) + offset);
        try insertTestBlueprint(&world, 1, target, .{ 1, 1, 1 }, &.{.planks});
        try std.testing.expect(pendingTargetsMayAffectEdit(world.reader(), &world.blueprints, center));
    };
    var world = try World.init(a, &layout);
    defer world.deinit();
    try insertTestBlueprint(&world, 1, .{ 160, 160, 160 }, .{ 1, 1, 1 }, &.{.planks});
    try std.testing.expect(!pendingTargetsMayAffectEdit(world.reader(), &world.blueprints, center));
    var custom_reader = world.reader();
    custom_reader.periodic_x = !WorldLayout.wrap_x;
    try std.testing.expect(pendingTargetsMayAffectEdit(custom_reader, &world.blueprints, center));
}

test "ordinary removal still checks planned dependents and their planned support" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |planned_support| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        try setTestPhysical(&world, .{ 10, 10, 9 }, .limestone);
        try setTestPhysical(&world, .{ 10, 10, 10 }, .planks);
        const operation: BlockOperation = .{ .block = .{ 10, 10, 10 }, .action = .remove };
        if (planned_support) {
            try setTestPhysical(&world, .{ 11, 10, 10 }, .planks);
            try setTestPhysical(&world, .{ 12, 10, 9 }, .limestone);
            try insertTestBlueprint(&world, 1, .{ 12, 10, 10 }, .{ 1, 1, 1 }, &.{.planks});
        } else {
            try insertTestBlueprint(&world, 1, .{ 10, 10, 11 }, .{ 1, 1, 1 }, &.{.planks});
        }
        const constructed: []const block_rules.Cell = if (planned_support) &.{.{ 11, 10, 10 }} else &.{};
        const physical = validateEdit(a, world.reader(), constructed, operation);
        const completed = validateCompletedEdit(a, world.reader(), &world.blueprints, constructed, operation);
        try std.testing.expectEqual(if (planned_support) OperationStatus.constraint_violation else .success, physical.status);
        try std.testing.expectEqual(if (planned_support) OperationStatus.success else .constraint_violation, completed.status);
        if (!planned_support) try std.testing.expectEqual(block_rules.Reason.would_remove_support, completed.failure.?.reason);
    }
}

test "remote pending targets cannot bypass active cavity extraction guards" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    var cells = @as([128]BlockType, @splat(.none));
    cells[0] = .planks;
    cells[127] = .planks;
    try insertTestBlueprint(&world, 1, .{ 0, 10, 10 }, .{ 128, 1, 1 }, &cells);
    try setTestPhysical(&world, .{ 64, 10, 10 }, .planks);
    const operation: BlockOperation = .{ .block = .{ 64, 10, 10 }, .action = .remove };
    try std.testing.expect(!pendingTargetsMayAffectEdit(world.reader(), &world.blueprints, operation.block));
    try std.testing.expectEqual(OperationStatus.success, validateEdit(std.testing.allocator, world.reader(), &.{}, operation).status);
    const result = validateCompletedEdit(std.testing.allocator, world.reader(), &world.blueprints, &.{}, operation);
    try std.testing.expectEqual(OperationStatus.constraint_violation, result.status);
    try std.testing.expectEqual(block_rules.Reason.would_remove_support, result.failure.?.reason);
}

test "pending target locality preserves wrapped seam and finite edge protection" {
    const a = std.testing.allocator;
    for ([_][3]u32{ .{ 8, 8, 8 }, .{ 2, 2, 2 } }) |size| {
        const layout = try WorldLayout.init(.{ .size_in_chunks = size });
        var world = try World.init(a, &layout);
        defer world.deinit();
        const edge = layout.size_in_blocks[0] - 1;
        try setTestPhysical(&world, .{ 0, 10, 9 }, .limestone);
        try setTestPhysical(&world, .{ 0, 10, 10 }, .planks);
        try world.insertChunk(.{ @intCast(size[0] - 1), 0, 0 }, WorldChunk.initEmpty());
        try insertTestBlueprint(&world, 1, .{ edge, 10, 10 }, .{ 1, 1, 1 }, &.{.planks});
        const operation: BlockOperation = .{ .block = .{ 0, 10, 10 }, .action = .remove };
        try std.testing.expectEqual(WorldLayout.wrap_x, pendingTargetsMayAffectEdit(world.reader(), &world.blueprints, operation.block));
        const result = validateCompletedEdit(a, world.reader(), &world.blueprints, &.{}, operation);
        try std.testing.expectEqual(if (WorldLayout.wrap_x) OperationStatus.constraint_violation else .success, result.status);
        try std.testing.expect(!pendingTargetsMayAffectEdit(world.reader(), &world.blueprints, .{ 0, layout.size_in_blocks[1] - 1, layout.size_in_blocks[2] - 1 }));
    }
}

test "orphan blueprint identity rejects before ordinary work in an empty world" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    var reads: usize = 0;
    world.physical_read_counter = &reads;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const operation: BlockOperation = .{ .block = .{ 10, 10, 10 }, .action = .{ .put = .planks }, .blueprint = .{ .instance_id = 1, .cell_index = 0 } };
    const result = validateCompletedEdit(failing.allocator(), world.reader(), &world.blueprints, &.{}, operation);
    try std.testing.expectEqual(OperationStatus.target_changed, result.status);
    try std.testing.expectEqual(@as(usize, 0), reads);
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
}

fn expectOrderedBlueprintReplacementTargets(client: *const World) !void {
    const expected = [_]struct { cell: [3]u32, instance_id: u64, cell_index: u32 }{
        .{ .cell = .{ 31, 12, 10 }, .instance_id = 1, .cell_index = 0 },
        .{ .cell = .{ 32, 12, 10 }, .instance_id = 1, .cell_index = 1 },
        .{ .cell = .{ 31, 10, 10 }, .instance_id = 3, .cell_index = 0 },
        .{ .cell = .{ 32, 10, 10 }, .instance_id = 3, .cell_index = 1 },
    };
    for (expected) |value| {
        const target = client.blueprints.targetAt(value.cell).?;
        try std.testing.expectEqual(value.instance_id, target.instance_id);
        try std.testing.expectEqual(value.cell_index, target.cell_index);
        try std.testing.expectEqual(BlockType.planks, target.material);
    }
    for ([_]ChunkCoords{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }) |coords| {
        const chunk = client.blueprints.chunks.get(client.layout.encodeChunkCoords(coords)).?;
        try std.testing.expectEqual(@as(usize, 2), chunk.targets.items.len);
        try std.testing.expectEqual(@as(u32, 2), chunk.lookup.count());
        for (chunk.targets.items, 0..) |cell, slot| try std.testing.expectEqual(slot, chunk.lookup.get(cell).?.chunk_slot);
    }
    for ([_]u64{ 1, 3 }) |id| {
        const instance = client.blueprints.instances.get(id).?;
        try std.testing.expect(instance.active);
        try std.testing.expectEqual(@as(u32, 2), instance.remaining);
        try std.testing.expect(!instance.isFulfilled(0));
        try std.testing.expect(!instance.isFulfilled(1));
    }
}

// Fail only package application, keeping setup outside the failure sweep. The
// testing allocator owns both fixtures and staged allocations and checks leaks.
fn orderedBlueprintReplacementScenario(existing_instance: bool, fail_index: ?usize) !bool {
    const a = std.testing.allocator;
    var client = try World.init(a, &test_layout);
    defer client.deinit();
    // An unrelated instance shares both footprint chunks with A and B.
    try insertTestBlueprint(&client, 1, .{ 31, 12, 10 }, .{ 2, 1, 1 }, &.{ .planks, .planks });
    var source = try World.init(a, &test_layout);
    defer source.deinit();
    try insertTestBlueprint(&source, 2, .{ 31, 10, 10 }, .{ 2, 1, 1 }, &.{ .planks, .planks });
    const saved = source.blueprints.definitions.get(2).?;
    const first = source.blueprints.instances.get(2).?;
    var replacement = try source.blueprints.prepareInstance(a, client.layout, 3, 2, 1, first.origin, 0);
    defer replacement.deinit(a);
    if (existing_instance) {
        try client.applyBlueprintChanges(&.{ .{ .definition = saved }, .{ .instance = first }, .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } } });
    }
    const package = [_]blueprint_runtime.Change{
        .{ .definition = saved },
        .{ .instance = first },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 1 } },
        .{ .transfer = .{ .instance_id = 2, .chunk_id = first.target_groups[0].chunk_id, .terrain_revision = 1 } },
        .{ .transfer = .{ .instance_id = 2, .chunk_id = first.target_groups[1].chunk_id, .terrain_revision = 1 } },
        .{ .complete = .{ .instance_id = 2 } },
        .{ .instance = replacement },
        // Late duplicates must not remove B's targets at the same cells.
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 1 } },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 99 } },
    };
    const changes: []const blueprint_runtime.Change = if (existing_instance) package[3..] else &package;
    const old_revision = client.blueprints.revision;
    const old_max_definition = client.blueprints.max_definition_id;
    const old_max_instance = client.blueprints.max_instance_id;
    const observed_cells = [_][3]u32{ .{ 31, 12, 10 }, .{ 32, 12, 10 }, .{ 31, 10, 10 }, .{ 32, 10, 10 } };
    var old_targets: [observed_cells.len]?blueprint_runtime.Target = undefined;
    for (observed_cells, &old_targets) |cell, *target| target.* = client.blueprints.targetAt(cell);
    if (existing_instance and fail_index == null) {
        try std.testing.expectError(error.Overlap, client.applyBlueprintChanges(&.{ .{ .instance = replacement }, changes[0] }));
        try std.testing.expectEqual(old_revision, client.blueprints.revision);
        for (observed_cells, old_targets) |cell, target| try std.testing.expectEqualDeep(target, client.blueprints.targetAt(cell));
    }
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index orelse std.math.maxInt(usize) });
    client.allocator = failing.allocator();
    const applied = client.applyBlueprintChanges(changes);
    client.allocator = a;
    if (applied) |_| {
        try std.testing.expect(!failing.has_induced_failure);
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(old_revision, client.blueprints.revision);
        try std.testing.expectEqual(old_max_definition, client.blueprints.max_definition_id);
        try std.testing.expectEqual(old_max_instance, client.blueprints.max_instance_id);
        try std.testing.expectEqual(@as(u32, if (existing_instance) 2 else 1), client.blueprints.definitions.count());
        try std.testing.expectEqual(@as(u32, if (existing_instance) 2 else 1), client.blueprints.instances.count());
        try std.testing.expectEqual(@as(u32, 2), client.blueprints.chunks.count());
        try std.testing.expectEqual(@as(usize, 0), client.blueprints.cleanup_queue.items.len);
        try std.testing.expectEqual(@as(usize, 0), client.blueprints.cleanup_head);
        for (observed_cells, old_targets) |cell, target| try std.testing.expectEqualDeep(target, client.blueprints.targetAt(cell));
        if (existing_instance) {
            const unchanged = client.blueprints.instances.get(2).?;
            try std.testing.expect(unchanged.active);
            try std.testing.expectEqual(@as(u32, 1), unchanged.remaining);
            try std.testing.expect(unchanged.isFulfilled(0));
            try std.testing.expect(!unchanged.isFulfilled(1));
        }
        // Every failed preflight must leave the package retryable.
        try client.applyBlueprintChanges(changes);
    }
    try expectOrderedBlueprintReplacementTargets(&client);
    const completed = client.blueprints.instances.get(2).?;
    try std.testing.expect(!completed.active);
    try std.testing.expectEqual(@as(u32, 0), completed.remaining);
    try std.testing.expect(completed.isFulfilled(0));
    try std.testing.expect(completed.isFulfilled(1));
    try std.testing.expectEqualSlices(u64, &.{2}, client.blueprints.cleanup_queue.items);
    try std.testing.expectEqual(@as(u64, 2), client.blueprints.max_definition_id);
    try std.testing.expectEqual(@as(u64, 3), client.blueprints.max_instance_id);
    // Borrowed authoritative payloads and saved library cells stay immutable.
    try std.testing.expectEqualSlices(BlockType, &.{ .planks, .planks }, saved.definition.cells);
    try std.testing.expectEqualSlices(BlockType, saved.definition.cells, client.blueprints.definitions.get(2).?.definition.cells);
    try std.testing.expectEqualSlices(u8, &.{0}, first.fulfilled);
    try std.testing.expectEqualSlices(u8, &.{0}, replacement.fulfilled);
    try std.testing.expectEqual(@as(u32, 2), first.remaining);
    try std.testing.expectEqual(@as(u32, 2), replacement.remaining);
    const applied_revision = client.blueprints.revision;
    try client.applyBlueprintChanges(changes);
    try std.testing.expectEqual(applied_revision, client.blueprints.revision);
    try expectOrderedBlueprintReplacementTargets(&client);
    // Retiring A must preserve B and unrelated targets in both shared chunks.
    client.blueprints.cleanup(a, 2);
    try std.testing.expect(!client.blueprints.instances.contains(2));
    try expectOrderedBlueprintReplacementTargets(&client);
    const cleaned_revision = client.blueprints.revision;
    try client.applyBlueprintChanges(changes);
    try std.testing.expectEqual(cleaned_revision, client.blueprints.revision);
    try expectOrderedBlueprintReplacementTargets(&client);
    return failing.has_induced_failure;
}

test "client blueprint package fulfills an existing site before replacing its footprint" {
    try std.testing.expect(!try orderedBlueprintReplacementScenario(true, null));
}

test "client blueprint package creates completes and replaces a site in order" {
    try std.testing.expect(!try orderedBlueprintReplacementScenario(false, null));
}

test "construction snapshot cleanup restarts for the client's full footprint" {
    const a = std.testing.allocator;
    var publisher = try World.init(a, &test_layout);
    defer publisher.deinit();
    const cells = @as([129]BlockType, @splat(.planks));
    try insertTestBlueprint(&publisher, 1, .{ 31, 10, 10 }, .{ 129, 1, 1 }, &cells);
    for (0..cells.len) |index| try std.testing.expect(publisher.blueprints.fulfill(publisher.layout, .{ .instance_id = 1, .cell_index = @intCast(index) }));
    for (publisher.blueprints.instances.get(1).?.target_groups) |group|
        try std.testing.expect(publisher.blueprints.acceptTransfer(.{ .instance_id = 1, .chunk_id = group.chunk_id, .terrain_revision = 1 }));
    try std.testing.expect(publisher.blueprints.complete(1));
    publisher.blueprints.cleanup(a, 4);
    const snapshot = publisher.blueprints.instances.get(1).?;
    try std.testing.expectEqual(@as(usize, 5), snapshot.box_chunks.len);
    try std.testing.expectEqual(@as(usize, 4), snapshot.cleanup_cursor);

    var client = try World.init(a, &test_layout);
    defer client.deinit();
    try client.applyBlueprintChanges(&.{.{ .definition = publisher.blueprints.definitions.get(1).? }});
    for (0..cells.len) |index| try setTestPhysical(&client, .{ 31 + @as(u32, @intCast(index)), 10, 10 }, .planks);
    for (snapshot.box_chunks) |id| client.chunks.getPtr(id).?.chunk_revision = 1;
    try client.applyConstructionSnapshot(construction_stream.Snapshot.borrow(.{ .world_session = 1, .kind = .construction, .id = 1, .lifetime = 1 }, snapshot));
    // Full snapshot publication restores discovery even in the four chunks
    // already retired by the publisher. Their cleanup progress is local state.
    for (snapshot.box_chunks) |id| try std.testing.expectEqualSlices(u64, &.{1}, client.blueprints.chunkInstances(id));
    const revision = client.blueprints.revision;
    client.blueprints.cleanup(a, 4);
    try std.testing.expect(client.blueprints.instances.contains(1));
    try std.testing.expectEqual(@as(usize, 4), client.blueprints.instances.get(1).?.cleanup_cursor);
    try std.testing.expectEqual(revision + 4, client.blueprints.revision);
    for (snapshot.box_chunks[0..4]) |id| try std.testing.expectEqual(@as(usize, 0), client.blueprints.chunkInstances(id).len);
    try std.testing.expectEqualSlices(u64, &.{1}, client.blueprints.chunkInstances(snapshot.box_chunks[4]));
    const probes = [_][3]u32{ .{ 31, 10, 10 }, .{ 32, 10, 10 }, .{ 64, 10, 10 }, .{ 96, 10, 10 }, .{ 159, 10, 10 } };
    for (probes) |cell| try std.testing.expectEqual(@as(?BlockType, .planks), client.physicalBlock(cell));

    client.blueprints.cleanup(a, 1);
    try std.testing.expect(!client.blueprints.instances.contains(1));
    try std.testing.expectEqual(revision + 5, client.blueprints.revision);
    try std.testing.expectEqual(@as(u32, 0), client.blueprints.chunks.count());
    try std.testing.expectEqual(@as(usize, 0), client.blueprints.cleanup_queue.items.len);
    for (snapshot.box_chunks) |id| try std.testing.expectEqual(@as(usize, 0), client.blueprints.chunkInstances(id).len);
    for (probes) |cell| try std.testing.expectEqual(@as(?BlockType, .planks), client.physicalBlock(cell));
    try std.testing.expectEqual(@as(usize, 4), publisher.blueprints.instances.get(1).?.cleanup_cursor);
}

test "ordered blueprint replacement rolls back every allocation failure and retries" {
    for ([_]bool{ true, false }) |existing_instance| {
        var fail_index: usize = 0;
        while (try orderedBlueprintReplacementScenario(existing_instance, fail_index)) : (fail_index += 1) {}
        try std.testing.expect(fail_index > 0);
    }
}

test "client fulfillment-only packages allocate nothing including completion and duplicates" {
    const a = std.testing.allocator;
    var client = try World.init(a, &test_layout);
    defer client.deinit();
    try insertTestBlueprint(&client, 1, .{ 31, 10, 10 }, .{ 2, 1, 1 }, &.{ .planks, .planks });
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    client.allocator = failing.allocator();
    const applied = client.applyBlueprintChanges(&.{
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 99, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 99 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 1 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 1 } },
        .{ .transfer = .{ .instance_id = 1, .chunk_id = 0, .terrain_revision = 1 } },
        .{ .transfer = .{ .instance_id = 1, .chunk_id = 1, .terrain_revision = 1 } },
        .{ .complete = .{ .instance_id = 1 } },
    });
    client.allocator = a;
    try applied;
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expect(!client.blueprints.instances.get(1).?.active);
    try std.testing.expectEqual(@as(u32, 0), client.blueprints.instances.get(1).?.remaining);
    try std.testing.expect(client.blueprints.targetAt(.{ 31, 10, 10 }) == null);
    try std.testing.expect(client.blueprints.targetAt(.{ 32, 10, 10 }) == null);
    try std.testing.expectEqualSlices(u64, &.{1}, client.blueprints.cleanup_queue.items);
}

test "client blueprint package ignores fulfillment before a future instance appears" {
    const a = std.testing.allocator;
    var client = try World.init(a, &test_layout);
    defer client.deinit();
    try insertTestBlueprint(&client, 1, .{ 20, 12, 10 }, .{ 2, 1, 1 }, &.{ .planks, .planks });
    var future = try client.blueprints.prepareInstance(a, client.layout, 2, 1, 1, .{ 31, 10, 10 }, 0);
    defer future.deinit(a);
    const revision = client.blueprints.revision;
    try client.applyBlueprintChanges(&.{
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } },
        .{ .instance = future },
    });
    const instance = client.blueprints.instances.get(2).?;
    try std.testing.expect(instance.active);
    try std.testing.expectEqual(@as(u32, 2), instance.remaining);
    try std.testing.expect(!instance.isFulfilled(0));
    try std.testing.expect(!instance.isFulfilled(1));
    try std.testing.expectEqual(@as(u64, 2), client.blueprints.targetAt(.{ 31, 10, 10 }).?.instance_id);
    try std.testing.expectEqual(@as(u64, 2), client.blueprints.targetAt(.{ 32, 10, 10 }).?.instance_id);
    try std.testing.expectEqual(@as(usize, 0), client.blueprints.cleanup_queue.items.len);
    try std.testing.expectEqual(revision +% 1, client.blueprints.revision);
}

test "ordered blueprint replacements preserve shared sparse wrapped chunk snapshots" {
    const a = std.testing.allocator;
    var client = try World.init(a, &test_layout);
    defer client.deinit();
    try insertTestBlueprint(&client, 1, .{ 5, 12, 10 }, .{ 1, 1, 1 }, &.{.planks});
    var source = try World.init(a, &test_layout);
    defer source.deinit();
    const edge: u32 = @intCast(client.layout.size_in_blocks[0] - 1);
    try insertTestBlueprint(&source, 2, .{ edge, 10, 10 }, .{ 3, 1, 1 }, &.{ .planks, .none, .planks });
    const saved = source.blueprints.definitions.get(2).?;
    const first = source.blueprints.instances.get(2).?;
    var disjoint = try source.blueprints.prepareInstance(a, client.layout, 3, 2, 1, .{ edge, 12, 10 }, 0);
    defer disjoint.deinit(a);
    var second = try source.blueprints.prepareInstance(a, client.layout, 4, 2, 1, first.origin, 0);
    defer second.deinit(a);
    var third = try source.blueprints.prepareInstance(a, client.layout, 5, 2, 1, first.origin, 0);
    defer third.deinit(a);
    const changes = [_]blueprint_runtime.Change{
        .{ .definition = saved },
        .{ .instance = first },
        .{ .instance = disjoint },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 1 } }, // Sparse air is not a target.
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 2 } },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 2 } },
        .{ .transfer = .{ .instance_id = 2, .chunk_id = first.target_groups[0].chunk_id, .terrain_revision = 1 } },
        .{ .transfer = .{ .instance_id = 2, .chunk_id = first.target_groups[1].chunk_id, .terrain_revision = 1 } },
        .{ .complete = .{ .instance_id = 2 } },
        .{ .instance = second },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 4, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 4, .cell_index = 2 } },
        .{ .fulfill = .{ .instance_id = 4, .cell_index = 2 } },
        .{ .transfer = .{ .instance_id = 4, .chunk_id = second.target_groups[0].chunk_id, .terrain_revision = 1 } },
        .{ .transfer = .{ .instance_id = 4, .chunk_id = second.target_groups[1].chunk_id, .terrain_revision = 1 } },
        .{ .complete = .{ .instance_id = 4 } },
        .{ .instance = third },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 2 } },
        .{ .fulfill = .{ .instance_id = 4, .cell_index = 0 } },
    };
    try client.applyBlueprintChanges(&changes);
    try std.testing.expectEqualSlices(u64, &.{ 2, 4 }, client.blueprints.cleanup_queue.items);
    for ([_]u64{ 2, 4 }) |id| {
        const completed = client.blueprints.instances.get(id).?;
        try std.testing.expect(!completed.active);
        try std.testing.expectEqual(@as(u32, 0), completed.remaining);
        try std.testing.expectEqualSlices(u8, &.{5}, completed.fulfilled);
    }
    // Check the original result, its replay, and replay after both retirements.
    for (0..3) |pass| {
        if (pass == 2) {
            client.blueprints.cleanup(a, 4);
            try std.testing.expect(!client.blueprints.instances.contains(2));
            try std.testing.expect(!client.blueprints.instances.contains(4));
            try std.testing.expectEqual(@as(usize, 0), client.blueprints.cleanup_queue.items.len);
        }
        if (pass != 0) {
            const revision = client.blueprints.revision;
            try client.applyBlueprintChanges(&changes);
            try std.testing.expectEqual(revision, client.blueprints.revision);
        }
        const expected = [_]struct { cell: [3]u32, instance_id: u64, cell_index: u32 }{
            .{ .cell = .{ 5, 12, 10 }, .instance_id = 1, .cell_index = 0 },
            .{ .cell = .{ edge, 12, 10 }, .instance_id = 3, .cell_index = 0 },
            .{ .cell = .{ 1, 12, 10 }, .instance_id = 3, .cell_index = 2 },
            .{ .cell = .{ edge, 10, 10 }, .instance_id = 5, .cell_index = 0 },
            .{ .cell = .{ 1, 10, 10 }, .instance_id = 5, .cell_index = 2 },
        };
        for (expected) |value| {
            const target = client.blueprints.targetAt(value.cell).?;
            try std.testing.expectEqual(value.instance_id, target.instance_id);
            try std.testing.expectEqual(value.cell_index, target.cell_index);
        }
        try std.testing.expect(client.blueprints.targetAt(.{ 0, 10, 10 }) == null);
        try std.testing.expect(client.blueprints.targetAt(.{ 0, 12, 10 }) == null);
        try std.testing.expectEqual(@as(u64, 5), client.blueprints.boxAt(client.layout, .{ 0, 10, 10 }).?);
        try std.testing.expectEqual(@as(u32, 2), client.blueprints.chunks.count());
        var target_count: usize = 0;
        var chunks = client.blueprints.chunks.valueIterator();
        while (chunks.next()) |chunk| {
            try std.testing.expectEqual(chunk.targets.items.len, chunk.lookup.count());
            for (chunk.targets.items, 0..) |cell, slot| try std.testing.expectEqual(slot, chunk.lookup.get(cell).?.chunk_slot);
            target_count += chunk.targets.items.len;
        }
        try std.testing.expectEqual(@as(usize, 5), target_count);
        try std.testing.expect(client.blueprints.instances.get(1).?.active);
        try std.testing.expectEqual(@as(u32, 1), client.blueprints.instances.get(1).?.remaining);
        for ([_]u64{ 3, 5 }) |id| {
            const active = client.blueprints.instances.get(id).?;
            try std.testing.expect(active.active);
            try std.testing.expectEqual(@as(u32, 2), active.remaining);
            try std.testing.expectEqualSlices(u8, &.{0}, active.fulfilled);
        }
    }
    try std.testing.expectEqualSlices(BlockType, &.{ .planks, .none, .planks }, saved.definition.cells);
    for ([_]blueprint_runtime.Instance{ first, disjoint, second, third }) |borrowed| {
        try std.testing.expectEqualSlices(u8, &.{0}, borrowed.fulfilled);
        try std.testing.expectEqual(@as(u32, 2), borrowed.remaining);
    }
}

const BlueprintObserverTestLog = struct {
    const Event = union(enum) {
        publication: struct { first_chunk: u32, chunk_count: usize },
        fulfilled: [3]u32,
    };
    events: [16]Event = undefined,
    count: usize = 0,

    fn observer(self: *BlueprintObserverTestLog) BlueprintChangeObserver {
        return .{ .context = self, .instance_published = published, .fulfilled = fulfilled };
    }

    fn published(context: *anyopaque, chunks: []const u32) void {
        const self: *BlueprintObserverTestLog = @ptrCast(@alignCast(context));
        self.events[self.count] = .{ .publication = .{ .first_chunk = chunks[0], .chunk_count = chunks.len } };
        self.count += 1;
    }

    fn fulfilled(context: *anyopaque, cell: [3]u32) void {
        const self: *BlueprintObserverTestLog = @ptrCast(@alignCast(context));
        self.events[self.count] = .{ .fulfilled = cell };
        self.count += 1;
    }

    fn expect(self: *const BlueprintObserverTestLog, expected: []const Event) !void {
        try std.testing.expectEqual(expected.len, self.count);
        for (expected, self.events[0..self.count]) |wanted, actual| try std.testing.expectEqualDeep(wanted, actual);
    }
};

test "observed fulfillment notifies only real transitions without allocating" {
    const a = std.testing.allocator;
    var client = try World.init(a, &test_layout);
    defer client.deinit();
    try insertTestBlueprint(&client, 1, .{ 31, 10, 10 }, .{ 2, 1, 1 }, &.{ .planks, .planks });
    var log: BlueprintObserverTestLog = .{};
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    client.allocator = failing.allocator();
    defer client.allocator = a;
    try client.applyBlueprintChangesObserved(&.{
        .{ .fulfill = .{ .instance_id = 99, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 99 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 1 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 1 } },
    }, log.observer());
    try log.expect(&.{ .{ .fulfilled = .{ 31, 10, 10 } }, .{ .fulfilled = .{ 32, 10, 10 } } });
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expect(!failing.has_induced_failure);
}

test "blueprint observer follows committed publication fulfillment and replacement order" {
    const a = std.testing.allocator;
    var client = try World.init(a, &test_layout);
    defer client.deinit();
    var source = try World.init(a, &test_layout);
    defer source.deinit();
    const origin = [3]u32{ 31, 10, 10 };
    try insertTestBlueprint(&source, 1, origin, .{ 1, 1, 1 }, &.{.planks});
    const first = source.blueprints.instances.get(1).?;
    var second = try source.blueprints.prepareInstance(a, source.layout, 2, 1, 1, origin, 0);
    defer second.deinit(a);
    const changes = [_]blueprint_runtime.Change{
        .{ .definition = source.blueprints.definitions.get(1).? },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } }, // Not published yet.
        .{ .instance = first },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } },
        .{ .transfer = .{ .instance_id = 1, .chunk_id = first.target_groups[0].chunk_id, .terrain_revision = 1 } },
        .{ .complete = .{ .instance_id = 1 } },
        .{ .instance = second },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } },
        .{ .fulfill = .{ .instance_id = 2, .cell_index = 0 } },
    };
    var log: BlueprintObserverTestLog = .{};
    try client.applyBlueprintChangesObserved(&changes, log.observer());
    const coords, _ = splitBlockCoords(origin);
    const publication: BlueprintObserverTestLog.Event = .{ .publication = .{ .first_chunk = client.layout.encodeChunkCoords(coords), .chunk_count = 1 } };
    try log.expect(&.{ publication, .{ .fulfilled = origin }, publication, .{ .fulfilled = origin } });
    log.count = 0;
    try client.applyBlueprintChangesObserved(&changes, log.observer());
    try log.expect(&.{});
    client.blueprints.cleanup(a, std.math.maxInt(usize));
    try client.applyBlueprintChangesObserved(&changes, log.observer());
    try log.expect(&.{});
}

test "failed blueprint preflight never notifies or fulfills preceding changes" {
    const a = std.testing.allocator;
    var client = try World.init(a, &test_layout);
    defer client.deinit();
    try insertTestBlueprint(&client, 1, .{ 31, 10, 10 }, .{ 1, 1, 1 }, &.{.planks});
    var invalid = try client.blueprints.prepareInstance(a, client.layout, 2, 1, 1, .{ 35, 10, 10 }, 0);
    defer invalid.deinit(a);
    invalid.definition_id = 99;
    var log: BlueprintObserverTestLog = .{};
    try std.testing.expectError(error.UnknownDefinition, client.applyBlueprintChangesObserved(&.{
        .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } },
        .{ .instance = invalid },
    }, log.observer()));
    try log.expect(&.{});
    try std.testing.expect(!client.blueprints.instances.get(1).?.isFulfilled(0));
    try std.testing.expect(client.blueprints.targetAt(.{ 31, 10, 10 }) != null);
}

test "zone claim discovery invalidates cached placements and permits manual mining of quarry stone" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const stone: [3]u32 = .{ 10, 12, 70 };
    const air: [3]u32 = .{ 11, 12, 70 };
    try setTestPhysical(&world, stone, .stone);
    const coords, _ = splitBlockCoords(stone);
    const id = test_layout.encodeChunkCoords(coords);
    const before = world.validationWindow(air);
    const record: @import("extraction_zone_state.zig").Record = .{
        .id = 1,
        .bounds = .{ .min = stone, .size = .{ 2, 1, 1 } },
    };
    try world.installExtractionClaims(id, &.{record});
    try std.testing.expect(!before.isCurrent(&world));
    try std.testing.expectEqual(block_rules.Reason.extraction_zone_claim, world.previewOperation(.{ .block = air, .action = .{ .put = .water } }).failure.?.reason);
    const put_outside = world.previewOperation(.{ .block = .{ 12, 12, 70 }, .action = .{ .put = .water } });
    try std.testing.expectEqual(OperationStatus.success, put_outside.status);
    const mine = world.previewOperation(.{ .block = stone, .action = .remove });
    try std.testing.expectEqual(OperationStatus.success, mine.status);
    try std.testing.expectEqual(BlockType.crushed_stone, mine.mined_type.?);
}

test "ordinary quarry placement masks support on every shared fast path while retaining physical removal" {
    const a = std.testing.allocator;
    for (0..3) |sites| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        const target: [3]u32 = .{ 10, 10, 71 };
        const record: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 9, 9, 68 }, .size = .{ 3, 3, 3 } } };
        var cells = record.bounds.cells(world.layout.size_in_blocks[0]);
        while (cells.next()) |cell| try setTestPhysical(&world, cell, .limestone);
        if (sites != 0) try insertTestBlueprint(&world, 1, if (sites == 1) .{ 200, 200, 70 } else .{ 25, 25, 74 }, .{ 1, 1, 1 }, &.{.water});
        const materials = [_]BlockType{ .dirt, .sand, .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive, .pallet, .toolbox };
        for (materials) |material| try std.testing.expectEqual(OperationStatus.success, world.previewOperation(.{ .block = target, .action = .{ .put = material } }).status);

        const coords, _ = splitBlockCoords(target);
        const id = world.layout.encodeChunkCoords(coords);
        const before = world.validationWindow(target);
        try world.installExtractionClaims(id, &.{record});
        try std.testing.expect(!before.isCurrent(&world));
        for (materials) |material| {
            const put: BlockOperation = .{ .block = target, .action = .{ .put = material } };
            try std.testing.expectEqual(OperationStatus.constraint_violation, validateEdit(a, world.reader(), &.{}, put).status);
            try std.testing.expectEqual(OperationStatus.constraint_violation, world.tryOperation(put).status);
        }
        try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
        try std.testing.expectEqual(BlockType.none, world.physicalBlock(target).?);
        try std.testing.expectEqual(BlockType.limestone, world.reader().get(.{ 10, 10, 70 }).?);
        try std.testing.expect(try world.isBlockSolid(.{ 10, 10, 70 }));
        // A material with no foundation requirement stays independently legal.
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(.{ .block = target, .action = .{ .put = .limestone } }).status);
        try std.testing.expectEqual(OperationStatus.already_exists, world.previewOperation(.{ .block = .{ 10, 10, 70 }, .action = .{ .put = .limestone } }).status);

        // A fabricated dependent outside the box is not admissible in v10.
        // The ordinary validator still protects it, while the client can only
        // predict from its trusted current-format claim and reconcile authority.
        try setTestPhysical(&world, target, .pallet);
        try world.chunks.getPtr(id).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(target)[1]));
        const removal: BlockOperation = .{ .block = .{ 10, 10, 70 }, .action = .remove };
        const roots = try tryCollectConstructed(a, world.layout, &world.chunks, removal.block);
        defer a.free(roots);
        const removed = validateCompletedEdit(a, world.reader(), &world.blueprints, roots, removal);
        try std.testing.expectEqual(OperationStatus.constraint_violation, removed.status);
        try std.testing.expectEqual(block_rules.Reason.would_remove_support, removed.failure.?.reason);
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(removal).status);
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(.{ .block = target, .action = .remove }).status);
        world.chunks.getPtr(id).?.changeType(splitBlockCoords(target)[1], .planks);
        for ([_][3]u32{ .{ 11, 10, 71 }, .{ 12, 10, 71 } }) |cell| {
            try setTestPhysical(&world, cell, .planks);
            try world.chunks.getPtr(id).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(cell)[1]));
        }
        try setTestPhysical(&world, .{ 12, 10, 70 }, .limestone);
        // Physical quarry support cannot replace the final independent route.
        try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(.{ .block = .{ 12, 10, 70 }, .action = .remove }).status);
    }
}

test "ordinary quarry placement combines wrapped claims and retains a legal alternative route" {
    if (!WorldLayout.wrap_x) return;
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const width = world.layout.size_in_blocks[0];
    const target: [3]u32 = .{ 0, 10, 71 };
    try setTestPhysical(&world, .{ width - 2, 10, 70 }, .limestone);
    try setTestPhysical(&world, .{ 2, 10, 70 }, .limestone);
    for ([_]u32{ width - 2, width - 1, 1, 2 }) |x| try setTestPhysical(&world, .{ x, 10, 71 }, .planks);
    const put: BlockOperation = .{ .block = target, .action = .{ .put = .planks } };
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(put).status);
    const left: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ width - 2, 10, 70 }, .size = .{ 3, 1, 1 } } };
    const right: extraction_zone_state.Record = .{ .id = 2, .bounds = .{ .min = .{ 2, 10, 70 }, .size = .{ 1, 1, 1 } } };
    const left_id = world.layout.encodeChunkCoords(splitBlockCoords(left.bounds.min)[0]);
    const right_id = world.layout.encodeChunkCoords(splitBlockCoords(right.bounds.min)[0]);
    try world.installExtractionClaims(left_id, &.{left});
    try world.installExtractionClaims(right_id, &.{left});
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(put).status);
    const before = world.validationWindow(target);
    try world.installExtractionClaims(right_id, &.{ left, right });
    try std.testing.expect(!before.isCurrent(&world));
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.tryOperation(put).status);
    try std.testing.expectEqual(BlockType.limestone, world.physicalBlock(left.bounds.min).?);
    try std.testing.expectEqual(BlockType.limestone, world.physicalBlock(right.bounds.min).?);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
}

test "ordinary quarry placement source invalidation and reload invalidate a stationary window" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const support: [3]u32 = .{ 10, 10, 63 };
    const target: [3]u32 = .{ 10, 10, 64 };
    try world.insertChunk(splitBlockCoords(target)[0], WorldChunk.initEmpty());
    const coords, const local = splitBlockCoords(support);
    const id = world.layout.encodeChunkCoords(coords);
    const record: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = support, .size = .{ 1, 1, 1 } } };
    const snapshot: extraction_zone_stream.Snapshot = .{ .chunk_id = id, .subscription_id = 7, .terrain_revision = 0, .revision = 1, .claims = &.{record}, .cells = &.{.{ .index = transformations.index(local), .value = .{ .material = .limestone } }} };
    var terrain = WorldChunk.initEmpty();
    try world.insertStreamedTerrain(coords, &terrain, 7, 0, .{ .snapshot = snapshot });
    const put: BlockOperation = .{ .block = target, .action = .{ .put = .pallet } };
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(put).status);
    const before = world.validationWindow(target);
    world.invalidateExtractionSource(id);
    try std.testing.expect(!before.isCurrent(&world));
    try std.testing.expectEqual(OperationStatus.missing_data, world.previewOperation(put).status);
    const invalidated = world.validationWindow(target);
    world.invalidateExtractionSource(id); // No repeated work for the same gap.
    try std.testing.expect(invalidated.isCurrent(&world));
    terrain = WorldChunk.initEmpty();
    try world.insertStreamedTerrain(coords, &terrain, 8, 0, .{ .snapshot = .{ .chunk_id = id, .subscription_id = 8, .terrain_revision = 0, .revision = 1, .claims = snapshot.claims, .cells = snapshot.cells } });
    try std.testing.expect(!invalidated.isCurrent(&world));
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(put).status);
    world.removeChunk(coords);
    try std.testing.expectEqual(OperationStatus.missing_data, world.previewOperation(put).status);
}

test "ordinary quarry placement only probes claims in the read chunk" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    try setTestPhysical(&world, .{ 10, 10, 70 }, .limestone);
    const put: BlockOperation = .{ .block = .{ 10, 10, 71 }, .action = .{ .put = .pallet } };
    var probes: usize = 0;
    var reads: usize = 0;
    world.support_claim_probe_counter = &probes;
    world.physical_read_counter = &reads;
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(put).status);
    const original_reads = reads;
    const before = world.validationWindow(put.block);
    const records = try a.alloc(extraction_zone_state.Record, 1024);
    defer a.free(records);
    for (records, 0..) |*record, i| record.* = .{ .id = i + 1, .bounds = .{ .min = .{ 200 + @as(u32, @intCast(i % 16)), 200 + @as(u32, @intCast(i / 16 % 16)), 70 + @as(u32, @intCast(i / 256)) }, .size = .{ 1, 1, 1 } } };
    // All records are outside the placement's fixed window. The per-chunk
    // claim index, rather than a global zone list, selects support candidates.
    const distant_id = world.layout.encodeChunkCoords(splitBlockCoords(.{ 200, 200, 70 })[0]);
    try world.installExtractionClaims(distant_id, records);
    try std.testing.expect(before.isCurrent(&world));
    reads = 0;
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(put).status);
    try std.testing.expectEqual(original_reads, reads);
    try std.testing.expectEqual(@as(usize, 0), probes);
}

test "ordinary quarry placement defers unknown claim discovery instead of using physical support" {
    const Discovery = struct {
        known: bool = false,
        claimed: bool = false,
        probes: usize = 0,

        fn contains(context: *const anyopaque, _: [3]u32) ?bool {
            const self: *@This() = @constCast(@as(*const @This(), @ptrCast(@alignCast(context))));
            self.probes += 1;
            return if (self.known) self.claimed else null;
        }
    };
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    try setTestPhysical(&world, .{ 10, 10, 70 }, .limestone);
    try insertTestBlueprint(&world, 1, .{ 25, 25, 74 }, .{ 1, 1, 1 }, &.{.water});
    var discovery: Discovery = .{};
    var reader = world.reader();
    reader.support_air = .{ .context = &discovery, .contains = Discovery.contains };
    const put: BlockOperation = .{ .block = .{ 10, 10, 71 }, .action = .{ .put = .pallet } };
    try std.testing.expectEqual(BlockType.limestone, reader.get(.{ 10, 10, 70 }).?);
    try std.testing.expectEqual(OperationStatus.missing_data, validateEdit(a, reader, &.{}, put).status);
    try std.testing.expectEqual(OperationStatus.missing_data, validateCompletedEdit(a, reader, &world.blueprints, &.{}, put).status);
    discovery.known = true;
    discovery.claimed = true;
    try std.testing.expectEqual(OperationStatus.constraint_violation, validateCompletedEdit(a, reader, &world.blueprints, &.{}, put).status);
    discovery.claimed = false;
    discovery.probes = 0;
    try std.testing.expectEqual(OperationStatus.success, validateCompletedEdit(a, reader, &world.blueprints, &.{}, put).status);
    // The completed wrapper retains the mask's bound discovery context, and
    // both physical-world and completed-world support passes consult it.
    try std.testing.expectEqual(@as(usize, 2), discovery.probes);
}

test "quarry outside removal preserves independent routes across fast paths and combined claims" {
    const a = std.testing.allocator;
    for (0..3) |sites| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        const source: [3]u32 = .{ 32, 10, 70 };
        const operation: BlockOperation = .{ .block = source, .action = .remove };
        for ([_]u32{ 30, 32 }) |x| try setTestPhysical(&world, .{ x, 10, 70 }, .limestone);
        for (30..33) |x| {
            const cell: [3]u32 = .{ @intCast(x), 10, 71 };
            try setTestPhysical(&world, cell, .planks);
            const coords, const local = splitBlockCoords(cell);
            try world.chunks.getPtr(world.layout.encodeChunkCoords(coords)).?.metadata.tryMarkConstructed(a, transformations.index(local));
        }
        if (sites != 0) try insertTestBlueprint(&world, 1, if (sites == 1) .{ 200, 200, 70 } else .{ 25, 25, 74 }, .{ 1, 1, 1 }, &.{.water});
        const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 30, 10, 70 }, .size = .{ 1, 1, 1 } } };
        const id = world.layout.encodeChunkCoords(splitBlockCoords(claim.bounds.min)[0]);
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
        const before = world.validationWindow(source);
        try world.installExtractionClaims(id, &.{claim});
        try std.testing.expect(!before.isCurrent(&world));
        const refused = world.tryOperation(operation);
        try std.testing.expectEqual(OperationStatus.constraint_violation, refused.status);
        try std.testing.expectEqual(block_rules.Reason.would_remove_support, refused.failure.?.reason);
        try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
        try std.testing.expectEqual(BlockType.limestone, world.physicalBlock(source).?);
        try std.testing.expectEqual(BlockType.limestone, world.physicalBlock(claim.bounds.min).?);

        // A third physical route supplies all three roof sections without the
        // quarry. Turning it into a second claim removes that alternative.
        try setTestPhysical(&world, .{ 31, 10, 70 }, .limestone);
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
        const second: extraction_zone_state.Record = .{ .id = 2, .bounds = .{ .min = .{ 31, 10, 70 }, .size = .{ 1, 1, 1 } } };
        try world.installExtractionClaims(id, &.{ claim, second });
        try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(operation).status);
        try setTestPhysical(&world, .{ 31, 11, 70 }, .limestone);
        try setTestPhysical(&world, .{ 31, 11, 71 }, .planks);
        try std.testing.expectEqual(OperationStatus.success, world.tryOperation(operation).status);
        try std.testing.expectEqual(BlockType.limestone, world.last_edit_result.?.mined_type.?);
        try std.testing.expectEqual(BlockType.none, world.physicalBlock(source).?);
    }
}

test "quarry outside removal checks accepted targets and fulfilled simulation roots" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |fulfilled| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        for ([_]u32{ 10, 12 }) |x| try setTestPhysical(&world, .{ x, 10, 70 }, .limestone);
        try insertTestBlueprint(&world, 1, .{ 10, 10, 71 }, .{ 3, 1, 1 }, &.{ .planks, .planks, .planks });
        if (fulfilled) for (0..3) |index| try std.testing.expect(world.blueprints.fulfill(world.layout, .{ .instance_id = 1, .cell_index = @intCast(index) }));
        const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 10, 10, 70 }, .size = .{ 1, 1, 1 } } };
        try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(claim.bounds.min)[0]), &.{claim});
        const operation: BlockOperation = .{ .block = .{ 12, 10, 70 }, .action = .remove };
        const refused = world.previewOperation(operation);
        try std.testing.expectEqual(OperationStatus.constraint_violation, refused.status);
        try std.testing.expectEqual(block_rules.Reason.would_remove_support, refused.failure.?.reason);
        try std.testing.expectEqual(@as(u32, if (fulfilled) 0 else 3), world.blueprints.instances.get(1).?.remaining);
        try setTestPhysical(&world, .{ 11, 10, 70 }, .limestone);
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
    }
}

test "quarry outside removal retains prior virtual defects and generated exemptions but protects internal roots" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const quarry: [3]u32 = .{ 20, 10, 70 };
    try setTestPhysical(&world, quarry, .limestone);
    try setTestPhysical(&world, .{ 20, 10, 71 }, .planks);
    try setTestPhysical(&world, .{ 12, 10, 70 }, .limestone);
    const id = world.layout.encodeChunkCoords(splitBlockCoords(quarry)[0]);
    try world.chunks.getPtr(id).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(.{ 20, 10, 71 })[1]));
    const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = quarry, .size = .{ 1, 1, 1 } } };
    try world.installExtractionClaims(id, &.{claim});
    // This root already has no support in the virtual world. The physically
    // safe, unrelated outside edit does not create that legacy defect.
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(.{ .block = .{ 12, 10, 70 }, .action = .remove }).status);
    // Generated soil never enters constructed-root discovery.
    try setTestPhysical(&world, .{ 12, 10, 71 }, .dirt);
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(.{ .block = .{ 12, 10, 70 }, .action = .remove }).status);

    // A still-existing constructed root inside another permissive claim keeps
    // its ordinary physical protection, including for edits outside the box.
    try setTestPhysical(&world, .{ 14, 10, 71 }, .tree_trunk);
    try setTestPhysical(&world, .{ 14, 10, 70 }, .limestone);
    try world.chunks.getPtr(id).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(.{ 14, 10, 71 })[1]));
    const internal: extraction_zone_state.Record = .{ .id = 2, .bounds = .{ .min = .{ 14, 10, 71 }, .size = .{ 1, 1, 1 } } };
    try world.installExtractionClaims(id, &.{ claim, internal });
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(.{ .block = .{ 14, 10, 70 }, .action = .remove }).status);
    const removal: BlockOperation = .{ .block = quarry, .action = .remove };
    const roots = try tryCollectConstructed(a, world.layout, &world.chunks, quarry);
    defer a.free(roots);
    try std.testing.expectEqual(OperationStatus.constraint_violation, validateCompletedEdit(a, world.reader(), &world.blueprints, roots, removal).status);
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(removal).status);
}

test "quarry outside removal skips distant claim indexes without extra structural reads" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    for ([_]u32{ 10, 12 }) |x| try setTestPhysical(&world, .{ x, 10, 70 }, .limestone);
    for (10..13) |x| {
        const cell: [3]u32 = .{ @intCast(x), 10, 71 };
        try setTestPhysical(&world, cell, .planks);
        try world.chunks.getPtr(world.layout.encodeChunkCoords(splitBlockCoords(cell)[0])).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(cell)[1]));
    }
    const operation: BlockOperation = .{ .block = .{ 12, 10, 70 }, .action = .remove };
    var reads: usize = 0;
    var probes: usize = 0;
    world.physical_read_counter = &reads;
    world.support_claim_probe_counter = &probes;
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
    const ordinary_reads = reads;
    const distant: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 200, 200, 70 }, .size = .{ 1, 1, 1 } } };
    try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(distant.bounds.min)[0]), &.{distant});
    reads = 0;
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
    try std.testing.expectEqual(ordinary_reads, reads);
    try std.testing.expectEqual(@as(usize, 0), probes);
}

test "quarry outside removal does not treat missing or clipped virtual evidence as a prior defect" {
    const Probe = struct {
        world: *const World,
        missing: ?[3]u32,

        fn read(raw: *anyopaque, cell: [3]u32) ?BlockType {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.missing) |missing| if (std.mem.eql(u32, &cell, &missing)) return null;
            return self.world.physicalBlock(cell);
        }
    };
    const a = std.testing.allocator;
    const Case = enum { missing, clipped, both };
    for (std.enums.values(Case)) |case| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        const root: [3]u32 = if (case == .missing) .{ 20, 10, 71 } else .{ 38, 10, 74 };
        const quarry: [3]u32 = .{ root[0] - 1, root[1], root[2] - 1 };
        const source: [3]u32 = .{ if (case == .missing) 12 else 10, 10, 70 };
        try setTestPhysical(&world, source, .limestone);
        try setTestPhysical(&world, root, .planks);
        const foundation: [3]u32 = .{ root[0], root[1], root[2] - 1 };
        try setTestPhysical(&world, foundation, if (case == .both) .limestone else .dirt);
        try setTestPhysical(&world, .{ quarry[0], quarry[1], root[2] }, .planks);
        try setTestPhysical(&world, quarry, .limestone);
        const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = quarry, .size = .{ 1, 1, 1 } } };
        try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(quarry)[0]), &.{claim});
        var probe: Probe = .{ .world = &world, .missing = switch (case) {
            .missing => .{ 19, 9, 69 },
            .clipped => null,
            .both => foundation,
        } };
        const reader: block_rules.Reader = .{ .layout = world.layout, .context = &probe, .block_at = Probe.read, .support_air = world.reader().support_air };
        const roots = [_]block_rules.Cell{.{ root[0], root[1], root[2] }};
        const operation: BlockOperation = .{ .block = source, .action = .remove };
        const refused = validateEdit(a, reader, &roots, operation);
        try std.testing.expectEqual(if (case == .clipped) OperationStatus.constraint_violation else .missing_data, refused.status);
        try std.testing.expectEqual(if (case == .clipped) block_rules.Reason.support_search_limit else .missing_data, refused.failure.?.cause.?);
        try std.testing.expectEqual(BlockType.limestone, world.physicalBlock(source).?);
        if (case == .missing) {
            // Platform diagnostics can prefer a definite material failure even
            // after reading an unknown corner. Comparison must retain evidence.
            var raw: block_rules.Validator = .{ .allocator = a, .reader = reader, .support_view = .virtual_air, .edit = .{ .cell = .{ source[0], source[1], source[2] }, .material = .none } };
            defer raw.deinit();
            try std.testing.expectEqual(block_rules.Reason.earth_requires_stable_platform, raw.checkExisting(roots[0]).?.reason);
            try std.testing.expect(!raw.check_complete);
        }
        if (case == .both) {
            const diagnostics = @import("block_diagnostics.zig");
            var buffer: [diagnostics.message_capacity]u8 = undefined;
            const message = diagnostics.errorMessageForResult(refused, &buffer).?;
            try std.testing.expect(std.mem.startsWith(u8, message, diagnostics.description(.missing_data)));
            try std.testing.expect(std.mem.indexOf(u8, message, diagnostics.description(.support_search_limit)) == null);
            probe.missing = null;
            // Loading this in-window route resolves the edit even though the
            // earlier search also encountered a clipped lateral branch.
            try std.testing.expectEqual(OperationStatus.success, validateEdit(a, reader, &roots, operation).status);
        }
    }
}

test "quarry outside removal defers unknown claim discovery and resumes after resolution" {
    const Discovery = struct {
        known: bool = false,
        fn contains(raw: *const anyopaque, cell: [3]u32) ?bool {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            if (!std.mem.eql(u32, &cell, &.{ 10, 10, 70 })) return false;
            return if (self.known) true else null;
        }
    };
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    for ([_]u32{ 10, 12 }) |x| try setTestPhysical(&world, .{ x, 10, 70 }, .limestone);
    for (10..13) |x| try setTestPhysical(&world, .{ @intCast(x), 10, 71 }, .planks);
    const roots = [_]block_rules.Cell{.{ 11, 10, 71 }};
    var discovery: Discovery = .{};
    var reader = world.reader();
    reader.support_air = .{ .context = &discovery, .contains = Discovery.contains };
    const operation: BlockOperation = .{ .block = .{ 12, 10, 70 }, .action = .remove };
    try std.testing.expectEqual(OperationStatus.missing_data, validateEdit(a, reader, &roots, operation).status);
    discovery.known = true;
    try std.testing.expectEqual(OperationStatus.constraint_violation, validateEdit(a, reader, &roots, operation).status);
    try setTestPhysical(&world, .{ 11, 10, 70 }, .limestone);
    try std.testing.expectEqual(OperationStatus.success, validateEdit(a, reader, &roots, operation).status);
}

test "quarry removal orders real edit guard agrees with every remaining tiny extraction schedule" {
    try quarry_support.Testing.expectRemovalAgreement(struct {
        fn validate(reader: block_rules.Reader, constructed: []const block_rules.Cell, edited: [3]u32) !bool {
            const result = validateEdit(std.testing.allocator, reader, constructed, .{ .block = edited, .action = .remove });
            try std.testing.expect(result.status == .success or result.status == .constraint_violation);
            return result.status == .success;
        }
    }.validate);
}

test "quarry removal orders protect an internal route hidden by same-layer peers until the dependent is mined" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const root: [3]u32 = .{ 40, 40, 70 };
    const support: [3]u32 = .{ 40, 40, 69 };
    for ([_]u32{ 40, 41 }) |x| {
        try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
        const cell: [3]u32 = .{ x, 40, 70 };
        try setTestPhysical(&world, cell, .planks);
        try world.chunks.getPtr(world.layout.encodeChunkCoords(splitBlockCoords(cell)[0])).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(cell)[1]));
    }
    try setTestPhysical(&world, .{ 40, 40, 71 }, .metal_ore);
    const id = world.layout.encodeChunkCoords(splitBlockCoords(root)[0]);
    const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = root, .size = .{ 2, 1, 2 } } };
    try world.installExtractionClaims(id, &.{claim});
    const operation: BlockOperation = .{ .block = support, .action = .remove };
    const roots = try tryCollectConstructed(a, world.layout, &world.chunks, support);
    defer a.free(roots);
    var physical = world.reader();
    physical.support_air = null;
    try std.testing.expectEqual(OperationStatus.success, validateEdit(a, physical, roots, operation).status);
    const refused = world.tryOperation(operation);
    try std.testing.expectEqual(OperationStatus.constraint_violation, refused.status);
    try std.testing.expectEqual(block_rules.Reason.would_remove_support, refused.failure.?.reason);
    try std.testing.expectEqual(block_rules.Cell{ 40, 40, 70 }, refused.failure.?.subject);
    try std.testing.expectEqual(BlockType.limestone, world.physicalBlock(support).?);
    try std.testing.expectEqual(@as(usize, 0), world.pending_operations.items.len);
    // Mining the dependent removes this obligation, despite its surviving peer
    // and upper natural source. Claims continue to reserve the excavated cells.
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = root, .action = .remove }).status);
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(operation).status);
    try std.testing.expectEqual(BlockType.none, world.physicalBlock(root).?);
    try std.testing.expectEqual(BlockType.none, world.physicalBlock(support).?);
    try std.testing.expectEqual(BlockType.planks, world.physicalBlock(.{ 41, 40, 70 }).?);
    try std.testing.expectEqual(@as(usize, 2), world.pending_operations.items.len);
}

test "quarry removal orders accept a real alternative and mask another quarry's tempting route" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const root: [3]u32 = .{ 40, 40, 70 };
    for ([_]u32{ 39, 40, 41 }) |x| {
        try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
        const cell: [3]u32 = .{ x, 40, 70 };
        try setTestPhysical(&world, cell, .planks);
        try world.chunks.getPtr(world.layout.encodeChunkCoords(splitBlockCoords(cell)[0])).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(cell)[1]));
    }
    const id = world.layout.encodeChunkCoords(splitBlockCoords(root)[0]);
    const own: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = root, .size = .{ 2, 1, 1 } } };
    const other: extraction_zone_state.Record = .{ .id = 2, .bounds = .{ .min = .{ 39, 40, 69 }, .size = .{ 1, 1, 2 } } };
    try world.installExtractionClaims(id, &.{own});
    const operation: BlockOperation = .{ .block = .{ 40, 40, 69 }, .action = .remove };
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
    try world.installExtractionClaims(id, &.{ own, other });
    const refused = world.previewOperation(operation);
    try std.testing.expectEqual(OperationStatus.constraint_violation, refused.status);
    try std.testing.expectEqual(block_rules.Cell{ 40, 40, 70 }, refused.failure.?.subject);
    // The other claim can advance independently; its present, supported plank
    // and floor cannot replace this root's final independent outside route.
    var physical = world.reader();
    physical.support_air = null;
    const roots = try tryCollectConstructed(a, world.layout, &world.chunks, operation.block);
    defer a.free(roots);
    try std.testing.expectEqual(OperationStatus.success, validateEdit(a, physical, roots, operation).status);
}

test "quarry removal orders allow a completed outside blueprint alternative before and after fulfillment" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |fulfilled| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        for ([_]u32{ 40, 41 }) |x| {
            try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
            const cell: [3]u32 = .{ x, 40, 70 };
            try setTestPhysical(&world, cell, .planks);
            try world.chunks.getPtr(world.layout.encodeChunkCoords(splitBlockCoords(cell)[0])).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(cell)[1]));
        }
        try setTestPhysical(&world, .{ 40, 39, 69 }, .limestone);
        try insertTestBlueprint(&world, 1, .{ 40, 39, 70 }, .{ 1, 1, 1 }, &.{.planks});
        if (fulfilled) try std.testing.expect(world.blueprints.fulfill(world.layout, .{ .instance_id = 1, .cell_index = 0 }));
        const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 40, 40, 70 }, .size = .{ 2, 1, 1 } } };
        try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(claim.bounds.min)[0]), &.{claim});
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(.{ .block = .{ 40, 40, 69 }, .action = .remove }).status);
    }
}

test "quarry removal orders allow harmless lower holes but reject loss hidden by an upper peer" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    for ([_]u32{ 40, 41, 42 }) |x| {
        try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
        try setTestPhysical(&world, .{ x, 40, 71 }, .metal_ore);
    }
    for ([_]u32{ 40, 41 }) |x| {
        const cell: [3]u32 = .{ x, 40, 70 };
        try setTestPhysical(&world, cell, .planks);
        try world.chunks.getPtr(world.layout.encodeChunkCoords(splitBlockCoords(cell)[0])).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(cell)[1]));
    }
    const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 40, 40, 69 }, .size = .{ 3, 1, 3 } } };
    try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(claim.bounds.min)[0]), &.{claim});
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = .{ 42, 40, 69 }, .action = .remove }).status);
    const damaging: BlockOperation = .{ .block = .{ 40, 40, 69 }, .action = .remove };
    const roots = try tryCollectConstructed(a, world.layout, &world.chunks, damaging.block);
    defer a.free(roots);
    var physical = world.reader();
    physical.support_air = null;
    try std.testing.expectEqual(OperationStatus.success, validateEdit(a, physical, roots, damaging).status);
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.tryOperation(damaging).status);
    try std.testing.expectEqual(@as(usize, 1), world.pending_operations.items.len);
    try setTestPhysical(&world, .{ 40, 39, 69 }, .limestone);
    try setTestPhysical(&world, .{ 40, 39, 70 }, .planks);
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(damaging).status);
    try std.testing.expectEqual(BlockType.metal_ore, world.physicalBlock(.{ 40, 40, 71 }).?);
}

test "quarry removal orders defer an unknown independent route despite a complete physical route" {
    const Probe = struct {
        world: *const World,
        missing: bool = true,
        fn read(raw: *anyopaque, cell: [3]u32) ?BlockType {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.missing and std.mem.eql(u32, &cell, &.{ 39, 40, 69 })) return null;
            return self.world.physicalBlock(cell);
        }
    };
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    for ([_]u32{ 39, 40, 41 }) |x| {
        try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
        try setTestPhysical(&world, .{ x, 40, 70 }, .planks);
    }
    const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 40, 40, 70 }, .size = .{ 2, 1, 1 } } };
    try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(claim.bounds.min)[0]), &.{claim});
    var probe: Probe = .{ .world = &world };
    var reader = world.reader();
    reader.context = &probe;
    reader.block_at = Probe.read;
    reader.immutable_at = null;
    reader.mutation_allowed = null;
    const roots = [_]block_rules.Cell{.{ 40, 40, 70 }};
    const operation: BlockOperation = .{ .block = .{ 40, 40, 69 }, .action = .remove };
    var physical = reader;
    physical.support_air = null;
    try std.testing.expectEqual(OperationStatus.success, validateEdit(a, physical, &roots, operation).status);
    const refused = validateEdit(a, reader, &roots, operation);
    try std.testing.expectEqual(OperationStatus.missing_data, refused.status);
    try std.testing.expectEqual(block_rules.Reason.missing_data, refused.failure.?.cause.?);
    try std.testing.expectEqual(BlockType.limestone, world.physicalBlock(operation.block).?);
    probe.missing = false;
    try std.testing.expectEqual(OperationStatus.success, validateEdit(a, reader, &roots, operation).status);
}

test "quarry removal orders add zero structural reads to top-down mining and natural-only claims" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    for ([_]u32{ 40, 41 }) |x| {
        try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
        try setTestPhysical(&world, .{ x, 40, 70 }, .planks);
    }
    try setTestPhysical(&world, .{ 40, 40, 71 }, .metal_ore);
    const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 40, 40, 69 }, .size = .{ 8, 8, 3 } } };
    try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(claim.bounds.min)[0]), &.{claim});
    const roots = [_]block_rules.Cell{ .{ 40, 40, 70 }, .{ 41, 40, 70 } };
    var reads: usize = 0;
    world.physical_read_counter = &reads;
    for ([_][3]u32{ .{ 40, 40, 71 }, .{ 40, 40, 70 }, .{ 40, 40, 69 } }, 0..) |cell, index| {
        const constructed: []const block_rules.Cell = if (index == 2) &.{} else &roots;
        const operation: BlockOperation = .{ .block = cell, .action = .remove };
        var physical = world.reader();
        physical.support_air = null;
        reads = 0;
        try std.testing.expectEqual(OperationStatus.success, validateEdit(a, physical, constructed, operation).status);
        const ordinary_reads = reads;
        reads = 0;
        try std.testing.expectEqual(OperationStatus.success, validateEdit(a, world.reader(), constructed, operation).status);
        try std.testing.expectEqual(ordinary_reads, reads);
    }
}

test "quarry removal orders defer unknown owner bounds before proving an internal root" {
    const Discovery = struct {
        base: block_rules.Reader.SupportAir,
        known: bool = false,
        fn contains(raw: *const anyopaque, cell: [3]u32) ?bool {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return self.base.contains(self.base.context, cell);
        }
        fn bounds(raw: *const anyopaque, cell: [3]u32) error{MissingData}!?extraction_zone_state.Bounds {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            if (!self.known and std.mem.eql(u32, &cell, &.{ 40, 40, 70 })) return error.MissingData;
            return self.base.quarry_at.?(self.base.context, cell);
        }
    };
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    for ([_]u32{ 40, 41 }) |x| {
        try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
        try setTestPhysical(&world, .{ x, 40, 70 }, .planks);
    }
    const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 40, 40, 70 }, .size = .{ 2, 1, 1 } } };
    try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(claim.bounds.min)[0]), &.{claim});
    var discovery: Discovery = .{ .base = world.reader().support_air.? };
    var reader = world.reader();
    reader.support_air = .{ .context = &discovery, .contains = Discovery.contains, .quarry_at = Discovery.bounds };
    const roots = [_]block_rules.Cell{.{ 40, 40, 70 }};
    const operation: BlockOperation = .{ .block = .{ 40, 40, 69 }, .action = .remove };
    try std.testing.expectEqual(OperationStatus.missing_data, validateEdit(a, reader, &roots, operation).status);
    try std.testing.expectEqual(BlockType.limestone, world.physicalBlock(operation.block).?);
    discovery.known = true;
    try std.testing.expectEqual(OperationStatus.constraint_violation, validateEdit(a, reader, &roots, operation).status);
}

test "quarry removal orders refuse clipped proofs and prioritize unknown alternatives without a legacy exception" {
    const Probe = struct {
        world: *const World,
        missing: bool,
        fn read(raw: *anyopaque, cell: [3]u32) ?BlockType {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.missing and std.mem.eql(u32, &cell, &.{ 37, 40, 73 })) return null;
            return self.world.physicalBlock(cell);
        }
    };
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |missing| {
        var world = try World.init(a, &test_layout);
        defer world.deinit();
        const root: [3]u32 = .{ 38, 40, 74 };
        const operation: BlockOperation = .{ .block = .{ 10, 40, 70 }, .action = .remove };
        try setTestPhysical(&world, operation.block, .limestone);
        try setTestPhysical(&world, root, .planks);
        try setTestPhysical(&world, .{ 38, 40, 73 }, .limestone);
        if (missing) {
            try setTestPhysical(&world, .{ 37, 40, 74 }, .planks);
            try setTestPhysical(&world, .{ 37, 40, 73 }, .limestone);
        }
        const claims = [_]extraction_zone_state.Record{
            .{ .id = 1, .bounds = .{ .min = root, .size = .{ 1, 1, 1 } } },
            .{ .id = 2, .bounds = .{ .min = .{ 38, 40, 73 }, .size = .{ 1, 1, 1 } } },
        };
        try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(root)[0]), &claims);
        var probe: Probe = .{ .world = &world, .missing = missing };
        var reader = world.reader();
        reader.context = &probe;
        reader.block_at = Probe.read;
        reader.immutable_at = null;
        reader.mutation_allowed = null;
        const roots = [_]block_rules.Cell{.{ root[0], root[1], root[2] }};
        var physical = reader;
        physical.support_air = null;
        try std.testing.expectEqual(OperationStatus.success, validateEdit(a, physical, &roots, operation).status);
        const refused = validateEdit(a, reader, &roots, operation);
        try std.testing.expectEqual(if (missing) OperationStatus.missing_data else .constraint_violation, refused.status);
        try std.testing.expectEqual(if (missing) block_rules.Reason.missing_data else .support_search_limit, refused.failure.?.cause.?);
        // This internal proof was already invalid or inconclusive before the
        // edit. Unlike outside legacy comparisons it still needs a witness.
        if (missing) {
            probe.missing = false;
            try std.testing.expectEqual(OperationStatus.success, validateEdit(a, reader, &roots, operation).status);
        }
    }
}

test "quarry removal orders work is independent of distant roots in the same large quarry" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    for ([_]u32{ 39, 40, 41 }) |x| {
        try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
        const cell: [3]u32 = .{ x, 40, 70 };
        try setTestPhysical(&world, cell, .planks);
        try world.chunks.getPtr(world.layout.encodeChunkCoords(splitBlockCoords(cell)[0])).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(cell)[1]));
    }
    const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 40, 40, 70 }, .size = .{ 1024, 1, 1 } } };
    try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(claim.bounds.min)[0]), &.{claim});
    const operation: BlockOperation = .{ .block = .{ 40, 40, 69 }, .action = .remove };
    var reads: usize = 0;
    world.physical_read_counter = &reads;
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
    const initial_reads = reads;
    for (0..30) |index| {
        // The first root shares a discovery chunk but lies just beyond the
        // edit's exact 28-cell envelope. The remaining roots extend the quarry.
        const x: u32 = 69 + @as(u32, @intCast(index)) * 32;
        try setTestPhysical(&world, .{ x, 40, 69 }, .limestone);
        const cell: [3]u32 = .{ x, 40, 70 };
        try setTestPhysical(&world, cell, .pallet);
        const id = world.layout.encodeChunkCoords(splitBlockCoords(cell)[0]);
        try world.chunks.getPtr(id).?.metadata.tryMarkConstructed(a, transformations.index(splitBlockCoords(cell)[1]));
        try world.installExtractionClaims(id, &.{claim});
    }
    reads = 0;
    try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
    try std.testing.expectEqual(initial_reads, reads);
    const roots = try tryCollectConstructed(a, world.layout, &world.chunks, operation.block);
    defer a.free(roots);
    try std.testing.expectEqual(@as(usize, 3), roots.len);
}

test "quarry outside removal keeps missing data ahead of a clipped baseline branch" {
    const Probe = struct {
        world: *const World,
        fn read(raw: *anyopaque, cell: [3]u32) ?BlockType {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u32, &cell, &.{ 9, 9, 70 })) return null;
            return self.world.physicalBlock(cell);
        }
    };
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const source: [3]u32 = .{ 10, 10, 70 };
    const root: block_rules.Cell = .{ 10, 10, 98 };
    try setTestPhysical(&world, source, .dirt);
    // Generated trunks are not dependent roots. The constructed roof has a
    // short physical quarry route and an old, unsupported vertical alternative.
    for (71..98) |z| try setTestPhysical(&world, .{ 10, 10, @intCast(z) }, .tree_trunk);
    try setTestPhysical(&world, .{ 10, 10, 98 }, .planks);
    try setTestPhysical(&world, .{ 11, 10, 98 }, .planks);
    const quarry: [3]u32 = .{ 11, 10, 97 };
    try setTestPhysical(&world, quarry, .limestone);
    const claim: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = quarry, .size = .{ 1, 1, 1 } } };
    try world.installExtractionClaims(world.layout.encodeChunkCoords(splitBlockCoords(quarry)[0]), &.{claim});
    var probe: Probe = .{ .world = &world };
    const reader: block_rules.Reader = .{ .layout = world.layout, .context = &probe, .block_at = Probe.read, .support_air = world.reader().support_air };
    // Only the restored edit exposes its platform probes below the root's
    // lower window boundary. Those probes also encounter an unknown corner.
    var after: block_rules.Validator = .{ .allocator = a, .reader = reader, .support_view = .virtual_air, .edit = .{ .cell = .{ 10, 10, 70 }, .material = .none } };
    defer after.deinit();
    try std.testing.expect(after.checkExisting(root) != null);
    try std.testing.expect(after.check_complete);
    var before: block_rules.Validator = .{ .allocator = a, .reader = reader, .support_view = .virtual_air, .edit = .{ .cell = .{ 10, 10, 70 }, .material = .dirt } };
    defer before.deinit();
    try std.testing.expect(before.checkExisting(root) != null);
    try std.testing.expect(before.missing != null and before.outside != null);
    const refused = validateEdit(a, reader, &.{root}, .{ .block = source, .action = .remove });
    try std.testing.expectEqual(OperationStatus.missing_data, refused.status);
    try std.testing.expectEqual(block_rules.Reason.missing_data, refused.failure.?.cause.?);
}

test "quarry mode client metadata remains monotonic across partial chunks eviction and late results without allocations" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    const first = world.layout.encodeChunkCoords(.{ 0, 0, 0 });
    const second = world.layout.encodeChunkCoords(.{ 1, 0, 0 });
    const record: extraction_zone_state.Record = .{ .id = 1, .bounds = .{ .min = .{ 31, 10, 20 }, .size = .{ 2, 1, 1 } } };
    try world.installExtractionClaims(first, &.{record});
    try world.installExtractionClaims(second, &.{record});
    var stopped = record;
    stopped.enabled = false;
    stopped.mode_revision = 2;
    const revision = world.validation_revision;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    world.allocator = failing.allocator();
    defer world.allocator = a;
    try world.installExtractionClaims(first, &.{stopped});
    // Reordered old discovery for another portion cannot restore the old mode.
    try world.installExtractionClaims(second, &.{record});
    try std.testing.expect(!world.extraction_claims.get(first).?[0].enabled);
    try std.testing.expect(!world.extraction_claims.get(second).?[0].enabled);
    try std.testing.expectEqual(revision, world.validation_revision);
    world.forgetExtractionClaims(first);
    try std.testing.expect(!world.quarryRecord(1).?.enabled);
    var contradictory = stopped;
    contradictory.enabled = true;
    try std.testing.expectError(error.ZoneResyncRequired, world.installExtractionClaims(second, &.{contradictory}));
    world.forgetExtractionClaims(second);
    world.acceptQuarryRecord(stopped);
    try std.testing.expectEqual(null, world.quarryRecord(1));
    try std.testing.expectEqual(@as(u32, 0), world.extraction_claims.count());
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "quarry mode metadata after mining retains the newer composed chunk and needs no physical resync" {
    const a = std.testing.allocator;
    var world = try World.init(a, &test_layout);
    defer world.deinit();
    var state = extraction_zone_state.State.init(world.layout.size_in_blocks);
    defer state.deinit(a);
    const cell: [3]u32 = .{ 40, 40, 40 };
    const coords: ChunkCoords = .{ 1, 1, 1 };
    const id = world.layout.encodeChunkCoords(coords);
    _ = try state.register(a, .{ .min = cell, .size = .{ 1, 1, 1 } }, .{}, &.{.{ .cell = cell, .value = .{ .material = .stone } }});
    var baseline = try extraction_zone_stream.snapshot(a, &state, @bitCast(coords), id, 7, 5);
    defer baseline.deinit(a);
    var raw = WorldChunk.initEmpty();
    raw.chunk_revision = 5;
    try world.insertStreamedTerrain(coords, &raw, 7, 5, .{ .snapshot = baseline });
    try std.testing.expect(state.removeCell(cell));
    var mined = (try extraction_zone_stream.delta(a, &state, @bitCast(coords), id, 7, 5, baseline.revision)).?;
    defer mined.deinit(a);
    try std.testing.expect(try world.applyExtractionDelta(coords, 7, 6, mined, null));
    const physical_revision = world.getChunk(coords).?.validation_revision;
    _ = try state.setEnabled(1, false);
    var stopped = (try extraction_zone_stream.delta(a, &state, @bitCast(coords), id, 7, 5, mined.revision)).?;
    defer stopped.deinit(a);
    try std.testing.expect(!try world.applyExtractionDelta(coords, 7, 5, stopped, null));
    try std.testing.expectEqual(physical_revision, world.getChunk(coords).?.validation_revision);
    try std.testing.expectEqual(@as(u64, 6), world.getChunk(coords).?.chunk_revision);
    try std.testing.expect(!world.quarryRecord(1).?.enabled);
    try std.testing.expectEqual(BlockType.none, world.physicalBlock(cell).?);
}

test "toolbox ordinary edits require a real floor protect it and recover one solid toolbox" {
    var world = try World.init(std.testing.allocator, &test_layout);
    defer world.deinit();
    const floor: [3]u32 = .{ 10, 10, 9 };
    const cell: [3]u32 = .{ 10, 10, 10 };
    try setTestPhysical(&world, .{ 10, 10, 8 }, .limestone);
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = floor, .action = .{ .put = .planks } }).status);
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.tryOperation(.{ .block = .{ 12, 10, 10 }, .action = .{ .put = .toolbox } }).status);
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = cell, .action = .{ .put = .toolbox } }).status);
    try std.testing.expectEqual(OperationStatus.constraint_violation, world.tryOperation(.{ .block = .{ 10, 10, 11 }, .action = .{ .put = .toolbox } }).status);
    const protected = world.tryOperation(.{ .block = floor, .action = .remove });
    try std.testing.expectEqual(OperationStatus.constraint_violation, protected.status);
    try std.testing.expectEqual(block_rules.Reason.would_remove_support, protected.failure.?.reason);
    for ([_]BlockType{ .planks, .tree_trunk, .reinforced_concrete, .crushed_stone, .country_road_solid, .country_road_adaptive }) |material|
        try std.testing.expectEqual(OperationStatus.constraint_violation, world.tryOperation(.{ .block = .{ 10, 10, 11 }, .action = .{ .put = material } }).status);
    const recovered = world.tryOperation(.{ .block = cell, .action = .remove });
    try std.testing.expectEqual(OperationStatus.success, recovered.status);
    try std.testing.expectEqual(BlockType.toolbox, recovered.mined_type.?);
    try std.testing.expectEqual(OperationStatus.already_removed, world.tryOperation(.{ .block = cell, .action = .remove }).status);
    try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = floor, .action = .remove }).status);
}

test "toolbox supports neither ordinary nor blueprint planks but preserves real lateral fallback" {
    for ([_]bool{ false, true }) |target| {
        var world = try World.init(std.testing.allocator, &test_layout);
        defer world.deinit();
        const cell: [3]u32 = .{ 10, 10, 11 };
        try setTestPhysical(&world, .{ 10, 10, 9 }, .limestone);
        try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = .{ 10, 10, 10 }, .action = .{ .put = .toolbox } }).status);
        if (target) try insertTestBlueprint(&world, 1, cell, .{ 1, 1, 1 }, &.{.planks});
        const operation: BlockOperation = .{ .block = cell, .action = .{ .put = .planks }, .blueprint = if (target) .{ .instance_id = 1, .cell_index = 0 } else null };
        try std.testing.expectEqual(OperationStatus.constraint_violation, world.previewOperation(operation).status);
        try std.testing.expectEqual(OperationStatus.constraint_violation, world.tryOperation(operation).status);
        try setTestPhysical(&world, .{ 9, 10, 10 }, .limestone);
        try std.testing.expectEqual(OperationStatus.success, world.tryOperation(.{ .block = .{ 9, 10, 11 }, .action = .{ .put = .planks } }).status);
        try std.testing.expectEqual(OperationStatus.success, world.previewOperation(operation).status);
        try std.testing.expectEqual(OperationStatus.success, world.tryOperation(operation).status);
    }
}
