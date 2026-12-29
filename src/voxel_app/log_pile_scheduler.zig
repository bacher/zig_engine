//! Rebuildable pickup opportunities. The pile owns stock and its departure
//! deadline. This index only retains runnable work and local search cursors.
const std = @import("std");
const pile = @import("log_pile.zig");
const geometry = @import("supply_geometry.zig");
const warehouses = @import("warehouse_state.zig");
const DeadlineQueue = @import("deadline_queue.zig");
const List = std.DoublyLinkedList;
const Allocator = std.mem.Allocator;

pub const Id = u64;
const Cell = pile.Cell;
// Workbench reach is slightly wider than the one-cell quarry supply range.
const radius = 2 * geometry.warehouse_reach_metres + 7;

pub const Route = struct {
    destination: warehouses.Identity,
    food: u64,
    priority: enum { bench, target, spare },
    order: u128, // cyclic bench ID distance or squared distance to storage

    fn precedes(self: Route, other: Route) bool {
        if (self.priority != other.priority) return @backingInt(self.priority) < @backingInt(other.priority);
        if (self.order != other.order) return self.order < other.order;
        return self.destination.id < other.destination.id;
    }
};

pub const Search = struct {
    area: geometry.BucketRange,
    revision: u64,
    bucket_index: usize = 0,
    member_index: usize = 0,
    member_revision: u64 = 0,
    storage: ?warehouses.balance.Query = null,
    best: ?Route = null,
    unfunded: ?Route = null,
    matched: bool = false,

    pub fn consider(self: *Search, route: Route, affordable: bool) void {
        if (affordable) {
            if (self.best == null or route.precedes(self.best.?)) self.best = route;
        } else if (self.unfunded == null or route.food < self.unfunded.?.food) {
            self.unfunded = route;
        }
    }
};

const Bucket = struct {
    key: Cell,
    revision: u64 = 0,
    members: List = .{},
    cursor: ?*List.Node = null,
    repeat: bool = false,
    wake: List.Node = .{},
};

const ReadWait = struct {
    id: u32,
    waiters: List = .{},
    wake_end: ?*List.Node = null,
    wake: List.Node = .{},
};

pub const Entry = struct {
    identity: pile.Instance,
    bucket: *Bucket,
    last_bench: Id = 0,
    search: ?Search = null,
    queue: Queue = .idle,
    read: ?*ReadWait = null,
    member: List.Node = .{},
    node: List.Node = .{},

    const Queue = enum { idle, ready, cooldown, capacity, read, retry };

    pub fn reset(self: *Entry, world: Cell) void {
        self.search = .{
            .area = .init(world, geometry.cellCenter(self.identity.root), radius),
            .revision = self.bucket.revision,
        };
    }

    pub fn searchCurrent(self: *const Entry) bool {
        return if (self.search) |search| search.revision == self.bucket.revision else false;
    }
};

pub const State = struct {
    entries: std.AutoHashMapUnmanaged(Id, *Entry) = .empty,
    buckets: std.AutoHashMapUnmanaged(Cell, *Bucket) = .empty,
    reads: std.AutoHashMapUnmanaged(u32, *ReadWait) = .empty,
    deadlines: DeadlineQueue = .{},
    ready_piles: List = .{},
    capacity_waiters: List = .{},
    retry_waiters: List = .{},
    bucket_wakes: List = .{},
    read_wakes: List = .{},
    capacity_wake_end: ?*List.Node = null,
    retry_wake_end: ?*List.Node = null,
    wake_first: bool = true,

    pub fn deinit(self: *State, allocator: Allocator) void {
        var entries = self.entries.valueIterator();
        while (entries.next()) |entry| allocator.destroy(entry.*);
        var buckets = self.buckets.valueIterator();
        while (buckets.next()) |bucket| allocator.destroy(bucket.*);
        var reads = self.reads.valueIterator();
        while (reads.next()) |read| allocator.destroy(read.*);
        self.entries.deinit(allocator);
        self.buckets.deinit(allocator);
        self.reads.deinit(allocator);
        self.deadlines.deinit(allocator);
    }

    /// Reserve every requeue resource before a pile is created or restored.
    pub fn add(self: *State, allocator: Allocator, record: pile.Record, now: u64) !void {
        try self.entries.ensureUnusedCapacity(allocator, 1);
        try self.deadlines.ensureTotalCapacity(allocator, self.entries.count() + 1);
        const entry = try allocator.create(Entry);
        errdefer allocator.destroy(entry);
        const key = geometry.spatialBucket(record.identity.root);
        const bucket = self.buckets.get(key) orelse new: {
            const allocated = try allocator.create(Bucket);
            errdefer allocator.destroy(allocated);
            allocated.* = .{ .key = key };
            try self.buckets.put(allocator, key, allocated);
            break :new allocated;
        };
        entry.* = .{ .identity = record.identity, .bucket = bucket };
        bucket.members.append(&entry.member);
        self.entries.putAssumeCapacityNoClobber(record.identity.lifetime, entry);
        self.stockChanged(allocator, record, now);
    }

    pub fn stockChanged(self: *State, allocator: Allocator, record: pile.Record, now: u64) void {
        const id = record.identity.lifetime;
        const entry = self.entries.get(id) orelse return;
        self.unlink(allocator, entry);
        entry.search = null;
        if (record.stock == 0) {
            const bucket = entry.bucket;
            if (bucket.cursor == &entry.member) {
                bucket.cursor = entry.member.next;
                if (bucket.cursor == null) self.finishBucketPass(bucket);
            }
            bucket.members.remove(&entry.member);
            if (bucket.members.first == null) {
                if (bucket.cursor != null) self.bucket_wakes.remove(&bucket.wake);
                _ = self.buckets.remove(bucket.key);
                allocator.destroy(bucket);
            }
            _ = self.entries.remove(id);
            allocator.destroy(entry);
        } else if (record.next_dispatch_ms > now) {
            entry.queue = .cooldown;
            self.deadlines.setAssumeCapacity(.{ .id = id, .deadline = .{ .milliseconds = record.next_dispatch_ms } });
        } else self.enqueue(entry);
    }

    pub fn notifyDestination(self: *State, world: Cell, center: geometry.Center) void {
        if (self.entries.count() == 0) return;
        const area: geometry.BucketRange = .init(world, center, radius);
        for (0..area.len()) |i| {
            const bucket = self.buckets.get(area.at(i)) orelse continue;
            bucket.revision +%= 1;
            if (bucket.cursor != null) {
                bucket.repeat = true;
            } else {
                bucket.cursor = bucket.members.first.?;
                self.bucket_wakes.append(&bucket.wake);
            }
        }
    }

    pub fn wakeFood(self: *State, id: Id, admitted: bool) void {
        const entry = self.entries.get(id) orelse return;
        if (entry.queue != .idle and entry.queue != .ready) return;
        if (!admitted) entry.search = null;
        if (entry.queue == .idle) self.enqueue(entry);
    }

    pub fn foodRunnable(self: *const State, id: Id) bool {
        const entry = self.entries.get(id) orelse return false;
        return entry.queue == .ready;
    }

    pub fn wakeCapacity(self: *State) void {
        self.capacity_wake_end = self.capacity_waiters.last;
    }

    pub fn waitForCapacity(self: *State, entry: *Entry) void {
        entry.queue = .capacity;
        self.capacity_waiters.append(&entry.node);
    }

    pub fn wakeRetries(self: *State) void {
        self.retry_wake_end = self.retry_waiters.last;
    }

    pub fn retryLater(self: *State, entry: *Entry) void {
        entry.queue = .retry;
        self.retry_waiters.append(&entry.node);
    }

    pub fn waitForRead(self: *State, allocator: Allocator, entry: *Entry, id: u32) !void {
        const read = self.reads.get(id) orelse new: {
            const allocated = try allocator.create(ReadWait);
            errdefer allocator.destroy(allocated);
            allocated.* = .{ .id = id };
            try self.reads.put(allocator, id, allocated);
            break :new allocated;
        };
        entry.queue = .read;
        entry.read = read;
        read.waiters.append(&entry.node);
    }

    pub fn wakeRead(self: *State, id: u32) void {
        const read = self.reads.get(id) orelse return;
        if (read.wake_end == null) self.read_wakes.append(&read.wake);
        read.wake_end = read.waiters.last.?;
    }

    pub fn nextDeadline(self: *const State) ?u64 {
        return if (self.deadlines.first()) |event| event.deadline.milliseconds else null;
    }

    pub fn ready(self: *const State, now: u64) bool {
        return self.ready_piles.first != null or self.wakePending(now);
    }

    fn wakePending(self: *const State, now: u64) bool {
        return self.bucket_wakes.first != null or self.read_wakes.first != null or
            self.capacity_wake_end != null or self.retry_wake_end != null or
            (if (self.nextDeadline()) |at| at <= now else false);
    }

    /// One step either promotes a waiter or processes one search examination.
    /// Alternate promotion with the ready FIFO when both have work.
    pub fn pop(self: *State, allocator: Allocator, now: u64) ?*Entry {
        if ((self.wake_first or self.ready_piles.first == null) and self.wakePending(now)) {
            self.wake_first = false;
            self.promote(allocator, now);
            return null;
        }
        self.wake_first = true;
        const node = self.ready_piles.popFirst() orelse return null;
        const entry: *Entry = @alignCast(@fieldParentPtr("node", node));
        entry.queue = .idle;
        return entry;
    }

    pub fn enqueue(self: *State, entry: *Entry) void {
        std.debug.assert(entry.queue == .idle);
        entry.queue = .ready;
        self.ready_piles.append(&entry.node);
    }

    fn promote(self: *State, allocator: Allocator, now: u64) void {
        const entry: *Entry = candidate: {
            if (self.deadlines.first()) |event| {
                if (event.deadline.milliseconds <= now) break :candidate self.entries.get(event.id).?;
            }
            if (self.read_wakes.first) |node| {
                const read: *ReadWait = @fieldParentPtr("wake", node);
                break :candidate @alignCast(@fieldParentPtr("node", read.waiters.first.?));
            }
            if (self.capacity_wake_end != null) break :candidate @alignCast(@fieldParentPtr("node", self.capacity_waiters.first.?));
            if (self.retry_wake_end != null) break :candidate @alignCast(@fieldParentPtr("node", self.retry_waiters.first.?));
            const bucket: *Bucket = @fieldParentPtr("wake", self.bucket_wakes.first.?);
            const member = bucket.cursor.?;
            bucket.cursor = member.next;
            if (bucket.cursor == null) {
                self.finishBucketPass(bucket);
            } else {
                self.bucket_wakes.remove(&bucket.wake);
                self.bucket_wakes.append(&bucket.wake);
            }
            const pile_entry: *Entry = @alignCast(@fieldParentPtr("member", member));
            if (pile_entry.queue == .idle and !pile_entry.searchCurrent()) self.enqueue(pile_entry);
            return;
        };
        self.unlink(allocator, entry);
        self.enqueue(entry);
    }

    fn finishBucketPass(self: *State, bucket: *Bucket) void {
        self.bucket_wakes.remove(&bucket.wake);
        if (bucket.repeat) {
            bucket.repeat = false;
            bucket.cursor = bucket.members.first;
            if (bucket.cursor != null) self.bucket_wakes.append(&bucket.wake);
        }
    }

    fn unlink(self: *State, allocator: Allocator, entry: *Entry) void {
        switch (entry.queue) {
            .idle => {},
            .ready => self.ready_piles.remove(&entry.node),
            .cooldown => self.deadlines.remove(entry.identity.lifetime),
            .capacity => unlinkWaiter(&self.capacity_waiters, &self.capacity_wake_end, &entry.node),
            .retry => unlinkWaiter(&self.retry_waiters, &self.retry_wake_end, &entry.node),
            .read => {
                const read = entry.read.?;
                const waking = read.wake_end != null;
                unlinkWaiter(&read.waiters, &read.wake_end, &entry.node);
                if (waking and read.wake_end == null) self.read_wakes.remove(&read.wake);
                if (read.waiters.first == null) {
                    _ = self.reads.remove(read.id);
                    allocator.destroy(read);
                }
                entry.read = null;
            },
        }
        entry.queue = .idle;
    }
    // Keep retries that rejoin this queue outside the current wake, even if
    // earlier entries have yet to be processed.
    fn unlinkWaiter(list: *List, wake_end: *?*List.Node, node: *List.Node) void {
        if (wake_end.* == node) wake_end.* = node.prev;
        list.remove(node);
    }
};

test "log pile waiters rejoin behind the current capacity wake" {
    const allocator = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(allocator);
    try state.add(allocator, .{ .identity = .{ .root = .{ 1, 1, 1 }, .lifetime = 1 }, .root_height = 2, .stock = 2 }, 0);
    try state.add(allocator, .{ .identity = .{ .root = .{ 2, 1, 1 }, .lifetime = 2 }, .root_height = 2, .stock = 2 }, 0);
    state.waitForCapacity(state.pop(allocator, 0).?);
    state.waitForCapacity(state.pop(allocator, 0).?);
    try std.testing.expect(!state.ready(0));

    state.wakeCapacity();
    for (1..3) |id| {
        try std.testing.expectEqual(null, state.pop(allocator, 0)); // promote
        const entry = state.pop(allocator, 0).?;
        try std.testing.expectEqual(id, entry.identity.lifetime);
        state.waitForCapacity(entry);
    }
    try std.testing.expect(!state.ready(0));
}
