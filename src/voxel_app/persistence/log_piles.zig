//! Packed live records and the lifetime high-water mark, even after retirement.
const std = @import("std");
const format = @import("format.zig");
const pile = @import("../log_pile.zig");
const state = @import("../log_pile_state.zig");

pub const kind = 1;
pub const version = 1;
pub const header_size = 8 + 4;
pub const record_size = 8 + 3 * 4 + 3 + 8;
const no_neighbor = 255;

pub const Snapshot = struct {
    next_id: u64 = 1,
    records: []const u8 = &.{},
};

pub fn snapshot(bytes: []const u8) format.Error!Snapshot {
    var reader: format.Reader = .{ .bytes = bytes };
    const next_id = try reader.int(u64);
    const count = try reader.int(u32);
    const records = bytes[reader.pos..];
    if (records.len % record_size != 0 or count != records.len / record_size or next_id <= count) return error.InvalidFormat;
    return .{ .next_id = next_id, .records = records };
}

pub fn write(out: []u8, pos: *usize, record: pile.Record, size: pile.Cell, time: format.WorldTime) !void {
    try record.validate(size, time.milliseconds);
    format.put(u64, out, pos, record.identity.lifetime);
    for (record.identity.root) |coordinate| format.put(u32, out, pos, coordinate);
    format.put(u8, out, pos, if (record.neighbor) |direction| @backingInt(direction) else no_neighbor);
    format.put(u8, out, pos, record.root_height);
    format.put(u8, out, pos, record.stock);
    format.put(u64, out, pos, record.next_dispatch_ms);
}

pub fn read(reader: *format.Reader, size: pile.Cell, time: format.WorldTime) !pile.Record {
    const lifetime = try reader.int(u64);
    const root: pile.Cell = .{ try reader.int(u32), try reader.int(u32), try reader.int(u32) };
    const direction = try reader.int(u8);
    const record: pile.Record = .{
        .identity = .{ .lifetime = lifetime, .root = root },
        .neighbor = if (direction == no_neighbor) null else std.enums.fromInt(pile.Direction, direction) orelse return error.InvalidPileLayout,
        .root_height = try reader.int(u8),
        .stock = try reader.int(u8),
        .next_dispatch_ms = try reader.int(u64),
    };
    try record.validate(size, time.milliseconds);
    return record;
}

pub fn validate(saved: Snapshot, size: pile.Cell, time: format.WorldTime) !void {
    var reader: format.Reader = .{ .bytes = saved.records };
    var previous_id: u64 = 0;
    while (reader.pos != reader.bytes.len) {
        const record = try read(&reader, size, time);
        const id = record.identity.lifetime;
        if (id <= previous_id or id >= saved.next_id) return error.InvalidPileLifetime;
        previous_id = id;
    }
}

pub fn restore(allocator: std.mem.Allocator, saved: Snapshot, size: pile.Cell, time: format.WorldTime) !state.State {
    var restored = state.State.init(size);
    errdefer restored.deinit(allocator);
    var reader: format.Reader = .{ .bytes = saved.records };
    while (reader.pos != reader.bytes.len) {
        try restored.restoreRecord(allocator, try read(&reader, size, time), time.milliseconds);
    }
    try restored.restoreNextId(saved.next_id);
    return restored;
}

test "log pile restore rejects overlapping claims and frees partial indexes on allocation failure" {
    const a = std.testing.allocator;
    const size: pile.Cell = .{ 128, 128, 128 };
    const time: format.WorldTime = .{ .milliseconds = 400 };
    const first: pile.Record = .{
        .identity = .{ .root = .{ 0, 31, 32 }, .lifetime = 2 },
        .neighbor = .west,
        .root_height = 5,
        .stock = 8,
        .next_dispatch_ms = 1100,
    };
    var second: pile.Record = .{ .identity = .{ .root = .{ 127, 31, 35 }, .lifetime = 4 }, .root_height = 2, .stock = 2 };
    var bytes: [2 * record_size]u8 = undefined;
    var pos: usize = 0;
    try write(&bytes, &pos, first, size, time);
    try write(&bytes, &pos, second, size, time);
    const saved: Snapshot = .{ .next_id = 5, .records = &bytes };
    try std.testing.expectError(error.ConflictingPileClaim, restore(a, saved, size, time));

    second.identity.root[2] += 1;
    pos = record_size;
    try write(&bytes, &pos, second, size, time);
    const Check = struct {
        fn run(allocator: std.mem.Allocator, snapshot_value: Snapshot) !void {
            var restored = try restore(allocator, snapshot_value, size, time);
            defer restored.deinit(allocator);
            try std.testing.expectEqual(first, restored.get(2).?);
            try std.testing.expectEqual(5, restored.next_id);
            try std.testing.expectEqual(first.identity, restored.occupiedAt(.{ 127, 31, 34 }).?);
            try std.testing.expectEqual(4, restored.protectedSupportAt(.{ 127, 31, 35 }).?.lifetime);
        }
    };
    try std.testing.checkAllAllocationFailures(a, Check.run, .{saved});
}
