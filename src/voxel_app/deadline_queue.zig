// Indexed min-heap with one event per entity.
const std = @import("std");
const clock = @import("world_clock.zig");
const Queue = @This();

pub const Event = struct { id: u64, deadline: clock.Time };
events: std.ArrayList(Event) = .empty,
indices: std.AutoHashMapUnmanaged(u64, usize) = .empty,
pub fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
    self.events.deinit(allocator);
    self.indices.deinit(allocator);
}
pub fn first(self: *const Queue) ?Event {
    return if (self.events.items.len == 0) null else self.events.items[0];
}
pub fn deadline(self: *const Queue, id: u64) ?clock.Time {
    return if (self.indices.get(id)) |i| self.events.items[i].deadline else null;
}
fn before(a: Event, b: Event) bool {
    const order = clock.Time.order(a.deadline, b.deadline);
    return order == .lt or (order == .eq and a.id < b.id);
}
fn swap(self: *Queue, a: usize, b: usize) void {
    std.mem.swap(Event, &self.events.items[a], &self.events.items[b]);
    self.indices.getPtr(self.events.items[a].id).?.* = a;
    self.indices.getPtr(self.events.items[b].id).?.* = b;
}
fn up(self: *Queue, start: usize) usize {
    var i = start;
    while (i != 0) {
        const parent = (i - 1) / 2;
        if (!before(self.events.items[i], self.events.items[parent])) break;
        self.swap(i, parent);
        i = parent;
    }
    return i;
}
fn down(self: *Queue, start: usize) void {
    var i = start;
    while (i * 2 + 1 < self.events.items.len) {
        var child = i * 2 + 1;
        if (child + 1 < self.events.items.len and before(self.events.items[child + 1], self.events.items[child])) child += 1;
        if (!before(self.events.items[child], self.events.items[i])) break;
        self.swap(i, child);
        i = child;
    }
}
pub fn reserve(self: *Queue, allocator: std.mem.Allocator, id: u64) !void {
    if (self.indices.contains(id)) return;
    try self.events.ensureUnusedCapacity(allocator, 1);
    try self.indices.ensureUnusedCapacity(allocator, 1);
}
pub fn ensureTotalCapacity(self: *Queue, allocator: std.mem.Allocator, capacity: usize) !void {
    try self.events.ensureTotalCapacity(allocator, capacity);
    try self.indices.ensureTotalCapacity(allocator, @intCast(capacity));
}
pub fn insert(self: *Queue, allocator: std.mem.Allocator, event: Event) !void {
    try self.reserve(allocator, event.id);
    self.setAssumeCapacity(event);
}
pub fn setAssumeCapacity(self: *Queue, event: Event) void {
    if (self.indices.get(event.id)) |i| {
        self.events.items[i] = event;
        self.down(self.up(i));
        return;
    }
    self.indices.putAssumeCapacity(event.id, self.events.items.len);
    self.events.appendAssumeCapacity(event);
    _ = self.up(self.events.items.len - 1);
}
pub fn remove(self: *Queue, id: u64) void {
    const found = self.indices.fetchRemove(id) orelse return;
    const i = found.value;
    _ = self.events.swapRemove(i);
    if (i == self.events.items.len) return;
    self.indices.getPtr(self.events.items[i].id).?.* = i;
    self.down(self.up(i));
}
