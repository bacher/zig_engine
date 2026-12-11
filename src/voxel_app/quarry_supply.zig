//! Disposable whole-quarry supply geometry and current destination selection.
//! The executor owns these caches alongside authoritative zones/warehouses.
//! Selection reserves nothing; the future job must recheck and commit its start.
const std = @import("std");
const zones = @import("extraction_zone_state.zig");
const warehouses = @import("warehouse_state.zig");
const outcome = @import("quarry_outcome.zig");
const layout = warehouses.layout;
pub const Cell = layout.Cell;
pub const Identity = warehouses.Identity;
pub const Error = error{ WorldMismatch, MissingQuarry, InvalidSource } || std.mem.Allocator.Error;

const geometry = @import("supply_geometry.zig");
const Center = geometry.Center;
const Range = geometry.Range;
const cellCenter = geometry.cellCenter;
const warehouseCenter = geometry.warehouseCenter;
const distanceSquared = geometry.distanceSquared;
pub const inSupplyRange = geometry.inSupplyRange;
pub const Haul = geometry.Haul;
pub const haul = geometry.haul;
pub const Endpoint = geometry.Endpoint;
pub const bestEndpoint = geometry.bestEndpoint;

pub const Selection = struct {
    destination: Identity,
    material: warehouses.BlockType,
    endpoint: Cell,
    haul: Haul,
    /// Quarter square metres from the actual source cell to the warehouse center.
    distance_squared: u128,
};

const Candidate = struct { identity: Identity, center: Center };

/// One shared arbitration pass borrows a warm candidate list. Notifications
/// fold newly better destinations into its current winner in constant time;
/// unrelated stock changes never rewind the passed prefix. No per-cell or
/// per-candidate admission state is retained.
pub const KnownQuery = struct {
    quarry: zones.Id,
    cell: Cell,
    source_material: warehouses.BlockType,
    material: warehouses.BlockType,
    storage: *const warehouses.State,
    world_size: Cell,
    bounds: zones.Bounds,
    geometry_revision: u64,
    cursor: usize = 0,
    scan_until: usize,
    visited_until: usize = 0,
    recheck_until: usize = 0,
    best: ?warehouses.Record = null,
    best_distance: u128 = 0,

    fn eligible(self: *const KnownQuery, record: warehouses.Record) bool {
        return record.enabled and record.material == self.material and record.demand() != 0 and record.canAdd(1);
    }

    fn consider(self: *KnownQuery, record: warehouses.Record, center: Center) void {
        if (!self.eligible(record)) return;
        const distance = distanceSquared(self.world_size[0], cellCenter(self.cell), center);
        if (self.best == null or distance < self.best_distance or (distance == self.best_distance and identityLess(record.identity, self.best.?.identity))) {
            self.best = record;
            self.best_distance = distance;
        }
    }

    /// The owner forwards ordinary warehouse notifications only to its active
    /// shared query. An old loser gaining demand can now win even after its
    /// stored candidate was visited. Losing the current winner requires a new
    /// pass over its old prefix after the current pass finishes. Deferring that
    /// revisit lets an undiscovered stable winner make progress even when a
    /// provisional early winner repeatedly gains and loses demand.
    pub fn warehouseChanged(self: *KnownQuery, record: warehouses.Record) void {
        const relevant = inSupplyRange(self.world_size, self.bounds, record.geometry);
        if (self.best) |best| if (best.identity.eql(record.identity)) {
            if (!relevant or !self.eligible(record)) {
                self.best = null;
                self.recheck_until = @max(self.recheck_until, self.visited_until);
                return;
            }
            self.best = record;
            return;
        };
        if (relevant) self.consider(record, warehouseCenter(self.world_size[0], record.geometry));
    }
};

pub const KnownStep = union(enum) { pending, selected: ?Selection, invalidated };

pub const Cache = struct {
    pub const Discovery = struct {
        chunk_probes: usize = 0,
        references_scanned: usize = 0,
        /// Conservative retained-bucket cost of the table traversal, with holes.
        record_buckets_scanned: usize = 0,
        /// Live warehouse records examined by the table traversal.
        records_scanned: usize = 0,
    };
    /// One exact nearest lookup is indivisible. Its caller can debit these
    /// visits after selection, then yield before starting another large scan.
    pub const LookupWork = struct {
        discovery: Discovery = .{},
        candidates_scanned: usize = 0,

        pub fn examinations(self: LookupWork) usize {
            return self.discovery.chunk_probes +| self.discovery.references_scanned +|
                self.discovery.record_buckets_scanned +| self.discovery.records_scanned +| self.candidates_scanned;
        }
    };
    candidates: std.ArrayList(Candidate) = .empty,
    bounds: ?zones.Bounds = null,
    warehouse_owner: ?*const warehouses.State = null,
    world_session: u64 = 0,
    world_size: Cell = .{ 0, 0, 0 },
    geometry_revision: u64 = 0,
    /// Last cold refresh work, retained unchanged on ordinary source/stock reads.
    discovery: Discovery = .{},
    /// Current call only: a warm lookup has no cold discovery debit.
    last_lookup_work: LookupWork = .{},

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        self.candidates.deinit(allocator);
        self.* = .{};
    }

    pub fn candidateCount(self: *const Cache) usize {
        return self.candidates.items.len;
    }

    /// Offer arbitration considers only already discovered geometry. It must
    /// never hold a ready supplier while a hypothetical quarry refreshes.
    pub fn isWarm(self: *const Cache, source_state: *const zones.State, destination_state: *const warehouses.State, quarry_id: zones.Id) bool {
        if (!std.meta.eql(source_state.world_size, destination_state.world_size)) return false;
        const quarry = source_state.get(quarry_id) orelse return false;
        return self.warehouse_owner == destination_state and self.world_session == destination_state.world_session and
            std.meta.eql(self.world_size, destination_state.world_size) and self.geometry_revision == destination_state.geometry_revision and
            self.bounds != null and std.meta.eql(self.bounds.?, quarry.bounds);
    }

    fn refresh(self: *Cache, allocator: std.mem.Allocator, state: *const warehouses.State, bounds: zones.Bounds) std.mem.Allocator.Error!void {
        if (self.warehouse_owner == state and self.world_session == state.world_session and
            std.meta.eql(self.world_size, state.world_size) and self.geometry_revision == state.geometry_revision and
            self.bounds != null and std.meta.eql(self.bounds.?, bounds)) return;

        var replacement: std.ArrayList(Candidate) = .empty;
        errdefer replacement.deinit(allocator);
        const range = Range.init(state.world_size[0], bounds);
        var chunks = range.chunks(state.world_size);
        var discovery: Discovery = .{};
        defer self.last_lookup_work.discovery = discovery;
        const probes = @as(u128, chunks.counts[0]) * chunks.counts[1] * chunks.counts[2];
        // Zero live registrations need neither empty chunks nor retained buckets.
        if (state.records.count() != 0) {
            // A thin large quarry can cover millions of empty chunks. Compare
            // chunk probes with retained table capacity as a cold-cost heuristic;
            // removals do not shrink the hash-map iterator's bucket traversal.
            if (probes > state.records.capacity()) {
                discovery.record_buckets_scanned = state.records.capacity();
                var records = state.records.valueIterator();
                while (records.next()) |record| {
                    discovery.records_scanned += 1;
                    const center = warehouseCenter(state.world_size[0], record.geometry);
                    if (range.contains(center)) try replacement.append(allocator, .{ .identity = record.identity, .center = center });
                }
            } else {
                while (chunks.next()) |coords| {
                    discovery.chunk_probes += 1;
                    for (state.claims.chunkReferences(coords)) |reference| {
                        discovery.references_scanned += 1;
                        const center = warehouseCenter(state.world_size[0], reference.geometry);
                        const center_cell: Cell = .{ @intCast(@divFloor(center[0], 2)), @intCast(@divFloor(center[1], 2)), @intCast(@divFloor(center[2], 2)) };
                        if (!std.meta.eql(coords, warehouses.claims_module.cellChunk(center_cell)) or !range.contains(center)) continue;
                        // Index references carry identity/geometry, never current stock.
                        const record = state.get(reference.identity) orelse continue;
                        if (!std.meta.eql(record.geometry, reference.geometry)) continue;
                        try replacement.append(allocator, .{ .identity = record.identity, .center = center });
                    }
                }
            }
        }
        self.candidates.deinit(allocator);
        self.* = .{
            .candidates = replacement,
            .bounds = bounds,
            .warehouse_owner = state,
            .world_session = state.world_session,
            .world_size = state.world_size,
            .geometry_revision = state.geometry_revision,
            .discovery = discovery,
        };
    }

    /// One cache per quarry/owning world lifetime. Uses registered original
    /// bounds and the physical source's current mining yield. Empty sources wait.
    /// Stock/lifecycle/configuration changes neither allocate nor sort/rebuild.
    /// The caller owns layer/slot checks and the eventual atomic reservation.
    pub fn select(self: *Cache, allocator: std.mem.Allocator, source_state: *const zones.State, destination_state: *const warehouses.State, quarry_id: zones.Id, source_cell: Cell) Error!?Selection {
        self.last_lookup_work = .{};
        if (!std.meta.eql(source_state.world_size, destination_state.world_size)) return error.WorldMismatch;
        const quarry = source_state.get(quarry_id) orelse return error.MissingQuarry;
        if (!quarry.bounds.contains(source_state.world_size[0], source_cell)) return error.InvalidSource;
        if (!quarry.enabled) return null;
        const source = source_state.cellAt(source_cell) orelse return null;
        const yielded = outcome.forSource(source.material) orelse return null;
        try self.refresh(allocator, destination_state, quarry.bounds);
        return self.selectCurrent(destination_state, source_cell, yielded.material);
    }

    /// Identical destination/endpoint choice to select, but never refreshes or
    /// allocates. A cold cache is an unknown offer, so callers check isWarm.
    pub fn selectKnown(self: *Cache, source_state: *const zones.State, destination_state: *const warehouses.State, quarry_id: zones.Id, source_cell: Cell) ?Selection {
        self.last_lookup_work = .{};
        if (!self.isWarm(source_state, destination_state, quarry_id)) return null;
        const quarry = source_state.get(quarry_id).?;
        if (!quarry.enabled or !quarry.bounds.contains(source_state.world_size[0], source_cell)) return null;
        const source = source_state.cellAt(source_cell) orelse return null;
        const yielded = outcome.forSource(source.material) orelse return null;
        return self.selectCurrent(destination_state, source_cell, yielded.material);
    }

    /// Starting a warm offer does no candidate work. Cold geometry/source is
    /// unknown and cannot become a reason to hold another ready supplier.
    pub fn knownQuery(self: *const Cache, source_state: *const zones.State, destination_state: *const warehouses.State, quarry_id: zones.Id, source_cell: Cell) ?KnownQuery {
        if (!self.isWarm(source_state, destination_state, quarry_id)) return null;
        const quarry = source_state.get(quarry_id).?;
        if (!quarry.enabled or !quarry.bounds.contains(source_state.world_size[0], source_cell)) return null;
        const source = source_state.cellAt(source_cell) orelse return null;
        const yielded = outcome.forSource(source.material) orelse return null;
        return .{
            .quarry = quarry_id,
            .cell = source_cell,
            .source_material = source.material,
            .material = yielded.material,
            .storage = destination_state,
            .world_size = destination_state.world_size,
            .bounds = quarry.bounds,
            .geometry_revision = destination_state.geometry_revision,
            .scan_until = self.candidates.items.len,
        };
    }

    /// Exactly one stored candidate per pending step; the final endpoint choice
    /// visits only the chosen warehouse's bounded halo. Stock notifications
    /// preserve ranking across yields without a world revision fence or scan.
    pub fn selectKnownStep(self: *Cache, source_state: *const zones.State, destination_state: *const warehouses.State, query: *KnownQuery) KnownStep {
        self.last_lookup_work = .{};
        if (query.storage != destination_state or query.geometry_revision != destination_state.geometry_revision or
            !self.isWarm(source_state, destination_state, query.quarry)) return .invalidated;
        const quarry = source_state.get(query.quarry).?;
        const source = source_state.cellAt(query.cell) orelse return .invalidated;
        if (!quarry.enabled or source.material != query.source_material or !std.meta.eql(quarry.bounds, query.bounds)) return .invalidated;
        // Ordinary owners notify mutations. This final O(1) guard also fences a
        // removed or newly ineligible winner in direct authority fixtures.
        if (query.best) |best| {
            const current = destination_state.get(best.identity);
            if (current == null or !query.eligible(current.?)) {
                query.best = null;
                query.recheck_until = @max(query.recheck_until, query.visited_until);
            }
        }
        if (query.cursor < query.scan_until) {
            const candidate = self.candidates.items[query.cursor];
            query.cursor += 1;
            query.visited_until = @max(query.visited_until, query.cursor);
            self.last_lookup_work.candidates_scanned = 1;
            if (destination_state.get(candidate.identity)) |record| query.consider(record, candidate.center);
            return .pending;
        }
        if (query.recheck_until != 0) {
            query.scan_until = query.recheck_until;
            query.recheck_until = 0;
            query.cursor = 0;
            return .pending;
        }
        const record = query.best orelse return .{ .selected = null };
        const endpoint = bestEndpoint(destination_state.world_size, query.cell, record.geometry) catch unreachable;
        return .{ .selected = .{ .destination = record.identity, .material = query.material, .endpoint = endpoint.cell, .haul = endpoint.haul, .distance_squared = query.best_distance } };
    }

    fn selectCurrent(self: *Cache, destination_state: *const warehouses.State, source_cell: Cell, material: warehouses.BlockType) ?Selection {
        const from = cellCenter(source_cell);
        var best: ?warehouses.Record = null;
        var best_distance: u128 = 0;
        self.last_lookup_work.candidates_scanned = self.candidates.items.len;
        for (self.candidates.items) |candidate| {
            const record = destination_state.get(candidate.identity) orelse continue;
            if (!record.enabled or record.material != material or record.demand() == 0 or !record.canAdd(1)) continue;
            const distance = distanceSquared(destination_state.world_size[0], from, candidate.center);
            if (best == null or distance < best_distance or (distance == best_distance and identityLess(candidate.identity, best.?.identity))) {
                best = record;
                best_distance = distance;
            }
        }
        const record = best orelse return null;
        const endpoint = bestEndpoint(destination_state.world_size, source_cell, record.geometry) catch unreachable;
        return .{ .destination = record.identity, .material = material, .endpoint = endpoint.cell, .haul = endpoint.haul, .distance_squared = best_distance };
    }

    /// Construction shares the exact whole-object candidate discovery, while
    /// current stock/lifecycle and actual target-cell distance select a source.
    /// Reverse notification links may still be building: they never define a
    /// partial candidate set for acceptance.
    pub fn selectConstructionSource(self: *Cache, allocator: std.mem.Allocator, state: *const warehouses.State, bounds: zones.Bounds, target: Cell, material: warehouses.BlockType) std.mem.Allocator.Error!?Identity {
        self.last_lookup_work = .{};
        try self.refresh(allocator, state, bounds);
        const from = cellCenter(target);
        var best: ?Identity = null;
        var best_distance: u128 = 0;
        self.last_lookup_work.candidates_scanned = self.candidates.items.len;
        for (self.candidates.items) |candidate| {
            const record = state.get(candidate.identity) orelse continue;
            if (!record.enabled or record.stock == 0 or record.material != material) continue;
            const distance = distanceSquared(state.world_size[0], from, candidate.center);
            if (best == null or distance < best_distance or (distance == best_distance and identityLess(record.identity, best.?))) {
                best = record.identity;
                best_distance = distance;
            }
        }
        return best;
    }
};

fn identityLess(a: Identity, b: Identity) bool {
    // All candidates belong to the same session and warehouse kind.
    return a.id < b.id or (a.id == b.id and a.lifetime < b.lifetime);
}

test "construction supply shares whole wrapped bounds but ranks stocked enabled sources at each actual target" {
    const a = std.testing.allocator;
    var f = Fixture.init(.{ 1024, 512, 128 });
    defer f.deinit();
    const bounds: zones.Bounds = .{ .min = .{ 1020, 100, 20 }, .size = .{ 200, 1, 1 } };
    const left = try f.warehouse(.{ 940, 100, 20 }, .{ 1, 1 }, .planks);
    const right = try f.warehouse(.{ 274, 100, 20 }, .{ 1, 1 }, .planks);
    _ = try f.warehouse(.{ 500, 100, 20 }, .{ 1, 1 }, .planks);
    try f.destination.getPtr(left.identity).?.put(.planks, 4);
    try f.destination.getPtr(right.identity).?.put(.planks, 4);
    _ = try f.destination.getPtr(left.identity).?.setActive(0);
    const selected = (try f.cache.selectConstructionSource(a, &f.destination, bounds, bounds.min, .planks)).?;
    try std.testing.expect(selected.eql(left.identity));
    try std.testing.expect((try f.cache.selectConstructionSource(a, &f.destination, bounds, .{ 195, 100, 20 }, .planks)).?.eql(right.identity));
    try std.testing.expectEqual(@as(usize, 2), f.cache.candidateCount());
    const discovery = f.cache.discovery;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    _ = try f.destination.getPtr(left.identity).?.setEnabled(false);
    try std.testing.expect((try f.cache.selectConstructionSource(failing.allocator(), &f.destination, bounds, bounds.min, .planks)).?.eql(right.identity));
    _ = try f.destination.getPtr(right.identity).?.take(4);
    try std.testing.expectEqual(null, try f.cache.selectConstructionSource(failing.allocator(), &f.destination, bounds, bounds.min, .planks));
    try std.testing.expectEqual(discovery, f.cache.discovery);
}

test "construction supply breaks equal wrapped center distances by stable warehouse identity" {
    const a = std.testing.allocator;
    var f = Fixture.init(.{ 1024, 512, 128 });
    defer f.deinit();
    const bounds: zones.Bounds = .{ .min = .{ 1020, 100, 20 }, .size = .{ 1, 1, 1 } };
    const first = try f.warehouse(.{ 1010, 100, 20 }, .{ 1, 1 }, .planks);
    const second = try f.warehouse(.{ 6, 100, 20 }, .{ 1, 1 }, .planks);
    try f.destination.getPtr(first.identity).?.put(.planks, 4);
    try f.destination.getPtr(second.identity).?.put(.planks, 4);
    try std.testing.expect((try f.cache.selectConstructionSource(a, &f.destination, bounds, bounds.min, .planks)).?.eql(first.identity));
    _ = try f.destination.getPtr(first.identity).?.setEnabled(false);
    try std.testing.expect((try f.cache.selectConstructionSource(a, &f.destination, bounds, bounds.min, .planks)).?.eql(second.identity));
}

test "construction supply charges cold discovery once and every retained candidate on warm filtered lookups" {
    const a = std.testing.allocator;
    var f = Fixture.init(.{ 1024, 512, 128 });
    defer f.deinit();
    const bounds: zones.Bounds = .{ .min = .{ 300, 100, 20 }, .size = .{ 1, 1, 1 } };
    const near = try f.warehouse(.{ 310, 100, 20 }, .{ 1, 1 }, .planks);
    const far = try f.warehouse(.{ 340, 100, 20 }, .{ 1, 1 }, .planks);
    try f.destination.getPtr(near.identity).?.put(.planks, 1);
    try f.destination.getPtr(far.identity).?.put(.planks, 1);
    try std.testing.expect((try f.cache.selectConstructionSource(a, &f.destination, bounds, bounds.min, .planks)).?.eql(near.identity));
    const discovery = f.cache.discovery;
    try std.testing.expectEqual(discovery, f.cache.last_lookup_work.discovery);
    try std.testing.expectEqual(@as(usize, 2), f.cache.last_lookup_work.candidates_scanned);
    try std.testing.expectEqual(@as(usize, f.destination.records.capacity() + 4), f.cache.last_lookup_work.examinations());
    _ = try f.destination.getPtr(near.identity).?.setEnabled(false);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expect((try f.cache.selectConstructionSource(failing.allocator(), &f.destination, bounds, bounds.min, .planks)).?.eql(far.identity));
    try std.testing.expectEqual(Cache.LookupWork{ .candidates_scanned = 2 }, f.cache.last_lookup_work);
    try std.testing.expectEqual(discovery, f.cache.discovery);
    _ = try f.destination.getPtr(far.identity).?.take(1);
    try std.testing.expectEqual(null, try f.cache.selectConstructionSource(failing.allocator(), &f.destination, bounds, bounds.min, .planks));
    try std.testing.expectEqual(@as(usize, 2), f.cache.last_lookup_work.examinations());
}

const Fixture = struct {
    source: zones.State,
    destination: warehouses.State,
    cache: Cache = .{},

    fn init(size: Cell) Fixture {
        return .{ .source = zones.State.init(size), .destination = warehouses.State.init(73, size) };
    }

    fn deinit(self: *Fixture) void {
        self.cache.deinit(std.testing.allocator);
        self.destination.deinit(std.testing.allocator);
        self.source.deinit(std.testing.allocator);
    }

    fn warehouse(self: *Fixture, minimum: Cell, size: [2]u8, material: warehouses.BlockType) !warehouses.Record {
        return self.destination.register(std.testing.allocator, try layout.Geometry.fromMinimum(self.destination.world_size, minimum, size), material);
    }

    fn quarry(self: *Fixture, bounds: zones.Bounds, source: []const zones.SourceCell) !zones.Record {
        return self.source.register(std.testing.allocator, bounds, .{}, source);
    }

    fn select(self: *Fixture, quarry_id: zones.Id, source: Cell) !?Selection {
        return self.cache.select(std.testing.allocator, &self.source, &self.destination, quarry_id, source);
    }
};

test "quarry supply centers use full physical boxes and exact inclusive 100 metre reach" {
    const size: Cell = .{ 1024, 256, 128 };
    const seam = try layout.Geometry.fromMinimum(size, .{ 1023, 20, 10 }, .{ 4, 2 });
    try seam.validate(size);
    try std.testing.expectEqualDeep(@as(Center, .{ 2, 42, 26 }), warehouseCenter(size[0], seam));
    try std.testing.expectEqualDeep(@as(Center, .{ 2047, 41, 21 }), cellCenter(.{ 1023, 20, 10 }));

    // 2x3x6 has a seven-metre diagonal: radius 3.5, center (201,51.5,23).
    const range = Range.init(size[0], .{ .min = .{ 200, 50, 20 }, .size = .{ 2, 3, 6 } });
    const boundary = try layout.Geometry.fromMinimum(size, .{ 304, 51, 20 }, .{ 1, 1 });
    const outside = try layout.Geometry.fromMinimum(size, .{ 304, 51, 20 }, .{ 2, 1 });
    try std.testing.expect(range.contains(warehouseCenter(size[0], boundary)));
    try std.testing.expect(!range.contains(warehouseCenter(size[0], outside))); // 0.5 m outside.
    try std.testing.expect(inSupplyRange(size, .{ .min = .{ 200, 50, 20 }, .size = .{ 2, 3, 6 } }, boundary));
    try std.testing.expect(!inSupplyRange(size, .{ .min = .{ 200, 50, 20 }, .size = .{ 2, 3, 6 } }, outside));
    try std.testing.expect(range.contains(range.center));

    // A floating-point tolerance must not admit a tiny excess at large scales.
    const large = Range.init(std.math.maxInt(u32), .{ .min = .{ 0, 0, 0 }, .size = .{ 2_000_000_000, 1, 1 } });
    var beyond = large.center;
    beyond[1] += 2_000_000_201;
    try std.testing.expect(!large.contains(beyond));

    var f = Fixture.init(size);
    defer f.deinit();
    const source_cell: Cell = .{ 200, 50, 25 };
    const quarry = try f.quarry(.{ .min = .{ 200, 50, 20 }, .size = .{ 2, 3, 6 } }, &.{.{ .cell = source_cell, .value = .{ .material = .dirt } }});
    const included = try f.warehouse(.{ 304, 51, 20 }, .{ 1, 1 }, .dirt);
    // At 104 metres from the quarry center, the opposite warehouse is 0.5 m out.
    _ = try f.warehouse(.{ 96, 51, 20 }, .{ 2, 1 }, .dirt);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(included.identity));
    try std.testing.expectEqual(@as(usize, 1), f.cache.candidateCount());
}

test "quarry known offers never refresh and use the exact current destination and haul" {
    var f = Fixture.init(.{ 1024, 256, 128 });
    defer f.deinit();
    const source_cell: Cell = .{ 200, 50, 25 };
    const quarry = try f.quarry(.{ .min = source_cell, .size = .{ 1, 1, 1 } }, &.{.{ .cell = source_cell, .value = .{ .material = .stone } }});
    const near = try f.warehouse(.{ 210, 50, 20 }, .{ 1, 1 }, .crushed_stone);
    const far = try f.warehouse(.{ 230, 50, 20 }, .{ 1, 1 }, .crushed_stone);
    try std.testing.expect(!f.cache.isWarm(&f.source, &f.destination, quarry.id));
    try std.testing.expectEqual(null, f.cache.selectKnown(&f.source, &f.destination, quarry.id, source_cell));
    try std.testing.expectEqual(Cache.LookupWork{}, f.cache.last_lookup_work);
    try std.testing.expectEqual(@as(usize, 0), f.cache.candidateCount());

    const ordinary = (try f.select(quarry.id, source_cell)).?;
    try std.testing.expect(f.cache.isWarm(&f.source, &f.destination, quarry.id));
    try std.testing.expectEqualDeep(ordinary, f.cache.selectKnown(&f.source, &f.destination, quarry.id, source_cell).?);
    try std.testing.expect(ordinary.destination.eql(near.identity));
    try std.testing.expectEqual(Cache.LookupWork{ .candidates_scanned = 2 }, f.cache.last_lookup_work);
    const discovery = f.cache.discovery;
    try f.destination.getPtr(near.identity).?.put(.crushed_stone, 4);
    const current = f.cache.selectKnown(&f.source, &f.destination, quarry.id, source_cell).?;
    try std.testing.expect(current.destination.eql(far.identity));
    try std.testing.expectEqualDeep((try f.select(quarry.id, source_cell)).?, current);
    try std.testing.expectEqual(discovery, f.cache.discovery);
    // New geometry invalidates the offer until ordinary quarry work discovers
    // it; arbitration cannot select a stale nearest receiver or scan the world.
    _ = try f.warehouse(.{ 205, 50, 20 }, .{ 1, 1 }, .crushed_stone);
    try std.testing.expect(!f.cache.isWarm(&f.source, &f.destination, quarry.id));
    try std.testing.expectEqual(null, f.cache.selectKnown(&f.source, &f.destination, quarry.id, source_cell));
    try std.testing.expectEqual(Cache.LookupWork{}, f.cache.last_lookup_work);
    try std.testing.expectEqual(discovery, f.cache.discovery);
}

test "quarry resumable known lookup bounds real candidate work at one seventeen and 256 despite alternating demand" {
    var f = Fixture.init(.{ 1024, 1024, 128 });
    defer f.deinit();
    const cell: Cell = .{ 512, 512, 40 };
    const quarry = try f.quarry(.{ .min = cell, .size = .{ 1, 1, 1 } }, &.{.{ .cell = cell, .value = .{ .material = .stone } }});
    var changing: ?Identity = null;
    for (0..32) |y| for (0..32) |x| {
        const record = try f.warehouse(.{ 450 + @as(u32, @intCast(x)) * 4, 450 + @as(u32, @intCast(y)) * 4, 20 }, .{ 1, 1 }, .crushed_stone);
        if (changing == null) changing = record.identity;
    };
    const expected = (try f.select(quarry.id, cell)).?;
    try std.testing.expectEqual(@as(usize, 1024), f.cache.candidateCount());
    try std.testing.expect(!expected.destination.eql(changing.?));
    // A provisional early winner must not repeatedly rewind discovery of a
    // stable nearer destination when only that early warehouse changes demand.
    for (f.cache.candidates.items, 0..) |candidate, index| if (candidate.identity.eql(changing.?)) {
        std.mem.swap(Candidate, &f.cache.candidates.items[0], &f.cache.candidates.items[index]);
        break;
    };
    var maximum: usize = 0;
    for ([_]usize{ 1, 17, 256 }) |budget| {
        const churn = f.destination.getPtr(changing.?).?;
        if (churn.stock != 0) _ = try churn.take(churn.stock);
        var query = f.cache.knownQuery(&f.source, &f.destination, quarry.id, cell).?;
        var selected: ?Selection = null;
        var work: usize = 0;
        var turns: usize = 0;
        while (selected == null and turns < 4096) : (turns += 1) {
            var turn_work: usize = 0;
            for (0..budget) |_| {
                const step = f.cache.selectKnownStep(&f.source, &f.destination, &query);
                const charged = f.cache.last_lookup_work.examinations();
                try std.testing.expect(charged <= 1);
                turn_work += charged;
                switch (step) {
                    .pending => {},
                    .selected => |value| {
                        selected = value orelse return error.MissingKnownDestination;
                        break;
                    },
                    .invalidated => return error.UnrelatedDemandInvalidatedLookup,
                }
            }
            try std.testing.expect(turn_work <= budget);
            maximum = @max(maximum, turn_work);
            work += turn_work;
            if (churn.demand() != 0) try churn.put(.crushed_stone, churn.demand()) else _ = try churn.take(1);
            query.warehouseChanged(churn.*);
        }
        try std.testing.expect(selected != null);
        try std.testing.expectEqualDeep(expected, selected.?);
        try std.testing.expect(work >= 1024 and work <= 2048);
        try std.testing.expect(turns > 1);
    }
    try std.testing.expectEqual(@as(usize, 256), maximum);
    std.debug.print("\nquarry known lookup candidates=1024 turn_budgets=1,17,256 max_candidate_work={d} query_bytes={d} cache_bytes={d}\n", .{ maximum, @sizeOf(KnownQuery), @sizeOf(Cache) });
}

test "quarry resumable known lookup folds passed candidates and fences winner loss geometry deletion and changed sources" {
    var f = Fixture.init(.{ 1024, 256, 128 });
    defer f.deinit();
    const cell: Cell = .{ 200, 50, 25 };
    const quarry = try f.quarry(.{ .min = cell, .size = .{ 1, 1, 1 } }, &.{.{ .cell = cell, .value = .{ .material = .stone } }});
    const near = try f.warehouse(.{ 210, 50, 20 }, .{ 1, 1 }, .crushed_stone);
    const far = try f.warehouse(.{ 230, 50, 20 }, .{ 1, 1 }, .crushed_stone);
    const ordinary = (try f.select(quarry.id, cell)).?;
    var query = f.cache.knownQuery(&f.source, &f.destination, quarry.id, cell).?;
    for (0..f.cache.candidateCount()) |_| try std.testing.expectEqual(KnownStep.pending, f.cache.selectKnownStep(&f.source, &f.destination, &query));
    try f.destination.getPtr(near.identity).?.put(.crushed_stone, 4);
    query.warehouseChanged(f.destination.get(near.identity).?);
    var selected: ?Selection = null;
    for (0..16) |_| switch (f.cache.selectKnownStep(&f.source, &f.destination, &query)) {
        .pending => {},
        .selected => |value| {
            selected = value;
            break;
        },
        .invalidated => return error.UnexpectedInvalidation,
    };
    try std.testing.expect(selected.?.destination.eql(far.identity));
    // The closer warehouse was already passed. Its notification participates
    // immediately without restarting any candidate prefix.
    _ = try f.destination.getPtr(near.identity).?.take(1);
    query.warehouseChanged(f.destination.get(near.identity).?);
    try std.testing.expectEqualDeep(ordinary, f.cache.selectKnownStep(&f.source, &f.destination, &query).selected.?);

    var old_geometry = f.cache.knownQuery(&f.source, &f.destination, quarry.id, cell).?;
    _ = try f.warehouse(.{ 205, 50, 20 }, .{ 1, 1 }, .crushed_stone);
    try std.testing.expectEqual(KnownStep.invalidated, f.cache.selectKnownStep(&f.source, &f.destination, &old_geometry));
    try std.testing.expectEqual(Cache.LookupWork{}, f.cache.last_lookup_work);
    _ = try f.select(quarry.id, cell);
    var removed = f.cache.knownQuery(&f.source, &f.destination, quarry.id, cell).?;
    _ = try f.destination.getPtr(far.identity).?.setEnabled(false);
    _ = try f.destination.unregister(std.testing.allocator, far.identity);
    try std.testing.expectEqual(KnownStep.invalidated, f.cache.selectKnownStep(&f.source, &f.destination, &removed));
    _ = try f.select(quarry.id, cell);
    var changed_source = f.cache.knownQuery(&f.source, &f.destination, quarry.id, cell).?;
    try std.testing.expect(f.source.removeCell(cell));
    try std.testing.expectEqual(KnownStep.invalidated, f.cache.selectKnownStep(&f.source, &f.destination, &changed_source));
}

test "quarry supply crosses both seams and uses the authoritative mining yield" {
    var f = Fixture.init(.{ 512, 256, 128 });
    defer f.deinit();
    const quarry = try f.quarry(.{ .min = .{ 510, 30, 20 }, .size = .{ 4, 1, 1 } }, &.{
        .{ .cell = .{ 510, 30, 20 }, .value = .{ .material = .stone } },
        .{ .cell = .{ 1, 30, 20 }, .value = .{ .material = .grass } },
    });
    const stone = try f.warehouse(.{ 3, 30, 20 }, .{ 2, 1 }, .crushed_stone);
    const dirt = try f.warehouse(.{ 506, 30, 20 }, .{ 2, 1 }, .dirt);
    _ = try f.warehouse(.{ 250, 30, 20 }, .{ 1, 1 }, .crushed_stone);
    const selected = (try f.select(quarry.id, .{ 510, 30, 20 })).?;
    try std.testing.expect(selected.destination.eql(stone.identity));
    try std.testing.expectEqual(warehouses.BlockType.crushed_stone, selected.material);
    try std.testing.expectEqualDeep(@as(Cell, .{ 2, 30, 20 }), selected.endpoint);
    try std.testing.expectEqual(Haul{ .milliseconds = 2000, .food = 40 }, selected.haul);
    try std.testing.expect((try f.select(quarry.id, .{ 1, 30, 20 })).?.destination.eql(dirt.identity));
    try std.testing.expectEqual(@as(usize, 2), f.cache.candidateCount());
    try std.testing.expectError(error.InvalidSource, f.select(quarry.id, .{ 3, 30, 20 }));
    try std.testing.expectError(error.MissingQuarry, f.select(quarry.id + 1, .{ 510, 30, 20 }));
    try std.testing.expect(f.source.removeCell(.{ 510, 30, 20 }));
    try std.testing.expectEqual(null, try f.select(quarry.id, .{ 510, 30, 20 }));
}

test "quarry supply ranks from opposite blocks and retains an elongated original box after mining" {
    const a = std.testing.allocator;
    var f = Fixture.init(.{ 1024, 256, 128 });
    defer f.deinit();
    const left_cell: Cell = .{ 200, 100, 20 };
    const right_cell: Cell = .{ 399, 100, 20 };
    const quarry = try f.quarry(.{ .min = left_cell, .size = .{ 200, 1, 1 } }, &.{
        .{ .cell = left_cell, .value = .{ .material = .stone } },
        .{ .cell = right_cell, .value = .{ .material = .stone } },
    });
    const left = try f.warehouse(.{ 105, 100, 20 }, .{ 1, 1 }, .crushed_stone);
    const right = try f.warehouse(.{ 495, 100, 20 }, .{ 1, 1 }, .crushed_stone);
    try std.testing.expect((try f.select(quarry.id, left_cell)).?.destination.eql(left.identity));
    try std.testing.expect((try f.select(quarry.id, right_cell)).?.destination.eql(right.identity));
    try std.testing.expectEqual(@as(usize, 2), f.cache.candidateCount());
    const candidates = f.cache.candidates.items.ptr;
    const discovery = f.cache.discovery;
    try std.testing.expect(f.source.removeCell(left_cell));
    try f.destination.getPtr(right.identity).?.put(.crushed_stone, 4);
    try f.destination.touch();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const selected = (try f.cache.select(failing.allocator(), &f.source, &f.destination, quarry.id, right_cell)).?;
    try std.testing.expect(selected.destination.eql(left.identity));
    try std.testing.expect(selected.haul.milliseconds > 100 * 500);
    try std.testing.expectEqualDeep(quarry.bounds, f.source.get(quarry.id).?.bounds);
    try std.testing.expect(candidates == f.cache.candidates.items.ptr);
    try std.testing.expectEqual(discovery, f.cache.discovery);
}

test "quarry supply reads demand incoming material stop and active capacity without rebuilding geometry" {
    var f = Fixture.init(.{ 1024, 256, 128 });
    defer f.deinit();
    const source_cell: Cell = .{ 300, 100, 20 };
    const quarry = try f.quarry(.{ .min = source_cell, .size = .{ 1, 1, 1 } }, &.{.{ .cell = source_cell, .value = .{ .material = .grass } }});
    const near = try f.warehouse(.{ 302, 100, 20 }, .{ 1, 1 }, .dirt);
    const wrong = try f.warehouse(.{ 304, 100, 20 }, .{ 1, 1 }, .sand);
    const stopped = try f.warehouse(.{ 306, 100, 20 }, .{ 1, 1 }, .dirt);
    const inactive = try f.warehouse(.{ 308, 100, 20 }, .{ 1, 1 }, .dirt);
    const far = try f.warehouse(.{ 310, 100, 20 }, .{ 1, 1 }, .dirt);
    const sender = try f.warehouse(.{ 280, 100, 20 }, .{ 1, 1 }, .dirt);
    try f.destination.getPtr(sender.identity).?.put(.dirt, 4);
    _ = try f.destination.getPtr(stopped.identity).?.setEnabled(false);
    _ = try f.destination.getPtr(inactive.identity).?.setActive(0);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));
    const generation = f.destination.geometry_revision;
    const candidates = f.cache.candidates.items.ptr;
    try std.testing.expectEqual(@as(usize, 6), f.cache.candidateCount());

    // Target is four, admission capacity six: even spare buffer room is ineligible.
    try f.destination.getPtr(near.identity).?.put(.dirt, 4);
    try std.testing.expectEqual(@as(u16, 2), f.destination.get(near.identity).?.admissionRoom());
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(far.identity));
    try f.destination.getPtr(near.identity).?.put(.dirt, 2);
    _ = try f.destination.getPtr(far.identity).?.setEnabled(false);
    try std.testing.expectEqual(null, try f.select(quarry.id, source_cell));
    _ = try f.destination.getPtr(near.identity).?.take(3);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expect((try f.cache.select(failing.allocator(), &f.source, &f.destination, quarry.id, source_cell)).?.destination.eql(near.identity));
    // A real accepted incoming promise closes the last unit of demand immediately.
    _ = try f.destination.startDelivery(std.testing.allocator, 1, sender.identity, near.identity, .dirt, 1);
    _ = try f.destination.getPtr(sender.identity).?.setEnabled(false);
    try std.testing.expectEqual(null, try f.select(quarry.id, source_cell));
    _ = try f.destination.handover(1);
    _ = try f.destination.getPtr(near.identity).?.take(1);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));
    _ = try f.destination.getPtr(near.identity).?.setEnabled(false);
    try std.testing.expectEqual(null, try f.select(quarry.id, source_cell));
    _ = try f.destination.getPtr(near.identity).?.setEnabled(true);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));
    _ = try f.destination.getPtr(near.identity).?.setActive(0);
    try std.testing.expectEqual(null, try f.select(quarry.id, source_cell));
    _ = try f.destination.getPtr(near.identity).?.setActive(1);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));

    // Reconfiguration makes an originally wrong-material spatial candidate win.
    _ = try f.destination.getPtr(near.identity).?.setEnabled(false);
    _ = try f.destination.getPtr(wrong.identity).?.setEnabled(false);
    _ = try f.destination.getPtr(wrong.identity).?.changeMaterial(.dirt);
    _ = try f.destination.getPtr(wrong.identity).?.setEnabled(true);
    try std.testing.expect((try f.cache.select(failing.allocator(), &f.source, &f.destination, quarry.id, source_cell)).?.destination.eql(wrong.identity));
    try std.testing.expectEqual(generation, f.destination.geometry_revision);
    try std.testing.expect(candidates == f.cache.candidates.items.ptr);
    try f.destination.validate(std.testing.allocator);
}

test "quarry mode stop and enable reuse supply geometry without allocating" {
    var f = Fixture.init(.{ 512, 256, 128 });
    defer f.deinit();
    const cell: Cell = .{ 300, 100, 20 };
    const quarry = try f.quarry(.{ .min = cell, .size = .{ 1, 1, 1 } }, &.{.{ .cell = cell, .value = .{ .material = .stone } }});
    const destination = try f.warehouse(.{ 305, 100, 20 }, .{ 1, 1 }, .crushed_stone);
    try std.testing.expect((try f.select(quarry.id, cell)).?.destination.eql(destination.identity));
    const candidates = f.cache.candidates.items.ptr;
    const discovery = f.cache.discovery;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    _ = try f.source.setEnabled(quarry.id, false);
    try std.testing.expectEqual(null, try f.cache.select(failing.allocator(), &f.source, &f.destination, quarry.id, cell));
    _ = try f.source.setEnabled(quarry.id, true);
    try std.testing.expect((try f.cache.select(failing.allocator(), &f.source, &f.destination, quarry.id, cell)).?.destination.eql(destination.identity));
    try std.testing.expect(candidates == f.cache.candidates.items.ptr);
    try std.testing.expectEqualDeep(discovery, f.cache.discovery);
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "quarry supply refreshes removed and new identities and preserves a cache on allocation failure" {
    var f = Fixture.init(.{ 1024, 256, 128 });
    defer f.deinit();
    const source_cell: Cell = .{ 300, 100, 20 };
    const quarry = try f.quarry(.{ .min = source_cell, .size = .{ 1, 1, 1 } }, &.{.{ .cell = source_cell, .value = .{ .material = .dirt } }});
    const near = try f.warehouse(.{ 302, 100, 20 }, .{ 1, 1 }, .dirt);
    const far = try f.warehouse(.{ 310, 100, 20 }, .{ 1, 1 }, .dirt);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));
    _ = try f.destination.getPtr(near.identity).?.setEnabled(false);
    _ = try f.destination.unregister(std.testing.allocator, near.identity);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(far.identity));
    try std.testing.expectEqual(@as(usize, 1), f.cache.candidateCount());
    const replacement = try f.warehouse(.{ 302, 100, 20 }, .{ 1, 1 }, .dirt);
    try std.testing.expect(!replacement.identity.eql(near.identity));
    const generation = f.cache.geometry_revision;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, f.cache.select(failing.allocator(), &f.source, &f.destination, quarry.id, source_cell));
    try std.testing.expectEqual(generation, f.cache.geometry_revision);
    try std.testing.expectEqual(@as(usize, 1), f.cache.candidateCount());
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(replacement.identity));
    try std.testing.expectEqual(@as(usize, 2), f.cache.candidateCount());
    for (f.cache.candidates.items) |candidate| try std.testing.expect(!candidate.identity.eql(near.identity));

    var cloned = try f.destination.clone(std.testing.allocator);
    defer cloned.deinit(std.testing.allocator);
    try std.testing.expect((try f.cache.select(std.testing.allocator, &f.source, &cloned, quarry.id, source_cell)).?.destination.eql(replacement.identity));
    try std.testing.expect(f.cache.warehouse_owner == &cloned);
    var different_world = zones.State.init(.{ 512, 256, 128 });
    defer different_world.deinit(std.testing.allocator);
    try std.testing.expectError(error.WorldMismatch, f.cache.select(std.testing.allocator, &different_world, &cloned, quarry.id, source_cell));
}

test "quarry supply breaks equal center distances by identity and ranks Euclidean centers before endpoint haul" {
    var f = Fixture.init(.{ 1024, 512, 128 });
    defer f.deinit();
    const source_cell: Cell = .{ 300, 300, 20 };
    const quarry = try f.quarry(.{ .min = source_cell, .size = .{ 1, 1, 1 } }, &.{.{ .cell = source_cell, .value = .{ .material = .dirt } }});
    const right = try f.warehouse(.{ 310, 300, 20 }, .{ 1, 1 }, .dirt);
    const left = try f.warehouse(.{ 290, 300, 20 }, .{ 1, 1 }, .dirt);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(right.identity));
    _ = try f.destination.getPtr(right.identity).?.setEnabled(false);
    _ = try f.destination.unregister(std.testing.allocator, right.identity);
    const axial = try f.warehouse(.{ 310, 300, 20 }, .{ 1, 1 }, .dirt);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(left.identity));

    const diagonal = try f.warehouse(.{ 306, 306, 20 }, .{ 1, 1 }, .dirt);
    const selected = (try f.select(quarry.id, source_cell)).?;
    try std.testing.expect(selected.destination.eql(diagonal.identity));
    try std.testing.expectEqualDeep(@as(Cell, .{ 305, 306, 20 }), selected.endpoint);
    try std.testing.expect(selected.haul.milliseconds > (try bestEndpoint(f.destination.world_size, source_cell, axial.geometry)).haul.milliseconds);
}

test "quarry supply haul preserves integer axis timing signed height food and world edge endpoints" {
    const size: Cell = .{ 128, 128, 128 };
    try std.testing.expectEqual(Haul{ .milliseconds = 5500, .food = 170 }, try haul(size, .{ 10, 10, 10 }, .{ 13, 14, 12 }));
    try std.testing.expectEqual(Haul{ .milliseconds = 5500, .food = 110 }, try haul(size, .{ 10, 10, 12 }, .{ 13, 14, 10 }));
    try std.testing.expectEqual(Haul{ .milliseconds = 3500, .food = 70 }, try haul(size, .{ 10, 10, 10 }, .{ 13, 14, 10 }));
    try std.testing.expectEqual(Haul{ .milliseconds = 500, .food = 10 }, try haul(size, .{ 127, 10, 10 }, .{ 0, 10, 10 }));
    try std.testing.expectError(error.InvalidCell, haul(size, .{ 128, 0, 0 }, .{ 0, 0, 0 }));
    const limit = std.math.maxInt(u32);
    const extreme = try haul(.{ limit, limit, limit }, .{ 0, 0, 0 }, .{ limit - 1, limit - 1, limit - 1 });
    try std.testing.expectEqual((@as(u64, 1) + 3 * @as(u64, limit - 1)) * 500, extreme.milliseconds);
    try std.testing.expectEqual((@as(u64, 1) + 6 * @as(u64, limit - 1)) * 10, extreme.food);

    const bottom = try layout.Geometry.fromMinimum(size, .{ 127, 1, 1 }, .{ 1, 1 });
    try bottom.validate(size);
    const wrapped = try bestEndpoint(size, .{ 0, 1, 1 }, bottom);
    try std.testing.expectEqualDeep(@as(Cell, .{ 0, 1, 1 }), wrapped.cell);
    try std.testing.expectEqual(Haul{ .milliseconds = 0, .food = 0 }, wrapped.haul);
    const lower = try bestEndpoint(size, .{ 127, 0, 0 }, bottom);
    try std.testing.expectEqualDeep(@as(Cell, .{ 127, 0, 1 }), lower.cell);
    try std.testing.expectEqual(Haul{ .milliseconds = 1000, .food = 50 }, lower.haul);
    // All four are equal-time from the base: canonical X makes the seam win.
    try std.testing.expectEqualDeep(@as(Cell, .{ 0, 1, 1 }), (try bestEndpoint(size, bottom.origin, bottom)).cell);
    const top = try layout.Geometry.fromMinimum(size, .{ 127, 122, 122 }, .{ 5, 5 });
    try top.validate(size);
    const upper = try bestEndpoint(size, .{ 0, 127, 127 }, top);
    try std.testing.expectEqualDeep(@as(Cell, .{ 0, 127, 122 }), upper.cell);
    try std.testing.expectEqual(Haul{ .milliseconds = 5000, .food = 100 }, upper.haul);
}

test "quarry supply bounds cold discovery for a valid thin large quarry and no warehouses" {
    var f = Fixture.init(.{ 32768, 16384, 16384 });
    defer f.deinit();
    const source_cell: Cell = .{ 16384, 8191, 8192 };
    const quarry = try f.quarry(.{ .min = .{ 16384, 0, 8192 }, .size = .{ 1, 8192, 1 } }, &.{.{ .cell = source_cell, .value = .{ .material = .dirt } }});
    try std.testing.expectEqual(null, try f.select(quarry.id, source_cell));
    try std.testing.expectEqual(Cache.Discovery{}, f.cache.discovery);
    const near = try f.warehouse(.{ 16386, 8191, 8192 }, .{ 1, 1 }, .dirt);
    _ = try f.warehouse(.{ 16382, 10, 8192 }, .{ 1, 1 }, .sand);
    _ = try f.warehouse(.{ 100, 10, 8192 }, .{ 1, 1 }, .dirt);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));
    try std.testing.expectEqual(Cache.Discovery{ .records_scanned = 3, .record_buckets_scanned = f.destination.records.capacity() }, f.cache.discovery);
    try std.testing.expectEqual(@as(usize, 2), f.cache.candidateCount());
    const initial_capacity = f.destination.records.capacity();
    var removed: [512]Identity = undefined;
    for (&removed, 0..) |*identity, index| {
        const record = try f.warehouse(.{ @intCast(64 + (index % 32) * 64), @intCast(64 + (index / 32) * 64), 8192 }, .{ 1, 1 }, .dirt);
        identity.* = record.identity;
    }
    for (removed) |identity| {
        _ = try f.destination.getPtr(identity).?.setEnabled(false);
        _ = try f.destination.unregister(std.testing.allocator, identity);
    }
    // The large sphere still favors a table scan, whose retained holes count.
    try std.testing.expect(f.destination.records.capacity() > initial_capacity);
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));
    try std.testing.expectEqual(Cache.Discovery{ .records_scanned = 3, .record_buckets_scanned = f.destination.records.capacity() }, f.cache.discovery);
    const discovery = f.cache.discovery;
    try f.destination.getPtr(near.identity).?.put(.dirt, 4);
    try std.testing.expectEqual(null, try f.select(quarry.id, source_cell));
    try std.testing.expectEqual(discovery, f.cache.discovery);
}

test "quarry supply scoped discovery deduplicates multi-chunk warehouses including a wrapped center" {
    var f = Fixture.init(.{ 4096, 512, 128 });
    defer f.deinit();
    const source_cell: Cell = .{ 6, 32, 31 };
    const quarry = try f.quarry(.{ .min = source_cell, .size = .{ 1, 1, 1 } }, &.{.{ .cell = source_cell, .value = .{ .material = .dirt } }});
    // The first reference is in chunk 127, but the stable center is in chunk 0.
    const near = try f.warehouse(.{ 4095, 31, 31 }, .{ 5, 5 }, .dirt);
    const touched = try warehouses.claims_module.chunks(f.destination.world_size, near.geometry);
    try std.testing.expectEqual(@as(u8, 8), touched.count);
    // Make probing this local box cheaper than scanning the registered world.
    var removed: [512]Identity = undefined;
    for (&removed, 0..) |*identity, index| {
        const record = try f.warehouse(.{ @intCast(512 + (index % 64) * 32), @intCast(16 + (index / 64) * 32), 31 }, .{ 1, 1 }, .dirt);
        identity.* = record.identity;
    }
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));
    try std.testing.expect(f.cache.discovery.chunk_probes > 0);
    try std.testing.expectEqual(@as(usize, 0), f.cache.discovery.records_scanned);
    try std.testing.expectEqual(@as(usize, 1), f.cache.candidateCount());
    const capacity = f.destination.records.capacity();
    const discovery = f.cache.discovery;
    for (removed) |identity| {
        _ = try f.destination.getPtr(identity).?.setEnabled(false);
        _ = try f.destination.unregister(std.testing.allocator, identity);
    }
    // Churn leaves one live record in a large table. Keep the scoped traversal.
    try std.testing.expectEqual(@as(u32, 1), f.destination.records.count());
    try std.testing.expectEqual(capacity, f.destination.records.capacity());
    try std.testing.expect((try f.select(quarry.id, source_cell)).?.destination.eql(near.identity));
    try std.testing.expectEqual(discovery, f.cache.discovery);
    _ = try f.destination.getPtr(near.identity).?.setEnabled(false);
    _ = try f.destination.unregister(std.testing.allocator, near.identity);
    try std.testing.expectEqual(capacity, f.destination.records.capacity());
    try std.testing.expectEqual(null, try f.select(quarry.id, source_cell));
    try std.testing.expectEqual(Cache.Discovery{}, f.cache.discovery);
}

test "construction supply nearest lookup measurement" {
    if (@import("builtin").mode != .ReleaseFast) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    const io = std.testing.io;
    const Case = struct { name: []const u8, count: usize, size: Cell, bounds: zones.Bounds, first: Cell, columns: usize, pitch: u32, footprint: [2]u8 = .{ 1, 1 } };
    const cases = [_]Case{
        .{ .name = "normal", .count = 16, .size = .{ 4096, 4096, 128 }, .bounds = .{ .min = .{ 512, 512, 32 }, .size = .{ 8, 8, 8 } }, .first = .{ 530, 530, 32 }, .columns = 4, .pitch = 8 },
        .{ .name = "dense", .count = 4096, .size = .{ 4096, 4096, 128 }, .bounds = .{ .min = .{ 512, 512, 32 }, .size = .{ 128, 128, 1 } }, .first = .{ 512, 512, 20 }, .columns = 64, .pitch = 3 },
        .{ .name = "dense-multichunk", .count = 4096, .size = .{ 4096, 4096, 128 }, .bounds = .{ .min = .{ 512, 512, 64 }, .size = .{ 512, 512, 1 } }, .first = .{ 510, 510, 31 }, .columns = 64, .pitch = 7, .footprint = .{ 5, 5 } },
        .{ .name = "thin", .count = 4096, .size = .{ 16384, 16384, 128 }, .bounds = .{ .min = .{ 0, 512, 32 }, .size = .{ 8191, 1, 1 } }, .first = .{ 4000, 512, 20 }, .columns = 64, .pitch = 3 },
    };
    std.debug.print("construction_supply_lookup zig={s} optimize=ReleaseFast arch={s} os={s} allocator=smp synthetic=true\n", .{ @import("builtin").zig_version_string, @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag) });
    for (cases) |case| {
        var state = warehouses.State.init(73, case.size);
        defer state.deinit(a);
        for (0..case.count) |index| {
            const minimum: Cell = .{ case.first[0] + @as(u32, @intCast(index % case.columns)) * case.pitch, case.first[1] + @as(u32, @intCast(index / case.columns)) * case.pitch, case.first[2] };
            const record = try state.register(a, try layout.Geometry.fromMinimum(case.size, minimum, case.footprint), .planks);
            try state.getPtr(record.identity).?.put(.planks, 1);
        }
        var cache: Cache = .{};
        defer cache.deinit(a);
        _ = try cache.selectConstructionSource(a, &state, case.bounds, case.bounds.min, .planks);
        try std.testing.expectEqual(case.count, cache.candidateCount());
        for ([_]bool{ true, false }) |cold| {
            var wall: [1024]i96 = undefined;
            var cpu: [1024]i96 = undefined;
            for (&wall, &cpu) |*wall_ns, *cpu_ns| {
                // Force the ordinary invalidation path, including replacement
                // allocation and release, without changing eligible identities.
                if (cold) cache.warehouse_owner = null;
                const wall_start = std.Io.Clock.awake.now(io).nanoseconds;
                const cpu_start = std.Io.Clock.cpu_thread.now(io).nanoseconds;
                const chosen = (try cache.selectConstructionSource(a, &state, case.bounds, case.bounds.min, .planks)).?;
                cpu_ns.* = std.Io.Clock.cpu_thread.now(io).nanoseconds - cpu_start;
                wall_ns.* = std.Io.Clock.awake.now(io).nanoseconds - wall_start;
                try std.testing.expectEqual(@as(u64, 1), chosen.id);
                std.mem.doNotOptimizeAway(chosen);
            }
            std.mem.sort(i96, &wall, {}, std.sort.asc(i96));
            std.mem.sort(i96, &cpu, {}, std.sort.asc(i96));
            const us: f64 = std.time.ns_per_us;
            std.debug.print("construction_supply_lookup case={s} registered={d} candidates={d} cold={any} samples={d} wall_p50_us={d:.3} wall_p99_us={d:.3} wall_max_us={d:.3} cpu_p50_us={d:.3} cpu_p99_us={d:.3} cpu_max_us={d:.3} lookup_examinations={d} cold_chunk_probes={d} cold_references={d} cold_record_buckets={d} cold_records={d}\n", .{
                case.name,                                        case.count,                                                         cache.candidateCount(),                           cold,                                           wall.len,
                @as(f64, @floatFromInt(wall[wall.len / 2])) / us, @as(f64, @floatFromInt(wall[(wall.len * 99 + 99) / 100 - 1])) / us, @as(f64, @floatFromInt(wall[wall.len - 1])) / us, @as(f64, @floatFromInt(cpu[cpu.len / 2])) / us, @as(f64, @floatFromInt(cpu[(cpu.len * 99 + 99) / 100 - 1])) / us,
                @as(f64, @floatFromInt(cpu[cpu.len - 1])) / us,   cache.last_lookup_work.examinations(),                              cache.discovery.chunk_probes,                     cache.discovery.references_scanned,             cache.discovery.record_buckets_scanned,
                cache.discovery.records_scanned,
            });
        }
    }
}
