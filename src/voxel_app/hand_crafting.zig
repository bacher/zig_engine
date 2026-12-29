//! Value-only player crafting protocol. The world-data owner commits every transition.
const std = @import("std");
const clock = @import("world_clock.zig");
const food = @import("food.zig");
const BlockType = @import("block_rules.zig").BlockType;
pub const Recipe = enum(u8) {
    planks = 1,
    toolbox = 2,
    pallet = 3,
    basket = 4,
    toolbox_from_planks = 5,
    sapling = 6,

    pub fn input(self: Recipe) BlockType {
        return switch (self) {
            .planks, .toolbox, .sapling => .tree_trunk,
            .pallet, .basket, .toolbox_from_planks => .planks,
        };
    }

    pub fn durationMilliseconds(self: Recipe) u64 {
        return switch (self) {
            .planks, .pallet, .toolbox_from_planks, .sapling => 10_000,
            .toolbox, .basket => 20_000,
        };
    }
    pub fn output(self: Recipe) BlockType {
        return switch (self) {
            .planks => .planks,
            .toolbox, .toolbox_from_planks => .toolbox,
            .pallet => .pallet,
            .basket => .basket,
            .sapling => .sapling,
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
pub const Inventory = struct { player_id: u64, material: ?BlockType, revision: u64 = 0, crate: ?food.CrateState = null };
pub const State = struct {
    world_session: u64,
    revision: u64,
    player_id: u64,
    time: clock.Time,
    inventory: ?BlockType,
    inventory_revision: u64,
    crate: ?food.CrateState = null,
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
