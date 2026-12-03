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

/// A bounded executor summary, not a count of waiting objects or failed starts.
/// Wall stamps use the same awake clock as the driver. The earliest deadline is
/// retained even while it is in the future, so a stalled executor remains visible.
pub const Feedback = struct {
    sampled_ns: i96 = 0,
    next_due_ms: ?u64 = null,
    admission_ready: bool = false,
    oldest_admission_ns: ?i96 = null,
    excluded: bool = false,
};

pub const Pressure = struct {
    due_ms: u64 = 0,
    admission_ms: u64 = 0,
    authority_ms: u64 = 0,

    fn maximum(self: Pressure) u64 {
        return @max(self.due_ms, self.admission_ms, self.authority_ms);
    }
};

/// Live-only, fixed-size hysteresis. Missing real-time advancement is never debt.
/// Downsteps need sustained lateness; modest upsteps deliberately probe capacity.
pub const Overload = struct {
    pub const high_ms = 500;
    pub const low_ms = 150;
    pub const pressure_ns = 2 * std.time.ns_per_s;
    pub const recovery_ns = 5 * std.time.ns_per_s;
    pub const minimum_rate = 25;

    rate_per_mille: u16 = 1_000,
    overloaded: bool = false,
    reductions: u64 = 0,
    probes: u64 = 0,
    pressure: Pressure = .{},
    baseline_ns: i96 = 0,
    bad_ns: u64 = 0,
    good_ns: u64 = 0,

    /// Pause, process suspension and save gates earn neither pressure nor recovery
    /// credit. Queue stamps predating this boundary cannot age through the gap.
    pub fn resetWindow(self: *Overload, now_ns: i96) void {
        self.baseline_ns = now_ns;
        self.bad_ns = 0;
        self.good_ns = 0;
        self.pressure = .{};
    }

    pub fn observe(self: *Overload, now_ns: i96, elapsed_ns: u64, time: Time, feedback: Feedback) void {
        if (feedback.excluded) {
            self.resetWindow(now_ns);
            return;
        }
        const due = if (feedback.next_due_ms) |deadline| time.milliseconds -| deadline else 0;
        const runnable = feedback.admission_ready or if (feedback.next_due_ms) |deadline| deadline <= time.milliseconds else false;
        self.pressure = .{
            .due_ms = due,
            .admission_ms = if (feedback.oldest_admission_ns) |since| age(now_ns, @max(since, self.baseline_ns)) else 0,
            .authority_ms = if (runnable) age(now_ns, @max(feedback.sampled_ns, self.baseline_ns)) else 0,
        };
        const lag = self.pressure.maximum();
        if (lag >= high_ms) {
            self.good_ns = 0;
            self.bad_ns += elapsed_ns;
            if (self.bad_ns >= pressure_ns) {
                const next = @max(minimum_rate, self.rate_per_mille * 3 / 4);
                if (next != self.rate_per_mille) self.reductions +|= 1;
                self.rate_per_mille = next;
                self.overloaded = true;
                self.bad_ns = 0;
            }
        } else if (lag <= low_ms) {
            self.bad_ns = 0;
            self.good_ns += elapsed_ns;
            if (self.good_ns >= recovery_ns) {
                if (self.rate_per_mille < 1_000) self.probes +|= 1;
                // A probe reaching 1x has only established health at the lower
                // rate. Clear the episode after a further healthy dwell at 1x.
                if (self.rate_per_mille == 1_000) self.overloaded = false;
                self.rate_per_mille = @min(1_000, self.rate_per_mille + 100);
                self.good_ns = 0;
            }
        } else {
            self.bad_ns = 0;
            self.good_ns = 0;
        }
    }

    fn age(now_ns: i96, since_ns: i96) u64 {
        return @intCast(@max(0, @divTrunc(now_ns - since_ns, std.time.ns_per_ms)));
    }
};

pub const Status = struct {
    time: Time,
    paused: bool,
    rate_per_mille: u16,
    overloaded: bool,
    pressure: Pressure,
    reductions: u64,
    probes: u64,
    measured_per_mille: ?u16,
    view: View, // Same diagnostic cut as the requested rate and pressure.
};

/// Read-only presentation value. A running speed is measured, never the requested
/// multiplier. It is small enough to publish atomically without client locks.
pub const View = packed struct(u16) {
    state: enum(u2) { controlled, paused, warming, running } = .controlled,
    measured_per_mille: u10 = 0, // meaningful only in .running
    overloaded: bool = false,
    reserved: u3 = 0,
};

/// Approximately four trailing running seconds, in fixed 250 ms buckets. Keeping
/// the current bucket plus fifteen predecessors gives 3.75–4 s once full. Samples
/// crossing a bucket boundary split their actual advancement with integer carry;
/// varying heartbeat/render frequency does not give short intervals extra weight.
pub const Speed = struct {
    pub const bucket_ns = 250 * std.time.ns_per_ms;
    pub const bucket_count = 16;
    pub const warmup_ns = std.time.ns_per_s;
    const Bucket = struct { real_ns: u64 = 0, simulation_ns: u64 = 0 };

    buckets: [bucket_count]Bucket = @splat(.{}),
    current: usize = 0,
    real_ns: u64 = 0,
    simulation_ns: u64 = 0,

    pub fn record(self: *Speed, elapsed_ns: u64, advancement_ns: u64) void {
        var real_left = elapsed_ns;
        var simulation_left = advancement_ns;
        while (real_left != 0) {
            if (self.buckets[self.current].real_ns == bucket_ns) {
                self.current = (self.current + 1) % bucket_count;
                self.real_ns -= self.buckets[self.current].real_ns;
                self.simulation_ns -= self.buckets[self.current].simulation_ns;
                self.buckets[self.current] = .{};
            }
            const part = @min(real_left, bucket_ns - self.buckets[self.current].real_ns);
            const advanced: u64 = @intCast(@as(u128, simulation_left) * part / real_left);
            self.buckets[self.current].real_ns += part;
            self.buckets[self.current].simulation_ns += advanced;
            self.real_ns += part;
            self.simulation_ns += advanced;
            real_left -= part;
            simulation_left -= advanced;
        }
    }

    pub fn perMille(self: *const Speed) ?u16 {
        if (self.real_ns < warmup_ns) return null;
        return @intCast(@min(1_000, (@as(u128, self.simulation_ns) * 1_000 + self.real_ns / 2) / self.real_ns));
    }
};

pub const Driver = struct {
    time: Time = .{},
    paused: bool = false,
    previous_sample_ns: ?i96 = null,
    rate_per_mille: u16 = 1_000,
    scale_remainder: u16 = 0,
    speed: Speed = .{},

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
        if (elapsed <= 0 or elapsed > suspension_gap_ns) {
            self.speed = .{};
            return;
        }
        std.debug.assert(self.rate_per_mille <= 1_000);
        const scaled = @as(u64, @intCast(elapsed)) * self.rate_per_mille + self.scale_remainder;
        const before = self.time;
        self.time.advance(scaled / 1_000);
        self.scale_remainder = @intCast(scaled % 1_000);
        // Measure the admitted clock itself, including its conversion remainder
        // and saturation behavior, rather than reporting the selected multiplier.
        const before_ns = @as(u128, before.milliseconds) * std.time.ns_per_ms + before.sub_ms_ns;
        const after_ns = @as(u128, self.time.milliseconds) * std.time.ns_per_ms + self.time.sub_ms_ns;
        self.speed.record(@intCast(elapsed), @intCast(after_ns - before_ns));
    }

    pub fn setPaused(self: *Driver, paused: bool, now_ns: i96) void {
        // Charge the last running slice before a pause. A resume only resets the
        // baseline, including when the live task has not run during the pause.
        self.sample(now_ns);
        self.paused = paused;
        self.speed = .{};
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

test "world clock overload scales only future live increments with exact fractional carry" {
    var fine: Driver = .{ .rate_per_mille = 333 };
    var coarse = fine;
    fine.sample(0);
    coarse.sample(0);
    for (1..1_001) |step| fine.sample(@as(i96, @intCast(step)) * 1_001);
    coarse.sample(1_001_000);
    try std.testing.expectEqual(coarse.time, fine.time);
    try std.testing.expectEqual(@as(u32, 333_333), fine.time.sub_ms_ns);
    fine.rate_per_mille = 1_000;
    fine.sample(51_001_000);
    try std.testing.expectEqual(Time{ .milliseconds = 50, .sub_ms_ns = 333_333 }, fine.time);
    // Explicit simulation intervals have no implicit overload control.
    coarse.advance(std.time.ns_per_s);
    try std.testing.expectEqual(Time{ .milliseconds = 1_000, .sub_ms_ns = 333_333 }, coarse.time);

    var half: Driver = .{ .rate_per_mille = 500 };
    half.sample(0);
    half.sample(std.time.ns_per_s);
    try std.testing.expectEqual(@as(u64, 30), half.time.terrainTick());
    half.setPaused(true, 1_050 * std.time.ns_per_ms);
    half.setPaused(false, 100 * std.time.ns_per_s);
    half.sample(100_050 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 550), half.time.milliseconds);
    half.sample(200 * std.time.ns_per_s);
    half.sample(200_050 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u64, 575), half.time.milliseconds);
}

const OverloadTest = struct {
    controller: Overload = .{},
    now_ns: i96 = 0,

    fn ticks(self: *@This(), count: usize, lag_ms: u64) void {
        for (0..count) |_| {
            self.now_ns += sample_interval_ms * std.time.ns_per_ms;
            self.controller.observe(self.now_ns, sample_interval_ms * std.time.ns_per_ms, .{ .milliseconds = lag_ms }, .{ .sampled_ns = self.now_ns, .next_due_ms = 0 });
        }
    }
};

test "world clock overload requires sustained individual lag and probes recovery without debt" {
    var fixture: OverloadTest = .{};
    // Boundary and ephemeral waves: every clear sample breaks the bad window.
    fixture.ticks(100, 499);
    for (0..5) |_| {
        fixture.ticks(39, 500);
        fixture.ticks(1, 0);
    }
    try std.testing.expectEqual(@as(u16, 1_000), fixture.controller.rate_per_mille);
    try std.testing.expect(!fixture.controller.overloaded);
    fixture.ticks(40, 500);
    try std.testing.expectEqual(@as(u16, 750), fixture.controller.rate_per_mille);
    try std.testing.expect(fixture.controller.overloaded);
    fixture.ticks(40, 500);
    try std.testing.expectEqual(@as(u16, 562), fixture.controller.rate_per_mille);
    // The hysteresis band earns no upstep, and a short clear interval cannot
    // toggle overload. Sustained healthy intervals add ten percentage points.
    fixture.ticks(200, 151);
    fixture.ticks(99, 150);
    try std.testing.expectEqual(@as(u16, 562), fixture.controller.rate_per_mille);
    fixture.ticks(1, 150);
    try std.testing.expectEqual(@as(u16, 662), fixture.controller.rate_per_mille);
    try std.testing.expect(fixture.controller.overloaded);
    fixture.ticks(400, 0);
    try std.testing.expectEqual(@as(u16, 1_000), fixture.controller.rate_per_mille);
    try std.testing.expect(fixture.controller.overloaded);
    // A marginal machine can fail the final probe. It remains one episode.
    fixture.ticks(40, 500);
    try std.testing.expectEqual(@as(u16, 750), fixture.controller.rate_per_mille);
    try std.testing.expect(fixture.controller.overloaded);
    fixture.ticks(300, 0);
    try std.testing.expectEqual(@as(u16, 1_000), fixture.controller.rate_per_mille);
    try std.testing.expect(fixture.controller.overloaded);
    fixture.ticks(99, 0);
    try std.testing.expect(fixture.controller.overloaded);
    fixture.ticks(1, 0);
    try std.testing.expect(!fixture.controller.overloaded);
    fixture.ticks(400, 0);
    try std.testing.expectEqual(@as(u16, 1_000), fixture.controller.rate_per_mille);
    fixture.ticks(4_000, 500);
    try std.testing.expectEqual(@as(u16, Overload.minimum_rate), fixture.controller.rate_per_mille);
}

test "world clock overload separates stale runnable authority and admission from healthy waiting" {
    var controller: Overload = .{};
    const now = 10 * std.time.ns_per_s;
    // A full ledger, missing demand or a cold-read wait supplies no runnable
    // admission stamp. A stale idle checkpoint is not processing pressure.
    controller.observe(now, 50 * std.time.ns_per_ms, .{}, .{ .sampled_ns = 0 });
    try std.testing.expectEqual(Pressure{}, controller.pressure);
    controller.observe(now, 50 * std.time.ns_per_ms, .{}, .{ .sampled_ns = 0, .admission_ready = true });
    try std.testing.expectEqual(@as(u64, 10_000), controller.pressure.authority_ms);
    controller.observe(now, 50 * std.time.ns_per_ms, .{}, .{ .sampled_ns = now, .oldest_admission_ns = now - 700 * std.time.ns_per_ms });
    try std.testing.expectEqual(@as(u64, 700), controller.pressure.admission_ms);
    // The earliest accepted future deadline becomes runnable even if no new
    // checkpoint can arrive from the stalled executor.
    controller.observe(now, 50 * std.time.ns_per_ms, .{ .milliseconds = 99 }, .{ .sampled_ns = 0, .next_due_ms = 100 });
    try std.testing.expectEqual(Pressure{}, controller.pressure);
    controller.observe(now, 50 * std.time.ns_per_ms, .{ .milliseconds = 100 }, .{ .sampled_ns = 0, .next_due_ms = 100 });
    try std.testing.expectEqual(@as(u64, 10_000), controller.pressure.authority_ms);
}

test "world clock overload excludes save pause and suspension windows from both dwell and queue age" {
    var fixture: OverloadTest = .{};
    fixture.ticks(39, 500);
    fixture.controller.observe(100 * std.time.ns_per_s, 50 * std.time.ns_per_ms, .{ .milliseconds = 100_000 }, .{ .excluded = true });
    try std.testing.expectEqual(@as(u64, 0), fixture.controller.bad_ns);
    fixture.now_ns = 100 * std.time.ns_per_s;
    fixture.ticks(39, 500);
    try std.testing.expectEqual(@as(u16, 1_000), fixture.controller.rate_per_mille);
    fixture.ticks(1, 500);
    fixture.ticks(99, 0);
    // The service resets at both explicit pause transitions and heartbeat gaps.
    fixture.controller.resetWindow(200 * std.time.ns_per_s);
    fixture.now_ns = 200 * std.time.ns_per_s;
    fixture.controller.observe(fixture.now_ns, 50 * std.time.ns_per_ms, .{}, .{ .admission_ready = true, .oldest_admission_ns = 0 });
    try std.testing.expectEqual(Pressure{}, fixture.controller.pressure);
    fixture.ticks(98, 0);
    try std.testing.expectEqual(@as(u16, 750), fixture.controller.rate_per_mille);
    fixture.ticks(1, 0);
    try std.testing.expectEqual(@as(u16, 850), fixture.controller.rate_per_mille);
}

test "world clock measured speed weights mixed rates by running time independently of sample frequency" {
    var fine: Driver = .{};
    var sparse: Driver = .{};
    fine.sample(0);
    sparse.sample(0);
    for (1..81) |step| {
        fine.rate_per_mille = if (step <= 40) 1_000 else 500;
        fine.sample(@as(i96, @intCast(step)) * 50 * std.time.ns_per_ms);
    }
    for ([_]u64{ 700, 1_000, 1_150, 2_000, 2_001, 2_700, 3_000, 4_000 }) |ms| {
        sparse.rate_per_mille = if (ms <= 2_000) 1_000 else 500;
        sparse.sample(@as(i96, ms) * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(fine.time, sparse.time);
    try std.testing.expectEqual(@as(u64, 3_000), fine.time.milliseconds);
    try std.testing.expectEqual(@as(?u16, 750), fine.speed.perMille());
    try std.testing.expectEqualDeep(fine.speed, sparse.speed);
    try std.testing.expect(fine.speed.perMille().? != fine.rate_per_mille);
    // A full rolling replacement forgets the earlier faster intervals.
    for (81..161) |step| fine.sample(@as(i96, @intCast(step)) * 50 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(?u16, 500), fine.speed.perMille());
    try std.testing.expect(fine.speed.real_ns <= Speed.bucket_count * Speed.bucket_ns);

    // Advancement is observed after the clock mutation, even at timeline saturation.
    var saturated: Driver = .{ .time = .{ .milliseconds = std.math.maxInt(u64), .sub_ms_ns = std.time.ns_per_ms - 1 } };
    saturated.sample(0);
    saturated.sample(std.time.ns_per_s);
    try std.testing.expectEqual(@as(?u16, 0), saturated.speed.perMille());
}

test "world clock measured speed warms from fresh running time after pause reopen and suspension" {
    var driver: Driver = .{};
    driver.sample(0);
    for (1..20) |step| driver.sample(@as(i96, @intCast(step)) * 50 * std.time.ns_per_ms);
    try std.testing.expectEqual(null, driver.speed.perMille());
    driver.sample(std.time.ns_per_s);
    try std.testing.expectEqual(@as(?u16, 1_000), driver.speed.perMille());
    driver.setPaused(true, 1_025 * std.time.ns_per_ms);
    const paused_time = driver.time;
    driver.sample(120 * std.time.ns_per_s);
    driver.setPaused(false, 130 * std.time.ns_per_s);
    try std.testing.expectEqual(paused_time, driver.time);
    try std.testing.expectEqual(null, driver.speed.perMille());
    driver.rate_per_mille = 500;
    // Exactly one second is still a running interval.
    driver.sample(131 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(?u16, 500), driver.speed.perMille());
    const before_gap = driver.time;
    driver.sample(132 * std.time.ns_per_s + 1);
    try std.testing.expectEqual(before_gap, driver.time);
    try std.testing.expectEqual(null, driver.speed.perMille());
    driver.sample(133 * std.time.ns_per_s + 1);
    try std.testing.expectEqual(@as(?u16, 500), driver.speed.perMille());
    var reopened: Driver = .{ .time = driver.time, .paused = true };
    try std.testing.expectEqual(null, reopened.speed.perMille());
    reopened.setPaused(false, 200 * std.time.ns_per_s);
    try std.testing.expectEqual(driver.time, reopened.time);
    try std.testing.expectEqual(null, reopened.speed.perMille());
    // Explicit controlled advancement never pretends to measure a real-time ratio.
    reopened.advance(10 * std.time.ns_per_s);
    try std.testing.expectEqual(null, reopened.speed.perMille());
}
