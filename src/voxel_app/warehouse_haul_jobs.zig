//! Timed one-block warehouse cargo. Accepted deliveries own all cargo and
//! promises; this arrival heap is disposable and bounded by live haul jobs.
const std = @import("std");
const geometry = @import("supply_geometry.zig");
pub const Identity = @import("construction_state.zig").Identity;
pub const Cell = geometry.Cell;
pub const Start = struct { id: u64, source: Identity, destination: Identity };
pub const dispatch_interval_ms: u64 = 1000;

pub const Schedule = struct {
    pickup: Cell,
    dropoff: Cell,
    dispatch_ms: u64,
    arrival_ms: u64,
    food_cost: u64,

    pub fn validate(self: Schedule, world_size: Cell) !void {
        const travel = geometry.haul(world_size, self.pickup, self.dropoff) catch return error.InvalidJobSchedule;
        if (self.arrival_ms != try std.math.add(u64, self.dispatch_ms, travel.milliseconds) or
            self.food_cost != travel.food) return error.InvalidJobSchedule;
    }
};

pub const ValidationDispatch = struct {
    source: u64,
    dispatch_ms: u64,

    fn less(_: void, a: ValidationDispatch, b: ValidationDispatch) bool {
        return a.source < b.source or (a.source == b.source and a.dispatch_ms < b.dispatch_ms);
    }
};

/// Only live jobs need scratch space; retired dispatches are represented by the
/// durable source deadline. Sources cannot issue two departures in one second.
pub fn validateDispatches(dispatches: []ValidationDispatch) !void {
    std.mem.sort(ValidationDispatch, dispatches, {}, ValidationDispatch.less);
    for (dispatches[0..dispatches.len -| 1], dispatches[@min(1, dispatches.len)..]) |first, second| {
        if (first.source == second.source and second.dispatch_ms - first.dispatch_ms < dispatch_interval_ms) return error.InvalidJobSchedule;
    }
}

pub const Event = struct {
    id: u64,
    at: u64,

    fn less(a: Event, b: Event) bool {
        return a.at < b.at or (a.at == b.at and a.id < b.id);
    }
};
pub const Parked = struct { event: Event, revision: u64 };

pub const Index = struct {
    deadlines: std.ArrayList(Event) = .empty,
    /// Failed arrivals retain their cargo while unrelated due jobs continue.
    /// Retry cohorts are chosen by the service when their prerequisites change.
    parked: std.Deque(Parked) = .empty,

    pub fn deinit(self: *Index, a: std.mem.Allocator) void {
        self.deadlines.deinit(a);
        self.parked.deinit(a);
        self.* = .{};
    }

    pub fn prepare(self: *Index, a: std.mem.Allocator) !void {
        const total = self.deadlines.items.len + self.parked.len + 1;
        try self.deadlines.ensureTotalCapacity(a, total);
        try self.parked.ensureTotalCapacity(a, total);
    }

    pub fn install(self: *Index, id: u64, schedule: Schedule) void {
        self.deadlines.appendAssumeCapacity(.{ .id = id, .at = schedule.arrival_ms });
        var index = self.deadlines.items.len - 1;
        while (index != 0) {
            const parent = (index - 1) / 2;
            if (!Event.less(self.deadlines.items[index], self.deadlines.items[parent])) break;
            std.mem.swap(Event, &self.deadlines.items[index], &self.deadlines.items[parent]);
            index = parent;
        }
    }

    pub fn peek(self: *const Index) ?Event {
        return if (self.deadlines.items.len == 0) null else self.deadlines.items[0];
    }

    /// The caller removes the event from its previous queue before parking it.
    pub fn park(self: *Index, event: Event, revision: u64) void {
        self.parked.pushBackAssumeCapacity(.{ .event = event, .revision = revision });
    }

    pub fn nextParked(self: *const Index) ?Parked {
        return if (self.parked.len != 0) self.parked.buffer[self.parked.head] else null;
    }

    pub fn popParked(self: *Index) void {
        _ = self.parked.popFront().?;
    }

    /// Complete the handover or park this event in the same executor turn.
    /// A refused transition retains its arrival and reservation in that queue.
    pub fn pop(self: *Index) void {
        const tail = self.deadlines.pop().?;
        if (self.deadlines.items.len == 0) return;
        self.deadlines.items[0] = tail;
        var index: usize = 0;
        while (index * 2 + 1 < self.deadlines.items.len) {
            var child = index * 2 + 1;
            if (child + 1 < self.deadlines.items.len and Event.less(self.deadlines.items[child + 1], self.deadlines.items[child])) child += 1;
            if (!Event.less(self.deadlines.items[child], self.deadlines.items[index])) break;
            std.mem.swap(Event, &self.deadlines.items[index], &self.deadlines.items[child]);
            index = child;
        }
    }

    pub fn rebuild(self: *Index, a: std.mem.Allocator, records: anytype) !void {
        var replacement: Index = .{};
        errdefer replacement.deinit(a);
        var jobs = records.valueIterator();
        while (jobs.next()) |job| {
            const schedule = job.warehouseHaulSchedule() orelse continue;
            try replacement.prepare(a);
            replacement.install(job.id, schedule);
        }
        self.deinit(a);
        self.* = replacement;
    }
};

test "warehouse haul deadline index rebuilds live arrivals in time and ID order" {
    const a = std.testing.allocator;
    const deliveries = @import("warehouse_deliveries.zig");
    const source: Identity = .{ .world_session = 1, .kind = .warehouse, .id = 1, .lifetime = 1 };
    const destination: Identity = .{ .world_session = 1, .kind = .warehouse, .id = 2, .lifetime = 2 };
    var records: deliveries.Store = .{};
    defer records.deinit(a);
    var index: Index = .{};
    defer index.deinit(a);
    for (1..33) |id| {
        const schedule: Schedule = .{ .pickup = .{ 1, 10, 20 }, .dropoff = .{ 3, 10, 20 }, .dispatch_ms = 1000 * (id % 3), .arrival_ms = 1000 * (id % 3 + 1), .food_cost = 20 };
        try records.prepare(a);
        records.install(.{ .id = id, .intent = .{ .source = source, .destination = destination, .material = .dirt, .quantity = 1 }, .cargo = 1, .remaining_promise = 1, .work = .{ .warehouse_haul = schedule } });
    }
    try records.prepare(a);
    records.install(.{ .id = 33, .intent = .{ .source = source, .destination = destination, .material = .dirt, .quantity = 1 }, .cargo = 1, .remaining_promise = 1 });
    try index.rebuild(a, records.records);
    try std.testing.expectEqual(@as(usize, 32), index.deadlines.items.len);
    var previous: ?Event = null;
    var count: usize = 0;
    while (index.peek()) |event| {
        if (previous) |before| try std.testing.expect(Event.less(before, event));
        try std.testing.expectEqual(event.at, records.records.get(event.id).?.work.warehouse_haul.arrival_ms);
        previous = event;
        index.pop();
        records.retire(event.id);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 32), count);
    try std.testing.expectEqual(@as(u32, 1), records.records.count());
    try index.rebuild(a, records.records);
    try std.testing.expect(index.peek() == null);
    try records.validate();
}

test "warehouse haul restored dispatches reject source pacing violations" {
    var valid = [_]ValidationDispatch{ .{ .source = 1, .dispatch_ms = 1000 }, .{ .source = 2, .dispatch_ms = 0 }, .{ .source = 1, .dispatch_ms = 0 } };
    try validateDispatches(&valid);
    var duplicate = [_]ValidationDispatch{ .{ .source = 1, .dispatch_ms = 1000 }, .{ .source = 1, .dispatch_ms = 1000 } };
    try std.testing.expectError(error.InvalidJobSchedule, validateDispatches(&duplicate));
    var early = [_]ValidationDispatch{ .{ .source = 1, .dispatch_ms = 999 }, .{ .source = 1, .dispatch_ms = 0 } };
    try std.testing.expectError(error.InvalidJobSchedule, validateDispatches(&early));
}
