//! Plan local food debits without changing sources. A scheduler can reject an
//! offer or finish preparing its other effects before committing the payment.
const std = @import("std");
const food = @import("food.zig");
const coverage = @import("food_coverage.zig");
const zones = @import("extraction_zone.zig");
const storage = @import("warehouse_state.zig");
const gatherers = @import("gatherer_state.zig");

pub const Source = union(enum) {
    warehouse: storage.Identity,
    basket: gatherers.Id,

    fn eql(a: Source, b: Source) bool {
        return switch (a) {
            .warehouse => |id| b == .warehouse and id.eql(b.warehouse),
            .basket => |id| b == .basket and id == b.basket,
        };
    }
};

pub const Cost = struct {
    labor: u64 = 0,
    delivery: u64 = 0,

    pub fn total(self: Cost) u64 {
        return self.labor +| self.delivery;
    }
};

pub const Shortage = struct {
    cost: Cost,
    available: u64,
};

pub const TimedShortage = struct { shortage: Shortage, next_increase: ?food.Time };

pub const Load = struct {
    origin: Source,
    crate: food.Crate,
    receiver: ?storage.Identity = null,
};

pub const Debit = struct {
    source: Source,
    units: food.Units = .zero,
    expected: food.Units,
    distance: u64,
};

/// Borrowed inputs for a payment preview at the current executor cut.
pub const Preview = struct {
    warehouses: *const storage.State,
    baskets: *const gatherers.State,
    time: food.Time,
    fixture_food: ?@import("workbench_production.zig").Food = null,

    pub fn canPayAt(self: Preview, location: coverage.Shape, cost: u64) bool {
        if (self.fixture_food) |fixture| return fixture.canPay(cost);
        return canPay(self.warehouses, self.baskets, self.time, location, cost);
    }
};

/// A preview needs no sorted plan or temporary storage.
pub fn canPay(warehouses: *const storage.State, baskets: *const gatherers.State, now: food.Time, location: coverage.Shape, cost: u64) bool {
    if (cost == 0) return true;
    if (!now.isValid()) return false;
    var sources = Sources.init(warehouses, baskets, now, location);
    var remaining = cost;
    while (sources.next(false)) |source| {
        remaining -|= source.expected.count();
        if (remaining == 0) return true;
    }
    return false;
}

/// Inspect an already selected job without allocating or staging any debits.
pub fn currentShortage(warehouses: *const storage.State, baskets: *const gatherers.State, now: food.Time, location: coverage.Shape, cost: Cost, load: ?Load) ?Shortage {
    const result = inspectShortage(false, warehouses, baskets, now, location, cost, load) orelse return null;
    return result.shortage;
}

/// A shortage can cease to be true before a covering basket's harvest is
/// settled by the executor. Discover that boundary during the balance scan.
pub fn shortageUntilNextHarvest(warehouses: *const storage.State, baskets: *const gatherers.State, now: food.Time, location: coverage.Shape, cost: Cost) ?TimedShortage {
    return inspectShortage(true, warehouses, baskets, now, location, cost, null);
}

fn inspectShortage(comptime track_harvest: bool, warehouses: *const storage.State, baskets: *const gatherers.State, now: food.Time, location: coverage.Shape, cost: Cost, load: ?Load) ?TimedShortage {
    var sources = Sources.init(warehouses, baskets, now, location);
    const from_cargo = if (load) |cargo| cargo.crate.units.count() - 1 else 0;
    var found_origin = load == null;
    var available: u64 = 0;
    while (sources.next(track_harvest)) |source| {
        var units = source.expected.count();
        if (load) |cargo| if (source.source.eql(cargo.origin)) {
            units -= cargo.crate.units.count();
            found_origin = true;
        };
        available += units;
        if (available + from_cargo >= cost.total()) return null;
    }
    if (!found_origin or sources.arrival_pending or available + from_cargo >= cost.total()) return null;
    return .{ .shortage = .{ .cost = cost, .available = available }, .next_increase = sources.next_increase };
}

const Sources = struct {
    warehouses: *const storage.State,
    baskets: *const gatherers.State,
    now: food.Time,
    location: coverage.Shape,
    chunks: ?zones.ChunkIterator = null,
    coords: coverage.Cell = undefined,
    references: []const storage.claims_module.Reference = &.{},
    basket_ids: []const gatherers.Id = &.{},
    arrival_pending: bool = false,
    next_increase: ?food.Time = null,

    fn init(warehouses: *const storage.State, baskets: *const gatherers.State, now: food.Time, location: coverage.Shape) Sources {
        var result: Sources = .{ .warehouses = warehouses, .baskets = baskets, .now = now, .location = location };
        if (warehouses.food_count != 0 or baskets.records.count() != 0) {
            // The origin chunk owns the one reference we inspect, including
            // bodies that overhang the ordinary query by part of a chunk.
            const size = warehouses.world_size;
            result.chunks = location.expanded(size, coverage.radius + storage.layout.levels).chunks(size);
        }
        return result;
    }

    fn next(self: *Sources, comptime track_harvest: bool) ?Debit {
        const size = self.warehouses.world_size;
        while (true) {
            while (self.references.len != 0) {
                const reference = self.references[0];
                self.references = self.references[1..];
                if (!std.meta.eql(self.coords, storage.claims_module.cellChunk(reference.geometry.origin))) continue;
                const record = self.warehouses.get(reference.identity) orelse continue;
                if (record.material != .food_crate) continue;
                const distance = self.location.distance(size[0], .warehouse(size, record.geometry));
                if (distance > 2 * coverage.radius) continue;
                // Even an empty receiver can change the payment plan when its
                // due cargo enters storage. Check before filtering empty stock.
                if (record.food_incoming != .zero and self.warehouses.nextFoodArrival(record.identity, self.now.milliseconds) != null) self.arrival_pending = true;
                const stock = record.food_stock.project(.at(self.now)).units;
                if (stock != .zero) return .{ .source = .{ .warehouse = record.identity }, .expected = stock, .distance = distance };
            }
            while (self.basket_ids.len != 0) {
                const id = self.basket_ids[0];
                self.basket_ids = self.basket_ids[1..];
                const record = self.baskets.get(id) orelse continue;
                const distance = self.location.distance(size[0], .point(record.position));
                if (distance > 2 * coverage.radius) continue;
                const stock = if (track_harvest) projection: {
                    const observed = record.foodUntilNextIncrease(self.now);
                    if (observed.next_increase) |due| {
                        if (self.next_increase == null or food.Time.order(due, self.next_increase.?) == .lt) self.next_increase = due;
                    }
                    break :projection observed.units;
                } else record.foodUnits(self.now);
                if (stock != .zero) return .{ .source = .{ .basket = id }, .expected = stock, .distance = distance };
            }
            self.coords = if (self.chunks) |*chunks| chunks.next() orelse return null else return null;
            if (self.warehouses.food_count != 0) self.references = self.warehouses.claims.chunkReferences(self.coords);
            self.basket_ids = self.baskets.inChunk(self.coords);
        }
    }
};

/// An ordered local snapshot for evaluating departures at future spoilage
/// boundaries. Physical additions and configuration edits invalidate it via
/// the ordinary local notifications. No later speculative debit is committed.
pub const Forecast = struct {
    payers: std.ArrayList(Payer) = .empty,
    tick: food.Tick,
    first_unexpired: usize = 0,

    const Payer = struct {
        debit: Debit,
        tick: food.Tick,
        decay: enum { warehouse, crate, protected },

        fn project(self: *Payer, tick: food.Tick) void {
            const elapsed = tick.elapsedSince(self.tick);
            if (elapsed == 0) return;
            const before = self.debit.expected;
            self.debit.expected = switch (self.decay) {
                .warehouse => (food.WarehouseStock{ .units = before, .settled_tick = self.tick }).project(tick).units,
                .crate => .init(@intCast(before.count() -| (elapsed *| food.units_lost_per_tick))),
                .protected => before,
            };
            self.tick = tick;
        }
    };

    pub const Transfer = struct {
        payment: food.Payment,
        origin_debit: food.Units,
    };

    pub fn init(a: std.mem.Allocator, warehouses: *const storage.State, baskets: *const gatherers.State, now: food.Time, shape: coverage.Shape) !Forecast {
        var result: Forecast = .{ .tick = .at(now) };
        errdefer result.deinit(a);
        var sources = Sources.init(warehouses, baskets, now, shape);
        while (sources.next(false)) |debit| try result.payers.append(a, .{
            .debit = debit,
            .tick = result.tick,
            .decay = switch (debit.source) {
                .warehouse => .warehouse,
                .basket => |id| if (baskets.get(id).?.enabled) .protected else .crate,
            },
        });
        if (sources.arrival_pending) return error.FoodArrivalPending;
        std.mem.sortUnstable(Payer, result.payers.items, {}, struct {
            fn less(_: void, left: Payer, right: Payer) bool {
                return debitLessThan({}, left.debit, right.debit);
            }
        }.less);
        return result;
    }

    pub fn deinit(self: *Forecast, a: std.mem.Allocator) void {
        self.payers.deinit(a);
    }

    pub fn project(self: *Forecast, tick: food.Tick) void {
        std.debug.assert(@backingInt(tick) >= @backingInt(self.tick));
        self.tick = tick;
    }

    pub fn transfer(self: *Forecast, load: Load, cost: food.Units) ?Transfer {
        var remaining: u64 = cost.count();
        var origin_debit = load.crate.units;
        var receiver: food.Units = .zero;
        const first = self.first_unexpired;
        for (self.payers.items[first..], first..) |*payer, index| {
            // A dense neighborhood often funds a fee from just its first few
            // sources. Settle the sources actually consulted at this phase.
            payer.project(self.tick);
            if (payer.debit.expected == .zero) {
                if (index == self.first_unexpired) self.first_unexpired += 1;
                continue;
            }
            var debit = payer.debit;
            const origin = load.origin.eql(debit.source);
            if (origin) debit.units = load.crate.units;
            const from_stock = fund(&debit, &remaining);
            if (origin) origin_debit = debit.units;
            if (load.receiver) |id| if ((Source{ .warehouse = id }).eql(debit.source)) {
                receiver = .init(from_stock);
            };
            if (remaining == 0) break;
        }
        if (remaining >= load.crate.units.count()) return null;
        return .{
            .payment = .{ .cost = cost, .external = .init(cost.count() - @as(u32, @intCast(remaining))), .receiver = receiver },
            .origin_debit = origin_debit,
        };
    }
};

fn fund(debit: *Debit, remaining: *u64) u32 {
    const from_stock: u32 = @intCast(@min(remaining.*, debit.expected.count() -| debit.units.count()));
    remaining.* -= from_stock;
    debit.units = .init(debit.units.count() + from_stock);
    return from_stock;
}

pub const Plan = struct {
    now: food.Time,
    cost: Cost,
    available: u64 = 0,
    external: food.Units = .zero,
    receiver: food.Units = .zero,
    load: ?Load = null,
    debits: std.ArrayList(Debit) = .empty,

    pub fn prepare(allocator: std.mem.Allocator, warehouses: *const storage.State, baskets: *const gatherers.State, now: food.Time, location: coverage.Shape, cost: Cost, load: ?Load) !Plan {
        if (!now.isValid()) return error.InvalidTime;
        if (load) |cargo| if (!cargo.crate.isValid() or
            (cargo.receiver != null and (Source{ .warehouse = cargo.receiver.? }).eql(cargo.origin))) return error.InvalidLoad;

        var result: Plan = .{ .now = now, .cost = cost, .load = load };
        errdefer result.deinit(allocator);
        if (load == null and cost.total() == 0) return result;

        var sources = Sources.init(warehouses, baskets, now, location);
        var found_origin = false;
        while (sources.next(false)) |candidate| {
            var debit = candidate;
            if (load) |cargo| if (cargo.origin.eql(debit.source)) {
                if (cargo.crate.units.count() > debit.expected.count()) return error.InvalidLoad;
                debit.units = cargo.crate.units;
                found_origin = true;
            };
            result.available += debit.expected.count() - debit.units.count();
            try result.debits.append(allocator, debit);
        }
        if (sources.arrival_pending) return error.FoodArrivalPending;
        if (load != null and !found_origin) return error.InvalidLoad;

        if (!result.affordable()) {
            result.debits.deinit(allocator);
            result.debits = .empty;
            return result;
        }

        std.mem.sortUnstable(Debit, result.debits.items, {}, debitLessThan);
        var remaining = cost.total();
        var retained: usize = 0;
        for (result.debits.items) |candidate| {
            var debit = candidate;
            const from_stock = fund(&debit, &remaining);
            if (load) |cargo| if (cargo.receiver) |receiver| {
                if ((Source{ .warehouse = receiver }).eql(candidate.source)) result.receiver = .init(from_stock);
            };
            if (debit.units == .zero) continue;
            result.debits.items[retained] = debit;
            retained += 1;
        }
        result.debits.items.len = retained;
        result.external = .init(@intCast(cost.total() - remaining));
        return result;
    }

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        self.debits.deinit(allocator);
        self.debits = .empty;
    }

    pub fn affordable(self: Plan) bool {
        // Spending the entire intended load would leave no freight job.
        const cargo_available = if (self.load) |cargo| cargo.crate.units.count() - 1 else 0;
        return self.cost.total() <= self.available + cargo_available;
    }

    pub fn shortage(self: Plan) ?Shortage {
        return if (self.affordable()) null else .{ .cost = self.cost, .available = self.available };
    }

    pub fn hasWarehouseDebits(self: Plan) bool {
        return self.debits.items.len > 0 and self.debits.items[0].source == .warehouse;
    }

    pub fn shipment(self: Plan, arrival: food.Time) !food.Shipment {
        const load = self.load orelse return error.InvalidLoad;
        if (!self.affordable()) return error.Unaffordable;
        return food.Shipment.project(load.crate, .{
            .cost = .init(@intCast(self.cost.total())),
            .external = self.external,
            .receiver = self.receiver,
        }, self.now, arrival);
    }

    /// Validate the lifetime, time, and balance of every payer before writing
    /// any. The caller also validates job slots, cargo and reservations.
    pub fn validate(self: Plan, warehouses: *const storage.State, baskets: *const gatherers.State) !void {
        if (!self.affordable()) return error.Unaffordable;
        if (self.hasWarehouseDebits()) try warehouses.ensureRevision();
        const tick: food.Tick = .at(self.now);
        for (self.debits.items) |debit| switch (debit.source) {
            .warehouse => |id| {
                const record = warehouses.get(id) orelse return error.StalePayment;
                if (record.material != .food_crate or @backingInt(record.food_stock.settled_tick) > @backingInt(tick) or
                    record.food_stock.project(tick).units != debit.expected) return error.StalePayment;
                try record.ensureRevision();
            },
            .basket => |id| {
                const record = baskets.get(id) orelse return error.StalePayment;
                if (food.Time.order(record.anchor, self.now) == .gt or record.foodUnits(self.now) != debit.expected) return error.StalePayment;
            },
        };
    }

    /// Commit in the same authoritative turn as validation, after all fallible
    /// preparation. A cargo origin's debit already includes its intended load.
    pub fn commit(self: Plan, warehouses: *storage.State, baskets: *gatherers.State) void {
        self.applyDebits(warehouses, baskets);
        self.refreshWarehouseBalance(warehouses);
    }

    /// Freight uses the same debit stage, then installs its promised arrival
    /// before refreshing pair state against the complete stock transition.
    pub fn applyDebits(self: Plan, warehouses: *storage.State, baskets: *gatherers.State) void {
        const tick: food.Tick = .at(self.now);
        for (self.debits.items) |debit| if (debit.source == .warehouse) {
            warehouses.pruneWarehouseFoodBalance(debit.source.warehouse, tick);
        };
        for (self.debits.items) |debit| switch (debit.source) {
            .warehouse => |id| {
                warehouses.getPtr(id).?.spendFood(debit.units, tick) catch unreachable;
            },
            .basket => |id| baskets.commitFoodDebit(id, self.now, debit.units),
        };
        if (self.hasWarehouseDebits()) warehouses.commitChanged();
    }

    pub fn refreshWarehouseBalance(self: Plan, warehouses: *storage.State) void {
        for (self.debits.items) |debit| if (debit.source == .warehouse) {
            warehouses.pruneWarehouseFoodBalance(debit.source.warehouse, .at(self.now));
        };
    }
};

fn debitLessThan(_: void, a: Debit, b: Debit) bool {
    if (std.meta.activeTag(a.source) != std.meta.activeTag(b.source)) return a.source == .warehouse;
    if (a.distance != b.distance) return a.distance < b.distance;
    return switch (a.source) {
        .warehouse => |id| id.id < b.source.warehouse.id,
        .basket => |id| id < b.source.basket,
    };
}

test "local payment spends warehouses first and combines baskets in distance order" {
    const allocator = std.testing.allocator;
    const size: coverage.Cell = .{ 256, 160, 128 };
    const now: food.Time = .{ .milliseconds = 30_000 };
    var warehouses = storage.State.init(1, size);
    defer warehouses.deinit(allocator);
    var baskets: gatherers.State = .{};
    defer baskets.deinit(allocator);
    const geometry = try storage.Geometry.fromMinimum(size, .{ 254, 31, 63 }, .{ 5, 5 });
    const warehouse = try warehouses.registerWithRole(allocator, geometry, .food_crate, .requesting);
    try warehouses.getPtr(warehouse.identity).?.putFood(try .init(.init(100)), .at(now));
    _ = try warehouses.getPtr(warehouse.identity).?.setEnabled(false);
    try baskets.restore(allocator, .{ .world_columns = .{ 8, 5 } }, &.{
        .{ .id = 1, .position = .{ 9, 36, 64 }, .units = .init(90), .anchor = now, .basis_seconds = 60 },
        .{ .id = 2, .position = .{ 10, 36, 64 }, .units = .init(60), .anchor = now, .enabled = false },
        .{ .id = 3, .position = .{ 69, 36, 64 }, .units = .init(1000), .anchor = now, .enabled = false },
    }, 4, now);
    const location: coverage.Shape = .point(.{ 8, 36, 64 });
    try std.testing.expect(canPay(&warehouses, &baskets, now, location, 250));
    try std.testing.expect(!canPay(&warehouses, &baskets, now, location, 251));

    var rejected = try Plan.prepare(allocator, &warehouses, &baskets, now, location, .{ .labor = 251 }, null);
    defer rejected.deinit(allocator);
    try std.testing.expectEqual(250, rejected.shortage().?.available);
    try std.testing.expectEqual(0, rejected.debits.items.len);
    try std.testing.expectError(error.Unaffordable, rejected.validate(&warehouses, &baskets));
    try std.testing.expectEqual(100, warehouses.get(warehouse.identity).?.food_stock.units.count());

    var plan = try Plan.prepare(allocator, &warehouses, &baskets, now, location, .{ .labor = 200 }, null);
    defer plan.deinit(allocator);
    try std.testing.expectEqual(250, plan.available);
    try std.testing.expectEqual(3, plan.debits.items.len);
    try std.testing.expect(plan.debits.items[0].source.eql(.{ .warehouse = warehouse.identity }));
    try std.testing.expect(plan.debits.items[1].source.eql(.{ .basket = 1 }));
    try std.testing.expect(plan.debits.items[2].source.eql(.{ .basket = 2 }));
    try std.testing.expectEqual(100, plan.debits.items[0].units.count());
    try std.testing.expectEqual(90, plan.debits.items[1].units.count());
    try std.testing.expectEqual(10, plan.debits.items[2].units.count());

    try plan.validate(&warehouses, &baskets);
    plan.commit(&warehouses, &baskets);
    try std.testing.expectError(error.StalePayment, plan.validate(&warehouses, &baskets));
    try std.testing.expectEqual(.zero, warehouses.get(warehouse.identity).?.food_stock.units);
    try std.testing.expectEqual(.zero, baskets.get(1).?.units);
    try std.testing.expectEqual(50, baskets.get(2).?.units.count());
    try std.testing.expectEqual(1000, baskets.get(3).?.units.count());
}

test "warehouse ties use registration identity before stopped or nearer basket stock" {
    const allocator = std.testing.allocator;
    const size: coverage.Cell = .{ 256, 160, 128 };
    var warehouses = storage.State.init(1, size);
    defer warehouses.deinit(allocator);
    var baskets: gatherers.State = .{};
    defer baskets.deinit(allocator);
    const right = try warehouses.register(allocator, try .fromMinimum(size, .{ 40, 40, 64 }, .{ 1, 1 }), .food_crate);
    const left = try warehouses.register(allocator, try .fromMinimum(size, .{ 20, 40, 64 }, .{ 1, 1 }), .food_crate);
    try warehouses.getPtr(right.identity).?.putFood(try .init(.init(300)), .zero);
    _ = try warehouses.getPtr(right.identity).?.setEnabled(false);
    try warehouses.getPtr(left.identity).?.putFood(try .init(.init(800)), .zero);
    try baskets.restore(allocator, .{ .world_columns = .{ 8, 5 } }, &.{
        .{ .id = 1, .position = .{ 31, 40, 64 }, .units = .init(1000), .enabled = false },
    }, 2, .{});

    var plan = try Plan.prepare(allocator, &warehouses, &baskets, .{}, .point(.{ 30, 40, 64 }), .{ .labor = 550 }, null);
    defer plan.deinit(allocator);
    try plan.validate(&warehouses, &baskets);
    plan.commit(&warehouses, &baskets);
    try std.testing.expectEqual(.zero, warehouses.get(right.identity).?.food_stock.units);
    try std.testing.expectEqual(550, warehouses.get(left.identity).?.food_stock.units.count());
    try std.testing.expectEqual(1000, baskets.get(1).?.units.count());
}

test "food freight sets aside cargo and spends local stock before cargo" {
    const allocator = std.testing.allocator;
    const size: coverage.Cell = .{ 256, 160, 128 };
    var warehouses = storage.State.init(1, size);
    defer warehouses.deinit(allocator);
    var baskets: gatherers.State = .{};
    defer baskets.deinit(allocator);
    const geometry = try storage.Geometry.fromMinimum(size, .{ 20, 40, 64 }, .{ 1, 1 });
    const sender = try warehouses.register(allocator, geometry, .food_crate);
    const record = warehouses.getPtr(sender.identity).?;
    try record.putFood(try .init(.init(1000)), .zero);
    try record.putFood(try .init(.init(100)), .zero);
    const load: Load = .{ .origin = .{ .warehouse = sender.identity }, .crate = try .init(.init(1000)) };
    var plan = try Plan.prepare(allocator, &warehouses, &baskets, .{}, .warehouse(size, geometry), .{ .delivery = 200 }, load);
    defer plan.deinit(allocator);
    try std.testing.expectEqual(100, plan.available);
    try std.testing.expectEqual(100, plan.external.count());
    try std.testing.expectEqual(1, plan.debits.items.len);
    try std.testing.expectEqual(1100, plan.debits.items[0].units.count());
    const shipment = try plan.shipment(.{ .milliseconds = 50_000 });
    try std.testing.expectEqual(900, shipment.departing.units.count());
    try std.testing.expectEqual(850, shipment.delivered.?.units.count());
    try std.testing.expectEqual(50, shipment.spoiled.count());
    try plan.validate(&warehouses, &baskets);
    plan.commit(&warehouses, &baskets);
    try std.testing.expectEqual(.zero, record.food_stock.units);
}

test "food freight payment cannot revive a pair stopped by warehouse spoilage" {
    const allocator = std.testing.allocator;
    const size: coverage.Cell = .{ 256, 160, 128 };
    var warehouses = storage.State.init(1, size);
    defer warehouses.deinit(allocator);
    var baskets: gatherers.State = .{};
    defer baskets.deinit(allocator);
    const source = try warehouses.register(allocator, try .fromMinimum(size, .{ 20, 40, 64 }, .{ 2, 2 }), .food_crate);
    const receiver = try warehouses.register(allocator, try .fromMinimum(size, .{ 120, 40, 64 }, .{ 2, 2 }), .food_crate);
    warehouses.getPtr(source.identity).?.food_stock.units = .init(6400);
    warehouses.getPtr(receiver.identity).?.food_stock.units = .init(5550);
    const pair = storage.balance_pairs.Pair.init(source.identity, receiver.identity);
    try warehouses.restoreBalancePair(allocator, pair, .first_to_second);

    const now: food.Time = .{ .milliseconds = 30_000 };
    try std.testing.expectEqual(null, warehouses.activeBalanceDirectionAt(pair, .at(now)));
    var plan = try Plan.prepare(allocator, &warehouses, &baskets, now, .warehouse(size, receiver.geometry), .{ .labor = 400 }, null);
    defer plan.deinit(allocator);
    try plan.validate(&warehouses, &baskets);
    plan.commit(&warehouses, &baskets);

    try std.testing.expectEqual(@as(u32, 4850), warehouses.get(receiver.identity).?.food_stock.units.count());
    try std.testing.expectEqual(null, warehouses.balance_state.direction(pair));
}
