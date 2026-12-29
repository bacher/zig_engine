//! Minimal accepted cargo/promise state, not a logistics scheduler. The caller
//! establishes routing and other start prerequisites before the coherent start.
const std = @import("std");
pub const Identity = @import("construction_state.zig").Identity;
pub const BlockType = @import("engine").voxel_chunk.BlockType;
pub const quarry_jobs = @import("quarry_jobs.zig");
pub const construction_jobs = @import("construction_jobs.zig");
pub const warehouse_haul_jobs = @import("warehouse_haul_jobs.zig");
const workbench_jobs = @import("workbench_jobs.zig");
const workbench_production = @import("workbench_production.zig");
const food = @import("food.zig");

/// Combined worldwide accepted cargo/work capacity. Storage and nonpersistent
/// authority share this default; containers still grow only with actual work.
pub const default_active_limit: usize = 131_072;

pub const Intent = struct {
    source: Identity,
    destination: Identity,
    material: BlockType,
    quantity: u16,

    pub fn workbenchDirection(self: Intent) ?workbench_jobs.Direction {
        if (self.source.kind == .warehouse and self.destination.kind == .workbench) return .inbound;
        if (self.source.kind == .workbench and self.destination.kind == .warehouse) return .outbound;
        return null;
    }
};

pub fn directWorkbenchEndpoints(source: Identity, destination: Identity) bool {
    return source.kind == .workbench and destination.kind == .workbench and
        source.world_session == destination.world_session and
        source.id != 0 and destination.id != 0 and source.id != destination.id and
        source.lifetime == source.id and destination.lifetime == destination.id;
}

pub fn logPileEndpoints(source: Identity, destination: Identity) bool {
    return source.kind == .log_pile and source.id != 0 and source.id == source.lifetime and
        source.world_session == destination.world_session and destination.id != 0 and destination.lifetime != 0 and
        (destination.kind == .warehouse or (destination.kind == .workbench and destination.lifetime == destination.id));
}

pub fn constructionEndpoints(source: Identity, site: Identity) bool {
    return site.kind == .construction and site.id != 0 and site.lifetime != 0 and
        source.world_session == site.world_session and source.id != 0 and source.lifetime != 0 and
        (source.kind == .warehouse or (source.kind == .workbench and source.lifetime == source.id));
}

pub const FoodHaul = struct {
    schedule: warehouse_haul_jobs.Schedule,
    intended: food.Crate,
    payment: food.Payment,
    threshold: food.Threshold,

    pub fn projection(self: FoodHaul) Error!food.Shipment {
        if (self.payment.cost.count() != self.schedule.food_cost) return error.InvalidDeliveryState;
        const shipment = food.Shipment.project(
            self.intended,
            self.payment,
            .{ .milliseconds = self.schedule.dispatch_ms },
            .{ .milliseconds = self.schedule.arrival_ms },
        ) catch return error.InvalidDeliveryState;
        if (!shipment.admits(self.threshold)) return error.InvalidDeliveryState;
        return shipment;
    }
};

pub const Delivery = struct {
    id: u64,
    intent: Intent,
    /// Whole blocks for ordinary deliveries, departing units for food.
    cargo: u16,
    /// Whole blocks for ordinary deliveries, edible arrival units for food.
    remaining_promise: u16,
    work: union(enum) {
        transfer,
        quarry: quarry_jobs.Schedule,
        construction: construction_jobs.Schedule,
        warehouse_haul: warehouse_haul_jobs.Schedule,
        workbench_haul: warehouse_haul_jobs.Schedule,
        food_haul: FoodHaul,
        direct_workbench_haul: warehouse_haul_jobs.Schedule,
        log_pile_haul: warehouse_haul_jobs.Schedule,
    } = .transfer,

    pub fn warehouseHaulSchedule(self: Delivery) ?warehouse_haul_jobs.Schedule {
        return switch (self.work) {
            .warehouse_haul => |schedule| schedule,
            else => null,
        };
    }

    pub fn warehouseDispatchSchedule(self: Delivery) ?warehouse_haul_jobs.Schedule {
        if (self.work == .food_haul and self.intent.source.kind == .warehouse) return self.work.food_haul.schedule;
        return self.warehouseHaulSchedule();
    }

    pub fn workbenchHaulSchedule(self: Delivery) ?warehouse_haul_jobs.Schedule {
        return switch (self.work) {
            .workbench_haul => |schedule| schedule,
            else => null,
        };
    }

    pub fn directWorkbenchHaulSchedule(self: Delivery) ?warehouse_haul_jobs.Schedule {
        return switch (self.work) {
            .direct_workbench_haul => |schedule| schedule,
            else => null,
        };
    }

    pub fn timedHaulSchedule(self: Delivery) ?warehouse_haul_jobs.Schedule {
        return switch (self.work) {
            .warehouse_haul, .workbench_haul, .direct_workbench_haul, .log_pile_haul => |schedule| schedule,
            .food_haul => |haul| haul.schedule,
            else => null,
        };
    }

    pub fn quarrySchedule(self: Delivery) ?quarry_jobs.Schedule {
        return switch (self.work) {
            .quarry => |schedule| schedule,
            else => null,
        };
    }

    pub fn constructionSchedule(self: Delivery) ?construction_jobs.Schedule {
        return switch (self.work) {
            .construction => |schedule| schedule,
            else => null,
        };
    }

    pub fn validate(self: Delivery, next_id: u64) Error!void {
        if (self.id == 0 or self.id >= next_id or self.intent.quantity == 0) return error.InvalidDeliveryState;
        if (self.work == .food_haul) return self.validateFoodHaul(self.work.food_haul);
        if (!self.intent.material.canStoreAsWarehouseBlock()) return error.InvalidDeliveryState;
        if (self.work != .transfer and self.intent.quantity != 1) return error.InvalidDeliveryState;
        const source = self.intent.source;
        const destination = self.intent.destination;
        switch (self.work) {
            .transfer, .warehouse_haul => if (source.kind != .warehouse or destination.kind != .warehouse) return error.InvalidDeliveryState,
            .quarry => if (source.kind != .quarry or destination.kind != .warehouse or source.lifetime != source.id) return error.InvalidDeliveryState,
            .construction => if (!constructionEndpoints(source, destination) or
                (source.kind == .workbench and !workbench_production.isProduct(self.intent.material))) return error.InvalidDeliveryState,
            .workbench_haul => {
                const direction = self.intent.workbenchDirection() orelse return error.InvalidDeliveryState;
                const bench = if (direction == .inbound) destination else source;
                if (bench.lifetime != bench.id) return error.InvalidDeliveryState;
            },
            .direct_workbench_haul => if (!directWorkbenchEndpoints(source, destination) or
                !workbench_production.isProduct(self.intent.material)) return error.InvalidDeliveryState,
            .log_pile_haul => if (!logPileEndpoints(source, destination) or self.intent.material != .tree_trunk or
                self.work.log_pile_haul.pickup[2] == 0) return error.InvalidDeliveryState,
            .food_haul => unreachable,
        }
        if (self.cargo != self.intent.quantity or self.remaining_promise != (if (self.work == .construction) @as(u16, 0) else self.intent.quantity)) return error.InvalidDeliveryState;
    }

    fn validateFoodHaul(self: Delivery, haul: FoodHaul) Error!void {
        const source = self.intent.source;
        if (self.intent.material != .food_crate or self.intent.quantity != 1 or self.intent.destination.kind != .warehouse) return error.InvalidDeliveryState;
        switch (source.kind) {
            .warehouse => {},
            .gatherer => if (source.lifetime != source.id or haul.intended.units.count() < food.basket_export_minimum) return error.InvalidDeliveryState,
            else => return error.InvalidDeliveryState,
        }
        const shipment = try haul.projection();
        if (self.cargo != shipment.departing.units.count() or self.remaining_promise != shipment.delivered.?.units.count()) return error.InvalidDeliveryState;
    }
};

pub const Transition = enum { applied, replayed };
pub const Error = error{ Busy, InvalidDeliveryId, RetiredDelivery, ConflictingDelivery, DeliveryIdExhausted, MissingDelivery, InvalidDeliveryState };

pub const Store = struct {
    records: std.AutoHashMapUnmanaged(u64, Delivery) = .empty,
    next_id: u64 = 1,
    /// Sparse live records plus this count account for every issued ID. Missing
    /// IDs below next_id are retired; no terminal tombstones or gap walks exist.
    retired_count: u64 = 0,
    record_limit: usize = default_active_limit,

    pub fn deinit(self: *Store, allocator: std.mem.Allocator) void {
        self.records.deinit(allocator);
        self.* = .{};
    }

    pub fn clone(self: Store, allocator: std.mem.Allocator) !Store {
        var result = self;
        result.records = try self.records.clone(allocator);
        return result;
    }

    /// Retired IDs cannot be relabeled with a new intent. A live retry must
    /// match its complete original intent. Completion immediately retires it.
    pub fn existing(self: *const Store, id: u64, intent: Intent) Error!?Delivery {
        if (id == 0) return error.InvalidDeliveryId;
        if (self.records.get(id)) |record| {
            if (!std.meta.eql(record.intent, intent)) return error.ConflictingDelivery;
            return record;
        }
        if (id < self.next_id) return error.RetiredDelivery;
        if (id != self.next_id) return error.InvalidDeliveryId;
        return null;
    }

    pub fn prepare(self: *Store, allocator: std.mem.Allocator) !void {
        if (self.records.count() >= self.record_limit) return error.Busy;
        if (self.next_id == std.math.maxInt(u64)) return error.DeliveryIdExhausted;
        try self.records.ensureUnusedCapacity(allocator, 1);
    }

    pub fn install(self: *Store, delivery: Delivery) void {
        std.debug.assert(delivery.id == self.next_id);
        self.records.putAssumeCapacityNoClobber(delivery.id, delivery);
        self.next_id += 1;
    }

    /// Call only after the coherent handover consumes this cargo and promise.
    /// Releasing one active slot does not depend on the age of any other ID.
    pub fn retire(self: *Store, id: u64) void {
        const removed = self.records.remove(id);
        std.debug.assert(removed);
        self.retired_count += 1;
    }

    pub fn validate(self: *const Store) Error!void {
        if (self.next_id == 0 or self.retired_count >= self.next_id or self.records.count() > self.record_limit) return error.InvalidDeliveryState;
        if (self.next_id - self.retired_count - 1 != self.records.count()) return error.InvalidDeliveryState;
        var iterator = self.records.iterator();
        while (iterator.next()) |entry| {
            const record = entry.value_ptr.*;
            if (entry.key_ptr.* != record.id) return error.InvalidDeliveryState;
            try record.validate(self.next_id);
        }
    }
};

test "construction job tagged payload preserves the quarry-only native record size" {
    const Previous = struct {
        id: u64,
        intent: Intent,
        cargo: u16,
        remaining_promise: u16,
        quarry: ?quarry_jobs.Schedule,
    };
    try std.testing.expectEqual(@sizeOf(Previous), @sizeOf(Delivery));
}
