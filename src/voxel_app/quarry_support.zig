//! Admission-only external support. Physical ownership and terrain are never
//! changed by this view; every designated quarry is hypothetical air.
const std = @import("std");
const engine = @import("engine");
const rules = @import("block_rules.zig");
const geometry = @import("extraction_zone.zig");
const zones_module = @import("extraction_zone_state.zig");
const runtime = @import("blueprint_runtime.zig");
const consts = @import("consts.zig");

pub const Dependencies = std.AutoHashMapUnmanaged(consts.ChunkId, void);
pub const Limits = struct {
    /// Includes discovery, selected sources, and on-demand support reads.
    max_dependency_chunks: usize = 4 * (geometry.Budgets{}).max_source_chunks,
    /// Total for one command, including both worlds and dependency retries.
    max_reads: usize = 16 * (geometry.Budgets{}).max_cells,
};
/// Roots counts validator passes, including a baseline or a repeated cold prefix.
pub const Stats = struct { roots: usize = 0, reads: usize = 0, dependency_chunks: usize = 0 };

/// A root's reads never go above it or farther than the ordinary support radius.
/// Enumerate the reverse envelope, then clip finite edges and deduplicate X.
pub fn rootRegion(layout: *const engine.WorldLayout, bounds: geometry.Bounds, max_chunks: usize) !geometry.Bounds {
    const radius = rules.Limits.support_radius;
    const world = layout.size_in_blocks;
    var result = bounds;
    if (engine.WorldLayout.wrap_x) {
        result.size[0] = @intCast(@min(@as(u64, world[0]), @as(u64, bounds.size[0]) + 2 * radius));
        result.min[0] = if (result.size[0] == world[0]) 0 else @intCast(@mod(@as(i64, bounds.min[0]) - radius, world[0]));
    } else {
        result.min[0] = bounds.min[0] -| radius;
        result.size[0] = @intCast(@min(@as(u64, world[0]), @as(u64, bounds.min[0]) + bounds.size[0] + radius) - result.min[0]);
    }
    result.min[1] = bounds.min[1] -| radius;
    result.size[1] = @intCast(@min(@as(u64, world[1]), @as(u64, bounds.min[1]) + bounds.size[1] + radius) - result.min[1]);
    result.size[2] = @intCast(@min(@as(u64, world[2]), @as(u64, bounds.min[2]) + bounds.size[2] + radius) - result.min[2]);
    const counts = result.chunks(world).counts;
    const count = try std.math.mul(usize, try std.math.mul(usize, counts[0], counts[1]), counts[2]);
    if (count > max_chunks) return error.QuarrySupportUnproven;
    return result;
}

pub fn retainDependency(allocator: std.mem.Allocator, dependencies: *Dependencies, id: consts.ChunkId, limit: usize) !void {
    if (dependencies.contains(id)) return;
    if (dependencies.count() >= limit) return error.QuarrySupportUnproven;
    try dependencies.put(allocator, id, {});
}

pub const View = struct {
    allocator: std.mem.Allocator,
    physical: rules.Reader,
    blueprints: *const runtime.State,
    zones: *const zones_module.State,
    candidate: geometry.Bounds,
    dependencies: *Dependencies,
    limits: Limits,
    reads: usize = 0,
    checks: usize = 0,
    candidate_empty: bool = true,
    changed_read: bool = false,
    failure: ?anyerror = null,

    pub fn reader(self: *View) rules.Reader {
        return .{ .layout = self.physical.layout, .periodic_x = self.physical.periodic_x, .context = self, .block_at = read, .immutable_at = immutable, .playable_y_inset = self.physical.playable_y_inset };
    }

    fn read(raw: *anyopaque, cell: geometry.Cell) ?rules.BlockType {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.failure != null) return null;
        if (self.reads >= self.limits.max_reads) {
            self.failure = error.QuarrySupportUnproven;
            return null;
        }
        self.reads += 1;
        if (self.candidate.contains(self.physical.layout.size_in_blocks[0], cell)) {
            const actual = self.physical.block_at(self.physical.context, cell) orelse return null;
            self.changed_read = self.changed_read or actual != .none;
            return if (self.candidate_empty) .none else actual;
        }
        if (self.zones.recordAt(cell) != null) return .none;
        const id = self.physical.layout.encodeChunkCoords(.{ @intCast(cell[0] / consts.CHUNK_SIZE), @intCast(cell[1] / consts.CHUNK_SIZE), @intCast(cell[2] / consts.CHUNK_SIZE) });
        retainDependency(self.allocator, self.dependencies, id, self.limits.max_dependency_chunks) catch |err| {
            self.failure = err;
            return null;
        };
        const actual = self.physical.block_at(self.physical.context, cell) orelse return null;
        return if (self.blueprints.targetAt(cell)) |target| target.material else actual;
    }

    fn immutable(raw: *anyopaque, cell: geometry.Cell) bool {
        const self: *View = @ptrCast(@alignCast(raw));
        return self.physical.isImmutable(.{ cell[0], cell[1], cell[2] });
    }

    fn checkWorld(self: *View, cell: geometry.Cell, candidate_empty: bool) !?rules.Failure {
        self.checks += 1;
        self.candidate_empty = candidate_empty;
        self.changed_read = false;
        var validator: rules.Validator = .{ .allocator = self.allocator, .reader = self.reader(), .cache_limit = 8192 };
        defer validator.deinit();
        const failed = validator.checkExisting(.{ cell[0], cell[1], cell[2] });
        if (self.failure) |err| return err;
        if (validator.allocation_failed) return error.OutOfMemory;
        return failed;
    }

    /// Each pass has a fresh cache for its world and root. A touched nonair cell
    /// establishes relevance, but can have been an ineligible support already.
    /// Compare the same completed world with only the candidate restored; both
    /// passes and every retry share the command's total read allowance.
    pub fn check(self: *View, cell: geometry.Cell) !?rules.Failure {
        const removed = (try self.checkWorld(cell, true)) orelse return null;
        // Resolve unknown reads before deciding that this root is unrelated.
        if (removed.reason == .missing_data) return removed;
        if (!self.changed_read) return null;
        const baseline = (try self.checkWorld(cell, false)) orelse return removed;
        if (baseline.reason == .missing_data or baseline.reason == .support_search_limit) return baseline;
        if (removed.reason == .support_search_limit) return removed;
        // Both views establish an ordinary unsupported outcome. Registration
        // cannot be blamed for an existing invalid pallet or soil footprint.
        return null;
    }
};

test "quarry support discovery clips finite edges and counts canonical wrapped chunks" {
    const layout = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const low = try rootRegion(&layout, .{ .min = .{ 0, 0, 0 }, .size = .{ 1, 1, 1 } }, 2);
    try std.testing.expectEqual(geometry.Cell{ if (engine.WorldLayout.wrap_x) 100 else 0, 0, 0 }, low.min);
    try std.testing.expectEqual(geometry.Cell{ if (engine.WorldLayout.wrap_x) 57 else 29, 29, 29 }, low.size);
    const high = try rootRegion(&layout, .{ .min = .{ 127, 127, 127 }, .size = .{ 1, 1, 1 } }, 2);
    try std.testing.expectEqual(@as(u32, 127), high.min[2]);
    try std.testing.expectEqual(@as(u32, 1), high.size[2]);
    const seam = try rootRegion(&layout, .{ .min = .{ 127, 31, 31 }, .size = .{ 2, 2, 2 } }, 64);
    var chunks = seam.chunks(layout.size_in_blocks);
    var unique: Dependencies = .empty;
    defer unique.deinit(std.testing.allocator);
    while (chunks.next()) |coords| {
        const id = layout.encodeChunkCoords(@bitCast(coords));
        try std.testing.expect(!unique.contains(id));
        try unique.put(std.testing.allocator, id, {});
    }
    try std.testing.expectError(error.QuarrySupportUnproven, rootRegion(&layout, .{ .min = .{ 127, 31, 31 }, .size = .{ 2, 2, 2 } }, unique.count() - 1));
    const tiny = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    const whole = try rootRegion(&tiny, .{ .min = .{ 0, 0, 0 }, .size = .{ 16, 1, 1 } }, 2);
    try std.testing.expectEqual(@as(u32, if (engine.WorldLayout.wrap_x) 64 else 44), whole.size[0]);
}
