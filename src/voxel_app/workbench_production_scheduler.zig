//! Transient indexes over stable workbench entries. Batch timing lives in the record.
const std = @import("std");
const Time = @import("world_clock.zig").Time;
const Entry = @import("workbench_registration.zig").Entry;

pub const Scheduler = struct {
    deadlines: std.ArrayList(*Entry) = .empty,
    ready: std.DoublyLinkedList = .{},
    configured_count: usize = 0,

    pub fn deinit(self: *Scheduler, allocator: std.mem.Allocator) void {
        self.deadlines.deinit(allocator);
    }

    /// Reserve a slot for every configured bench before the recipe is committed.
    /// Starting a batch and publishing a paid batch never allocate.
    pub fn addConfigured(self: *Scheduler, allocator: std.mem.Allocator) !void {
        try self.deadlines.ensureTotalCapacity(allocator, self.configured_count + 1);
        self.configured_count += 1;
    }

    pub fn removeConfigured(self: *Scheduler) void {
        self.configured_count -= 1;
    }

    pub fn enqueue(self: *Scheduler, entry: *Entry, now_ns: i96) void {
        std.debug.assert(entry.ready_since_ns == null);
        entry.ready_since_ns = now_ns;
        self.ready.append(&entry.ready_node);
    }

    pub fn removeReady(self: *Scheduler, entry: *Entry) void {
        if (entry.ready_since_ns == null) return;
        self.ready.remove(&entry.ready_node);
        entry.ready_node = .{};
        entry.ready_since_ns = null;
    }

    pub fn firstReady(self: *const Scheduler) ?*Entry {
        const node = self.ready.first orelse return null;
        return @alignCast(@fieldParentPtr("ready_node", node));
    }

    pub fn firstDeadline(self: *const Scheduler) ?*Entry {
        return if (self.deadlines.items.len == 0) null else self.deadlines.items[0];
    }

    pub fn addDeadline(self: *Scheduler, entry: *Entry) void {
        std.debug.assert(entry.deadline_index == null);
        entry.deadline_index = self.deadlines.items.len;
        self.deadlines.appendAssumeCapacity(entry);
        _ = self.siftUp(entry.deadline_index.?);
    }

    pub fn removeDeadline(self: *Scheduler, entry: *Entry) void {
        const index = entry.deadline_index orelse return;
        _ = self.deadlines.swapRemove(index);
        entry.deadline_index = null;
        if (index == self.deadlines.items.len) return;
        self.deadlines.items[index].deadline_index = index;
        self.siftDown(self.siftUp(index));
    }

    fn before(a: *const Entry, b: *const Entry) bool {
        const order = Time.order(a.record.production.deadline().?, b.record.production.deadline().?);
        return order == .lt or (order == .eq and a.record.id < b.record.id);
    }

    fn swap(self: *Scheduler, a: usize, b: usize) void {
        const items = self.deadlines.items;
        std.mem.swap(*Entry, &items[a], &items[b]);
        items[a].deadline_index = a;
        items[b].deadline_index = b;
    }

    fn siftUp(self: *Scheduler, start: usize) usize {
        var index = start;
        const items = self.deadlines.items;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!before(items[index], items[parent])) break;
            self.swap(index, parent);
            index = parent;
        }
        return index;
    }

    fn siftDown(self: *Scheduler, start: usize) void {
        var index = start;
        const items = self.deadlines.items;
        while (index * 2 + 1 < items.len) {
            var child = index * 2 + 1;
            if (child + 1 < items.len and before(items[child + 1], items[child])) child += 1;
            if (!before(items[child], items[index])) break;
            self.swap(index, child);
            index = child;
        }
    }
};
