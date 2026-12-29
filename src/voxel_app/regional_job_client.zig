//! Client task replicas, independent of rendering and authoritative deadlines.
const std = @import("std");
pub const stream = @import("regional_job_stream.zig");
pub const FirstSeen = enum { baseline, accepted_change, phase_change };
pub const Entry = struct {
    record: stream.Record,
    references: usize = 0,
    first_seen: FirstSeen,
    observed_at: ?stream.TimeReference,

    /// A terminal entry can retain page references while other interests catch up.
    pub fn activeCutOrder(self: *const Entry) ?stream.CutOrder {
        return if (self.record.work == .cut_order and !self.record.terminal()) self.record.work.cut_order else null;
    }
};
pub const Departure = struct {
    identity: stream.Identity,
    reason: enum { completed, cancelled, left_interest, resync },
    record: stream.Record,
};
pub const Page = struct {
    epoch: u64 = 0,
    revision: ?u64 = null,
    fence_revision: u64 = 0,
    records: std.AutoHashMapUnmanaged(stream.Key, stream.Record) = .empty,
};
pub const Region = struct {
    token: u64,
    epoch: u64 = 0,
    revision: ?u64 = null,
    fence_revision: u64 = 0,
    cut: u64 = 0,
    sequence: u64 = 0,
    pending_revision: ?u64 = null,
    sweep_id: u64 = 0,
    sweep_revision: u64 = 0,
    sweep_next: u32 = 0,
    sweep_end: u32 = 0,
    high_water: u32 = 0,
    cleanup_next: u32 = 0,
    cleanup_end: u32 = 0,
    resync: bool = false,
    pages: std.AutoHashMapUnmanaged(u32, Page) = .empty,
};

pub const Cache = struct {
    world_session: u64 = 0,
    time_reference: ?stream.TimeReference = null,
    regions: std.AutoHashMapUnmanaged(stream.RegionId, Region) = .empty,
    jobs: std.AutoHashMapUnmanaged(stream.Identity, Entry) = .empty,
    terminals: std.AutoHashMapUnmanaged(stream.Identity, u64) = .empty,
    minimum_cut: u64 = 0,
    departure_buffer: [64]Departure = undefined,
    departure_start: usize = 0,
    departure_count: usize = 0,
    departures_overflowed: bool = false,
    /// Intentional row work, including clone, provenance and notification copies.
    /// Container probes and occasional aggregate-map growth are separate.
    last_work: struct { pages: usize = 0, records: usize = 0, provenance: usize = 0, notification_copies: usize = 0, terminal_cuts: usize = 0 } = .{},

    pub const terminal_limit = 128;
    pub const maximum_record_work = 5 * stream.page_size + stream.history_limit;
    pub const maximum_provenance_work = stream.page_size * stream.history_limit;
    pub const maximum_notification_work = 2 * stream.page_size + stream.history_limit;

    pub fn deinit(self: *Cache, a: std.mem.Allocator) void {
        var regions = self.regions.valueIterator();
        while (regions.next()) |region| {
            var pages = region.pages.valueIterator();
            while (pages.next()) |page| page.records.deinit(a);
            region.pages.deinit(a);
        }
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
    }

    fn notify(self: *Cache, value: Departure) void {
        const slot = (self.departure_start + self.departure_count) % self.departure_buffer.len;
        self.departure_buffer[slot] = value;
        self.last_work.notification_copies += 1;
        if (self.departure_count == self.departure_buffer.len) {
            self.departures_overflowed = true;
            self.departure_start = (self.departure_start + 1) % self.departure_buffer.len;
        } else self.departure_count += 1;
    }

    /// Borrow the retained departures from oldest to newest. The next cache
    /// mutation may overwrite a borrowed entry when this bounded ring is full.
    pub fn departureAt(self: *const Cache, index: usize) *const Departure {
        std.debug.assert(index < self.departure_count);
        return &self.departure_buffer[(self.departure_start + index) % self.departure_buffer.len];
    }

    pub fn clearDepartures(self: *Cache) void {
        self.departure_start = 0;
        self.departure_count = 0;
        self.departures_overflowed = false;
    }

    fn release(self: *Cache, record: stream.Record, reason: @FieldType(Departure, "reason")) void {
        const entry = self.jobs.getPtr(record.identity) orelse return;
        std.debug.assert(entry.references != 0);
        entry.references -= 1;
        if (entry.references != 0) return;
        if (!entry.record.terminal()) self.notify(.{ .identity = record.identity, .reason = reason, .record = entry.record });
        _ = self.jobs.remove(record.identity);
    }

    /// Explicit interest replacement/leave and destruction release that entire
    /// visible set. Ordinary publication and epoch cleanup are page bounded.
    pub fn leave(self: *Cache, a: std.mem.Allocator, key: stream.RegionId, token: u64) void {
        const region = self.regions.get(key) orelse return;
        if (region.token != token) return;
        var removed = self.regions.fetchRemove(key).?.value;
        var pages = removed.pages.valueIterator();
        while (pages.next()) |page| {
            var records = page.records.valueIterator();
            while (records.next()) |record| self.release(record.*, .left_interest);
            page.records.deinit(a);
        }
        removed.pages.deinit(a);
    }

    pub fn subscribe(self: *Cache, a: std.mem.Allocator, key: stream.RegionId, token: u64) !void {
        if (self.regions.getPtr(key)) |region| {
            if (token <= region.token) return;
            self.invalidate(key);
            region.* = .{ .token = token, .cut = @max(region.cut, self.minimum_cut), .pages = region.pages };
            return;
        }
        try self.regions.put(a, key, .{ .token = token, .cut = self.minimum_cut });
    }

    pub fn invalidate(self: *Cache, key: stream.RegionId) void {
        const region = self.regions.getPtr(key) orelse return;
        var pages = region.pages.valueIterator();
        while (pages.next()) |page| {
            var records = page.records.valueIterator();
            while (records.next()) |record| self.release(record.*, .resync);
            page.records.clearRetainingCapacity();
            page.revision = null;
        }
        requestResync(region);
    }

    fn requestResync(region: *Region) void {
        region.revision = null;
        region.pending_revision = null;
        region.sweep_id = 0;
        region.resync = true;
    }

    fn terminal(self: *Cache, record: stream.Record, cut: u64) void {
        var already_terminal = false;
        var first_visible_terminal = false;
        if (self.jobs.getPtr(record.identity)) |entry| {
            already_terminal = entry.record.terminal();
            first_visible_terminal = !already_terminal;
            entry.record = record;
        }
        if (self.terminals.contains(record.identity)) return;
        if (cut <= self.minimum_cut) {
            // An unseen old terminal may be forgotten, but a currently visible
            // active job still deserves its first truthful outcome. Marking
            // that entry above prevents a second notification while referenced;
            // after release its original cut remains behind the packet floor.
            if (first_visible_terminal) self.notify(.{ .identity = record.identity, .reason = if (record.status == .cancelled) .cancelled else .completed, .record = record });
            return;
        }
        self.terminals.putAssumeCapacity(record.identity, cut);
        if (!already_terminal) self.notify(.{ .identity = record.identity, .reason = if (record.status == .cancelled) .cancelled else .completed, .record = record });
    }

    fn fence(region: *Region, update: stream.Update) void {
        region.fence_revision = @max(region.fence_revision, update.revision);
        region.cut = @max(region.cut, update.cut);
        region.sequence = @max(region.sequence, update.cursor.sequence);
    }

    /// Installed views already have their terminal identity marked. Raising the
    /// packet floor blocks every older active row without discarding unrelated
    /// stable pages or aborting an in-progress dense sweep.
    fn retireTerminals(self: *Cache) void {
        if (self.terminals.count() <= terminal_limit) return;
        var values = self.terminals.valueIterator();
        while (values.next()) |cut| {
            self.last_work.terminal_cuts += 1;
            self.minimum_cut = @max(self.minimum_cut, cut.*);
        }
        self.terminals.clearRetainingCapacity();
    }

    fn matches(self: *const Cache, record: stream.Record) bool {
        return record.matchesSession(self.world_session);
    }

    fn firstSeen(self: *Cache, update: stream.Update, identity: stream.Identity) FirstSeen {
        if (update.data == .baseline) return .baseline;
        for (update.data.changes.values) |change| {
            self.last_work.provenance += 1;
            if (change == .accepted and std.meta.eql(change.accepted.identity, identity)) return .accepted_change;
        }
        return .phase_change;
    }

    fn cleanup(self: *Cache, a: std.mem.Allocator, region: *Region) void {
        if (region.cleanup_next < region.cleanup_end) {
            self.last_work.pages += 1;
            const slot = region.cleanup_next;
            region.cleanup_next += 1;
            if (region.pages.getPtr(slot)) |page| if (page.epoch != region.epoch) {
                var removed = region.pages.fetchRemove(slot).?.value;
                self.last_work.records += removed.records.count();
                var records = removed.records.valueIterator();
                while (records.next()) |record| self.release(record.*, .resync);
                removed.records.deinit(a);
            };
        }
        region.revision = if (region.cleanup_next == region.cleanup_end) region.pending_revision else null;
    }

    fn beginEpoch(region: *Region, epoch: u64) void {
        region.epoch = epoch;
        region.fence_revision = 0;
        region.sequence = 0;
        region.revision = null;
        region.pending_revision = null;
        region.sweep_id = 0;
        region.cleanup_next = 0;
        region.cleanup_end = @max(region.cleanup_end, region.high_water);
        region.high_water = 0;
    }

    /// Preallocate one replacement page before changing shared references. No
    /// delta clones a region; sweeps install independently even under overflow.
    pub fn apply(self: *Cache, a: std.mem.Allocator, update: stream.Update) !bool {
        self.last_work = .{};
        const region = self.regions.getPtr(update.region) orelse return false;
        if (region.token != update.subscription_id or update.epoch < region.epoch) return false;
        const new_epoch = update.epoch > region.epoch;
        if (new_epoch) beginEpoch(region, update.epoch);
        if (!new_epoch and update.cursor.sequence < region.sequence) return false;
        if (update.cut < @max(region.cut, self.minimum_cut)) {
            if (update.cursor.sequence > region.sequence or region.revision == null) requestResync(region);
            return false;
        }
        if (update.data == .unavailable) {
            fence(region, update);
            requestResync(region);
            self.cleanup(a, region);
            return true;
        }
        if (update.data == .check) {
            if (region.sequence != update.cursor.sequence or region.pending_revision != update.revision) requestResync(region);
            fence(region, update);
            self.cleanup(a, region);
            return true;
        }
        if (!new_epoch and update.cursor.sequence <= region.sequence) return false;
        const contiguous = update.cursor.sequence == region.sequence + 1;
        const starts_sweep = update.data == .baseline and update.page == 0 and update.cursor.sweep_id == update.cursor.sequence;
        const in_sweep = update.data == .baseline and (starts_sweep or
            (contiguous and region.sweep_id == update.cursor.sweep_id and region.sweep_next == update.page and region.sweep_end == update.cursor.end_page));
        const old_page = region.pages.getPtr(update.page);
        const same_epoch = old_page != null and old_page.?.epoch == update.epoch;
        const duplicate_page = same_epoch and old_page.?.revision != null and update.page_revision <= old_page.?.revision.?;
        // A contiguous, established epoch stream proves this next directory
        // slot has never contained an installed membership. Existing slots,
        // gaps and a new epoch must retain the normal baseline repair path.
        const new_page = update.data == .changes and old_page == null and !new_epoch and contiguous and
            !region.resync and region.revision != null and update.page == region.high_water and update.data.changes.base_revision == 0;
        var replayed: usize = 0;
        if (update.data == .changes) {
            const changes = update.data.changes;
            if (changes.values.len > stream.history_limit or
                (std.math.add(u64, changes.base_revision, changes.values.len) catch return error.InvalidJobRecord) != update.page_revision) return error.InvalidJobRecord;
            // A sweep reads current pages, then replays from its starting cut.
            // The prefix may already be present in a later page baseline.
            if (same_epoch and old_page.?.revision != null and old_page.?.revision.? >= changes.base_revision) {
                replayed = @intCast(@min(changes.values.len, old_page.?.revision.? - changes.base_revision));
            }
        }
        if (!duplicate_page and ((same_epoch and update.page_revision < old_page.?.fence_revision) or
            (update.data == .changes and !new_page and (!same_epoch or old_page.?.revision != update.data.changes.base_revision + replayed))))
        {
            if (same_epoch) {
                old_page.?.fence_revision = @max(old_page.?.fence_revision, update.page_revision);
                old_page.?.revision = null;
            }
            fence(region, update);
            requestResync(region);
            self.cleanup(a, region);
            return false;
        }
        var replacement: std.AutoHashMapUnmanaged(stream.Key, stream.Record) = .empty;
        errdefer replacement.deinit(a);
        var terminal_count: u32 = 0;
        if (!duplicate_page) {
            self.last_work.pages += 1;
            if (update.data == .baseline) {
                if (update.data.baseline.len > stream.page_size) return error.InvalidJobRecord;
                self.last_work.records += update.data.baseline.len;
                try replacement.ensureTotalCapacity(a, @intCast(update.data.baseline.len));
                for (update.data.baseline) |record| {
                    if (!self.matches(record) or record.terminal() or replacement.contains(record.identity.key())) return error.InvalidJobRecord;
                    if (self.terminals.contains(record.identity)) continue;
                    replacement.putAssumeCapacity(record.identity.key(), record);
                }
            } else {
                if (update.data.changes.values.len > stream.history_limit) return error.InvalidJobRecord;
                self.last_work.records += (if (new_page) @as(usize, 0) else old_page.?.records.count()) + update.data.changes.values.len;
                if (!new_page) replacement = try old_page.?.records.clone(a);
                for (update.data.changes.values[replayed..]) |change| switch (change) {
                    .accepted, .phase => |record| {
                        if (!self.matches(record) or record.terminal()) return error.InvalidJobRecord;
                        if (self.terminals.contains(record.identity)) {
                            _ = replacement.remove(record.identity.key());
                            continue;
                        }
                        try replacement.put(a, record.identity.key(), record);
                    },
                    .completed, .cancelled => |event| {
                        const record = event.record;
                        if (!self.matches(record) or !record.terminal() or ((change == .cancelled) != (record.status == .cancelled)) or record.cargo != 0 or event.cut == 0 or event.cut > update.cut) return error.InvalidJobRecord;
                        terminal_count += 1;
                        _ = replacement.remove(record.identity.key());
                    },
                    .left => |identity| {
                        if (identity.world_session != self.world_session) return error.InvalidJobRecord;
                        _ = replacement.remove(identity.key());
                    },
                    .superseded => {},
                };
                if (replacement.count() > stream.page_size) return error.InvalidJobRecord;
            }
            try region.pages.ensureUnusedCapacity(a, 1);
            try self.jobs.ensureUnusedCapacity(a, replacement.count());
            try self.terminals.ensureUnusedCapacity(a, terminal_count);
            // All fallible work is complete. Only this page changes references.
            const result = region.pages.getOrPutAssumeCapacity(update.page);
            if (!result.found_existing) result.value_ptr.* = .{};
            const page = result.value_ptr;
            if (update.data == .changes) for (update.data.changes.values[replayed..]) |change| switch (change) {
                .completed, .cancelled => |event| self.terminal(event.record, event.cut),
                else => {},
            };
            self.last_work.records += page.records.count() + replacement.count();
            var old_records = page.records.valueIterator();
            while (old_records.next()) |record| if (!replacement.contains(record.identity.key())) self.release(record.*, if (update.data == .baseline) .resync else .left_interest);
            var new_records = replacement.valueIterator();
            while (new_records.next()) |record| {
                const found = self.jobs.getOrPutAssumeCapacity(record.identity);
                if (!found.found_existing) found.value_ptr.* = .{
                    .record = record.*,
                    .first_seen = self.firstSeen(update, record.identity),
                    .observed_at = self.time_reference,
                };
                if (!page.records.contains(record.identity.key())) found.value_ptr.references += 1;
                const previous = found.value_ptr.record;
                if (previous.terminal()) continue;
                if (record.work == .cut_order) {
                    if (record.work.cut_order.revision >= previous.work.cut_order.revision) found.value_ptr.record = record.*;
                } else if (@backingInt(record.status) >= @backingInt(previous.status)) found.value_ptr.record = record.*;
            }
            page.records.deinit(a);
            page.* = .{ .epoch = update.epoch, .revision = update.page_revision, .fence_revision = update.page_revision, .records = replacement };
        }
        if (starts_sweep) {
            region.sweep_id = update.cursor.sweep_id;
            region.sweep_revision = update.cursor.sweep_revision;
            region.sweep_next = 0;
            region.sweep_end = update.cursor.end_page;
            region.pending_revision = null;
            region.resync = false;
        } else if (!contiguous) requestResync(region);
        if (update.data == .baseline) {
            if (in_sweep) {
                region.sweep_next = update.page + 1;
                if (region.sweep_next == region.sweep_end) region.pending_revision = update.cursor.revision;
            } else requestResync(region);
        } else if (!region.resync and region.pending_revision != null) region.pending_revision = update.cursor.revision;
        region.high_water = @max(region.high_water, update.page + 1);
        fence(region, update);
        self.cleanup(a, region);
        self.retireTerminals();
        std.debug.assert(self.last_work.pages <= 2 and self.last_work.records <= maximum_record_work);
        std.debug.assert(self.last_work.provenance <= maximum_provenance_work and self.last_work.notification_copies <= maximum_notification_work);
        std.debug.assert(self.last_work.terminal_cuts <= terminal_limit + stream.history_limit);
        return true;
    }
};

fn testRecord(id: u64) stream.Record {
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

fn testCursor(region: Region) stream.Cursor {
    var cursor: stream.Cursor = .{ .epoch = region.epoch, .sequence = region.sequence, .revision = region.pending_revision, .sweep_id = region.sweep_id, .sweep_revision = region.sweep_revision, .next_page = region.sweep_next, .end_page = region.sweep_end };
    if (region.resync) cursor.resync();
    return cursor;
}

fn applyCurrent(cache: *Cache, index: *const stream.Index, key: stream.RegionId) !void {
    var cursor = testCursor(cache.regions.get(key).?);
    for (0..10000) |_| {
        const region = cache.regions.get(key).?;
        const update = try index.publication(std.testing.allocator, key, region.token, cursor);
        defer update.deinit(std.testing.allocator);
        _ = try cache.apply(std.testing.allocator, update);
        cursor = update.cursor;
        if (!index.dirty(key, cursor) and cache.regions.get(key).?.cleanup_next == cache.regions.get(key).?.cleanup_end) return;
    }
    return error.TestPublicationDidNotConverge;
}

test "cutting order replica keeps the newest count across regional memberships and delivery IDs" {
    const a = std.testing.allocator;
    const world = try @import("engine").WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const west = world.encodeChunkCoords(.{ 3, 0, 1 });
    const east = world.encodeChunkCoords(.{ 0, 0, 1 });
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    for ([_]stream.RegionId{ west, east }) |key| {
        try index.watch(a, key);
        try cache.subscribe(a, key, 1);
        try applyCurrent(&cache, &index, key);
    }
    const delivery = testRecord(1);
    try index.upsert(a, delivery, &.{west});
    const bounds: @FieldType(stream.CutOrder, "bounds") = .{ .min = .{ 127, 4, 32 }, .size = .{ 2, 1, 1 } };
    var order = stream.Record.fromCutOrder(7, .{
        .id = delivery.identity.id,
        .selection = .{ .bounds = bounds, .first = .{ 127, 4 } },
        .targets = &.{},
        .pending = 1,
        .limit = 1,
    });
    try index.upsertCutOrder(a, &world, order);
    const old = try index.publication(a, west, 1, testCursor(cache.regions.get(west).?));
    defer old.deinit(a);
    order.work.cut_order.stopped = true;
    order.work.cut_order.waiting_for_food = 1;
    try index.upsertCutOrder(a, &world, order);
    try applyCurrent(&cache, &index, east);
    _ = try cache.apply(a, old);
    try std.testing.expectEqual(@as(u32, 2), cache.jobs.count());
    try std.testing.expectEqual(delivery, cache.jobs.get(delivery.identity).?.record);
    const latest = cache.jobs.get(order.identity).?;
    try std.testing.expectEqual(@as(usize, 2), latest.references);
    try std.testing.expect(latest.record.work.cut_order.stopped);
    try std.testing.expectEqual(1, latest.record.work.cut_order.waiting_for_food);
    try applyCurrent(&cache, &index, west);
    var hauling = delivery;
    hauling.status = .hauling;
    try index.upsert(a, hauling, &.{west});
    // This delta clones an active cut-order row at the same revision as the
    // upcoming terminal record, even though its only change is to the delivery.
    const unrelated = try index.publication(a, west, 1, testCursor(cache.regions.get(west).?));
    defer unrelated.deinit(a);
    try index.cancelCutOrder(a, order.identity);
    try applyCurrent(&cache, &index, east);
    const terminal = cache.jobs.get(order.identity).?;
    try std.testing.expectEqual(.cancelled, terminal.record.status);
    try std.testing.expectEqual(@as(usize, 1), terminal.references);
    try std.testing.expectEqual(null, terminal.activeCutOrder());
    try std.testing.expect(try cache.apply(a, unrelated));
    try std.testing.expectEqual(.cancelled, cache.jobs.get(order.identity).?.record.status);
    try std.testing.expectEqual(hauling, cache.jobs.get(delivery.identity).?.record);
    try applyCurrent(&cache, &index, west);
    try std.testing.expect(!cache.jobs.contains(order.identity));
    try std.testing.expect(cache.jobs.contains(delivery.identity));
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
    try std.testing.expectEqual(.left_interest, cache.departureAt(0).reason);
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
    try std.testing.expectEqual(.completed, cache.departureAt(0).reason);
    try std.testing.expectEqual(@as(u16, 0), cache.departureAt(0).record.cargo);
    try std.testing.expectEqual(record.quantity, cache.departureAt(0).record.quantity);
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
    const lost = try index.publication(a, 3, 4, testCursor(before));
    defer lost.deinit(a); // transport drops it; the server has already sent it.
    const revision = index.regions.get(3).?.revision;
    const check: stream.Update = .{ .region = 3, .subscription_id = 4, .epoch = index.epoch, .revision = revision, .cut = index.cut, .cursor = lost.cursor, .data = .check };
    _ = try cache.apply(a, check);
    try std.testing.expect(cache.regions.get(3).?.resync);
    try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(.resync, cache.departureAt(0).reason);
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

test "regional quarry dense pages and bounded overflow recover without reemitting jobs on clock checks" {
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
    var cursor: stream.Cursor = .{};
    var pages: usize = 0;
    while (index.dirty(3, cursor)) {
        const update = try index.publication(a, 3, 1, cursor);
        defer update.deinit(a);
        try std.testing.expectEqual(@as(usize, stream.page_size), update.data.baseline.len);
        try std.testing.expectEqual(@as(u16, 1), update.work.pages);
        _ = try cache.apply(a, update);
        try std.testing.expect(cache.last_work.records <= Cache.maximum_record_work);
        cursor = update.cursor;
        pages += 1;
    }
    try std.testing.expectEqual(@as(usize, 64), pages);
    try std.testing.expectEqual(@as(u32, 4096), cache.jobs.count());
    const check = try index.publication(a, 3, 1, cursor);
    defer check.deinit(a);
    try std.testing.expect(check.data == .check);
    for (1..65) |id| try index.complete(a, @intCast(id));
    try std.testing.expectEqual(@as(usize, stream.history_limit), index.regions.get(3).?.history.items.len);
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(@as(u32, 4096 - 64), cache.jobs.count());
    for (0..cache.departure_count) |i| try std.testing.expect(cache.departureAt(i).reason != .completed);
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
    const old = try index.publication(a, 3, 1, .{});
    defer old.deinit(a);
    _ = try cache.apply(a, old);
    record.status = .hauling;
    try index.upsert(a, record, &.{3});
    const delayed = try index.publication(a, 3, 1, .{});
    defer delayed.deinit(a);
    try index.complete(a, 1);
    const check = index.check(3, 1, .{ .epoch = index.epoch, .sequence = delayed.cursor.sequence + 1, .revision = index.regions.get(3).?.revision });
    defer check.deinit(a);
    _ = try cache.apply(a, check);
    try std.testing.expectEqual(check.revision, cache.regions.get(3).?.fence_revision);
    try std.testing.expect(cache.regions.get(3).?.revision == null);
    try std.testing.expect(!try cache.apply(a, old));
    try std.testing.expect(!try cache.apply(a, delayed));
    try std.testing.expect(cache.regions.get(3).?.resync);
    try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try std.testing.expect(!cache.regions.get(3).?.resync);
    index.invalidate(a);
    const newer: stream.Update = .{ .region = 3, .subscription_id = 1, .epoch = index.epoch, .revision = 0, .cut = index.cut, .data = .check };
    _ = try cache.apply(a, newer);
    try std.testing.expectEqual(newer.epoch, cache.regions.get(3).?.epoch);
    try std.testing.expect(!try cache.apply(a, delayed));
    try std.testing.expect(cache.regions.get(3).?.resync);
    // A missed delta also advances the baseline fence, without installing it.
    const gap: stream.Update = .{ .region = 3, .subscription_id = 1, .epoch = newer.epoch, .revision = 8, .cut = newer.cut + 1, .cursor = .{ .epoch = newer.epoch, .sequence = 1, .revision = 8 }, .page_revision = 7, .data = .{ .changes = .{ .base_revision = 7, .values = &.{} } } };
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
        const delayed = try index.publication(a, 5, 1, .{});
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

test "regional quarry dense sweep keeps stable pages through hot overflow and terminal floor advancement" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    try index.watch(a, 3);
    try index.watch(a, 5);
    for (1..1025) |id| try index.upsert(a, testRecord(@intCast(id)), &.{3});
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try cache.subscribe(a, 3, 1);
    try cache.subscribe(a, 5, 1);
    try applyCurrent(&cache, &index, 5);
    var dense: stream.Cursor = .{};
    var hot = testCursor(cache.regions.get(5).?);
    for (0..16) |round| {
        // Every hot batch produces 32 explicit transitions in a separate region.
        // All envelopes of one publication share the executor's current cut.
        for (0..16) |offset| {
            const id: u64 = @intCast(10000 + round * 16 + offset);
            try index.upsert(a, testRecord(id), &.{5});
            try index.complete(a, id);
        }
        const page = try index.publication(a, 3, 1, dense);
        defer page.deinit(a);
        const changes = try index.publication(a, 5, 1, hot);
        defer changes.deinit(a);
        // Apply completions first to exercise a floor advance before another
        // page of the same owned packet, as well as between successive packets.
        _ = try cache.apply(a, changes);
        hot = changes.cursor;
        _ = try cache.apply(a, page);
        dense = page.cursor;
        try std.testing.expectEqual(@as(u32, @intCast((round + 1) * stream.page_size)), cache.jobs.count());
        try std.testing.expect(!cache.regions.get(3).?.resync);
        try std.testing.expect(cache.last_work.records <= Cache.maximum_record_work);
        try std.testing.expect(page.work.pages == 1 and page.work.records <= stream.page_size);
    }
    try std.testing.expect(cache.minimum_cut > 0);
    try std.testing.expect(!index.dirty(3, dense));
    try std.testing.expectEqual(@as(u32, 1024), cache.jobs.count());
    try std.testing.expectEqual(.baseline, cache.jobs.get(testRecord(1).identity).?.first_seen);
    // A continuously overflowing hot page cannot restart the dense sweep.
    var cursor = dense;
    for (0..16) |round| {
        for (0..stream.history_limit + 1) |_| {
            var value = testRecord(1);
            value.work.quarry.arrival_due_ms += round;
            try index.upsert(a, value, &.{3});
        }
        const update = try index.publication(a, 3, 1, cursor);
        defer update.deinit(a);
        _ = try cache.apply(a, update);
        cursor = update.cursor;
        try std.testing.expectEqual(@as(u32, @intCast(round)), update.page);
        try std.testing.expect(cache.jobs.contains(testRecord(1024).identity));
    }
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(index.regions.get(3).?.revision, cache.regions.get(3).?.revision.?);
    try std.testing.expectEqual(@as(u32, 1024), cache.jobs.count());
}

test "regional quarry sparse high water directory holes and shorter epoch cleanup stay page bounded" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    for (1..4097) |id| try index.upsert(a, testRecord(@intCast(id)), &.{3});
    for (1..4096) |id| try index.complete(a, @intCast(id));
    try std.testing.expectEqual(@as(usize, 64), index.regions.get(3).?.pages.items.len);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try index.watch(failing.allocator(), 3); // No world/page walk or allocation.
    try std.testing.expect(!failing.has_induced_failure);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try cache.subscribe(a, 3, 1);
    var cursor: stream.Cursor = .{};
    for (0..64) |slot| {
        const update = try index.publication(a, 3, 1, cursor);
        defer update.deinit(a);
        try std.testing.expectEqual(@as(u32, @intCast(slot)), update.page);
        try std.testing.expectEqual(@as(u16, 1), update.work.pages);
        try std.testing.expectEqual(@as(usize, if (slot == 63) 1 else 0), update.data.baseline.len);
        _ = try cache.apply(a, update);
        try std.testing.expect(cache.last_work.pages <= 2 and cache.last_work.records <= Cache.maximum_record_work);
        cursor = update.cursor;
    }
    try std.testing.expect(!index.dirty(3, cursor));
    try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
    try index.upsert(a, testRecord(5000), &.{3});
    try std.testing.expectEqual(@as(usize, 64), index.regions.get(3).?.pages.items.len);
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(@as(u32, 2), cache.jobs.count());
    try index.complete(a, 5000);
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
    const delayed = try index.publication(a, 3, 1, .{});
    defer delayed.deinit(a);
    const epoch = index.epoch + 1;
    const cut = index.cut + 1;
    index.deinit(a);
    index = .{ .epoch = epoch, .cut = cut };
    try index.watch(a, 3);
    try index.upsert(a, testRecord(9000), &.{3});
    const replacement = try index.publication(a, 3, 1, cursor);
    defer replacement.deinit(a);
    _ = try cache.apply(a, replacement);
    try std.testing.expectEqual(null, cache.regions.get(3).?.revision);
    try std.testing.expect(!try cache.apply(a, delayed));
    for (1..64) |_| {
        _ = try cache.apply(a, index.check(3, 1, replacement.cursor));
        try std.testing.expect(cache.last_work.pages <= 2 and cache.last_work.records <= Cache.maximum_record_work);
    }
    try std.testing.expectEqual(index.regions.get(3).?.revision, cache.regions.get(3).?.revision.?);
    try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
    try std.testing.expect(cache.jobs.contains(testRecord(9000).identity));
    try index.complete(a, 9000);
    index.unwatch(a, 3);
    try std.testing.expectEqual(@as(u32, 0), index.regions.count());
}

test "regional quarry page delta OOM retries preserve other pages and first seen provenance" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |new_page| {
        var reached_success = false;
        for (0..20) |fail_at| {
            var index: stream.Index = .{};
            defer index.deinit(a);
            try index.watch(a, 3);
            for (1..129) |id| try index.upsert(a, testRecord(@intCast(id)), &.{3});
            var cache: Cache = .{};
            defer cache.deinit(a);
            _ = cache.acceptSession(7);
            cache.acceptTime(.{ .time = .{ .milliseconds = 200 }, .paused = false });
            try cache.subscribe(a, 3, 1);
            try applyCurrent(&cache, &index, 3);
            var value = testRecord(if (new_page) 129 else 1);
            value.status = if (new_page) .extracting else .hauling;
            try index.upsert(a, value, &.{3});
            const update = try index.publication(a, 3, 1, testCursor(cache.regions.get(3).?));
            defer update.deinit(a);
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_at });
            _ = cache.apply(failing.allocator(), update) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                if (new_page) try std.testing.expect(!cache.jobs.contains(value.identity)) else try std.testing.expectEqual(.extracting, cache.jobs.get(value.identity).?.record.status);
                try std.testing.expectEqual(@as(u32, 128), cache.jobs.count());
                _ = try cache.apply(a, update);
                try std.testing.expectEqual(value.status, cache.jobs.get(value.identity).?.record.status);
                continue;
            };
            reached_success = true;
            try std.testing.expectEqual(if (new_page) FirstSeen.accepted_change else .baseline, cache.jobs.get(value.identity).?.first_seen);
            try std.testing.expectEqual(@as(u64, 200), cache.jobs.get(value.identity).?.observed_at.?.time.milliseconds);
            try std.testing.expectEqual(.extracting, cache.jobs.get(testRecord(128).identity).?.record.status);
            break;
        }
        try std.testing.expect(reached_success);
    }
}

test "regional quarry sweep replays a partially newer page without losing accepted or completion suffixes" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    try index.watch(a, 3);
    for (1..193) |id| try index.upsert(a, testRecord(@intCast(id)), &.{3});
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try cache.subscribe(a, 3, 1);
    var cursor: stream.Cursor = .{};
    const first = try index.publication(a, 3, 1, cursor);
    defer first.deinit(a);
    _ = try cache.apply(a, first);
    cursor = first.cursor;
    // This change is included in page 1's baseline as well as the later log.
    var changed = testRecord(65);
    changed.status = .hauling;
    try index.upsert(a, changed, &.{3});
    const second = try index.publication(a, 3, 1, cursor);
    defer second.deinit(a);
    _ = try cache.apply(a, second);
    cursor = second.cursor;
    try index.complete(a, 65);
    try index.upsert(a, testRecord(193), &.{3}); // Reuses the newly vacant slot.
    const third = try index.publication(a, 3, 1, cursor);
    defer third.deinit(a);
    _ = try cache.apply(a, third);
    cursor = third.cursor;
    try std.testing.expectEqual(@as(u32, 192), cache.jobs.count());
    const replay = try index.publication(a, 3, 1, cursor);
    defer replay.deinit(a);
    try std.testing.expect(replay.data == .changes);
    try std.testing.expectEqual(@as(usize, 3), replay.data.changes.values.len);
    _ = try cache.apply(a, replay);
    try std.testing.expect(!cache.regions.get(3).?.resync);
    try std.testing.expect(!cache.jobs.contains(testRecord(65).identity));
    try std.testing.expectEqual(.accepted_change, cache.jobs.get(testRecord(193).identity).?.first_seen);
    try std.testing.expectEqual(.completed, cache.departureAt(0).reason);
    try std.testing.expectEqual(@as(u32, 192), cache.jobs.count());
    try std.testing.expect(!index.dirty(3, replay.cursor));
}

test "regional quarry terminal fences reject delayed baselines and phases on another page after retirement" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    for ([_]stream.RegionId{ 3, 5 }) |key| {
        try index.watch(a, key);
        try cache.subscribe(a, key, 1);
    }
    for (1000..1000 + 3 * stream.page_size) |id| try index.upsert(a, testRecord(@intCast(id)), &.{5});
    try index.upsert(a, testRecord(1), &.{ 3, 5 });
    try applyCurrent(&cache, &index, 3);
    var cursor: stream.Cursor = .{};
    for (0..3) |_| {
        const update = try index.publication(a, 5, 1, cursor);
        defer update.deinit(a);
        cursor = update.cursor;
    }
    const baseline = try index.publication(a, 5, 1, cursor);
    defer baseline.deinit(a);
    try std.testing.expectEqual(@as(u32, 3), baseline.page);
    var value = testRecord(1);
    value.status = .hauling;
    try index.upsert(a, value, &.{ 3, 5 });
    const phase = try index.publication(a, 5, 1, baseline.cursor);
    defer phase.deinit(a);
    try index.complete(a, 1);
    try applyCurrent(&cache, &index, 3);
    _ = try cache.apply(a, baseline);
    try std.testing.expect(!cache.jobs.contains(value.identity));
    for (2..Cache.terminal_limit + 40) |id| {
        try index.upsert(a, testRecord(@intCast(id)), &.{3});
        try applyCurrent(&cache, &index, 3);
        try index.complete(a, @intCast(id));
        try applyCurrent(&cache, &index, 3);
    }
    try std.testing.expect(cache.minimum_cut > phase.cut);
    try std.testing.expect(!try cache.apply(a, phase));
    cache.leave(a, 5, 1);
    try cache.subscribe(a, 5, 2);
    var stale = baseline;
    stale.subscription_id = 2;
    try std.testing.expect(!try cache.apply(a, stale));
    stale = phase;
    stale.subscription_id = 2;
    try std.testing.expect(!try cache.apply(a, stale));
    try applyCurrent(&cache, &index, 5);
    try std.testing.expectEqual(@as(u32, 3 * stream.page_size), cache.jobs.count());
    try std.testing.expect(!cache.jobs.contains(value.identity));
}

test "regional quarry lost middle page and appended directory recover through overflow then quiet final loss" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    try index.watch(a, 3);
    for (1..131) |id| try index.upsert(a, testRecord(@intCast(id)), &.{3});
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try cache.subscribe(a, 3, 1);
    const first = try index.publication(a, 3, 1, .{});
    defer first.deinit(a);
    _ = try cache.apply(a, first);
    const dropped = try index.publication(a, 3, 1, first.cursor);
    defer dropped.deinit(a);
    var cursor = dropped.cursor;
    for (131..261) |id| try index.upsert(a, testRecord(@intCast(id)), &.{3});
    for (1..33) |id| try index.complete(a, @intCast(id));
    var detected_gap = false;
    var packets: usize = 0;
    while (index.dirty(3, cursor)) {
        const update = try index.publication(a, 3, 1, cursor);
        defer update.deinit(a);
        _ = try cache.apply(a, update);
        detected_gap = detected_gap or cache.regions.get(3).?.resync;
        cursor = update.cursor;
        packets += 1;
        try std.testing.expect(update.work.pages <= 1 and update.work.records <= stream.page_size);
        try std.testing.expect(cache.last_work.records <= Cache.maximum_record_work);
        try std.testing.expect(packets < 20);
    }
    try std.testing.expect(detected_gap);
    try std.testing.expect(!cache.regions.get(3).?.resync);
    try std.testing.expectEqual(@as(u32, 228), cache.jobs.count());
    try std.testing.expect(!try cache.apply(a, dropped));
    for (1..261) |id| try std.testing.expectEqual(id > 32, cache.jobs.contains(testRecord(@intCast(id)).identity));
    for (0..cache.departure_count) |i| try std.testing.expect(cache.departureAt(i).reason != .completed);
    var changed = testRecord(260);
    changed.status = .hauling;
    try index.upsert(a, changed, &.{3});
    const final_lost = try index.publication(a, 3, 1, cursor);
    defer final_lost.deinit(a);
    cursor = final_lost.cursor;
    _ = try cache.apply(a, index.check(3, 1, cursor));
    try std.testing.expect(cache.regions.get(3).?.resync);
    // A check requests bounded repair and preserves stable installed pages.
    try std.testing.expectEqual(@as(u32, 228), cache.jobs.count());
    cursor.resync();
    while (index.dirty(3, cursor)) {
        const update = try index.publication(a, 3, 1, cursor);
        defer update.deinit(a);
        _ = try cache.apply(a, update);
        cursor = update.cursor;
    }
    try std.testing.expectEqual(.hauling, cache.jobs.get(changed.identity).?.record.status);
    try std.testing.expectEqual(@as(u32, 228), cache.jobs.count());
    try std.testing.expect(!cache.regions.get(3).?.resync);
}

fn countTargetCompletion(cache: *Cache, identity: stream.Identity) !usize {
    var count: usize = 0;
    for (0..cache.departure_count) |i| {
        const departure = cache.departureAt(i);
        if (std.meta.eql(departure.identity, identity)) {
            try std.testing.expectEqual(.completed, departure.reason);
            try std.testing.expectEqual(@as(u16, 0), departure.record.cargo);
            count += 1;
        }
    }
    cache.clearDepartures();
    return count;
}

test "regional quarry fresh history envelopes never revive retired terminals or invent departures across split pages" {
    const a = std.testing.allocator;
    const Seen = enum { absent_slow, known_phase, first_late_completion };
    for ([_]Seen{ .absent_slow, .known_phase, .first_late_completion }) |seen| for ([_]bool{ false, true }) |drop_middle| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        var cache: Cache = .{};
        defer cache.deinit(a);
        _ = cache.acceptSession(7);
        for ([_]stream.RegionId{ 3, 5, 7 }) |key| {
            try index.watch(a, key);
            try cache.subscribe(a, key, 1);
        }
        // Two caught-up endpoints; the slow one already has two actual pages.
        for (1000..1065) |id| try index.upsert(a, testRecord(@intCast(id)), &.{5});
        for ([_]stream.RegionId{ 3, 5, 7 }) |key| try applyCurrent(&cache, &index, key);
        var slow = testCursor(cache.regions.get(5).?);
        const target = testRecord(1);
        try index.upsert(a, target, &.{ 3, 5 });
        try applyCurrent(&cache, &index, 3);
        if (seen != .absent_slow) {
            try applyCurrent(&cache, &index, 5);
            slow = testCursor(cache.regions.get(5).?);
            var phase = target;
            phase.status = .hauling;
            try index.upsert(a, phase, &.{ 3, 5 });
            try applyCurrent(&cache, &index, 3);
        }
        // Keep a genuinely old active acceptance in the same history batch.
        // A cut-floor-only rejection must not discard this valid long job.
        const long_running = testRecord(2);
        try index.upsert(a, long_running, &.{5});
        var other = testRecord(1000);
        other.status = .hauling;
        try index.upsert(a, other, &.{5}); // Splits target history by another page.
        try index.complete(a, 1);
        const completion_cut = index.cut;
        var notifications: usize = 0;
        if (seen != .first_late_completion) {
            try applyCurrent(&cache, &index, 3);
            notifications += try countTargetCompletion(&cache, target.identity);
        }
        for (3000..3000 + Cache.terminal_limit + 10) |id| {
            try index.upsert(a, testRecord(@intCast(id)), &.{7});
            try applyCurrent(&cache, &index, 7);
            try index.complete(a, @intCast(id));
            try applyCurrent(&cache, &index, 7);
            notifications += try countTargetCompletion(&cache, target.identity);
        }
        try std.testing.expect(cache.minimum_cut > completion_cut);
        try std.testing.expect(!cache.terminals.contains(target.identity));
        const first = try index.publication(a, 5, 1, slow);
        defer first.deinit(a);
        try std.testing.expect(first.cut >= cache.minimum_cut);
        try std.testing.expect(first.data == .changes);
        try std.testing.expect(first.data.changes.values[0] == .superseded);
        try std.testing.expectEqual(@as(u16, 2), first.work.active_checks);
        _ = try cache.apply(a, first);
        if (seen == .absent_slow) try std.testing.expect(!cache.jobs.contains(target.identity));
        if (seen == .known_phase) try std.testing.expectEqual(.completed, cache.jobs.get(target.identity).?.record.status);
        if (seen == .first_late_completion) try std.testing.expectEqual(.hauling, cache.jobs.get(target.identity).?.record.status);
        try std.testing.expectEqual(.accepted_change, cache.jobs.get(long_running.identity).?.first_seen);
        try std.testing.expectEqual(long_running, cache.jobs.get(long_running.identity).?.record);
        notifications += try countTargetCompletion(&cache, target.identity);
        const middle = try index.publication(a, 5, 1, first.cursor);
        defer middle.deinit(a);
        try std.testing.expect(middle.page != first.page);
        if (!drop_middle) _ = try cache.apply(a, middle);
        // Holding/dropping this follow-up cannot expose the retired active DTO.
        if (seen == .absent_slow) try std.testing.expect(!cache.jobs.contains(target.identity));
        if (seen == .known_phase) try std.testing.expectEqual(.completed, cache.jobs.get(target.identity).?.record.status);
        notifications += try countTargetCompletion(&cache, target.identity);
        const last = try index.publication(a, 5, 1, middle.cursor);
        defer last.deinit(a);
        try std.testing.expect(last.data.changes.values[0] == .completed);
        try std.testing.expectEqual(completion_cut, last.data.changes.values[0].completed.cut);
        _ = try cache.apply(a, last);
        if (seen != .first_late_completion) try std.testing.expect(!cache.jobs.contains(target.identity)) else try std.testing.expectEqual(.completed, cache.jobs.get(target.identity).?.record.status);
        notifications += try countTargetCompletion(&cache, target.identity);
        try applyCurrent(&cache, &index, 3);
        try std.testing.expect(!cache.jobs.contains(target.identity));
        notifications += try countTargetCompletion(&cache, target.identity);
        try applyCurrent(&cache, &index, 5);
        try std.testing.expect(!cache.jobs.contains(target.identity));
        notifications += try countTargetCompletion(&cache, target.identity);
        try std.testing.expectEqual(@as(usize, 1), notifications);
        try std.testing.expectEqual(@as(u32, 66), cache.jobs.count());
    };
}

test "regional quarry new base zero page preserves accepted provenance while true gaps epochs and reused slots are fenced" {
    const a = std.testing.allocator;
    const Mode = enum { contiguous, sequence_gap, nonzero_missing_base, new_epoch };
    for ([_]Mode{ .contiguous, .sequence_gap, .nonzero_missing_base, .new_epoch }) |mode| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        try index.watch(a, 3);
        for (1..65) |id| try index.upsert(a, testRecord(@intCast(id)), &.{3});
        var cache: Cache = .{};
        defer cache.deinit(a);
        _ = cache.acceptSession(7);
        try cache.subscribe(a, 3, 1);
        try applyCurrent(&cache, &index, 3);
        try index.upsert(a, testRecord(65), &.{3});
        var update = try index.publication(a, 3, 1, testCursor(cache.regions.get(3).?));
        defer update.deinit(a);
        try std.testing.expectEqual(@as(u32, 1), update.page);
        try std.testing.expectEqual(@as(u64, 0), update.data.changes.base_revision);
        switch (mode) {
            .contiguous => {},
            .sequence_gap => update.cursor.sequence += 1,
            .nonzero_missing_base => {
                update.data.changes.base_revision = 1;
                update.page_revision += 1;
            },
            .new_epoch => {
                index.epoch += 1;
                index.cut += 1;
                update.epoch = index.epoch;
                update.cursor.epoch = index.epoch;
                update.cut = index.cut;
            },
        }
        if (mode != .contiguous) {
            try std.testing.expect(!try cache.apply(a, update));
            try std.testing.expect(cache.regions.get(3).?.resync);
            try std.testing.expect(!cache.jobs.contains(testRecord(65).identity));
            try applyCurrent(&cache, &index, 3);
            try std.testing.expectEqual(.baseline, cache.jobs.get(testRecord(65).identity).?.first_seen);
        } else {
            try std.testing.expect(try cache.apply(a, update));
            try std.testing.expect(!cache.regions.get(3).?.resync);
            try std.testing.expectEqual(.accepted_change, cache.jobs.get(testRecord(65).identity).?.first_seen);
            try std.testing.expectEqual(.baseline, cache.jobs.get(testRecord(1).identity).?.first_seen);
            try index.complete(a, 65);
            try applyCurrent(&cache, &index, 3);
            try index.upsert(a, testRecord(66), &.{3});
            const reused = try index.publication(a, 3, 1, testCursor(cache.regions.get(3).?));
            defer reused.deinit(a);
            try std.testing.expectEqual(@as(u64, 2), reused.data.changes.base_revision);
            _ = try cache.apply(a, reused);
            try std.testing.expect(!cache.regions.get(3).?.resync);
            try std.testing.expectEqual(.accepted_change, cache.jobs.get(testRecord(66).identity).?.first_seen);
            try std.testing.expectEqual(@as(usize, 2), index.regions.get(3).?.pages.items.len);
        }
    }
}

fn constructionTestRecord(id: u64) stream.Record {
    return .fromConstruction(.{
        .id = id,
        .intent = .{
            .source = .{ .world_session = 7, .kind = .warehouse, .id = 3, .lifetime = 31 },
            .destination = .{ .world_session = 7, .kind = .construction, .id = 4, .lifetime = 42 },
            .material = .planks,
            .quantity = 1,
        },
        .cargo = 1,
        .remaining_promise = 0,
        .work = .{ .construction = .{
            .pickup = .{ 127, 10, 20 },
            .target_cell = .{ 0, 10, 20 },
            .cell_index = 9,
            .dispatch_ms = 1000,
            .arrival_ms = 2000,
            .finish_ms = 5000,
            .food_cost = 1,
        } },
    });
}

fn warehouseHaulTestRecord(id: u64) stream.Record {
    const pickup = [3]u32{ 0, 8, 40 };
    const dropoff = [3]u32{ 112, 72, 64 };
    const travel = @import("supply_geometry.zig").haul(.{ 256, 256, 128 }, pickup, dropoff) catch unreachable;
    return .fromTimedHaul(.{
        .id = id,
        .intent = .{
            .source = .{ .world_session = 7, .kind = .warehouse, .id = 3, .lifetime = 31 },
            .destination = .{ .world_session = 7, .kind = .warehouse, .id = 4, .lifetime = 42 },
            .material = .clay,
            .quantity = 1,
        },
        .cargo = 1,
        .remaining_promise = 1,
        .work = .{ .warehouse_haul = .{
            .pickup = pickup,
            .dropoff = dropoff,
            .dispatch_ms = 1000,
            .arrival_ms = 1000 + travel.milliseconds,
            .food_cost = travel.food,
        } },
    });
}

test "regional warehouse haul DTO validates typed identities cargo material status and accepted schedule" {
    const record = warehouseHaulTestRecord(1);
    try std.testing.expect(record.matchesSession(7));
    try std.testing.expect(!record.matchesSession(8));
    try std.testing.expectEqual(.accepted, record.status);
    try std.testing.expectEqual(.clay, record.material);
    try std.testing.expectEqualDeep([2][3]u32{ .{ 0, 8, 40 }, .{ 112, 72, 64 } }, record.endpoints());
    const Fault = enum { source_kind, destination_kind, source_session, destination_session, source_id, destination_id, same_warehouse, source_lifetime, destination_lifetime, material, quantity, cargo, status, reversed_schedule, empty_flight };
    for (std.enums.values(Fault)) |fault| {
        var invalid = record;
        const job = &invalid.work.warehouse_haul;
        switch (fault) {
            .source_kind => job.source.kind = .quarry,
            .destination_kind => job.destination.kind = .construction,
            .source_session => job.source.world_session += 1,
            .destination_session => job.destination.world_session += 1,
            .source_id => job.source.id = 0,
            .destination_id => job.destination.id = 0,
            .same_warehouse => job.destination.id = job.source.id,
            .source_lifetime => job.source.lifetime = 0,
            .destination_lifetime => job.destination.lifetime = 0,
            .material => invalid.material = .none,
            .quantity => invalid.quantity = 2,
            .cargo => invalid.cargo = 0,
            .status => invalid.status = .hauling,
            .reversed_schedule => job.arrival_ms = job.dispatch_ms - 1,
            .empty_flight => job.arrival_ms = job.dispatch_ms,
        }
        try std.testing.expect(!invalid.matchesSession(7));
    }
    var immediate = record;
    immediate.work.warehouse_haul.dropoff = immediate.work.warehouse_haul.pickup;
    try std.testing.expect(!immediate.matchesSession(7));
    immediate.work.warehouse_haul.arrival_ms = immediate.work.warehouse_haul.dispatch_ms;
    try std.testing.expect(immediate.matchesSession(7));
    immediate.status = .completed;
    try std.testing.expect(!immediate.matchesSession(7));
    immediate.cargo = 0;
    try std.testing.expect(immediate.matchesSession(7));
    immediate.status = .cancelled;
    try std.testing.expect(!immediate.matchesSession(7));
}

test "regional warehouse haul middle-only joins resyncs and arbitrary endpoint interest retire only on committed handover" {
    const a = std.testing.allocator;
    const world = try @import("engine").WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 4 } });
    const record = warehouseHaulTestRecord(1);
    const middle = world.encodeChunkCoords(.{ 2, 1, 1 });
    var endpoint_keys: [2]stream.RegionId = undefined;
    const endpoints = stream.endpointRegions(&world, record, &endpoint_keys);
    try std.testing.expect(std.mem.indexOfScalar(stream.RegionId, endpoints, middle) == null);
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try index.watch(a, middle);
    try cache.subscribe(a, middle, 1);
    try applyCurrent(&cache, &index, middle);
    try index.upsertFlight(a, &world, record);
    try applyCurrent(&cache, &index, middle);
    try std.testing.expectEqualDeep(record, cache.jobs.get(record.identity).?.record);
    try std.testing.expectEqual(.accepted_change, cache.jobs.get(record.identity).?.first_seen);
    try std.testing.expectEqual(@as(usize, 1), cache.jobs.get(record.identity).?.references);

    const arrival = record.work.warehouse_haul.arrival_ms;
    const cut = index.cut;
    for ([_]u64{ 1000, arrival - 1, arrival, arrival + 99_999 }) |milliseconds| {
        cache.acceptTime(.{ .time = .{ .milliseconds = milliseconds }, .paused = false, .serial = milliseconds });
        try std.testing.expectEqualDeep(record, cache.jobs.get(record.identity).?.record);
        try std.testing.expectEqual(cut, index.cut);
        try std.testing.expectEqual(@as(usize, 0), cache.departure_count);
    }
    try std.testing.expectEqual(.awaiting_authority, record.phaseAt(arrival + 99_999));
    try cache.subscribe(a, middle, 2);
    try std.testing.expectEqual(.resync, cache.departureAt(0).reason);
    cache.clearDepartures();
    try applyCurrent(&cache, &index, middle);
    try std.testing.expectEqual(.baseline, cache.jobs.get(record.identity).?.first_seen);
    for (endpoints) |key| {
        try index.watch(a, key);
        try cache.subscribe(a, key, 1);
        try applyCurrent(&cache, &index, key);
    }
    try std.testing.expectEqual(@as(usize, 3), cache.jobs.get(record.identity).?.references);
    cache.leave(a, middle, 2);
    try std.testing.expectEqual(@as(usize, 2), cache.jobs.get(record.identity).?.references);
    try std.testing.expectEqual(@as(usize, 0), cache.departure_count);
    try cache.subscribe(a, middle, 3);
    try applyCurrent(&cache, &index, middle);
    try std.testing.expectEqual(@as(usize, 3), cache.jobs.get(record.identity).?.references);
    try index.complete(a, record.identity.id);
    try applyCurrent(&cache, &index, endpoints[1]);
    try std.testing.expectEqual(.completed, cache.jobs.get(record.identity).?.record.status);
    try std.testing.expectEqual(@as(usize, 1), cache.departure_count);
    try applyCurrent(&cache, &index, middle);
    try applyCurrent(&cache, &index, endpoints[0]);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try std.testing.expectEqual(@as(usize, 1), cache.departure_count);
    try std.testing.expectEqual(.completed, cache.departureAt(0).reason);
    try std.testing.expectEqual(@as(u16, 0), cache.departureAt(0).record.cargo);
    try std.testing.expect(cache.departureAt(0).record.matchesSession(7));
}

test "regional direct workbench cargo appears to a middle-only observer and retires once" {
    const a = std.testing.allocator;
    const world = try @import("engine").WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 4 } });
    const source: stream.ObjectIdentity = .{ .world_session = 7, .kind = .workbench, .id = 3, .lifetime = 3 };
    const destination: stream.ObjectIdentity = .{ .world_session = 7, .kind = .workbench, .id = 4, .lifetime = 4 };
    const record: stream.Record = .fromTimedHaul(.{
        .id = 1,
        .intent = .{ .source = source, .destination = destination, .material = .planks, .quantity = 1 },
        .cargo = 1,
        .remaining_promise = 1,
        .work = .{ .direct_workbench_haul = .{
            .pickup = .{ 95, 10, 49 },
            .dropoff = .{ 139, 10, 49 },
            .dispatch_ms = 1000,
            .arrival_ms = 23000,
            .food_cost = 88,
        } },
    });
    try std.testing.expect(record.matchesSession(7));
    var invalid = record;
    invalid.work.direct_workbench_haul.destination = source;
    try std.testing.expect(!invalid.matchesSession(7));
    invalid = record;
    invalid.work.direct_workbench_haul.source.lifetime += 1;
    try std.testing.expect(!invalid.matchesSession(7));

    const middle = world.encodeChunkCoords(.{ 3, 0, 1 });
    var keys: [2]stream.RegionId = undefined;
    try std.testing.expect(std.mem.indexOfScalar(stream.RegionId, stream.endpointRegions(&world, record, &keys), middle) == null);
    var index: stream.Index = .{};
    defer index.deinit(a);
    try index.upsertFlight(a, &world, record);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    cache.acceptTime(.{ .time = .{ .milliseconds = 12000 }, .paused = false, .serial = 1 });
    try index.watch(a, middle);
    try cache.subscribe(a, middle, 1);
    try applyCurrent(&cache, &index, middle);
    try std.testing.expectEqualDeep(record, cache.jobs.get(record.identity).?.record);
    try std.testing.expectEqual(.baseline, cache.jobs.get(record.identity).?.first_seen);
    try std.testing.expectEqual(.traveling, record.phaseAt(12000));
    cache.acceptTime(.{ .time = .{ .milliseconds = 24000 }, .paused = false, .serial = 2 });
    try std.testing.expectEqual(.awaiting_authority, cache.jobs.get(record.identity).?.record.phaseAt(24000));
    try std.testing.expectEqual(0, cache.departure_count);
    try index.complete(a, record.identity.id);
    try index.complete(a, record.identity.id);
    try applyCurrent(&cache, &index, middle);
    try std.testing.expectEqual(0, cache.jobs.count());
    try std.testing.expectEqual(1, cache.departure_count);
    try std.testing.expectEqual(.completed, cache.departureAt(0).reason);
    try std.testing.expectEqual(0, cache.departureAt(0).record.cargo);
}

test "regional food freight stays visible from the middle and projects fill through scheduled arrival" {
    const a = std.testing.allocator;
    const world = try @import("engine").WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 4 } });
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    const middle = world.encodeChunkCoords(.{ 2, 1, 1 });
    try index.watch(a, middle);
    try cache.subscribe(a, middle, 1);
    try applyCurrent(&cache, &index, middle);

    var accepted = warehouseHaulTestRecord(1);
    var schedule = accepted.work.warehouse_haul;
    schedule.source.kind = .gatherer;
    schedule.source.lifetime = schedule.source.id;
    accepted.work = .{ .food_haul = schedule };
    accepted.material = .food_crate;
    accepted.cargo = 900;
    var endpoints: [2]stream.RegionId = undefined;
    try std.testing.expect(std.mem.indexOfScalar(stream.RegionId, stream.endpointRegions(&world, accepted, &endpoints), middle) == null);
    try index.upsertFlight(a, &world, accepted);
    try applyCurrent(&cache, &index, middle);
    const cargo = cache.jobs.get(accepted.identity).?.record;
    try std.testing.expectEqualDeep(accepted, cargo);
    try std.testing.expectEqual(900, cargo.foodAt(.{ .milliseconds = 29_999 }).?.units.count());
    try std.testing.expectEqual(850, cargo.foodAt(.{ .milliseconds = 30_000 }).?.units.count());
    try std.testing.expectEqual(750, cargo.foodAt(.{ .milliseconds = schedule.arrival_ms }).?.units.count());
    try std.testing.expectEqual(750, cargo.foodAt(.{ .milliseconds = schedule.arrival_ms + 900_000 }).?.units.count());

    try index.complete(a, accepted.identity.id);
    try applyCurrent(&cache, &index, middle);
    try std.testing.expectEqual(0, cache.jobs.count());
    try std.testing.expectEqual(.completed, cache.departureAt(0).reason);
    try std.testing.expectEqual(null, cache.departureAt(0).record.foodAt(.{ .milliseconds = schedule.arrival_ms }));
}

test "regional construction accepted schedules derive travel mounting and pending authority on common clock" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    const layout = try @import("engine").WorldLayout.init(.{ .size_in_chunks = .{ 4, 4, 4 } });
    const record = constructionTestRecord(1);
    var endpoints: [2]stream.RegionId = undefined;
    const keys = stream.endpointRegions(&layout, record, &endpoints);
    try std.testing.expectEqual(@as(usize, 2), keys.len);
    try std.testing.expectEqual(layout.encodeChunkCoords(.{ 3, 0, 0 }), keys[0]);
    try std.testing.expectEqual(layout.encodeChunkCoords(.{ 0, 0, 0 }), keys[1]);
    for (keys) |key| {
        try index.watch(a, key);
        try cache.subscribe(a, key, 1);
    }
    try index.upsert(a, record, keys);
    for (keys) |key| try applyCurrent(&cache, &index, key);
    const cut = index.cut;
    const cases = [_]struct { time: u64, phase: stream.Phase }{
        .{ .time = 1000, .phase = .traveling },
        .{ .time = 1999, .phase = .traveling },
        .{ .time = 2000, .phase = .mounting },
        .{ .time = 4999, .phase = .mounting },
        .{ .time = 5000, .phase = .awaiting_authority },
        .{ .time = 9000, .phase = .awaiting_authority },
    };
    for (cases, 1..) |case, serial| {
        cache.acceptTime(.{ .time = .{ .milliseconds = case.time }, .paused = case.time == 9000, .serial = serial });
        const observed = cache.jobs.get(record.identity).?;
        try std.testing.expectEqualDeep(record, observed.record);
        try std.testing.expectEqual(case.phase, observed.record.phaseAt(cache.time_reference.?.time.milliseconds));
        try std.testing.expectEqual(@as(usize, 2), observed.references);
        try std.testing.expectEqual(@as(u32, 9), observed.record.work.construction.target_index);
        try std.testing.expectEqual(@as(u64, 31), observed.record.work.construction.source.lifetime);
        try std.testing.expectEqual(@as(u64, 42), observed.record.work.construction.site.lifetime);
        try std.testing.expectEqual(cut, index.cut);
        try std.testing.expectEqual(@as(usize, 0), cache.departure_count);
    }
    // Rejoining a paused overdue job still describes accepted work, without
    // inventing a success or emitting per-job arrival publications.
    cache.invalidate(keys[0]);
    cache.invalidate(keys[1]);
    try std.testing.expectEqual(.resync, cache.departureAt(0).reason);
    for (keys) |key| try applyCurrent(&cache, &index, key);
    const joined = cache.jobs.get(record.identity).?;
    try std.testing.expectEqual(.baseline, joined.first_seen);
    try std.testing.expectEqual(.awaiting_authority, joined.record.phaseAt(cache.time_reference.?.time.milliseconds));
    try std.testing.expectEqual(@as(u16, 1), joined.record.cargo);
}

test "regional construction completion and cancellation deduplicate across either endpoint arrival order alongside quarry" {
    const a = std.testing.allocator;
    for ([_]?stream.CancellationRefund{ null, .returned_to_source, .source_missing }) |refund| for ([_]bool{ false, true }) |reverse| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        var cache: Cache = .{};
        defer cache.deinit(a);
        _ = cache.acceptSession(7);
        const keys = if (reverse) [_]stream.RegionId{ 5, 3 } else [_]stream.RegionId{ 3, 5 };
        for (keys) |key| {
            try index.watch(a, key);
            try cache.subscribe(a, key, 1);
            try applyCurrent(&cache, &index, key);
        }
        const builder = constructionTestRecord(1);
        const quarry = testRecord(2);
        try index.upsert(a, builder, &keys);
        try index.upsert(a, quarry, &keys);
        for (keys) |key| try applyCurrent(&cache, &index, key);
        try std.testing.expectEqual(@as(u32, 2), cache.jobs.count());
        try std.testing.expectEqual(.accepted_change, cache.jobs.get(builder.identity).?.first_seen);
        try index.resolveConstruction(a, 1, .{ .resolved_ms = 8000, .cancellation = refund });
        try applyCurrent(&cache, &index, keys[0]);
        const terminal = cache.jobs.get(builder.identity).?;
        try std.testing.expectEqual(if (refund != null) stream.Status.cancelled else .completed, terminal.record.status);
        try std.testing.expectEqual(@as(usize, 1), terminal.references);
        try applyCurrent(&cache, &index, keys[1]);
        try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
        try std.testing.expectEqualDeep(quarry, cache.jobs.get(quarry.identity).?.record);
        try std.testing.expectEqual(@as(usize, 1), cache.departure_count);
        const departed = cache.departureAt(0).*;
        try std.testing.expectEqual(builder.identity, departed.identity);
        try std.testing.expectEqual(@as(u16, 0), departed.record.cargo);
        try std.testing.expectEqual(@as(?u64, 8000), departed.record.work.construction.resolved_ms);
        try std.testing.expectEqual(refund, departed.record.work.construction.refund);
        try std.testing.expectEqual(if (refund != null) @FieldType(Departure, "reason").cancelled else .completed, departed.reason);
        cache.leave(a, keys[0], 1);
        cache.leave(a, keys[1], 1);
        try std.testing.expectEqual(@as(usize, 2), cache.departure_count);
        try std.testing.expectEqual(.left_interest, cache.departureAt(1).reason);
        try std.testing.expectEqual(quarry.identity, cache.departureAt(1).identity);
    };
}

test "regional direct workbench construction shows mounting and explicit outcomes away from both endpoints" {
    const a = std.testing.allocator;
    const world = try @import("engine").WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 4 } });
    const middle = world.encodeChunkCoords(.{ 3, 0, 1 });
    var record = constructionTestRecord(1);
    const job = &record.work.construction;
    job.source = .{ .world_session = 7, .kind = .workbench, .id = 3, .lifetime = 3 };
    job.pickup = .{ 95, 10, 49 };
    job.target = .{ 139, 10, 49 };
    job.arrival_ms = 23_000;
    job.finish_ms = 26_000;
    var endpoints: [2]stream.RegionId = undefined;
    try std.testing.expect(std.mem.indexOfScalar(stream.RegionId, stream.endpointRegions(&world, record, &endpoints), middle) == null);
    for ([_]?stream.CancellationRefund{ null, .returned_to_source, .discarded }) |outcome| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        try index.upsertFlight(a, &world, record);
        var cache: Cache = .{};
        defer cache.deinit(a);
        _ = cache.acceptSession(7);
        cache.acceptTime(.{ .time = .{ .milliseconds = 12_000 }, .paused = false, .serial = 1 });
        try index.watch(a, middle);
        try cache.subscribe(a, middle, 1);
        try applyCurrent(&cache, &index, middle);
        const observed = cache.jobs.get(record.identity).?;
        try std.testing.expectEqual(.baseline, observed.first_seen);
        try std.testing.expectEqualDeep(record, observed.record);
        try std.testing.expectEqual(.traveling, observed.record.phaseAt(12_000));
        try std.testing.expectEqual(.mounting, observed.record.phaseAt(25_000));
        try std.testing.expectEqual(.awaiting_authority, observed.record.phaseAt(26_000));
        const result: stream.Index.ConstructionResult = .{ .resolved_ms = 27_000, .cancellation = outcome };
        try index.resolveConstruction(a, record.identity.id, result);
        try index.resolveConstruction(a, record.identity.id, result);
        try applyCurrent(&cache, &index, middle);
        try std.testing.expectEqual(0, cache.jobs.count());
        try std.testing.expectEqual(1, cache.departure_count);
        const terminal = cache.departureAt(0);
        try std.testing.expectEqual(if (outcome == null) @FieldType(Departure, "reason").completed else .cancelled, terminal.reason);
        try std.testing.expectEqual(outcome, terminal.record.work.construction.refund);
        try std.testing.expectEqual(0, terminal.record.cargo);
    }
}

test "regional construction dropped cancellation repairs as resync and retired acceptance never reopens" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try index.watch(a, 3);
    try index.watch(a, 5);
    try cache.subscribe(a, 3, 1);
    try cache.subscribe(a, 5, 1);
    for ([_]stream.RegionId{ 3, 5 }) |key| try applyCurrent(&cache, &index, key);
    const record = constructionTestRecord(1);
    try index.upsert(a, record, &.{ 3, 5 });
    try applyCurrent(&cache, &index, 3);
    const old_cursor = testCursor(cache.regions.get(5).?);
    const dropped_active = try index.publication(a, 5, 1, old_cursor);
    defer dropped_active.deinit(a);
    try index.resolveConstruction(a, 1, .{ .resolved_ms = 6000, .cancellation = .source_missing });
    const dropped_terminal = try index.publication(a, 3, 1, testCursor(cache.regions.get(3).?));
    defer dropped_terminal.deinit(a);
    _ = try cache.apply(a, index.check(3, 1, dropped_terminal.cursor));
    try std.testing.expect(cache.regions.get(3).?.resync);
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(@as(usize, 1), cache.departure_count);
    try std.testing.expectEqual(.resync, cache.departureAt(0).reason);
    cache.clearDepartures();
    // A fresh envelope filtering accepted history may carry the true terminal,
    // but it can never reinstall the already retired accepted task.
    const replay = try index.publication(a, 5, 1, old_cursor);
    defer replay.deinit(a);
    try std.testing.expect(replay.data.changes.values[0] == .superseded);
    _ = try cache.apply(a, replay);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try std.testing.expectEqual(@as(usize, 1), cache.departure_count);
    try std.testing.expectEqual(.cancelled, cache.departureAt(0).reason);
    try std.testing.expect(!try cache.apply(a, dropped_active));
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
}

test "regional job departure ring keeps ordered last64 mixed outcomes through repeated wraps and clear" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    var token: u64 = 1;
    try index.watch(a, 3);
    try cache.subscribe(a, 3, token);
    try applyCurrent(&cache, &index, 3);
    const notifications = 257;
    for (0..notifications) |i| {
        const id: u64 = i + 1;
        const record = if (i % 3 == 0) testRecord(id) else constructionTestRecord(id);
        try index.upsert(a, record, &.{3});
        try applyCurrent(&cache, &index, 3);
        switch (i % 3) {
            0 => {
                try index.complete(a, id);
                try applyCurrent(&cache, &index, 3);
            },
            1 => {
                try index.resolveConstruction(a, id, .{ .resolved_ms = 8000, .cancellation = .returned_to_source });
                try applyCurrent(&cache, &index, 3);
            },
            2 => cache.leave(a, 3, token),
            else => unreachable,
        }
        // Every full-ring insertion writes one record; it never shifts the
        // other 63 large DTOs. Clear/rejoin does not create another outcome.
        try std.testing.expectEqual(@as(usize, 1), cache.last_work.notification_copies);
        try std.testing.expectEqual(@min(i + 1, 64), cache.departure_count);
        try std.testing.expectEqual(i >= 64, cache.departures_overflowed);
        const last = cache.departureAt(cache.departure_count - 1);
        try std.testing.expectEqual(record.identity, last.identity);
        if (i % 3 == 2) {
            index.unwatch(a, 3);
            try index.resolveConstruction(a, id, .{ .resolved_ms = 8000 });
            token += 1;
            try index.watch(a, 3);
            try cache.subscribe(a, 3, token);
            try applyCurrent(&cache, &index, 3);
        }
    }
    for (0..cache.departure_count) |i| {
        const departure = cache.departureAt(i);
        const id = notifications - 64 + 1 + i;
        try std.testing.expectEqual(@as(u64, id), departure.identity.id);
        const reason: @FieldType(Departure, "reason") = switch ((id - 1) % 3) {
            0 => .completed,
            1 => .cancelled,
            2 => .left_interest,
            else => unreachable,
        };
        try std.testing.expectEqual(reason, departure.reason);
        try std.testing.expectEqual(@as(u16, if (reason == .left_interest) 1 else 0), departure.record.cargo);
    }
    cache.clearDepartures();
    try std.testing.expectEqual(@as(usize, 0), cache.departure_count);
    try std.testing.expect(!cache.departures_overflowed);
    const fresh = constructionTestRecord(notifications + 1);
    try index.upsert(a, fresh, &.{3});
    try applyCurrent(&cache, &index, 3);
    try index.resolveConstruction(a, fresh.identity.id, .{ .resolved_ms = 8000, .cancellation = .source_missing });
    try applyCurrent(&cache, &index, 3);
    try std.testing.expectEqual(@as(usize, 1), cache.departure_count);
    try std.testing.expectEqual(fresh.identity, cache.departureAt(0).identity);
    try std.testing.expectEqual(.cancelled, cache.departureAt(0).reason);
    try std.testing.expect(!cache.departures_overflowed);
    try std.testing.expectEqual(@as(usize, 1), cache.last_work.notification_copies);
}

test "cargo transit regional flight references deduplicate both job kinds and retain all active phase memberships" {
    const a = std.testing.allocator;
    const world = try @import("engine").WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 4 } });
    for ([_]bool{ false, true }) |construction| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        var cache: Cache = .{};
        defer cache.deinit(a);
        _ = cache.acceptSession(7);
        var record = if (construction) constructionTestRecord(1) else testRecord(1);
        switch (record.work) {
            .quarry => |*job| {
                job.source_cell = .{ 0, 8, 40 };
                job.endpoint = .{ 112, 72, 64 };
            },
            .construction => |*job| {
                job.pickup = .{ 0, 8, 40 };
                job.target = .{ 112, 72, 64 };
            },
            .warehouse_haul, .workbench_haul, .food_haul, .direct_workbench_haul, .log_pile_haul, .cut_order, .lumberjack => unreachable,
        }
        var keys: std.ArrayList(stream.RegionId) = .empty;
        defer keys.deinit(a);
        var chunks = (try record.flight(world.size_in_blocks)).chunks();
        while (chunks.next()) |coords| try keys.append(a, world.encodeChunkCoords(@intCast(@as(@Vector(3, u32), coords))));
        try std.testing.expect(keys.items.len >= 5);
        const middle = keys.items[keys.items.len / 2];
        for (keys.items) |key| {
            if (key == middle) continue;
            try index.watch(a, key);
            try cache.subscribe(a, key, 1);
            try applyCurrent(&cache, &index, key);
        }
        try index.upsertFlight(a, &world, record);
        for (keys.items) |key| if (key != middle) try applyCurrent(&cache, &index, key);
        try std.testing.expectEqual(@as(u32, 1), cache.jobs.count());
        try std.testing.expectEqual(keys.items.len - 1, cache.jobs.get(record.identity).?.references);
        try std.testing.expectEqual(.accepted_change, cache.jobs.get(record.identity).?.first_seen);

        // A phase revision uses the immutable membership array without any
        // allocation, even when the flight traverses unwatched middle regions.
        if (construction) record.work.construction.finish_ms += 1 else record.status = .hauling;
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        const memberships = index.jobs.get(1).?.regions.ptr;
        try index.upsertFlight(failing.allocator(), &world, record);
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(memberships, index.jobs.get(1).?.regions.ptr);
        for (keys.items) |key| if (key != middle) try applyCurrent(&cache, &index, key);
        try index.watch(a, middle);
        try cache.subscribe(a, middle, 1);
        try applyCurrent(&cache, &index, middle);
        try std.testing.expectEqual(keys.items.len, cache.jobs.get(record.identity).?.references);
        var late: Cache = .{};
        defer late.deinit(a);
        _ = late.acceptSession(7);
        try late.subscribe(a, middle, 2);
        try applyCurrent(&late, &index, middle);
        try std.testing.expectEqualDeep(record, late.jobs.get(record.identity).?.record);
        try std.testing.expectEqual(.baseline, late.jobs.get(record.identity).?.first_seen);
        if (construction) {
            const cut = index.cut;
            for ([_]u64{ 1000, 2000, 5001, 10000 }) |milliseconds| {
                cache.acceptTime(.{ .time = .{ .milliseconds = milliseconds }, .paused = milliseconds == 10000, .serial = milliseconds });
                try std.testing.expectEqual(keys.items.len, cache.jobs.get(record.identity).?.references);
                try std.testing.expectEqual(cut, index.cut);
            }
            try std.testing.expectEqual(.awaiting_authority, cache.jobs.get(record.identity).?.record.phaseAt(10000));
        }
        cache.leave(a, middle, 1);
        index.unwatch(a, middle);
        try std.testing.expectEqual(keys.items.len - 1, cache.jobs.get(record.identity).?.references);
        try std.testing.expectEqual(@as(usize, 0), cache.departure_count);
        try index.watch(a, middle);
        try cache.subscribe(a, middle, 3);
        try applyCurrent(&cache, &index, middle);
        try std.testing.expectEqual(keys.items.len, cache.jobs.get(record.identity).?.references);
        if (construction) try index.resolveConstruction(a, 1, .{ .resolved_ms = 10000, .cancellation = .returned_to_source }) else try index.complete(a, 1);
        var i = keys.items.len;
        while (i != 0) {
            i -= 1;
            try applyCurrent(&cache, &index, keys.items[i]);
        }
        try applyCurrent(&late, &index, middle);
        try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
        try std.testing.expectEqual(@as(usize, 1), cache.departure_count);
        const reason: @FieldType(Departure, "reason") = if (construction) .cancelled else .completed;
        try std.testing.expectEqual(reason, cache.departureAt(0).reason);
        try std.testing.expectEqual(@as(usize, 1), late.departure_count);
        try std.testing.expectEqual(@as(u16, 0), late.departureAt(0).record.cargo);
    }
}

test "cargo transit route allocation and watched phase failures invalidate and recover the whole derived cut" {
    const a = std.testing.allocator;
    const world = try @import("engine").WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 4 } });
    var record = testRecord(1);
    record.work.quarry.source_cell = .{ 0, 8, 40 };
    record.work.quarry.endpoint = .{ 112, 72, 64 };
    const middle = world.encodeChunkCoords(.{ 2, 1, 1 });
    var successful = false;
    for (0..128) |fail_at| {
        var index: stream.Index = .{};
        defer index.deinit(a);
        try index.watch(a, middle);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_at });
        index.upsertFlight(failing.allocator(), &world, record) catch |err| {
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
    var index: stream.Index = .{};
    defer index.deinit(a);
    try index.upsertFlight(a, &world, record);
    try index.watch(a, middle);
    const epoch = index.epoch;
    record.status = .hauling;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, index.upsertFlight(failing.allocator(), &world, record));
    try std.testing.expect(!index.valid);
    try std.testing.expect(index.epoch > epoch);
    var restored: stream.Index = .{ .epoch = index.epoch + 1, .cut = index.cut + 1 };
    errdefer restored.deinit(a);
    try restored.upsertFlight(a, &world, record);
    try restored.watch(a, middle);
    index.deinit(a);
    index = restored;
    restored = .{};
    var cache: Cache = .{};
    defer cache.deinit(a);
    _ = cache.acceptSession(7);
    try cache.subscribe(a, middle, 1);
    try applyCurrent(&cache, &index, middle);
    try std.testing.expectEqualDeep(record, cache.jobs.get(record.identity).?.record);
    try std.testing.expectEqual(.baseline, cache.jobs.get(record.identity).?.first_seen);
    try index.complete(a, 1);
    try applyCurrent(&cache, &index, middle);
    try std.testing.expectEqual(@as(u32, 0), cache.jobs.count());
    try std.testing.expectEqual(.completed, cache.departureAt(0).reason);
}

test "cargo transit arbitrary unsorted memberships merge and reject repeated keys" {
    const a = std.testing.allocator;
    var index: stream.Index = .{};
    defer index.deinit(a);
    try index.upsert(a, testRecord(1), &.{ 9, 3, 7, 1 });
    try index.upsert(a, testRecord(1), &.{ 5, 7, 1 });
    try std.testing.expectEqual(@as(usize, 3), index.jobs.get(1).?.regions.len);
    try std.testing.expectEqual(@as(u32, 3), index.regions.count());
    try std.testing.expectEqual(@as(u32, 1), index.jobs.get(1).?.regions[0].region);
    try std.testing.expectEqual(@as(u32, 5), index.jobs.get(1).?.regions[1].region);
    try std.testing.expectEqual(@as(u32, 7), index.jobs.get(1).?.regions[2].region);
    try std.testing.expectError(error.DuplicateJobRegion, index.upsert(a, testRecord(1), &.{ 7, 1, 7 }));
    try std.testing.expect(!index.valid);
    try std.testing.expectEqual(@as(u32, 0), index.jobs.count());
}
