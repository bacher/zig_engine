//! Opt-in synthetic concentration probe, separate from automatic resource work.
//! Uses actual ResponsePackage storage and replica application without a renderer.
const std = @import("std");
const stream = @import("regional_job_stream.zig");
const client_module = @import("regional_job_client.zig");
const service = @import("world_data_service.zig");
const Budget = @import("persistence/budget.zig").Budget;
const io = std.testing.io;

fn record(id: u64) stream.Record {
    return .{
        .identity = .{ .world_session = 7, .id = id },
        .material = .crushed_stone,
        .quantity = 1,
        .cargo = 1,
        .status = .extracting,
        .work = .{ .quarry = .{
            .quarry = .{ .world_session = 7, .kind = .quarry, .id = 2, .lifetime = 2 },
            .quarry_bounds = .{ .min = .{ 10, 10, 20 }, .size = .{ 1, 1, 1 } },
            .source_cell = .{ 10, 10, 20 },
            .source_material = .stone,
            .destination = .{ .world_session = 7, .kind = .warehouse, .id = 1, .lifetime = 1 },
            .destination_geometry = .{ .origin = .{ 45, 10, 49 }, .bounds = .{ .xmin = 0, .xmax = 0, .ymin = 0, .ymax = 0 } },
            .endpoint = .{ 44, 10, 49 },
            .actual_start_ms = 100,
            .assigned_start_ms = 100,
            .extraction_due_ms = 18100,
            .arrival_due_ms = 40000,
        } },
    };
}
fn idFor(i: usize) u64 {
    // Deliberately clustered bits; the page bound never uses a hash distribution.
    return @as(u64, @intCast(i)) * 1048576 + 1;
}
fn now() i96 {
    return std.Io.Clock.cpu_thread.now(io).nanoseconds;
}
fn micros(ns: i96) i96 {
    return @divTrunc(ns, std.time.ns_per_us);
}
fn p(values: []const i96, percentile: usize) i96 {
    return micros(values[(values.len * percentile + 99) / 100 - 1]);
}

test "regional quarry publication scale benchmark" {
    if (@import("builtin").mode != .ReleaseFast) return error.SkipZigTest;
    std.debug.print("regional_scale_after synthetic=true zig={s} arch={s} os={s} record_bytes={d} change_bytes={d} envelope_bytes={d} directory_slot_bytes={d} cursor_bytes={d} client_region_bytes={d} client_page_bytes={d} package_header_bytes={d} maximum_task_package_bytes={d}\n", .{
        @import("builtin").zig_version_string, @tagName(@import("builtin").cpu.arch), @tagName(@import("builtin").os.tag), @sizeOf(stream.Record), @sizeOf(stream.Change), @sizeOf(stream.Update), @sizeOf(stream.Page), @sizeOf(stream.Cursor), @sizeOf(client_module.Region), @sizeOf(client_module.Page), @sizeOf(service.ResponsePackage), @sizeOf(service.ResponsePackage) + stream.maximum_payload_bytes,
    });
    for ([_]usize{ 4096, 100000 }) |count| {
        try run(count, false);
        try run(count, true);
    }
    try memoryShape(1);
    try memoryShape(4096);
    try memoryShape(100000);
    try clientMemoryShape(1);
    try clientMemoryShape(100000);
}

fn run(count: usize, holes: bool) !void {
    const a = std.heap.smp_allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    for (1..count + 1) |i| try index.upsert(a, record(idFor(i)), &.{ 3, 5 });
    if (holes) for (1..count) |i| try index.complete(a, idFor(i));
    var cursors = [_]stream.Cursor{ .{}, .{} };
    const keys = [_]stream.RegionId{ 3, 5 };
    var cache: client_module.Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    for (keys) |key| {
        try index.watch(a, key);
        try cache.subscribe(a, key, 1);
    }
    const expected_pages = (count + stream.page_size - 1) / stream.page_size * 2;
    const samples = try a.alloc(i96, (expected_pages + stream.regions_per_package - 1) / stream.regions_per_package);
    defer a.free(samples);
    const installs = try a.alloc(i96, samples.len);
    defer a.free(installs);
    var packets: usize = 0;
    var rows: usize = 0;
    var bytes: usize = 0;
    var max_bytes: usize = 0;
    var max_pages: usize = 0;
    var max_rows: usize = 0;
    var max_client_records: usize = 0;
    var copy_ns: i96 = 0;
    var install_ns: i96 = 0;
    const wall_start = std.Io.Clock.awake.now(io).nanoseconds;
    const cpu_start = now();
    while (index.dirty(3, cursors[0]) or index.dirty(5, cursors[1])) {
        var package: service.ResponsePackage = .{ .world_session = 7 };
        defer package.deinit(a);
        const start = now();
        try package.regional_jobs.ensureTotalCapacityPrecise(a, stream.regions_per_package);
        var packet_pages: usize = 0;
        var packet_rows: usize = 0;
        var packet_bytes: usize = @sizeOf(service.ResponsePackage) + package.regional_jobs.capacity * @sizeOf(stream.Update);
        for (0..stream.regions_per_package / 2) |_| for (keys, &cursors) |key, *cursor| {
            if (!index.dirty(key, cursor.*)) continue;
            const update = try index.publication(a, key, 1, cursor.*);
            cursor.* = update.cursor;
            packet_pages += update.work.pages;
            packet_rows += update.work.records;
            packet_bytes += update.ownedBytes() - @sizeOf(stream.Update);
            package.regional_jobs.appendAssumeCapacity(update);
        };
        const copied = now();
        for (package.regional_jobs.items) |update| {
            _ = try cache.apply(a, update);
            max_client_records = @max(max_client_records, cache.last_work.records);
        }
        const installed = now();
        samples[packets] = copied - start;
        installs[packets] = installed - copied;
        copy_ns += copied - start;
        install_ns += installed - copied;
        packets += 1;
        rows += packet_rows;
        bytes += packet_bytes;
        max_bytes = @max(max_bytes, packet_bytes);
        max_pages = @max(max_pages, packet_pages);
        max_rows = @max(max_rows, packet_rows);
        if (packet_bytes > @sizeOf(service.ResponsePackage) + stream.maximum_payload_bytes or packet_pages > stream.regions_per_package or
            packet_rows > stream.regions_per_package * stream.page_size or max_client_records > client_module.Cache.maximum_record_work) return error.UnboundedPublication;
    }
    const cpu_ns = now() - cpu_start;
    const wall_ns = std.Io.Clock.awake.now(io).nanoseconds - wall_start;
    try std.testing.expectEqual(@as(u32, @intCast(if (holes) 1 else count)), cache.jobs.count());
    try std.testing.expectEqual(@as(usize, 2), cache.jobs.get(record(idFor(count)).identity).?.references);
    std.mem.sort(i96, samples, {}, std.sort.asc(i96));
    std.mem.sort(i96, installs, {}, std.sort.asc(i96));
    std.debug.print("regional_join synthetic=true jobs={d} holes={} directory_pages_per_region={d} memberships=2 packets={d} rows={d} owned_bytes={d} max_packet_bytes={d} max_packet_page_slots={d} max_packet_rows={d} max_client_record_visits_per_envelope={d} wall_us={d} cpu_us={d} copy_cpu_us={d} install_cpu_us={d} copy_packet_p50_p95_p99_max_us={d}/{d}/{d}/{d} install_packet_p50_p95_p99_max_us={d}/{d}/{d}/{d}\n", .{
        count, holes, index.regions.get(3).?.pages.items.len, packets, rows, bytes, max_bytes, max_pages, max_rows, max_client_records, micros(wall_ns), micros(cpu_ns), micros(copy_ns), micros(install_ns), p(samples, 50), p(samples, 95), p(samples, 99), micros(samples[samples.len - 1]), p(installs, 50), p(installs, 95), p(installs, 99), micros(installs[installs.len - 1]),
    });
    if (holes) return;
    var delta_ns: [64]i96 = undefined;
    var delta_copy_ns: [64]i96 = undefined;
    var delta_bytes: usize = 0;
    var delta_work: usize = 0;
    for (&delta_ns, &delta_copy_ns, 0..) |*elapsed, *copy_elapsed, round| {
        var value = record(idFor(1));
        value.work.quarry.arrival_due_ms += round;
        try index.upsert(a, value, &.{ 3, 5 });
        const start = now();
        const update = try index.publication(a, 3, 1, cursors[0]);
        const copied = now();
        _ = try cache.apply(a, update);
        elapsed.* = now() - copied;
        copy_elapsed.* = copied - start;
        cursors[0] = update.cursor;
        delta_bytes = update.ownedBytes();
        delta_work = @max(delta_work, cache.last_work.records);
        update.deinit(a);
    }
    std.mem.sort(i96, &delta_ns, {}, std.sort.asc(i96));
    std.mem.sort(i96, &delta_copy_ns, {}, std.sort.asc(i96));
    std.debug.print("regional_delta synthetic=true jobs={d} rows=1 owned_bytes={d} max_client_record_visits={d} copy_p50_p95_p99_us={d}/{d}/{d} install_p50_p95_p99_us={d}/{d}/{d}\n", .{ count, delta_bytes, delta_work, p(&delta_copy_ns, 50), p(&delta_copy_ns, 95), p(&delta_copy_ns, 99), p(&delta_ns, 50), p(&delta_ns, 95), p(&delta_ns, 99) });
}

fn memoryShape(count: usize) !void {
    var memory: Budget = .init(std.heap.smp_allocator, std.math.maxInt(usize));
    const a = memory.allocator();
    var index: stream.Index = .{};
    for (1..count + 1) |i| try index.upsert(a, record(idFor(i)), &.{3});
    const filled = memory.stats().used;
    try index.watch(a, 3);
    for (1..count) |i| try index.complete(a, idFor(i));
    const sparse = memory.stats().used;
    const region = index.regions.get(3).?;
    var row_capacity: usize = 0;
    for (region.pages.items) |page| row_capacity += page.records.capacity;
    std.debug.print("regional_memory synthetic=true peak_jobs={d} remaining_jobs=1 filled_index_bytes={d} sparse_observed_index_bytes={d} shared_directory_slots={d} shared_directory_capacity={d} shared_directory_bytes={d} remaining_row_capacity={d} shared_history_capacity={d} aggregate_jobs_hash_capacity={d}\n", .{ count, filled, sparse, region.pages.items.len, region.pages.capacity, region.pages.capacity * @sizeOf(stream.Page), row_capacity, region.history.capacity, index.jobs.capacity() });
    try index.complete(a, idFor(count));
    index.unwatch(a, 3);
    index.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), memory.stats().used);
}

fn fillCache(a: std.mem.Allocator, index: *const stream.Index, cache: *client_module.Cache, initial: [2]stream.Cursor) ![2]stream.Cursor {
    var cursors = initial;
    for ([_]stream.RegionId{ 3, 5 }, &cursors) |key, *cursor| while (index.dirty(key, cursor.*)) {
        const update = try index.publication(std.heap.smp_allocator, key, 1, cursor.*);
        defer update.deinit(std.heap.smp_allocator);
        _ = try cache.apply(a, update);
        cursor.* = update.cursor;
    };
    return cursors;
}

fn clientMemoryShape(count: usize) !void {
    const a = std.heap.smp_allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    for (1..count + 1) |i| try index.upsert(a, record(idFor(i)), &.{ 3, 5 });
    var old_memory: Budget = .init(a, std.math.maxInt(usize));
    var fresh_memory: Budget = .init(a, std.math.maxInt(usize));
    var old: client_module.Cache = .{};
    var fresh: client_module.Cache = .{};
    _ = old.acceptSession(7);
    _ = fresh.acceptSession(7);
    for ([_]stream.RegionId{ 3, 5 }) |key| {
        try index.watch(a, key);
        try old.subscribe(old_memory.allocator(), key, 1);
        try fresh.subscribe(fresh_memory.allocator(), key, 1);
    }
    var cursors = try fillCache(old_memory.allocator(), &index, &old, .{ .{}, .{} });
    const filled = old_memory.stats().used;
    for (1..count) |i| try index.complete(a, idFor(i));
    for (&cursors) |*cursor| cursor.resync();
    _ = try fillCache(old_memory.allocator(), &index, &old, cursors);
    _ = try fillCache(fresh_memory.allocator(), &index, &fresh, .{ .{}, .{} });
    std.debug.print("regional_client_memory synthetic=true peak_jobs={d} memberships=2 remaining_jobs=1 filled_replica_bytes={d} sparse_existing_replica_bytes={d} sparse_fresh_replica_bytes={d} existing_aggregate_hash_capacity={d} fresh_aggregate_hash_capacity={d} existing_page_map_capacity={d} fresh_page_map_capacity={d}\n", .{
        count, filled, old_memory.stats().used, fresh_memory.stats().used, old.jobs.capacity(), fresh.jobs.capacity(), old.regions.get(3).?.pages.capacity(), fresh.regions.get(3).?.pages.capacity(),
    });
    old.deinit(old_memory.allocator());
    fresh.deinit(fresh_memory.allocator());
    try std.testing.expectEqual(@as(usize, 0), old_memory.stats().used);
    try std.testing.expectEqual(@as(usize, 0), fresh_memory.stats().used);
}
