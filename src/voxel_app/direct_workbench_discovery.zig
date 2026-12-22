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
const Bounds = @import("extraction_zone.zig").Bounds;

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
    output_regions: std.AutoHashMapUnmanaged(RegionKey, OutputRegion) = .empty,
    revision: u64 = 0,

    pub fn init(world: Cell) Index {
        for (world) |limit| std.debug.assert(limit != 0);
        return .{ .world = world };
    }

    pub fn deinit(self: *Index, allocator: Allocator) void {
        var buckets = self.buckets.valueIterator();
        while (buckets.next()) |bucket| bucket.benches.deinit(allocator);
        self.buckets.deinit(allocator);
        self.output_regions.deinit(allocator);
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
        if (bucket.benches.get(bench.identity)) |existing| {
            std.debug.assert(std.meta.eql(existing, bench.geometry));
            return;
        }
        try bucket.benches.ensureUnusedCapacity(allocator, 1);
        if (side == .output) try self.output_regions.ensureUnusedCapacity(allocator, tier_count);
        bucket.benches.putAssumeCapacityNoClobber(bench.identity, bench.geometry);
        self.changed(bucket);
        if (side == .output) self.changeOutputRegions(material, bench.geometry.middle, .add);
    }

    pub fn remove(self: *Index, allocator: Allocator, side: Side, material: BlockType, bench: Bench) void {
        const key = benchKey(side, material, bench);
        const bucket = self.buckets.getPtr(key) orelse return;
        if (!bucket.benches.swapRemove(bench.identity)) return;
        self.changed(bucket);
        if (side == .output) self.changeOutputRegions(material, bench.geometry.middle, .remove);
        if (bucket.benches.count() == 0) {
            bucket.benches.deinit(allocator);
            _ = self.buckets.remove(key);
        }
    }

    /// Invalidate comparisons that may have observed this indexed opportunity
    /// when eligibility changes without changing membership.
    pub fn touch(self: *Index, side: Side, material: BlockType, bench: Bench) void {
        const bucket = self.buckets.getPtr(benchKey(side, material, bench)) orelse return;
        if (bucket.benches.contains(bench.identity)) {
            self.changed(bucket);
            if (side == .output) self.changeOutputRegions(material, bench.geometry.middle, .touch);
        }
    }

    fn changeOutputRegions(self: *Index, material: BlockType, middle: Cell, change: enum { add, remove, touch }) void {
        const last_tier = worldTier(self.world);
        for (spatial.bucket_shift..@as(usize, last_tier) + 1) |tier| {
            const shift: u5 = @intCast(tier);
            const key: RegionKey = .{ .cell = spatial.spatialBucketAtShift(middle, shift), .shift = shift, .material = material };
            const row = switch (change) {
                .add => row: {
                    const entry = self.output_regions.getOrPutAssumeCapacity(key);
                    if (!entry.found_existing) entry.value_ptr.* = .{};
                    entry.value_ptr.count += 1;
                    break :row entry.value_ptr;
                },
                .remove, .touch => self.output_regions.getPtr(key).?,
            };
            row.revision = self.revision;
            if (change == .remove) {
                row.count -= 1;
                if (row.count == 0) _ = self.output_regions.remove(key);
            }
        }
    }

    fn outputRevision(self: *const Index, key: RegionKey) u64 {
        return if (self.output_regions.getPtr(key)) |row| row.revision else 0;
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

const tier_count = 32 - spatial.bucket_shift;
const RegionKey = struct { cell: Cell, shift: u5, material: BlockType };
const OutputRegion = struct { count: usize = 0, revision: u64 = 0 };

fn worldTier(world: Cell) u5 {
    const extent = @max(world[0], world[1], world[2]);
    return @max(spatial.bucket_shift, std.math.log2_int(u32, extent));
}

pub const SiteCandidate = struct {
    site: Identity,
    cell_index: u32,
    cell: Cell,
    bounds: Bounds,
    material: BlockType,

    pub fn request(self: SiteCandidate) allocation.Request {
        return .{ .object = self.site, .target = .{ .site_cell = self.cell_index } };
    }

    fn range(self: SiteCandidate, world: Cell) direct.SiteRange {
        return .init(world[0], self.bounds);
    }

    pub fn nearbyBuckets(self: SiteCandidate, world: Cell) ?spatial.BucketRange {
        const reach = self.range(world);
        if (siteTier(world, reach) != spatial.bucket_shift) return null;
        return .init(world, reach.center, reach.search_radius);
    }
};

fn siteTier(world: Cell, range: direct.SiteRange) u5 {
    const radius = @as(u64, @intCast(@divTrunc(range.search_radius + 1, 2)));
    const width = std.math.ceilPowerOfTwo(u64, radius) catch unreachable;
    return @intCast(@min(worldTier(world), @max(spatial.bucket_shift, std.math.log2_int(u64, width))));
}

pub fn siteOffer(world: Cell, source: Bench, candidate: SiteCandidate) direct.Error!RouteOffer {
    const route = try direct.siteRoute(world, source.geometry, candidate.range(world), candidate.cell);
    return .{
        .offer = .{ .source = source.identity, .request = candidate.request(), .material = candidate.material, .travel_ms = route.travel.haul.milliseconds },
        .food_cost = route.foodCost(),
    };
}

const SiteRow = struct {
    members: std.AutoArrayHashMapUnmanaged(Identity, SiteCandidate) = .empty,
    revision: u64 = 0,
};

/// Index whole-site envelopes at a scale matching their radius. This bounds
/// registration to a few coarse buckets, including across the wrapped seam.
pub const Sites = struct {
    rows: std.AutoHashMapUnmanaged(RegionKey, SiteRow) = .empty,
    counts: [tier_count]usize = @splat(0),
    tiers: std.StaticBitSet(tier_count) = .empty,
    revision: u64 = 0,

    pub fn deinit(self: *Sites, a: Allocator) void {
        var rows = self.rows.valueIterator();
        while (rows.next()) |row| row.members.deinit(a);
        self.rows.deinit(a);
        self.* = .{};
    }

    pub fn set(self: *Sites, a: Allocator, world: Cell, candidate: SiteCandidate) !void {
        const range = candidate.range(world);
        const shift = siteTier(world, range);
        const boxes = spatial.BucketRange.initAtShift(world, range.center, range.search_radius, shift);
        var i: usize = 0;
        errdefer while (i != 0) {
            i -= 1;
            self.removeRegion(a, candidate.site, .{ .cell = boxes.at(i), .shift = shift, .material = candidate.material });
        };
        while (i < boxes.len()) : (i += 1) {
            const key: RegionKey = .{ .cell = boxes.at(i), .shift = shift, .material = candidate.material };
            const entry = try self.rows.getOrPut(a, key);
            const row = entry.value_ptr;
            if (!entry.found_existing) row.* = .{};
            errdefer if (!entry.found_existing) {
                row.members.deinit(a);
                _ = self.rows.remove(key);
            };
            try row.members.putNoClobber(a, candidate.site, candidate);
            self.revision += 1;
            row.revision = self.revision;
            self.counts[shift - spatial.bucket_shift] += 1;
            self.tiers.set(shift - spatial.bucket_shift);
        }
    }

    pub fn remove(self: *Sites, a: Allocator, world: Cell, candidate: SiteCandidate) void {
        const range = candidate.range(world);
        const shift = siteTier(world, range);
        const boxes = spatial.BucketRange.initAtShift(world, range.center, range.search_radius, shift);
        for (0..boxes.len()) |i| self.removeRegion(a, candidate.site, .{
            .cell = boxes.at(i),
            .shift = shift,
            .material = candidate.material,
        });
    }

    fn removeRegion(self: *Sites, a: Allocator, identity: Identity, key: RegionKey) void {
        const row = self.rows.getPtr(key) orelse return;
        if (!row.members.swapRemove(identity)) return;
        self.revision += 1;
        row.revision = self.revision;
        const tier = key.shift - spatial.bucket_shift;
        self.counts[tier] -= 1;
        if (self.counts[tier] == 0) self.tiers.unset(tier);
        if (row.members.count() == 0) {
            row.members.deinit(a);
            _ = self.rows.remove(key);
        }
    }

    pub const Scan = struct {
        origin: Bench,
        materials: [production.buffer_capacity]BlockType = undefined,
        count: usize,
        material: usize = 0,
        tier: usize = 0,
        member: usize = 0,
        revision: u64,
        present: [production.buffer_capacity]std.StaticBitSet(tier_count) = @splat(.empty),

        fn key(self: *const Scan, tier: usize, material: usize) RegionKey {
            const shift: u5 = @intCast(tier + spatial.bucket_shift);
            return .{
                .cell = spatial.spatialBucketAtShift(self.origin.geometry.middle, shift),
                .shift = shift,
                .material = self.materials[material],
            };
        }
    };

    pub const Step = union(enum) { pending, done, invalidated, candidate: SiteCandidate };

    fn revisionAt(self: *const Sites, key: RegionKey) u64 {
        return if (self.rows.getPtr(key)) |row| row.revision else 0;
    }

    pub fn query(self: *const Sites, source: Bench, materials: []const BlockType) Scan {
        var result: Scan = .{ .origin = source, .count = materials.len, .revision = self.revision };
        @memcpy(result.materials[0..materials.len], materials);
        var tiers = self.tiers.iterator(.{});
        while (tiers.next()) |tier| for (0..result.count) |material| {
            if (self.rows.contains(result.key(tier, material))) result.present[material].set(tier);
        };
        return result;
    }

    pub fn current(self: *const Sites, search: *Scan) bool {
        if (search.revision == self.revision) return true;
        for (0..tier_count) |tier| for (0..search.count) |material| {
            const revision = self.revisionAt(search.key(tier, material));
            if (revision > search.revision or (revision == 0 and search.present[material].isSet(tier))) return false;
        };
        search.revision = self.revision;
        return true;
    }

    pub fn hasCandidates(self: *const Sites, source: Bench, materials: []const BlockType) bool {
        var tiers = self.tiers.iterator(.{});
        while (tiers.next()) |tier| {
            const shift: u5 = @intCast(tier + spatial.bucket_shift);
            const cell = spatial.spatialBucketAtShift(source.geometry.middle, shift);
            for (materials) |material| if (self.rows.contains(.{ .cell = cell, .shift = shift, .material = material })) return true;
        }
        return false;
    }

    pub fn step(self: *const Sites, world: Cell, search: *Scan) Step {
        if (!self.current(search)) return .invalidated;
        if (search.material == search.count or self.tiers.count() == 0) return .done;
        if (search.tier == tier_count) {
            search.material += 1;
            search.tier = 0;
            return .pending;
        }
        if (!self.tiers.isSet(search.tier)) {
            const Mask = @TypeOf(self.tiers.mask);
            const remaining = self.tiers.mask & (@as(Mask, std.math.maxInt(Mask)) << @as(u5, @intCast(search.tier)));
            search.tier = if (remaining == 0) tier_count else @ctz(remaining);
            return .pending;
        }
        if (self.rows.getPtr(search.key(search.tier, search.material))) |row| if (search.member < row.members.count()) {
            const candidate = row.members.values()[search.member];
            search.member += 1;
            if (search.origin.identity.world_session != candidate.site.world_session or
                !candidate.range(world).contains(spatial.cellCenter(search.origin.geometry.middle))) return .pending;
            return .{ .candidate = candidate };
        };
        search.member = 0;
        search.tier += 1;
        return .pending;
    }
};

/// Search occupied output regions from coarse to fine. Empty space costs one
/// root or child check even when an elongated blueprint spans many buckets.
pub const SiteProducers = struct {
    site: SiteCandidate,
    reach: direct.SiteRange,
    area: spatial.BucketRange,
    root_shift: u5,
    root: usize = 0,
    path: [tier_count]Frame = undefined,
    depth: usize = 0,
    present: std.StaticBitSet(4 * 4 * 4) = .empty,
    revision: u64,

    const Frame = struct { region: RegionKey, cursor: usize = 0 };

    pub fn hasCandidates(index: *const Index, site: SiteCandidate) bool {
        const range = site.range(index.world);
        const shift = siteTier(index.world, range);
        const area = spatial.BucketRange.initAtShift(index.world, range.center, range.search_radius, shift);
        for (0..area.len()) |i| {
            if (index.output_regions.contains(.{ .cell = area.at(i), .shift = shift, .material = site.material })) return true;
        }
        return false;
    }

    pub fn init(index: *const Index, site: SiteCandidate) SiteProducers {
        const range = site.range(index.world);
        const shift = siteTier(index.world, range);
        var result: SiteProducers = .{
            .site = site,
            .reach = range,
            .root_shift = shift,
            .area = .initAtShift(index.world, range.center, range.search_radius, shift),
            .revision = index.revision,
        };
        std.debug.assert(result.area.len() <= result.present.capacity());
        for (0..result.area.len()) |i| if (index.output_regions.contains(result.keyAt(i))) {
            result.present.set(i);
        };
        return result;
    }

    fn keyAt(self: *const SiteProducers, i: usize) RegionKey {
        return .{ .cell = self.area.at(i), .shift = self.root_shift, .material = self.site.material };
    }

    pub fn current(self: *SiteProducers, index: *const Index) bool {
        if (self.revision == index.revision) return true;
        for (0..self.area.len()) |i| {
            const revision = index.outputRevision(self.keyAt(i));
            if (revision > self.revision or (revision == 0 and self.present.isSet(i))) return false;
        }
        self.revision = index.revision;
        return true;
    }

    pub fn step(self: *SiteProducers, index: *const Index) Lookup {
        if (!self.current(index)) return .invalidated;
        if (self.depth == 0) {
            if (self.root == self.area.len()) return .done;
            self.push(index, self.keyAt(self.root));
            self.root += 1;
            return .pending;
        }
        const frame = &self.path[self.depth - 1];
        const region = frame.region;
        if (region.shift == spatial.bucket_shift) {
            const row = index.buckets.getPtr(.{ .side = .output, .cell = region.cell, .material = region.material }).?;
            if (frame.cursor < row.benches.count()) {
                const i = frame.cursor;
                frame.cursor += 1;
                const bench: Bench = .{ .identity = row.benches.keys()[i], .geometry = row.benches.values()[i] };
                if (bench.identity.world_session != self.site.site.world_session or !self.reach.contains(spatial.cellCenter(bench.geometry.middle))) return .pending;
                return .{ .candidate = .{ .bench = bench, .material = self.site.material } };
            }
        } else if (frame.cursor < 8) {
            const octant = frame.cursor;
            frame.cursor += 1;
            var child = region;
            child.shift -= 1;
            for (&child.cell, 0..) |*axis, i| axis.* = axis.* * 2 + @as(u32, @intFromBool(octant & (@as(usize, 1) << @intCast(i)) != 0));
            self.push(index, child);
            return .pending;
        }
        self.depth -= 1;
        return .pending;
    }

    fn push(self: *SiteProducers, index: *const Index, region: RegionKey) void {
        if (!index.output_regions.contains(region)) return;
        if (self.depth != 0) {
            const area = spatial.BucketRange.initAtShift(index.world, self.reach.center, self.reach.search_radius, region.shift);
            if (area.position(region.cell) == null) return;
        }
        self.path[self.depth] = .{ .region = region };
        self.depth += 1;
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

pub const RouteOffer = struct { offer: Offer, food_cost: u64 };

/// Build the same proposal whether discovery starts at the sender or receiver.
pub fn benchOffer(world: Cell, source: Bench, consumer: Bench, material: BlockType) direct.Error!RouteOffer {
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

test "direct discovery visits occupied output regions in whole-site reach across the seam" {
    const a = std.testing.allocator;
    const world: Cell = .{ 1_048_576, 1_048_576, 1024 };
    var index = Index.init(world);
    defer index.deinit(a);
    var sites: Sites = .{};
    defer sites.deinit(a);
    const demand: SiteCandidate = .{
        .site = .{ .world_session = 1, .kind = .construction, .id = 1, .lifetime = 1 },
        .cell_index = 2048,
        .cell = .{ 1548, 1020, 20 },
        .bounds = .{ .min = .{ world[0] - 500, 1020, 20 }, .size = .{ 2049, 1, 1 } },
        .material = .planks,
    };
    const producer = testBench(2, .{ world[0] - 535, 1020, 20 });
    const outside = testBench(3, .{ world[0] - 560, 1020, 20 });
    try index.set(a, .output, .planks, producer);
    try index.set(a, .output, .planks, outside);
    try sites.set(a, world, demand);

    var forward = sites.query(producer, &.{.planks});
    var found: usize = 0;
    for (0..16) |_| switch (sites.step(world, &forward)) {
        .pending => {},
        .candidate => |candidate| {
            try std.testing.expectEqual(demand, candidate);
            found += 1;
        },
        .done => break,
        .invalidated => return error.UnexpectedInvalidation,
    } else return error.SearchDidNotFinish;
    try std.testing.expectEqual(1, found);

    var reverse = SiteProducers.init(&index, demand);
    try std.testing.expectEqual(.pending, reverse.step(&index));
    try index.set(a, .output, .planks, testBench(4, .{ 500_000, 500_000, 20 }));
    found = 0;
    for (0..180) |_| switch (reverse.step(&index)) {
        .pending => {},
        .candidate => |candidate| {
            try std.testing.expectEqual(producer.identity, candidate.bench.identity);
            found += 1;
        },
        .done => break,
        .invalidated => return error.UnexpectedInvalidation,
    } else return error.SearchDidNotFinish;
    try std.testing.expectEqual(1, found);
    try std.testing.expect((try siteOffer(world, producer, demand)).offer.travel_ms > 1_000_000);

    index.touch(.output, .planks, producer);
    try std.testing.expectEqual(.invalidated, reverse.step(&index));
    sites.remove(a, world, demand);
    try std.testing.expectEqual(.invalidated, sites.step(world, &forward));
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
