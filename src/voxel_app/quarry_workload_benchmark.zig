//! Opt-in CPU workload. Nothing in this file is imported by normal test roots.
//! Setup places supported pallets directly, then uses real recognition/certification.
//! Every timed source removal, phase event and handover is automatic service work.
const std = @import("std");
const engine = @import("engine");
const service_module = @import("world_data_service.zig");
const Service = service_module.WorldDataService;
const Client = service_module.Client;
const Bridge = service_module.QuarryWorkloadBenchmark;
const Time = service_module.world_clock.Time;
const persistence = service_module.persistence;
const storage = @import("persistence/storage.zig");
const format = @import("persistence/format.zig");
const Budget = @import("persistence/budget.zig").Budget;
const warehouse_wire = @import("persistence/warehouses.zig");
const zones = @import("extraction_zone_state.zig");
const Cache = @import("regional_job_client.zig").Cache;
const job_stream = @import("regional_job_stream.zig");
const options = @import("quarry_workload_options");
const io = std.testing.io;

const Pattern = enum { dense, dispersed, long, pinned };
const Observers = enum { none, active, slow };
const Config = struct {
    sites: u32 = options.sites,
    active_limit: usize = if (options.active_limit == 0) (warehouse_wire.Limits{}).max_deliveries else options.active_limit,
    image_bytes: usize = if (options.image_bytes == 0) (warehouse_wire.Limits{}).max_bytes else options.image_bytes,
    pattern: Pattern = std.meta.stringToEnum(Pattern, options.pattern) orelse @compileError("quarry-pattern must be dense, dispersed, long, or pinned"),
    observers: Observers = std.meta.stringToEnum(Observers, options.observers) orelse @compileError("quarry-observers must be none, active, or slow"),
    clients: u32 = options.clients,
    observer_sites: u32 = options.observer_sites,
    report_ms: u64 = options.report_ms,
    full_sample_ms: u64 = options.full_sample_ms,
    warmup_ms: u64 = options.warmup_ms,
    stagger_ms: u64 = options.stagger_ms,
    duration_ms: u64 = options.duration_ms,
    step_ms: u32 = options.step_ms,
    client_period_ms: u32 = options.client_period_ms,
    client_burst: u32 = options.client_burst,
    seed: u64 = options.seed,
    realtime: bool = options.realtime,
    pressure_ms: u64 = options.pressure_ms,
    pressure_before_fill: bool = options.pressure_before_fill,

    fn validate(self: Config) !void {
        if (self.sites == 0 or self.sites > 4096 or self.active_limit == 0 or self.image_bytes == 0 or self.step_ms == 0 or self.duration_ms == 0 or
            self.client_period_ms == 0 or self.clients == 0 or self.clients > 16 or
            self.stagger_ms > self.warmup_ms or (self.pressure_ms != 0 and !self.realtime) or
            (self.pattern == .pinned and (self.sites < 2 or self.stagger_ms != 0))) return error.InvalidWorkloadOptions;
    }

    fn storageLimits(self: Config) storage.Limits {
        return .{ .warehouses = .{ .max_deliveries = self.active_limit, .max_bytes = self.image_bytes } };
    }

    fn observedSites(self: Config) u32 {
        return if (self.observers == .none) 0 else if (self.observer_sites == 0) self.sites else @min(self.sites, self.observer_sites);
    }
};

test "quarry simulation workload benchmark" {
    if (@import("builtin").mode != .fast) return error.SkipZigTest;
    const config: Config = .{};
    try config.validate();
    std.debug.print("\nquarry_workload version=5 zig={s} optimize={s} arch={s} os={s} allocator=tracked_smp active_delivery_limit={d} warehouse_image_limit_bytes={d} benchmark_active_override={d} benchmark_image_override={d} warehouse_limit=4096 pending_commands=256 scheduler_examinations=256 scheduler_starts=16 due_events_per_pass=128 autosave_wall_ms=60000\n", .{
        @import("builtin").zig_version_string, @tagName(@import("builtin").mode), @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag),
        config.active_limit,                   config.image_bytes,                options.active_limit,                  options.image_bytes,
    });
    if (options.suite) {
        if (config.realtime) return error.SuiteUsesControlledTime;
        var unobserved: ?Outcome = null;
        for ([_]u32{ 1, 16, 64, 128 }) |sites| for ([_]Pattern{ .dense, .dispersed }) |pattern| {
            var sample = config;
            sample.sites = sites;
            sample.pattern = pattern;
            sample.observers = .none;
            const outcome = try run(sample);
            if (sites == 128 and pattern == .dense) unobserved = outcome;
        };
        for ([_]Pattern{ .long, .pinned }) |pattern| {
            var sample = config;
            sample.sites = 128;
            sample.pattern = pattern;
            sample.observers = .none;
            _ = try run(sample);
        }
        for ([_]Observers{ .active, .slow }) |observers| {
            var sample = config;
            sample.sites = 128;
            sample.pattern = .dense;
            sample.observers = observers;
            const observed = try run(sample);
            if (!std.meta.eql(unobserved.?, observed)) return error.WorkloadObservationChangedOutcome;
        }
    } else _ = try run(config);
}

const Stamp = struct {
    wall: i96,
    cpu: i96,
    fn now() Stamp {
        return .{ .wall = std.Io.Clock.awake.now(io).nanoseconds, .cpu = std.Io.Clock.cpu_process.now(io).nanoseconds };
    }
    fn elapsed(self: Stamp) Stamp {
        const end = now();
        return .{ .wall = end.wall - self.wall, .cpu = end.cpu - self.cpu };
    }
};

/// The bridge invokes this once between executor turns, so samples and fixture
/// consumers never read/mutate authority concurrently with the service.
fn onWorker(service: *Service, context: anytype, comptime action: anytype) !void {
    const Context = struct {
        value: @TypeOf(context),
        failure: ?anyerror = null,
        fn call(owner: *Service, raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            action(owner, self.value) catch |err| {
                self.failure = err;
            };
        }
    };
    var state: Context = .{ .value = context };
    var call: Bridge.Call = .{ .context = &state, .run = Context.call };
    Bridge.invoke(service, &call);
    if (state.failure) |err| return err;
}

const Site = struct { bounds: zones.Bounds, warehouse: [3]u32 };
const world_chunks: [3]u32 = .{ 512, 512, 4 };
const world_blocks: [3]u32 = .{ 16_384, 16_384, 128 };
const editor_minimum: [3]u32 = .{ world_blocks[0] - 128, world_blocks[1] - 128, 48 };

/// Pure fixture geometry. Validate every coordinate before a seed can reach a
/// chunk-ID encoder, including the 64-column grid admitted by the CLI.
const Grid = struct {
    count: u32,
    columns: u32,
    spacing: u32,
    origin: u32,
    pattern: Pattern,

    fn init(config: Config) !Grid {
        if (config.sites == 0 or config.sites > 4096) return error.InvalidWorkloadOptions;
        var columns = std.math.sqrt(config.sites);
        if (columns * columns < config.sites) columns += 1;
        const spacing: u32 = if (config.pattern == .dense or config.pattern == .pinned) 32 else 256;
        const span = (columns - 1) * spacing;
        // Full 5x5 pallet body, its clearance halo and all courier endpoints.
        const extent: u32 = if (config.pattern == .long) 104 else 28;
        const available = @min(world_blocks[0], world_blocks[1]);
        if (span + extent >= available) return error.InvalidWorkloadGeometry;
        const origin = @min(256, (available - span - extent) / 32 * 32);
        if (origin < 32) return error.InvalidWorkloadGeometry;
        return .{ .count = config.sites, .columns = columns, .spacing = spacing, .origin = origin, .pattern = config.pattern };
    }

    fn site(self: Grid, index: u32) !Site {
        if (index >= self.count) return error.InvalidWorkloadGeometry;
        const x = self.origin + (index % self.columns) * self.spacing;
        const y = self.origin + (index / self.columns) * self.spacing;
        const result: Site = if (self.pattern == .pinned and index == 0)
            .{ .bounds = .{ .min = .{ 130, 130, 20 }, .size = .{ 1, 1, 1 } }, .warehouse = .{ 218, 130, 48 } }
        else
            .{ .bounds = .{ .min = .{ x + 2, y + 2, 40 }, .size = .{ 16, 16, 4 } }, .warehouse = .{ x + @as(u32, if (self.pattern == .long) 98 else 22), y + 6, 48 } };
        try result.bounds.validate(world_blocks, .{});
        // This fixture deliberately uses non-wrapping bodies and single-chunk
        // quarry layers; the authority's broader wrapped geometry stays intact.
        if (result.bounds.min[0] + result.bounds.size[0] > world_blocks[0] or
            result.warehouse[0] + 5 > world_blocks[0] or result.warehouse[1] + 5 > world_blocks[1]) return error.InvalidWorkloadGeometry;
        const geometry = try @import("warehouse_layout.zig").Geometry.fromMinimum(world_blocks, result.warehouse, .{ 5, 5 });
        try geometry.validate(world_blocks);
        return result;
    }
};

const Fixture = struct {
    a: std.mem.Allocator,
    config: Config,
    layout: engine.WorldLayout,
    store: storage.Store,
    store_open: bool = true,
    service: ?*Service = null,
    sites: []Site,
    initial_cells: u64 = 0,
    drained: u64 = 0,
    metrics: Bridge.Metrics = .{},
    monitoring_cpu_ns: i96 = 0,
    periodic_save: ?u64 = null,
    warmup_enabled: u32 = 0,

    fn init(self: *Fixture, a: std.mem.Allocator, config: Config, path: [:0]const u8) !void {
        const layout = try engine.WorldLayout.init(.{ .size_in_chunks = @bitCast(world_chunks) });
        const grid = try Grid.init(config);
        const descriptor = try format.encodeDescriptor(a, .{ .dimensions = world_chunks, .generator_id = format.generator_id, .seed = config.seed, .settings = &format.flat_settings });
        defer a.free(descriptor);
        var uuid: [16]u8 = undefined;
        try io.randomSecure(&uuid);
        const global = format.encodeGlobal(.{});
        const sites = try a.alloc(Site, config.sites);
        var initial_cells: u64 = 0;
        for (sites, 0..) |*site, index| {
            site.* = grid.site(@intCast(index)) catch |err| {
                a.free(sites);
                return err;
            };
            initial_cells += try site.bounds.volume();
        }
        const store = storage.Store.create(a, path, .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = &.{}, .player_count = 0 }, config.storageLimits()) catch |err| {
            a.free(sites);
            return err;
        };
        self.* = .{ .a = a, .config = config, .layout = layout, .store = store, .sites = sites, .initial_cells = initial_cells };
        errdefer self.deinit();
        // This fixture measures quarry execution and capture at prescribed occupancy.
        self.service = if (config.realtime)
            try Service.createPersistentRealtimeAutomationTestFixture(io, a, &self.layout, .{ .flat_seeded = config.seed }, &self.store, .{})
        else
            try Service.createPersistentAutomationTestFixture(io, a, &self.layout, .{ .flat_seeded = config.seed }, &self.store, .{});
        self.service.?.setClockPaused(true);
        try onWorker(self.service.?, self, seed);
    }

    fn deinit(self: *Fixture) void {
        if (self.service) |service| service.destroy();
        if (self.store_open) self.store.deinit();
        self.a.free(self.sites);
    }

    fn seed(service: *Service, self: *Fixture) !void {
        return seedInner(service, self) catch |err| {
            const live = service.budget.?.stats();
            std.debug.print("quarry_setup_refused pattern={s} sites={d} warehouses={d} quarries={d} live_used_bytes={d} live_peak_bytes={d} live_limit_bytes={d} live_rejections={d} error={s}\n", .{
                @tagName(self.config.pattern), self.config.sites, service.worker_state.warehouses.records.count(), service.worker_state.zones.records.items.len, live.used, live.peak, service.limits.live_bytes, live.rejections, @errorName(err),
            });
            return err;
        };
    }

    fn seedInner(service: *Service, self: *Fixture) !void {
        for (self.sites) |site| {
            for (0..5) |y| for (0..5) |x| try Bridge.pallet(service, .{ site.warehouse[0] + @as(u32, @intCast(x)), site.warehouse[1] + @as(u32, @intCast(y)), site.warehouse[2] });
            _ = try Bridge.registerWarehouse(service, site.warehouse);
        }
        for (self.sites) |site| _ = try Bridge.registerQuarry(service, site.bounds);
        if (self.config.pattern == .pinned) try Bridge.enableQuarries(service, false, true);
        if (self.config.stagger_ms != 0) try Bridge.enableQuarries(service, false, false);
        if (service.worker_state.zones.material_counts.occupied != self.initial_cells) return error.InvalidWorkloadSourceCount;
        service.test_workload_metrics = &self.metrics;
    }

    fn enableOthers(service: *Service, _: *Fixture) !void {
        try Bridge.enableQuarries(service, true, true);
    }

    fn consume(service: *Service, self: *Fixture) !void {
        self.drained += try Bridge.drainStock(service);
    }

    const Activation = struct { fixture: *Fixture, origin_ms: u64 };
    fn enableDue(service: *Service, activation: Activation) !void {
        const self = activation.fixture;
        if (self.config.stagger_ms == 0 or self.warmup_enabled == self.config.sites) return;
        // Admitted live time can be ahead of this between-turn callback. The
        // executor's acceptance time must have reached the site's enable time.
        if (service.worker_state.time.milliseconds < activation.origin_ms) return;
        const elapsed_ms = service.worker_state.time.milliseconds - activation.origin_ms;
        for (service.worker_state.zones.records.items, 0..) |record, index| {
            if (record.enabled or enableDelay(@intCast(index), self.config.stagger_ms) > elapsed_ms) continue;
            if (try service.worker_state.zones.setEnabled(record.id, true)) {
                service.quarry_opportunities.wakeQuarry(record.id, false);
                service.lifecycle.unsaved_work = true;
                self.warmup_enabled += 1;
            }
        }
    }

    fn beginWindow(service: *Service, self: *Fixture) !void {
        self.metrics.beginWindow(service.worker_state.time.milliseconds);
    }

    fn sample(self: *Fixture) !Snapshot {
        var snapshot: Snapshot = .{};
        try onWorker(self.service.?, &snapshot, Snapshot.read);
        self.monitoring_cpu_ns += snapshot.sample_cpu_ns;
        try self.verify(snapshot);
        return snapshot;
    }

    fn sampleLight(self: *Fixture) !Snapshot {
        var snapshot: Snapshot = .{ .full = false };
        try onWorker(self.service.?, &snapshot, Snapshot.read);
        self.monitoring_cpu_ns += snapshot.sample_cpu_ns;
        try self.verify(snapshot);
        return snapshot;
    }

    fn verify(self: *const Fixture, snapshot: Snapshot) !void {
        if (snapshot.remaining + snapshot.starts != self.initial_cells or snapshot.incoming != snapshot.live or
            snapshot.stock + self.drained != snapshot.handovers or
            (snapshot.full and (snapshot.cargo != snapshot.live or snapshot.promises != snapshot.live)) or snapshot.warehouse_obligations != snapshot.live or
            snapshot.quarry_obligations != snapshot.live or snapshot.slots != snapshot.extracting)
            return error.WorkloadResourceMismatch;
    }
};

/// Reproducible heterogeneous site ages, independent of spatial order. These
/// are ordinary enable times, never injected jobs or backdated schedules.
fn enableDelay(index: u32, spread_ms: u64) u64 {
    if (spread_ms == 0 or index == 0) return 0;
    var mixed = @as(u64, index) +% 0x9e3779b97f4a7c15;
    mixed = (mixed ^ (mixed >> 30)) *% 0xbf58476d1ce4e5b9;
    mixed = (mixed ^ (mixed >> 27)) *% 0x94d049bb133111eb;
    return (mixed ^ (mixed >> 31)) % spread_ms;
}

fn warmup(f: *Fixture, editor: *Editor, initial_time: u64) !void {
    if (f.config.warmup_ms == 0) return;
    const start = Stamp.now();
    var elapsed_ms: u64 = 0;
    var next_full_ms: u64 = 0;
    var next_report_ms = f.config.report_ms;
    var samples: u64 = 0;
    var next_autosave = start.wall + 60 * std.time.ns_per_s;
    var autosaves: u64 = 0;
    while (elapsed_ms < f.config.warmup_ms) {
        if (f.config.realtime) {
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        } else try f.service.?.advanceTo(.{ .milliseconds = initial_time + elapsed_ms + @min(f.config.warmup_ms - elapsed_ms, f.config.step_ms) });
        const observed_ms = f.service.?.worldTime().milliseconds - initial_time;
        if (f.config.realtime and observed_ms < @min(f.config.warmup_ms, elapsed_ms + f.config.step_ms)) continue;
        try onWorker(f.service.?, Fixture.Activation{ .fixture = f, .origin_ms = initial_time }, Fixture.enableDue);
        try onWorker(f.service.?, f, Fixture.consume);
        if (!f.config.realtime) try settle(f, &.{}, editor, false);
        const sample = if (f.config.full_sample_ms == 0 or observed_ms >= next_full_ms) full: {
            next_full_ms = observed_ms +| f.config.full_sample_ms;
            break :full try f.sample();
        } else try f.sampleLight();
        elapsed_ms = sample.time_ms - initial_time;
        samples += 1;
        const wall = std.Io.Clock.awake.now(io).nanoseconds;
        if (wall >= next_autosave) {
            f.periodic_save = f.service.?.requestSave(false);
            autosaves += 1;
            next_autosave = wall + 60 * std.time.ns_per_s;
        }
        if (f.config.report_ms != 0 and elapsed_ms >= next_report_ms) {
            std.debug.print("quarry_warmup_interval sim_ms={d} enabled={d} live={d} starts={d} handovers={d} drained={d}\n", .{
                elapsed_ms, if (f.config.stagger_ms == 0) f.config.sites else f.warmup_enabled, sample.live, sample.starts, sample.handovers, f.drained,
            });
            next_report_ms = elapsed_ms +| f.config.report_ms;
        }
    }
    if (f.config.stagger_ms != 0 and f.warmup_enabled != f.config.sites) return error.WorkloadWarmupIncomplete;
    const elapsed = start.elapsed();
    std.debug.print("quarry_warmup clock={s} requested_sim_ms={d} actual_sim_ms={d} enable_spread_ms={d} enabled={d} wall_s={d:.3} process_cpu_s={d:.3} samples={d} drained={d} autosaves_requested={d} injected_jobs=0 backdated_starts=0\n", .{
        if (f.config.realtime) "realtime" else "controlled", f.config.warmup_ms, elapsed_ms, f.config.stagger_ms, f.config.sites, seconds(elapsed.wall), seconds(elapsed.cpu), samples, f.drained, autosaves,
    });
}

const Snapshot = struct {
    full: bool = true,
    time_ms: u64 = 0,
    sub_ms_ns: u32 = 0,
    starts: u64 = 0,
    extraction_finishes: u64 = 0,
    handovers: u64 = 0,
    live: u64 = 0,
    extracting: u64 = 0,
    retained: u64 = 0,
    completed_retained: u64 = 0,
    remaining: u64 = 0,
    stock: u64 = 0,
    incoming: u64 = 0,
    cargo: u64 = 0,
    promises: u64 = 0,
    warehouse_obligations: u64 = 0,
    quarry_obligations: u64 = 0,
    slots: u64 = 0,
    due_events: usize = 0,
    oldest_overdue_ms: u64 = 0,
    pending_commands: usize = 0,
    ingress: usize = 0,
    oldest_command_ms: u64 = 0,
    capacity_quarries: usize = 0,
    ready_quarries: usize = 0,
    indexed_sources: usize = 0,
    metrics: Bridge.Metrics = .{},
    first_job_due_ms: u64 = 0,
    rate_per_mille: u16 = 1_000,
    clock_view: service_module.world_clock.View = .{},
    overloaded: bool = false,
    control_pressure: service_module.world_clock.Pressure = .{},
    reductions: u64 = 0,
    probes: u64 = 0,
    examinations: u64 = 0,
    sample_cpu_ns: i96 = 0,

    fn read(service: *Service, self: *Snapshot) !void {
        const cpu_start = std.Io.Clock.cpu_thread.now(io).nanoseconds;
        defer self.sample_cpu_ns = std.Io.Clock.cpu_thread.now(io).nanoseconds - cpu_start;
        const state = &service.worker_state;
        const warehouses = &state.warehouses;
        self.time_ms = state.time.milliseconds;
        const clock = service.clockStatus();
        self.rate_per_mille = clock.rate_per_mille;
        self.clock_view = clock.view;
        self.overloaded = clock.overloaded;
        self.control_pressure = clock.pressure;
        self.reductions = clock.reductions;
        self.probes = clock.probes;
        self.sub_ms_ns = state.time.sub_ms_ns;
        self.starts = warehouses.delivery_state.next_id - 1;
        self.retained = warehouses.delivery_state.records.count();
        self.remaining = state.zones.material_counts.occupied;
        var records = warehouses.records.valueIterator();
        while (records.next()) |record| {
            self.stock += record.stock;
            self.incoming += record.incoming;
            self.warehouse_obligations += record.obligations;
        }
        if (self.full) {
            var jobs = warehouses.delivery_state.records.valueIterator();
            while (jobs.next()) |job| {
                const schedule = job.quarrySchedule() orelse return error.NonQuarryWorkloadCargo;
                if (state.zones.recordAt(schedule.source_cell) == null or state.zones.cellAt(schedule.source_cell) != null) return error.WorkloadSourceNotRemoved;
                self.cargo += job.cargo;
                self.promises += job.remaining_promise;
                if (job.cargo != 0) {
                    self.live += 1;
                    if (schedule.phase == .extracting) self.extracting += 1;
                }
                if (job.id == 1) self.first_job_due_ms = schedule.arrival_due_ms;
            }
        } else {
            const metrics = service.test_workload_metrics orelse return error.WorkloadMetricsUnavailable;
            self.live = metrics.starts - metrics.handovers;
            self.extracting = metrics.starts - metrics.extraction_finishes;
            if (self.live != self.retained) return error.WorkloadCounterMismatch;
            if (warehouses.delivery_state.records.get(1)) |job| self.first_job_due_ms = job.work.quarry.arrival_due_ms;
        }
        self.handovers = self.starts - self.live;
        if (self.handovers != warehouses.delivery_state.retired_count) return error.WorkloadCounterMismatch;
        self.extraction_finishes = self.starts - self.extracting;
        self.completed_retained = self.retained - self.live;
        var counts = warehouses.quarry_work.counts.valueIterator();
        while (counts.next()) |count| {
            self.quarry_obligations += count.obligations;
            self.slots += count.extracting;
        }
        if (warehouses.quarry_work.peek()) |first| if (first.at <= self.time_ms) {
            for (warehouses.quarry_work.deadlines.items) |event| if (event.at <= self.time_ms) {
                self.due_events += 1;
                self.oldest_overdue_ms = @max(self.oldest_overdue_ms, self.time_ms - event.at);
            };
        };
        self.pending_commands = service.pending.len;
        self.examinations = service.quarry_opportunities.stats.examinations;
        var pending = service.pending.iterator();
        const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
        while (pending.next()) |command| self.oldest_command_ms = @max(self.oldest_command_ms, @as(u64, @intCast(@max(0, @divTrunc(now_ns - command.since, std.time.ns_per_ms)))));
        service.requests.mutex.lockUncancelable(io);
        self.ingress = service.requests.items.items.len;
        service.requests.mutex.unlock(io);
        for (service.quarry_opportunities.quarries.items) |quarry| {
            self.capacity_quarries += @intFromBool(quarry.queue == .capacity);
            self.ready_quarries += @intFromBool(quarry.queue == .ready);
            self.indexed_sources += quarry.sources.items.len;
        }
        if (service.test_workload_metrics) |metrics| {
            self.metrics = metrics.*;
            if (metrics.starts != self.starts or metrics.extraction_finishes != self.extraction_finishes or metrics.handovers != self.handovers) return error.WorkloadCounterMismatch;
        }
    }
};

const Observer = struct {
    client: *Client,
    cache: Cache = .{},
    bytes: u64 = 0,
    rows: u64 = 0,
    packages: u64 = 0,
    resyncs: u64 = 0,
    baselines: u64 = 0,
    deltas: u64 = 0,
    checks: u64 = 0,
    unavailable: u64 = 0,
    peak_jobs: usize = 0,
    cpu_ns: i96 = 0,
    active_identity_checks: u64 = 0,
    task_packages: u64 = 0,
    allocated_bytes: u64 = 0,
    max_package_bytes: usize = 0,
    max_package_rows: usize = 0,
    max_package_pages: usize = 0,
    max_package_history: usize = 0,
    max_apply_records: usize = 0,

    fn subscribe(self: *Observer, f: *Fixture) !void {
        _ = self.cache.acceptSession(f.service.?.world_session);
        for (f.sites[0..f.config.observedSites()]) |site| for ([_][3]u32{ site.bounds.min, site.warehouse }) |cell| {
            const coords: engine.ChunkCoords = .{ @intCast(cell[0] / 32), @intCast(cell[1] / 32), @intCast(cell[2] / 32) };
            const id = f.layout.encodeChunkCoords(coords);
            if (self.cache.regions.contains(id)) continue;
            const token = while (true) {
                const token = self.client.tryRequestChunksInMode(.{ coords[0], coords[1] }, coords[2], coords[2] + 1, .blocks) catch |err| {
                    if (err != error.Busy) return err;
                    try self.pump(f.a);
                    try std.Io.sleep(io, .fromMilliseconds(1), .awake);
                    continue;
                };
                break token;
            };
            try self.cache.subscribe(f.a, id, token);
        };
    }

    fn pump(self: *Observer, a: std.mem.Allocator) !void {
        const cpu_start = std.Io.Clock.cpu_thread.now(io).nanoseconds;
        defer self.cpu_ns += std.Io.Clock.cpu_thread.now(io).nanoseconds - cpu_start;
        var packages: std.ArrayList(service_module.ResponsePackage) = .empty;
        defer packages.deinit(a);
        self.client.takePackages(&packages);
        for (packages.items) |*package| {
            defer package.deinit(a);
            self.packages += 1;
            if (!self.cache.acceptSession(package.world_session)) return error.WorkloadObserverSession;
            if (package.regional_time) |time| self.cache.acceptTime(time);
            var packet_bytes: usize = if (package.regional_gate != null) @sizeOf(service_module.ResponsePackage) + package.regional_jobs.capacity * @sizeOf(job_stream.Update) else 0;
            var packet_rows: usize = 0;
            var packet_pages: usize = 0;
            var packet_history: usize = 0;
            var packet_active: usize = 0;
            for (package.regional_jobs.items) |update| {
                switch (update.data) {
                    .baseline => self.baselines += 1,
                    .changes => self.deltas += 1,
                    .check => self.checks += 1,
                    .unavailable => self.unavailable += 1,
                }
                self.bytes += update.ownedBytes();
                self.rows += switch (update.data) {
                    .baseline => |rows| rows.len,
                    .changes => |changes| changes.values.len,
                    .check, .unavailable => 0,
                };
                packet_bytes += update.ownedBytes() - @sizeOf(job_stream.Update);
                packet_rows += update.work.records;
                packet_pages += update.work.pages;
                packet_history += update.work.history;
                packet_active += update.work.active_checks;
                _ = try self.cache.apply(a, update);
                self.peak_jobs = @max(self.peak_jobs, self.cache.jobs.count());
                self.max_apply_records = @max(self.max_apply_records, self.cache.last_work.records);
            }
            self.active_identity_checks += packet_active;
            self.task_packages += @intFromBool(package.regional_gate != null);
            self.allocated_bytes += packet_bytes;
            self.max_package_bytes = @max(self.max_package_bytes, packet_bytes);
            self.max_package_rows = @max(self.max_package_rows, packet_rows);
            self.max_package_pages = @max(self.max_package_pages, packet_pages);
            self.max_package_history = @max(self.max_package_history, packet_history);
            if (packet_bytes > @sizeOf(service_module.ResponsePackage) + job_stream.maximum_payload_bytes or packet_rows > job_stream.regions_per_package * job_stream.page_size or
                packet_pages > job_stream.regions_per_package or packet_history > job_stream.regions_per_package * job_stream.history_limit or packet_active > job_stream.regions_per_package * job_stream.history_limit or
                self.max_apply_records > Cache.maximum_record_work) return error.WorkloadPublicationBound;
        }
        var regions = self.cache.regions.iterator();
        while (regions.next()) |entry| if (entry.value_ptr.resync) {
            self.client.tryResyncRegionalJobs(entry.key_ptr.*, entry.value_ptr.token) catch |err| {
                if (err == error.Busy) continue;
                return err;
            };
            entry.value_ptr.resync = false;
            self.resyncs += 1;
        };
        self.cache.clearDepartures();
    }

    fn ready(self: *const Observer) bool {
        var regions = self.cache.regions.valueIterator();
        while (regions.next()) |region| if (region.revision == null or region.resync) return false;
        return true;
    }
};

const ObserverCounters = struct {
    bytes: u64 = 0,
    rows: u64 = 0,
    packages: u64 = 0,
    resyncs: u64 = 0,
    baselines: u64 = 0,
    deltas: u64 = 0,
    checks: u64 = 0,
    unavailable: u64 = 0,
    peak_jobs: usize = 0,
    cpu_ns: i96 = 0,
    replicas: usize = 0,
    regions: usize = 0,
    active_identity_checks: u64 = 0,
    task_packages: u64 = 0,
    allocated_bytes: u64 = 0,
    max_package_bytes: usize = 0,
    max_package_rows: usize = 0,
    max_package_pages: usize = 0,
    max_package_history: usize = 0,
    max_apply_records: usize = 0,

    fn read(observers: []const Observer) ObserverCounters {
        var result: ObserverCounters = .{};
        for (observers) |observer| {
            result.bytes += observer.bytes;
            result.rows += observer.rows;
            result.packages += observer.packages;
            result.resyncs += observer.resyncs;
            result.cpu_ns += observer.cpu_ns;
            result.replicas += observer.cache.jobs.count();
            result.regions += observer.cache.regions.count();
            result.baselines += observer.baselines;
            result.deltas += observer.deltas;
            result.checks += observer.checks;
            result.unavailable += observer.unavailable;
            result.peak_jobs += observer.peak_jobs;
            result.active_identity_checks += observer.active_identity_checks;
            result.task_packages += observer.task_packages;
            result.allocated_bytes += observer.allocated_bytes;
            result.max_package_bytes = @max(result.max_package_bytes, observer.max_package_bytes);
            result.max_package_rows = @max(result.max_package_rows, observer.max_package_rows);
            result.max_package_pages = @max(result.max_package_pages, observer.max_package_pages);
            result.max_package_history = @max(result.max_package_history, observer.max_package_history);
            result.max_apply_records = @max(result.max_apply_records, observer.max_apply_records);
        }
        return result;
    }

    fn since(self: ObserverCounters, before: ObserverCounters) ObserverCounters {
        return .{
            .bytes = self.bytes - before.bytes,
            .rows = self.rows - before.rows,
            .packages = self.packages - before.packages,
            .resyncs = self.resyncs - before.resyncs,
            .cpu_ns = self.cpu_ns - before.cpu_ns,
            .replicas = self.replicas,
            .regions = self.regions,
            .baselines = self.baselines - before.baselines,
            .deltas = self.deltas - before.deltas,
            .checks = self.checks - before.checks,
            .unavailable = self.unavailable - before.unavailable,
            .peak_jobs = self.peak_jobs,
            .active_identity_checks = self.active_identity_checks - before.active_identity_checks,
            .task_packages = self.task_packages - before.task_packages,
            .allocated_bytes = self.allocated_bytes - before.allocated_bytes,
            .max_package_bytes = self.max_package_bytes,
            .max_package_rows = self.max_package_rows,
            .max_package_pages = self.max_package_pages,
            .max_package_history = self.max_package_history,
            .max_apply_records = self.max_apply_records,
        };
    }
};

const Editor = struct {
    const Trial = struct { first_ns: i96, id: ?u64 = null, admission_ns: i96 = 0, result_ns: i96 = 0, retries: u32 = 0 };
    client: *Client,
    trials: std.ArrayList(Trial) = .empty,
    next_submit: usize = 0,
    completed: usize = 0,
    busy: u64 = 0,

    fn offer(self: *Editor, a: std.mem.Allocator, count: usize) !void {
        for (0..count) |_| try self.trials.append(a, .{ .first_ns = 0 });
    }

    fn pump(self: *Editor, a: std.mem.Allocator) !void {
        var packages: std.ArrayList(service_module.ResponsePackage) = .empty;
        defer packages.deinit(a);
        self.client.takePackages(&packages);
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        for (packages.items) |*package| {
            defer package.deinit(a);
            for (package.responses.items) |response| if (response.operation) |result| {
                if (result.status != .success) return error.WorkloadClientEditRejected;
                // This endpoint contains no setup requests; request IDs start at one.
                const trial = &self.trials.items[@intCast(result.request_id - 1)];
                if (trial.result_ns != 0 or trial.id != result.request_id) return error.WorkloadDuplicateClientResult;
                trial.result_ns = now - trial.first_ns;
                self.completed += 1;
            };
        }
        var index = self.next_submit;
        while (index < self.trials.items.len) : (index += 1) {
            const trial = &self.trials.items[index];
            if (trial.first_ns == 0) trial.first_ns = std.Io.Clock.awake.now(io).nanoseconds;
            const pair = index / 2;
            const block: [3]u32 = .{ editor_minimum[0] + @as(u32, @intCast(pair % 64)), editor_minimum[1] + @as(u32, @intCast(pair / 64 % 64)), editor_minimum[2] };
            trial.id = self.client.trySubmitOperation(.{ .block = block, .action = if (index % 2 == 0) .{ .put = .snow } else .remove }) catch |err| {
                if (err != error.Busy) return err;
                trial.retries += 1;
                self.busy += 1;
                continue;
            };
            // Result slots are released only by takePackages above. Once full,
            // all later probes fail too, retaining their actual first attempt.
            if (index != self.next_submit) return error.WorkloadClientOrderChanged;
            trial.admission_ns = std.Io.Clock.awake.now(io).nanoseconds - trial.first_ns;
            self.next_submit += 1;
        }
    }
};

fn pump(f: *Fixture, observers: []Observer, editor: *Editor, allow_slow: bool) !void {
    try editor.pump(f.a);
    if (f.config.observers != .slow or allow_slow) for (observers) |*observer| try observer.pump(f.a);
}

fn settle(f: *Fixture, observers: []Observer, editor: *Editor, allow_slow: bool) !void {
    const Quiet = struct {
        admitted: Time,
        ready: bool = false,
        fn read(service: *Service, self: *@This()) !void {
            self.ready = Bridge.quiescent(service, self.admitted);
        }
    };
    // The atomic callback can run in a turn that drained clock input before
    // this admission. Readiness at an older worker time cannot fence this cut.
    const admitted = f.service.?.worldTime();
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 30 * std.time.ns_per_s;
    while (true) {
        try pump(f, observers, editor, allow_slow);
        const stats = f.service.?.quarrySchedulingStats();
        if (stats.idle or f.service.?.automaticStartsPaused()) {
            // An idle scheduler can still have a coalesced clock update or
            // thousands of due obligations. Fence that update on the worker;
            // never advance controlled time from a stale published sample.
            var quiet: Quiet = .{ .admitted = admitted };
            try onWorker(f.service.?, &quiet, Quiet.read);
            if (quiet.ready) return;
        }
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.WorkloadDidNotSettle;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
}

fn waitForSave(service: *Service, intent: u64, waiting: ?*std.Io.Event) !persistence.Status {
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 30 * std.time.ns_per_s;
    var notified = false;
    while (true) {
        const status = service.persistenceStatus();
        if (status.phase == .failed) {
            std.debug.print("quarry_save_failure expected_intent={d} observed_intent={d} error={s}\n", .{ intent, status.intent_id, status.error_name orelse "unknown" });
            return error.WorkloadSaveFailed;
        }
        if (status.intent_id == intent and !status.active and status.phase == .complete) return status;
        if (!notified) if (waiting) |event| {
            event.set(io);
            notified = true;
        };
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.WorkloadSaveTimeout;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
}

fn save(f: *Fixture, label: []const u8) !void {
    return saveMeasured(f, label, null);
}

fn saveMeasured(f: *Fixture, label: []const u8, waiting: ?*std.Io.Event) !void {
    const Context = struct {
        config: Config,
        label: []const u8,
        image: Bridge.TaskImage = undefined,
        result: Bridge.Capture = undefined,
        fn imageProbe(service: *Service, self: *@This()) !void {
            self.image = Bridge.taskImage(service) catch |err| {
                if (err == error.Capacity) {
                    const warehouses = service.worker_state.warehouses.records.count();
                    const active = service.worker_state.warehouses.delivery_state.records.count();
                    const required = try warehouse_wire.encodedSize(warehouses, active);
                    std.debug.print("quarry_image_refused pattern={s} sites={d} label={s} warehouses={d} active={d} required_bytes={d} image_limit_bytes={d} error={s}\n", .{
                        @tagName(self.config.pattern), self.config.sites, self.label, warehouses, active, required, service.store.?.limits.warehouses.max_bytes, @errorName(err),
                    });
                }
                return err;
            };
        }
        fn run(service: *Service, self: *@This()) !void {
            self.result = try Bridge.capture(service);
        }
    };
    const prior_intent = f.periodic_save;
    const wait_start = std.Io.Clock.awake.now(io).nanoseconds;
    if (prior_intent) |intent| {
        _ = try waitForSave(f.service.?, intent, waiting);
        f.periodic_save = null;
    }
    const prior_wait = std.Io.Clock.awake.now(io).nanoseconds - wait_start;
    var context: Context = .{ .config = f.config, .label = label };
    // This extra encode/free is a separate codec probe. The durable stopwatch
    // starts inside Bridge.capture, after this probe and worker dispatch.
    try onWorker(f.service.?, &context, Context.imageProbe);
    onWorker(f.service.?, &context, Context.run) catch |err| {
        const snapshot = try f.sample();
        std.debug.print("quarry_capture_refused pattern={s} sites={d} label={s} live={d} task_image_bytes={d} working_limit_bytes={d} error={s}\n", .{
            @tagName(f.config.pattern), f.config.sites, label, snapshot.live, context.image.bytes, f.service.?.limits.working_bytes, @errorName(err),
        });
        return err;
    };
    const capture = context.result;
    const status = try waitForSave(f.service.?, capture.intent, null);
    const process_cpu = std.Io.Clock.cpu_process.now(io).nanoseconds - capture.started_process_cpu_ns;
    const durable_wall = status.wal_committed_ns - capture.started_wall_ns;
    const snapshot = try f.sample();
    std.debug.print("quarry_capture pattern={s} sites={d} label={s} live={d} retained={d} completed_retained={d} task_image_bytes={d} task_preparation_bound_bytes={d} task_image_cpu_ms={d:.3} capture_cpu_ms={d:.3} capture_wall_ms={d:.3} durable_wall_ms={d:.3} capture_process_cpu_ms={d:.3} warehouse_bytes={d} terrain_sources={d} zone_bytes={d} working_reserved_bytes={d} output_capacity_bytes={d} source_release_ms={d:.3} prior_intent={d} prior_save_wait_ms={d:.3} durable_sequence={d}\n", .{
        @tagName(f.config.pattern),                                                                             f.config.sites,        label,          snapshot.live,           snapshot.retained, snapshot.completed_retained, context.image.bytes, context.image.preparation_bound_bytes, ms(context.image.cpu_ns), ms(capture.cpu_ns), ms(capture.wall_ns), ms(durable_wall), ms(process_cpu), capture.warehouse_bytes, capture.sources, capture.zone_bytes, capture.working_reserved_bytes, capture.output_capacity_bytes,
        ms(if (status.sources_released_ns == 0) 0 else status.sources_released_ns - status.capture_started_ns), prior_intent orelse 0, ms(prior_wait), status.durable_sequence,
    });
}

const Outcome = struct { time_ms: u64, starts: u64, handovers: u64, extracting: u64, live: u64, remaining: u64, stock: u64, drained: u64, retained: u64 };

const Occupancy = struct {
    minimum: ?u64 = null,
    median: ?u64 = null,
    maximum: ?u64 = null,
    samples: usize = 0,
    at_limit: usize = 0,
    at_least_100k: usize = 0,

    /// The filled cut is reported separately. Every statistic here describes
    /// only the same turnover samples; no samples means no measured extrema.
    fn summarize(values: []u64, active_limit: usize) Occupancy {
        if (values.len == 0) return .{};
        std.mem.sort(u64, values, {}, std.sort.asc(u64));
        var result: Occupancy = .{
            .minimum = values[0],
            .median = values[(values.len - 1) / 2],
            .maximum = values[values.len - 1],
            .samples = values.len,
        };
        for (values) |value| {
            result.at_limit += @intFromBool(value == active_limit);
            result.at_least_100k += @intFromBool(value >= 100_000);
        }
        return result;
    }
};

fn run(config: Config) !Outcome {
    return runCase(config) catch |err| {
        std.debug.print("quarry_failure pattern={s} sites={d} realtime={} observers={s} error={s}\n", .{ @tagName(config.pattern), config.sites, config.realtime, @tagName(config.observers), @errorName(err) });
        return err;
    };
}

fn runCase(config: Config) !Outcome {
    try config.validate();
    var memory: Budget = .init(std.heap.smp_allocator, std.math.maxInt(usize));
    const a = memory.allocator();
    defer if (memory.stats().used != 0) std.debug.panic("workload leaked {d} tracked bytes", .{memory.stats().used});
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try temporary.parent_dir.realPathFileAlloc(io, &temporary.sub_path, a);
    defer a.free(path);
    const setup_start = Stamp.now();
    var f: Fixture = undefined;
    try f.init(a, config, path);
    defer f.deinit();
    const setup = setup_start.elapsed();
    // Establish a durable seed before measuring automatic work. No task exists yet.
    try save(&f, "seed");
    var editor: Editor = .{ .client = try f.service.?.createClient() };
    defer editor.trials.deinit(a);
    const observers = try a.alloc(Observer, if (config.observers == .none) 0 else config.clients);
    defer a.free(observers);
    @memset(observers, .{ .client = undefined });
    defer for (observers) |*observer| observer.cache.deinit(a);

    const fill_start = Stamp.now();
    const initial_time = f.service.?.worldTime().milliseconds;
    if (config.pressure_ms != 0 and config.pressure_before_fill) {
        try onWorker(f.service.?, config.pressure_ms, Bridge.constrainRunnable);
    }
    try onWorker(f.service.?, Fixture.Activation{ .fixture = &f, .origin_ms = initial_time }, Fixture.enableDue);
    f.service.?.setClockPaused(false);
    if (config.pattern == .pinned) {
        const deadline = fill_start.wall + 30 * std.time.ns_per_s;
        while (f.service.?.quarrySchedulingStats().starts == 0) {
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.WorkloadPinnedStartTimeout;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        try onWorker(f.service.?, &f, Fixture.enableOthers);
    }
    try warmup(&f, &editor, initial_time);
    try settle(&f, &.{}, &editor, false);
    f.service.?.setClockPaused(true);
    const filled = try f.sample();
    const fill = fill_start.elapsed();
    if (filled.starts == 0) return error.WorkloadDidNotStart;

    const join_start = Stamp.now();
    for (observers) |*observer| {
        observer.client = try f.service.?.createClient();
        try observer.subscribe(&f);
    }
    while (true) {
        var ready = true;
        for (observers) |*observer| {
            try observer.pump(a);
            ready = ready and observer.ready();
        }
        if (ready) break;
        if (std.Io.Clock.awake.now(io).nanoseconds - join_start.wall > 30 * std.time.ns_per_s) return error.WorkloadObserverJoinTimeout;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    const join = join_start.elapsed();
    reportObservers(config, observers.len, "initial_join", join, ObserverCounters.read(observers));
    try reportObserverScopes(&f, observers, "initial_join", false);
    std.debug.print("quarry_fill pattern={s} sites={d} observers={s} clients={d} observed_sites_per_client={d} seed={d} initial_cells={d} setup_wall_ms={d:.3} setup_cpu_ms={d:.3} fill_wall_ms={d:.3} fill_cpu_ms={d:.3} starts={d} live={d} retained={d} first_arrival_ms={d} join_wall_ms={d:.3} join_process_cpu_ms={d:.3} tracked_used_bytes={d} tracked_peak_bytes={d}\n", .{
        @tagName(config.pattern), config.sites, @tagName(config.observers), observers.len, config.observedSites(), config.seed, f.initial_cells, ms(setup.wall), ms(setup.cpu), ms(fill.wall), ms(fill.cpu), filled.starts, filled.live, filled.retained, filled.first_job_due_ms, ms(join.wall), ms(join.cpu), memory.stats().used, memory.stats().peak,
    });
    try save(&f, "filled");

    const before = try f.sample();
    std.debug.print("quarry_clock initial_rate_per_mille={d} initial_reductions={d} test_pressure_wall_ms={d} pressure_before_fill={} constrained_starts_per_heartbeat={d} constrained_events_per_heartbeat={d}\n", .{
        before.rate_per_mille, before.reductions, config.pressure_ms, config.pressure_before_fill, @as(u8, @intFromBool(config.pressure_ms != 0)), @as(u8, @intFromBool(config.pressure_ms != 0)),
    });
    if (config.pressure_ms != 0 and !config.pressure_before_fill) {
        try onWorker(f.service.?, config.pressure_ms, Bridge.constrainRunnable);
    }
    try onWorker(f.service.?, &f, Fixture.beginWindow);
    const scheduler_before = f.service.?.quarrySchedulingStats();
    const observer_before = ObserverCounters.read(observers);
    const start = Stamp.now();
    const monitor_before = f.monitoring_cpu_ns;
    var offered_until: u64 = 0;
    var sampled_ms: u64 = 0;
    var slow_until: u64 = 0;
    var max_due: usize = 0;
    var max_overdue_ms: u64 = 0;
    var max_pending: usize = 0;
    var max_ingress: usize = 0;
    var max_client_backlog: usize = 0;
    var max_capacity_quarries: usize = 0;
    var max_oldest_command_ms: u64 = 0;
    var quiet_steps: u64 = 0;
    var quiet_examinations: u64 = 0;
    var full_samples: u64 = 0;
    var next_full_sample_ms: u64 = 0;
    var live_samples: std.ArrayList(u64) = .empty;
    defer live_samples.deinit(a);
    var minimum_sample_interval_ms: u64 = std.math.maxInt(u64);
    var maximum_sample_interval_ms: u64 = 0;
    var next_report_ms = config.report_ms;
    var snapshot = before;
    var next_autosave = start.wall + 60 * std.time.ns_per_s;
    var next_compaction = start.wall + 600 * std.time.ns_per_s;
    var autosaves_requested: u64 = 0;
    var minimum_rate = before.rate_per_mille;
    var maximum_due_pressure_ms: u64 = 0;
    var maximum_admission_pressure_ms: u64 = 0;
    var maximum_authority_pressure_ms: u64 = 0;
    var recovered_wall_ns: i96 = 0;
    try editor.offer(a, config.client_burst);
    f.service.?.setClockPaused(false);
    while (sampled_ms < config.duration_ms) {
        if (!config.realtime) {
            try settle(&f, observers, &editor, false);
            const advance_ms = @min(config.duration_ms - sampled_ms, config.step_ms);
            try f.service.?.advanceTo(.{ .milliseconds = before.time_ms + sampled_ms + advance_ms });
        } else try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        const elapsed_ms = f.service.?.worldTime().milliseconds - before.time_ms;
        const offers = elapsed_ms / config.client_period_ms;
        if (offers > offered_until) {
            try editor.offer(a, @intCast(offers - offered_until));
            offered_until = offers;
        }
        const release_slow = elapsed_ms >= slow_until + 10_000;
        if (release_slow) slow_until = elapsed_ms;
        try pump(&f, observers, &editor, release_slow);
        max_client_backlog = @max(max_client_backlog, editor.trials.items.len - editor.completed);
        const wall = std.Io.Clock.awake.now(io).nanoseconds;
        if (wall >= next_autosave) {
            f.periodic_save = f.service.?.requestSave(false);
            autosaves_requested += 1;
            next_autosave = wall + 60 * std.time.ns_per_s;
        }
        if (wall >= next_compaction) {
            f.service.?.requestCompaction();
            next_compaction = wall + 600 * std.time.ns_per_s;
        }
        if (config.realtime and elapsed_ms < @min(config.duration_ms, sampled_ms + config.step_ms)) continue;
        if (!config.realtime) try settle(&f, observers, &editor, release_slow);
        const previous_snapshot = snapshot;
        snapshot = if (config.full_sample_ms == 0 or elapsed_ms >= next_full_sample_ms) full: {
            full_samples += 1;
            next_full_sample_ms = elapsed_ms +| config.full_sample_ms;
            break :full try f.sample();
        } else try f.sampleLight();
        if (snapshot.starts == previous_snapshot.starts and snapshot.extraction_finishes == previous_snapshot.extraction_finishes and snapshot.handovers == previous_snapshot.handovers and previous_snapshot.stock == 0) {
            quiet_steps += 1;
            quiet_examinations += snapshot.examinations - previous_snapshot.examinations;
        }
        sampled_ms = snapshot.time_ms - before.time_ms;
        minimum_rate = @min(minimum_rate, snapshot.rate_per_mille);
        maximum_due_pressure_ms = @max(maximum_due_pressure_ms, snapshot.control_pressure.due_ms);
        maximum_admission_pressure_ms = @max(maximum_admission_pressure_ms, snapshot.control_pressure.admission_ms);
        maximum_authority_pressure_ms = @max(maximum_authority_pressure_ms, snapshot.control_pressure.authority_ms);
        if (minimum_rate < 1_000 and snapshot.rate_per_mille == 1_000 and !snapshot.overloaded and recovered_wall_ns == 0) recovered_wall_ns = wall - start.wall;
        try live_samples.append(a, snapshot.live);
        const sample_interval_ms = snapshot.time_ms - previous_snapshot.time_ms;
        minimum_sample_interval_ms = @min(minimum_sample_interval_ms, sample_interval_ms);
        maximum_sample_interval_ms = @max(maximum_sample_interval_ms, sample_interval_ms);
        max_due = @max(max_due, snapshot.due_events);
        max_overdue_ms = @max(max_overdue_ms, snapshot.oldest_overdue_ms);
        max_pending = @max(max_pending, snapshot.pending_commands);
        max_ingress = @max(max_ingress, snapshot.ingress);
        max_oldest_command_ms = @max(max_oldest_command_ms, snapshot.oldest_command_ms);
        max_capacity_quarries = @max(max_capacity_quarries, snapshot.capacity_quarries);
        if (config.report_ms != 0 and sampled_ms >= next_report_ms) {
            const interval = start.elapsed();
            std.debug.print("quarry_interval sim_ms={d} wall_s={d:.3} process_cpu_s={d:.3} live={d} extracting={d} starts={d} finishes={d} handovers={d} due={d} oldest_overdue_ms={d} pending={d} ingress={d} durable_sequence={d} rate_per_mille={d} overload={} control_due_ms={d} control_admission_ms={d} control_authority_ms={d} reductions={d} probes={d} speed_state={s} measured_per_mille={?d}\n", .{
                sampled_ms,              seconds(interval.wall), seconds(interval.cpu),            snapshot.live,                          snapshot.extracting,                    snapshot.starts - before.starts, snapshot.extraction_finishes - before.extraction_finishes, snapshot.handovers - before.handovers, snapshot.due_events,                                                                                    snapshot.oldest_overdue_ms, snapshot.pending_commands, snapshot.ingress, f.service.?.persistenceStatus().durable_sequence,
                snapshot.rate_per_mille, snapshot.overloaded,    snapshot.control_pressure.due_ms, snapshot.control_pressure.admission_ms, snapshot.control_pressure.authority_ms, snapshot.reductions,             snapshot.probes,                                           @tagName(snapshot.clock_view.state),   if (snapshot.clock_view.state == .running) @as(?u16, snapshot.clock_view.measured_per_mille) else null,
            });
            next_report_ms = sampled_ms +| config.report_ms;
        }
        try onWorker(f.service.?, &f, Fixture.consume);
    }
    if (!config.realtime) try settle(&f, observers, &editor, false);
    f.service.?.setClockPaused(true);
    try settle(&f, observers, &editor, false);
    const final = try f.sample();
    const elapsed = start.elapsed();
    const observer_turnover = ObserverCounters.read(observers).since(observer_before);
    const scheduler_after = f.service.?.quarrySchedulingStats();
    const status = f.service.?.persistenceStatus();
    const memory_stats = memory.stats();
    const monitor_cpu = f.monitoring_cpu_ns - monitor_before;
    const sim_seconds = @as(f64, @floatFromInt(final.time_ms - before.time_ms)) / 1000.0;
    const wall_seconds = seconds(elapsed.wall);
    const cpu_seconds = seconds(elapsed.cpu);
    const starts = final.starts - before.starts;
    const finishes = final.extraction_finishes - before.extraction_finishes;
    const handovers = final.handovers - before.handovers;
    const occupancy = Occupancy.summarize(live_samples.items, config.active_limit);
    const live_window = final.metrics.window orelse return error.WorkloadMetricsUnavailable;
    std.debug.print("quarry_clock_result minimum_rate_per_mille={d} final_rate_per_mille={d} overloaded={} reductions={d} probes={d} sampled_due_pressure_ms={d} sampled_admission_pressure_ms={d} sampled_authority_pressure_ms={d} recovered_wall_s={d:.3} unadvanced_wall_s={d:.3}\n", .{
        minimum_rate, final.rate_per_mille, final.overloaded, final.reductions, final.probes, maximum_due_pressure_ms, maximum_admission_pressure_ms, maximum_authority_pressure_ms, seconds(recovered_wall_ns), wall_seconds - sim_seconds,
    });
    std.debug.print("quarry_occupancy window=turnover target_live=100000 exact_min_live={d} exact_max_live={d} exact_min_at_sim_ms={d} live_transitions={d} exact_window_sim_ms={d} sampled_min_live={?d} sampled_median_live={?d} sampled_max_live={?d} samples={d} samples_at_least_100k={d} nominal_sample_interval_ms={d} actual_sample_interval_min_ms={d} actual_sample_interval_mean_ms={d:.3} actual_sample_interval_max_ms={d} sampled_span_ms={d} actual_samples_per_sim_s={d:.3}\n", .{
        live_window.minimum_live,                                                                  live_window.maximum_live,   live_window.minimum_at_ms - before.time_ms, live_window.live_transitions,                                                                     final.time_ms - before.time_ms, occupancy.minimum, occupancy.median, occupancy.maximum, occupancy.samples, occupancy.at_least_100k, config.step_ms, if (occupancy.samples == 0) 0 else minimum_sample_interval_ms,
        @as(f64, @floatFromInt(sampled_ms)) / @as(f64, @floatFromInt(@max(1, occupancy.samples))), maximum_sample_interval_ms, sampled_ms,                                 @as(f64, @floatFromInt(occupancy.samples)) * 1000 / @as(f64, @floatFromInt(@max(1, sampled_ms))),
    });
    std.debug.print("quarry_turnover pattern={s} sites={d} clock={s} observers={s} clients={d} step_ms={d} sim_s={d:.3} wall_s={d:.3} process_cpu_s={d:.3} sim_per_wall={d:.3} starts={d} finishes={d} handovers={d} starts_per_wall_s={d:.2} finishes_per_wall_s={d:.2} handovers_per_wall_s={d:.2} starts_per_sim_s={d:.2} handovers_per_sim_s={d:.2} handovers_per_cpu_s={d:.2}\n", .{
        @tagName(config.pattern), config.sites, if (config.realtime) "realtime" else "controlled", @tagName(config.observers),                     observers.len,                                    config.step_ms,                                    sim_seconds,                                   wall_seconds,                                     cpu_seconds,                                                      sim_seconds / wall_seconds,
        starts,                   finishes,     handovers,                                         @as(f64, @floatFromInt(starts)) / wall_seconds, @as(f64, @floatFromInt(finishes)) / wall_seconds, @as(f64, @floatFromInt(handovers)) / wall_seconds, @as(f64, @floatFromInt(starts)) / sim_seconds, @as(f64, @floatFromInt(handovers)) / sim_seconds, @as(f64, @floatFromInt(handovers)) / @max(cpu_seconds, 0.000001),
    });
    std.debug.print("quarry_state pattern={s} sites={d} observers={s} total_distinct_cargo={d} drained={d} stock={d} incoming={d} live={d} extracting={d} retained={d} completed_retained={d} peak_live={d} peak_extracting={d} peak_retained={d} peak_completed_retained={d} remaining={d} sampled_min_live={?d} sampled_median_live={?d} sampled_max_live={?d} samples={d} samples_at_active_limit={d} full_samples={d} full_sample_period_ms={d} candidates_per_start={d:.2} max_candidates={d} min_haul_ms={d} max_haul_ms={d} peak_completed_retained_at_ms={d}\n", .{
        @tagName(config.pattern),                                                                        config.sites,                 @tagName(config.observers), final.starts,              f.drained,                                   final.stock, final.incoming, final.live, final.extracting, final.retained, final.completed_retained, final.metrics.peak_live, final.metrics.peak_extracting, final.metrics.peak_retained, final.metrics.peak_completed_retained, final.remaining, occupancy.minimum, occupancy.median, occupancy.maximum, occupancy.samples, occupancy.at_limit, full_samples, config.full_sample_ms,
        @as(f64, @floatFromInt(final.metrics.candidate_visits)) / @as(f64, @floatFromInt(final.starts)), final.metrics.max_candidates, final.metrics.min_haul_ms,  final.metrics.max_haul_ms, final.metrics.peak_completed_retained_at_ms,
    });
    std.debug.print("quarry_pressure pattern={s} sites={d} observers={s} sampled_max_due={d} sampled_oldest_overdue_ms={d} max_event_overdue_ms={d} sampled_max_pending={d} sampled_max_ingress={d} sampled_oldest_command_ms={d} max_client_backlog={d} sampled_capacity_quarries={d} retention_blocks={d} examinations={d} graph_pairs={d} attempts={d} failures={d} indexed_sources={d} tracked_used_bytes={d} tracked_peak_bytes={d} terrain_live_peak_bytes={d} publication_peak_bytes={d} sample_cpu_ms={d:.3} quiet_steps={d} quiet_examinations={d} autosaves_requested={d} durable_sequence={d}\n", .{
        @tagName(config.pattern),                                           config.sites,                                                 @tagName(config.observers),                                 max_due,                                              max_overdue_ms,                                       live_window.max_event_overdue_ms, max_pending,       max_ingress,       max_oldest_command_ms,  max_client_backlog,                         max_capacity_quarries,
        scheduler_after.capacity_blocks - scheduler_before.capacity_blocks, scheduler_after.examinations - scheduler_before.examinations, scheduler_after.graph_pairs - scheduler_before.graph_pairs, scheduler_after.attempts - scheduler_before.attempts, scheduler_after.failures - scheduler_before.failures, final.indexed_sources,            memory_stats.used, memory_stats.peak, status.live_peak_bytes, status.construction_publication_peak_bytes, ms(monitor_cpu),
        quiet_steps,                                                        quiet_examinations,                                           autosaves_requested,                                        status.durable_sequence,
    });

    const drain_deadline = std.Io.Clock.awake.now(io).nanoseconds + 30 * std.time.ns_per_s;
    while (editor.completed != editor.trials.items.len) {
        try pump(&f, observers, &editor, true);
        if (std.Io.Clock.awake.now(io).nanoseconds >= drain_deadline) return error.WorkloadClientDrainTimeout;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    for (observers) |*observer| try observer.pump(a);
    const observer_whole = ObserverCounters.read(observers);
    const through_drain = join_start.elapsed();
    try reportClients(a, config, &editor, observers.len);
    reportObservers(config, observers.len, "turnover", elapsed, observer_turnover);
    reportObservers(config, observers.len, "join_through_drain", through_drain, observer_whole);
    try verifyObserverConvergence(&f, observers);
    try reportObserverScopes(&f, observers, "verified_final", true);
    try save(&f, "turnover");
    const saved = try f.sample();
    f.service.?.destroy();
    f.service = null;
    f.store.deinit();
    f.store_open = false;
    const open_start = Stamp.now();
    f.store = try storage.Store.open(a, path, config.storageLimits());
    f.store_open = true;
    const open = open_start.elapsed();
    const restore_start = Stamp.now();
    // The ordinary game constructor restores paused, so validation observes the
    // exact durable cut rather than racing a fresh automatic admission.
    f.service = try Service.createPersistentRealtimeAutomationTestFixture(io, a, &f.layout, .{ .flat_seeded = config.seed }, &f.store, .{});
    const restore = restore_start.elapsed();
    const restored = try f.sample();
    if (saved.time_ms != restored.time_ms or saved.sub_ms_ns != restored.sub_ms_ns or saved.starts != restored.starts or saved.live != restored.live or saved.extracting != restored.extracting or saved.stock != restored.stock or saved.incoming != restored.incoming or saved.remaining != restored.remaining or saved.retained != restored.retained) return error.WorkloadRestoreMismatch;
    const Canonical = struct {
        fn check(service: *Service, _: void) !void {
            const saved_time = try format.decodeGlobal(service.store.?.global);
            if (!std.meta.eql(saved_time, service.worker_state.time) or !std.meta.eql(saved_time, service.worldTime()) or !service.automaticStartsPaused()) return error.WorkloadRestoreMismatch;
            const bytes = try warehouse_wire.encodeState(service.allocator, &service.worker_state.warehouses, service.store.?.limits.warehouses);
            defer service.allocator.free(bytes);
            if (!std.mem.eql(u8, bytes, service.store.?.warehouses)) return error.WorkloadRestoreMismatch;
        }
    };
    try onWorker(f.service.?, {}, Canonical.check);
    std.debug.print("quarry_restore pattern={s} sites={d} live={d} retained={d} remaining={d} saved_time_ms={d} saved_sub_ms_ns={d} store_open_wall_ms={d:.3} store_open_cpu_ms={d:.3} service_restore_wall_ms={d:.3} service_restore_cpu_ms={d:.3} tracked_peak_bytes={d} verified=true paused=true canonical_task_bytes_equal=true\n", .{
        @tagName(config.pattern), config.sites, restored.live, restored.retained, restored.remaining, restored.time_ms, restored.sub_ms_ns, ms(open.wall), ms(open.cpu), ms(restore.wall), ms(restore.cpu), memory.stats().peak,
    });
    return .{ .time_ms = final.time_ms, .starts = final.starts, .handovers = final.handovers, .extracting = final.extracting, .live = final.live, .remaining = final.remaining, .stock = final.stock, .drained = f.drained, .retained = final.retained };
}

fn reportObserverScopes(f: *Fixture, observers: []Observer, label: []const u8, exact: bool) !void {
    const Context = struct {
        observers: []Observer,
        label: []const u8,
        exact: bool,
        fn read(service: *Service, context: *@This()) !void {
            const index = &service.worker_state.regional_observation;
            for (context.observers, 0..) |*observer, client_index| {
                var visible: std.AutoHashMapUnmanaged(job_stream.Identity, void) = .empty;
                defer visible.deinit(service.allocator);
                var interests = observer.cache.regions.keyIterator();
                while (interests.next()) |chunk| {
                    const region = index.regions.getPtr(chunk.*) orelse continue;
                    for (region.pages.items) |page| for (page.records.items) |key| {
                        const job = index.jobs.getPtr(key) orelse return error.WorkloadMissingRegionalJob;
                        try visible.put(service.allocator, job.record.identity, {});
                    };
                }
                std.debug.print("quarry_observer_scope label={s} client_index={d} subscribed_chunks={d} authority_unique_jobs={d} installed_unique_jobs={d} lifetime_peak_installed_jobs={d} exact={} paused=true\n", .{
                    context.label, client_index, observer.cache.regions.count(), visible.count(), observer.cache.jobs.count(), observer.peak_jobs, context.exact,
                });
            }
        }
    };
    var context: Context = .{ .observers = observers, .label = label, .exact = exact };
    try onWorker(f.service.?, &context, Context.read);
}

fn verifyObserverConvergence(f: *Fixture, observers: []Observer) !void {
    if (observers.len == 0) return;
    const Context = struct {
        observers: []Observer,
        exact: bool = false,
        fn check(owner: *Service, context: *@This()) !void {
            const index = &owner.worker_state.regional_observation;
            for (context.observers) |*observer| {
                if (!observer.ready()) return;
                var interests = observer.cache.regions.iterator();
                while (interests.next()) |entry| {
                    const sent = observer.client.subscriptions.get(entry.key_ptr.*) orelse return;
                    if (index.dirty(entry.key_ptr.*, sent.job_cursor) or entry.value_ptr.epoch != index.epoch or entry.value_ptr.revision != sent.job_cursor.revision) return;
                }
                var expected: std.AutoHashMapUnmanaged(job_stream.Identity, usize) = .empty;
                defer expected.deinit(owner.allocator);
                interests = observer.cache.regions.iterator();
                while (interests.next()) |entry| {
                    const region = index.regions.getPtr(entry.key_ptr.*) orelse continue;
                    for (region.pages.items, 0..) |page, slot| {
                        const installed = entry.value_ptr.pages.get(@intCast(slot)) orelse return;
                        if (installed.epoch != index.epoch or installed.revision != page.revision or installed.records.count() != page.records.items.len) return;
                        for (page.records.items) |key| {
                            const job = index.jobs.getPtr(key) orelse return error.WorkloadMissingRegionalJob;
                            const value = job.record;
                            const copy = installed.records.get(key) orelse return;
                            if (!std.meta.eql(copy, value)) return;
                            const actual = observer.cache.jobs.get(value.identity) orelse return;
                            if (!std.meta.eql(actual.record, value)) return;
                            const count = try expected.getOrPut(owner.allocator, value.identity);
                            if (!count.found_existing) count.value_ptr.* = 0;
                            count.value_ptr.* += 1;
                        }
                    }
                }
                if (expected.count() != observer.cache.jobs.count()) return;
                var counts = expected.iterator();
                while (counts.next()) |entry| if (observer.cache.jobs.get(entry.key_ptr.*).?.references != entry.value_ptr.*) return;
            }
            context.exact = true;
        }
    };
    const start = Stamp.now();
    const before = ObserverCounters.read(observers);
    var context: Context = .{ .observers = observers };
    while (true) {
        for (observers) |*observer| try observer.pump(f.a);
        try onWorker(f.service.?, &context, Context.check);
        if (context.exact) break;
        if (std.Io.Clock.awake.now(io).nanoseconds - start.wall > 30 * std.time.ns_per_s) return error.WorkloadObserverConvergenceTimeout;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    reportObservers(f.config, observers.len, "verified_convergence", start.elapsed(), ObserverCounters.read(observers).since(before));
    std.debug.print("quarry_observer_exact pattern={s} sites={d} observers={s} clients={d} verified=true paused=true aggregate_records_and_references=true\n", .{ @tagName(f.config.pattern), f.config.sites, @tagName(f.config.observers), observers.len });
}

fn reportClients(a: std.mem.Allocator, config: Config, editor: *Editor, observer_count: usize) !void {
    const admissions = try a.alloc(i96, editor.trials.items.len);
    defer a.free(admissions);
    const responses = try a.alloc(i96, editor.trials.items.len);
    defer a.free(responses);
    for (editor.trials.items, admissions, responses) |trial, *admission, *response| {
        admission.* = trial.admission_ns;
        response.* = trial.result_ns;
    }
    std.mem.sort(i96, admissions, {}, std.sort.asc(i96));
    std.mem.sort(i96, responses, {}, std.sort.asc(i96));
    std.debug.print("quarry_clients pattern={s} sites={d} observers={s} clients={d} edit_period_sim_ms={d} initial_burst={d} completed={d} busy_retries={d} admission_p50_ms={d:.3} admission_p95_ms={d:.3} admission_p99_ms={d:.3} response_p50_ms={d:.3} response_p95_ms={d:.3} response_p99_ms={d:.3}\n", .{
        @tagName(config.pattern),       config.sites,                   @tagName(config.observers),     observer_count,                config.client_period_ms,       config.client_burst,           editor.completed, editor.busy,
        ms(percentile(admissions, 50)), ms(percentile(admissions, 95)), ms(percentile(admissions, 99)), ms(percentile(responses, 50)), ms(percentile(responses, 95)), ms(percentile(responses, 99)),
    });
}

fn reportObservers(config: Config, count: usize, window: []const u8, elapsed: Stamp, value: ObserverCounters) void {
    std.debug.print("quarry_observers pattern={s} sites={d} observers={s} clients={d} window={s} wall_s={d:.3} process_cpu_s={d:.6} task_owned_bytes={d} task_rows={d} packages={d} resyncs={d} replica_jobs={d} client_pump_cpu_ms={d:.3} task_packages={d} task_allocated_bytes={d} lifetime_max_packet_bytes={d} lifetime_max_packet_rows={d} lifetime_max_packet_page_slots={d} lifetime_max_packet_history_entries={d} lifetime_max_client_record_visits={d} subscribed_regions={d} baseline_queries={d} delta_queries={d} check_queries={d} unavailable_queries={d} lifetime_peak_replica_jobs={d} active_identity_checks={d}\n", .{
        @tagName(config.pattern), config.sites, @tagName(config.observers), count, window, seconds(elapsed.wall), seconds(elapsed.cpu), value.bytes, value.rows, value.packages, value.resyncs, value.replicas, ms(value.cpu_ns), value.task_packages, value.allocated_bytes, value.max_package_bytes, value.max_package_rows, value.max_package_pages, value.max_package_history, value.max_apply_records, value.regions, value.baselines, value.deltas, value.checks, value.unavailable, value.peak_jobs, value.active_identity_checks,
    });
}

fn percentile(values: []const i96, p: usize) i96 {
    if (values.len == 0) return 0;
    return values[(values.len * p + 99) / 100 - 1];
}
fn ms(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}
fn seconds(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

test "quarry workload regression occupancy statistics share only the turnover sample population" {
    var below_fill = [_]u64{ 9, 7, 8 };
    const below = Occupancy.summarize(&below_fill, 10);
    try std.testing.expectEqual(@as(?u64, 7), below.minimum);
    try std.testing.expectEqual(@as(?u64, 8), below.median);
    try std.testing.expectEqual(@as(?u64, 9), below.maximum);
    try std.testing.expectEqual(@as(usize, 3), below.samples);
    try std.testing.expectEqual(@as(usize, 0), below.at_limit);
    var capped = [_]u64{ 10, 8, 10, 9 };
    const at_cap = Occupancy.summarize(&capped, 10);
    try std.testing.expectEqual(@as(?u64, 8), at_cap.minimum);
    try std.testing.expectEqual(@as(?u64, 9), at_cap.median);
    try std.testing.expectEqual(@as(?u64, 10), at_cap.maximum);
    try std.testing.expectEqual(@as(usize, 4), at_cap.samples);
    try std.testing.expectEqual(@as(usize, 2), at_cap.at_limit);
    var no_samples: [0]u64 = .{};
    const empty = Occupancy.summarize(&no_samples, 10);
    var buffer: [128]u8 = undefined;
    const reported = try std.fmt.bufPrint(&buffer, "min={?d} median={?d} max={?d} samples={d} at_limit={d}", .{
        empty.minimum, empty.median, empty.maximum, empty.samples, empty.at_limit,
    });
    try std.testing.expectEqualStrings("min=null median=null max=null samples=0 at_limit=0", reported);
}

test "quarry workload regression fences the admitted time before declaring a quiet worker" {
    const layout = try engine.WorldLayout.init(.{ .size_in_chunks = @bitCast(world_chunks) });
    // No executor or terrain is needed to exercise the stale-turn predicate.
    var service: Service = .{ .layout = &layout, .io = io, .allocator = std.testing.allocator, .worker = undefined, .worker_state = .{ .layout = &layout, .generator = undefined } };
    const admitted: Time = .{ .milliseconds = 1000, .sub_ms_ns = 1 };
    try std.testing.expect(!Bridge.quiescent(&service, admitted));
    service.worker_state.time = .{ .milliseconds = 1000 };
    try std.testing.expect(!Bridge.quiescent(&service, admitted));
    service.worker_state.time = admitted;
    try std.testing.expect(Bridge.quiescent(&service, admitted));
    var deadlines = [_]@import("quarry_jobs.zig").Event{.{ .id = 1, .at = 1000, .kind = .extraction }};
    const pending = &service.worker_state.warehouses.quarry_work.deadlines;
    pending.* = .initBuffer(&deadlines);
    pending.items.len = deadlines.len;
    try std.testing.expect(!Bridge.quiescent(&service, admitted));
    deadlines[0].at = 1001;
    try std.testing.expect(Bridge.quiescent(&service, admitted));
}

test "quarry workload regression largest grids keep sources pallets halos and edit probes in bounds" {
    for ([_]u32{ 3969, 3970, 4096 }) |count| for (std.enums.values(Pattern)) |pattern| {
        const grid = try Grid.init(.{ .sites = count, .pattern = pattern });
        try std.testing.expectEqual(if (count == 3969) @as(u32, 63) else @as(u32, 64), grid.columns);
        for (0..count) |index| {
            const site = try grid.site(@intCast(index));
            for (site.bounds.min, site.bounds.size, world_blocks) |minimum, size, limit| {
                try std.testing.expect(minimum + size <= limit);
                try std.testing.expectEqual(minimum / 32, (minimum + size - 1) / 32);
            }
            const geometry = try @import("warehouse_layout.zig").Geometry.fromMinimum(world_blocks, site.warehouse, .{ 5, 5 });
            try geometry.validate(world_blocks);
            for (0..5) |y| for (0..5) |x| {
                try std.testing.expect(site.warehouse[0] + x < world_blocks[0]);
                try std.testing.expect(site.warehouse[1] + y < world_blocks[1]);
            };
            const overlaps_edits = site.warehouse[0] - 1 < editor_minimum[0] + 64 and site.warehouse[0] + 6 > editor_minimum[0] and
                site.warehouse[1] - 1 < editor_minimum[1] + 64 and site.warehouse[1] + 6 > editor_minimum[1];
            try std.testing.expect(!overlaps_edits);
        }
        try std.testing.expectError(error.InvalidWorkloadGeometry, grid.site(count));
        if (count == 4096 and pattern == .dispersed) try std.testing.expectEqual(@as(u32, 224), grid.origin);
        if (count == 4096 and pattern == .long) try std.testing.expectEqual(@as(u32, 128), grid.origin);
    };
}

const RegressionFixture = struct {
    temporary: std.testing.TmpDir,
    path: [:0]u8,
    world: Fixture,

    fn init(self: *RegressionFixture) !void {
        return self.initConfig(.{ .sites = 1, .pattern = .dense, .observers = .none, .realtime = false, .warmup_ms = 0, .stagger_ms = 0 });
    }
    fn initConfig(self: *RegressionFixture, config: Config) !void {
        self.temporary = std.testing.tmpDir(.{});
        errdefer self.temporary.cleanup();
        self.path = try self.temporary.parent_dir.realPathFileAlloc(io, &self.temporary.sub_path, std.testing.allocator);
        errdefer std.testing.allocator.free(self.path);
        try self.world.init(std.testing.allocator, config, self.path);
    }
    fn deinit(self: *RegressionFixture) void {
        self.world.deinit();
        std.testing.allocator.free(self.path);
        self.temporary.cleanup();
    }
};

test "quarry workload regression clock report uses one diagnostic cut instead of a separate HUD publication" {
    var fixture: RegressionFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const Check = struct {
        fn run(service: *Service, _: void) !void {
            // No live producer exists in this controlled fixture. Supply different
            // diagnostic/HUD generations explicitly to reproduce the split-read
            // hazard without relying on a producer tick landing between calls.
            service.clock_mutex.lockUncancelable(io);
            const saved_mode = service.clock_mode;
            const saved_driver = service.clock_driver;
            const saved_overload = service.clock_overload;
            const saved_view = service.clock_view.load(.monotonic);
            service.clock_mode = .realtime;
            service.clock_driver = .{ .rate_per_mille = 662 };
            service.clock_driver.speed.record(std.time.ns_per_s, 610 * std.time.ns_per_ms);
            service.clock_overload.overloaded = true;
            service.clock_overload.probes = 1;
            service.clock_view.store(@bitCast(service_module.world_clock.View{ .state = .warming }), .monotonic);
            service.clock_mutex.unlock(io);
            defer {
                service.clock_mutex.lockUncancelable(io);
                service.clock_mode = saved_mode;
                service.clock_driver = saved_driver;
                service.clock_overload = saved_overload;
                service.clock_view.store(saved_view, .monotonic);
                service.clock_mutex.unlock(io);
            }
            var running: Snapshot = .{};
            try Snapshot.read(service, &running);
            try std.testing.expectEqual(@as(u16, 662), running.rate_per_mille);
            try std.testing.expectEqual(.running, running.clock_view.state);
            try std.testing.expectEqual(@as(u10, 610), running.clock_view.measured_per_mille);
            try std.testing.expect(running.overloaded and running.clock_view.overloaded);
            try std.testing.expectEqual(@as(u64, 1), running.probes);

            service.clock_mutex.lockUncancelable(io);
            service.clock_driver.paused = true;
            service.clock_driver.rate_per_mille = 1_000;
            service.clock_overload.overloaded = false;
            service.clock_view.store(@bitCast(running.clock_view), .monotonic);
            service.clock_mutex.unlock(io);
            var paused: Snapshot = .{};
            try Snapshot.read(service, &paused);
            try std.testing.expectEqual(@as(u16, 1_000), paused.rate_per_mille);
            try std.testing.expectEqual(.paused, paused.clock_view.state);
            try std.testing.expectEqual(@as(u10, 0), paused.clock_view.measured_per_mille);
            try std.testing.expect(!paused.overloaded and !paused.clock_view.overloaded);
            try std.testing.expectEqual(null, service.clockStatus().measured_per_mille);
        }
    };
    try onWorker(fixture.world.service.?, {}, Check.run);
}

test "quarry workload regression staggered enables wait for executor time when the admitted clock is ahead" {
    var fixture: RegressionFixture = undefined;
    try fixture.initConfig(.{ .sites = 2, .pattern = .dense, .observers = .none, .realtime = false, .warmup_ms = 6_000, .stagger_ms = 3_000 });
    defer fixture.deinit();
    const Check = struct {
        fn run(service: *Service, f: *Fixture) !void {
            const origin: u64 = 7_000;
            const second_due = origin + enableDelay(1, f.config.stagger_ms);
            try std.testing.expect(second_due > origin);
            const previous_worker = service.worker_state.time;
            service.clock_mutex.lockUncancelable(io);
            const previous_admitted = service.clock_driver.time;
            service.clock_driver.time = .{ .milliseconds = second_due + 1_000 };
            service.clock_mutex.unlock(io);
            defer {
                service.worker_state.time = previous_worker;
                service.clock_mutex.lockUncancelable(io);
                service.clock_driver.time = previous_admitted;
                service.clock_mutex.unlock(io);
            }
            // Reproduce the state observable by a between-turn callback: the
            // measuring thread's worldTime() has crossed the second deadline.
            const activation: Fixture.Activation = .{ .fixture = f, .origin_ms = origin };
            service.worker_state.time = .{ .milliseconds = origin - 1 };
            try Fixture.enableDue(service, activation);
            try std.testing.expectEqual(@as(u32, 0), f.warmup_enabled);
            service.worker_state.time = .{ .milliseconds = second_due - 1 };
            try Fixture.enableDue(service, activation);
            try std.testing.expect(service.worker_state.zones.get(1).?.enabled);
            try std.testing.expect(!service.worker_state.zones.get(2).?.enabled);
            service.worker_state.time = .{ .milliseconds = second_due };
            try Fixture.enableDue(service, activation);
            try std.testing.expect(service.worker_state.zones.get(2).?.enabled);
            try std.testing.expectEqual(@as(u32, 2), f.warmup_enabled);
        }
    };
    try onWorker(fixture.world.service.?, &fixture.world, Check.run);
}

test "quarry workload regression staggered warmup accepts real jobs at their causal enable times" {
    var fixture: RegressionFixture = undefined;
    try fixture.initConfig(.{ .sites = 2, .pattern = .dense, .observers = .active, .realtime = false, .warmup_ms = 6_000, .stagger_ms = 3_000, .step_ms = 250, .full_sample_ms = 1_000, .report_ms = 0 });
    defer fixture.deinit();
    const f = &fixture.world;
    var editor: Editor = .{ .client = try f.service.?.createClient() };
    defer editor.trials.deinit(f.a);
    try std.testing.expectEqual(@as(u64, 0), (try f.sample()).starts);
    try onWorker(f.service.?, Fixture.Activation{ .fixture = f, .origin_ms = 0 }, Fixture.enableDue);
    f.service.?.setClockPaused(false);
    try warmup(f, &editor, 0);
    f.service.?.setClockPaused(true);
    try settle(f, &.{}, &editor, false);
    const snapshot = try f.sample();
    try std.testing.expectEqual(@as(u32, 2), f.warmup_enabled);
    try std.testing.expect(snapshot.live > 51);
    const Check = struct {
        fn check(service: *Service, _: void) !void {
            var earliest_second: u64 = std.math.maxInt(u64);
            var jobs = service.worker_state.warehouses.delivery_state.records.valueIterator();
            while (jobs.next()) |job| {
                const schedule = job.work.quarry;
                try std.testing.expectEqual(schedule.actual_start_ms, schedule.assigned_start_ms);
                try std.testing.expect(schedule.actual_start_ms >= enableDelay(@intCast(job.intent.source.id - 1), 3_000));
                if (job.intent.source.id == 2) earliest_second = @min(earliest_second, schedule.actual_start_ms);
            }
            try std.testing.expect(earliest_second > 0 and earliest_second < 6_000);
        }
    };
    try onWorker(f.service.?, {}, Check.check);
    var observer: [1]Observer = .{.{ .client = try f.service.?.createClient() }};
    defer observer[0].cache.deinit(f.a);
    try observer[0].subscribe(f);
    try verifyObserverConvergence(f, &observer);
    try std.testing.expect(observer[0].cache.jobs.count() > 0);
    try reportObserverScopes(f, &observer, "verified_final", true);
}

test "quarry workload regression image refusal reports the cut before capture and can retry" {
    const ByteLimit = struct {
        fn set(service: *Service, limit: usize) !void {
            service.store.?.limits.warehouses.max_bytes = limit;
        }
    };
    var fixture: RegressionFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const old_limits = world.store.limits.warehouses;
    defer world.store.limits.warehouses = old_limits;
    const required = try warehouse_wire.encodedSize(1, 0);
    try onWorker(world.service.?, required - 1, ByteLimit.set);
    const next_intent = world.service.?.next_intent.load(.acquire);
    try std.testing.expectError(error.Capacity, save(world, "image_refusal_probe"));
    try std.testing.expectEqual(next_intent, world.service.?.next_intent.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), world.store.sequence);
    try std.testing.expectEqual(null, world.service.?.job);
    try onWorker(world.service.?, old_limits.max_bytes, ByteLimit.set);
    try save(world, "after_image_refusal");
    try std.testing.expectEqual(@as(u64, 1), world.store.sequence);
}

test "quarry workload regression light counters agree with full source and cargo scans across both phases" {
    var fixture: RegressionFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var editor: Editor = .{ .client = try world.service.?.createClient() };
    defer editor.trials.deinit(world.a);
    for ([_]u64{ 0, 18_000, 35_000 }) |at| {
        world.service.?.setClockPaused(false);
        try world.service.?.advanceTo(.{ .milliseconds = at });
        try settle(world, &.{}, &editor, false);
        world.service.?.setClockPaused(true);
        const full = try world.sample();
        const light = try world.sampleLight();
        inline for (.{ "time_ms", "sub_ms_ns", "starts", "extraction_finishes", "handovers", "live", "extracting", "retained", "completed_retained", "remaining", "stock", "incoming", "warehouse_obligations", "quarry_obligations", "slots", "due_events", "oldest_overdue_ms", "first_job_due_ms" }) |field| {
            try std.testing.expectEqual(@field(full, field), @field(light, field));
        }
        try std.testing.expect(full.full and !light.full);
    }
}

test "quarry workload regression final capture waits for an in flight periodic save" {
    const Gate = struct {
        entered: std.Io.Event = .unset,
        released: std.Io.Event = .unset,
        armed: std.atomic.Value(bool) = .init(true),
        fn hook(raw: ?*anyopaque, operation: @import("persistence/io.zig").Operation) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (operation == .write and self.armed.swap(false, .acq_rel)) {
                self.entered.set(io);
                self.released.waitUncancelable(io);
            }
        }
    };
    const Attempt = struct {
        world: *Fixture,
        waiting: std.Io.Event = .unset,
        finished: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            saveMeasured(self.world, "after_periodic", &self.waiting) catch |err| {
                self.failure = err;
            };
            self.finished.store(true, .release);
        }
    };
    var fixture: RegressionFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var gate: Gate = .{};
    var faults: @import("persistence/io.zig").Faults = .{ .enabled = false, .hook = Gate.hook, .context = &gate };
    world.store.setFaults(&faults);
    defer world.store.setFaults(null);
    defer gate.released.set(io);
    world.periodic_save = world.service.?.requestSave(false);
    gate.entered.waitUncancelable(io);
    var attempt: Attempt = .{ .world = world };
    var future = try io.concurrent(Attempt.run, .{&attempt});
    var joined = false;
    defer {
        gate.released.set(io);
        if (!joined) future.await(io);
    }
    attempt.waiting.waitUncancelable(io);
    try std.testing.expect(!attempt.finished.load(.acquire));
    gate.released.set(io);
    future.await(io);
    joined = true;
    if (attempt.failure) |err| return err;
    try std.testing.expectEqual(@as(?u64, null), world.periodic_save);
    try std.testing.expectEqual(@as(u64, 2), world.service.?.persistenceStatus().durable_sequence);
}

test "quarry workload regression periodic save failure is surfaced before a new capture" {
    var fixture: RegressionFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var faults: @import("persistence/io.zig").Faults = .{ .operation = .full_sync };
    world.store.setFaults(&faults);
    defer world.store.setFaults(null);
    world.periodic_save = world.service.?.requestSave(false);
    const next_intent = world.service.?.next_intent.load(.acquire);
    try std.testing.expectError(error.WorkloadSaveFailed, save(world, "must_not_start"));
    try std.testing.expectEqual(next_intent, world.service.?.next_intent.load(.acquire));
    const status = world.service.?.persistenceStatus();
    try std.testing.expectEqual(persistence.Phase.failed, status.phase);
    try std.testing.expectEqualStrings("Io", status.error_name.?);
    try std.testing.expectEqual(@as(u64, 0), status.durable_sequence);
}
