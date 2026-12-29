//! Planted lifetime high-water mark and durable immature tree schedules.
const std = @import("std");
const format = @import("format.zig");
const growth = @import("../tree_growth.zig");
const shapes = @import("../tree_shapes.zig");

pub const kind = 2;
pub const version = 1;
pub const header_size = 2 + 8 + 4;
pub const record_size = 8 + 3 * 4 + 4 + 8 + 4;

pub fn validationScratch(count: usize) usize {
    return if (count > 1) count * @sizeOf(shapes.WorldCell) else 0;
}

pub const Snapshot = struct {
    next_id: growth.Id = 1,
    records: []const u8 = &.{},
};

pub fn snapshot(bytes: []const u8) format.Error!Snapshot {
    var reader: format.Reader = .{ .bytes = bytes };
    if (try reader.int(u16) != shapes.version) return error.UnsupportedVersion;
    const next_id = try reader.int(u64);
    const count = try reader.int(u32);
    const records = bytes[reader.pos..];
    if (count > growth.max_records or next_id <= count or records.len != @as(usize, count) * record_size) return error.InvalidFormat;
    return .{ .next_id = next_id, .records = records };
}

pub fn write(allocator: std.mem.Allocator, out: []u8, pos: *usize, state: *const growth.State, time: format.WorldTime) !void {
    format.put(u16, out, pos, shapes.version);
    format.put(u64, out, pos, state.next_id);
    format.put(u32, out, pos, state.count());
    const ordered = try allocator.alloc(growth.Id, state.count());
    defer allocator.free(ordered);
    var keys = state.records.keyIterator();
    for (ordered) |*id| id.* = keys.next().?.*;
    std.mem.sortUnstable(growth.Id, ordered, {}, std.sort.asc(growth.Id));
    for (ordered) |id| {
        const record = state.get(id).?;
        try record.validate(state.world_size, time);
        format.put(u64, out, pos, id);
        for (record.instance.root) |coordinate| format.put(u32, out, pos, coordinate);
        format.put(u8, out, pos, @backingInt(record.stage));
        format.put(u8, out, pos, @backingInt(record.adult.shape_id));
        format.put(u8, out, pos, record.adult.quarter_turns);
        format.put(u8, out, pos, @intFromBool(record.waiting));
        format.put(u64, out, pos, record.due.milliseconds);
        format.put(u32, out, pos, record.due.sub_ms_ns);
    }
}

const Reader = struct {
    next_id: growth.Id,
    rows: format.Reader,
    previous_id: growth.Id = 0,

    fn init(saved: Snapshot) Reader {
        return .{ .next_id = saved.next_id, .rows = .{ .bytes = saved.records } };
    }

    fn next(self: *Reader, size: shapes.WorldCell, time: format.WorldTime) !?growth.Record {
        if (self.rows.pos == self.rows.bytes.len) return null;
        const id = try self.rows.int(u64);
        if (id <= self.previous_id or id >= self.next_id) return error.InvalidTreeGrowth;
        self.previous_id = id;
        const root: shapes.WorldCell = .{ try self.rows.int(u32), try self.rows.int(u32), try self.rows.int(u32) };
        const stage = std.enums.fromInt(growth.Stage, try self.rows.int(u8)) orelse return error.InvalidTreeGrowth;
        const adult = std.enums.fromInt(shapes.ShapeId, try self.rows.int(u8)) orelse return error.InvalidTreeGrowth;
        const turns = try self.rows.int(u8);
        const waiting = try self.rows.int(u8);
        if (turns > 3 or waiting > 1) return error.InvalidTreeGrowth;
        const due: format.WorldTime = .{ .milliseconds = try self.rows.int(u64), .sub_ms_ns = try self.rows.int(u32) };
        const record: growth.Record = .{
            .instance = .{ .root = root, .lifetime = id },
            .stage = stage,
            .adult = .{ .shape_id = adult, .quarter_turns = @intCast(turns) },
            .due = due,
            .waiting = waiting == 1,
        };
        try record.validate(size, time);
        return record;
    }
};

pub fn validate(allocator: std.mem.Allocator, saved: Snapshot, size: shapes.WorldCell, time: format.WorldTime) !void {
    const count = saved.records.len / record_size;
    if (count <= 1) return validateRows(saved, size, time);
    var reader = Reader.init(saved);
    const roots = try allocator.alloc(shapes.WorldCell, count);
    defer allocator.free(roots);
    for (roots) |*root| root.* = (try reader.next(size, time)).?.instance.root;
    std.mem.sortUnstable(shapes.WorldCell, roots, {}, struct {
        fn less(_: void, a: shapes.WorldCell, b: shapes.WorldCell) bool {
            return std.mem.order(u32, &a, &b) == .lt;
        }
    }.less);
    for (roots[1..], roots[0 .. roots.len - 1]) |root, previous| {
        if (std.mem.eql(u32, &root, &previous)) return error.DuplicateTreeRoot;
    }
}

/// A clock-only commit retains the already validated rows byte for byte,
/// but the timestamps still have to agree with the newly supplied clock.
pub fn validateRows(saved: Snapshot, size: shapes.WorldCell, time: format.WorldTime) !void {
    var reader = Reader.init(saved);
    while (try reader.next(size, time) != null) {}
}

pub fn restore(allocator: std.mem.Allocator, saved: Snapshot, size: shapes.WorldCell, time: format.WorldTime) !growth.State {
    var state = growth.State.init(size);
    errdefer state.deinit(allocator);
    try state.reserve(allocator, @intCast(saved.records.len / record_size));
    var reader = Reader.init(saved);
    while (try reader.next(size, time)) |record| try state.insertRestoredAssumeCapacity(record);
    state.next_id = saved.next_id;
    return state;
}

const test_size: shapes.WorldCell = .{ 128, 128, 128 };
const test_time: format.WorldTime = .{ .milliseconds = 600_002, .sub_ms_ns = 123 };

fn assertRestored(a: std.mem.Allocator, saved: Snapshot, first: growth.Record, second: growth.Record) !void {
    var state = try restore(a, saved, test_size, test_time);
    defer state.deinit(a);
    try std.testing.expectEqual(3, state.next_id);
    try std.testing.expectEqual(first, state.due(test_time).?);
    try std.testing.expectEqual(second, state.at(second.instance.root).?);
    try std.testing.expectEqual(0, state.parked.count());
}

test "growth wire validates schedule rows and rebuilds waiting trees with one due recheck" {
    const a = std.testing.allocator;
    var state = growth.State.init(test_size);
    defer state.deinit(a);
    const first = try state.preparePlant(a, 12, .{ -1, 41, 65 }, .{ .milliseconds = 1, .sub_ms_ns = 56 });
    state.commitPlant(first);
    const second = try state.preparePlant(a, 12, .{ 2, 41, 65 }, test_time);
    state.commitPlant(second);
    _ = try state.park(a, first, test_time, .{ .cell = .{ 0, 41, 70 } });
    var bytes: [header_size + 2 * record_size]u8 = undefined;
    var pos: usize = 0;
    try write(a, &bytes, &pos, &state, test_time);
    try std.testing.expectEqual(bytes.len, pos);
    const saved = try snapshot(&bytes);
    try validate(a, saved, test_size, test_time);
    try std.testing.checkAllAllocationFailures(a, assertRestored, .{ saved, state.get(1).?, second });

    for ([_]struct { offset: usize, value: u8, err: anyerror }{
        .{ .offset = 0, .value = 255, .err = error.UnsupportedVersion },
        .{ .offset = 2, .value = 2, .err = error.InvalidFormat },
        .{ .offset = 10, .value = 1, .err = error.InvalidFormat },
        .{ .offset = header_size, .value = 0, .err = error.InvalidTreeGrowth },
        .{ .offset = header_size + 8, .value = 128, .err = error.InvalidTreeGrowth },
        .{ .offset = header_size + 20, .value = 3, .err = error.InvalidTreeGrowth },
        .{ .offset = header_size + 21, .value = 0, .err = error.InvalidTreeGrowth },
        .{ .offset = header_size + 22, .value = 4, .err = error.InvalidTreeGrowth },
        .{ .offset = header_size + 23, .value = 2, .err = error.InvalidTreeGrowth },
        .{ .offset = header_size + 31, .value = 1, .err = error.InvalidTreeGrowth },
        .{ .offset = header_size + record_size, .value = 1, .err = error.InvalidTreeGrowth },
        .{ .offset = header_size + record_size + 23, .value = 1, .err = error.InvalidTreeGrowth },
    }) |edit| {
        var corrupt = bytes;
        corrupt[edit.offset] = edit.value;
        const parsed = snapshot(&corrupt) catch |err| {
            try std.testing.expectEqual(edit.err, err);
            continue;
        };
        try std.testing.expectError(edit.err, validate(a, parsed, test_size, test_time));
    }
    try std.testing.expectError(error.InvalidFormat, snapshot(bytes[0 .. bytes.len - 1]));

    var duplicate = bytes;
    const root = header_size + 8;
    @memcpy(duplicate[root + record_size ..][0..12], duplicate[root..][0..12]);
    const duplicated = try snapshot(&duplicate);
    try std.testing.expectError(error.DuplicateTreeRoot, validate(a, duplicated, test_size, test_time));
    try std.testing.expectError(error.DuplicateTreeRoot, restore(a, duplicated, test_size, test_time));
}
