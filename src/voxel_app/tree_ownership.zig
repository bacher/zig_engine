//! Chunk-local tree records and exact intersections of catalog geometry.
const std = @import("std");
const engine = @import("engine");
const WorldLayout = engine.WorldLayout;
const ChunkCoords = engine.ChunkCoords;
const ChunkId = @import("consts.zig").ChunkId;
const chunk_size = @import("consts.zig").CHUNK_SIZE;
const hash = @import("generation_hash.zig");
const shapes = @import("tree_shapes.zig");

/// World-local identity. Zero denotes a generated instance at the canonical root.
/// The planting authority supplies a fresh nonzero lifetime for each planting.
pub const Instance = struct {
    root: shapes.WorldCell,
    lifetime: u64,

    pub fn eql(a: Instance, b: Instance) bool {
        return a.lifetime == b.lifetime and std.mem.eql(u32, &a.root, &b.root);
    }
};

pub const Record = struct {
    descriptor: shapes.Descriptor,
    lifetime: u64,

    pub fn generated(descriptor: shapes.Descriptor) Record {
        return .{ .descriptor = descriptor, .lifetime = 0 };
    }

    pub fn planted(descriptor: shapes.Descriptor, lifetime: u64) Record {
        std.debug.assert(lifetime != 0);
        return .{ .descriptor = descriptor, .lifetime = lifetime };
    }

    pub fn instance(self: Record) Instance {
        return .{ .root = self.descriptor.root, .lifetime = self.lifetime };
    }

    /// Only this chunk owns the root record. The other copies are references.
    pub fn rootChunk(self: Record, layout: *const WorldLayout) ChunkId {
        const x, const y, const z = self.descriptor.root;
        return layout.encodeChunkId(x / chunk_size, y / chunk_size, z / chunk_size);
    }

    pub fn supportCell(self: Record) ?shapes.WorldCell {
        const x, const y, const z = self.descriptor.root;
        return if (z == 0) null else .{ x, y, z - 1 };
    }
};

pub const ChunkCell = struct {
    local: [3]u5,
    role: shapes.Role,
};

pub const Intersection = struct {
    remaining: []const shapes.Cell = &.{},
    root_local: @Vector(3, i64) = undefined,

    pub fn next(self: *Intersection) ?ChunkCell {
        while (self.remaining.len != 0) {
            const cell = self.remaining[0];
            self.remaining = self.remaining[1..];
            const local = self.root_local + @as(@Vector(3, i64), cell.offset);
            if (@reduce(.And, local >= @as(@Vector(3, i64), @splat(0))) and
                @reduce(.And, local < @as(@Vector(3, i64), @splat(chunk_size))))
            {
                const narrowed: @Vector(3, u5) = @intCast(local);
                return .{ .local = narrowed, .role = cell.role };
            }
        }
        return null;
    }
};

/// Enumerate actual shape cells in a chunk. X chunk coordinates may wrap.
/// A descriptor outside the finite world bounds has no intersection.
pub fn intersect(descriptor: shapes.Descriptor, layout: *const WorldLayout, coords: ChunkCoords) Intersection {
    const chunk = layout.normalizeChunkCoords(coords) orelse return .{};
    if (!descriptor.fits(layout.size_in_blocks)) return .{};
    const geometry = descriptor.variant.geometry();
    const x, const y, const z = descriptor.root;
    const origin = @as(@Vector(3, i64), chunk) * @as(@Vector(3, i64), @splat(chunk_size));
    // Measure from the middle of the chunk, so its far face is also near the
    // chosen image of the root in the smallest world (two chunks wide).
    const half = chunk_size / 2;
    const root_local: @Vector(3, i64) = .{
        hash.distanceX(x, origin[0] + half, layout.size_in_blocks[0]) + half,
        @as(i64, y) - origin[1],
        @as(i64, z) - origin[2],
    };
    inline for (0..3) |axis| {
        if (root_local[axis] + geometry.bounds.max[axis] < 0 or
            root_local[axis] + geometry.bounds.min[axis] >= chunk_size) return .{};
    }
    return .{ .remaining = geometry.cells, .root_local = root_local };
}

pub const max_intersecting_chunks = 8;

/// Each shape spans at most two chunks per axis. Visit those candidates and
/// return only chunks containing shape cells. The support cell is separate.
pub fn intersectingChunks(descriptor: shapes.Descriptor, layout: *const WorldLayout, output: *[max_intersecting_chunks]ChunkId) []const ChunkId {
    if (!descriptor.fits(layout.size_in_blocks)) return output[0..0];
    const bounds = descriptor.variant.geometry().bounds;
    const root: @Vector(3, i64) = @as(@Vector(3, u32), descriptor.root);
    const size: @Vector(3, i64) = @splat(chunk_size);
    const first: ChunkCoords = @intCast(@divFloor(root + @as(@Vector(3, i64), bounds.min), size));
    const last: ChunkCoords = @intCast(@divFloor(root + @as(@Vector(3, i64), bounds.max), size));
    const counts = last - first + @as(ChunkCoords, @splat(1));
    var len: usize = 0;
    for (0..@intCast(counts[2])) |z| for (0..@intCast(counts[1])) |y| for (0..@intCast(counts[0])) |x| {
        const offset: ChunkCoords = .{ @intCast(x), @intCast(y), @intCast(z) };
        const coords = layout.normalizeChunkCoords(first + offset).?;
        var intersection = intersect(descriptor, layout, coords);
        if (intersection.next() == null) continue;
        output[len] = layout.encodeChunkCoords(coords);
        len += 1;
    };
    return output[0..len];
}

pub const Member = union(shapes.Role) {
    sapling: Record,
    trunk: Record,
    /// A present leaf can be covered by several living crowns.
    leaf: void,
};

pub const Records = struct {
    entries: std.ArrayList(Record) = .empty,

    pub fn deinit(self: *Records, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }

    pub fn tryClone(self: Records, allocator: std.mem.Allocator) !Records {
        return .{ .entries = try self.entries.clone(allocator) };
    }

    /// Add a validated descriptor whose shape intersects this chunk.
    pub fn tryAdd(self: *Records, allocator: std.mem.Allocator, record: Record) !void {
        if (self.rootAt(record.descriptor.root) != null) return error.DuplicateTreeRoot;
        try self.entries.append(allocator, record);
    }

    pub fn remove(self: *Records, expected: Instance) bool {
        for (self.entries.items, 0..) |record, i| {
            if (!record.instance().eql(expected)) continue;
            _ = self.entries.swapRemove(i);
            return true;
        }
        return false;
    }

    pub fn find(self: *const Records, expected: Instance) ?Record {
        const record = self.rootAt(expected.root) orelse return null;
        return if (record.instance().eql(expected)) record else null;
    }

    /// Look up a root by its exact canonical position using its root chunk.
    pub fn rootAt(self: *const Records, root: shapes.WorldCell) ?Record {
        for (self.entries.items) |record| {
            if (std.mem.eql(u32, &root, &record.descriptor.root)) return record;
        }
        return null;
    }

    /// Use records from the queried cell's chunk and pass the actual block's
    /// living-tree role. Air and ordinary materials, including built wood,
    /// map to null.
    pub fn memberAt(self: *const Records, layout: *const WorldLayout, cell: shapes.WorldCell, actual: ?shapes.Role) ?Member {
        const role = actual orelse return null;
        for (self.entries.items) |record| {
            if (record.descriptor.roleAt(layout.size_in_blocks, cell[0], cell[1], cell[2]) != role) continue;
            return switch (role) {
                .sapling => .{ .sapling = record },
                .trunk => .{ .trunk = record },
                .leaf => .leaf,
            };
        }
        return null;
    }

    /// Evaluate cleanup against the pre-edit chunk record list and actual cell.
    /// Include every outgoing instance intersecting this chunk so only surviving
    /// crowns can keep leaves. An absent or replaced leaf requires no edit.
    pub fn shouldClearLeaf(self: *const Records, layout: *const WorldLayout, cell: shapes.WorldCell, actual: ?shapes.Role, outgoing: []const Instance) bool {
        if (actual != .leaf) return false;
        var had_outgoing_crown = false;
        for (self.entries.items) |record| {
            if (record.descriptor.roleAt(layout.size_in_blocks, cell[0], cell[1], cell[2]) != .leaf) continue;
            for (outgoing) |instance| {
                if (record.instance().eql(instance)) break;
            } else return false;
            had_outgoing_crown = true;
        }
        return had_outgoing_crown;
    }
};

const test_layout = WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } }) catch unreachable;

test "tree ownership partitions exact cells across chunk faces and the X seam" {
    const fixtures = [_]shapes.Descriptor{
        .{ .root = .{ 0, 31, 24 }, .variant = .{ .shape_id = .spreading, .quarter_turns = 1 } },
        .{ .root = .{ 2, 29, 30 }, .variant = .{ .shape_id = .broad, .quarter_turns = 0 } },
        .{ .root = .{ 63, 31, 25 }, .variant = .{ .shape_id = .fork, .quarter_turns = 3 } },
    };
    for (fixtures, [_]usize{ 8, 4, 8 }) |descriptor, expected_chunks| {
        var buffer: [max_intersecting_chunks]ChunkId = undefined;
        const ids = intersectingChunks(descriptor, &test_layout, &buffer);
        try std.testing.expectEqual(expected_chunks, ids.len);
        var seen = std.StaticBitSet(64 * 64 * 64).empty;
        // Traverse all chunks in reverse order, including empty box corners.
        for (0..8) |i| {
            const id: ChunkId = @intCast(7 - i);
            const chunk = test_layout.decodeChunkId(id);
            var intersection = intersect(descriptor, &test_layout, chunk);
            var found = false;
            while (intersection.next()) |hit| {
                const x = @as(u32, @intCast(chunk[0])) * chunk_size + hit.local[0];
                const y = @as(u32, @intCast(chunk[1])) * chunk_size + hit.local[1];
                const z = @as(u32, @intCast(chunk[2])) * chunk_size + hit.local[2];
                try std.testing.expectEqual(hit.role, descriptor.roleAt(test_layout.size_in_blocks, x, y, z));
                const slot = (z * 64 + y) * 64 + x;
                try std.testing.expect(!seen.isSet(slot));
                seen.set(slot);
                found = true;
            }
            try std.testing.expectEqual(found, std.mem.indexOfScalar(ChunkId, ids, id) != null);
        }
        try std.testing.expectEqual(descriptor.variant.geometry().cells.len, seen.count());
    }

    var wrapped = intersect(fixtures[0], &test_layout, .{ -1, 0, 1 });
    var canonical = intersect(fixtures[0], &test_layout, .{ 1, 0, 1 });
    try std.testing.expectEqualDeep(canonical.next().?, wrapped.next().?);
    var clipped = intersect(fixtures[0], &test_layout, .{ 0, -1, 1 });
    try std.testing.expectEqual(null, clipped.next());
    var invalid = fixtures[0];
    invalid.root[2] = 63;
    var no_partial_shape = intersect(invalid, &test_layout, .{ 0, 0, 1 });
    try std.testing.expectEqual(null, no_partial_shape.next());
}

test "tree ownership resolves a remote branch and keeps root support separate" {
    const generated = Record.generated(.{ .root = .{ 0, 31, 28 }, .variant = .{ .shape_id = .broad, .quarter_turns = 0 } });
    const a = std.testing.allocator;
    var remote: Records = .{};
    defer remote.deinit(a);
    try remote.tryAdd(a, generated);

    const branch: shapes.WorldCell = .{ 63, 31, 33 };
    const hit = remote.memberAt(&test_layout, branch, .trunk).?.trunk;
    try std.testing.expect(hit.instance().eql(generated.instance()));
    try std.testing.expectEqual(test_layout.encodeChunkId(0, 0, 0), hit.rootChunk(&test_layout));
    try std.testing.expectEqual(null, remote.memberAt(&test_layout, branch, null));
    try std.testing.expectEqual(null, remote.memberAt(&test_layout, .{ 61, 28, 34 }, .trunk));

    const sapling = Record.planted(.{ .root = .{ 0, 31, 32 }, .variant = .{ .shape_id = .sapling, .quarter_turns = 0 } }, 1);
    var owner: Records = .{};
    defer owner.deinit(a);
    try owner.tryAdd(a, sapling);
    try std.testing.expectEqual(test_layout.encodeChunkId(0, 0, 1), sapling.rootChunk(&test_layout));
    try std.testing.expectEqualDeep(@as(shapes.WorldCell, .{ 0, 31, 31 }), sapling.supportCell().?);
    try std.testing.expectEqualDeep(sapling, owner.rootAt(.{ 0, 31, 32 }).?);
    try std.testing.expectEqualDeep(sapling, owner.memberAt(&test_layout, .{ 0, 31, 32 }, .sapling).?.sapling);
    var support_intersection = intersect(sapling.descriptor, &test_layout, .{ 0, 0, 0 });
    try std.testing.expectEqual(null, support_intersection.next());
}

test "tree ownership distinguishes regenerated references and planted replacements" {
    const a = std.testing.allocator;
    var records: Records = .{};
    defer records.deinit(a);
    const generated = Record.generated(.{ .root = .{ 0, 31, 28 }, .variant = .{ .shape_id = .fork, .quarter_turns = 2 } });
    try records.tryAdd(a, generated);
    try std.testing.expect(Record.generated(generated.descriptor).instance().eql(generated.instance()));
    try std.testing.expectError(error.DuplicateTreeRoot, records.tryAdd(a, Record.planted(generated.descriptor, 1)));
    try std.testing.expect(records.remove(generated.instance()));

    var first = Record.planted(generated.descriptor, 1);
    first.descriptor.variant.shape_id = .sapling;
    try records.tryAdd(a, first);
    try std.testing.expect(!records.remove(generated.instance()));
    try std.testing.expect(records.remove(first.instance()));
    first.descriptor.variant.shape_id = .young;
    try records.tryAdd(a, first);
    try std.testing.expectEqual(.young, records.find(first.instance()).?.descriptor.variant.shape_id);
    try std.testing.expect(records.remove(first.instance()));

    const replacement = Record.planted(first.descriptor, 2);
    try records.tryAdd(a, replacement);
    try std.testing.expectEqual(null, records.find(first.instance()));
    try std.testing.expect(!records.remove(first.instance()));
    try std.testing.expectEqualDeep(replacement, records.find(replacement.instance()).?);
}

test "tree ownership keeps shared occupied leaves until the last crown leaves" {
    const a = std.testing.allocator;
    const variant: shapes.Variant = .{ .shape_id = .compact, .quarter_turns = 0 };
    const west = Record.generated(.{ .root = .{ 61, 16, 29 }, .variant = variant });
    const east = Record.planted(.{ .root = .{ 1, 16, 29 }, .variant = variant }, 1);
    const shared: shapes.WorldCell = .{ 63, 16, 34 };
    const outgoing = [_]Instance{ west.instance(), east.instance() };
    for (outgoing, [_]Instance{ east.instance(), west.instance() }) |first, second| {
        var remote: Records = .{};
        defer remote.deinit(a);
        try remote.tryAdd(a, west);
        try remote.tryAdd(a, east);

        try std.testing.expectEqual(.leaf, std.meta.activeTag(remote.memberAt(&test_layout, shared, .leaf).?));
        try std.testing.expectEqual(null, remote.memberAt(&test_layout, shared, null));
        try std.testing.expectEqual(null, remote.memberAt(&test_layout, shared, .trunk));
        try std.testing.expect(!remote.shouldClearLeaf(&test_layout, shared, .leaf, &.{first}));
        try std.testing.expect(remote.shouldClearLeaf(&test_layout, shared, .leaf, &outgoing));
        try std.testing.expect(!remote.shouldClearLeaf(&test_layout, shared, null, &outgoing));
        try std.testing.expect(!remote.shouldClearLeaf(&test_layout, shared, .trunk, &outgoing));
        try std.testing.expect(remote.shouldClearLeaf(&test_layout, .{ 62, 16, 34 }, .leaf, &.{west.instance()}));
        try std.testing.expect(!remote.shouldClearLeaf(&test_layout, .{ 61, 16, 34 }, .leaf, &outgoing));

        try std.testing.expect(remote.remove(first));
        try std.testing.expect(!remote.shouldClearLeaf(&test_layout, shared, .leaf, &.{first}));
        try std.testing.expect(remote.shouldClearLeaf(&test_layout, shared, .leaf, &.{second}));
    }
}
