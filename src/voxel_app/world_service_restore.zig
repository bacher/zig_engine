//! Saved-world restore readers and cross-record validation.
//! The service owns installed state and builds its runtime queues before launch.
const std = @import("std");
const engine = @import("engine");
const WorldLayout = engine.WorldLayout;
const ChunkCoords = engine.ChunkCoords;
const ChunkId = @import("consts.zig").ChunkId;
const CHUNK_SIZE = @import("consts.zig").CHUNK_SIZE;
const world = @import("world.zig");
const world_generator = @import("world_generator.zig");
const PreparedWorldGenerator = world_generator.PreparedWorldGenerator;
const transformations = @import("block_transformations.zig");
const rules = @import("block_rules.zig");
const format = @import("persistence/format.zig");
const storage = @import("persistence/storage.zig");
const blueprint = @import("blueprint.zig");
const blueprint_runtime = @import("blueprint_runtime.zig");
const blueprint_wire = @import("persistence/blueprints.zig");
const blueprint_admission = @import("blueprint_admission.zig");
const blueprint_road_updates = @import("blueprint_road_updates.zig");
const construction_jobs = @import("construction_jobs.zig");
const deferred_work = @import("deferred_world_work.zig");
const direct_workbench_geometry = @import("direct_workbench_geometry.zig");
const extraction_zone = @import("extraction_zone.zig");
const extraction_zone_state = @import("extraction_zone_state.zig");
const gatherer = @import("gatherer_state.zig");
const gatherer_wire = @import("persistence/gatherers.zig");
const log_pile = @import("log_pile.zig");
const log_pile_haul = @import("log_pile_haul.zig");
const log_pile_state = @import("log_pile_state.zig");
const quarry_jobs = @import("quarry_jobs.zig");
const quarry_supply = @import("quarry_supply.zig");
const space_queries = @import("space_queries.zig");
const supply_geometry = @import("supply_geometry.zig");
const tree_cut_orders = @import("tree_cut_orders.zig");
const tree_growth = @import("tree_growth.zig");
const tree_ownership = @import("tree_ownership.zig");
const warehouse_haul_jobs = @import("warehouse_haul_jobs.zig");
const warehouse_layout = @import("warehouse_layout.zig");
const warehouse_state = @import("warehouse_state.zig");
const warehouse_wire = @import("persistence/warehouses.zig");
const workbench = @import("workbench_registration.zig");
const workbench_jobs = @import("workbench_jobs.zig");
const workbench_production = @import("workbench_production.zig");
const workbench_wire = @import("persistence/workbenches.zig");
const Time = @import("world_clock.zig").Time;

pub fn validateDescriptor(saved: *const storage.Store, layout: *const WorldLayout, generator: world_generator.WorldGenerator) !void {
    const descriptor = try format.decodeDescriptor(saved.descriptor);
    const seed: u64 = switch (generator) {
        .flat => 0,
        .flat_seeded => |value| value,
        .natural => |value| value.seed,
        .terrain => return error.UnsupportedGenerator,
    };
    const settings: format.GeneratorSettings = switch (generator) {
        .flat, .flat_seeded => .flat,
        .natural => |value| .{ .natural = value.settings },
        .terrain => unreachable,
    };
    try format.validateRuntimeIdentity(descriptor, .{ @intCast(layout.size_in_chunks[0]), @intCast(layout.size_in_chunks[1]), @intCast(layout.size_in_chunks[2]) }, seed, settings);
}

/// Borrows startup inputs. Each stage owns its own temporary terrain cache.
pub const Source = struct {
    saved: *storage.Store,
    allocator: std.mem.Allocator,
    layout: *const WorldLayout,
    prepared: *const PreparedWorldGenerator,

    pub fn openTerrain(self: Source) Terrain {
        return .{ .source = self };
    }

    pub fn decodeWarehouses(self: Source, world_session: u64) !warehouse_state.State {
        const saved = self.saved;
        return warehouse_wire.decodeStateAt(self.allocator, saved.warehouses, @bitCast(self.layout.size_in_blocks), world_session, saved.limits.warehouses, .at(try format.decodeGlobal(saved.global)));
    }

    pub fn extractionZones(self: Source, live: std.mem.Allocator, constructions: *const blueprint_runtime.State) !extraction_zone_state.State {
        const world_size = self.layout.size_in_blocks;
        const saved = self.saved;
        var zones = try saved.zones.restore(live, world_size, saved.limits.zones);
        errdefer zones.deinit(live);
        if (zones.records.items.len != 0) {
            var instances = constructions.instances.valueIterator();
            while (instances.next()) |instance| {
                if (!instance.active) continue;
                const definition = constructions.definitions.get(instance.definition_id) orelse return error.InvalidExtractionZoneTerrain;
                if (zones.intersects(space_queries.constructionBounds(definition.definition.size, instance.origin, instance.rotation))) return error.InvalidExtractionZoneTerrain;
            }
            var terrain: Terrain = .{ .source = self };
            defer terrain.deinit();
            var chunks = zones.by_chunk.keyIterator();
            while (chunks.next()) |coords| {
                if (!saved.index.contains(self.layout.encodeChunkCoords(@bitCast(coords.*)))) return error.InvalidExtractionZoneTerrain;
            }
            for (zones.records.items) |zone| {
                var cells = zone.bounds.cells(world_size[0]);
                while (cells.next()) |cell| {
                    const raw: rules.BlockType = @fromBackingInt(@intCast(try terrain.get(cell)));
                    const immutable = self.prepared.isCanonicalDeeprock(cell);
                    if (immutable or raw != .none) return error.InvalidExtractionZoneTerrain;
                }
                // Same-chunk root soil is checked by the decoder. A permanent
                // quarry still claims its entire top face after exhaustion.
                const end = zone.bounds.min[2] + zone.bounds.size[2];
                if (end < world_size[2] and end % CHUNK_SIZE == 0) {
                    const above: extraction_zone.Bounds = .{ .min = .{ zone.bounds.min[0], zone.bounds.min[1], end }, .size = .{ zone.bounds.size[0], zone.bounds.size[1], 1 } };
                    var upper = above.chunks(world_size);
                    while (upper.next()) |coords| if (try terrain.hasTreeRootAbove(zone.bounds, @bitCast(coords))) return error.InvalidExtractionZoneTerrain;
                }
            }
        }
        return zones;
    }

    pub fn validateLogPiles(self: Source, claims: space_queries.SpaceQueries) !void {
        const world_size = self.layout.size_in_blocks;
        var terrain: Terrain = .{ .source = self };
        defer terrain.deinit();
        var records = claims.log_piles.records.valueIterator();
        while (records.next()) |record| for ([_]?log_pile.Column{
            record.occupiedColumn(world_size, .root), record.occupiedColumn(world_size, .neighbor),
        }) |occupied| {
            const column = occupied orelse continue;
            const inset = self.prepared.playableYInset();
            if (column.base[1] < inset or column.base[1] >= world_size[1] - inset) return error.InvalidPileTerrain;
            var cell = column.supportCell();
            while (cell[2] < column.base[2] + column.height) : (cell[2] += 1) {
                if (claims.blocksRestoredPileCell(cell)) return error.InvalidPileTerrain;
                const material: rules.BlockType = @fromBackingInt(@intCast(try terrain.get(cell)));
                if (cell[2] < column.base[2]) {
                    if (!material.canSupportPallet()) return error.InvalidPileTerrain;
                } else if (material != .none) return error.InvalidPileTerrain;
            }
        };
    }

    pub fn validateGrowthRoots(self: Source, growth: *const tree_growth.State) !void {
        if (growth.count() == 0) return;
        const a = self.allocator;
        const root_chunks = try self.sortedRootChunks(growth.count(), growth.roots.keyIterator());
        defer a.free(root_chunks);
        var matched: usize = 0;
        for (root_chunks, 0..) |id, i| {
            if (i != 0 and root_chunks[i - 1] == id) continue;
            var metadata = (try self.readTreeMetadata(id)) orelse return error.InvalidTreeGrowthTerrain;
            defer metadata.deinit(a);
            try validateGrowthRecords(growth, metadata.tree_records);
            for (metadata.tree_records) |record| {
                if (record.rootChunk(self.layout) == id and growth.at(record.descriptor.root) != null) matched += 1;
            }
        }
        if (matched != growth.count()) return error.InvalidTreeGrowthTerrain;
    }

    pub fn validateCutRoots(self: Source, cut_orders: *const tree_cut_orders.State) !void {
        if (cut_orders.roots.count() == 0) return;
        const a = self.allocator;
        const root_chunks = try self.sortedRootChunks(cut_orders.roots.count(), cut_orders.roots.keyIterator());
        defer a.free(root_chunks);
        var matched: usize = 0;
        for (root_chunks, 0..) |id, i| {
            if (i != 0 and root_chunks[i - 1] == id) continue;
            if (try self.readTreeMetadata(id)) |decoded| {
                var metadata = decoded;
                defer metadata.deinit(a);
                matched += self.countCutRoots(cut_orders, id, metadata.tree_records);
            } else if (self.prepared.profile() == .natural) {
                const coords = self.layout.decodeChunkId(id);
                const generator = world_generator.ColumnGenerator.init(self.prepared, .{ coords[0], coords[1] });
                const column = &generator.column.natural;
                for (column.trees[0..column.tree_count]) |tree| {
                    const record = tree_ownership.Record.generated(tree.descriptor());
                    if (record.rootChunk(self.layout) == id and cut_orders.claim(record.instance()) != null) matched += 1;
                }
            }
        }
        if (matched != root_chunks.len) return error.InvalidCutTargetTerrain;
    }

    fn countCutRoots(self: Source, cut_orders: *const tree_cut_orders.State, id: ChunkId, records: []const tree_ownership.Record) usize {
        var matched: usize = 0;
        for (records) |record| {
            switch (record.descriptor.variant.shape_id) {
                .sapling, .young => continue,
                else => {},
            }
            if (record.rootChunk(self.layout) == id and cut_orders.claim(record.instance()) != null) matched += 1;
        }
        return matched;
    }

    fn sortedRootChunks(self: Source, count: usize, key_iterator: anytype) ![]ChunkId {
        const chunks = try self.allocator.alloc(ChunkId, count);
        var roots = key_iterator;
        for (chunks) |*id| {
            const coords, _ = world.splitBlockCoords(roots.next().?.*);
            id.* = self.layout.encodeChunkCoords(coords);
        }
        std.mem.sortUnstable(ChunkId, chunks, {}, std.sort.asc(ChunkId));
        return chunks;
    }

    fn readTreeMetadata(self: Source, id: ChunkId) !?format.Metadata {
        const a = self.allocator;
        const encoded = (try self.saved.readChunk(a, id)) orelse return null;
        defer a.free(encoded);
        const codec = self.saved.chunkCodec();
        var chunk = try codec.decode(a, self.saved.world_uuid, encoded);
        defer chunk.deinit(a);
        return try codec.decodeMetadata(a, chunk.view());
    }

    pub fn workbenches(self: Source, claims: space_queries.SpaceQueries) !WorkbenchReader {
        const simulation = try format.globalSimulation(self.saved.global);
        return .{ .decoded = try workbench_wire.Reader.init(simulation.workbenches), .terrain = .{ .source = self }, .claims = claims };
    }

    pub fn restoreGatherers(self: Source, live: std.mem.Allocator, now: Time, climate: gatherer.ClimateSource, claims: space_queries.SpaceQueries, gatherers: *gatherer.State) !void {
        const saved = self.saved;
        const simulation = try format.globalSimulation(saved.global);
        if (simulation.next_gatherer == 1) return;
        var terrain: Terrain = .{ .source = self };
        defer terrain.deinit();
        var reader: format.Reader = .{ .bytes = simulation.gatherer_records };
        const records = try self.allocator.alloc(gatherer.Record, reader.bytes.len / gatherer_wire.record_size);
        defer self.allocator.free(records);
        const inset = self.prepared.playableYInset();
        for (records) |*record| {
            record.* = try gatherer_wire.read(&reader, now);
            const basket = record.position;
            for (basket, @as([3]u32, self.layout.size_in_blocks)) |coordinate, size| {
                if (coordinate >= size) return error.InvalidGatherer;
            }
            const coords, _ = world.splitBlockCoords(basket);
            if (!saved.index.contains(self.layout.encodeChunkCoords(coords))) return error.InvalidGatherer;
            if (basket[1] < inset or basket[1] >= self.layout.size_in_blocks[1] - inset) return error.InvalidGatherer;
            const floor: [3]u32 = .{ basket[0], basket[1], basket[2] - 1 };
            if (claims.blocksRestoredGatherer(basket, floor) or
                try terrain.get(basket) != @backingInt(rules.BlockType.basket)) return error.InvalidGatherer;
            const support: rules.BlockType = switch (claims.blueprints.physicalAt(floor)) {
                .unknown => return error.InvalidGatherer,
                .material => |material| material,
                .unowned => @fromBackingInt(@intCast(try terrain.get(floor))),
            };
            if (!support.canSupportPallet()) return error.InvalidGatherer;
        }
        try gatherers.restore(live, climate, records, simulation.next_gatherer, now);
    }
};

const Terrain = struct {
    const BottomRoots = std.StaticBitSet(CHUNK_SIZE * CHUNK_SIZE);

    const Blocks = [format.cell_count]u8;

    source: Source,
    blocks: std.AutoHashMapUnmanaged(ChunkId, *Blocks) = .empty,
    bottom_roots: std.AutoHashMapUnmanaged(ChunkId, BottomRoots) = .empty,

    pub fn validateBlueprints(self: *Terrain) !void {
        try self.source.saved.blueprints.validateTerrain(self, Terrain.get, self.source.saved.dimensions);
        var instances = self.source.saved.blueprints.instances.valueIterator();
        while (instances.next()) |instance| for (instance.portions) |portion| {
            const raw_revision = if (self.source.saved.index.get(portion.chunk_id)) |location| location.revision else 0;
            if (portion.terrain_revision > raw_revision) return error.InvalidBlueprintTerrain;
        };
    }

    pub fn validateWarehouses(self: *Terrain, state: *const warehouse_state.State, now: Time, claims: space_queries.SpaceQueries) !void {
        const a = self.source.allocator;
        const world_size = self.source.layout.size_in_blocks;
        var records = state.records.valueIterator();
        while (records.next()) |record| {
            const geometry = record.geometry;
            if (claims.warehouseEnvelopeIntersectsQuarry(geometry)) return error.InvalidWarehouseTerrain;
            const inset = self.source.prepared.playableYInset();
            const ymin = @as(i64, geometry.origin[1]) + geometry.bounds.ymin - 1;
            const ymax = @as(i64, geometry.origin[1]) + geometry.bounds.ymax + 1;
            if (ymin < inset or ymax >= world_size[1] - inset) return error.InvalidWarehouseTerrain;
            var y = geometry.bounds.ymin;
            while (y <= geometry.bounds.ymax) : (y += 1) {
                var x = geometry.bounds.xmin;
                while (x <= geometry.bounds.xmax) : (x += 1) {
                    const cell = geometry.worldCell(world_size, .{ x, y, -1 }) orelse return error.InvalidWarehouseTerrain;
                    if (claims.quarryClaimed(cell) or !(try self.composedMaterial(claims, cell)).canSupportPallet()) return error.InvalidWarehouseTerrain;
                }
            }
            var z: i8 = 0;
            while (z < warehouse_layout.levels) : (z += 1) {
                y = geometry.bounds.ymin - 1;
                while (y <= geometry.bounds.ymax + 1) : (y += 1) {
                    var x = geometry.bounds.xmin - 1;
                    while (x <= geometry.bounds.xmax + 1) : (x += 1) {
                        const cell = geometry.worldCell(world_size, .{ x, y, z }) orelse return error.InvalidWarehouseTerrain;
                        if (claims.isBlueprintMember(cell)) return error.InvalidWarehouseTerrain;
                        const expected: rules.BlockType = if (geometry.containsMember(.{ x, y, z })) .pallet else .none;
                        if (try self.composedMaterial(claims, cell) != expected) return error.InvalidWarehouseTerrain;
                    }
                }
            }
        }
        try validateQuarryJobs(a, state, claims.zones, now);
        try validateWarehouseHaulJobs(state, now);
    }

    fn get(context: *@This(), block: [3]u32) !u8 {
        const source = context.source;
        const coords, const local = world.splitBlockCoords(block);
        const id = source.layout.encodeChunkCoords(coords);
        const data = context.blocks.get(id) orelse blk: {
            var source_bytes = context.blocks.count() *| @sizeOf(Blocks) +|
                blueprint_runtime.estimatedMapBytes(ChunkId, *Blocks, context.blocks.capacity());
            if (@sizeOf(Blocks) > blueprint_admission.default_max_snapshot_bytes -| source_bytes) {
                // Validation streams across arbitrarily many saved chunks;
                // cache capacity cannot make an admitted world unopenable.
                context.clearBlocks();
                source_bytes = 0;
            }
            const a = source.allocator;
            var source_window: @import("construction_allocation_window.zig").Window = .{ .backing = a, .limit = blueprint_admission.default_max_snapshot_bytes, .used = source_bytes, .peak = source_bytes };
            const owned = try source_window.allocator().create(Blocks);
            errdefer a.destroy(owned);
            if (try source.saved.readChunk(a, id)) |encoded| {
                defer a.free(encoded);
                var decoded = try source.saved.chunkCodec().decode(a, source.saved.world_uuid, encoded);
                defer decoded.deinit(a);
                @memcpy(owned, decoded.blocks);
            } else {
                const column = world_generator.ColumnGenerator.init(source.prepared, .{ coords[0], coords[1] });
                const chunk = try column.tryGenerateChunk(a, coords[2]);
                defer chunk.deinit(a);
                const raw = chunk.content.toData();
                @memcpy(owned, std.mem.asBytes(&raw.blocks));
            }
            try context.blocks.put(source_window.allocator(), id, owned);
            break :blk owned;
        };
        return data[transformations.index(local)];
    }

    fn clearBlocks(context: *@This()) void {
        var values = context.blocks.valueIterator();
        while (values.next()) |value| context.source.allocator.destroy(value.*);
        context.blocks.deinit(context.source.allocator);
        context.blocks = .empty;
    }

    fn hasTreeRootAbove(context: *@This(), bounds: extraction_zone.Bounds, coords: ChunkCoords) !bool {
        const layout = context.source.layout;
        const id = layout.encodeChunkCoords(coords);
        const roots = context.bottom_roots.get(id) orelse find: {
            // Nearby zones often share one upper chunk. Cache a bit per XY
            // coordinate on the bottom face and bound storage across the world.
            if (context.bottom_roots.count() == 512) context.bottom_roots.clearRetainingCapacity();
            const roots = try context.loadBottomFaceRoots(id, coords);
            context.bottom_roots.put(context.source.allocator, id, roots) catch {};
            break :find roots;
        };
        var occupied = roots.iterator(.{});
        while (occupied.next()) |index| {
            const floor: [3]u32 = .{
                @as(u32, @intCast(coords[0])) * CHUNK_SIZE + @as(u32, @intCast(index % CHUNK_SIZE)),
                @as(u32, @intCast(coords[1])) * CHUNK_SIZE + @as(u32, @intCast(index / CHUNK_SIZE)),
                @as(u32, @intCast(coords[2])) * CHUNK_SIZE - 1,
            };
            if (bounds.contains(layout.size_in_blocks[0], floor)) return true;
        }
        return false;
    }

    fn loadBottomFaceRoots(context: *@This(), id: ChunkId, coords: ChunkCoords) !BottomRoots {
        const source = context.source;
        const a = source.allocator;
        if (try source.readTreeMetadata(id)) |decoded| {
            var metadata = decoded;
            defer metadata.deinit(a);
            return bottomFaceRoots(source.layout, id, metadata.tree_records);
        }
        if (source.prepared.profile() != .natural) return .empty;
        const column = world_generator.ColumnGenerator.init(source.prepared, .{ coords[0], coords[1] });
        const chunk = try column.tryGenerateChunk(a, coords[2]);
        defer chunk.deinit(a);
        return bottomFaceRoots(source.layout, id, chunk.metadata.trees.entries.items);
    }

    fn bottomFaceRoots(layout: *const WorldLayout, id: ChunkId, records: []const tree_ownership.Record) BottomRoots {
        var roots: BottomRoots = .empty;
        for (records) |record| {
            if (record.rootChunk(layout) != id) continue;
            _, const local = world.splitBlockCoords(record.descriptor.root);
            if (local[2] == 0) roots.set(@as(usize, local[1]) * CHUNK_SIZE + local[0]);
        }
        return roots;
    }

    fn composedMaterial(self: *Terrain, claims: space_queries.SpaceQueries, cell: [3]u32) !rules.BlockType {
        if (claims.zones.cellAt(cell)) |owned| return owned.material;
        return switch (claims.blueprints.physicalAt(cell)) {
            .unknown => error.InvalidWarehouseTerrain,
            .material => |material| material,
            .unowned => @fromBackingInt(@intCast(try self.get(cell))),
        };
    }

    pub fn deinit(context: *@This()) void {
        context.clearBlocks();
        context.bottom_roots.deinit(context.source.allocator);
    }
};

pub const WorkbenchReader = struct {
    decoded: workbench_wire.Reader,
    terrain: Terrain,
    claims: space_queries.SpaceQueries,

    pub fn next(self: *WorkbenchReader) !?workbench_wire.Snapshot {
        const layout = self.terrain.source.layout;
        const snapshot = (try self.decoded.next(layout)) orelse return null;
        const record = snapshot.record;
        const geometry = record.geometry;
        if (record.registered()) {
            if (!compatible(self, geometry) or self.claims.workbenchHitsConstructionTarget(geometry) or
                !try workbench.matches(layout, geometry, .{ .context = self, .read = read, .compatible = compatible, .deferred = deferred })) return error.InvalidWorkbench;
        } else if (record.phase == .deferred and !deferred(self, geometry)) {
            return error.InvalidWorkbench;
        }
        return snapshot;
    }

    pub fn deinit(self: *WorkbenchReader) void {
        self.terrain.deinit();
    }

    fn read(raw: *anyopaque, cell: [3]u32) !rules.BlockType {
        const self: *WorkbenchReader = @ptrCast(@alignCast(raw));
        return self.terrain.composedMaterial(self.claims, cell);
    }

    fn compatible(raw: *anyopaque, geometry: workbench.Geometry) bool {
        const self: *WorkbenchReader = @ptrCast(@alignCast(raw));
        return self.claims.workbenchCompatible(geometry, self.terrain.source.prepared.playableYInset(), .{});
    }

    fn deferred(raw: *anyopaque, geometry: workbench.Geometry) bool {
        const self: *WorkbenchReader = @ptrCast(@alignCast(raw));
        return self.claims.workbenchInActiveSite(geometry, null);
    }
};

pub fn applyBlueprintProgress(value: *blueprint_runtime.Instance, instance: *const blueprint_wire.Instance) !void {
    if (value.fulfilled.len != instance.fulfilled.len) return error.InvalidBlueprint;
    @memcpy(value.fulfilled, instance.fulfilled);
    value.remaining = instance.remaining;
    value.phase = instance.phase;
    value.revision = instance.revision;
    for (instance.portions) |portion| {
        const slot = value.groupIndex(portion.chunk_id) orelse return error.InvalidBlueprint;
        if (portion.terrain_revision != 0) {
            value.target_groups[slot].transferred = true;
            value.target_groups[slot].terrain_revision = portion.terrain_revision;
            value.remaining_groups -= 1;
        }
    }
}

pub fn restoreDeferredWork(allocator: std.mem.Allocator, saved: *const storage.Store, queue: *blueprint_road_updates.Queue) !void {
    const keys = try deferred_work.decode(allocator, saved.pending_work, saved.dimensions, @min(saved.limits.max_pending_work, blueprint_road_updates.capacity));
    defer allocator.free(keys);
    try queue.restore(allocator, keys);
}

pub fn validateGrowthRecords(growth: *const tree_growth.State, records: []const tree_ownership.Record) !void {
    for (records) |record| {
        if (growth.at(record.descriptor.root)) |active| {
            if (!std.meta.eql(record, active.current())) return error.InvalidTreeGrowthTerrain;
        } else switch (record.descriptor.variant.shape_id) {
            .sapling, .young => return error.InvalidTreeGrowthTerrain,
            else => if (record.lifetime >= growth.next_id) return error.InvalidTreeGrowthTerrain,
        }
    }
}

fn validateQuarryJobs(allocator: std.mem.Allocator, state: *const warehouse_state.State, zones: *const extraction_zone_state.State, time: Time) !void {
    const now = time.milliseconds;
    var sources: std.AutoHashMapUnmanaged([3]u32, void) = .empty;
    defer sources.deinit(allocator);
    var jobs = state.delivery_state.records.valueIterator();
    while (jobs.next()) |delivery| {
        const job = delivery.quarrySchedule() orelse continue;
        const quarry = zones.recordAt(job.source_cell) orelse return error.InvalidQuarryJob;
        if (quarry.id != delivery.intent.source.id or zones.cellAt(job.source_cell) != null or
            (if (zones.highestOccupiedLayer(quarry.id)) |highest| highest > job.source_cell[2] else false) or
            job.actual_start_ms > now or (job.phase == .hauling and job.extraction_due_ms > now) or
            state.quarry_work.get(quarry.id).extracting > quarry_jobs.slotLimit(quarry.bounds)) return error.InvalidQuarryJob;
        const previous = try sources.getOrPut(allocator, job.source_cell);
        if (previous.found_existing) return error.InvalidQuarryJob;
        const travel = try quarry_supply.haul(state.world_size, job.source_cell, job.endpoint);
        if (travel.milliseconds != job.haul_ms or quarry_jobs.foodCost(travel.food) != job.food_cost) return error.InvalidQuarryJob;
        const destination = state.get(delivery.intent.destination) orelse return error.InvalidQuarryJob;
        if (!quarry_supply.inSupplyRange(state.world_size, quarry.bounds, destination.geometry)) return error.InvalidQuarryJob;
        const endpoint = try quarry_supply.bestEndpoint(state.world_size, job.source_cell, destination.geometry);
        if (!std.meta.eql(endpoint.cell, job.endpoint)) return error.InvalidQuarryJob;
    }
}

pub fn validateConstructionJobs(state: *const warehouse_state.State, sites: *const blueprint_runtime.State, workbenches: *const workbench.State, time: Time, layout: *const WorldLayout, world_session: u64) !void {
    var jobs = state.delivery_state.records.valueIterator();
    while (jobs.next()) |delivery| {
        const job = delivery.constructionSchedule() orelse continue;
        if (job.dispatch_ms > time.milliseconds or delivery.intent.destination.id > sites.max_instance_id) return error.InvalidConstructionJob;
        const instance = sites.instances.get(delivery.intent.destination.id) orelse return error.InvalidConstructionJob;
        if (instance.lifetime != delivery.intent.destination.lifetime or !instance.active or instance.phase != .building) return error.InvalidConstructionJob;
        const definition = (sites.definitions.get(instance.definition_id) orelse return error.InvalidConstructionJob).definition;
        if (job.cell_index >= definition.cells.len or definition.cells[job.cell_index] != delivery.intent.material or
            state.construction_work.count(delivery.intent.destination) > construction_jobs.slotLimit(definition.size)) return error.InvalidConstructionJob;
        const cell = blueprint_runtime.worldCell(layout, instance.origin, definition.size, instance.rotation, blueprint.cellAtIndex(definition.size, job.cell_index)) orelse return error.InvalidConstructionJob;
        const target = sites.targetAt(cell) orelse return error.InvalidConstructionJob;
        if (!std.meta.eql(cell, job.target_cell) or target.instance_id != instance.id or target.cell_index != job.cell_index) return error.InvalidConstructionJob;
        const bounds: extraction_zone.Bounds = .{ .min = instance.origin, .size = blueprint.rotatedSize(definition.size, instance.rotation) };
        if (delivery.intent.source.kind == .workbench) {
            if (delivery.intent.source.id > workbenches.max_id) return error.InvalidConstructionJob;
            // An issued but no longer present registration can still have
            // paid cargo in flight. Only a live original can have a refund.
            const source = workbench_jobs.freightEntry(workbenches, world_session, delivery.intent.source) catch continue;
            const range = direct_workbench_geometry.SiteRange.init(state.world_size[0], bounds);
            const route = direct_workbench_geometry.siteRoute(state.world_size, source.record.geometry, range, cell) catch return error.InvalidConstructionJob;
            if (!std.meta.eql(try route.schedule(job.cell_index, job.dispatch_ms), job)) return error.InvalidConstructionJob;
        } else if (state.get(delivery.intent.source)) |source| {
            if (!supply_geometry.inSupplyRange(state.world_size, bounds, source.geometry)) return error.InvalidConstructionJob;
            const pickup = try supply_geometry.bestPickup(state.world_size, cell, source.geometry);
            if (!std.meta.eql(pickup.cell, job.pickup)) return error.InvalidConstructionJob;
        }
    }
}

pub fn validateWarehouseHaulJobs(state: *const warehouse_state.State, time: Time) !void {
    const now = time.milliseconds;
    var records = state.records.valueIterator();
    while (records.next()) |record| {
        if (record.next_warehouse_dispatch_ms > now and record.next_warehouse_dispatch_ms - now > warehouse_haul_jobs.dispatch_interval_ms) return error.InvalidWarehouseHaulJob;
    }
    var jobs = state.delivery_state.records.valueIterator();
    while (jobs.next()) |delivery| {
        // The codec checks immutable geometry, travel cost and promises.
        // Only the service owns the saved simulation time for this cut.
        const job = if (delivery.work == .food_haul) delivery.work.food_haul.schedule else delivery.warehouseHaulSchedule() orelse continue;
        if (job.dispatch_ms > now) return error.InvalidWarehouseHaulJob;
    }
}

pub fn validateLogPileHauls(allocator: std.mem.Allocator, warehouses: *const warehouse_state.State, log_piles: *const log_pile_state.State, time: Time, inset: u32) !void {
    const Delivery = warehouse_state.deliveries.Delivery;
    const now = time.milliseconds;
    var trips: std.ArrayList(*const Delivery) = .empty;
    defer trips.deinit(allocator);
    var records = warehouses.delivery_state.records.valueIterator();
    while (records.next()) |delivery| {
        if (delivery.work != .log_pile_haul) continue;
        const source = delivery.intent.source.id;
        const job = delivery.work.log_pile_haul;
        if (source >= log_piles.next_id or job.dispatch_ms > now or
            job.pickup[1] < inset or job.pickup[1] >= warehouses.world_size[1] - inset) return error.InvalidJobSchedule;
        try trips.append(allocator, delivery);
    }
    const Order = struct {
        fn less(_: void, first: *const Delivery, second: *const Delivery) bool {
            const a = first.intent.source.id;
            const b = second.intent.source.id;
            return a < b or (a == b and first.work.log_pile_haul.dispatch_ms < second.work.log_pile_haul.dispatch_ms);
        }
    };
    std.mem.sortUnstable(*const Delivery, trips.items, {}, Order.less);
    const interval = warehouse_haul_jobs.dispatch_interval_ms;
    var first: usize = 0;
    while (first < trips.items.len) {
        const source = trips.items[first].intent.source.id;
        const pickup = trips.items[first].work.log_pile_haul.pickup;
        var last = first;
        while (last + 1 < trips.items.len and trips.items[last + 1].intent.source.id == source) : (last += 1) {
            const previous = trips.items[last].work.log_pile_haul;
            const following = trips.items[last + 1].work.log_pile_haul;
            if (following.dispatch_ms - previous.dispatch_ms < interval or
                !std.meta.eql(following.pickup, pickup)) return error.InvalidJobSchedule;
        }
        const count = last - first + 1;
        const after_last = std.math.add(u64, trips.items[last].work.log_pile_haul.dispatch_ms, interval) catch return error.InvalidJobSchedule;
        if (log_piles.get(source)) |pile| {
            if (!std.meta.eql(pickup, pile.identity.root) or pile.next_dispatch_ms < after_last) return error.InvalidJobSchedule;
            // A later deadline proves another departure, even if that log arrived before these.
            const later = pile.next_dispatch_ms - after_last;
            if (later != 0 and later < interval) return error.InvalidJobSchedule;
            if (pile.stock + count + @intFromBool(later != 0) > pile.maxInitialStock()) return error.InvalidJobSchedule;
        } else if (count > log_pile.max_yield) return error.InvalidJobSchedule;
        first = last + 1;
    }
}

pub fn restoreFoodHauls(warehouses: *const warehouse_state.State, gatherers: *gatherer.State) !void {
    var jobs = warehouses.delivery_state.records.valueIterator();
    while (jobs.next()) |delivery| {
        if (delivery.work != .food_haul or delivery.intent.source.kind != .gatherer) continue;
        const id = delivery.intent.source.id;
        const record = gatherers.get(id) orelse return error.InvalidGatherer;
        if (!std.meta.eql(record.position, delivery.work.food_haul.schedule.pickup) or
            record.outstanding_trips == std.math.maxInt(u32)) return error.InvalidGatherer;
        gatherers.beginExport(id);
    }
}

pub fn validateWorkbenchHauls(a: std.mem.Allocator, state: *const warehouse_state.State, workbenches: *const workbench.State, time: Time, world_session: u64) !void {
    const Accounting = struct { inbound: std.StaticBitSet(workbench_production.buffer_capacity) = .empty, outbound: u32 = 0 };
    const now = time.milliseconds;
    var accounting: std.AutoHashMapUnmanaged(workbench.Id, Accounting) = .empty;
    defer accounting.deinit(a);
    var dispatches: std.ArrayList(warehouse_haul_jobs.ValidationDispatch) = .empty;
    defer dispatches.deinit(a);
    var deliveries = state.delivery_state.records.valueIterator();
    while (deliveries.next()) |delivery| {
        const workbench_construction = delivery.work == .construction and delivery.intent.source.kind == .workbench;
        const pile_inbound = delivery.work == .log_pile_haul and delivery.intent.destination.kind == .workbench;
        const haul = if (pile_inbound) delivery.work.log_pile_haul else delivery.workbenchHaulSchedule() orelse delivery.directWorkbenchHaulSchedule();
        const dispatch_ms = if (workbench_construction) delivery.work.construction.dispatch_ms else (haul orelse continue).dispatch_ms;
        if (dispatch_ms > now) return error.InvalidWorkbenchJob;
        var source: ?*const workbench.Entry = null;
        var destination: ?*const workbench.Entry = null;
        if (workbench_construction) {
            // Construction validation checked the source's issued ID and
            // route. Its cooldown participates alongside all bench freight.
            source = workbench_jobs.freightEntry(workbenches, world_session, delivery.intent.source) catch null;
        } else if (pile_inbound) {
            destination = try workbench_jobs.freightEntry(workbenches, world_session, delivery.intent.destination);
            const expected = log_pile_haul.workbenchSchedule(state.world_size, haul.?.pickup, destination.?.record.geometry, dispatch_ms) catch return error.InvalidWorkbenchJob;
            if (!std.meta.eql(expected, haul.?)) return error.InvalidWorkbenchJob;
        } else if (delivery.work == .direct_workbench_haul) {
            delivery.validate(state.delivery_state.next_id) catch return error.InvalidWorkbenchJob;
            source = try workbench_jobs.freightEntry(workbenches, world_session, delivery.intent.source);
            destination = try workbench_jobs.freightEntry(workbenches, world_session, delivery.intent.destination);
            const expected = direct_workbench_geometry.benchSchedule(state.world_size, source.?.record.geometry, destination.?.record.geometry, dispatch_ms) catch return error.InvalidWorkbenchJob;
            if (!std.meta.eql(expected, haul.?)) return error.InvalidWorkbenchJob;
        } else {
            const direction = delivery.intent.workbenchDirection() orelse return error.InvalidWorkbenchJob;
            const inbound = direction == .inbound;
            const entry = try workbench_jobs.freightEntry(workbenches, world_session, if (inbound) delivery.intent.destination else delivery.intent.source);
            const warehouse = state.get(if (inbound) delivery.intent.source else delivery.intent.destination) orelse return error.InvalidWorkbenchJob;
            workbench_jobs.validateSchedule(state.world_size, entry.record.geometry, warehouse.geometry, direction, haul.?) catch return error.InvalidWorkbenchJob;
            if (inbound) destination = entry else source = entry;
        }
        if (destination) |entry| {
            const found = try accounting.getOrPut(a, entry.record.id);
            if (!found.found_existing) found.value_ptr.* = .{};
            // Match one distinct saved slot for every live delivery, including
            // repeated ingredients in the same recipe.
            for (entry.record.production.inbound.items(), 0..) |material, index| {
                if (material != delivery.intent.material or found.value_ptr.inbound.isSet(index)) continue;
                found.value_ptr.inbound.set(index);
                break;
            } else return error.InvalidWorkbenchJob;
        }
        if (source) |entry| {
            const found = try accounting.getOrPut(a, entry.record.id);
            if (!found.found_existing) found.value_ptr.* = .{};
            if (!workbench_production.isProduct(delivery.intent.material)) return error.InvalidWorkbenchJob;
            const accepted_next = std.math.add(u64, dispatch_ms, workbench_production.outbound_interval_ms) catch return error.InvalidWorkbenchJob;
            const saved_next = entry.record.production.next_outbound.milliseconds;
            if (saved_next < accepted_next or (saved_next != accepted_next and saved_next - accepted_next < workbench_production.outbound_interval_ms)) return error.InvalidWorkbenchJob;
            found.value_ptr.outbound += 1;
        }
        if (delivery.intent.source.kind == .workbench) try dispatches.append(a, .{ .source = delivery.intent.source.id, .dispatch_ms = dispatch_ms });
    }
    warehouse_haul_jobs.validateDispatches(dispatches.items) catch return error.InvalidWorkbenchJob;
    var benches = workbenches.records.valueIterator();
    while (benches.next()) |entry| {
        const counts = accounting.get(entry.*.record.id) orelse Accounting{};
        const production = &entry.*.record.production;
        if (counts.inbound.count() != production.inbound.len or counts.outbound != production.outbound_count) return error.InvalidWorkbenchJob;
    }
}

/// A decoded record must preserve the complete canonical mask before it can
/// enter resident state. This applies equally to base and WAL-backed reads.
pub fn validateFloor(prepared: *const PreparedWorldGenerator, coords: ChunkCoords, blocks: []const u8, metadata: format.Metadata) !void {
    const floor_id = @backingInt(rules.BlockType.deeprock);
    if (coords[2] != 0) {
        if (std.mem.indexOfScalar(u8, blocks, floor_id) != null) return error.InvalidWorldData;
        return;
    }
    for (0..CHUNK_SIZE) |y| for (0..CHUNK_SIZE) |x| {
        const gx = @as(u32, @intCast(coords[0])) * CHUNK_SIZE + @as(u32, @intCast(x));
        const gy = @as(u32, @intCast(coords[1])) * CHUNK_SIZE + @as(u32, @intCast(y));
        const thickness = prepared.deeprockThickness(gx, gy);
        for (0..CHUNK_SIZE) |z| {
            if ((blocks[(z * CHUNK_SIZE + y) * CHUNK_SIZE + x] == floor_id) != (z < thickness)) return error.InvalidWorldData;
        }
    };
    // Construction and timers on an otherwise valid protected material are
    // corruption too; restoration never repairs or silently regenerates records.
    for (metadata.construction) |index| if (blocks[index] == floor_id) return error.InvalidWorldData;
    for (metadata.timers) |timer| if (blocks[timer.cell] == floor_id) return error.InvalidWorldData;
}
