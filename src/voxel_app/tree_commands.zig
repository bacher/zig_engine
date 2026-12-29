//! Player tree and pile commands capture the exact hit and its expected lifetime.
const felling = @import("tree_felling.zig");
const pile = @import("log_pile.zig");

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
    action: Action,
    viewpoint: [3]f64,
    /// A spectator may fell a tree. A take always requires an authoritative hand.
    player: ?struct { id: u64, inventory_revision: u64 } = null,
};
