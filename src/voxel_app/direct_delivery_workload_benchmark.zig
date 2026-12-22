//! Controlled-time bursts and a realtime sample through the ordinary WDS worker.
const std = @import("std");
const engine = @import("engine");
const wds = @import("world_data_service.zig");
const Service = wds.WorldDataService;
const Fixture = wds.DirectDeliveryWorkloadBenchmark;
const Bridge = wds.QuarryWorkloadBenchmark;
const Budget = @import("persistence/budget.zig").Budget;
const Time = wds.world_clock.Time;
const Identity = @import("warehouse_state.zig").Identity;
const options = @import("direct_workload_options");
const io = std.testing.io;
const phase_limit = 12 * std.time.ns_per_s;
const distant_first = 2001;
const distant_second = 2003;
const Scenario = enum { direct, competing, warehouse_only };

fn onWorker(service: *Service, value: anytype, comptime action: anytype) !void {
    const Call = struct {
        value: @TypeOf(value),
        result: anyerror!void = {},

        fn run(owner: *Service, raw: *anyopaque) void {
            const call: *@This() = @ptrCast(@alignCast(raw));
            call.result = action(owner, call.value);
        }
    };
    var call: Call = .{ .value = value };
    var bridge: Bridge.Call = .{ .context = &call, .run = Call.run };
    Bridge.invoke(service, &bridge);
    try call.result;
}

const Stamp = struct {
    wall: i96,
    cpu: i96,

    fn now() Stamp {
        return .{
            .wall = std.Io.Clock.awake.now(io).nanoseconds,
            .cpu = std.Io.Clock.cpu_process.now(io).nanoseconds,
        };
    }
};

fn ms(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

const Observer = struct {
    client: *wds.Client,
    packages: std.ArrayList(wds.ResponsePackage) = .empty,
    workbenches: u64 = 0,
    job_updates: u64 = 0,
    bytes: usize = 0,

    fn pump(self: *Observer, allocator: std.mem.Allocator) void {
        self.client.takePackages(&self.packages);
        for (self.packages.items) |*package| {
            for (package.responses.items) |response| if (response.workbench_refs) |refs| {
                self.workbenches += refs.len;
                self.bytes += refs.len * @sizeOf(@import("workbench_stream.zig").Snapshot);
            };
            for (package.regional_jobs.items) |update| {
                self.job_updates += 1;
                self.bytes += update.ownedBytes();
            }
            package.deinit(allocator);
        }
        self.packages.clearRetainingCapacity();
    }

    fn observe(service: *Service, count: usize) !Observer {
        const client = try service.createClient();
        const farthest = [2]u32{ center(@min(15, count - 1))[0], center(count - 1)[1] + 3 };
        for (3..farthest[0] / 32 + 1) |x| {
            for (3..farthest[1] / 32 + 1) |y| {
                _ = client.requestChunks(.{ @intCast(x), @intCast(y) }, 3, 4);
            }
        }
        _ = client.requestChunks(.{ 10, 3 }, 3, 4);
        return .{ .client = client };
    }
};

const Cut = struct {
    time_ms: u64 = 0,
    quiet: bool = false,
    live: usize = 0,
    watch_locations: usize = 0,
    payer_rows: usize = 0,
    shortfalls: usize = 0,
    producer_shortfalls: usize = 0,
    spatial_epochs: usize = 0,
    queued: usize = 0,
    steps: u64 = 0,
    candidates: u64 = 0,
    payer_references: u64 = 0,
    direct_previews: u64 = 0,
    freight_examinations: u64 = 0,
    warehouse_examinations: u64 = 0,
    warehouse_candidates: u64 = 0,
    warehouse_notifications: u64 = 0,
    m: Fixture.Metrics = undefined,

    fn sample(service: *Service, cut: *Cut) !void {
        const scheduler = &service.direct_workbench;
        const warehouse = service.warehouse_haul_opportunities.stats;
        cut.* = .{
            .time_ms = service.worker_state.time.milliseconds,
            .quiet = Fixture.quiet(service),
            .live = service.worker_state.warehouses.delivery_state.records.count(),
            .watch_locations = service.food_availability.locations.count(),
            .payer_rows = scheduler.payer_rows.count(),
            .shortfalls = service.direct_workbench_shortfalls.consumers.count(),
            .producer_shortfalls = service.direct_workbench_shortfalls.producers.count(),
            .spatial_epochs = scheduler.spatial.count(),
            .queued = Fixture.queuedWakes(service),
            .steps = scheduler.stats.examinations,
            .candidates = scheduler.stats.candidates,
            .payer_references = scheduler.stats.payer_references,
            .direct_previews = scheduler.stats.previews,
            .freight_examinations = service.workbench_freight.stats.examinations,
            .warehouse_examinations = warehouse.examinations,
            .warehouse_candidates = warehouse.candidate_examinations + warehouse.stock_claimant_examinations,
            .warehouse_notifications = warehouse.wake_visits,
            .m = service.test_direct_workload.?.*,
        };
        const started = cut.m.direct + cut.m.warehouse_in + cut.m.warehouse_out + cut.m.warehouse_rebalance +
            cut.m.distant_starts[0] + cut.m.distant_starts[1];
        try std.testing.expectEqual(started, cut.live + cut.m.completed);
        if (service.direct_workbench_retry_deadline != null or service.workbench_freight_retry_deadline != null or
            service.terminal_food_expiry_error != null or service.warehouse_haul_error != null) return error.WorkloadAuthorityFailed;
    }
};

fn settle(service: *Service, target: u64, observer: ?*Observer, deadline: i96) !Cut {
    var cut: Cut = .{};
    while (true) {
        try onWorker(service, &cut, Cut.sample);
        if (observer) |view| view.pump(service.allocator);
        cut.quiet = cut.time_ms >= target and cut.quiet;
        if (cut.quiet) return cut;
        if (Stamp.now().wall >= deadline) return cut;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
}

fn center(index: usize) [3]u32 {
    return .{ 100 + @as(u32, @intCast(index % 16)) * 5, 104 + @as(u32, @intCast(index / 16 % 16)) * 4, 100 + @as(u32, @intCast(index / 256)) * 5 };
}

const Workload = struct {
    count: usize,
    scenario: Scenario,
    money: *Budget,
    metrics: Fixture.Metrics,
    payers: [4]Identity = undefined,

    fn setup(service: *Service, self: *Workload) !void {
        service.test_direct_workload = &self.metrics;
        for (0..self.count) |i| {
            const at = center(i);
            const plank = i % 3 != 0;
            try Fixture.bench(service, 2 * i + 1, at, if (plank) .planks else .cement, if (plank) .planks else .cement, 4);
            try Fixture.bench(service, 2 * i + 2, .{ at[0], at[1] + 2, at[2] }, if (plank) .pallets else .plain_concrete, .none, 0);
        }
        const payer_cells = [4][3]u32{ .{ 104, 112, 112 }, .{ 165, 112, 112 }, .{ 104, 158, 112 }, .{ 165, 158, 112 } };
        for (&self.payers, payer_cells) |*payer, at| payer.* = try Fixture.warehouse(service, at, .{ 5, 5 }, .food_crate, .requesting, 0);
        if (self.scenario != .direct) {
            for ([_][3]u32{ .{ 107, 109, 124 }, .{ 159, 149, 124 }, .{ 107, 149, 124 }, .{ 159, 109, 124 } }, 0..) |at, i| {
                _ = try Fixture.warehouse(service, at, .{ 5, 5 }, if (i < 2) .planks else .cement, .normal, 8);
            }
        }
        if (self.scenario != .warehouse_only) {
            try Fixture.bench(service, distant_first, .{ 320, 112, 100 }, .planks, .planks, 1);
            try Fixture.bench(service, distant_first + 1, .{ 340, 112, 100 }, .pallets, .none, 0);
            try Fixture.bench(service, distant_second, .{ 320, 124, 100 }, .cement, .cement, 1);
            try Fixture.bench(service, distant_second + 1, .{ 330, 124, 100 }, .plain_concrete, .none, 0);
            const distant_payer = try Fixture.warehouse(service, .{ 320, 112, 114 }, .{ 1, 1 }, .food_crate, .requesting, 0);
            try Fixture.replenish(service, distant_payer, 2_000);
            try Fixture.enable(service, distant_first);
            try Fixture.enable(service, distant_first + 1);
            try Fixture.enable(service, distant_second + 1);
        }
        for (0..self.count) |i| {
            try Fixture.enable(service, 2 * i + 1);
            if (i % 8 != 0) try Fixture.enable(service, 2 * i + 2);
        }
    }

    fn reset(service: *Service, self: *Workload) !void {
        _ = service;
        self.metrics.resetWindow();
        self.money.peak.store(self.money.stats().used, .release);
    }

    fn release(service: *Service, self: *Workload) !void {
        try reset(service, self);
        for (self.payers) |payer| try Fixture.replenish(service, payer, 48_000);
        for (0..self.count) |i| if (i % 8 == 0) try Fixture.enable(service, 2 * i + 2);
        if (self.scenario != .warehouse_only) try Fixture.enable(service, distant_second);
    }
};

const ControlledRelease = struct {
    workload: *Workload,
    at: Time,

    fn run(service: *Service, release: ControlledRelease) !void {
        // Keep the due distant handover and the dense wake in the next worker turn.
        try Fixture.advanceForRelease(service, release.at);
        try Workload.release(service, release.workload);
    }
};

fn percentile95(before: Cut, after: Cut) u64 {
    const target = (after.m.turns - before.m.turns) * 95;
    var seen: u64 = 0;
    for (before.m.turn_histogram, after.m.turn_histogram, 0..) |previous, current, level| {
        if (current == previous) continue;
        seen += current - previous;
        if (seen * 100 >= target) return @as(u64, 2) << @as(u6, @intCast(level));
    }
    return 0;
}

fn report(phase: []const u8, started: Stamp, prior: Cut, cut: Cut, memory: *Budget, observer: ?*Observer) void {
    const now = Stamp.now();
    const stats = memory.stats();
    std.debug.print(
        "{s} quiet={} sim_ms={d} wall_ms={d:.3} cpu_ms={d:.3}" ++
            " delivery_direct={d} direct_cement={d} warehouse_in={d} warehouse_out={d} warehouse_out_cement={d} rebalance={d} completed={d} live={d}" ++
            " steps={d} candidates={d} previews={d} payer_refs={d}" ++
            " warehouse_steps={d} freight_steps={d} warehouse_candidates={d} warehouse_previews={d} warehouse_wake_refs={d}" ++
            " watches={d} payer_rows={d} shortfalls={d} producer_shortfalls={d} spatial_epochs={d} queued={d} peak_queued={d}" ++
            " retained_bytes={d} peak_bytes={d} turns={d}\n",
        .{
            phase,
            cut.quiet,
            cut.time_ms - prior.time_ms,
            ms(now.wall - started.wall),
            ms(now.cpu - started.cpu),
            cut.m.direct - prior.m.direct,
            cut.m.direct_cement - prior.m.direct_cement,
            cut.m.warehouse_in - prior.m.warehouse_in,
            cut.m.warehouse_out - prior.m.warehouse_out,
            cut.m.warehouse_out_cement - prior.m.warehouse_out_cement,
            cut.m.warehouse_rebalance - prior.m.warehouse_rebalance,
            cut.m.completed - prior.m.completed,
            cut.live,
            cut.steps - prior.steps,
            cut.candidates - prior.candidates,
            cut.direct_previews - prior.direct_previews,
            cut.payer_references - prior.payer_references,
            cut.warehouse_examinations - prior.warehouse_examinations,
            cut.freight_examinations - prior.freight_examinations,
            cut.warehouse_candidates - prior.warehouse_candidates,
            cut.m.freight_previews - prior.m.freight_previews,
            cut.warehouse_notifications - prior.warehouse_notifications,
            cut.watch_locations,
            cut.payer_rows,
            cut.shortfalls,
            cut.producer_shortfalls,
            cut.spatial_epochs,
            cut.queued,
            cut.m.max_queued_wakes,
            stats.used,
            stats.peak,
            cut.m.turns - prior.m.turns,
        },
    );
    std.debug.print("latency p95_turn_us_lt={d} max_turn_us={d:.1} max_lateness_ms={d}\n", .{
        percentile95(prior, cut), @as(f64, @floatFromInt(cut.m.max_turn_ns)) / std.time.ns_per_us, cut.m.max_arrival_late_ms,
    });
    if (observer) |view| {
        std.debug.print("publication workbench_records={d} regional_updates={d} payload_bytes={d}\n", .{ view.workbenches, view.job_updates, view.bytes });
        view.workbenches = 0;
        view.job_updates = 0;
        view.bytes = 0;
    }
}

fn newWindow(cut: Cut) Cut {
    var result = cut;
    result.m.resetWindow();
    return result;
}

fn drive(layout: *const engine.WorldLayout, count: usize, scenario: Scenario, observed: bool, followup_limit: i96) !void {
    var memory = Budget.init(std.heap.smp_allocator, std.math.maxInt(usize));
    defer if (memory.stats().used != 0) @panic("workload leaked service memory");
    var workload: Workload = .{
        .count = count,
        .scenario = scenario,
        .money = &memory,
        .metrics = .{
            .warehouse_only = scenario == .warehouse_only,
            .distant_receivers = .{ distant_first + 1, distant_second + 1 },
        },
    };
    const service = try Service.create(io, memory.allocator(), layout, .flat);
    defer service.destroy();
    var observation = if (observed) try Observer.observe(service, count) else null;
    defer if (observation) |*view| {
        view.pump(service.allocator);
        view.packages.deinit(service.allocator);
    };
    const observer = if (observation) |*view| view else null;

    std.debug.print("\nsize={d}+{d} scenario={s} observer={}\n", .{ count, count, @tagName(scenario), observed });
    const empty: Cut = .{ .m = .{ .warehouse_only = false, .distant_receivers = @splat(0) } };
    const setup_start = Stamp.now();
    onWorker(service, &workload, Workload.setup) catch |err| {
        std.debug.print("fixture_setup failed: {s}\n", .{@errorName(err)});
        return err;
    };
    const setup_end = Stamp.now();
    std.debug.print("fixture_setup wall_ms={d:.3} cpu_ms={d:.3}\n", .{ ms(setup_end.wall - setup_start.wall), ms(setup_end.cpu - setup_start.cpu) });
    const blocked = try settle(service, 0, observer, setup_end.wall + phase_limit);
    report("blocked", setup_end, empty, blocked, &memory, observer);
    try std.testing.expect(blocked.quiet);
    try std.testing.expectEqual(0, blocked.m.direct + blocked.m.warehouse_in + blocked.m.warehouse_out);
    if (scenario != .warehouse_only) try std.testing.expectEqual(1, blocked.m.distant_starts[0]);

    try onWorker(service, &workload, Workload.reset);
    const idle_start = Stamp.now();
    var idle = blocked;
    for (1..11) |n| {
        const target = Time{ .milliseconds = n * 100 };
        try service.advanceTo(target);
        idle = try settle(service, target.milliseconds, observer, idle_start.wall + phase_limit);
    }
    report("idle", idle_start, newWindow(blocked), idle, &memory, observer);
    try std.testing.expectEqual(blocked.steps, idle.steps);
    try std.testing.expectEqual(blocked.freight_examinations, idle.freight_examinations);

    const replenish_start = Stamp.now();
    const target = if (scenario == .warehouse_only) idle.time_ms else blocked.m.first_distant_arrival;
    const release: ControlledRelease = .{ .workload = &workload, .at = .{ .milliseconds = target } };
    try onWorker(service, release, ControlledRelease.run);
    const burst = try settle(service, target, observer, replenish_start.wall + phase_limit);
    report("replenish", replenish_start, newWindow(idle), burst, &memory, observer);
    std.debug.print("release_ms={d} earliest_dispatch_ms={?d}\n", .{ target, burst.m.earliest_dispatch_ms });
    if (burst.m.earliest_dispatch_ms) |earliest| try std.testing.expectEqual(target, earliest);
    if (scenario != .warehouse_only) {
        std.debug.print("distant paid_completed={d} new_starts={d} new_start_ms={d} dense_direct_before_new={d} steps_to_new={d}\n", .{
            burst.m.distant_finishes[0], burst.m.distant_starts[1], burst.m.distant_start_at[1], burst.m.distant_dense_starts[1], burst.m.distant_step[1] -| idle.steps,
        });
        try std.testing.expectEqual(1, burst.m.distant_finishes[0]);
        try std.testing.expectEqual(1, burst.m.distant_starts[1]);
        try std.testing.expectEqual(target, burst.m.distant_start_at[1]);
        try std.testing.expectEqual(0, burst.m.max_arrival_late_ms);
    }
    if (!burst.quiet) return;
    if (scenario == .direct) {
        var unmatched: Fixture.Unmatched = .{ .count = count };
        try onWorker(service, &unmatched, Fixture.Unmatched.check);
        std.debug.print("unmatched material_requests={d} with_cooling_producer={d} with_ready_producer={d}\n", .{ unmatched.missing, unmatched.cooling, unmatched.ready });
        try std.testing.expectEqual(0, unmatched.ready);
    }

    try onWorker(service, &workload, Workload.reset);
    const drain_start = Stamp.now();
    var drained = burst;
    // Supply and deadline work share the same executor. Keep the service clock
    // at each cut while it admits due work, then advance one world second.
    for (1..41) |second| {
        const next = target + second * 1000;
        try service.advanceTo(.{ .milliseconds = next });
        drained = try settle(service, next, observer, drain_start.wall + followup_limit);
        if (!drained.quiet) break;
    }
    report("followup", drain_start, newWindow(burst), drained, &memory, observer);
}

fn realtime(layout: *const engine.WorldLayout, count: usize, scenario: Scenario, duration_ms: u32) !void {
    var memory = Budget.init(std.heap.smp_allocator, std.math.maxInt(usize));
    defer if (memory.stats().used != 0) @panic("workload leaked service memory");
    var workload: Workload = .{
        .count = count,
        .scenario = scenario,
        .money = &memory,
        .metrics = .{ .warehouse_only = scenario == .warehouse_only, .distant_receivers = .{ distant_first + 1, distant_second + 1 } },
    };
    const service = try Service.createRealtime(io, memory.allocator(), layout, .flat);
    defer service.destroy();
    try onWorker(service, &workload, Workload.setup);
    service.setClockPaused(false);
    const blocked_start = Stamp.now();
    const blocked = try settle(service, 0, null, blocked_start.wall + phase_limit);
    if (!blocked.quiet) return error.RealtimeWorkloadDidNotWarmUp;
    std.debug.print("\nsize={d}+{d} scenario={s} observer=false clock=realtime\n", .{ count, count, @tagName(scenario) });

    const started = Stamp.now();
    try onWorker(service, &workload, Workload.release);
    var elapsed: u32 = 0;
    while (elapsed < duration_ms) {
        const sample_ms = @min(duration_ms - elapsed, 6_000);
        try std.Io.sleep(io, .fromMilliseconds(sample_ms), .awake);
        elapsed += sample_ms;
        var active: Cut = .{};
        try onWorker(service, &active, Cut.sample);
        const clock = service.clockStatus();
        report("realtime_replenish", started, newWindow(blocked), active, &memory, null);
        std.debug.print("clock measured_per_mille={?d} rate_per_mille={d} reductions={d} overloaded={}\n", .{
            clock.measured_per_mille, clock.rate_per_mille, clock.reductions, clock.overloaded,
        });
    }
}

test "direct delivery service workload benchmark" {
    if (@import("builtin").mode != .fast) return error.ReleaseFastRequired;
    const layout = try engine.WorldLayout.init(.{ .size_in_chunks = .{ 32, 16, 8 } });
    if (options.live_competing_ms != 0) return realtime(&layout, 500, .competing, options.live_competing_ms);
    if (options.observed_followup_ms != 0) {
        const followup_limit = @as(i96, options.observed_followup_ms) * std.time.ns_per_ms;
        return drive(&layout, 500, .competing, true, followup_limit);
    }
    const sizes = [_]usize{ 20, 100, 500 };
    if (options.count != 0 and std.mem.indexOfScalar(usize, &sizes, options.count) == null) return error.InvalidWorkloadSize;
    for (sizes) |count| {
        if (options.count != 0 and options.count != count) continue;
        for ([_]bool{ false, true }) |observed| {
            for ([_]Scenario{ .direct, .competing, .warehouse_only }) |scenario| try drive(&layout, count, scenario, observed, phase_limit);
        }
    }
    if (options.count == 0 or options.count == 500) {
        for ([_]Scenario{ .direct, .competing, .warehouse_only }) |scenario| try realtime(&layout, 500, scenario, 6_000);
    }
}
