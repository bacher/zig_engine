//! Persistent quarry phase data and disposable local accounting/deadlines.
//! One accepted delivery owns the cargo throughout extraction and transport.
const std = @import("std");
const outcome = @import("quarry_outcome.zig");
const zones = @import("extraction_zone_state.zig");
const geometry = @import("supply_geometry.zig");
pub const Cell = zones.Cell;
pub const BlockType = @import("engine").voxel_chunk.BlockType;

pub const Start = struct { id: u64, quarry: zones.Id, cell: Cell };
pub const Phase = enum(u8) { extracting, hauling };
pub const mining_food = 30;

pub fn foodCost(delivery_food: u64) u64 {
    return mining_food + delivery_food;
}

pub const Schedule = struct {
    source_cell: Cell,
    source_material: BlockType,
    endpoint: Cell,
    actual_start_ms: u64,
    assigned_start_ms: u64,
    extraction_due_ms: u64,
    arrival_due_ms: u64,
    haul_ms: u64,
    /// Mining and the directional courier trip are paid together at acceptance.
    food_cost: u64,
    phase: Phase = .extracting,

    pub fn validate(self: Schedule, world_size: Cell, material: BlockType) !void {
        const travel = geometry.haul(world_size, self.source_cell, self.endpoint) catch return error.InvalidJobSchedule;
        const yielded = outcome.forSource(self.source_material) orelse return error.InvalidJobSchedule;
        if (yielded.material != material or self.actual_start_ms != self.assigned_start_ms or
            self.extraction_due_ms != try std.math.add(u64, self.assigned_start_ms, extractionMilliseconds(self.source_material).?) or
            self.arrival_due_ms != try std.math.add(u64, self.extraction_due_ms, self.haul_ms) or
            self.haul_ms != travel.milliseconds or self.food_cost != foodCost(travel.food)) return error.InvalidJobSchedule;
    }
};

pub fn extractionMilliseconds(material: BlockType) ?u64 {
    const yielded = outcome.forSource(material) orelse return null;
    return @intFromFloat(@round(yielded.extraction_seconds * 1000));
}

/// An unaccepted offer starts now, with the source material's extraction time
/// followed by the exact haul selected by ordinary quarry destination matching.
pub fn arrivalMilliseconds(now_ms: u64, source_material: BlockType, haul_ms: u64) error{ InvalidSource, Overflow }!u64 {
    const extraction_ms = extractionMilliseconds(source_material) orelse return error.InvalidSource;
    return std.math.add(u64, try std.math.add(u64, now_ms, extraction_ms), haul_ms);
}

pub fn slotLimit(bounds: zones.Bounds) u64 {
    // The integer area cannot land exactly halfway between multiples of five.
    return @max(1, (@as(u64, bounds.size[0]) * bounds.size[1] + 2) / 5);
}

pub const Counts = struct { extracting: u32 = 0, obligations: u32 = 0 };
pub const Event = struct {
    id: u64,
    at: u64,
    kind: enum(u8) { extraction, arrival },

    fn less(a: Event, b: Event) bool {
        return a.at < b.at or (a.at == b.at and
            (@backingInt(a.kind) < @backingInt(b.kind) or (a.kind == b.kind and a.id < b.id)));
    }
};

pub const Index = struct {
    counts: std.AutoHashMapUnmanaged(zones.Id, Counts) = .empty,
    deadlines: std.ArrayList(Event) = .empty,

    pub fn deinit(self: *Index, a: std.mem.Allocator) void {
        self.counts.deinit(a);
        self.deadlines.deinit(a);
        self.* = .{};
    }

    pub fn get(self: *const Index, quarry: zones.Id) Counts {
        return self.counts.get(quarry) orelse .{};
    }

    pub fn prepare(self: *Index, a: std.mem.Allocator, quarry: zones.Id) !void {
        if (!self.counts.contains(quarry)) try self.counts.ensureUnusedCapacity(a, 1);
        try self.deadlines.ensureUnusedCapacity(a, 2);
    }

    pub fn install(self: *Index, id: u64, quarry: zones.Id, schedule: Schedule) void {
        const entry = self.counts.getOrPutAssumeCapacity(quarry);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        entry.value_ptr.obligations += 1;
        if (schedule.phase == .extracting) {
            entry.value_ptr.extracting += 1;
            self.push(.{ .id = id, .at = schedule.extraction_due_ms, .kind = .extraction });
        }
        self.push(.{ .id = id, .at = schedule.arrival_due_ms, .kind = .arrival });
    }

    pub fn finishExtraction(self: *Index, quarry: zones.Id) void {
        const counts = self.counts.getPtr(quarry).?;
        std.debug.assert(counts.extracting != 0);
        counts.extracting -= 1;
    }

    pub fn finishHandover(self: *Index, quarry: zones.Id) void {
        const counts = self.counts.getPtr(quarry).?;
        std.debug.assert(counts.obligations != 0);
        counts.obligations -= 1;
        if (counts.obligations == 0) {
            std.debug.assert(counts.extracting == 0);
            _ = self.counts.remove(quarry);
        }
    }

    pub fn peek(self: *const Index) ?Event {
        return if (self.deadlines.items.len == 0) null else self.deadlines.items[0];
    }

    fn push(self: *Index, event: Event) void {
        self.deadlines.appendAssumeCapacity(event);
        var index = self.deadlines.items.len - 1;
        while (index != 0) {
            const parent = (index - 1) / 2;
            if (!Event.less(self.deadlines.items[index], self.deadlines.items[parent])) break;
            std.mem.swap(Event, &self.deadlines.items[index], &self.deadlines.items[parent]);
            index = parent;
        }
    }

    pub fn pop(self: *Index) void {
        const tail = self.deadlines.pop().?;
        if (self.deadlines.items.len == 0) return;
        self.deadlines.items[0] = tail;
        var index: usize = 0;
        while (index * 2 + 1 < self.deadlines.items.len) {
            var child = index * 2 + 1;
            if (child + 1 < self.deadlines.items.len and Event.less(self.deadlines.items[child + 1], self.deadlines.items[child])) child += 1;
            if (!Event.less(self.deadlines.items[child], self.deadlines.items[index])) break;
            std.mem.swap(Event, &self.deadlines.items[index], &self.deadlines.items[child]);
            index = child;
        }
    }

    pub fn rebuild(self: *Index, a: std.mem.Allocator, records: anytype) !void {
        var replacement: Index = .{};
        errdefer replacement.deinit(a);
        var jobs = records.valueIterator();
        while (jobs.next()) |job| {
            const schedule = job.quarrySchedule() orelse continue;
            try replacement.prepare(a, job.intent.source.id);
            replacement.install(job.id, job.intent.source.id, schedule);
        }
        self.deinit(a);
        self.* = replacement;
    }
};

test "quarry job extraction places round the original horizontal area" {
    for ([_]struct { width: u32, length: u32, expected: u64 }{
        .{ .width = 1, .length = 1, .expected = 1 },
        .{ .width = 1, .length = 7, .expected = 1 },
        .{ .width = 1, .length = 8, .expected = 2 },
        .{ .width = 5, .length = 5, .expected = 5 },
        .{ .width = 10, .length = 10, .expected = 20 },
    }) |case| try std.testing.expectEqual(case.expected, slotLimit(.{ .min = .{ 0, 0, 0 }, .size = .{ case.width, case.length, 100 } }));
}

test "quarry offer arrival includes source extraction and exact haul from the supplied now" {
    const now: u64 = 123_456;
    try std.testing.expectEqual(now + extractionMilliseconds(.stone).? + 3750, try arrivalMilliseconds(now, .stone, 3750));
    try std.testing.expectEqual(now + extractionMilliseconds(.grass).?, try arrivalMilliseconds(now, .grass, 0));
    try std.testing.expectError(error.InvalidSource, arrivalMilliseconds(now, .leaves, 0));
    try std.testing.expectError(error.Overflow, arrivalMilliseconds(std.math.maxInt(u64), .stone, 0));
    try std.testing.expectError(error.Overflow, arrivalMilliseconds(0, .stone, std.math.maxInt(u64)));
}
