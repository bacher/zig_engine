//! Player tree and pile commands capture the exact hit and its expected lifetime.
const felling = @import("tree_felling.zig");
const pile = @import("log_pile.zig");
const world = @import("world.zig");
const rules = @import("block_rules.zig");
const ownership = @import("tree_ownership.zig");
const edits = @import("tree_edits.zig");

pub const Action = union(enum) {
    plant: pile.Cell,
    uproot: ownership.Instance,
    fell: felling.Target,
    take: struct { pile: pile.Instance, hit: pile.Cell },

    pub fn hit(self: Action) pile.Cell {
        return switch (self) {
            .plant => |root| root,
            .uproot => |instance| instance.root,
            .fell => |target| target.hit,
            .take => |target| target.hit,
        };
    }

    pub fn expectedHand(self: Action) ?rules.BlockType {
        return if (self == .plant) .sapling else null;
    }
};

pub const TerrainRevision = struct { root: pile.Cell, revision: u64 };

pub const Payload = struct {
    pub const BodyPosition = struct { player_id: u64, feet: [3]f64 };

    action: Action,
    viewpoint: [3]f64,
    /// Sample at the admission attempt and preserve the accepted position
    /// across authority waits, including for an attached spectator.
    body_position: ?BodyPosition = null,
    /// Only felling allows a spectator without an authoritative hand.
    player: ?struct { id: u64, inventory_revision: u64 } = null,
};

pub const Result = struct {
    status: world.OperationStatus,
    failure: ?rules.Failure = null,
    blocker: ?edits.Blocker = null,
    terrain: ?TerrainRevision = null,
    mined_type: ?rules.BlockType = null,
    player_inventory: ?@import("hand_crafting.zig").Inventory = null,
};
