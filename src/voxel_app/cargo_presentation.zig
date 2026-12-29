//! Disposable cargo positions on the common simulation timeline.
const std = @import("std");
const stream = @import("regional_job_stream.zig");
const Time = @import("world_clock.zig").Time;

/// Regional check packets refresh on a 250 ms awake-clock deadline, even when
/// simulation time advances slowly. Allow one extra period for delivery jitter.
pub const maximum_extrapolation_ms = 2 * stream.refresh_ms;
/// Endpoint holds share the accepted haul interval. Even the shortest positive
/// trip retains at least half its duration for flight; an empty trip is hidden.
pub const warehouse_handling_ms: f64 = 100;

pub const Clock = struct {
    reference: ?stream.TimeReference = null,
    last_real_seconds: f64 = 0,
    elapsed_seconds: f64 = 0,
    locally_paused: bool = false,
    reanchor_on_resume: bool = false,
    presented: ?Time = null,

    pub fn accept(self: *Clock, reference: stream.TimeReference, real_seconds: f64, locally_paused: bool) void {
        _ = self.sample(real_seconds, locally_paused);
        if (self.reference) |previous| {
            if ((previous.serial != 0 or reference.serial != 0) and reference.serial <= previous.serial) return;
            if (Time.order(reference.time, previous.time) == .lt) return;
            if (std.meta.eql(reference, previous)) return;
        }
        const previous = self.reference;
        self.reference = reference;
        self.last_real_seconds = real_seconds;
        self.elapsed_seconds = 0;
        self.locally_paused = locally_paused;
        if (locally_paused) self.reanchor_on_resume = true;
        // Preserve the displayed frame during a local pause, even when queued
        // references advance or correct authority time. The latest reference
        // is retained above and becomes the exact anchor on local resume.
        if (self.presented == null) {
            self.presented = reference.time;
        } else if (locally_paused) {
            return;
        } else if (reference.paused or (previous != null and previous.?.paused)) {
            self.presented = reference.time;
        } else self.presented = Time.max(self.presented.?, reference.time);
    }

    pub fn sample(self: *Clock, real_seconds: f64, locally_paused: bool) ?Time {
        const reference = self.reference orelse {
            self.last_real_seconds = real_seconds;
            self.locally_paused = locally_paused;
            return null;
        };
        const elapsed = real_seconds - self.last_real_seconds;
        self.last_real_seconds = real_seconds;
        const resumed = self.locally_paused and !locally_paused;
        if (locally_paused and !self.locally_paused) self.reanchor_on_resume = false;
        self.locally_paused = locally_paused;
        if (locally_paused) return self.presented;
        if (resumed) {
            if (self.reanchor_on_resume) {
                self.elapsed_seconds = 0;
                self.presented = reference.time;
            }
            self.reanchor_on_resume = false;
            return self.presented;
        }
        if (!reference.paused and std.math.isFinite(elapsed) and elapsed > 0) {
            self.elapsed_seconds = @min(@as(f64, maximum_extrapolation_ms) / 1000, self.elapsed_seconds + elapsed);
        }
        if (reference.paused) return self.presented;
        var estimate = reference.time;
        const nanos: u64 = @intFromFloat(self.elapsed_seconds * @as(f64, @floatFromInt(@min(reference.rate_per_mille, 1000))) * std.time.ns_per_ms);
        estimate.advance(nanos);
        self.presented = Time.max(self.presented orelse reference.time, estimate);
        return self.presented;
    }
};

/// Accepted schedules determine position only. Status/cargo determine whether
/// the authority has a visible carried object; deadlines never retire it.
pub fn positionAt(record: stream.Record, world_size: [3]u32, time: Time) ?[3]f64 {
    if (record.cargo == 0 or record.terminal()) return null;
    var handling_ms: f64 = 0;
    const departure, const arrival = switch (record.work) {
        .quarry => |job| blk: {
            if (record.status != .hauling) return null;
            break :blk .{ job.extraction_due_ms, job.arrival_due_ms };
        },
        .cut_order, .lumberjack => return null,
        .construction => |job| if (record.status == .accepted) .{ job.dispatch_ms, job.arrival_ms } else return null,
        .workbench_haul, .direct_workbench_haul, .log_pile_haul => |job| if (record.status == .accepted) .{ job.dispatch_ms, job.arrival_ms } else return null,
        .warehouse_haul, .food_haul => |job| blk: {
            if (record.status != .accepted or job.arrival_ms <= job.dispatch_ms) return null;
            handling_ms = @min(warehouse_handling_ms, @as(f64, @floatFromInt(job.arrival_ms - job.dispatch_ms)) / 4);
            break :blk .{ job.dispatch_ms, job.arrival_ms };
        },
    };
    const fraction: f64 = if (time.milliseconds >= arrival or arrival <= departure)
        1
    else if (time.milliseconds < departure)
        0
    else
        std.math.clamp((@as(f64, @floatFromInt(time.milliseconds - departure)) + @as(f64, @floatFromInt(time.sub_ms_ns)) / std.time.ns_per_ms - handling_ms) /
            (@as(f64, @floatFromInt(arrival - departure)) - 2 * handling_ms), 0, 1);
    const flight = record.flight(world_size) catch return null;
    return flight.pointAt(fraction);
}

test "cargo presentation clock follows fractional rate freezes locally and bounds stale extrapolation" {
    var clock: Clock = .{};
    try std.testing.expectEqual(null, clock.sample(0, false));
    clock.accept(.{ .time = .{ .milliseconds = 1000 }, .paused = false, .serial = 1, .rate_per_mille = 25 }, 0, false);
    try std.testing.expectEqual(Time{ .milliseconds = 1002, .sub_ms_ns = 500_000 }, clock.sample(0.1, false).?);
    _ = clock.sample(0.1, true);
    try std.testing.expectEqual(Time{ .milliseconds = 1002, .sub_ms_ns = 500_000 }, clock.sample(100, true).?);
    _ = clock.sample(100, false);
    try std.testing.expectEqual(Time{ .milliseconds = 1012, .sub_ms_ns = 500_000 }, clock.sample(200, false).?);
    try std.testing.expectEqual(Time{ .milliseconds = 1012, .sub_ms_ns = 500_000 }, clock.sample(300, false).?);
    clock.accept(.{ .time = .{ .milliseconds = 1005 }, .paused = true, .serial = 2, .rate_per_mille = 25 }, 300, true);
    try std.testing.expectEqual(Time{ .milliseconds = 1012, .sub_ms_ns = 500_000 }, clock.sample(400, true).?);
    try std.testing.expectEqual(Time{ .milliseconds = 1005 }, clock.sample(400, false).?);
    try std.testing.expectEqual(Time{ .milliseconds = 1005 }, clock.sample(500, false).?);
}

test "cargo presentation local pause retains queued authority samples and reanchors only on resume" {
    var clock: Clock = .{};
    clock.accept(.{ .time = .{ .milliseconds = 1000 }, .paused = false, .serial = 1 }, 0, false);
    const frozen = clock.sample(0.1, false).?;
    _ = clock.sample(0.1, true);
    clock.accept(.{ .time = .{ .milliseconds = 1050 }, .paused = false, .serial = 2 }, 10, true);
    try std.testing.expectEqual(frozen, clock.sample(11, true).?);
    clock.accept(.{ .time = .{ .milliseconds = 1080 }, .paused = true, .serial = 3 }, 12, true);
    try std.testing.expectEqual(frozen, clock.sample(13, true).?);
    try std.testing.expectEqual(Time{ .milliseconds = 1080 }, clock.sample(14, false).?);
    try std.testing.expectEqual(Time{ .milliseconds = 1080 }, clock.sample(100, false).?);

    var initially_paused: Clock = .{};
    initially_paused.accept(.{ .time = .{ .milliseconds = 5000 }, .paused = true, .serial = 1 }, 0, true);
    try std.testing.expectEqual(Time{ .milliseconds = 5000 }, initially_paused.sample(100, true).?);
    try std.testing.expectEqual(Time{ .milliseconds = 5000 }, initially_paused.sample(200, false).?);
}

test "cargo presentation quick local pauses preserve the extrapolated tail and endpoint without a new sample" {
    var clock: Clock = .{};
    clock.accept(.{ .time = .{ .milliseconds = 4900 }, .paused = false, .serial = 1, .rate_per_mille = 500 }, 0, false);
    const in_flight = clock.sample(0.125, false).?;
    try std.testing.expectEqual(Time{ .milliseconds = 4962, .sub_ms_ns = 500_000 }, in_flight);
    for (0..3) |pause| {
        const start = 0.125 + @as(f64, @floatFromInt(pause)) * 10;
        try std.testing.expectEqual(in_flight, clock.sample(start, true).?);
        // Re-reading the same accepted serial cannot count as a fresh sample.
        clock.accept(clock.reference.?, start + 1, true);
        try std.testing.expectEqual(in_flight, clock.sample(start + 10, false).?);
    }
    const endpoint = clock.sample(30.375, false).?;
    try std.testing.expectEqual(Time{ .milliseconds = 5087, .sub_ms_ns = 500_000 }, endpoint);
    _ = clock.sample(30.375, true);
    try std.testing.expectEqual(endpoint, clock.sample(100, false).?);
    try std.testing.expectEqual([3]f64{ 128.5, 20.5, 10.5 }, positionAt(constructionForTest(), .{ 128, 128, 128 }, endpoint).?);
}

test "cargo presentation repeated clock quanta and delayed rate changes never replay an unpaused tail" {
    var clock: Clock = .{};
    clock.accept(.{ .time = .{ .milliseconds = 1000 }, .paused = false, .serial = 1 }, 0, false);
    var previous = clock.sample(0.024, false).?;
    for (1..16) |serial| {
        const wall = @as(f64, @floatFromInt(serial)) * 0.025;
        clock.accept(.{ .time = .{ .milliseconds = 1000 + (serial / 2) * 50 }, .paused = false, .serial = serial + 1 }, wall, false);
        const current = clock.sample(wall, false).?;
        try std.testing.expect(Time.order(current, previous) != .lt);
        previous = current;
    }
    clock.accept(.{ .time = .{ .milliseconds = 1375 }, .paused = false, .serial = 99, .rate_per_mille = 25 }, 0.4, false);
    const slowed = clock.sample(0.5, false).?;
    try std.testing.expect(Time.order(slowed, previous) != .lt);
    try std.testing.expect(slowed.milliseconds <= 1400);
    clock.accept(.{ .time = .{ .milliseconds = 1375 }, .paused = false, .serial = 100, .rate_per_mille = 0 }, 0.5, false);
    try std.testing.expectEqual(slowed, clock.sample(100, false).?);
}

fn constructionForTest() stream.Record {
    return .{
        .identity = .{ .world_session = 1, .id = 1 },
        .material = .planks,
        .quantity = 1,
        .cargo = 1,
        .status = .accepted,
        .work = .{ .construction = .{
            .source = .{ .world_session = 1, .kind = .warehouse, .id = 2, .lifetime = 2 },
            .site = .{ .world_session = 1, .kind = .construction, .id = 3, .lifetime = 3 },
            .target_index = 0,
            .pickup = .{ 64, 10, 20 },
            .target = .{ 0, 20, 10 },
            .dispatch_ms = 1000,
            .arrival_ms = 5000,
            .finish_ms = 10_000,
        } },
    };
}

test "cargo presentation construction joins its short 3D segment and holds throughout mounting until authority" {
    var record = constructionForTest();
    const size = [3]u32{ 128, 128, 128 };
    try std.testing.expectEqual([3]f64{ 64.5, 10.5, 20.5 }, positionAt(record, size, .{ .milliseconds = 500 }).?);
    // Exact half-world displacement goes positive from either endpoint.
    try std.testing.expectEqual([3]f64{ 96.5, 15.5, 15.5 }, positionAt(record, size, .{ .milliseconds = 3000 }).?);
    for ([_]u64{ 5000, 7500, 10_000, 999_999 }) |time| {
        try std.testing.expectEqual([3]f64{ 128.5, 20.5, 10.5 }, positionAt(record, size, .{ .milliseconds = time }).?);
    }
    record.status = .completed;
    try std.testing.expectEqual(null, positionAt(record, size, .{ .milliseconds = 10_000 }));
    record.status = .cancelled;
    try std.testing.expectEqual(null, positionAt(record, size, .{ .milliseconds = 10_000 }));
    record.status = .accepted;
    record.cargo = 0;
    try std.testing.expectEqual(null, positionAt(record, size, .{ .milliseconds = 3000 }));
}

test "cargo presentation quarry shows no extraction object and only confirmed haul uses yielded material" {
    const size = [3]u32{ 128, 128, 128 };
    var record: stream.Record = .{
        .identity = .{ .world_session = 1, .id = 1 },
        .material = .crushed_stone,
        .quantity = 1,
        .cargo = 1,
        .status = .extracting,
        .work = .{ .quarry = .{
            .quarry = .{ .world_session = 1, .kind = .quarry, .id = 2, .lifetime = 2 },
            .quarry_bounds = .{ .min = .{ 127, 20, 10 }, .size = .{ 1, 1, 1 } },
            .source_cell = .{ 127, 20, 10 },
            .source_material = .stone,
            .destination = .{ .world_session = 1, .kind = .warehouse, .id = 3, .lifetime = 3 },
            .destination_geometry = try @import("warehouse_layout.zig").Geometry.fromMinimum(size, .{ 0, 24, 14 }, .{ 1, 1 }),
            .endpoint = .{ 1, 24, 14 },
            .actual_start_ms = 0,
            .assigned_start_ms = 0,
            .extraction_due_ms = 1000,
            .arrival_due_ms = 5000,
        } },
    };
    for ([_]u64{ 0, 1000, 3000, 999_999 }) |time| try std.testing.expectEqual(null, positionAt(record, size, .{ .milliseconds = time }));
    record.status = .hauling;
    try std.testing.expectEqual([3]f64{ 127.5, 20.5, 10.5 }, positionAt(record, size, .{ .milliseconds = 1000 }).?);
    try std.testing.expectEqual([3]f64{ 128.5, 22.5, 12.5 }, positionAt(record, size, .{ .milliseconds = 3000 }).?);
    try std.testing.expectEqual([3]f64{ 129.5, 24.5, 14.5 }, positionAt(record, size, .{ .milliseconds = 999_999 }).?);
    try std.testing.expectEqual(.crushed_stone, record.material);
    try std.testing.expectEqual(.stone, record.work.quarry.source_material);
    record.cargo = 0;
    try std.testing.expectEqual(null, positionAt(record, size, .{ .milliseconds = 3000 }));
}

test "cargo presentation coincident and fractional long-lived schedules retain exact centers" {
    var record = constructionForTest();
    const size = [3]u32{ 128, 128, 128 };
    const base: u64 = 1 << 60;
    record.work.construction.dispatch_ms += base;
    record.work.construction.arrival_ms += base;
    const fractional = positionAt(record, size, .{ .milliseconds = base + 3000, .sub_ms_ns = 500_000 }).?;
    for ([_]f64{ 96.508, 15.50125, 15.49875 }, fractional) |expected, actual| try std.testing.expectApproxEqAbs(expected, actual, 1e-12);
    record.work.construction.target = record.work.construction.pickup;
    for ([_]u64{ base, base + 3000, std.math.maxInt(u64) }) |time| try std.testing.expectEqual([3]f64{ 64.5, 10.5, 20.5 }, positionAt(record, size, .{ .milliseconds = time }).?);
    record.work.construction.arrival_ms = record.work.construction.dispatch_ms;
    try std.testing.expectEqual([3]f64{ 64.5, 10.5, 20.5 }, positionAt(record, size, .{ .milliseconds = base }).?);
}

fn warehouseHaulForTest() stream.Record {
    const construction = constructionForTest();
    return .{
        .identity = construction.identity,
        .material = .clay,
        .quantity = 1,
        .cargo = 1,
        .status = .accepted,
        .work = .{ .warehouse_haul = .{
            .source = construction.work.construction.source,
            .destination = .{ .world_session = 1, .kind = .warehouse, .id = 3, .lifetime = 3 },
            .pickup = .{ 127, 10, 20 },
            .dropoff = .{ 1, 14, 24 },
            .dispatch_ms = 1000,
            .arrival_ms = 5000,
        } },
    };
}

test "cargo presentation warehouse haul fits endpoint handling and direct flight inside acceptance then holds for authority" {
    const size = [3]u32{ 128, 128, 128 };
    var record = warehouseHaulForTest();
    // Loading and unloading each hold for 100 ms within this four-second trip.
    for ([_]u64{ 500, 1000, 1050, 1100 }) |time| {
        try std.testing.expectEqual([3]f64{ 127.5, 10.5, 20.5 }, positionAt(record, size, .{ .milliseconds = time }).?);
    }
    try std.testing.expectEqual([3]f64{ 128.5, 12.5, 22.5 }, positionAt(record, size, .{ .milliseconds = 3000 }).?);
    for ([_]u64{ 4900, 4950, 5000, 999_999 }) |time| {
        try std.testing.expectEqual([3]f64{ 129.5, 14.5, 24.5 }, positionAt(record, size, .{ .milliseconds = time }).?);
    }
    try std.testing.expectEqual(.awaiting_authority, record.phaseAt(999_999));
    try std.testing.expectEqual(@as(u16, 1), record.cargo);
    record.status = .completed;
    record.cargo = 0;
    try std.testing.expectEqual(null, positionAt(record, size, .{ .milliseconds = 5000 }));
    record.status = .accepted;
    try std.testing.expectEqual(null, positionAt(record, size, .{ .milliseconds = 3000 }));
}

test "cargo presentation warehouse short trips scale handling without adding duration and empty shared halos stay invisible" {
    const size = [3]u32{ 128, 128, 128 };
    var record = warehouseHaulForTest();
    record.work.warehouse_haul.arrival_ms = 1001;
    // The one-ms trip uses quarter-ms holds and a half-ms flight, preserving
    // sub-ms presentation even on a long-lived simulation clock.
    const base: u64 = 1 << 60;
    record.work.warehouse_haul.dispatch_ms += base;
    record.work.warehouse_haul.arrival_ms += base;
    try std.testing.expectEqual([3]f64{ 127.5, 10.5, 20.5 }, positionAt(record, size, .{ .milliseconds = base + 1000, .sub_ms_ns = 250_000 }).?);
    try std.testing.expectEqual([3]f64{ 128.5, 12.5, 22.5 }, positionAt(record, size, .{ .milliseconds = base + 1000, .sub_ms_ns = 500_000 }).?);
    try std.testing.expectEqual([3]f64{ 129.5, 14.5, 24.5 }, positionAt(record, size, .{ .milliseconds = base + 1000, .sub_ms_ns = 750_000 }).?);
    try std.testing.expectEqual([3]f64{ 129.5, 14.5, 24.5 }, positionAt(record, size, .{ .milliseconds = base + 1001 }).?);
    record.work.warehouse_haul.dropoff = record.work.warehouse_haul.pickup;
    record.work.warehouse_haul.arrival_ms = record.work.warehouse_haul.dispatch_ms;
    for ([_]u64{ 0, base + 1000, std.math.maxInt(u64) }) |time| {
        try std.testing.expectEqual(null, positionAt(record, size, .{ .milliseconds = time }));
    }
    try std.testing.expectEqual(.accepted, record.status);
    try std.testing.expectEqual(@as(u16, 1), record.cargo);
}
