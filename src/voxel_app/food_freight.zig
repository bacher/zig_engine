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
    preference_until: ?Time = null,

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
pub const Shortfall = struct { offer: Offer, shortage: payment.Shortage };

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

/// Recheck the retained route now. Inspection has no need to forecast future
/// retry deadlines or search the sender's neighborhood for another route.
pub fn inspectShortfall(storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, offer: Offer) ?payment.Shortage {
    const candidate = switch (departureCandidate(storage, baskets, now, offer)) {
        .candidate => |value| value,
        .blocked, .retry => return null,
    };
    if (!candidate.wantsTrip()) return null;
    const load = candidate.intended(now) orelse return null;
    const shape = offer.shape(storage).?;
    const cost: payment.Cost = .{ .delivery = offer.route.haul.food };
    const reason = payment.currentShortage(storage, baskets, now, shape, cost, load) orelse return null;
    const arrival = scheduledArrival(now, offer.route.haul) orelse return null;
    const fee: food.Units = .init(@intCast(cost.delivery));
    const best = food.Shipment.project(load.crate, .{ .cost = fee, .external = fee }, now, arrival) catch return null;
    if (!best.admits(candidate.threshold)) return null;

    // Consider the smallest delivery that can meet the route's threshold.
    // Even an otherwise profitable route may have too little room or fail
    // pair balancing independently of the local balance.
    const loss = cost.delivery + best.spoiled.count();
    const minimum = switch (candidate.threshold) {
        .majority => loss + 1,
        .one_third => (loss + 1) / 2,
    };
    const from_cargo = @min(cost.delivery, best.delivered.?.units.count() - minimum);
    const shipment = food.Shipment.project(load.crate, .{ .cost = fee, .external = .init(@intCast(cost.delivery - from_cargo)) }, now, arrival) catch return null;
    if (candidate.admit(shipment, load.crate.units) == null) return null;
    return reason;
}

fn departureCandidate(storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, offer: Offer) union(enum) { candidate: Candidate, retry: Time, blocked } {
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
    return .{ .candidate = candidate };
}

pub fn evaluate(a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, offer: Offer) !Evaluation {
    var candidate = switch (departureCandidate(storage, baskets, now, offer)) {
        .candidate => |value| value,
        .retry => |at| return .{ .retry = at },
        .blocked => return .blocked,
    };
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

fn earlierDeadline(a: ?Time, b: ?Time) ?Time {
    const first = a orelse return b;
    const second = b orelse return a;
    return if (Time.order(first, second) == .lt) first else second;
}

fn expired(deadline: ?Time, now: Time) bool {
    return if (deadline) |at| Time.order(now, at) != .lt else false;
}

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
    shortfall: ?Shortfall = null,
    retry_at: ?Time = null,
    valid_until: ?Time = null,

    fn retry(self: *Scan, at: Time) void {
        self.retry_at = earlierDeadline(self.retry_at, at);
    }
};

const Challenger = struct {
    direct: Offer,
    scan: Scan,
    checking_direct: bool = true,
};

const ReceiverScan = struct {
    original: Offer,
    best: Offer,
    peers: balance.Query,
    challenger: ?Challenger = null,
    valid_until: ?Time,
    invalidated: bool = false,

    fn expires(self: *ReceiverScan, deadline: ?Time) void {
        self.valid_until = earlierDeadline(self.valid_until, deadline);
    }
};

const ScanStep = enum { pending, done, invalidated };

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
    receiver: ?ReceiverScan = null,
    deadlines: [2]DeadlineQueue = .{ .{}, .{} },
    waiting: std.AutoHashMapUnmanaged(Identity, Offer) = .empty,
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
            _ = self.waiting.remove(record.identity);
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
        if (self.receiver) |*verification| {
            const center = switch (event) {
                .warehouse => |cell| geometry.cellCenter(cell),
                .payer => |shape| cellCenterForShape(self.world_size, shape),
            };
            // A changed sender, its alternative receiver or the payers for
            // either can change the outcome of this one local comparison.
            const reach = 2 * candidate_range + 128;
            if (geometry.distanceSquared(self.world_size[0], verification.peers.center, center) <= 4 * reach * reach)
                verification.invalidated = true;
        }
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

    fn enqueue(self: *Scheduler, a: std.mem.Allocator, id: Identity) !void {
        try self.pending.put(a, id);
        self.deadlines[deadlineIndex(id.kind)].remove(id.id);
        _ = self.waiting.remove(id);
    }

    pub fn retryOrigin(self: *Scheduler, a: std.mem.Allocator, origin: Origin) !void {
        try self.enqueue(a, object(self.world_session, origin));
    }

    pub fn wakeFood(self: *Scheduler, id: Identity) void {
        self.allowed = id;
    }

    pub fn foodTurnRunnable(self: *const Scheduler, id: Identity) bool {
        return (self.allowed != null and self.allowed.?.eql(id) and self.waiting.contains(id)) or
            self.pending.members.contains(id) or (self.scan != null and self.scan.?.id.eql(id)) or
            (self.receiver != null and self.receiver.?.original.origin.warehouse.eql(id));
    }

    pub fn wakeCapacity(self: *Scheduler) void {
        self.capacity_ready = self.capacity.queue.len;
        if (self.capacity_ready != 0) if (self.receiver) |*verification| {
            verification.invalidated = true;
        };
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
        if (self.pending.queue.len != 0 or self.capacity_ready != 0 or self.changes.len != 0 or self.scan != null or self.receiver != null) return true;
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
        if (storage.food_count == 0 or self.waiting.contains(id)) return;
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

    fn warehouseRoute(storage: *const warehouses.State, source: warehouses.Record, destination: balance.Node) ?Offer {
        if (!balance.eligiblePair(storage.world_size[0], .fromRecord(source), destination)) return null;
        const route = geometry.bestWarehousePair(storage.world_size, source.geometry, destination.geometry) catch return null;
        if (!economicsPossible(if (destination.role == .requesting) .one_third else .majority, route.haul)) return null;
        return .{ .origin = .{ .warehouse = source.identity }, .destination = destination.identity, .route = route, .proof = .{
            .source = source.identity,
            .destination = destination.identity,
            .generation = storage.balance_topology.generation,
        } };
    }

    fn stepRoute(self: *Scheduler, scan: *Scan, a: std.mem.Allocator, now: Time, context: anytype, comptime check: anytype) !ScanStep {
        if (scan.witness) |*witness| {
            switch (witness.step()) {
                .pending => return .pending,
                .suppressed => scan.route = null,
                .invalidated => return .invalidated,
                .done => {},
            }
            scan.witness = null;
            return if (scan.route == null) .done else .pending;
        }
        const offer = scan.route orelse return .done;
        scan.route = null;
        self.stats.previews += 1;
        switch (try check(context, offer)) {
            .ready => |prepared| {
                var plan = prepared.payment;
                plan.deinit(a);
                scan.nearest = offer;
                scan.valid_until = earlierDeadline(scan.valid_until, nextCrossing(now, offer.route.haul.milliseconds));
            },
            .retry => |deadline| scan.retry(deadline),
            .shortage => |reason| scan.shortfall = .{ .offer = offer, .shortage = reason },
            .blocked => {},
        }
        return .done;
    }

    /// Spend one step on either the local range query, a relay witness or an
    /// affordability check. For a challenger we only need to find one better
    /// destination to know it would choose elsewhere.
    fn stepScan(self: *Scheduler, scan: *Scan, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, alternative_to: ?Offer, context: anytype, comptime check: anytype) !ScanStep {
        if (scan.query.generation != storage.balance_topology.generation) return .invalidated;
        if (scan.route != null) {
            const previous = scan.nearest;
            const previous_shortfall = scan.shortfall;
            const result = try self.stepRoute(scan, a, now, context, check);
            if (result != .done) return result;
            if (alternative_to != null and scan.nearest != null) return .done;
            if (previous) |selected| {
                if (scan.nearest == null or !self.betterDestination(storage, now, scan.nearest.?, selected)) scan.nearest = selected;
            }
            if (previous_shortfall) |selected| if (scan.shortfall) |current| {
                if (!current.offer.destination.eql(selected.offer.destination) and
                    !self.betterDestination(storage, now, current.offer, selected.offer)) scan.shortfall = selected;
            };
            return .pending;
        }
        switch (scan.query.step()) {
            .done => return .done,
            .skipped => {},
            .invalidated => return .invalidated,
            .found => |node| {
                if (node.material != .food_crate or !node.enabled or node.active == 0) return .pending;
                const origin = originFor(scan.id);
                const offer: Offer = switch (origin) {
                    .basket => |id| blk: {
                        const basket = baskets.get(id) orelse return .pending;
                        const route = basketRoute(self.world_size, basket.position, node.geometry) orelse return .pending;
                        break :blk .{ .origin = origin, .destination = node.identity, .route = route };
                    },
                    .warehouse => |id| warehouseRoute(storage, storage.get(id) orelse return .invalidated, node) orelse return .pending,
                };
                if (alternative_to) |original| {
                    if (!self.betterDestination(storage, now, offer, original)) return .pending;
                }
                scan.route = offer;
                if (origin == .warehouse) {
                    const source = storage.get(origin.warehouse).?;
                    if (source.role == .normal and node.role == .normal)
                        scan.witness = storage.balance_topology.witnesses(.fromRecord(source), node);
                }
            },
        }
        return .pending;
    }

    fn match(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, context: anytype, comptime check: anytype, comptime submit: anytype, comptime note_shortfall: anytype) !void {
        const scan = &self.scan.?;
        switch (try self.stepScan(scan, a, storage, baskets, now, null, context, check)) {
            .pending => {},
            .invalidated => {
                const id = scan.id;
                self.scan = null;
                try self.enqueue(a, id);
            },
            .done => {
                const completed = scan.*;
                self.scan = null;
                try note_shortfall(context, completed.id, if (completed.nearest == null) completed.shortfall else null);
                if (completed.nearest) |candidate| {
                    // Earlier checks may have evaluated a still preferable
                    // receiver on the other side of its next retry boundary.
                    var offer = candidate;
                    offer.preference_until = earlierDeadline(completed.valid_until, completed.retry_at);
                    try self.verifyOrSubmit(a, storage, offer, now, context, submit);
                } else if (completed.retry_at) |deadline| {
                    if (Time.order(deadline, now) == .gt) {
                        try self.at(a, completed.id, deadline);
                    } else try self.enqueue(a, completed.id);
                }
            },
        }
    }

    fn verifyOrSubmit(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, offer: Offer, now: Time, context: anytype, comptime submit: anytype) !void {
        if (expired(offer.preference_until, now)) return self.retryOrigin(a, offer.origin);
        if (offer.origin == .basket) return self.submitOffer(a, storage, object(self.world_session, offer.origin), offer, now, context, submit);
        const destination = storage.get(offer.destination) orelse return;
        const center = geometry.warehouseCenter(storage.world_size[0], destination.geometry);
        self.receiver = .{
            .original = offer,
            .best = offer,
            .peers = storage.balance_topology.query(center, candidate_range_squared),
            .valid_until = earlierDeadline(offer.preference_until, nextCrossing(now, offer.route.haul.milliseconds)),
        };
    }

    /// Settle receiver preference before exposing a candidate to the food
    /// turn and again when that turn is granted. A source that has its own
    /// better offer doesn't compete for this receiver.
    fn verify(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, context: anytype, comptime check: anytype, comptime submit: anytype) !void {
        const verification = &self.receiver.?;
        if (verification.invalidated or verification.peers.generation != storage.balance_topology.generation or
            expired(verification.valid_until, now))
        {
            const origin = verification.original.origin;
            self.receiver = null;
            return self.retryOrigin(a, origin);
        }
        if (verification.challenger) |*challenger| {
            const scan = &challenger.scan;
            if (challenger.checking_direct) {
                switch (try self.stepRoute(scan, a, now, context, check)) {
                    .pending => return,
                    .invalidated => unreachable,
                    .done => {},
                }
                verification.expires(scan.retry_at);
                if (scan.nearest == null) {
                    verification.challenger = null;
                    return;
                }
                scan.nearest = null;
                verification.expires(scan.valid_until);
                challenger.checking_direct = false;
                return;
            }
            switch (try self.stepScan(scan, a, storage, baskets, now, challenger.direct, context, check)) {
                .pending => return,
                .invalidated => unreachable,
                .done => {},
            }
            verification.expires(scan.retry_at);
            if (scan.nearest == null) verification.best = challenger.direct else verification.expires(scan.valid_until);
            verification.challenger = null;
            return;
        }
        switch (verification.peers.step()) {
            .skipped => {},
            .invalidated => unreachable,
            .done => {
                var winner = verification.best;
                winner.preference_until = verification.valid_until;
                const id = winner.origin.warehouse;
                const original = verification.original.origin.warehouse;
                self.receiver = null;
                if (!id.eql(original)) if (self.waiting.get(id)) |known| {
                    if (known.destination.eql(winner.destination)) return;
                };
                try self.submitOffer(a, storage, id, winner, now, context, submit);
            },
            .found => |node| {
                const destination = storage.get(verification.best.destination) orelse return;
                const best = storage.get(verification.best.origin.warehouse) orelse return;
                const target: balance.Node = .fromRecord(destination);
                if (node.material != .food_crate or !balance.eligiblePair(storage.world_size[0], node, target) or
                    !balance.sourceLess(storage.world_size[0], target, node, .fromRecord(best)) or
                    self.capacity.members.contains(node.identity)) return;
                const source = storage.get(node.identity) orelse return;
                if (source.food_stock.project(.at(now)).units == .zero) return;
                if (source.next_warehouse_dispatch_ms > now.milliseconds) {
                    verification.expires(.{ .milliseconds = source.next_warehouse_dispatch_ms });
                    return;
                }
                const direct = warehouseRoute(storage, source, target) orelse return;
                const center = geometry.warehouseCenter(storage.world_size[0], source.geometry);
                verification.challenger = .{
                    .direct = direct,
                    .scan = .{ .id = source.identity, .query = storage.balance_topology.query(center, candidate_range_squared), .route = direct },
                };
                if (source.role == .normal and target.role == .normal)
                    verification.challenger.?.scan.witness = storage.balance_topology.witnesses(node, target);
            },
        }
    }

    fn submitOffer(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, id: Identity, candidate: Offer, now: Time, context: anytype, comptime submit: anytype) !void {
        const requester = candidate.origin == .warehouse and (storage.get(candidate.destination) orelse return).role == .requesting;
        if (requester) try self.requester_turns.ensureUnusedCapacity(a, 1);
        try self.waiting.ensureUnusedCapacity(a, 1);
        switch (submit(context, candidate)) {
            .accepted => {
                self.stats.starts += 1;
                if (requester) self.requester_turns.putAssumeCapacity(id, candidate.destination);
                try self.enqueue(a, id);
            },
            .food_pending => self.waiting.putAssumeCapacity(id, candidate),
            .changed => {
                try self.enqueue(a, id);
                if (storage.get(candidate.destination)) |destination| try self.change(a, .{ .warehouse = destination.geometry.origin });
            },
            .capacity => try self.capacity.put(a, id),
            .paused => try self.enqueue(a, id),
            .retry => try self.at(a, id, .{ .milliseconds = try std.math.add(u64, now.milliseconds, retry_ms) }),
        }
    }

    pub fn run(self: *Scheduler, a: std.mem.Allocator, storage: *const warehouses.State, baskets: *const gatherer.State, now: Time, quota: usize, context: anytype, comptime check: anytype, comptime submit: anytype, comptime note_shortfall: anytype) !void {
        for (0..quota) |_| {
            if (!self.ready(now)) return;
            self.stats.examinations += 1;
            if (self.receiver != null) {
                const starts = self.stats.starts;
                try self.verify(a, storage, baskets, now, context, check, submit);
                if (self.stats.starts != starts) return;
                continue;
            }
            if (self.allowed) |id| {
                self.allowed = null;
                if (self.waiting.get(id)) |candidate| {
                    _ = self.waiting.remove(id);
                    const starts = self.stats.starts;
                    try self.verifyOrSubmit(a, storage, candidate, now, context, submit);
                    if (self.stats.starts != starts) return;
                    continue;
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
                try self.match(a, storage, baskets, now, context, check, submit, note_shortfall);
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

fn ignoreShortfall(_: anytype, _: Identity, _: ?Shortfall) !void {}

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
        try scheduler.run(allocator, &storage, &baskets, .{}, 1, &context, Test.check, Test.submit, ignoreShortfall);
    }
    const sender = object(1, .{ .basket = id });
    try std.testing.expect(scheduler.waiting.contains(sender));
    try std.testing.expect(!scheduler.ready(.{}));
    context.allowed = true;
    scheduler.wakeFood(sender);
    try scheduler.run(allocator, &storage, &baskets, .{}, 1, &context, Test.check, Test.submit, ignoreShortfall);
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
        try scheduler.run(allocator, &storage, &baskets, .{}, 1, &context, Test.check, Test.submit, ignoreShortfall);
        try std.testing.expectEqual(1, scheduler.stats.examinations - before);
    }
    try std.testing.expect(!scheduler.ready(.{}));
    try std.testing.expect(scheduler.waiting.get(provider.identity).?.destination.eql(receiver.identity));
    try std.testing.expect(!scheduler.waiting.contains(normal_source.identity));
    const before = scheduler.stats.examinations;
    try scheduler.run(allocator, &storage, &baskets, .{}, 512, &context, Test.check, Test.submit, ignoreShortfall);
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
    try scheduler.run(allocator, &storage, &baskets, .{}, 128, &context, Test.check, Test.submit, ignoreShortfall);
    try std.testing.expect(context.selected.?.eql(first.identity));
    try std.testing.expectEqual(null, scheduler.requester_turns.get(source.identity));
    scheduler.wakeFood(source.identity);
    context.attempt = .accepted;
    try scheduler.run(allocator, &storage, &baskets, .{}, 128, &context, Test.check, Test.submit, ignoreShortfall);
    try std.testing.expect(context.selected.?.eql(first.identity));
    try std.testing.expect(scheduler.requester_turns.get(source.identity).?.eql(first.identity));
    context.attempt = .food_pending;
    try scheduler.run(allocator, &storage, &baskets, .{}, 128, &context, Test.check, Test.submit, ignoreShortfall);
    try std.testing.expect(context.selected.?.eql(second.identity));
    try std.testing.expect(scheduler.requester_turns.get(source.identity).?.eql(first.identity));
}

test "food freight resolves receiver preference before the first dispatch even at unit quota" {
    const Test = struct {
        storage: *const warehouses.State,
        baskets: *const gatherer.State,
        offered: ?Identity = null,
        allowed: ?Identity = null,
        accepted: ?Identity = null,

        fn check(self: *@This(), offer: Offer) !Evaluation {
            return evaluate(allocator, self.storage, self.baskets, .{}, offer);
        }

        fn submit(self: *@This(), offer: Offer) Attempt {
            const source = offer.origin.warehouse;
            if (self.allowed) |allowed| if (allowed.eql(source)) {
                self.accepted = source;
                return .accepted;
            };
            self.offered = source;
            return .food_pending;
        }
    };

    for ([_]warehouses.Role{ .requesting, .normal }) |role| {
        var storage: warehouses.State = .init(1, test_world);
        defer storage.deinit(allocator);
        var baskets: gatherer.State = .{};
        defer baskets.deinit(allocator);
        _ = try placeWarehouse(&storage, .{ 60, 20, 40 }, role, if (role == .requesting) 3500 else 1000);
        const first = try placeWarehouse(&storage, .{ if (role == .requesting) 20 else 50, 20, 40 }, .normal, 3800);
        const winner = try placeWarehouse(&storage, .{ if (role == .requesting) 55 else 20, 20, 40 }, .providing, 4000);
        var scheduler: Scheduler = .{ .world_session = storage.world_session, .world_size = storage.world_size };
        defer scheduler.deinit(allocator);
        // Only queue the inferior sender at first. Its receiver search must
        // find the better one without waiting for a second sender scan.
        try scheduler.enqueue(allocator, first.identity);
        var context: Test = .{ .storage = &storage, .baskets = &baskets };
        for (0..256) |_| {
            try std.testing.expect(scheduler.ready(.{}));
            const before = scheduler.stats.examinations;
            try scheduler.run(allocator, &storage, &baskets, .{}, 1, &context, Test.check, Test.submit, ignoreShortfall);
            try std.testing.expectEqual(1, scheduler.stats.examinations - before);
            if (context.accepted != null) break;
            if (context.offered) |sender| {
                try std.testing.expect(sender.eql(winner.identity));
                context.offered = null;
                context.allowed = sender;
                scheduler.wakeFood(sender);
            }
        }
        try std.testing.expect(context.accepted.?.eql(winner.identity));
        try std.testing.expectEqual(1, scheduler.stats.starts);
    }
}

test "food freight skips a preferred sender already dispatching to a better receiver" {
    const Test = struct {
        storage: *const warehouses.State,
        baskets: *const gatherer.State,
        accepted: ?Offer = null,

        fn check(self: *@This(), offer: Offer) !Evaluation {
            return evaluate(allocator, self.storage, self.baskets, .{}, offer);
        }

        fn submit(self: *@This(), offer: Offer) Attempt {
            self.accepted = offer;
            return .accepted;
        }
    };
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const first = try placeWarehouse(&storage, .{ 20, 20, 40 }, .normal, 3950);
    const target = try placeWarehouse(&storage, .{ 35, 20, 40 }, .requesting, 3500);
    _ = try placeWarehouse(&storage, .{ 50, 20, 40 }, .requesting, 3500);
    _ = try placeWarehouse(&storage, .{ 45, 20, 40 }, .providing, 3950);

    var scheduler: Scheduler = .{ .world_session = storage.world_session, .world_size = storage.world_size };
    defer scheduler.deinit(allocator);
    try scheduler.enqueue(allocator, first.identity);
    var context: Test = .{ .storage = &storage, .baskets = &baskets };
    for (0..256) |_| {
        if (context.accepted != null) break;
        try scheduler.run(allocator, &storage, &baskets, .{}, 1, &context, Test.check, Test.submit, ignoreShortfall);
    }
    const accepted = context.accepted orelse return error.MissingDelivery;
    try std.testing.expect(accepted.origin.warehouse.eql(first.identity));
    try std.testing.expect(accepted.destination.eql(target.identity));
}

test "food freight refreshes sender preference when a better destination becomes ready before the turn" {
    const Test = struct {
        storage: *const warehouses.State,
        baskets: *const gatherer.State,
        now: Time,
        allowed: bool = false,
        chosen: ?Offer = null,

        fn check(self: *@This(), offer: Offer) !Evaluation {
            return evaluate(allocator, self.storage, self.baskets, self.now, offer);
        }

        fn submit(self: *@This(), offer: Offer) Attempt {
            self.chosen = offer;
            return if (self.allowed) .accepted else .food_pending;
        }
    };

    for ([_]bool{ false, true }) |arrival_crossing| {
        var storage: warehouses.State = .init(1, test_world);
        defer storage.deinit(allocator);
        var baskets: gatherer.State = .{};
        defer baskets.deinit(allocator);
        const source = try placeWarehouse(&storage, .{ 42, 20, 40 }, if (arrival_crossing) .normal else .providing, if (arrival_crossing) 2300 else 4000);
        const fallback = try placeWarehouse(&storage, .{ 10, 20, 40 }, .normal, 0);
        const target = try placeWarehouse(&storage, .{ 64, 20, 40 }, if (arrival_crossing) .normal else .requesting, if (arrival_crossing) 1300 else 3501);
        const boundary: Time = .{ .milliseconds = if (arrival_crossing) 20_000 else 30_000 };
        var scheduler: Scheduler = .{ .world_session = storage.world_session, .world_size = storage.world_size };
        defer scheduler.deinit(allocator);
        var context: Test = .{
            .storage = &storage,
            .baskets = &baskets,
            .now = .{ .milliseconds = if (arrival_crossing) 19_000 else 29_900 },
        };
        try scheduler.enqueue(allocator, source.identity);
        for (0..256) |_| {
            if (context.chosen != null) break;
            try scheduler.run(allocator, &storage, &baskets, context.now, 1, &context, Test.check, Test.submit, ignoreShortfall);
        }
        const held = context.chosen orelse return error.MissingOffer;
        try std.testing.expect(held.destination.eql(fallback.identity));
        try std.testing.expectEqual(boundary, held.preference_until.?);

        // No inventory edits or notifications. The selected source has the
        // same food turn after world time crosses the earlier retry instant.
        context.now = boundary;
        context.allowed = true;
        context.chosen = null;
        scheduler.wakeFood(source.identity);
        for (0..256) |_| {
            if (context.chosen != null) break;
            try scheduler.run(allocator, &storage, &baskets, context.now, 1, &context, Test.check, Test.submit, ignoreShortfall);
        }
        const accepted = context.chosen orelse return error.MissingDelivery;
        try std.testing.expectEqual(1, scheduler.stats.starts);
        try std.testing.expect(accepted.origin.warehouse.eql(source.identity));
        try std.testing.expect(accepted.destination.eql(target.identity));
    }
}

test "food freight opens basket export at eighty percent and requires exactly five hundred units" {
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const pos: geometry.Cell = .{ 20, 20, 40 };
    const id = try placeBasket(&baskets, pos, .{}, .{
        .id = 0,
        .position = pos,
        .units = .init(499),
        .progress_basis = 60,
        .cycle_seconds = 60,
    });
    const receiver = try placeWarehouse(&storage, .{ 30, 20, 40 }, .normal, 0);
    const offer: Offer = .{ .origin = .{ .basket = id }, .destination = receiver.identity, .route = basketRoute(test_world, pos, receiver.geometry).? };
    const just_before: Time = .{ .milliseconds = 47_999, .sub_ms_ns = 999_999 };
    const eligible: Time = .{ .milliseconds = 48_000 };

    try std.testing.expect((try evaluate(allocator, &storage, &baskets, just_before, offer)) == .blocked);
    try std.testing.expect((try evaluate(allocator, &storage, &baskets, eligible, offer)) == .blocked);
    try std.testing.expectEqual(499, baskets.get(id).?.units.count());

    baskets.records.getPtr(id).?.record.units = .init(500);
    const early = try evaluate(allocator, &storage, &baskets, just_before, offer);
    try std.testing.expect(early == .retry);
    try std.testing.expectEqual(eligible, early.retry);
    const at_threshold = try evaluate(allocator, &storage, &baskets, eligible, offer);
    try std.testing.expect(at_threshold == .ready);
    var prepared = at_threshold.ready;
    defer prepared.payment.deinit(allocator);
    try std.testing.expectEqual(500, prepared.payment.load.?.crate.units.count());
    try std.testing.expectEqual(482, prepared.shipment.delivered.?.units.count());
    try std.testing.expectEqual(500, baskets.get(id).?.units.count());
    try std.testing.expectEqual(food.Units.zero, storage.get(receiver.identity).?.food_incoming);
}

test "food freight can use a stopped basket sixty metres from the full sending warehouse with any active count" {
    var storage: warehouses.State = .init(1, test_world);
    defer storage.deinit(allocator);
    var baskets: gatherer.State = .{};
    defer baskets.deinit(allocator);
    const layout = try warehouses.Geometry.fromMinimum(test_world, .{ 80, 40, 40 }, .{ 5, 5 });
    const sender = try storage.registerWithRole(allocator, layout, .food_crate, .providing);
    const payer: geometry.Cell = .{ 20, 42, 40 };
    const id = try placeBasket(&baskets, payer, .{}, .{
        .id = 0,
        .position = payer,
        .units = .init(500),
        .enabled = false,
    });
    const receiver = try placeWarehouse(&storage, .{ 105, 42, 40 }, .requesting, 0);
    const source_shape: coverage.Shape = .warehouse(test_world, layout);
    try std.testing.expect(!coverage.Shape.point(layout.origin).covers(test_world[0], .point(payer)));
    try std.testing.expect(source_shape.covers(test_world[0], .point(payer)));
    try std.testing.expect(!source_shape.covers(test_world[0], .point(.{ payer[0] - 1, payer[1], payer[2] })));

    const record = storage.getPtr(sender.identity).?;
    try record.putFood(try .init(.init(1000)), .zero);
    for ([_]u8{ 25, 1, 0 }) |active| {
        const before = record.*;
        _ = try record.setActive(active);
        storage.warehouseChanged(before);
        const offer = try testOffer(&storage, record.*, receiver);
        const evaluation = try evaluate(allocator, &storage, &baskets, .{}, offer);
        try std.testing.expect(evaluation == .ready);
        var prepared = evaluation.ready;
        defer prepared.payment.deinit(allocator);
        try std.testing.expectEqual(offer.route.haul.food, prepared.shipment.payment.external.count());
        try std.testing.expectEqual(1000, prepared.shipment.departing.units.count());
        try std.testing.expectEqual(2, prepared.payment.debits.items.len);
        try std.testing.expectEqualDeep(payment.Source{ .basket = id }, prepared.payment.debits.items[1].source);
        try std.testing.expectEqual(offer.route.haul.food, prepared.payment.debits.items[1].units.count());
    }
}
