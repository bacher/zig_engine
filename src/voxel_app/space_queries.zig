const WorldLayout = @import("engine").WorldLayout;
const blueprint_runtime = @import("blueprint_runtime.zig");
const extraction_zone_state = @import("extraction_zone_state.zig");
const gatherer = @import("gatherer_state.zig");
const log_pile_state = @import("log_pile_state.zig");
const tree_edits = @import("tree_edits.zig");
const warehouse_claims = @import("warehouse_claims.zig");
const workbench = @import("workbench_registration.zig");

const Cell = [3]u32;

/// Borrows the claim indexes on the world-data executor. Callers supply
/// in-world cells and keep terrain reads and mutation policy in their own paths.
pub const CellClaims = struct {
    layout: *const WorldLayout,
    zones: *const extraction_zone_state.State,
    blueprints: *const blueprint_runtime.State,
    warehouses: *const warehouse_claims.Index,
    workbenches: *const workbench.State,
    gatherers: *const gatherer.State,
    log_piles: *const log_pile_state.State,

    pub fn quarryClaimed(self: CellClaims, cell: Cell) bool {
        return self.zones.recordAt(cell) != null;
    }

    /// Includes fulfilled and transferred targets until the active site retires.
    pub fn isBlueprintMember(self: CellClaims, cell: Cell) bool {
        return self.blueprints.memberAt(cell) != null;
    }

    /// The unfulfilled target used by construction and pending-cover checks.
    pub fn pendingTargetAt(self: CellClaims, cell: Cell) ?blueprint_runtime.Target {
        return self.blueprints.targetAt(cell);
    }

    pub fn warehouseEnvelopeClaimed(self: CellClaims, cell: Cell) bool {
        return self.warehouses.claimed(self.layout.size_in_blocks[0], cell);
    }

    pub fn gathererClaimed(self: CellClaims, cell: Cell) bool {
        if (self.gatherers.at(cell) != null) return true;
        if (cell[2] + 1 >= self.layout.size_in_blocks[2]) return false;
        return self.gatherers.at(.{ cell[0], cell[1], cell[2] + 1 }) != null;
    }

    pub fn logPileClaimed(self: CellClaims, cell: Cell) bool {
        return self.log_piles.claims(cell);
    }

    pub fn logPileOccupied(self: CellClaims, cell: Cell) bool {
        return self.log_piles.occupiedAt(cell) != null;
    }

    pub fn logPileSupportProtected(self: CellClaims, cell: Cell) bool {
        return self.log_piles.protectedSupportAt(cell) != null;
    }

    pub fn treeClaim(self: CellClaims, cell: Cell) ?tree_edits.Claim {
        if (self.quarryClaimed(cell)) return .quarry;
        if (self.isBlueprintMember(cell)) return .blueprint;
        return self.fixtureClaim(cell);
    }

    /// Admission checks existing sites and quarry bounds separately.
    pub fn blocksBlueprintTarget(self: CellClaims, cell: Cell) bool {
        return self.fixtureClaim(cell) != null;
    }

    inline fn fixtureClaim(self: CellClaims, cell: Cell) ?tree_edits.Claim {
        if (self.warehouseEnvelopeClaimed(cell)) return .warehouse;
        if (self.workbenches.claimed(self.layout, cell)) return .workbench;
        if (self.gathererClaimed(cell)) return .gatherer;
        if (self.logPileClaimed(cell)) return .log_pile;
        return null;
    }

    /// Piles are already indexed at this restore stage and workbenches and
    /// gatherers are checked when their records are loaded later.
    pub fn blocksRestoredPileCell(self: CellClaims, cell: Cell) bool {
        return self.quarryClaimed(cell) or self.isBlueprintMember(cell) or self.warehouseEnvelopeClaimed(cell);
    }

    /// Blueprint membership is checked at the basket. Its floor may use
    /// composed blueprint support, which the restore caller validates.
    pub fn blocksRestoredGatherer(self: CellClaims, basket: Cell, floor: Cell) bool {
        return self.quarryClaimed(basket) or self.quarryClaimed(floor) or self.isBlueprintMember(basket) or
            self.logPileClaimed(basket) or self.logPileClaimed(floor) or self.warehouseEnvelopeClaimed(basket);
    }

    pub fn pendingCoverAbove(self: CellClaims, cell: Cell) bool {
        if (cell[2] + 1 >= self.layout.size_in_blocks[2]) return false;
        const above: Cell = .{ cell[0], cell[1], cell[2] + 1 };
        return self.pendingTargetAt(above) != null or self.logPileOccupied(above);
    }
};
