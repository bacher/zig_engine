//! Gatherer management intents, bound to one basket lifetime.
const stream = @import("gatherer_stream.zig");

pub const Actor = @import("workbench_commands.zig").Actor;
pub const Target = struct { identity: stream.Identity, aim_cell: [3]u32 };

pub const Action = union(enum) {
    stop: Target,
    enable: Target,
    unregister: Target,
    take: Target,

    pub fn target(self: Action) Target {
        return switch (self) {
            inline else => |value| value,
        };
    }
};

pub const Payload = struct { actor: Actor, action: Action };

pub const Rejection = enum {
    unknown_gatherer,
    out_of_reach,
    invalid_target,
    invalid_actor,
    inventory_mismatch,
    empty,
    enabled,
    obligations,
    busy,
};

pub const Result = struct {
    request_id: u64,
    command: ?@import("construction_state.zig").CommandIdentity = null,
    status: enum { success, rejected },
    rejection: ?Rejection = null,
    gatherer: ?stream.Snapshot = null,
    retired: ?stream.Identity = null,
    revision: u64 = 0,
    player_inventory: ?@import("hand_crafting.zig").Inventory = null,
};
