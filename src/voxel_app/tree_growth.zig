//! Worker-owned schedules for immature planted trees.
const std = @import("std");
const shapes = @import("tree_shapes.zig");
const ownership = @import("tree_ownership.zig");
const Time = @import("world_clock.zig").Time;
const DeadlineQueue = @import("deadline_queue.zig");
const ChunkId = @import("consts.zig").ChunkId;

pub const Id = u64;
const no_id = 0;
pub const max_records = 1_000_000;

pub const Stage = enum(u8) {
    sapling = 0,
    young = 1,

    pub fn durationMs(self: Stage) u64 {
        return switch (self) {
            .sapling => 10 * std.time.ms_per_min,
            .young => 20 * std.time.ms_per_min,
        };
    }

    fn shape(self: Stage) shapes.ShapeId {
        return switch (self) {
            .sapling => .sapling,
            .young => .young,
        };
    }

    fn deadline(self: Stage, now: Time) !Time {
        return .{
            .milliseconds = std.math.add(u64, now.milliseconds, self.durationMs()) catch return error.TreeGrowthClockOverflow,
            .sub_ms_ns = now.sub_ms_ns,
        };
    }
};

pub const Record = struct {
    instance: ownership.Instance,
    adult: shapes.Variant,
    stage: Stage,
    due: Time,
    waiting: bool = false,

    pub fn current(self: Record) ownership.Record {
        return self.owned(self.stage.shape());
    }

    pub fn next(self: Record) ownership.Record {
        return self.owned(switch (self.stage) {
            .sapling => .young,
            .young => self.adult.shape_id,
        });
    }

    pub fn adultDescriptor(self: Record) shapes.Descriptor {
        return .{ .root = self.instance.root, .variant = self.adult };
    }

    fn owned(self: Record, shape_id: shapes.ShapeId) ownership.Record {
        return ownership.Record.planted(.{
            .root = self.instance.root,
            .variant = .{ .shape_id = shape_id, .quarter_turns = self.adult.quarter_turns },
        }, self.instance.lifetime);
    }

    pub fn validate(self: Record, size: shapes.WorldCell, now: Time) error{InvalidTreeGrowth}!void {
        const duration = self.stage.durationMs();
        if (self.instance.lifetime == no_id or self.instance.root[2] == 0 or
            self.adult.shape_id == .sapling or self.adult.shape_id == .young or
            !self.current().descriptor.fits(size) or !self.adultDescriptor().fits(size) or
            !self.due.isValid() or self.due.milliseconds < duration) return error.InvalidTreeGrowth;
        const start: Time = .{ .milliseconds = self.due.milliseconds - duration, .sub_ms_ns = self.due.sub_ms_ns };
        if (Time.order(start, now) == .gt or (self.waiting and Time.order(self.due, now) == .gt)) return error.InvalidTreeGrowth;
    }
};

/// Index one current blocker. Claims and physical occupancy share the cell
/// dependency. Body exits and read completion have their own notifications.
pub const Dependency = union(enum) {
    cell: shapes.WorldCell,
    body: shapes.WorldCell,
    chunk: ChunkId,
    food_expiry: shapes.WorldCell,
    blueprint: u64,
    capture: ChunkId,
    read_pressure,
};

pub const ReadRetry = struct { id: ChunkId, failure: anyerror, at: i96 };
pub const ReadWaiter = struct { tree: Record, working_set: u32 };

const FailedRead = struct {
    reason: anyerror,
    retry_at: ?i96,
};

const Group = struct {
    dependency: Dependency,
    first: Id = no_id,
    wake: std.DoublyLinkedList.Node = .{},
    pending: bool = false,
    failed_read: ?FailedRead = null,
};

const Link = struct {
    group: ?*Group = null,
    previous: Id = no_id,
    next: Id = no_id,
};

const Entry = struct {
    record: Record,
    link: ?Link = null,
    read_working_set: u32 = 0,
};

pub const Advance = struct {
    from: Record,
    next_due: ?Time,

    pub fn replacement(self: Advance) ownership.Record {
        return self.from.next();
    }
};

pub const State = struct {
    world_size: shapes.WorldCell = @splat(0),
    next_id: Id = 1,
    revision: u64 = 0,
    records: std.AutoHashMapUnmanaged(Id, Entry) = .empty,
    roots: std.AutoHashMapUnmanaged(shapes.WorldCell, Id) = .empty,
    deadlines: DeadlineQueue = .{},
    parked: std.AutoHashMapUnmanaged(Dependency, *Group) = .empty,
    waking: std.DoublyLinkedList = .{},
    read_retries: std.DoublyLinkedList = .{},
    failed_reads: std.DoublyLinkedList = .{},
    chunk_wait_groups: u32 = 0,
    retry_first: Id = no_id,
    retry_last: Id = no_id,

    pub fn init(world_size: shapes.WorldCell) State {
        return .{ .world_size = world_size };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var groups = self.parked.valueIterator();
        while (groups.next()) |group| allocator.destroy(group.*);
        while (self.waking.popFirst()) |node| {
            const group: *Group = @alignCast(@fieldParentPtr("wake", node));
            allocator.destroy(group);
        }
        self.parked.deinit(allocator);
        self.deadlines.deinit(allocator);
        self.roots.deinit(allocator);
        self.records.deinit(allocator);
    }

    pub fn count(self: *const State) u32 {
        return self.records.count();
    }

    pub fn get(self: *const State, id: Id) ?Record {
        return if (self.records.getPtr(id)) |entry| entry.record else null;
    }

    pub fn at(self: *const State, root: shapes.WorldCell) ?Record {
        return self.get(self.roots.get(root) orelse return null);
    }

    /// Call after the authority checks planting and before any semantic writes.
    /// The returned plan is valid only within the same worker turn.
    pub fn preparePlant(self: *State, allocator: std.mem.Allocator, seed: u64, root: [3]i64, now: Time) !Record {
        const adult = shapes.choosePlantedAdult(seed, root, self.world_size) orelse return error.NoFittingTree;
        return self.prepareChosenPlant(allocator, adult, now);
    }

    pub fn prepareChosenPlant(self: *State, allocator: std.mem.Allocator, adult: shapes.Descriptor, now: Time) !Record {
        if (self.count() >= max_records) return error.TreeGrowthCapacity;
        if (self.next_id == std.math.maxInt(Id)) return error.TreeLifetimeExhausted;
        const record: Record = .{
            .instance = .{ .root = adult.root, .lifetime = self.next_id },
            .adult = adult.variant,
            .stage = .sapling,
            .due = try Stage.sapling.deadline(now),
        };
        try record.validate(self.world_size, now);
        if (self.roots.contains(adult.root)) return error.DuplicateTreeRoot;
        try self.reserve(allocator, self.count() + 1);
        return record;
    }

    pub fn commitPlant(self: *State, record: Record) void {
        std.debug.assert(record.instance.lifetime == self.next_id);
        self.insertAssumeCapacity(record);
        self.next_id += 1;
        self.revision +%= 1;
    }

    pub fn reserve(self: *State, allocator: std.mem.Allocator, capacity: u32) !void {
        if (capacity > max_records) return error.TreeGrowthCapacity;
        try self.records.ensureTotalCapacity(allocator, capacity);
        try self.roots.ensureTotalCapacity(allocator, capacity);
        // Keeping a deadline slot for each plant lets a wake requeue it without
        // allocation, even when every blocked plant becomes ready together.
        try self.deadlines.ensureTotalCapacity(allocator, capacity);
    }

    /// The wire reader validates ID order and the saved range. All restored
    /// records, including waiting ones, get one initial eligibility check.
    pub fn insertRestoredAssumeCapacity(self: *State, record: Record) !void {
        if (self.roots.contains(record.instance.root)) return error.DuplicateTreeRoot;
        self.insertAssumeCapacity(record);
    }

    fn insertAssumeCapacity(self: *State, record: Record) void {
        const id = record.instance.lifetime;
        self.roots.putAssumeCapacityNoClobber(record.instance.root, id);
        self.records.putAssumeCapacityNoClobber(id, .{ .record = record });
        self.deadlines.setAssumeCapacity(.{ .id = id, .deadline = record.due });
    }

    pub fn nextDeadline(self: *const State) ?Time {
        return (self.deadlines.first() orelse return null).deadline;
    }

    pub fn due(self: *const State, now: Time) ?Record {
        const event = self.deadlines.first() orelse return null;
        if (Time.order(event.deadline, now) == .gt) return null;
        return self.get(event.id).?;
    }

    fn matchDue(self: *State, expected: Record, now: Time) !*Entry {
        const id = expected.instance.lifetime;
        const entry = self.records.getPtr(id) orelse return error.StaleTreeGrowth;
        if (!entry.record.instance.eql(expected.instance) or entry.record.stage != expected.stage or
            Time.order(entry.record.due, expected.due) != .eq or self.deadlines.deadline(id) == null or
            Time.order(entry.record.due, now) == .gt) return error.StaleTreeGrowth;
        return entry;
    }

    pub fn ready(self: *State, expected: Record, now: Time) !Record {
        return (try self.matchDue(expected, now)).record;
    }

    /// A failed allocation leaves the due event ready. Register a dependency
    /// in the same worker turn as the failed growth check.
    /// Only a terrain, claim or body conflict marks the persisted wait.
    pub fn park(self: *State, allocator: std.mem.Allocator, expected: Record, now: Time, dependency: Dependency) !bool {
        const entry = try self.matchDue(expected, now);
        const group = self.parked.get(dependency) orelse blk: {
            try self.parked.ensureUnusedCapacity(allocator, 1);
            const group = try allocator.create(Group);
            group.* = .{ .dependency = dependency };
            self.parked.putAssumeCapacityNoClobber(dependency, group);
            if (dependency == .chunk) self.chunk_wait_groups += 1;
            break :blk group;
        };
        const id = entry.record.instance.lifetime;
        entry.link = .{ .group = group, .next = group.first };
        if (group.first != no_id) self.records.getPtr(group.first).?.link.?.previous = id;
        group.first = id;
        self.deadlines.remove(id);
        switch (dependency) {
            .chunk, .food_expiry, .capture, .read_pressure => return false,
            else => {},
        }
        if (entry.record.waiting) return false;
        entry.record.waiting = true;
        self.revision +%= 1;
        return true;
    }

    /// Detach every current waiter in constant time. Later waiters on the
    /// same dependency form a separate group, even during a partial drain.
    pub fn notify(self: *State, dependency: Dependency) void {
        const group = (self.parked.fetchRemove(dependency) orelse return).value;
        if (dependency == .chunk) self.chunk_wait_groups -= 1;
        self.unlinkReadFailure(group);
        group.pending = true;
        self.waking.append(&group.wake);
    }

    pub fn rememberReadWorkingSet(self: *State, id: Id, working_set: u32) void {
        self.records.getPtr(id).?.read_working_set = working_set;
    }

    pub fn waitingForChunk(self: *const State, id: ChunkId) ?ReadWaiter {
        const group = self.parked.get(.{ .chunk = id }) orelse return null;
        return self.waitingTree(group.first);
    }

    pub fn waitingTree(self: *const State, tree: Id) ?ReadWaiter {
        _ = self.waitingChunk(tree) orelse return null;
        const entry = self.records.getPtr(tree).?;
        return .{ .tree = entry.record, .working_set = entry.read_working_set };
    }

    pub fn chunkFailure(self: *const State, id: ChunkId) ?anyerror {
        const group = self.parked.get(.{ .chunk = id }) orelse return null;
        return if (group.failed_read) |failure| failure.reason else null;
    }

    pub fn waitingChunk(self: *const State, tree: Id) ?ChunkId {
        const entry = self.records.getPtr(tree) orelse return null;
        const group = (entry.link orelse return null).group orelse return null;
        return if (!group.pending and group.dependency == .chunk) group.dependency.chunk else null;
    }

    /// All waiters share a cooldown measured from the failed read completion.
    pub fn failRead(self: *State, id: ChunkId, reason: anyerror, retry_at: ?i96, new_completion: bool) void {
        const group = self.parked.get(.{ .chunk = id }) orelse return;
        if (group.failed_read != null) {
            if (!new_completion) return;
            self.unlinkReadFailure(group);
        }
        group.failed_read = .{ .reason = reason, .retry_at = retry_at };
        const list = if (retry_at != null) &self.read_retries else &self.failed_reads;
        list.append(&group.wake);
    }

    pub fn nextReadRetry(self: *const State) ?ReadRetry {
        const group: *const Group = @alignCast(@fieldParentPtr("wake", self.read_retries.first orelse return null));
        return readRetry(group);
    }

    pub fn readRetryFor(self: *const State, tree: Id) ?ReadRetry {
        const group = self.parked.get(.{ .chunk = self.waitingChunk(tree) orelse return null }).?;
        if (group.failed_read) |failure| if (failure.retry_at != null) return readRetry(group);
        return null;
    }

    fn readRetry(group: *const Group) ReadRetry {
        const failure = group.failed_read.?;
        return .{ .id = group.dependency.chunk, .failure = failure.reason, .at = failure.retry_at.? };
    }

    pub fn readError(self: *const State) ?anyerror {
        const group: *const Group = @alignCast(@fieldParentPtr("wake", self.failed_reads.first orelse self.read_retries.first orelse return null));
        return group.failed_read.?.reason;
    }

    fn unlinkReadFailure(self: *State, group: *Group) void {
        const failure = group.failed_read orelse return;
        const list = if (failure.retry_at != null) &self.read_retries else &self.failed_reads;
        list.remove(&group.wake);
        group.failed_read = null;
    }

    pub fn hasWakeups(self: *const State) bool {
        return self.waking.first != null;
    }

    pub fn hasRetries(self: *const State) bool {
        return self.retry_first != no_id;
    }

    /// Resource failure must yield even if the allocator cannot park a
    /// dependency. Keep the original world deadline and retry in FIFO order.
    pub fn deferRetry(self: *State, record: Record) void {
        const id = record.instance.lifetime;
        const entry = self.records.getPtr(id).?;
        std.debug.assert(entry.link == null);
        entry.link = .{ .previous = self.retry_last };
        if (self.retry_last == no_id) {
            self.retry_first = id;
        } else {
            self.records.getPtr(self.retry_last).?.link.?.next = id;
        }
        self.retry_last = id;
        self.deadlines.remove(id);
    }

    pub fn promoteRetries(self: *State, allocator: std.mem.Allocator, limit: usize) void {
        for (0..limit) |_| {
            const id = self.retry_first;
            if (id == no_id) break;
            self.requeue(allocator, id);
        }
    }

    pub fn promoteWakeups(self: *State, allocator: std.mem.Allocator, limit: usize) usize {
        var promoted: usize = 0;
        while (promoted < limit) : (promoted += 1) {
            const group: *Group = @alignCast(@fieldParentPtr("wake", self.waking.first orelse break));
            self.requeue(allocator, group.first);
        }
        return promoted;
    }

    fn requeue(self: *State, allocator: std.mem.Allocator, id: Id) void {
        const entry = self.records.getPtr(id).?;
        self.unlink(allocator, entry);
        self.deadlines.setAssumeCapacity(.{ .id = id, .deadline = entry.record.due });
    }

    fn unlink(self: *State, allocator: std.mem.Allocator, entry: *Entry) void {
        const link = entry.link orelse return;
        if (link.previous == no_id) {
            if (link.group) |group| group.first = link.next else self.retry_first = link.next;
        } else {
            self.records.getPtr(link.previous).?.link.?.next = link.next;
        }
        if (link.next != no_id) {
            self.records.getPtr(link.next).?.link.?.previous = link.previous;
        } else if (link.group == null) self.retry_last = link.previous;
        if (link.group) |group| if (group.first == no_id) {
            if (group.pending) {
                self.waking.remove(&group.wake);
            } else {
                self.unlinkReadFailure(group);
                if (group.dependency == .chunk) self.chunk_wait_groups -= 1;
                _ = self.parked.remove(group.dependency);
            }
            allocator.destroy(group);
        };
        entry.link = null;
    }

    /// After a successful world check, prepare the replacement and next timer.
    /// Commit this plan with the edits in the same worker turn.
    pub fn prepareAdvance(self: *State, expected: Record, now: Time) !Advance {
        const entry = try self.matchDue(expected, now);
        return .{
            .from = entry.record,
            .next_due = if (expected.stage == .sapling) try Stage.young.deadline(now) else null,
        };
    }

    pub fn commitAdvance(self: *State, allocator: std.mem.Allocator, advance: Advance) void {
        if (advance.next_due) |next_due| {
            const id = advance.from.instance.lifetime;
            const entry = self.records.getPtr(id).?;
            entry.record.stage = .young;
            entry.record.waiting = false;
            entry.record.due = next_due;
            self.deadlines.setAssumeCapacity(.{ .id = id, .deadline = next_due });
            self.revision +%= 1;
        } else {
            const retired = self.retire(allocator, advance.from.instance, .young);
            std.debug.assert(retired);
        }
    }

    /// Uprooting supplies .sapling and felling supplies .young. A mismatched
    /// stage or lifetime leaves any replacement and its timer intact.
    pub fn retire(self: *State, allocator: std.mem.Allocator, expected: ownership.Instance, stage: Stage) bool {
        const id = expected.lifetime;
        const entry = self.records.getPtr(id) orelse return false;
        if (!entry.record.instance.eql(expected) or entry.record.stage != stage) return false;
        self.unlink(allocator, entry);
        self.deadlines.remove(id);
        _ = self.roots.remove(expected.root);
        _ = self.records.remove(id);
        self.revision +%= 1;
        return true;
    }
};

const test_size: shapes.WorldCell = .{ 128, 128, 128 };

test "tree growth retains the chosen variant and starts the second interval at transition commit" {
    const a = std.testing.allocator;
    var state = State.init(test_size);
    defer state.deinit(a);
    const now: Time = .{ .milliseconds = 10, .sub_ms_ns = 234 };
    const sapling = try state.preparePlant(a, 41, .{ -1, 20, 31 }, now);
    try std.testing.expectEqual(1, state.next_id);
    try std.testing.expectEqual(0, state.count());
    state.commitPlant(sapling);
    try std.testing.expectEqualDeep(shapes.choosePlantedAdult(41, .{ 127, 20, 31 }, test_size).?, sapling.adultDescriptor());
    try std.testing.expectError(error.DuplicateTreeRoot, state.preparePlant(a, 41, .{ 127, 20, 31 }, now));
    try std.testing.expectError(error.NoFittingTree, state.preparePlant(a, 41, .{ 2, 0, 31 }, now));
    try std.testing.expectError(error.NoFittingTree, state.preparePlant(a, 41, .{ 2, 20, 121 }, now));
    try std.testing.expectEqual(Time{ .milliseconds = 600_010, .sub_ms_ns = 234 }, sapling.due);
    try std.testing.expectEqual(null, state.due(.{ .milliseconds = 600_010, .sub_ms_ns = 233 }));
    try std.testing.expectEqual(sapling, state.due(sapling.due).?);
    const blocker: Dependency = .{ .cell = .{ 0, 20, 36 } };
    try std.testing.expect(try state.park(a, sapling, sapling.due, blocker));
    try std.testing.expectEqual(null, state.nextDeadline());
    try std.testing.expectEqual(sapling.due, state.get(1).?.due);
    try std.testing.expect(state.get(1).?.waiting);
    state.notify(.{ .body = blocker.cell });
    try std.testing.expect(!state.hasWakeups());
    state.notify(blocker);
    try std.testing.expectEqual(1, state.promoteWakeups(a, 1));
    const cleared: Time = .{ .milliseconds = 900_010, .sub_ms_ns = 567 };
    const to_young = try state.prepareAdvance(state.due(cleared).?, cleared);
    try std.testing.expectEqual(.young, to_young.replacement().descriptor.variant.shape_id);
    try std.testing.expectEqual(sapling.instance, to_young.replacement().instance());
    state.commitAdvance(a, to_young);
    try std.testing.expect(!state.retire(a, sapling.instance, .sapling));
    const young = state.get(1).?;
    try std.testing.expectEqual(sapling.adult, young.adult);
    try std.testing.expect(!young.waiting);
    try std.testing.expectEqual(Time{ .milliseconds = 2_100_010, .sub_ms_ns = 567 }, young.due);
    const to_adult = try state.prepareAdvance(state.due(young.due).?, young.due);
    try std.testing.expectEqualDeep(sapling.adultDescriptor(), to_adult.replacement().descriptor);
    state.commitAdvance(a, to_adult);
    try std.testing.expectEqual(null, state.nextDeadline());
    try std.testing.expectEqual(0, state.count());
    try std.testing.expectEqual(2, state.next_id);
}

fn exerciseWakeups(a: std.mem.Allocator) !void {
    var state = State.init(test_size);
    defer state.deinit(a);
    var plants: [4]Record = undefined;
    for (&plants, 0..) |*plant, index| {
        plant.* = try state.preparePlant(a, 9, .{ @intCast(index), 30, 32 }, .{});
        state.commitPlant(plant.*);
    }
    const final = plants[3];
    const time = final.due;
    const blocker: Dependency = .{ .cell = .{ 0, 30, 35 } };
    for (plants[0..3]) |plant| {
        const revision = state.revision;
        const waiting = state.park(a, plant, time, blocker) catch |err| {
            try std.testing.expectEqual(revision, state.revision);
            try std.testing.expectEqual(plant.due, state.deadlines.deadline(plant.instance.lifetime).?);
            try std.testing.expectEqual(plant, state.get(plant.instance.lifetime).?);
            return err;
        };
        try std.testing.expect(waiting);
    }
    try std.testing.expectEqual(1, state.parked.count());
    state.notify(blocker);
    state.notify(blocker);
    try std.testing.expect(state.hasWakeups());
    try std.testing.expectEqual(0, state.parked.count());
    try std.testing.expectEqual(0, state.promoteWakeups(a, 0));
    try std.testing.expectEqual(1, state.promoteWakeups(a, 1));

    // Uproot a queued waiter and park a new tree on the same dependency
    // during a partial drain.
    try std.testing.expect(state.retire(a, plants[1].instance, .sapling));
    try std.testing.expect(try state.park(a, final, time, blocker));
    try std.testing.expectEqual(1, state.promoteWakeups(a, 8));
    try std.testing.expect(!state.hasWakeups());
    try std.testing.expectEqual(1, state.parked.count());
    try std.testing.expectEqual(null, state.deadlines.deadline(final.instance.lifetime));
    state.notify(blocker);
    try std.testing.expectEqual(1, state.promoteWakeups(a, 8));
    try std.testing.expectEqual(time, state.deadlines.deadline(final.instance.lifetime).?);
}

test "tree growth wakes indexed waiters in bounded batches and leaves failed attempts runnable" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseWakeups, .{});
}

test "tree growth cancellation releases waits and refuses stale uprooting after replanting" {
    const a = std.testing.allocator;
    var state = State.init(test_size);
    defer state.deinit(a);
    const root = .{ 0, 16, 44 };
    const first = try state.preparePlant(a, 55, root, .{});
    state.commitPlant(first);
    const blocker: Dependency = .{ .body = .{ 0, 16, 45 } };
    try std.testing.expect(try state.park(a, first, first.due, blocker));
    try std.testing.expect(state.retire(a, first.instance, .sapling));
    state.notify(blocker);
    try std.testing.expect(!state.hasWakeups());
    const second = try state.preparePlant(a, 55, root, first.due);
    state.commitPlant(second);
    try std.testing.expectEqual(first.adult, second.adult);
    try std.testing.expectEqual(2, second.instance.lifetime);
    try std.testing.expect(!state.retire(a, first.instance, .sapling));
    try std.testing.expectEqual(second, state.at(first.instance.root).?);
    try std.testing.expectEqual(second.due, state.nextDeadline().?);
    try std.testing.expectError(error.TreeGrowthClockOverflow, state.preparePlant(a, 55, .{ 1, 16, 44 }, .{ .milliseconds = std.math.maxInt(u64) }));
    state.next_id = std.math.maxInt(Id);
    try std.testing.expectError(error.TreeLifetimeExhausted, state.preparePlant(a, 55, .{ 1, 16, 44 }, .{}));
}
