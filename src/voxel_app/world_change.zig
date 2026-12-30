//! Synchronous, executor-local routing for committed world changes.
const food_availability = @import("food_availability.zig");
const food_coverage = @import("food_coverage.zig");
const log_pile = @import("log_pile.zig");
const supply_geometry = @import("supply_geometry.zig");
const warehouse = @import("warehouse_state.zig");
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

pub const LogisticsChange = union(enum) {
    warehouse_changed: warehouse.Record,
    warehouse_log_pile_delivery_changed: warehouse.Record,
    warehouse_material_changed: struct { before: warehouse.Record, after: warehouse.Record },
    warehouse_removed: warehouse.Record,
    food_warehouse_changed: struct { record: warehouse.Record, replenished: bool },
    food_source_changed: struct { shape: food_coverage.Shape, replenished: bool },
    food_stock_replenished: food_coverage.Shape,
    workbench_log_receiver_changed: workbench.Geometry,
    delivery_capacity_released,
    log_pile_capacity_released,
};

pub inline fn routeLogistics(context: anytype, change: LogisticsChange, comptime consumers: anytype) void {
    switch (change) {
        .warehouse_changed => |record| warehouseChanged(context, record, consumers),
        .warehouse_log_pile_delivery_changed => |record| warehouseWorkChanged(context, record, consumers),
        .warehouse_material_changed => |update| {
            const identity = update.after.identity;
            if (update.after.material == .food_crate) {
                if (context.provider_arrival_lookup) |*lookup| lookup.nearest.warehouseChanged(update.after);
                removeMaterialWarehouseWork(context, identity, consumers);
            } else if (update.before.material == .food_crate) {
                consumers.warehouse_freight_changed(context, update.before, null);
                consumers.forget_food_work(context, .{ .object = identity, .kind = .food_freight });
            }
            warehouseChanged(context, update.after, consumers);
        },
        .warehouse_removed => |record| {
            if (record.material == .food_crate) {
                consumers.warehouse_freight_changed(context, record, null);
                consumers.forget_food_object(context, record.identity);
            } else removeMaterialWarehouseWork(context, record.identity, consumers);
        },
        .food_warehouse_changed => |change_at_warehouse| {
            const record = change_at_warehouse.record;
            // A stopped warehouse can still pay nearby workers. Only a
            // configuration change can return it to the freight index.
            if (record.enabled) warehouseChanged(context, record, consumers);
            foodSourceChanged(context, .warehouse(context.worker_state.warehouses.world_size, record.geometry), change_at_warehouse.replenished, consumers);
        },
        .food_source_changed => |source| foodSourceChanged(context, source.shape, source.replenished, consumers),
        .food_stock_replenished => |shape| foodStockReplenished(context, shape, consumers),
        .workbench_log_receiver_changed => |geometry| context.log_pile_dispatch.notifyDestination(context.layout.size_in_blocks, supply_geometry.cellCenter(geometry.middle)),
        .delivery_capacity_released => deliveryCapacityReleased(context),
        .log_pile_capacity_released => context.log_pile_dispatch.wakeCapacity(),
    }
}

fn warehouseChanged(context: anytype, record: warehouse.Record, comptime consumers: anytype) void {
    if (record.enabled and record.material == .tree_trunk and record.canAdd(1)) {
        const size = context.layout.size_in_blocks;
        context.log_pile_dispatch.notifyDestination(size, supply_geometry.warehouseCenter(size[0], record.geometry));
    }
    warehouseWorkChanged(context, record, consumers);
}

fn warehouseWorkChanged(context: anytype, record: warehouse.Record, comptime consumers: anytype) void {
    if (record.material == .food_crate) {
        if (!record.enabled or record.role == .requesting) consumers.forget_food_work(context, .{ .object = record.identity, .kind = .food_freight });
        consumers.warehouse_freight_changed(context, null, record);
        return;
    }
    if (!record.enabled or record.stock == 0) consumers.forget_food_work(context, .{ .object = record.identity, .kind = .warehouse_haul });
    if (context.provider_arrival_lookup) |*lookup| lookup.nearest.warehouseChanged(record);
    if (!record.enabled or record.role != .providing or record.stock == 0) clearProviderArrival(context, record.identity);
    context.quarry_opportunities.warehouseChanged(record);
    context.construction_opportunities.warehouseChanged(record);
    context.workbench_freight.warehouseChanged(record, context.warehouse_haul_opportunities.knownWarehouse(record.identity));
    context.warehouse_haul_opportunities.warehouseChanged(record);
}

fn removeMaterialWarehouseWork(context: anytype, identity: warehouse.Identity, comptime consumers: anytype) void {
    consumers.forget_food_object(context, identity);
    clearProviderArrival(context, identity);
    context.stock_turns.removed(identity);
    context.workbench_freight.warehouseRemoved(identity, context.warehouse_haul_opportunities.knownWarehouse(identity));
    context.quarry_opportunities.warehouseRemoved(identity);
    context.construction_opportunities.warehouseRemoved(identity);
    context.warehouse_haul_opportunities.warehouseRemoved(identity);
    deliveryCapacityReleased(context);
}

fn clearProviderArrival(context: anytype, identity: warehouse.Identity) void {
    _ = context.provider_arrival_queries.remove(identity.id);
    if (context.provider_arrival_lookup) |lookup| if (lookup.provider.start.source.eql(identity)) {
        context.provider_arrival_lookup = null;
    };
}

fn deliveryCapacityReleased(context: anytype) void {
    context.log_pile_dispatch.wakeCapacity();
    context.quarry_opportunities.wakeWaiters(.capacity);
    context.construction_opportunities.wakeCapacity();
    context.warehouse_haul_opportunities.wakeCapacity();
    context.workbench_freight.wakeCapacity();
    context.direct_workbench.wakeCapacity();
    context.food_freight_schedule.wakeCapacity();
}

fn foodSourceChanged(context: anytype, shape: food_coverage.Shape, replenished: bool, comptime consumers: anytype) void {
    if (context.worker_state.test_food_fixture) return;
    consumers.direct_workbench_payer_changed(context, shape);
    consumers.food_freight_payer_changed(context, shape);
    if (replenished) foodStockReplenished(context, shape, consumers);
    consumers.food_discovery_changed(context, shape);
}

fn foodStockReplenished(context: anytype, shape: food_coverage.Shape, comptime consumers: anytype) void {
    const Payment = struct {
        fn changed(self: @TypeOf(context), work: food_availability.Work, operation: food_availability.Operation) void {
            const source = switch (operation) {
                .tree_cut => |ref| return consumers.cut_order_food_changed(self, ref),
                .construction => |job| job.route.warehouse,
                .workbench_inbound => |route| route.warehouse,
                .warehouse_haul => work.object,
                else => return,
            };
            self.stock_turns.foodChanged(source);
            self.construction_opportunities.foodStockChanged(source);
            self.warehouse_haul_opportunities.foodStockChanged(source);
            self.workbench_freight.foodStockChanged(source);
        }
    };
    context.food_supply_revision +%= 1;
    context.food_availability.changedNotify(context.layout.size_in_blocks, shape, context, Payment.changed);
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
