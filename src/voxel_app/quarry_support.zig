//! Quarry support proofs. Physical ownership and terrain are never changed by
//! these views; other designated quarries are always hypothetical air.
const std = @import("std");
const engine = @import("engine");
const rules = @import("block_rules.zig");
const geometry = @import("extraction_zone.zig");
const zones_module = @import("extraction_zone_state.zig");
const runtime = @import("blueprint_runtime.zig");
const consts = @import("consts.zig");

pub const Dependencies = std.AutoHashMapUnmanaged(consts.ChunkId, void);
pub const Limits = struct {
    /// Includes discovery, selected sources, and on-demand support reads.
    max_dependency_chunks: usize = 4 * (geometry.Budgets{}).max_source_chunks,
    /// Total for one command: internal roots, external comparisons, and retries.
    max_reads: usize = 16 * (geometry.Budgets{}).max_cells,
};
/// Roots counts validator passes, including a baseline or a repeated cold prefix.
pub const Stats = struct { roots: usize = 0, reads: usize = 0, dependency_chunks: usize = 0 };

/// The least-support world for a surviving constructed root. Admission and later
/// destructive edits use this same mask. The outside reader supplies completed
/// construction and hypothetical quarry air; retained own-quarry cells stay real.
pub const InternalView = struct {
    pub const Root = struct {
        cell: geometry.Cell,
        bounds: geometry.Bounds,

        pub fn classify(self: Root, world_width: u32, cell: geometry.Cell) enum { masked, retained, outside } {
            if (!self.bounds.contains(world_width, cell)) return .outside;
            return if (cell[2] >= self.cell[2] and !std.mem.eql(u32, &cell, &self.cell)) .masked else .retained;
        }
    };

    physical: rules.Reader,
    outside: rules.Reader,
    root: Root,

    pub fn reader(self: *InternalView) rules.Reader {
        return .{ .layout = self.physical.layout, .periodic_x = self.physical.periodic_x, .context = self, .block_at = read, .playable_y_inset = self.physical.playable_y_inset };
    }

    fn read(raw: *anyopaque, cell: geometry.Cell) ?rules.BlockType {
        const self: *InternalView = @ptrCast(@alignCast(raw));
        return self.blockAt(cell);
    }

    fn blockAt(self: InternalView, cell: geometry.Cell) ?rules.BlockType {
        return switch (self.root.classify(self.physical.layout.size_in_blocks[0], cell)) {
            .masked => .none,
            .retained => self.physical.block_at(self.physical.context, cell),
            .outside => self.outside.getSupport(cell),
        };
    }
};

/// A root's reads never go above it or farther than the ordinary support radius.
/// Enumerate the reverse envelope, then clip finite edges and deduplicate X.
pub fn rootRegion(layout: *const engine.WorldLayout, bounds: geometry.Bounds, max_chunks: usize) !geometry.Bounds {
    const radius = rules.Limits.support_radius;
    const world = layout.size_in_blocks;
    var result = bounds;
    if (engine.WorldLayout.wrap_x) {
        result.size[0] = @intCast(@min(@as(u64, world[0]), @as(u64, bounds.size[0]) + 2 * radius));
        result.min[0] = if (result.size[0] == world[0]) 0 else @intCast(@mod(@as(i64, bounds.min[0]) - radius, world[0]));
    } else {
        result.min[0] = bounds.min[0] -| radius;
        result.size[0] = @intCast(@min(@as(u64, world[0]), @as(u64, bounds.min[0]) + bounds.size[0] + radius) - result.min[0]);
    }
    result.min[1] = bounds.min[1] -| radius;
    result.size[1] = @intCast(@min(@as(u64, world[1]), @as(u64, bounds.min[1]) + bounds.size[1] + radius) - result.min[1]);
    result.size[2] = @intCast(@min(@as(u64, world[2]), @as(u64, bounds.min[2]) + bounds.size[2] + radius) - result.min[2]);
    const counts = result.chunks(world).counts;
    const count = try std.math.mul(usize, try std.math.mul(usize, counts[0], counts[1]), counts[2]);
    if (count > max_chunks) return error.QuarrySupportUnproven;
    return result;
}

pub fn retainDependency(allocator: std.mem.Allocator, dependencies: *Dependencies, id: consts.ChunkId, limit: usize) !void {
    if (dependencies.contains(id)) return;
    if (dependencies.count() >= limit) return error.QuarrySupportUnproven;
    try dependencies.put(allocator, id, {});
}

pub const View = struct {
    const Candidate = union(enum) {
        empty,
        present,
        surviving_root: InternalView.Root,
    };

    allocator: std.mem.Allocator,
    physical: rules.Reader,
    blueprints: *const runtime.State,
    zones: *const zones_module.State,
    candidate: geometry.Bounds,
    dependencies: *Dependencies,
    limits: Limits,
    max_checks: usize = (geometry.Budgets{}).max_cells,
    reads: usize = 0,
    checks: usize = 0,
    candidate_state: Candidate = .empty,
    changed_read: bool = false,
    failure: ?anyerror = null,

    pub fn reader(self: *View) rules.Reader {
        return .{ .layout = self.physical.layout, .periodic_x = self.physical.periodic_x, .context = self, .block_at = read, .immutable_at = immutable, .playable_y_inset = self.physical.playable_y_inset };
    }

    fn read(raw: *anyopaque, cell: geometry.Cell) ?rules.BlockType {
        const self: *View = @ptrCast(@alignCast(raw));
        if (self.failure != null) return null;
        if (self.reads >= self.limits.max_reads) {
            self.failure = error.QuarrySupportUnproven;
            return null;
        }
        self.reads += 1;
        if (self.candidate_state == .surviving_root) {
            return switch (self.candidate_state.surviving_root.classify(self.physical.layout.size_in_blocks[0], cell)) {
                .masked => .none,
                .retained => self.physicalAt(cell),
                .outside => self.outsideAt(cell),
            };
        }
        return self.outsideAt(cell);
    }

    fn outsideAt(self: *View, cell: geometry.Cell) ?rules.BlockType {
        if (self.candidate.contains(self.physical.layout.size_in_blocks[0], cell)) {
            const actual = self.physicalAt(cell) orelse return null;
            self.changed_read = self.changed_read or actual != .none;
            return if (self.candidate_state == .present) actual else .none;
        }
        if (self.zones.recordAt(cell) != null) return .none;
        const actual = self.physicalAt(cell) orelse return null;
        return if (self.blueprints.targetAt(cell)) |target| target.material else actual;
    }

    fn physicalAt(self: *View, cell: geometry.Cell) ?rules.BlockType {
        // Retained lower cells in an older quarry can lie beyond discovery.
        // Charge their canonical chunk before even an empty owned cell can
        // fall through to a cold terrain read. Retries reuse the same ID set.
        const id = self.physical.layout.encodeChunkCoords(.{ @intCast(cell[0] / consts.CHUNK_SIZE), @intCast(cell[1] / consts.CHUNK_SIZE), @intCast(cell[2] / consts.CHUNK_SIZE) });
        retainDependency(self.allocator, self.dependencies, id, self.limits.max_dependency_chunks) catch |err| {
            self.failure = err;
            return null;
        };
        return self.physical.block_at(self.physical.context, cell);
    }

    fn immutable(raw: *anyopaque, cell: geometry.Cell) bool {
        const self: *View = @ptrCast(@alignCast(raw));
        return self.physical.isImmutable(.{ cell[0], cell[1], cell[2] });
    }

    fn checkWorld(self: *View, cell: geometry.Cell, candidate_state: Candidate) !?rules.Failure {
        if (self.checks >= self.max_checks) return error.QuarrySupportUnproven;
        self.checks += 1;
        self.candidate_state = candidate_state;
        self.changed_read = false;
        var validator: rules.Validator = .{ .allocator = self.allocator, .reader = self.reader(), .cache_limit = 8192 };
        defer validator.deinit();
        const failed = validator.checkExisting(.{ cell[0], cell[1], cell[2] });
        if (self.failure) |err| return err;
        if (validator.allocation_failed) return error.OutOfMemory;
        if (failed != null and !validator.check_complete) return validator.incompleteFailure(.{ cell[0], cell[1], cell[2] });
        return failed;
    }

    /// Each pass has a fresh cache for its world and root. A touched nonair cell
    /// establishes relevance, but can have been an ineligible support already.
    /// Compare the same completed world with only the candidate restored; both
    /// passes and every retry share the command's total read allowance.
    pub fn check(self: *View, cell: geometry.Cell) !?rules.Failure {
        const removed = (try self.checkWorld(cell, .empty)) orelse return null;
        // Resolve unknown reads before deciding that this root is unrelated.
        if (removed.reason == .missing_data) return removed;
        if (!self.changed_read) return null;
        const baseline = (try self.checkWorld(cell, .present)) orelse return removed;
        if (baseline.reason == .missing_data or baseline.reason == .support_search_limit) return baseline;
        if (removed.reason == .support_search_limit) return removed;
        // Both views establish an ordinary unsupported outcome. Registration
        // cannot be blamed for an existing invalid pallet or soil footprint.
        return null;
    }

    /// While this root survives, top-down removal cannot have touched lower
    /// cells in its own quarry. Upper cells are unread by ordinary support
    /// rules. Its least-support state retains the root and lower cells, masking
    /// every peer in its layer. Every other claim is air, including the new
    /// candidate when this root belongs to an earlier quarry.
    /// Adding same-layer peers only adds horizontal routes or independent
    /// crushed bridges: direct sources/platforms below the layer and the crushed
    /// run length stay fixed, and minimum-height
    /// route selection preserves existing support. No insertion-legality or
    /// natural-terrain assumption is needed for those peers. Retained contents
    /// of other claims are air additions to a positive support witness, including
    /// crushed-column resets; see quarry-intermediate-support-admission.md.
    pub fn checkInternal(self: *View, cell: geometry.Cell, own_bounds: geometry.Bounds) !?rules.Failure {
        var rejected = (try self.checkWorld(cell, .{ .surviving_root = .{ .cell = cell, .bounds = own_bounds } })) orelse return null;
        rejected.subject = .{ cell[0], cell[1], cell[2] };
        return rejected;
    }
};

test "quarry support discovery clips finite edges and counts canonical wrapped chunks" {
    const layout = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const low = try rootRegion(&layout, .{ .min = .{ 0, 0, 0 }, .size = .{ 1, 1, 1 } }, 2);
    try std.testing.expectEqual(geometry.Cell{ if (engine.WorldLayout.wrap_x) 100 else 0, 0, 0 }, low.min);
    try std.testing.expectEqual(geometry.Cell{ if (engine.WorldLayout.wrap_x) 57 else 29, 29, 29 }, low.size);
    const high = try rootRegion(&layout, .{ .min = .{ 127, 127, 127 }, .size = .{ 1, 1, 1 } }, 2);
    try std.testing.expectEqual(@as(u32, 127), high.min[2]);
    try std.testing.expectEqual(@as(u32, 1), high.size[2]);
    const seam = try rootRegion(&layout, .{ .min = .{ 127, 31, 31 }, .size = .{ 2, 2, 2 } }, 64);
    var chunks = seam.chunks(layout.size_in_blocks);
    var unique: Dependencies = .empty;
    defer unique.deinit(std.testing.allocator);
    while (chunks.next()) |coords| {
        const id = layout.encodeChunkCoords(@bitCast(coords));
        try std.testing.expect(!unique.contains(id));
        try unique.put(std.testing.allocator, id, {});
    }
    try std.testing.expectError(error.QuarrySupportUnproven, rootRegion(&layout, .{ .min = .{ 127, 31, 31 }, .size = .{ 2, 2, 2 } }, unique.count() - 1));
    const tiny = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 2, 2, 2 } });
    const whole = try rootRegion(&tiny, .{ .min = .{ 0, 0, 0 }, .size = .{ 16, 1, 1 } }, 2);
    try std.testing.expectEqual(@as(u32, if (engine.WorldLayout.wrap_x) 64 else 44), whole.size[0]);
}

/// Small full-validator oracle. Production checks one state per internal root;
/// tests enumerate every physical top-down order, independently in each claim,
/// checking surviving constructed roots in both the candidate and older claims.
/// Extraction-phase completion is deliberately absent: an empty layer permits
/// the next layer even if upper phases have not finished.
const OrderFixture = struct {
    const Source = struct { cell: geometry.Cell, constructed: bool, owner: zones_module.Id };
    const Orders = struct { safe: bool = true, prefixes: usize = 0, complete: usize = 0 };
    layout: engine.WorldLayout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } }) catch unreachable,
    candidate: geometry.Bounds,
    blocks: std.AutoHashMapUnmanaged(geometry.Cell, rules.BlockType) = .empty,
    sources: std.ArrayList(Source) = .empty,
    zones: zones_module.State = .init(.{ 128, 128, 128 }),
    blueprints: runtime.State = .{},
    removed: u64 = 0,
    missing: ?geometry.Cell = null,

    fn deinit(self: *OrderFixture) void {
        self.blocks.deinit(std.testing.allocator);
        self.sources.deinit(std.testing.allocator);
        self.zones.deinit(std.testing.allocator);
        self.blueprints.deinit(std.testing.allocator);
    }

    fn otherQuarry(self: *OrderFixture, bounds: geometry.Bounds) !void {
        _ = try self.zones.register(std.testing.allocator, bounds, .{}, &.{});
    }

    fn put(self: *OrderFixture, cell: geometry.Cell, material: rules.BlockType, constructed: bool) !void {
        try self.blocks.put(std.testing.allocator, cell, material);
        const owner: zones_module.Id = if (self.candidate.contains(self.layout.size_in_blocks[0], cell)) 0 else if (self.zones.recordAt(cell)) |record| record.id else return;
        std.debug.assert(self.sources.items.len < 63);
        try self.sources.append(std.testing.allocator, .{ .cell = cell, .constructed = constructed, .owner = owner });
    }

    fn bit(index: usize) u64 {
        return @as(u64, 1) << @as(u6, @intCast(index));
    }

    fn read(raw: *anyopaque, cell: geometry.Cell) ?rules.BlockType {
        const self: *OrderFixture = @ptrCast(@alignCast(raw));
        for (self.sources.items, 0..) |source, index| {
            if (self.removed & bit(index) != 0 and std.mem.eql(u32, &cell, &source.cell)) return .none;
        }
        if (self.missing) |missing| if (std.mem.eql(u32, &cell, &missing)) return null;
        return self.blocks.get(cell) orelse .none;
    }

    fn reader(self: *OrderFixture) rules.Reader {
        return .{ .layout = &self.layout, .context = self, .block_at = read };
    }

    fn claimedReader(self: *OrderFixture) rules.Reader {
        var result = self.reader();
        result.support_air = .{ .context = self, .contains = claimed, .quarry_at = quarryAt };
        return result;
    }

    fn claimed(raw: *const anyopaque, cell: geometry.Cell) ?bool {
        return (quarryAt(raw, cell) catch return null) != null;
    }

    fn quarryAt(raw: *const anyopaque, cell: geometry.Cell) error{MissingData}!?geometry.Bounds {
        const self: *const OrderFixture = @ptrCast(@alignCast(raw));
        if (self.candidate.contains(self.layout.size_in_blocks[0], cell)) return self.candidate;
        return if (self.zones.recordAt(cell)) |record| record.bounds else null;
    }

    fn enumerate(self: *OrderFixture, removed: u64, result: *Orders) !void {
        self.removed = removed;
        defer self.removed = removed;
        result.prefixes += 1;
        for (self.sources.items, 0..) |source, index| {
            if (!source.constructed or removed & bit(index) != 0) continue;
            var validator: rules.Validator = .{ .allocator = std.testing.allocator, .reader = self.reader() };
            defer validator.deinit();
            if (validator.checkExisting(.{ source.cell[0], source.cell[1], source.cell[2] }) != null) result.safe = false;
            try std.testing.expect(!validator.allocation_failed);
        }
        var terminal = true;
        for (self.sources.items, 0..) |source, index| {
            if (removed & bit(index) != 0) continue;
            terminal = false;
            const eligible = for (self.sources.items, 0..) |peer, peer_index| {
                if (peer.owner == source.owner and peer.cell[2] > source.cell[2] and removed & bit(peer_index) == 0) break false;
            } else true;
            if (eligible) try self.enumerate(removed | bit(index), result);
        }
        if (terminal) result.complete += 1;
    }

    fn expectAgreement(self: *OrderFixture, expected: bool) !Orders {
        return self.expectRemainingAgreement(0, expected);
    }

    fn expectRemainingAgreement(self: *OrderFixture, removed: u64, expected: bool) !Orders {
        self.removed = removed;
        var dependencies: Dependencies = .empty;
        defer dependencies.deinit(std.testing.allocator);
        var view: View = .{ .allocator = std.testing.allocator, .physical = self.reader(), .blueprints = &self.blueprints, .zones = &self.zones, .candidate = self.candidate, .dependencies = &dependencies, .limits = .{} };
        var admitted = true;
        for (self.sources.items, 0..) |source, index| {
            if (removed & bit(index) != 0) continue;
            const own_bounds = if (source.owner == 0) self.candidate else self.zones.get(source.owner).?.bounds;
            if (source.constructed and try view.checkInternal(source.cell, own_bounds) != null) admitted = false;
        }
        var orders: Orders = .{};
        try self.enumerate(removed, &orders);
        try std.testing.expectEqual(expected, admitted);
        try std.testing.expectEqual(admitted, orders.safe);
        try std.testing.expect(orders.complete > 0);
        return orders;
    }
};

fn manualHoleFixture(case: usize, internal: bool) !OrderFixture {
    var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, if (internal) 69 else 70 }, .size = .{ 3, 1, if (internal) 3 else 2 } } };
    errdefer fixture.deinit();
    for (40..43) |x| try fixture.put(.{ @intCast(x), 40, 69 }, .limestone, false);
    try fixture.put(.{ 40, 40, 70 }, .planks, true);
    try fixture.put(.{ 41, 40, 70 }, .planks, true);
    try fixture.put(.{ 40, 40, 71 }, .metal_ore, false);
    if (case >= 2) {
        if (case == 3) try fixture.otherQuarry(.{ .min = .{ 39, 40, 69 }, .size = .{ 1, 1, 2 } });
        try fixture.put(.{ 39, 40, 69 }, .limestone, false);
        try fixture.put(.{ 39, 40, 70 }, .planks, case == 3);
    }
    return fixture;
}

/// Inject the real edit entry point from world tests without importing world
/// back into its shared support module. Every fixture remains fully known.
pub const Testing = if (@import("builtin").is_test) struct {
    pub fn expectRemovalAgreement(comptime validate: anytype) !void {
        for ([_]bool{ false, true }) |internal| for (0..4) |case| {
            var fixture = try manualHoleFixture(case, internal);
            defer fixture.deinit();
            var roots: std.ArrayList(rules.Cell) = .empty;
            defer roots.deinit(std.testing.allocator);
            for (fixture.sources.items) |source| if (source.constructed) {
                try roots.append(std.testing.allocator, .{ source.cell[0], source.cell[1], source.cell[2] });
            };
            const edited: geometry.Cell = .{ if (case == 0) 42 else 40, 40, 69 };
            // Immediate physical support passes even in the unsafe cases: the
            // same-layer peer can support the root until that peer is mined.
            try std.testing.expect(try validate(fixture.reader(), roots.items, edited));
            const accepted = try validate(fixture.claimedReader(), roots.items, edited);
            const removed = if (internal) OrderFixture.bit(if (case == 0) 2 else 0) else removed: {
                try std.testing.expect(fixture.blocks.remove(edited));
                break :removed 0;
            };
            const orders = try fixture.expectRemainingAgreement(removed, case == 0 or case == 2);
            try std.testing.expectEqual(orders.safe, accepted);
        };
    }
} else struct {};

test "quarry removal orders least-support proof agrees with all schedules after manual lower holes" {
    for (0..3) |case| {
        var fixture = try manualHoleFixture(case, true);
        defer fixture.deinit();
        // X=42 is a harmless hole; X=40 removes a root's own lower support.
        // The remaining schedules start with the occupied upper layer and may
        // remove either plank first, independently of extraction phase timing.
        const removed = OrderFixture.bit(if (case == 0) 2 else 0);
        const orders = try fixture.expectRemainingAgreement(removed, case != 1);
        try std.testing.expectEqual(@as(usize, 4), orders.complete);
    }
}

test "quarry intermediate support agrees with every small same-layer and lower-foundation order" {
    for ([_]rules.BlockType{ .dirt, .sand, .tree_trunk, .planks, .crushed_stone, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive, .pallet, .toolbox, .metal_ore, .limestone, .clay, .coal, .cement, .plain_concrete, .basket }) |material| {
        var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 69 }, .size = .{ 2, 1, 2 } } };
        defer fixture.deinit();
        // Both bottom cells remain until every top cell is physically gone.
        // Placed raw rock retains its actual single-cell foundation semantics.
        for (67..70) |z| for (39..42) |y| for (39..43) |x| {
            try fixture.put(.{ @intCast(x), @intCast(y), @intCast(z) }, .limestone, true);
        };
        try fixture.put(.{ 40, 40, 70 }, material, true);
        try fixture.put(.{ 41, 40, 70 }, material, true);
        const orders = try fixture.expectAgreement(true);
        try std.testing.expectEqual(@as(usize, 4), orders.complete);
    }
}

test "quarry intermediate support rejects a same-layer bridge after an upper physical removal" {
    var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 70 }, .size = .{ 2, 1, 2 } } };
    defer fixture.deinit();
    try fixture.put(.{ 41, 40, 69 }, .limestone, false);
    try fixture.put(.{ 40, 40, 70 }, .planks, true);
    try fixture.put(.{ 41, 40, 70 }, .planks, true);
    try fixture.put(.{ 40, 40, 71 }, .metal_ore, false);
    const orders = try fixture.expectAgreement(false);
    try std.testing.expectEqual(@as(usize, 2), orders.complete);
}

test "quarry intermediate support exempts natural geology and accepts an internal pallet on external stone" {
    var natural: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 69 }, .size = .{ 2, 1, 2 } } };
    defer natural.deinit();
    for ([_]geometry.Cell{ .{ 40, 40, 69 }, .{ 41, 40, 69 }, .{ 40, 40, 70 }, .{ 41, 40, 70 } }, [_]rules.BlockType{ .stone, .sand, .dirt, .coal }) |cell, material| try natural.put(cell, material, false);
    _ = try natural.expectAgreement(true);

    var pallet: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 70 }, .size = .{ 1, 1, 1 } } };
    defer pallet.deinit();
    try pallet.put(.{ 40, 40, 69 }, .stone, false);
    try pallet.put(.{ 40, 40, 70 }, .pallet, true);
    _ = try pallet.expectAgreement(true);
}

test "quarry intermediate support rejects a tempting bridge side in another claim" {
    var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 70 }, .size = .{ 1, 1, 1 } } };
    defer fixture.deinit();
    try fixture.otherQuarry(.{ .min = .{ 41, 40, 69 }, .size = .{ 1, 1, 2 } });
    for ([_]geometry.Cell{ .{ 39, 40, 69 }, .{ 39, 40, 70 }, .{ 41, 40, 69 }, .{ 41, 40, 70 } }) |cell| try fixture.put(cell, .limestone, false);
    try fixture.put(.{ 40, 40, 70 }, .crushed_stone, true);
    _ = try fixture.expectAgreement(false);
}

test "quarry intermediate support retains an independent bridge when another claim lengthens a crushed column" {
    var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 71 }, .size = .{ 1, 1, 1 } } };
    defer fixture.deinit();
    try fixture.otherQuarry(.{ .min = .{ 40, 40, 64 }, .size = .{ 1, 1, 6 } });
    try fixture.put(.{ 40, 40, 63 }, .limestone, false);
    for (64..70) |z| try fixture.put(.{ 40, 40, @intCast(z) }, .crushed_stone, true);
    for ([_]geometry.Cell{ .{ 39, 40, 69 }, .{ 39, 40, 70 }, .{ 41, 40, 69 }, .{ 41, 40, 70 } }) |cell| try fixture.put(cell, .limestone, false);
    try fixture.put(.{ 40, 40, 70 }, .crushed_stone, true);
    try fixture.put(.{ 40, 40, 71 }, .crushed_stone, true);
    const orders = try fixture.expectAgreement(true);
    try std.testing.expectEqual(@as(usize, 7), orders.complete);
}

test "quarry intermediate support enumerates three quarry layers independently" {
    var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 71 }, .size = .{ 1, 1, 1 } } };
    defer fixture.deinit();
    try fixture.otherQuarry(.{ .min = .{ 42, 40, 68 }, .size = .{ 1, 1, 2 } });
    try fixture.otherQuarry(.{ .min = .{ 44, 40, 72 }, .size = .{ 1, 1, 2 } });
    try fixture.put(.{ 40, 40, 70 }, .stone, false);
    try fixture.put(.{ 40, 40, 71 }, .pallet, true);
    for ([_]geometry.Cell{ .{ 42, 40, 68 }, .{ 42, 40, 69 }, .{ 44, 40, 72 }, .{ 44, 40, 73 } }) |cell| try fixture.put(cell, .limestone, false);
    const orders = try fixture.expectAgreement(true);
    try std.testing.expectEqual(@as(usize, 30), orders.complete);
}

test "quarry neighboring support preserves an older pallet until it is mined" {
    for ([_]bool{ false, true }) |survives| {
        var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 69 }, .size = .{ 1, 1, 1 } } };
        defer fixture.deinit();
        try fixture.otherQuarry(.{ .min = .{ 40, 40, 70 }, .size = .{ 1, 1, 1 } });
        try fixture.put(.{ 40, 40, 69 }, .stone, false);
        if (survives) try fixture.put(.{ 40, 40, 70 }, .pallet, true);
        const orders = try fixture.expectAgreement(!survives);
        try std.testing.expectEqual(@as(usize, if (survives) 2 else 1), orders.complete);
    }
}

test "quarry neighboring support masks older same-layer peers and permits an independent route" {
    for ([_]bool{ false, true }) |alternative| {
        var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 69 }, .size = .{ 1, 1, 1 } } };
        defer fixture.deinit();
        try fixture.otherQuarry(.{ .min = .{ 40, 40, 70 }, .size = .{ 2, 1, 2 } });
        for ([_]geometry.Cell{ .{ 40, 40, 69 }, .{ 41, 40, 69 } }) |cell| try fixture.put(cell, .limestone, false);
        for ([_]geometry.Cell{ .{ 40, 40, 70 }, .{ 41, 40, 70 } }) |cell| try fixture.put(cell, .planks, true);
        try fixture.put(.{ 40, 40, 71 }, .metal_ore, false);
        if (alternative) {
            try fixture.put(.{ 39, 40, 69 }, .limestone, false);
            try fixture.put(.{ 39, 40, 70 }, .planks, true);
        }
        const orders = try fixture.expectAgreement(alternative);
        try std.testing.expectEqual(@as(usize, 8), orders.complete);
    }
}

test "quarry neighboring support retains an older root's lower quarry cells" {
    var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 41, 40, 69 }, .size = .{ 1, 1, 1 } } };
    defer fixture.deinit();
    try fixture.otherQuarry(.{ .min = .{ 40, 40, 69 }, .size = .{ 1, 1, 2 } });
    try fixture.put(.{ 40, 40, 69 }, .limestone, true);
    try fixture.put(.{ 40, 40, 70 }, .pallet, true);
    try fixture.put(.{ 41, 40, 69 }, .limestone, false);
    const orders = try fixture.expectAgreement(true);
    try std.testing.expectEqual(@as(usize, 3), orders.complete);
}

test "quarry neighboring support handles independently emptied claims and an independent crushed bridge" {
    for ([_]bool{ false, true }) |alternative| {
        var fixture: OrderFixture = .{ .candidate = .{ .min = .{ 40, 40, 69 }, .size = .{ 1, 1, 1 } } };
        defer fixture.deinit();
        try fixture.otherQuarry(.{ .min = .{ 40, 40, 70 }, .size = .{ 1, 1, 1 } });
        try fixture.otherQuarry(.{ .min = .{ 41, 40, 69 }, .size = .{ 1, 1, 2 } });
        for ([_]geometry.Cell{ .{ 40, 40, 69 }, .{ 39, 40, 69 }, .{ 39, 40, 70 }, .{ 41, 40, 69 }, .{ 41, 40, 70 } }) |cell| try fixture.put(cell, .limestone, false);
        try fixture.put(.{ 40, 40, 70 }, .crushed_stone, true);
        if (alternative) for ([_]geometry.Cell{ .{ 40, 39, 69 }, .{ 40, 39, 70 }, .{ 40, 41, 69 }, .{ 40, 41, 70 } }) |cell| try fixture.put(cell, .limestone, false);
        const orders = try fixture.expectAgreement(alternative);
        try std.testing.expectEqual(@as(usize, 12), orders.complete);
    }
}

test "quarry support evidence preserves hidden missing and clipped routes in candidate neighboring and external proofs" {
    const Case = enum { missing, clipped, both };
    const Scope = enum { candidate, neighboring, external };
    for (std.enums.values(Case)) |case| for (std.enums.values(Scope)) |scope| {
        const root: geometry.Cell = .{ 40, 40, if (case == .missing) 71 else 98 };
        const source: geometry.Cell = .{ 40, 40, 70 };
        var fixture: OrderFixture = .{ .candidate = .{ .min = switch (scope) {
            .candidate => root,
            .neighboring => .{ 60, 60, 70 },
            .external => source,
        }, .size = .{ 1, 1, 1 } }, .missing = switch (case) {
            .missing => .{ 39, 39, 69 },
            .clipped => null,
            .both => .{ 39, 39, 70 },
        } };
        defer fixture.deinit();
        if (scope == .neighboring) try fixture.otherQuarry(.{ .min = root, .size = .{ 1, 1, 1 } });
        try fixture.put(source, .dirt, false);
        for (71..root[2]) |z| try fixture.put(.{ 40, 40, @intCast(z) }, .tree_trunk, false);
        try fixture.put(root, .planks, true);
        {
            var raw: rules.Validator = .{ .allocator = std.testing.allocator, .reader = fixture.reader() };
            defer raw.deinit();
            const formatted = raw.checkExisting(.{ root[0], root[1], root[2] }).?;
            // An ordinary material diagnostic can hide unresolved alternatives.
            try std.testing.expectEqual(rules.Reason.earth_requires_stable_platform, formatted.reason);
            try std.testing.expect(!raw.check_complete);
            if (case == .both) try std.testing.expect(raw.missing != null and raw.outside != null);
        }
        var dependencies: Dependencies = .empty;
        defer dependencies.deinit(std.testing.allocator);
        var view: View = .{ .allocator = std.testing.allocator, .physical = fixture.reader(), .blueprints = &fixture.blueprints, .zones = &fixture.zones, .candidate = fixture.candidate, .dependencies = &dependencies, .limits = .{} };
        const rejected = try if (scope == .external) view.check(root) else view.checkInternal(root, if (scope == .neighboring) fixture.zones.get(1).?.bounds else fixture.candidate);
        try std.testing.expect(rejected != null);
        try std.testing.expectEqual(if (case == .clipped) rules.Reason.support_search_limit else .missing_data, rejected.?.reason);
        try std.testing.expectEqual(@as(usize, if (scope == .external) 2 else 1), view.checks);
    };
}

test "quarry support evidence normalizes a clipped crushed bridge below an incompatible floor" {
    const root: geometry.Cell = .{ 40, 40, 100 };
    var fixture: OrderFixture = .{ .candidate = .{ .min = root, .size = .{ 1, 1, 1 } } };
    defer fixture.deinit();
    try fixture.put(.{ 40, 40, 99 }, .planks, false);
    var cell = root;
    for (0..32) |index| {
        const axis = index % 2;
        try fixture.put(cell, .crushed_stone, true);
        var side = cell;
        side[axis] -= 1;
        try fixture.put(side, .limestone, false);
        side[2] -= 1;
        try fixture.put(side, .limestone, false);
        cell[axis] += 1;
        try fixture.put(cell, .crushed_stone, false);
        cell[2] -= 1;
    }
    try fixture.put(cell, .limestone, false);
    {
        var raw: rules.Validator = .{ .allocator = std.testing.allocator, .reader = fixture.reader() };
        defer raw.deinit();
        try std.testing.expectEqual(rules.Reason.incompatible_support, raw.checkExisting(.{ root[0], root[1], root[2] }).?.reason);
        try std.testing.expect(!raw.check_complete and raw.outside != null);
    }
    var dependencies: Dependencies = .empty;
    defer dependencies.deinit(std.testing.allocator);
    var view: View = .{ .allocator = std.testing.allocator, .physical = fixture.reader(), .blueprints = &fixture.blueprints, .zones = &fixture.zones, .candidate = fixture.candidate, .dependencies = &dependencies, .limits = .{} };
    for ([_]rules.BlockType{ .planks, .none }) |floor| {
        try fixture.put(.{ 40, 40, 99 }, floor, false);
        try std.testing.expectEqual(rules.Reason.support_search_limit, (try view.checkInternal(root, fixture.candidate)).?.reason);
    }
    try fixture.put(.{ 40, 40, 99 }, .planks, false);
    try fixture.put(.{ 42, 42, 96 }, .limestone, false);
    // A complete independent route still passes when unused alternatives clip.
    try std.testing.expectEqual(null, try view.checkInternal(root, fixture.candidate));
}
