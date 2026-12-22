//! Shared whole-site supply range and terrain-independent courier geometry.
const std = @import("std");
const zones = @import("extraction_zone_state.zig");
const layout = @import("warehouse_layout.zig");
const chunk_size = @import("engine").chunk_utils.CHUNK_SIZE;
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

pub const bucket_shift = 7;

pub fn spatialBucket(cell: Cell) Cell {
    return spatialBucketAtShift(cell, bucket_shift);
}

pub fn spatialBucketAtShift(cell: Cell, shift: u5) Cell {
    var result: Cell = undefined;
    for (cell, &result) |coordinate, *id| id.* = coordinate >> shift;
    return result;
}

pub const BucketRange = struct {
    first: Cell,
    counts: Cell,
    x_limit: u32,

    pub fn init(world: Cell, center: Center, radius: i64) BucketRange {
        return initAtShift(world, center, radius, bucket_shift);
    }

    pub fn initAtShift(world: Cell, center: Center, radius: i64, shift: u5) BucketRange {
        const bucket_width = @as(i64, 1) << shift;
        var result: BucketRange = undefined;
        result.x_limit = ((world[0] - 1) >> shift) + 1;
        for (center, world, 0..) |coordinate, limit, axis| {
            const low = @divFloor(coordinate - radius, 2);
            const high = @divFloor(coordinate + radius, 2);
            if (axis == 0) {
                const first = @divFloor(@mod(low, limit), bucket_width);
                const last = @divFloor(@mod(high, limit), bucket_width);
                result.first[axis] = @intCast(first);
                result.counts[axis] = if (high - low + 1 >= limit)
                    result.x_limit
                else if (@divFloor(low, limit) == @divFloor(high, limit))
                    @intCast(last - first + 1)
                else
                    @intCast(@min(result.x_limit, result.x_limit + last - first + 1));
            } else {
                const first = @divFloor(@max(0, low), bucket_width);
                const last = @divFloor(@min(limit - 1, high), bucket_width);
                result.first[axis] = @intCast(first);
                result.counts[axis] = @intCast(last - first + 1);
            }
        }
        return result;
    }

    pub fn len(self: BucketRange) usize {
        return @as(usize, self.counts[0]) * self.counts[1] * self.counts[2];
    }

    pub fn at(self: BucketRange, ordinal: usize) Cell {
        const row = ordinal / self.counts[0];
        return .{
            @intCast((self.first[0] + ordinal % self.counts[0]) % self.x_limit),
            self.first[1] + @as(u32, @intCast(row % self.counts[1])),
            self.first[2] + @as(u32, @intCast(row / self.counts[1])),
        };
    }

    pub fn position(self: BucketRange, key: Cell) ?usize {
        const x = (self.x_limit + key[0] - self.first[0]) % self.x_limit;
        if (x >= self.counts[0] or key[1] < self.first[1] or key[2] < self.first[2]) return null;
        const y = key[1] - self.first[1];
        const z = key[2] - self.first[2];
        if (y >= self.counts[1] or z >= self.counts[2]) return null;
        return x + @as(usize, self.counts[0]) * (y + @as(usize, self.counts[1]) * z);
    }
};

/// Equal half-world alternatives choose positive X, as in warehouse geometry.
fn wrappedDelta(from: i64, to: i64, period: i64) i64 {
    const positive = @mod(to - from, period);
    return if (positive > @divFloor(period, 2)) positive - period else positive;
}

/// Terrain-independent straight flight between storage-cell centers. X takes
/// the shortest periodic displacement; an exact half-world tie goes positive.
/// The lifted endpoint may lie outside canonical X, so drawing/interpolation
/// uses the same short segment on either side of the seam. As with WorldLayout,
/// X spans at least two whole chunks.
pub const Flight = struct {
    start: Center,
    displacement: Center,
    world_width: u32,

    pub fn init(world_size: Cell, from: Cell, to: Cell) error{InvalidCell}!Flight {
        if (world_size[0] < 2 * chunk_size or world_size[0] % chunk_size != 0) return error.InvalidCell;
        for (world_size, from, to) |limit, source, destination| if (limit == 0 or source >= limit or destination >= limit) return error.InvalidCell;
        const start = cellCenter(from);
        const end = cellCenter(to);
        return .{
            .start = start,
            .displacement = .{ wrappedDelta(start[0], end[0], 2 * @as(i64, world_size[0])), end[1] - start[1], end[2] - start[2] },
            .world_width = world_size[0],
        };
    }

    /// Storage metres, retaining lifted X. This also handles coincident cells
    /// without a normalization or division by the flight's length.
    pub fn pointAt(self: Flight, fraction: f64) [3]f64 {
        const t = std.math.clamp(fraction, 0, 1);
        var point: [3]f64 = undefined;
        for (self.start, self.displacement, 0..) |start, delta, axis| point[axis] = (@as(f64, @floatFromInt(start)) + t * @as(f64, @floatFromInt(delta))) * 0.5;
        return point;
    }

    pub fn chunks(self: Flight) FlightChunks {
        var result: FlightChunks = .{ .x_period = self.world_width / chunk_size };
        for (self.start, self.displacement, 0..) |start, delta, axis| {
            const current = @divFloor(start, 2 * chunk_size);
            result.current[axis] = current;
            result.end[axis] = @divFloor(start + delta, 2 * chunk_size);
            result.step[axis] = std.math.sign(delta);
            result.distance[axis] = @abs(delta);
            result.crossing[axis] = @intCast(if (delta > 0) (current + 1) * (2 * chunk_size) - start else start - current * (2 * chunk_size));
        }
        return result;
    }
};

/// Exact grid traversal, including both endpoint chunks. Simultaneous crossings
/// advance all tied axes together: corner-only contacts add no elbow chunks.
/// A shortest flight cannot revisit a canonical chunk. Work and storage are
/// bounded by 1 + the sum of crossed chunk planes, with no distance cutoff.
pub const FlightChunks = struct {
    current: [3]i64 = undefined,
    end: [3]i64 = undefined,
    step: [3]i64 = undefined,
    distance: [3]u64 = undefined,
    crossing: [3]u64 = undefined,
    x_period: u32,
    done: bool = false,

    pub fn next(self: *FlightChunks) ?Cell {
        if (self.done) return null;
        const result: Cell = .{ @intCast(@mod(self.current[0], self.x_period)), @intCast(self.current[1]), @intCast(self.current[2]) };
        var first: ?usize = null;
        for (0..3) |axis| {
            if (self.current[axis] == self.end[axis]) continue;
            if (first == null or @as(u128, self.crossing[axis]) * self.distance[first.?] < @as(u128, self.crossing[first.?]) * self.distance[axis]) first = axis;
        }
        if (first) |axis| {
            const numerator = self.crossing[axis];
            const denominator = self.distance[axis];
            for (0..3) |candidate| {
                if (self.current[candidate] == self.end[candidate] or @as(u128, self.crossing[candidate]) * denominator != @as(u128, numerator) * self.distance[candidate]) continue;
                self.current[candidate] += self.step[candidate];
                self.crossing[candidate] += 2 * chunk_size;
            }
        } else self.done = true;
        return result;
    }
};

/// Quarter square metres. u32 cells widened before subtraction/multiplication
/// bound this sum below 2^68, including worlds near the coordinate limit.
pub fn distanceSquared(world_width: u32, from: Center, to: Center) u128 {
    const dx: u128 = @abs(wrappedDelta(from[0], to[0], 2 * @as(i64, world_width)));
    const dy: u128 = @abs(to[1] - from[1]);
    const dz: u128 = @abs(to[2] - from[2]);
    return dx * dx + dy * dy + dz * dz;
}

pub const warehouse_reach_metres = 100;
pub const Range = BoxRange(warehouse_reach_metres);

/// Center reach plus the radius of a sphere around the original box.
pub fn BoxRange(comptime reach_metres: u16) type {
    const reach = 2 * @as(i64, reach_metres);
    return struct {
        const Self = @This();

        world_width: u32,
        center: Center,
        /// Squared original full diagonal = squared twice-radius.
        radius_squared: u128,
        /// Rounded outward in half-metres for conservative chunk discovery.
        search_radius: i64,

        pub fn init(world_width: u32, bounds: zones.Bounds) Self {
            var center: Center = undefined;
            var radius_squared: u128 = 0;
            for (bounds.min, bounds.size, 0..) |minimum, length, axis| {
                center[axis] = 2 * @as(i64, minimum) + length;
                radius_squared += @as(u128, length) * length;
            }
            return centered(world_width, center, radius_squared);
        }

        pub fn centered(world_width: u32, center: Center, radius_squared: u128) Self {
            const root = std.math.sqrt(radius_squared);
            const ceil_root = root + @intFromBool(@as(u128, root) * root != radius_squared);
            const canonical: Center = .{ @mod(center[0], 2 * @as(i64, world_width)), center[1], center[2] };
            return .{ .world_width = world_width, .center = canonical, .radius_squared = radius_squared, .search_radius = @as(i64, @intCast(ceil_root)) + reach };
        }

        pub fn contains(self: Self, center: Center) bool {
            // sqrt(D) <= sqrt(R) + reach, exactly in half-metres.
            const d = distanceSquared(self.world_width, self.center, center);
            const excess = d -| (self.radius_squared + reach * reach);
            // R is below 2^66, so an overflowing left side is too distant.
            const left = std.math.mul(u128, excess, excess) catch return false;
            return left <= 4 * reach * reach * self.radius_squared;
        }

        pub fn chunks(self: Self, world_size: Cell) @import("extraction_zone.zig").ChunkIterator {
            // A warehouse center lies inside its body, so its center chunk
            // owns the retained reference even if the envelope spans chunks.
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
}

/// Exact original-box membership shared by admission and recovery. Current
/// demand, lifecycle and competing warehouses do not change this geometry.
pub fn inSupplyRange(world_size: Cell, bounds: zones.Bounds, geometry: layout.Geometry) bool {
    return Range.init(world_size[0], bounds).contains(warehouseCenter(world_size[0], geometry));
}

pub const Haul = struct {
    milliseconds: u64,
    food: u64,
};

/// Travel duration and directional food tariff from canonical storage cells.
/// Only travel is priced here. Mining and installation have separate fees.
pub fn haul(world_size: Cell, source: Cell, endpoint: Cell) error{InvalidCell}!Haul {
    for (world_size, source, endpoint) |limit, from, to| if (limit == 0 or from >= limit or to >= limit) return error.InvalidCell;
    const dx: u64 = @abs(wrappedDelta(source[0], endpoint[0], world_size[0]));
    const dy: u64 = @abs(@as(i64, endpoint[1]) - source[1]);
    const dz = @as(i64, endpoint[2]) - source[2];
    const vertical: u64 = @abs(dz);
    // Widening u32 differences to u64 also bounds both products below 2^44.
    return .{
        .milliseconds = (dx + dy + 2 * vertical) * 500,
        .food = 2 * (dx + dy) + vertical * @as(u64, if (dz > 0) 10 else 4),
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

pub const warehouse_range_metres: u64 = 5000;

/// Warehouse redistribution has a fixed center-to-center range; the original
/// body diagonal allowance used for quarry/construction supply does not apply.
pub fn inWarehouseRange(world_size: Cell, source: layout.Geometry, destination: layout.Geometry) bool {
    return distanceSquared(world_size[0], warehouseCenter(world_size[0], source), warehouseCenter(world_size[0], destination)) <=
        4 * warehouse_range_metres * warehouse_range_metres;
}

pub const WarehousePair = struct { pickup: Cell, dropoff: Cell, haul: Haul };

pub const basket_range = 100;

pub fn basketInRange(world_width: u32, basket: Center, destination: Center) bool {
    return distanceSquared(world_width, basket, destination) <= 4 * basket_range * basket_range;
}

pub fn basketRoute(world_size: Cell, basket: Cell, destination: layout.Geometry) ?WarehousePair {
    if (!basketInRange(world_size[0], cellCenter(basket), warehouseCenter(world_size[0], destination))) return null;
    const handover = bestEndpoint(world_size, basket, destination) catch return null;
    return .{ .pickup = basket, .dropoff = handover.cell, .haul = handover.haul };
}

/// Both base-level side halos participate in the minimum. Equal-time pairs use
/// canonical (pickup X,Y,Z, dropoff X,Y,Z), including a shared zero-length cell.
pub fn bestWarehousePair(world_size: Cell, source: layout.Geometry, destination: layout.Geometry) error{InvalidCell}!WarehousePair {
    const pickups = source.courierCandidates();
    const dropoffs = destination.courierCandidates();
    var dropoff_cells: [20]Cell = undefined;
    for (dropoffs.cells[0..dropoffs.count], 0..) |offset, index| dropoff_cells[index] = destination.worldCell(world_size, offset) orelse return error.InvalidCell;
    var best_pickup: Cell = undefined;
    var best_dropoff: Cell = undefined;
    var best_distance: u64 = std.math.maxInt(u64);
    for (pickups.cells[0..pickups.count]) |offset| {
        const pickup = source.worldCell(world_size, offset) orelse return error.InvalidCell;
        for (dropoff_cells[0..dropoffs.count]) |dropoff| {
            // All source candidates share one Z and all destination candidates
            // share another. Compare only varying horizontal travel, computing
            // world cells once and the full directional tariff for the winner.
            const dx: u64 = @abs(wrappedDelta(pickup[0], dropoff[0], world_size[0]));
            const dy: u64 = @abs(@as(i64, dropoff[1]) - pickup[1]);
            const distance = dx + dy;
            if (distance < best_distance or (distance == best_distance and
                (cellLess(pickup, best_pickup) or (std.meta.eql(pickup, best_pickup) and cellLess(dropoff, best_dropoff)))))
            {
                best_pickup = pickup;
                best_dropoff = dropoff;
                best_distance = distance;
            }
        }
    }
    if (best_distance == std.math.maxInt(u64)) return error.InvalidCell;
    return .{ .pickup = best_pickup, .dropoff = best_dropoff, .haul = try haul(world_size, best_pickup, best_dropoff) };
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
        try std.testing.expectEqual(@as(u64, if (target[2] > 40) 54 else 24), pickup.haul.food);
        try std.testing.expect(pickup.haul.food != reverse.haul.food);
    }
}

test "warehouse haul geometry uses inclusive 5000 metre wrapped center range" {
    const world_size: Cell = .{ 16384, 128, 128 };
    const source = try layout.Geometry.fromMinimum(world_size, .{ 16300, 20, 20 }, .{ 1, 1 });
    const boundary = try layout.Geometry.fromMinimum(world_size, .{ 4916, 20, 20 }, .{ 1, 1 });
    const outside = try layout.Geometry.fromMinimum(world_size, .{ 4917, 20, 20 }, .{ 1, 1 });
    try std.testing.expect(inWarehouseRange(world_size, source, boundary));
    try std.testing.expect(!inWarehouseRange(world_size, source, outside));
    const vertical_outside = try layout.Geometry.fromMinimum(world_size, .{ 4916, 20, 21 }, .{ 1, 1 });
    try std.testing.expect(!inWarehouseRange(world_size, source, vertical_outside));
}

test "warehouse haul geometry globally minimizes side pair and canonical wrapped tuple" {
    const world_size: Cell = .{ 128, 128, 128 };
    const source = try layout.Geometry.fromMinimum(world_size, .{ 126, 20, 40 }, .{ 2, 3 });
    const destination = try layout.Geometry.fromMinimum(world_size, .{ 3, 20, 45 }, .{ 2, 3 });
    const pair = try bestWarehousePair(world_size, source, destination);
    try std.testing.expectEqualDeep(Cell{ 0, 20, 40 }, pair.pickup);
    try std.testing.expectEqualDeep(Cell{ 2, 20, 45 }, pair.dropoff);
    try std.testing.expectEqual(@as(u64, 6000), pair.haul.milliseconds);
    try std.testing.expectEqual(@as(u64, 54), pair.haul.food);
    const reverse = try bestWarehousePair(world_size, destination, source);
    try std.testing.expectEqualDeep(pair.pickup, reverse.dropoff);
    try std.testing.expectEqualDeep(pair.dropoff, reverse.pickup);
    try std.testing.expectEqual(@as(u64, 24), reverse.haul.food);
}

fn expectFlightChunks(world_size: Cell, from: Cell, to: Cell, expected: []const Cell) !void {
    var chunks = (try Flight.init(world_size, from, to)).chunks();
    for (expected) |coords| try std.testing.expectEqual(coords, chunks.next().?);
    try std.testing.expectEqual(null, chunks.next());
    try std.testing.expectEqual(null, chunks.next());
}

test "cargo transit flight cell centers include zero short seam and positive half-world ties" {
    const size: Cell = .{ 128, 128, 128 };
    try expectFlightChunks(size, .{ 31, 15, 8 }, .{ 31, 15, 8 }, &.{.{ 0, 0, 0 }});
    const zero = try Flight.init(size, .{ 31, 15, 8 }, .{ 31, 15, 8 });
    for ([_]f64{ -1, 0, 0.5, 1, 2 }) |fraction| try std.testing.expectEqual([3]f64{ 31.5, 15.5, 8.5 }, zero.pointAt(fraction));
    try expectFlightChunks(size, .{ 30, 15, 8 }, .{ 31, 15, 8 }, &.{.{ 0, 0, 0 }});
    try expectFlightChunks(size, .{ 31, 15, 8 }, .{ 32, 15, 8 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } });
    try expectFlightChunks(size, .{ 32, 15, 8 }, .{ 31, 15, 8 }, &.{ .{ 1, 0, 0 }, .{ 0, 0, 0 } });
    try expectFlightChunks(size, .{ 127, 15, 8 }, .{ 0, 15, 8 }, &.{ .{ 3, 0, 0 }, .{ 0, 0, 0 } });
    try expectFlightChunks(size, .{ 0, 15, 8 }, .{ 127, 15, 8 }, &.{ .{ 0, 0, 0 }, .{ 3, 0, 0 } });
    const seam = try Flight.init(size, .{ 127, 15, 8 }, .{ 0, 15, 8 });
    try std.testing.expectEqual([3]f64{ 127.5, 15.5, 8.5 }, seam.pointAt(0));
    try std.testing.expectEqual([3]f64{ 128, 15.5, 8.5 }, seam.pointAt(0.5));
    try std.testing.expectEqual([3]f64{ 128.5, 15.5, 8.5 }, seam.pointAt(1));
    try expectFlightChunks(size, .{ 0, 15, 8 }, .{ 64, 15, 8 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 } });
    try expectFlightChunks(size, .{ 64, 15, 8 }, .{ 0, 15, 8 }, &.{ .{ 2, 0, 0 }, .{ 3, 0, 0 }, .{ 0, 0, 0 } });
    try expectFlightChunks(.{ 64, 64, 64 }, .{ 0, 0, 0 }, .{ 32, 0, 0 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } });
    try expectFlightChunks(.{ 64, 64, 64 }, .{ 32, 0, 0 }, .{ 0, 0, 0 }, &.{ .{ 1, 0, 0 }, .{ 0, 0, 0 } });
    try std.testing.expectError(error.InvalidCell, Flight.init(size, .{ 128, 0, 0 }, .{ 0, 0, 0 }));
    try std.testing.expectError(error.InvalidCell, Flight.init(.{ 128, 0, 128 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }));
    for ([_]u32{ 0, 1, 31, 32, 33, 63, 65, 127, 129 }) |width| try std.testing.expectError(error.InvalidCell, Flight.init(.{ width, 64, 64 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }));
}

test "cargo transit flight simultaneous diagonal crossings omit corner-only elbow chunks" {
    try expectFlightChunks(.{ 256, 256, 256 }, .{ 15, 15, 15 }, .{ 112, 112, 112 }, &.{ .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 2, 2, 2 }, .{ 3, 3, 3 } });
    try expectFlightChunks(.{ 256, 256, 256 }, .{ 15, 112, 15 }, .{ 112, 15, 112 }, &.{ .{ 0, 3, 0 }, .{ 1, 2, 1 }, .{ 2, 1, 2 }, .{ 3, 0, 3 } });
    try expectFlightChunks(.{ 128, 128, 128 }, .{ 112, 16, 16 }, .{ 15, 47, 47 }, &.{ .{ 3, 0, 0 }, .{ 0, 1, 1 } });
    // Near the largest valid layout, keep exact cell centers and the short seam.
    try expectFlightChunks(.{ 1 << 31, 64, 64 }, .{ (1 << 31) - 1, 31, 31 }, .{ 0, 32, 32 }, &.{ .{ (1 << 26) - 1, 0, 0 }, .{ 0, 1, 1 } });
}

const FlightFraction = struct {
    numerator: i64,
    denominator: i64,

    fn less(lhs: FlightFraction, rhs: FlightFraction) bool {
        return @as(i128, lhs.numerator) * rhs.denominator < @as(i128, rhs.numerator) * lhs.denominator;
    }
};

/// Independent slab intersection oracle. Strict interval length excludes a
/// chunk that only touches the segment at a crossing shared by several axes.
fn flightIntersectsChunk(route: Flight, coords: Cell, x_lift: i64) bool {
    var lower: FlightFraction = .{ .numerator = 0, .denominator = 1 };
    var upper: FlightFraction = .{ .numerator = 1, .denominator = 1 };
    for (coords, route.start, route.displacement, 0..) |coordinate, start, delta, axis| {
        const minimum = 2 * chunk_size * @as(i64, coordinate) + if (axis == 0) x_lift else @as(i64, 0);
        const maximum = minimum + 2 * chunk_size;
        if (delta == 0) {
            if (start < minimum or start >= maximum) return false;
            continue;
        }
        const entry: FlightFraction = .{ .numerator = if (delta > 0) minimum - start else start - maximum, .denominator = @intCast(@abs(delta)) };
        const exit: FlightFraction = .{ .numerator = if (delta > 0) maximum - start else start - minimum, .denominator = @intCast(@abs(delta)) };
        if (lower.less(entry)) lower = entry;
        if (exit.less(upper)) upper = exit;
    }
    return lower.less(upper);
}

test "cargo transit exact traversal agrees with independent chunk slab intersections" {
    var random = std.Random.DefaultPrng.init(0xcab601);
    for (0..256) |_| {
        var from: Cell = undefined;
        var to: Cell = undefined;
        for (&from, &to) |*source, *target| {
            source.* = random.random().uintLessThan(u32, 128);
            target.* = random.random().uintLessThan(u32, 128);
        }
        const route = try Flight.init(.{ 128, 128, 128 }, from, to);
        var chunks = route.chunks();
        var seen: [64]bool = @splat(false);
        while (chunks.next()) |coords| {
            const id = coords[0] + 4 * coords[1] + 16 * coords[2];
            try std.testing.expect(!seen[id]);
            seen[id] = true;
        }
        for (0..64) |id| {
            const coords: Cell = .{ @intCast(id % 4), @intCast((id / 4) % 4), @intCast(id / 16) };
            const expected = flightIntersectsChunk(route, coords, -256) or flightIntersectsChunk(route, coords, 0) or flightIntersectsChunk(route, coords, 256);
            try std.testing.expectEqual(expected, seen[id]);
        }
    }
}

test "cargo transit full world diagonal retains every middle chunk without a distance cutoff" {
    const world = try @import("engine").WorldLayout.init(@import("consts.zig").WORLD_SETTINGS);
    const from: Cell = .{ 0, 0, 0 };
    const to: Cell = .{ world.size_in_blocks[0] / 2, world.size_in_blocks[1] - 1, world.size_in_blocks[2] - 1 };
    var chunks = (try Flight.init(world.size_in_blocks, from, to)).chunks();
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(std.testing.allocator);
    while (chunks.next()) |coords| {
        const added = try seen.getOrPut(std.testing.allocator, world.encodeChunkCoords(@intCast(@as(@Vector(3, u32), coords))));
        try std.testing.expect(!added.found_existing);
    }
    try std.testing.expectEqual(@as(u32, 2078), seen.count());
    try std.testing.expect(seen.contains(world.encodeChunkCoords(.{ 0, 0, 0 })));
    try std.testing.expect(seen.contains(world.encodeChunkCoords(.{ 512, 511, 15 })));
    try std.testing.expect(seen.contains(world.encodeChunkCoords(.{ 1024, 1023, 31 })));
}
