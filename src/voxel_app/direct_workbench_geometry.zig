//! Reach, handovers and schedules for direct workbench delivery.
const std = @import("std");
const building = @import("construction_jobs.zig");
const geometry = @import("supply_geometry.zig");
const HaulSchedule = @import("warehouse_haul_jobs.zig").Schedule;
const freight = @import("workbench_jobs.zig");
const workbenches = @import("workbench_registration.zig");
const Cell = geometry.Cell;

pub const reach_metres = 50;
/// Construct from the original rotated blueprint bounds and reuse for every
/// target of that site. The bounds start at a canonical X and extend locally.
pub const SiteRange = geometry.BoxRange(reach_metres);
pub const Error = error{ InvalidJobSchedule, SourceOutOfRange };

pub fn inBenchRange(world_width: u32, source_middle: Cell, destination_middle: Cell) bool {
    if (source_middle[0] >= world_width or destination_middle[0] >= world_width or std.meta.eql(source_middle, destination_middle)) return false;
    return geometry.distanceSquared(world_width, geometry.cellCenter(source_middle), geometry.cellCenter(destination_middle)) <=
        4 * reach_metres * reach_metres;
}

pub const Route = struct {
    pickup: Cell,
    dropoff: Cell,
    haul: geometry.Haul,

    pub fn arrivalMs(self: Route, dispatch_ms: u64) error{Overflow}!u64 {
        return std.math.add(u64, dispatch_ms, self.haul.milliseconds);
    }
};

fn fromOutput(world_size: Cell, source: workbenches.Geometry, dropoff: Cell) Error!Route {
    const pickup = freight.handoverCell(world_size, source, .outbound) orelse return error.InvalidJobSchedule;
    const haul = geometry.haul(world_size, pickup, dropoff) catch return error.InvalidJobSchedule;
    return .{ .pickup = pickup, .dropoff = dropoff, .haul = haul };
}

pub fn benchRoute(world_size: Cell, source: workbenches.Geometry, destination: workbenches.Geometry) Error!Route {
    for (world_size, source.middle, destination.middle) |limit, from, to| {
        if (from >= limit or to >= limit) return error.InvalidJobSchedule;
    }
    if (!inBenchRange(world_size[0], source.middle, destination.middle)) return error.SourceOutOfRange;
    const dropoff = freight.handoverCell(world_size, destination, .inbound) orelse return error.InvalidJobSchedule;
    return fromOutput(world_size, source, dropoff);
}

pub fn benchSchedule(world_size: Cell, source: workbenches.Geometry, destination: workbenches.Geometry, dispatch_ms: u64) (Error || error{Overflow})!HaulSchedule {
    const route = try benchRoute(world_size, source, destination);
    return .{
        .pickup = route.pickup,
        .dropoff = route.dropoff,
        .dispatch_ms = dispatch_ms,
        .arrival_ms = try route.arrivalMs(dispatch_ms),
        .food_cost = route.haul.food,
    };
}

pub const SiteRoute = struct {
    travel: Route,

    pub fn foodCost(self: SiteRoute) u64 {
        return building.foodCost(self.travel.haul.food);
    }

    pub fn schedule(self: SiteRoute, cell_index: u32, dispatch_ms: u64) error{Overflow}!building.Schedule {
        const arrival_ms = try self.travel.arrivalMs(dispatch_ms);
        return .{
            .target_cell = self.travel.dropoff,
            .cell_index = cell_index,
            .pickup = self.travel.pickup,
            .dispatch_ms = dispatch_ms,
            .arrival_ms = arrival_ms,
            .finish_ms = try std.math.add(u64, arrival_ms, building.installation_ms),
            .food_cost = self.foodCost(),
        };
    }
};

/// The caller selects the target from the same blueprint that supplied the
/// range. Target support, claims and job slots are checked by the scheduler.
pub fn siteRoute(world_size: Cell, source: workbenches.Geometry, site: SiteRange, target: Cell) Error!SiteRoute {
    for (world_size, source.middle, target) |limit, from, to| {
        if (from >= limit or to >= limit) return error.InvalidJobSchedule;
    }
    if (site.world_width != world_size[0]) return error.InvalidJobSchedule;
    if (!site.contains(geometry.cellCenter(source.middle))) return error.SourceOutOfRange;
    return .{ .travel = try fromOutput(world_size, source, target) };
}

test "direct workbench reach includes 30 by 40 across the seam in every orientation" {
    const size: Cell = .{ 256, 256, 128 };
    const fronts = std.enums.values(workbenches.Front);
    for (fronts) |source_front| for (fronts) |destination_front| {
        const source: workbenches.Geometry = .{ .middle = .{ 250, 50, 40 }, .front = source_front };
        var destination: workbenches.Geometry = .{ .middle = .{ 24, 90, 40 }, .front = destination_front };
        _ = try benchRoute(size, source, destination);
        destination.middle[2] += 1;
        try std.testing.expectError(error.SourceOutOfRange, benchRoute(size, source, destination));
    };
    const source: workbenches.Geometry = .{ .middle = .{ 250, 50, 40 }, .front = .east };
    const destination: workbenches.Geometry = .{ .middle = .{ 24, 90, 41 }, .front = .south };
    const pickup = freight.handoverCell(size, source, .outbound).?;
    const dropoff = freight.handoverCell(size, destination, .inbound).?;
    try std.testing.expect(geometry.distanceSquared(size[0], geometry.cellCenter(pickup), geometry.cellCenter(dropoff)) < 4 * reach_metres * reach_metres);
    try std.testing.expectError(error.SourceOutOfRange, benchRoute(size, source, destination));
    try std.testing.expectError(error.SourceOutOfRange, benchRoute(size, source, source));
}

test "direct bench routes use oriented aisle cells and signed wrapped travel tariffs" {
    const size: Cell = .{ 256, 128, 128 };
    const source: workbenches.Geometry = .{ .middle = .{ 1, 20, 40 }, .front = .north };
    const upper: workbenches.Geometry = .{ .middle = .{ 5, 21, 45 }, .front = .east };
    const lower: workbenches.Geometry = .{ .middle = .{ 5, 21, 35 }, .front = .east };
    const uphill = try benchRoute(size, source, upper);
    const downhill = try benchRoute(size, source, lower);
    try std.testing.expectEqual(Cell{ 255, 21, 40 }, uphill.pickup);
    try std.testing.expectEqual(Cell{ 6, 19, 45 }, uphill.dropoff);
    try std.testing.expectEqual(Cell{ 6, 19, 35 }, downhill.dropoff);
    try std.testing.expectEqual(9500, uphill.haul.milliseconds);
    try std.testing.expectEqual(9500, downhill.haul.milliseconds);
    try std.testing.expectEqual(68, uphill.haul.food);
    try std.testing.expectEqual(38, downhill.haul.food);
    try std.testing.expectEqual(10750, try uphill.arrivalMs(1250));
    try std.testing.expectError(error.Overflow, uphill.arrivalMs(std.math.maxInt(u64)));
}

test "coincident bench handovers have zero time and tariff" {
    const size: Cell = .{ 256, 128, 128 };
    const source: workbenches.Geometry = .{ .middle = .{ 0, 20, 40 }, .front = .north };
    const destination: workbenches.Geometry = .{ .middle = .{ 0, 22, 40 }, .front = .south };
    const route = try benchRoute(size, source, destination);
    try std.testing.expectEqual(Cell{ 254, 21, 40 }, route.pickup);
    try std.testing.expectEqual(route.pickup, route.dropoff);
    try std.testing.expectEqual(0, route.haul.milliseconds);
    try std.testing.expectEqual(0, route.haul.food);
    try std.testing.expectEqual(1100, try route.arrivalMs(1100));
}

test "direct site reach uses the original rotated box unwrapped across X" {
    const size: Cell = .{ 256, 128, 128 };
    const blueprint = @import("blueprint.zig");
    const site = SiteRange.init(size[0], .{ .min = .{ 254, 60, 30 }, .size = blueprint.rotatedSize(.{ 8, 6, 24 }, 1) });
    try std.testing.expectEqual(geometry.Center{ 2, 128, 84 }, site.center);
    try std.testing.expectEqual(676, site.radius_squared);
    try std.testing.expectEqual(126, site.search_radius);
    try std.testing.expect(site.contains(.{ 2 - 2 * 63, 128, 84 }));
    try std.testing.expect(!site.contains(.{ 2 - 2 * 64, 128, 84 }));

    var source: workbenches.Geometry = .{ .middle = .{ 194, 63, 41 }, .front = .south };
    const near: Cell = .{ 254, 60, 30 };
    const far: Cell = .{ 3, 67, 53 };
    _ = try siteRoute(size, source, site, near);
    const route = try siteRoute(size, source, site, far);
    try std.testing.expectEqual(Cell{ 196, 62, 41 }, route.travel.pickup);
    try std.testing.expectEqual(far, route.travel.dropoff);
    try std.testing.expectEqual(46000, route.travel.haul.milliseconds);
    try std.testing.expectEqual(276, route.foodCost());

    source.middle[0] -= 1;
    try std.testing.expectError(error.SourceOutOfRange, siteRoute(size, source, site, near));
    try std.testing.expectError(error.SourceOutOfRange, siteRoute(size, source, site, far));
}

test "direct construction adds mounting cost and time after the actual target haul" {
    const size: Cell = .{ 256, 128, 128 };
    const source: workbenches.Geometry = .{ .middle = .{ 254, 20, 40 }, .front = .north };
    const target: Cell = .{ 16, 21, 45 };
    const site = SiteRange.init(size[0], .{ .min = target, .size = .{ 1, 1, 1 } });
    const route = try siteRoute(size, source, site, target);
    const schedule = try route.schedule(7, 1000);
    try std.testing.expectEqual(Cell{ 252, 21, 40 }, schedule.pickup);
    try std.testing.expectEqual(target, schedule.target_cell);
    try std.testing.expectEqual(7, schedule.cell_index);
    try std.testing.expectEqual(110, schedule.food_cost);
    try std.testing.expectEqual(16000, schedule.arrival_ms);
    try std.testing.expectEqual(19000, schedule.finish_ms);
    try schedule.validate(size);
    try std.testing.expectError(error.Overflow, route.schedule(7, std.math.maxInt(u64) - 15000));
}
