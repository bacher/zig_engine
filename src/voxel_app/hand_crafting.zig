//! Value-only player crafting protocol. The world-data owner commits every transition.
const std = @import("std");
const clock = @import("world_clock.zig");
const BlockType = @import("block_rules.zig").BlockType;
pub const Recipe = enum(u8) {
    planks = 1,
    toolbox = 2,
    pallet = 3,

    pub fn input(self: Recipe) BlockType {
        return switch (self) {
            .planks, .toolbox => .tree_trunk,
            .pallet => .planks,
        };
    }

    pub fn durationMilliseconds(self: Recipe) u64 {
        return switch (self) {
            .planks, .pallet => 10_000,
            .toolbox => 20_000,
        };
    }
    pub fn output(self: Recipe) BlockType {
        return switch (self) {
            .planks => .planks,
            .toolbox => .toolbox,
            .pallet => .pallet,
        };
    }
};
pub const Schedule = struct {
    generation: u64,
    input_revision: u64,
    recipe: Recipe,
    started: clock.Time,
    deadline: clock.Time,
    pub fn isDue(self: Schedule, time: clock.Time) bool {
        return clock.Time.order(time, self.deadline) != .lt;
    }
};
pub const Inventory = struct { player_id: u64, material: ?BlockType, revision: u64 = 0 };
pub const State = struct {
    world_session: u64,
    revision: u64,
    player_id: u64,
    time: clock.Time,
    inventory: ?BlockType,
    inventory_revision: u64,
    craft_generation: u64,
    craft: ?Schedule,
};
pub const Payload = struct {
    player_id: u64,
    action: union(enum) {
        start: struct { recipe: Recipe, inventory_revision: u64 },
        cancel: struct { generation: u64 },
    },
};
pub const Result = struct {
    request_id: u64,
    command: ?@import("construction_state.zig").CommandIdentity = null,
    status: enum { success, rejected },
    rejection: ?enum { invalid_actor, inventory_mismatch, already_crafting, stale_craft, capacity, time_overflow } = null,
    state: ?State = null,
};

/// Indexed min-heap: cancellation removes its event immediately. Storage is O(active
/// crafts), and a player's use can settle its own event without draining everyone else.
pub const Deadlines = struct {
    pub const Event = struct { player_id: u64, deadline: clock.Time };
    events: std.ArrayList(Event) = .empty,
    indices: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    pub fn deinit(self: *Deadlines, allocator: std.mem.Allocator) void {
        self.events.deinit(allocator);
        self.indices.deinit(allocator);
    }
    pub fn first(self: *const Deadlines) ?Event {
        return if (self.events.items.len == 0) null else self.events.items[0];
    }
    fn before(a: Event, b: Event) bool {
        const order = clock.Time.order(a.deadline, b.deadline);
        return order == .lt or (order == .eq and a.player_id < b.player_id);
    }
    fn swap(self: *Deadlines, a: usize, b: usize) void {
        std.mem.swap(Event, &self.events.items[a], &self.events.items[b]);
        self.indices.getPtr(self.events.items[a].player_id).?.* = a;
        self.indices.getPtr(self.events.items[b].player_id).?.* = b;
    }
    fn up(self: *Deadlines, start: usize) usize {
        var i = start;
        while (i != 0) {
            const parent = (i - 1) / 2;
            if (!before(self.events.items[i], self.events.items[parent])) break;
            self.swap(i, parent);
            i = parent;
        }
        return i;
    }
    fn down(self: *Deadlines, start: usize) void {
        var i = start;
        while (i * 2 + 1 < self.events.items.len) {
            var child = i * 2 + 1;
            if (child + 1 < self.events.items.len and before(self.events.items[child + 1], self.events.items[child])) child += 1;
            if (!before(self.events.items[child], self.events.items[i])) break;
            self.swap(i, child);
            i = child;
        }
    }
    pub fn insert(self: *Deadlines, allocator: std.mem.Allocator, event: Event) !void {
        std.debug.assert(!self.indices.contains(event.player_id));
        try self.events.ensureUnusedCapacity(allocator, 1);
        try self.indices.ensureUnusedCapacity(allocator, 1);
        self.indices.putAssumeCapacity(event.player_id, self.events.items.len);
        self.events.appendAssumeCapacity(event);
        _ = self.up(self.events.items.len - 1);
    }
    pub fn remove(self: *Deadlines, player_id: u64) void {
        const found = self.indices.fetchRemove(player_id) orelse return;
        const i = found.value;
        _ = self.events.swapRemove(i);
        if (i == self.events.items.len) return;
        self.indices.getPtr(self.events.items[i].player_id).?.* = i;
        self.down(self.up(i));
    }
};
