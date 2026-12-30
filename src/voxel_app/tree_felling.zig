//! Exact outgoing membership for a whole-tree edit on the world executor.
const std = @import("std");
const engine = @import("engine");
const log_pile = @import("log_pile.zig");
const space_queries = @import("space_queries.zig");
const transformations = @import("block_transformations.zig");
const world = @import("world.zig");
const ownership = @import("tree_ownership.zig");
const shapes = @import("tree_shapes.zig");
const ChunkId = @import("consts.zig").ChunkId;
const Side = engine.voxel_chunk.Side;
const chunk_size = @import("consts.zig").CHUNK_SIZE;

pub const max_removed_cells = (2 * shapes.max_horizontal_radius + 1) * (2 * shapes.max_horizontal_radius + 1) * shapes.max_height;
pub const Removals = std.AutoArrayHashMapUnmanaged(shapes.WorldCell, void);

pub const Target = struct {
    /// Canonical storage coordinates. A caller targeting the entire instance
    /// (such as a lumberjack) can use its root as the hit.
    hit: shapes.WorldCell,
    instance: ownership.Instance,
    variant: shapes.Variant,

    pub fn descriptor(self: Target) shapes.Descriptor {
        return .{ .root = self.instance.root, .variant = self.variant };
    }

    pub fn validate(self: Target, layout: *const engine.WorldLayout) !void {
        const size = layout.size_in_blocks;
        if (self.variant.shape_id == .sapling or !self.descriptor().fits(size)) return error.StaleTree;
        if (self.hit[0] >= size[0] or self.descriptor().roleAt(size, self.hit[0], self.hit[1], self.hit[2]) != .trunk) return error.StaleTree;
    }

    pub fn matches(self: Target, chunk: *const world.WorldChunk) bool {
        const record = chunk.metadata.trees.find(self.instance) orelse return false;
        return std.meta.eql(self.variant, record.descriptor.variant);
    }

    pub fn checkOwnership(self: Target, read: anytype) !void {
        const hit_coords, _ = world.splitBlockCoords(self.hit);
        if (!self.matches(try read.chunkAt(hit_coords))) return error.StaleTree;
        const root_coords, _ = world.splitBlockCoords(self.instance.root);
        if (!self.matches(try read.chunkAt(root_coords))) return error.StaleTree;
    }
};

pub fn collectOutgoing(layout: *const engine.WorldLayout, read: anytype, record: ownership.Record, removed: *Removals) !void {
    try removed.ensureTotalCapacity(read.allocator, record.descriptor.variant.geometry().cells.len);
    var ids: [ownership.max_intersecting_chunks]ChunkId = undefined;
    for (ownership.intersectingChunks(record.descriptor, layout, &ids)) |id| {
        const coords = layout.decodeChunkId(id);
        try collectMembers(record, layout, coords, try read.chunkAt(coords), removed);
    }
}

/// Append only cells that should become air. Even if this list grows by zero,
/// the caller must remove the reference from the authoritative chunk image.
pub fn collectChunkRemovals(target: Target, layout: *const engine.WorldLayout, coords: engine.ChunkCoords, chunk: *const world.WorldChunk, removed: *Removals) !void {
    try collectMembers(.{ .descriptor = target.descriptor(), .lifetime = target.instance.lifetime }, layout, coords, chunk, removed);
}

pub fn collectMembers(record: ownership.Record, layout: *const engine.WorldLayout, coords: engine.ChunkCoords, chunk: *const world.WorldChunk, removed: *Removals) !void {
    const current = chunk.metadata.trees.find(record.instance()) orelse return error.InconsistentTree;
    if (!std.meta.eql(current, record)) return error.InconsistentTree;
    const origin = @as(@Vector(3, u32), @intCast(coords)) * @as(@Vector(3, u32), @splat(chunk_size));
    var intersection = ownership.intersect(record.descriptor, layout, coords);
    while (intersection.next()) |member| {
        const cell: shapes.WorldCell = origin + @as(@Vector(3, u32), member.local);
        const material = chunk.content.getBlock(member.local);
        switch (member.role) {
            .trunk => if (material != .living_trunk) return error.InconsistentTree,
            .sapling => if (material != .sapling) return error.InconsistentTree,
            .leaf => {
                if (material != .leaves or !chunk.metadata.trees.shouldClearLeaf(layout, cell, .leaf, &.{record.instance()})) continue;
            },
        }
        removed.putAssumeCapacityNoClobber(cell, {});
    }
}

const ChunkChange = struct {
    retire_tree: bool = false,
    reveal: bool = false,
    neighbor_face: bool = false,
    checked_faces: std.EnumSet(Side) = .empty,
    raw_grass_growth: usize = 0,
    zone_grass_growth: usize = 0,
    cover_grass: bool = false,
    promoted: bool = false,

    pub fn dirty(self: ChunkChange) bool {
        return self.retire_tree or self.reveal or self.cover_grass or self.raw_grass_growth != 0 or self.zone_grass_growth != 0;
    }
};

const GrassEdit = struct { cell: log_pile.Cell, kind: enum { grow, zone_grow, cover } };

/// Describes the terrain and soil affected by a cut. The executor owns
/// reservations, chunk promotion and rollback, then applies the edits along
/// with the new pile and any associated growth or cut-order changes.
pub const Plan = struct {
    chunks: std.AutoArrayHashMapUnmanaged(ChunkId, ChunkChange) = .empty,
    removed: Removals = .empty,
    grass: [max_removed_cells + 2]GrassEdit = undefined,
    grass_count: usize = 0,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        self.chunks.deinit(allocator);
        self.removed.deinit(allocator);
    }

    pub fn grassEdits(self: *const Plan) []const GrassEdit {
        return self.grass[0..self.grass_count];
    }

    pub fn collect(self: *Plan, read: anytype, claims: space_queries.SpaceQueries, target: Target, portions: []const ChunkId) !void {
        const layout = claims.layout;
        try self.removed.ensureTotalCapacity(read.allocator, target.variant.geometry().cells.len);
        for (portions) |id| {
            const coords = layout.decodeChunkId(id);
            try collectChunkRemovals(target, layout, coords, try read.chunkAt(coords), &self.removed);
            (try self.chunkChange(read.allocator, id)).retire_tree = true;
        }
        for (self.removed.keys()) |cell| if (claims.treeClaim(cell) != null) return error.ConflictingClaim;
    }

    pub fn prepareTerrain(self: *Plan, read: anytype, claims: space_queries.SpaceQueries, pile: log_pile.Record) !void {
        const layout = claims.layout;
        var grass = std.ArrayList(GrassEdit).initBuffer(&self.grass);
        for (self.removed.keys()) |cell| {
            const coords, const local = world.splitBlockCoords(cell);
            for (std.enums.values(Side)) |side| {
                const axis = @backingInt(side);
                if (local[axis / 2] != (if (axis % 2 == 0) @as(u5, 0) else chunk_size - 1)) continue;
                const neighbor = world.adjacentChunk(layout, coords, side) orelse continue;
                const source = self.chunks.getPtr(layout.encodeChunkCoords(coords)).?;
                if (source.checked_faces.contains(side)) continue;
                source.checked_faces.insert(side);
                const change = try self.chunkChange(read.allocator, layout.encodeChunkCoords(neighbor));
                change.neighbor_face = true;
                const before = try read.boundariesAt(coords);
                if (!change.reveal and @import("boundary_mask.zig").getFlags(&before).getSideSolidness(side) and
                    (try read.chunkAt(neighbor)).flags.is_unreachable) change.reveal = true;
            }
            if (cell[2] == 0 or pile.occupies(layout.size_in_blocks, cell)) continue;
            const below: log_pile.Cell = .{ cell[0], cell[1], cell[2] - 1 };
            if (claims.isBlueprintMember(below) or claims.pendingCoverAbove(below)) continue;
            if ((try read.tryRead(below) orelse return error.MissingData) != .dirt) continue;
            const below_coords, _ = world.splitBlockCoords(below);
            const edit = try self.chunkChange(read.allocator, layout.encodeChunkCoords(below_coords));
            const zone = claims.zones.cellAt(below) != null;
            if (zone) edit.zone_grass_growth += 1 else edit.raw_grass_growth += 1;
            grass.appendAssumeCapacity(.{ .cell = below, .kind = if (zone) .zone_grow else .grow });
        }
        for ([_]?log_pile.Column{
            pile.occupiedColumn(layout.size_in_blocks, .root),
            pile.occupiedColumn(layout.size_in_blocks, .neighbor),
        }) |occupied| {
            const column = occupied orelse continue;
            const floor = column.supportCell();
            const coords, const local = world.splitBlockCoords(floor);
            const image = try read.chunkAt(coords);
            const has_grass = image.content.getBlock(local) == .grass;
            const has_timer = for (image.metadata.timed.events.items) |event| {
                if (event.block == transformations.index(local) and event.kind == .grow_grass) break true;
            } else false;
            if (has_grass or has_timer) {
                (try self.chunkChange(read.allocator, layout.encodeChunkCoords(coords))).cover_grass = true;
                grass.appendAssumeCapacity(.{ .cell = floor, .kind = .cover });
            }
        }
        self.grass_count = grass.items.len;
    }

    fn chunkChange(self: *Plan, allocator: std.mem.Allocator, id: ChunkId) !*ChunkChange {
        const result = try self.chunks.getOrPut(allocator, id);
        if (!result.found_existing) result.value_ptr.* = .{};
        return result.value_ptr;
    }
};
