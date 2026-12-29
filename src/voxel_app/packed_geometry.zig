//! Camera-independent sources for warehouse cargo, workbench buffers, log piles and pallets.
const std = @import("std");
const engine = @import("engine");
const renderer = engine.packed_renderer;
const voxel = engine.voxel_chunk;
const client = @import("warehouse_client.zig");
const layout = @import("warehouse_layout.zig");
const ChunkId = @import("consts.zig").ChunkId;
const stream = @import("warehouse_stream.zig");
const workbench_client = @import("workbench_client.zig");
const workbench = @import("workbench_registration.zig");
const workbench_production = @import("workbench_production.zig");
const food_presentation = @import("food_presentation.zig");
const log_pile = @import("log_pile.zig");

pub const Geometry = struct {
    faces: std.ArrayList(renderer.Face) = .empty,
    models: std.ArrayList(renderer.Instance) = .empty,
    packaging: std.ArrayList(renderer.Instance) = .empty,
    pallets: std.ArrayList(renderer.Instance) = .empty,
    markers: std.ArrayList(renderer.Marker) = .empty,
    containers: std.ArrayList(renderer.Instance) = .empty,
    visited_objects: usize = 0,
    visited_slots: usize = 0,

    pub fn deinit(self: *Geometry, allocator: std.mem.Allocator) void {
        self.faces.deinit(allocator);
        self.models.deinit(allocator);
        self.packaging.deinit(allocator);
        self.pallets.deinit(allocator);
        self.markers.deinit(allocator);
        self.containers.deinit(allocator);
        self.* = .{};
    }

    pub fn bytes(self: Geometry) usize {
        return self.faces.items.len * @sizeOf(renderer.Face) +
            (self.models.items.len + self.packaging.items.len + self.pallets.items.len + self.containers.items.len) * @sizeOf(renderer.Instance) +
            self.markers.items.len * @sizeOf(renderer.Marker);
    }

    pub fn allocatedBytes(self: Geometry) usize {
        return self.faces.capacity * @sizeOf(renderer.Face) +
            (self.models.capacity + self.packaging.capacity + self.pallets.capacity + self.containers.capacity) * @sizeOf(renderer.Instance) +
            self.markers.capacity * @sizeOf(renderer.Marker);
    }

    pub fn source(self: Geometry, chunk: engine.ChunkCoords, revision: u64) renderer.Source {
        return .{ .chunk = chunk, .revision = revision, .faces = self.faces.items, .models = self.models.items, .packaging = self.packaging.items, .pallets = self.pallets.items, .markers = self.markers.items, .containers = self.containers.items };
    }
};

pub const PalletFilter = struct {
    context: ?*const anyopaque = null,
    /// Null means a surface-only chunk: retain its authoritative auxiliary source.
    material_at: ?*const fn (?*const anyopaque, layout.Cell) ?voxel.BlockType = null,
};

fn localIndex(local: [3]u32) u15 {
    return @intCast(local[0] + 32 * local[1] + 1024 * local[2]);
}

fn localCell(index: u16) [3]u32 {
    return .{ index & 31, (index >> 5) & 31, index >> 10 };
}

fn inChunk(cell: layout.Cell, chunk: engine.ChunkCoords) bool {
    return cell[0] / 32 == chunk[0] and cell[1] / 32 == chunk[1] and cell[2] / 32 == chunk[2];
}

fn toLocal(cell: layout.Cell) [3]u32 {
    return .{ cell[0] % 32, cell[1] % 32, cell[2] % 32 };
}

/// Only references of this observed chunk are visited. The fixed-size occupancy
/// contract also culls faces through chunk boundaries and the wrapped-X seam.
pub fn buildChunk(allocator: std.mem.Allocator, cache: *const client.Cache, id: ChunkId, chunk: engine.ChunkCoords, pallet_indices: []const u16, extra_pallets: []const u16, filter: PalletFilter) !Geometry {
    return buildReferences(allocator, cache, cache.chunkReferences(id), chunk, pallet_indices, extra_pallets, filter);
}

pub fn buildReferences(allocator: std.mem.Allocator, cache: *const client.Cache, references: []const stream.Reference, chunk: engine.ChunkCoords, pallet_indices: []const u16, extra_pallets: []const u16, filter: PalletFilter) !Geometry {
    return build(allocator, cache, references, chunk, pallet_indices, extra_pallets, filter, null);
}

pub fn buildSources(allocator: std.mem.Allocator, warehouses: *const client.Cache, workbenches: *const workbench_client.Cache, source: *const Chunk, world_layout: *const engine.WorldLayout, id: ChunkId, extra_pallets: []const u16, filter: PalletFilter, piles: []const log_pile.Record) !Geometry {
    const chunk = world_layout.decodeChunkId(id);
    var result = try build(allocator, warehouses, source.references.items, chunk, source.pallets, extra_pallets, filter, .{
        .cache = workbenches,
        .layout = world_layout,
        .references = source.workbenches.items,
    });
    errdefer result.deinit(allocator);
    for (piles) |pile| {
        result.visited_objects += 1;
        for (0..pile.stock) |slot| {
            result.visited_slots += 1;
            const cell = pile.slotAt(world_layout.size_in_blocks, @intCast(slot)).?;
            if (!inChunk(cell, chunk)) continue;
            for (std.enums.values(voxel.Side)) |side| {
                const adjacent = @as(@Vector(3, i64), @intCast(@as(@Vector(3, u32), cell))) + @as(@Vector(3, i64), side.getOffset());
                if (@import("block_coordinates.zig").fromStorage(world_layout, adjacent)) |neighbor| {
                    if (pile.occupies(world_layout.size_in_blocks, neighbor)) continue;
                }
                try result.faces.append(allocator, .{ .local = toLocal(cell), .material = @backingInt(voxel.BlockType.tree_trunk), .direction = @backingInt(side) });
            }
        }
    }
    return result;
}

const WorkbenchSources = struct {
    cache: *const workbench_client.Cache,
    layout: *const engine.WorldLayout,
    references: []const WorkbenchReference,
};

fn irregular(material: voxel.BlockType) bool {
    return material == .country_road_adaptive or material == .pallet;
}

fn appendIrregular(allocator: std.mem.Allocator, result: *Geometry, local: [3]u32, material: voxel.BlockType) !void {
    const instance: renderer.Instance = .{ .local = local, .material = @backingInt(material) };
    try result.models.append(allocator, instance);
    try result.packaging.append(allocator, instance);
}

fn build(allocator: std.mem.Allocator, cache: *const client.Cache, references: []const stream.Reference, chunk: engine.ChunkCoords, pallet_indices: []const u16, extra_pallets: []const u16, filter: PalletFilter, workbench_sources: ?WorkbenchSources) !Geometry {
    var result: Geometry = .{};
    errdefer result.deinit(allocator);
    var pallets = std.StaticBitSet(32768).empty;
    var cargo = std.StaticBitSet(32768).empty;
    for ([_][]const u16{ pallet_indices, extra_pallets }) |indices| for (indices) |index| {
        if (index >= 32768) return error.InvalidPalletSource;
        const local = localCell(index);
        const cell: layout.Cell = .{ @as(u32, @intCast(chunk[0])) * 32 + local[0], @as(u32, @intCast(chunk[1])) * 32 + local[1], @as(u32, @intCast(chunk[2])) * 32 + local[2] };
        if (filter.material_at) |read| if (read(filter.context, cell)) |material| {
            if (material != .pallet) continue;
        };
        pallets.set(index);
    };
    for (references) |reference| {
        const entry = cache.objects.get(reference.identity) orelse continue;
        if (entry.retired) continue;
        // Registration proves its members independently of terrain residency.
        // An unavailable object may look empty, but its real base stays visible.
        for (entry.derived_layout.columns[0..entry.derived_layout.count]) |column| {
            const cell = reference.geometry.worldCell(cache.world_size, .{ column[0], column[1], 0 }).?;
            if (inChunk(cell, chunk)) pallets.set(localIndex(toLocal(cell)));
        }
        const record = cache.record(reference.identity) orelse continue;
        const order = entry.derived_layout;
        result.visited_objects += 1;
        // A bounded temporary occupancy mask avoids searching the column order
        // for each adjacent face. Its one-cell padding handles exterior faces.
        var occupied: [8][7][7]bool = @splat(@splat(@splat(false)));
        var slots: [layout.max_stock]layout.Offset = undefined;
        const stock = record.packedStock();
        var index: u16 = 0;
        while (index < stock) : (index += 1) {
            const offset = order.slotAt(record.active, index).?;
            slots[index] = offset;
            occupied[@as(usize, @intCast(offset[2])) + 1][@as(usize, @intCast(offset[1] - record.geometry.bounds.ymin)) + 1][@as(usize, @intCast(offset[0] - record.geometry.bounds.xmin)) + 1] = true;
        }
        for (slots[0..stock], 0..) |offset, slot| {
            result.visited_slots += 1;
            const cell = record.geometry.worldCell(cache.world_size, offset).?;
            if (!inChunk(cell, chunk)) continue;
            const local = toLocal(cell);
            if (record.material == .food_crate) {
                const crate = record.food_stock.crateAt(slot).?;
                try result.containers.append(allocator, renderer.foodCrate(local, food_presentation.fillLevel(crate.units)));
                pallets.set(localIndex(local));
                continue;
            }
            cargo.set(localIndex(local));
            if (irregular(record.material)) {
                try appendIrregular(allocator, &result, local, record.material);
                continue;
            }
            for (std.enums.values(voxel.Side)) |side| {
                const direction = side.getOffset();
                const x: usize = @intCast(@as(i32, offset[0] - record.geometry.bounds.xmin) + direction[0] + 1);
                const y: usize = @intCast(@as(i32, offset[1] - record.geometry.bounds.ymin) + direction[1] + 1);
                const z: usize = @intCast(@as(i32, offset[2]) + direction[2] + 1);
                if (occupied[z][y][x]) continue;
                try result.faces.append(allocator, .{ .local = local, .material = @backingInt(record.material), .direction = @backingInt(side) });
            }
        }
        for (order.columns[0..order.count], 0..) |column, rank| {
            if (occupied[1][@as(usize, @intCast(column[1] - record.geometry.bounds.ymin)) + 1][@as(usize, @intCast(column[0] - record.geometry.bounds.xmin)) + 1]) continue;
            const cell = record.geometry.worldCell(cache.world_size, .{ column[0], column[1], 0 }).?;
            if (!inChunk(cell, chunk)) continue;
            const local = toLocal(cell);
            if (!pallets.isSet(localIndex(local))) continue;
            try result.markers.append(allocator, .{ .local = local, .material = @backingInt(record.material), .disabled = @intFromBool(rank >= record.active) });
        }
    }
    if (workbench_sources) |sources| for (sources.references) |reference| {
        const record = sources.cache.record(reference.identity) orelse continue;
        result.visited_objects += 1;
        const bases = [_]workbench.Cell{ record.geometry.input(sources.layout), record.geometry.output(sources.layout) };
        const buffers = [_]workbench_production.Buffer{ record.production.input, record.production.output };
        for (bases, buffers) |base, buffer| {
            if (inChunk(base, chunk)) pallets.set(localIndex(toLocal(base)));
            const items = buffer.items();
            for (items, 0..) |material, index| {
                result.visited_slots += 1;
                const cell = workbench.Cell{ base[0], base[1], base[2] + @as(u32, @intCast(index)) };
                if (!inChunk(cell, chunk)) continue;
                const local = toLocal(cell);
                cargo.set(localIndex(local));
                if (irregular(material)) {
                    try appendIrregular(allocator, &result, local, material);
                    continue;
                }
                for (std.enums.values(voxel.Side)) |side| {
                    const dz = side.getOffset()[2];
                    const neighbor = @as(i32, @intCast(index)) + dz;
                    if (dz != 0 and neighbor >= 0 and neighbor < items.len and !irregular(items[@intCast(neighbor)])) continue;
                    try result.faces.append(allocator, .{ .local = local, .material = @backingInt(material), .direction = @backingInt(side) });
                }
            }
        }
    };
    // An occupied base already contains its packaging pallet. The real terrain
    // pallet remains authoritative and becomes visible again when the slot empties.
    var visible_pallets = pallets.differenceWith(cargo);
    var iterator = visible_pallets.iterator(.{});
    while (iterator.next()) |index| try result.pallets.append(allocator, .{ .local = localCell(@intCast(index)), .material = @backingInt(voxel.BlockType.pallet) });
    return result;
}

pub const Limits = struct { chunks: u32 = 8192, pallet_indices: usize = 16 * 1024 * 1024 };
const WorkbenchReference = struct { identity: workbench.Identity, geometry: workbench.Geometry };
pub const Chunk = struct {
    subscription_id: u64,
    pallet_revision: u64,
    pallets: []const u16,
    revision: u64 = 1,
    dirty: bool = true,
    uploaded: bool = false,
    terrain_retained: bool = false,
    references: std.ArrayList(stream.Reference) = .empty,
    workbenches: std.ArrayList(WorkbenchReference) = .empty,

    pub fn hasSources(self: *const Chunk) bool {
        return self.terrain_retained or self.references.items.len != 0 or self.workbenches.items.len != 0;
    }
};

/// Auxiliary sources survive surface/block promotions; a new subscription token can
/// replace them, while delayed replies and allocation failures cannot roll them back.
pub const Cache = struct {
    chunks: std.AutoHashMapUnmanaged(ChunkId, Chunk) = .empty,
    pallet_count: usize = 0,
    limits: Limits = .{},

    pub fn estimatedOwnedBytes(self: *const Cache) usize {
        var result: usize = @as(usize, self.chunks.capacity()) * (@sizeOf(ChunkId) + @sizeOf(Chunk) + 1);
        var iterator = self.chunks.valueIterator();
        while (iterator.next()) |chunk| result += chunk.pallets.len * @sizeOf(u16) + chunk.references.capacity * @sizeOf(stream.Reference) + chunk.workbenches.capacity * @sizeOf(WorkbenchReference);
        return result;
    }

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        var iterator = self.chunks.valueIterator();
        while (iterator.next()) |chunk| {
            allocator.free(chunk.pallets);
            chunk.references.deinit(allocator);
            chunk.workbenches.deinit(allocator);
        }
        self.chunks.deinit(allocator);
        self.* = .{};
    }

    pub fn installPallets(self: *Cache, allocator: std.mem.Allocator, id: ChunkId, token: u64, revision: u64, indices: []const u16) !bool {
        const old = self.chunks.get(id);
        if (old) |value| if (token < value.subscription_id or (token == value.subscription_id and revision < value.pallet_revision)) return false;
        if (indices.len > 32768) return error.InvalidPalletSource;
        for (indices) |index| if (index >= 32768) return error.InvalidPalletSource;
        const previous = if (old) |value| value.pallets.len else 0;
        if (indices.len > self.limits.pallet_indices -| (self.pallet_count - previous)) return error.PackedSourceCapacity;
        if (old == null and self.chunks.count() >= self.limits.chunks) return error.PackedSourceCapacity;
        if (old) |value| if (std.mem.eql(u16, value.pallets, indices)) {
            const chunk = self.chunks.getPtr(id).?;
            chunk.subscription_id = token;
            chunk.pallet_revision = revision;
            chunk.terrain_retained = token != 0;
            return true;
        };
        const copy = try allocator.dupe(u16, indices);
        errdefer allocator.free(copy);
        try self.chunks.ensureUnusedCapacity(allocator, @intFromBool(old == null));
        self.chunks.putAssumeCapacity(id, .{ .subscription_id = token, .pallet_revision = revision, .pallets = copy, .revision = if (old) |value| value.revision +% 1 else 1, .uploaded = if (old) |value| value.uploaded else false, .terrain_retained = token != 0, .references = if (old) |value| value.references else .empty, .workbenches = if (old) |value| value.workbenches else .empty });
        if (old) |value| allocator.free(value.pallets);
        self.pallet_count = self.pallet_count - previous + indices.len;
        return true;
    }

    pub fn mark(self: *Cache, id: ChunkId) void {
        if (self.chunks.getPtr(id)) |chunk| {
            chunk.revision +%= 1;
            chunk.dirty = true;
        }
    }

    pub fn remove(self: *Cache, allocator: std.mem.Allocator, id: ChunkId) void {
        var old = self.chunks.fetchRemove(id) orelse return;
        self.pallet_count -= old.value.pallets.len;
        allocator.free(old.value.pallets);
        old.value.references.deinit(allocator);
        old.value.workbenches.deinit(allocator);
    }

    pub fn releaseTerrain(self: *Cache, allocator: std.mem.Allocator, id: ChunkId) void {
        const chunk = self.chunks.getPtr(id) orelse return;
        self.pallet_count -= chunk.pallets.len;
        allocator.free(chunk.pallets);
        chunk.pallets = &.{};
        chunk.terrain_retained = false;
        self.mark(id);
    }

    /// Atomically extend the bounded presentation directory to the whole saved
    /// footprint. No terrain residency or origin chunk is needed.
    pub fn retainObject(self: *Cache, allocator: std.mem.Allocator, world_layout: *const engine.WorldLayout, reference: stream.Reference) !void {
        const chunks = try @import("warehouse_claims.zig").chunks(world_layout.size_in_blocks, reference.geometry);
        var ids: [8]ChunkId = undefined;
        for (chunks.coords[0..chunks.count], 0..) |coords, index|
            ids[index] = world_layout.encodeChunkCoords(.{ @intCast(coords[0]), @intCast(coords[1]), @intCast(coords[2]) });
        try self.retainReferences(allocator, ids[0..chunks.count], "references", reference);
    }

    fn retainReferences(self: *Cache, allocator: std.mem.Allocator, ids: []const ChunkId, comptime list: []const u8, reference: anytype) !void {
        var additional: u32 = 0;
        for (ids) |id| additional += @intFromBool(!self.chunks.contains(id));
        if (additional > self.limits.chunks -| self.chunks.count()) return error.PackedSourceCapacity;
        try self.chunks.ensureUnusedCapacity(allocator, additional);
        var inserted: [8]ChunkId = undefined;
        var inserted_count: usize = 0;
        errdefer for (inserted[0..inserted_count]) |id| self.remove(allocator, id);
        for (ids) |id| {
            if (!self.chunks.contains(id)) {
                self.chunks.putAssumeCapacity(id, .{ .subscription_id = 0, .pallet_revision = 0, .pallets = &.{} });
                inserted[inserted_count] = id;
                inserted_count += 1;
            }
            const references = &@field(self.chunks.getPtr(id).?.*, list);
            if (findReference(references.items, reference.identity) == null) try references.ensureUnusedCapacity(allocator, 1);
        }
        for (ids) |id| {
            const references = &@field(self.chunks.getPtr(id).?.*, list);
            if (findReference(references.items, reference.identity) == null) references.appendAssumeCapacity(reference);
            self.mark(id);
        }
    }

    fn findReference(references: anytype, identity: anytype) ?usize {
        for (references, 0..) |reference, index|
            if (std.meta.eql(reference.identity, identity)) return index;
        return null;
    }

    fn releaseReference(self: *Cache, id: ChunkId, comptime list: []const u8, identity: anytype) void {
        const chunk = self.chunks.getPtr(id) orelse return;
        const references = &@field(chunk.*, list);
        const index = findReference(references.items, identity) orelse return;
        _ = references.swapRemove(index);
        self.mark(id);
    }

    pub fn releaseObject(self: *Cache, world_layout: *const engine.WorldLayout, reference: stream.Reference) void {
        const chunks = @import("warehouse_claims.zig").chunks(world_layout.size_in_blocks, reference.geometry) catch return;
        for (chunks.coords[0..chunks.count]) |coords| {
            const id = world_layout.encodeChunkCoords(.{ @intCast(coords[0]), @intCast(coords[1]), @intCast(coords[2]) });
            self.releaseReference(id, "references", reference.identity);
        }
    }

    pub fn syncWorkbenches(self: *Cache, allocator: std.mem.Allocator, world_layout: *const engine.WorldLayout, workbenches: *workbench_client.Cache) void {
        var index: usize = 0;
        while (index < workbenches.visual_changes.items.len) {
            const identity = workbenches.visual_changes.items[index];
            const entry = workbenches.objects.get(identity).?;
            const reference: WorkbenchReference = .{ .identity = identity, .geometry = entry.snapshot.record.geometry };
            var chunks: [4]ChunkId = undefined;
            var count: usize = 0;
            for ([_]workbench.Cell{ reference.geometry.input(world_layout), reference.geometry.output(world_layout) }) |base| {
                for ([_]u32{ base[2], base[2] + workbench_production.buffer_capacity - 1 }) |z| {
                    const id = world_layout.encodeChunkCoords(.{ @intCast(base[0] / voxel.CHUNK_SIZE), @intCast(base[1] / voxel.CHUNK_SIZE), @intCast(z / voxel.CHUNK_SIZE) });
                    if (std.mem.indexOfScalar(ChunkId, chunks[0..count], id) != null) continue;
                    chunks[count] = id;
                    count += 1;
                }
            }
            if (!entry.retired and entry.references != 0) {
                self.retainReferences(allocator, chunks[0..count], "workbenches", reference) catch {
                    index += 1;
                    continue;
                };
            } else for (chunks[0..count]) |id| self.releaseReference(id, "workbenches", identity);
            workbenches.visualApplied(index);
        }
    }
};

fn testWarehouse(allocator: std.mem.Allocator, material: voxel.BlockType, stock: u16, active: u8) !client.Cache {
    var result: client.Cache = .{ .world_size = .{ 128, 128, 128 } };
    errdefer result.deinit(allocator);
    _ = result.acceptSession(1);
    const record: @import("warehouse_state.zig").Record = .{
        .identity = .{ .kind = .warehouse, .world_session = 1, .id = 1, .lifetime = 1 },
        .geometry = try layout.Geometry.fromMinimum(result.world_size, .{ 30, 30, 31 }, .{ 5, 5 }),
        .material = material,
        .stock = stock,
        .active = active,
        .revision = 1,
    };
    _ = try result.installChunk(allocator, 1, 1, 1, &.{.{ .identity = record.identity, .geometry = record.geometry }});
    result.subscribed(record.identity, 1);
    _ = result.apply(.{ .snapshot = .{ .identity = record.identity, .record = record, .subscription_id = 1 } });
    return result;
}

test "packed external faces cull across chunks and keep irregular cargo in two batches" {
    const allocator = std.testing.allocator;
    for ([_]voxel.BlockType{ .dirt, .toolbox, .cement, .plain_concrete, .country_road_adaptive, .pallet }) |material| {
        const cube = material != .country_road_adaptive and material != .pallet;
        var cache = try testWarehouse(allocator, material, 150, 25);
        defer cache.deinit(allocator);
        var faces: usize = 0;
        var models: usize = 0;
        var packaging: usize = 0;
        for (0..2) |z| for (0..2) |y| for (0..2) |x| {
            var built = try buildChunk(allocator, &cache, 1, .{ @intCast(x), @intCast(y), @intCast(z) }, &.{}, &.{}, .{});
            defer built.deinit(allocator);
            for (built.faces.items) |face| try std.testing.expectEqual(@backingInt(material), face.material);
            faces += built.faces.items.len;
            models += built.models.items.len;
            packaging += built.packaging.items.len;
            try std.testing.expectEqual(@as(usize, 0), built.markers.items.len);
        };
        try std.testing.expectEqual(@as(usize, if (cube) 170 else 0), faces);
        try std.testing.expectEqual(@as(usize, if (cube) 0 else 150), models);
        try std.testing.expectEqual(models, packaging);
    }
}

test "packed markers require real empty bases and share the predicted cargo cut" {
    const allocator = std.testing.allocator;
    var cache = try testWarehouse(allocator, .dirt, 0, 24);
    defer cache.deinit(allocator);
    const indices = [_]u16{ 30 + 32 * 30 + 1024 * 31, 31 + 32 * 31 + 1024 * 31 };
    var empty = try buildChunk(allocator, &cache, 1, .{ 0, 0, 0 }, &indices, &.{}, .{});
    defer empty.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), empty.markers.items.len);
    try std.testing.expectEqual(@as(usize, 4), empty.pallets.items.len);
    const identity = cache.chunkReferences(1)[0].identity;
    const order = cache.objects.get(identity).?.derived_layout;
    const first = cache.objects.get(identity).?.geometry.worldCell(cache.world_size, order.slotAt(24, 0).?).?;
    const first_index = localIndex(toLocal(first));
    try cache.predict(allocator, .{ .request_id = 1, .command = .{ .world_session = 1, .client_session = 1, .sequence = 1 }, .identity = identity, .delta = 1, .material = .dirt });
    const coords: engine.ChunkCoords = .{ @intCast(first[0] / 32), @intCast(first[1] / 32), @intCast(first[2] / 32) };
    var occupied = try buildChunk(allocator, &cache, 1, coords, &.{first_index}, &.{}, .{});
    defer occupied.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 6), occupied.faces.items.len);
    for (occupied.markers.items) |marker| try std.testing.expect(!std.meta.eql(marker.local, toLocal(first)));
    for (occupied.pallets.items) |pallet| try std.testing.expect(!std.meta.eql(pallet.local, toLocal(first)));
    cache.invalidate(identity);
    var unknown = try buildChunk(allocator, &cache, 1, coords, &.{first_index}, &.{}, .{});
    defer unknown.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), unknown.faces.items.len);
    try std.testing.expectEqual(@as(usize, 0), unknown.markers.items.len);
    try std.testing.expectEqual(occupied.pallets.items.len + 1, unknown.pallets.items.len);
}

test "packed food crates draw over their pallets and repack with projected decay" {
    const a = std.testing.allocator;
    var cache = try testWarehouse(a, .food_crate, 0, 1);
    defer cache.deinit(a);
    const identity = cache.chunkReferences(1)[0].identity;
    var record = cache.record(identity).?;
    try record.putFood(.{ .units = .init(1000) }, .zero);
    try record.putFood(.{ .units = .init(101) }, .zero);
    try std.testing.expect(cache.acceptResultRecord(record, 0));
    const order = cache.objects.get(identity).?.derived_layout;
    const first = record.geometry.worldCell(cache.world_size, order.slotAt(1, 0).?).?;
    const base_chunk: engine.ChunkCoords = .{ @intCast(first[0] / 32), @intCast(first[1] / 32), 0 };
    const upper_chunk = base_chunk + @as(engine.ChunkCoords, .{ 0, 0, 1 });
    var base = try buildChunk(a, &cache, 1, base_chunk, &.{}, &.{}, .{});
    defer base.deinit(a);
    try std.testing.expectEqualSlices(renderer.Instance, &.{renderer.foodCrate(toLocal(first), 10)}, base.containers.items);
    try std.testing.expectEqual(@as(usize, 0), base.faces.items.len);
    const upper = record.geometry.worldCell(cache.world_size, order.slotAt(1, 1).?).?;
    var packed_upper = try buildChunk(a, &cache, 1, upper_chunk, &.{}, &.{}, .{});
    defer packed_upper.deinit(a);
    try std.testing.expectEqualSlices(renderer.Instance, &.{renderer.foodCrate(toLocal(upper), 2)}, packed_upper.containers.items);
    try std.testing.expectEqualSlices(renderer.Instance, &.{.{ .local = toLocal(upper), .material = @backingInt(voxel.BlockType.pallet) }}, packed_upper.pallets.items);

    try std.testing.expect(!cache.advanceFoodTick(@fromBackingInt(1)));
    var remainder = try buildChunk(a, &cache, 1, upper_chunk, &.{}, &.{}, .{});
    defer remainder.deinit(a);
    try std.testing.expectEqualSlices(renderer.Instance, &.{renderer.foodCrate(toLocal(upper), 1)}, remainder.containers.items);

    try std.testing.expect(cache.advanceFoodTick(@fromBackingInt(2)));
    var empty = try buildChunk(a, &cache, 1, upper_chunk, &.{}, &.{}, .{});
    defer empty.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), empty.bytes());
}

test "packed auxiliary sources retain latest tokens through surface block handoff" {
    const allocator = std.testing.allocator;
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    try std.testing.expect(try cache.installPallets(allocator, 1, 1, 5, &.{1}));
    cache.chunks.getPtr(1).?.dirty = false;
    try std.testing.expect(try cache.installPallets(allocator, 1, 2, 1, &.{1}));
    try std.testing.expect(!cache.chunks.get(1).?.dirty);
    try std.testing.expect(!try cache.installPallets(allocator, 1, 1, 20, &.{2}));
    try std.testing.expect(try cache.installPallets(allocator, 1, 2, 2, &.{}));
    try std.testing.expect(cache.chunks.get(1).?.dirty);
    try std.testing.expectEqual(@as(usize, 0), cache.pallet_count);
}

test "log pile faces use exact packed slots across wrap and height seams" {
    const allocator = std.testing.allocator;
    const world_layout = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const warehouses: client.Cache = .{};
    const workbenches: workbench_client.Cache = .{};
    const source: Chunk = .{ .subscription_id = 1, .pallet_revision = 0, .pallets = &.{} };
    var pile: log_pile.Record = .{ .identity = .{ .root = .{ 0, 16, 31 }, .lifetime = 1 }, .neighbor = .west, .root_height = 5, .stock = 7 };
    const root_upper = world_layout.encodeChunkCoords(.{ 0, 0, 1 });
    const west_upper = world_layout.encodeChunkCoords(.{ 3, 0, 1 });
    var before = try buildSources(allocator, &warehouses, &workbenches, &source, &world_layout, west_upper, &.{}, .{}, &.{pile});
    defer before.deinit(allocator);
    try std.testing.expectEqual(4, before.faces.items.len);
    for (before.faces.items) |face| {
        try std.testing.expectEqual([3]u32{ 31, 16, 0 }, face.local);
        try std.testing.expectEqual(@backingInt(voxel.BlockType.tree_trunk), face.material);
        try std.testing.expect(voxel.Side.getOffset(@fromBackingInt(@intCast(face.direction)))[0] != 1);
        try std.testing.expect(voxel.Side.getOffset(@fromBackingInt(@intCast(face.direction)))[2] != -1);
    }
    try std.testing.expectEqual(0, before.pallets.items.len + before.markers.items.len);
    _ = try pile.take(world_layout.size_in_blocks, pile.identity, .manual);
    var empty = try buildSources(allocator, &warehouses, &workbenches, &source, &world_layout, west_upper, &.{}, .{}, &.{pile});
    defer empty.deinit(allocator);
    try std.testing.expectEqual(0, empty.bytes());
    var exposed = try buildSources(allocator, &warehouses, &workbenches, &source, &world_layout, root_upper, &.{}, .{}, &.{pile});
    defer exposed.deinit(allocator);
    try std.testing.expectEqual(17, exposed.faces.items.len);
}

fn allocationSource(allocator: std.mem.Allocator) !void {
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    _ = try cache.installPallets(allocator, 1, 1, 1, &.{1});
    _ = cache.installPallets(allocator, 1, 2, 2, &.{ 2, 3 }) catch |err| {
        try std.testing.expectEqual(@as(u64, 1), cache.chunks.get(1).?.subscription_id);
        try std.testing.expectEqualSlices(u16, &.{1}, cache.chunks.get(1).?.pallets);
        return err;
    };
}

test "packed source allocation failures retain previous complete presentation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationSource, .{});
}

fn allocationDirectory(allocator: std.mem.Allocator) !void {
    var cache: Cache = .{};
    defer cache.deinit(allocator);
    const world_layout = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const identity: stream.Identity = .{ .kind = .warehouse, .world_session = 1, .id = 1, .lifetime = 1 };
    const reference: stream.Reference = .{ .identity = identity, .geometry = try layout.Geometry.fromMinimum(world_layout.size_in_blocks, .{ 30, 30, 31 }, .{ 5, 5 }) };
    cache.retainObject(allocator, &world_layout, reference) catch |err| {
        try std.testing.expectEqual(@as(u32, 0), cache.chunks.count());
        return err;
    };
    try std.testing.expectEqual(@as(u32, 8), cache.chunks.count());
}

test "packed complete-footprint directory allocation failures publish no partial references" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationDirectory, .{});
}

test "workbench packed sources render four mixed slots and release the original footprint" {
    const allocator = std.testing.allocator;
    const world_layout = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const geometry: workbench.Geometry = .{ .middle = .{ 0, 16, 30 }, .front = .north };
    const identity: workbench.Identity = .{ .id = 7, .world_session = 1 };
    const value: @import("workbench_stream.zig").Snapshot = .{
        .identity = identity,
        .revision = 1,
        .npc_food_available = true,
        .record = .{
            .id = identity.id,
            .geometry = geometry,
            .phase = .stopped,
            .production = .{
                .recipe = .plain_concrete,
                .input = .{ .materials = .{ .crushed_stone, .cement, .crushed_stone, .crushed_stone }, .len = 4 },
            },
        },
    };

    var warehouses: client.Cache = .{ .world_size = world_layout.size_in_blocks };
    defer warehouses.deinit(allocator);
    var workbenches: workbench_client.Cache = .{};
    defer workbenches.deinit(allocator);
    var packed_cache: Cache = .{};
    defer packed_cache.deinit(allocator);
    _ = workbenches.acceptSession(1);
    const input_base = world_layout.encodeChunkCoords(.{ 0, 0, 0 });
    const input_top = world_layout.encodeChunkCoords(.{ 0, 0, 1 });
    const output_base = world_layout.encodeChunkCoords(.{ 3, 0, 0 });
    try std.testing.expect(try workbenches.installChunk(allocator, &world_layout, input_base, 1, 1, &.{value}));
    try std.testing.expect(try workbenches.installChunk(allocator, &world_layout, output_base, 2, 1, &.{value}));
    packed_cache.syncWorkbenches(allocator, &world_layout, &workbenches);

    const geometry_chunks = [_]ChunkId{ input_base, input_top, output_base };
    const expected_faces = [_]usize{ 9, 9, 0 };
    const expected_pallets = [_]usize{ 0, 0, 1 };
    for (geometry_chunks, expected_faces, expected_pallets) |id, face_count, pallet_count| {
        var source = try buildSources(allocator, &warehouses, &workbenches, packed_cache.chunks.getPtr(id).?, &world_layout, id, &.{}, .{}, &.{});
        defer source.deinit(allocator);
        try std.testing.expectEqual(face_count, source.faces.items.len);
        try std.testing.expectEqual(pallet_count, source.pallets.items.len);
        var cement_faces: usize = 0;
        for (source.faces.items) |face| {
            if (face.material == @backingInt(voxel.BlockType.cement)) cement_faces += 1;
        }
        try std.testing.expectEqual(@as(usize, if (id == input_base) 4 else 0), cement_faces);
    }

    workbenches.removeChunk(allocator, input_base);
    packed_cache.syncWorkbenches(allocator, &world_layout, &workbenches);
    try std.testing.expect(packed_cache.chunks.get(input_top).?.hasSources());
    try std.testing.expect(try workbenches.installChunk(allocator, &world_layout, input_base, 3, 1, &.{value}));

    // An authoritative removal takes effect across the whole footprint.
    try std.testing.expect(try workbenches.installChunk(allocator, &world_layout, output_base, 2, 2, &.{}));
    packed_cache.syncWorkbenches(allocator, &world_layout, &workbenches);
    for (geometry_chunks) |id| try std.testing.expect(!packed_cache.chunks.get(id).?.hasSources());
    try std.testing.expect(workbenches.record(identity) == null);
    try std.testing.expect(!try workbenches.installChunk(allocator, &world_layout, output_base, 2, 1, &.{value}));
}
