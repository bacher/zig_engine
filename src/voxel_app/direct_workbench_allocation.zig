//! Provisional matching for one local set of competing workbench departures.
//! The caller discovers the participant set and owns authoritative eligibility,
//! payment, claims and successful producer rotations.
const std = @import("std");
pub const Identity = @import("construction_state.zig").Identity;
pub const BlockType = @import("block_rules.zig").BlockType;

pub const Request = struct {
    object: Identity,
    target: union(enum) { input: BlockType, site_cell: u32 },

    pub fn eql(a: Request, b: Request) bool {
        return std.meta.eql(a, b);
    }
};

pub const Offer = struct {
    source: Identity,
    request: Request,
    material: BlockType,
    travel_ms: u64,

    /// Both departures are ready now. For the same need, travel duration
    /// orders arrival; the receiving object has no say in the producer's turn.
    pub fn arrivesEarlier(a: Offer, b: Offer) bool {
        std.debug.assert(a.request.eql(b.request));
        return a.travel_ms < b.travel_ms or
            (a.travel_ms == b.travel_ms and identityLess(a.source, b.source));
    }
};

pub fn identityLess(a: Identity, b: Identity) bool {
    if (a.world_session != b.world_session) return a.world_session < b.world_session;
    if (a.id != b.id) return a.id < b.id;
    if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
    return a.lifetime < b.lifetime;
}

pub const SearchStep = union(enum) { pending, offer: Offer, exhausted, invalidated };
pub const Decision = union(enum) { pending, direct: Offer, committed, fallback, invalidated };

/// Discovery supplies two bounded cursors via the adapter passed to `step`:
///   propose(source, *?Forward, ?Offer) SearchStep
///   reconsider(request, *?Reverse) SearchStep
/// `propose` returns the best eligible offer strictly after the given offer in
/// the producer's turn order, or starts at the beginning when it is null.
/// `reconsider` streams eligible offers to one reopened request. The adapter's
/// `precedes(a, b)` compares two offers in the same producer's turn order.
/// Each call spends at most one examination. Null progress starts a new search.
/// An invalidated cursor retires the whole round, including completed searches.
/// The caller must invalidate affected rounds when a relevant eligibility
/// change can bypass a live cursor, for example by changing the contenders or
/// adding a material to a producer whose search already began.
/// Rebuild from current local discovery and the authoritative claims, stock
/// and demand, which already account for any accepted shipments.
pub fn Round(comptime Forward: type, comptime Reverse: type) type {
    return struct {
        const Self = @This();
        const Producer = struct {
            source: Identity,
            progress: ?Forward = null,
            last_proposal: ?Offer = null,
            failed: ?Request = null,
            holding: bool = false,
            committed: bool = false,
            next: ?u32 = null,
        };
        const Repair = struct {
            failed: u32,
            request: Request,
            progress: ?Reverse = null,
            best: ?Offer = null,
        };

        producers: std.ArrayList(Producer) = .empty,
        by_source: std.AutoHashMapUnmanaged(Identity, u32) = .empty,
        held: std.AutoHashMapUnmanaged(Request, u32) = .empty,
        limit: u32,
        first: ?u32 = null,
        last: ?u32 = null,
        repair: ?Repair = null,
        phase: enum { collecting, sealed, invalidated } = .collecting,

        pub fn init(allocator: std.mem.Allocator, producer_limit: u32) !Self {
            var self: Self = .{ .limit = producer_limit };
            errdefer self.deinit(allocator);
            try self.producers.ensureTotalCapacity(allocator, producer_limit);
            try self.by_source.ensureTotalCapacity(allocator, producer_limit);
            try self.held.ensureTotalCapacity(allocator, producer_limit);
            return self;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.producers.deinit(allocator);
            self.by_source.deinit(allocator);
            self.held.deinit(allocator);
        }

        /// Enroll producers incrementally from local discovery. Any producer
        /// whose offer could affect the comparison must be enrolled before seal.
        pub fn addProducer(self: *Self, source: Identity) !void {
            if (self.phase != .collecting) return error.RoundSealed;
            if (source.kind != .workbench) return error.InvalidSource;
            if (self.by_source.contains(source)) return;
            if (self.producers.items.len == self.limit) return error.ProducerLimit;
            const index: u32 = @intCast(self.producers.items.len);
            self.producers.appendAssumeCapacity(.{ .source = source });
            self.by_source.putAssumeCapacityNoClobber(source, index);
            self.enqueue(index);
        }

        pub fn addLiveProducer(self: *Self, allocator: std.mem.Allocator, source: Identity) !void {
            if (self.by_source.contains(source)) return;
            try self.producers.ensureUnusedCapacity(allocator, 1);
            try self.by_source.ensureUnusedCapacity(allocator, 1);
            try self.held.ensureUnusedCapacity(allocator, @intCast(self.producers.items.len + 1));
            try self.addProducer(source);
        }

        pub fn producerCount(self: *const Self) usize {
            return self.producers.items.len;
        }

        pub fn offerAt(self: *const Self, index: usize) ?Offer {
            const producer = &self.producers.items[index];
            return if (producer.holding and !producer.committed) producer.last_proposal else null;
        }

        pub fn seal(self: *Self) void {
            if (self.phase == .collecting) self.phase = .sealed;
        }

        /// Retire stale provisional decisions in constant time. Committed
        /// departures and covered requests remain visible until disposal.
        pub fn invalidate(self: *Self) void {
            self.phase = .invalidated;
        }

        pub fn invalidated(self: *const Self) bool {
            return self.phase == .invalidated;
        }

        pub fn complete(self: *const Self) bool {
            return self.phase == .sealed and self.first == null and self.repair == null;
        }

        pub fn requestDecision(self: *const Self, request: Request) Decision {
            return self.decision(self.held.get(request));
        }

        pub fn producerDecision(self: *const Self, producer: Identity) Decision {
            return self.decision(self.by_source.get(producer));
        }

        fn decision(self: *const Self, index: ?u32) Decision {
            const producer = if (index) |i| &self.producers.items[i] else null;
            if (producer) |record| if (record.committed) return .committed;
            if (self.invalidated()) return .invalidated;
            if (!self.complete()) return .pending;
            if (producer) |record| if (record.holding) return .{ .direct = record.last_proposal.? };
            return .fallback;
        }

        /// Process one comparison examination. Producers take turns even when
        /// one spatial scan needs many slices. A losing proposal advances only
        /// the temporary rank cursor. At most one proposal per producer is held.
        pub fn step(self: *Self, adapter: anytype) void {
            if (self.phase != .sealed) return;
            if (self.repair != null) {
                self.stepRepair(adapter);
                return;
            }
            const index = self.dequeue() orelse return;
            const producer = &self.producers.items[index];
            switch (adapter.propose(producer.source, &producer.progress, producer.last_proposal)) {
                .pending => self.enqueue(index),
                .invalidated => self.invalidate(),
                .exhausted => producer.progress = null,
                .offer => |candidate| {
                    std.debug.assert(candidate.source.eql(producer.source));
                    std.debug.assert(producer.last_proposal == null or adapter.precedes(producer.last_proposal.?, candidate));
                    producer.progress = null;
                    producer.last_proposal = candidate;
                    if (!self.allows(index, candidate)) {
                        self.enqueue(index);
                        return;
                    }
                    if (self.held.get(candidate.request)) |incumbent| {
                        const other = &self.producers.items[incumbent];
                        if (!candidate.arrivesEarlier(other.last_proposal.?)) {
                            self.enqueue(index);
                            return;
                        }
                        _ = self.release(incumbent);
                        self.enqueue(incumbent);
                    }
                    self.hold(index, candidate);
                },
            }
        }

        /// Record a successful authoritative start. The departure and the
        /// covered request stay consumed through subsequent local repairs.
        pub fn accepted(self: *Self, offer: Offer) bool {
            const index = self.currentWinner(offer) orelse return false;
            self.producers.items[index].committed = true;
            return true;
        }

        /// Record a failed authoritative start after updating its eligibility.
        /// Discovery must read the current blocking condition when it searches
        /// again (e.g. remaining food at the source, or the requested cell's
        /// support). The last rejected route for each producer is also skipped
        /// for this round. Use `invalidate` for changes that can also affect
        /// completed searches outside the failed route's vacancy repair.
        pub fn rejected(self: *Self, offer: Offer) bool {
            const index = self.currentWinner(offer) orelse return false;
            const producer = &self.producers.items[index];
            _ = self.release(index);
            producer.failed = offer.request;
            producer.last_proposal = null;
            self.repair = .{ .failed = index, .request = offer.request };
            return true;
        }

        /// Follow the vacancy using reverse local discovery. A producer may
        /// recover an earlier choice and open the worse request it was holding.
        /// Each transfer improves that producer's turn rank. Once the vacancy
        /// stops moving, the failed producer can propose to other requests.
        fn stepRepair(self: *Self, adapter: anytype) void {
            const repair = &self.repair.?;
            switch (adapter.reconsider(repair.request, &repair.progress)) {
                .pending => {},
                .invalidated => self.invalidate(),
                .offer => |candidate| {
                    std.debug.assert(candidate.request.eql(repair.request));
                    const index = self.by_source.get(candidate.source) orelse return;
                    if (index == repair.failed or !self.allows(index, candidate)) return;
                    const producer = &self.producers.items[index];
                    if (producer.holding and !adapter.precedes(candidate, producer.last_proposal.?)) return;
                    if (repair.best == null or candidate.arrivesEarlier(repair.best.?)) repair.best = candidate;
                },
                .exhausted => {
                    if (repair.best) |candidate| {
                        const index = self.by_source.get(candidate.source).?;
                        const previous = self.release(index);
                        self.hold(index, candidate);
                        if (previous) |offer| {
                            repair.* = .{ .failed = repair.failed, .request = offer.request };
                            return;
                        }
                    }
                    self.enqueue(repair.failed);
                    self.repair = null;
                },
            }
        }

        fn currentWinner(self: *const Self, offer: Offer) ?u32 {
            if (!self.complete()) return null;
            const index = self.held.get(offer.request) orelse return null;
            const producer = &self.producers.items[index];
            if (producer.committed or !std.meta.eql(producer.last_proposal.?, offer)) return null;
            return index;
        }

        fn allows(self: *const Self, index: u32, candidate: Offer) bool {
            const producer = &self.producers.items[index];
            if (producer.committed or candidate.source.eql(candidate.request.object) or
                candidate.source.world_session != candidate.request.object.world_session) return false;
            if (producer.failed) |request| if (request.eql(candidate.request)) return false;
            if (self.held.get(candidate.request)) |incumbent| {
                if (self.producers.items[incumbent].committed) return false;
            }
            return switch (candidate.request.target) {
                .input => |material| candidate.request.object.kind == .workbench and material == candidate.material,
                .site_cell => candidate.request.object.kind == .construction,
            };
        }

        fn hold(self: *Self, index: u32, offer: Offer) void {
            const producer = &self.producers.items[index];
            std.debug.assert(!producer.holding);
            producer.last_proposal = offer;
            producer.holding = true;
            self.held.putAssumeCapacityNoClobber(offer.request, index);
        }

        fn release(self: *Self, index: u32) ?Offer {
            const producer = &self.producers.items[index];
            if (!producer.holding) return null;
            const offer = producer.last_proposal.?;
            std.debug.assert(!producer.committed);
            const removed = self.held.remove(offer.request);
            std.debug.assert(removed);
            producer.holding = false;
            return offer;
        }

        fn enqueue(self: *Self, index: u32) void {
            std.debug.assert(self.producers.items[index].next == null);
            if (self.last) |last| self.producers.items[last].next = index else self.first = index;
            self.last = index;
        }

        fn dequeue(self: *Self) ?u32 {
            const index = self.first orelse return null;
            const producer = &self.producers.items[index];
            self.first = producer.next;
            if (self.first == null) self.last = null;
            producer.next = null;
            return index;
        }
    };
}

fn bench(id: u64) Identity {
    return .{ .world_session = 1, .kind = .workbench, .id = id, .lifetime = id };
}

fn input(receiver: u64) Request {
    return .{ .object = bench(receiver), .target = .{ .input = .planks } };
}

fn testOffer(source: u64, receiver: u64, travel_ms: u64) Offer {
    return .{ .source = bench(source), .request = input(receiver), .material = .planks, .travel_ms = travel_ms };
}

const TestAdapter = struct {
    const Scan = struct { cursor: usize = 0, best: ?Offer = null };
    const Allocation = Round(Scan, usize);

    offers: []const Offer,
    unfunded: ?Identity = null,
    reverse_invalidated: bool = false,
    proposals: usize = 0,
    reconsiderations: usize = 0,

    fn precedes(_: *const TestAdapter, a: Offer, b: Offer) bool {
        return a.travel_ms < b.travel_ms or
            (a.travel_ms == b.travel_ms and identityLess(a.request.object, b.request.object));
    }

    fn propose(self: *TestAdapter, source: Identity, progress: *?Scan, after: ?Offer) SearchStep {
        self.proposals += 1;
        if (self.unfunded) |unfunded| if (source.eql(unfunded)) return .exhausted;
        if (progress.* == null) progress.* = .{};
        const scan = &progress.*.?;
        if (scan.cursor == self.offers.len) return if (scan.best) |best| .{ .offer = best } else .exhausted;
        const candidate = self.offers[scan.cursor];
        scan.cursor += 1;
        if (candidate.source.eql(source) and
            (after == null or self.precedes(after.?, candidate)) and
            (scan.best == null or self.precedes(candidate, scan.best.?))) scan.best = candidate;
        return .pending;
    }

    fn reconsider(self: *TestAdapter, request: Request, progress: *?usize) SearchStep {
        self.reconsiderations += 1;
        if (self.reverse_invalidated) return .invalidated;
        if (progress.* == null) progress.* = 0;
        if (progress.*.? == self.offers.len) return .exhausted;
        const candidate = self.offers[progress.*.?];
        progress.*.? += 1;
        if (self.unfunded) |unfunded| if (candidate.source.eql(unfunded)) return .pending;
        return if (candidate.request.eql(request)) .{ .offer = candidate } else .pending;
    }

    fn drain(self: *TestAdapter, round: *Allocation) !void {
        for (0..256) |_| {
            if (round.complete()) return;
            if (round.invalidated()) return error.RoundInvalidated;
            const examined = self.proposals + self.reconsiderations;
            round.step(self);
            try std.testing.expectEqual(examined + 1, self.proposals + self.reconsiderations);
            if (!round.complete()) try std.testing.expectEqual(.pending, round.requestDecision(input(101)));
        }
        return error.StepLimit;
    }
};

test "direct allocation waits through one-examination slices and releases a losing producer" {
    const allocator = std.testing.allocator;
    const offers = [_]Offer{ testOffer(1, 101, 15), testOffer(1, 102, 25), testOffer(2, 101, 10) };
    for ([_][2]u64{ .{ 1, 2 }, .{ 2, 1 } }) |producer_order| {
        var round = try TestAdapter.Allocation.init(allocator, 2);
        defer round.deinit(allocator);
        var discovery: TestAdapter = .{ .offers = &offers };
        for (producer_order) |source| try round.addProducer(bench(source));
        try round.addProducer(bench(1)); // Duplicate enrollment is coalesced.
        try std.testing.expectError(error.ProducerLimit, round.addProducer(bench(3)));
        try std.testing.expectEqual(.pending, round.requestDecision(input(103)));
        round.seal();
        try discovery.drain(&round);
        try std.testing.expectEqual(offers[2], round.requestDecision(input(101)).direct);
        try std.testing.expectEqual(offers[1], round.requestDecision(input(102)).direct);
        try std.testing.expectEqual(.fallback, round.requestDecision(input(103)));
        const examined = discovery.proposals;
        round.step(&discovery);
        try std.testing.expectEqual(examined, discovery.proposals);
    }
}

test "direct allocation restores an earlier turn after disjoint payer loss" {
    const offers = [_]Offer{
        testOffer(3, 103, 1),
        testOffer(2, 102, 40),
        testOffer(2, 101, 20),
        testOffer(1, 101, 10),
        testOffer(4, 102, 50),
    };
    var round = try TestAdapter.Allocation.init(std.testing.allocator, 4);
    defer round.deinit(std.testing.allocator);
    for (1..5) |source| try round.addProducer(bench(source));
    round.seal();

    var discovery: TestAdapter = .{ .offers = &offers };
    try discovery.drain(&round);
    try std.testing.expectEqual(offers[3], round.requestDecision(input(101)).direct);
    try std.testing.expectEqual(offers[1], round.requestDecision(input(102)).direct);
    try std.testing.expect(round.accepted(offers[0]));

    discovery.unfunded = bench(1);
    try std.testing.expect(round.rejected(offers[3]));
    try std.testing.expectEqual(.pending, round.requestDecision(input(101)));
    try std.testing.expectEqual(.committed, round.requestDecision(input(103)));
    const proposals_before = discovery.proposals;
    try discovery.drain(&round);
    try std.testing.expectEqual(proposals_before + 1, discovery.proposals);
    try std.testing.expectEqual(offers[2], round.requestDecision(input(101)).direct);
    try std.testing.expectEqual(offers[4], round.requestDecision(input(102)).direct);
    try std.testing.expectEqual(.committed, round.requestDecision(input(103)));
    try std.testing.expectEqual(.fallback, round.producerDecision(bench(1)));
    try std.testing.expect(!round.accepted(offers[3]));
}

test "direct allocation skips a rejected route in the same comparison and tries another need" {
    const offers = [_]Offer{ testOffer(1, 101, 1), testOffer(1, 102, 10) };
    var round = try TestAdapter.Allocation.init(std.testing.allocator, 1);
    defer round.deinit(std.testing.allocator);
    try round.addProducer(bench(1));
    round.seal();
    var discovery: TestAdapter = .{ .offers = &offers };
    try discovery.drain(&round);
    try std.testing.expect(round.rejected(offers[0]));
    try discovery.drain(&round);
    try std.testing.expectEqual(.fallback, round.requestDecision(input(101)));
    try std.testing.expectEqual(offers[1], round.requestDecision(input(102)).direct);
}

test "direct allocation keeps committed decisions when repair invalidates the round" {
    const offers = [_]Offer{ testOffer(1, 101, 10), testOffer(2, 102, 20) };
    var round = try TestAdapter.Allocation.init(std.testing.allocator, 2);
    defer round.deinit(std.testing.allocator);
    for (offers) |candidate| try round.addProducer(candidate.source);
    round.seal();
    var discovery: TestAdapter = .{ .offers = &offers };
    try discovery.drain(&round);
    try std.testing.expect(round.accepted(offers[0]));
    try std.testing.expect(round.rejected(offers[1]));

    discovery.reverse_invalidated = true;
    round.step(&discovery);
    try std.testing.expect(round.invalidated());
    try std.testing.expectEqual(.committed, round.requestDecision(input(101)));
    try std.testing.expectEqual(.committed, round.producerDecision(bench(1)));
    try std.testing.expectEqual(.invalidated, round.requestDecision(input(102)));
    try std.testing.expectEqual(.invalidated, round.producerDecision(bench(2)));
    try std.testing.expect(!round.accepted(offers[1]));
    round.step(&discovery);
    try std.testing.expectEqual(@as(usize, 1), discovery.reconsiderations);
}

test "direct allocation distinguishes target cells, lifetimes and stable source ties" {
    const site: Identity = .{ .world_session = 1, .id = 101, .lifetime = 1 };
    const cell: Request = .{ .object = site, .target = .{ .site_cell = 2 } };
    const other_cell: Request = .{ .object = site, .target = .{ .site_cell = 3 } };
    var replacement = cell;
    replacement.object.lifetime += 1;
    const offers = [_]Offer{
        .{ .source = bench(3), .request = other_cell, .material = .planks, .travel_ms = 40 },
        .{ .source = bench(2), .request = cell, .material = .planks, .travel_ms = 10 },
        .{ .source = bench(1), .request = cell, .material = .planks, .travel_ms = 10 },
    };
    var round = try TestAdapter.Allocation.init(std.testing.allocator, 3);
    defer round.deinit(std.testing.allocator);
    for (offers) |candidate| try round.addProducer(candidate.source);
    round.seal();
    var discovery: TestAdapter = .{ .offers = &offers };
    try discovery.drain(&round);
    try std.testing.expectEqual(offers[2], round.requestDecision(cell).direct);
    try std.testing.expectEqual(offers[0], round.requestDecision(other_cell).direct);
    try std.testing.expectEqual(.fallback, round.requestDecision(replacement));
}

test "direct allocation keeps one held offer per producer in dense contention" {
    const count = 40;
    const Dense = struct {
        calls: usize = 0,

        fn precedes(_: *@This(), a: Offer, b: Offer) bool {
            return a.travel_ms < b.travel_ms;
        }

        fn propose(self: *@This(), source: Identity, _: *?void, after: ?Offer) SearchStep {
            self.calls += 1;
            const rank = if (after) |previous| previous.request.object.id - 99 else 0;
            if (rank >= count) return .exhausted;
            return .{ .offer = testOffer(source.id, 100 + rank, 100 * rank + source.id) };
        }

        fn reconsider(_: *@This(), _: Request, _: *?void) SearchStep {
            unreachable;
        }
    };
    var round = try Round(void, void).init(std.testing.allocator, count);
    defer round.deinit(std.testing.allocator);
    for (0..count) |source| try round.addProducer(bench(count - source));
    round.seal();
    var discovery: Dense = .{};
    for (0..count * count) |_| {
        if (round.complete()) break;
        const calls = discovery.calls;
        round.step(&discovery);
        try std.testing.expectEqual(calls + 1, discovery.calls);
        try std.testing.expect(round.held.count() <= count);
        try std.testing.expectEqual(count, round.producers.items.len);
    }
    try std.testing.expect(round.complete());
    try std.testing.expectEqual(count, round.held.count());
    for (0..count) |rank| {
        const winner = round.requestDecision(input(100 + rank)).direct;
        try std.testing.expectEqual(rank + 1, winner.source.id);
    }
}
