//! Headless food workloads with controlled world time and the normal executor.
//! Fixture setup uses direct state edits where no gameplay behavior is timed.
const std = @import("std");
const engine = @import("engine");
const wds = @import("world_data_service.zig");
const Service = wds.WorldDataService;
const Bridge = wds.QuarryWorkloadBenchmark;
const Time = wds.world_clock.Time;
const food = @import("food.zig");
const freight = @import("food_freight.zig");
const gatherer_stream = @import("gatherer_stream.zig");
const world = @import("world.zig");
const BlockOperation = world.BlockOperation;
const blueprint = @import("blueprint.zig");
const gatherer_commands = @import("gatherer_commands.zig");
const zone_commands = @import("extraction_zone_commands.zig");
const warehouse = @import("warehouse_state.zig");
const warehouse_stream = @import("warehouse_stream.zig");
const WarehouseCommand = @import("warehouse_commands.zig").Payload;
const storage = @import("persistence/storage.zig");
const format = @import("persistence/format.zig");
const Budget = @import("persistence/budget.zig").Budget;
const io = std.testing.io;
const chunks: [3]u32 = .{ 512, 512, 4 };
const timeout = 30 * std.time.ns_per_s;
const size: usize = 64;

fn onWorker(service: *Service, context: anytype, comptime action: anytype) !void {
    const Call = struct {
        value: @TypeOf(context),
        result: anyerror!void = {},

        fn run(owner: *Service, raw: *anyopaque) void {
            const call: *@This() = @ptrCast(@alignCast(raw));
            call.result = action(owner, call.value);
        }
    };
    var call: Call = .{ .value = context };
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

    fn elapsed(start: Stamp) Stamp {
        const end = now();
        return .{ .wall = end.wall - start.wall, .cpu = end.cpu - start.cpu };
    }
};

fn ms(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn report(label: []const u8, duration: Stamp, memory: *const Budget, probes: usize) void {
    const stats = memory.stats();
    std.debug.print("{s} wall_ms={d:.3} process_cpu_ms={d:.3} retained_bytes={d} peak_bytes={d} probe_wakes={d}\n", .{
        label, ms(duration.wall), ms(duration.cpu), stats.used, stats.peak, probes,
    });
}

const Publications = struct {
    client: *wds.Client,
    packages: std.ArrayList(wds.ResponsePackage) = .empty,
    baskets: usize = 0,
    warehouses: usize = 0,
    job_updates: usize = 0,
    bytes: usize = 0,

    fn pump(self: *Publications, a: std.mem.Allocator) void {
        self.client.takePackages(&self.packages);
        for (self.packages.items) |*package| {
            for (package.responses.items) |response| if (response.gatherer_refs) |refs| {
                self.baskets += refs.len;
                self.bytes += refs.len * @sizeOf(gatherer_stream.Snapshot);
            };
            for (package.warehouse_updates.items) |update| {
                if (update == .snapshot) self.warehouses += 1;
                self.bytes += @sizeOf(warehouse_stream.Update);
            }
            for (package.regional_jobs.items) |update| {
                self.job_updates += 1;
                self.bytes += update.ownedBytes();
            }
            package.deinit(a);
        }
        self.packages.clearRetainingCapacity();
    }

    fn deinit(self: *Publications, a: std.mem.Allocator) void {
        self.pump(a);
        self.packages.deinit(a);
    }

    fn reportCounts(self: Publications, label: []const u8) void {
        std.debug.print("{s}_publication gatherer_records={d} warehouse_snapshots={d} regional_updates={d} food_and_regional_payload_bytes={d}\n", .{
            label, self.baskets, self.warehouses, self.job_updates, self.bytes,
        });
    }
};

const Cut = struct {
    target: Time,
    probes: usize = 0,
    quiet: bool = false,
    stats: freight.Stats = .{},
    gatherer_revision: u64 = 0,
    warehouse_revision: u64 = 0,
    food_supply_revision: u64 = 0,
    stocked_deadlines: usize = 0,
    route_deadlines: usize = 0,
    next_route: ?Time = null,
    live_trips: usize = 0,
    next_delivery: u64 = 0,
    first_arrival_ms: ?u64 = null,
    first_warehouse: ?warehouse.Record = null,

    fn read(service: *Service, self: *Cut) !void {
        const state = &service.worker_state;
        const schedule = &service.food_freight_schedule;
        const arrival = state.warehouses.haul_work.peek();
        const warehouse_deadline = service.warehouse_food_deadlines.first();
        self.quiet = Bridge.quiescent(service, self.target) and
            !schedule.ready(state.time) and !service.food_availability.ready() and
            service.food_admitted == null and service.food_turns.first() == null and
            (if (state.gatherers.nextDeadline()) |at| Time.order(at, state.time) == .gt else true) and
            (if (warehouse_deadline) |event| Time.order(event.deadline, state.time) == .gt else true) and
            (if (arrival) |event| event.at > state.time.milliseconds else true);
        self.stats = schedule.stats;
        self.gatherer_revision = service.gatherer_revision;
        self.warehouse_revision = state.warehouses.revision;
        self.food_supply_revision = service.food_supply_revision;
        self.stocked_deadlines = service.warehouse_food_deadlines.events.items.len;
        self.route_deadlines = schedule.deadlines[0].events.items.len + schedule.deadlines[1].events.items.len;
        self.next_route = schedule.nextDeadline();
        self.live_trips = state.warehouses.delivery_state.records.count();
        self.next_delivery = state.warehouses.delivery_state.next_id;
        self.first_arrival_ms = if (arrival) |event| event.at else null;
        self.first_warehouse = state.warehouses.records.get(1);
        if (service.food_freight_index_invalid or service.terminal_food_expiry_error != null or service.warehouse_haul_error != null)
            return error.FoodWorkloadAuthorityFailed;
    }
};

fn settle(service: *Service, time: Time, observer: ?*Publications) !Cut {
    var cut: Cut = .{ .target = time };
    const end = Stamp.now().wall + timeout;
    while (Stamp.now().wall < end) {
        try onWorker(service, &cut, Cut.read);
        cut.probes += 1;
        if (observer) |publication| publication.pump(service.allocator);
        if (cut.quiet) return cut;
    }
    std.debug.print("food_workload_timeout time_ms={d} cut={any}\n", .{ time.milliseconds, cut });
    return error.FoodWorkloadDidNotSettle;
}

fn advance(service: *Service, target_ms: u64, observer: ?*Publications) !Cut {
    const target: Time = .{ .milliseconds = target_ms };
    try service.advanceTo(target);
    return settle(service, target, observer);
}

fn addWarehouse(service: *Service, cell: warehouse.Cell, role: warehouse.Role, started: bool, units: u32) !warehouse.Identity {
    const state = &service.worker_state.warehouses;
    const geometry = try warehouse.Geometry.fromMinimum(state.world_size, cell, .{ 1, 1 });
    const new = try state.registerWithRole(service.allocator, geometry, .food_crate, role);
    const record = state.getPtr(new.identity).?;
    const before = record.*;
    _ = try record.setEnabled(started);
    record.food_stock = .{ .units = .init(units), .settled_tick = .at(service.worker_state.time) };
    state.warehouseChanged(before);
    if (record.food_stock.expiry()) |at| {
        try service.warehouse_food_deadlines.insert(service.allocator, .{ .id = record.identity.id, .deadline = at });
    }
    return new.identity;
}

fn rebuildFreight(service: *Service) !void {
    const state = &service.worker_state;
    try service.food_freight_schedule.rebuild(state.live_allocator orelse service.allocator, &state.warehouses, &state.gatherers);
}

fn plateaus(layout: *const engine.WorldLayout, stocked: usize) !void {
    const Setup = struct {
        fn run(service: *Service, count: usize) !void {
            for (0..count) |i| {
                _ = try addWarehouse(service, .{ 256 + @as(u32, @intCast(i % 32)) * 128, 256 + @as(u32, @intCast(i / 32)) * 128, 48 }, .requesting, false, 6_000);
            }
        }
    };
    var memory = Budget.init(std.heap.smp_allocator, std.math.maxInt(usize));
    defer tryNoLeak(&memory);
    const service = try Service.create(io, memory.allocator(), layout, .flat);
    defer service.destroy();
    try onWorker(service, stocked, Setup.run);
    var observer: Publications = .{ .client = try service.createClient() };
    defer observer.deinit(service.allocator);
    if (stocked != 0) {
        const first = (try settle(service, .{}, null)).first_warehouse.?;
        _ = try observer.client.trySubscribeWarehouse(first.identity);
    }
    const initial = try settle(service, .{}, &observer);
    observer.baskets = 0;
    observer.warehouses = 0;
    observer.job_updates = 0;
    observer.bytes = 0;

    // Query the heap head, not every balance. Run the same clock schedule with
    // zero and many stocks, including the synchronized expiry as a separate cut.
    const expiry = (food.WarehouseStock{ .units = .init(6_000) }).expiry().?.milliseconds;
    const prior_ticks = expiry / food.decay_interval_ms - 1;
    const start = Stamp.now();
    var quiet_probes: usize = 0;
    var quiet = initial;
    for (1..prior_ticks + 1) |tick| {
        quiet = try advance(service, tick * food.decay_interval_ms, &observer);
        quiet_probes += quiet.probes;
    }
    const quiet_elapsed = start.elapsed();
    try std.testing.expectEqual(initial.warehouse_revision, quiet.warehouse_revision);
    try std.testing.expectEqual(initial.stats, quiet.stats);
    try std.testing.expectEqual(stocked, quiet.stocked_deadlines);
    try std.testing.expectEqual(@as(usize, 0), observer.warehouses);
    if (quiet.first_warehouse) |record| {
        try std.testing.expectEqual(@as(u32, 6_000), record.food_stock.units.count());
        try std.testing.expectEqual(@as(u32, 50), record.food_stock.project(.at(.{ .milliseconds = expiry - 1 })).units.count());
    }
    report(if (stocked == 0) "idle_empty" else "idle_stocked", quiet_elapsed, &memory, quiet_probes);
    std.debug.print("idle_details warehouses={d} boundaries={d} scheduled_expiries={d} warehouse_revisions=0 freight_examinations=0 food_publication_bytes={d}\n", .{
        stocked, prior_ticks, quiet.stocked_deadlines, observer.bytes,
    });

    const expiry_start = Stamp.now();
    const after = try advance(service, expiry, &observer);
    const expiry_elapsed = expiry_start.elapsed();
    try std.testing.expectEqual(@as(usize, 0), after.stocked_deadlines);
    try std.testing.expectEqual(stocked, after.warehouse_revision - initial.warehouse_revision);
    report(if (stocked == 0) "expiry_empty" else "expiry_stocked", expiry_elapsed, &memory, after.probes);
    std.debug.print("expiry_details world_ms={d} warehouses_expired={d} freight_examinations={d}\n", .{
        expiry, after.warehouse_revision - initial.warehouse_revision, after.stats.examinations - initial.stats.examinations,
    });
    observer.reportCounts("expiry");
}

fn tryNoLeak(memory: *const Budget) void {
    if (memory.stats().used != 0) std.debug.panic("food workload leaked {d} tracked bytes", .{memory.stats().used});
}

fn placeBlocks(service: *Service, cells: []const warehouse.Cell, material: warehouse.BlockType) !void {
    const a = service.allocator;
    const client = try service.createClient();
    var packets: std.ArrayList(wds.ResponsePackage) = .empty;
    defer packets.deinit(a);
    var offset: usize = 0;
    while (offset < cells.len) {
        var operations: [wds.Client.max_operation_batch]BlockOperation = undefined;
        const batch = cells[offset..][0..@min(operations.len, cells.len - offset)];
        for (batch, operations[0..batch.len]) |cell, *operation| operation.* = .{ .block = cell, .action = .{ .put = material } };
        const submitted = try client.trySubmitOperations(operations[0..batch.len]);
        var remaining = batch.len;
        while (remaining > 0) {
            if (!try client.waitPackages(&packets)) return error.FoodWorkloadServiceStopped;
            defer {
                for (packets.items) |*packet| packet.deinit(a);
                packets.clearRetainingCapacity();
            }
            for (packets.items) |packet| for (packet.responses.items) |response| if (response.operation) |result| {
                if (result.request_id < submitted.requestId(0) or
                    result.request_id > submitted.requestId(batch.len - 1) or result.status != .success)
                {
                    std.debug.print("food_workload_placement_failure {any}\n", .{result});
                    return error.FoodWorkloadFixturePlacement;
                }
                remaining -= 1;
            };
        }
        offset += batch.len;
    }
}

fn denseOverlap(layout: *const engine.WorldLayout) !void {
    const n = 256;
    var cells: [n]warehouse.Cell = undefined;
    for (&cells, 0..) |*cell, i| cell.* = .{ 264 + @as(u32, @intCast(i % 16)), 264 + @as(u32, @intCast(i / 16)), 48 };
    var memory = Budget.init(std.heap.smp_allocator, std.math.maxInt(usize));
    defer tryNoLeak(&memory);
    const service = try Service.create(io, memory.allocator(), layout, .flat);
    defer service.destroy();

    const setup = Stamp.now();
    try placeBlocks(service, &cells, .basket);
    const setup_elapsed = setup.elapsed();
    report("dense_placement", setup_elapsed, &memory, 0);

    var observer: Publications = .{ .client = try service.createClient() };
    defer observer.deinit(service.allocator);
    _ = observer.client.requestChunks(.{ 8, 8 }, 1, 2);
    const initial = try settle(service, .{}, &observer);
    try std.testing.expectEqual(@as(usize, n), observer.baskets);
    observer.reportCounts("dense_join");
    observer.baskets = 0;
    observer.warehouses = 0;
    observer.job_updates = 0;
    observer.bytes = 0;

    const cycle_ms = n * 60_000;
    const start = Stamp.now();
    const harvested = try advance(service, cycle_ms, &observer);
    report("dense_harvest", start.elapsed(), &memory, harvested.probes);
    try std.testing.expectEqual(@as(u64, n), harvested.food_supply_revision - initial.food_supply_revision);
    try std.testing.expectEqual(@as(u64, n), harvested.gatherer_revision - initial.gatherer_revision);
    std.debug.print("dense_details baskets={d} shared_columns=49 cycle_ms={d} harvests={d} new_food_units={d} freight_examinations={d}\n", .{
        n, cycle_ms, harvested.food_supply_revision - initial.food_supply_revision, n * food.units_per_crate, harvested.stats.examinations - initial.stats.examinations,
    });
    observer.reportCounts("dense_harvest");
}

fn blockedRoutes(layout: *const engine.WorldLayout) !void {
    const Setup = struct {
        fn run(service: *Service, _: void) !void {
            for (0..size) |i| {
                const y = 256 + @as(u32, @intCast(i)) * 128;
                _ = try addWarehouse(service, .{ 256, y, 48 }, .providing, true, 1_000);
                _ = try addWarehouse(service, .{ 2304, y, 48 }, .requesting, true, 0);
            }
            try rebuildFreight(service);
        }
    };
    var memory = Budget.init(std.heap.smp_allocator, std.math.maxInt(usize));
    defer tryNoLeak(&memory);
    const service = try Service.create(io, memory.allocator(), layout, .flat);
    defer service.destroy();
    service.setClockPaused(true);
    try onWorker(service, {}, Setup.run);
    const first_start = Stamp.now();
    service.setClockPaused(false);
    const rejected = try settle(service, .{}, null);
    report("blocked_initial", first_start.elapsed(), &memory, rejected.probes);
    try std.testing.expect(rejected.stats.examinations >= size);
    try std.testing.expectEqual(@as(u64, 0), rejected.stats.previews);
    try std.testing.expectEqual(@as(u64, 0), rejected.stats.starts);
    try std.testing.expectEqual(@as(usize, 0), rejected.route_deadlines);

    const advanced = Stamp.now();
    var probes: usize = 0;
    var quiet = rejected;
    for (1..20) |tick| {
        quiet = try advance(service, tick * food.decay_interval_ms, null);
        probes += quiet.probes;
    }
    report("blocked_19_boundaries", advanced.elapsed(), &memory, probes);
    try std.testing.expectEqual(rejected.stats, quiet.stats);
    const anchor = quiet.first_warehouse.?.food_stock;
    try std.testing.expectEqual(@as(u32, 1_000), anchor.units.count());
    std.debug.print("blocked_details origins={d} receivers={d} examinations={d} previews={d} starts={d} retry_deadlines={d} later_examinations=0 observers=0\n", .{
        size, size, rejected.stats.examinations, rejected.stats.previews, rejected.stats.starts, rejected.route_deadlines,
    });
}

fn basketCell(lane: usize) warehouse.Cell {
    return .{ 266 + @as(u32, @intCast(lane % 8)) * 256, 266 + @as(u32, @intCast(lane / 8)) * 256, 48 };
}

fn seedRetry(service: *Service, _: void) !void {
    const state = &service.worker_state;
    for (0..size) |lane| {
        const cell = basketCell(lane);
        const destination: warehouse.Cell = .{ cell[0] + 99, cell[1], cell[2] };
        try Bridge.pallet(service, destination);
        _ = try addWarehouse(service, destination, .normal, true, 1_300);
        for (0..2) |i| {
            const position: warehouse.Cell = .{ cell[0] + @as(u32, @intCast(i)), cell[1], cell[2] };
            const record = state.gatherers.at(position) orelse return error.FoodWorkloadMissingBasket;
            const units: u32 = if (i == 0) 450 else 1000;
            try std.testing.expectEqual(@as(u32, 1000), record.units.count());
            state.gatherers.commitFoodDebit(record.id, state.time, .init(units));
        }
    }
    try rebuildFreight(service);
}

fn checkPaidCut(service: *Service, _: void) !void {
    const state = &service.worker_state;
    var deliveries = state.warehouses.delivery_state.records.valueIterator();
    while (deliveries.next()) |record| {
        try std.testing.expectEqual(@as(u16, 354), record.cargo);
        try std.testing.expectEqual(@as(u16, 304), record.remaining_promise);
        const haul = record.work.food_haul;
        try std.testing.expectEqual(@as(u64, 240_000), haul.schedule.dispatch_ms);
        try std.testing.expectEqual(@as(u64, 289_000), haul.schedule.arrival_ms);
        try std.testing.expectEqual(@as(u64, 196), haul.schedule.food_cost);
    }
    var records = state.gatherers.records.valueIterator();
    var trips: usize = 0;
    while (records.next()) |record| trips += record.record.outstanding_trips;
    try std.testing.expectEqual(size, trips);
    try std.testing.expectEqual(@as(usize, size), state.warehouses.delivery_state.records.count());
}

fn checkSettledCut(service: *Service, _: void) !void {
    const state = &service.worker_state;
    try std.testing.expectEqual(@as(usize, 0), state.warehouses.delivery_state.records.count());
    try std.testing.expectEqual(@as(u64, size + 1), state.warehouses.delivery_state.next_id);
    var records = state.gatherers.records.valueIterator();
    while (records.next()) |record| try std.testing.expectEqual(@as(u32, 0), record.record.outstanding_trips);
    var receivers = state.warehouses.records.valueIterator();
    while (receivers.next()) |record| {
        try std.testing.expectEqual(@as(u32, 0), record.food_incoming.count());
        try std.testing.expectEqual(@as(u32, 1204), record.food_stock.project(.at(state.time)).units.count());
    }
}

fn capture(service: *Service, result: *Bridge.Capture) !void {
    result.* = try Bridge.capture(service);
}

fn waitSave(service: *Service, intent: u64) !wds.persistence.Status {
    const end = Stamp.now().wall + timeout;
    while (Stamp.now().wall < end) {
        const status = service.persistenceStatus();
        if (status.phase == .failed) {
            std.debug.print("food_workload_save_failure error={s}\n", .{status.error_name orelse "unknown"});
            return error.FoodWorkloadSaveFailed;
        }
        if (status.intent_id == intent and !status.active and status.phase == .complete) return status;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.FoodWorkloadSaveTimeout;
}

fn saveRetry(service: *Service) !void {
    var captured: Bridge.Capture = undefined;
    try onWorker(service, &captured, capture);
    const status = try waitSave(service, captured.intent);
    std.debug.print("food_capture wall_ms={d:.3} worker_cpu_ms={d:.3} durable_wall_ms={d:.3} through_poll_process_cpu_ms={d:.3} warehouse_bytes={d} terrain_sources={d} working_reserved_bytes={d} output_peak_bytes={d}\n", .{
        ms(captured.wall_ns),                                  ms(captured.cpu_ns),      ms(status.wal_committed_ns - captured.started_wall_ns),
        ms(Stamp.now().cpu - captured.started_process_cpu_ns), captured.warehouse_bytes, captured.sources,
        captured.working_reserved_bytes,                       status.output_peak_bytes,
    });
}

fn timedRetry(service: *Service, memory: *const Budget) !void {
    var cells: [2 * size]warehouse.Cell = undefined;
    for (0..size) |lane| {
        const position = basketCell(lane);
        cells[2 * lane] = position;
        cells[2 * lane + 1] = .{ position[0] + 1, position[1], position[2] };
    }
    try placeBlocks(service, &cells, .basket);
    _ = try advance(service, 227_000, null);
    try onWorker(service, {}, seedRetry);
    const rejected = try settle(service, .{ .milliseconds = 227_000 }, null);
    try std.testing.expectEqual(@as(u64, 0), rejected.stats.starts);
    try std.testing.expectEqual(@as(u64, 240_000), rejected.next_route.?.milliseconds);
    try std.testing.expectEqual(size, rejected.route_deadlines);

    var observer: Publications = .{ .client = try service.createClient() };
    defer observer.deinit(service.allocator);
    _ = observer.client.requestChunks(.{ 9, 8 }, 1, 2);
    _ = try observer.client.trySubscribeWarehouse(rejected.first_warehouse.?.identity);
    _ = try settle(service, .{ .milliseconds = 227_000 }, &observer);
    observer.baskets = 0;
    observer.warehouses = 0;
    observer.job_updates = 0;
    observer.bytes = 0;

    const start = Stamp.now();
    const accepted = try advance(service, 240_000, &observer);
    report("concurrent_retry_starts", start.elapsed(), memory, accepted.probes);
    try std.testing.expectEqual(@as(u64, size), accepted.stats.starts);
    try std.testing.expectEqual(size, accepted.live_trips);
    try std.testing.expectEqual(@as(u64, 289_000), accepted.first_arrival_ms.?);
    try onWorker(service, {}, checkPaidCut);
    observer.pump(service.allocator);
    std.debug.print("retry_details blocked={d} due_origin_wakes={d} retry_ms=240000 first_arrival_ms=289000 starts={d} examinations={d} previews={d} departing_units={d} promised_units={d} food_spent={d}\n", .{
        rejected.route_deadlines,                                  rejected.route_deadlines,                          accepted.stats.starts,
        accepted.stats.examinations - rejected.stats.examinations, accepted.stats.previews - rejected.stats.previews, size * 354,
        size * 304,                                                size * 196,
    });
    observer.reportCounts("concurrent_retry_starts");
    try saveRetry(service);
}

fn retryPersistence(layout: *const engine.WorldLayout) !void {
    var memory = Budget.init(std.heap.smp_allocator, std.math.maxInt(usize));
    defer tryNoLeak(&memory);
    const a = memory.allocator();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const path = try temp.parent_dir.realPathFileAlloc(io, &temp.sub_path, a);
    defer a.free(path);
    const descriptor = try format.encodeDescriptor(a, .{ .dimensions = chunks, .generator_id = format.generator_id, .seed = 0, .settings = &format.flat_settings });
    defer a.free(descriptor);
    const global = format.encodeGlobal(.{ .milliseconds = 11_000 });
    var uuid: [16]u8 = undefined;
    try io.randomSecure(&uuid);
    {
        var store = try storage.Store.create(a, path, .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = &.{}, .player_count = 0 }, .{});
        defer store.deinit();
        const service = try Service.createPersistent(io, a, layout, .flat, &store, .{});
        defer service.destroy();
        try timedRetry(service, &memory);
    }

    for ([_]bool{ false, true }) |late| {
        const open = Stamp.now();
        var store = try storage.Store.open(a, path, .{});
        defer store.deinit();
        const service = try Service.createPersistent(io, a, layout, .flat, &store, .{});
        defer service.destroy();
        const restore = open.elapsed();
        try std.testing.expectEqual(@as(u64, 240_000), service.restoredTime().milliseconds);
        try onWorker(service, {}, checkPaidCut);
        report(if (late) "restore_late" else "restore_on_time", restore, &memory, 0);
        const start = Stamp.now();
        var probes: usize = 0;
        if (!late) {
            probes += (try advance(service, 251_000, null)).probes;
            probes += (try advance(service, 289_000, null)).probes;
        }
        const arrived = try advance(service, 330_000, null);
        probes += arrived.probes;
        report(if (late) "late_handover" else "on_time_handover", start.elapsed(), &memory, probes);
        try onWorker(service, {}, checkSettledCut);
        std.debug.print("handover_details late={} overdue_ms={d} arrivals={d} received_units={d} projected_stock_units={d} open_reservations=0 new_starts={d} freight_examinations={d} observers=0\n", .{
            late, if (late) @as(u64, 41_000) else 0, size, size * 304, size * 1204, arrived.stats.starts, arrived.stats.examinations,
        });
    }
}

fn quarryCell(lane: usize) warehouse.Cell {
    return .{ 266 + @as(u32, @intCast(lane % 4)) * 256, 266 + @as(u32, @intCast(lane / 4)) * 256, 48 };
}

fn viewpoint(layout: *const engine.WorldLayout, cell: warehouse.Cell) [3]f64 {
    var view: [3]f64 = undefined;
    inline for (0..3) |axis| view[axis] = @as(f64, @floatFromInt(cell[axis])) -
        @as(f64, @floatFromInt(layout.origin_chunk[axis] * 32)) + 0.5;
    return view;
}

fn registerReceiver(client: *wds.Client, layout: *const engine.WorldLayout, cell: warehouse.Cell, material: warehouse.BlockType) !void {
    const payload: WarehouseCommand = .{ .actor = .{ .viewpoint = viewpoint(layout, cell) }, .action = .{ .register = .{ .aim_cell = cell, .material = material } } };
    const submitted = try client.trySubmitWarehouse(payload);
    const end = Stamp.now().wall + timeout;
    while (Stamp.now().wall < end) {
        const replay = try client.tryWarehouseCommand(submitted.command, payload);
        if (replay.outcome) |outcome| {
            _ = client.acknowledgeExternalCommand(submitted.command);
            if (outcome.warehouse.status != .success) return error.FoodWorkloadReceiverRegistration;
            return;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.FoodWorkloadRegistrationTimeout;
}

fn quarryBurst(layout: *const engine.WorldLayout) !void {
    const count = 16;
    const Report = struct { metrics: Bridge.Metrics = .{}, food_left: u64 = 0, waiters: usize = 0 };
    const Setup = struct {
        fn pallets(service: *Service, _: void) !void {
            for (0..count) |i| {
                const first = quarryCell(i);
                for (0..5) |y| try Bridge.pallet(service, .{ first[0] + 23, first[1] + @as(u32, @intCast(y)), first[2] });
            }
        }

        fn quarries(service: *Service, metrics: *Bridge.Metrics) !void {
            service.test_workload_metrics = metrics;
            for (0..count) |i| {
                const first = quarryCell(i);
                _ = try addWarehouse(service, .{ first[0], first[1] + 12, first[2] }, .requesting, false, 1_000);
                _ = try Bridge.registerQuarry(service, .{ .min = first, .size = .{ 5, 5, 1 } });
            }
        }

        fn summarize(service: *Service, result: *Report) !void {
            result.metrics = service.test_workload_metrics.?.*;
            var records = service.worker_state.warehouses.records.valueIterator();
            while (records.next()) |record| if (record.material == .food_crate) {
                result.food_left += record.food_stock.units.count();
            };
            result.waiters = service.food_availability.watchers.count();
        }
    };
    var memory = Budget.init(std.heap.smp_allocator, std.math.maxInt(usize));
    defer tryNoLeak(&memory);
    var metrics: Bridge.Metrics = .{};
    const service = try Service.create(io, memory.allocator(), layout, .flat);
    defer service.destroy();
    var cells: [count * 25]warehouse.Cell = undefined;
    for (0..count) |i| {
        const first = quarryCell(i);
        for (0..25) |j| cells[i * 25 + j] = .{
            first[0] + @as(u32, @intCast(j % 5)), first[1] + @as(u32, @intCast(j / 5)), first[2],
        };
    }
    try placeBlocks(service, &cells, .clay);
    try onWorker(service, {}, Setup.pallets);
    const registrar = try service.createClient();
    for (0..count) |i| {
        const first = quarryCell(i);
        try registerReceiver(registrar, layout, .{ first[0] + 23, first[1] + 2, first[2] }, .clay);
    }
    service.setClockPaused(true);
    try onWorker(service, &metrics, Setup.quarries);
    const start = Stamp.now();
    service.setClockPaused(false);
    const filled = try settle(service, .{}, null);
    const second = try advance(service, 4_500, null);
    const third = try advance(service, 9_000, null);
    report("clay_quarry_burst", start.elapsed(), &memory, filled.probes + second.probes + third.probes);
    var outcome: Report = .{};
    try onWorker(service, &outcome, Setup.summarize);
    try std.testing.expectEqual(@as(u64, count * 5), filled.live_trips);
    try std.testing.expect(outcome.metrics.starts > count * 10 and outcome.metrics.starts <= count * 15);
    try std.testing.expectEqual(outcome.metrics.starts, third.live_trips);
    std.debug.print("clay_details quarries={d} offered_cells={d} initial_starts={d} starts_through_9s={d} extraction_finishes={d} handovers={d} food_spent={d} food_left={d} food_waiters={d} route_candidates={d} min_haul_ms={d} max_haul_ms={d} observers=0\n", .{
        count,                            cells.len,         filled.live_trips, outcome.metrics.starts,           outcome.metrics.extraction_finishes, outcome.metrics.handovers,
        count * 1000 - outcome.food_left, outcome.food_left, outcome.waiters,   outcome.metrics.candidate_visits, outcome.metrics.min_haul_ms,         outcome.metrics.max_haul_ms,
    });
}

fn normalBalance(layout: *const engine.WorldLayout) !void {
    const Setup = struct {
        fn seed(service: *Service, _: void) !void {
            _ = try addWarehouse(service, .{ 266, 266, 48 }, .normal, true, 2_300);
            _ = try addWarehouse(service, .{ 288, 266, 48 }, .normal, true, 1_300);
            try rebuildFreight(service);
        }

        fn closed(service: *Service, _: void) !void {
            const records = &service.worker_state.warehouses.records;
            const destination = records.get(2).?;
            try std.testing.expectEqual(@as(u32, 0), destination.food_incoming.count());
            try std.testing.expectEqual(@as(u32, 2000), destination.food_stock.project(.at(service.worker_state.time)).units.count());
        }
    };
    var memory = Budget.init(std.heap.smp_allocator, std.math.maxInt(usize));
    defer tryNoLeak(&memory);
    const service = try Service.create(io, memory.allocator(), layout, .flat);
    defer service.destroy();
    _ = try advance(service, 19_000, null);
    try onWorker(service, {}, Setup.seed);
    const blocked = try settle(service, .{ .milliseconds = 19_000 }, null);
    try std.testing.expectEqual(@as(usize, 0), blocked.live_trips);
    try std.testing.expectEqual(@as(u64, 20_000), blocked.next_route.?.milliseconds);
    const start = Stamp.now();
    const ready = try advance(service, 20_000, null);
    const finished = try advance(service, 60_000, null);
    report("normal_balance", start.elapsed(), &memory, ready.probes + finished.probes);
    try std.testing.expectEqual(@as(u64, 30_000), ready.first_arrival_ms.?);
    try std.testing.expectEqual(@as(u32, 1260), ready.first_warehouse.?.food_stock.units.count());
    try std.testing.expectEqual(@as(usize, 0), finished.live_trips);
    try onWorker(service, {}, Setup.closed);
    std.debug.print("normal_balance_details starts={d} examinations={d} previews={d} arrival_ms=30000 observed_at_ms=60000 projected_destination_units=2000\n", .{
        finished.stats.starts, finished.stats.examinations - blocked.stats.examinations, finished.stats.previews - blocked.stats.previews,
    });
}

test "food simulation workload benchmark" {
    if (@import("builtin").mode != .fast) return error.SkipZigTest;
    const layout = try engine.WorldLayout.init(.{ .size_in_chunks = @bitCast(chunks) });
    std.debug.print("\nfood_workload zig={s} optimize=ReleaseFast os={s} arch={s} controlled_clock=true\n", .{
        @import("builtin").zig_version_string, @tagName(@import("builtin").os.tag), @tagName(@import("builtin").cpu.arch),
    });
    try plateaus(&layout, 0);
    try plateaus(&layout, 1_024);
    try denseOverlap(&layout);
    try blockedRoutes(&layout);
    try normalBalance(&layout);
    try quarryBurst(&layout);
    try retryPersistence(&layout);
}

fn editBlock(client: *wds.Client, operation: BlockOperation) !@FieldType(@import("construction_commands.zig").Outcome, "operation") {
    const command = client.nextExternalCommand();
    const end = Stamp.now().wall + timeout;
    while (Stamp.now().wall < end) {
        const response = try client.trySubmitOperationCommand(command, operation, null);
        if (response.outcome) |outcome| {
            _ = client.acknowledgeExternalCommand(command);
            return outcome.operation;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.FoodWorkloadEditTimeout;
}

fn manageBasket(client: *wds.Client, payload: gatherer_commands.Payload) !gatherer_commands.Result {
    const submitted = try client.trySubmitGatherer(payload);
    const end = Stamp.now().wall + timeout;
    while (Stamp.now().wall < end) {
        const response = try client.tryGathererCommand(submitted.command, payload);
        if (response.outcome) |outcome| {
            _ = client.acknowledgeExternalCommand(submitted.command);
            return outcome.gatherer;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.FoodWorkloadGathererTimeout;
}

fn designateQuarry(client: *wds.Client, cell: warehouse.Cell) !zone_commands.Result {
    const registration: zone_commands.Registration = .{ .bounds = .{ .min = cell, .size = .{ 1, 1, 1 } } };
    const submitted = try client.tryRegisterExtractionZone(registration);
    const end = Stamp.now().wall + timeout;
    while (Stamp.now().wall < end) {
        const response = try client.tryRegisterExtractionZoneCommand(submitted.command, registration);
        if (response.outcome) |outcome| {
            _ = client.acknowledgeExternalCommand(submitted.command);
            return outcome.extraction_zone;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return error.FoodWorkloadQuarryTimeout;
}

test "food workload regression loose food cannot fund a quarry and an unregistered basket takes nine seconds to extract" {
    const Test = struct {
        const basket: warehouse.Cell = .{ 10, 10, 48 };
        const loose: warehouse.Cell = .{ 12, 12, 48 };
        const pallet: warehouse.Cell = .{ 31, 10, 48 };
        const lender: warehouse.Cell = .{ 10, 20, 48 };
        const world_chunks: [3]u32 = .{ 4, 4, 4 };

        fn seed(service: *Service, _: void) !void {
            try Bridge.pallet(service, pallet);
        }

        fn nothingToSpend(service: *Service, quarry_id: u64) !void {
            const id: warehouse.Identity = .{ .world_session = service.world_session, .kind = .quarry, .id = quarry_id, .lifetime = quarry_id };
            const shortage = service.food_availability.shortage(.{ .object = id, .kind = .quarry }) orelse return error.MissingFoodShortage;
            try std.testing.expectEqual(0, shortage.available);
            try std.testing.expectEqual(30, shortage.cost.labor);
        }

        const Haul = @import("quarry_jobs.zig").Schedule;

        fn readHaul(service: *Service, result: *Haul) !void {
            const record = service.worker_state.warehouses.delivery_state.records.get(1) orelse return error.MissingBasketDelivery;
            try std.testing.expectEqual(.basket, record.intent.material);
            try std.testing.expectEqual(1, record.cargo);
            result.* = record.quarrySchedule() orelse return error.MissingBasketSchedule;
        }
    };
    const a = std.testing.allocator;
    const layout = try engine.WorldLayout.init(.{ .size_in_chunks = @bitCast(Test.world_chunks) });
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const path = try temp.parent_dir.realPathFileAlloc(io, &temp.sub_path, a);
    defer a.free(path);
    const descriptor = try format.encodeDescriptor(a, .{ .dimensions = Test.world_chunks, .generator_id = format.generator_id, .seed = 0, .settings = &format.flat_settings });
    defer a.free(descriptor);
    var uuid: [16]u8 = undefined;
    try io.randomSecure(&uuid);
    const global = format.encodeGlobal(.{});
    const player: format.Player = .{
        .id = 1,
        .feet = viewpoint(&layout, Test.loose),
        .yaw = 0,
        .pitch = 0,
        .inventory = @backingInt(warehouse.BlockType.food_crate),
        .inventory_revision = 4,
        .crate = .{ .crate = .{ .units = .init(1_000) }, .settled_tick = .zero },
    };
    const player_bytes = try a.alloc(u8, format.encodedPlayerSize(player));
    defer a.free(player_bytes);
    try format.writePlayerAt(player, player_bytes, .zero);
    var store = try storage.Store.create(a, path, .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = player_bytes, .player_count = 1 }, .{});
    defer store.deinit();
    const service = try Service.createPersistent(io, a, &layout, .flat, &store, .{});
    defer service.destroy();
    const client = try service.createClient();
    client.publishCheckpoint(player);

    try placeBlocks(service, &.{ Test.basket, Test.lender }, .basket);
    try onWorker(service, {}, Test.seed);
    try registerReceiver(client, &layout, Test.pallet, .basket);
    const actor: gatherer_commands.Actor = .{ .viewpoint = viewpoint(&layout, Test.basket) };
    const target: gatherer_commands.Target = .{ .identity = .{ .world_session = service.world_session, .id = 1 }, .aim_cell = Test.basket };
    try std.testing.expectEqual(.success, (try manageBasket(client, .{ .actor = actor, .action = .{ .stop = target } })).status);
    const guarded = try editBlock(client, .{ .block = Test.basket, .action = .remove });
    try std.testing.expectEqual(.constraint_violation, guarded.status);
    try std.testing.expectEqual(.gatherer_claim, guarded.failure.?.reason);
    try std.testing.expectEqual(.overlap, (try designateQuarry(client, Test.basket)).status);
    try std.testing.expectEqual(.success, (try manageBasket(client, .{ .actor = actor, .action = .{ .unregister = target } })).status);
    const quarry = try designateQuarry(client, Test.basket);
    try std.testing.expectEqual(.success, quarry.status);
    const quarry_id = quarry.zone_id.?;

    // The held crate initially has enough units to pay and is beside the quarry.
    // Moving it to a real nearby floor must leave the same zero available.
    try std.testing.expectEqual(0, (try settle(service, .{}, null)).live_trips);
    try onWorker(service, quarry_id, Test.nothingToSpend);
    const placed = try editBlock(client, .{
        .block = Test.loose,
        .action = .{ .put = .food_crate },
        .player = .{ .id = player.id, .expected_sequence = 0, .inventory_revision = player.inventory_revision },
        .crate = player.crate,
    });
    try std.testing.expectEqual(.success, placed.status);
    try std.testing.expectEqual(null, client.playerState().?.crate);
    const atop: warehouse.Cell = .{ Test.loose[0], Test.loose[1], Test.loose[2] + 1 };
    const unsupported = try editBlock(client, .{ .block = atop, .action = .{ .put = .basket } });
    try std.testing.expectEqual(.constraint_violation, unsupported.status);
    try std.testing.expectEqual(.incompatible_support, unsupported.failure.?.reason);
    try std.testing.expectEqual(.unsupported_material, (try designateQuarry(client, Test.loose)).status);
    var captured = try blueprint.compile(a, .{ .size = .{ 1, 1, 1 }, .cells = &.{.food_crate} }, .{ .horizontal_limit = 31 });
    defer if (captured == .valid) captured.valid.deinit(a);
    try std.testing.expect(captured == .invalid);
    try std.testing.expectEqual(.invalid_contents, captured.invalid.code);
    try std.testing.expectEqual(0, (try advance(service, 59_999, null)).live_trips);
    try onWorker(service, quarry_id, Test.nothingToSpend);

    // A real local harvest wakes the accepted quarry. Its unregistered basket
    // uses the toolbox extraction time and enters the ordinary delivery phase.
    try std.testing.expectEqual(1, (try advance(service, 60_000, null)).live_trips);
    var haul: Test.Haul = undefined;
    try onWorker(service, &haul, Test.readHaul);
    try std.testing.expectEqual(.basket, haul.source_material);
    try std.testing.expectEqual(.extracting, haul.phase);
    try std.testing.expectEqual(60_000, haul.actual_start_ms);
    try std.testing.expectEqual(69_000, haul.extraction_due_ms);
    _ = try advance(service, 68_999, null);
    try onWorker(service, &haul, Test.readHaul);
    try std.testing.expectEqual(.extracting, haul.phase);
    _ = try advance(service, 69_000, null);
    try onWorker(service, &haul, Test.readHaul);
    try std.testing.expectEqual(.hauling, haul.phase);
    try std.testing.expectEqual(79_000, haul.arrival_due_ms);
    const delivered = try advance(service, haul.arrival_due_ms, null);
    try std.testing.expectEqual(0, delivered.live_trips);
    try std.testing.expectEqual(1, delivered.first_warehouse.?.stock);
}
