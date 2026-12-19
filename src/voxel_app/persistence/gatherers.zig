//! Persistent gatherer lifetime, stock and harvest progress. The overlap rate
//! and schedule are rebuilt from all records and the saved climate field.
const std = @import("std");
const format = @import("format.zig");
const state = @import("../gatherer_state.zig");
const food = @import("../food.zig");

const record_version: u8 = 1;
pub const record_size = 60;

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
    format.put(u128, &bytes, &index, record.progress_work);
    std.debug.assert(index == bytes.len);
    return bytes;
}

pub fn read(reader: *format.Reader, capture: food.Time) !state.Record {
    if (try reader.int(u8) != record_version) return error.UnsupportedVersion;
    const enabled = try reader.int(u8);
    if (enabled > 1) return error.InvalidGatherer;
    const record: state.Record = .{
        .enabled = enabled == 1,
        .id = try reader.int(u64),
        .position = .{ try reader.int(u32), try reader.int(u32), try reader.int(u32) },
        .units = .init(try reader.int(u16)),
        .anchor = .{ .milliseconds = try reader.int(u64), .sub_ms_ns = try reader.int(u32) },
        .basis_seconds = try reader.int(u64),
        .progress_work = try reader.int(u128),
    };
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
        .{ .index = 59, .value = 255 }, // progress exceeds one cycle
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
