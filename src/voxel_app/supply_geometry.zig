//! Shared whole-site supply range and terrain-independent courier geometry.
const std = @import("std");
const zones = @import("extraction_zone_state.zig");
const layout = @import("warehouse_layout.zig");
pub const Cell = layout.Cell;

/// Twice storage-space metres, preserving all geometric half-cell centers.
/// Cell c occupies [c, c+1]; its center is c+0.5. X is canonical modulo 2W.
pub const Center = [3]i64;

pub fn cellCenter(cell: Cell) Center {
    return .{ 2 * @as(i64, cell[0]) + 1, 2 * @as(i64, cell[1]) + 1, 2 * @as(i64, cell[2]) + 1 };
}

/// The registered w*h*6 envelope, excluding the halo, irrespective of cargo,
/// active columns or the hashed filling center. Z is base Z + 3 metres.
pub fn warehouseCenter(world_width: u32, geometry: layout.Geometry) Center {
    return .{
        @mod(2 * @as(i64, geometry.origin[0]) + 2 * @as(i64, geometry.bounds.xmin) + geometry.bounds.width(), 2 * @as(i64, world_width)),
        2 * @as(i64, geometry.origin[1]) + 2 * @as(i64, geometry.bounds.ymin) + geometry.bounds.height(),
        2 * @as(i64, geometry.origin[2]) + layout.levels,
    };
}

/// Equal half-world alternatives choose positive X, as in warehouse geometry.
fn wrappedDelta(from: i64, to: i64, period: i64) i64 {
    const positive = @mod(to - from, period);
    return if (positive > @divFloor(period, 2)) positive - period else positive;
}

/// Quarter square metres. u32 cells widened before subtraction/multiplication
/// bound this sum below 2^68, including worlds near the coordinate limit.
pub fn distanceSquared(world_width: u32, from: Center, to: Center) u128 {
    const dx: u128 = @abs(wrappedDelta(from[0], to[0], 2 * @as(i64, world_width)));
    const dy: u128 = @abs(to[1] - from[1]);
    const dz: u128 = @abs(to[2] - from[2]);
    return dx * dx + dy * dy + dz * dz;
}

pub const Range = struct {
    world_width: u32,
    center: Center,
    /// Squared original full diagonal = squared twice-radius.
    radius_squared: u128,
    /// Rounded outward, in half-metres; only for conservative chunk discovery.
    search_radius: i64,

    pub fn init(world_width: u32, bounds: zones.Bounds) Range {
        var center: Center = undefined;
        var radius_squared: u128 = 0;
        for (bounds.min, bounds.size, 0..) |minimum, length, axis| {
            center[axis] = 2 * @as(i64, minimum) + length;
            radius_squared += @as(u128, length) * length;
        }
        center[0] = @mod(center[0], 2 * @as(i64, world_width));
        const root = std.math.sqrt(radius_squared);
        const ceil_root = root + @intFromBool(@as(u128, root) * root != radius_squared);
        return .{ .world_width = world_width, .center = center, .radius_squared = radius_squared, .search_radius = @as(i64, @intCast(ceil_root)) + 200 };
    }

    pub fn contains(self: Range, center: Center) bool {
        // sqrt(D) <= sqrt(R) + 200, exactly, without a floating-point boundary.
        const d = distanceSquared(self.world_width, self.center, center);
        const excess = d -| (self.radius_squared + 200 * 200);
        // R is below 2^66; an overflowing left side is certainly too distant.
        const left = std.math.mul(u128, excess, excess) catch return false;
        return left <= 400 * 400 * self.radius_squared;
    }

    pub fn chunks(self: Range, world_size: Cell) @import("extraction_zone.zig").ChunkIterator {
        // Query the existing envelope index around the center sphere. A center
        // lies in its warehouse's body, so its canonical center chunk owns the
        // one reference we retain, even if its envelope spans eight chunks.
        var minimum: Cell = undefined;
        var size: Cell = undefined;
        for (world_size, 0..) |limit, axis| {
            const low = @divFloor(self.center[axis] - self.search_radius, 2);
            const high = @divFloor(self.center[axis] + self.search_radius, 2);
            if (axis == 0) {
                size[0] = @intCast(@min(high - low + 1, limit));
                minimum[0] = if (size[0] == limit) 0 else @intCast(@mod(low, limit));
            } else {
                minimum[axis] = @intCast(@max(low, 0));
                size[axis] = @intCast(@min(high, @as(i64, limit) - 1) - minimum[axis] + 1);
            }
        }
        return (zones.Bounds{ .min = minimum, .size = size }).chunks(world_size);
    }
};

/// Exact original-box membership shared by admission and recovery. Current
/// demand, lifecycle and competing warehouses do not change this geometry.
pub fn inSupplyRange(world_size: Cell, bounds: zones.Bounds, geometry: layout.Geometry) bool {
    return Range.init(world_size[0], bounds).contains(warehouseCenter(world_size[0], geometry));
}

pub const Haul = struct {
    milliseconds: u64,
    food: u64,
};

/// Direct cell-center displacement; no terrain reads, material multiplier or
/// finite-food payment. Coordinates are canonical storage cells, Z upwards.
pub fn haul(world_size: Cell, source: Cell, endpoint: Cell) error{InvalidCell}!Haul {
    for (world_size, source, endpoint) |limit, from, to| if (limit == 0 or from >= limit or to >= limit) return error.InvalidCell;
    const dx: u64 = @abs(wrappedDelta(source[0], endpoint[0], world_size[0]));
    const dy: u64 = @abs(@as(i64, endpoint[1]) - source[1]);
    const dz = @as(i64, endpoint[2]) - source[2];
    const vertical: u64 = @abs(dz);
    // Widening u32 differences to u64 also bounds both products below 2^44.
    return .{
        .milliseconds = (dx + dy + 2 * vertical) * 500,
        .food = (dx + dy + vertical * @as(u64, if (dz > 0) 5 else 2)) * 10,
    };
}

pub const Endpoint = struct { cell: Cell, haul: Haul };

fn cellLess(a: Cell, b: Cell) bool {
    return std.mem.order(u32, &a, &b) == .lt;
}

/// Registered geometry has a valid full halo. Equal-time endpoints use canonical
/// (X,Y,Z) lexicographic order, independent of candidate enumeration or stock.
fn bestSide(world_size: Cell, target: Cell, geometry: layout.Geometry, pickup: bool) error{InvalidCell}!Endpoint {
    const candidates = geometry.courierCandidates();
    var best: ?Endpoint = null;
    for (candidates.cells[0..candidates.count]) |offset| {
        const cell = geometry.worldCell(world_size, offset) orelse return error.InvalidCell;
        const cost = if (pickup) try haul(world_size, cell, target) else try haul(world_size, target, cell);
        if (best == null or cost.milliseconds < best.?.haul.milliseconds or
            (cost.milliseconds == best.?.haul.milliseconds and cellLess(cell, best.?.cell))) best = .{ .cell = cell, .haul = cost };
    }
    return best orelse error.InvalidCell;
}

/// Delivery towards a warehouse, with signed vertical food cost.
pub fn bestEndpoint(world_size: Cell, source: Cell, geometry: layout.Geometry) error{InvalidCell}!Endpoint {
    return bestSide(world_size, source, geometry, false);
}

/// Delivery from a warehouse to a construction cell. Time is symmetric; food
/// uses the actual pickup-to-target direction, including upward/downward travel.
pub fn bestPickup(world_size: Cell, target: Cell, geometry: layout.Geometry) error{InvalidCell}!Endpoint {
    return bestSide(world_size, target, geometry, true);
}

test "construction job pickup uses actual warehouse-to-target signed food across wrapped X" {
    const world_size: Cell = .{ 128, 128, 128 };
    const warehouse = try layout.Geometry.fromMinimum(world_size, .{ 126, 20, 40 }, .{ 2, 1 });
    for ([_]Cell{ .{ 2, 20, 45 }, .{ 2, 20, 35 } }) |target| {
        const pickup = try bestPickup(world_size, target, warehouse);
        const reverse = try bestEndpoint(world_size, target, warehouse);
        try std.testing.expectEqualDeep(Cell{ 0, 20, 40 }, pickup.cell);
        try std.testing.expectEqualDeep(pickup.cell, reverse.cell);
        try std.testing.expectEqual(@as(u64, 6000), pickup.haul.milliseconds);
        try std.testing.expectEqual(@as(u64, if (target[2] > 40) 270 else 120), pickup.haul.food);
        try std.testing.expect(pickup.haul.food != reverse.haul.food);
    }
}
