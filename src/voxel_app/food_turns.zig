//! One food turn per waiting object. Work kinds keep distinct eligibility and
//! share their object's place. A failed attempt removes only ready eligibility.
const std = @import("std");
const Work = @import("food_availability.zig").Work;
const Identity = @import("construction_state.zig").Identity;

const kind_count = std.enums.values(Work.Kind).len;
const Entry = struct {
    age: u64,
    offers: [kind_count]u64 = @splat(0),
    ready: std.enums.EnumSet(Work.Kind) = .{},
    heap_index: ?usize = null,

    fn oldestFeasible(self: Entry, object: Identity) ?Work {
        var kinds = self.ready.iterator();
        var oldest: ?Work.Kind = null;
        var time: u64 = std.math.maxInt(u64);
        while (kinds.next()) |kind| {
            const offered = self.offers[@backingInt(kind)];
            if (offered >= time) continue;
            oldest = kind;
            time = offered;
        }
        return if (oldest) |kind| .{ .object = object, .kind = kind } else null;
    }
};

pub const State = struct {
    entries: std.AutoHashMapUnmanaged(Identity, Entry) = .empty,
    heap: std.ArrayList(Identity) = .empty,
    next_age: u64 = 1,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
        self.heap.deinit(allocator);
        self.* = .{};
    }

    pub fn estimatedOwnedBytes(self: *const State) usize {
        return @as(usize, self.entries.capacity()) * (@sizeOf(Identity) + @sizeOf(Entry) + 1) +
            self.heap.capacity * @sizeOf(Identity);
    }

    /// The caller offers only otherwise feasible work selected by the material
    /// rotation. An unaffordable offer keeps its age without occupying the heap.
    pub fn offer(self: *State, allocator: std.mem.Allocator, work: Work, affordable: bool) !void {
        const before = self.entries.get(work.object);
        const kind_index = @backingInt(work.kind);
        const new_offer = before == null or before.?.offers[kind_index] == 0;
        if (new_offer and self.next_age == std.math.maxInt(u64)) return error.RevisionExhausted;
        if (before == null) try self.entries.ensureUnusedCapacity(allocator, 1);
        if (affordable and (before == null or before.?.heap_index == null)) try self.heap.ensureUnusedCapacity(allocator, 1);

        const result = self.entries.getOrPutAssumeCapacity(work.object);
        const entry = result.value_ptr;
        if (!result.found_existing) entry.* = .{ .age = self.next_age };
        if (new_offer) {
            entry.offers[kind_index] = self.next_age;
            self.next_age += 1;
        }
        if (affordable) {
            entry.ready.insert(work.kind);
            if (entry.heap_index == null) {
                entry.heap_index = self.heap.items.len;
                self.heap.appendAssumeCapacity(work.object);
                _ = self.up(entry.heap_index.?);
            }
        } else self.park(work);
    }

    /// Remember a blocked route without hiding an earlier feasible route for
    /// the same work kind. Park the ready offer only after revalidating it.
    pub fn remember(self: *State, allocator: std.mem.Allocator, work: Work) !void {
        if (self.entries.getPtr(work.object)) |entry| {
            if (entry.offers[@backingInt(work.kind)] != 0) return;
        }
        try self.offer(allocator, work, false);
    }

    pub fn first(self: *const State) ?Work {
        return if (self.heap.items.len == 0) null else self.get(self.heap.items[0]);
    }

    pub fn get(self: *const State, object: Identity) ?Work {
        const entry = self.entries.get(object) orelse return null;
        return entry.oldestFeasible(object);
    }

    pub fn hasReadyWork(self: *const State, work: Work) bool {
        const entry = self.entries.getPtr(work.object) orelse return false;
        return entry.ready.contains(work.kind);
    }

    pub fn isOffered(self: *const State, object: Identity) bool {
        return self.entries.contains(object);
    }

    pub fn waitingAge(self: *const State, object: Identity) u64 {
        const entry = self.entries.get(object) orelse return std.math.maxInt(u64);
        return entry.age;
    }

    pub fn park(self: *State, work: Work) void {
        const entry = self.entries.getPtr(work.object) orelse return;
        entry.ready.remove(work.kind);
        if (entry.ready.count() == 0) self.removeFromHeap(entry);
    }

    pub fn removeWork(self: *State, work: Work) void {
        const entry = self.entries.getPtr(work.object) orelse return;
        self.park(work);
        entry.offers[@backingInt(work.kind)] = 0;
        for (entry.offers) |age| if (age != 0) return;
        _ = self.entries.remove(work.object);
    }

    pub fn remove(self: *State, object: Identity) void {
        const entry = self.entries.getPtr(object) orelse return;
        self.removeFromHeap(entry);
        _ = self.entries.remove(object);
    }

    /// A successful object must show fresh eligibility before its next turn.
    pub fn accepted(self: *State, object: Identity) void {
        self.remove(object);
    }

    fn removeFromHeap(self: *State, entry: *Entry) void {
        const index = entry.heap_index orelse return;
        entry.heap_index = null;
        _ = self.heap.swapRemove(index);
        if (index == self.heap.items.len) return;
        self.entries.getPtr(self.heap.items[index]).?.heap_index = index;
        self.down(self.up(index));
    }

    fn earlier(self: *const State, a: usize, b: usize) bool {
        return self.entries.getPtr(self.heap.items[a]).?.age < self.entries.getPtr(self.heap.items[b]).?.age;
    }

    fn swap(self: *State, a: usize, b: usize) void {
        std.mem.swap(Identity, &self.heap.items[a], &self.heap.items[b]);
        self.entries.getPtr(self.heap.items[a]).?.heap_index = a;
        self.entries.getPtr(self.heap.items[b]).?.heap_index = b;
    }

    fn up(self: *State, start: usize) usize {
        var index = start;
        while (index != 0) {
            const parent = (index - 1) / 2;
            if (!self.earlier(index, parent)) break;
            self.swap(index, parent);
            index = parent;
        }
        return index;
    }

    fn down(self: *State, start: usize) void {
        var index = start;
        while (2 * index + 1 < self.heap.items.len) {
            var child = 2 * index + 1;
            if (child + 1 < self.heap.items.len and self.earlier(child + 1, child)) child += 1;
            if (!self.earlier(child, index)) break;
            self.swap(index, child);
            index = child;
        }
    }
};

test "food turns retain unaffordable age and put a successful quarry at the tail" {
    const allocator = std.testing.allocator;
    var turns: State = .{};
    defer turns.deinit(allocator);
    const quarry: Work = .{ .object = .{ .world_session = 1, .kind = .quarry, .id = 1, .lifetime = 1 }, .kind = .quarry };
    const bench: Work = .{ .object = .{ .world_session = 1, .kind = .workbench, .id = 1, .lifetime = 1 }, .kind = .workbench_batch };
    const site: Work = .{ .object = .{ .world_session = 1, .kind = .construction, .id = 1, .lifetime = 1 }, .kind = .construction };
    try turns.offer(allocator, quarry, false);
    try turns.offer(allocator, bench, true);
    try turns.offer(allocator, site, true);
    try std.testing.expectEqual(bench, turns.first().?);
    try turns.offer(allocator, quarry, true);
    try std.testing.expectEqual(quarry, turns.first().?);
    turns.accepted(quarry.object);
    try turns.offer(allocator, quarry, true);
    try std.testing.expectEqual(bench, turns.first().?);
    turns.accepted(bench.object);
    try std.testing.expectEqual(site, turns.first().?);
    turns.accepted(site.object);
    try std.testing.expectEqual(quarry, turns.first().?);
}

test "food turns let one object offer several work kinds without taking several turns" {
    const allocator = std.testing.allocator;
    var turns: State = .{};
    defer turns.deinit(allocator);
    const bench: Work = .{ .object = .{ .world_session = 1, .kind = .workbench, .id = 1, .lifetime = 1 }, .kind = .workbench_batch };
    const outbound: Work = .{ .object = bench.object, .kind = .workbench_outbound };
    const later: Work = .{ .object = .{ .world_session = 1, .kind = .warehouse, .id = 1, .lifetime = 1 }, .kind = .food_freight };
    try turns.offer(allocator, bench, true);
    try turns.offer(allocator, outbound, true);
    try turns.offer(allocator, later, true);
    try turns.remember(allocator, bench);
    try std.testing.expectEqual(bench, turns.first().?);
    turns.park(bench);
    try std.testing.expectEqual(outbound, turns.first().?);
    try turns.offer(allocator, bench, true);
    try std.testing.expectEqual(bench, turns.first().?);
    turns.removeWork(bench);
    try std.testing.expectEqual(outbound, turns.first().?);
    turns.accepted(outbound.object);
    try std.testing.expectEqual(later, turns.first().?);
}
