//! Geometry of accepted one-block freight between a workbench and a warehouse.
const std = @import("std");
const geometry = @import("supply_geometry.zig");
const warehouses = @import("warehouse_layout.zig");
const workbenches = @import("workbench_registration.zig");
const Schedule = @import("warehouse_haul_jobs.zig").Schedule;
const Cell = geometry.Cell;
const ObjectIdentity = @import("construction_state.zig").Identity;

pub const Error = error{ InvalidJobSchedule, SourceOutOfRange, Overflow };

/// Resolve the live registration for an accepted source or destination.
pub fn freightEntry(state: *const workbenches.State, world_session: u64, identity: ObjectIdentity) error{InvalidWorkbenchJob}!*workbenches.Entry {
    if (identity.kind != .workbench or identity.lifetime != identity.id) return error.InvalidWorkbenchJob;
    return state.activeEntry(world_session, .{ .world_session = identity.world_session, .id = identity.id }) orelse error.InvalidWorkbenchJob;
}

pub const Direction = enum {
    inbound,
    outbound,

    fn palletOffset(self: Direction) i8 {
        return switch (self) {
            .inbound => -2,
            .outbound => 2,
        };
    }
};

pub fn reach(world_width: u32, bench: workbenches.Geometry) geometry.Range {
    // The original 5×2×4 envelope supplies the radius, but the member row's
    // middle plank supplies the center for either buffer.
    return geometry.Range.centered(world_width, geometry.cellCenter(bench.middle), 5 * 5 + 2 * 2 + 4 * 4);
}

pub fn inReach(world_size: Cell, bench: workbenches.Geometry, warehouse: warehouses.Geometry) bool {
    return reach(world_size[0], bench).contains(geometry.warehouseCenter(world_size[0], warehouse));
}

/// Quarter square metres from the pallet base center, independent of cargo height.
pub fn bufferDistanceSquared(world_size: Cell, bench: workbenches.Geometry, warehouse: warehouses.Geometry, direction: Direction) ?u128 {
    const pallet = bench.cellInWorld(world_size, direction.palletOffset(), 0, 0) orelse return null;
    return geometry.distanceSquared(world_size[0], geometry.cellCenter(pallet), geometry.warehouseCenter(world_size[0], warehouse));
}

pub fn handoverCell(world_size: Cell, bench: workbenches.Geometry, direction: Direction) ?Cell {
    return bench.cellInWorld(world_size, direction.palletOffset(), 1, 0);
}

fn warehouseEndpoint(world_size: Cell, warehouse: warehouses.Geometry, direction: Direction, handover: Cell) Error!geometry.Endpoint {
    return (switch (direction) {
        .inbound => geometry.bestPickup(world_size, handover, warehouse),
        .outbound => geometry.bestEndpoint(world_size, handover, warehouse),
    }) catch error.InvalidJobSchedule;
}

pub fn route(world_size: Cell, bench: workbenches.Geometry, warehouse: warehouses.Geometry, direction: Direction, dispatch_ms: u64) Error!Schedule {
    for (bench.middle, world_size) |cell, limit| if (cell >= limit) return error.InvalidJobSchedule;
    if (!inReach(world_size, bench, warehouse)) return error.SourceOutOfRange;
    const handover = handoverCell(world_size, bench, direction) orelse return error.InvalidJobSchedule;
    const endpoint = try warehouseEndpoint(world_size, warehouse, direction, handover);
    return .{
        .pickup = if (direction == .inbound) endpoint.cell else handover,
        .dropoff = if (direction == .inbound) handover else endpoint.cell,
        .dispatch_ms = dispatch_ms,
        .arrival_ms = try std.math.add(u64, dispatch_ms, endpoint.haul.milliseconds),
        .food_cost = endpoint.haul.food,
    };
}

/// Warehouse-only validation still proves canonical side selection, using the
/// saved workbench handover cell. The enclosing save validates that cell.
pub fn validateWarehouseLeg(world_size: Cell, warehouse: warehouses.Geometry, direction: Direction, schedule: Schedule) Error!void {
    try schedule.validate(world_size);
    const handover = if (direction == .inbound) schedule.dropoff else schedule.pickup;
    const side = if (direction == .inbound) schedule.pickup else schedule.dropoff;
    const endpoint = try warehouseEndpoint(world_size, warehouse, direction, handover);
    if (!std.meta.eql(endpoint.cell, side)) return error.InvalidJobSchedule;
}

pub fn validateSchedule(world_size: Cell, bench: workbenches.Geometry, warehouse: warehouses.Geometry, direction: Direction, schedule: Schedule) Error!void {
    const expected = try route(world_size, bench, warehouse, direction, schedule.dispatch_ms);
    if (!std.meta.eql(expected, schedule)) return error.InvalidJobSchedule;
}

test "workbench haul reach shares an exact wrapped center radius and ranks from each pallet" {
    const world: Cell = .{ 512, 256, 256 };
    const bench: workbenches.Geometry = .{ .middle = .{ 1, 100, 20 }, .front = .north };
    const boundary = reach(world[0], bench);
    const center = boundary.center;
    // The square of the limit in half-metres is between 42728 and 42729.
    // The nearest representable squared distances on either side differ by 1.
    try std.testing.expect(boundary.contains(.{ center[0], center[1] + 98, center[2] + 182 }));
    try std.testing.expect(!boundary.contains(.{ center[0] + 1, center[1] + 98, center[2] + 182 }));
    const high = try warehouses.Geometry.fromMinimum(world, .{ 1, 100, 121 }, .{ 1, 1 });
    try std.testing.expect(!inReach(world, bench, high)); // 103.5 m directly above.
    const east = try warehouses.Geometry.fromMinimum(world, .{ 6, 100, 20 }, .{ 1, 1 });
    const west = try warehouses.Geometry.fromMinimum(world, .{ 508, 100, 20 }, .{ 1, 1 });
    try std.testing.expect(inReach(world, bench, east));
    try std.testing.expect(inReach(world, bench, west));
    try std.testing.expect(bufferDistanceSquared(world, bench, east, .inbound).? < bufferDistanceSquared(world, bench, west, .inbound).?);
    try std.testing.expect(bufferDistanceSquared(world, bench, west, .outbound).? < bufferDistanceSquared(world, bench, east, .outbound).?);
}

test "workbench haul uses the fixed base-level aisle access in all orientations" {
    const world: Cell = .{ 128, 128, 128 };
    const expected = [_][2]Cell{
        .{ .{ 3, 21, 40 }, .{ 127, 21, 40 } },
        .{ .{ 2, 18, 40 }, .{ 2, 22, 40 } },
        .{ .{ 127, 19, 40 }, .{ 3, 19, 40 } },
        .{ .{ 0, 22, 40 }, .{ 0, 18, 40 } },
    };
    const warehouse = try warehouses.Geometry.fromMinimum(world, .{ 127, 20, 34 }, .{ 1, 1 });
    for (std.enums.values(workbenches.Front), expected) |front, cells| {
        const bench: workbenches.Geometry = .{ .middle = .{ 1, 20, 40 }, .front = front };
        const inbound = try route(world, bench, warehouse, .inbound, 10);
        const outbound = try route(world, bench, warehouse, .outbound, 10);
        try std.testing.expectEqual(cells[0], inbound.dropoff);
        try std.testing.expectEqual(cells[1], outbound.pickup);
        try validateSchedule(world, bench, warehouse, .inbound, inbound);
        try validateSchedule(world, bench, warehouse, .outbound, outbound);
    }
    const bench: workbenches.Geometry = .{ .middle = .{ 1, 20, 40 }, .front = .north };
    const inbound = try route(world, bench, warehouse, .inbound, 10);
    const outbound = try route(world, bench, warehouse, .outbound, 10);
    try std.testing.expectEqual(Cell{ 0, 20, 34 }, inbound.pickup);
    try std.testing.expectEqual(@as(u64, 8010), inbound.arrival_ms);
    try std.testing.expectEqual(@as(u64, 68), inbound.food_cost);
    try std.testing.expectEqual(Cell{ 127, 21, 34 }, outbound.dropoff);
    try std.testing.expectEqual(@as(u64, 6010), outbound.arrival_ms);
    try std.testing.expectEqual(@as(u64, 24), outbound.food_cost);
}

test "workbench haul can exceed 100 metres between endpoints inside the center reach" {
    const world: Cell = .{ 256, 256, 256 };
    const bench: workbenches.Geometry = .{ .middle = .{ 20, 128, 20 }, .front = .north };
    const warehouse = try warehouses.Geometry.fromMinimum(world, .{ 22, 231, 18 }, .{ 1, 1 });
    const haul = try route(world, bench, warehouse, .inbound, 0);
    try std.testing.expectEqual(Cell{ 22, 230, 18 }, haul.pickup);
    try std.testing.expectEqual(Cell{ 22, 129, 20 }, haul.dropoff);
    try std.testing.expectEqual(@as(u64, 52500), haul.arrival_ms);
    try std.testing.expectEqual(@as(u64, 222), haul.food_cost);
}
