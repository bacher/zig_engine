//! Simulation-owned occupied cells and permanent claims, indexed by source chunk.
const std = @import("std");
const engine = @import("engine");
const geometry = @import("extraction_zone.zig");
const transformations = @import("block_transformations.zig");
const boundary_mask = @import("boundary_mask.zig");
const quarry_outcome = @import("quarry_outcome.zig");
const chunk_size = engine.chunk_utils.CHUNK_SIZE;

pub const Cell = geometry.Cell;
pub const Bounds = geometry.Bounds;
pub const Id = u64;
pub const BlockIndex = transformations.BlockIndex;

pub const Record = struct {
    id: Id,
    bounds: Bounds,
    enabled: bool = true,
    /// Monotonic metadata version, independent of occupied-cell revisions.
    mode_revision: u64 = 1,
};

pub const ModeVersion = struct { id: Id, revision: u64 };

pub const OwnedCell = struct {
    material: engine.voxel_chunk.BlockType,
    constructed: bool = false,
    slope: ?@import("road_data.zig").Slope = null,
    grass_due: ?transformations.Tick = null,

    pub fn valid(self: OwnedCell, world_size: Cell) bool {
        if (quarry_outcome.forSource(self.material) == null) return false;
        if (self.grass_due != null and self.material != .dirt) return false;
        if (self.slope) |slope| {
            if (self.material != .custom or slope.length == 0 or slope.section >= slope.length) return false;
            for (slope.high_endpoint, world_size) |coordinate, limit| if (coordinate >= limit) return false;
        }
        return true;
    }
};

pub const SourceCell = struct { cell: Cell, value: OwnedCell };

pub const MaterialCounts = struct {
    occupied: usize = 0,
    earth: usize = 0,
    adaptive_road: usize = 0,

    fn add(self: *MaterialCounts, value: OwnedCell) void {
        self.occupied += 1;
        self.earth += @intFromBool(value.material.isEarth());
        self.adaptive_road += @intFromBool(value.material == .custom);
    }

    fn remove(self: *MaterialCounts, value: OwnedCell) void {
        self.occupied -= 1;
        self.earth -= @intFromBool(value.material.isEarth());
        self.adaptive_road -= @intFromBool(value.material == .custom);
    }
};

pub const Chunk = struct {
    pub const history_capacity = 64;
    pub const Change = union(enum) { cell: BlockIndex, modes };

    claims: std.ArrayList(Id) = .empty,
    cells: std.AutoHashMapUnmanaged(BlockIndex, OwnedCell) = .empty,
    constructed: std.ArrayList(BlockIndex) = .empty,
    roads: std.ArrayList(BlockIndex) = .empty,
    pallet_indices: std.ArrayList(BlockIndex) = .empty,
    boundaries: boundary_mask.BoundaryMasks = @splat(.{}),
    timed: transformations.Queue = .{},
    revision: u64 = 0,
    mode_revision: u64 = 0,
    history_base: u64 = 0,
    history: [history_capacity]Change = undefined,
    /// Persistence tracks complete occupied images independently of the bounded
    /// client delta history. Claim-only changes do not dirty an occupied image.
    persistence_revision: u64 = 0,
    persistence_dirty: bool = false,

    pub const Changes = struct {
        chunk: *const Chunk,
        current: u64,

        pub fn next(self: *Changes) ?Change {
            if (self.current == self.chunk.revision) return null;
            const index = self.chunk.history[self.current % history_capacity];
            self.current += 1;
            return index;
        }
    };

    /// A registration changes claim metadata, so it always requires a new
    /// baseline. This history covers cell-only changes after that boundary.
    pub fn changesSince(self: *const Chunk, base_revision: u64) ?Changes {
        if (base_revision < self.history_base or base_revision >= self.revision) return null;
        return .{ .chunk = self, .current = base_revision };
    }

    fn newBaseline(self: *Chunk) void {
        self.revision +%= 1;
        if (self.revision == 0) self.revision = 1;
        self.history_base = self.revision;
        self.mode_revision +%= 1;
        if (self.mode_revision == 0) self.mode_revision = 1;
    }

    fn recordCellChange(self: *Chunk, index: BlockIndex) void {
        self.recordChange(.{ .cell = index });
    }

    fn recordChange(self: *Chunk, change: Change) void {
        if (self.revision == std.math.maxInt(u64)) {
            self.newBaseline();
            return;
        }
        self.history[self.revision % history_capacity] = change;
        self.revision += 1;
        self.history_base = @max(self.history_base, self.revision -| history_capacity);
        if (change == .modes) {
            self.mode_revision +%= 1;
            if (self.mode_revision == 0) self.mode_revision = 1;
        }
    }

    fn deinit(self: *Chunk, allocator: std.mem.Allocator) void {
        self.claims.deinit(allocator);
        self.cells.deinit(allocator);
        self.constructed.deinit(allocator);
        self.roads.deinit(allocator);
        self.pallet_indices.deinit(allocator);
        self.timed.deinit(allocator);
    }

    fn addAssumeCapacity(self: *Chunk, index: BlockIndex, value: OwnedCell) void {
        self.cells.putAssumeCapacityNoClobber(index, value);
        if (value.constructed) self.constructed.appendAssumeCapacity(index);
        if (value.material == .custom) self.roads.appendAssumeCapacity(index);
        if (value.material == .pallet) self.pallet_indices.appendAssumeCapacity(index);
        if (value.material.occludesFaces()) boundary_mask.update(&self.boundaries, transformations.coordinates(index), true);
        if (value.grass_due) |due| self.timed.events.appendAssumeCapacity(.{ .block = index, .kind = .grow_grass, .due_tick = due });
    }

    fn sortGrass(self: *Chunk) void {
        std.mem.sort(transformations.Event, self.timed.events.items, {}, struct {
            fn less(_: void, a: transformations.Event, b: transformations.Event) bool {
                return a.due_tick < b.due_tick or (a.due_tick == b.due_tick and a.block < b.block);
            }
        }.less);
    }
};

pub fn cellChunk(cell: Cell) Cell {
    return .{ cell[0] / chunk_size, cell[1] / chunk_size, cell[2] / chunk_size };
}

pub fn cellIndex(cell: Cell) BlockIndex {
    return transformations.index(.{ @truncate(cell[0]), @truncate(cell[1]), @truncate(cell[2]) });
}

pub fn worldCell(coords: Cell, index: BlockIndex) Cell {
    const local = transformations.coordinates(index);
    return .{ coords[0] * chunk_size + local[0], coords[1] * chunk_size + local[1], coords[2] * chunk_size + local[2] };
}

pub const State = struct {
    pub const ChunkVersion = struct { coords: Cell, revision: u64 };
    /// Derived from occupied cells, never serialized or published as a certificate.
    /// A layer is advanced at physical removal, independently of future task phases.
    const Frontier = struct {
        counts: []usize,
        highest: ?u32 = null,

        fn add(self: *Frontier, layer: u32) void {
            self.counts[layer] += 1;
            self.highest = if (self.highest) |highest| @max(highest, layer) else layer;
        }

        fn remove(self: *Frontier, layer: u32) void {
            std.debug.assert(self.counts[layer] != 0);
            self.counts[layer] -= 1;
            if (self.highest != layer or self.counts[layer] != 0) return;
            var next = layer;
            while (next != 0) {
                next -= 1;
                if (self.counts[next] != 0) {
                    self.highest = next;
                    return;
                }
            }
            self.highest = null;
        }
    };

    world_size: Cell = .{ 0, 0, 0 },
    records: std.ArrayList(Record) = .empty,
    frontiers: std.ArrayList(Frontier) = .empty,
    by_chunk: std.AutoHashMapUnmanaged(Cell, Chunk) = .empty,
    grass_chunks: std.AutoHashMapUnmanaged(Cell, void) = .empty,
    material_counts: MaterialCounts = .{},
    revision: u64 = 0,
    durable_record_count: usize = 0,
    /// At most one entry per claimed chunk, with all capacity reserved during
    /// registration so cell/timer/road commits remain allocation-free.
    dirty_chunks: std.ArrayList(Cell) = .empty,
    /// Sorted IDs, with capacity reserved by registration. Mode changes never
    /// dirty occupied images and never allocate on the authority executor.
    dirty_modes: std.ArrayList(Id) = .empty,

    pub fn init(world_size: Cell) State {
        return .{ .world_size = world_size };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var values = self.by_chunk.valueIterator();
        while (values.next()) |value| value.deinit(allocator);
        self.by_chunk.deinit(allocator);
        for (self.frontiers.items) |frontier| allocator.free(frontier.counts);
        self.frontiers.deinit(allocator);
        self.records.deinit(allocator);
        self.grass_chunks.deinit(allocator);
        self.dirty_chunks.deinit(allocator);
        self.dirty_modes.deinit(allocator);
        self.* = .{};
    }

    fn touch(self: *State) void {
        self.revision +%= 1;
        if (self.revision == 0) self.revision = 1;
    }

    pub fn get(self: *const State, id: Id) ?Record {
        if (id == 0 or id > self.records.items.len) return null;
        return self.records.items[@intCast(id - 1)];
    }

    pub fn setEnabled(self: *State, id: Id, enabled: bool) error{ MissingQuarry, RevisionExhausted }!bool {
        if (id == 0 or id > self.records.items.len) return error.MissingQuarry;
        const record = &self.records.items[@intCast(id - 1)];
        if (record.enabled == enabled) return false;
        const revision = std.math.add(u64, record.mode_revision, 1) catch return error.RevisionExhausted;
        var index: usize = 0;
        while (index < self.dirty_modes.items.len and self.dirty_modes.items[index] < id) : (index += 1) {}
        if (index == self.dirty_modes.items.len or self.dirty_modes.items[index] != id) self.dirty_modes.insertAssumeCapacity(index, id);
        record.enabled = enabled;
        record.mode_revision = revision;
        var chunks = record.bounds.chunks(self.world_size);
        while (chunks.next()) |coords| self.by_chunk.getPtr(coords).?.recordChange(.modes);
        self.touch();
        return true;
    }

    pub fn chunk(self: *const State, coords: Cell) ?*const Chunk {
        return self.by_chunk.getPtr(coords);
    }

    pub fn revisionAt(self: *const State, coords: Cell) u64 {
        const entry = self.chunk(coords) orelse return 0;
        return entry.revision;
    }

    pub fn modeRevisionAt(self: *const State, coords: Cell) u64 {
        return if (self.chunk(coords)) |entry| entry.mode_revision else 0;
    }

    pub fn constructedInChunk(self: *const State, coords: Cell) []const BlockIndex {
        const entry = self.chunk(coords) orelse return &.{};
        return entry.constructed.items;
    }

    pub fn recordAt(self: *const State, cell: Cell) ?Record {
        const entry = self.chunk(cellChunk(cell)) orelse return null;
        for (entry.claims.items) |id| {
            const record = self.get(id).?;
            if (record.bounds.contains(self.world_size[0], cell)) return record;
        }
        return null;
    }

    pub fn cellAt(self: *const State, cell: Cell) ?OwnedCell {
        const entry = self.chunk(cellChunk(cell)) orelse return null;
        return entry.cells.get(cellIndex(cell));
    }

    /// Constant-time query over the complete authoritative zone, including
    /// distant chunks. Empty zones have no layer but retain their permanent claim.
    pub fn highestOccupiedLayer(self: *const State, id: Id) ?u32 {
        const record = self.get(id) orelse return null;
        return if (self.frontiers.items[@intCast(id - 1)].highest) |layer| record.bounds.min[2] + layer else null;
    }

    /// The caller must own a fully admitted/restored current-format State. This
    /// checks current physical ownership as well as the frontier; claims alone
    /// (including exhausted boxes) never authorize simplified removal.
    pub fn isTopLayerSource(self: *const State, cell: Cell) bool {
        if (self.cellAt(cell) == null) return false;
        const record = self.recordAt(cell) orelse return false;
        return self.highestOccupiedLayer(record.id) == cell[2];
    }

    /// Only the prepared road plan mutates through this pointer. Its caller must
    /// record each slope change with markCellChanged in the same worker turn.
    pub fn cellPtr(self: *State, cell: Cell) ?*OwnedCell {
        const entry = self.by_chunk.getPtr(cellChunk(cell)) orelse return null;
        return entry.cells.getPtr(cellIndex(cell));
    }

    pub fn markCellChanged(self: *State, cell: Cell) void {
        const entry = self.by_chunk.getPtr(cellChunk(cell)).?;
        const index = cellIndex(cell);
        std.debug.assert(entry.cells.contains(index));
        self.recordCellChange(entry, index, cellChunk(cell));
    }

    pub fn setSoilMaterial(self: *State, cell: Cell, material: engine.voxel_chunk.BlockType) void {
        const entry = self.by_chunk.getPtr(cellChunk(cell)).?;
        const index = cellIndex(cell);
        const value = entry.cells.getPtr(index).?;
        std.debug.assert(value.material.isEarth() and material.isEarth());
        std.debug.assert(material != .grass or value.grass_due == null);
        if (value.material == material) return;
        value.material = material;
        self.recordCellChange(entry, index, cellChunk(cell));
    }

    fn recordCellChange(self: *State, entry: *Chunk, index: BlockIndex, coords: Cell) void {
        entry.recordCellChange(index);
        self.dirtyChunk(entry, coords);
        self.touch();
    }

    fn dirtyChunk(self: *State, entry: *Chunk, coords: Cell) void {
        entry.persistence_revision +%= 1;
        if (entry.persistence_revision == 0) entry.persistence_revision = 1;
        if (entry.persistence_dirty) return;
        entry.persistence_dirty = true;
        self.dirty_chunks.appendAssumeCapacity(coords);
    }

    /// Only a successfully committed cut retires dirty images. An edit after
    /// capture keeps its entry even when the older image finishes writing.
    pub fn acknowledgeCapture(self: *State, record_count: usize, versions: []const ChunkVersion, modes: []const ModeVersion) void {
        std.debug.assert(record_count >= self.durable_record_count and record_count <= self.records.items.len);
        self.durable_record_count = record_count;
        for (versions) |version| {
            const entry = self.by_chunk.getPtr(version.coords).?;
            if (entry.persistence_revision == version.revision) entry.persistence_dirty = false;
        }
        var retained: usize = 0;
        for (self.dirty_chunks.items) |coords| {
            if (!self.by_chunk.getPtr(coords).?.persistence_dirty) continue;
            self.dirty_chunks.items[retained] = coords;
            retained += 1;
        }
        self.dirty_chunks.items.len = retained;
        var mode_index: usize = 0;
        retained = 0;
        for (self.dirty_modes.items) |id| {
            while (mode_index < modes.len and modes[mode_index].id < id) : (mode_index += 1) {}
            if (mode_index < modes.len and modes[mode_index].id == id and
                modes[mode_index].revision == self.get(id).?.mode_revision) continue;
            self.dirty_modes.items[retained] = id;
            retained += 1;
        }
        self.dirty_modes.items.len = retained;
    }

    pub fn removeCell(self: *State, cell: Cell) bool {
        const coords = cellChunk(cell);
        const entry = self.by_chunk.getPtr(coords) orelse return false;
        const index = cellIndex(cell);
        const removed = entry.cells.fetchRemove(index) orelse return false;
        const record = self.recordAt(cell).?;
        self.frontiers.items[@intCast(record.id - 1)].remove(cell[2] - record.bounds.min[2]);
        if (removed.value.constructed) {
            _ = entry.constructed.swapRemove(std.mem.indexOfScalar(BlockIndex, entry.constructed.items, index).?);
        }
        if (removed.value.material == .custom) {
            _ = entry.roads.swapRemove(std.mem.indexOfScalar(BlockIndex, entry.roads.items, index).?);
        }
        if (removed.value.material == .pallet) {
            _ = entry.pallet_indices.swapRemove(std.mem.indexOfScalar(BlockIndex, entry.pallet_indices.items, index).?);
        }
        if (removed.value.material.occludesFaces()) boundary_mask.update(&entry.boundaries, transformations.coordinates(index), false);
        if (removed.value.grass_due != null) {
            entry.timed.cancel(index);
            if (entry.timed.events.items.len == 0) _ = self.grass_chunks.remove(coords);
        }
        self.material_counts.remove(removed.value);
        self.recordCellChange(entry, index, cellChunk(cell));
        return true;
    }

    pub fn reserveGrass(self: *State, allocator: std.mem.Allocator, cell: Cell) !void {
        const coords = cellChunk(cell);
        const entry = self.by_chunk.getPtr(coords).?;
        if (entry.cells.get(cellIndex(cell)).?.grass_due != null) return;
        if (entry.timed.events.items.len == 0) try self.grass_chunks.ensureUnusedCapacity(allocator, 1);
        try entry.timed.reserve(allocator, 1);
    }

    pub fn setGrassAssumeCapacity(self: *State, cell: Cell, due: ?transformations.Tick) void {
        const coords = cellChunk(cell);
        const entry = self.by_chunk.getPtr(coords).?;
        const index = cellIndex(cell);
        const value = entry.cells.getPtr(index).?;
        if (value.grass_due == due) return;
        if (due) |tick| {
            std.debug.assert(value.material == .dirt);
            if (entry.timed.events.items.len == 0) self.grass_chunks.putAssumeCapacityNoClobber(coords, {});
            entry.timed.scheduleAssumeCapacity(.{ .block = index, .kind = .grow_grass, .due_tick = tick });
        } else {
            entry.timed.cancel(index);
            if (entry.timed.events.items.len == 0) _ = self.grass_chunks.remove(coords);
        }
        value.grass_due = due;
        self.recordCellChange(entry, index, cellChunk(cell));
    }

    pub fn setGrass(self: *State, allocator: std.mem.Allocator, cell: Cell, due: ?transformations.Tick) !void {
        if (due != null) try self.reserveGrass(allocator, cell);
        self.setGrassAssumeCapacity(cell, due);
    }

    pub fn canRegister(self: *const State, bounds: Bounds, budgets: geometry.Budgets) geometry.BoundsError!bool {
        try bounds.validate(self.world_size, budgets);
        return !self.intersects(bounds);
    }

    /// External bounds must be canonical, but may have different admission ceilings.
    pub fn intersects(self: *const State, bounds: Bounds) bool {
        if (self.records.items.len == 0) return false;
        var chunks = bounds.chunks(self.world_size);
        while (chunks.next()) |coords| {
            const entry = self.chunk(coords) orelse continue;
            for (entry.claims.items) |id| {
                if (bounds.intersects(self.world_size[0], self.get(id).?.bounds)) return true;
            }
        }
        return false;
    }

    /// All allocations and cell checks finish before the first claim or cell is
    /// published. The service can commit its prepared terrain holes afterwards.
    pub fn register(self: *State, allocator: std.mem.Allocator, bounds: Bounds, budgets: geometry.Budgets, source: []const SourceCell) !Record {
        if (!try self.canRegister(bounds, budgets)) return error.ConflictingClaim;
        if (source.len > try bounds.volume()) return error.InvalidCell;
        const SourceChunk = struct {
            seen: std.StaticBitSet(1 << @bitSizeOf(BlockIndex)) = .initEmpty(),
            occupied: u32 = 0,
            constructed: usize = 0,
            roads: usize = 0,
            pallets: usize = 0,
            timers: usize = 0,
        };
        var source_chunks: std.AutoHashMapUnmanaged(Cell, SourceChunk) = .empty;
        defer source_chunks.deinit(allocator);
        for (source) |item| {
            if (!bounds.contains(self.world_size[0], item.cell) or !item.value.valid(self.world_size)) return error.InvalidCell;
            const entry = try source_chunks.getOrPut(allocator, cellChunk(item.cell));
            if (!entry.found_existing) entry.value_ptr.* = .{};
            const index = cellIndex(item.cell);
            if (entry.value_ptr.seen.isSet(index)) return error.InvalidCell;
            entry.value_ptr.seen.set(index);
            entry.value_ptr.occupied += 1;
            entry.value_ptr.constructed += @intFromBool(item.value.constructed);
            entry.value_ptr.roads += @intFromBool(item.value.material == .custom);
            entry.value_ptr.pallets += @intFromBool(item.value.material == .pallet);
            entry.value_ptr.timers += @intFromBool(item.value.grass_due != null);
        }

        const id = try std.math.add(u64, self.records.items.len, 1);
        try self.records.ensureUnusedCapacity(allocator, 1);
        try self.dirty_modes.ensureTotalCapacity(allocator, @intCast(id));
        try self.frontiers.ensureUnusedCapacity(allocator, 1);
        var frontier: Frontier = .{ .counts = try allocator.alloc(usize, bounds.size[2]) };
        errdefer allocator.free(frontier.counts);
        @memset(frontier.counts, 0);
        for (source) |item| frontier.add(item.cell[2] - bounds.min[2]);
        var chunks = bounds.chunks(self.world_size);
        var new_count: u32 = 0;
        while (chunks.next()) |coords| {
            if (!self.by_chunk.contains(coords)) new_count = try std.math.add(u32, new_count, 1);
        }
        try self.by_chunk.ensureUnusedCapacity(allocator, new_count);
        try self.dirty_chunks.ensureTotalCapacity(allocator, try std.math.add(usize, self.by_chunk.count(), new_count));
        var timed_chunks: u32 = 0;
        var counts = source_chunks.iterator();
        while (counts.next()) |entry| {
            if (entry.value_ptr.timers != 0 and !self.grass_chunks.contains(entry.key_ptr.*)) timed_chunks += 1;
        }
        try self.grass_chunks.ensureUnusedCapacity(allocator, timed_chunks);
        errdefer {
            chunks = bounds.chunks(self.world_size);
            while (chunks.next()) |coords| {
                const entry = self.by_chunk.getPtr(coords) orelse continue;
                if (entry.claims.items.len == 0) {
                    entry.deinit(allocator);
                    _ = self.by_chunk.remove(coords);
                }
            }
        }
        chunks = bounds.chunks(self.world_size);
        while (chunks.next()) |coords| {
            const entry = self.by_chunk.getOrPutAssumeCapacity(coords);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            try entry.value_ptr.claims.ensureUnusedCapacity(allocator, 1);
            if (source_chunks.getPtr(coords)) |prepared| {
                try entry.value_ptr.cells.ensureUnusedCapacity(allocator, prepared.occupied);
                try entry.value_ptr.constructed.ensureUnusedCapacity(allocator, prepared.constructed);
                try entry.value_ptr.roads.ensureUnusedCapacity(allocator, prepared.roads);
                try entry.value_ptr.pallet_indices.ensureUnusedCapacity(allocator, prepared.pallets);
                try entry.value_ptr.timed.reserve(allocator, prepared.timers);
            }
        }

        const record: Record = .{ .id = id, .bounds = bounds };
        self.records.appendAssumeCapacity(record);
        self.frontiers.appendAssumeCapacity(frontier);
        chunks = bounds.chunks(self.world_size);
        while (chunks.next()) |coords| {
            const entry = self.by_chunk.getPtr(coords).?;
            entry.claims.appendAssumeCapacity(id);
            entry.newBaseline();
        }
        for (source) |item| {
            self.by_chunk.getPtr(cellChunk(item.cell)).?.addAssumeCapacity(cellIndex(item.cell), item.value);
            self.material_counts.add(item.value);
        }
        counts = source_chunks.iterator();
        while (counts.next()) |entry| {
            self.dirtyChunk(self.by_chunk.getPtr(entry.key_ptr.*).?, entry.key_ptr.*);
            if (entry.value_ptr.timers == 0) continue;
            self.grass_chunks.putAssumeCapacity(entry.key_ptr.*, {});
            self.by_chunk.getPtr(entry.key_ptr.*).?.sortGrass();
        }
        self.touch();
        return record;
    }

    /// Recovery populates the sparse occupied state once all claims are rebuilt.
    /// Call finishRestore before publishing it to timer readers.
    pub fn restoreCell(self: *State, allocator: std.mem.Allocator, cell: Cell, value: OwnedCell) !void {
        const record = self.recordAt(cell) orelse return error.InvalidCell;
        if (!value.valid(self.world_size)) return error.InvalidCell;
        const coords = cellChunk(cell);
        const entry = self.by_chunk.getPtr(coords).?;
        const index = cellIndex(cell);
        if (entry.cells.contains(index)) return error.InvalidCell;
        try entry.cells.ensureUnusedCapacity(allocator, 1);
        if (value.constructed) try entry.constructed.ensureUnusedCapacity(allocator, 1);
        if (value.material == .custom) try entry.roads.ensureUnusedCapacity(allocator, 1);
        if (value.material == .pallet) try entry.pallet_indices.ensureUnusedCapacity(allocator, 1);
        if (value.grass_due != null) {
            try entry.timed.reserve(allocator, 1);
            if (entry.timed.events.items.len == 0) try self.grass_chunks.put(allocator, coords, {});
        }
        entry.addAssumeCapacity(index, value);
        self.frontiers.items[@intCast(record.id - 1)].add(cell[2] - record.bounds.min[2]);
        self.material_counts.add(value);
    }

    pub fn finishRestore(self: *State, revision: u64) void {
        var keys = self.grass_chunks.keyIterator();
        while (keys.next()) |key| self.by_chunk.getPtr(key.*).?.sortGrass();
        self.revision = revision;
        self.durable_record_count = self.records.items.len;
        for (self.dirty_chunks.items) |coords| self.by_chunk.getPtr(coords).?.persistence_dirty = false;
        self.dirty_chunks.clearRetainingCapacity();
        self.dirty_modes.clearRetainingCapacity();
    }
};

fn claimWithCells(a: std.mem.Allocator) !void {
    var state = State.init(.{ 128, 128, 128 });
    defer state.deinit(a);
    const bounds: Bounds = .{ .min = .{ 127, 31, 8 }, .size = .{ 2, 2, 1 } };
    const stone: Cell = .{ 127, 31, 8 };
    const plank: Cell = .{ 0, 31, 8 };
    const air: Cell = .{ 0, 32, 8 };
    const original = try state.register(a, bounds, .{}, &.{
        .{ .cell = stone, .value = .{ .material = .stone } },
        .{ .cell = plank, .value = .{ .material = .planks, .constructed = true } },
    });
    try std.testing.expectEqual(original.id, state.recordAt(air).?.id);
    try std.testing.expectEqual(null, state.cellAt(air));
    try std.testing.expect(!state.cellAt(stone).?.constructed);
    try std.testing.expectEqualSlices(BlockIndex, &.{cellIndex(plank)}, state.constructedInChunk(cellChunk(plank)));
    try std.testing.expect(state.removeCell(plank));
    try std.testing.expectEqual(original.id, state.recordAt(plank).?.id);
    try std.testing.expectEqual(null, state.cellAt(plank));
    try std.testing.expectEqual(0, state.constructedInChunk(cellChunk(plank)).len);
    try std.testing.expectError(error.ConflictingClaim, state.register(a, bounds, .{}, &.{}));
}

test "sparse extraction ownership preserves provenance and protected air across the seam" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, claimWithCells, .{});
}

test "extraction frontier tracks sparse layers physical removals and restoration without query allocations" {
    const a = std.testing.allocator;
    var state = State.init(.{ 128, 128, 128 });
    defer state.deinit(a);
    const bounds: Bounds = .{ .min = .{ 127, 10, 8 }, .size = .{ 2, 1, 112 } };
    const low: Cell = .{ 127, 10, 9 };
    const middle: Cell = .{ 0, 10, 37 };
    const top: Cell = .{ 127, 10, 102 };
    const peer: Cell = .{ 0, 10, 102 };
    const record = try state.register(a, bounds, .{}, &.{
        .{ .cell = low, .value = .{ .material = .stone } },
        .{ .cell = middle, .value = .{ .material = .coal } },
        .{ .cell = top, .value = .{ .material = .planks, .constructed = true } },
        .{ .cell = peer, .value = .{ .material = .limestone } },
    });
    const empty = try state.register(a, .{ .min = .{ 1, 10, 8 }, .size = .{ 1, 1, 112 } }, .{}, &.{});
    try std.testing.expectEqual(@as(?u32, 102), state.highestOccupiedLayer(record.id));
    try std.testing.expectEqual(null, state.highestOccupiedLayer(empty.id));
    try std.testing.expect(state.isTopLayerSource(top) and state.isTopLayerSource(peer));
    try std.testing.expect(!state.isTopLayerSource(low) and !state.isTopLayerSource(.{ 127, 10, 119 }));
    try std.testing.expect(state.removeCell(low));
    try std.testing.expectEqual(@as(?u32, 102), state.highestOccupiedLayer(record.id));
    try std.testing.expect(state.removeCell(top));
    try std.testing.expect(!state.removeCell(top));
    try std.testing.expect(state.isTopLayerSource(peer));
    try std.testing.expect(state.removeCell(peer));
    try std.testing.expectEqual(@as(?u32, 37), state.highestOccupiedLayer(record.id));
    try std.testing.expect(state.isTopLayerSource(middle));
    try std.testing.expect(state.removeCell(middle));
    try std.testing.expectEqual(null, state.highestOccupiedLayer(record.id));
    try std.testing.expectEqual(record.id, state.recordAt(top).?.id);
    // Recovery arrives in chunk/index order, which need not be layer order.
    try state.restoreCell(a, top, .{ .material = .limestone });
    try state.restoreCell(a, low, .{ .material = .stone });
    try std.testing.expectError(error.InvalidCell, state.restoreCell(a, top, .{ .material = .limestone }));
    state.finishRestore(100);
    try std.testing.expectEqual(@as(?u32, 102), state.highestOccupiedLayer(record.id));
    try std.testing.expect(state.removeCell(top));
    try std.testing.expectEqual(@as(?u32, 9), state.highestOccupiedLayer(record.id));
    try std.testing.expect(state.removeCell(low));
    try std.testing.expectEqual(null, state.highestOccupiedLayer(record.id));
}

test "quarry mode changes allocate no cells preserve the frontier and retain newer toggles after capture" {
    const a = std.testing.allocator;
    var state = State.init(.{ 128, 128, 128 });
    defer state.deinit(a);
    const cell: Cell = .{ 127, 10, 20 };
    const record = try state.register(a, .{ .min = cell, .size = .{ 2, 1, 1 } }, .{}, &.{.{ .cell = cell, .value = .{ .material = .stone } }});
    try std.testing.expect(record.enabled);
    state.finishRestore(state.revision);
    const pointer = state.cellPtr(cell).?;
    const base = state.revisionAt(cellChunk(cell));
    try std.testing.expect(try state.setEnabled(record.id, false));
    const captured = state.get(record.id).?;
    try std.testing.expect(!try state.setEnabled(record.id, false));
    try std.testing.expectEqual(@as(u64, 2), captured.mode_revision);
    try std.testing.expectEqual(@as(?u32, 20), state.highestOccupiedLayer(record.id));
    try std.testing.expect(state.isTopLayerSource(cell));
    try std.testing.expectEqual(@as(usize, 0), state.dirty_chunks.items.len);
    try std.testing.expectEqualSlices(Id, &.{record.id}, state.dirty_modes.items);
    var changes = state.chunk(cellChunk(cell)).?.changesSince(base).?;
    try std.testing.expectEqual(Chunk.Change.modes, changes.next().?);
    try std.testing.expectEqual(null, changes.next());
    try std.testing.expect(try state.setEnabled(record.id, true));
    state.acknowledgeCapture(1, &.{}, &.{.{ .id = record.id, .revision = captured.mode_revision }});
    try std.testing.expectEqualSlices(Id, &.{record.id}, state.dirty_modes.items);
    state.acknowledgeCapture(1, &.{}, &.{.{ .id = record.id, .revision = state.get(record.id).?.mode_revision }});
    try std.testing.expectEqual(@as(usize, 0), state.dirty_modes.items.len);
    try std.testing.expect(pointer == state.cellPtr(cell).?);
    try std.testing.expect(state.removeCell(cell));
    try std.testing.expect(try state.setEnabled(record.id, false));
    try std.testing.expect(try state.setEnabled(record.id, true));
    try std.testing.expectEqual(record.id, state.recordAt(cell).?.id);
    try std.testing.expectEqual(null, state.highestOccupiedLayer(record.id));
    try std.testing.expectError(error.MissingQuarry, state.setEnabled(0, false));
    state.records.items[0].mode_revision = std.math.maxInt(u64);
    try std.testing.expectError(error.RevisionExhausted, state.setEnabled(record.id, false));
    try std.testing.expect(state.get(record.id).?.enabled);
}
