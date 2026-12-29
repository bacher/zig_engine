//! Opt-in synthetic mixed cargo geometry, observation and CPU preparation probe.
//! Admission/resource execution and GPU work are outside these measurements.
const std = @import("std");
const engine = @import("engine");
const stream = @import("regional_job_stream.zig");
const client_module = @import("regional_job_client.zig");
const presentation = @import("cargo_presentation.zig");
const renderer = engine.cargo_renderer;
const Camera = @typeInfo(@FieldType(engine.Scene, "camera")).pointer.child;
const Budget = @import("persistence/budget.zig").Budget;
const io = std.testing.io;
const Cell = @import("supply_geometry.zig").Cell;

fn now() i96 {
    return std.Io.Clock.cpu_thread.now(io).nanoseconds;
}

fn micros(ns: i96) i96 {
    return @divTrunc(ns, std.time.ns_per_us);
}

fn record(id: u64, from: Cell, to: Cell) stream.Record {
    return .{
        .identity = .{ .world_session = 7, .id = id },
        .material = .crushed_stone,
        .quantity = 1,
        .cargo = 1,
        .status = if (id % 3 == 0) .extracting else .accepted,
        .work = if (id % 3 == 1) .{ .construction = .{
            .warehouse = .{ .world_session = 7, .kind = .warehouse, .id = 1, .lifetime = 1 },
            .site = .{ .world_session = 7, .kind = .construction, .id = 3, .lifetime = 3 },
            .target_index = 0,
            .pickup = from,
            .target = to,
            .dispatch_ms = 0,
            .arrival_ms = 2_500_000,
            .finish_ms = 2_503_000,
        } } else if (id % 3 == 2) .{ .warehouse_haul = .{
            .source = .{ .world_session = 7, .kind = .warehouse, .id = 1, .lifetime = 1 },
            .destination = .{ .world_session = 7, .kind = .warehouse, .id = 4, .lifetime = 4 },
            .pickup = from,
            .dropoff = to,
            .dispatch_ms = 0,
            .arrival_ms = 2_500_000,
        } } else .{ .quarry = .{
            .quarry = .{ .world_session = 7, .kind = .quarry, .id = 2, .lifetime = 2 },
            .quarry_bounds = .{ .min = from, .size = .{ 1, 1, 1 } },
            .source_cell = from,
            .source_material = .stone,
            .destination = .{ .world_session = 7, .kind = .warehouse, .id = 1, .lifetime = 1 },
            .destination_geometry = .{ .origin = to, .bounds = .{ .xmin = 0, .xmax = 0, .ymin = 0, .ymax = 0 } },
            .endpoint = to,
            .actual_start_ms = 0,
            .assigned_start_ms = 0,
            .extraction_due_ms = 1000,
            .arrival_due_ms = 2_501_000,
        } },
    };
}

const Shape = enum { local, regional, world_diagonal, scattered_5000m, dense_5000m };

fn endpoints(world: *const engine.WorldLayout, i: usize, shape: Shape) [2]Cell {
    if (shape == .world_diagonal) return .{ .{ 0, 0, 0 }, .{ world.size_in_blocks[0] / 2, world.size_in_blocks[1] - 1, world.size_in_blocks[2] - 1 } };
    if (shape == .dense_5000m) return .{ .{ 17, 2057, 64 }, .{ 5017, 2057, 64 } };
    // Scattered across the full world surface, with varied cell/chunk offsets.
    const from: Cell = .{ @intCast((i * 97 + 17) % world.size_in_blocks[0]), @intCast((i * 53 + 9) % (world.size_in_blocks[1] - 1024)), @intCast(32 + (i * 7) % 128) };
    const delta: Cell = switch (shape) {
        .local => .{ 96, 48, 8 },
        .scattered_5000m => .{ 5000, 0, 0 },
        else => .{ 2048, 768, 256 },
    };
    return .{ from, .{ (from[0] + delta[0]) % world.size_in_blocks[0], from[1] + delta[1], from[2] + delta[2] } };
}

test "cargo transit index scale benchmark" {
    if (@import("builtin").mode != .fast) return error.SkipZigTest;
    const world = try engine.WorldLayout.init(@import("consts.zig").WORLD_SETTINGS);
    std.debug.print("cargo_transit_scale synthetic=true zig={s} arch={s} os={s} record_bytes={d} reference_bytes={d} directory_slot_bytes={d} page_size={d} region_envelopes_per_package={d} maximum_task_payload_bytes={d}\n", .{
        @import("builtin").zig_version_string, @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag), @sizeOf(stream.Record), @sizeOf(u64), @sizeOf(stream.Page), stream.page_size, stream.regions_per_package, stream.maximum_payload_bytes,
    });
    try run(&world, .local, 100_000, 100_000);
    try run(&world, .regional, 4096, 4096);
    // Retain the previous extreme-route probe at its actual live count.
    try run(&world, .world_diagonal, 1024, 100_000);
    try run(&world, .scattered_5000m, 4096, 100_000);
    try run(&world, .dense_5000m, 4096, 100_000);
}

fn run(world: *const engine.WorldLayout, shape: Shape, count: usize, phase_operations: usize) !void {
    var memory: Budget = .init(std.heap.smp_allocator, std.math.maxInt(usize));
    const a = memory.allocator();
    var index: stream.Index = .{};
    defer index.deinit(a);
    const start = now();
    for (0..count) |i| {
        const cells = endpoints(world, i, shape);
        try index.upsertFlight(a, world, record(i + 1, cells[0], cells[1]));
    }
    const accepted = now();
    const filled = memory.stats();
    var memberships: usize = 0;
    var membership_bytes: usize = 0;
    var reference_capacity: usize = 0;
    var minimum_regions: usize = std.math.maxInt(usize);
    var maximum_regions: usize = 0;
    var jobs = index.jobs.valueIterator();
    while (jobs.next()) |entry| {
        memberships += entry.regions.len;
        membership_bytes += entry.regions.len * @sizeOf(@TypeOf(entry.regions[0]));
        minimum_regions = @min(minimum_regions, entry.regions.len);
        maximum_regions = @max(maximum_regions, entry.regions.len);
    }
    var regions = index.regions.valueIterator();
    const distinct_regions = index.regions.count();
    var directory_capacity: usize = 0;
    while (regions.next()) |region| {
        directory_capacity += region.pages.capacity;
        for (region.pages.items) |page| reference_capacity += page.records.capacity;
    }
    const phase_start = now();
    for (0..phase_operations) |i| {
        const id = i % count + 1;
        var value = index.jobs.get(id).?.record;
        switch (value.work) {
            .quarry => value.status = .hauling,
            .construction => value.work.construction.finish_ms += 1,
            .warehouse_haul, .workbench_haul, .food_haul, .direct_workbench_haul, .log_pile_haul => {}, // No authoritative handling/arrival phase exists.
        }
        try index.upsertFlight(a, world, value);
    }
    const phased = now();
    try std.testing.expectEqual(filled.allocations, memory.stats().allocations);
    try std.testing.expectEqual(filled.used, memory.stats().used);
    const observation = try observeMiddle(a, world, &index);
    const retire_start = now();
    for (1..count + 1) |id| {
        const value = index.jobs.get(id).?.record;
        if (value.work == .construction) try index.resolveConstruction(a, id, .{ .resolved_ms = value.work.construction.finish_ms }) else try index.complete(a, id);
    }
    const retired = now();
    try std.testing.expectEqual(@as(u32, 0), index.jobs.count());
    try std.testing.expectEqual(@as(u32, 0), index.regions.count());
    std.debug.print("cargo_transit_index synthetic=true shape={s} live_jobs={d} quarry_jobs={d} construction_jobs={d} warehouse_haul_jobs={d} total_memberships={d} regions_min_max={d}/{d} distinct_regions={d} index_used_peak_bytes={d}/{d} membership_bytes={d} reference_capacity_bytes={d} directory_capacity_bytes={d} accept_operations={d} accept_cpu_us={d} refresh_operations={d} refresh_cpu_us={d} refresh_allocations=0 retire_operations={d} retire_cpu_us={d}\n", .{
        @tagName(shape), count, count / 3, (count + 2) / 3, (count + 1) / 3, memberships, minimum_regions, maximum_regions, distinct_regions, filled.used, filled.peak, membership_bytes, reference_capacity * @sizeOf(u64), directory_capacity * @sizeOf(stream.Page), count, micros(accepted - start), phase_operations, micros(phased - phase_start), count, micros(retired - retire_start),
    });
    std.debug.print("cargo_transit_observer synthetic=true shape={s} middle_region_jobs={d} middle_envelopes={d} max_envelope_records={d} max_envelope_owned_bytes={d} max_client_record_visits={d} publication_cpu_us={d} client_apply_cpu_us={d} client_owned_bytes={d} render_frames={d} render_record_visits={d} render_cpu_us={d} render_capacity_bytes={d} visible_last_frame={d} render_checksum={d:.3}\n", .{
        @tagName(shape), observation.jobs, observation.envelopes, observation.max_records, observation.max_bytes, observation.max_client_records, micros(observation.publication_ns), micros(observation.client_ns), observation.client_bytes, observation.frames, observation.render_visits, micros(observation.render_ns), observation.render_bytes, observation.visible, observation.checksum,
    });
    index.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), memory.stats().used);
}

const Observation = struct {
    jobs: usize = 0,
    envelopes: usize = 0,
    max_records: usize = 0,
    max_bytes: usize = 0,
    max_client_records: usize = 0,
    publication_ns: i96 = 0,
    client_ns: i96 = 0,
    client_bytes: usize = 0,
    frames: usize = 256,
    render_visits: usize = 0,
    render_ns: i96 = 0,
    render_bytes: usize = 0,
    visible: usize = 0,
    checksum: f64 = 0,
};

fn observeMiddle(index_allocator: std.mem.Allocator, world: *const engine.WorldLayout, index: *stream.Index) !Observation {
    const sample = index.jobs.get(1).?;
    // Choose the physical middle chunk rather than either endpoint or a sorted
    // membership position, which could be wrong when the route crosses X wrap.
    var chunks = (try sample.record.flight(world.size_in_blocks)).chunks();
    var middle: Cell = undefined;
    for (0..sample.regions.len / 2 + 1) |_| middle = chunks.next().?;
    const key = world.encodeChunkCoords(@intCast(@as(@Vector(3, u32), middle)));
    var endpoint_keys: [2]stream.RegionId = undefined;
    for (stream.endpointRegions(world, sample.record, &endpoint_keys)) |endpoint| try std.testing.expect(endpoint != key);
    try index.watch(index_allocator, key);
    defer index.unwatch(index_allocator, key);

    var memory: Budget = .init(std.heap.smp_allocator, std.math.maxInt(usize));
    const a = memory.allocator();
    var cache: client_module.Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try cache.subscribe(a, key, 1);
    var result: Observation = .{};
    var cursor: stream.Cursor = .{};
    while (index.dirty(key, cursor)) {
        const start = now();
        const update = try index.publication(a, key, 1, cursor);
        const published = now();
        defer update.deinit(a);
        try std.testing.expect(update.work.pages <= 1 and update.work.records <= stream.page_size);
        try std.testing.expectEqual(@as(u16, 0), update.work.active_checks);
        try std.testing.expect(try cache.apply(a, update));
        result.client_ns += now() - published;
        result.publication_ns += published - start;
        result.envelopes += 1;
        result.max_records = @max(result.max_records, update.work.records);
        result.max_bytes = @max(result.max_bytes, update.ownedBytes());
        result.max_client_records = @max(result.max_client_records, cache.last_work.records);
        try std.testing.expect(cache.last_work.records <= client_module.Cache.maximum_record_work);
        cursor = update.cursor;
    }
    result.jobs = cache.jobs.count();
    try std.testing.expectEqual(index.regions.get(key).?.record_count, result.jobs);
    try std.testing.expectEqual(@as(u32, 1), cache.regions.count());
    result.client_bytes = memory.stats().used;

    var instances: std.ArrayList(renderer.GPU_Instance) = .empty;
    defer instances.deinit(a);
    try instances.ensureTotalCapacityPrecise(a, result.jobs);
    result.render_bytes = instances.capacity * @sizeOf(renderer.GPU_Instance);
    var camera = Camera.init(world, 1);
    const center = (try sample.record.flight(world.size_in_blocks)).pointAt(0.5);
    camera.updatePosition(.{
        center[0] - @as(f64, @floatFromInt(world.origin_chunk[0])) * 32,
        center[1] - @as(f64, @floatFromInt(world.origin_chunk[1])) * 32 - 8,
        center[2] - @as(f64, @floatFromInt(world.origin_chunk[2])) * 32,
    });
    const frustum = engine.frustum.Frustum.init(camera.clip_from_world_chunked);
    const before = memory.stats();
    const start = now();
    for (0..result.frames) |frame| {
        instances.clearRetainingCapacity();
        var jobs = cache.jobs.valueIterator();
        while (jobs.next()) |entry| {
            result.render_visits += 1;
            const position = presentation.positionAt(entry.record, world.size_in_blocks, .{ .milliseconds = 1_250_000 + frame % 16 }) orelse continue;
            const instance = renderer.cubeInstance(&camera, position, entry.record.material);
            if (renderer.visibleInFrustum(&frustum, instance)) instances.appendAssumeCapacity(instance);
        }
        result.visible = instances.items.len;
        for (instances.items) |instance| result.checksum += instance.center[0];
    }
    result.render_ns = now() - start;
    try std.testing.expectEqual(before.allocations, memory.stats().allocations);
    try std.testing.expectEqual(before.used, memory.stats().used);
    // CPU interpolation, cube packing, frustum culling and warmed batch writes
    // use the actual helpers. No GPU upload/draw or terrain loading is measured.
    return result;
}
