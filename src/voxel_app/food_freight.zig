//! Candidate geometry, economic admission and time-dependent food freight.
const std = @import("std");
const food = @import("food.zig");
const coverage = @import("food_coverage.zig");
const payment = @import("food_payment.zig");
const warehouses = @import("warehouse_state.zig");
const gatherer = @import("gatherer_state.zig");
const geometry = @import("supply_geometry.zig");
const balance = @import("warehouse_balance.zig");
const pairs = @import("warehouse_balance_state.zig");
const Identity = warehouses.Identity;
const Time = food.Time;

pub const basket_range = geometry.basket_range;
const basket_range_squared = 4 * basket_range * basket_range;
// The exact warehouse transition drains any supported physical balance by
// this many ticks. Stopped baskets decay sooner and enabled ones stay fixed
// between harvest notifications.
const max_food_spoilage_ticks = 109;

pub const Origin = union(enum) { basket: gatherer.Id, warehouse: Identity };

pub fn object(world_session: u64, origin: Origin) Identity {
    return switch (origin) {
        .warehouse => |id| id,
        .basket => |id| .{ .world_session = world_session, .kind = .gatherer, .id = id, .lifetime = id },
    };
}

fn originFor(id: Identity) Origin {
    return if (id.kind == .warehouse) .{ .warehouse = id } else .{ .basket = id.id };
}

pub const Offer = struct {
    origin: Origin,
    destination: Identity,
    route: geometry.WarehousePair,
    proof: ?balance.NeighborProof = null,

    pub fn shape(self: Offer, storage: *const warehouses.State) ?coverage.Shape {
        return switch (self.origin) {
            .warehouse => |id| .warehouse(storage.world_size, (storage.get(id) orelse return null).geometry),
            .basket => .point(self.route.pickup),
        };
    }
};

pub const basketInRange = geometry.basketInRange;
pub const basketRoute = geometry.basketRoute;

/// The preflight provides the actual pair outcome after all endpoint debits
/// and the promised amount. Record it only after the cargo acceptance commits.
pub const PairUpdate = struct { pair: pairs.Pair, direction: ?pairs.Direction };

pub fn preparePair(a: std.mem.Allocator, storage: *warehouses.State, pending: ?PairUpdate) !void {
    const update = pending orelse return;
    if (update.direction == null) return;
    const first = storage.get(update.pair.first).?;
    const second = storage.get(update.pair.second).?;
    try storage.balance_state.prepare(a, update.pair, first.balance_configuration_revision, second.balance_configuration_revision);
}

pub fn commitPair(storage: *warehouses.State, pending: ?PairUpdate) void {
    const update = pending orelse return;
    if (update.direction) |direction| {
        for ([_]Identity{ update.pair.first, update.pair.second }) |id| {
            const record = storage.get(id).?;
            const revision = record.balance_configuration_revision;
            if (storage.balance_state.configuration(id) != revision) storage.balance_state.clearEndpoint(id, revision);
        }
        storage.balance_state.activateAssumeCapacity(update.pair, direction);
    } else storage.balance_state.clearPair(update.pair);
}

pub const Prepared = struct {
    payment: payment.Plan,
    shipment: food.Shipment,
    pair: ?PairUpdate,
    threshold: food.Threshold,
};

pub const Evaluation = union(enum) { ready: Prepared, retry: Time, blocked, shortage: payment.Shortage };

const Candidate = struct {
    offer: Offer,
    destination: warehouses.Record,
    source: ?warehouses.Record = null,
    basket: ?gatherer.Record = null,
    pair: ?pairs.Pair = null,
    direction: ?pairs.Direction = null,
    retained: ?pairs.Direction = null,
    threshold: food.Threshold,

    fn intended(self: Candidate, now: Time) ?payment.Load {
        const load = if (self.source) |source|
            food.Crate.init(.init(@min(food.units_per_crate, source.food_stock.units.count()))) catch return null
        else
            self.basket.?.exportLoad(now) orelse return null;
        return .{
            .origin = switch (self.offer.origin) {
                .warehouse => |id| .{ .warehouse = id },
                .basket => |id| .{ .basket = id },
            },
            .crate = load,
            .receiver = self.destination.identity,
        };
    }

    fn settle(self: *Candidate, tick: food.Tick) void {
        self.destination.food_stock = self.destination.food_stock.project(tick);
        if (self.source) |*source| source.food_stock = source.food_stock.project(tick);
        if (self.retained) |actual| {
            const from = balance.FoodFill.fromRecord(self.source.?);
            const to = balance.FoodFill.fromRecord(self.destination);
            const remains = if (self.direction == actual)
                balance.activeFoodDirection(from, to)
            else
                balance.activeFoodDirection(to, from);
            if (!remains) self.retained = null;
        }
    }

    fn wantsTrip(self: Candidate) bool {
        // A receiver must gain edible units even when it pays. Emptying some
        // of its own stock cannot make an already full receiver admissible.
        if (self.destination.foodAdmissionRoom() == .zero) return false;
        if (self.pair != null) {
            if (self.retained != null and self.retained != self.direction) return false;
            return balance.canBalanceFood(balance.FoodFill.fromRecord(self.source.?), balance.FoodFill.fromRecord(self.destination), if (self.retained != null) .active else .idle);
        }
        if (self.source) |source| if (source.role == .normal and self.destination.role == .normal) {
            return source.food_stock.units != .zero;
        };
        // Directed deficit is evaluated before any of the new payment.
        return self.destination.foodDirectedDeficit().count() >= food.directed_minimum_deficit;
    }

    fn admit(self: Candidate, shipment: food.Shipment, source_debit: food.Units) ?struct { pair: ?PairUpdate = null } {
        if (!shipment.admits(self.threshold)) return null;
        const delivered = shipment.delivered.?.units;
        const debit = shipment.payment.receiver.count();
        const dest_after_payment = food.Units.init(self.destination.food_stock.units.count() - debit);
        const room = self.destination.foodCapacity().admissionRoom(dest_after_payment, self.destination.food_incoming, .zero);
        if (delivered.count() > room.count()) return null;
        const pair = self.pair orelse return .{};
        const from = balance.FoodFill.fromRecord(self.source.?);
        const to = balance.FoodFill.fromRecord(self.destination);
        var after_from = from;
        var after_to = to;
        after_from.stock -= source_debit.count();
        after_to.stock -= debit;
        after_to.incoming += delivered.count();
        if (!balance.improvesFoodBalance(from, to, after_from, after_to)) return null;
        return .{ .pair = .{ .pair = pair, .direction = if (balance.activeFoodDirection(after_from, after_to)) self.direction else null } };
    }
};

/// At most two phases per 30-second interval can affect a shipment. The
/// departure crossing also projects stock decay. A coincident arrival crossing
/// is handled by the same projection, with no intermediate impossible state.
fn nextCrossing(departure: Time, duration_ms: u64) ?Time {
    const interval = food.decay_interval_ms;
    const depart_phase = departure.milliseconds % interval;
    const arrival_phase = (depart_phase + duration_ms % interval) % interval;
    const elapsed = @min(interval - depart_phase, interval - arrival_phase);
    return .{ .milliseconds = std.math.add(u64, departure.milliseconds, elapsed) catch return null };
}

fn scheduledArrival(departure: Time, trip: geometry.Haul) ?Time {
    const travel: food.Travel = .{ .duration_ms = trip.milliseconds, .cost = .zero };
    return travel.arrival(departure) catch null;
}

fn economicsPossible(threshold: food.Threshold, trip: geometry.Haul) bool {
    return economicsPossibleForLoad(threshold, trip, food.units_per_crate);
}

fn economicsPossibleForLoad(threshold: food.Threshold, trip: geometry.Haul, units: u32) bool {
    // An optimistic full crate, all fees paid externally, and minimum transit
    // spoilage can exclude a route regardless of later local resource changes.
    const spoilage = food.units_lost_per_tick * (trip.milliseconds / food.decay_interval_ms);
    const best = units -| spoilage;
    return best != 0 and switch (threshold) {
        .majority => best > trip.food + spoilage,
        .one_third => 2 * best >= trip.food + spoilage,
    };
}

pub fn evaluate(a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, offer: Offer) !Evaluation {
    const destination = storage.get(offer.destination) orelse return .blocked;
    if (destination.material != .food_crate or !destination.enabled or destination.active == 0) return .blocked;
    var candidate: Candidate = .{ .offer = offer, .destination = destination, .threshold = if (destination.role == .requesting) .one_third else .majority };
    if (!economicsPossible(candidate.threshold, offer.route.haul)) return .blocked;
    switch (offer.origin) {
        .basket => |id| {
            const basket = baskets.get(id) orelse return .blocked;
            const route = basketRoute(storage.world_size, basket.position, destination.geometry) orelse return .blocked;
            if (!std.meta.eql(route, offer.route)) return .blocked;
            candidate.basket = basket.*;
            if (basket.exportLoad(now) == null) return if (basket.nextExport(now)) |at| .{ .retry = at } else .blocked;
        },
        .warehouse => |id| {
            const source = storage.get(id) orelse return .blocked;
            if (source.material != .food_crate or !balance.eligiblePair(storage.world_size[0], .fromRecord(source), .fromRecord(destination))) return .blocked;
            // Configuration is generation-bound by matching and route endpoints
            // are stable during a registration lifetime.
            const proof = offer.proof orelse return .blocked;
            if (proof.generation != storage.balance_topology.generation or !proof.source.eql(id) or !proof.destination.eql(destination.identity)) return .blocked;
            if (source.next_warehouse_dispatch_ms > now.milliseconds) return .{ .retry = .{ .milliseconds = source.next_warehouse_dispatch_ms } };
            candidate.source = source;
            if (source.role == .normal and destination.role == .normal and source.active > 0) {
                const pair = pairs.Pair.init(source.identity, destination.identity);
                candidate.pair = pair;
                candidate.direction = if (pair.first.eql(source.identity)) .first_to_second else .second_to_first;
                candidate.retained = storage.activeBalanceDirectionAt(pair, .at(now));
            }
        },
    }
    candidate.settle(.at(now));
    const load = candidate.intended(now) orelse return .blocked;
    if (!economicsPossibleForLoad(candidate.threshold, offer.route.haul, load.crate.units.count())) return .blocked;
    const shape = offer.shape(storage).?;
    const cost: payment.Cost = .{ .delivery = offer.route.haul.food };
    var shortage: ?payment.Shortage = null;
    if (candidate.wantsTrip()) {
        var plan = try payment.Plan.prepare(a, storage, baskets, now, shape, cost, load);
        errdefer plan.deinit(a);
        shortage = plan.shortage();
        if (plan.affordable()) {
            const arrival = scheduledArrival(now, offer.route.haul);
            const shipment = if (arrival) |at| try plan.shipment(at) else null;
            var from: food.Units = load.crate.units;
            if (offer.origin == .warehouse) for (plan.debits.items) |debit| {
                if (debit.source == .warehouse and debit.source.warehouse.eql(offer.origin.warehouse)) {
                    from = debit.units;
                    break;
                }
            };
            if (shipment) |projected| if (candidate.admit(projected, from)) |decision| {
                return .{ .ready = .{ .payment = plan, .shipment = projected, .pair = decision.pair, .threshold = candidate.threshold } };
            };
        }
        plan.deinit(a);
    }
    // An unchanged enabled basket cannot afford a trip later if it is already
    // short: other stock only decays before a harvest or other inventory event.
    if (shortage) |reason| return .{ .shortage = reason };

    // Predict breakpoints from the unchanged state. A real harvest, arrival
    // or inventory edit reconsiders independently and can replace this deadline.
    var payers = try payment.Forecast.init(a, storage, baskets, now, shape);
    defer payers.deinit(a);
    const basket_harvest = if (candidate.basket) |basket| basket.nextHarvest(now) else null;
    const latest_tick = @backingInt(food.Tick.at(now)) + max_food_spoilage_ticks;
    var cursor = now;
    while (nextCrossing(cursor, offer.route.haul.milliseconds)) |next| {
        if (@backingInt(food.Tick.at(next)) > latest_tick) break;
        if (basket_harvest) |harvest| if (Time.order(next, harvest) != .lt) break;
        cursor = next;
        candidate.settle(.at(next));
        const projected_load = candidate.intended(next) orelse break;
        if (!economicsPossibleForLoad(candidate.threshold, offer.route.haul, projected_load.crate.units.count())) break;
        if (!candidate.wantsTrip()) continue;
        payers.project(.at(next));
        const funding = payers.transfer(projected_load, .init(@intCast(cost.delivery))) orelse break;
        const arrival = scheduledArrival(next, offer.route.haul) orelse break;
        const shipment = try food.Shipment.project(projected_load.crate, funding.payment, next, arrival);
        if (candidate.admit(shipment, funding.origin_debit) != null) return .{ .retry = next };
    }
    return .blocked;
}

pub fn pairCountAfter(storage: *const warehouses.State, pending: ?PairUpdate) usize {
    const count = storage.balance_state.count();
    const update = pending orelse return count;
    return count + @intFromBool(update.direction != null and storage.balance_state.direction(update.pair) == null);
}

const DeadlineQueue = @import("deadline_queue.zig");
const Zones = @import("extraction_zone.zig");
const retry_ms = 100;

// Any qualifying trip costs at most 2000 units even at zero spoilage.
// This bounds cell displacement to 1000 m. Round outward by the maximum
// possible side-cell offsets before using a warehouse center query.
const candidate_range = 1000 + 2 * (warehouses.layout.max_columns + warehouses.layout.levels);
const candidate_range_squared = 4 * candidate_range * candidate_range;

pub const Attempt = union(enum) { accepted, food_pending, changed, capacity, paused, retry: anyerror };
pub const Stats = struct { starts: u64 = 0, examinations: u64 = 0, previews: u64 = 0 };

const Pending = struct {
    queue: std.Deque(Identity) = .empty,
    members: std.AutoHashMapUnmanaged(Identity, void) = .empty,

    fn deinit(self: *Pending, a: std.mem.Allocator) void {
        self.queue.deinit(a);
        self.members.deinit(a);
    }

    fn put(self: *Pending, a: std.mem.Allocator, id: Identity) !void {
        if (self.members.contains(id)) return;
        try self.members.ensureUnusedCapacity(a, 1);
        try self.queue.pushBack(a, id);
        self.members.putAssumeCapacityNoClobber(id, {});
    }

    fn pop(self: *Pending) ?Identity {
        const id = self.queue.popFront() orelse return null;
        _ = self.members.remove(id);
        return id;
    }
};

const Change = union(enum) { warehouse: geometry.Cell, payer: coverage.Shape };

const Discovery = struct {
    change: Change,
    warehouses: balance.Query,
    chunks: Zones.ChunkIterator,
    chunk: ?geometry.Cell = null,
    basket_index: usize = 0,
    basket_revision: u64 = 0,
    warehouses_done: bool = false,
};

const Scan = struct {
    id: Identity,
    query: balance.Query,
    witness: ?balance.WitnessQuery = null,
    route: ?Offer = null,
    nearest: ?Offer = null,
    retry_at: ?Time = null,

    fn retry(self: *Scan, at: Time) void {
        self.retry_at = if (self.retry_at) |old| (if (Time.order(at, old) == .lt) at else old) else at;
    }
};

/// Events retain one scan cursor, one deadline per sender, and one selected
/// offer while a sender awaits its food turn. The existing center and basket
/// chunk indexes supply candidates without materializing adjacency lists.
pub const Scheduler = struct {
    world_session: u64 = 0,
    world_size: geometry.Cell = .{ 0, 0, 0 },
    pending: Pending = .{},
    capacity: Pending = .{},
    capacity_ready: usize = 0,
    changes: std.Deque(Change) = .empty,
    change_keys: std.AutoHashMapUnmanaged(Change, void) = .empty,
    discovery: ?Discovery = null,
    rediscover: bool = false,
    scan: ?Scan = null,
    deadlines: [2]DeadlineQueue = .{ .{}, .{} },
    waiting: std.AutoHashMapUnmanaged(Identity, Offer) = .empty,
    preferred: std.AutoHashMapUnmanaged(Identity, Identity) = .empty,
    requester_turns: std.AutoHashMapUnmanaged(Identity, Identity) = .empty,
    allowed: ?Identity = null,
    discover_first: bool = true,
    stats: Stats = .{},

    pub fn deinit(self: *Scheduler, a: std.mem.Allocator) void {
        self.pending.deinit(a);
        self.capacity.deinit(a);
        self.changes.deinit(a);
        self.change_keys.deinit(a);
        for (&self.deadlines) |*queue| queue.deinit(a);
        self.waiting.deinit(a);
        self.preferred.deinit(a);
        self.requester_turns.deinit(a);
        self.* = .{};
    }

    pub fn rebuild(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State) !void {
        var replacement: Scheduler = .{ .world_session = storage.world_session, .world_size = storage.world_size };
        errdefer replacement.deinit(a);
        if (storage.food_count != 0) {
            var records = storage.records.valueIterator();
            while (records.next()) |record| {
                if (record.material == .food_crate and record.enabled and record.role != .requesting and record.food_stock.units != .zero)
                    try replacement.pending.put(a, record.identity);
            }
            var ids = baskets.records.keyIterator();
            while (ids.next()) |id| if (baskets.get(id.*).?.units != .zero) {
                try replacement.pending.put(a, object(storage.world_session, .{ .basket = id.* }));
            };
        }
        self.deinit(a);
        self.* = replacement;
    }

    pub fn warehouseChanged(self: *Scheduler, a: std.mem.Allocator, before: ?warehouses.Record, after: ?warehouses.Record) !void {
        const record = after orelse before orelse return;
        if (record.material != .food_crate and (before == null or before.?.material != .food_crate)) return;
        try self.change(a, .{ .warehouse = record.geometry.origin });
        if (after != null and record.material == .food_crate and record.enabled and
            record.role != .requesting and record.food_stock.units != .zero)
        {
            try self.enqueue(a, record.identity);
        } else {
            self.removeWait(record.identity);
            self.deadlines[deadlineIndex(.warehouse)].remove(record.identity.id);
        }
        if (after == null or record.material != .food_crate) _ = self.requester_turns.remove(record.identity);
    }

    pub fn basketChanged(self: *Scheduler, a: std.mem.Allocator, id: gatherer.Id, _: geometry.Cell) !void {
        try self.enqueue(a, object(self.world_session, .{ .basket = id }));
    }

    pub fn payerChanged(self: *Scheduler, a: std.mem.Allocator, shape: coverage.Shape) !void {
        try self.change(a, .{ .payer = shape });
    }

    fn change(self: *Scheduler, a: std.mem.Allocator, event: Change) !void {
        if (self.change_keys.contains(event)) {
            // The pending scan may already have passed an affected sender.
            if (self.discovery) |active| {
                if (std.meta.eql(active.change, event)) self.rediscover = true;
            }
            return;
        }
        try self.change_keys.ensureUnusedCapacity(a, 1);
        try self.changes.pushBack(a, event);
        self.change_keys.putAssumeCapacityNoClobber(event, {});
    }

    fn removeWait(self: *Scheduler, id: Identity) void {
        if (self.waiting.fetchRemove(id)) |entry| {
            if (self.preferred.get(entry.value.destination)) |owner| if (owner.eql(id)) {
                _ = self.preferred.remove(entry.value.destination);
            };
        }
    }

    fn enqueue(self: *Scheduler, a: std.mem.Allocator, id: Identity) !void {
        try self.pending.put(a, id);
        self.deadlines[deadlineIndex(id.kind)].remove(id.id);
        self.removeWait(id);
    }

    pub fn retryOrigin(self: *Scheduler, a: std.mem.Allocator, origin: Origin) !void {
        try self.enqueue(a, object(self.world_session, origin));
    }

    pub fn wakeFood(self: *Scheduler, id: Identity) void {
        self.allowed = id;
    }

    pub fn foodTurnRunnable(self: *const Scheduler, id: Identity) bool {
        return (self.allowed != null and self.allowed.?.eql(id) and self.waiting.contains(id)) or
            self.pending.members.contains(id) or (self.scan != null and self.scan.?.id.eql(id));
    }

    pub fn wakeCapacity(self: *Scheduler) void {
        self.capacity_ready = self.capacity.queue.len;
    }

    fn deadlineIndex(kind: @FieldType(Identity, "kind")) usize {
        return @intFromBool(kind == .gatherer);
    }

    fn at(self: *Scheduler, a: std.mem.Allocator, id: Identity, deadline: Time) !void {
        try self.deadlines[deadlineIndex(id.kind)].insert(a, .{ .id = id.id, .deadline = deadline });
    }

    pub fn nextDeadline(self: *const Scheduler) ?Time {
        const from_warehouse = self.deadlines[0].first() orelse return if (self.deadlines[1].first()) |event| event.deadline else null;
        const from_basket = self.deadlines[1].first() orelse return from_warehouse.deadline;
        return if (Time.order(from_warehouse.deadline, from_basket.deadline) == .gt) from_basket.deadline else from_warehouse.deadline;
    }

    pub fn ready(self: *const Scheduler, now: Time) bool {
        if (self.pending.queue.len != 0 or self.capacity_ready != 0 or self.changes.len != 0 or self.scan != null) return true;
        if (self.allowed) |id| if (self.waiting.contains(id)) return true;
        return if (self.nextDeadline()) |deadline| Time.order(deadline, now) != .gt else false;
    }

    fn discover(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State) !void {
        if (self.discovery == null) {
            const event = self.changes.buffer[self.changes.head];
            if (storage.food_count == 0) {
                self.finishDiscovery(event);
                return;
            }
            const center = switch (event) {
                .warehouse => |cell| geometry.cellCenter(cell),
                .payer => |shape| cellCenterForShape(self.world_size, shape),
            };
            // A pair of at most 5×5×6 envelopes within the 60 m cube has
            // centers less than 128 m apart, even at a far diagonal corner.
            const radius_sq: u128 = if (event == .warehouse) candidate_range_squared else 4 * 128 * 128;
            const bounds = switch (event) {
                .warehouse => |cell| coverage.Shape.point(cell).expanded(self.world_size, basket_range + warehouses.layout.max_columns),
                .payer => |shape| shape.expanded(self.world_size, coverage.radius),
            };
            self.discovery = .{ .change = event, .warehouses = storage.balance_topology.query(center, radius_sq), .chunks = bounds.chunks(self.world_size) };
            return;
        }
        const work = &self.discovery.?;
        if (!work.warehouses_done) {
            switch (work.warehouses.step()) {
                .found => |node| {
                    if (node.material != .food_crate or !node.enabled or node.role == .requesting) return;
                    const record = storage.get(node.identity) orelse return;
                    if (record.food_stock.units == .zero) return;
                    if (work.change == .payer and !work.change.payer.covers(self.world_size[0], .warehouse(self.world_size, record.geometry))) return;
                    try self.enqueue(a, record.identity);
                },
                .done => work.warehouses_done = true,
                .skipped => {},
                .invalidated => self.discovery = null,
            }
            return;
        }
        if (baskets.records.count() == 0) return self.finishDiscovery(work.change);
        const chunk = work.chunk orelse {
            work.chunk = work.chunks.next();
            work.basket_revision = baskets.chunk_revision;
            if (work.chunk == null) self.finishDiscovery(work.change);
            return;
        };
        if (work.basket_revision != baskets.chunk_revision) {
            work.basket_index = 0;
            work.basket_revision = baskets.chunk_revision;
        }
        const ids = baskets.inChunk(chunk);
        if (work.basket_index >= ids.len) {
            work.chunk = null;
            work.basket_index = 0;
            return;
        }
        const id = ids[work.basket_index];
        work.basket_index += 1;
        const basket = baskets.get(id) orelse return;
        if (basket.units.count() < food.directed_minimum_deficit) return;
        if (work.change == .payer and !work.change.payer.covers(self.world_size[0], .point(basket.position))) return;
        try self.enqueue(a, object(self.world_session, .{ .basket = id }));
    }

    fn finishDiscovery(self: *Scheduler, event: Change) void {
        self.discovery = null;
        _ = self.changes.popFront();
        if (self.rediscover) {
            self.rediscover = false;
            self.changes.pushBackAssumeCapacity(event);
        } else _ = self.change_keys.remove(event);
    }

    fn begin(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, id: Identity, now: Time) !void {
        if (storage.food_count == 0) return;
        const center: geometry.Center, const squared: u128 = switch (originFor(id)) {
            .warehouse => |source| blk: {
                const record = storage.get(source) orelse return;
                if (!record.enabled or record.material != .food_crate or record.role == .requesting or record.food_stock.project(.at(now)).units == .zero) return;
                if (now.milliseconds < record.next_warehouse_dispatch_ms) return self.at(a, id, .{ .milliseconds = record.next_warehouse_dispatch_ms });
                break :blk .{ geometry.warehouseCenter(self.world_size[0], record.geometry), candidate_range_squared };
            },
            .basket => |source| blk: {
                const record = baskets.get(source) orelse return;
                if (record.exportLoad(now) == null and record.nextExport(now) == null) return;
                break :blk .{ geometry.cellCenter(record.position), basket_range_squared };
            },
        };
        self.scan = .{ .id = id, .query = storage.balance_topology.query(center, squared) };
    }

    fn centerOf(storage: *const warehouses.State, offer: Offer) geometry.Center {
        return switch (offer.origin) {
            .warehouse => |id| geometry.warehouseCenter(storage.world_size[0], storage.get(id).?.geometry),
            .basket => geometry.cellCenter(offer.route.pickup),
        };
    }

    fn betterDestination(self: *const Scheduler, storage: *const warehouses.State, now: Time, next: Offer, current: Offer) bool {
        const next_dest = storage.get(next.destination).?;
        const current_dest = storage.get(current.destination) orelse return true;
        const center = centerOf(storage, next);
        const width = storage.world_size[0];
        if (next.origin == .warehouse) {
            const from = storage.get(next.origin.warehouse).?;
            const p = balance.destinationPriority(from.role, next_dest.role).?;
            if (p != balance.destinationPriority(from.role, current_dest.role)) return p == 0;
            if (next_dest.role == .requesting) if (self.requester_turns.get(from.identity)) |last| {
                const next_before_cursor = !balance.identityLess(last, next_dest.identity);
                const current_before_cursor = !balance.identityLess(last, current_dest.identity);
                if (next_before_cursor != current_before_cursor) return current_before_cursor;
                return balance.identityLess(next_dest.identity, current_dest.identity);
            };
            if (from.role == .normal and from.active == 0 and next_dest.role == .normal and current_dest.role == .normal) {
                var lhs = balance.FoodFill.fromRecord(next_dest);
                var rhs = balance.FoodFill.fromRecord(current_dest);
                lhs.stock = next_dest.food_stock.project(.at(now)).units.count();
                rhs.stock = current_dest.food_stock.project(.at(now)).units.count();
                switch (balance.compareFoodFill(lhs, rhs)) {
                    .lt => return true,
                    .gt => return false,
                    .eq => {},
                }
            }
        }
        const first = geometry.distanceSquared(width, center, geometry.warehouseCenter(width, next_dest.geometry));
        const second = geometry.distanceSquared(width, center, geometry.warehouseCenter(width, current_dest.geometry));
        return first < second or (first == second and balance.identityLess(next.destination, current.destination));
    }

    fn betterSource(storage: *const warehouses.State, next: Offer, current: Offer) bool {
        if (next.origin != .warehouse or current.origin != .warehouse) return false;
        const destination = storage.get(next.destination) orelse return false;
        const a = storage.get(next.origin.warehouse) orelse return false;
        const b = storage.get(current.origin.warehouse) orelse return true;
        return balance.sourceLess(storage.world_size[0], .fromRecord(destination), .fromRecord(a), .fromRecord(b));
    }

    fn match(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, context: anytype, comptime check: anytype, comptime submit: anytype) !void {
        const scan = &self.scan.?;
        if (scan.query.generation != storage.balance_topology.generation) {
            const id = scan.id;
            self.scan = null;
            return self.enqueue(a, id);
        }
        if (scan.witness) |*witness| {
            switch (witness.step()) {
                .pending => return,
                .suppressed => scan.route = null,
                .invalidated => unreachable,
                .done => {},
            }
            scan.witness = null;
            return;
        }
        if (scan.route) |offer| {
            scan.route = null;
            if (self.isPreferredElsewhere(storage, scan.id, offer)) return;
            self.stats.previews += 1;
            switch (try check(context, offer)) {
                .ready => |prepared| {
                    var plan = prepared.payment;
                    plan.deinit(a);
                    if (scan.nearest == null or self.betterDestination(storage, now, offer, scan.nearest.?)) scan.nearest = offer;
                },
                .retry => |deadline| scan.retry(deadline),
                .blocked, .shortage => {},
            }
            return;
        }
        switch (scan.query.step()) {
            .done => {
                const completed = scan.*;
                self.scan = null;
                if (completed.nearest) |offer| {
                    try self.submitOffer(a, storage, completed.id, offer, now, context, submit);
                } else if (completed.retry_at) |deadline| {
                    if (Time.order(deadline, now) == .gt) {
                        try self.at(a, completed.id, deadline);
                    } else try self.enqueue(a, completed.id);
                }
            },
            .skipped => {},
            .invalidated => unreachable,
            .found => |node| {
                if (node.material != .food_crate or !node.enabled or node.active == 0) return;
                const origin = originFor(scan.id);
                switch (origin) {
                    .basket => |id| {
                        const basket = baskets.get(id) orelse return;
                        const route = basketRoute(self.world_size, basket.position, node.geometry) orelse return;
                        scan.route = .{ .origin = origin, .destination = node.identity, .route = route };
                    },
                    .warehouse => |id| {
                        const source = storage.get(id) orelse return;
                        const from: balance.Node = .fromRecord(source);
                        if (!balance.eligiblePair(self.world_size[0], from, node)) return;
                        const route = geometry.bestWarehousePair(self.world_size, source.geometry, node.geometry) catch return;
                        if (!economicsPossible(if (node.role == .requesting) .one_third else .majority, route.haul)) return;
                        scan.route = .{ .origin = origin, .destination = node.identity, .route = route, .proof = .{
                            .source = id,
                            .destination = node.identity,
                            .generation = storage.balance_topology.generation,
                        } };
                        if (from.role == .normal and node.role == .normal) scan.witness = storage.balance_topology.witnesses(from, node);
                    },
                }
            },
        }
    }

    fn isPreferredElsewhere(self: *const Scheduler, storage: *const warehouses.State, id: Identity, candidate: Offer) bool {
        if (self.preferred.get(candidate.destination)) |other| {
            if (self.waiting.get(other)) |preferred| {
                return !other.eql(id) and betterSource(storage, preferred, candidate);
            }
        }
        return false;
    }

    fn submitOffer(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, id: Identity, candidate: Offer, now: Time, context: anytype, comptime submit: anytype) !void {
        if (self.isPreferredElsewhere(storage, id, candidate)) return;
        const requester = candidate.origin == .warehouse and (storage.get(candidate.destination) orelse return).role == .requesting;
        if (requester) try self.requester_turns.ensureUnusedCapacity(a, 1);
        try self.waiting.ensureUnusedCapacity(a, 1);
        try self.preferred.ensureUnusedCapacity(a, 1);
        switch (submit(context, candidate)) {
            .accepted => {
                self.stats.starts += 1;
                if (requester) self.requester_turns.putAssumeCapacity(id, candidate.destination);
                try self.enqueue(a, id);
            },
            .food_pending => {
                self.waiting.putAssumeCapacity(id, candidate);
                if (candidate.origin == .warehouse) self.preferred.putAssumeCapacity(candidate.destination, id);
            },
            .changed => {
                try self.enqueue(a, id);
                if (storage.get(candidate.destination)) |destination| try self.change(a, .{ .warehouse = destination.geometry.origin });
            },
            .capacity => try self.capacity.put(a, id),
            .paused => try self.enqueue(a, id),
            .retry => try self.at(a, id, .{ .milliseconds = try std.math.add(u64, now.milliseconds, retry_ms) }),
        }
    }

    pub fn run(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, quota: usize, context: anytype, comptime check: anytype, comptime submit: anytype) !void {
        for (0..quota) |_| {
            if (!self.ready(now)) return;
            self.stats.examinations += 1;
            if (self.allowed) |id| {
                self.allowed = null;
                if (self.waiting.get(id)) |candidate| {
                    self.removeWait(id);
                    return self.submitOffer(a, storage, id, candidate, now, context, submit);
                }
            }
            if (self.capacity_ready != 0) {
                try self.enqueue(a, self.capacity.pop().?);
                self.capacity_ready -= 1;
                continue;
            }
            var due = false;
            for (&self.deadlines, 0..) |*queue, index| {
                const event = queue.first() orelse continue;
                if (Time.order(event.deadline, now) == .gt) continue;
                queue.remove(event.id);
                if (index == 0) {
                    if (storage.records.get(event.id)) |record| try self.enqueue(a, record.identity);
                } else try self.retryOrigin(a, .{ .basket = event.id });
                due = true;
                break;
            }
            if (due) continue;
            const discover_now = self.changes.len != 0 and (self.discover_first or (self.scan == null and self.pending.queue.len == 0));
            self.discover_first = !self.discover_first;
            if (discover_now) {
                try self.discover(a, storage, baskets);
            } else if (self.scan != null) {
                const starts = self.stats.starts;
                try self.match(a, storage, baskets, now, context, check, submit);
                if (self.stats.starts != starts) return;
            } else if (self.pending.pop()) |id| {
                try self.begin(a, storage, baskets, id, now);
            }
        }
    }
};

fn cellCenterForShape(world: geometry.Cell, shape: coverage.Shape) geometry.Center {
    return .{
        @mod(@divFloor(shape.min[0] + shape.max[0], 2), 2 * @as(i64, world[0])),
        @divFloor(shape.min[1] + shape.max[1], 2),
        @divFloor(shape.min[2] + shape.max[2], 2),
    };
}

const allocator = std.testing.allocator;
const test_world: geometry.Cell = .{ 256, 128, 128 };

fn placeWarehouse(storage: *warehouses.State, cell: geometry.Cell, role: warehouses.Role, units: u32) !warehouses.Record {
    const layout = try warehouses.Geometry.fromMinimum(test_world, cell, .{ 1, 1 });
    const registered = try storage.registerWithRole(allocator, layout, .food_crate, role);
    const record = storage.getPtr(registered.identity).?;
    record.food_stock.units = .init(units);
    return record.*;
}

fn placeBasket(baskets: *gatherer.State, position: geometry.Cell, now: Time, record: gatherer.Record) !gatherer.Id {
    const climate: gatherer.ClimateSource = .{ .world_columns = .{ 8, 4 } };
    const id = baskets.commitRegistration(try baskets.prepareRegistration(allocator, climate, &.{position}), now, null);
    const editable = &baskets.records.getPtr(id).?.record;
    editable.enabled = record.enabled;
    editable.units = record.units;
    editable.progress_work = record.progress_work;
    editable.progress_basis = record.progress_basis;
    editable.cycle_seconds = record.cycle_seconds;
    return id;
}

fn testOffer(storage: *const warehouses.State, source: warehouses.Record, destination: warehouses.Record) !Offer {
    return .{
        .origin = .{ .warehouse = source.identity },
        .destination = destination.identity,
        .route = try geometry.bestWarehousePair(storage.world_size, source.geometry, destination.geometry),
        .proof = .{ .source = source.identity, .destination = destination.identity, .generation = storage.balance_topology.generation },
    };
}

test "food freight uses wrapped center radius but the fastest canonical side cell" {
    const size = test_world;
    const point = geometry.cellCenter(.{ 250, 40, 22 });
    const inside = try warehouses.Geometry.fromMinimum(size, .{ 93, 54, 20 }, .{ 1, 1 });
    const outside = try warehouses.Geometry.fromMinimum(size, .{ 94, 40, 20 }, .{ 1, 1 });
    try std.testing.expectEqual(39989, geometry.distanceSquared(size[0], point, geometry.warehouseCenter(size[0], inside)));
    try std.testing.expectEqual(40001, geometry.distanceSquared(size[0], point, geometry.warehouseCenter(size[0], outside)));
    try std.testing.expect(basketInRange(size[0], point, .{ 189, 81, 45 }));
    const route = basketRoute(size, .{ 250, 40, 22 }, inside).?;
    try std.testing.expectEqual(geometry.Cell{ 92, 54, 20 }, route.dropoff);
    try std.testing.expectEqual(58_000, route.haul.milliseconds);
    try std.testing.expectEqual(232, route.haul.food);
    try std.testing.expectEqual(null, basketRoute(size, .{ 250, 40, 22 }, outside));
}

test "food freight uses spare origin food before spending from the crate" {
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const source = try placeWarehouse(&storage, .{ 20, 20, 40 }, .normal, 1100);
    const receiver = try placeWarehouse(&storage, .{ 122, 20, 40 }, .requesting, 0);
    const offer = try testOffer(&storage, source, receiver);
    const result = try evaluate(allocator, &storage, &baskets, .{}, offer);
    try std.testing.expect(result == .ready);
    var prepared = result.ready;
    defer prepared.payment.deinit(allocator);
    try std.testing.expectEqual(1100, prepared.payment.debits.items[0].units.count());
    try std.testing.expectEqual(100, prepared.shipment.payment.external.count());
    try std.testing.expectEqual(200, prepared.shipment.payment.cost.count());
    try std.testing.expectEqual(900, prepared.shipment.departing.units.count());
    try std.testing.expectEqual(850, prepared.shipment.delivered.?.units.count());
}

test "food freight retries a basket at the departure boundary with fewer transit ticks" {
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const now: Time = .{ .milliseconds = 10_000 };
    const pos = geometry.Cell{ 20, 20, 40 };
    const id = try placeBasket(&baskets, pos, now, .{
        .id = 0,
        .position = pos,
        .units = .init(550),
        .progress_work = 99 * std.time.ns_per_s,
        .progress_basis = 120,
        .cycle_seconds = 120,
    });
    const receiver = try placeWarehouse(&storage, .{ 80, 61, 40 }, .normal, 0);
    const offer: Offer = .{ .origin = .{ .basket = id }, .destination = receiver.identity, .route = basketRoute(test_world, pos, receiver.geometry).? };
    try std.testing.expectEqual(50_000, offer.route.haul.milliseconds);
    const first = try evaluate(allocator, &storage, &baskets, now, offer);
    try std.testing.expectEqual(Time{ .milliseconds = 30_000 }, first.retry);
    try std.testing.expectEqual(550, baskets.get(id).?.units.count());
    const result = try evaluate(allocator, &storage, &baskets, first.retry, offer);
    try std.testing.expect(result == .ready);
    var prepared = result.ready;
    defer prepared.payment.deinit(allocator);
    try std.testing.expectEqual(300, prepared.shipment.delivered.?.units.count());
}

test "food freight retries when an arrival crossing improves the normal fill gap" {
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const source = try placeWarehouse(&storage, .{ 20, 20, 40 }, .normal, 2300);
    const receiver = try placeWarehouse(&storage, .{ 42, 20, 40 }, .normal, 1300);
    const offer = try testOffer(&storage, source, receiver);
    const first = try evaluate(allocator, &storage, &baskets, .{ .milliseconds = 19_000 }, offer);
    try std.testing.expectEqual(Time{ .milliseconds = 20_000 }, first.retry);
    const result = try evaluate(allocator, &storage, &baskets, first.retry, offer);
    try std.testing.expect(result == .ready);
    var prepared = result.ready;
    defer prepared.payment.deinit(allocator);
    try std.testing.expectEqual(950, prepared.shipment.delivered.?.units.count());
    try std.testing.expect(prepared.pair.?.direction == null);
}

test "food freight admits a requesting payer only if its net food increases" {
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const now: Time = .{};
    // A warehouse side cell aligned vertically with the basket removes the
    // lateral step.
    const pos = geometry.Cell{ 49, 50, 20 };
    const id = try placeBasket(&baskets, pos, now, .{ .id = 0, .position = pos, .units = .init(500), .enabled = false });
    const receiver = try placeWarehouse(&storage, .{ 50, 50, 80 }, .requesting, 650);
    const offer: Offer = .{ .origin = .{ .basket = id }, .destination = receiver.identity, .route = basketRoute(test_world, pos, receiver.geometry).? };
    try std.testing.expectEqual(600, offer.route.haul.food);
    try std.testing.expect((try evaluate(allocator, &storage, &baskets, now, offer)) == .blocked);
    const payer = try placeWarehouse(&storage, .{ 47, 50, 20 }, .providing, 200);
    try std.testing.expect((try evaluate(allocator, &storage, &baskets, now, offer)) == .blocked);
    storage.getPtr(payer.identity).?.food_stock.units = .init(201);
    const result = try evaluate(allocator, &storage, &baskets, now, offer);
    try std.testing.expect(result == .ready);
    var prepared = result.ready;
    defer prepared.payment.deinit(allocator);
    try std.testing.expectEqual(399, prepared.shipment.payment.receiver.count());
    try std.testing.expectEqual(400, prepared.shipment.delivered.?.units.count());
}

test "food freight scheduler keeps a selected stopped basket and sleeps until a food turn" {
    const Test = struct {
        storage: *const warehouses.State,
        baskets: *const gatherer.State,
        allowed: bool = false,

        fn check(self: *@This(), offer: Offer) !Evaluation {
            return evaluate(allocator, self.storage, self.baskets, .{}, offer);
        }

        fn submit(self: *@This(), _: Offer) Attempt {
            return if (self.allowed) .accepted else .food_pending;
        }
    };
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const pos = geometry.Cell{ 20, 20, 40 };
    const id = try placeBasket(&baskets, pos, .{}, .{ .id = 0, .position = pos, .enabled = false, .units = .init(650) });
    _ = try placeWarehouse(&storage, .{ 40, 20, 40 }, .providing, 0);
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(allocator);
    try scheduler.rebuild(allocator, &storage, &baskets);
    var context: Test = .{ .storage = &storage, .baskets = &baskets };
    for (0..64) |_| {
        if (!scheduler.ready(.{})) break;
        try scheduler.run(allocator, &storage, &baskets, .{}, 1, &context, Test.check, Test.submit);
    }
    const sender = object(1, .{ .basket = id });
    try std.testing.expect(scheduler.waiting.contains(sender));
    try std.testing.expect(!scheduler.ready(.{}));
    context.allowed = true;
    scheduler.wakeFood(sender);
    try scheduler.run(allocator, &storage, &baskets, .{}, 1, &context, Test.check, Test.submit);
    try std.testing.expectEqual(1, scheduler.stats.starts);
}

test "food freight reuses relay topology and a zero-active normal can only drain" {
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const source = try placeWarehouse(&storage, .{ 20, 20, 40 }, .normal, 900);
    const relay = try placeWarehouse(&storage, .{ 40, 20, 40 }, .normal, 0);
    const receiver = try placeWarehouse(&storage, .{ 60, 20, 40 }, .normal, 0);
    const from: balance.Node = .fromRecord(source);
    const to: balance.Node = .fromRecord(receiver);
    try std.testing.expect(!storage.balance_topology.normalNeighbors(from, to));
    try std.testing.expect(try storage.getPtr(relay.identity).?.setActive(0));
    storage.warehouseChanged(relay);
    try std.testing.expect(storage.balance_topology.normalNeighbors(from, to));
    try std.testing.expect(try storage.getPtr(source.identity).?.setActive(0));
    storage.warehouseChanged(source);
    try std.testing.expect(!balance.relayCapable(.fromRecord(storage.get(source.identity).?)));
    const offer = try testOffer(&storage, source, receiver);
    const result = try evaluate(allocator, &storage, &baskets, .{}, offer);
    try std.testing.expect(result == .ready);
    var ready_plan = result.ready.payment;
    defer ready_plan.deinit(allocator);
    try std.testing.expectEqual(null, result.ready.pair);
    try std.testing.expect(try storage.getPtr(receiver.identity).?.setRole(.providing));
    storage.warehouseChanged(receiver);
    try std.testing.expect((try evaluate(allocator, &storage, &baskets, .{}, offer)) == .blocked);
    try std.testing.expect((try evaluate(allocator, &storage, &baskets, .{}, try testOffer(&storage, source, receiver))) == .blocked);
    try std.testing.expect(try storage.getPtr(receiver.identity).?.setRole(.requesting));
    storage.warehouseChanged(receiver);
    try std.testing.expect(try storage.getPtr(receiver.identity).?.setActive(0));
    storage.warehouseChanged(receiver);
    try std.testing.expect((try evaluate(allocator, &storage, &baskets, .{}, try testOffer(&storage, source, receiver))) == .blocked);
    try std.testing.expect(try storage.getPtr(receiver.identity).?.setActive(1));
    storage.warehouseChanged(receiver);
    try std.testing.expect(try storage.getPtr(receiver.identity).?.setEnabled(false));
    storage.warehouseChanged(receiver);
    try std.testing.expect((try evaluate(allocator, &storage, &baskets, .{}, try testOffer(&storage, source, receiver))) == .blocked);
}

test "food freight age can wait on an exact basket export fraction without a repeating timer" {
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const pos = geometry.Cell{ 20, 20, 40 };
    const id = try placeBasket(&baskets, pos, .{}, .{
        .id = 0,
        .position = pos,
        .units = .init(1000),
        .cycle_seconds = 60,
        .progress_basis = 60,
    });
    const destination = try placeWarehouse(&storage, .{ 25, 20, 40 }, .normal, 0);
    const offer: Offer = .{ .origin = .{ .basket = id }, .destination = destination.identity, .route = basketRoute(test_world, pos, destination.geometry).? };
    const before_boundary: Time = .{ .milliseconds = 47_999, .sub_ms_ns = std.time.ns_per_ms - 1 };
    const before = try evaluate(allocator, &storage, &baskets, before_boundary, offer);
    try std.testing.expectEqual(Time{ .milliseconds = 48_000 }, before.retry);
    const arrived = try evaluate(allocator, &storage, &baskets, before.retry, offer);
    var plan = arrived.ready.payment;
    defer plan.deinit(allocator);
    try std.testing.expectEqual(1000 - offer.route.haul.food, arrived.ready.shipment.delivered.?.units.count());
}

test "food freight normal fill checks include over-target stock and reject an overshoot" {
    const a: balance.FoodFill = .{ .stock = 2400, .incoming = 0, .active = 1 };
    const b: balance.FoodFill = .{ .stock = 1700, .incoming = 0, .active = 1 };
    var after_a = a;
    var after_b = b;
    after_a.stock -= 1000;
    after_b.incoming += 750;
    try std.testing.expect(balance.canBalanceFood(a, b, .idle));
    try std.testing.expect(!balance.improvesFoodBalance(a, b, after_a, after_b));
    const over: balance.FoodFill = .{ .stock = 5600, .incoming = 0, .active = 1 };
    const less_over: balance.FoodFill = .{ .stock = 4100, .incoming = 0, .active = 1 };
    after_a.stock = over.stock - 1000;
    after_b.stock = less_over.stock;
    try std.testing.expect(balance.canBalanceFood(over, less_over, .idle));
    try std.testing.expect(balance.improvesFoodBalance(over, less_over, after_a, after_b));
}

test "food freight prefers a ready provider at a normal receiver" {
    const Test = struct {
        storage: *const warehouses.State,
        baskets: *const gatherer.State,

        fn check(self: *@This(), offer: Offer) !Evaluation {
            return evaluate(allocator, self.storage, self.baskets, .{}, offer);
        }

        fn submit(_: *@This(), _: Offer) Attempt {
            return .food_pending;
        }
    };
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const normal_source = try placeWarehouse(&storage, .{ 20, 20, 40 }, .normal, 4000);
    const receiver = try placeWarehouse(&storage, .{ 40, 20, 40 }, .normal, 1000);
    const provider = try placeWarehouse(&storage, .{ 90, 20, 40 }, .providing, 3000);
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(allocator);
    try scheduler.rebuild(allocator, &storage, &baskets);
    try scheduler.enqueue(allocator, normal_source.identity);
    try scheduler.enqueue(allocator, provider.identity);
    var context: Test = .{ .storage = &storage, .baskets = &baskets };
    for (0..64) |_| {
        if (!scheduler.ready(.{})) break;
        const before = scheduler.stats.examinations;
        try scheduler.run(allocator, &storage, &baskets, .{}, 1, &context, Test.check, Test.submit);
        try std.testing.expectEqual(1, scheduler.stats.examinations - before);
    }
    try std.testing.expect(!scheduler.ready(.{}));
    try std.testing.expect(scheduler.waiting.get(provider.identity).?.destination.eql(receiver.identity));
    try std.testing.expect(scheduler.preferred.get(receiver.identity).?.eql(provider.identity));
    const before = scheduler.stats.examinations;
    try scheduler.run(allocator, &storage, &baskets, .{}, 512, &context, Test.check, Test.submit);
    try std.testing.expectEqual(before, scheduler.stats.examinations);
}

test "food freight rotates among eligible requesters only after acceptance" {
    const Test = struct {
        storage: *const warehouses.State,
        baskets: *const gatherer.State,
        attempt: Attempt = .food_pending,
        selected: ?Identity = null,

        fn check(self: *@This(), offer: Offer) !Evaluation {
            return evaluate(allocator, self.storage, self.baskets, .{}, offer);
        }

        fn submit(self: *@This(), offer: Offer) Attempt {
            self.selected = offer.destination;
            return self.attempt;
        }
    };
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const source = try placeWarehouse(&storage, .{ 20, 20, 40 }, .providing, 1000);
    const first = try placeWarehouse(&storage, .{ 30, 20, 40 }, .requesting, 0);
    const second = try placeWarehouse(&storage, .{ 40, 20, 40 }, .requesting, 0);
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(allocator);
    try scheduler.rebuild(allocator, &storage, &baskets);
    var context: Test = .{ .storage = &storage, .baskets = &baskets };
    try scheduler.run(allocator, &storage, &baskets, .{}, 128, &context, Test.check, Test.submit);
    try std.testing.expect(context.selected.?.eql(first.identity));
    try std.testing.expectEqual(null, scheduler.requester_turns.get(source.identity));
    scheduler.wakeFood(source.identity);
    context.attempt = .accepted;
    try scheduler.run(allocator, &storage, &baskets, .{}, 128, &context, Test.check, Test.submit);
    try std.testing.expect(context.selected.?.eql(first.identity));
    try std.testing.expect(scheduler.requester_turns.get(source.identity).?.eql(first.identity));
    context.attempt = .food_pending;
    try scheduler.run(allocator, &storage, &baskets, .{}, 128, &context, Test.check, Test.submit);
    try std.testing.expect(context.selected.?.eql(second.identity));
    try std.testing.expect(scheduler.requester_turns.get(source.identity).?.eql(first.identity));
}
