//! Prepared tree terrain changes shared by mutation planning and save admission.
const std = @import("std");
const ChunkId = @import("consts.zig").ChunkId;
const CHUNK_SIZE = @import("consts.zig").CHUNK_SIZE;
const ChunkCoords = @import("engine").ChunkCoords;
const Side = @import("engine").voxel_chunk.Side;
const world = @import("world.zig");
const WorldChunk = world.WorldChunk;
const transformations = @import("block_transformations.zig");
const SpaceQueries = @import("space_queries.zig").SpaceQueries;
const tree_edits = @import("tree_edits.zig");
const tree_felling = @import("tree_felling.zig");
const tree_ownership = @import("tree_ownership.zig");
const tree_shapes = @import("tree_shapes.zig");
const rules = @import("block_rules.zig");
const workbench = @import("workbench_registration.zig");

pub const Writes = std.AutoArrayHashMapUnmanaged(tree_shapes.WorldCell, rules.BlockType);
const ChunkChange = struct {
    image: ?WorldChunk = null,
    boundary_pending: bool = false,
    checked_faces: std.EnumSet(Side) = .empty,
};
pub const Chunks = std.AutoArrayHashMapUnmanaged(ChunkId, ChunkChange);

pub const Terrain = struct {
    claims: SpaceQueries,
    live: std.mem.Allocator,
    held_chunks: *const std.AutoHashMapUnmanaged(ChunkId, u64),
    grass_due: transformations.Tick,
};

pub const Plan = struct {
    writes: Writes = .empty,
    chunks: Chunks = .empty,
    zone_grass: std.ArrayList(struct { cell: tree_shapes.WorldCell, covered: bool }) = .empty,
    benches: workbench.Plan = .{},
    surface_revision: u64 = 0,
    held_chunk: ?ChunkId = null,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator, live: std.mem.Allocator) void {
        for (self.chunks.values()) |change| if (change.image) |chunk| chunk.deinit(live);
        self.chunks.deinit(allocator);
        self.writes.deinit(allocator);
        self.zone_grass.deinit(allocator);
        self.benches.deinit(live);
    }

    /// Prepare tree ownership and physical terrain in owned chunk images.
    /// The executor reserves space and commits these images with the related
    /// inventory and growth transitions.
    pub fn prepare(
        self: *Plan,
        terrain: *const Terrain,
        read: anytype,
        previous: ?tree_ownership.Record,
        next: ?tree_ownership.Record,
        removed: *const tree_felling.Removals,
    ) !void {
        const layout = terrain.claims.layout;
        const size = layout.size_in_blocks;
        const additions = if (next) |record| record.descriptor.variant.geometry().cells else &.{};
        try self.writes.ensureTotalCapacity(read.allocator, removed.count() + additions.len);
        for (removed.keys()) |cell| {
            if (terrain.claims.treeClaim(cell) != null) return error.ConflictingClaim;
            self.writes.putAssumeCapacityNoClobber(cell, .none);
        }
        if (previous) |record| {
            var ids: [tree_ownership.max_intersecting_chunks]ChunkId = undefined;
            for (tree_ownership.intersectingChunks(record.descriptor, layout, &ids)) |id| {
                const chunk = try self.stageChunk(terrain, read, layout.decodeChunkId(id));
                std.debug.assert(chunk.metadata.trees.remove(record.instance()));
            }
        }
        if (next) |record| {
            var ids: [tree_ownership.max_intersecting_chunks]ChunkId = undefined;
            for (tree_ownership.intersectingChunks(record.descriptor, layout, &ids)) |id| {
                const chunk = try self.stageChunk(terrain, read, layout.decodeChunkId(id));
                try chunk.metadata.trees.tryAdd(terrain.live, record);
            }
            for (additions) |member| self.writes.putAssumeCapacity(record.descriptor.worldCell(size, member.offset).?, tree_edits.memberMaterial(member.role));
        }
        for (self.writes.keys(), self.writes.values()) |cell, material| {
            const coords, const local = world.splitBlockCoords(cell);
            const before = (try read.chunkAt(coords)).content.getBlock(local);
            if (before == material) continue;
            if (before.occludesFaces() != material.occludesFaces()) try self.prepareFaces(terrain, read, coords, local, before.occludesFaces());
            const chunk = try self.stageChunk(terrain, read, coords);
            if (material != .none) _ = try chunk.tryEnsureData(terrain.live);
            chunk.writeTreeMemberPrepared(terrain.live, local, material);
            if (cell[2] != 0 and (before == .none or material == .none)) try self.prepareGrass(terrain, read, cell, material != .none);
        }
    }

    fn chunkChange(self: *Plan, allocator: std.mem.Allocator, id: ChunkId) !*ChunkChange {
        const change = try self.chunks.getOrPut(allocator, id);
        if (!change.found_existing) change.value_ptr.* = .{};
        return change.value_ptr;
    }

    fn stageChunk(self: *Plan, terrain: *const Terrain, read: anytype, coords: ChunkCoords) !*WorldChunk {
        const id = terrain.claims.layout.encodeChunkCoords(coords);
        const change = try self.chunkChange(read.allocator, id);
        if (change.image == null) {
            if (terrain.held_chunks.contains(id)) {
                self.held_chunk = id;
                return error.CapturePending;
            }
            const before = try read.chunkAt(coords);
            const revision = try std.math.add(u64, before.chunk_revision, 1);
            change.image = try before.tryClone(terrain.live);
            change.image.?.chunk_revision = revision;
        }
        return &change.image.?;
    }

    fn prepareFaces(self: *Plan, terrain: *const Terrain, read: anytype, coords: ChunkCoords, local: [3]u5, removes_occlusion: bool) !void {
        const layout = terrain.claims.layout;
        const id = layout.encodeChunkCoords(coords);
        for (std.enums.values(Side)) |side| {
            const index = @backingInt(side);
            if (local[index / 2] != (if (index % 2 == 0) @as(u5, 0) else CHUNK_SIZE - 1)) continue;
            const neighbor = world.adjacentChunk(layout, coords, side) orelse continue;
            (try self.chunkChange(read.allocator, layout.encodeChunkCoords(neighbor))).boundary_pending = true;
            if (!removes_occlusion) continue;
            const change = try self.chunkChange(read.allocator, id);
            if (change.checked_faces.contains(side)) continue;
            change.checked_faces.insert(side);
            const masks = try read.boundariesAt(coords);
            if (!@import("boundary_mask.zig").getFlags(&masks).getSideSolidness(side)) continue;
            if (!(try read.chunkAt(neighbor)).flags.is_unreachable) continue;
            (try self.stageChunk(terrain, read, neighbor)).flags.is_unreachable = false;
        }
    }

    fn prepareGrass(self: *Plan, terrain: *const Terrain, read: anytype, cell: tree_shapes.WorldCell, covered: bool) !void {
        const below: tree_shapes.WorldCell = .{ cell[0], cell[1], cell[2] - 1 };
        const claims = terrain.claims;
        if (self.writes.contains(below) or claims.isBlueprintMember(below)) return;
        if (!covered and claims.pendingCoverAbove(below)) return;
        if (claims.zones.cellAt(below)) |owned| {
            const clears_grass = covered and owned.material == .grass;
            const changes = if (covered) clears_grass or owned.grass_due != null else owned.material == .dirt;
            if (changes) {
                const coords, const local = world.splitBlockCoords(below);
                if (clears_grass) {
                    const chunk = try self.stageChunk(terrain, read, coords);
                    chunk.cell_changes.record(transformations.index(local));
                } else {
                    _ = try self.chunkChange(read.allocator, claims.layout.encodeChunkCoords(coords));
                }
                try self.zone_grass.append(read.allocator, .{ .cell = below, .covered = covered });
            }
            return;
        }
        const coords, const local = world.splitBlockCoords(below);
        const source = try read.chunkAt(coords);
        const material = source.content.getBlock(local);
        if (!material.isEarth()) return;
        const index = transformations.index(local);
        if (covered and material != .grass) {
            for (source.metadata.timed.events.items) |event| {
                if (event.block == index and event.kind == .grow_grass) break;
            } else return;
        }
        if (!covered and material != .dirt) return;
        const chunk = try self.stageChunk(terrain, read, coords);
        if (covered) {
            chunk.metadata.timed.cancel(index);
            if (material == .grass) chunk.changeType(local, .dirt);
        } else {
            try chunk.metadata.timed.reserve(terrain.live, 1);
            chunk.metadata.timed.scheduleAssumeCapacity(.{ .block = index, .kind = .grow_grass, .due_tick = terrain.grass_due });
        }
    }
};
