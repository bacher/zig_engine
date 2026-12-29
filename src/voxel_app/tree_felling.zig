//! Exact outgoing membership for a whole-tree edit on the world executor.
const std = @import("std");
const engine = @import("engine");
const world = @import("world.zig");
const ownership = @import("tree_ownership.zig");
const shapes = @import("tree_shapes.zig");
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
};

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
