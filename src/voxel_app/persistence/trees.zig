//! Compact tree descriptors in changed chunk images. Actual foliage comes from
//! the block image, while even an entirely trimmed crown retains its records.
const std = @import("std");
const engine = @import("engine");
const format = @import("format.zig");
const shapes = @import("../tree_shapes.zig");
const ownership = @import("../tree_ownership.zig");
const transformations = @import("../block_transformations.zig");
const chunk_size = @import("../consts.zig").CHUNK_SIZE;

pub const kind = 5;
pub const header_size = 2 + 2; // Catalog version, record count.
pub const record_size = 3 * 4 + 1 + 1 + 8;
// An intersecting root is at most one horizontal radius or height outside
// this chunk. Each canonical root can occur once, including across the seam.
const root_width = chunk_size + 2 * shapes.max_horizontal_radius;
pub const max_records = root_width * root_width * (chunk_size + shapes.max_height - 1);
pub const max_payload_size = header_size + max_records * record_size;
comptime {
    std.debug.assert(max_records <= std.math.maxInt(u16));
}

const BlockType = engine.voxel_chunk.BlockType;
pub const trunk_material: u8 = @backingInt(BlockType.living_trunk);
pub const leaf_material: u8 = @backingInt(BlockType.leaves);
pub const sapling_material: u8 = @backingInt(BlockType.sapling);

pub fn payloadSize(count: usize) format.Error!usize {
    if (count > max_records) return error.InvalidMetadata;
    return header_size + count * record_size;
}

fn countRecords(bytes: *format.Reader) format.Error!usize {
    if (try bytes.int(u16) != shapes.version) return error.InvalidMetadata;
    const count = try bytes.int(u16);
    if (bytes.bytes.len != try payloadSize(count)) return error.InvalidMetadata;
    return count;
}

fn readRecord(bytes: *format.Reader) format.Error!ownership.Record {
    var root: shapes.WorldCell = undefined;
    for (&root) |*coordinate| coordinate.* = try bytes.int(u32);
    const shape_id = std.enums.fromInt(shapes.ShapeId, try bytes.int(u8)) orelse return error.InvalidMetadata;
    const turn = try bytes.int(u8);
    if (turn > 3) return error.InvalidMetadata;
    const lifetime = try bytes.int(u64);
    if (lifetime == 0 and (shape_id == .sapling or shape_id == .young)) return error.InvalidMetadata;
    return .{ .descriptor = .{ .root = root, .variant = .{ .shape_id = shape_id, .quarter_turns = @intCast(turn) } }, .lifetime = lifetime };
}

fn rootLess(_: void, a: ownership.Record, b: ownership.Record) bool {
    return std.mem.order(u32, &a.descriptor.root, &b.descriptor.root) == .lt;
}

pub fn write(allocator: std.mem.Allocator, out: []u8, pos: *usize, records: []const ownership.Record) !void {
    // Freeze borrows immutable authority storage. Sort a temporary copy for
    // deterministic bytes and linear duplicate detection while decoding.
    const copy = if (records.len > 1) try allocator.dupe(ownership.Record, records) else null;
    defer if (copy) |owned| allocator.free(owned);
    if (copy) |owned| std.mem.sort(ownership.Record, owned, {}, rootLess);
    format.put(u16, out, pos, shapes.version);
    format.put(u16, out, pos, @intCast(records.len));
    for (copy orelse records) |record| {
        for (record.descriptor.root) |coordinate| format.put(u32, out, pos, coordinate);
        format.put(u8, out, pos, @backingInt(record.descriptor.variant.shape_id));
        format.put(u8, out, pos, record.descriptor.variant.quarter_turns);
        format.put(u64, out, pos, record.lifetime);
    }
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) ![]ownership.Record {
    var reader: format.Reader = .{ .bytes = bytes };
    const count = try countRecords(&reader);
    const records = try allocator.alloc(ownership.Record, count);
    errdefer allocator.free(records);
    for (records) |*record| record.* = try readRecord(&reader);
    return records;
}

pub fn validate(reader: *format.Reader, blocks: []const u8, dimensions: [3]u32, id: u32, tree_block_count: usize, next_tree_lifetime: ?u64) format.Error!void {
    const count = try countRecords(reader);
    if (count == 0) {
        if (tree_block_count != 0) return error.InvalidMetadata;
        return;
    }
    const layout = engine.WorldLayout.init(.{ .size_in_chunks = dimensions }) catch return error.InvalidMetadata;
    const coords = layout.decodeChunkId(id);
    if (layout.encodeChunkCoords(coords) != id) return error.InvalidMetadata;
    var claimed = std.StaticBitSet(format.cell_count).empty;
    var previous: ?ownership.Record = null;
    for (0..count) |_| {
        const record = try readRecord(reader);
        if (next_tree_lifetime) |next| if (record.lifetime >= next) return error.InvalidMetadata;
        if (previous) |prior| if (!rootLess({}, prior, record)) return error.InvalidMetadata;
        previous = record;
        const support = record.supportCell() orelse return error.InvalidMetadata;
        var intersection = ownership.intersect(record.descriptor, &layout, coords);
        var hit = intersection.next() orelse return error.InvalidMetadata;
        // Both generation and planting leave bare dirt under a living root.
        // A root on the bottom face depends on the chunk below.
        if (record.descriptor.root[2] % chunk_size != 0 and record.rootChunk(&layout) == id) {
            const local: [3]u5 = .{ @truncate(support[0]), @truncate(support[1]), @truncate(support[2]) };
            if (blocks[transformations.index(local)] != @backingInt(BlockType.dirt)) return error.InvalidMetadata;
        }
        while (true) {
            const cell = transformations.index(hit.local);
            switch (hit.role) {
                .trunk, .sapling => {
                    const expected = if (hit.role == .trunk) trunk_material else sapling_material;
                    if (blocks[cell] != expected or claimed.isSet(cell)) return error.InvalidMetadata;
                    claimed.set(cell);
                },
                .leaf => if (blocks[cell] == leaf_material) claimed.set(cell),
            }
            hit = intersection.next() orelse break;
        }
    }
    if (claimed.count() != tree_block_count) return error.InvalidMetadata;
}
