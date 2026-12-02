//! Client task replicas, independent of rendering and authoritative deadlines.
const std = @import("std");
pub const stream = @import("quarry_job_stream.zig");
pub const FirstSeen = enum { baseline, accepted_change, phase_change };
pub const Entry = struct {
    record: stream.Record,
    references: usize = 0,
    first_seen: FirstSeen,
    observed_at: ?stream.TimeReference,
};
pub const Departure = struct {
    identity: stream.Identity,
    reason: enum { completed, left_interest, resync },
    record: stream.Record,
};
pub const Region = struct {
    token: u64,
    epoch: u64 = 0,
    revision: ?u64 = null,
    /// Greatest advertised revision survives invalidation separately from the
    /// contiguous installed revision. Cut also fences other regions' terminals.
    fence_revision: u64 = 0,
    cut: u64 = 0,
    resync: bool = false,
    records: std.AutoHashMapUnmanaged(u64, stream.Record) = .empty,
};

pub const Cache = struct {
    world_session: u64 = 0,
    time_reference: ?stream.TimeReference = null,
    regions: std.AutoHashMapUnmanaged(stream.RegionId, Region) = .empty,
    jobs: std.AutoHashMapUnmanaged(stream.Identity, Entry) = .empty,
    /// Tombstones are retired only after all older regional cuts are fenced.
    terminals: std.AutoHashMapUnmanaged(stream.Identity, u64) = .empty,
    minimum_cut: u64 = 0,
    /// A bounded presentation notification queue; losing notifications never
    /// changes the authoritative current set. Consumers may rebuild from jobs.
    departures: [64]Departure = undefined,
    departure_count: usize = 0,
    departures_overflowed: bool = false,

    pub const terminal_limit = 128;

    pub fn deinit(self: *Cache, a: std.mem.Allocator) void {
        var regions = self.regions.valueIterator();
        while (regions.next()) |region| region.records.deinit(a);
        self.regions.deinit(a);
        self.jobs.deinit(a);
        self.terminals.deinit(a);
        self.* = .{};
    }

    pub fn acceptSession(self: *Cache, session: u64) bool {
        if (session == 0) return false;
        if (self.world_session == 0) self.world_session = session;
        return self.world_session == session;
    }

    pub fn acceptTime(self: *Cache, value: stream.TimeReference) void {
        if (self.time_reference) |previous| {
            if ((previous.serial != 0 or value.serial != 0) and value.serial <= previous.serial) return;
            if (@import("world_clock.zig").Time.order(value.time, previous.time) == .lt) return;
        }
        self.time_reference = value;
        // Passing a deadline never completes or removes a task.
    }

    fn notify(self: *Cache, value: Departure) void {
        if (self.departure_count == self.departures.len) {
            self.departures_overflowed = true;
            std.mem.copyForwards(Departure, self.departures[0 .. self.departures.len - 1], self.departures[1..]);
            self.departure_count -= 1;
        }
        self.departures[self.departure_count] = value;
        self.departure_count += 1;
    }

    pub fn clearDepartures(self: *Cache) void {
        self.departure_count = 0;
        self.departures_overflowed = false;
    }

    fn release(self: *Cache, record: stream.Record, reason: @FieldType(Departure, "reason")) void {
        const entry = self.jobs.getPtr(record.identity) orelse return;
        std.debug.assert(entry.references != 0);
        entry.references -= 1;
        if (entry.references != 0) return;
        if (entry.record.status != .completed) self.notify(.{ .identity = record.identity, .reason = reason, .record = entry.record });
        _ = self.jobs.remove(record.identity);
    }

    pub fn leave(self: *Cache, a: std.mem.Allocator, key: stream.RegionId, token: u64) void {
        const region = self.regions.get(key) orelse return;
        if (region.token != token) return;
        var removed = self.regions.fetchRemove(key).?.value;
        var records = removed.records.valueIterator();
        while (records.next()) |record| self.release(record.*, .left_interest);
        removed.records.deinit(a);
    }

    pub fn subscribe(self: *Cache, a: std.mem.Allocator, key: stream.RegionId, token: u64) !void {
        if (self.regions.getPtr(key)) |region| {
            if (token <= region.token) return;
            self.invalidate(key);
            region.token = token;
            region.epoch = 0;
            region.revision = null;
            region.fence_revision = 0;
            region.cut = @max(region.cut, self.minimum_cut);
            region.resync = false;
            return;
        }
        try self.regions.put(a, key, .{ .token = token, .cut = self.minimum_cut });
    }

    pub fn invalidate(self: *Cache, key: stream.RegionId) void {
        const region = self.regions.getPtr(key) orelse return;
        var records = region.records.valueIterator();
        while (records.next()) |record| self.release(record.*, .resync);
        region.records.clearRetainingCapacity();
        region.revision = null;
        region.resync = true;
    }

    fn completion(self: *Cache, record: stream.Record, cut: u64) void {
        if (self.jobs.getPtr(record.identity)) |entry| entry.record = record;
        if (self.terminals.contains(record.identity) or cut <= self.minimum_cut) return;
        self.terminals.putAssumeCapacity(record.identity, cut);
        self.notify(.{ .identity = record.identity, .reason = .completed, .record = record });
    }

    fn fence(self: *Cache, region: *Region, update: stream.Update) void {
        _ = self;
        if (update.epoch > region.epoch) region.fence_revision = 0;
        region.epoch = update.epoch;
        region.fence_revision = @max(region.fence_revision, update.revision);
        region.cut = @max(region.cut, update.cut);
    }

    /// Bound terminal memory even if a quiet region never supplies another
    /// packet. Raise a cut fence before forgetting identities, then resync only
    /// lagging views. New work at/after the fence continues to install normally.
    fn retireTerminals(self: *Cache) void {
        if (self.terminals.count() <= terminal_limit) return;
        var values = self.terminals.valueIterator();
        while (values.next()) |cut| self.minimum_cut = @max(self.minimum_cut, cut.*);
        var regions = self.regions.iterator();
        while (regions.next()) |entry| {
            if (entry.value_ptr.cut >= self.minimum_cut) continue;
            entry.value_ptr.cut = self.minimum_cut;
            self.invalidate(entry.key_ptr.*);
        }
        self.terminals.clearRetainingCapacity();
    }

    fn matches(self: *const Cache, record: stream.Record) bool {
        return record.identity.world_session == self.world_session and record.identity.id != 0 and
            record.quarry.world_session == self.world_session and record.destination.world_session == self.world_session;
    }

    /// Apply a whole regional cut. Preallocate its replacement before touching
    /// shared references, so retries cannot leave a partially installed view.
    pub fn apply(self: *Cache, a: std.mem.Allocator, update: stream.Update) !bool {
        const region = self.regions.getPtr(update.region) orelse return false;
        if (region.token != update.subscription_id) return false;
        if (update.epoch < region.epoch) return false;
        if (update.cut < region.cut or (update.epoch == region.epoch and update.revision < region.fence_revision)) {
            if (region.revision == null) region.resync = true;
            return false;
        }
        if (update.data == .unavailable) {
            self.fence(region, update);
            self.invalidate(update.region);
            return true;
        }
        if (update.data == .check) {
            const matches_cut = region.epoch == update.epoch and region.revision == update.revision;
            self.fence(region, update);
            if (!matches_cut) self.invalidate(update.region);
            return true;
        }
        if (region.epoch == update.epoch and region.revision != null and update.revision <= region.revision.?) {
            self.fence(region, update);
            return false;
        }
        if (update.data == .changes and (region.epoch != update.epoch or region.revision != update.data.changes.base_revision)) {
            self.fence(region, update);
            self.invalidate(update.region);
            return false;
        }
        var replacement: std.AutoHashMapUnmanaged(u64, stream.Record) = .empty;
        errdefer replacement.deinit(a);
        var completions: u32 = 0;
        if (update.data == .baseline) {
            try replacement.ensureTotalCapacity(a, @intCast(update.data.baseline.len));
            for (update.data.baseline) |record| {
                if (!self.matches(record) or record.status == .completed) return error.InvalidJobRecord;
                if (self.terminals.contains(record.identity)) continue;
                replacement.putAssumeCapacity(record.identity.id, record);
            }
        } else {
            if (update.data.changes.values.len > stream.history_limit) return error.InvalidJobRecord;
            replacement = try region.records.clone(a);
            for (update.data.changes.values) |change| switch (change) {
                .accepted, .phase => |record| {
                    if (!self.matches(record) or record.status == .completed) return error.InvalidJobRecord;
                    if (self.terminals.contains(record.identity)) continue;
                    try replacement.put(a, record.identity.id, record);
                },
                .completed => |record| {
                    if (!self.matches(record) or record.status != .completed) return error.InvalidJobRecord;
                    completions += 1;
                    _ = replacement.remove(record.identity.id);
                },
                .left => |identity| {
                    if (identity.world_session != self.world_session) return error.InvalidJobRecord;
                    _ = replacement.remove(identity.id);
                },
            };
        }
        try self.jobs.ensureUnusedCapacity(a, replacement.count());
        try self.terminals.ensureUnusedCapacity(a, completions);
        // No fallible operation follows. Completion wins over a stale phase
        // still referenced by another region until its own publication arrives.
        if (update.data == .changes) for (update.data.changes.values) |change| if (change == .completed) self.completion(change.completed, update.cut);
        var old_records = region.records.valueIterator();
        while (old_records.next()) |record| if (!replacement.contains(record.identity.id)) self.release(record.*, if (update.data == .baseline) .resync else .left_interest);
        var new_records = replacement.valueIterator();
        while (new_records.next()) |record| {
            const found = self.jobs.getOrPutAssumeCapacity(record.identity);
            if (!found.found_existing) found.value_ptr.* = .{
                .record = record.*,
                .first_seen = if (update.data == .baseline) .baseline else for (update.data.changes.values) |change| {
                    if (change == .accepted and std.meta.eql(change.accepted.identity, record.identity)) break .accepted_change;
                } else .phase_change,
                .observed_at = self.time_reference,
            };
            if (!region.records.contains(record.identity.id)) found.value_ptr.references += 1;
            if (@intFromEnum(record.status) >= @intFromEnum(found.value_ptr.record.status)) found.value_ptr.record = record.*;
        }
        region.records.deinit(a);
        region.records = replacement;
        self.fence(region, update);
        region.revision = update.revision;
        region.resync = false;
        self.retireTerminals();
        return true;
    }
};

fn testRecord(id: u64) stream.Record {
    return .{
        .identity = .{ .world_session = 7, .id = id },
        .quarry = .{ .world_session = 7, .kind = .quarry, .id = 2, .lifetime = 2 },
        .quarry_bounds = .{ .min = .{ 10, 10, 20 }, .size = .{ 1, 1, 1 } },
        .source_cell = .{ 10, 10, 20 },
        .source_material = .stone,
        .destination = .{ .world_session = 7, .kind = .warehouse, .id = 1, .lifetime = 1 },
        .destination_geometry = .{ .origin = .{ 45, 10, 49 }, .bounds = .{ .xmin = 0, .xmax = 0, .ymin = 0, .ymax = 0 } },
        .endpoint = .{ 44, 10, 49 },
        .material = .crushed_stone,
        .quantity = 1,
        .cargo = 1,
        .status = .extracting,
        .actual_start_ms = 100,
        .assigned_start_ms = 100,
        .extraction_due_ms = 18100,
        .arrival_due_ms = 40000,
    };
}

fn applyCurrent(cache: *Cache, index: *const stream.Index, key: stream.RegionId) !void {
    const region = cache.regions.get(key).?;
    const update = try index.publication(std.testing.allocator, key, region.token, region.epoch, region.revision);
    defer update.deinit(std.testing.allocator);
    _ = try cache.apply(std.testing.allocator, update);
}

test "regional quarry arbitrary memberships deduplicate, move locally and distinguish last interest from completion" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    try std.testing.expect(cache.acceptSession(7));
    const keys = [_]stream.RegionId{ 3, 5, 7, 9, 11 };
    for (keys) |key| {
        try index.watch(a, key);
        try cache.subscribe(a, key, 1);
        try applyCurrent(&cache, &index, key);
    }
    const record = testRecord(1);
    try index.upsert(a, record, &keys);
    for (keys) |key| try applyCurrent(&cache, &index, key);
    try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
    try std.testing.expectEqual(@as(usize, 5), cache.jobs.get(record.identity).?.references);
    try std.testing.expectEqual(.accepted_change, cache.jobs.get(record.identity).?.first_seen);
    // A future route mapper changes five memberships to two, using the same
    // job DTO and schedule. Leaving these regions does not finish the cargo.
    try index.upsert(a, record, keys[3..]);
    for (keys[0..3]) |key| try applyCurrent(&cache, &index, key);
    try std.testing.expectEqual(@as(usize, 2), cache.jobs.get(record.identity).?.references);
    try std.testing.expectEqual(@as(usize, 0), cache.departure_count);
    cache.leave(a, 9, 1);
    try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
    cache.leave(a, 11, 1);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try std.testing.expectEqual(.left_interest, cache.departures[0].reason);
    try cache.subscribe(a, 9, 2);
    try cache.subscribe(a, 11, 2);
    try applyCurrent(&cache, &index, 9);
    try applyCurrent(&cache, &index, 11);
    try std.testing.expectEqual(.baseline, cache.jobs.get(record.identity).?.first_seen);
    cache.clearDepartures();
    try index.complete(a, 1);
    try applyCurrent(&cache, &index, 9);
    try std.testing.expectEqual(.completed, cache.jobs.get(record.identity).?.record.status);
    try applyCurrent(&cache, &index, 11);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try std.testing.expectEqual(@as(usize, 1), cache.departure_count);
    try std.testing.expectEqual(.completed, cache.departures[0].reason);
    try std.testing.expectEqual(@as(u16, 0), cache.departures[0].record.cargo);
    try std.testing.expectEqual(record.quantity, cache.departures[0].record.quantity);
}

test "regional quarry late observers, lost final packets, stale generations and common time converge" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    try index.watch(a, 3);
    var record = testRecord(1);
    try index.upsert(a, record, &.{3});
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try std.testing.expect(!cache.acceptSession(8));
    try cache.subscribe(a, 3, 4);
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(.baseline, cache.jobs.get(record.identity).?.first_seen);
    cache.acceptTime(.{ .time = .{ .milliseconds = 90000 }, .paused = false });
    try std.testing.expectEqual(.extracting, cache.jobs.get(record.identity).?.record.status);
    // A deadline is informational. Only an authority update changes the phase.
    record.status = .hauling;
    try index.upsert(a, record, &.{3});
    try applyCurrent(&cache, &index, 3);
    const before = cache.regions.get(3).?;
    try index.complete(a, 1);
    const lost = try index.publication(a, 3, 4, before.epoch, before.revision);
    defer lost.deinit(a); // transport drops it; the server has already sent it.
    const revision = index.regions.get(3).?.revision;
    const check: stream.Update = .{ .region = 3, .subscription_id = 4, .epoch = index.epoch, .revision = revision, .cut = index.cut, .data = .check };
    _ = try cache.apply(a, check);
    try std.testing.expect(cache.regions.get(3).?.resync);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try std.testing.expectEqual(.resync, cache.departures[0].reason);
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try std.testing.expect(!cache.regions.get(3).?.resync);
    // Renewing the same region rejects old-token packets and old unsubscriptions.
    try cache.subscribe(a, 3, 5);
    try std.testing.expect(!try cache.apply(a, lost));
    cache.leave(a, 3, 4);
    try std.testing.expect(cache.regions.contains(3));
    try applyCurrent(&cache, &index, 3);
    cache.acceptTime(.{ .time = .{ .milliseconds = 1 }, .paused = false });
    try std.testing.expectEqual(@as(u64, 90000), cache.time_reference.?.time.milliseconds);
    cache.acceptTime(.{ .time = .{ .milliseconds = 90000 }, .paused = false, .serial = 1 });
    cache.acceptTime(.{ .time = .{ .milliseconds = 90000 }, .paused = true, .serial = 2 });
    cache.acceptTime(.{ .time = .{ .milliseconds = 90000 }, .paused = false, .serial = 1 });
    try std.testing.expect(cache.time_reference.?.paused);
}

test "regional quarry dense baseline and bounded overflow recover without reemitting jobs on clock checks" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    for (1..4097) |id| try index.upsert(a, testRecord(@intCast(id)), &.{3});
    try std.testing.expectEqual(@as(usize, 0), index.regions.get(3).?.history.capacity);
    try index.watch(a, 3);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try cache.subscribe(a, 3, 1);
    const started = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    const baseline = try index.publication(a, 3, 1, 0, null);
    const copied = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    defer baseline.deinit(a);
    try std.testing.expectEqual(@as(usize, 4096), baseline.data.baseline.len);
    _ = try cache.apply(a, baseline);
    const installed = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    try std.testing.expect(!try cache.apply(a, baseline));
    std.debug.print("regional-quarry dense_jobs=4096 record_bytes={d} change_bytes={d} envelope_bytes={d} baseline_bytes={d} initial_two_endpoint_bound={d} mixed_package_bound={d} copy_us={d} install_us={d}\n", .{
        @sizeOf(stream.Record),                                                              @sizeOf(stream.Change),                                                                                                                   @sizeOf(stream.Update),            baseline.ownedBytes(),
        8192 * @sizeOf(stream.Record) + stream.regions_per_package * @sizeOf(stream.Update), 8192 * @sizeOf(stream.Record) + 14 * stream.history_limit * @sizeOf(stream.Change) + stream.regions_per_package * @sizeOf(stream.Update), @divTrunc(copied - started, 1000), @divTrunc(installed - copied, 1000),
    });
    const before = cache.regions.get(3).?;
    const check = try index.publication(a, 3, 1, before.epoch, before.revision);
    defer check.deinit(a);
    try std.testing.expect(check.data == .check);
    for (1..65) |id| try index.complete(a, @intCast(id));
    try std.testing.expectEqual(@as(usize, stream.history_limit), index.regions.get(3).?.history.items.len);
    const recovered = try index.publication(a, 3, 1, before.epoch, before.revision);
    defer recovered.deinit(a);
    try std.testing.expect(recovered.data == .baseline);
    _ = try cache.apply(a, recovered);
    try std.testing.expectEqual(@as(u32, 4096 - 64), cache.jobs.count());
    // A reset replaces the observed set; missing rows are forgotten, never
    // reported as successful handovers without a completion event.
    for (cache.departures[0..cache.departure_count]) |departure| try std.testing.expect(departure.reason != .completed);
}

test "regional quarry projection allocation failures invalidate the whole cut and do not retain partial rows" {
    const a = std.testing.allocator;
    var successful = false;
    for (0..30) |fail_at| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        try index.watch(a, 3);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_at });
        index.upsert(failing.allocator(), testRecord(1), &.{ 3, 5, 7 }) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(!index.valid);
            try std.testing.expectEqual(@as(u32, 0), index.jobs.count());
            try std.testing.expectEqual(@as(u32, 0), index.regions.count());
            continue;
        };
        successful = true;
        break;
    }
    try std.testing.expect(successful);
}

test "regional quarry invalidation retains observed revision epoch and cut fences across reordered baselines" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try index.watch(a, 3);
    try cache.subscribe(a, 3, 1);
    var record = testRecord(1);
    try index.upsert(a, record, &.{3});
    const old = try index.publication(a, 3, 1, 0, null);
    defer old.deinit(a);
    _ = try cache.apply(a, old);
    record.status = .hauling;
    try index.upsert(a, record, &.{3});
    const delayed = try index.publication(a, 3, 1, 0, null);
    defer delayed.deinit(a);
    try index.complete(a, 1);
    const check = try index.publication(a, 3, 1, index.epoch, index.regions.get(3).?.revision);
    defer check.deinit(a);
    _ = try cache.apply(a, check);
    try std.testing.expectEqual(check.revision, cache.regions.get(3).?.fence_revision);
    try std.testing.expect(cache.regions.get(3).?.revision == null);
    try std.testing.expect(!try cache.apply(a, old));
    try std.testing.expect(!try cache.apply(a, delayed));
    try std.testing.expect(cache.regions.get(3).?.resync);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try applyCurrent(&cache, &index, 3);
    try std.testing.expect(!cache.regions.get(3).?.resync);
    index.invalidate(a);
    const newer: stream.Update = .{ .region = 3, .subscription_id = 1, .epoch = index.epoch, .revision = 0, .cut = index.cut, .data = .check };
    _ = try cache.apply(a, newer);
    try std.testing.expectEqual(newer.epoch, cache.regions.get(3).?.epoch);
    try std.testing.expect(!try cache.apply(a, delayed));
    try std.testing.expect(cache.regions.get(3).?.resync);
    // A missed delta also advances the baseline fence, without installing it.
    const gap: stream.Update = .{ .region = 3, .subscription_id = 1, .epoch = newer.epoch, .revision = 8, .cut = newer.cut + 1, .data = .{ .changes = .{ .base_revision = 7, .values = &.{} } } };
    try std.testing.expect(!try cache.apply(a, gap));
    try std.testing.expectEqual(@as(u64, 8), cache.regions.get(3).?.fence_revision);
    try std.testing.expectEqual(gap.cut, cache.regions.get(3).?.cut);
    try std.testing.expect(!try cache.apply(a, newer));
    try std.testing.expect(cache.regions.get(3).?.revision == null);
}

test "regional quarry completion is terminal across endpoint reordering and bounded tombstone retirement" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |completion_first| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        var cache: Cache = .{};
        defer cache.deinit(a);
        _ = cache.acceptSession(7);
        for ([_]stream.RegionId{ 3, 5 }) |key| {
            try index.watch(a, key);
            try cache.subscribe(a, key, 1);
        }
        try applyCurrent(&cache, &index, 3);
        const original = testRecord(1);
        try index.upsert(a, original, &.{ 3, 5 });
        try applyCurrent(&cache, &index, 3);
        const delayed = try index.publication(a, 5, 1, 0, null);
        defer delayed.deinit(a);
        if (!completion_first) _ = try cache.apply(a, delayed);
        try index.complete(a, 1);
        try applyCurrent(&cache, &index, 3);
        if (completion_first) _ = try cache.apply(a, delayed);
        if (cache.jobs.get(original.identity)) |entry| try std.testing.expectEqual(.completed, entry.record.status);
        try applyCurrent(&cache, &index, 5);
        try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
        // More than both the old 64-entry ring and the current tombstone cap.
        // A lagging endpoint cut cannot pin an unbounded completion collection.
        for (2..Cache.terminal_limit + 40) |id| {
            try index.upsert(a, testRecord(@intCast(id)), &.{3});
            try applyCurrent(&cache, &index, 3);
            try index.complete(a, @intCast(id));
            try applyCurrent(&cache, &index, 3);
            try std.testing.expect(cache.terminals.count() <= Cache.terminal_limit);
        }
        try std.testing.expect(cache.minimum_cut > delayed.cut);
        try std.testing.expect(!try cache.apply(a, delayed));
        try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
        // Rejoining after tombstone reclamation inherits the cut fence too.
        cache.leave(a, 5, 1);
        try cache.subscribe(a, 5, 2);
        var old_new_token = delayed;
        old_new_token.subscription_id = 2;
        try std.testing.expect(!try cache.apply(a, old_new_token));
        // Fresh regional work still progresses after the other region's burst.
        const fresh = testRecord(999);
        try index.upsert(a, fresh, &.{5});
        try applyCurrent(&cache, &index, 5);
        try std.testing.expectEqual(.extracting, cache.jobs.get(fresh.identity).?.record.status);
        try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
    }
}
