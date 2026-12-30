//! Opt-in, controlled-clock forest workloads on the ordinary authority worker.
const std = @import("std");
const options = @import("tree_workload_options");
const wds = @import("world_data_service.zig");
const Service = wds.WorldDataService;
const Testing = wds.Testing;
const Time = wds.world_clock.Time;
const ChunkCoords = @import("engine").ChunkCoords;
const WorldChunk = @import("world.zig").WorldChunk;
const WorldGenerator = @import("world_generator.zig").WorldGenerator;
const Fixture = @import("testing/world_fixture.zig").PersistenceFixture;
const worker = @import("testing/worker.zig");
const tree_ownership = @import("tree_ownership.zig");
const cut_orders = @import("tree_cut_orders.zig");
const FoodStock = @import("food.zig").WarehouseStock;
const warehouse = @import("warehouse_state.zig");
const format = @import("persistence/format.zig");
const saved_cuts = @import("persistence/tree_cut_orders.zig");
const saved_growth = @import("persistence/tree_growth.zig");
const Store = @import("persistence/storage.zig").Store;

const allocator = std.testing.allocator;
const io = std.testing.io;
const timeout = 10 * std.time.ns_per_s;
const tree_count = 24;
const simulation_options: Fixture.Options = .{
    .scheduling = .automatic,
    .food = .local_payment,
    .players = &.{.{ .id = 1, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 }},
};

fn now() i96 {
    return wds.persistence.now(io);
}

fn ms(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn pollDelay() !void {
    try std.Io.sleep(io, .fromMilliseconds(1), .awake);
}

fn selection(min: [3]u32, size: [3]u32) cut_orders.Selection {
    return .{ .bounds = .{ .min = min, .size = size }, .first = min[0..2].* };
}

fn expectBatch(peak: usize) !void {
    try std.testing.expect(peak > 0 and peak <= Testing.tree_cut_batch_budget);
}

const Lifecycle = struct {
    const plant_count = 8;
    const cut_start: Time = .{ .milliseconds = 570_000 };
    const cut_due: Time = .{ .milliseconds = 600_000 };
    const delivery_due: Time = .{ .milliseconds = 620_000 };
    const Observer = Testing.RegionalObserver;
    const ObserverConnection = struct { client: *wds.Client, observer: *Observer };
    const Phase = enum { paid, blocked, settled };
    const Timings = struct { capture: i96, cut_save: i96, elapsed: i96 };

    const Progress = struct {
        paid: usize,
        cuts: u64,
        departures: u64,
        handovers: u64,
        log_stock: u32,
        parked: u32,
        young: usize = 0,
        blocked_on_stone: usize = 0,
        attempts: u64,
        peak_batch: usize,

        fn reached(self: Progress, phase: Phase) bool {
            return switch (phase) {
                .paid => self.paid == tree_count and self.cuts == 0,
                .blocked => self.cuts == tree_count and self.departures == tree_count and self.blocked_on_stone == plant_count,
                .settled => self.handovers == tree_count and self.parked == 0 and self.young == plant_count,
            };
        }
    };

    forest: [tree_count]tree_ownership.Record = undefined,
    blocked_plants: [plant_count]struct { instance: tree_ownership.Instance, stone: [3]u32 } = undefined,
    order: cut_orders.Id = undefined,
    log_receiver: warehouse.Identity = undefined,

    fn seed(self: *Lifecycle, service: *Service) !void {
        for (&self.forest, 0..) |*tree, index| {
            tree.* = Testing.adultTree(.{ @intCast(20 + 5 * (index % 6)), @intCast(20 + 5 * (index / 6)), 64 }, .compact);
            try Testing.seedTree(service, tree.*);
        }
        for (&self.blocked_plants, 0..) |*blocked, index| {
            const root: [3]u32 = .{ @intCast(58 + 8 * (index % 4)), @intCast(68 + 12 * (index / 4)), 64 };
            const owner = index + 2;
            try Testing.giveSapling(service, owner);
            try Testing.seedBlock(&service.worker_state, .{ root[0], root[1], root[2] - 1 }, .{ .put = .dirt });
            const result = try service.tryPlantTree(.{ root[0], root[1], root[2] }, .{ .id = owner, .inventory_revision = 0 });
            const plant = switch (result) {
                .planted => |plant| plant,
                .blocked => return error.WorkloadPlantingBlocked,
            };
            try std.testing.expectEqual(cut_due, plant.due);
            const adult = plant.adultDescriptor();
            const stone = for (adult.variant.geometry().cells) |part| {
                if (part.offset[2] >= 5) break adult.worldCell(service.layout.size_in_blocks, part.offset).?;
            } else return error.WorkloadBlockerOutsideMask;
            try Testing.seedBlock(&service.worker_state, stone, .{ .put = .stone });
            blocked.* = .{ .instance = plant.instance, .stone = stone };
        }
    }

    fn confirm(self: *Lifecycle, service: *Service) !void {
        Testing.admitClock(service);
        try std.testing.expectEqual(cut_start, service.worker_state.time);
        _ = try Testing.seedWarehouse(service, .{ .cell = .{ 32, 47, 64 }, .width = 3, .stock = 10_000 });
        self.log_receiver = try Testing.seedWarehouse(service, .{ .cell = .{ 32, 42, 64 }, .width = 4, .material = .tree_trunk });
        self.order = try service.confirmTreeCutOrder(selection(.{ 15, 15, 64 }, .{ 40, 30, 1 }), &self.forest);
    }

    fn sample(self: *const Lifecycle, service: *Service) !Progress {
        const state = &service.worker_state;
        const growth = &state.tree_growth;
        const receiver = state.warehouses.get(self.log_receiver) orelse return error.WorkloadLogReceiverMissing;
        const paid = if (state.cut_orders.get(self.order)) |order| order.active else 0;
        var progress: Progress = .{
            .paid = paid,
            .cuts = state.log_piles.next_id - 1,
            .departures = state.warehouses.delivery_state.next_id - 1,
            .handovers = state.warehouses.delivery_state.retired_count,
            .log_stock = receiver.stock,
            .parked = growth.parked.count(),
            .attempts = service.test_tree_growth_attempts,
            .peak_batch = service.test_tree_cut_peak_batch,
        };
        for (self.blocked_plants) |blocked| {
            const record = growth.get(blocked.instance.lifetime) orelse return error.WorkloadPlantMissing;
            try std.testing.expectEqual(blocked.instance, record.instance);
            if (record.stage == .young and !record.waiting) progress.young += 1;
            if (record.stage == .sapling and record.waiting and growth.parked.contains(.{ .cell = blocked.stone }))
                progress.blocked_on_stone += 1;
        }
        return progress;
    }

    fn clearBlockers(self: *const Lifecycle, service: *Service) !void {
        for (self.blocked_plants) |blocked| try Testing.removeBlock(service, blocked.stone);
    }

    fn wait(self: *const Lifecycle, service: *Service, phase: Phase, connection: ?ObserverConnection) !Progress {
        const end = now() + timeout;
        var latest: ?Progress = null;
        while (now() < end) {
            if (connection) |conn| {
                _ = try conn.observer.pump(conn.client, false);
                try conn.observer.resync(conn.client);
            }
            const progress = try worker.run(service, self, sample);
            if (progress.reached(phase)) return progress;
            latest = progress;
            try pollDelay();
        }
        std.debug.print("forest_lifecycle timeout phase={t} last={any}\n", .{ phase, latest });
        return error.ForestLifecycleTimeout;
    }

    fn waitForObserver(connection: ObserverConnection, order: cut_orders.Id, initial: bool) !void {
        const end = now() + timeout;
        const cache = &connection.observer.cache;
        while (now() < end) {
            _ = try connection.observer.pump(connection.client, false);
            try connection.observer.resync(connection.client);
            var jobs = cache.jobs.valueIterator();
            var active_cuts: usize = 0;
            var working: u16 = 0;
            var active_jobs: usize = 0;
            while (jobs.next()) |job| {
                if (job.record.status != .accepted) continue;
                active_jobs += 1;
                switch (job.record.work) {
                    .cut_order => |cut_order| if (job.record.identity.id == order) {
                        working = cut_order.working;
                    },
                    .lumberjack => |cut| if (cut.order == order) {
                        try std.testing.expectEqual(cut_due, cut.deadline);
                        active_cuts += 1;
                    },
                    else => {},
                }
            }
            if (initial) {
                if (active_cuts == tree_count and working == tree_count and active_jobs == tree_count + 1) return;
            } else if (cache.time_reference) |reference| {
                if (reference.time.milliseconds >= delivery_due.milliseconds and active_jobs == 0) return;
            }
            try pollDelay();
        }
        std.debug.print("forest_lifecycle observer timeout initial={any} cached_jobs={d}\n", .{ initial, cache.jobs.count() });
        return error.ForestObserverTimeout;
    }

    fn waitForCapture(service: *Service, intent: u64) !wds.persistence.Status {
        const end = now() + timeout;
        while (now() < end) {
            const status = service.persistenceStatus();
            if (status.intent_id == intent) {
                if (status.phase == .failed) {
                    std.debug.print("forest_lifecycle save failed: {s}\n", .{status.error_name orelse "unknown error"});
                    return error.ForestSaveFailed;
                }
                // The worker assigns a sequence only after freezing the snapshot.
                if (status.target_sequence != 0) return status;
            }
            try pollDelay();
        }
        return error.ForestCaptureTimeout;
    }

    fn verifySavedState(self: *const Lifecycle, f: *const Fixture, sequence: u64) !void {
        try std.testing.expectEqual(sequence, f.store.sequence);
        try std.testing.expectEqual(cut_start, try format.decodeGlobal(f.store.global));
        const snapshot = try format.globalSimulation(f.store.global);
        try std.testing.expectEqual(1, snapshot.piles.next_id);
        try std.testing.expectEqual(0, snapshot.piles.records.len);
        try std.testing.expectEqual(1, snapshot.cuts.order_count);
        const size = f.layout.size_in_blocks;
        var cuts = try saved_cuts.restore(allocator, snapshot.cuts, size, f.store.limits.zones.zone_budgets, cut_start, snapshot.growth.next_id);
        defer cuts.deinit(allocator);
        const order = cuts.get(self.order) orelse return error.ForestSavedOrderMissing;
        try std.testing.expectEqual(tree_count, order.active);
        try std.testing.expectEqual(0, order.pending);
        var paid = order.activeCuts();
        while (paid.next()) |cut|
            try std.testing.expectEqual(cut_orders.Timing{ .start = cut_start, .deadline = cut_due }, cut.timing);
        var growth = try saved_growth.restore(allocator, snapshot.growth, size, cut_start);
        defer growth.deinit(allocator);
        try std.testing.expectEqual(plant_count, growth.count());
        for (self.blocked_plants) |blocked| {
            const record = growth.get(blocked.instance.lifetime) orelse return error.ForestSavedPlantMissing;
            try std.testing.expectEqual(blocked.instance, record.instance);
            try std.testing.expectEqual(.sapling, record.stage);
            try std.testing.expectEqual(cut_due, record.due);
            try std.testing.expectEqual(false, record.waiting);
        }
    }

    fn run(observed: bool, round: usize) !Timings {
        const f = try Fixture.init(simulation_options);
        defer f.deinit();
        const service = f.service;
        var lifecycle: Lifecycle = .{};
        try worker.run(service, &lifecycle, seed);
        try service.advanceTo(cut_start);
        try worker.run(service, &lifecycle, confirm);
        _ = try lifecycle.wait(service, .paid, null);

        var observer: Observer = .{};
        defer observer.deinit();
        const connection: ?ObserverConnection = if (observed) .{ .client = try service.createClient(), .observer = &observer } else null;
        if (connection) |conn| {
            for ([_]ChunkCoords{ .{ 0, 0, 2 }, .{ 1, 0, 2 }, .{ 0, 1, 2 }, .{ 1, 1, 2 } }) |coords|
                _ = try observer.subscribe(conn.client, coords, .surface);
            try waitForObserver(conn, lifecycle.order, true);
        }
        const baseline_rows = observer.row_packages;

        const start = now();
        const intent = service.requestSave(false);
        const capture = try waitForCapture(service, intent);
        const capture_elapsed = now() - start;
        try std.testing.expectEqual(cut_start, capture.time);
        try service.advanceTo(cut_due);
        const blocked = try lifecycle.wait(service, .blocked, connection);
        const save = try f.waitSave(intent);
        const cut_save = now() - start;
        try std.testing.expectEqual(.complete, save.phase);
        try std.testing.expect(save.source_bytes > 0);
        try std.testing.expectEqual(capture.target_sequence, save.durable_sequence);
        try std.testing.expectEqual(0, blocked.paid);
        try std.testing.expectEqual(0, blocked.handovers);
        try std.testing.expectEqual(plant_count, blocked.parked);
        try std.testing.expectEqual(plant_count, blocked.attempts);

        try worker.run(service, &lifecycle, clearBlockers);
        try service.advanceTo(delivery_due);
        const settled = try lifecycle.wait(service, .settled, connection);
        if (connection) |conn| _ = try observer.pump(conn.client, false);
        const elapsed = now() - start;
        try std.testing.expectEqual(tree_count, settled.log_stock);
        try std.testing.expectEqual(tree_count, settled.cuts);
        try std.testing.expectEqual(tree_count, settled.departures);
        try std.testing.expectEqual(blocked.attempts + plant_count, settled.attempts);
        try expectBatch(settled.peak_batch);
        try lifecycle.verifySavedState(f, capture.target_sequence);
        if (connection) |conn| {
            try waitForObserver(conn, lifecycle.order, false);
            try std.testing.expect(observer.row_packages > baseline_rows);
        }

        std.debug.print("forest_lifecycle observer={any} round={d} cuts={d} departures={d} handovers={d} log_stock={d} blocked_attempts={d} wake_attempts={d} young={d} changed_cells={d} max_cut_commit_batch={d} capture_world_ms={d} save_source_bytes={d} regional_row_updates={d} capture_ms={d:.3} cut_save_ms={d:.3} elapsed_ms={d:.3}\n", .{
            observed,          round,                 settled.cuts,        settled.departures,
            settled.handovers, settled.log_stock,     blocked.attempts,    settled.attempts - blocked.attempts,
            settled.young,     plant_count,           settled.peak_batch,  capture.time.milliseconds,
            save.source_bytes, observer.row_packages, ms(capture_elapsed), ms(cut_save),
            ms(elapsed),
        });
        return .{ .capture = capture_elapsed, .cut_save = cut_save, .elapsed = elapsed };
    }
};

const Contention = struct {
    const start_cell: [3]u32 = .{ 20, 30, 64 };
    const first_deadline: Time = .{ .milliseconds = cut_orders.duration_ms };
    const final_deadline: Time = .{ .milliseconds = 2 * cut_orders.duration_ms };
    const Timings = struct { admission: i96, first_wave_end_to_end: i96, elapsed: i96 };
    const Progress = struct {
        active: [4]usize = @splat(0),
        pending: usize = 0,
        waiting: usize = 0,
        cuts: u32,
        food: u32,
        peak_batch: usize,
    };

    initial_food: u32,
    split: bool,
    source: warehouse.Identity = undefined,
    orders: [4]cut_orders.Id = @splat(0),

    fn seed(self: *Contention, service: *Service) !void {
        var forest: [tree_count]tree_ownership.Record = undefined;
        for (0..4) |quadrant| {
            const lower = origin(quadrant);
            for (forest[quadrant * 6 ..][0..6], 0..) |*record, slot| {
                record.* = Testing.adultTree(.{
                    lower[0] + 2 + @as(u32, @intCast(slot % 2)) * 5,
                    lower[1] + 2 + @as(u32, @intCast(slot / 2 % 2)) * 5,
                    start_cell[2] + @as(u32, @intCast(slot / 4)) * 15,
                }, .compact);
                try Testing.seedTree(service, record.*);
            }
        }
        self.source = try Testing.seedWarehouse(service, .{ .cell = .{ 25, 23, 64 }, .stock = self.initial_food });
        if (self.split) {
            for (&self.orders, 0..) |*order, quadrant| {
                order.* = try service.confirmTreeCutOrder(selection(origin(quadrant), .{ 10, 10, 16 }), forest[quadrant * 6 ..][0..6]);
                try std.testing.expectEqual(6, service.worker_state.cut_orders.get(order.*).?.limit);
            }
        } else {
            self.orders[0] = try service.confirmTreeCutOrder(selection(start_cell, .{ 20, 20, 16 }), &forest);
            try std.testing.expectEqual(14, service.worker_state.cut_orders.get(self.orders[0]).?.limit);
        }
    }

    fn origin(quadrant: usize) [3]u32 {
        return .{ start_cell[0] + 10 * @as(u32, @intCast(quadrant % 2)), start_cell[1] + 10 * @as(u32, @intCast(quadrant / 2)), start_cell[2] };
    }

    fn refill(self: *const Contention, service: *Service) !void {
        try Testing.depositFood(service, self.source, 12 * cut_orders.food_cost);
    }

    fn sample(self: *const Contention, service: *Service) !Progress {
        const state = &service.worker_state;
        const source = state.warehouses.get(self.source) orelse return error.WorkloadFoodSourceMissing;
        var progress: Progress = .{
            .cuts = state.log_piles.records.count(),
            .food = source.food_stock.project(.at(state.time)).units.count(),
            .peak_batch = service.test_tree_cut_peak_batch,
        };
        for (self.orders, &progress.active) |id, *jobs| if (state.cut_orders.get(id)) |order| {
            jobs.* = order.active;
            progress.pending += order.pending;
            progress.waiting += order.food_waiters;
        };
        return progress;
    }

    fn wait(self: *const Contention, service: *Service, active: usize, cuts: u32, waiting: usize) !Progress {
        const end = now() + timeout;
        var latest: ?Progress = null;
        while (now() < end) {
            const progress = try worker.run(service, self, sample);
            const total = @reduce(.Add, @as(@Vector(4, usize), progress.active));
            if (progress.cuts == cuts and total == active and progress.waiting == waiting) return progress;
            latest = progress;
            try pollDelay();
        }
        std.debug.print("forest_contention timeout expected_active={d} expected_cuts={d} expected_waiting={d} last={any}\n", .{ active, cuts, waiting, latest });
        return error.ForestContentionTimeout;
    }

    fn run(scarce: bool, split: bool, round: usize) !Timings {
        const f = try Fixture.init(simulation_options);
        defer f.deinit();
        const service = f.service;
        const initial_food: u32 = if (scarce) 1_800 else 4_600;
        const first_cuts: u32 = if (scarce) 12 else if (split) 24 else 14;
        const waiting = if (scarce) tree_count - first_cuts else 0;
        var contention: Contention = .{ .initial_food = initial_food, .split = split };

        const start = now();
        try worker.run(service, &contention, seed);
        const first = try contention.wait(service, first_cuts, 0, waiting);
        const admission = now() - start;
        const expected_by_order: [4]usize = if (split) @splat(if (scarce) 3 else 6) else .{ first_cuts, 0, 0, 0 };
        try std.testing.expectEqual(expected_by_order, first.active);
        try std.testing.expectEqual(tree_count - first_cuts, first.pending);
        try std.testing.expectEqual(initial_food - first_cuts * cut_orders.food_cost, first.food);

        try service.advanceTo(first_deadline);
        const next_wave = if (scarce) 0 else tree_count - first_cuts;
        const at_deadline = try contention.wait(service, next_wave, first_cuts, waiting);
        const first_wave_end_to_end = now() - start;
        const stock_after_first_payment: FoodStock = .{ .units = .init(first.food) };
        const stock_before_next_wave = stock_after_first_payment.project(.at(first_deadline)).units.count();
        const food_after_next_payment = stock_before_next_wave - next_wave * cut_orders.food_cost;
        try std.testing.expectEqual(food_after_next_payment, at_deadline.food);
        if (scarce) {
            try worker.run(service, &contention, refill);
            const refilled = try contention.wait(service, 12, 12, 0);
            try std.testing.expectEqual(0, refilled.food);
        }
        const settled = if (first_cuts == tree_count) at_deadline else settled: {
            try service.advanceTo(final_deadline);
            break :settled try contention.wait(service, 0, tree_count, 0);
        };
        const elapsed = now() - start;
        try std.testing.expectEqual(0, settled.pending);
        const stock_at_first_deadline: FoodStock = .{ .units = .init(food_after_next_payment), .settled_tick = .at(first_deadline) };
        const finish = if (first_cuts == tree_count) first_deadline else final_deadline;
        try std.testing.expectEqual(stock_at_first_deadline.project(.at(finish)).units.count(), settled.food);
        try expectBatch(settled.peak_batch);

        std.debug.print("forest_contention scarce={any} split={any} round={d} initial_food={d} first_wave_by_order={any} first_food_waiters={d} food_after_acceptance={d} first_deadline_cuts={d} next_wave_at_first_deadline={any} final_cuts={d} final_food={d} final_world_ms={d} max_cut_commit_batch={d} admission_ms={d:.3} first_wave_end_to_end_ms={d:.3} elapsed_ms={d:.3}\n", .{
            scarce,             split,         round,                     initial_food,
            first.active,       first.waiting, first.food,                at_deadline.cuts,
            at_deadline.active, settled.cuts,  settled.food,              service.worldTime().milliseconds,
            settled.peak_batch, ms(admission), ms(first_wave_end_to_end), ms(elapsed),
        });
        return .{ .admission = admission, .first_wave_end_to_end = first_wave_end_to_end, .elapsed = elapsed };
    }
};

const Reload = struct {
    const chunk_count = 16;
    const generator: WorldGenerator = .{ .natural = .{ .seed = 12345, .settings = .{ .beaches = false } } };
    const saved_time: Time = .{ .milliseconds = 15_000 };
    const Timings = struct { first_visit: i96, open_prepare: i96, reload: i96 };

    initial: [chunk_count]?WorldChunk = @splat(null),
    compare: bool = false,
    tree_records: usize = 0,

    fn checkChunk(self: *Reload, index: usize, chunk: *const WorldChunk) !void {
        const entry = &self.initial[index];
        if (self.compare) {
            try std.testing.expectEqualDeep(entry.*.?.content.toData(), chunk.content.toData());
            try std.testing.expectEqualDeep(entry.*.?.metadata.trees.entries.items, chunk.metadata.trees.entries.items);
        } else {
            entry.* = try chunk.tryClone(allocator);
            self.tree_records += chunk.metadata.trees.entries.items.len;
        }
    }

    fn visit(self: *Reload, service: *Service) !void {
        const state = &service.worker_state;
        try std.testing.expectEqual(0, state.generated_chunk_count);
        var coords: [chunk_count]ChunkCoords = undefined;
        for (&coords, 0..) |*cell, index|
            cell.* = .{ 113 + @as(i32, @intCast(index % 4)), 353 + @as(i32, @intCast(index / 4)), 16 };
        try Testing.visitChunks(service, &coords, self, checkChunk);
        try std.testing.expectEqual(chunk_count, state.generated_chunk_count);
        try std.testing.expectEqual(0, state.modified_chunks.count());
    }

    fn storeBytes(store: *const Store) !u64 {
        var total = try store.base.size();
        for (store.segments.items) |segment| total += try segment.file.size();
        return total;
    }

    fn save(f: *Fixture, final: bool) !void {
        const status = try f.waitSave(f.service.requestSave(final));
        try std.testing.expectEqual(.complete, status.phase);
        try std.testing.expectEqual(0, status.source_bytes);
        try std.testing.expectEqual(0, f.store.index.count());
        if (final) try std.testing.expect(status.base_installed_ns > 0);
    }

    fn run(round: usize) !Timings {
        const f = try Fixture.init(.{ .dimensions = .{ 2048, 1024, 32 }, .generator = generator });
        defer f.deinit();
        var probe: Reload = .{};
        defer for (probe.initial) |entry| if (entry) |chunk| chunk.deinit(allocator);

        const initial_bytes = try storeBytes(&f.store);
        const visit_start = now();
        try worker.run(f.service, &probe, visit);
        const first_visit = now() - visit_start;
        try std.testing.expect(probe.tree_records > 0);
        const viewed_bytes = try storeBytes(&f.store);
        try std.testing.expectEqual(initial_bytes, viewed_bytes);
        try save(f, false);
        const explicit_save_bytes = try storeBytes(&f.store);
        try f.service.advanceTo(saved_time);
        try save(f, false);
        const clock_save_bytes = try storeBytes(&f.store);
        try save(f, true);
        const compacted_bytes = try storeBytes(&f.store);

        f.stop();
        const open_start = now();
        try f.reopen();
        const open_prepare = now() - open_start;
        try std.testing.expectEqual(0, f.store.index.count());
        try std.testing.expectEqual(saved_time, f.service.worldTime());
        const reopened_bytes = try storeBytes(&f.store);
        probe.compare = true;
        const reload_start = now();
        try worker.run(f.service, &probe, visit);
        const reload = now() - reload_start;
        try std.testing.expectEqual(reopened_bytes, try storeBytes(&f.store));

        std.debug.print("forest_reload generator={d} format={d} round={d} seed={d} chunks={d} tree_records={d} persisted_chunks={d} initial_bytes={d} viewed_bytes={d} explicit_save_bytes={d} clock_save_bytes={d} compacted_bytes={d} reopened_bytes={d} first_visit_ms={d:.3} open_prepare_ms={d:.3} reload_ms={d:.3}\n", .{
            format.generator_version, format.current_write_version, round,                 generator.natural.seed,
            chunk_count,              probe.tree_records,           f.store.index.count(), initial_bytes,
            viewed_bytes,             explicit_save_bytes,          clock_save_bytes,      compacted_bytes,
            reopened_bytes,           ms(first_visit),              ms(open_prepare),      ms(reload),
        });
        return .{ .first_visit = first_visit, .open_prepare = open_prepare, .reload = reload };
    }
};

fn median(comptime field: []const u8, samples: anytype) f64 {
    const Sample = @typeInfo(@TypeOf(samples)).pointer.child;
    std.mem.sortUnstable(Sample, samples, {}, struct {
        fn lessThan(_: void, lhs: Sample, rhs: Sample) bool {
            return @field(lhs, field) < @field(rhs, field);
        }
    }.lessThan);
    const lower = @field(samples[(samples.len - 1) / 2], field);
    const upper = @field(samples[samples.len / 2], field);
    return (ms(lower) + ms(upper)) / 2;
}

test "forest authority workload benchmark" {
    const rounds = options.rounds;
    const lifecycle = try allocator.alloc(Lifecycle.Timings, rounds);
    defer allocator.free(lifecycle);
    for ([_]bool{ false, true }) |observed| {
        for (lifecycle, 1..) |*timing, round| timing.* = try Lifecycle.run(observed, round);
        std.debug.print("forest_lifecycle_summary observer={any} rounds={d} capture_median_ms={d:.3} cut_save_median_ms={d:.3} elapsed_median_ms={d:.3}\n", .{
            observed, rounds, median("capture", lifecycle), median("cut_save", lifecycle), median("elapsed", lifecycle),
        });
    }

    const contention = try allocator.alloc(Contention.Timings, rounds);
    defer allocator.free(contention);
    for ([_]bool{ false, true }) |scarce| for ([_]bool{ false, true }) |split| {
        for (contention, 1..) |*timing, round| timing.* = try Contention.run(scarce, split, round);
        std.debug.print("forest_contention_summary scarce={any} split={any} rounds={d} admission_median_ms={d:.3} first_wave_end_to_end_median_ms={d:.3} elapsed_median_ms={d:.3}\n", .{
            scarce, split, rounds, median("admission", contention), median("first_wave_end_to_end", contention), median("elapsed", contention),
        });
    };

    const reload = try allocator.alloc(Reload.Timings, rounds);
    defer allocator.free(reload);
    for (reload, 1..) |*timing, round| timing.* = try Reload.run(round);
    std.debug.print("forest_reload_summary rounds={d} first_visit_median_ms={d:.3} open_prepare_median_ms={d:.3} reload_median_ms={d:.3}\n", .{
        rounds, median("first_visit", reload), median("open_prepare", reload), median("reload", reload),
    });
}
