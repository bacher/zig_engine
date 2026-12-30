//! Read-only save admission and capture memory bounds for the world executor.
const std = @import("std");
const ChunkId = @import("consts.zig").ChunkId;
const WorldChunk = @import("world.zig").WorldChunk;
const blueprint_road_updates = @import("blueprint_road_updates.zig");
const deferred_work = @import("deferred_world_work.zig");
const extraction_zone = @import("extraction_zone.zig");
const extraction_zone_state = @import("extraction_zone_state.zig");
const gatherer = @import("gatherer_state.zig");
const log_pile_state = @import("log_pile_state.zig");
const tree_cut_orders = @import("tree_cut_orders.zig");
const tree_growth = @import("tree_growth.zig");
const tree_terrain_plan = @import("tree_terrain_plan.zig");
const warehouse_state = @import("warehouse_state.zig");
const workbench = @import("workbench_registration.zig");
const workbench_production_scheduler = @import("workbench_production_scheduler.zig");
const blueprint_wire = @import("persistence/blueprints.zig");
const persistence = @import("persistence/coordinator.zig");
const zone_wire = @import("persistence/extraction_zones.zig");
const format = @import("persistence/format.zig");
const gatherer_wire = @import("persistence/gatherers.zig");
const log_pile_wire = @import("persistence/log_piles.zig");
const storage = @import("persistence/storage.zig");
const cut_order_wire = @import("persistence/tree_cut_orders.zig");
const tree_growth_wire = @import("persistence/tree_growth.zig");
const warehouse_wire = @import("persistence/warehouses.zig");
const workbench_wire = @import("persistence/workbenches.zig");

/// The source count bounds the manifest. Scratch and output are per-source peaks.
pub const CaptureTerrainBound = struct { sources: usize = 0, scratch: usize = 0, output: usize = 0 };
pub const TerrainRequest = struct {
    touched: []const ChunkId = &.{},
    basket_chunk: ?ChunkId = null,
    /// Staged images replace any resident image for the same chunk.
    planned: ?*const tree_terrain_plan.Chunks = null,
};

pub const TreeSaveDelta = struct { piles: i8 = 0, growth: i8 = 0, deliveries: usize = 0, cut_order_targets: isize = 0, reserved_piles: isize = 0 };
pub const GlobalCaptureBound = struct { retained: usize, scratch: usize, validation: usize = 0 };
pub const CapturePreflightInput = struct {
    terrain: CaptureTerrainBound,
    global: GlobalCaptureBound,
    blueprint_change_bytes: usize,
    blueprint_prepare_bytes: usize,
    journal_capacity_bytes: usize,
    warehouse_capture_bytes: usize,
    zone_capture_bytes: usize,
};
pub const CapturePreflight = struct { working_bytes: usize, output_bytes: usize };

/// The executor supplies its current limits, counters and borrowed state for a
/// synchronous capacity check. The view never reads writer-owned saved data.
pub const View = struct {
    limits: *const persistence.Limits,
    storage_limits: ?*const storage.Limits,
    modified_chunks: *const std.AutoHashMapUnmanaged(ChunkId, WorldChunk),
    wal_revisions: *const std.AutoHashMapUnmanaged(ChunkId, u64),
    source_holds: *const std.AutoHashMapUnmanaged(ChunkId, u64),
    completion_ring_capacity: *const usize,
    players: *const std.AutoHashMapUnmanaged(u64, format.Player),
    player_expansion_bytes: *const usize,
    road_work_count: *const usize,
    blueprint_journal: *const std.ArrayList(blueprint_wire.Op),
    blueprint_journal_summary: *const blueprint_wire.PrepareSummary,
    warehouses: *const warehouse_state.State,
    durable_warehouse_revision: *const u64,
    zones: *const extraction_zone_state.State,
    durable_zone_revision: *const u64,
    workbenches: *const workbench.State,
    workbench_schedule: *const workbench_production_scheduler.Scheduler,
    gatherers: *const gatherer.State,
    reserved_gatherers: *const usize,
    log_piles: *const log_pile_state.State,
    tree_growth: *const tree_growth.State,
    cut_orders: *const tree_cut_orders.State,

    pub fn captureTerrainBound(self: *const View, request: TerrainRequest) !CaptureTerrainBound {
        var bound: CaptureTerrainBound = .{};
        var modified = self.modified_chunks.iterator();
        while (modified.next()) |entry| {
            const id = entry.key_ptr.*;
            if (request.planned) |changes| if (changes.getPtr(id)) |change| {
                if (change.image != null) continue;
            };
            const chunk = entry.value_ptr;
            const dirty = chunk.chunk_revision != 0 and self.wal_revisions.get(id) != chunk.chunk_revision;
            if (!dirty and std.mem.indexOfScalar(ChunkId, request.touched, id) == null) continue;
            bound.sources += 1;
            if (bound.sources > self.limits.manifest_entries) return error.ManifestCapacityExceeded;
            const source = persistence.Source.freeze(id, 0, chunk);
            const constructed_growth: usize = if (request.basket_chunk == id) 2 + @as(usize, if (source.constructed.len == 0) 9 else 0) else 0;
            bound.scratch = @max(bound.scratch, try persistence.scratchBound(source) + constructed_growth + @as(usize, if (request.basket_chunk == id) @sizeOf(u16) else 0));
            bound.output = @max(bound.output, try persistence.outputBound(source) + constructed_growth);
        }
        if (request.planned) |changes| for (changes.keys(), changes.values()) |id, *change| {
            const chunk = if (change.image != null) &change.image.? else continue;
            bound.sources += 1;
            if (bound.sources > self.limits.manifest_entries) return error.ManifestCapacityExceeded;
            const source = persistence.Source.freeze(id, 0, chunk);
            bound.scratch = @max(bound.scratch, try persistence.scratchBound(source));
            bound.output = @max(bound.output, try persistence.outputBound(source));
        };
        if (bound.output > self.limits.output_bytes) return error.OutputCapacityTooSmall;
        return bound;
    }

    pub fn warehouseCaptureWorkingBytes(self: *const View, additional_deliveries: usize) !usize {
        const state = self.warehouses;
        if (state.revision == self.durable_warehouse_revision.* and additional_deliveries == 0) return 0;
        const warehouses = state.records.count();
        const deliveries = state.delivery_state.records.count() + additional_deliveries;
        const pairs = state.balance_state.count();
        const snapshot = try warehouse_wire.encodedSizeWithBalanceAndFood(warehouses, deliveries, pairs, state.food_count);
        const scratch = try warehouse_wire.preparationMemoryBoundCountsWithBalanceAndFood(warehouses, deliveries, pairs, state.food_count, self.storage_limits.?.warehouses);
        return std.math.add(usize, try std.math.mul(usize, 2, snapshot), scratch);
    }

    pub fn currentZoneCapturePlan(self: *const View) !?zone_wire.CapturePlan {
        if (self.zones.revision == self.durable_zone_revision.*) return null;
        return try zone_wire.CapturePlan.init(self.zones, self.storage_limits.?.zones);
    }

    pub fn globalCaptureBound(self: *const View, additional_gatherers: usize, delta: TreeSaveDelta, additional_workbenches: usize, comptime cut: enum { admission, capture }) GlobalCaptureBound {
        const workbench_payload = switch (cut) {
            .admission => workbench_wire.sizeUpperBoundWithAdditional(self.workbenches, additional_workbenches),
            .capture => workbench_wire.size(self.workbenches, self.workbench_schedule),
        };
        const workbench_bytes = if (workbench_payload == 0) 0 else format.global_size + workbench_payload;
        const workbench_scratch = (self.workbenches.records.count() + additional_workbenches) * @sizeOf(workbench.Id);
        const reserved_piles = switch (cut) {
            .admission => if (delta.reserved_piles < 0)
                self.cut_orders.reserved_piles - @abs(delta.reserved_piles)
            else
                self.cut_orders.reserved_piles + @abs(delta.reserved_piles),
            .capture => 0,
        };
        const write_piles = self.log_piles.next_id != 1 or delta.piles > 0 or reserved_piles != 0;
        const write_growth = self.tree_growth.next_id != 1 or delta.growth > 0;
        const write_cuts = self.cut_orders.next_id != 1 or delta.cut_order_targets > 0;
        if (self.gatherers.next_id == 1 and additional_gatherers == 0 and !write_piles and !write_growth and !write_cuts) {
            return .{ .retained = 2 * workbench_bytes, .scratch = workbench_scratch };
        }
        const gatherers = self.gatherers.records.count() + additional_gatherers;
        const live_piles = if (delta.piles < 0) self.log_piles.records.count() - @abs(delta.piles) else self.log_piles.records.count() + @abs(delta.piles);
        const piles = live_piles + reserved_piles;
        const pile_bytes = if (write_piles) format.global_section_header_size + log_pile_wire.header_size + piles * log_pile_wire.record_size else 0;
        const trees = if (delta.growth < 0) self.tree_growth.count() - @abs(delta.growth) else self.tree_growth.count() + @abs(delta.growth);
        const growth_bytes = if (write_growth) format.global_section_header_size + tree_growth_wire.header_size + trees * tree_growth_wire.record_size else 0;
        const live_orders: usize = self.cut_orders.orders.count();
        const live_targets = self.cut_orders.snapshot_targets;
        const orders = if (delta.cut_order_targets < 0) live_orders - 1 else live_orders + @intFromBool(delta.cut_order_targets > 0);
        const targets = if (delta.cut_order_targets < 0) live_targets - @abs(delta.cut_order_targets) else live_targets + @abs(delta.cut_order_targets);
        const cut_bytes = if (write_cuts) format.global_section_header_size + cut_order_wire.size(orders, targets) else 0;
        const sort_scratch = @max(gatherers * @sizeOf(gatherer.Id), piles * @sizeOf(log_pile_state.Id), trees * @sizeOf(tree_growth.Id), orders * @sizeOf(tree_cut_orders.Id));
        const validation = @max(tree_growth_wire.validationScratch(trees), cut_order_wire.validationScratch(targets));
        return .{
            .retained = 2 * (format.global_size + workbench_payload + format.gatherer_header_size + gatherers * gatherer_wire.record_size + pile_bytes + growth_bytes + cut_bytes),
            .scratch = @max(workbench_scratch, workbench_bytes + sort_scratch, validation),
            .validation = validation,
        };
    }

    fn captureAdmissionOverhead(self: *const View, sources: usize, scratch: usize, additional_gatherers: usize) !usize {
        // An accepted site must still fit after handing back all of its baskets.
        const global = self.globalCaptureBound(self.reserved_gatherers.* + additional_gatherers, .{}, 0, .admission);
        try self.ensureGlobalCaptureFits(global);
        return std.math.add(usize, try self.captureWorkingOverhead(sources, scratch), global.retained + global.scratch);
    }

    fn globalStorageLimit(self: *const View) ?usize {
        const storage_limits = self.storage_limits orelse return null;
        return @min(storage_limits.max_tree_global_bytes, std.math.maxInt(u32));
    }

    pub fn ensureGlobalCaptureFits(self: *const View, bound: GlobalCaptureBound) !void {
        const limit = self.globalStorageLimit() orelse return;
        if (bound.retained / 2 > limit) return error.Capacity;
    }

    pub fn workbenchSaveRecordLimit(self: *const View, additional_gatherers: usize, delta: TreeSaveDelta) usize {
        const limit = self.globalStorageLimit() orelse return workbench.max_entries;
        const global = self.globalCaptureBound(self.reserved_gatherers.* + additional_gatherers, delta, 0, .admission);
        const non_workbench_bytes = @max(format.global_size, global.retained / 2) - workbench_wire.sizeUpperBound(self.workbenches);
        return workbench_wire.recordLimitForBytes(limit -| non_workbench_bytes);
    }

    pub fn captureAdmissionWorkingBytes(self: *const View, terrain: CaptureTerrainBound, additional_gatherers: usize) !usize {
        var required = try self.captureAdmissionOverhead(terrain.sources, terrain.scratch, additional_gatherers);
        required = try std.math.add(usize, required, terrain.output);
        required = try std.math.add(usize, required, try self.blueprintJournalMemory(self.blueprint_journal_summary.*, self.blueprint_journal.capacity));
        return std.math.add(usize, required, try self.warehouseCaptureWorkingBytes(0));
    }

    pub fn ensureGathererPlacementSaveCapacity(self: *const View, chunk: ChunkId, touched: []const ChunkId) !void {
        if (self.storage_limits == null) return;
        const base = try self.captureAdmissionWorkingBytes(try self.captureTerrainBound(.{ .touched = touched, .basket_chunk = chunk }), 1);
        const required = try std.math.add(usize, base, try zoneCaptureWorkingBytes(try self.currentZoneCapturePlan()));
        if (required > self.limits.working_bytes) return error.WorkingCapacityExceeded;
    }

    pub fn ensureTreeSaveCapacity(self: *const View, planned_terrain: ?CaptureTerrainBound, additional_zone_chunks: usize, additional_workbenches: usize, delta: TreeSaveDelta) !void {
        const storage_limits = self.storage_limits orelse return;
        const global = self.globalCaptureBound(self.reserved_gatherers.*, delta, additional_workbenches, .admission);
        try self.ensureGlobalCaptureFits(global);
        // Reserve the global snapshot alongside the existing journal and a
        // conservative terrain bound, without scanning terrain or pile records.
        const sources = @min(self.limits.manifest_entries, self.modified_chunks.count());
        const terrain = planned_terrain orelse CaptureTerrainBound{
            .sources = sources,
            .scratch = if (sources == 0) 0 else persistence.maximumScratchBound(),
            .output = if (sources == 0) 0 else format.max_chunk_record_bytes,
        };
        if (planned_terrain != null and terrain.output > self.limits.output_bytes) return error.OutputCapacityTooSmall;
        var required = try self.captureWorkingOverhead(terrain.sources, terrain.scratch);
        required = try std.math.add(usize, required, global.retained + global.scratch + terrain.output);
        required = try std.math.add(usize, required, try self.blueprintJournalMemory(self.blueprint_journal_summary.*, self.blueprint_journal.capacity));
        required = try std.math.add(usize, required, try self.warehouseCaptureWorkingBytes(delta.deliveries));
        if (self.zones.revision != self.durable_zone_revision.* or additional_zone_chunks != 0) {
            required = try std.math.add(usize, required, try zone_wire.captureWorkingUpperBound(self.zones, storage_limits.zones, additional_zone_chunks));
        }
        if (required > self.limits.working_bytes) return error.WorkingCapacityExceeded;
    }

    pub fn ensurePileTransitionSaveCapacity(self: *const View, dirty: []const ChunkId, added_raw_grass: usize, additional_zone_chunks: usize, additional_workbenches: usize, delta: TreeSaveDelta) !void {
        if (self.storage_limits == null) return;
        // Use exact source bounds only when conservative bounds cannot admit
        // the change without a scan of previously changed terrain.
        if (self.modified_chunks.count() <= self.limits.manifest_entries and format.max_chunk_record_bytes <= self.limits.output_bytes) {
            if (self.ensureTreeSaveCapacity(null, additional_zone_chunks, additional_workbenches, delta)) |_| {
                return;
            } else |err| if (err != error.WorkingCapacityExceeded) return err;
        }
        var terrain = try self.captureTerrainBound(.{ .touched = dirty });
        if (added_raw_grass != 0) {
            const grass_bytes = 9 + added_raw_grass * 11;
            terrain.output += grass_bytes;
            terrain.scratch += grass_bytes + added_raw_grass * @sizeOf(format.Timer);
        }
        try self.ensureTreeSaveCapacity(terrain, additional_zone_chunks, additional_workbenches, delta);
    }

    pub fn ensureExtractionZoneSaveCapacity(self: *const View, bounds: extraction_zone.Bounds, cells: []const extraction_zone_state.SourceCell, touched: []const ChunkId) !void {
        const storage_limits = self.storage_limits orelse return;
        const zone = try zone_wire.admissionBound(self.zones, bounds, cells, storage_limits.zones);
        var required = try self.captureAdmissionWorkingBytes(try self.captureTerrainBound(.{ .touched = touched }), 0);
        required = try std.math.add(usize, required, try std.math.mul(usize, 2, zone.changes_size));
        required = try std.math.add(usize, required, zone.scratch);
        if (required > self.limits.working_bytes) return error.WorkingCapacityExceeded;
    }

    pub fn ensureTreeTerrainSaveCapacity(self: *const View, planned: *const tree_terrain_plan.Chunks, dirty_count: u32, zone_chunks: usize, benches: usize, delta: TreeSaveDelta) !void {
        if (self.storage_limits == null) return;
        const sources = self.modified_chunks.count() + @as(usize, dirty_count);
        if (sources <= self.limits.manifest_entries and format.max_chunk_record_bytes <= self.limits.output_bytes) {
            const bound: CaptureTerrainBound = .{ .sources = sources, .scratch = persistence.maximumScratchBound(), .output = format.max_chunk_record_bytes };
            if (self.ensureTreeSaveCapacity(bound, zone_chunks, benches, delta)) |_| return else |err| {
                if (err != error.WorkingCapacityExceeded) return err;
            }
        }
        const bound = try self.captureTerrainBound(.{ .planned = planned });
        try self.ensureTreeSaveCapacity(bound, zone_chunks, benches, delta);
    }

    pub fn extractionZoneTerrainCapacity(self: *const View, touched: []const ChunkId) !void {
        if (self.storage_limits == null) return;
        if (touched.len > self.limits.manifest_entries) return error.Capacity;
        var dirty: usize = 0;
        var chunks = self.modified_chunks.iterator();
        while (chunks.next()) |entry| {
            const revision = entry.value_ptr.chunk_revision;
            if (revision != 0 and self.wal_revisions.get(entry.key_ptr.*) != revision) dirty += 1;
        }
        if (dirty > self.limits.manifest_entries) return error.Capacity;
        for (touched) |id| {
            const revision = if (self.modified_chunks.getPtr(id)) |chunk| chunk.chunk_revision else 0;
            if (revision == 0 or self.wal_revisions.get(id) == revision) dirty += 1;
        }
        if (dirty > self.limits.manifest_entries) return error.JournalBackpressure;
    }

    pub fn blueprintJournalMemory(self: *const View, summary: blueprint_wire.PrepareSummary, capacity: usize) !usize {
        const limits = if (self.storage_limits) |limits| limits.blueprints else blueprint_wire.Limits{};
        return std.math.add(usize, try blueprint_wire.prepareMemoryBound(summary, limits), try std.math.add(usize, summary.encoded_bytes, try std.math.mul(usize, capacity, @sizeOf(blueprint_wire.Op))));
    }

    pub fn captureWorkingOverhead(self: *const View, source_count: usize, scratch: usize) !usize {
        var bytes = try std.math.add(usize, @sizeOf(persistence.Job), scratch);
        const work_count = @min(blueprint_road_updates.capacity, self.road_work_count.* + 10);
        bytes = try std.math.add(usize, bytes, try persistence.pendingWorkMemoryBound(try deferred_work.encodedSize(work_count)));
        bytes = try std.math.add(usize, bytes, try std.math.mul(usize, work_count, @sizeOf(deferred_work.Key)));
        bytes = try std.math.add(usize, bytes, try std.math.add(usize, playerEncodedBytes(self.players.count(), self.player_expansion_bytes.*), try std.math.mul(usize, self.players.count(), @sizeOf(u64))));
        bytes = try std.math.add(usize, bytes, try std.math.mul(usize, source_count, 2 * @sizeOf(persistence.Source) + 2 + @sizeOf([]u8)));
        const ring_target = try std.math.add(usize, source_count, 4);
        const ring_peak = try std.math.add(usize, self.completion_ring_capacity.*, @max(self.completion_ring_capacity.*, ring_target));
        bytes = try std.math.add(usize, bytes, try std.math.mul(usize, ring_peak, @sizeOf(persistence.Event)));
        const hold_target = @max(@as(usize, self.source_holds.capacity()), try std.math.mul(usize, source_count, 4));
        const wal_target = @max(@as(usize, self.wal_revisions.capacity()), try std.math.mul(usize, try std.math.add(usize, self.wal_revisions.count(), source_count), 4));
        const hash_peak = try std.math.add(usize, try std.math.add(usize, hold_target, self.source_holds.capacity()), try std.math.add(usize, wal_target, self.wal_revisions.capacity()));
        return std.math.add(usize, bytes, try std.math.add(usize, try std.math.mul(usize, hash_peak, @sizeOf(u32) + @sizeOf(u64) + 16), 512));
    }

    /// Count every resident modified chunk as potentially dirty and reserve the
    /// largest legal metadata scratch. A fill can additionally dirty its target
    /// chunk. No chunk or journal scan is needed here.
    pub fn blueprintJournalTerrainAllowance(self: *const View, additional_chunks: usize, additional_gatherers: usize) !usize {
        const sources = @min(self.limits.manifest_entries, try std.math.add(usize, self.modified_chunks.count(), additional_chunks));
        var overhead = try self.captureAdmissionOverhead(sources, persistence.maximumScratchBound(), additional_gatherers);
        if (additional_gatherers != 0) {
            overhead = try std.math.add(usize, overhead, try self.warehouseCaptureWorkingBytes(0));
            overhead = try std.math.add(usize, overhead, try zoneCaptureWorkingBytes(try self.currentZoneCapturePlan()));
        }
        return self.limits.working_bytes -| self.limits.output_bytes -| overhead;
    }

    pub fn capturePreflight(self: *const View, input: CapturePreflightInput) !CapturePreflight {
        // Before allocating any capture manifest or growing bookkeeping, reserve
        // a conservative peak including old/new hash-table and ring overlap.
        var preflight_bytes = try std.math.add(usize, self.limits.output_bytes, try self.captureWorkingOverhead(input.terrain.sources, input.terrain.scratch));
        preflight_bytes = try std.math.add(usize, preflight_bytes, input.blueprint_change_bytes);
        preflight_bytes = try std.math.add(usize, preflight_bytes, input.blueprint_prepare_bytes);
        preflight_bytes = try std.math.add(usize, preflight_bytes, input.journal_capacity_bytes);
        preflight_bytes = try std.math.add(usize, preflight_bytes, input.warehouse_capture_bytes);
        preflight_bytes = try std.math.add(usize, preflight_bytes, input.global.retained + input.global.scratch);
        preflight_bytes = try std.math.add(usize, preflight_bytes, input.zone_capture_bytes);
        // A bounded smaller queue lets an admitted journal drain without
        // dropping operations or separating blueprint progress from terrain.
        var output_bytes = self.limits.output_bytes;
        if (preflight_bytes > self.limits.working_bytes) {
            const excess = preflight_bytes - self.limits.working_bytes;
            if (excess > output_bytes -| input.terrain.output) return error.WorkingCapacityExceeded;
            output_bytes -= excess;
            preflight_bytes -= excess;
        }
        return .{ .working_bytes = preflight_bytes, .output_bytes = output_bytes };
    }
};

pub fn zoneCaptureWorkingBytes(plan: ?zone_wire.CapturePlan) !usize {
    const zones = plan orelse return 0;
    return std.math.add(usize, try std.math.mul(usize, 2, zones.encoded_size), zones.overhead_bytes);
}

pub fn playerEncodedBytes(count: usize, expansion_bytes: usize) usize {
    const baseline = std.math.mul(usize, count, 53) catch return std.math.maxInt(usize);
    return std.math.add(usize, baseline, expansion_bytes) catch std.math.maxInt(usize);
}
