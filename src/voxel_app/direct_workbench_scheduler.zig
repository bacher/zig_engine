//! Bounded matching of ready workbench departures and open ingredient orders.
//! Stock, payment, cargo and deadlines on accepted jobs belong to the service.
const std = @import("std");
const allocation = @import("direct_workbench_allocation.zig");
const discovery = @import("direct_workbench_discovery.zig");
const coverage = @import("food_coverage.zig");
const geometry = @import("supply_geometry.zig");
const workbenches = @import("workbench_registration.zig");
const production = @import("workbench_production.zig");
const freight = @import("workbench_freight_scheduler.zig");
const DeadlineQueue = @import("deadline_queue.zig");
const Time = @import("world_clock.zig").Time;
const Allocator = std.mem.Allocator;
const Identity = allocation.Identity;
const BlockType = allocation.BlockType;
const Offer = allocation.Offer;
const Cell = geometry.Cell;
const Side = discovery.Side;

pub const Shortfall = struct { offer: Offer, food_cost: u64, available: u64 };
pub const Stats = struct { starts: u64 = 0, examinations: u64 = 0, previews: u64 = 0, payer_references: u64 = 0 };

const Materials = struct {
    items: [production.buffer_capacity]BlockType = @splat(.none),
    len: u8 = 0,

    fn slice(self: *const Materials) []const BlockType {
        return self.items[0..self.len];
    }

    fn contains(self: *const Materials, material: BlockType) bool {
        return std.mem.indexOfScalar(BlockType, self.slice(), material) != null;
    }

    fn add(self: *Materials, material: BlockType) void {
        if (self.contains(material)) return;
        self.items[self.len] = material;
        self.len += 1;
    }

    fn remove(self: *Materials, material: BlockType) void {
        const at = std.mem.indexOfScalar(BlockType, self.slice(), material) orelse return;
        self.len -= 1;
        std.mem.copyForwards(BlockType, self.items[at..self.len], self.items[at + 1 .. self.len + 1]);
        self.items[self.len] = .none;
    }
};

const Role = struct {
    identity: Identity,
    side: Side,

    fn opposite(self: Role, candidate: discovery.Candidate) Role {
        return .{ .identity = candidate.bench.identity, .side = if (self.side == .input) .output else .input };
    }
};

const PaymentPreview = struct {
    at: Time = .{},
    payer_revision: u64 = 0,
    fixture_revision: u64 = 0,
    affordable: u64 = 0,
    exact: bool = false,
};

// Only one retained record per live workbench. Rotation survives closed
// demand, Stop, an empty output buffer, and a missed departure.
const Bench = struct {
    info: discovery.Bench,
    input: Materials = .{},
    output: Materials = .{},
    available_at: Time = .{},
    rotation: discovery.Rotation = .{},
    payment: PaymentPreview = .{},
    in_payer_index: bool = false,
    dirty: bool = false,
};

const PayerRow = struct {
    producers: std.AutoArrayHashMapUnmanaged(Identity, void) = .empty,
    revision: u64 = 0,
    links: u64 = 0,
};

const PayerScan = struct {
    shape: coverage.Shape,
    range: geometry.BucketRange,
    bucket: usize = 0,
    producer: usize = 0,
    links: u64 = 0,
    again: bool = false,
};

const SpatialEpoch = struct { cell: Cell, revision: u64, watches: usize = 0 };
// Most matching components occupy a handful of spatial buckets. A bounded
// watch set lets these retain their proof across traffic elsewhere in the
// world. A large connected workshop can still use the executor revision.
const spatial_watch_limit = 24;

const Forward = struct { query: discovery.Query, best: ?Offer = null };
const Allocation = allocation.Round(Forward, discovery.Query);
const Member = struct {
    role: Role,
    query: ?discovery.Query = null,
    payer_revision: u64 = 0,
    available_at: Time = .{},
};
const Scope = struct {
    age: u64,
    queue_node: std.DoublyLinkedList.Node = .{},
    queue: enum { none, ready, retry, capacity } = .none,
    members: std.ArrayList(Member) = .empty,
    round: Allocation = .{ .limit = workbenches.max_entries },
    shortfalls: std.AutoHashMapUnmanaged(Identity, Shortfall) = .empty,
    phase: enum { collect, match, validate, dispatch, publish, dormant, retire } = .collect,
    resume_phase: enum { match, dispatch, publish, dormant } = .match,
    position: usize = 0,
    resume_position: usize = 0,
    checked: u64 = 0,
    verifying: u64 = 0,
    fixture_revision: u64 = 0,
    started_at: Time,
    next_departure: ?Time = null,
    selected: ?struct { index: usize, age: u64 } = null,
    spatial: std.ArrayList(*SpatialEpoch) = .empty,
    broad: bool = false,
    food_wait: ?Identity = null,
    requeue: bool = true,

    fn deinit(self: *Scope, a: Allocator) void {
        self.members.deinit(a);
        self.round.deinit(a);
        self.shortfalls.deinit(a);
        self.spatial.deinit(a);
        a.destroy(self);
    }
};

pub const Scheduler = struct {
    index: ?discovery.Index = null,
    world_session: u64 = 0,
    benches: std.AutoArrayHashMapUnmanaged(Identity, Bench) = .empty,
    deadlines: DeadlineQueue = .{},
    payer_rows: std.AutoHashMapUnmanaged(Cell, PayerRow) = .empty,
    payer_wakes: std.Deque(coverage.Shape) = .empty,
    payer_pending: std.AutoHashMapUnmanaged(coverage.Shape, void) = .empty,
    payer_scan: ?PayerScan = null,
    fixture_scan: ?usize = null,
    fixture_revision: u64 = 0,
    fixture_epoch: u64 = 0,
    revision: u64 = 0,
    spatial: std.AutoHashMapUnmanaged(Cell, *SpatialEpoch) = .empty,

    seeds: std.Deque(Role) = .empty,
    pending: std.AutoHashMapUnmanaged(Role, void) = .empty,
    owner: std.AutoHashMapUnmanaged(Role, *Scope) = .empty,
    scopes: std.AutoHashMapUnmanaged(*Scope, void) = .empty,
    active: std.DoublyLinkedList = .{},
    capacity: std.DoublyLinkedList = .{},
    retries: std.DoublyLinkedList = .{},
    capacity_ready: bool = false,
    retry_ready: bool = false,
    waiting: std.AutoHashMapUnmanaged(Identity, *Scope) = .empty,
    allowed: ?Identity = null,
    age: u64 = 0,
    lane: u8 = 0,
    stats: Stats = .{},

    pub fn deinit(self: *Scheduler, a: Allocator) void {
        if (self.index) |*index| index.deinit(a);
        self.benches.deinit(a);
        self.deadlines.deinit(a);
        var rows = self.payer_rows.valueIterator();
        while (rows.next()) |row| row.producers.deinit(a);
        self.payer_rows.deinit(a);
        self.payer_wakes.deinit(a);
        self.payer_pending.deinit(a);
        self.seeds.deinit(a);
        self.pending.deinit(a);
        self.owner.deinit(a);
        var scopes = self.scopes.keyIterator();
        while (scopes.next()) |scope| scope.*.deinit(a);
        self.scopes.deinit(a);
        var cells = self.spatial.valueIterator();
        while (cells.next()) |cell| a.destroy(cell.*);
        self.spatial.deinit(a);
        self.waiting.deinit(a);
        self.* = .{};
    }

    pub fn changed(self: *Scheduler, a: Allocator, world: Cell, identity: Identity, entry: *const workbenches.Entry, now: Time) !void {
        if (self.index == null) {
            self.index = discovery.Index.init(world);
            self.world_session = identity.world_session;
        }
        std.debug.assert(std.meta.eql(self.index.?.world, world));
        const state = &entry.record.production;
        const result = try self.benches.getOrPut(a, identity);
        const bench = result.value_ptr;
        if (!result.found_existing) bench.* = .{ .info = .{ .identity = identity, .geometry = entry.record.geometry } };
        var input: Materials = .{};
        var output: Materials = .{};
        if (entry.record.phase == .enabled) {
            if (state.recipe) |recipe| for (recipe.recipe().inputs) |ingredient| {
                if (state.demand(true, ingredient.material) != 0) input.add(ingredient.material);
            };
            if (state.outbound_count < std.math.maxInt(u32)) for (state.output.items()) |material| output.add(material);
        }
        const available_at: Time = if (output.len == 0) .{} else state.next_outbound;
        if (output.len != 0 and Time.order(state.next_outbound, now) == .gt) {
            try self.deadlines.insert(a, .{ .id = identity.id, .deadline = state.next_outbound });
        } else self.deadlines.remove(identity.id);

        try self.syncSide(a, bench, .input, input);
        try self.syncSide(a, bench, .output, output);
        if (Time.order(bench.available_at, available_at) != .eq) {
            bench.available_at = available_at;
            for (bench.output.slice()) |material| self.index.?.touch(.output, material, bench.info);
            self.changedCell(geometry.spatialBucket(bench.info.geometry.middle));
            bench.dirty = true;
        }
        if (bench.dirty) {
            try self.notify(a, .{ .identity = identity, .side = .input });
            try self.notify(a, .{ .identity = identity, .side = .output });
            bench.dirty = false;
        }
    }

    fn syncSide(self: *Scheduler, a: Allocator, bench: *Bench, side: Side, desired: Materials) !void {
        const announced = if (side == .input) &bench.input else &bench.output;
        if (side == .output) try self.setPayerMember(a, bench, desired.len != 0);
        const previous = announced.*;
        for (previous.slice()) |material| {
            if (desired.contains(material)) continue;
            self.index.?.remove(a, side, material, bench.info);
            announced.remove(material);
            bench.dirty = true;
            self.changedCell(geometry.spatialBucket(bench.info.geometry.middle));
        }
        for (desired.slice()) |material| {
            if (announced.contains(material)) continue;
            try self.index.?.set(a, side, material, bench.info);
            announced.add(material);
            bench.dirty = true;
            self.changedCell(geometry.spatialBucket(bench.info.geometry.middle));
        }
    }

    fn setPayerMember(self: *Scheduler, a: Allocator, bench: *Bench, member: bool) !void {
        if (bench.in_payer_index == member) return;
        const key = geometry.spatialBucket(bench.info.geometry.middle);
        if (member) {
            const item = try self.payer_rows.getOrPut(a, key);
            if (!item.found_existing) item.value_ptr.* = .{};
            try item.value_ptr.producers.put(a, bench.info.identity, {});
            item.value_ptr.links += 1;
        } else if (self.payer_rows.getPtr(key)) |row| {
            if (row.producers.swapRemove(bench.info.identity)) row.links += 1;
            if (row.producers.count() == 0) {
                row.producers.deinit(a);
                _ = self.payer_rows.remove(key);
            }
        }
        bench.in_payer_index = member;
        bench.payment = .{};
    }

    pub fn removed(self: *Scheduler, a: Allocator, identity: Identity) void {
        const item = self.benches.fetchSwapRemove(identity) orelse return;
        var bench = item.value;
        self.syncSide(a, &bench, .input, .{}) catch unreachable;
        self.syncSide(a, &bench, .output, .{}) catch unreachable;
        self.deadlines.remove(identity.id);
        for ([_]Side{ .input, .output }) |side| {
            if (self.owner.get(.{ .identity = identity, .side = side })) |scope| self.retire(scope, true);
        }
        if (self.fixture_scan != null) self.fixture_scan = 0;
    }

    fn putSeed(self: *Scheduler, a: Allocator, role: Role) !void {
        if (self.pending.contains(role)) return;
        try self.pending.ensureUnusedCapacity(a, 1);
        try self.seeds.pushBack(a, role);
        self.pending.putAssumeCapacityNoClobber(role, {});
    }

    fn notify(self: *Scheduler, a: Allocator, role: Role) !void {
        if (self.owner.get(role)) |scope| {
            if (scope.phase != .retire) {
                if ((scope.phase == .dormant or scope.food_wait != null) and scope.checked != self.stamp(scope)) self.schedule(scope);
                return;
            }
        }
        const query = self.makeQuery(role) orelse return;
        if (self.index.?.hasCandidates(&query)) try self.putSeed(a, role);
    }

    fn roleMaterials(bench: *const Bench, side: Side) []const BlockType {
        return switch (side) {
            .input => bench.input.slice(),
            .output => bench.output.slice(),
        };
    }

    fn makeQuery(self: *const Scheduler, role: Role) ?discovery.Query {
        const bench = self.benches.getPtr(role.identity) orelse return null;
        const side: Side = if (role.side == .input) .output else .input;
        return self.index.?.query(side, bench.info, roleMaterials(bench, role.side));
    }

    pub fn inputFallback(self: *Scheduler, a: Allocator, identity: Identity, material: BlockType, now: Time) !bool {
        const bench = self.benches.getPtr(identity) orelse return true;
        if (!bench.input.contains(material)) return true;
        const query = self.index.?.query(.output, bench.info, &.{material});
        if (!self.index.?.hasCandidates(&query)) return true;
        return self.fallback(a, .{ .identity = identity, .side = .input }, now);
    }

    pub fn outputFallback(self: *Scheduler, a: Allocator, identity: Identity, now: Time) !bool {
        const bench = self.benches.getPtr(identity) orelse return true;
        if (bench.output.len == 0 or Time.order(bench.available_at, now) == .gt) return true;
        return self.fallback(a, .{ .identity = identity, .side = .output }, now);
    }

    fn departed(scope: *const Scope, now: Time) bool {
        return if (scope.next_departure) |due| Time.order(due, now) != .gt else false;
    }

    fn fallback(self: *Scheduler, a: Allocator, role: Role, now: Time) !bool {
        if (self.owner.get(role)) |scope| {
            if (scope.phase == .dormant and scope.checked == self.stamp(scope) and !departed(scope, now)) return true;
            if (scope.phase != .retire) {
                if (scope.phase == .dormant) self.schedule(scope);
                return false;
            }
        }
        const query = self.makeQuery(role) orelse return true;
        if (!self.index.?.hasCandidates(&query)) return true;
        try self.putSeed(a, role);
        return false;
    }

    pub fn nextDeadline(self: *const Scheduler) ?Time {
        return if (self.deadlines.first()) |first| first.deadline else null;
    }

    pub fn ready(self: *const Scheduler, now: Time) bool {
        return self.active.first != null or self.seeds.len != 0 or self.payer_wakes.len != 0 or self.fixture_scan != null or
            (self.capacity_ready and self.capacity.first != null) or (self.retry_ready and self.retries.first != null) or
            (if (self.allowed) |allowed| self.waiting.contains(allowed) else false) or
            (if (self.nextDeadline()) |due| Time.order(now, due) != .lt else false);
    }

    pub fn wakeFood(self: *Scheduler, identity: Identity) void {
        self.allowed = identity;
    }

    pub fn foodTurnRunnable(self: *const Scheduler, identity: Identity) bool {
        return self.waiting.contains(identity);
    }

    pub fn wakeCapacity(self: *Scheduler) void {
        self.capacity_ready = self.capacity.first != null;
    }

    pub fn retryFailures(self: *Scheduler) void {
        self.retry_ready = self.retries.first != null;
    }

    pub fn fixtureFoodChanged(self: *Scheduler) void {
        self.revision += 1;
        self.fixture_revision += 1;
        self.fixture_epoch = self.revision;
        self.fixture_scan = 0;
    }

    fn payerRange(world: Cell, shape: coverage.Shape) geometry.BucketRange {
        var center: geometry.Center = undefined;
        var radius: i64 = 2 * coverage.radius;
        for (shape.min, shape.max, 0..) |lo, hi, i| {
            center[i] = @divFloor(lo + hi, 2);
            radius = @max(radius, hi - center[i] + 2 * coverage.radius);
        }
        return .init(world, center, radius);
    }

    pub fn payerChanged(self: *Scheduler, a: Allocator, shape: coverage.Shape) !void {
        const index = if (self.index) |*value| value else return;
        if (self.payer_rows.count() == 0) return;
        const range = payerRange(index.world, shape);
        var affected = false;
        for (0..range.len()) |ordinal| if (self.payer_rows.getPtr(range.at(ordinal))) |row| {
            row.revision += 1;
            self.changedCell(range.at(ordinal));
            affected = true;
        };
        if (!affected) return;
        if (self.payer_pending.contains(shape)) {
            if (self.payer_scan) |*scan| if (std.meta.eql(scan.shape, shape)) {
                scan.again = true;
            };
            return;
        }
        try self.payer_pending.ensureUnusedCapacity(a, 1);
        try self.payer_wakes.pushBack(a, shape);
        self.payer_pending.putAssumeCapacityNoClobber(shape, {});
    }

    fn stepPayer(self: *Scheduler, a: Allocator) !bool {
        if (self.payer_wakes.len == 0) {
            const cursor = self.fixture_scan orelse return false;
            if (cursor == self.benches.count()) {
                self.fixture_scan = null;
                return true;
            }
            try self.notify(a, .{ .identity = self.benches.keys()[cursor], .side = .output });
            self.fixture_scan = cursor + 1;
            return true;
        }
        if (self.payer_scan == null) {
            const shape = self.payer_wakes.buffer[self.payer_wakes.head];
            self.payer_scan = .{ .shape = shape, .range = payerRange(self.index.?.world, shape) };
        }
        const scan = &self.payer_scan.?;
        if (scan.bucket == scan.range.len()) {
            if (scan.again) {
                self.payer_scan = null;
            } else {
                _ = self.payer_wakes.popFront();
                _ = self.payer_pending.remove(scan.shape);
                self.payer_scan = null;
            }
            return true;
        }
        const row = self.payer_rows.getPtr(scan.range.at(scan.bucket));
        if (row) |current| {
            if (scan.links != current.links) {
                scan.links = current.links;
                scan.producer = 0;
            }
            if (scan.producer < current.producers.count()) {
                const id = current.producers.keys()[scan.producer];
                const bench = self.benches.getPtr(id).?;
                self.stats.payer_references +|= 1;
                if (scan.shape.covers(self.index.?.world[0], .point(bench.info.geometry.middle))) {
                    try self.notify(a, .{ .identity = id, .side = .output });
                }
                scan.producer += 1;
                return true;
            }
        }
        scan.bucket += 1;
        scan.producer = 0;
        scan.links = 0;
        return true;
    }

    fn stepDeadline(self: *Scheduler, a: Allocator, now: Time) !bool {
        const event = self.deadlines.first() orelse return false;
        if (Time.order(event.deadline, now) == .gt) return false;
        // Registered workbench IDs are their own lifetimes.
        const identity: Identity = .{ .world_session = self.world_session, .id = event.id, .lifetime = event.id, .kind = .workbench };
        const bench = self.benches.getPtr(identity) orelse {
            self.deadlines.remove(event.id);
            return true;
        };
        for (bench.output.slice()) |material| self.index.?.touch(.output, material, bench.info);
        self.changedCell(geometry.spatialBucket(bench.info.geometry.middle));
        try self.notify(a, .{ .identity = identity, .side = .output });
        self.deadlines.remove(event.id);
        return true;
    }

    fn move(self: *Scheduler, scope: *Scope, queue: @FieldType(Scope, "queue")) void {
        if (scope.queue == queue) return;
        switch (scope.queue) {
            .none => {},
            .ready => self.active.remove(&scope.queue_node),
            .retry => self.retries.remove(&scope.queue_node),
            .capacity => self.capacity.remove(&scope.queue_node),
        }
        scope.queue = queue;
        switch (queue) {
            .none => {},
            .ready => self.active.append(&scope.queue_node),
            .retry => self.retries.append(&scope.queue_node),
            .capacity => self.capacity.append(&scope.queue_node),
        }
    }

    fn schedule(self: *Scheduler, scope: *Scope) void {
        self.move(scope, .ready);
    }

    fn clearWait(self: *Scheduler, scope: *Scope) void {
        const waiting = scope.food_wait orelse return;
        if (self.waiting.get(waiting) == scope) _ = self.waiting.remove(waiting);
        scope.food_wait = null;
    }

    fn retire(self: *Scheduler, scope: *Scope, requeue: bool) void {
        if (scope.phase != .retire) {
            self.clearWait(scope);
            scope.phase = .retire;
            scope.position = 0;
            scope.requeue = requeue;
        } else scope.requeue = scope.requeue or requeue;
        self.schedule(scope);
    }

    fn own(self: *Scheduler, a: Allocator, scope: *Scope, role: Role) !void {
        if (self.owner.get(role)) |other| {
            if (other == scope) return;
            if (other.phase != .retire) {
                if (other.age < scope.age and other.phase != .dormant) {
                    self.retire(scope, false);
                    return;
                }
                self.retire(other, other.phase == .dormant);
            }
        }
        try self.owner.ensureUnusedCapacity(a, 1);
        try scope.members.ensureUnusedCapacity(a, 1);
        if (role.side == .output) try scope.round.addLiveProducer(a, role.identity);
        scope.members.appendAssumeCapacity(.{ .role = role });
        self.owner.putAssumeCapacity(role, scope);
    }

    fn startSeed(self: *Scheduler, a: Allocator, now: Time) !bool {
        if (self.seeds.len == 0) return false;
        const role = self.seeds.buffer[self.seeds.head];
        if (self.owner.get(role)) |scope| {
            if (scope.phase == .dormant and scope.checked != self.stamp(scope)) self.schedule(scope);
            if (scope.phase != .retire) {
                _ = self.pending.remove(role);
                _ = self.seeds.popFront();
                return true;
            }
        }
        // A root whose last opposite member vanished still needs a terminal
        // verdict so warehouse work and the old food indication can resume.
        const scope = try a.create(Scope);
        errdefer a.destroy(scope);
        self.age += 1;
        scope.* = .{ .age = self.age, .fixture_revision = self.fixture_revision, .started_at = now };
        try self.scopes.ensureUnusedCapacity(a, 1);
        self.own(a, scope, role) catch |err| {
            scope.members.deinit(a);
            scope.round.deinit(a);
            return err;
        };
        self.scopes.putAssumeCapacityNoClobber(scope, {});
        self.schedule(scope);
        _ = self.pending.remove(role);
        _ = self.seeds.popFront();
        return true;
    }

    fn payerRevision(self: *const Scheduler, role: Role) u64 {
        if (role.side != .output) return 0;
        const bench = self.benches.getPtr(role.identity) orelse return 0;
        const key = geometry.spatialBucket(bench.info.geometry.middle);
        return if (self.payer_rows.getPtr(key)) |row| row.revision else 0;
    }

    fn changedCell(self: *Scheduler, key: Cell) void {
        self.revision += 1;
        if (self.spatial.get(key)) |epoch| epoch.revision = self.revision;
    }

    fn stamp(self: *const Scheduler, scope: *const Scope) u64 {
        if (scope.broad) return self.revision;
        var revision = self.fixture_epoch;
        for (scope.spatial.items) |epoch| revision = @max(revision, epoch.revision);
        return revision;
    }

    fn watch(self: *Scheduler, a: Allocator, scope: *Scope, key: Cell) !void {
        if (scope.broad) return;
        const existing = self.spatial.get(key);
        if (existing) |epoch| if (std.mem.indexOfScalar(*SpatialEpoch, scope.spatial.items, epoch) != null) return;
        if (scope.spatial.items.len == spatial_watch_limit) {
            scope.broad = true;
            return;
        }
        try scope.spatial.ensureUnusedCapacity(a, 1);
        const epoch = existing orelse new: {
            try self.spatial.ensureUnusedCapacity(a, 1);
            const value = try a.create(SpatialEpoch);
            value.* = .{ .cell = key, .revision = self.revision };
            self.spatial.putAssumeCapacityNoClobber(key, value);
            break :new value;
        };
        epoch.watches += 1;
        scope.spatial.appendAssumeCapacity(epoch);
    }

    fn releaseWatches(self: *Scheduler, a: Allocator, scope: *Scope) void {
        for (scope.spatial.items) |epoch| {
            epoch.watches -= 1;
            if (epoch.watches == 0) {
                _ = self.spatial.remove(epoch.cell);
                a.destroy(epoch);
            }
        }
    }

    fn collect(self: *Scheduler, a: Allocator, scope: *Scope) !void {
        if (scope.position == scope.members.items.len) {
            scope.round.seal();
            scope.phase = .match;
            scope.position = 0;
            return;
        }
        const member = &scope.members.items[scope.position];
        if (member.query == null) {
            if (self.makeQuery(member.role)) |query| {
                for (0..query.area.len()) |ordinal| try self.watch(a, scope, query.area.at(ordinal));
                member.query = query;
            }
            member.payer_revision = self.payerRevision(member.role);
            if (member.role.side == .output) if (self.benches.getPtr(member.role.identity)) |bench| {
                const due = bench.available_at;
                member.available_at = due;
                if (Time.order(due, scope.started_at) == .gt and
                    (scope.next_departure == null or Time.order(due, scope.next_departure.?) == .lt)) scope.next_departure = due;
            };
        }
        const query = if (member.query) |*value| value else {
            scope.position += 1;
            return;
        };
        switch (self.index.?.step(query)) {
            .pending => {},
            .candidate => |candidate| self.own(a, scope, member.role.opposite(candidate)) catch |err| {
                // The index cursor already visited this edge. A partial
                // enrollment cannot become a warehouse fallback verdict.
                self.retire(scope, true);
                return err;
            },
            .done => scope.position += 1,
            .invalidated => self.retire(scope, true),
        }
    }

    fn validate(self: *Scheduler, scope: *Scope, resume_phase: @FieldType(Scope, "resume_phase")) void {
        scope.phase = .validate;
        scope.resume_phase = resume_phase;
        scope.resume_position = scope.position;
        scope.position = 0;
        scope.verifying = self.stamp(scope);
    }

    fn verify(self: *Scheduler, scope: *Scope, now: Time) void {
        if (scope.fixture_revision != self.fixture_revision or departed(scope, now)) return self.retire(scope, true);
        if (scope.position < scope.members.items.len) {
            const member = &scope.members.items[scope.position];
            const actual = self.makeQuery(member.role);
            if ((actual == null) != (member.query == null) or self.payerRevision(member.role) != member.payer_revision) return self.retire(scope, true);
            if (member.role.side == .output) if (self.benches.getPtr(member.role.identity)) |bench| {
                if (Time.order(bench.available_at, member.available_at) != .eq) return self.retire(scope, true);
            };
            if (member.query) |*query| {
                const current = actual.?;
                if (!std.mem.eql(BlockType, query.materials[0..query.material_count], current.materials[0..current.material_count]) or
                    !self.index.?.current(query)) return self.retire(scope, true);
            }
            scope.position += 1;
            return;
        }
        const current = self.stamp(scope);
        if (scope.verifying != current) {
            scope.position = 0;
            scope.verifying = current;
            return;
        }
        scope.checked = scope.verifying;
        scope.position = scope.resume_position;
        scope.phase = switch (scope.resume_phase) {
            .match => .match,
            .dispatch => .dispatch,
            .publish => .publish,
            .dormant => .dormant,
        };
    }

    fn MatchAdapter(comptime Context: type, comptime Adapter: type) type {
        return struct {
            scheduler: *Scheduler,
            scope: *Scope,
            allocator: Allocator,
            context: Context,
            now: Time,
            err: ?anyerror = null,

            pub fn precedes(self: *@This(), first: Offer, second: Offer) bool {
                return self.scheduler.benches.getPtr(first.source).?.rotation.precedes(first, second);
            }

            fn eligible(self: *@This(), route: discovery.BenchOffer) bool {
                if (route.food_cost == 0) return true;
                const source = self.scheduler.benches.getPtr(route.offer.source) orelse return false;
                const payer_revision = self.scheduler.payerRevision(.{ .identity = route.offer.source, .side = .output });
                const payment = &source.payment;
                if (Time.order(payment.at, self.now) != .eq or payment.payer_revision != payer_revision or payment.fixture_revision != self.scheduler.fixture_revision) {
                    payment.* = .{
                        .at = self.now,
                        .payer_revision = payer_revision,
                        .fixture_revision = self.scheduler.fixture_revision,
                    };
                }
                if (route.food_cost <= payment.affordable) return true;
                if (!payment.exact) {
                    self.scheduler.stats.previews +|= 1;
                    if (Adapter.preview(self.context, route.offer, route.food_cost)) |shortage| {
                        payment.affordable = shortage.available;
                        payment.exact = true;
                    } else {
                        payment.affordable = route.food_cost;
                        return true;
                    }
                }
                const shortage: Shortfall = .{ .offer = route.offer, .food_cost = route.food_cost, .available = payment.affordable };
                const consumer = route.offer.request.object;
                if (self.scope.shortfalls.get(consumer)) |known| {
                    if (known.food_cost -| known.available <= shortage.food_cost -| shortage.available) return false;
                }
                self.scope.shortfalls.put(self.allocator, consumer, shortage) catch |err| {
                    self.err = err;
                };
                return false;
            }

            pub fn propose(self: *@This(), source: Identity, progress: *?Forward, after: ?Offer) allocation.SearchStep {
                const index = &self.scheduler.index.?;
                const bench = self.scheduler.benches.getPtr(source) orelse return .invalidated;
                if (bench.output.len == 0 or Time.order(bench.available_at, self.now) == .gt) return .exhausted;
                if (progress.* == null) progress.* = .{ .query = index.query(.input, bench.info, bench.output.slice()) };
                const scan = &progress.*.?;
                switch (index.step(&scan.query)) {
                    .invalidated => return .invalidated,
                    .done => return if (scan.best) |best| .{ .offer = best } else .exhausted,
                    .pending => {},
                    .candidate => |candidate| {
                        const route = discovery.benchOffer(index.world, bench.info, candidate.bench, candidate.material) catch return .pending;
                        if (after) |previous| if (!self.precedes(previous, route.offer)) return .pending;
                        if (scan.best) |best| if (!self.precedes(route.offer, best)) return .pending;
                        if (self.eligible(route)) scan.best = route.offer;
                    },
                }
                return .pending;
            }

            pub fn reconsider(self: *@This(), request: allocation.Request, progress: *?discovery.Query) allocation.SearchStep {
                const index = &self.scheduler.index.?;
                const bench = self.scheduler.benches.getPtr(request.object) orelse return .exhausted;
                const material = request.target.input;
                if (!bench.input.contains(material)) return .exhausted;
                if (progress.* == null) progress.* = index.query(.output, bench.info, &.{material});
                switch (index.step(&progress.*.?)) {
                    .invalidated => return .invalidated,
                    .done => return .exhausted,
                    .pending => return .pending,
                    .candidate => |candidate| {
                        const source = self.scheduler.benches.getPtr(candidate.bench.identity) orelse return .pending;
                        if (Time.order(source.available_at, self.now) == .gt) return .pending;
                        const route = discovery.benchOffer(index.world, candidate.bench, bench.info, material) catch return .pending;
                        return if (self.eligible(route)) .{ .offer = route.offer } else .pending;
                    },
                }
            }
        };
    }

    fn stepScope(self: *Scheduler, a: Allocator, scope: *Scope, now: Time, context: anytype, comptime Adapter: type) !void {
        switch (scope.phase) {
            .collect => try self.collect(a, scope),
            .match => {
                if (scope.round.complete()) return self.validate(scope, .dispatch);
                var match: MatchAdapter(@TypeOf(context), Adapter) = .{ .scheduler = self, .scope = scope, .allocator = a, .context = context, .now = now };
                scope.round.step(&match);
                if (scope.round.invalidated() or match.err != null) self.retire(scope, true);
                if (match.err) |err| return err;
            },
            .validate => self.verify(scope, now),
            .dispatch => {
                if (scope.checked != self.stamp(scope) or departed(scope, now)) return self.validate(scope, .dispatch);
                if (scope.position < scope.round.producerCount()) {
                    const candidate = scope.round.offerAt(scope.position);
                    if (candidate) |offer| {
                        const age = Adapter.waitingAge(context, offer.request.object);
                        if (scope.selected == null or age < scope.selected.?.age) scope.selected = .{ .index = scope.position, .age = age };
                    }
                    scope.position += 1;
                    return;
                }
                const selected = scope.selected orelse {
                    scope.phase = .publish;
                    scope.position = 0;
                    return;
                };
                const offer = scope.round.offerAt(selected.index).?;
                if (scope.food_wait != null and (self.allowed == null or !self.allowed.?.eql(offer.request.object))) return;
                self.clearWait(scope);
                const attempt: freight.Attempt = Adapter.dispatch(context, offer);
                switch (attempt) {
                    .accepted => {
                        self.stats.starts +|= 1;
                        if (self.benches.getPtr(offer.source)) |source| source.rotation.accept(offer);
                        self.retire(scope, true);
                        try Adapter.noteShortfall(context, offer.request.object, null);
                    },
                    .food_pending => {
                        try self.waiting.put(a, offer.request.object, scope);
                        scope.food_wait = offer.request.object;
                        if (self.allowed) |allowed| if (allowed.eql(offer.request.object)) {
                            self.allowed = null;
                        };
                    },
                    .no_food, .changed, .failed => {
                        _ = scope.round.rejected(offer);
                        scope.position = 0;
                        scope.selected = null;
                        scope.phase = .match;
                    },
                    .capacity => self.move(scope, .capacity),
                    .retry => |err| {
                        self.move(scope, .retry);
                        return err;
                    },
                }
            },
            .publish => {
                if (scope.checked != self.stamp(scope) or departed(scope, now)) return self.validate(scope, .publish);
                if (scope.position == scope.members.items.len) {
                    scope.phase = .dormant;
                    scope.round.deinit(a);
                    scope.round = .{ .limit = workbenches.max_entries };
                    scope.shortfalls.deinit(a);
                    scope.shortfalls = .empty;
                    return;
                }
                const role = scope.members.items[scope.position].role;
                if (role.side == .input) try Adapter.noteShortfall(context, role.identity, scope.shortfalls.get(role.identity));
                scope.position += 1;
                // The warehouse wakes are issued after the verdict is visible.
            },
            .dormant => if (scope.checked != self.stamp(scope) or departed(scope, now)) self.validate(scope, .dormant),
            .retire => {},
        }
    }

    fn continueScope(self: *Scheduler, a: Allocator, scope: *Scope, now: Time, context: anytype, comptime Adapter: type) !void {
        errdefer if (scope.queue == .none) self.schedule(scope);
        if (scope.phase == .retire) {
            if (scope.position == scope.members.items.len) {
                if (!scope.requeue) {
                    // A merged scope normally rediscovers the old root.
                    // Preserve its wake if the joining edge closed meanwhile.
                    const root = scope.members.items[0].role;
                    if (!self.owner.contains(root)) try self.notify(a, root);
                }
                _ = self.scopes.remove(scope);
                self.releaseWatches(a, scope);
                scope.deinit(a);
                return;
            }
            const role = scope.members.items[scope.position].role;
            if (self.owner.get(role) == scope) {
                if (scope.requeue) try self.putSeed(a, role);
                _ = self.owner.remove(role);
            }
            scope.position += 1;
            self.schedule(scope);
            return;
        }
        const phase = scope.phase;
        try self.stepScope(a, scope, now, context, Adapter);
        if (scope.phase == .dormant and (phase == .publish or phase == .validate)) {
            // Publish each settled fallback incrementally, after making it
            // visible to subsequent warehouse decisions.
            scope.position = 0;
        } else if (scope.phase == .dormant and phase == .dormant and scope.position < scope.members.items.len) {
            const role = scope.members.items[scope.position].role;
            Adapter.wakeFallback(context, role.identity, role.side, .none);
            scope.position += 1;
        }

        if (scope.queue != .none) return;
        if (scope.phase == .dormant and scope.position == scope.members.items.len) return;
        if (scope.phase == .dispatch and scope.food_wait != null) return;
        self.schedule(scope);
    }

    /// One bounded examination. Rotate among admission, discovery wakes and
    /// independent comparisons. Dense components cannot monopolize the pass.
    pub fn step(self: *Scheduler, a: Allocator, now: Time, context: anytype, comptime Adapter: type) !void {
        self.stats.examinations +|= 1;
        for (0..4) |_| {
            const lane = self.lane;
            self.lane = (lane + 1) % 4;
            switch (lane) {
                0 => {
                    if (self.active.first) |node| {
                        const scope: *Scope = @fieldParentPtr("queue_node", node);
                        self.move(scope, .none);
                        return self.continueScope(a, scope, now, context, Adapter);
                    }
                },
                1 => if (try self.startSeed(a, now)) return,
                2 => if (try self.stepPayer(a)) return,
                3 => {
                    if (self.allowed) |allowed| if (self.waiting.get(allowed)) |scope| {
                        self.schedule(scope);
                        return;
                    };
                    if (self.capacity_ready) {
                        if (self.capacity.first) |node| {
                            const scope: *Scope = @fieldParentPtr("queue_node", node);
                            self.schedule(scope);
                            return;
                        }
                        self.capacity_ready = false;
                    }
                    if (self.retry_ready) {
                        if (self.retries.first) |node| {
                            const scope: *Scope = @fieldParentPtr("queue_node", node);
                            self.schedule(scope);
                            return;
                        }
                        self.retry_ready = false;
                    }
                    if (try self.stepDeadline(a, now)) return;
                },
                else => unreachable,
            }
        }
    }
};

const SchedulerTest = struct {
    const world: Cell = .{ 4096, 512, 256 };
    const allocator = std.testing.allocator;
    const count = 24;
    const distant_id = 2 * count + 1;

    entries: [distant_id + 1]workbenches.Entry = undefined,
    scheduler: Scheduler = .{},
    dense_funded: bool = false,
    now: Time = .{},
    distant_starts: usize = 0,
    dense_starts: usize = 0,
    older_consumer: u64 = 0,
    first_dense_consumer: ?u64 = null,
    shortages: [distant_id + 1]bool = @splat(false),

    fn identity(id: u64) Identity {
        return .{ .world_session = 1, .kind = .workbench, .id = id, .lifetime = id };
    }

    fn place(self: *SchedulerTest, id: u64, middle: Cell, producing: bool) !void {
        const entry = &self.entries[id - 1];
        entry.* = .{ .record = .{
            .id = id,
            .geometry = .{ .middle = middle, .front = .north },
            .phase = .enabled,
            .production = if (producing) .{
                .recipe = .planks,
                .output = .{ .materials = .{ .planks, .none, .none, .none }, .len = 1 },
            } else .{ .recipe = .pallets },
        } };
        try self.scheduler.changed(allocator, world, identity(id), entry, self.now);
    }

    pub fn preview(self: *SchedulerTest, offer: Offer, cost: u64) ?Shortfall {
        if (cost == 0 or self.dense_funded or offer.source.id == distant_id) return null;
        return .{ .offer = offer, .food_cost = cost, .available = 0 };
    }

    pub fn waitingAge(self: *SchedulerTest, consumer: Identity) u64 {
        return if (consumer.id == self.older_consumer) 1 else std.math.maxInt(u64);
    }

    pub fn dispatch(self: *SchedulerTest, offer: Offer) freight.Attempt {
        const source = &self.entries[offer.source.id - 1];
        const consumer = &self.entries[offer.request.object.id - 1];
        const route = discovery.benchOffer(world, .{ .identity = offer.source, .geometry = source.record.geometry }, .{
            .identity = offer.request.object,
            .geometry = consumer.record.geometry,
        }, offer.material) catch return .changed;
        if (self.preview(offer, route.food_cost) != null) return .no_food;
        var output = source.record.production;
        var input = consumer.record.production;
        if (output.departOutput(source.record.phase == .enabled, 0, self.now) != offer.material or
            !input.reserveInbound(consumer.record.phase == .enabled, offer.material)) return .changed;
        source.record.production = output;
        consumer.record.production = input;
        self.scheduler.changed(allocator, world, offer.source, source, self.now) catch unreachable;
        self.scheduler.changed(allocator, world, offer.request.object, consumer, self.now) catch unreachable;
        if (offer.source.id == distant_id) {
            self.distant_starts += 1;
        } else {
            self.dense_starts += 1;
            if (self.first_dense_consumer == null) self.first_dense_consumer = offer.request.object.id;
        }
        return .accepted;
    }

    pub fn noteShortfall(self: *SchedulerTest, consumer: Identity, missing: ?Shortfall) !void {
        self.shortages[consumer.id - 1] = missing != null;
    }

    pub fn wakeFallback(_: *SchedulerTest, _: Identity, _: Side, _: BlockType) void {}

    fn step(self: *SchedulerTest) !void {
        const before = self.scheduler.stats.examinations;
        try self.scheduler.step(allocator, self.now, self, SchedulerTest);
        try std.testing.expectEqual(before + 1, self.scheduler.stats.examinations);
    }
};

test "direct workbench scheduler bounds a dense payment wake and advances a distant comparison" {
    const T = SchedulerTest;
    var workshop: T = .{};
    defer workshop.scheduler.deinit(T.allocator);

    for (0..T.count) |i| {
        const x: u32 = @intCast(i % 8);
        const y: u32 = @intCast(i / 8);
        try workshop.place(i + 1, .{ 40 + x, 40 + y, 20 }, true);
        try workshop.place(i + 1 + T.count, .{ 60 + x, 45 + y, 20 }, false);
    }
    try workshop.place(T.distant_id, .{ 800, 80, 20 }, true);
    try workshop.place(T.distant_id + 1, .{ 812, 90, 20 }, false);

    // Keep changing a dense, in-range input as the distant route discovers
    // and compares. Its local proof never inherits this region's revision.
    const changing_id = 2 * T.count;
    for (0..2_048) |i| {
        const changing = &workshop.entries[changing_id - 1];
        changing.record.phase = if (i % 2 == 0) .stopped else .enabled;
        try workshop.scheduler.changed(T.allocator, T.world, T.identity(changing_id), changing, workshop.now);
        try workshop.step();
        if (workshop.distant_starts != 0 and changing.record.phase == .enabled) break;
    }
    try std.testing.expectEqual(@as(usize, 1), workshop.distant_starts);
    for (0..16_000) |_| {
        if (!workshop.scheduler.ready(workshop.now)) break;
        try workshop.step();
    }
    try std.testing.expect(!workshop.scheduler.ready(workshop.now));
    try std.testing.expectEqual(@as(usize, 0), workshop.dense_starts);
    for (T.count..2 * T.count) |i| try std.testing.expect(workshop.shortages[i]);
    workshop.now = .{ .milliseconds = 90_000 };
    try std.testing.expect(!workshop.scheduler.ready(workshop.now));

    // The same payer change coalesces. An incremental scan visits each local
    // producer once, even though every producer can reach every ingredient.
    workshop.dense_funded = true;
    workshop.older_consumer = changing_id;
    const payer: coverage.Shape = .point(.{ 50, 40, 20 });
    for (0..T.count) |_| try workshop.scheduler.payerChanged(T.allocator, payer);
    for (0..40_000) |_| {
        if (workshop.dense_starts >= 2) break;
        try workshop.step();
    }
    try std.testing.expectEqual(@as(usize, 2), workshop.dense_starts);
    try std.testing.expectEqual(changing_id, workshop.first_dense_consumer);
    try std.testing.expectEqual(@as(u64, T.count), workshop.scheduler.stats.payer_references);
}
