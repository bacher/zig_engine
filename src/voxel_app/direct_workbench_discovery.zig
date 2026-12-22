//! Derived local indexes for direct workbench offers. The simulation owns stock,
//! demand, readiness and payment. A lookup and a turn never reserve resources.
const std = @import("std");
const spatial = @import("supply_geometry.zig");
const direct = @import("direct_workbench_geometry.zig");
const workbenches = @import("workbench_registration.zig");
const production = @import("workbench_production.zig");
const allocation = @import("direct_workbench_allocation.zig");

const Identity = allocation.Identity;
const BlockType = allocation.BlockType;
const Offer = allocation.Offer;
const Cell = spatial.Cell;
const Allocator = std.mem.Allocator;

pub const Side = enum { output, input };
pub const Bench = struct { identity: Identity, geometry: workbenches.Geometry };
pub const Candidate = struct { bench: Bench, material: BlockType };
pub const Lookup = union(enum) { pending, candidate: Candidate, done, invalidated };

// A 101-cell search covers at most two 128 m buckets per axis. The partial
// bucket at the seam can add one more X bucket.
const nearby_bucket_limit = 3 * 2 * 2;
const BucketKey = struct { cell: Cell, side: Side, material: BlockType };
const Bucket = struct {
    benches: std.AutoArrayHashMapUnmanaged(Identity, workbenches.Geometry) = .empty,
    revision: u64 = 0,
};

pub const Query = struct {
    side: Side,
    origin: Bench,
    area: spatial.BucketRange,
    materials: [production.buffer_capacity]BlockType = undefined,
    material_count: usize = 0,
    material_index: usize = 0,
    bucket_index: usize = 0,
    bench_index: usize = 0,
    checked_revision: u64,
    revisions: [production.buffer_capacity][nearby_bucket_limit]u64 = undefined,

    fn key(self: *const Query, material: usize, bucket: usize) BucketKey {
        return .{ .cell = self.area.at(bucket), .side = self.side, .material = self.materials[material] };
    }
};

pub const Index = struct {
    world: Cell,
    buckets: std.AutoHashMapUnmanaged(BucketKey, Bucket) = .empty,
    revision: u64 = 0,

    pub fn init(world: Cell) Index {
        for (world) |limit| std.debug.assert(limit != 0);
        return .{ .world = world };
    }

    pub fn deinit(self: *Index, allocator: Allocator) void {
        var buckets = self.buckets.valueIterator();
        while (buckets.next()) |bucket| bucket.benches.deinit(allocator);
        self.buckets.deinit(allocator);
        self.* = init(self.world);
    }

    /// Publish an actual ready output or open input material. Registered bench
    /// geometry is fixed by lifetime. Call remove with that geometry when the
    /// opportunity closes or the bench unregisters.
    pub fn set(self: *Index, allocator: Allocator, side: Side, material: BlockType, bench: Bench) !void {
        for (self.world, bench.geometry.middle) |limit, coordinate| std.debug.assert(coordinate < limit);
        std.debug.assert(bench.identity.kind == .workbench and material != .none);
        const key = benchKey(side, material, bench);
        const entry = try self.buckets.getOrPut(allocator, key);
        const bucket = entry.value_ptr;
        if (!entry.found_existing) bucket.* = .{};
        errdefer if (!entry.found_existing) {
            bucket.benches.deinit(allocator);
            _ = self.buckets.remove(key);
        };
        const member = try bucket.benches.getOrPut(allocator, bench.identity);
        if (member.found_existing) {
            std.debug.assert(std.meta.eql(member.value_ptr.*, bench.geometry));
            return;
        }
        member.value_ptr.* = bench.geometry;
        self.changed(bucket);
    }

    pub fn remove(self: *Index, allocator: Allocator, side: Side, material: BlockType, bench: Bench) void {
        const key = benchKey(side, material, bench);
        const bucket = self.buckets.getPtr(key) orelse return;
        if (!bucket.benches.swapRemove(bench.identity)) return;
        self.changed(bucket);
        if (bucket.benches.count() == 0) {
            bucket.benches.deinit(allocator);
            _ = self.buckets.remove(key);
        }
    }

    /// Invalidate comparisons that may have observed this indexed opportunity
    /// when eligibility changes without changing membership.
    pub fn touch(self: *Index, side: Side, material: BlockType, bench: Bench) void {
        const bucket = self.buckets.getPtr(benchKey(side, material, bench)) orelse return;
        if (bucket.benches.contains(bench.identity)) self.changed(bucket);
    }

    fn changed(self: *Index, bucket: *Bucket) void {
        self.revision += 1;
        bucket.revision = self.revision;
    }

    fn benchKey(side: Side, material: BlockType, bench: Bench) BucketKey {
        return .{ .side = side, .material = material, .cell = spatial.spatialBucket(bench.geometry.middle) };
    }

    fn revisionAt(self: *const Index, key: BucketKey) u64 {
        return if (self.buckets.getPtr(key)) |bucket| bucket.revision else 0;
    }

    /// Begin a producer search over up to one buffer of stock, or a receiver
    /// search for its requested material. Repeated materials share one lookup.
    pub fn query(self: *const Index, side: Side, origin: Bench, materials: []const BlockType) Query {
        std.debug.assert(materials.len <= production.buffer_capacity);
        for (self.world, origin.geometry.middle) |limit, coordinate| std.debug.assert(coordinate < limit);
        var result: Query = .{
            .side = side,
            .origin = origin,
            .area = .init(self.world, spatial.cellCenter(origin.geometry.middle), 2 * direct.reach_metres),
            .checked_revision = self.revision,
        };
        std.debug.assert(result.area.len() <= nearby_bucket_limit);
        for (materials) |material| {
            std.debug.assert(material != .none);
            if (std.mem.indexOfScalar(BlockType, result.materials[0..result.material_count], material) != null) continue;
            const index = result.material_count;
            result.materials[index] = material;
            result.material_count += 1;
            for (0..result.area.len()) |bucket| result.revisions[index][bucket] = self.revisionAt(result.key(index, bucket));
        }
        return result;
    }

    /// Revisions cover previously examined buckets too. A relevant insertion
    /// behind a cursor or removal of the last member invalidates the search.
    /// Unrelated changes incur only the fixed local revision check.
    pub fn current(self: *const Index, search: *Query) bool {
        if (search.checked_revision == self.revision) return true;
        for (0..search.material_count) |material| {
            for (0..search.area.len()) |bucket| {
                if (search.revisions[material][bucket] != self.revisionAt(search.key(material, bucket))) return false;
            }
        }
        search.checked_revision = self.revision;
        return true;
    }

    pub fn hasCandidates(self: *const Index, search: *const Query) bool {
        for (0..search.material_count) |material| {
            for (0..search.area.len()) |bucket| {
                const row = self.buckets.getPtr(search.key(material, bucket)) orelse continue;
                if (row.benches.count() > 1) return true;
                const identity = row.benches.keys()[0];
                if (!identity.eql(search.origin.identity) and identity.world_session == search.origin.identity.world_session and
                    direct.inBenchRange(self.world[0], search.origin.geometry.middle, row.benches.values()[0].middle)) return true;
            }
        }
        return false;
    }

    /// Examine at most one member or advance past one bucket. Callers charge
    /// every step to their service budget and retain the cursor on exhaustion.
    pub fn step(self: *const Index, search: *Query) Lookup {
        if (!self.current(search)) return .invalidated;
        if (search.material_index == search.material_count) return .done;
        const key = search.key(search.material_index, search.bucket_index);
        if (self.buckets.getPtr(key)) |bucket| {
            const index = search.bench_index;
            if (index < bucket.benches.count()) {
                search.bench_index += 1;
                const identity = bucket.benches.keys()[index];
                const geometry = bucket.benches.values()[index];
                if (identity.eql(search.origin.identity) or identity.world_session != search.origin.identity.world_session or
                    !direct.inBenchRange(self.world[0], search.origin.geometry.middle, geometry.middle)) return .pending;
                return .{ .candidate = .{ .bench = .{ .identity = identity, .geometry = geometry }, .material = key.material } };
            }
        }
        search.bench_index = 0;
        search.bucket_index += 1;
        if (search.bucket_index == search.area.len()) {
            search.bucket_index = 0;
            search.material_index += 1;
        }
        return .pending;
    }
};

/// One stable circular order per producer. After the first successful turn,
/// start strictly after the last consumer and wrap by typed identity. With the
/// same object key across materials and cells, a busy object takes one turn.
pub const Rotation = struct {
    last: ?Identity = null,

    pub fn accept(self: *Rotation, winner: Offer) void {
        self.last = winner.request.object;
    }

    pub fn precedes(self: Rotation, a: Offer, b: Offer) bool {
        if (a.request.object.eql(b.request.object)) {
            // Supply candidates for a site must use its scheduler's cell selection.
            if (a.travel_ms != b.travel_ms) return a.travel_ms < b.travel_ms;
            return switch (a.request.target) {
                .input => |material| @backingInt(material) < @backingInt(b.request.target.input),
                .site_cell => |cell| cell < b.request.target.site_cell,
            };
        }
        if (self.last) |last| {
            const a_wraps = !allocation.identityLess(last, a.request.object);
            const b_wraps = !allocation.identityLess(last, b.request.object);
            if (a_wraps != b_wraps) return !a_wraps;
        } else if (a.travel_ms != b.travel_ms) {
            return a.travel_ms < b.travel_ms;
        }
        return allocation.identityLess(a.request.object, b.request.object);
    }
};

pub const TurnStep = union(enum) { pending, complete: ?Offer, invalidated };

pub const BenchOffer = struct { offer: Offer, food_cost: u64 };

/// Build the same proposal whether discovery starts at the sender or receiver.
pub fn benchOffer(world: Cell, source: Bench, consumer: Bench, material: BlockType) direct.Error!BenchOffer {
    const route = try direct.benchRoute(world, source.geometry, consumer.geometry);
    return .{
        .offer = .{
            .source = source.identity,
            .request = .{ .object = consumer.identity, .target = .{ .input = material } },
            .material = material,
            .travel_ms = route.haul.milliseconds,
        },
        .food_cost = route.haul.food,
    };
}

/// Retains one best provisional offer across a bounded demand search. The
/// caller restarts when producer readiness, payment or comparison filters
/// change, and rechecks all authority-owned conditions before a commit.
pub const TurnSearch = struct {
    query: Query,
    rotation: Rotation,
    best: ?Offer = null,

    pub fn init(index: *const Index, source: Bench, materials: []const BlockType, rotation: Rotation) TurnSearch {
        return .{ .query = index.query(.input, source, materials), .rotation = rotation };
    }

    pub fn step(
        self: *TurnSearch,
        index: *const Index,
        context: anytype,
        comptime eligible: fn (@TypeOf(context), Offer, u64) bool,
    ) TurnStep {
        const candidate = switch (index.step(&self.query)) {
            .invalidated => return .invalidated,
            .done => return .{ .complete = self.best },
            .pending => return .pending,
            .candidate => |candidate| candidate,
        };
        const candidate_offer = benchOffer(index.world, self.query.origin, candidate.bench, candidate.material) catch return .pending;
        const offer = candidate_offer.offer;
        if (self.best) |best| if (!self.rotation.precedes(offer, best)) return .pending;
        if (eligible(context, offer, candidate_offer.food_cost)) self.best = offer;
        return .pending;
    }
};

fn testBench(id: u64, middle: Cell) Bench {
    return .{
        .identity = .{ .world_session = 1, .kind = .workbench, .id = id, .lifetime = id },
        .geometry = .{ .middle = middle, .front = .north },
    };
}

test "direct discovery filters by side, material, identity and exact wrapped reach" {
    const allocator = std.testing.allocator;
    var index = Index.init(.{ 416, 512, 256 });
    defer index.deinit(allocator);
    const source = testBench(1, .{ 410, 150, 44 });
    const boundary = testBench(2, .{ 24, 190, 44 });
    const outside = testBench(3, .{ 24, 190, 45 });
    const wrong_material = testBench(4, .{ 411, 150, 44 });
    const wrong_side = testBench(5, .{ 412, 150, 44 });
    var old_session = testBench(6, boundary.geometry.middle);
    old_session.identity.world_session = 0;
    for ([_]Bench{ source, boundary, outside, old_session }) |bench| try index.set(allocator, .output, .planks, bench);
    try index.set(allocator, .output, .cement, wrong_material);
    try index.set(allocator, .input, .planks, wrong_side);

    var search = index.query(.output, source, &.{ .planks, .planks });
    var found = false;
    for (0..32) |_| switch (index.step(&search)) {
        .candidate => |candidate| {
            try std.testing.expect(!found);
            try std.testing.expectEqual(boundary.identity, candidate.bench.identity);
            try std.testing.expectEqual(.planks, candidate.material);
            found = true;
        },
        .pending => {},
        .done => {
            try std.testing.expect(found);
            try std.testing.expectEqual(.done, index.step(&search));
            return;
        },
        .invalidated => return error.UnexpectedInvalidation,
    };
    return error.SearchDidNotFinish;
}

test "direct discovery keeps its dense bucket cursor through unrelated changes" {
    const allocator = std.testing.allocator;
    var index = Index.init(.{ 1024, 1024, 256 });
    defer index.deinit(allocator);
    const consumer = testBench(100, .{ 80, 75, 26 });
    for (0..40) |i| try index.set(allocator, .output, .planks, testBench(i + 1, .{ @intCast(80 + i), 76, 26 }));
    var search = index.query(.output, consumer, &.{.planks});
    for (0..6) |i| try std.testing.expectEqual(i + 1, index.step(&search).candidate.bench.identity.id);

    try index.set(allocator, .output, .planks, testBench(101, .{ 700, 700, 26 }));
    try index.set(allocator, .output, .cement, testBench(102, .{ 81, 75, 26 }));
    try index.set(allocator, .input, .planks, testBench(103, .{ 82, 75, 26 }));
    try std.testing.expectEqual(7, index.step(&search).candidate.bench.identity.id);

    // Removing an earlier member moves the final dense entry into its place.
    index.remove(allocator, .output, .planks, testBench(1, .{ 80, 76, 26 }));
    try std.testing.expectEqual(.invalidated, index.step(&search));
    search = index.query(.output, consumer, &.{.planks});
    try std.testing.expectEqual(40, index.step(&search).candidate.bench.identity.id);
    index.touch(.output, .planks, testBench(40, .{ 119, 76, 26 }));
    try std.testing.expectEqual(.invalidated, index.step(&search));
}

test "direct discovery notices a previously examined bucket becoming empty" {
    const allocator = std.testing.allocator;
    var index = Index.init(.{ 512, 512, 256 });
    defer index.deinit(allocator);
    const consumer = testBench(1, .{ 127, 75, 26 });
    const first = testBench(2, .{ 126, 75, 26 });
    const second = testBench(3, .{ 129, 75, 26 });
    try index.set(allocator, .output, .planks, first);
    try index.set(allocator, .output, .planks, second);
    var search = index.query(.output, consumer, &.{.planks});
    try std.testing.expectEqual(2, index.step(&search).candidate.bench.identity.id);
    try std.testing.expectEqual(.pending, index.step(&search));

    index.remove(allocator, .output, .planks, first);
    try std.testing.expectEqual(.invalidated, index.step(&search));
    search = index.query(.output, consumer, &.{.planks});
    try std.testing.expectEqual(.pending, index.step(&search));
    try std.testing.expectEqual(3, index.step(&search).candidate.bench.identity.id);
}

fn testCanPay(balance: u64, _: Offer, food: u64) bool {
    return balance >= food;
}

fn finishTurn(index: *const Index, search: *TurnSearch, balance: u64) !?Offer {
    for (0..32) |_| switch (search.step(index, balance, testCanPay)) {
        .pending => {},
        .complete => |offer| return offer,
        .invalidated => return error.UnexpectedInvalidation,
    };
    return error.SearchDidNotFinish;
}

test "direct turn compares all output materials using actual handover travel and skips infeasible routes" {
    const allocator = std.testing.allocator;
    var index = Index.init(.{ 256, 256, 256 });
    defer index.deinit(allocator);
    const source = testBench(1, .{ 50, 50, 20 });
    const far_handover = testBench(2, .{ 52, 50, 20 });
    const near_handover = testBench(3, .{ 44, 50, 20 });
    try index.set(allocator, .input, .planks, far_handover);
    try index.set(allocator, .input, .cement, near_handover);
    var rotation: Rotation = .{};
    var search = TurnSearch.init(&index, source, &.{ .planks, .cement }, rotation);

    try std.testing.expectEqual(.pending, search.step(&index, @as(u64, 12), testCanPay));
    const first = (try finishTurn(&index, &search, 12)).?;
    try std.testing.expect(first.request.object.eql(near_handover.identity));
    try std.testing.expectEqual(@as(u64, 1000), first.travel_ms);
    try std.testing.expectEqual(.cement, first.material);
    try std.testing.expect(rotation.last == null);
    rotation.accept(first);

    search = TurnSearch.init(&index, source, &.{ .planks, .cement }, rotation);
    const second = (try finishTurn(&index, &search, 12)).?;
    try std.testing.expect(second.request.object.eql(far_handover.identity));
    try std.testing.expectEqual(@as(u64, 3000), second.travel_ms);
    search = TurnSearch.init(&index, source, &.{ .planks, .cement }, rotation);
    const affordable = (try finishTurn(&index, &search, 4)).?;
    try std.testing.expect(affordable.request.eql(first.request));

    search = TurnSearch.init(&index, source, &.{}, rotation);
    try std.testing.expectEqual(@as(?Offer, null), try finishTurn(&index, &search, 12));
    try std.testing.expect(rotation.last.?.eql(near_handover.identity));
    search = TurnSearch.init(&index, source, &.{ .planks, .cement }, rotation);
    try std.testing.expect((try finishTurn(&index, &search, 12)).?.request.eql(second.request));
}

test "direct rotation assigns one turn to a site regardless of its cells and materials" {
    const source = testBench(10, .{ 0, 10, 5 }).identity;
    const maker = testBench(1, .{ 0, 10, 10 }).identity;
    const site: Identity = .{ .world_session = 1, .kind = .construction, .id = 2, .lifetime = 6 };
    const basket: Offer = .{
        .source = source,
        .request = .{ .object = site, .target = .{ .site_cell = 300 } },
        .material = .basket,
        .travel_ms = 100,
    };
    const plank: Offer = .{
        .source = source,
        .request = .{ .object = site, .target = .{ .site_cell = 12 } },
        .material = .planks,
        .travel_ms = 100,
    };
    const ingredient: Offer = .{
        .source = source,
        .request = .{ .object = maker, .target = .{ .input = .planks } },
        .material = .planks,
        .travel_ms = 5000,
    };
    var rotation: Rotation = .{};
    try std.testing.expect(rotation.precedes(basket, ingredient));
    try std.testing.expect(rotation.precedes(plank, basket));
    rotation.accept(basket);
    try std.testing.expect(rotation.precedes(ingredient, plank));
    try std.testing.expect(rotation.precedes(ingredient, basket));
    rotation.accept(ingredient);
    try std.testing.expect(rotation.precedes(plank, ingredient));
    try std.testing.expect(rotation.precedes(basket, ingredient));
    rotation = .{};
    var tied = ingredient;
    tied.travel_ms = basket.travel_ms;
    try std.testing.expect(rotation.precedes(tied, basket));
    try std.testing.expect(!rotation.precedes(basket, tied));
}
