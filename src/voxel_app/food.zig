//! Integer food accounting shared by simulation and presentation.
const std = @import("std");
const layout = @import("warehouse_layout.zig");
pub const Time = @import("world_clock.zig").Time;

pub const Units = enum(u32) {
    zero = 0,
    _,

    pub fn init(value: u32) Units {
        return @fromBackingInt(value);
    }

    pub fn count(self: Units) u32 {
        return @backingInt(self);
    }
};

pub const units_per_crate = 1000;
pub const units_lost_per_tick = 50;
pub const decay_interval_ms = 30 * std.time.ms_per_s;
pub const max_warehouse_units = layout.max_stock * units_per_crate;
pub const basket_export_minimum = 500;
pub const directed_minimum_deficit = 500;

pub const Tick = enum(u64) {
    zero = 0,
    _,

    pub fn at(time: Time) Tick {
        return @fromBackingInt(time.milliseconds / decay_interval_ms);
    }

    pub fn boundary(self: Tick) ?Time {
        const ms = std.math.mul(u64, @backingInt(self), decay_interval_ms) catch return null;
        return .{ .milliseconds = ms };
    }

    pub fn elapsedSince(self: Tick, earlier: Tick) u64 {
        return @backingInt(self) -| @backingInt(earlier);
    }
};

/// Count boundaries in (start, end], including an arrival exactly at a boundary.
pub fn crossedTicks(start: Time, end: Time) error{InvalidTime}!u64 {
    if (!start.isValid() or !end.isValid() or Time.order(start, end) == .gt) return error.InvalidTime;
    return Tick.at(end).elapsedSince(.at(start));
}

pub const Crate = struct {
    units: Units,

    pub fn init(units: Units) error{InvalidAmount}!Crate {
        const crate: Crate = .{ .units = units };
        if (!crate.isValid()) return error.InvalidAmount;
        return crate;
    }

    pub fn isValid(self: Crate) bool {
        return self.units.count() > 0 and self.units.count() <= units_per_crate;
    }

    pub fn decay(self: Crate, ticks: u64) ?Crate {
        const remaining = self.units.count() -| (ticks *| units_lost_per_tick);
        if (remaining == 0) return null;
        return .{ .units = .init(@intCast(remaining)) };
    }
};

pub const CrateState = struct {
    crate: Crate,
    settled_tick: Tick,

    pub fn project(self: CrateState, now: Tick) ?CrateState {
        const elapsed = now.elapsedSince(self.settled_tick);
        const crate = self.crate.decay(elapsed) orelse return null;
        return .{
            .crate = crate,
            .settled_tick = if (elapsed == 0) self.settled_tick else now,
        };
    }

    pub fn expiry(self: CrateState) ?Time {
        const remaining_ticks = std.math.divCeil(u32, self.crate.units.count(), units_lost_per_tick) catch unreachable;
        const tick: Tick = @fromBackingInt(std.math.add(u64, @backingInt(self.settled_tick), remaining_ticks) catch return null);
        return tick.boundary();
    }
};

pub const PlacedCrate = struct {
    item: CrateState,
    /// The committed chunk revision that placed the crate in this cell.
    lifetime: u64,
};

pub const WarehouseStock = struct {
    units: Units = .zero,
    settled_tick: Tick = .zero,

    /// Repack before every successive tick. Stop at zero even after a long gap.
    /// The caller settles intervening transfers before projecting past them.
    pub fn project(self: WarehouseStock, now: Tick) WarehouseStock {
        var remaining = self.units.count();
        var ticks = now.elapsedSince(self.settled_tick);
        if (ticks == 0) return self;
        while (remaining != 0 and ticks != 0) : (ticks -= 1) {
            remaining = decayWarehouseTick(remaining);
        }
        return .{ .units = .init(remaining), .settled_tick = now };
    }

    pub fn expiry(self: WarehouseStock) ?Time {
        var remaining = self.units.count();
        if (remaining == 0) return null;
        var ticks: u64 = 0;
        while (remaining != 0) : (ticks += 1) remaining = decayWarehouseTick(remaining);
        const tick: Tick = @fromBackingInt(std.math.add(u64, @backingInt(self.settled_tick), ticks) catch return null);
        return tick.boundary();
    }

    /// Slots are in pallet order. Slot zero also gives the next manual or courier load.
    pub fn crateAt(self: WarehouseStock, slot: usize) ?Crate {
        const units = self.units.count();
        const full = units / units_per_crate;
        if (slot < full) return .{ .units = .init(units_per_crate) };
        if (slot == full) return Crate.init(.init(units % units_per_crate)) catch null;
        return null;
    }
};

fn decayWarehouseTick(units: u32) u32 {
    const full = units / units_per_crate;
    const partial = units % units_per_crate;
    return full * (units_per_crate - units_lost_per_tick) + (partial -| units_lost_per_tick);
}

pub const WarehouseCapacity = struct {
    physical_pallets: u8,
    active_pallets: u8,

    pub fn isValid(self: WarehouseCapacity) bool {
        return self.physical_pallets > 0 and self.physical_pallets <= layout.max_columns and self.active_pallets <= self.physical_pallets;
    }

    pub fn physical(self: WarehouseCapacity) Units {
        return .init(@as(u32, self.physical_pallets) * layout.levels * units_per_crate);
    }

    pub fn target(self: WarehouseCapacity) Units {
        return .init(@as(u32, self.active_pallets) * 4 * units_per_crate);
    }

    pub fn directedDeficit(self: WarehouseCapacity, stock: Units, incoming: Units) Units {
        return .init(self.target().count() -| stock.count() -| incoming.count());
    }

    /// Other commitments claim physical space even if they do not count toward demand.
    pub fn admissionRoom(self: WarehouseCapacity, stock: Units, incoming: Units, other_commitments: Units) Units {
        const active = @as(u32, self.active_pallets) * layout.levels * units_per_crate;
        const physical_room = self.physical().count() -| other_commitments.count();
        return .init(@min(active, physical_room) -| stock.count() -| incoming.count());
    }

    pub fn needsRestock(self: WarehouseCapacity, stock: Units, incoming: Units) bool {
        return self.directedDeficit(stock, incoming).count() >= directed_minimum_deficit;
    }
};

pub const Travel = struct {
    duration_ms: u64,
    cost: Units,

    /// Horizontal is the Manhattan distance after wrapping X. Vertical is signed
    /// from the actual pickup cell to the actual dropoff cell.
    pub fn fromDisplacement(horizontal: u64, vertical: i64) error{Overflow}!Travel {
        const height: u128 = @abs(vertical);
        const cost = 2 * @as(u128, horizontal) + height * @as(u32, if (vertical > 0) 10 else 4);
        const duration = (@as(u128, horizontal) + 2 * height) * 500;
        return .{
            .duration_ms = std.math.cast(u64, duration) orelse return error.Overflow,
            .cost = .init(std.math.cast(u32, cost) orelse return error.Overflow),
        };
    }

    pub fn arrival(self: Travel, departure: Time) error{ InvalidTime, Overflow }!Time {
        if (!departure.isValid()) return error.InvalidTime;
        return .{
            .milliseconds = try std.math.add(u64, departure.milliseconds, self.duration_ms),
            .sub_ms_ns = departure.sub_ms_ns,
        };
    }
};

pub const Payment = struct {
    cost: Units,
    external: Units = .zero,
    receiver: Units = .zero,
};

/// The threshold chosen at acceptance. Normal and providing use majority.
pub const Threshold = enum(u8) { majority = 0, one_third = 1 };

pub const Shipment = struct {
    payment: Payment,
    departing: Crate,
    delivered: ?Crate,
    spoiled: Units,

    pub fn project(intended: Crate, payment: Payment, departure: Time, arrival: Time) error{ InvalidAmount, InvalidPayment, Unaffordable, EmptyLoad, InvalidTime }!Shipment {
        if (!intended.isValid()) return error.InvalidAmount;
        const ticks = try crossedTicks(departure, arrival);
        if (payment.external.count() > payment.cost.count() or payment.receiver.count() > payment.external.count()) return error.InvalidPayment;
        const from_load = payment.cost.count() - payment.external.count();
        if (from_load > intended.units.count()) return error.Unaffordable;
        const departing = Crate.init(.init(intended.units.count() - from_load)) catch return error.EmptyLoad;
        const delivered = departing.decay(ticks);
        return .{
            .payment = payment,
            .departing = departing,
            .delivered = delivered,
            .spoiled = .init(departing.units.count() - if (delivered) |crate| crate.units.count() else 0),
        };
    }

    pub fn admits(self: Shipment, threshold: Threshold) bool {
        const delivered = (self.delivered orelse return false).units.count();
        if (delivered <= self.payment.receiver.count()) return false;
        const total_loss = @as(u64, self.payment.cost.count()) + self.spoiled.count();
        return switch (threshold) {
            .majority => delivered > total_loss,
            .one_third => 2 * @as(u64, delivered) >= total_loss,
        };
    }
};

test "food crates decay across global boundaries and transfers preserve the anchor" {
    const just_before: Time = .{ .milliseconds = 29_999, .sub_ms_ns = std.time.ns_per_ms - 1 };
    const boundary: Time = .{ .milliseconds = 30_000 };
    const next: Time = .{ .milliseconds = 60_000 };
    try std.testing.expectEqual(0, try crossedTicks(just_before, just_before));
    try std.testing.expectEqual(1, try crossedTicks(just_before, boundary));
    try std.testing.expectEqual(0, try crossedTicks(boundary, .{ .milliseconds = 59_999 }));
    try std.testing.expectError(error.InvalidTime, crossedTicks(boundary, just_before));
    try std.testing.expectError(error.InvalidTime, crossedTicks(.{ .sub_ms_ns = 1 }, .{}));
    try std.testing.expectError(error.InvalidTime, crossedTicks(.{}, .{ .sub_ms_ns = std.time.ns_per_ms }));

    const picked_up: CrateState = .{ .crate = try .init(.init(51)), .settled_tick = .at(just_before) };
    const placed = picked_up.project(.at(boundary)).?;
    try std.testing.expectEqual(1, placed.crate.units.count());
    try std.testing.expectEqualDeep(placed, placed.project(.at(boundary)).?);
    try std.testing.expectEqualDeep(placed, placed.project(.at(just_before)).?);
    try std.testing.expectEqualDeep(next, placed.expiry().?);
    try std.testing.expectEqual(null, placed.project(.at(next)));
    try std.testing.expectEqual(null, picked_up.crate.decay(std.math.maxInt(u64)));
    const clock_limit: Time = .{ .milliseconds = std.math.maxInt(u64) };
    try std.testing.expectEqual(@backingInt(Tick.at(clock_limit)), try crossedTicks(.{}, clock_limit));
    try std.testing.expectEqual(null, (CrateState{ .crate = picked_up.crate, .settled_tick = .at(clock_limit) }).expiry());
}

fn oracleWarehouseTick(units: u32) u32 {
    var uneaten = units;
    var next: u32 = 0;
    while (uneaten != 0) {
        const crate = @min(uneaten, units_per_crate);
        next += crate -| units_lost_per_tick;
        uneaten -= crate;
    }
    return next;
}

test "food warehouse exact repacking agrees with per-crate decay at every legal balance" {
    const tick: Tick = .at(.{ .milliseconds = decay_interval_ms });
    var previous: u32 = 0;
    for (0..max_warehouse_units + 1) |raw| {
        const units: u32 = @intCast(raw);
        const actual = (WarehouseStock{ .units = .init(units) }).project(tick).units.count();
        try std.testing.expectEqual(oracleWarehouseTick(units), actual);
        try std.testing.expect(actual >= previous);
        previous = actual;
    }

    // Monotonicity above makes the maximum's extinction time a bound for every stock.
    const full: WarehouseStock = .{ .units = .init(max_warehouse_units) };
    var remaining = full.units.count();
    var elapsed: u64 = 0;
    while (remaining != 0) {
        remaining = oracleWarehouseTick(remaining);
        elapsed += 1;
        const at: Tick = @fromBackingInt(elapsed);
        try std.testing.expectEqual(remaining, full.project(at).units.count());
    }
    try std.testing.expectEqual(109, elapsed);
    try std.testing.expectEqual(@as(u64, 109 * decay_interval_ms), full.expiry().?.milliseconds);
    const far_future: Tick = .at(.{ .milliseconds = std.math.maxInt(u64) });
    try std.testing.expectEqualDeep(WarehouseStock{ .settled_tick = far_future }, full.project(far_future));
    try std.testing.expectEqual(950, (WarehouseStock{ .units = .init(1001) }).project(tick).units.count());
    try std.testing.expectEqual(950, (WarehouseStock{ .units = .init(1000) }).project(tick).units.count());
    const stock: WarehouseStock = .{ .units = .init(10 * 750) };
    for (0..7) |slot| try std.testing.expectEqual(1000, stock.crateAt(slot).?.units.count());
    try std.testing.expectEqual(500, stock.crateAt(7).?.units.count());
    try std.testing.expectEqual(null, stock.crateAt(8));
    try std.testing.expectEqual(7100, stock.project(tick).units.count());
    try std.testing.expectEqual(1000, (WarehouseStock{ .units = .init(1300) }).crateAt(0).?.units.count());
}

test "food warehouse demand counts incoming before payment and reserves within room" {
    const one: WarehouseCapacity = .{ .physical_pallets = 1, .active_pallets = 1 };
    try std.testing.expectEqual(4000, one.target().count());
    try std.testing.expectEqual(6000, one.physical().count());
    try std.testing.expect(one.needsRestock(.init(3000), .init(500)));
    try std.testing.expect(!one.needsRestock(.init(3000), .init(501)));
    try std.testing.expect(one.admissionRoom(.init(3000), .init(500), .zero).count() >= 900);
    try std.testing.expectEqual(300, one.admissionRoom(.init(5700), .zero, .zero).count());
    try std.testing.expectEqual(50, one.admissionRoom(.init(5000), .init(450), .init(500)).count());
    const reduced: WarehouseCapacity = .{ .physical_pallets = 2, .active_pallets = 0 };
    try std.testing.expectEqual(12_000, reduced.physical().count());
    try std.testing.expectEqual(.zero, reduced.admissionRoom(.init(3500), .init(900), .zero));
    try std.testing.expect(!reduced.needsRestock(.zero, .zero));
    try std.testing.expectEqual(.zero, one.admissionRoom(.init(std.math.maxInt(u32)), .init(std.math.maxInt(u32)), .zero));
}

test "food travel uses the new signed tariff and exact world arrival" {
    const level = try Travel.fromDisplacement(20, 0);
    const up = try Travel.fromDisplacement(20, 5);
    const down = try Travel.fromDisplacement(20, -5);
    try std.testing.expectEqual(10_000, level.duration_ms);
    try std.testing.expectEqual(40, level.cost.count());
    try std.testing.expectEqual(15_000, up.duration_ms);
    try std.testing.expectEqual(up.duration_ms, down.duration_ms);
    try std.testing.expectEqual(90, up.cost.count());
    try std.testing.expectEqual(60, down.cost.count());
    try std.testing.expectEqualDeep(Time{ .milliseconds = 10_010, .sub_ms_ns = 7 }, try level.arrival(.{ .milliseconds = 10, .sub_ms_ns = 7 }));
    try std.testing.expectError(error.Overflow, level.arrival(.{ .milliseconds = std.math.maxInt(u64) }));
    try std.testing.expectError(error.Overflow, Travel.fromDisplacement(std.math.maxInt(u64), std.math.minInt(i64)));
}

fn expectConservation(intended: Crate, shipment: Shipment) !void {
    const payment = shipment.payment;
    const delivered = if (shipment.delivered) |crate| crate.units.count() else 0;
    try std.testing.expectEqual(
        @as(u64, intended.units.count()) + payment.external.count(),
        @as(u64, delivered) + payment.cost.count() + shipment.spoiled.count(),
    );
}

test "food shipment admission conserves units for full and partial outside payment" {
    const intended = try Crate.init(.init(1000));
    const travel = try Travel.fromDisplacement(200, 0);
    const arrival = try travel.arrival(.{});
    const external = try Shipment.project(intended, .{ .cost = travel.cost, .external = travel.cost }, .{}, arrival);
    try std.testing.expectEqual(850, external.delivered.?.units.count());
    try std.testing.expect(external.admits(.majority));
    const paid_from_load = try Shipment.project(intended, .{ .cost = travel.cost }, .{}, arrival);
    try std.testing.expectEqual(450, paid_from_load.delivered.?.units.count());
    try std.testing.expect(!paid_from_load.admits(.majority));
    try std.testing.expect(paid_from_load.admits(.one_third));

    const mixed = try Shipment.project(intended, .{ .cost = .init(200), .external = .init(100) }, .{}, .{ .milliseconds = 50_000 });
    try std.testing.expectEqual(900, mixed.departing.units.count());
    try std.testing.expectEqual(850, mixed.delivered.?.units.count());
    for ([_]Shipment{ external, paid_from_load, mixed }) |shipment| try expectConservation(intended, shipment);

    for ([_]u32{ 0, 100, 400, 1000, std.math.maxInt(u32) }) |cost| {
        for ([_]u64{ 0, 1, 9, 19, 20, 50_000 }) |ticks| {
            for ([_]u32{ 0, cost / 2, cost }) |outside| {
                const result = Shipment.project(intended, .{ .cost = .init(cost), .external = .init(outside) }, .{}, .{ .milliseconds = ticks * decay_interval_ms });
                switch (std.math.order(cost - outside, intended.units.count())) {
                    .lt => try expectConservation(intended, try result),
                    .eq => try std.testing.expectError(error.EmptyLoad, result),
                    .gt => try std.testing.expectError(error.Unaffordable, result),
                }
            }
        }
    }

    try std.testing.expectError(error.InvalidPayment, Shipment.project(intended, .{ .cost = .init(2), .external = .init(3) }, .{}, .{}));
    try std.testing.expectError(error.InvalidPayment, Shipment.project(intended, .{ .cost = .init(4), .external = .init(3), .receiver = .init(4) }, .{}, .{}));
    try std.testing.expectError(error.Unaffordable, Shipment.project(intended, .{ .cost = .init(1001) }, .{}, .{}));
    try std.testing.expectError(error.EmptyLoad, Shipment.project(intended, .{ .cost = intended.units }, .{}, .{}));
    const expired = try Shipment.project(intended, .{ .cost = .zero }, .{}, .{ .milliseconds = 20 * decay_interval_ms });
    try std.testing.expect(!expired.admits(.one_third));
}

test "food shipment thresholds include requester equality but require positive receiver gain" {
    const majority_tie = try Shipment.project(try .init(.init(500)), .{ .cost = .init(500), .external = .init(500) }, .{}, .{});
    try std.testing.expect(!majority_tie.admits(.majority));
    const third_tie = try Shipment.project(try .init(.init(300)), .{ .cost = .init(600), .external = .init(600) }, .{}, .{});
    try std.testing.expect(third_tie.admits(.one_third));
    const one_unit = try Shipment.project(try .init(.init(1000)), .{ .cost = .init(999) }, .{}, .{});
    try std.testing.expect(!one_unit.admits(.one_third));

    const intended = try Crate.init(.init(500));
    const travel = try Travel.fromDisplacement(0, 60);
    const departure: Time = .{ .milliseconds = 30_000, .sub_ms_ns = 1 };
    const arrival = try travel.arrival(departure);
    for ([_]u32{ 600, 400, 399 }) |receiver| {
        const shipment = try Shipment.project(intended, .{ .cost = travel.cost, .external = travel.cost, .receiver = .init(receiver) }, departure, arrival);
        try std.testing.expectEqual(400, shipment.delivered.?.units.count());
        try std.testing.expectEqual(receiver == 399, shipment.admits(.one_third));
        try expectConservation(intended, shipment);
    }
}
