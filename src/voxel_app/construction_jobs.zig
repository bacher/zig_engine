//! Paid one-block warehouse-to-construction work. Only the accepted delivery
//! owns cargo; claims, site counts and the finish heap are disposable indexes.
const std = @import("std");
const geometry = @import("supply_geometry.zig");
pub const Identity = @import("construction_state.zig").Identity;
pub const Cell = geometry.Cell;

/// Explicit dispatch for the authority slice. Ordinary matching supplies this
/// same identity after selecting a source; it does not own a second claim.
pub const Start = struct { id: u64, source: Identity, site: Identity, cell_index: u32 };
pub const installation_ms = 3000;
pub const installation_food = 20;

pub fn foodCost(delivery_food: u64) u64 {
    return installation_food + delivery_food;
}

pub const Schedule = struct {
    target_cell: Cell,
    cell_index: u32,
    pickup: Cell,
    dispatch_ms: u64,
    arrival_ms: u64,
    finish_ms: u64,
    food_cost: u64,

    pub fn validate(self: Schedule, world_size: Cell) !void {
        const travel = geometry.haul(world_size, self.pickup, self.target_cell) catch return error.InvalidJobSchedule;
        if (self.arrival_ms != try std.math.add(u64, self.dispatch_ms, travel.milliseconds) or
            self.finish_ms != try std.math.add(u64, self.arrival_ms, installation_ms) or
            self.food_cost != foodCost(travel.food)) return error.InvalidJobSchedule;
    }
};

pub fn slotLimit(size: Cell) u64 {
    return @max(1, (@as(u64, size[0]) * size[1] + 2) / 5);
}

pub const Target = struct {
    site: Identity,
    cell_index: u32,

    pub fn less(_: void, a: Target, b: Target) bool {
        inline for (.{ "world_session", "id", "lifetime" }) |field| {
            if (@field(a.site, field) != @field(b.site, field)) return @field(a.site, field) < @field(b.site, field);
        }
        return a.cell_index < b.cell_index;
    }
};
pub const Event = struct {
    id: u64,
    at: u64,

    fn compare(_: void, a: Event, b: Event) std.math.Order {
        return if (a.at != b.at) std.math.order(a.at, b.at) else std.math.order(a.id, b.id);
    }
};
pub const Claim = struct { id: u64, next_parked: u64 = 0 };
pub const Parked = struct { first: u64, last: u64, count: usize, failure: anyerror };

pub const Index = struct {
    counts: std.AutoHashMapUnmanaged(Identity, u32) = .empty,
    targets: std.AutoHashMapUnmanaged(Target, Claim) = .empty,
    deadlines: std.PriorityQueue(Event, void, Event.compare) = .empty,
    waiting: std.Deque(Event) = .empty,
    /// Permanent dependency failures have no retry timer. Intrusive links use
    /// the already-owned claims; successful read installation/invalidation can
    /// splice one dependency's jobs into bounded recovery work without a scan.
    parked: std.AutoHashMapUnmanaged(u32, Parked) = .empty,
    parked_count: usize = 0,
    permanent_error: ?anyerror = null,
    recovered_first: u64 = 0,
    recovered_last: u64 = 0,
    recovered_count: usize = 0,

    pub fn deinit(self: *Index, a: std.mem.Allocator) void {
        self.counts.deinit(a);
        self.targets.deinit(a);
        self.deadlines.deinit(a);
        self.waiting.deinit(a);
        self.parked.deinit(a);
        self.* = .{};
    }

    pub fn count(self: *const Index, site: Identity) u32 {
        return self.counts.get(site) orelse 0;
    }

    pub fn claimed(self: *const Index, site: Identity, cell_index: u32) bool {
        return self.targets.contains(.{ .site = site, .cell_index = cell_index });
    }

    pub fn prepare(self: *Index, a: std.mem.Allocator, site: Identity, cell_index: u32) !void {
        if (self.claimed(site, cell_index)) return error.TargetClaimed;
        if (!self.counts.contains(site)) try self.counts.ensureUnusedCapacity(a, 1);
        try self.targets.ensureUnusedCapacity(a, 1);
        // Every active job can move between ready and dependency-waiting without
        // allocation. One unavailable site must not pin other due sites.
        try self.deadlines.ensureTotalCapacity(a, self.targets.count() + 1);
        try self.waiting.ensureTotalCapacity(a, self.targets.count() + 1);
    }

    pub fn install(self: *Index, a: std.mem.Allocator, id: u64, site: Identity, schedule: Schedule) void {
        const entry = self.counts.getOrPutAssumeCapacity(site);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
        self.targets.putAssumeCapacityNoClobber(.{ .site = site, .cell_index = schedule.cell_index }, .{ .id = id });
        std.debug.assert(self.deadlines.capacity() > self.deadlines.count());
        // prepare reserved this insertion; PriorityQueue has no public
        // pushAssumeCapacity, so the allocator cannot be called here.
        self.deadlines.push(a, .{ .id = id, .at = schedule.finish_ms }) catch unreachable;
    }

    /// The caller retains its deadline until accounting succeeds or the event
    /// enters the dependency/retry queue.
    pub fn finish(self: *Index, site: Identity, cell_index: u32) void {
        const count_ptr = self.counts.getPtr(site).?;
        std.debug.assert(count_ptr.* != 0);
        count_ptr.* -= 1;
        if (count_ptr.* == 0) _ = self.counts.remove(site);
        const removed = self.targets.remove(.{ .site = site, .cell_index = cell_index });
        std.debug.assert(removed);
    }

    pub fn peek(self: *const Index) ?Event {
        return self.deadlines.peek();
    }

    pub fn pop(self: *Index) void {
        _ = self.deadlines.pop().?;
    }

    pub fn wait(self: *Index, event: Event) void {
        self.waiting.pushBackAssumeCapacity(event);
    }

    pub fn nextRetry(self: *const Index) ?Event {
        return if (self.waiting.len != 0) self.waiting.buffer[self.waiting.head] else null;
    }

    fn claimFor(self: *Index, records: anytype, id: u64) *Claim {
        const delivery = records.get(id).?;
        return self.targets.getPtr(.{ .site = delivery.intent.destination, .cell_index = delivery.work.construction.cell_index }).?;
    }

    pub fn park(self: *Index, a: std.mem.Allocator, records: anytype, event: Event, dependency: u32, failure: anyerror) !void {
        const entry = try self.parked.getOrPut(a, dependency);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .first = event.id, .last = event.id, .count = 0, .failure = failure };
        } else self.claimFor(records, entry.value_ptr.last).next_parked = event.id;
        entry.value_ptr.last = event.id;
        entry.value_ptr.failure = failure;
        entry.value_ptr.count += 1;
        self.parked_count += 1;
        self.permanent_error = failure;
    }

    pub fn recoverDependency(self: *Index, records: anytype, dependency: u32) bool {
        const recovered = (self.parked.fetchRemove(dependency) orelse return false).value;
        if (self.recovered_last != 0) {
            self.claimFor(records, self.recovered_last).next_parked = recovered.first;
        } else self.recovered_first = recovered.first;
        self.recovered_last = recovered.last;
        self.recovered_count += recovered.count;
        self.parked_count -= recovered.count;
        // This lookup occurs only at explicit recovery, never on stock, clock,
        // request or transient-retry traffic while the failure is unchanged.
        var remaining = self.parked.valueIterator();
        self.permanent_error = if (remaining.next()) |entry| entry.failure else null;
        return true;
    }

    pub fn nextRecovered(self: *const Index, records: anytype) ?Event {
        if (self.recovered_first == 0) return null;
        return .{ .id = self.recovered_first, .at = records.get(self.recovered_first).?.work.construction.finish_ms };
    }

    pub fn popRecovered(self: *Index, records: anytype) Event {
        const event = self.nextRecovered(records).?;
        const claim = self.claimFor(records, event.id);
        self.recovered_first = claim.next_parked;
        claim.next_parked = 0;
        self.recovered_count -= 1;
        if (self.recovered_first == 0) self.recovered_last = 0;
        return event;
    }

    pub fn rebuild(self: *Index, a: std.mem.Allocator, records: anytype) !void {
        var replacement: Index = .{};
        errdefer replacement.deinit(a);
        var jobs = records.valueIterator();
        while (jobs.next()) |job| {
            const schedule = job.constructionSchedule() orelse continue;
            try replacement.prepare(a, job.intent.destination, schedule.cell_index);
            replacement.install(a, job.id, job.intent.destination, schedule);
        }
        self.deinit(a);
        self.* = replacement;
    }
};

test "construction job capacity uses footprint and ignores height" {
    for ([_]Cell{ .{ 1, 1, 1 }, .{ 1, 7, 100 }, .{ 1, 8, 1 }, .{ 5, 5, 30 } }, [_]u64{ 1, 1, 2, 5 }) |size, count| {
        try std.testing.expectEqual(count, slotLimit(size));
    }
}

test "construction job dependency recovery splices distinct parked lists and pops every ID once" {
    const a = std.testing.allocator;
    const deliveries = @import("warehouse_deliveries.zig");
    const site: Identity = .{ .world_session = 7, .kind = .construction, .id = 1, .lifetime = 1 };
    const source: Identity = .{ .world_session = 7, .kind = .warehouse, .id = 1, .lifetime = 1 };
    var store: deliveries.Store = .{};
    defer store.deinit(a);
    var index: Index = .{};
    defer index.deinit(a);
    for (0..3) |offset| {
        const id = offset + 1;
        const target: Cell = .{ @intCast(3 + offset), 10, 20 };
        const pickup: Cell = .{ 1, 10, 20 };
        const travel = try geometry.haul(.{ 128, 128, 128 }, pickup, target);
        const schedule: Schedule = .{ .target_cell = target, .cell_index = @intCast(offset), .pickup = pickup, .dispatch_ms = 0, .arrival_ms = travel.milliseconds, .finish_ms = travel.milliseconds + installation_ms, .food_cost = foodCost(travel.food) };
        try store.prepare(a);
        try index.prepare(a, site, schedule.cell_index);
        store.install(.{ .id = id, .intent = .{ .source = source, .destination = site, .material = .planks, .quantity = 1 }, .cargo = 1, .remaining_promise = 0, .work = .{ .construction = schedule } });
        index.install(a, id, site, schedule);
    }
    for ([_]u32{ 17, 17, 29 }) |dependency| {
        const event = index.peek().?;
        index.pop();
        try index.park(a, store.records, event, dependency, if (dependency == 17) error.ChecksumMismatch else error.InvalidWorldData);
    }
    try std.testing.expectEqual(@as(usize, 3), index.parked_count);
    try std.testing.expect(index.recoverDependency(store.records, 17));
    try std.testing.expectEqual(@as(usize, 1), index.parked_count);
    try std.testing.expectEqual(error.InvalidWorldData, index.permanent_error.?);
    try std.testing.expect(index.recoverDependency(store.records, 29));
    try std.testing.expect(!index.recoverDependency(store.records, 17));
    try std.testing.expectEqual(@as(usize, 0), index.parked.count());
    try std.testing.expectEqual(@as(usize, 0), index.parked_count);
    try std.testing.expectEqual(@as(usize, 3), index.recovered_count);
    try std.testing.expectEqual(@as(u64, 1), index.recovered_first);
    try std.testing.expectEqual(@as(u64, 3), index.recovered_last);
    try std.testing.expect(index.permanent_error == null);
    for (1..4) |id| {
        const event = index.popRecovered(store.records);
        try std.testing.expectEqual(id, event.id);
        const schedule = store.records.get(event.id).?.work.construction;
        try std.testing.expectEqual(schedule.finish_ms, event.at);
        index.finish(site, schedule.cell_index);
        store.retire(event.id);
    }
    try std.testing.expect(index.nextRecovered(store.records) == null);
    try std.testing.expectEqual(@as(usize, 0), index.recovered_count);
    try std.testing.expectEqual(@as(u64, 0), index.recovered_first);
    try std.testing.expectEqual(@as(u64, 0), index.recovered_last);
    try std.testing.expectEqual(@as(u32, 0), index.count(site));
    try std.testing.expectEqual(@as(u32, 0), index.targets.count());
    try std.testing.expectEqual(@as(usize, 0), index.deadlines.count());
    try std.testing.expectEqual(@as(usize, 0), index.waiting.len);
    try store.validate();
}
