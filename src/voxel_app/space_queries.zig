const WorldLayout = @import("engine").WorldLayout;
const blueprint = @import("blueprint.zig");
const blueprint_runtime = @import("blueprint_runtime.zig");
const extraction_zone = @import("extraction_zone.zig");
const extraction_zone_state = @import("extraction_zone_state.zig");
const gatherer = @import("gatherer_state.zig");
const log_pile = @import("log_pile.zig");
const log_pile_state = @import("log_pile_state.zig");
const tree_edits = @import("tree_edits.zig");
const warehouse_layout = @import("warehouse_layout.zig");
const warehouse_claims = @import("warehouse_claims.zig");
const workbench = @import("workbench_registration.zig");

const Cell = [3]u32;
const Bounds = extraction_zone.Bounds;

pub const PileOverlay = struct {
    incoming: ?log_pile.Record = null,
    withdrawn: ?log_pile.Record = null,
};

pub fn constructionBounds(size: blueprint.Size, origin: Cell, rotation: u2) Bounds {
    return .{ .min = origin, .size = blueprint.rotatedSize(size, rotation) };
}

fn warehouseEnvelope(world_size: Cell, geometry: warehouse_layout.Geometry) Bounds {
    return .{
        .min = geometry.worldCell(world_size, .{ geometry.bounds.xmin - 1, geometry.bounds.ymin - 1, 0 }).?,
        .size = .{ @as(u32, geometry.bounds.width()) + 2, @as(u32, geometry.bounds.height()) + 2, warehouse_layout.levels },
    };
}

/// Borrows the claim indexes on the world-data executor. Callers supply
/// in-world cells and valid shapes, and own terrain reads and mutation policy.
pub const SpaceQueries = struct {
    layout: *const WorldLayout,
    zones: *const extraction_zone_state.State,
    blueprints: *const blueprint_runtime.State,
    warehouses: *const warehouse_claims.Index,
    workbenches: *const workbench.State,
    gatherers: *const gatherer.State,
    log_piles: *const log_pile_state.State,

    pub fn quarryClaimed(self: SpaceQueries, cell: Cell) bool {
        return self.zones.recordAt(cell) != null;
    }

    /// Includes fulfilled and transferred targets until the active site retires.
    pub fn isBlueprintMember(self: SpaceQueries, cell: Cell) bool {
        return self.blueprints.memberAt(cell) != null;
    }

    /// The unfulfilled target used by construction and pending-cover checks.
    pub fn pendingTargetAt(self: SpaceQueries, cell: Cell) ?blueprint_runtime.Target {
        return self.blueprints.targetAt(cell);
    }

    pub fn warehouseEnvelopeClaimed(self: SpaceQueries, cell: Cell) bool {
        return self.warehouses.claimed(self.layout.size_in_blocks[0], cell);
    }

    pub fn gathererClaimed(self: SpaceQueries, cell: Cell) bool {
        if (self.gatherers.at(cell) != null) return true;
        if (cell[2] + 1 >= self.layout.size_in_blocks[2]) return false;
        return self.gatherers.at(.{ cell[0], cell[1], cell[2] + 1 }) != null;
    }

    pub fn logPileClaimed(self: SpaceQueries, cell: Cell) bool {
        return self.log_piles.claims(cell);
    }

    pub fn logPileOccupied(self: SpaceQueries, cell: Cell) bool {
        return self.log_piles.occupiedAt(cell) != null;
    }

    pub fn logPileSupportProtected(self: SpaceQueries, cell: Cell) bool {
        return self.log_piles.protectedSupportAt(cell) != null;
    }

    pub fn treeClaim(self: SpaceQueries, cell: Cell) ?tree_edits.Claim {
        if (self.quarryClaimed(cell)) return .quarry;
        if (self.isBlueprintMember(cell)) return .blueprint;
        return self.fixtureClaim(cell);
    }

    /// Admission checks existing sites and quarry bounds separately.
    pub fn blocksBlueprintTarget(self: SpaceQueries, cell: Cell) bool {
        return self.fixtureClaim(cell) != null;
    }

    inline fn fixtureClaim(self: SpaceQueries, cell: Cell) ?tree_edits.Claim {
        if (self.warehouseEnvelopeClaimed(cell)) return .warehouse;
        if (self.workbenches.claimed(self.layout, cell)) return .workbench;
        if (self.gathererClaimed(cell)) return .gatherer;
        if (self.logPileClaimed(cell)) return .log_pile;
        return null;
    }

    /// Piles are already indexed at this restore stage and workbenches and
    /// gatherers are checked when their records are loaded later.
    pub fn blocksRestoredPileCell(self: SpaceQueries, cell: Cell) bool {
        return self.quarryClaimed(cell) or self.isBlueprintMember(cell) or self.warehouseEnvelopeClaimed(cell);
    }

    /// Blueprint membership is checked at the basket. Its floor may use
    /// composed blueprint support, which the restore caller validates.
    pub fn blocksRestoredGatherer(self: SpaceQueries, basket: Cell, floor: Cell) bool {
        return self.quarryClaimed(basket) or self.quarryClaimed(floor) or self.isBlueprintMember(basket) or
            self.logPileClaimed(basket) or self.logPileClaimed(floor) or self.warehouseEnvelopeClaimed(basket);
    }

    pub fn pendingCoverAbove(self: SpaceQueries, cell: Cell) bool {
        if (cell[2] + 1 >= self.layout.size_in_blocks[2]) return false;
        const above: Cell = .{ cell[0], cell[1], cell[2] + 1 };
        return self.pendingTargetAt(above) != null or self.logPileOccupied(above);
    }

    /// The caller checks existing quarries and registration budgets first.
    pub fn blocksExtractionZone(self: SpaceQueries, bounds: Bounds) error{MissingData}!bool {
        if (self.workbenches.intersects(self.layout, bounds)) return true;
        if (self.gatherersIntersect(bounds)) return true;
        if (self.log_piles.intersects(bounds)) return true;
        const world_size = self.layout.size_in_blocks;
        var chunks = bounds.chunks(world_size);
        while (chunks.next()) |coord| {
            const chunk = self.layout.encodeChunkCoords(@bitCast(coord));
            for (self.blueprints.chunkInstances(chunk)) |id| {
                const instance = self.blueprints.instances.get(id) orelse return error.MissingData;
                if (!instance.active) continue;
                const saved = self.blueprints.definitions.get(instance.definition_id) orelse return error.MissingData;
                if (bounds.intersects(world_size[0], constructionBounds(saved.definition.size, instance.origin, instance.rotation))) return true;
            }
            for (self.warehouses.chunkReferences(coord)) |reference| {
                if (bounds.intersects(world_size[0], warehouseEnvelope(world_size, reference.geometry))) return true;
            }
        }
        return false;
    }

    fn gatherersIntersect(self: SpaceQueries, bounds: Bounds) bool {
        const world_size = self.layout.size_in_blocks;
        var basket_bounds = bounds;
        // Baskets are indexed in their own chunk, which may be above their floor.
        if (bounds.min[2] + bounds.size[2] < world_size[2]) basket_bounds.size[2] += 1;
        var chunks = basket_bounds.chunks(world_size);
        while (chunks.next()) |coord| for (self.gatherers.inChunk(coord)) |id| {
            const basket = self.gatherers.get(id).?.position;
            const floor: Cell = .{ basket[0], basket[1], basket[2] - 1 };
            if (bounds.contains(world_size[0], basket) or bounds.contains(world_size[0], floor)) return true;
        };
        return false;
    }

    pub fn warehouseEnvelopeIntersectsQuarry(self: SpaceQueries, geometry: warehouse_layout.Geometry) bool {
        return self.zones.intersects(warehouseEnvelope(self.layout.size_in_blocks, geometry));
    }

    pub fn warehouseFitsWorkbenches(self: SpaceQueries, geometry: warehouse_layout.Geometry) bool {
        const world_size = self.layout.size_in_blocks;
        var chunks = warehouseEnvelope(world_size, geometry).chunks(world_size);
        while (chunks.next()) |coord| {
            var refs = self.workbenches.chunkReferences(self.layout.encodeChunkCoords(@bitCast(coord)));
            while (refs.next()) |entry| {
                if (entry.record.registered() and !workbench.warehouseCompatible(self.layout, entry.record.geometry, geometry)) return false;
            }
        }
        return true;
    }

    pub fn workbenchCompatible(self: SpaceQueries, geometry: workbench.Geometry, playable_y_inset: u32, piles: PileOverlay) bool {
        const world_size = self.layout.size_in_blocks;
        const box = geometry.bounds(self.layout).?;
        if (box.min[1] < playable_y_inset or box.min[1] + box.size[1] > world_size[1] - playable_y_inset) return false;
        if (self.zones.intersects(box)) return false;
        if (piles.incoming) |pile| if (pile.intersectsClaims(world_size, box)) return false;
        var chunks = box.chunks(world_size);
        while (chunks.next()) |coord| {
            for (self.log_piles.inChunk(coord)) |id| {
                const pile = if (piles.withdrawn != null and piles.withdrawn.?.identity.lifetime == id)
                    piles.withdrawn.?
                else
                    self.log_piles.get(id).?;
                if (pile.intersectsClaims(world_size, box)) return false;
            }
            for (self.warehouses.chunkReferences(coord)) |reference| {
                if (!workbench.warehouseCompatible(self.layout, geometry, reference.geometry)) return false;
            }
        }
        return true;
    }

    /// Empty cells inside a site's bounds may defer a workbench until handback.
    pub fn workbenchInActiveSite(self: SpaceQueries, geometry: workbench.Geometry, completing_site: ?u64) bool {
        const world_size = self.layout.size_in_blocks;
        const box = geometry.bounds(self.layout).?;
        var chunks = box.chunks(world_size);
        while (chunks.next()) |coord| {
            for (self.blueprints.chunkInstances(self.layout.encodeChunkCoords(@bitCast(coord)))) |id| {
                if (completing_site == id) continue;
                const instance = self.blueprints.instances.get(id) orelse continue;
                if (!instance.active) continue;
                const definition = self.blueprints.definitions.get(instance.definition_id).?.definition;
                if (box.intersects(world_size[0], constructionBounds(definition.size, instance.origin, instance.rotation))) return true;
            }
        }
        return false;
    }

    /// Restoration checks the blueprint's nonempty members in the workbench box.
    pub fn workbenchHitsConstructionTarget(self: SpaceQueries, geometry: workbench.Geometry) bool {
        var cells = geometry.bounds(self.layout).?.cells(self.layout.size_in_blocks[0]);
        while (cells.next()) |cell| if (self.isBlueprintMember(cell)) return true;
        return false;
    }
};
