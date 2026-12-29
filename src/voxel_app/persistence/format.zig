//! Versioned wire codecs. All wire storage is bytes, never native struct layout.
const std = @import("std");
const generation_settings = @import("../generation_settings.zig");
const workbenches = @import("workbenches.zig");
const food = @import("../food.zig");
const food_codec = @import("food.zig");
const gatherers = @import("gatherers.zig");
const gatherer_state = @import("../gatherer_state.zig");
const log_piles = @import("log_piles.zig");
const trees = @import("trees.zig");
const tree_growth = @import("tree_growth.zig");
const tree_cut_orders = @import("tree_cut_orders.zig");
const TreeRecord = @import("../tree_ownership.zig").Record;
pub const WorldTime = @import("../world_clock.zig").Time;
// Version 30 requires a tree section in every saved chunk.
pub const current_write_version: u32 = 30;
pub const minimum_readable_version: u32 = 30;

pub fn supportsVersion(version: u32) bool {
    return minimum_readable_version <= version and version <= current_write_version;
}
pub const Uuid = [16]u8;
pub const Digest = [32]u8;
pub const cell_count = 32768;
pub const chunk_section_header_size = 9;
pub const maximum_metadata_size = cell_count * (23 + 2 + 11) + 5 * chunk_section_header_size + trees.max_payload_size;
pub const max_chunk_record_bytes = 58 + cell_count + maximum_metadata_size;
pub const Error = error{ InvalidFormat, UnsupportedVersion, UnsupportedGenerator, UnsupportedCodec, InvalidMetadata, InvalidDescriptor, ChecksumMismatch, Overflow };
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,
    pub fn take(self: *Reader, n: usize) Error![]const u8 {
        if (n > self.bytes.len - self.pos) return error.InvalidFormat;
        const out = self.bytes[self.pos..][0..n];
        self.pos += n;
        return out;
    }
    pub fn int(self: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try self.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    pub fn done(self: Reader) Error!void {
        if (self.pos != self.bytes.len) return error.InvalidFormat;
    }
};
pub fn put(comptime T: type, bytes: []u8, pos: *usize, value: T) void {
    std.mem.writeInt(T, bytes[pos.*..][0..@sizeOf(T)], value, .little);
    pos.* += @sizeOf(T);
}
pub fn hash(domain: []const u8, parts: []const []const u8) Digest {
    var h = std.crypto.hash.Blake3.init(.{});
    h.update(domain);
    for (parts) |part| h.update(part);
    var out: Digest = undefined;
    h.final(&out);
    return out;
}
pub fn add(a: u64, b: u64) Error!u64 {
    return std.math.add(u64, a, b) catch error.Overflow;
}
pub fn mul(a: u64, b: u64) Error!u64 {
    return std.math.mul(u64, a, b) catch error.Overflow;
}
pub fn native(n: u64) Error!usize {
    return std.math.cast(usize, n) orelse error.Overflow;
}
pub fn range(offset: u64, len: u64, size: u64) Error!void {
    if (offset > size or len > size - offset) return error.InvalidFormat;
}

pub const ChunkView = struct { id: u32, revision: u64, is_unreachable: bool, blocks: []const u8, metadata: []const u8 };
pub const Chunk = struct {
    id: u32,
    revision: u64,
    is_unreachable: bool,
    blocks: []u8,
    metadata: []u8,
    pub fn deinit(self: *Chunk, allocator: std.mem.Allocator) void {
        allocator.free(self.blocks);
        allocator.free(self.metadata);
        self.* = undefined;
    }
    pub fn view(self: Chunk) ChunkView {
        return .{ .id = self.id, .revision = self.revision, .is_unreachable = self.is_unreachable, .blocks = self.blocks, .metadata = self.metadata };
    }
};

/// Terrain and quarry source bytes. Item-only materials use their own codecs.
pub fn validBlockMaterial(material: u8) bool {
    return switch (material) {
        0...6, 8...20, 23...28, trees.trunk_material, 255 => true,
        else => false,
    };
}

const max_food_tick: food.Tick = .at(.{ .milliseconds = std.math.maxInt(u64) });
const FoodChunkContext = struct {
    revision: u64 = std.math.maxInt(u64),
    captured_tick: food.Tick = max_food_tick,
};
const MetadataContext = struct {
    food: FoodChunkContext = .{},
    chunk_id: u32 = 0,
    next_tree_lifetime: ?u64 = null,
};
pub const FoodRow = struct { cell: u16, placed: food.PlacedCrate };
pub const food_chunk_stride = 2 + food_codec.placed_item_size;

fn validateMetadata(blocks: []const u8, metadata: []const u8, dimensions: [3]u32) Error!void {
    _ = try validateMetadataAt(blocks, metadata, dimensions, .{});
}

fn validateMetadataAt(blocks: []const u8, metadata: []const u8, dimensions: [3]u32, context: MetadataContext) Error!?WorldTime {
    if (blocks.len != cell_count or metadata.len > maximum_metadata_size) return error.InvalidMetadata;
    var custom_count: usize = 0;
    var crate_count: usize = 0;
    var tree_blocks: usize = 0;
    var earliest: ?WorldTime = null;
    for (blocks) |b| {
        if (!validBlockMaterial(b) and b != trees.sapling_material) return error.InvalidFormat;
        if (b == 255) custom_count += 1;
        if (b == 28) crate_count += 1;
        if (b == trees.trunk_material or b == trees.leaf_material or b == trees.sapling_material) tree_blocks += 1;
    }
    var found_custom = false;
    var previous: u16 = 0;
    var r: Reader = .{ .bytes = metadata };
    while (r.pos < metadata.len) {
        const kind = try r.int(u16);
        const schema = try r.int(u16);
        const flags = try r.int(u8);
        const length = try r.int(u32);
        if (kind == 0 or kind <= previous or flags != 1 or schema != 1 or kind > trees.kind or length == 0) return error.InvalidMetadata;
        previous = kind;
        var payload: Reader = .{ .bytes = try r.take(length) };
        switch (kind) {
            1 => {
                found_custom = true;
                if (length > 753664) return error.InvalidMetadata;
                for (0..custom_count) |_| {
                    if (try payload.int(u8) != 0) return error.InvalidMetadata;
                    switch (try payload.int(u8)) {
                        0 => {},
                        1 => {
                            for (dimensions) |dim| {
                                const high = try payload.int(u32);
                                if (@as(u64, high) >= @as(u64, dim) * 32) return error.InvalidMetadata;
                            }
                            if (try payload.int(u8) > 3) return error.InvalidMetadata;
                            const len = try payload.int(u32);
                            const section = try payload.int(u32);
                            if (len == 0 or section >= len) return error.InvalidMetadata;
                        },
                        else => return error.InvalidMetadata,
                    }
                }
            },
            2, 3 => {
                const stride: usize = if (kind == 2) 2 else 11;
                if (length % stride != 0 or length / stride > cell_count) return error.InvalidMetadata;
                var seen = @as([cell_count]bool, @splat(false));
                for (0..length / stride) |_| {
                    const index = try payload.int(u16);
                    if (index >= cell_count or seen[index]) return error.InvalidMetadata;
                    seen[index] = true;
                    if (kind == 3) {
                        const event_kind = try payload.int(u8);
                        const token = try payload.int(u64);
                        if (event_kind != 1 and event_kind != 2) return error.InvalidMetadata;
                        if (event_kind == 2 and (blocks[index] != 2 or token == 0)) return error.InvalidMetadata;
                    }
                }
            },
            4 => {
                if (length != crate_count * food_chunk_stride) return error.InvalidMetadata;
                var previous_cell: ?u16 = null;
                for (0..crate_count) |_| {
                    const cell = try payload.int(u16);
                    if (cell >= cell_count or blocks[cell] != 28 or (previous_cell != null and previous_cell.? >= cell)) return error.InvalidMetadata;
                    const placed = food_codec.readPlacedItem(&payload, context.food.captured_tick, context.food.revision) catch return error.InvalidMetadata;
                    if (placed.item.expiry()) |due| if (earliest == null or WorldTime.order(due, earliest.?) == .lt) {
                        earliest = due;
                    };
                    previous_cell = cell;
                }
                crate_count = 0;
            },
            trees.kind => try trees.validate(&payload, blocks, dimensions, context.chunk_id, tree_blocks, context.next_tree_lifetime),
            else => unreachable,
        }
        try payload.done();
    }
    if ((custom_count != 0 and !found_custom) or crate_count != 0 or previous != trees.kind) return error.InvalidMetadata;
    return earliest;
}

const ChunkParts = struct { id: u32, revision: u64, flags: u8, codec: u8, payload: []const u8, metadata: []const u8 };
fn chunkParts(uuid: Uuid, bytes: []const u8) Error!ChunkParts {
    if (bytes.len < 58 or bytes.len > max_chunk_record_bytes) return error.InvalidFormat;
    var r: Reader = .{ .bytes = bytes };
    if (try r.int(u32) != bytes.len) return error.InvalidFormat;
    const id = try r.int(u32);
    const revision = try r.int(u64);
    const flags = try r.int(u8);
    const compression = try r.int(u8);
    if (flags & 0xfe != 0) return error.InvalidFormat;
    if (compression > 1) return error.UnsupportedCodec;
    const length = try r.int(u32);
    if (length > cell_count) return error.InvalidFormat;
    const payload = try r.take(length);
    const metadata_len = try r.int(u32);
    if (metadata_len > maximum_metadata_size) return error.InvalidMetadata;
    const metadata = try r.take(metadata_len);
    const checksum = try r.take(32);
    try r.done();
    const expected = hash("ZGW-CHUNK-1\x00", &.{ &uuid, bytes[0 .. bytes.len - 32] });
    if (!std.mem.eql(u8, &expected, checksum)) return error.ChecksumMismatch;
    return .{ .id = id, .revision = revision, .flags = flags, .codec = compression, .payload = payload, .metadata = metadata };
}
fn validateChunkId(id: u32, dimensions: [3]u32) Error!void {
    const count = try mul(try mul(dimensions[0], dimensions[1]), dimensions[2]);
    if (@as(u64, id) >= count) return error.InvalidFormat;
}
fn expand(parts: ChunkParts, out: []u8) Error!void {
    if (parts.codec == 0) {
        if (parts.payload.len != cell_count) return error.InvalidFormat;
        @memcpy(out, parts.payload);
        return;
    }
    if (parts.payload.len % 2 != 0) return error.InvalidFormat;
    @memset(out, 0);
    var pos: usize = 0;
    var r: Reader = .{ .bytes = parts.payload };
    while (r.pos < r.bytes.len) {
        const value = try r.int(u8);
        const count = try r.int(u8);
        if (count == 0 or count > cell_count - pos) return error.InvalidFormat;
        @memset(out[pos..][0..count], value);
        pos += count;
    }
}
pub fn validateChunkRecord(uuid: Uuid, bytes: []const u8, dimensions: [3]u32) Error!void {
    _ = try validateChunkRecordAt(uuid, bytes, dimensions, max_food_tick);
}
pub fn validateChunkRecordAt(uuid: Uuid, bytes: []const u8, dimensions: [3]u32, captured_tick: food.Tick) Error!?WorldTime {
    return (ChunkCodec{ .dimensions = dimensions }).validateAt(uuid, bytes, captured_tick);
}
pub fn decodeChunk(allocator: std.mem.Allocator, uuid: Uuid, bytes: []const u8, dimensions: [3]u32) !Chunk {
    return (ChunkCodec{ .dimensions = dimensions }).decode(allocator, uuid, bytes);
}
/// Every changed chunk carries the local tree descriptors, even when empty.
pub const ChunkCodec = struct {
    dimensions: [3]u32,

    pub fn validate(self: ChunkCodec, uuid: Uuid, bytes: []const u8) Error!void {
        _ = try self.validateAt(uuid, bytes, max_food_tick);
    }

    pub fn validateAt(self: ChunkCodec, uuid: Uuid, bytes: []const u8, captured_tick: food.Tick) Error!?WorldTime {
        return self.validateSnapshot(uuid, bytes, captured_tick, null);
    }

    pub fn validateSnapshot(self: ChunkCodec, uuid: Uuid, bytes: []const u8, captured_tick: food.Tick, next_tree_lifetime: ?u64) Error!?WorldTime {
        const parts = try chunkParts(uuid, bytes);
        try validateChunkId(parts.id, self.dimensions);
        var blocks: [cell_count]u8 = undefined;
        try expand(parts, &blocks);
        return validateMetadataAt(&blocks, parts.metadata, self.dimensions, .{
            .chunk_id = parts.id,
            .food = .{ .revision = parts.revision, .captured_tick = captured_tick },
            .next_tree_lifetime = next_tree_lifetime,
        });
    }

    pub fn decode(self: ChunkCodec, allocator: std.mem.Allocator, uuid: Uuid, bytes: []const u8) !Chunk {
        const parts = try chunkParts(uuid, bytes);
        try validateChunkId(parts.id, self.dimensions);
        const blocks = try allocator.alloc(u8, cell_count);
        errdefer allocator.free(blocks);
        try expand(parts, blocks);
        _ = try validateMetadataAt(blocks, parts.metadata, self.dimensions, .{ .chunk_id = parts.id, .food = .{ .revision = parts.revision } });
        const metadata = try allocator.dupe(u8, parts.metadata);
        return .{ .id = parts.id, .revision = parts.revision, .is_unreachable = parts.flags == 1, .blocks = blocks, .metadata = metadata };
    }

    pub fn decodeMetadata(self: ChunkCodec, allocator: std.mem.Allocator, chunk: ChunkView) !Metadata {
        try validateChunkId(chunk.id, self.dimensions);
        _ = try validateMetadataAt(chunk.blocks, chunk.metadata, self.dimensions, .{ .chunk_id = chunk.id, .food = .{ .revision = chunk.revision } });
        return importMetadata(allocator, chunk.blocks, chunk.metadata);
    }

    pub fn encode(self: ChunkCodec, allocator: std.mem.Allocator, uuid: Uuid, chunk: ChunkView) ![]u8 {
        try validateChunkId(chunk.id, self.dimensions);
        _ = try validateMetadataAt(chunk.blocks, chunk.metadata, self.dimensions, .{ .chunk_id = chunk.id, .food = .{ .revision = chunk.revision } });
        return encodeChunkPayload(allocator, uuid, chunk);
    }
};

fn encodeChunkPayload(allocator: std.mem.Allocator, uuid: Uuid, chunk: ChunkView) ![]u8 {
    var scratch: [cell_count]u8 = undefined;
    var length: usize = 0;
    var end = chunk.blocks.len;
    while (end > 0 and chunk.blocks[end - 1] == 0) : (end -= 1) {}
    var i: usize = 0;
    var codec: u8 = 1;
    while (i < end) {
        const value = chunk.blocks[i];
        var count: usize = 1;
        while (count < 255 and i + count < end and chunk.blocks[i + count] == value) : (count += 1) {}
        if (length + 2 > cell_count) {
            codec = 0;
            break;
        }
        scratch[length] = value;
        scratch[length + 1] = @intCast(count);
        length += 2;
        i += count;
    }
    const payload = if (codec == 0) chunk.blocks else scratch[0..length];
    const out = try allocator.alloc(u8, 58 + payload.len + chunk.metadata.len);
    errdefer allocator.free(out);
    var p: usize = 0;
    put(u32, out, &p, @intCast(out.len));
    put(u32, out, &p, chunk.id);
    put(u64, out, &p, chunk.revision);
    put(u8, out, &p, @intFromBool(chunk.is_unreachable));
    put(u8, out, &p, codec);
    put(u32, out, &p, @intCast(payload.len));
    @memcpy(out[p..][0..payload.len], payload);
    p += payload.len;
    put(u32, out, &p, @intCast(chunk.metadata.len));
    @memcpy(out[p..][0..chunk.metadata.len], chunk.metadata);
    p += chunk.metadata.len;
    const checksum = hash("ZGW-CHUNK-1\x00", &.{ &uuid, out[0..p] });
    @memcpy(out[p..], &checksum);
    return out;
}

pub const global_size = 14;
pub const global_workbench_version = workbenches.global_version;
pub const global_gatherer_version = 6;
pub const global_tree_version = 7;
pub const gatherer_header_size = 4 + 8 + 4;
pub const global_section_header_size = 1 + 2 + 4;
pub fn validGlobalSize(len: usize) bool {
    if (len < global_size) return false;
    const payload = len - global_size;
    return workbenches.validLength(payload) or
        (payload >= gatherer_header_size and payload <= gatherer_header_size + workbenches.max_bytes + gatherer_state.max_records * gatherers.record_size);
}

pub const GlobalSimulation = struct {
    workbenches: []const u8 = &.{},
    gatherer_records: []const u8 = &.{},
    next_gatherer: u64 = 1,
    piles: log_piles.Snapshot = .{},
    growth: tree_growth.Snapshot = .{},
    cuts: tree_cut_orders.Snapshot = .{},
};

pub fn globalSimulation(bytes: []const u8) Error!GlobalSimulation {
    if (bytes.len < global_size or bytes.len > std.math.maxInt(u32)) return error.InvalidFormat;
    const schema = std.mem.readInt(u16, bytes[0..2], .little);
    if (schema != global_tree_version and !validGlobalSize(bytes.len)) return error.InvalidFormat;
    const payload = bytes[global_size..];
    return switch (schema) {
        2 => if (payload.len == 0) .{} else error.InvalidFormat,
        workbenches.legacy_global_version, workbenches.production_global_version, global_workbench_version => blk: {
            const reader = workbenches.Reader.init(payload) catch return error.InvalidFormat;
            if (reader.schema != schema) return error.InvalidFormat;
            break :blk .{ .workbenches = payload };
        },
        global_gatherer_version, global_tree_version => blk: {
            var reader: Reader = .{ .bytes = payload };
            const workbench_bytes = try reader.int(u32);
            const next_gatherer = try reader.int(u64);
            const count = try reader.int(u32);
            if (next_gatherer <= count or count > gatherer_state.max_records) return error.InvalidFormat;
            const bench_payload = try reader.take(workbench_bytes);
            _ = workbenches.Reader.init(bench_payload) catch return error.InvalidFormat;
            const gatherer_records = try reader.take(@as(usize, count) * gatherers.record_size);
            var simulation: GlobalSimulation = .{ .workbenches = bench_payload, .gatherer_records = gatherer_records, .next_gatherer = next_gatherer };
            if (schema == global_tree_version) {
                if (reader.pos == payload.len) return error.InvalidFormat;
                var previous_kind: u8 = 0;
                while (reader.pos != payload.len) {
                    const kind = try reader.int(u8);
                    const version = try reader.int(u16);
                    const len = try reader.int(u32);
                    if (kind <= previous_kind) return error.InvalidFormat;
                    const section = try reader.take(len);
                    switch (kind) {
                        log_piles.kind => {
                            if (version != log_piles.version) return error.UnsupportedVersion;
                            simulation.piles = try log_piles.snapshot(section);
                        },
                        tree_growth.kind => {
                            if (version != tree_growth.version) return error.UnsupportedVersion;
                            simulation.growth = try tree_growth.snapshot(section);
                        },
                        tree_cut_orders.kind => {
                            if (version != tree_cut_orders.version) return error.UnsupportedVersion;
                            simulation.cuts = try tree_cut_orders.snapshot(section);
                        },
                        else => return error.UnsupportedVersion,
                    }
                    previous_kind = kind;
                }
            } else try reader.done();
            break :blk simulation;
        },
        else => error.UnsupportedVersion,
    };
}
pub fn encodeGlobal(time: WorldTime) [global_size]u8 {
    std.debug.assert(time.isValid());
    var out: [global_size]u8 = undefined;
    var p: usize = 0;
    put(u16, &out, &p, 2);
    put(u64, &out, &p, time.milliseconds);
    put(u32, &out, &p, time.sub_ms_ns);
    return out;
}
pub fn decodeGlobal(bytes: []const u8) Error!WorldTime {
    _ = try globalSimulation(bytes);
    var r: Reader = .{ .bytes = bytes[0..global_size] };
    _ = try r.int(u16);
    const time: WorldTime = .{ .milliseconds = try r.int(u64), .sub_ms_ns = try r.int(u32) };
    if (!time.isValid()) return error.InvalidFormat;
    try r.done();
    return time;
}

test "world clock global schema rejects old ticks and invalid fractional remainders" {
    var bytes = encodeGlobal(.{ .milliseconds = 16, .sub_ms_ns = 666_666 });
    try std.testing.expectEqual(@as(u64, 0), (try decodeGlobal(&bytes)).terrainTick());
    std.mem.writeInt(u32, bytes[10..14], 666_667, .little);
    try std.testing.expectEqual(@as(u64, 1), (try decodeGlobal(&bytes)).terrainTick());
    std.mem.writeInt(u32, bytes[10..14], std.time.ns_per_ms, .little);
    try std.testing.expectError(error.InvalidFormat, decodeGlobal(&bytes));
    std.mem.writeInt(u16, bytes[0..2], 1, .little);
    try std.testing.expectError(error.UnsupportedVersion, decodeGlobal(&bytes));
    try std.testing.expectError(error.InvalidFormat, decodeGlobal(bytes[0..1]));
}
const crafting = @import("../hand_crafting.zig");
pub const player_record_size = 102;
const crate_player_record_size = player_record_size + food_codec.item_size;
pub const Player = struct {
    id: u64,
    feet: [3]f64,
    yaw: f32,
    pitch: f32,
    inventory: ?u8 = null,
    crate: ?food.CrateState = null,
    inventory_revision: u64 = 0,
    craft_generation: u64 = 0,
    craft: ?crafting.Schedule = null,
};
fn validatePlayer(player: Player) Error!void {
    if ((player.inventory == 28) != (player.crate != null)) return error.InvalidFormat;
    if (player.crate != null and player.inventory_revision == std.math.maxInt(u64)) return error.InvalidFormat;
    if (player.craft) |craft| {
        if (player.inventory != @as(?u8, @backingInt(craft.recipe.input())) or player.inventory_revision == std.math.maxInt(u64) or craft.generation == 0 or craft.generation != player.craft_generation or craft.input_revision != player.inventory_revision or !craft.started.isValid() or !craft.deadline.isValid()) return error.InvalidFormat;
        const deadline_ms = std.math.add(u64, craft.started.milliseconds, craft.recipe.durationMilliseconds()) catch return error.InvalidFormat;
        if (craft.deadline.milliseconds != deadline_ms or craft.deadline.sub_ms_ns != craft.started.sub_ms_ns) return error.InvalidFormat;
    }
    for (player.feet) |v| {
        if (!std.math.isFinite(v)) return error.InvalidFormat;
    }
    if (!std.math.isFinite(player.yaw) or !std.math.isFinite(player.pitch)) return error.InvalidFormat;
    // Inventory membership is explicit and independent of terrain placeability.
    if (player.inventory) |material| switch (material) {
        2, 4, 5, 6, 8...14, 16...19, 23...28, 31 => {},
        else => return error.InvalidFormat,
    };
}
pub fn encodePlayer(player: Player) Error![player_record_size]u8 {
    if (player.crate != null) return error.InvalidFormat;
    return encodePlayerPrefix(player);
}

fn encodePlayerPrefix(player: Player) Error![player_record_size]u8 {
    try validatePlayer(player);
    var out: [player_record_size]u8 = undefined;
    var p: usize = 0;
    put(u32, &out, &p, player_record_size);
    put(u16, &out, &p, 1);
    put(u64, &out, &p, player.id);
    for (player.feet) |v| put(u64, &out, &p, @bitCast(v));
    put(u32, &out, &p, @bitCast(player.yaw));
    put(u32, &out, &p, @bitCast(player.pitch));
    put(u16, &out, &p, 2);
    put(u32, &out, &p, player_record_size - 52);
    put(u8, &out, &p, player.inventory orelse 0);
    put(u64, &out, &p, player.inventory_revision);
    put(u64, &out, &p, player.craft_generation);
    put(u8, &out, &p, if (player.craft) |craft| @backingInt(craft.recipe) else 0);
    const craft = player.craft;
    put(u64, &out, &p, if (craft) |v| v.input_revision else 0);
    put(u64, &out, &p, if (craft) |v| v.started.milliseconds else 0);
    put(u32, &out, &p, if (craft) |v| v.started.sub_ms_ns else 0);
    put(u64, &out, &p, if (craft) |v| v.deadline.milliseconds else 0);
    put(u32, &out, &p, if (craft) |v| v.deadline.sub_ms_ns else 0);
    std.debug.assert(p == out.len);
    return out;
}
/// Untouched legacy-equivalent players need no larger record merely to save.
/// Once an item or craft has a generation it must never be omitted/reset.
pub fn encodedPlayerSize(player: Player) usize {
    if (player.crate != null) return crate_player_record_size;
    return if (player.inventory_revision == 0 and player.craft_generation == 0 and player.craft == null) 53 else player_record_size;
}
pub fn writePlayer(player: Player, out: []u8) Error!void {
    return writePlayerAt(player, out, max_food_tick);
}
pub fn writePlayerAt(player: Player, out: []u8, captured_tick: food.Tick) Error!void {
    if (out.len != encodedPlayerSize(player)) return error.InvalidFormat;
    const encoded = try encodePlayerPrefix(player);
    const prefix_len = @min(out.len, encoded.len);
    @memcpy(out[0..prefix_len], encoded[0..prefix_len]);
    if (player.crate) |crate| {
        out[player_record_size..][0..food_codec.item_size].* = food_codec.encodeItem(crate, captured_tick) catch return error.InvalidFormat;
        var pos: usize = 0;
        put(u32, out, &pos, crate_player_record_size);
        pos = 46;
        put(u16, out, &pos, 3);
        put(u32, out, &pos, crate_player_record_size - 52);
    }
    if (out.len == 53) {
        var pos: usize = 0;
        put(u32, out, &pos, 53);
        pos = 46;
        put(u16, out, &pos, 1);
        put(u32, out, &pos, 1);
    }
}

pub fn decodePlayer(bytes: []const u8) Error!Player {
    return decodePlayerAt(bytes, max_food_tick);
}
fn decodePlayerAt(bytes: []const u8, captured_tick: food.Tick) Error!Player {
    var r: Reader = .{ .bytes = bytes };
    if (try r.int(u32) != bytes.len) return error.InvalidFormat;
    if (try r.int(u16) != 1) return error.UnsupportedVersion;
    var out: Player = .{ .id = 0, .feet = undefined, .yaw = 0, .pitch = 0 };
    out.id = try r.int(u64);
    for (&out.feet) |*v| v.* = @bitCast(try r.int(u64));
    out.yaw = @bitCast(try r.int(u32));
    out.pitch = @bitCast(try r.int(u32));
    const inventory_schema = try r.int(u16);
    const inventory_length = try r.int(u32);
    out.inventory = switch (inventory_schema) {
        0 => if (inventory_length == 0) null else return error.InvalidFormat,
        1 => blk: {
            if (inventory_length != 1) return error.InvalidFormat;
            const material = try r.int(u8);
            break :blk if (material == 0) null else material;
        },
        2, 3 => blk: {
            const size: usize = if (inventory_schema == 3) crate_player_record_size else player_record_size;
            if (inventory_length != size - 52) return error.InvalidFormat;
            const material = try r.int(u8);
            out.inventory_revision = try r.int(u64);
            out.craft_generation = try r.int(u64);
            const recipe = try r.int(u8);
            const input_revision = try r.int(u64);
            const started: WorldTime = .{ .milliseconds = try r.int(u64), .sub_ms_ns = try r.int(u32) };
            const deadline: WorldTime = .{ .milliseconds = try r.int(u64), .sub_ms_ns = try r.int(u32) };
            if (recipe == 0) {
                if (input_revision != 0 or started.milliseconds != 0 or started.sub_ms_ns != 0 or deadline.milliseconds != 0 or deadline.sub_ms_ns != 0) return error.InvalidFormat;
            } else {
                const selected = std.enums.fromInt(crafting.Recipe, recipe) orelse return error.InvalidFormat;
                out.craft = .{ .generation = out.craft_generation, .input_revision = input_revision, .recipe = selected, .started = started, .deadline = deadline };
            }
            if (inventory_schema == 3) out.crate = food_codec.readItem(&r, captured_tick) catch return error.InvalidFormat;
            break :blk if (material == 0) null else material;
        },
        else => return error.UnsupportedVersion,
    };
    try r.done();
    try validatePlayer(out);
    return out;
}
pub fn readPlayer(reader: *Reader) Error!Player {
    return readPlayerAt(reader, max_food_tick);
}
pub fn readPlayerAt(reader: *Reader, captured_tick: food.Tick) Error!Player {
    const start = reader.pos;
    const length = try reader.int(u32);
    if (length < 52 or length > crate_player_record_size) return error.InvalidFormat;
    _ = try reader.take(length - 4);
    return decodePlayerAt(reader.bytes[start..reader.pos], captured_tick);
}
pub fn validatePlayers(bytes: []const u8, count: u64) Error!void {
    return validatePlayersAt(bytes, count, max_food_tick);
}
pub fn validatePlayersAt(bytes: []const u8, count: u64, captured_tick: food.Tick) Error!void {
    if (count > bytes.len / 52) return error.InvalidFormat;
    var previous: ?u64 = null;
    var r: Reader = .{ .bytes = bytes };
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        const player = try readPlayerAt(&r, captured_tick);
        if (previous) |id| {
            if (player.id <= id) return error.InvalidFormat;
        }
        previous = player.id;
    }
    try r.done();
}

pub const generator_id = generation_settings.generator_id;
pub const generator_version = generation_settings.generator_version;
pub const maximum_descriptor_size: usize = 4096;
pub const descriptor_fixed_size: usize = 41;
pub const Profile = enum(u8) { natural = 0, flat = 1 };
pub const NaturalSettings = generation_settings.NaturalSettings;
pub const GeneratorSettings = union(Profile) { natural: NaturalSettings, flat };
pub const flat_settings = [_]u8{@backingInt(Profile.flat)};
pub const natural_settings_size: usize = 9;

pub fn encodeNaturalSettings(settings: NaturalSettings) [natural_settings_size]u8 {
    var out: [natural_settings_size]u8 = undefined;
    var p: usize = 0;
    put(u8, &out, &p, @backingInt(Profile.natural));
    put(u8, &out, &p, @intFromBool(settings.beaches));
    // Zero selects the height-scaled climate amplitude; nonzero is in blocks.
    put(u16, &out, &p, settings.climate_displacement);
    put(u8, &out, &p, settings.island_count);
    put(u8, &out, &p, settings.large_deposits_per_resource);
    put(u8, &out, &p, settings.small_deposits_per_resource);
    put(u16, &out, &p, settings.feature_index_capacity);
    return out;
}

pub fn decodeGeneratorSettings(bytes: []const u8) Error!GeneratorSettings {
    if (bytes.len == 0) return error.InvalidDescriptor;
    return switch (bytes[0]) {
        @backingInt(Profile.flat) => if (bytes.len == flat_settings.len) .flat else error.InvalidDescriptor,
        @backingInt(Profile.natural) => blk: {
            if (bytes.len != natural_settings_size) return error.InvalidDescriptor;
            var r: Reader = .{ .bytes = bytes[1..] };
            const beaches = try r.int(u8);
            if (beaches > 1) return error.InvalidDescriptor;
            break :blk .{ .natural = .{
                .beaches = beaches == 1,
                .climate_displacement = try r.int(u16),
                .island_count = try r.int(u8),
                .large_deposits_per_resource = try r.int(u8),
                .small_deposits_per_resource = try r.int(u8),
                .feature_index_capacity = try r.int(u16),
            } };
        },
        else => error.UnsupportedGenerator,
    };
}

pub const Descriptor = struct {
    dimensions: [3]u32,
    generator_id: u16,
    generator_version: u32 = generator_version,
    seed: u64,
    settings: []const u8,
};
pub fn validateDescriptor(d: Descriptor) Error!void {
    if (d.settings.len > maximum_descriptor_size - descriptor_fixed_size) return error.InvalidDescriptor;
    switch (d.generator_id) {
        generator_id => switch (d.generator_version) {
            generator_version => {},
            else => return error.UnsupportedVersion,
        },
        else => return error.UnsupportedGenerator,
    }
    var count: u64 = 1;
    for (d.dimensions) |dim| {
        if (dim < 2 or !std.math.isPowerOfTwo(dim) or dim > std.math.maxInt(u32) / 32) return error.InvalidDescriptor;
        count = try mul(count, dim);
    }
    if (count > 0x100000000) return error.InvalidDescriptor;
    switch (try decodeGeneratorSettings(d.settings)) {
        .flat => {},
        .natural => |settings| settings.validate(d.dimensions) catch return error.InvalidDescriptor,
    }
}

/// Check separately supplied runtime inputs before preparing or starting workers.
pub fn validateRuntimeIdentity(d: Descriptor, dimensions: [3]u32, seed: u64, settings: GeneratorSettings) Error!void {
    try validateDescriptor(d);
    if (!std.mem.eql(u32, &d.dimensions, &dimensions) or d.seed != seed or
        !std.meta.eql(try decodeGeneratorSettings(d.settings), settings)) return error.InvalidDescriptor;
}

pub fn encodeDescriptor(allocator: std.mem.Allocator, d: Descriptor) ![]u8 {
    try validateDescriptor(d);
    const out = try allocator.alloc(u8, descriptor_fixed_size + d.settings.len);
    var p: usize = 0;
    put(u16, out, &p, 1);
    put(u16, out, &p, 1);
    put(u16, out, &p, 32);
    for (d.dimensions) |dim| put(u32, out, &p, dim);
    put(u8, out, &p, 1);
    put(u16, out, &p, d.generator_id);
    put(u32, out, &p, d.generator_version);
    put(u64, out, &p, d.seed);
    put(u32, out, &p, @intCast(d.settings.len));
    @memcpy(out[p..][0..d.settings.len], d.settings);
    p += d.settings.len;
    put(u32, out, &p, 60);
    return out;
}
pub fn decodeDescriptor(bytes: []const u8) Error!Descriptor {
    if (bytes.len > maximum_descriptor_size) return error.InvalidDescriptor;
    var r: Reader = .{ .bytes = bytes };
    if (try r.int(u16) != 1 or try r.int(u16) != 1 or try r.int(u16) != 32) return error.UnsupportedVersion;
    var d: Descriptor = undefined;
    for (&d.dimensions) |*dim| dim.* = try r.int(u32);
    if (try r.int(u8) != 1) return error.InvalidDescriptor;
    d.generator_id = try r.int(u16);
    d.generator_version = try r.int(u32);
    d.seed = try r.int(u64);
    const n = try r.int(u32);
    if (n > maximum_descriptor_size - descriptor_fixed_size) return error.InvalidDescriptor;
    d.settings = try r.take(n);
    if (try r.int(u32) != 60) return error.InvalidDescriptor;
    try r.done();
    try validateDescriptor(d);
    return d;
}

pub const Formation = struct { high_endpoint: [3]u32, direction: u8, length: u32, section: u32 };
pub const CustomRoad = struct { formation: ?Formation = null };
/// Kind 2 is unfinished grass initialization: deadline is a construction
/// lifetime token and is never interpreted as an executable time deadline.
pub const Timer = struct { cell: u16, kind: u8, deadline: u64 };
pub const MetadataView = struct {
    roads: []const CustomRoad = &.{},
    construction: []const u16 = &.{},
    timers: []const Timer = &.{},
    food_crates: []const FoodRow = &.{},
    food_context: FoodChunkContext = .{},
    tree_records: []const TreeRecord = &.{},
};
pub fn encodeMetadata(allocator: std.mem.Allocator, view: MetadataView) ![]u8 {
    if (view.roads.len > cell_count or view.construction.len > cell_count or view.timers.len > cell_count or view.food_crates.len > cell_count) return error.InvalidMetadata;
    var roads_len: usize = 0;
    for (view.roads) |road| {
        roads_len += if (road.formation != null) @as(usize, 23) else 2;
        if (road.formation) |f| {
            if (f.direction > 3 or f.length == 0 or f.section >= f.length) return error.InvalidMetadata;
        }
    }
    var seen = @as([cell_count]bool, @splat(false));
    for (view.construction) |cell| {
        if (cell >= cell_count or seen[cell]) return error.InvalidMetadata;
        seen[cell] = true;
    }
    @memset(&seen, false);
    for (view.timers) |timer| {
        if (timer.cell >= cell_count or seen[timer.cell] or (timer.kind != 1 and timer.kind != 2) or (timer.kind == 2 and timer.deadline == 0)) return error.InvalidMetadata;
        seen[timer.cell] = true;
    }
    const crate_bytes = view.food_crates.len * food_chunk_stride;
    const tree_bytes = try trees.payloadSize(view.tree_records.len);
    const size = roads_len + view.construction.len * 2 + view.timers.len * 11 + crate_bytes +
        @as(usize, if (roads_len > 0) 9 else 0) + @as(usize, if (view.construction.len > 0) 9 else 0) +
        @as(usize, if (view.timers.len > 0) 9 else 0) + @as(usize, if (crate_bytes > 0) 9 else 0) +
        chunk_section_header_size + tree_bytes;
    const out = try allocator.alloc(u8, size);
    errdefer allocator.free(out);
    var p: usize = 0;
    if (roads_len > 0) {
        sectionHeader(out, &p, 1, roads_len);
        for (view.roads) |road| {
            put(u8, out, &p, 0);
            put(u8, out, &p, @intFromBool(road.formation != null));
            if (road.formation) |f| {
                for (f.high_endpoint) |value| put(u32, out, &p, value);
                put(u8, out, &p, f.direction);
                put(u32, out, &p, f.length);
                put(u32, out, &p, f.section);
            }
        }
    }
    if (view.construction.len > 0) {
        sectionHeader(out, &p, 2, view.construction.len * 2);
        for (view.construction) |cell| put(u16, out, &p, cell);
    }
    if (view.timers.len > 0) {
        sectionHeader(out, &p, 3, view.timers.len * 11);
        for (view.timers) |timer| {
            put(u16, out, &p, timer.cell);
            put(u8, out, &p, timer.kind);
            put(u64, out, &p, timer.deadline);
        }
    }
    if (crate_bytes != 0) {
        sectionHeader(out, &p, 4, crate_bytes);
        var previous_cell: ?u16 = null;
        for (view.food_crates) |row| {
            if (row.cell >= cell_count or (previous_cell != null and previous_cell.? >= row.cell)) return error.InvalidMetadata;
            put(u16, out, &p, row.cell);
            out[p..][0..food_codec.placed_item_size].* = food_codec.encodePlacedItem(row.placed, view.food_context.captured_tick, view.food_context.revision) catch return error.InvalidMetadata;
            p += food_codec.placed_item_size;
            previous_cell = row.cell;
        }
    }
    sectionHeader(out, &p, trees.kind, tree_bytes);
    try trees.write(allocator, out, &p, view.tree_records);
    std.debug.assert(p == out.len);
    return out;
}
fn sectionHeader(out: []u8, p: *usize, kind: u16, size: usize) void {
    put(u16, out, p, kind);
    put(u16, out, p, 1);
    put(u8, out, p, 1);
    put(u32, out, p, @intCast(size));
}

pub const empty_metadata = blk: {
    var bytes: [chunk_section_header_size + trees.header_size]u8 = undefined;
    var pos: usize = 0;
    sectionHeader(&bytes, &pos, trees.kind, trees.header_size);
    put(u16, &bytes, &pos, @import("../tree_shapes.zig").version);
    put(u16, &bytes, &pos, 0);
    break :blk bytes;
};

test "chunk codecs roundtrip air, deferred trailing air, raw fallback and corruption" {
    const a = std.testing.allocator;
    const uuid = @as([16]u8, @splat(7));
    var blocks = @as([cell_count]u8, @splat(0));
    const scenarios = [_]usize{ 0, 1, cell_count };
    for (scenarios) |n| {
        @memset(&blocks, 0);
        for (0..n) |i| blocks[i] = @intCast(i % 2 + 1);
        const bytes = try (ChunkCodec{ .dimensions = .{ 32768, 32768, 4 } }).encode(a, uuid, .{ .id = 0xffffffff, .revision = 0xffffffffffffffff, .is_unreachable = true, .blocks = &blocks, .metadata = &empty_metadata });
        defer a.free(bytes);
        try std.testing.expectEqual(@as(u8, if (n == cell_count) 0 else 1), bytes[17]);
        var decoded = try decodeChunk(a, uuid, bytes, .{ 32768, 32768, 4 });
        defer decoded.deinit(a);
        try std.testing.expectEqualSlices(u8, &blocks, decoded.blocks);
        try validateChunkRecord(uuid, bytes, .{ 32768, 32768, 4 });
        bytes[8] ^= 1;
        try std.testing.expectError(error.ChecksumMismatch, validateChunkRecord(uuid, bytes, .{ 32768, 32768, 4 }));
        bytes[8] ^= 1;
        try std.testing.expectError(error.InvalidFormat, validateChunkRecord(uuid, bytes[0 .. bytes.len - 1], .{ 32768, 32768, 4 }));
    }
}
test "metadata validates custom correspondence and independent section identities" {
    const a = std.testing.allocator;
    var blocks = @as([cell_count]u8, @splat(0));
    blocks[9] = 255;
    const bytes = try encodeMetadata(a, .{ .roads = &.{.{}}, .construction = &.{9}, .timers = &.{.{ .cell = 9, .kind = 1, .deadline = 99 }} });
    defer a.free(bytes);
    try validateMetadata(&blocks, bytes, .{ 512, 256, 8 });
    blocks[9] = 0;
    try std.testing.expectError(error.InvalidFormat, validateMetadata(&blocks, bytes, .{ 512, 256, 8 }));
    try std.testing.expectError(error.InvalidMetadata, encodeMetadata(a, .{ .construction = &.{ 9, 9 } }));
    blocks[9] = 255;
    try std.testing.expectError(error.InvalidMetadata, validateMetadata(&blocks, &.{}, .{ 512, 256, 8 }));
}
test "descriptor global and player strict wire roundtrips" {
    const a = std.testing.allocator;
    const d: Descriptor = .{ .dimensions = .{ 512, 256, 8 }, .generator_id = generator_id, .seed = 0, .settings = &flat_settings };
    const bytes = try encodeDescriptor(a, d);
    defer a.free(bytes);
    const decoded = try decodeDescriptor(bytes);
    try std.testing.expectEqual(d.dimensions, decoded.dimensions);
    const global = encodeGlobal(.{ .milliseconds = std.math.maxInt(u64), .sub_ms_ns = 999_999 });
    try std.testing.expectEqual(WorldTime{ .milliseconds = std.math.maxInt(u64), .sub_ms_ns = 999_999 }, try decodeGlobal(&global));
    const player: Player = .{ .id = 8, .feet = .{ -1, 2, 3 }, .yaw = 1, .pitch = 2 };
    const p = try encodePlayer(player);
    const actual = try decodePlayer(&p);
    try std.testing.expectEqual(player, actual);
    try validatePlayers(&p, 1);
    try std.testing.expectError(error.InvalidFormat, validatePlayers(&p, 2));
    try std.testing.expectError(error.InvalidFormat, encodePlayer(.{ .id = 1, .feet = .{ std.math.nan(f64), 0, 0 }, .yaw = 0, .pitch = 0 }));
    try std.testing.expectError(error.Overflow, add(std.math.maxInt(u64), 1));
    try std.testing.expectError(error.Overflow, mul(std.math.maxInt(u64), 12));
    try std.testing.expectError(error.InvalidFormat, range(9, 2, 10));
}

test "generator profiles retain settings seed version and layout" {
    const allocator = std.testing.allocator;
    const automatic_bytes = encodeNaturalSettings(.{});
    const automatic = try decodeGeneratorSettings(&automatic_bytes);
    try std.testing.expectEqual(@as(u16, 0), automatic.natural.climate_displacement);
    try std.testing.expectEqual(@as(u32, 1310), automatic.natural.climateDisplacement(32768));
    const natural = NaturalSettings{
        .beaches = true,
        .climate_displacement = 112,
        .island_count = 10,
        .large_deposits_per_resource = 6,
        .small_deposits_per_resource = 7,
        .feature_index_capacity = 96,
    };
    const natural_bytes = encodeNaturalSettings(natural);
    const fixtures = [_]Descriptor{
        .{ .dimensions = .{ 4, 4, 4 }, .generator_id = generator_id, .seed = 0xfedcba9876543210, .settings = &flat_settings },
        .{ .dimensions = .{ 2048, 1024, 32 }, .generator_id = generator_id, .seed = 0x8877665544332211, .settings = &natural_bytes },
    };
    for (fixtures) |descriptor| {
        const bytes = try encodeDescriptor(allocator, descriptor);
        defer allocator.free(bytes);
        try std.testing.expect(bytes.len <= maximum_descriptor_size);
        const actual = try decodeDescriptor(bytes);
        try std.testing.expectEqualDeep(descriptor, actual);
        try validateRuntimeIdentity(actual, descriptor.dimensions, descriptor.seed, try decodeGeneratorSettings(descriptor.settings));
        try std.testing.expectError(error.InvalidDescriptor, validateRuntimeIdentity(actual, descriptor.dimensions, descriptor.seed +% 1, try decodeGeneratorSettings(descriptor.settings)));
        try std.testing.expectError(error.InvalidDescriptor, validateRuntimeIdentity(actual, .{ 8, 8, 8 }, descriptor.seed, try decodeGeneratorSettings(descriptor.settings)));
        for (0..bytes.len) |length| try std.testing.expectError(error.InvalidFormat, decodeDescriptor(bytes[0..length]));
    }
    try std.testing.expectEqualDeep(GeneratorSettings{ .natural = natural }, try decodeGeneratorSettings(&natural_bytes));
    try std.testing.expectError(error.InvalidDescriptor, validateRuntimeIdentity(fixtures[1], fixtures[1].dimensions, fixtures[1].seed, .{ .natural = .{} }));
    try std.testing.expectError(error.InvalidDescriptor, validateRuntimeIdentity(fixtures[1], fixtures[1].dimensions, fixtures[1].seed, .flat));
}

test "generator descriptors reject legacy unsupported and malformed profile payloads" {
    const allocator = std.testing.allocator;
    var descriptor = Descriptor{ .dimensions = .{ 4, 4, 4 }, .generator_id = generator_id, .seed = 91, .settings = &flat_settings };
    for ([_]u16{ 0, 1, 3, std.math.maxInt(u16) }) |id| {
        descriptor.generator_id = id;
        try std.testing.expectError(error.UnsupportedGenerator, validateDescriptor(descriptor));
    }
    descriptor.generator_id = generator_id;
    for ([_]u32{ 0, 1, 3, std.math.maxInt(u32) }) |version| {
        descriptor.generator_version = version;
        try std.testing.expectError(error.UnsupportedVersion, validateDescriptor(descriptor));
    }
    descriptor.generator_version = generator_version;
    const bytes = try encodeDescriptor(allocator, descriptor);
    defer allocator.free(bytes);
    for ([_]u8{ 0, 1, 3, 255 }) |id| {
        bytes[19] = id;
        try std.testing.expectError(error.UnsupportedGenerator, decodeDescriptor(bytes));
    }
    bytes[19] = generator_id;
    bytes[21] = 1;
    try std.testing.expectError(error.UnsupportedVersion, decodeDescriptor(bytes));
    bytes[21] = generator_version;
    bytes[37] = 255;
    try std.testing.expectError(error.UnsupportedGenerator, decodeDescriptor(bytes));
    bytes[37] = @backingInt(Profile.natural);
    try std.testing.expectError(error.InvalidDescriptor, decodeDescriptor(bytes));

    try std.testing.expectError(error.InvalidDescriptor, decodeGeneratorSettings(&.{}));
    try std.testing.expectError(error.InvalidDescriptor, decodeGeneratorSettings(&.{ @backingInt(Profile.flat), 0 }));
    var natural = encodeNaturalSettings(.{});
    natural[0] = @backingInt(Profile.flat);
    try std.testing.expectError(error.InvalidDescriptor, decodeGeneratorSettings(&natural));
    natural[0] = @backingInt(Profile.natural);
    natural[1] = 2;
    try std.testing.expectError(error.InvalidDescriptor, decodeGeneratorSettings(&natural));
    const invalid = encodeNaturalSettings(.{ .large_deposits_per_resource = 0 });
    try std.testing.expectError(error.InvalidDescriptor, validateDescriptor(.{ .dimensions = .{ 2048, 1024, 32 }, .generator_id = generator_id, .seed = 1, .settings = &invalid }));
    const oversized = @as([maximum_descriptor_size + 1]u8, @splat(0));
    try std.testing.expectError(error.InvalidDescriptor, decodeDescriptor(&oversized));
    const excessive_settings = @as([maximum_descriptor_size - descriptor_fixed_size + 1]u8, @splat(0));
    descriptor.settings = &excessive_settings;
    try std.testing.expectError(error.InvalidDescriptor, validateDescriptor(descriptor));
    for ([_][3]u32{ .{ 1, 2, 2 }, .{ 3, 2, 2 }, .{ 134217728, 2, 2 }, .{ 65536, 65536, 2 } }) |dimensions| {
        descriptor.dimensions = dimensions;
        descriptor.settings = &flat_settings;
        try std.testing.expectError(error.InvalidDescriptor, validateDescriptor(descriptor));
    }
}

test "natural materials persist as blocks while foliage and deeprock remain outside inventory" {
    const allocator = std.testing.allocator;
    const uuid = @as([16]u8, @splat(42));
    var blocks = @as([cell_count]u8, @splat(0));
    for (16..21) |material| blocks[material] = @intCast(material);
    const encoded = try (ChunkCodec{ .dimensions = .{ 4, 4, 4 } }).encode(allocator, uuid, .{ .id = 1, .revision = 3, .is_unreachable = false, .blocks = &blocks, .metadata = &empty_metadata });
    defer allocator.free(encoded);
    var restored = try decodeChunk(allocator, uuid, encoded, .{ 4, 4, 4 });
    defer restored.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &blocks, restored.blocks);
    for ([_]u8{ 15, 20 }) |material| {
        try std.testing.expectError(error.InvalidFormat, encodePlayer(.{ .id = 1, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0, .inventory = material }));
    }
    for ([_]u8{ 21, 22, 29, 254 }) |material| {
        blocks[0] = material;
        try std.testing.expectError(error.InvalidFormat, (ChunkCodec{ .dimensions = .{ 4, 4, 4 } }).encode(allocator, uuid, .{ .id = 1, .revision = 3, .is_unreachable = false, .blocks = &blocks, .metadata = &empty_metadata }));
    }
    encoded[22] = 22;
    resealChunk(uuid, encoded);
    try std.testing.expectError(error.InvalidFormat, validateChunkRecord(uuid, encoded, .{ 4, 4, 4 }));
    try std.testing.expectError(error.InvalidFormat, decodeChunk(allocator, uuid, encoded, .{ 4, 4, 4 }));
}

fn allocationScenario(a: std.mem.Allocator) !void {
    var blocks = @as([cell_count]u8, @splat(0));
    blocks[0] = 255;
    const metadata = try encodeMetadata(a, .{ .roads = &.{.{}} });
    defer a.free(metadata);
    const bytes = try (ChunkCodec{ .dimensions = .{ 2, 2, 2 } }).encode(a, @as([16]u8, @splat(0)), .{ .id = 0, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = metadata });
    defer a.free(bytes);
    var decoded = try decodeChunk(a, @as([16]u8, @splat(0)), bytes, .{ 1, 1, 1 });
    defer decoded.deinit(a);
    var restored = try decodeMetadata(a, decoded.blocks, decoded.metadata, .{ 2, 2, 2 });
    defer restored.deinit(a);
    const descriptor = try encodeDescriptor(a, .{ .dimensions = .{ 2, 2, 2 }, .generator_id = generator_id, .seed = 0, .settings = &flat_settings });
    defer a.free(descriptor);
}
test "all codec allocation failures release owned buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}

const tree_test_codec: ChunkCodec = .{ .dimensions = .{ 2, 2, 2 } };
const tree_test_uuid: Uuid = @splat(31);
const tree_test_layout = @import("engine").WorldLayout.init(.{ .size_in_chunks = tree_test_codec.dimensions }) catch unreachable;
const tree_test_coords: @import("engine").ChunkCoords = .{ 1, 0, 1 };
const tree_test_record = TreeRecord.generated(.{
    .root = .{ 0, 16, 27 },
    .variant = .{ .shape_id = .broad, .quarter_turns = 0 },
});

fn treeChunkFixture(records: []const TreeRecord) [cell_count]u8 {
    const ownership = @import("../tree_ownership.zig");
    const index = @import("../block_transformations.zig").index;
    var blocks: [cell_count]u8 = @splat(0);
    // Test occupancy can include living wood in a hole in another crown.
    for (records) |record| {
        var cells = ownership.intersect(record.descriptor, &tree_test_layout, tree_test_coords);
        while (cells.next()) |cell| switch (cell.role) {
            .leaf => if (blocks[index(cell.local)] == 0) {
                blocks[index(cell.local)] = trees.leaf_material;
            },
            .trunk => blocks[index(cell.local)] = trees.trunk_material,
            .sapling => blocks[index(cell.local)] = trees.sapling_material,
        };
    }
    return blocks;
}

fn checkTreeChunkRoundTrip(allocator: std.mem.Allocator) !void {
    const index = @import("../block_transformations.zig").index;
    const neighbor = TreeRecord.planted(.{ .root = .{ 62, 16, 31 }, .variant = .{ .shape_id = .compact, .quarter_turns = 3 } }, 149);
    const records = [_]TreeRecord{ tree_test_record, neighbor };
    var blocks = treeChunkFixture(&records);
    const hole = index(.{ 30, 15, 3 });
    const replaced_leaf = index(.{ 31, 15, 3 });
    const neighbor_wood = index(.{ 30, 16, 3 });
    try std.testing.expectEqual(trees.leaf_material, blocks[hole]);
    try std.testing.expectEqual(trees.leaf_material, blocks[replaced_leaf]);
    try std.testing.expectEqual(trees.trunk_material, blocks[neighbor_wood]);
    try std.testing.expectEqual(.leaf, tree_test_record.descriptor.roleAt(tree_test_layout.size_in_blocks, 62, 16, 35).?);
    try std.testing.expectEqual(.leaf, neighbor.descriptor.roleAt(tree_test_layout.size_in_blocks, 62, 15, 35).?);
    blocks[hole] = 0;
    blocks[replaced_leaf] = 9;
    blocks[8] = 28;
    const crate: FoodRow = .{ .cell = 8, .placed = .{ .item = .{ .crate = .{ .units = .init(1) }, .settled_tick = .zero }, .lifetime = 1 } };

    const metadata = try encodeMetadata(allocator, .{
        .timers = &.{.{ .cell = 5, .kind = 1, .deadline = 100 }},
        .food_crates = &.{crate},
        .tree_records = &.{ neighbor, tree_test_record },
    });
    defer allocator.free(metadata);
    const view: ChunkView = .{
        .id = tree_test_layout.encodeChunkCoords(tree_test_coords),
        .revision = 7,
        .is_unreachable = false,
        .blocks = &blocks,
        .metadata = metadata,
    };
    const record = try tree_test_codec.encode(allocator, tree_test_uuid, view);
    defer allocator.free(record);
    try tree_test_codec.validate(tree_test_uuid, record);
    var decoded = try tree_test_codec.decode(allocator, tree_test_uuid, record);
    defer decoded.deinit(allocator);
    var restored = try tree_test_codec.decodeMetadata(allocator, decoded.view());
    defer restored.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &blocks, decoded.blocks);
    try std.testing.expectEqualDeep(&records, restored.tree_records);
    try std.testing.expectEqual(@as(usize, 1), restored.timers.len);
    try std.testing.expectEqualDeep(crate, restored.food_crates[0]);
}

test "tree chunk codec preserves edited shared crowns and cleans up on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkTreeChunkRoundTrip, .{});
}

fn checkInvalidTreeChunk(chunk: ChunkView, expected: Error) !void {
    const allocator = std.testing.allocator;
    try std.testing.expectError(expected, tree_test_codec.encode(allocator, tree_test_uuid, chunk));
    // Frame the malformed payload with a valid checksum so decoding must
    // reject the records and occupancy themselves.
    const bytes = try encodeChunkPayload(allocator, tree_test_uuid, chunk);
    defer allocator.free(bytes);
    try std.testing.expectError(expected, tree_test_codec.validate(tree_test_uuid, bytes));
    try std.testing.expectError(expected, tree_test_codec.decode(allocator, tree_test_uuid, bytes));
}

test "tree chunk codec rejects malformed records, geometry and living occupancy" {
    const allocator = std.testing.allocator;
    var blocks = treeChunkFixture(&.{tree_test_record});
    const metadata = try encodeMetadata(allocator, .{ .tree_records = &.{tree_test_record} });
    defer allocator.free(metadata);
    var chunk: ChunkView = .{
        .id = tree_test_layout.encodeChunkCoords(tree_test_coords),
        .revision = 2,
        .is_unreachable = false,
        .blocks = &blocks,
        .metadata = metadata,
    };
    const row = chunk_section_header_size + trees.header_size;
    for ([_]struct { offset: usize, value: u8 }{
        .{ .offset = chunk_section_header_size, .value = 2 }, // Unsupported catalog.
        .{ .offset = chunk_section_header_size + 2, .value = 2 }, // Count/length mismatch.
        .{ .offset = chunk_section_header_size + 3, .value = 255 }, // Count above the geometric bound.
        .{ .offset = row, .value = 64 }, // Noncanonical X despite wrapping.
        .{ .offset = row + 4, .value = 0 }, // Incomplete shape at finite Y.
        .{ .offset = row + 8, .value = 0 }, // Root lacks a support cell.
        .{ .offset = row + 12, .value = 255 }, // Unknown shape.
        .{ .offset = row + 12, .value = 1 }, // A generated lifetime cannot be juvenile.
        .{ .offset = row + 13, .value = 4 }, // Invalid quarter-turn.
    }) |edit| {
        const original = metadata[edit.offset];
        metadata[edit.offset] = edit.value;
        try checkInvalidTreeChunk(chunk, error.InvalidMetadata);
        metadata[edit.offset] = original;
    }

    const duplicate = try encodeMetadata(allocator, .{ .tree_records = &.{ tree_test_record, TreeRecord.planted(tree_test_record.descriptor, 48) } });
    defer allocator.free(duplicate);
    chunk.metadata = duplicate;
    try checkInvalidTreeChunk(chunk, error.InvalidMetadata);

    chunk.metadata = metadata;
    const branch = @import("../block_transformations.zig").index(.{ 31, 16, 0 });
    try std.testing.expectEqual(trees.trunk_material, blocks[branch]);
    blocks[branch] = 9;
    try checkInvalidTreeChunk(chunk, error.InvalidMetadata);
    blocks[branch] = trees.trunk_material;
    for ([_]u8{ trees.trunk_material, trees.leaf_material, trees.sapling_material }) |material| {
        blocks[0] = material;
        try checkInvalidTreeChunk(chunk, error.InvalidMetadata);
        blocks[0] = 0;
    }

    // The remote branch and another tree's stem cannot both own the seam cell.
    const conflicting = TreeRecord.planted(.{ .root = .{ 63, 16, 31 }, .variant = .{ .shape_id = .compact, .quarter_turns = 0 } }, 90);
    const overlapping = [_]TreeRecord{ tree_test_record, conflicting };
    const overlapping_metadata = try encodeMetadata(allocator, .{ .tree_records = &overlapping });
    defer allocator.free(overlapping_metadata);
    const overlapping_blocks = treeChunkFixture(&overlapping);
    chunk.metadata = overlapping_metadata;
    chunk.blocks = &overlapping_blocks;
    try checkInvalidTreeChunk(chunk, error.InvalidMetadata);

    // A broad crown's box reaches the seam corner but has no cell in it.
    var corner = tree_test_record;
    corner.descriptor.root = .{ 2, 29, 29 };
    const corner_metadata = try encodeMetadata(allocator, .{ .tree_records = &.{corner} });
    defer allocator.free(corner_metadata);
    const air: [cell_count]u8 = @splat(0);
    chunk.metadata = corner_metadata;
    chunk.blocks = &air;
    chunk.id = tree_test_layout.encodeChunkId(1, 1, 1);
    try checkInvalidTreeChunk(chunk, error.InvalidMetadata);
}

test "tree chunk codec accepts a planted sapling in a leaf hole and verifies its cell and soil" {
    const a = std.testing.allocator;
    const index = @import("../block_transformations.zig").index;
    const sapling = TreeRecord.planted(.{ .root = .{ 63, 15, 35 }, .variant = .{ .shape_id = .sapling, .quarter_turns = 3 } }, 2);
    const records = [_]TreeRecord{ tree_test_record, sapling };
    const root = index(.{ 31, 15, 3 });
    const floor = index(.{ 31, 15, 2 });
    const hole = index(.{ 30, 15, 3 });
    var blocks = treeChunkFixture(&records);
    try std.testing.expectEqual(.leaf, tree_test_record.descriptor.roleAt(tree_test_layout.size_in_blocks, 63, 15, 35).?);
    try std.testing.expectEqual(trees.sapling_material, blocks[root]);
    try std.testing.expect(!validBlockMaterial(trees.sapling_material));
    blocks[floor] = 2;
    blocks[hole] = 0;
    const metadata = try encodeMetadata(a, .{ .tree_records = &records });
    defer a.free(metadata);
    const view: ChunkView = .{
        .id = tree_test_layout.encodeChunkCoords(tree_test_coords),
        .revision = 1,
        .is_unreachable = false,
        .blocks = &blocks,
        .metadata = metadata,
    };
    const bytes = try tree_test_codec.encode(a, tree_test_uuid, view);
    defer a.free(bytes);
    var decoded = try tree_test_codec.decode(a, tree_test_uuid, bytes);
    defer decoded.deinit(a);
    try std.testing.expectEqualSlices(u8, &blocks, decoded.blocks);
    var restored = try tree_test_codec.decodeMetadata(a, decoded.view());
    defer restored.deinit(a);
    try std.testing.expectEqualDeep(&records, restored.tree_records);
    blocks[root] = trees.leaf_material;
    try checkInvalidTreeChunk(view, error.InvalidMetadata);
    blocks[root] = trees.sapling_material;
    blocks[floor] = 3;
    try checkInvalidTreeChunk(view, error.InvalidMetadata);
}

test "tree chunk codec requires an explicit empty image" {
    const allocator = std.testing.allocator;
    var blocks: [cell_count]u8 = @splat(0);
    var chunk: ChunkView = .{ .id = 0, .revision = 3, .is_unreachable = false, .blocks = &blocks, .metadata = &.{} };
    try checkInvalidTreeChunk(chunk, error.InvalidMetadata);
    const empty = try encodeMetadata(allocator, .{});
    defer allocator.free(empty);
    try std.testing.expectEqualSlices(u8, &empty_metadata, empty);
    chunk.metadata = empty;
    const record = try tree_test_codec.encode(allocator, tree_test_uuid, chunk);
    defer allocator.free(record);
    try validateChunkRecord(tree_test_uuid, record, tree_test_codec.dimensions);
    var decoded = try tree_test_codec.decode(allocator, tree_test_uuid, record);
    defer decoded.deinit(allocator);
    var metadata = try tree_test_codec.decodeMetadata(allocator, decoded.view());
    defer metadata.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), metadata.tree_records.len);
    blocks[0] = trees.leaf_material;
    try checkInvalidTreeChunk(chunk, error.InvalidMetadata);
    blocks[0] = trees.trunk_material;
    try checkInvalidTreeChunk(chunk, error.InvalidMetadata);
}

test "tree chunk codec retains a descriptor when every local crown cell was trimmed" {
    const allocator = std.testing.allocator;
    var trimmed = tree_test_record;
    trimmed.descriptor.root[2] = 24; // The branch stays below the remote chunk.
    const metadata = try encodeMetadata(allocator, .{ .tree_records = &.{trimmed} });
    defer allocator.free(metadata);
    const air: [cell_count]u8 = @splat(0);
    const bytes = try tree_test_codec.encode(allocator, tree_test_uuid, .{
        .id = tree_test_layout.encodeChunkCoords(tree_test_coords),
        .revision = 4,
        .is_unreachable = false,
        .blocks = &air,
        .metadata = metadata,
    });
    defer allocator.free(bytes);
    try std.testing.expectEqual(58 + metadata.len, bytes.len);
    var decoded = try tree_test_codec.decode(allocator, tree_test_uuid, bytes);
    defer decoded.deinit(allocator);
    var restored = try tree_test_codec.decodeMetadata(allocator, decoded.view());
    defer restored.deinit(allocator);
    try std.testing.expectEqualDeep(&.{trimmed}, restored.tree_records);
}

pub const Metadata = struct {
    roads: []CustomRoad,
    construction: []u16,
    timers: []Timer,
    food_crates: []FoodRow = &.{},
    tree_records: []TreeRecord = &.{},
    pub fn deinit(self: *Metadata, allocator: std.mem.Allocator) void {
        allocator.free(self.roads);
        allocator.free(self.construction);
        allocator.free(self.timers);
        allocator.free(self.food_crates);
        allocator.free(self.tree_records);
        self.* = undefined;
    }
};
fn decodeMetadata(allocator: std.mem.Allocator, blocks: []const u8, bytes: []const u8, dimensions: [3]u32) !Metadata {
    try validateMetadata(blocks, bytes, dimensions);
    return importMetadata(allocator, blocks, bytes);
}

fn importMetadata(allocator: std.mem.Allocator, blocks: []const u8, bytes: []const u8) !Metadata {
    var road_bytes: []const u8 = &.{};
    var construction_bytes: []const u8 = &.{};
    var timer_bytes: []const u8 = &.{};
    var food_bytes: []const u8 = &.{};
    var tree_bytes: []const u8 = &.{};
    var r: Reader = .{ .bytes = bytes };
    while (r.pos < bytes.len) {
        const kind = try r.int(u16);
        _ = try r.take(3);
        const n = try r.int(u32);
        const payload = try r.take(n);
        switch (kind) {
            1 => road_bytes = payload,
            2 => construction_bytes = payload,
            3 => timer_bytes = payload,
            4 => food_bytes = payload,
            trees.kind => tree_bytes = payload,
            else => unreachable,
        }
    }
    var count: usize = 0;
    for (blocks) |b| {
        if (b == 255) count += 1;
    }
    const roads = try allocator.alloc(CustomRoad, count);
    errdefer allocator.free(roads);
    const construction = try allocator.alloc(u16, construction_bytes.len / 2);
    errdefer allocator.free(construction);
    const timers = try allocator.alloc(Timer, timer_bytes.len / 11);
    errdefer allocator.free(timers);
    const food_crates = try allocator.alloc(FoodRow, food_bytes.len / food_chunk_stride);
    errdefer allocator.free(food_crates);
    r = .{ .bytes = road_bytes };
    for (roads) |*road| {
        _ = try r.int(u8);
        const formed = try r.int(u8);
        road.* = .{};
        if (formed == 1) {
            var f: Formation = undefined;
            for (&f.high_endpoint) |*value| value.* = try r.int(u32);
            f.direction = try r.int(u8);
            f.length = try r.int(u32);
            f.section = try r.int(u32);
            road.formation = f;
        }
    }
    r = .{ .bytes = construction_bytes };
    for (construction) |*cell| cell.* = try r.int(u16);
    r = .{ .bytes = timer_bytes };
    for (timers) |*timer| timer.* = .{ .cell = try r.int(u16), .kind = try r.int(u8), .deadline = try r.int(u64) };
    r = .{ .bytes = food_bytes };
    for (food_crates) |*row| row.* = .{
        .cell = try r.int(u16),
        .placed = food_codec.readPlacedItem(&r, max_food_tick, std.math.maxInt(u64)) catch return error.InvalidMetadata,
    };
    const tree_records = try trees.decode(allocator, tree_bytes);
    return .{ .roads = roads, .construction = construction, .timers = timers, .food_crates = food_crates, .tree_records = tree_records };
}

test "exact air record framing and hash domain binds world identity" {
    const a = std.testing.allocator;
    const uuid = @as([16]u8, @splat(0));
    const blocks = @as([cell_count]u8, @splat(0));
    const record = try (ChunkCodec{ .dimensions = .{ 32768, 32768, 4 } }).encode(a, uuid, .{ .id = 0x78563412, .revision = 0x0807060504030201, .is_unreachable = false, .blocks = &blocks, .metadata = &empty_metadata });
    defer a.free(record);
    try std.testing.expectEqual(@as(usize, 71), record.len);
    try std.testing.expectEqualSlices(u8, &.{ 71, 0, 0, 0, 0x12, 0x34, 0x56, 0x78, 1, 2, 3, 4, 5, 6, 7, 8, 0, 1, 0, 0, 0, 0, 13, 0, 0, 0 }, record[0..26]);
    try std.testing.expectError(error.ChecksumMismatch, validateChunkRecord(@as([16]u8, @splat(1)), record, .{ 512, 256, 8 }));
    const wrong = hash("ZGW-CHUNK-1", &.{ &uuid, record[0..39] });
    try std.testing.expect(!std.mem.eql(u8, &wrong, record[39..]));
}
test "metadata sections reject unknown flags schemas duplicates and truncation" {
    var blocks = @as([cell_count]u8, @splat(0));
    for ([_]u16{ 0, 4, 65535 }) |kind| {
        var bytes: [11]u8 = undefined;
        var p: usize = 0;
        sectionHeader(&bytes, &p, kind, 2);
        put(u16, &bytes, &p, 0);
        try std.testing.expectError(error.InvalidMetadata, validateMetadata(&blocks, &bytes, .{ 2, 2, 2 }));
    }
    const a = std.testing.allocator;
    const bytes = try encodeMetadata(a, .{ .construction = &.{ 0, 32767 } });
    defer a.free(bytes);
    for ([_]usize{ 2, 4 }) |index| {
        bytes[index] = 0;
        try std.testing.expectError(error.InvalidMetadata, validateMetadata(&blocks, bytes, .{ 2, 2, 2 }));
        bytes[index] = 1;
    }
    try std.testing.expectError(error.InvalidFormat, validateMetadata(&blocks, bytes[0 .. bytes.len - 1], .{ 2, 2, 2 }));
    bytes[9] = 0xff;
    bytes[10] = 0xff;
    try std.testing.expectError(error.InvalidMetadata, validateMetadata(&blocks, bytes, .{ 2, 2, 2 }));
}

fn resealChunk(uuid: Uuid, bytes: []u8) void {
    const digest = hash("ZGW-CHUNK-1\x00", &.{ &uuid, bytes[0 .. bytes.len - 32] });
    @memcpy(bytes[bytes.len - 32 ..], &digest);
}
test "structurally invalid RLE is rejected even with matching checksum" {
    const a = std.testing.allocator;
    const uuid = @as([16]u8, @splat(0));
    var blocks = @as([cell_count]u8, @splat(0));
    blocks[0] = 1;
    const bytes = try (ChunkCodec{ .dimensions = .{ 2, 2, 2 } }).encode(a, uuid, .{ .id = 0, .revision = 0, .is_unreachable = false, .blocks = &blocks, .metadata = &empty_metadata });
    defer a.free(bytes);
    bytes[23] = 0;
    resealChunk(uuid, bytes);
    try std.testing.expectError(error.InvalidFormat, validateChunkRecord(uuid, bytes, .{ 2, 2, 2 }));
    bytes[23] = 1;
    bytes[17] = 2;
    resealChunk(uuid, bytes);
    try std.testing.expectError(error.UnsupportedCodec, validateChunkRecord(uuid, bytes, .{ 2, 2, 2 }));
    bytes[17] = 1;
    bytes[16] = 2;
    resealChunk(uuid, bytes);
    try std.testing.expectError(error.InvalidFormat, validateChunkRecord(uuid, bytes, .{ 2, 2, 2 }));
    bytes[16] = 0;
    bytes[18] = 1;
    resealChunk(uuid, bytes);
    try std.testing.expectError(error.InvalidFormat, validateChunkRecord(uuid, bytes, .{ 2, 2, 2 }));
}
test "all metadata sections may reach independent bounds and full wire record cap" {
    const a = std.testing.allocator;
    const roads = try a.alloc(CustomRoad, cell_count);
    defer a.free(roads);
    const construction = try a.alloc(u16, cell_count);
    defer a.free(construction);
    const timers = try a.alloc(Timer, cell_count);
    defer a.free(timers);
    for (0..cell_count) |i| {
        roads[i] = .{ .formation = .{ .high_endpoint = .{ 63, 63, 63 }, .direction = 3, .length = 32768, .section = @intCast(i) } };
        construction[i] = @intCast(i);
        timers[i] = .{ .cell = @intCast(i), .kind = 1, .deadline = std.math.maxInt(u64) };
    }
    const metadata = try encodeMetadata(a, .{ .roads = roads, .construction = construction, .timers = timers });
    defer a.free(metadata);
    try std.testing.expect(metadata.len <= maximum_metadata_size);
    const blocks = @as([cell_count]u8, @splat(255));
    try validateMetadata(&blocks, metadata, .{ 2, 2, 2 });
    var decoded = try decodeMetadata(a, &blocks, metadata, .{ 2, 2, 2 });
    defer decoded.deinit(a);
    try std.testing.expectEqual(@as(usize, cell_count), decoded.roads.len);
    try std.testing.expectEqualDeep(roads[32767], decoded.roads[32767]);
    // Raw repeated custom bytes are legal input even though our encoder would use RLE.
    const bytes = try a.alloc(u8, 58 + cell_count + metadata.len);
    defer a.free(bytes);
    var p: usize = 0;
    put(u32, bytes, &p, @intCast(bytes.len));
    put(u32, bytes, &p, 0);
    put(u64, bytes, &p, 1);
    put(u8, bytes, &p, 0);
    put(u8, bytes, &p, 0);
    put(u32, bytes, &p, cell_count);
    @memcpy(bytes[p..][0..cell_count], &blocks);
    p += cell_count;
    put(u32, bytes, &p, @intCast(metadata.len));
    @memcpy(bytes[p..][0..metadata.len], metadata);
    resealChunk(@as([16]u8, @splat(0)), bytes);
    try validateChunkRecord(@as([16]u8, @splat(0)), bytes, .{ 2, 2, 2 });
    metadata[11] = 64;
    try std.testing.expectError(error.InvalidMetadata, validateMetadata(&blocks, metadata, .{ 2, 2, 2 }));
}

test "inventory schema roundtrips all carried materials and migrates legacy empty players" {
    for ([_]?u8{ null, 2, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14, 16, 17, 18, 19, 23, 24, 25, 26, 27, 31 }) |material| {
        const player: Player = .{ .id = 4, .feet = .{ 1, 2, 3 }, .yaw = 0.5, .pitch = 0.25, .inventory = material };
        const encoded = try encodePlayer(player);
        try std.testing.expectEqualDeep(player, try decodePlayer(&encoded));
        try validatePlayers(&encoded, 1);
    }
    const encoded = try encodePlayer(.{ .id = 1, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
    var legacy = encoded[0..52].*;
    var offset: usize = 0;
    put(u32, &legacy, &offset, 52);
    offset = 46;
    put(u16, &legacy, &offset, 0);
    put(u32, &legacy, &offset, 0);
    try std.testing.expectEqual(null, (try decodePlayer(&legacy)).inventory);
    try validatePlayers(&legacy, 1);
    var invalid = encoded;
    invalid[46] = 4;
    try std.testing.expectError(error.UnsupportedVersion, decodePlayer(&invalid));
    for ([_]u8{ 0, 1, 3, 7, 15, 20, 21, 22, 28, 29, 30, 254, 255 }) |material| {
        var player: Player = .{ .id = 1, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0, .inventory = material };
        try std.testing.expectError(error.InvalidFormat, encodePlayer(player));
        if (material == 0) {
            player.inventory = null;
            try std.testing.expectEqualDeep(player, try decodePlayer(&encoded));
            continue;
        }
        invalid = encoded;
        invalid[52] = material;
        try std.testing.expectError(error.InvalidFormat, decodePlayer(&invalid));
        try std.testing.expectError(error.InvalidFormat, validatePlayers(&invalid, 1));
    }
    invalid = encoded;
    invalid[48] = 2;
    try std.testing.expectError(error.InvalidFormat, decodePlayer(&invalid));
    try std.testing.expectError(error.InvalidFormat, decodePlayer(encoded[0..52]));
    try std.testing.expectError(error.InvalidFormat, validatePlayers(&encoded, std.math.maxInt(u64)));
}

test "initialization markers persist only on bare soil with a live token" {
    const a = std.testing.allocator;
    var blocks: [cell_count]u8 = @splat(0);
    blocks[9] = 2;
    const metadata = try encodeMetadata(a, .{ .timers = &.{.{ .cell = 9, .kind = 2, .deadline = 7 }} });
    defer a.free(metadata);
    try validateMetadata(&blocks, metadata, .{ 4, 4, 4 });
    var decoded = try decodeMetadata(a, &blocks, metadata, .{ 4, 4, 4 });
    defer decoded.deinit(a);
    try std.testing.expectEqual(@as(u8, 2), decoded.timers[0].kind);
    try std.testing.expectEqual(@as(u64, 7), decoded.timers[0].deadline);
    blocks[9] = 3;
    try std.testing.expectError(error.InvalidMetadata, validateMetadata(&blocks, metadata, .{ 4, 4, 4 }));
    try std.testing.expectError(error.InvalidMetadata, encodeMetadata(a, .{ .timers = &.{.{ .cell = 9, .kind = 2, .deadline = 0 }} }));
    try std.testing.expectError(error.InvalidMetadata, encodeMetadata(a, .{ .timers = &.{.{ .cell = 9, .kind = 0, .deadline = 7 }} }));
    try std.testing.expect(!validBlockMaterial(7));
}

test "food crate container schemas enforce material, amount, cut and placement lifetime" {
    const allocator = std.testing.allocator;
    const uuid: Uuid = @splat(0);
    const dimensions = [3]u32{ 2, 2, 2 };
    const tick: food.Tick = .at(.{ .milliseconds = 30_000 });
    const item: food.CrateState = .{ .crate = .{ .units = .init(79) }, .settled_tick = tick };
    const player: Player = .{ .id = 1, .feet = @splat(0), .yaw = 0, .pitch = 0, .inventory = 28, .inventory_revision = 1, .crate = item };
    var hand: [crate_player_record_size]u8 = undefined;
    try std.testing.expectError(error.InvalidFormat, writePlayerAt(player, &hand, .zero));
    try writePlayerAt(player, &hand, tick);
    try validatePlayersAt(&hand, 1, tick);
    try std.testing.expectError(error.InvalidFormat, validatePlayersAt(&hand, 1, .zero));
    try std.testing.expectEqualDeep(player, try decodePlayer(&hand));
    hand[52] = 27;
    try std.testing.expectError(error.InvalidFormat, decodePlayer(&hand));

    var blocks: [cell_count]u8 = @splat(0);
    blocks[20] = 28;
    const row: FoodRow = .{ .cell = 20, .placed = .{ .item = item, .lifetime = 2 } };
    const metadata = try encodeMetadata(allocator, .{ .food_crates = &.{row} });
    defer allocator.free(metadata);
    var chunk: ChunkView = .{ .id = 0, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = metadata };
    try std.testing.expectError(error.InvalidMetadata, (ChunkCodec{ .dimensions = dimensions }).encode(allocator, uuid, chunk));
    chunk.revision = 2;
    const encoded = try (ChunkCodec{ .dimensions = dimensions }).encode(allocator, uuid, chunk);
    defer allocator.free(encoded);
    try std.testing.expectError(error.InvalidMetadata, validateChunkRecordAt(uuid, encoded, dimensions, .zero));
    try std.testing.expectEqualDeep(item.expiry(), try validateChunkRecordAt(uuid, encoded, dimensions, tick));
    var decoded = try decodeMetadata(allocator, &blocks, metadata, dimensions);
    defer decoded.deinit(allocator);
    try std.testing.expectEqualDeep(row, decoded.food_crates[0]);
    blocks[20] = 27;
    try std.testing.expectError(error.InvalidMetadata, (ChunkCodec{ .dimensions = dimensions }).encode(allocator, uuid, chunk));
    blocks[20] = 28;
    chunk.metadata = &empty_metadata;
    try std.testing.expectError(error.InvalidMetadata, (ChunkCodec{ .dimensions = dimensions }).encode(allocator, uuid, chunk));
}

test "hand craft player wire preserves exact schedules rejects malformed fields and reads mixed legacy records" {
    const recipe_offset = 69;
    const player: Player = .{ .id = 1, .feet = .{ 1, 2, 3 }, .yaw = 1, .pitch = 0, .inventory = 9, .inventory_revision = 7, .craft_generation = 4, .craft = .{ .generation = 4, .input_revision = 7, .recipe = .toolbox, .started = .{ .milliseconds = 123, .sub_ms_ns = 999_999 }, .deadline = .{ .milliseconds = 20_123, .sub_ms_ns = 999_999 } } };
    const encoded = try encodePlayer(player);
    try std.testing.expectEqualDeep(player, try decodePlayer(&encoded));
    for ([_]usize{ recipe_offset, 70, 94 }) |offset| {
        var invalid = encoded;
        invalid[offset] ^= 0x80;
        try std.testing.expectError(error.InvalidFormat, decodePlayer(&invalid));
    }
    var wrong_input = player;
    wrong_input.inventory = 10;
    try std.testing.expectError(error.InvalidFormat, encodePlayer(wrong_input));
    var wrong_generation = player;
    wrong_generation.craft.?.generation -= 1;
    try std.testing.expectError(error.InvalidFormat, encodePlayer(wrong_generation));
    var legacy: [53]u8 = undefined;
    try writePlayer(.{ .id = 2, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0, .inventory = 9 }, &legacy);
    const restored_legacy = try decodePlayer(&legacy);
    try std.testing.expectEqual(@as(u64, 0), restored_legacy.inventory_revision);
    try std.testing.expectEqual(null, restored_legacy.craft);
    var mixed: [player_record_size + 53]u8 = undefined;
    @memcpy(mixed[0..player_record_size], &encoded);
    @memcpy(mixed[player_record_size..], &legacy);
    try validatePlayers(&mixed, 2);
    var reader: Reader = .{ .bytes = &mixed };
    try std.testing.expectEqualDeep(player, try readPlayer(&reader));
    try std.testing.expectEqualDeep(restored_legacy, try readPlayer(&reader));
    try reader.done();

    var sapling = player;
    sapling.craft.?.recipe = .sapling;
    sapling.craft.?.deadline.milliseconds = 10_123;
    const sapling_encoded = try encodePlayer(sapling);
    try std.testing.expectEqual(@as(u8, 6), sapling_encoded[recipe_offset]);
    try std.testing.expectEqualDeep(sapling, try decodePlayer(&sapling_encoded));
}
