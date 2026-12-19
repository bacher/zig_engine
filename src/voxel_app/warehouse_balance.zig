//! Pure warehouse redistribution policy and a disposable geometry index. Stock,
//! promises and retained pair directions belong to the simulation state.
const std = @import("std");
const food = @import("food.zig");
const geometry = @import("supply_geometry.zig");
const layout = @import("warehouse_layout.zig");
pub const Identity = @import("construction_state.zig").Identity;
pub const BlockType = @import("engine").voxel_chunk.BlockType;
pub const Geometry = layout.Geometry;
pub const Center = geometry.Center;
pub const range_squared: u128 = 4 * geometry.warehouse_range_metres * geometry.warehouse_range_metres;

/// A completed, generation-bound normal-neighbor examination. The executor
/// carries the exact registration pair into bounded admission.
pub const NeighborProof = struct { source: Identity, destination: Identity, generation: u64 };

pub const Role = enum(u8) {
    normal = 0,
    requesting = 1,
    providing = 2,
    _,

    pub fn isValid(self: Role) bool {
        return switch (self) {
            .normal, .requesting, .providing => true,
            else => false,
        };
    }
};

pub fn directionAllowed(source: Role, destination: Role) bool {
    return (source == .normal or source == .providing) and
        (destination == .normal or destination == .requesting);
}

/// All inputs that can change neighbor eligibility. Stock and accepted incoming
/// deliberately do not occur here, so ordinary cargo edits leave the index intact.
pub const Node = struct {
    identity: Identity,
    geometry: Geometry,
    material: BlockType,
    role: Role,
    active: u8,
    enabled: bool,

    pub fn fromRecord(record: anytype) Node {
        return .{
            .identity = record.identity,
            .geometry = record.geometry,
            .material = record.material,
            .role = @fromBackingInt(@intCast(@backingInt(record.role))),
            .active = record.active,
            .enabled = record.enabled,
        };
    }
};

pub fn identityLess(a: Identity, b: Identity) bool {
    if (a.world_session != b.world_session) return a.world_session < b.world_session;
    if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
    if (a.id != b.id) return a.id < b.id;
    return a.lifetime < b.lifetime;
}

pub fn relayCapable(node: Node) bool {
    return node.enabled and node.role == .normal and node.active > 0;
}

pub fn distanceSquared(world_width: u32, a: Geometry, c: Geometry) u128 {
    return geometry.distanceSquared(world_width, geometry.warehouseCenter(world_width, a), geometry.warehouseCenter(world_width, c));
}

pub fn inRange(world_width: u32, a: Geometry, c: Geometry) bool {
    return distanceSquared(world_width, a, c) <= range_squared;
}

/// Directional eligibility before the normal-neighbor restriction. Receiving
/// requires active room; a source with no active pallets can drain physical stock.
pub fn eligiblePair(world_width: u32, source: Node, destination: Node) bool {
    return !source.identity.eql(destination.identity) and source.enabled and destination.enabled and
        source.material == destination.material and directionAllowed(source.role, destination.role) and
        destination.active > 0 and inRange(world_width, source.geometry, destination.geometry);
}

/// Retained hysteresis directions only exist between relay-capable normal nodes.
pub fn eligibleNormalPair(world_width: u32, a: Node, c: Node) bool {
    return relayCapable(a) and relayCapable(c) and eligiblePair(world_width, a, c);
}

/// Exact R3 geometry, independent of any previously pruned edges. Distances are
/// half-metre integers squared. After checking both strictly shorter legs,
/// sqrt(p)+sqrt(q) <= 5/4 sqrt(r) becomes
/// (25r-16p-16q)^2 >= 1024pq with a nonnegative left base.
/// r <= 10,000^2 bounds every product well within u128.
pub fn relaySuppresses(world_width: u32, a: Geometry, c: Geometry, b: Geometry) bool {
    const r = distanceSquared(world_width, a, c);
    if (r > range_squared) return false;
    const p = distanceSquared(world_width, a, b);
    const q = distanceSquared(world_width, b, c);
    if (p >= r or q >= r) return false;
    const base = 25 * r;
    const legs = 16 * (p + q);
    if (base < legs) return false;
    const excess = base - legs;
    return excess * excess >= 1024 * p * q;
}

/// One witness is a bounded unit of topology work. Newly eligible relays can
/// invalidate retained pairs with this call; no graph rebuild is necessary.
pub fn suppresses(world_width: u32, a: Node, c: Node, b: Node) bool {
    return relayCapable(b) and b.material == a.material and a.material == c.material and
        !b.identity.eql(a.identity) and !b.identity.eql(c.identity) and
        relaySuppresses(world_width, a.geometry, c.geometry, b.geometry);
}

/// Small full-input oracle. Every eligible B is tested even when A-B or B-C was
/// removed by a different witness. This also supports a zero-active normal source.
pub fn normalNeighbors(world_width: u32, a: Node, c: Node, nodes: []const Node) bool {
    if (a.role != .normal or c.role != .normal or !eligiblePair(world_width, a, c)) return false;
    for (nodes) |b| if (suppresses(world_width, a, c, b)) return false;
    return true;
}

pub fn normalNeighborsRecords(world_width: u32, a: Node, c: Node, records: anytype) bool {
    if (a.role != .normal or c.role != .normal or !eligiblePair(world_width, a, c)) return false;
    for (records) |b| if (suppresses(world_width, a, c, Node.fromRecord(b))) return false;
    return true;
}

pub const Fill = struct {
    stock: u16,
    incoming: u16 = 0,
    active: u8,
    /// Existing admission room, including physical refund holds and buffer.
    room: u16,

    pub fn fromRecord(record: anytype) Fill {
        return .{ .stock = record.stock, .incoming = record.incoming, .active = record.active, .room = record.admissionRoom() };
    }

    pub fn projected(self: Fill) u32 {
        return @as(u32, self.stock) + self.incoming;
    }

    pub fn target(self: Fill) u16 {
        return @as(u16, self.active) * 4;
    }
};

/// Cross multiplication compares actual fractions, without rounding or a cap.
/// Callers must exclude zero-active nodes before comparing fractions.
pub fn compareFill(a: Fill, b: Fill) std.math.Order {
    std.debug.assert(a.active > 0 and b.active > 0);
    return std.math.order(@as(u64, a.projected()) * b.target(), @as(u64, b.projected()) * a.target());
}

pub fn directedDeficit(destination: Fill) u16 {
    return @intCast(destination.target() -| destination.projected());
}

pub fn canDirectedSend(source: Fill, destination: Fill) bool {
    return source.stock > 0 and destination.room > 0 and directedDeficit(destination) > 0;
}

/// The caller chooses one orientation of a persisted pair direction. Idle may
/// become active only after successful acceptance, never merely by checking.
pub const Activity = enum { idle, active };
pub const Decision = struct {
    may_dispatch: bool,
    retained: Activity,
    after_dispatch: Activity,
};

fn gapNumerator(source: anytype, destination: @TypeOf(source)) i64 {
    return @as(i64, source.projected()) * destination.target() - @as(i64, destination.projected()) * source.target();
}

fn abovePoints(gap: i64, source: anytype, destination: @TypeOf(source), points: u8) bool {
    return 100 * gap > @as(i64, points) * source.target() * destination.target();
}

/// Exact R4-R6 one-block policy. The oriented gap uses C+I; availability uses
/// only physical C. No stock, no room, or an indivisible imbalance leaves an
/// active direction intact above its stop boundary.
pub fn check(source: Fill, destination: Fill, activity: Activity) Decision {
    if (destination.active == 0) return .{ .may_dispatch = false, .retained = .idle, .after_dispatch = .idle };
    if (source.active == 0) return .{ .may_dispatch = source.stock > 0 and destination.room > 0, .retained = .idle, .after_dispatch = .idle };
    const gap = gapNumerator(source, destination);
    const retained: Activity = if (activity == .active and abovePoints(gap, source, destination, 5)) .active else .idle;
    const above_threshold = abovePoints(gap, source, destination, if (retained == .active) 5 else 10);
    const after_gap = gap - @as(i64, source.target()) - destination.target();
    const improves = @abs(after_gap) < @abs(gap);
    const may_dispatch = above_threshold and improves and source.stock > 0 and destination.room > 0;
    return .{
        .may_dispatch = may_dispatch,
        .retained = retained,
        .after_dispatch = if (may_dispatch) (if (abovePoints(after_gap, source, destination, 5)) .active else .idle) else retained,
    };
}

pub const FoodFill = struct {
    stock: u32,
    incoming: u32,
    active: u8,

    pub fn fromRecord(record: anytype) FoodFill {
        return .{ .stock = record.food_stock.units.count(), .incoming = record.food_incoming.count(), .active = record.active };
    }

    fn projected(self: FoodFill) u32 {
        return self.stock + self.incoming;
    }

    fn target(self: FoodFill) u32 {
        return @as(u32, self.active) * 4 * food.units_per_crate;
    }
};

pub fn compareFoodFill(a: FoodFill, b: FoodFill) std.math.Order {
    std.debug.assert(a.active > 0 and b.active > 0);
    return std.math.order(gapNumerator(a, b), 0);
}

pub fn activeFoodDirection(source: FoodFill, destination: FoodFill) bool {
    return source.active > 0 and destination.active > 0 and
        abovePoints(gapNumerator(source, destination), source, destination, 5);
}

/// Follow lazy spoilage to the requested time. Once the direction has reached
/// its stop threshold, a later gap alone cannot reactivate it.
pub fn activeFoodDirectionAt(source: anytype, destination: @TypeOf(source), at: food.Tick) bool {
    var tick: u64 = @max(@backingInt(source.food_stock.settled_tick), @backingInt(destination.food_stock.settled_tick));
    var from_stock = source.food_stock.project(@fromBackingInt(tick));
    var to_stock = destination.food_stock.project(@fromBackingInt(tick));
    var from = FoodFill.fromRecord(source);
    var to = FoodFill.fromRecord(destination);
    while (true) {
        from.stock = from_stock.units.count();
        to.stock = to_stock.units.count();
        if (!activeFoodDirection(from, to)) return false;
        if (tick >= @backingInt(at) or (from.stock == 0 and to.stock == 0)) return true;
        tick += 1;
        from_stock = from_stock.project(@fromBackingInt(tick));
        to_stock = to_stock.project(@fromBackingInt(tick));
    }
}

pub fn canBalanceFood(source: FoodFill, destination: FoodFill, activity: Activity) bool {
    if (destination.active == 0 or source.stock == 0) return false;
    if (source.active == 0) return true;
    return abovePoints(gapNumerator(source, destination), source, destination, if (activity == .active) 5 else 10);
}

pub fn improvesFoodBalance(source: FoodFill, destination: FoodFill, next_source: FoodFill, next_destination: FoodFill) bool {
    if (source.active == 0) return true;
    return @abs(gapNumerator(next_source, next_destination)) < @abs(gapNumerator(source, destination));
}

pub fn destinationPriority(source: Role, destination: Role) ?u8 {
    if (!directionAllowed(source, destination)) return null;
    return if (destination == .requesting) 0 else 1;
}

pub fn sourcePriority(destination: Role, source: Role) ?u8 {
    if (!directionAllowed(source, destination)) return null;
    return if (destination == .normal and source == .normal) 1 else 0;
}

pub const Offer = struct { node: Node, fill: Fill };

/// Compare known ready destinations. Requesters retain role priority; a
/// zero-active normal source drains first to the lowest normal fill fraction.
pub fn destinationLess(world_width: u32, source: Node, a: Offer, b: Offer) bool {
    const ap = destinationPriority(source.role, a.node.role) orelse std.math.maxInt(u8);
    const bp = destinationPriority(source.role, b.node.role) orelse std.math.maxInt(u8);
    if (ap != bp) return ap < bp;
    if (source.role == .normal and source.active == 0 and a.node.role == .normal and b.node.role == .normal) {
        const order = compareFill(a.fill, b.fill);
        if (order != .eq) return order == .lt;
    }
    return nearer(world_width, source.geometry, a.node, b.node);
}

/// A requester has no source-role preference. A normal receiver prefers a
/// ready providing source; equal priorities use center distance and identity.
pub fn sourceLess(world_width: u32, destination: Node, a: Node, b: Node) bool {
    const ap = sourcePriority(destination.role, a.role) orelse std.math.maxInt(u8);
    const bp = sourcePriority(destination.role, b.role) orelse std.math.maxInt(u8);
    if (ap != bp) return ap < bp;
    return nearer(world_width, destination.geometry, a, b);
}

fn nearer(world_width: u32, origin: Geometry, a: Node, b: Node) bool {
    const ad = distanceSquared(world_width, origin, a.geometry);
    const bd = distanceSquared(world_width, origin, b.geometry);
    return ad < bd or (ad == bd and identityLess(a.identity, b.identity));
}

const Span = struct { first: usize = 0, end: usize = 0 };
const Spans = struct {
    values: [2]Span = .{ .{}, .{} },

    fn count(self: Spans) usize {
        return self.values[0].end - self.values[0].first + self.values[1].end - self.values[1].first;
    }
};

const Order = struct {
    world_width: u32,
    axis: usize,

    fn coordinate(self: Order, node: Node) i64 {
        return geometry.warehouseCenter(self.world_width, node.geometry)[self.axis];
    }

    fn less(self: Order, a: Node, b: Node) bool {
        const ac = self.coordinate(a);
        const bc = self.coordinate(b);
        return ac < bc or (ac == bc and identityLess(a.identity, b.identity));
    }

    fn bound(self: Order, nodes: []const Node, limit: i64, upper: bool) usize {
        var first: usize = 0;
        var end = nodes.len;
        while (first < end) {
            const mid = first + (end - first) / 2;
            const value = self.coordinate(nodes[mid]);
            if (value < limit or (upper and value == limit)) first = mid + 1 else end = mid;
        }
        return first;
    }

    fn span(self: Order, nodes: []const Node, low: i64, high: i64) Span {
        return .{ .first = self.bound(nodes, low, false), .end = self.bound(nodes, high, true) };
    }
};

/// Three sorted center projections accelerate both dense short-edge witnesses
/// and sparse 5 km discovery. Queries use the narrowest slab, then exact sphere
/// tests. Each incremental step examines at most one node; no dense adjacency
/// matrix or pruned-edge dependency is retained. Topology edits update O(N)
/// contiguous elements; stock edits perform no index work.
pub const Index = struct {
    world_width: u32 = 0,
    by_axis: [3]std.ArrayList(Node) = .{ .empty, .empty, .empty },
    /// Invalidates borrowed queries if configuration changes during a batch.
    generation: u64 = 0,
    /// Center-only readers revalidate eligibility in the inventory owner.
    center_generation: u64 = 0,

    pub fn init(world_width: u32) Index {
        return .{ .world_width = world_width };
    }

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        for (&self.by_axis) |*axis| axis.deinit(allocator);
        self.* = .{};
    }

    pub fn estimatedOwnedBytes(self: Index) usize {
        var result: usize = 0;
        for (self.by_axis) |axis| result += axis.capacity * @sizeOf(Node);
        return result;
    }

    /// Borrowed-image validation owns exactly three contiguous Node arrays.
    pub fn memoryBound(warehouse_count: usize) !usize {
        return std.math.mul(usize, warehouse_count, 3 * @sizeOf(Node));
    }

    /// Reopen can feed records directly, Nodes, or sorted validation entries
    /// with a `.record` field. No temporary stock or identity map is necessary.
    pub fn rebuildBorrowed(self: *Index, allocator: std.mem.Allocator, world_width: u32, records: anytype) !void {
        var replacement = Index.init(world_width);
        errdefer replacement.deinit(allocator);
        for (&replacement.by_axis) |*axis| try axis.ensureTotalCapacityPrecise(allocator, records.len);
        for (records) |entry| {
            const record = if (@hasField(@TypeOf(entry), "record")) entry.record else entry;
            for (&replacement.by_axis) |*axis| axis.appendAssumeCapacity(Node.fromRecord(record));
        }
        for (&replacement.by_axis, 0..) |*axis, number| std.mem.sort(Node, axis.items, Order{ .world_width = world_width, .axis = number }, Order.less);
        replacement.generation = self.generation +% 1;
        replacement.center_generation = self.center_generation +% 1;
        self.deinit(allocator);
        self.* = replacement;
    }

    pub fn rebuild(self: *Index, allocator: std.mem.Allocator, world_width: u32, records: anytype) !void {
        var replacement = Index.init(world_width);
        errdefer replacement.deinit(allocator);
        for (&replacement.by_axis) |*axis| try axis.ensureTotalCapacityPrecise(allocator, records.count());
        var iterator = records.valueIterator();
        while (iterator.next()) |record| for (&replacement.by_axis) |*axis| axis.appendAssumeCapacity(Node.fromRecord(record.*));
        for (&replacement.by_axis, 0..) |*axis, number| std.mem.sort(Node, axis.items, Order{ .world_width = world_width, .axis = number }, Order.less);
        replacement.generation = self.generation +% 1;
        replacement.center_generation = self.center_generation +% 1;
        self.deinit(allocator);
        self.* = replacement;
    }

    pub fn insert(self: *Index, allocator: std.mem.Allocator, node: Node) !void {
        for (self.by_axis[0].items) |existing| if (existing.identity.eql(node.identity)) return error.DuplicateRegistration;
        // Reserve all three copies before publishing any of them.
        // Even failed growth may have reallocated an earlier axis, invalidating
        // a paused query's borrowed slice without publishing a new warehouse.
        self.generation +%= 1;
        self.center_generation +%= 1;
        for (&self.by_axis) |*axis| try axis.ensureUnusedCapacity(allocator, 1);
        for (&self.by_axis, 0..) |*axis, number| {
            const order: Order = .{ .world_width = self.world_width, .axis = number };
            var slot: usize = 0;
            while (slot < axis.items.len and order.less(axis.items[slot], node)) : (slot += 1) {}
            axis.insertAssumeCapacity(slot, node);
        }
    }

    pub fn changed(self: *Index, node: Node) void {
        var geometry_changed = false;
        for (&self.by_axis, 0..) |*axis, number| {
            const order: Order = .{ .world_width = self.world_width, .axis = number };
            var slot: usize = 0;
            while (slot < axis.items.len and !axis.items[slot].identity.eql(node.identity)) : (slot += 1) {}
            std.debug.assert(slot < axis.items.len);
            geometry_changed = geometry_changed or !std.meta.eql(axis.items[slot].geometry, node.geometry);
            axis.items[slot] = node;
            while (slot > 0 and order.less(axis.items[slot], axis.items[slot - 1])) : (slot -= 1) std.mem.swap(Node, &axis.items[slot], &axis.items[slot - 1]);
            while (slot + 1 < axis.items.len and order.less(axis.items[slot + 1], axis.items[slot])) : (slot += 1) std.mem.swap(Node, &axis.items[slot], &axis.items[slot + 1]);
        }
        self.generation +%= 1;
        if (geometry_changed) self.center_generation +%= 1;
    }

    pub fn remove(self: *Index, identity: Identity) bool {
        var found = false;
        for (&self.by_axis) |*axis| {
            for (axis.items, 0..) |node, slot| {
                if (!node.identity.eql(identity)) continue;
                _ = axis.orderedRemove(slot);
                found = true;
                break;
            }
        }
        if (found) {
            self.generation +%= 1;
            self.center_generation +%= 1;
        }
        return found;
    }

    fn spans(self: *const Index, axis: usize, center: Center, radius: i64) Spans {
        const order: Order = .{ .world_width = self.world_width, .axis = axis };
        const nodes = self.by_axis[axis].items;
        const low = center[axis] - radius;
        const high = center[axis] + radius;
        if (axis != 0) return .{ .values = .{ order.span(nodes, low, high), .{} } };
        const period = 2 * @as(i64, self.world_width);
        if (2 * radius >= period) return .{ .values = .{ .{ .end = nodes.len }, .{} } };
        if (low < 0) return .{ .values = .{ order.span(nodes, 0, high), order.span(nodes, period + low, period - 1) } };
        if (high >= period) return .{ .values = .{ order.span(nodes, 0, high - period), order.span(nodes, low, period - 1) } };
        return .{ .values = .{ order.span(nodes, low, high), .{} } };
    }

    pub fn query(self: *const Index, center: Center, radius_squared: u128) Query {
        const root = std.math.sqrt(radius_squared);
        const radius: i64 = @intCast(root + @intFromBool(@as(u128, root) * root != radius_squared));
        var axis: usize = 0;
        var selected = self.spans(0, center, radius);
        for (1..3) |number| {
            const candidate = self.spans(number, center, radius);
            if (candidate.count() < selected.count()) {
                selected = candidate;
                axis = number;
            }
        }
        return .{ .index = self, .generation = self.generation, .nodes = self.by_axis[axis].items, .spans = selected, .cursor = selected.values[0].first, .center = center, .radius_squared = radius_squared };
    }

    pub fn queryCenters(self: *const Index, center: Center, radius_squared: u128) Query {
        var result = self.query(center, radius_squared);
        result.centers_only = true;
        result.generation = self.center_generation;
        return result;
    }

    pub fn witnesses(self: *const Index, a: Node, c: Node) WitnessQuery {
        return .{ .query = self.query(geometry.warehouseCenter(self.world_width, a.geometry), distanceSquared(self.world_width, a.geometry, c.geometry)), .a = a, .c = c };
    }

    /// Synchronous convenience; bounded schedulers retain witnesses().step().
    pub fn normalNeighbors(self: *const Index, a: Node, c: Node) bool {
        if (a.role != .normal or c.role != .normal or !eligiblePair(self.world_width, a, c)) return false;
        var work = self.witnesses(a, c);
        while (true) switch (work.step()) {
            .pending => {},
            .done => return true,
            .suppressed, .invalidated => return false,
        };
    }
};

pub const Query = struct {
    index: *const Index,
    generation: u64,
    nodes: []const Node,
    spans: Spans,
    span: u1 = 0,
    cursor: usize,
    center: Center,
    radius_squared: u128,
    examined: usize = 0,
    centers_only: bool = false,

    pub const Step = union(enum) { done, skipped, invalidated, found: Node };

    /// Check generation before dereferencing the borrowed slice: a topology
    /// insertion may have reallocated it while a budgeted batch was paused.
    pub fn step(self: *Query) Step {
        const generation = if (self.centers_only) self.index.center_generation else self.index.generation;
        if (self.generation != generation) return .invalidated;
        if (self.cursor == self.spans.values[self.span].end) {
            if (self.span == 1) return .done;
            self.span = 1;
            self.cursor = self.spans.values[1].first;
            if (self.cursor == self.spans.values[1].end) return .done;
        }
        const node = self.nodes[self.cursor];
        self.cursor += 1;
        self.examined += 1;
        if (geometry.distanceSquared(self.index.world_width, self.center, geometry.warehouseCenter(self.index.world_width, node.geometry)) > self.radius_squared) return .skipped;
        return .{ .found = node };
    }
};

pub const WitnessQuery = struct {
    query: Query,
    a: Node,
    c: Node,

    pub const Step = enum { pending, done, suppressed, invalidated };

    pub fn step(self: *WitnessQuery) Step {
        return switch (self.query.step()) {
            .done => .done,
            .skipped => .pending,
            .invalidated => .invalidated,
            .found => |b| if (suppresses(self.query.index.world_width, self.a, self.c, b)) .suppressed else .pending,
        };
    }
};

fn testNode(id: u64, x: u32, y: u32, z: u32) Node {
    return .{
        .identity = .{ .world_session = 1, .kind = .warehouse, .id = id, .lifetime = id },
        .geometry = .{ .origin = .{ x, y, z }, .bounds = .{ .xmin = 0, .xmax = 0, .ymin = 0, .ymax = 0 } },
        .material = .crushed_stone,
        .role = .normal,
        .active = 1,
        .enabled = true,
    };
}

test "warehouse balance range is inclusive wrapped full 3D envelope center distance" {
    const a = testNode(1, 19990, 100, 100);
    var c = testNode(2, 4990, 100, 100);
    try std.testing.expect(inRange(20000, a.geometry, c.geometry));
    c.geometry.origin[0] += 1;
    try std.testing.expect(!inRange(20000, a.geometry, c.geometry));
    c = testNode(2, 19990, 4100, 3100);
    try std.testing.expect(inRange(20000, a.geometry, c.geometry));
    c.geometry.origin[2] += 1;
    try std.testing.expect(!inRange(20000, a.geometry, c.geometry));

    // Width affects the fixed center even though origin and stock do not move.
    c = testNode(2, 4990, 100, 100);
    c.geometry.bounds.xmax = 1;
    try std.testing.expect(!inRange(20000, a.geometry, c.geometry));
    c.role = .requesting;
    var provider = a;
    provider.role = .providing;
    try std.testing.expect(!eligiblePair(20000, provider, c));
}

test "warehouse balance witnesses ignore stock and exclude disabled zero-active role and material" {
    const a = testNode(1, 100, 100, 10);
    const c = testNode(2, 5100, 100, 10);
    var b = testNode(3, 2600, 100, 10);
    try std.testing.expect(!normalNeighbors(20000, a, c, &.{ a, b, c }));
    try std.testing.expect(!normalNeighbors(20000, c, a, &.{ a, b, c }));
    b.enabled = false;
    try std.testing.expect(normalNeighbors(20000, a, c, &.{ a, b, c }));
    b.enabled = true;
    b.active = 0;
    try std.testing.expect(normalNeighbors(20000, a, c, &.{ a, b, c }));
    try std.testing.expect(normalNeighbors(20000, b, a, &.{ a, b, c }));
    try std.testing.expect(!normalNeighbors(20000, a, b, &.{ a, b, c }));
    b.active = 1;
    b.role = .requesting;
    try std.testing.expect(normalNeighbors(20000, a, c, &.{ a, b, c }));
    b.role = .providing;
    try std.testing.expect(normalNeighbors(20000, a, c, &.{ a, b, c }));
    b.role = .normal;
    b.material = .clay;
    try std.testing.expect(normalNeighbors(20000, a, c, &.{ a, b, c }));
}

test "warehouse balance exact detour includes 1.25 and requires two strictly shorter legs" {
    const a = testNode(1, 100, 100, 10);
    const c = testNode(2, 180, 100, 10);
    var b = testNode(3, 140, 130, 10);
    try std.testing.expect(suppresses(20000, a, c, b)); // 50+50 = 1.25*80.
    try std.testing.expect(suppresses(20000, c, a, b));
    b.geometry.origin[1] += 1;
    try std.testing.expect(!suppresses(20000, a, c, b));
    b.geometry = a.geometry;
    try std.testing.expect(!suppresses(20000, a, c, b)); // BC = AC.
    b.geometry = c.geometry;
    try std.testing.expect(!suppresses(20000, a, c, b)); // AB = AC.
    try std.testing.expect(!suppresses(20000, a, c, a));
    try std.testing.expect(!suppresses(20000, a, c, c));
}

test "warehouse balance considers a witness even when its own leg was pruned" {
    const a = testNode(1, 100, 100, 10);
    const c = testNode(2, 180, 100, 10);
    const b = testNode(3, 140, 130, 10);
    const d = testNode(4, 110, 125, 10);
    const nodes = [_]Node{ a, c, b, d };
    try std.testing.expect(!normalNeighbors(20000, a, b, &nodes));
    try std.testing.expect(!suppresses(20000, a, c, d));
    try std.testing.expect(suppresses(20000, a, c, b));
    try std.testing.expect(!normalNeighbors(20000, a, c, &nodes));
}

test "warehouse balance symmetric shorter-edge replacement preserves range connectivity" {
    const nodes = [_]Node{
        testNode(1, 49900, 100, 10), testNode(2, 2400, 100, 10),
        testNode(3, 4900, 100, 10),  testNode(4, 7400, 100, 10),
        testNode(5, 2000, 700, 10),  testNode(6, 4500, 800, 300),
        testNode(7, 19900, 100, 10), testNode(8, 22400, 100, 10),
        testNode(9, 24900, 100, 10), testNode(10, 24000, 900, 20),
    };
    var ranged = std.mem.zeroes([nodes.len][nodes.len]bool);
    var neighbors = std.mem.zeroes([nodes.len][nodes.len]bool);
    var removed: usize = 0;
    for (nodes, 0..) |a, i| for (nodes, 0..) |c, j| {
        ranged[i][j] = i == j or inRange(50000, a.geometry, c.geometry);
        neighbors[i][j] = i == j or normalNeighbors(50000, a, c, &nodes);
        try std.testing.expectEqual(normalNeighbors(50000, a, c, &nodes), normalNeighbors(50000, c, a, &nodes));
        if (ranged[i][j] and !neighbors[i][j]) removed += 1;
    };
    try std.testing.expect(removed > 0);
    for (0..nodes.len) |k| for (0..nodes.len) |i| for (0..nodes.len) |j| {
        ranged[i][j] = ranged[i][j] or (ranged[i][k] and ranged[k][j]);
        neighbors[i][j] = neighbors[i][j] or (neighbors[i][k] and neighbors[k][j]);
    };
    try std.testing.expectEqualDeep(ranged, neighbors);
    try std.testing.expect(!ranged[0][6]);
}

test "warehouse balance exact fractions preserve whole blocks surplus and incoming promises" {
    var source: Fill = .{ .stock = 6, .active = 1, .room = 0 };
    var destination: Fill = .{ .stock = 4, .active = 1, .room = 2 };
    try std.testing.expect(check(source, destination, .idle).may_dispatch);
    try std.testing.expectEqual(Activity.idle, check(source, destination, .idle).after_dispatch);
    source.stock = 4;
    destination.stock = 3;
    try std.testing.expect(!check(source, destination, .idle).may_dispatch);
    try std.testing.expect(!check(.{ .stock = 1, .active = 1, .room = 5 }, .{ .stock = 0, .active = 1, .room = 6 }, .idle).may_dispatch);
    source = .{ .stock = 2, .active = 1, .room = 4 };
    destination = .{ .stock = 1, .incoming = 3, .active = 2, .room = 8 };
    try std.testing.expectEqual(std.math.Order.eq, compareFill(source, destination));
    try std.testing.expect(!check(source, destination, .idle).may_dispatch);
    // Incoming contributes to fill but cannot be sent.
    source = .{ .stock = 0, .incoming = 6, .active = 1, .room = 0 };
    destination = .{ .stock = 0, .active = 1, .room = 6 };
    try std.testing.expect(!check(source, destination, .active).may_dispatch);
    try std.testing.expectEqual(Activity.active, check(source, destination, .active).retained);
    // No clamping at 100%; normal balancing can use the receiving buffer.
    source = .{ .stock = 6, .active = 1, .room = 0 };
    destination.stock = 4;
    try std.testing.expect(check(source, destination, .idle).may_dispatch);
    try std.testing.expect(!canDirectedSend(source, destination));
}

test "warehouse balance idle activation and active stop boundaries are explicit" {
    var source: Fill = .{ .stock = 50, .active = 25, .room = 100 };
    var destination: Fill = .{ .stock = 40, .active = 25, .room = 100 };
    try std.testing.expect(!check(source, destination, .idle).may_dispatch); // Exactly 10 points.
    source.stock = 51;
    const first = check(source, destination, .idle);
    try std.testing.expect(first.may_dispatch);
    try std.testing.expectEqual(Activity.idle, first.retained);
    try std.testing.expectEqual(Activity.active, first.after_dispatch);
    source.stock = 50;
    destination.incoming = 1;
    try std.testing.expect(!check(source, destination, .idle).may_dispatch);
    try std.testing.expect(check(source, destination, .active).may_dispatch);
    source.stock = 49;
    destination.incoming = 2;
    const last = check(source, destination, .active);
    try std.testing.expect(last.may_dispatch);
    try std.testing.expectEqual(Activity.idle, last.after_dispatch);
    source.stock = 48;
    destination.incoming = 3;
    const stopped = check(source, destination, .active);
    try std.testing.expect(!stopped.may_dispatch);
    try std.testing.expectEqual(Activity.idle, stopped.retained); // Exactly 5 points.
    source.stock = 50;
    destination.incoming = 1;
    destination.room = 0;
    try std.testing.expectEqual(Activity.active, check(source, destination, .active).retained);
    try std.testing.expect(!check(source, destination, .active).may_dispatch);
}

test "warehouse balance zero-active drain ranks fraction then distance then stable identity" {
    var source = testNode(1, 100, 100, 10);
    source.active = 0;
    var near: Offer = .{ .node = testNode(2, 110, 100, 10), .fill = .{ .stock = 3, .active = 1, .room = 3 } };
    var far: Offer = .{ .node = testNode(3, 200, 100, 10), .fill = .{ .stock = 4, .active = 2, .room = 8 } };
    try std.testing.expect(destinationLess(20000, source, far, near));
    near.fill.stock = 2;
    try std.testing.expect(destinationLess(20000, source, near, far));
    far.node.geometry = near.node.geometry;
    try std.testing.expect(destinationLess(20000, source, near, far));
    near.node.role = .requesting;
    near.fill.stock = 3;
    try std.testing.expect(destinationLess(20000, source, near, far));
    const zero: Fill = .{ .stock = 1, .incoming = 150, .active = 0, .room = 0 };
    try std.testing.expect(check(zero, .{ .stock = 149, .active = 25, .room = 1 }, .idle).may_dispatch);
    try std.testing.expectEqual(Activity.idle, check(zero, far.fill, .active).retained);
    try std.testing.expect(!check(near.fill, zero, .idle).may_dispatch);
    try std.testing.expect(!check(.{ .stock = 0, .active = 0, .room = 6 }, near.fill, .idle).may_dispatch);
}

test "warehouse balance directed roles and projected target deficit" {
    var receiver = testNode(1, 100, 100, 10);
    const normal = testNode(2, 110, 100, 10);
    var provider = testNode(3, 120, 100, 10);
    provider.role = .providing;
    try std.testing.expect(sourceLess(20000, receiver, provider, normal));
    receiver.role = .requesting;
    try std.testing.expect(sourceLess(20000, receiver, normal, provider));
    try std.testing.expectEqual(@as(?u8, 0), destinationPriority(.normal, .requesting));
    try std.testing.expectEqual(@as(?u8, 1), destinationPriority(.normal, .normal));
    try std.testing.expectEqual(@as(?u8, null), destinationPriority(.requesting, .normal));
    try std.testing.expectEqual(@as(?u8, null), sourcePriority(.providing, .normal));
    var destination: Fill = .{ .stock = 2, .incoming = 1, .active = 1, .room = 3 };
    const source: Fill = .{ .stock = 1, .active = 1, .room = 0 };
    try std.testing.expectEqual(@as(u16, 1), directedDeficit(destination));
    try std.testing.expect(canDirectedSend(source, destination));
    destination.incoming += 1;
    try std.testing.expect(!canDirectedSend(source, destination));
}

test "warehouse balance index matches all-witness oracle after insert config geometry and removal" {
    const allocator = std.testing.allocator;
    var index = Index.init(20000);
    defer index.deinit(allocator);
    var nodes = [_]Node{
        testNode(1, 19990, 100, 10), testNode(2, 4990, 100, 10),
        testNode(3, 2490, 100, 10),  testNode(4, 18000, 300, 30),
        testNode(5, 10000, 100, 10), testNode(6, 0, 500, 10),
    };
    for (nodes) |node| try index.insert(allocator, node);
    try std.testing.expect(index.estimatedOwnedBytes() >= 3 * nodes.len * @sizeOf(Node));
    for (nodes) |a| for (nodes) |c| try std.testing.expectEqual(normalNeighbors(20000, a, c, &nodes), index.normalNeighbors(a, c));
    nodes[2].active = 0;
    index.changed(nodes[2]);
    for (nodes) |a| for (nodes) |c| try std.testing.expectEqual(normalNeighbors(20000, a, c, &nodes), index.normalNeighbors(a, c));
    nodes[2].geometry.origin = .{ 12000, 6000, 10 };
    nodes[2].active = 1;
    index.changed(nodes[2]);
    for (nodes) |a| for (nodes) |c| try std.testing.expectEqual(normalNeighbors(20000, a, c, &nodes), index.normalNeighbors(a, c));
    var work = index.witnesses(nodes[0], nodes[1]);
    try std.testing.expect(index.remove(nodes[2].identity));
    try std.testing.expectEqual(WitnessQuery.Step.invalidated, work.step());
    try std.testing.expect(!index.remove(nodes[2].identity));
    nodes[2].enabled = false;
    for (nodes) |a| {
        if (a.identity.eql(nodes[2].identity)) continue;
        for (nodes) |c| {
            if (c.identity.eql(nodes[2].identity)) continue;
            try std.testing.expectEqual(normalNeighbors(20000, a, c, &nodes), index.normalNeighbors(a, c));
        }
    }
}

test "warehouse balance dense index examines bounded narrowest slabs with no missed sphere candidates" {
    const allocator = std.testing.allocator;
    var records: std.AutoHashMapUnmanaged(u64, Node) = .empty;
    defer records.deinit(allocator);
    try records.ensureTotalCapacity(allocator, 4096);
    for (0..4096) |number| {
        const x: u32 = @intCast(100 + 4 * (number % 16));
        const y: u32 = @intCast(100 + 4 * ((number / 16) % 16));
        const z: u32 = @intCast(100 + 4 * (number / 256));
        const node = testNode(number + 1, x, y, z);
        records.putAssumeCapacity(node.identity.id, node);
    }
    var index: Index = .{};
    defer index.deinit(allocator);
    try index.rebuild(allocator, 20000, records);
    const center = geometry.warehouseCenter(20000, testNode(1, 132, 132, 132).geometry);
    var query = index.query(center, 4 * 3 * 3); // 3 metres: one 256-node slab.
    var found: usize = 0;
    while (true) switch (query.step()) {
        .found => found += 1,
        .skipped => {},
        .done => break,
        .invalidated => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), found);
    try std.testing.expectEqual(@as(usize, 256), query.examined);
    var oracle_found: usize = 0;
    var values = records.valueIterator();
    while (values.next()) |node| {
        if (geometry.distanceSquared(20000, center, geometry.warehouseCenter(20000, node.geometry)) <= 4 * 3 * 3) oracle_found += 1;
    }
    try std.testing.expectEqual(oracle_found, found);
    // A paused query is safely rejected even if insert reallocates its slice.
    query = index.query(center, range_squared);
    try index.insert(allocator, testNode(5000, 200, 200, 200));
    try std.testing.expectEqual(Query.Step.invalidated, query.step());
}

test "warehouse balance borrowed index owns exact bounded arrays and wrapped queries match a scan" {
    const allocator = std.testing.allocator;
    var nodes: [128]Node = undefined;
    for (&nodes, 0..) |*node, number| {
        node.* = testNode(number + 1, @intCast((number * 157 + 19980) % 20000), @intCast(100 + (number % 5) * 200), @intCast(10 + (number % 3) * 300));
    }
    var index: Index = .{};
    defer index.deinit(allocator);
    try index.rebuildBorrowed(allocator, 20000, &nodes);
    try std.testing.expectEqual(try Index.memoryBound(nodes.len), index.estimatedOwnedBytes());
    for ([_]u32{ 0, 19990, 10000 }) |x| for ([_]u128{ 0, 1, 400, 40000, range_squared }) |radius_squared| {
        const center: Center = .{ 2 * @as(i64, x) + 1, 401, 306 };
        var query = index.query(center, radius_squared);
        var found = std.mem.zeroes([nodes.len]bool);
        while (true) switch (query.step()) {
            .found => |node| {
                const ordinal: usize = @intCast(node.identity.id - 1);
                try std.testing.expect(!found[ordinal]);
                found[ordinal] = true;
            },
            .skipped => {},
            .done => break,
            .invalidated => return error.TestUnexpectedResult,
        };
        for (nodes, 0..) |node, ordinal| try std.testing.expectEqual(
            geometry.distanceSquared(20000, center, geometry.warehouseCenter(20000, node.geometry)) <= radius_squared,
            found[ordinal],
        );
        try std.testing.expect(query.examined <= nodes.len);
    };
}

test "warehouse balance failed index reserve publishes no partial node and invalidates paused queries" {
    const allocator = std.testing.allocator;
    for (0..3) |fail_at| {
        var index = Index.init(20000);
        defer index.deinit(allocator);
        var query = index.query(.{ 1, 1, 1 }, range_squared);
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_at });
        try std.testing.expectError(error.OutOfMemory, index.insert(failing.allocator(), testNode(1, 10, 10, 10)));
        for (index.by_axis) |axis| try std.testing.expectEqual(@as(usize, 0), axis.items.len);
        try std.testing.expectEqual(Query.Step.invalidated, query.step());
        try index.insert(allocator, testNode(1, 10, 10, 10));
        for (index.by_axis) |axis| try std.testing.expectEqual(@as(usize, 1), axis.items.len);
    }
}
