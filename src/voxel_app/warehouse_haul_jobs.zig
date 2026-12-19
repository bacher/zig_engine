//! Timed one-block warehouse and workbench cargo. Accepted deliveries own all
//! cargo and promises; this arrival heap is disposable and bounded by live jobs.
const std = @import("std");
const geometry = @import("supply_geometry.zig");
const food = @import("food.zig");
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

    fn compare(_: void, a: Event, b: Event) std.math.Order {
        return if (a.at == b.at) std.math.order(a.id, b.id) else std.math.order(a.at, b.at);
    }
};
pub const Parked = struct { event: Event, revision: u64 };

pub const Index = struct {
    deadlines: std.ArrayList(Event) = .empty,
    /// Food can be settled by destination before the global deadline pass.
    food_positions: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    /// Failed arrivals retain their cargo while unrelated due jobs continue.
    /// Explicit recovery rebuilds deadlines from the accepted deliveries.
    parked: std.Deque(Parked) = .empty,

    pub fn deinit(self: *Index, a: std.mem.Allocator) void {
        self.deadlines.deinit(a);
        self.food_positions.deinit(a);
        self.parked.deinit(a);
        self.* = .{};
    }

    pub fn prepare(self: *Index, a: std.mem.Allocator) !void {
        const total = self.deadlines.items.len + self.parked.len + 1;
        try self.deadlines.ensureTotalCapacity(a, total);
        try self.parked.ensureTotalCapacity(a, total);
    }

    pub fn prepareFood(self: *Index, a: std.mem.Allocator) !void {
        try self.prepare(a);
        try self.food_positions.ensureUnusedCapacity(a, 1);
    }

    pub fn installFood(self: *Index, id: u64, schedule: Schedule) void {
        self.food_positions.putAssumeCapacityNoClobber(id, self.deadlines.items.len);
        self.install(id, schedule);
    }

    pub fn install(self: *Index, id: u64, schedule: Schedule) void {
        self.deadlines.appendAssumeCapacity(.{ .id = id, .at = schedule.arrival_ms });
        self.siftUp(self.deadlines.items.len - 1);
    }

    fn swap(self: *Index, first: usize, second: usize) void {
        std.mem.swap(Event, &self.deadlines.items[first], &self.deadlines.items[second]);
        inline for (.{ first, second }) |index| {
            if (self.food_positions.getPtr(self.deadlines.items[index].id)) |position| position.* = index;
        }
    }

    fn siftUp(self: *Index, start: usize) void {
        var index = start;
        while (index != 0) {
            const parent = (index - 1) / 2;
            if (!Event.less(self.deadlines.items[index], self.deadlines.items[parent])) break;
            self.swap(index, parent);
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
        self.removeAt(0);
    }

    pub fn removeFood(self: *Index, id: u64) void {
        if (self.food_positions.get(id)) |index| self.removeAt(index);
    }

    fn removeAt(self: *Index, start: usize) void {
        _ = self.food_positions.remove(self.deadlines.items[start].id);
        const tail = self.deadlines.pop().?;
        if (start == self.deadlines.items.len) return;
        self.deadlines.items[start] = tail;
        if (self.food_positions.getPtr(tail.id)) |position| position.* = start;
        if (start != 0 and Event.less(tail, self.deadlines.items[(start - 1) / 2])) {
            self.siftUp(start);
            return;
        }
        var index = start;
        while (index * 2 + 1 < self.deadlines.items.len) {
            var child = index * 2 + 1;
            if (child + 1 < self.deadlines.items.len and Event.less(self.deadlines.items[child + 1], self.deadlines.items[child])) child += 1;
            if (!Event.less(self.deadlines.items[child], self.deadlines.items[index])) break;
            self.swap(index, child);
            index = child;
        }
    }

    pub fn rebuild(self: *Index, a: std.mem.Allocator, records: anytype) !void {
        var replacement: Index = .{};
        errdefer replacement.deinit(a);
        var jobs = records.valueIterator();
        while (jobs.next()) |job| {
            const schedule = job.timedHaulSchedule() orelse continue;
            if (job.work == .food_haul) {
                try replacement.prepareFood(a);
                replacement.installFood(job.id, schedule);
            } else {
                try replacement.prepare(a);
                replacement.install(job.id, schedule);
            }
        }
        self.deinit(a);
        self.* = replacement;
    }
};

/// Sparse queues for destinations with live food cargo. Arrivals at the same
/// warehouse are always applied in (scheduled time, delivery ID) order.
pub const FoodArrivals = struct {
    const Queue = std.PriorityQueue(Event, void, Event.compare);
    // Positive cargo can cross at most 19 spoilage ticks. A destination may
    // accept another trip only before its earliest outstanding arrival.
    pub const tick_slots = food.units_per_crate / food.units_lost_per_tick;
    const Destination = struct {
        events: Queue = .empty,
        units: [tick_slots]u32 = @splat(0),
    };

    pub const BatchIterator = struct {
        units: *const [tick_slots]u32,
        tick: u64,
        remaining: usize = tick_slots,

        pub fn peek(self: BatchIterator) ?food.Tick {
            return if (self.remaining == 0) null else @fromBackingInt(self.tick);
        }

        pub fn take(self: *BatchIterator) u32 {
            std.debug.assert(self.remaining != 0);
            const amount = self.units[self.tick % tick_slots];
            self.tick += 1;
            self.remaining -= 1;
            return amount;
        }
    };

    destinations: std.AutoHashMapUnmanaged(u64, Destination) = .empty,

    pub fn deinit(self: *FoodArrivals, a: std.mem.Allocator) void {
        var queues = self.destinations.valueIterator();
        while (queues.next()) |queue| queue.events.deinit(a);
        self.destinations.deinit(a);
        self.* = .{};
    }

    pub fn prepare(self: *FoodArrivals, a: std.mem.Allocator, destination: u64) !void {
        const entry = try self.destinations.getOrPut(a, destination);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        errdefer if (!entry.found_existing) {
            _ = self.destinations.remove(destination);
        };
        try entry.value_ptr.events.ensureUnusedCapacity(a, 1);
    }

    pub fn install(self: *FoodArrivals, a: std.mem.Allocator, destination: u64, event: Event, units: u16) void {
        const queue = self.destinations.getPtr(destination).?;
        std.debug.assert(queue.events.capacity() > queue.events.count());
        const tick = food.Tick.at(.{ .milliseconds = event.at });
        queue.units[@backingInt(tick) % tick_slots] += units;
        queue.events.push(a, event) catch unreachable;
    }

    pub fn peek(self: *const FoodArrivals, destination: u64) ?Event {
        const queue = self.destinations.getPtr(destination) orelse return null;
        return queue.events.peek();
    }

    pub fn batches(self: *const FoodArrivals, destination: u64) ?BatchIterator {
        const queue = self.destinations.getPtr(destination) orelse return null;
        const first = queue.events.peek() orelse return null;
        const tick = food.Tick.at(.{ .milliseconds = first.at });
        return .{ .units = &queue.units, .tick = @backingInt(tick) };
    }

    pub fn pop(self: *FoodArrivals, a: std.mem.Allocator, destination: u64, units: u16) void {
        const queue = self.destinations.getPtr(destination).?;
        const event = queue.events.pop().?;
        const tick = food.Tick.at(.{ .milliseconds = event.at });
        queue.units[@backingInt(tick) % tick_slots] -= units;
        if (queue.events.items.len == 0) {
            queue.events.deinit(a);
            _ = self.destinations.remove(destination);
        }
    }

    pub fn estimatedOwnedBytes(self: FoodArrivals) usize {
        var size: usize = @as(usize, self.destinations.capacity()) * (@sizeOf(u64) + @sizeOf(Destination) + 1);
        var queues = self.destinations.valueIterator();
        while (queues.next()) |queue| size += queue.events.capacity() * @sizeOf(Event);
        return size;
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
        const schedule: Schedule = .{ .pickup = .{ 1, 10, 20 }, .dropoff = .{ 3, 10, 20 }, .dispatch_ms = 1000 * (id % 3), .arrival_ms = 1000 * (id % 3 + 1), .food_cost = 4 };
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

test "food freight settles an arbitrary destination without disturbing earlier global events" {
    const a = std.testing.allocator;
    var global: Index = .{};
    defer global.deinit(a);
    var destinations: FoodArrivals = .{};
    defer destinations.deinit(a);
    for ([_]struct { id: u64, at: u64, destination: u64 }{
        .{ .id = 1, .at = 300, .destination = 2 },
        .{ .id = 2, .at = 100, .destination = 1 },
        .{ .id = 3, .at = 200, .destination = 2 },
        .{ .id = 4, .at = 500, .destination = 2 },
        .{ .id = 5, .at = 150, .destination = 1 },
        .{ .id = 6, .at = 300, .destination = 2 },
    }) |job| {
        try global.prepareFood(a);
        try destinations.prepare(a, job.destination);
        const event: Event = .{ .id = job.id, .at = job.at };
        global.installFood(job.id, .{ .pickup = undefined, .dropoff = undefined, .dispatch_ms = 0, .arrival_ms = job.at, .food_cost = 0 });
        destinations.install(a, job.destination, event, 1);
    }
    for ([_]u64{ 3, 1, 6, 4 }) |id| {
        try std.testing.expectEqual(id, destinations.peek(2).?.id);
        try std.testing.expectEqual(2, global.peek().?.id);
        global.removeFood(id);
        destinations.pop(a, 2, 1);
    }
    try std.testing.expectEqual(null, destinations.peek(2));
    global.pop();
    try std.testing.expectEqual(5, global.peek().?.id);
    global.removeFood(5);
    try std.testing.expectEqual(null, global.peek());
    try std.testing.expectEqual(0, global.food_positions.count());
}
