//! Synchronous, executor-local routing for committed spatial changes.
const log_pile = @import("log_pile.zig");
const warehouse = @import("warehouse_layout.zig");
const workbench = @import("workbench_registration.zig");

pub const Cell = [3]u32;

pub const PhysicalEdit = struct {
    cell: Cell,
    has_reply_client: bool,
};

pub const OccupancyRelease = union(enum) {
    blueprint: u64,
    gatherer: Cell,
    log_pile: log_pile.Withdrawal,
    player_body: struct { before: [3]f64, after: ?[3]f64 },
    warehouse: warehouse.Geometry,
    workbench: workbench.Geometry,
};

pub const SpatialChange = union(enum) {
    physical_edit: PhysicalEdit,
    construction_fulfilled: Cell,
    tree_terrain: []const Cell,
    occupancy_released: OccupancyRelease,
};

/// Each producer supplies a concrete change at its existing commit or
/// publication boundary. The compile-time consumers enqueue their own wakes.
/// Tree batches borrow the producer's cells in order for this call only.
pub inline fn routeSpatial(context: anytype, change: SpatialChange, comptime consumers: anytype) void {
    switch (change) {
        .physical_edit => |edit| {
            routeCell(context, edit.cell, consumers);
            consumers.quarry_terrain(context, edit);
        },
        .construction_fulfilled => |cell| routeCell(context, cell, consumers),
        .tree_terrain => |cells| for (cells) |cell| routeCell(context, cell, consumers),
        .occupancy_released => |release| consumers.tree_occupancy(context, release),
    }
}

inline fn routeCell(context: anytype, cell: Cell, comptime consumers: anytype) void {
    consumers.tree_cell(context, cell);
    consumers.construction_neighbors(context, cell);
}

test "spatial change routes each edit in order to its consumers" {
    const std = @import("std");
    const Event = union(enum) {
        construction: Cell,
        growth: Cell,
        quarry: PhysicalEdit,
        release: OccupancyRelease,
    };
    const Trace = struct {
        events: std.ArrayList(Event),

        fn construction(self: *@This(), cell: Cell) void {
            self.events.appendAssumeCapacity(.{ .construction = cell });
        }

        fn growth(self: *@This(), cell: Cell) void {
            self.events.appendAssumeCapacity(.{ .growth = cell });
        }

        fn quarry(self: *@This(), edit: PhysicalEdit) void {
            self.events.appendAssumeCapacity(.{ .quarry = edit });
        }

        fn release(self: *@This(), occupancy: OccupancyRelease) void {
            self.events.appendAssumeCapacity(.{ .release = occupancy });
        }
    };
    const consumers = .{
        .construction_neighbors = Trace.construction,
        .tree_cell = Trace.growth,
        .tree_occupancy = Trace.release,
        .quarry_terrain = Trace.quarry,
    };

    const a: Cell = .{ 0, 3, 7 };
    const b: Cell = .{ 63, 3, 8 };
    const c: Cell = .{ 63, 4, 8 };
    const edit: PhysicalEdit = .{ .cell = a, .has_reply_client = true };
    const release: OccupancyRelease = .{ .log_pile = .{ .vacated_slot = c, .released_support = b, .retired = true } };
    var buffer: [16]Event = undefined;
    var trace: Trace = .{ .events = .initBuffer(&buffer) };
    routeSpatial(&trace, .{ .physical_edit = edit }, consumers);
    routeSpatial(&trace, .{ .construction_fulfilled = b }, consumers);
    routeSpatial(&trace, .{ .tree_terrain = &.{ b, c } }, consumers);
    routeSpatial(&trace, .{ .tree_terrain = &.{} }, consumers);
    routeSpatial(&trace, .{ .occupancy_released = release }, consumers);

    try std.testing.expectEqualDeep(&[_]Event{
        .{ .growth = a },
        .{ .construction = a },
        .{ .quarry = edit },
        .{ .growth = b },
        .{ .construction = b },
        .{ .growth = b },
        .{ .construction = b },
        .{ .growth = c },
        .{ .construction = c },
        .{ .release = release },
    }, trace.events.items);
}
