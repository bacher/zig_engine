//! Executor transaction results and diagnostics shared with tree queries.
const growth = @import("tree_growth.zig");
const ownership = @import("tree_ownership.zig");
const shapes = @import("tree_shapes.zig");
const BlockType = @import("block_rules.zig").BlockType;
const Climate = @import("world_environment.zig").ClimateId;
const ChunkId = @import("consts.zig").ChunkId;

pub const Player = struct { id: u64, inventory_revision: u64 };

pub const Claim = enum { quarry, blueprint, warehouse, workbench, gatherer, log_pile };

pub fn memberMaterial(role: shapes.Role) BlockType {
    return switch (role) {
        .sapling => .sapling,
        .trunk => .living_trunk,
        .leaf => .leaves,
    };
}

pub const Blocker = struct {
    cell: ?shapes.WorldCell,
    reason: union(enum) {
        out_of_bounds,
        no_fitting_variant,
        climate: Climate,
        invalid_soil,
        occupied: BlockType,
        claimed: Claim,
        player,
    },

    pub fn dependency(self: Blocker) growth.Dependency {
        return if (self.reason == .player) .{ .body = self.cell.? } else .{ .cell = self.cell.? };
    }
};

pub const MaskCheck = struct {
    first_blocker: ?Blocker = null,
    missing_chunk: ?ChunkId = null,
};

pub const GrowthCheck = struct {
    record: growth.Record,
    masks: MaskCheck,
};

pub const InspectionTarget = union(enum) {
    planting: shapes.WorldCell,
    growth: struct { instance: ownership.Instance, stage: growth.Stage },
};

pub const Inspection = struct {
    target: InspectionTarget,
    result: union(enum) { unavailable, planting: PlantingCheck, growth: GrowthCheck } = .unavailable,
    blockers: [shapes.max_transition_cells]Blocker = undefined,
    blocker_count: usize = 0,
};

pub const PlantingCheck = union(enum) {
    allowed: struct { adult: shapes.Descriptor, future: MaskCheck = .{} },
    blocked: Blocker,
};

pub const PlantResult = union(enum) {
    planted: growth.Record,
    blocked: Blocker,
};

pub const AdvanceResult = union(enum) {
    advanced: ownership.Record,
    blocked: Blocker,
    reading: ChunkId,
    capturing: ChunkId,
};
