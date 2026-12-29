//! Value-only external warehouse intents and retained outcomes. Automatic work
//! calls simulation state directly and does not allocate a command per item.
const state = @import("warehouse_state.zig");
const rules = @import("block_rules.zig");
const identity = @import("construction_state.zig");
pub const Identity = identity.Identity;
pub const transfer_seconds: f64 = 0.1;
pub const Actor = struct {
    /// Null denotes an observer stock edit; player transfers use the authoritative slot.
    player_id: ?u64 = null,
    inventory_revision: ?u64 = null,
    viewpoint: [3]f64,
};
pub const Action = union(enum) {
    register: struct { aim_cell: [3]u32, material: rules.BlockType, role: state.Role = .normal },
    transfer: Transfer,
    configure: struct { identity: Identity, active_columns: u8 },
    stop: Identity,
    enable: Identity,
    unregister: Identity,
    material: struct { identity: Identity, material: rules.BlockType },
    set_role: struct { identity: Identity, role: state.Role },

    pub fn target(self: Action) ?Identity {
        return switch (self) {
            .register => null,
            .transfer => |v| v.identity,
            .configure => |v| v.identity,
            .material => |v| v.identity,
            .set_role => |v| v.identity,
            .stop, .enable, .unregister => |v| v,
        };
    }
};
pub const Transfer = struct {
    identity: Identity,
    aim_cell: [3]u32,
    material: rules.BlockType,
    direction: enum { put, take },
    /// Food transfers bind the material and configuration seen when aiming.
    material_revision: ?u64 = null,
};
pub const Payload = struct { actor: Actor, action: Action };
pub const Rejection = enum {
    invalid_registration,
    invalid_material,
    invalid_role,
    wrong_material,
    empty,
    full,
    inventory_mismatch,
    out_of_reach,
    missing_data,
    invalid_base,
    invalid_support,
    obstructed,
    conflicting_claim,
    enabled,
    obligations,
    not_empty,
    invalid_capacity,
    busy,
    invalid_actor,
};
pub const Result = struct {
    request_id: u64,
    command: ?identity.CommandIdentity = null,
    /// Coherent stock/inventory cut, including this evaluated command. The
    /// acknowledgment/result remains owned until explicitly collected.
    resolved_sequence: u64 = 0,
    status: enum { success, rejected },
    rejection: ?Rejection = null,
    warehouse: ?state.Record = null,
    /// First chunk discovery cut containing a successful registration.
    registration_discovery_revision: ?u64 = null,
    retired: ?Identity = null,
    player_inventory: ?@import("hand_crafting.zig").Inventory = null,
};
