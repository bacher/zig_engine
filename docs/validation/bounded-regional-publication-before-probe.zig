// Append this test to src/voxel_app/quarry_job_client.zig at 43f45e2.
// Synthetic concentration only; run the filter documented in the report.
test "regional quarry scale probe before bounded pages" {
    if (@import("builtin").mode != .ReleaseFast) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    for ([_]usize{ 4096, 100000 }) |count| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        for (1..count + 1) |id| try index.upsert(a, testRecord(@as(u64, @intCast(id)) * 1048576 + 1), &.{ 3, 5 });
        try index.watch(a, 3);
        try index.watch(a, 5);
        var cache: Cache = .{};
        defer cache.deinit(a);
        _ = cache.acceptSession(7);
        var copied_ns: i96 = 0;
        var installed_ns: i96 = 0;
        var bytes: usize = 0;
        for ([_]stream.RegionId{ 3, 5 }) |key| {
            try cache.subscribe(a, key, 1);
            const start = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds;
            const update = try index.publication(a, key, 1, 0, null);
            const copied = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds;
            _ = try cache.apply(a, update);
            const installed = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds;
            copied_ns += copied - start;
            installed_ns += installed - copied;
            bytes += update.ownedBytes();
            update.deinit(a);
        }
        var delta_ns: [64]i96 = undefined;
        var delta_copy_ns: [64]i96 = undefined;
        var delta_bytes: usize = 0;
        for (&delta_ns, &delta_copy_ns, 0..) |*elapsed, *copy_elapsed, round| {
            var value = testRecord(1048577);
            value.arrival_due_ms += round;
            try index.upsert(a, value, &.{ 3, 5 });
            const region = cache.regions.get(3).?;
            const start = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds;
            const update = try index.publication(a, 3, 1, region.epoch, region.revision);
            const copied = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds;
            _ = try cache.apply(a, update);
            elapsed.* = std.Io.Clock.cpu_thread.now(std.testing.io).nanoseconds - copied;
            copy_elapsed.* = copied - start;
            delta_bytes = update.ownedBytes();
            update.deinit(a);
        }
        std.mem.sort(i96, &delta_ns, {}, std.sort.asc(i96));
        std.mem.sort(i96, &delta_copy_ns, {}, std.sort.asc(i96));
        std.debug.print("regional_scale_before synthetic=true jobs={d} memberships=2 record_bytes={d} envelope_bytes={d} join_rows={d} join_envelopes=2 join_owned_bytes={d} join_copy_cpu_us={d} join_install_cpu_us={d} delta_rows=1 delta_owned_bytes={d} delta_copy_p50_p95_p99_us={d}/{d}/{d} delta_install_p50_p95_p99_us={d}/{d}/{d}\n", .{
            count,                              @sizeOf(stream.Record),             @sizeOf(stream.Update),             count * 2,                     bytes,                         @divTrunc(copied_ns, 1000),    @divTrunc(installed_ns, 1000), delta_bytes,
            @divTrunc(delta_copy_ns[31], 1000), @divTrunc(delta_copy_ns[60], 1000), @divTrunc(delta_copy_ns[63], 1000), @divTrunc(delta_ns[31], 1000), @divTrunc(delta_ns[60], 1000), @divTrunc(delta_ns[63], 1000),
        });
    }
}
