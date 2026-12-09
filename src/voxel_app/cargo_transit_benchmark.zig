//! Opt-in synthetic geometry/index cost probe. Admission and resource execution
//! have their own workloads; these measurements never raise their job caps.
const std = @import("std");
const engine = @import("engine");
const stream = @import("regional_job_stream.zig");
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
        .status = if (id % 2 == 0) .accepted else .extracting,
        .work = if (id % 2 == 0) .{ .construction = .{
            .warehouse = .{ .world_session = 7, .kind = .warehouse, .id = 1, .lifetime = 1 },
            .site = .{ .world_session = 7, .kind = .construction, .id = 3, .lifetime = 3 },
            .target_index = 0,
            .pickup = from,
            .target = to,
            .dispatch_ms = 0,
            .arrival_ms = 1000,
            .finish_ms = 2000,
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
            .arrival_due_ms = 2000,
        } },
    };
}

const Shape = enum { local, regional, world_diagonal };

fn endpoints(world: *const engine.WorldLayout, i: usize, shape: Shape) [2]Cell {
    if (shape == .world_diagonal) return .{ .{ 0, 0, 0 }, .{ world.size_in_blocks[0] / 2, world.size_in_blocks[1] - 1, world.size_in_blocks[2] - 1 } };
    // Scattered across the full world surface, with varied cell/chunk offsets.
    const from: Cell = .{ @intCast((i * 97 + 17) % world.size_in_blocks[0]), @intCast((i * 53 + 9) % (world.size_in_blocks[1] - 1024)), @intCast(32 + (i * 7) % 128) };
    const delta: Cell = if (shape == .local) .{ 96, 48, 8 } else .{ 2048, 768, 256 };
    return .{ from, .{ (from[0] + delta[0]) % world.size_in_blocks[0], from[1] + delta[1], from[2] + delta[2] } };
}

test "cargo transit index scale benchmark" {
    if (@import("builtin").mode != .ReleaseFast) return error.SkipZigTest;
    const world = try engine.WorldLayout.init(@import("consts.zig").WORLD_SETTINGS);
    std.debug.print("cargo_transit_scale synthetic=true zig={s} arch={s} os={s} record_bytes={d} reference_bytes={d} directory_slot_bytes={d} page_size={d} region_envelopes_per_package={d} maximum_task_payload_bytes={d}\n", .{
        @import("builtin").zig_version_string, @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag), @sizeOf(stream.Record), @sizeOf(u64), @sizeOf(stream.Page), stream.page_size, stream.regions_per_package, stream.maximum_payload_bytes,
    });
    try run(&world, .local, 100_000, 100_000);
    try run(&world, .regional, 4096, 4096);
    // Measure the complete extreme route with bounded live memory. The printed
    // 100k figure below is an explicit reference-storage extrapolation, while
    // all 100k phase operations here are actually executed.
    try run(&world, .world_diagonal, 1024, 100_000);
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
        if (value.work == .quarry) value.status = .hauling else value.work.construction.finish_ms += 1;
        try index.upsertFlight(a, world, value);
    }
    const phased = now();
    try std.testing.expectEqual(filled.allocations, memory.stats().allocations);
    try std.testing.expectEqual(filled.used, memory.stats().used);
    // Publications still resolve at most 64 IDs into the existing bounded DTO.
    const sample = index.jobs.get(1).?.regions;
    const sample_key = sample[sample.len / 2].region;
    const update = try index.publication(a, sample_key, 1, .{});
    try std.testing.expect(update.work.pages <= 1 and update.work.records <= stream.page_size);
    try std.testing.expectEqual(@as(u16, 0), update.work.active_checks);
    const published_records = update.work.records;
    const published_bytes = update.ownedBytes();
    update.deinit(a);
    const retire_start = now();
    for (1..count + 1) |id| {
        const value = index.jobs.get(id).?.record;
        if (value.work == .quarry) try index.complete(a, id) else try index.resolveConstruction(a, id, .{ .resolved_ms = value.work.construction.finish_ms });
    }
    const retired = now();
    try std.testing.expectEqual(@as(u32, 0), index.jobs.count());
    try std.testing.expectEqual(@as(u32, 0), index.regions.count());
    std.debug.print("cargo_transit_index synthetic=true shape={s} live_jobs={d} total_memberships={d} regions_min_max={d}/{d} distinct_regions={d} index_used_peak_bytes={d}/{d} membership_bytes={d} reference_capacity_bytes={d} directory_capacity_bytes={d} accept_operations={d} accept_cpu_us={d} phase_operations={d} phase_cpu_us={d} phase_allocations=0 retire_operations={d} retire_cpu_us={d} sample_publication_records={d} sample_publication_bytes={d}\n", .{
        @tagName(shape), count, memberships, minimum_regions, maximum_regions, distinct_regions, filled.used, filled.peak, membership_bytes, reference_capacity * @sizeOf(u64), directory_capacity * @sizeOf(stream.Page), count, micros(accepted - start), phase_operations, micros(phased - phase_start), count, micros(retired - retire_start), published_records, published_bytes,
    });
    if (shape == .world_diagonal) {
        const references_per_job = membership_bytes / count + minimum_regions * @sizeOf(u64);
        std.debug.print("cargo_transit_extreme_extrapolation synthetic=true measured_live_jobs={d} projected_live_jobs=100000 route_regions={d} minimum_membership_and_reference_bytes={d} excludes_hash_capacity_directory_slack_watch_history=true old_full_record_rows_alone_bytes={d}\n", .{
            count, minimum_regions, references_per_job * 100_000, minimum_regions * 100_000 * @sizeOf(stream.Record),
        });
    }
    index.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), memory.stats().used);
}
