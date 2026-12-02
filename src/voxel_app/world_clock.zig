//! The common simulation timeline. Millisecond timestamps do not imply millisecond work.
const std = @import("std");
const transformations = @import("block_transformations.zig");

/// Persistent simulation time, with the input conversion remainder retained across saves.
/// No wall-clock epoch or sample belongs to this value.
pub const Time = struct {
    milliseconds: u64 = 0,
    sub_ms_ns: u32 = 0,

    pub fn isValid(self: Time) bool {
        return self.sub_ms_ns < std.time.ns_per_ms;
    }

    pub fn order(a: Time, b: Time) std.math.Order {
        const whole = std.math.order(a.milliseconds, b.milliseconds);
        return if (whole == .eq) std.math.order(a.sub_ms_ns, b.sub_ms_ns) else whole;
    }

    pub fn max(a: Time, b: Time) Time {
        return if (order(a, b) == .lt) b else a;
    }

    pub fn advance(self: *Time, elapsed_ns: u64) void {
        const fractional: u64 = @as(u64, self.sub_ms_ns) + elapsed_ns % std.time.ns_per_ms;
        const whole = elapsed_ns / std.time.ns_per_ms + fractional / std.time.ns_per_ms;
        self.milliseconds = std.math.add(u64, self.milliseconds, whole) catch {
            self.* = .{ .milliseconds = std.math.maxInt(u64), .sub_ms_ns = std.time.ns_per_ms - 1 };
            return;
        };
        self.sub_ms_ns = @intCast(fractional % std.time.ns_per_ms);
    }

    /// Convert the entire timeline, never a succession of rounded frame deltas.
    /// At 60 Hz the first boundary is 16,666,667 ns and the third is exactly 50 ms.
    pub fn terrainTick(self: Time) transformations.Tick {
        const nanoseconds = @as(u128, self.milliseconds) * std.time.ns_per_ms + self.sub_ms_ns;
        return @intCast(nanoseconds * transformations.ticks_per_second / std.time.ns_per_s);
    }

    /// The first representable nanosecond at a terrain boundary. Useful for controlled
    /// timer drivers; ordinary simulation callers express their timestamps in ms.
    pub fn atTerrainTick(tick: transformations.Tick) Time {
        const ns = std.math.divCeil(u128, @as(u128, tick) * std.time.ns_per_s, transformations.ticks_per_second) catch unreachable;
        const ms = ns / std.time.ns_per_ms;
        if (ms > std.math.maxInt(u64)) return .{ .milliseconds = std.math.maxInt(u64), .sub_ms_ns = std.time.ns_per_ms - 1 };
        return .{ .milliseconds = @intCast(ms), .sub_ms_ns = @intCast(ns % std.time.ns_per_ms) };
    }
};

/// One low-frequency source both drives live time and detects stops of the process.
/// A stalled renderer or authority cannot by itself create a heartbeat gap.
pub const sample_interval_ms = 50;
pub const suspension_gap_ns = std.time.ns_per_s;

pub const Driver = struct {
    time: Time = .{},
    paused: bool = false,
    previous_sample_ns: ?i96 = null,

    /// Explicit elapsed simulation time for the controlled/headless mode. Long
    /// intervals are intentional here and are never treated as a suspension.
    pub fn advance(self: *Driver, elapsed_ns: u64) void {
        if (!self.paused) self.time.advance(elapsed_ns);
    }

    /// Sample the OS awake clock. A >1 s gap in this independent 20 Hz heartbeat
    /// is discarded once, with no debt on the next sample. This is an inference;
    /// see docs/world-clock.md for short stops and OS scheduling limitations.
    pub fn sample(self: *Driver, now_ns: i96) void {
        const previous = self.previous_sample_ns;
        self.previous_sample_ns = now_ns;
        if (self.paused) return;
        const elapsed = now_ns - (previous orelse return);
        if (elapsed <= 0 or elapsed > suspension_gap_ns) return;
        self.time.advance(@intCast(elapsed));
    }

    pub fn setPaused(self: *Driver, paused: bool, now_ns: i96) void {
        // Charge the last running slice before a pause. A resume only resets the
        // baseline, including when the live task has not run during the pause.
        self.sample(now_ns);
        self.paused = paused;
    }
};

test "world clock carries fractional milliseconds across a long run without terrain drift" {
    var fine: Time = .{};
    var coarse: Time = .{};
    const frame_ns = 16_666_667;
    const frames = 60 * 60 * 24 * 60;
    for (0..frames) |_| fine.advance(frame_ns);
    coarse.advance(@as(u64, frames) * frame_ns);
    try std.testing.expectEqual(coarse, fine);
    try std.testing.expectEqual(@as(u64, 86_400_001), fine.milliseconds);
    try std.testing.expectEqual(@as(u32, 728_000), fine.sub_ms_ns);
    try std.testing.expectEqual(@as(u64, 5_184_000), fine.terrainTick());
}

test "world clock preserves both sides of the 60 Hz boundary" {
    var time: Time = .{};
    time.advance(16_666_666);
    try std.testing.expectEqual(@as(u64, 0), time.terrainTick());
    time.advance(1);
    try std.testing.expectEqual(@as(u64, 1), time.terrainTick());
    time.advance(33_333_332);
    try std.testing.expectEqual(@as(u64, 2), time.terrainTick());
    time.advance(1);
    try std.testing.expectEqual(@as(u64, 3), time.terrainTick());
    for (0..10_000) |tick| try std.testing.expectEqual(@as(u64, tick), Time.atTerrainTick(tick).terrainTick());
}

test "world clock drops pause and suspension debt but counts a long frame with a live heartbeat" {
    var driver: Driver = .{};
    driver.sample(0);
    // No rendering or service work for five seconds; the independent driver runs.
    for (1..101) |step| driver.sample(@as(i96, @intCast(step)) * 50 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 5_000), driver.time.milliseconds);
    driver.setPaused(true, 5_025 * std.time.ns_per_ms);
    const paused = driver.time;
    driver.sample(125_000 * std.time.ns_per_ms);
    driver.setPaused(false, 130_000 * std.time.ns_per_ms);
    try std.testing.expectEqual(paused, driver.time);
    driver.sample(130_050 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 5_075), driver.time.milliseconds);
    // A process-wide stop also stops the heartbeat, rather than just one consumer.
    driver.sample(250_050 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 5_075), driver.time.milliseconds);
    driver.sample(250_100 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 5_125), driver.time.milliseconds);
}

test "world clock controlled elapsed time has no wall samples and accepts ordinary long intervals" {
    var driver: Driver = .{};
    driver.advance(5 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u64, 5_000), driver.time.milliseconds);
    driver.paused = true;
    driver.advance(120 * std.time.ns_per_s);
    driver.paused = false;
    driver.advance(1);
    try std.testing.expectEqual(@as(u64, 5_000), driver.time.milliseconds);
    try std.testing.expectEqual(@as(u32, 1), driver.time.sub_ms_ns);
}
