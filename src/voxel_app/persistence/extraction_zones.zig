//! Canonical zone records and sparse occupied cells. Derived claims, dependent
//! indexes and deadline queues are rebuilt from the durable state.
const std = @import("std");
const BlockType = @import("engine").voxel_chunk.BlockType;
const engine = @import("engine");
const format = @import("format.zig");
const geometry = @import("../extraction_zone.zig");
const model = @import("../extraction_zone_state.zig");

pub const Limits = struct {
    max_bytes: usize = 32 * 1024 * 1024,
    max_changes_bytes: usize = 32 * 1024 * 1024,
    zone_budgets: geometry.Budgets = .{},
};
const magic = "ZGEXTR03";
const header_size = 24;
const changes_magic = "ZGEXDL02";
const changes_header_size = 40;
const zone_size = 33;
const mode_size = 17;
const chunk_header_size = 14;
const custom_wire_material: u5 = 24;
// Preserve the existing adaptive-road and toolbox codes when adding baskets.
const toolbox_wire_material: u5 = 27;
const basket_wire_material: u5 = 29;

comptime {
    for (std.meta.tags(BlockType)) |material| {
        const code = @backingInt(material);
        if ((code == custom_wire_material and material != .toolbox) or
            (code == toolbox_wire_material and material != .basket) or code == basket_wire_material)
            @compileError(@tagName(material) ++ " conflicts with a reserved quarry wire material code");
    }
}

const CellFlags = packed struct(u8) {
    material: u5,
    constructed: bool,
    slope: bool,
    grass: bool,
};

pub fn encodedSize(state: *const model.State, limits: Limits) !usize {
    if (state.records.items.len == 0) return 0;
    var size = try std.math.add(usize, header_size, try std.math.mul(usize, zone_size, state.records.items.len));
    var chunks = state.by_chunk.valueIterator();
    while (chunks.next()) |chunk| {
        if (chunk.cells.count() == 0) continue;
        size = try std.math.add(usize, size, chunk_header_size);
        var cells = chunk.cells.valueIterator();
        while (cells.next()) |cell| {
            const slope_size: usize = if (cell.slope != null) 21 else 0;
            const grass_size: usize = if (cell.grass_due != null) 8 else 0;
            size = try std.math.add(usize, size, 3 + slope_size + grass_size);
        }
    }
    if (size > limits.max_bytes) return error.Capacity;
    return size;
}

pub fn encodingScratchBound(state: *const model.State) !usize {
    return std.math.mul(usize, state.by_chunk.count(), @sizeOf(model.Cell));
}

pub const AdmissionBound = struct { size: usize, changes_size: usize, scratch: usize };

/// A zone can lose cells and acquire timers or slopes without a new admission.
/// Budget the largest wire record each retained material can legally acquire.
pub fn admissionBound(state: *const model.State, bounds: model.Bounds, source: []const model.SourceCell, limits: Limits) !AdmissionBound {
    const records = try std.math.add(usize, state.records.items.len, 1);
    var chunks = state.by_chunk.count();
    var touched = bounds.chunks(state.world_size);
    while (touched.next()) |coords| if (state.chunk(coords) == null) {
        chunks = try std.math.add(u32, chunks, 1);
    };
    var size = try std.math.add(usize, header_size, try std.math.mul(usize, zone_size, records));
    size = try std.math.add(usize, size, try std.math.mul(usize, chunk_header_size, chunks));
    size = try std.math.add(usize, size, try std.math.mul(usize, 3, state.material_counts.occupied));
    size = try std.math.add(usize, size, try std.math.mul(usize, 8, state.material_counts.earth));
    size = try std.math.add(usize, size, try std.math.mul(usize, 21, state.material_counts.adaptive_road));
    for (source) |cell| size = try std.math.add(usize, size, maximumCellSize(cell.value));
    if (size > limits.max_bytes) return error.Capacity;
    const changes_size = try std.math.add(usize, try std.math.add(usize, size, changes_header_size - header_size), try std.math.mul(usize, mode_size, records));
    if (changes_size > limits.max_changes_bytes) return error.Capacity;
    return .{ .size = size, .changes_size = changes_size, .scratch = try changesMemoryBoundCounts(records, records - state.durable_record_count, chunks, chunks, records) };
}

fn maximumCellSize(cell: model.OwnedCell) usize {
    return 3 + switch (cell.material) {
        .dirt, .grass => @as(usize, 8),
        .custom => @as(usize, 21),
        else => @as(usize, 0),
    };
}

fn chunkLess(_: void, a: model.Cell, b: model.Cell) bool {
    if (a[2] != b[2]) return a[2] < b[2];
    if (a[1] != b[1]) return a[1] < b[1];
    return a[0] < b[0];
}

pub fn encodeState(allocator: std.mem.Allocator, state: *const model.State, limits: Limits) ![]u8 {
    const size = try encodedSize(state, limits);
    if (size == 0) return &.{};
    const chunks = try allocator.alloc(model.Cell, state.by_chunk.count());
    defer allocator.free(chunks);
    var chunk_keys = state.by_chunk.keyIterator();
    var chunk_count: usize = 0;
    while (chunk_keys.next()) |key| {
        if (state.chunk(key.*).?.cells.count() == 0) continue;
        chunks[chunk_count] = key.*;
        chunk_count += 1;
    }
    std.mem.sort(model.Cell, chunks[0..chunk_count], {}, chunkLess);
    const bytes = try allocator.alloc(u8, size);
    errdefer allocator.free(bytes);
    @memcpy(bytes[0..magic.len], magic);
    var pos: usize = magic.len;
    format.put(u64, bytes, &pos, state.revision);
    format.put(u32, bytes, &pos, @intCast(state.records.items.len));
    format.put(u32, bytes, &pos, @intCast(chunk_count));
    for (state.records.items) |record| {
        try writeRecord(bytes, &pos, record, state.world_size, limits);
    }
    for (chunks[0..chunk_count]) |coords| try writeChunk(bytes, &pos, state, coords);
    std.debug.assert(pos == bytes.len);
    return bytes;
}

fn writeRecord(bytes: []u8, pos: *usize, record: model.Record, world_size: model.Cell, limits: Limits) !void {
    try record.bounds.validate(world_size, limits.zone_budgets);
    if (record.mode_revision == 0) return error.InvalidExtractionZone;
    for (record.bounds.min) |coordinate| format.put(u32, bytes, pos, coordinate);
    for (record.bounds.size) |count| format.put(u32, bytes, pos, count);
    format.put(u64, bytes, pos, record.mode_revision);
    format.put(u8, bytes, pos, @intFromBool(record.enabled));
}

fn writeChunk(bytes: []u8, pos: *usize, state: *const model.State, coords: model.Cell) !void {
    var ordered: [format.cell_count]model.BlockIndex = undefined;
    const chunk = state.chunk(coords).?;
    for (coords) |coordinate| format.put(u32, bytes, pos, coordinate);
    const count = chunk.cells.count();
    format.put(u16, bytes, pos, @intCast(count));
    var keys = chunk.cells.keyIterator();
    var i: usize = 0;
    while (keys.next()) |key| : (i += 1) ordered[i] = key.*;
    std.mem.sort(model.BlockIndex, ordered[0..count], {}, std.sort.asc(model.BlockIndex));
    for (ordered[0..count]) |index| {
        const cell = chunk.cells.get(index).?;
        if (!cell.valid(state.world_size)) return error.InvalidExtractionZone;
        const flags: CellFlags = .{
            .material = switch (cell.material) {
                .custom => custom_wire_material,
                .toolbox => toolbox_wire_material,
                .basket => basket_wire_material,
                else => @intCast(@backingInt(cell.material)),
            },
            .constructed = cell.constructed,
            .slope = cell.slope != null,
            .grass = cell.grass_due != null,
        };
        format.put(u16, bytes, pos, index);
        format.put(u8, bytes, pos, @bitCast(flags));
        if (cell.slope) |slope| {
            for (slope.high_endpoint) |coordinate| format.put(u32, bytes, pos, coordinate);
            format.put(u8, bytes, pos, @intCast(@backingInt(slope.downhill)));
            format.put(u32, bytes, pos, slope.length);
            format.put(u32, bytes, pos, slope.section);
        }
        if (cell.grass_due) |due| format.put(u64, bytes, pos, due);
    }
}

fn chunkEncodedSize(chunk: *const model.Chunk) !usize {
    var size: usize = chunk_header_size;
    var cells = chunk.cells.valueIterator();
    while (cells.next()) |cell| size = try std.math.add(usize, size, 3 + @as(usize, if (cell.slope != null) 21 else 0) + @as(usize, if (cell.grass_due != null) 8 else 0));
    return size;
}

/// Includes tombstones for every dirty image, even after its final cell was
/// removed. It visits only durable dirty chunks, never all permanent claims.
pub fn encodedChangesSize(state: *const model.State, limits: Limits) !usize {
    var size = try std.math.add(usize, changes_header_size, try std.math.mul(usize, zone_size, state.records.items.len - state.durable_record_count));
    size = try std.math.add(usize, size, try std.math.mul(usize, mode_size, changedModeCount(state)));
    for (state.dirty_chunks.items) |coords| size = try std.math.add(usize, size, try chunkEncodedSize(state.chunk(coords).?));
    if (size > limits.max_changes_bytes) return error.Capacity;
    return size;
}

fn changedModeCount(state: *const model.State) usize {
    var count: usize = 0;
    for (state.dirty_modes.items) |id| {
        if (id > state.durable_record_count) break;
        count += 1;
    }
    return count;
}

/// Additional peak beside the two encoded images: the capture's revision
/// manifest, prepared update descriptors, and conservative old/new native
/// table/record growth. Counts come from authority, without borrowing Store.
pub fn changesMemoryBoundCounts(records: usize, appended_records: usize, claimed_chunks: usize, changed_chunks: usize, changed_modes: usize) !usize {
    var bytes = try std.math.add(usize, 512, try std.math.mul(usize, changed_chunks, @sizeOf(model.State.ChunkVersion) + @sizeOf(ChunkUpdate)));
    bytes = try std.math.add(usize, bytes, try std.math.mul(usize, appended_records + changed_modes, @sizeOf(model.ModeVersion) + @sizeOf(ModeChange)));
    if (appended_records != 0) {
        bytes = try std.math.add(usize, bytes, try std.math.mul(usize, records, 3 * @sizeOf(model.Record)));
        if (changed_chunks != 0) bytes = try std.math.add(usize, bytes, try std.math.mul(usize, claimed_chunks, 256));
    }
    return bytes;
}

pub fn changesMemoryBound(state: *const model.State) !usize {
    return changesMemoryBoundCounts(state.records.items.len, state.records.items.len - state.durable_record_count, state.by_chunk.count(), state.dirty_chunks.items.len, changedModeCount(state));
}

/// Bound pending zone capture from counters when admitting another domain's
/// changes. The exact capture preflight still sizes each dirty image.
pub fn captureWorkingUpperBound(state: *const model.State, limits: Limits, additional_chunks: usize) !usize {
    const records = state.records.items.len;
    const appended = records - state.durable_record_count;
    const chunks = @min(state.by_chunk.count(), state.dirty_chunks.items.len + additional_chunks);
    const modes = state.dirty_modes.items.len;
    const counts = state.material_counts;
    const material_bytes = counts.occupied *| 3 +| counts.earth *| 8 +| counts.adaptive_road *| 21;
    const cell_bytes = @min(material_bytes, chunks *| format.cell_count *| 24);
    const encoded = changes_header_size +| appended *| zone_size +| chunks *| chunk_header_size +| modes *| mode_size +| cell_bytes;
    const overhead = try changesMemoryBoundCounts(records, appended, state.by_chunk.count(), chunks, modes);
    return std.math.add(usize, try std.math.mul(usize, 2, @min(encoded, limits.max_changes_bytes)), overhead);
}

pub const Capture = struct {
    bytes: []u8,
    versions: []model.State.ChunkVersion,
    modes: []model.ModeVersion,
    record_count: usize,
    overhead_bytes: usize,

    pub fn deinit(self: *Capture, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        allocator.free(self.versions);
        allocator.free(self.modes);
        self.* = undefined;
    }
};

pub const CapturePlan = struct {
    encoded_size: usize,
    overhead_bytes: usize,
    revision: u64,
    record_base: usize,
    record_count: usize,
    chunk_count: usize,
    mode_count: usize,

    pub fn init(state: *const model.State, limits: Limits) !CapturePlan {
        return .{
            .encoded_size = try encodedChangesSize(state, limits),
            .overhead_bytes = try changesMemoryBound(state),
            .revision = state.revision,
            .record_base = state.durable_record_count,
            .record_count = state.records.items.len,
            .chunk_count = state.dirty_chunks.items.len,
            .mode_count = changedModeCount(state),
        };
    }

    /// Consume this preflight in the same authority turn. Revision and count
    /// checks reject reuse after edits or durable acknowledgment without walking
    /// occupied cells again. The plan owns no borrowed cell storage.
    pub fn encode(self: CapturePlan, allocator: std.mem.Allocator, state: *const model.State, base_revision: u64, limits: Limits) !Capture {
        if (self.revision != state.revision or self.record_base != state.durable_record_count or
            self.record_count != state.records.items.len or self.chunk_count != state.dirty_chunks.items.len or
            self.mode_count != changedModeCount(state)) return error.StaleExtractionZoneCapture;
        if (self.encoded_size > limits.max_changes_bytes) return error.Capacity;
        const size = self.encoded_size;
        const overhead = self.overhead_bytes;
        const versions = try allocator.alloc(model.State.ChunkVersion, state.dirty_chunks.items.len);
        errdefer allocator.free(versions);
        const modes = try allocator.alloc(model.ModeVersion, self.mode_count + self.record_count - self.record_base);
        errdefer allocator.free(modes);
        for (state.dirty_modes.items[0..self.mode_count], modes[0..self.mode_count]) |id, *mode| mode.* = .{ .id = id, .revision = state.get(id).?.mode_revision };
        for (state.records.items[self.record_base..], modes[self.mode_count..]) |record, *mode| mode.* = .{ .id = record.id, .revision = record.mode_revision };
        for (state.dirty_chunks.items, versions) |coords, *version| version.* = .{ .coords = coords, .revision = state.chunk(coords).?.persistence_revision };
        std.mem.sort(model.State.ChunkVersion, versions, {}, struct {
            fn less(_: void, a: model.State.ChunkVersion, b: model.State.ChunkVersion) bool {
                return chunkLess({}, a.coords, b.coords);
            }
        }.less);
        const bytes = try allocator.alloc(u8, size);
        errdefer allocator.free(bytes);
        @memcpy(bytes[0..changes_magic.len], changes_magic);
        var pos: usize = changes_magic.len;
        format.put(u64, bytes, &pos, base_revision);
        format.put(u64, bytes, &pos, state.revision);
        format.put(u32, bytes, &pos, @intCast(state.durable_record_count));
        format.put(u32, bytes, &pos, @intCast(state.records.items.len - state.durable_record_count));
        format.put(u32, bytes, &pos, @intCast(versions.len));
        format.put(u32, bytes, &pos, @intCast(self.mode_count));
        for (state.records.items[state.durable_record_count..]) |record| {
            try writeRecord(bytes, &pos, record, state.world_size, limits);
        }
        for (modes[0..self.mode_count]) |mode| {
            format.put(u64, bytes, &pos, mode.id);
            format.put(u64, bytes, &pos, mode.revision);
            format.put(u8, bytes, &pos, @intFromBool(state.get(mode.id).?.enabled));
        }
        for (versions) |version| try writeChunk(bytes, &pos, state, version.coords);
        std.debug.assert(pos == bytes.len);
        return .{ .bytes = bytes, .versions = versions, .modes = modes, .record_count = state.records.items.len, .overhead_bytes = overhead };
    }
};

pub fn encodeChanges(allocator: std.mem.Allocator, state: *const model.State, base_revision: u64, limits: Limits) !Capture {
    const plan = try CapturePlan.init(state, limits);
    return plan.encode(allocator, state, base_revision, limits);
}

fn readCell(reader: *format.Reader, world_size: model.Cell) !model.OwnedCell {
    const flags: CellFlags = @bitCast(try reader.int(u8));
    const material: u8 = switch (flags.material) {
        custom_wire_material => @backingInt(BlockType.custom),
        toolbox_wire_material => @backingInt(BlockType.toolbox),
        basket_wire_material => @backingInt(BlockType.basket),
        else => flags.material,
    };
    if (!format.validBlockMaterial(material)) return error.InvalidExtractionZone;
    var cell: model.OwnedCell = .{ .material = @fromBackingInt(@intCast(material)), .constructed = flags.constructed };
    if (flags.slope) {
        var high: model.Cell = undefined;
        for (&high) |*coordinate| coordinate.* = try reader.int(u32);
        const direction = try reader.int(u8);
        if (direction > 3) return error.InvalidExtractionZone;
        cell.slope = .{
            .high_endpoint = high,
            .downhill = @fromBackingInt(@intCast(direction)),
            .length = try reader.int(u32),
            .section = try reader.int(u32),
        };
    }
    if (flags.grass) cell.grass_due = try reader.int(u64);
    if (!cell.valid(world_size)) return error.InvalidExtractionZone;
    return cell;
}

/// Parse the wire format once. The storage layer checks framing and field
/// ranges without materializing native cells. Recovery also rebuilds claims
/// and verifies that each occupied cell belongs to exactly one claim.
fn read(allocator: std.mem.Allocator, bytes: []const u8, world_size: model.Cell, limits: Limits, state: ?*model.State) !void {
    if (bytes.len == 0) return;
    if (bytes.len > limits.max_bytes) return error.Capacity;
    var reader: format.Reader = .{ .bytes = bytes };
    if (!std.mem.eql(u8, try reader.take(magic.len), magic)) return error.InvalidExtractionZone;
    const revision = try reader.int(u64);
    const zone_count = try reader.int(u32);
    const chunk_count = try reader.int(u32);
    if (zone_count == 0 or revision == 0 or
        @as(u64, zone_count) * zone_size + @as(u64, chunk_count) * (chunk_header_size + 3) > bytes.len - header_size) return error.InvalidExtractionZone;
    for (0..zone_count) |i| {
        const record = try readRecord(&reader, i + 1, world_size, limits);
        if (state) |owned| {
            _ = try owned.register(allocator, record.bounds, limits.zone_budgets, &.{});
            owned.records.items[i] = record;
        }
    }
    var previous_chunk: ?model.Cell = null;
    for (0..chunk_count) |_| {
        var coords: model.Cell = undefined;
        for (&coords, world_size) |*coordinate, limit| {
            coordinate.* = try reader.int(u32);
            if (coordinate.* >= limit / engine.chunk_utils.CHUNK_SIZE) return error.InvalidExtractionZone;
        }
        if (previous_chunk) |previous| if (!chunkLess({}, previous, coords)) return error.InvalidExtractionZone;
        previous_chunk = coords;
        const count = try reader.int(u16);
        if (count == 0 or count > format.cell_count) return error.InvalidExtractionZone;
        var previous_cell: ?u16 = null;
        for (0..count) |_| {
            const index = try reader.int(u16);
            if (index >= format.cell_count) return error.InvalidExtractionZone;
            if (previous_cell) |previous| if (index <= previous) return error.InvalidExtractionZone;
            previous_cell = index;
            const value = try readCell(&reader, world_size);
            if (state) |owned| try owned.restoreCell(allocator, model.worldCell(coords, @intCast(index)), value);
        }
    }
    try reader.done();
    if (state) |owned| owned.finishRestore(revision);
}

pub fn validate(bytes: []const u8, world_size: model.Cell, limits: Limits) !void {
    try read(std.heap.page_allocator, bytes, world_size, limits, null);
}

pub fn decodeState(allocator: std.mem.Allocator, bytes: []const u8, world_size: model.Cell, limits: Limits) !model.State {
    var state = model.State.init(world_size);
    errdefer state.deinit(allocator);
    try read(allocator, bytes, world_size, limits, &state);
    return state;
}

const ChunkUpdate = struct { coords: model.Cell, bytes: []u8 };
const ChangeHeader = struct { base_revision: u64, revision: u64, record_base: u32, records: u32, chunks: u32, modes: u32 };
const ModeChange = struct { id: model.Id, revision: u64, enabled: bool };

fn readBounds(reader: *format.Reader, world_size: model.Cell, limits: Limits) !model.Bounds {
    var bounds: model.Bounds = undefined;
    for (&bounds.min) |*coordinate| coordinate.* = try reader.int(u32);
    for (&bounds.size) |*count| count.* = try reader.int(u32);
    try bounds.validate(world_size, limits.zone_budgets);
    return bounds;
}

fn readMode(reader: *format.Reader, id: model.Id) !ModeChange {
    const revision = try reader.int(u64);
    const enabled = try reader.int(u8);
    if (revision == 0 or enabled > 1) return error.InvalidExtractionZone;
    return .{ .id = id, .revision = revision, .enabled = enabled == 1 };
}

fn readRecord(reader: *format.Reader, id: model.Id, world_size: model.Cell, limits: Limits) !model.Record {
    const bounds = try readBounds(reader, world_size, limits);
    const mode = try readMode(reader, id);
    return .{ .id = id, .bounds = bounds, .enabled = mode.enabled, .mode_revision = mode.revision };
}

fn readModeChange(reader: *format.Reader, previous: *model.Id, maximum: model.Id) !ModeChange {
    const id = try reader.int(u64);
    if (id <= previous.* or id > maximum) return error.InvalidExtractionZone;
    previous.* = id;
    return readMode(reader, id);
}

fn readChunk(reader: *format.Reader, previous: *?model.Cell, world_size: model.Cell, allow_empty: bool) !struct { coords: model.Cell, bytes: []const u8, count: u16 } {
    const start = reader.pos;
    var coords: model.Cell = undefined;
    for (&coords, world_size) |*coordinate, limit| {
        coordinate.* = try reader.int(u32);
        if (coordinate.* >= limit / engine.chunk_utils.CHUNK_SIZE) return error.InvalidExtractionZone;
    }
    if (previous.*) |value| if (!chunkLess({}, value, coords)) return error.InvalidExtractionZone;
    previous.* = coords;
    const count = try reader.int(u16);
    if ((!allow_empty and count == 0) or count > format.cell_count) return error.InvalidExtractionZone;
    var previous_cell: ?u16 = null;
    for (0..count) |_| {
        const index = try reader.int(u16);
        if (index >= format.cell_count) return error.InvalidExtractionZone;
        if (previous_cell) |value| if (index <= value) return error.InvalidExtractionZone;
        previous_cell = index;
        _ = try readCell(reader, world_size);
    }
    return .{ .coords = coords, .bytes = reader.bytes[start..reader.pos], .count = count };
}

fn readChangeHeader(reader: *format.Reader, limits: Limits) !ChangeHeader {
    if (reader.bytes.len > limits.max_changes_bytes) return error.Capacity;
    if (!std.mem.eql(u8, try reader.take(changes_magic.len), changes_magic)) return error.InvalidExtractionZone;
    const header: ChangeHeader = .{
        .base_revision = try reader.int(u64),
        .revision = try reader.int(u64),
        .record_base = try reader.int(u32),
        .records = try reader.int(u32),
        .chunks = try reader.int(u32),
        .modes = try reader.int(u32),
    };
    if (header.revision == 0 or header.revision == header.base_revision or
        @as(u64, header.record_base) + header.records == 0 or
        @as(u64, header.record_base) + header.records > std.math.maxInt(u32) or
        header.modes > header.record_base or
        @as(u64, header.records) * zone_size + @as(u64, header.modes) * mode_size + @as(u64, header.chunks) * chunk_header_size > reader.bytes.len - changes_header_size) return error.InvalidExtractionZone;
    return header;
}

/// Used while verifying already-applied history, where its predecessor state
/// need not be materialized. Actual replay additionally checks base/count.
pub fn validateChanges(bytes: []const u8, world_size: model.Cell, limits: Limits) !void {
    var reader: format.Reader = .{ .bytes = bytes };
    const header = try readChangeHeader(&reader, limits);
    for (0..header.records) |i| _ = try readRecord(&reader, @as(u64, header.record_base) + i + 1, world_size, limits);
    var previous_mode: model.Id = 0;
    for (0..header.modes) |_| _ = try readModeChange(&reader, &previous_mode, header.record_base);
    var previous: ?model.Cell = null;
    for (0..header.chunks) |_| _ = try readChunk(&reader, &previous, world_size, true);
    try reader.done();
}

pub const Prepared = struct {
    allocator: std.mem.Allocator,
    revision: u64,
    encoded_size: usize,
    records: []model.Record,
    modes: []ModeChange,
    chunks: []ChunkUpdate,

    pub fn deinit(self: *Prepared) void {
        for (self.chunks) |chunk| self.allocator.free(chunk.bytes);
        self.allocator.free(self.chunks);
        self.allocator.free(self.records);
        self.allocator.free(self.modes);
        self.* = undefined;
    }
};

/// Writer-owned canonical encoded records. Applying a WAL cut replaces only
/// changed chunk buffers; full-world assembly is reserved for base snapshots.
pub const Snapshot = struct {
    allocator: std.mem.Allocator = std.heap.page_allocator,
    revision: u64 = 0,
    records: std.ArrayList(model.Record) = .empty,
    chunks: std.AutoHashMapUnmanaged(model.Cell, []u8) = .empty,
    encoded_size: usize = 0,

    pub fn deinit(self: *Snapshot) void {
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |bytes| self.allocator.free(bytes.*);
        self.chunks.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.* = .{ .allocator = self.allocator };
    }

    pub fn decode(allocator: std.mem.Allocator, bytes: []const u8, world_size: model.Cell, limits: Limits) !Snapshot {
        try validate(bytes, world_size, limits);
        var self: Snapshot = .{ .allocator = allocator, .encoded_size = bytes.len };
        errdefer self.deinit();
        if (bytes.len == 0) return self;
        var reader: format.Reader = .{ .bytes = bytes, .pos = magic.len };
        self.revision = try reader.int(u64);
        const records = try reader.int(u32);
        const chunks = try reader.int(u32);
        try self.records.ensureTotalCapacityPrecise(allocator, records);
        for (0..records) |i| self.records.appendAssumeCapacity(try readRecord(&reader, i + 1, world_size, limits));
        try self.chunks.ensureTotalCapacity(allocator, chunks);
        var previous: ?model.Cell = null;
        for (0..chunks) |_| {
            const chunk = try readChunk(&reader, &previous, world_size, false);
            const copy = try allocator.dupe(u8, chunk.bytes);
            self.chunks.putAssumeCapacityNoClobber(chunk.coords, copy);
        }
        return self;
    }

    pub fn clone(self: *const Snapshot, allocator: std.mem.Allocator) !Snapshot {
        var copy: Snapshot = .{ .allocator = allocator, .revision = self.revision, .encoded_size = self.encoded_size };
        errdefer copy.deinit();
        try copy.records.appendSlice(allocator, self.records.items);
        try copy.chunks.ensureTotalCapacity(allocator, self.chunks.count());
        var chunks = self.chunks.iterator();
        while (chunks.next()) |chunk| {
            const bytes = try allocator.dupe(u8, chunk.value_ptr.*);
            copy.chunks.putAssumeCapacityNoClobber(chunk.key_ptr.*, bytes);
        }
        return copy;
    }

    pub fn encode(self: *const Snapshot, allocator: std.mem.Allocator) ![]u8 {
        if (self.encoded_size == 0) return &.{};
        const keys = try allocator.alloc(model.Cell, self.chunks.count());
        defer allocator.free(keys);
        var chunks = self.chunks.keyIterator();
        var count: usize = 0;
        while (chunks.next()) |coords| : (count += 1) keys[count] = coords.*;
        std.mem.sort(model.Cell, keys, {}, chunkLess);
        const bytes = try allocator.alloc(u8, self.encoded_size);
        errdefer allocator.free(bytes);
        @memcpy(bytes[0..magic.len], magic);
        var pos: usize = magic.len;
        format.put(u64, bytes, &pos, self.revision);
        format.put(u32, bytes, &pos, @intCast(self.records.items.len));
        format.put(u32, bytes, &pos, @intCast(keys.len));
        for (self.records.items) |record| {
            for (record.bounds.min) |coordinate| format.put(u32, bytes, &pos, coordinate);
            for (record.bounds.size) |length| format.put(u32, bytes, &pos, length);
            format.put(u64, bytes, &pos, record.mode_revision);
            format.put(u8, bytes, &pos, @intFromBool(record.enabled));
        }
        for (keys) |coords| {
            const chunk = self.chunks.get(coords).?;
            @memcpy(bytes[pos..][0..chunk.len], chunk);
            pos += chunk.len;
        }
        std.debug.assert(pos == bytes.len);
        return bytes;
    }

    pub fn restore(self: *const Snapshot, allocator: std.mem.Allocator, world_size: model.Cell, limits: Limits) !model.State {
        var state = model.State.init(world_size);
        errdefer state.deinit(allocator);
        for (self.records.items, 0..) |record, i| {
            _ = try state.register(allocator, record.bounds, limits.zone_budgets, &.{});
            state.records.items[i] = record;
        }
        var chunks = self.chunks.iterator();
        while (chunks.next()) |chunk| {
            var reader: format.Reader = .{ .bytes = chunk.value_ptr.*, .pos = 12 };
            const count = try reader.int(u16);
            for (0..count) |_| {
                const index = try reader.int(u16);
                try state.restoreCell(allocator, model.worldCell(chunk.key_ptr.*, @intCast(index)), try readCell(&reader, world_size));
            }
        }
        state.finishRestore(self.revision);
        return state;
    }

    pub fn prepare(self: *Snapshot, bytes: []const u8, world_size: model.Cell, limits: Limits) !Prepared {
        var reader: format.Reader = .{ .bytes = bytes };
        // The checked header bounds each native array count by the payload's
        // minimum wire extent before allocation. Validate fields while building
        // owned records, then require exact consumption before publishing them.
        const header = try readChangeHeader(&reader, limits);
        if (header.base_revision != self.revision or header.record_base != self.records.items.len) return error.InvalidExtractionZone;
        var size = self.encoded_size;
        if (size == 0) size = header_size;
        size = try std.math.add(usize, size, try std.math.mul(usize, header.records, zone_size));
        const a = self.allocator;
        const records = try a.alloc(model.Record, header.records);
        errdefer a.free(records);
        for (records, 0..) |*record, i| record.* = try readRecord(&reader, @as(u64, header.record_base) + i + 1, world_size, limits);
        const modes = try a.alloc(ModeChange, header.modes);
        errdefer a.free(modes);
        var previous_mode: model.Id = 0;
        for (modes) |*mode| {
            mode.* = try readModeChange(&reader, &previous_mode, header.record_base);
            if (mode.revision <= self.records.items[@intCast(mode.id - 1)].mode_revision) return error.InvalidExtractionZone;
        }
        const chunks = try a.alloc(ChunkUpdate, header.chunks);
        var initialized: usize = 0;
        errdefer {
            for (chunks[0..initialized]) |chunk| a.free(chunk.bytes);
            a.free(chunks);
        }
        var previous: ?model.Cell = null;
        var added: u32 = 0;
        for (chunks) |*update| {
            const chunk = try readChunk(&reader, &previous, world_size, true);
            if (self.chunks.get(chunk.coords)) |old| size -= old.len else if (chunk.count != 0) {
                added += 1;
            }
            const length = if (chunk.count == 0) 0 else chunk.bytes.len;
            size = try std.math.add(usize, size, length);
            update.* = .{ .coords = chunk.coords, .bytes = try a.dupe(u8, chunk.bytes[0..length]) };
            initialized += 1;
        }
        try reader.done();
        if (size > limits.max_bytes) return error.Capacity;
        try self.records.ensureUnusedCapacity(a, records.len);
        try self.chunks.ensureUnusedCapacity(a, added);
        return .{ .allocator = a, .revision = header.revision, .encoded_size = size, .records = records, .modes = modes, .chunks = chunks };
    }

    /// All fallible preparation precedes the WAL footer. Each transferred byte
    /// buffer stays owned by this state until replacement or compaction teardown.
    pub fn apply(self: *Snapshot, prepared: *Prepared) void {
        self.records.appendSliceAssumeCapacity(prepared.records);
        for (prepared.modes) |mode| {
            const record = &self.records.items[@intCast(mode.id - 1)];
            record.enabled = mode.enabled;
            record.mode_revision = mode.revision;
        }
        for (prepared.chunks) |*chunk| {
            if (self.chunks.fetchRemove(chunk.coords)) |old| self.allocator.free(old.value);
            if (chunk.bytes.len != 0) {
                self.chunks.putAssumeCapacityNoClobber(chunk.coords, chunk.bytes);
                chunk.bytes = &.{};
            }
        }
        self.revision = prepared.revision;
        self.encoded_size = prepared.encoded_size;
    }
};

fn sparseStateRoundtrip(a: std.mem.Allocator) !void {
    const world_size: model.Cell = .{ 128, 128, 128 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    const bounds: model.Bounds = .{ .min = .{ 127, 31, 7 }, .size = .{ 2, 2, 1 } };
    const road: model.Cell = .{ 127, 31, 7 };
    const mined: model.Cell = .{ 0, 31, 7 };
    const soil: model.Cell = .{ 127, 32, 7 };
    const record = try state.register(a, bounds, .{}, &.{
        .{ .cell = road, .value = .{ .material = .custom, .constructed = true, .slope = .{
            .high_endpoint = .{ 126, 31, 7 },
            .downhill = .positive_x,
            .length = 3,
            .section = 1,
        } } },
        .{ .cell = mined, .value = .{ .material = .stone } },
        .{ .cell = soil, .value = .{ .material = .dirt, .grass_due = 4242 } },
    });
    try std.testing.expect(state.removeCell(mined));
    const wire = try encodeState(a, &state, .{});
    defer a.free(wire);
    try validate(wire, world_size, .{});
    var decoded = try decodeState(a, wire, world_size, .{});
    defer decoded.deinit(a);
    try std.testing.expectEqual(state.revision, decoded.revision);
    try std.testing.expectEqualDeep(record, decoded.recordAt(mined).?);
    try std.testing.expectEqual(null, decoded.cellAt(mined));
    try std.testing.expectEqualDeep(state.cellAt(road), decoded.cellAt(road));
    try std.testing.expectEqualDeep(state.cellAt(soil), decoded.cellAt(soil));
    const soil_chunk = model.cellChunk(soil);
    try std.testing.expect(decoded.grass_chunks.contains(soil_chunk));
    try std.testing.expectEqual(4242, decoded.chunk(soil_chunk).?.timed.events.items[0].due_tick);
    const roundtrip = try encodeState(a, &decoded, .{});
    defer a.free(roundtrip);
    try std.testing.expectEqualSlices(u8, wire, roundtrip);
}

test "extraction zones preserve seam claims protected air road shapes and deadlines through the codec" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sparseStateRoundtrip, .{});
}

test "quarry base and journal distinguish cement plain concrete toolbox basket and adaptive road" {
    const a = std.testing.allocator;
    const world_size: model.Cell = .{ 128, 128, 128 };
    const cells = [_]model.SourceCell{
        .{ .cell = .{ 10, 10, 20 }, .value = .{ .material = .custom } },
        .{ .cell = .{ 11, 10, 20 }, .value = .{ .material = .cement, .constructed = true } },
        .{ .cell = .{ 12, 10, 20 }, .value = .{ .material = .plain_concrete, .constructed = true } },
        .{ .cell = .{ 13, 10, 20 }, .value = .{ .material = .toolbox, .constructed = true } },
        .{ .cell = .{ 14, 10, 20 }, .value = .{ .material = .basket, .constructed = true } },
    };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    _ = try state.register(a, .{ .min = cells[0].cell, .size = .{ cells.len, 1, 1 } }, .{}, &cells);

    const base = try encodeState(a, &state, .{});
    defer a.free(base);
    const first_flags = header_size + zone_size + chunk_header_size + 2;
    for ([_]u8{ 24, 25, 26, 27, 29 }, 0..) |wire_id, index| {
        try std.testing.expectEqual(wire_id, base[first_flags + index * 3] & 0x1f);
    }
    var decoded = try decodeState(a, base, world_size, .{});
    defer decoded.deinit(a);
    for (cells) |source| try std.testing.expectEqualDeep(source.value, decoded.cellAt(source.cell).?);

    var changes = try encodeChanges(a, &state, 0, .{});
    defer changes.deinit(a);
    var snapshot = try Snapshot.decode(a, &.{}, world_size, .{});
    defer snapshot.deinit();
    var prepared = try snapshot.prepare(changes.bytes, world_size, .{});
    defer prepared.deinit();
    snapshot.apply(&prepared);
    var restored = try snapshot.restore(a, world_size, .{});
    defer restored.deinit(a);
    for (cells) |source| try std.testing.expectEqualDeep(source.value, restored.cellAt(source.cell).?);
}

test "extraction zone current schema rejects unsupported sources and older records" {
    const a = std.testing.allocator;
    const world_size: model.Cell = .{ 128, 128, 128 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    const cell: model.Cell = .{ 10, 10, 10 };
    _ = try state.register(a, .{ .min = cell, .size = .{ 1, 1, 1 } }, .{}, &.{.{ .cell = cell, .value = .{ .material = .stone } }});
    const canonical = try encodeState(a, &state, .{});
    defer a.free(canonical);
    const wire = try a.dupe(u8, canonical);
    defer a.free(wire);
    const flags_index = header_size + zone_size + chunk_header_size + 2;
    for ([_]BlockType{ .water, .leaves, .deeprock, .packed_dirt, .food_crate, .living_trunk }) |material| {
        wire[flags_index] = @backingInt(material);
        try std.testing.expectError(error.InvalidExtractionZone, validate(wire, world_size, .{}));
        try std.testing.expectError(error.InvalidExtractionZone, decodeState(a, wire, world_size, .{}));
    }
    @memcpy(wire, canonical);
    wire[7] = '1';
    try std.testing.expectError(error.InvalidExtractionZone, validate(wire, world_size, .{}));
    try std.testing.expectError(error.InvalidExtractionZone, decodeState(a, wire, world_size, .{}));
}

test "extraction zone save admission budgets future grass deadlines and formed roads" {
    const a = std.testing.allocator;
    var state = model.State.init(.{ 128, 128, 128 });
    defer state.deinit(a);
    const soil: model.Cell = .{ 10, 10, 10 };
    const road: model.Cell = .{ 11, 10, 10 };
    _ = try state.register(a, .{ .min = soil, .size = .{ 1, 1, 1 } }, .{}, &.{.{ .cell = soil, .value = .{ .material = .dirt } }});
    const bounds: model.Bounds = .{ .min = road, .size = .{ 1, 1, 1 } };
    const source: []const model.SourceCell = &.{.{ .cell = road, .value = .{ .material = .custom } }};
    const worst_size = header_size + 2 * zone_size + chunk_header_size + 2 * 3 + 8 + 21;
    try std.testing.expectError(error.Capacity, admissionBound(&state, bounds, source, .{ .max_bytes = worst_size - 1 }));
    const bound = try admissionBound(&state, bounds, source, .{ .max_bytes = worst_size });
    try std.testing.expectEqual(worst_size, bound.size);
    _ = try state.register(a, bounds, .{}, source);
    try state.setGrass(a, soil, 18);
    state.cellPtr(road).?.slope = .{ .high_endpoint = soil, .downhill = .positive_x, .length = 3, .section = 1 };
    state.markCellChanged(road);
    try std.testing.expectEqual(bound.size, try encodedSize(&state, .{ .max_bytes = worst_size }));
}

fn incrementalRoundtrip(a: std.mem.Allocator) !void {
    const world_size: model.Cell = .{ 128, 128, 128 };
    const stone: model.Cell = .{ 31, 10, 20 };
    const soil: model.Cell = .{ 32, 10, 20 };
    const road: model.Cell = .{ 63, 10, 20 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    _ = try state.register(a, .{ .min = stone, .size = .{ 33, 1, 1 } }, .{}, &.{
        .{ .cell = stone, .value = .{ .material = .stone } },
        .{ .cell = soil, .value = .{ .material = .dirt } },
        .{ .cell = road, .value = .{ .material = .custom, .constructed = true } },
    });
    var saved: Snapshot = .{ .allocator = a };
    defer saved.deinit();
    var first = try encodeChanges(a, &state, 0, .{});
    defer first.deinit(a);
    var initial = try saved.prepare(first.bytes, world_size, .{});
    defer initial.deinit();
    saved.apply(&initial);
    state.acknowledgeCapture(first.record_count, first.versions, first.modes);
    try std.testing.expectEqual(@as(usize, 0), state.dirty_chunks.items.len);
    const initial_size = saved.encoded_size;
    const initial_revision = saved.revision;
    var frozen = try saved.clone(a);
    defer frozen.deinit();

    // An all-air registration in an already occupied chunk changes only the
    // append-only bounds. It does not rewrite unrelated occupied cells there.
    _ = try state.register(a, .{ .min = .{ 31, 11, 20 }, .size = .{ 1, 1, 1 } }, .{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), state.dirty_chunks.items.len);
    var metadata = try encodeChanges(a, &state, saved.revision, .{});
    defer metadata.deinit(a);
    try std.testing.expectEqual(@as(usize, changes_header_size + zone_size), metadata.bytes.len);
    try std.testing.expectEqual(@as(usize, 0), metadata.versions.len);

    try std.testing.expect(state.removeCell(stone));
    try state.setGrass(a, soil, 42);
    state.cellPtr(road).?.slope = .{ .high_endpoint = .{ 31, 10, 20 }, .downhill = .positive_x, .length = 3, .section = 1 };
    state.markCellChanged(road);
    var second = try encodeChanges(a, &state, saved.revision, .{});
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), second.versions.len);
    var update = saved.prepare(second.bytes, world_size, .{}) catch |err| {
        try std.testing.expectEqual(initial_revision, saved.revision);
        try std.testing.expectEqual(initial_size, saved.encoded_size);
        try std.testing.expectEqual(@as(usize, 1), saved.records.items.len);
        try std.testing.expect(saved.chunks.contains(model.cellChunk(stone)));
        return err;
    };
    defer update.deinit();
    // Captured buffers survive later changes, including client-ring overflow.
    for (43..143) |due| try state.setGrass(a, soil, due);
    _ = try state.register(a, .{ .min = .{ 31, 12, 20 }, .size = .{ 1, 1, 1 } }, .{}, &.{});
    try std.testing.expect(state.chunk(model.cellChunk(soil)).?.changesSince(1) == null);
    saved.apply(&update);
    state.acknowledgeCapture(second.record_count, second.versions, second.modes);
    try std.testing.expectEqual(@as(usize, 1), state.dirty_chunks.items.len);
    try std.testing.expectEqual(@as(usize, 2), state.durable_record_count);
    try std.testing.expect(!saved.chunks.contains(model.cellChunk(stone)));
    try std.testing.expect(frozen.chunks.contains(model.cellChunk(stone)));
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(second.bytes, world_size, .{}));
    var recovered = try saved.restore(a, world_size, .{});
    defer recovered.deinit(a);
    try std.testing.expectEqual(null, recovered.cellAt(stone));
    try std.testing.expectEqual(@as(?u64, 42), recovered.cellAt(soil).?.grass_due);
    try std.testing.expectEqualDeep(state.cellAt(road), recovered.cellAt(road));
    try std.testing.expectEqual(@as(u64, 2), recovered.recordAt(.{ 31, 11, 20 }).?.id);
    try std.testing.expectEqual(@as(usize, 0), recovered.dirty_chunks.items.len);

    var third = try encodeChanges(a, &state, saved.revision, .{});
    defer third.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), third.versions.len);
    var tail = try saved.prepare(third.bytes, world_size, .{});
    defer tail.deinit();
    saved.apply(&tail);
    state.acknowledgeCapture(third.record_count, third.versions, third.modes);
    try std.testing.expectEqual(@as(usize, 0), state.dirty_chunks.items.len);
    const canonical = try encodeState(a, &state, .{});
    defer a.free(canonical);
    const persisted = try saved.encode(a);
    defer a.free(persisted);
    try std.testing.expectEqualSlices(u8, canonical, persisted);
    var reopened = try Snapshot.decode(a, persisted, world_size, .{});
    defer reopened.deinit();
    try std.testing.expectEqual(saved.revision, reopened.revision);
    try std.testing.expectEqual(saved.encoded_size, reopened.encoded_size);
}

test "incremental extraction zones preserve empty claims tombstones deadlines slopes and later edits through allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, incrementalRoundtrip, .{});
}

fn incrementalModes(a: std.mem.Allocator) !void {
    const world_size: model.Cell = .{ 128, 128, 128 };
    const cell: model.Cell = .{ 10, 10, 20 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    _ = try state.register(a, .{ .min = cell, .size = .{ 1, 1, 1 } }, .{}, &.{.{ .cell = cell, .value = .{ .material = .stone } }});
    _ = try state.register(a, .{ .min = .{ 11, 10, 20 }, .size = .{ 1, 1, 1 } }, .{}, &.{});
    var saved: Snapshot = .{ .allocator = a };
    defer saved.deinit();
    var first = try encodeChanges(a, &state, 0, .{});
    defer first.deinit(a);
    var initial = try saved.prepare(first.bytes, world_size, .{});
    defer initial.deinit();
    saved.apply(&initial);
    state.acknowledgeCapture(first.record_count, first.versions, first.modes);
    const buffer = saved.chunks.get(model.cellChunk(cell)).?.ptr;
    _ = try state.setEnabled(2, false);
    _ = try state.setEnabled(1, false);
    // A mode capture must not even inspect unchanged occupied cells.
    state.cellPtr(cell).?.material = .water;
    var stopped = encodeChanges(a, &state, saved.revision, .{}) catch |err| {
        state.cellPtr(cell).?.material = .stone;
        return err;
    };
    state.cellPtr(cell).?.material = .stone;
    defer stopped.deinit(a);
    try std.testing.expectEqual(@as(usize, changes_header_size + 2 * mode_size), stopped.bytes.len);
    try std.testing.expectEqual(@as(usize, 0), stopped.versions.len);
    try validateChanges(stopped.bytes, world_size, .{});
    var metadata = try saved.prepare(stopped.bytes, world_size, .{});
    defer metadata.deinit();
    _ = try state.setEnabled(1, true);
    try std.testing.expect(state.removeCell(cell));
    _ = try state.register(a, .{ .min = .{ 12, 10, 20 }, .size = .{ 1, 1, 1 } }, .{}, &.{});
    _ = try state.setEnabled(3, false);
    saved.apply(&metadata);
    state.acknowledgeCapture(stopped.record_count, stopped.versions, stopped.modes);
    try std.testing.expect(buffer == saved.chunks.get(model.cellChunk(cell)).?.ptr);
    try std.testing.expectEqualSlices(model.Id, &.{ 1, 3 }, state.dirty_modes.items);
    var older = try saved.restore(a, world_size, .{});
    defer older.deinit(a);
    try std.testing.expect(!older.get(1).?.enabled and !older.get(2).?.enabled);
    try std.testing.expect(older.cellAt(cell) != null);
    var tail = try encodeChanges(a, &state, saved.revision, .{});
    defer tail.deinit(a);
    try std.testing.expectEqual(@as(usize, changes_header_size + zone_size + mode_size + chunk_header_size), tail.bytes.len);
    var prepared = try saved.prepare(tail.bytes, world_size, .{});
    defer prepared.deinit();
    // The older cut introduces quarry 3, but must not clear a later toggle of
    // that newly appended identity when its record count is acknowledged.
    _ = try state.setEnabled(3, true);
    saved.apply(&prepared);
    state.acknowledgeCapture(tail.record_count, tail.versions, tail.modes);
    try std.testing.expectEqualSlices(model.Id, &.{3}, state.dirty_modes.items);
    try std.testing.expectEqual(@as(usize, 0), state.dirty_chunks.items.len);
    var restored = try saved.restore(a, world_size, .{});
    defer restored.deinit(a);
    try std.testing.expect(restored.get(1).?.enabled and !restored.get(2).?.enabled and !restored.get(3).?.enabled);
    try std.testing.expectEqual(null, restored.cellAt(cell));
    var enabled = try encodeChanges(a, &state, saved.revision, .{});
    defer enabled.deinit(a);
    var final_mode = try saved.prepare(enabled.bytes, world_size, .{});
    defer final_mode.deinit();
    saved.apply(&final_mode);
    state.acknowledgeCapture(enabled.record_count, enabled.versions, enabled.modes);
    try std.testing.expectEqual(@as(usize, 0), state.dirty_modes.items.len);
    const canonical = try encodeState(a, &state, .{});
    defer a.free(canonical);
    const persisted = try saved.encode(a);
    defer a.free(persisted);
    try std.testing.expectEqualSlices(u8, canonical, persisted);
    var decoded = try decodeState(a, persisted, world_size, .{});
    defer decoded.deinit(a);
    try std.testing.expectEqualDeep(state.records.items, decoded.records.items);
}

test "quarry mode incremental saves retain overlapping toggles bounds tombstones and occupied buffers through allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, incrementalModes, .{});
}

test "quarry mode codec rejects invalid full and incremental flags revisions identities and truncated metadata atomically" {
    const a = std.testing.allocator;
    const world_size: model.Cell = .{ 128, 128, 128 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    _ = try state.register(a, .{ .min = .{ 10, 10, 20 }, .size = .{ 1, 1, 1 } }, .{}, &.{});
    const full = try encodeState(a, &state, .{});
    defer a.free(full);
    var saved = try Snapshot.decode(a, full, world_size, .{});
    defer saved.deinit();
    state.finishRestore(state.revision);
    _ = try state.setEnabled(1, false);
    var change = try encodeChanges(a, &state, saved.revision, .{});
    defer change.deinit(a);
    for (0..change.bytes.len) |length| {
        if (saved.prepare(change.bytes[0..length], world_size, .{})) |value| {
            var invalid = value;
            invalid.deinit();
            return error.AcceptedPartialMode;
        } else |_| {}
        try std.testing.expect(saved.records.items[0].enabled);
    }
    const flag_offset = changes_header_size + 16;
    change.bytes[flag_offset] = 2;
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(change.bytes, world_size, .{}));
    change.bytes[flag_offset] = 0;
    std.mem.writeInt(u64, change.bytes[changes_header_size + 8 ..][0..8], 0, .little);
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(change.bytes, world_size, .{}));
    std.mem.writeInt(u64, change.bytes[changes_header_size + 8 ..][0..8], 1, .little);
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(change.bytes, world_size, .{}));
    std.mem.writeInt(u64, change.bytes[changes_header_size + 8 ..][0..8], 2, .little);
    std.mem.writeInt(u64, change.bytes[changes_header_size..][0..8], 2, .little);
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(change.bytes, world_size, .{}));
    full[header_size + 32] = 2;
    try std.testing.expectError(error.InvalidExtractionZone, decodeState(a, full, world_size, .{}));
    full[header_size + 32] = 1;
    std.mem.writeInt(u64, full[header_size + 24 ..][0..8], 0, .little);
    try std.testing.expectError(error.InvalidExtractionZone, decodeState(a, full, world_size, .{}));
}

test "incremental extraction zones reject replacement images malformed counts and partial updates" {
    const a = std.testing.allocator;
    const world_size: model.Cell = .{ 128, 128, 128 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    _ = try state.register(a, .{ .min = .{ 10, 10, 20 }, .size = .{ 1, 1, 1 } }, .{}, &.{});
    var capture = try encodeChanges(a, &state, 0, .{});
    defer capture.deinit(a);
    for (0..capture.bytes.len) |length| {
        if (validateChanges(capture.bytes[0..length], world_size, .{})) |_| return error.AcceptedPartialZoneUpdate else |_| {}
    }
    const full = try encodeState(a, &state, .{});
    defer a.free(full);
    try std.testing.expectError(error.InvalidExtractionZone, validateChanges(full, world_size, .{}));
    var saved: Snapshot = .{ .allocator = a };
    defer saved.deinit();
    const malformed = try a.dupe(u8, capture.bytes);
    defer a.free(malformed);
    // A missing predecessor or an omitted permanent record cannot be replayed.
    std.mem.writeInt(u64, malformed[8..16], 99, .little);
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(malformed, world_size, .{}));
    @memcpy(malformed, capture.bytes);
    std.mem.writeInt(u32, malformed[24..28], 1, .little);
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(malformed, world_size, .{}));
    @memcpy(malformed, capture.bytes);
    std.mem.writeInt(u32, malformed[28..32], std.math.maxInt(u32), .little);
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(malformed, world_size, .{}));
    try std.testing.expectEqual(@as(usize, 0), saved.encoded_size);
}

test "incremental extraction capture and writer leave an unchanged occupied chunk unread and retain its buffer" {
    const a = std.testing.allocator;
    const world_size: model.Cell = .{ 128, 128, 128 };
    const untouched: model.Cell = .{ 31, 10, 20 };
    const changed: model.Cell = .{ 32, 10, 20 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    _ = try state.register(a, .{ .min = untouched, .size = .{ 2, 1, 1 } }, .{}, &.{
        .{ .cell = untouched, .value = .{ .material = .stone } },
        .{ .cell = changed, .value = .{ .material = .dirt } },
    });
    var saved: Snapshot = .{ .allocator = a };
    defer saved.deinit();
    var first = try encodeChanges(a, &state, 0, .{});
    defer first.deinit(a);
    var initial = try saved.prepare(first.bytes, world_size, .{});
    defer initial.deinit();
    saved.apply(&initial);
    state.acknowledgeCapture(first.record_count, first.versions, first.modes);
    const previous_buffer = saved.chunks.get(model.cellChunk(untouched)).?.ptr;
    try state.setGrass(a, changed, 100);
    // Poison only the unmodified live image. A full traversal would reject it;
    // capture must read the dirty image and Store must preserve the old buffer.
    state.cellPtr(untouched).?.material = .water;
    defer state.cellPtr(untouched).?.material = .stone;
    try std.testing.expectError(error.InvalidExtractionZone, encodeState(a, &state, .{}));
    var second = try encodeChanges(a, &state, saved.revision, .{});
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), second.versions.len);
    var update = try saved.prepare(second.bytes, world_size, .{});
    defer update.deinit();
    saved.apply(&update);
    try std.testing.expect(previous_buffer == saved.chunks.get(model.cellChunk(untouched)).?.ptr);
    var restored = try saved.restore(a, world_size, .{});
    defer restored.deinit(a);
    try std.testing.expectEqual(@as(?u64, 100), restored.cellAt(changed).?.grass_due);
    try std.testing.expectEqual(@import("engine").voxel_chunk.BlockType.stone, restored.cellAt(untouched).?.material);
}

test "incremental extraction capture plan rejects edits and durable acknowledgment after preflight" {
    const a = std.testing.allocator;
    const world_size: model.Cell = .{ 128, 128, 128 };
    const soil: model.Cell = .{ 10, 10, 20 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    _ = try state.register(a, .{ .min = soil, .size = .{ 1, 1, 1 } }, .{}, &.{.{ .cell = soil, .value = .{ .material = .dirt } }});
    const old_plan = try CapturePlan.init(&state, .{});
    try state.setGrass(a, soil, 42);
    try std.testing.expectError(error.StaleExtractionZoneCapture, old_plan.encode(a, &state, 0, .{}));
    const plan = try CapturePlan.init(&state, .{});
    var capture = try plan.encode(a, &state, 0, .{});
    defer capture.deinit(a);
    try std.testing.expectEqual(plan.encoded_size, capture.bytes.len);
    try std.testing.expectEqual(plan.overhead_bytes, capture.overhead_bytes);
    state.acknowledgeCapture(capture.record_count, capture.versions, capture.modes);
    try std.testing.expectError(error.StaleExtractionZoneCapture, plan.encode(a, &state, 0, .{}));
}

test "incremental extraction one-pass preparation validates exact extents late cells and count bounds before publication" {
    const a = std.testing.allocator;
    const world_size: model.Cell = .{ 128, 128, 128 };
    var state = model.State.init(world_size);
    defer state.deinit(a);
    _ = try state.register(a, .{ .min = .{ 10, 10, 20 }, .size = .{ 33, 1, 1 } }, .{}, &.{
        .{ .cell = .{ 10, 10, 20 }, .value = .{ .material = .stone } },
        .{ .cell = .{ 11, 10, 20 }, .value = .{ .material = .stone } },
        .{ .cell = .{ 42, 10, 20 }, .value = .{ .material = .dirt } },
    });
    var capture = try encodeChanges(a, &state, 0, .{});
    defer capture.deinit(a);
    var saved: Snapshot = .{ .allocator = a };
    defer saved.deinit();
    for (0..capture.bytes.len) |length| {
        if (saved.prepare(capture.bytes[0..length], world_size, .{})) |prepared| {
            var invalid = prepared;
            invalid.deinit();
            return error.AcceptedPartialZoneUpdate;
        } else |_| {}
        try std.testing.expectEqual(@as(usize, 0), saved.records.items.len);
        try std.testing.expectEqual(@as(usize, 0), saved.chunks.count());
    }
    const malformed = try a.alloc(u8, capture.bytes.len + 1);
    defer a.free(malformed);
    @memcpy(malformed[0..capture.bytes.len], capture.bytes);
    malformed[capture.bytes.len] = 0;
    try std.testing.expectError(error.InvalidFormat, saved.prepare(malformed, world_size, .{}));
    malformed[capture.bytes.len - 1] = @backingInt(engine.voxel_chunk.BlockType.water);
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(malformed[0..capture.bytes.len], world_size, .{}));
    @memcpy(malformed[0..capture.bytes.len], capture.bytes);
    const first_cell = changes_header_size + zone_size + chunk_header_size;
    @memcpy(malformed[first_cell + 3 ..][0..2], malformed[first_cell..][0..2]);
    try std.testing.expectError(error.InvalidExtractionZone, saved.prepare(malformed[0..capture.bytes.len], world_size, .{}));
    @memcpy(malformed[0..capture.bytes.len], capture.bytes);
    std.mem.writeInt(u32, malformed[32..36], std.math.maxInt(u32), .little);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var bounded: Snapshot = .{ .allocator = failing.allocator() };
    defer bounded.deinit();
    // Impossible counts are rejected without attempting a native allocation.
    try std.testing.expectError(error.InvalidExtractionZone, bounded.prepare(malformed[0..capture.bytes.len], world_size, .{}));
    try std.testing.expectEqual(@as(usize, 0), saved.encoded_size);
}
