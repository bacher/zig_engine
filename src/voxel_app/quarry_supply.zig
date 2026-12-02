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

/// Twice storage-space metres, preserving all geometric half-cell centers.
/// Cell c occupies [c, c+1]; its center is c+0.5. X is canonical modulo 2W.
const Center = [3]i64;

fn cellCenter(cell: Cell) Center {
    return .{ 2 * @as(i64, cell[0]) + 1, 2 * @as(i64, cell[1]) + 1, 2 * @as(i64, cell[2]) + 1 };
}

/// The registered w*h*6 envelope, excluding the halo, irrespective of cargo,
/// active columns or the hashed filling center. Z is base Z + 3 metres.
fn warehouseCenter(world_width: u32, geometry: layout.Geometry) Center {
    return .{
        @mod(2 * @as(i64, geometry.origin[0]) + 2 * @as(i64, geometry.bounds.xmin) + geometry.bounds.width(), 2 * @as(i64, world_width)),
        2 * @as(i64, geometry.origin[1]) + 2 * @as(i64, geometry.bounds.ymin) + geometry.bounds.height(),
        2 * @as(i64, geometry.origin[2]) + layout.levels,
    };
}

/// Equal half-world alternatives choose positive X, as in warehouse geometry.
fn wrappedDelta(from: i64, to: i64, period: i64) i64 {
    const positive = @mod(to - from, period);
    return if (positive > @divFloor(period, 2)) positive - period else positive;
}

/// Quarter square metres. u32 cells widened before subtraction/multiplication
/// bound this sum below 2^68, including worlds near the coordinate limit.
fn distanceSquared(world_width: u32, from: Center, to: Center) u128 {
    const dx: u128 = @abs(wrappedDelta(from[0], to[0], 2 * @as(i64, world_width)));
    const dy: u128 = @abs(to[1] - from[1]);
    const dz: u128 = @abs(to[2] - from[2]);
    return dx * dx + dy * dy + dz * dz;
}

const Range = struct {
    world_width: u32,
    center: Center,
    /// Squared original full diagonal = squared twice-radius.
    radius_squared: u128,
    /// Rounded outward, in half-metres; only for conservative chunk discovery.
    search_radius: i64,

    fn init(world_width: u32, bounds: zones.Bounds) Range {
        var center: Center = undefined;
        var radius_squared: u128 = 0;
        for (bounds.min, bounds.size, 0..) |minimum, length, axis| {
            center[axis] = 2 * @as(i64, minimum) + length;
            radius_squared += @as(u128, length) * length;
        }
        center[0] = @mod(center[0], 2 * @as(i64, world_width));
        const root = std.math.sqrt(radius_squared);
        const ceil_root = root + @intFromBool(@as(u128, root) * root != radius_squared);
        return .{ .world_width = world_width, .center = center, .radius_squared = radius_squared, .search_radius = @as(i64, @intCast(ceil_root)) + 200 };
    }

    fn contains(self: Range, center: Center) bool {
        // sqrt(D) <= sqrt(R) + 200, exactly, without a floating-point boundary.
        const d = distanceSquared(self.world_width, self.center, center);
        const excess = d -| (self.radius_squared + 200 * 200);
        // R is below 2^66; an overflowing left side is certainly too distant.
        const left = std.math.mul(u128, excess, excess) catch return false;
        return left <= 400 * 400 * self.radius_squared;
    }

    fn chunks(self: Range, world_size: Cell) @import("extraction_zone.zig").ChunkIterator {
        // Query the existing envelope index around the center sphere. A center
        // lies in its warehouse's body, so its canonical center chunk owns the
        // one reference we retain, even if its envelope spans eight chunks.
        var minimum: Cell = undefined;
        var size: Cell = undefined;
        for (world_size, 0..) |limit, axis| {
            const low = @divFloor(self.center[axis] - self.search_radius, 2);
            const high = @divFloor(self.center[axis] + self.search_radius, 2);
            if (axis == 0) {
                size[0] = @intCast(@min(high - low + 1, limit));
                minimum[0] = if (size[0] == limit) 0 else @intCast(@mod(low, limit));
            } else {
                minimum[axis] = @intCast(@max(low, 0));
                size[axis] = @intCast(@min(high, @as(i64, limit) - 1) - minimum[axis] + 1);
            }
        }
        return (zones.Bounds{ .min = minimum, .size = size }).chunks(world_size);
    }
};

/// Exact original-box membership shared by admission and recovery. Current
/// demand, lifecycle and competing warehouses do not change this geometry.
pub fn inSupplyRange(world_size: Cell, bounds: zones.Bounds, geometry: layout.Geometry) bool {
    return Range.init(world_size[0], bounds).contains(warehouseCenter(world_size[0], geometry));
}

pub const Haul = struct {
    milliseconds: u64,
    food: u64,
};

/// Direct cell-center displacement; no terrain reads, material multiplier or
/// finite-food payment. Coordinates are canonical storage cells, Z upwards.
pub fn haul(world_size: Cell, source: Cell, endpoint: Cell) error{InvalidCell}!Haul {
    for (world_size, source, endpoint) |limit, from, to| if (limit == 0 or from >= limit or to >= limit) return error.InvalidCell;
    const dx: u64 = @abs(wrappedDelta(source[0], endpoint[0], world_size[0]));
    const dy: u64 = @abs(@as(i64, endpoint[1]) - source[1]);
    const dz = @as(i64, endpoint[2]) - source[2];
    const vertical: u64 = @abs(dz);
    // Widening u32 differences to u64 also bounds both products below 2^44.
    return .{
        .milliseconds = (dx + dy + 2 * vertical) * 500,
        .food = (dx + dy + vertical * @as(u64, if (dz > 0) 5 else 2)) * 10,
    };
}

pub const Endpoint = struct { cell: Cell, haul: Haul };

fn cellLess(a: Cell, b: Cell) bool {
    return std.mem.order(u32, &a, &b) == .lt;
}

/// Registered geometry has a valid full halo. Equal-time endpoints use canonical
/// (X,Y,Z) lexicographic order, independent of candidate enumeration or stock.
pub fn bestEndpoint(world_size: Cell, source: Cell, geometry: layout.Geometry) error{InvalidCell}!Endpoint {
    const candidates = geometry.courierCandidates();
    var best: ?Endpoint = null;
    for (candidates.cells[0..candidates.count]) |offset| {
        const cell = geometry.worldCell(world_size, offset) orelse return error.InvalidCell;
        const cost = try haul(world_size, source, cell);
        if (best == null or cost.milliseconds < best.?.haul.milliseconds or
            (cost.milliseconds == best.?.haul.milliseconds and cellLess(cell, best.?.cell))) best = .{ .cell = cell, .haul = cost };
    }
    return best orelse error.InvalidCell;
}

pub const Selection = struct {
    destination: Identity,
    material: warehouses.BlockType,
    endpoint: Cell,
    haul: Haul,
    /// Quarter square metres from the actual source cell to the warehouse center.
    distance_squared: u128,
};

const Candidate = struct { identity: Identity, center: Center };

pub const Cache = struct {
    pub const Discovery = struct {
        chunk_probes: usize = 0,
        /// The table iterator traverses every retained bucket, including holes.
        record_buckets_scanned: usize = 0,
        /// Live warehouse records examined by the table traversal.
        records_scanned: usize = 0,
    };
    candidates: std.ArrayList(Candidate) = .empty,
    quarry: ?zones.Record = null,
    warehouse_owner: ?*const warehouses.State = null,
    world_session: u64 = 0,
    world_size: Cell = .{ 0, 0, 0 },
    geometry_revision: u64 = 0,
    /// Last cold refresh work, retained unchanged on ordinary source/stock reads.
    discovery: Discovery = .{},

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        self.candidates.deinit(allocator);
        self.* = .{};
    }

    pub fn candidateCount(self: *const Cache) usize {
        return self.candidates.items.len;
    }

    fn refresh(self: *Cache, allocator: std.mem.Allocator, state: *const warehouses.State, quarry: zones.Record) std.mem.Allocator.Error!void {
        if (self.warehouse_owner == state and self.world_session == state.world_session and
            std.meta.eql(self.world_size, state.world_size) and self.geometry_revision == state.geometry_revision and
            self.quarry != null and self.quarry.?.id == quarry.id and std.meta.eql(self.quarry.?.bounds, quarry.bounds)) return;

        var replacement: std.ArrayList(Candidate) = .empty;
        errdefer replacement.deinit(allocator);
        const range = Range.init(state.world_size[0], quarry.bounds);
        var chunks = range.chunks(state.world_size);
        var discovery: Discovery = .{};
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
            .quarry = quarry,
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
        if (!std.meta.eql(source_state.world_size, destination_state.world_size)) return error.WorldMismatch;
        const quarry = source_state.get(quarry_id) orelse return error.MissingQuarry;
        if (!quarry.bounds.contains(source_state.world_size[0], source_cell)) return error.InvalidSource;
        if (!quarry.enabled) return null;
        const source = source_state.cellAt(source_cell) orelse return null;
        const yielded = outcome.forSource(source.material) orelse return null;
        try self.refresh(allocator, destination_state, quarry);
        const from = cellCenter(source_cell);
        var best: ?warehouses.Record = null;
        var best_distance: u128 = 0;
        for (self.candidates.items) |candidate| {
            const record = destination_state.get(candidate.identity) orelse continue;
            if (!record.enabled or record.material != yielded.material or record.demand() == 0 or !record.canAdd(1)) continue;
            const distance = distanceSquared(destination_state.world_size[0], from, candidate.center);
            if (best == null or distance < best_distance or (distance == best_distance and identityLess(candidate.identity, best.?.identity))) {
                best = record;
                best_distance = distance;
            }
        }
        const record = best orelse return null;
        const endpoint = bestEndpoint(destination_state.world_size, source_cell, record.geometry) catch unreachable;
        return .{ .destination = record.identity, .material = yielded.material, .endpoint = endpoint.cell, .haul = endpoint.haul, .distance_squared = best_distance };
    }
};

fn identityLess(a: Identity, b: Identity) bool {
    // All candidates belong to the same session and warehouse kind.
    return a.id < b.id or (a.id == b.id and a.lifetime < b.lifetime);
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
