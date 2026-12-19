//! Persistent gatherer lifetime, stock and harvest progress. The overlap rate
//! and schedule are rebuilt from all records and the saved climate field.
const std = @import("std");
const format = @import("format.zig");
const state = @import("../gatherer_state.zig");
const food = @import("../food.zig");

const record_version: u8 = 1;
pub const record_size = 68;

pub fn encode(record: state.Record, capture: food.Time) ![record_size]u8 {
    if (!record.isValidAt(capture) or record.outstanding_trips != 0 or
        (record.cycle_seconds != null and (!record.enabled or record.cycle_seconds.? != record.basis_seconds)))
        return error.InvalidGatherer;

    var bytes: [record_size]u8 = undefined;
    var index: usize = 0;
    format.put(u8, &bytes, &index, record_version);
    format.put(u8, &bytes, &index, @intFromBool(record.enabled));
    format.put(u64, &bytes, &index, record.id);
    for (record.position) |coordinate| format.put(u32, &bytes, &index, coordinate);
    format.put(u16, &bytes, &index, @intCast(record.units.count()));
    format.put(u64, &bytes, &index, record.anchor.milliseconds);
    format.put(u32, &bytes, &index, record.anchor.sub_ms_ns);
    format.put(u64, &bytes, &index, record.basis_seconds);
    // Work is below (2^64 - 1) * ns_per_s, so it fits in the low 96 bits.
    const progress = (@as(u128, record.progress_roundings) << 96) | record.progress_work;
    format.put(u128, &bytes, &index, progress);
    format.put(u64, &bytes, &index, record.progress_basis);
    std.debug.assert(index == bytes.len);
    return bytes;
}

pub fn read(reader: *format.Reader, capture: food.Time) !state.Record {
    if (try reader.int(u8) != record_version) return error.UnsupportedVersion;
    const enabled = try reader.int(u8);
    if (enabled > 1) return error.InvalidGatherer;
    var record: state.Record = .{
        .enabled = enabled == 1,
        .id = try reader.int(u64),
        .position = .{ try reader.int(u32), try reader.int(u32), try reader.int(u32) },
        .units = .init(try reader.int(u16)),
        .anchor = .{ .milliseconds = try reader.int(u64), .sub_ms_ns = try reader.int(u32) },
        .basis_seconds = try reader.int(u64),
    };
    const progress = try reader.int(u128);
    record.progress_work = @as(u96, @truncate(progress));
    record.progress_roundings = @intCast(progress >> 96);
    record.progress_basis = try reader.int(u64);
    if (!record.isValidAt(capture)) return error.InvalidGatherer;
    return record;
}

test "gatherer record validates bounds and restores frozen progress and stopped spoilage" {
    const allocator = std.testing.allocator;
    const climate: state.ClimateSource = .{ .world_columns = .{ 4, 4 } };
    const capture: food.Time = .{ .milliseconds = 120_000, .sub_ms_ns = 1 };
    var original: state.State = .{};
    defer original.deinit(allocator);
    const prepared = try original.prepareRegistration(allocator, climate, &.{.{ 64, 64, 20 }});
    const id = original.commitRegistration(prepared, .{}, null);
    try std.testing.expect(original.setEnabled(id, false, .{ .milliseconds = 90_000, .sub_ms_ns = 1 }, null));
    const bytes = try encode(original.get(id).?.*, capture);

    for (0..2) |_| {
        var reader: format.Reader = .{ .bytes = &bytes };
        const loaded = try read(&reader, capture);
        var restored: state.State = .{};
        defer restored.deinit(allocator);
        try restored.restore(allocator, climate, &.{loaded}, original.next_id, capture);
        try std.testing.expectEqualDeep(original.get(id).?.project(capture), restored.get(id).?.project(capture));
        try std.testing.expectEqual(@as(u32, 950), restored.get(id).?.project(capture).units.count());
        try std.testing.expectApproxEqAbs(0.5, restored.get(id).?.project(capture).progress, 1e-10);
        try std.testing.expect(restored.setEnabled(id, true, capture, null));
        try std.testing.expectEqual(@as(?food.Time, .{ .milliseconds = 150_000 }), restored.nextDeadline());
    }

    for (1..bytes.len) |len| {
        var reader: format.Reader = .{ .bytes = bytes[0..len] };
        try std.testing.expectError(error.InvalidFormat, read(&reader, capture));
    }
    const Invalid = struct { index: usize, value: u8 };
    const malformed = [_]Invalid{
        .{ .index = 1, .value = 2 }, // status
        .{ .index = 2, .value = 0 }, // lifetime
        .{ .index = 18, .value = 0 }, // no room for a floor
        .{ .index = 23, .value = 4 }, // stock
        .{ .index = 30, .value = 1 }, // future anchor
        .{ .index = 35, .value = 4 }, // sub-ms overflow
        .{ .index = 36, .value = 1 }, // invalid cycle basis
        .{ .index = 55, .value = 255 }, // progress exceeds one cycle
        .{ .index = 60, .value = 0 }, // zero denominator
    };
    for (malformed) |mutation| {
        var bad = bytes;
        bad[mutation.index] = mutation.value;
        var reader: format.Reader = .{ .bytes = &bad };
        try std.testing.expectError(error.InvalidGatherer, read(&reader, capture));
    }
    var bad = bytes;
    bad[0] += 1;
    var reader: format.Reader = .{ .bytes = &bad };
    try std.testing.expectError(error.UnsupportedVersion, read(&reader, capture));
}

test "gatherer save preserves exact progress across different overlap rates" {
    const allocator = std.testing.allocator;
    const climate: state.ClimateSource = .{ .world_columns = .{ 16, 16 } };
    var original: state.State = .{};
    defer original.deinit(allocator);
    const first = original.commitRegistration(try original.prepareRegistration(allocator, climate, &.{.{ 4 * 32, 5 * 32, 10 }}), .{}, null);
    const second = original.commitRegistration(try original.prepareRegistration(allocator, climate, &.{.{ 10 * 32, 5 * 32, 10 }}), .{ .milliseconds = 1000 }, null);
    const capture: food.Time = .{ .milliseconds = 14_000 };
    try std.testing.expect(original.setEnabled(second, false, capture, null));
    try std.testing.expect(original.unregister(allocator, second));
    const bytes = try encode(original.get(first).?.*, capture);
    var reader: format.Reader = .{ .bytes = &bytes };
    var restored: state.State = .{};
    defer restored.deinit(allocator);
    try restored.restore(allocator, climate, &.{try read(&reader, capture)}, original.next_id, capture);
    const due: food.Time = .{ .milliseconds = 61_000 };
    try std.testing.expectEqual(@as(?food.Time, due), restored.nextDeadline());
    try std.testing.expect(restored.setEnabled(first, false, due, null));
    try std.testing.expectEqual(food.Units.init(1000), restored.get(first).?.units);
}

test "gatherer save preserves the lower bound after progress compression" {
    const allocator = std.testing.allocator;
    const basis = std.math.maxInt(u64) - 15;
    const record: state.Record = .{
        .id = 1,
        .position = .{ 64, 64, 20 },
        .basis_seconds = 60,
        .progress_basis = basis,
        .progress_work = @as(u128, basis) * std.time.ns_per_s - (basis / 60 + 1),
        .progress_roundings = 1,
    };
    const bytes = try encode(record, .{});
    var reader: format.Reader = .{ .bytes = &bytes };
    const loaded = try read(&reader, .{});
    try std.testing.expectEqualDeep(record, loaded);

    var restored: state.State = .{};
    defer restored.deinit(allocator);
    try restored.restore(allocator, .{ .world_columns = .{ 4, 4 } }, &.{loaded}, 2, .{});
    const due: food.Time = .{ .sub_ms_ns = 1 };
    try std.testing.expectEqual(@as(?food.Time, due), restored.nextDeadline());
    try std.testing.expect(restored.setEnabled(record.id, false, due, null));
    try std.testing.expectEqual(food.Units.init(1000), restored.get(record.id).?.units);
    try std.testing.expectEqual(0, restored.get(record.id).?.progress_roundings);
}
