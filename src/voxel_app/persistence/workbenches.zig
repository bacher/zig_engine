//! Optional workbench snapshot in the length-delimited global record. The
//! original clock-only record represents a world with no workbench state.
const std = @import("std");
const workbench = @import("../workbench_registration.zig");
const WorldLayout = @import("engine").WorldLayout;

const marker = "WB01";
const header_size = marker.len + @sizeOf(u64);
const record_size = 22;
pub const max_bytes = header_size + workbench.max_entries * record_size;

pub fn validLength(len: usize) bool {
    return len == 0 or (len >= header_size and len <= max_bytes and (len - header_size) % record_size == 0);
}

pub fn size(state: *const workbench.State) usize {
    return if (state.max_id == 0) 0 else header_size + state.records.count() * record_size;
}

pub fn encode(allocator: std.mem.Allocator, prefix: []const u8, state: *const workbench.State) ![]u8 {
    const len = size(state);
    if (len == 0) return &.{};
    const ordered = try allocator.alloc(workbench.Id, state.records.count());
    defer allocator.free(ordered);
    var keys = state.records.keyIterator();
    for (ordered) |*id| id.* = keys.next().?.*;
    std.mem.sortUnstable(workbench.Id, ordered, {}, std.sort.asc(workbench.Id));
    const out = try allocator.alloc(u8, prefix.len + len);
    @memcpy(out[0..prefix.len], prefix);
    const payload = out[prefix.len..];
    @memcpy(payload[0..marker.len], marker);
    std.mem.writeInt(u64, payload[marker.len..][0..8], state.max_id, .little);
    for (ordered, 0..) |id, index| {
        const record = state.records.get(id).?.record;
        const bytes = payload[header_size + index * record_size ..][0..record_size];
        std.mem.writeInt(u64, bytes[0..8], id, .little);
        for (record.geometry.middle, 0..) |coordinate, axis| std.mem.writeInt(u32, bytes[8 + 4 * axis ..][0..4], coordinate, .little);
        bytes[20] = @backingInt(record.geometry.front);
        bytes[21] = @backingInt(record.phase);
    }
    return out;
}

pub const Reader = struct {
    max_id: workbench.Id = 0,
    remaining: []const u8 = &.{},
    previous: workbench.Id = 0,

    pub fn init(bytes: []const u8) !Reader {
        if (bytes.len == 0) return .{};
        if (!validLength(bytes.len) or !std.mem.eql(u8, bytes[0..marker.len], marker)) return error.InvalidWorkbench;
        const max_id = std.mem.readInt(u64, bytes[marker.len..][0..8], .little);
        if (max_id == 0) return error.InvalidWorkbench;
        return .{ .max_id = max_id, .remaining = bytes[header_size..] };
    }

    pub fn next(self: *Reader, layout: *const WorldLayout) !?workbench.Record {
        if (self.remaining.len == 0) return null;
        const bytes = self.remaining[0..record_size];
        self.remaining = self.remaining[record_size..];
        const id = std.mem.readInt(u64, bytes[0..8], .little);
        if (id <= self.previous or id > self.max_id) return error.InvalidWorkbench;
        self.previous = id;
        var geometry: workbench.Geometry = .{
            .middle = undefined,
            .front = std.enums.fromInt(workbench.Front, bytes[20]) orelse return error.InvalidWorkbench,
        };
        for (&geometry.middle, 0..) |*coordinate, axis| coordinate.* = std.mem.readInt(u32, bytes[8 + 4 * axis ..][0..4], .little);
        if (geometry.bounds(layout) == null) return error.InvalidWorkbench;
        return .{
            .id = id,
            .geometry = geometry,
            .phase = std.enums.fromInt(workbench.Phase, bytes[21]) orelse return error.InvalidWorkbench,
        };
    }
};

pub fn validate(bytes: []const u8, dimensions: [3]u32) !void {
    if (bytes.len == 0) return;
    const layout = try WorldLayout.init(.{ .size_in_chunks = dimensions });
    var reader = try Reader.init(bytes);
    while (try reader.next(&layout)) |_| {}
}
