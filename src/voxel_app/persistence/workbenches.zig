//! Optional workbench snapshot in the length-delimited global record. WB01
//! stores registrations, WB02 adds production, and WB03 retains arrival timing.
const std = @import("std");
const format = @import("format.zig");
const workbench = @import("../workbench_registration.zig");
const production = @import("../workbench_production.zig");
const scheduler = @import("../workbench_production_scheduler.zig");
const BlockType = @import("../block_rules.zig").BlockType;
const WorldLayout = @import("engine").WorldLayout;

const legacy_marker = "WB01";
const production_marker = "WB02";
const marker = "WB03";
pub const legacy_global_version: u16 = 3;
pub const production_global_version: u16 = 4;
pub const global_version: u16 = 5;
const legacy_header_size = legacy_marker.len + 8;
const header_size = marker.len + 8 + 4;
const legacy_record_size = 22;
const record_size = legacy_record_size + 1;
const buffer_size = 4;
const time_size = 8 + 4;
const production_size = 1 + 3 * buffer_size + 4 + time_size;
const batch_size = 1 + 1 + 3 * time_size + buffer_size;
const max_record_size = record_size + production_size + @max(batch_size, time_size);
pub const max_bytes = header_size + workbench.max_entries * max_record_size;

const Payload = enum(u8) { registration = 0, production = 1, batch = 2, eligible_since = 3, delivered = 4 };

pub const Snapshot = struct {
    record: workbench.Record,
    arrival: scheduler.ArrivalTiming = .none,
};

/// The container checks this bound before allocating the declared global bytes.
pub fn validLength(len: usize) bool {
    return len == 0 or len == header_size or (len >= header_size + record_size and len <= max_bytes) or
        (len >= legacy_header_size and len <= legacy_header_size + workbench.max_entries * legacy_record_size and
            (len - legacy_header_size) % legacy_record_size == 0);
}

fn payloadKind(record: workbench.Record, arrival: scheduler.ArrivalTiming) Payload {
    if (record.production.batch != null) return .batch;
    if (record.production.recipe == null) return .registration;
    return switch (arrival) {
        .none => .production,
        .eligible_since => .eligible_since,
        .delivered => .delivered,
    };
}

pub fn size(state: *const workbench.State, schedule: *const scheduler.Scheduler) usize {
    if (state.max_id == 0) return 0;
    var len = header_size + state.records.count() * record_size;
    var entries = state.records.valueIterator();
    while (entries.next()) |entry| len += switch (payloadKind(entry.*.record, schedule.captureArrival(entry.*))) {
        .registration => 0,
        .production => production_size,
        .batch => production_size + batch_size,
        .eligible_since, .delivered => production_size + time_size,
    };
    return len;
}

pub fn sizeUpperBound(state: *const workbench.State) usize {
    return sizeUpperBoundWithAdditional(state, 0);
}

pub fn sizeUpperBoundWithAdditional(state: *const workbench.State, additional: usize) usize {
    return if (state.max_id == 0 and additional == 0) 0 else header_size + (state.records.count() + additional) * max_record_size;
}

pub fn recordLimitForBytes(bytes: usize) usize {
    return @min(workbench.max_entries, (bytes -| header_size) / max_record_size);
}

fn putBuffer(out: []u8, pos: *usize, buffer: production.Buffer) void {
    const materials: [buffer_size]BlockType = buffer.materials;
    for (materials) |material| format.put(u8, out, pos, @backingInt(material));
}

fn putTime(out: []u8, pos: *usize, time: format.WorldTime) void {
    format.put(u64, out, pos, time.milliseconds);
    format.put(u32, out, pos, time.sub_ms_ns);
}

fn putProduction(out: []u8, pos: *usize, state: production.State) void {
    format.put(u8, out, pos, @backingInt(state.recipe.?));
    putBuffer(out, pos, state.input);
    putBuffer(out, pos, state.output);
    putBuffer(out, pos, state.inbound);
    format.put(u32, out, pos, state.outbound_count);
    putTime(out, pos, state.next_outbound);
    if (state.batch) |batch| {
        format.put(u8, out, pos, @backingInt(batch.recipe));
        const flags = @backingInt(batch.worker) | (@as(u8, @intFromBool(batch.waiting_for_output)) << 1);
        format.put(u8, out, pos, flags);
        putTime(out, pos, batch.accepted);
        putTime(out, pos, batch.started);
        putTime(out, pos, batch.deadline);
        putBuffer(out, pos, batch.products);
    }
}

pub fn encode(allocator: std.mem.Allocator, time: format.WorldTime, state: *const workbench.State, schedule: *const scheduler.Scheduler) ![]u8 {
    if (!time.isValid() or state.records.count() > workbench.max_entries) return error.InvalidWorkbench;
    const len = size(state, schedule);
    if (len == 0) {
        if (state.records.count() != 0) return error.InvalidWorkbench;
        return &.{};
    }

    const ordered = try allocator.alloc(workbench.Id, state.records.count());
    defer allocator.free(ordered);
    var keys = state.records.keyIterator();
    for (ordered) |*id| id.* = keys.next().?.*;
    std.mem.sortUnstable(workbench.Id, ordered, {}, std.sort.asc(workbench.Id));

    const out = try allocator.alloc(u8, format.global_size + len);
    errdefer allocator.free(out);
    out[0..format.global_size].* = format.encodeGlobal(time);
    std.mem.writeInt(u16, out[0..2], global_version, .little);
    var pos: usize = format.global_size;
    @memcpy(out[pos..][0..marker.len], marker);
    pos += marker.len;
    format.put(u64, out, &pos, state.max_id);
    format.put(u32, out, &pos, @intCast(ordered.len));
    for (ordered) |id| {
        const entry = state.records.get(id).?;
        const record = entry.record;
        const arrival = schedule.captureArrival(entry);
        if (id == 0 or id > state.max_id or record.id != id) return error.InvalidWorkbench;
        try validateProduction(.{ .record = record, .arrival = arrival }, time);

        format.put(u64, out, &pos, id);
        for (record.geometry.middle) |coordinate| format.put(u32, out, &pos, coordinate);
        format.put(u8, out, &pos, @backingInt(record.geometry.front));
        format.put(u8, out, &pos, @backingInt(record.phase));
        const kind = payloadKind(record, arrival);
        format.put(u8, out, &pos, @backingInt(kind));
        if (kind != .registration) putProduction(out, &pos, record.production);
        switch (arrival) {
            .none => {},
            .eligible_since, .delivered => |stamp| putTime(out, &pos, stamp),
        }
    }
    std.debug.assert(pos == out.len);
    return out;
}

fn readRecipe(bytes: *format.Reader) !production.RecipeId {
    return std.enums.fromInt(production.RecipeId, try bytes.int(u8)) orelse error.InvalidWorkbench;
}

fn readBuffer(bytes: *format.Reader) !production.Buffer {
    var buffer: production.Buffer = .{};
    var empty = false;
    for (&buffer.materials) |*material| {
        material.* = std.enums.fromInt(BlockType, try bytes.int(u8)) orelse return error.InvalidWorkbench;
        if (material.* == .none) {
            empty = true;
        } else {
            if (empty) return error.InvalidWorkbench;
            buffer.len += 1;
        }
    }
    return buffer;
}

fn readTime(bytes: *format.Reader) !format.WorldTime {
    return .{ .milliseconds = try bytes.int(u64), .sub_ms_ns = try bytes.int(u32) };
}

fn readProduction(bytes: *format.Reader, kind: Payload) !production.State {
    if (kind == .registration) return .{};
    var state: production.State = .{
        .recipe = try readRecipe(bytes),
        .input = try readBuffer(bytes),
        .output = try readBuffer(bytes),
        .inbound = try readBuffer(bytes),
        .outbound_count = try bytes.int(u32),
        .next_outbound = try readTime(bytes),
    };
    if (kind == .batch) {
        const batch_recipe = try readRecipe(bytes);
        const flags = try bytes.int(u8);
        if (flags > 3) return error.InvalidWorkbench;
        state.batch = .{
            .recipe = batch_recipe,
            .worker = std.enums.fromInt(production.Worker, flags & 1) orelse return error.InvalidWorkbench,
            .waiting_for_output = (flags & 2) != 0,
            .accepted = try readTime(bytes),
            .started = try readTime(bytes),
            .deadline = try readTime(bytes),
            .products = try readBuffer(bytes),
        };
    }
    return state;
}

fn validateProduction(snapshot: Snapshot, time: ?format.WorldTime) !void {
    const record = snapshot.record;
    const state = record.production;
    if (!record.registered() and state.recipe != null) return error.InvalidWorkbench;
    if (!state.valid()) return error.InvalidWorkbench;
    switch (snapshot.arrival) {
        .none => {},
        .eligible_since, .delivered => |stamp| {
            if (!scheduler.ArrivalTiming.applies(&record) or !stamp.isValid()) return error.InvalidWorkbench;
            if (time) |now| if (stamp.order(now) == .gt) return error.InvalidWorkbench;
            if (snapshot.arrival == .eligible_since and state.input.len != 0) return error.InvalidWorkbench;
            if (snapshot.arrival == .delivered and (state.input.len != 1 or state.inbound.len != 0 or stamp.sub_ms_ns != 0)) return error.InvalidWorkbench;
        },
    }
    if (time) |now| {
        var next_departure_limit = now;
        next_departure_limit.advance(production.outbound_interval_ms * std.time.ns_per_ms);
        if (state.next_outbound.order(next_departure_limit) == .gt) return error.InvalidWorkbench;
        if (state.batch) |batch| {
            if (batch.accepted.order(now) == .gt or
                (batch.waiting_for_output and batch.deadline.order(now) == .gt)) return error.InvalidWorkbench;
        }
    }
}

pub const Reader = struct {
    schema: u16 = 2,
    max_id: workbench.Id = 0,
    previous: workbench.Id = 0,
    remaining_count: usize = 0,
    bytes: format.Reader = .{ .bytes = &.{} },

    pub fn init(bytes: []const u8) !Reader {
        if (bytes.len == 0) return .{};
        if (!validLength(bytes.len)) return error.InvalidWorkbench;
        const max_id = std.mem.readInt(u64, bytes[marker.len..][0..8], .little);
        if (max_id == 0) return error.InvalidWorkbench;
        if (std.mem.eql(u8, bytes[0..legacy_marker.len], legacy_marker)) {
            const remaining = bytes[legacy_header_size..];
            const count = remaining.len / legacy_record_size;
            if (remaining.len % legacy_record_size != 0 or count > workbench.max_entries or count > max_id)
                return error.InvalidWorkbench;
            return .{ .schema = legacy_global_version, .max_id = max_id, .remaining_count = count, .bytes = .{ .bytes = remaining } };
        }
        if (bytes.len < header_size) return error.InvalidWorkbench;
        const schema = if (std.mem.eql(u8, bytes[0..marker.len], marker))
            global_version
        else if (std.mem.eql(u8, bytes[0..production_marker.len], production_marker))
            production_global_version
        else
            return error.InvalidWorkbench;
        const count = std.mem.readInt(u32, bytes[legacy_header_size..][0..4], .little);
        if (count > workbench.max_entries or count > max_id) return error.InvalidWorkbench;
        const remaining = bytes[header_size..];
        if (remaining.len < @as(usize, count) * record_size or remaining.len > @as(usize, count) * max_record_size)
            return error.InvalidWorkbench;
        return .{ .schema = schema, .max_id = max_id, .remaining_count = count, .bytes = .{ .bytes = remaining } };
    }

    pub fn next(self: *Reader, layout: *const WorldLayout) !?Snapshot {
        return self.read(layout, null) catch error.InvalidWorkbench;
    }

    fn read(self: *Reader, layout: *const WorldLayout, time: ?format.WorldTime) !?Snapshot {
        if (self.remaining_count == 0) {
            try self.bytes.done();
            return null;
        }
        const id = try self.bytes.int(u64);
        if (id <= self.previous or id > self.max_id) return error.InvalidWorkbench;
        var middle: workbench.Cell = undefined;
        for (&middle) |*coordinate| coordinate.* = try self.bytes.int(u32);
        const geometry: workbench.Geometry = .{
            .middle = middle,
            .front = std.enums.fromInt(workbench.Front, try self.bytes.int(u8)) orelse return error.InvalidWorkbench,
        };
        if (geometry.bounds(layout) == null) return error.InvalidWorkbench;
        var record: workbench.Record = .{
            .id = id,
            .geometry = geometry,
            .phase = std.enums.fromInt(workbench.Phase, try self.bytes.int(u8)) orelse return error.InvalidWorkbench,
        };
        var arrival: scheduler.ArrivalTiming = .none;
        if (self.schema >= production_global_version) {
            const kind = std.enums.fromInt(Payload, try self.bytes.int(u8)) orelse return error.InvalidWorkbench;
            record.production = try readProduction(&self.bytes, kind);
            switch (kind) {
                .eligible_since, .delivered => {
                    if (self.schema < global_version) return error.InvalidWorkbench;
                    const stamp = try readTime(&self.bytes);
                    arrival = if (kind == .eligible_since) .{ .eligible_since = stamp } else .{ .delivered = stamp };
                },
                else => {},
            }
        }
        const snapshot: Snapshot = .{ .record = record, .arrival = arrival };
        try validateProduction(snapshot, time);
        self.previous = id;
        self.remaining_count -= 1;
        return snapshot;
    }
};

pub fn validate(bytes: []const u8, dimensions: [3]u32, time: format.WorldTime) !void {
    if (bytes.len == 0) return;
    const layout = try WorldLayout.init(.{ .size_in_chunks = dimensions });
    var reader = try Reader.init(bytes);
    while (reader.read(&layout, time) catch return error.InvalidWorkbench) |_| {}
}

fn blockedTestRecord() workbench.Record {
    const start: format.WorldTime = .{ .milliseconds = 120_000, .sub_ms_ns = 700 };
    return .{
        .id = 2,
        .geometry = .{ .middle = .{ 24, 12, 4 }, .front = .east },
        .phase = .stopped,
        .production = .{
            .recipe = .plain_concrete,
            .input = .{ .materials = .{ .crushed_stone, .cement, .none, .none }, .len = 2 },
            .output = .{ .materials = .{ .planks, .toolbox, .cement, .none }, .len = 3 },
            .batch = .{
                .recipe = .plain_concrete,
                .worker = .player,
                .products = .{ .materials = @splat(.plain_concrete), .len = 4 },
                .accepted = start,
                .started = start,
                .deadline = .{ .milliseconds = 180_000, .sub_ms_ns = 700 },
                .waiting_for_output = true,
            },
        },
    };
}

test "workbench recipe IDs preserve their persisted bytes" {
    const recipes = [_]production.RecipeId{ .planks, .toolbox, .cement, .plain_concrete, .pallets, .basket, .toolbox_from_planks, .sapling };
    const stored_ids = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7 };
    for (recipes, stored_ids) |recipe, id| {
        var encoded: [production_size]u8 = undefined;
        var pos: usize = 0;
        putProduction(&encoded, &pos, .{ .recipe = recipe });
        try std.testing.expectEqual(id, encoded[0]);
        var fixed: format.Reader = .{ .bytes = &.{id} };
        try std.testing.expectEqual(recipe, try readRecipe(&fixed));
    }
}

test "workbench production codec preserves running basket and stopped batches with mixed buffers" {
    const a = std.testing.allocator;
    const dimensions = [3]u32{ 4, 4, 4 };
    const layout = try WorldLayout.init(.{ .size_in_chunks = dimensions });
    const now: format.WorldTime = .{ .milliseconds = 190_000, .sub_ms_ns = 500 };
    const blocked = blockedTestRecord();
    const running: workbench.Record = .{
        .id = 1,
        .geometry = .{ .middle = .{ 12, 12, 4 }, .front = .north },
        .phase = .enabled,
        .production = .{
            .recipe = .basket,
            .input = .{ .materials = .{ .planks, .none, .none, .none }, .len = 1 },
            .inbound = .{ .materials = .{ .planks, .none, .none, .none }, .len = 1 },
            .outbound_count = 2,
            .next_outbound = .{ .milliseconds = 190_750, .sub_ms_ns = 900 },
            .batch = .{
                .recipe = .basket,
                .worker = .npc,
                .products = .{ .materials = .{ .basket, .none, .none, .none }, .len = 1 },
                .accepted = .{ .milliseconds = 185_000, .sub_ms_ns = 500 },
                .started = .{ .milliseconds = 184_500, .sub_ms_ns = 300 },
                .deadline = .{ .milliseconds = 214_500, .sub_ms_ns = 300 },
            },
        },
    };
    const plain: workbench.Record = .{
        .id = 3,
        .geometry = .{ .middle = .{ 36, 12, 4 }, .front = .south },
        .phase = .dismantled,
    };
    var state: workbench.State = .{};
    defer state.deinit(a);
    for ([_]workbench.Record{ plain, blocked, running }) |record| try state.restoreEntry(a, &layout, record);
    state.max_id = 9;
    const bytes = try encode(a, now, &state, &.{});
    defer a.free(bytes);
    try std.testing.expectEqual(format.global_size + header_size + 2 * max_record_size + record_size, bytes.len);
    try std.testing.expectEqual(format.global_size + size(&state, &.{}), bytes.len);
    try std.testing.expectEqualDeep(now, try format.decodeGlobal(bytes));
    try validate(bytes[format.global_size..], dimensions, now);

    var reader = try Reader.init(bytes[format.global_size..]);
    try std.testing.expectEqual(@as(workbench.Id, 9), reader.max_id);
    try std.testing.expectEqualDeep(Snapshot{ .record = running }, (try reader.next(&layout)).?);
    try std.testing.expectEqualDeep(Snapshot{ .record = blocked }, (try reader.next(&layout)).?);
    try std.testing.expectEqualDeep(Snapshot{ .record = plain }, (try reader.next(&layout)).?);
    try std.testing.expectEqual(@as(?Snapshot, null), try reader.next(&layout));

    std.mem.writeInt(u16, bytes[0..2], production_global_version, .little);
    @memcpy(bytes[format.global_size..][0..production_marker.len], production_marker);
    try std.testing.expectEqualDeep(now, try format.decodeGlobal(bytes));
    try validate(bytes[format.global_size..], dimensions, now);
    reader = try Reader.init(bytes[format.global_size..]);
    try std.testing.expectEqualDeep(Snapshot{ .record = running }, (try reader.next(&layout)).?);
}

test "workbench production codec rejects damaged records and incoherent clocks" {
    const a = std.testing.allocator;
    const dimensions = [3]u32{ 4, 4, 4 };
    const layout = try WorldLayout.init(.{ .size_in_chunks = dimensions });
    const now: format.WorldTime = .{ .milliseconds = 180_000, .sub_ms_ns = 700 };
    const blocked = blockedTestRecord();
    var state: workbench.State = .{};
    defer state.deinit(a);
    try state.restoreEntry(a, &layout, blocked);
    try std.testing.expectError(error.InvalidWorkbench, encode(a, .{ .milliseconds = 120_000 }, &state, &.{}));
    const global = try encode(a, now, &state, &.{});
    defer a.free(global);
    const bytes = global[format.global_size..];

    try validate(bytes, dimensions, now);
    try std.testing.expectError(error.InvalidWorkbench, validate(bytes, dimensions, .{ .milliseconds = 180_000, .sub_ms_ns = 699 }));
    try std.testing.expectError(error.InvalidWorkbench, validate(bytes[0 .. bytes.len - 1], dimensions, now));
    const copy = try a.dupe(u8, bytes);
    defer a.free(copy);
    const production_offset = header_size + record_size;
    const batch_offset = production_offset + production_size;
    for ([_]struct { offset: usize, byte: u8 }{
        .{ .offset = header_size + 21, .byte = @backingInt(workbench.Phase.dismantled) },
        .{ .offset = header_size + 22, .byte = 5 },
        .{ .offset = production_offset, .byte = 42 },
        .{ .offset = production_offset + 1, .byte = @backingInt(BlockType.none) },
        .{ .offset = production_offset + 1, .byte = @backingInt(BlockType.tree_trunk) },
        .{ .offset = batch_offset + 1, .byte = 0x80 },
        .{ .offset = batch_offset + batch_size - 1, .byte = @backingInt(BlockType.planks) },
    }) |patch| {
        copy[patch.offset] = patch.byte;
        try std.testing.expectError(error.InvalidWorkbench, validate(copy, dimensions, now));
        copy[patch.offset] = bytes[patch.offset];
    }
    std.mem.writeInt(u32, copy[legacy_header_size..][0..4], workbench.max_entries + 1, .little);
    try std.testing.expectError(error.InvalidWorkbench, Reader.init(copy));
    std.mem.writeInt(u16, global[0..2], legacy_global_version, .little);
    try std.testing.expectError(error.InvalidFormat, format.decodeGlobal(global));
}

test "workbench arrival timing rejects ineligible records and future deadlines" {
    const a = std.testing.allocator;
    const dimensions = [3]u32{ 4, 4, 4 };
    const layout = try WorldLayout.init(.{ .size_in_chunks = dimensions });
    const record: workbench.Record = .{
        .id = 1,
        .geometry = .{ .middle = .{ 12, 12, 4 }, .front = .north },
        .phase = .enabled,
        .production = .{
            .recipe = .planks,
            .input = .{ .materials = .{ .tree_trunk, .none, .none, .none }, .len = 1 },
        },
    };
    const arrived: format.WorldTime = .{ .milliseconds = 12_000 };
    var state: workbench.State = .{};
    defer state.deinit(a);
    try state.restoreEntry(a, &layout, record);
    const entry = state.records.get(1).?;
    var schedule: scheduler.Scheduler = .{};
    schedule.enqueue(entry, 0);
    schedule.recordReadyArrival(entry, arrived, .unlimited);
    const bytes = try encode(a, arrived, &state, &schedule);
    defer a.free(bytes);
    const snapshot = bytes[format.global_size..];
    try std.testing.expectEqual(format.global_size + size(&state, &schedule), bytes.len);
    var reader = try Reader.init(snapshot);
    try std.testing.expectEqualDeep(Snapshot{ .record = record, .arrival = .{ .delivered = arrived } }, (try reader.next(&layout)).?);
    try validate(snapshot, dimensions, arrived);
    try std.testing.expectError(error.InvalidWorkbench, validate(snapshot, dimensions, .{ .milliseconds = 11_999, .sub_ms_ns = 999_999 }));

    snapshot[header_size + 21] = @backingInt(workbench.Phase.stopped);
    try std.testing.expectError(error.InvalidWorkbench, validate(snapshot, dimensions, arrived));
    snapshot[header_size + 21] = @backingInt(workbench.Phase.enabled);
    @memcpy(snapshot[0..production_marker.len], production_marker);
    try std.testing.expectError(error.InvalidWorkbench, validate(snapshot, dimensions, arrived));
}

test "workbench production capture and sort scratch stay below fifty MiB" {
    const encoded_global = format.global_size + max_bytes;
    const sort_scratch = workbench.max_entries * @sizeOf(workbench.Id);
    try std.testing.expect(2 * encoded_global + sort_scratch < 50 * 1024 * 1024);
}

test "workbench production snapshot retains the maximum ID with no registrations" {
    const a = std.testing.allocator;
    const now: format.WorldTime = .{ .milliseconds = 12 };
    const dimensions = [3]u32{ 4, 4, 4 };
    try std.testing.expectEqual(@as(usize, 0), (try encode(a, now, &.{}, &.{})).len);
    const bytes = try encode(a, now, &.{ .max_id = 17 }, &.{});
    defer a.free(bytes);
    try std.testing.expectEqual(format.global_size + header_size, bytes.len);
    try std.testing.expectEqualDeep(now, try format.decodeGlobal(bytes));
    const payload = bytes[format.global_size..];
    try validate(payload, dimensions, now);
    var reader = try Reader.init(payload);
    try std.testing.expectEqual(@as(workbench.Id, 17), reader.max_id);
    const layout = try WorldLayout.init(.{ .size_in_chunks = dimensions });
    try std.testing.expectEqual(@as(?Snapshot, null), try reader.next(&layout));
}
