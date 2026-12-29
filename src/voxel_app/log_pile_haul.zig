//! Routes for paid pickup from a pile's root, shared by admission and restore.
const std = @import("std");
const geometry = @import("supply_geometry.zig");
const workbench_jobs = @import("workbench_jobs.zig");
const Warehouse = @import("warehouse_layout.zig").Geometry;
const Workbench = @import("workbench_registration.zig").Geometry;
const Schedule = @import("warehouse_haul_jobs.zig").Schedule;
const Cell = geometry.Cell;

pub fn warehouseSchedule(world: Cell, root: Cell, warehouse: Warehouse, dispatch_ms: u64) !Schedule {
    if (!geometry.inSupplyRange(world, .{ .min = root, .size = @splat(1) }, warehouse)) return error.SourceOutOfRange;
    const endpoint = geometry.bestEndpoint(world, root, warehouse) catch return error.InvalidJobSchedule;
    return schedule(root, endpoint.cell, endpoint.haul, dispatch_ms);
}

pub fn workbenchSchedule(world: Cell, root: Cell, bench: Workbench, dispatch_ms: u64) !Schedule {
    if (!workbench_jobs.reach(world[0], bench).contains(geometry.cellCenter(root))) return error.SourceOutOfRange;
    const handover = workbench_jobs.handoverCell(world, bench, .inbound) orelse return error.InvalidJobSchedule;
    const haul = geometry.haul(world, root, handover) catch return error.InvalidJobSchedule;
    return schedule(root, handover, haul, dispatch_ms);
}

fn schedule(root: Cell, dropoff: Cell, haul: geometry.Haul, dispatch_ms: u64) !Schedule {
    return .{
        .pickup = root,
        .dropoff = dropoff,
        .dispatch_ms = dispatch_ms,
        .arrival_ms = try std.math.add(u64, dispatch_ms, haul.milliseconds),
        .food_cost = haul.food,
    };
}

pub fn validateWarehouseLeg(world: Cell, warehouse: Warehouse, trip: Schedule) !void {
    const expected = warehouseSchedule(world, trip.pickup, warehouse, trip.dispatch_ms) catch return error.InvalidJobSchedule;
    if (!std.meta.eql(expected, trip)) return error.InvalidJobSchedule;
}
