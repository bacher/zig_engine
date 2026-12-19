//! Local food supply geometry. Distances use half-metres so object centres and
//! the faces of occupied volumes share one exact coordinate system.
const std = @import("std");
const zones = @import("extraction_zone.zig");
const storage = @import("warehouse_layout.zig");

pub const Cell = storage.Cell;
pub const radius = 60;

pub const Shape = struct {
    /// X starts at a canonical coordinate and continues unwrapped through the
    /// seam. Intervals are closed on all axes.
    min: [3]i64,
    max: [3]i64,

    pub fn point(cell: Cell) Shape {
        var center: [3]i64 = undefined;
        for (cell, 0..) |coordinate, axis| center[axis] = 2 * @as(i64, coordinate) + 1;
        return .{ .min = center, .max = center };
    }

    pub fn quarry(bounds: zones.Bounds) Shape {
        var result: Shape = undefined;
        for (bounds.min, bounds.size, 0..) |minimum, size, axis| {
            result.min[axis] = 2 * @as(i64, minimum);
            result.max[axis] = 2 * (@as(i64, minimum) + size);
        }
        return result;
    }

    pub fn warehouse(world_size: Cell, geometry: storage.Geometry) Shape {
        const minimum = geometry.worldCell(world_size, .{ geometry.bounds.xmin, geometry.bounds.ymin, 0 }).?;
        return quarry(.{ .min = minimum, .size = .{ geometry.bounds.width(), geometry.bounds.height(), storage.levels } });
    }

    /// Closest Chebyshev gap in half-metres, with the shortest wrapped X gap.
    pub fn distance(self: Shape, world_width: u32, other: Shape) u64 {
        const period = 2 * @as(i64, world_width);
        const direct = intervalGap(self.min[0], self.max[0], other.min[0], other.max[0]);
        const across_west = intervalGap(self.min[0], self.max[0], other.min[0] - period, other.max[0] - period);
        const across_east = intervalGap(self.min[0], self.max[0], other.min[0] + period, other.max[0] + period);
        const x = @min(direct, across_west, across_east);
        const y = intervalGap(self.min[1], self.max[1], other.min[1], other.max[1]);
        const z = intervalGap(self.min[2], self.max[2], other.min[2], other.max[2]);
        return @intCast(@max(x, y, z));
    }

    pub fn covers(self: Shape, world_width: u32, other: Shape) bool {
        return self.distance(world_width, other) <= 2 * radius;
    }

    /// Expanded continuous shape, clipped across the finite axes and wrapped on X.
    pub fn expanded(self: Shape, world_size: Cell, metres: u32) Shape {
        const padding = 2 * @as(i64, metres);
        var result: Shape = undefined;
        for (world_size, 0..) |size, axis| {
            const limit = 2 * @as(i64, size);
            const lower = self.min[axis] - padding;
            const upper = self.max[axis] + padding;
            if (axis == 0) {
                const width = @min(limit, upper - lower);
                result.min[axis] = if (width == limit) 0 else @mod(lower, limit);
                result.max[axis] = result.min[axis] + width;
            } else {
                result.min[axis] = @max(0, lower);
                result.max[axis] = @min(limit, upper);
            }
        }
        return result;
    }

    pub fn chunks(self: Shape, world_size: Cell) zones.ChunkIterator {
        var bounds: zones.Bounds = undefined;
        for (world_size, 0..) |limit, axis| {
            bounds.min[axis] = @intCast(@min(limit - 1, @divFloor(self.min[axis], 2)));
            const last = @divFloor(self.max[axis], 2);
            bounds.size[axis] = @intCast(if (axis == 0)
                @min(limit, last - bounds.min[axis] + 1)
            else
                @min(limit - 1, last) - bounds.min[axis] + 1);
        }
        return bounds.chunks(world_size);
    }

    pub fn nearbyChunks(self: Shape, world_size: Cell) zones.ChunkIterator {
        return self.expanded(world_size, radius).chunks(world_size);
    }
};

fn intervalGap(a_start: i64, a_end: i64, b_start: i64, b_end: i64) i64 {
    return @max(0, a_start - b_end, b_start - a_end);
}

test "food coverage includes seam corners at sixty metres and clips finite axes" {
    const size: Cell = .{ 256, 160, 128 };
    const point = Shape.point(.{ 244, 60, 60 });
    const corner = Shape.point(.{ 48, 120, 120 });
    try std.testing.expectEqual(120, point.distance(size[0], corner));
    try std.testing.expect(point.covers(size[0], corner));
    try std.testing.expect(!point.covers(size[0], .point(.{ 48, 120, 121 })));
    const clipped = Shape.point(.{ 7, 0, 127 }).expanded(size, radius);
    try std.testing.expectEqual([3]i64{ 407, 0, 135 }, clipped.min);
    try std.testing.expectEqual([3]i64{ 647, 121, 256 }, clipped.max);
    var chunks = Shape.point(.{ 0, 0, 0 }).nearbyChunks(.{ 64, 64, 64 });
    var count: usize = 0;
    while (chunks.next()) |_| count += 1;
    try std.testing.expectEqual(8, count);
}

test "food coverage follows the full quarry box and warehouse body" {
    const size: Cell = .{ 256, 160, 128 };
    const quarry = Shape.quarry(.{ .min = .{ 249, 31, 20 }, .size = .{ 20, 8, 4 } });
    try std.testing.expectEqual(0, quarry.distance(size[0], .point(.{ 9, 32, 21 })));
    try std.testing.expectEqual(121, quarry.distance(size[0], .point(.{ 73, 32, 21 })));
    const geometry = try storage.Geometry.fromMinimum(size, .{ 254, 65, 21 }, .{ 5, 4 });
    const warehouse = Shape.warehouse(size, geometry);
    try std.testing.expectEqual(119, warehouse.distance(size[0], .point(.{ 62, 65, 26 })));
    try std.testing.expectEqual(121, warehouse.distance(size[0], .point(.{ 63, 65, 26 })));
    try std.testing.expectEqual(121, warehouse.distance(size[0], .point(.{ 0, 65, 87 })));
}
