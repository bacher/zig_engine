//! Prepared tree terrain changes shared by mutation planning and save admission.
const std = @import("std");
const ChunkId = @import("consts.zig").ChunkId;
const WorldChunk = @import("world.zig").WorldChunk;
const Side = @import("engine").voxel_chunk.Side;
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

    pub fn chunkChange(self: *Plan, allocator: std.mem.Allocator, id: ChunkId) !*ChunkChange {
        const change = try self.chunks.getOrPut(allocator, id);
        if (!change.found_existing) change.value_ptr.* = .{};
        return change.value_ptr;
    }
};
