//! Player tree and pile commands capture the exact hit and its expected lifetime.
const felling = @import("tree_felling.zig");
const pile = @import("log_pile.zig");
const world = @import("world.zig");
const rules = @import("block_rules.zig");

pub const Action = union(enum) {
    fell: felling.Target,
    take: struct { pile: pile.Instance, hit: pile.Cell },

    pub fn hit(self: Action) pile.Cell {
        return switch (self) {
            .fell => |target| target.hit,
            .take => |target| target.hit,
        };
    }
};

pub const Payload = struct {
    pub const BodyPosition = struct { player_id: u64, feet: [3]f64 };

    action: Action,
    viewpoint: [3]f64,
    /// A cut can finish in the same frame as movement. Preserve that body
    /// position across authority waits, including for an attached spectator.
    body_position: ?BodyPosition = null,
    /// A spectator may fell a tree. A take always requires an authoritative hand.
    player: ?struct { id: u64, inventory_revision: u64 } = null,
};

pub const Result = struct {
    status: world.OperationStatus,
    failure: ?rules.Failure = null,
    mined_type: ?rules.BlockType = null,
    player_inventory: ?@import("hand_crafting.zig").Inventory = null,
};
