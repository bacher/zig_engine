//! External workbench intents and their authoritative outcomes.
const rules = @import("block_rules.zig");
const stream = @import("workbench_stream.zig");
const production = @import("workbench_production.zig");
const command = @import("construction_state.zig");

pub const Actor = struct {
    /// A null player identifies an observer edit, without a carried slot.
    player_id: ?u64 = null,
    viewpoint: [3]f64,
    inventory_revision: ?u64 = null,
};

pub const Target = struct { identity: stream.Identity, aim_cell: [3]u32 };
pub const Transfer = struct {
    target: Target,
    buffer: stream.Buffer,
    direction: enum { put, take },
    material: rules.BlockType,
};

pub const Action = union(enum) {
    transfer: Transfer,
    select_recipe: struct { target: Target, recipe: production.RecipeId },
    stop: Target,
    enable: Target,
    unregister: Target,
    work_one_batch: Target,

    pub fn target(self: Action) Target {
        return switch (self) {
            .transfer => |transfer| transfer.target,
            .select_recipe => |selection| selection.target,
            .stop, .enable, .unregister, .work_one_batch => |value| value,
        };
    }
};

pub const Payload = struct { actor: Actor, action: Action };

pub const Rejection = enum {
    unknown_workbench,
    out_of_reach,
    invalid_target,
    invalid_actor,
    inventory_mismatch,
    wrong_direction,
    wrong_material,
    empty,
    full,
    no_recipe,
    enabled,
    obligations,
    not_empty,
    not_ready,
    busy,
};

pub const Result = struct {
    request_id: u64,
    command: ?command.CommandIdentity = null,
    status: enum { success, rejected },
    rejection: ?Rejection = null,
    workbench: ?stream.Snapshot = null,
    retired: ?stream.Identity = null,
    revision: u64 = 0,
    player_inventory: ?@import("hand_crafting.zig").Inventory = null,
};
