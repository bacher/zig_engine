//! Disposable regional observation of accepted quarry deliveries. Neither this
//! index nor its revisions are persisted or participate in resource accounting.
const std = @import("std");
const layout_module = @import("engine");
const zones = @import("extraction_zone_state.zig");
const deliveries = @import("warehouse_deliveries.zig");
const warehouse_layout = @import("warehouse_layout.zig");
pub const RegionId = @import("consts.zig").ChunkId;
pub const ObjectIdentity = deliveries.Identity;
pub const Identity = struct { world_session: u64, id: u64 };
pub const Status = enum(u8) { extracting, hauling, completed };
pub const Record = struct {
    identity: Identity,
    quarry: ObjectIdentity,
    quarry_bounds: zones.Bounds,
    source_cell: zones.Cell,
    source_material: deliveries.BlockType,
    destination: ObjectIdentity,
    destination_geometry: warehouse_layout.Geometry,
    endpoint: zones.Cell,
    material: deliveries.BlockType,
    quantity: u16,
    cargo: u16,
    status: Status,
    actual_start_ms: u64,
    assigned_start_ms: u64,
    extraction_due_ms: u64,
    arrival_due_ms: u64,

    pub fn from(delivery: deliveries.Delivery, bounds: zones.Bounds, geometry: warehouse_layout.Geometry) Record {
        const job = delivery.quarry.?;
        return .{
            .identity = .{ .world_session = delivery.intent.source.world_session, .id = delivery.id },
            .quarry = delivery.intent.source,
            .quarry_bounds = bounds,
            .source_cell = job.source_cell,
            .source_material = job.source_material,
            .destination = delivery.intent.destination,
            .destination_geometry = geometry,
            .endpoint = job.endpoint,
            .material = delivery.intent.material,
            .quantity = delivery.intent.quantity,
            .cargo = delivery.cargo,
            .status = if (delivery.complete) .completed else if (job.phase == .extracting) .extracting else .hauling,
            .actual_start_ms = job.actual_start_ms,
            .assigned_start_ms = job.assigned_start_ms,
            .extraction_due_ms = job.extraction_due_ms,
            .arrival_due_ms = job.arrival_due_ms,
        };
    }
};

pub const Change = union(enum) {
    accepted: Record,
    phase: Record,
    completed: Record,
    /// Membership changed; the authority has made no completion claim.
    left: Identity,
};
pub const Update = struct {
    region: RegionId,
    subscription_id: u64,
    epoch: u64,
    revision: u64,
    /// Monotonic observation cut, independent of simulation time and region
    /// revisions. A pre-completion active row always has an earlier cut.
    cut: u64 = 0,
    data: union(enum) {
        baseline: []Record,
        changes: struct { base_revision: u64, values: []Change },
        /// Periodic revision checks detect a lost final update even in idle areas.
        check,
        /// Index rebuild failed. Forget stale data and request a fresh baseline.
        unavailable,
    },

    pub fn deinit(self: Update, a: std.mem.Allocator) void {
        switch (self.data) {
            .baseline => |values| a.free(values),
            .changes => |value| a.free(value.values),
            else => {},
        }
    }

    pub fn ownedBytes(self: Update) usize {
        return @sizeOf(Update) + switch (self.data) {
            .baseline => |values| values.len * @sizeOf(Record),
            .changes => |value| value.values.len * @sizeOf(Change),
            else => @as(usize, 0),
        };
    }
};

pub const TimeReference = struct {
    time: @import("world_clock.zig").Time,
    paused: bool,
    /// Session-local ordering also fences stale pause samples at equal time.
    serial: u64 = 0,
};
pub const history_limit = 32;
pub const regions_per_package = 16;
pub const refresh_ms = 250;

/// All mapping policy lives here. The index accepts any number of region keys;
/// later transit/movement mapping can use the same upsert/left protocol.
pub fn endpointRegions(layout: *const layout_module.WorldLayout, value: Record, keys: *[2]RegionId) []const RegionId {
    keys[0] = layout.encodeChunkCoords(@intCast(@as(@Vector(3, u32), value.source_cell) / @as(@Vector(3, u32), @splat(32))));
    keys[1] = layout.encodeChunkCoords(@intCast(@as(@Vector(3, u32), value.endpoint) / @as(@Vector(3, u32), @splat(32))));
    return keys[0..if (keys[0] == keys[1]) @as(usize, 1) else 2];
}

const Logged = struct { revision: u64, change: Change };
pub const Region = struct {
    watchers: usize = 0,
    revision: u64 = 0,
    records: std.AutoHashMapUnmanaged(u64, Record) = .empty,
    history: std.ArrayList(Logged) = .empty,

    fn deinit(self: *Region, a: std.mem.Allocator) void {
        self.records.deinit(a);
        self.history.deinit(a);
    }

    fn change(self: *Region, a: std.mem.Allocator, value: Change) !void {
        self.revision += 1;
        if (self.watchers == 0) return;
        try self.history.ensureTotalCapacityPrecise(a, history_limit);
        if (self.history.items.len == history_limit) _ = self.history.orderedRemove(0);
        self.history.appendAssumeCapacity(.{ .revision = self.revision, .change = value });
    }
};
const Entry = struct { record: Record, regions: []RegionId };

pub const Index = struct {
    epoch: u64 = 1,
    cut: u64 = 0,
    valid: bool = true,
    jobs: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    regions: std.AutoHashMapUnmanaged(RegionId, Region) = .empty,

    pub fn deinit(self: *Index, a: std.mem.Allocator) void {
        var jobs = self.jobs.valueIterator();
        while (jobs.next()) |job| a.free(job.regions);
        var regions = self.regions.valueIterator();
        while (regions.next()) |region| region.deinit(a);
        self.jobs.deinit(a);
        self.regions.deinit(a);
        self.* = .{};
    }

    /// An allocation failure discards the whole projection, never a partial
    /// authoritative transition. Its replacement gets a new observation epoch.
    pub fn invalidate(self: *Index, a: std.mem.Allocator) void {
        const epoch = self.epoch + 1;
        const cut = self.cut + 1;
        self.deinit(a);
        self.epoch = epoch;
        self.cut = cut;
        self.valid = false;
    }

    fn ensureRegion(self: *Index, a: std.mem.Allocator, key: RegionId) !*Region {
        const entry = try self.regions.getOrPut(a, key);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        return entry.value_ptr;
    }

    pub fn watch(self: *Index, a: std.mem.Allocator, key: RegionId) !void {
        if (!self.valid) return;
        errdefer self.invalidate(a);
        (try self.ensureRegion(a, key)).watchers += 1;
    }

    pub fn unwatch(self: *Index, a: std.mem.Allocator, key: RegionId) void {
        if (!self.valid) return;
        const region = self.regions.getPtr(key) orelse return;
        std.debug.assert(region.watchers != 0);
        region.watchers -= 1;
        if (region.watchers == 0) {
            region.history.deinit(a);
            region.history = .empty;
        }
        self.prune(a, key);
    }

    fn prune(self: *Index, a: std.mem.Allocator, key: RegionId) void {
        const region = self.regions.getPtr(key).?;
        if (region.watchers != 0 or region.records.count() != 0) return;
        var removed = self.regions.fetchRemove(key).?.value;
        removed.deinit(a);
    }

    fn contains(keys: []const RegionId, key: RegionId) bool {
        return std.mem.indexOfScalar(RegionId, keys, key) != null;
    }

    pub fn upsert(self: *Index, a: std.mem.Allocator, value: Record, keys: []const RegionId) !void {
        if (!self.valid) return;
        errdefer self.invalidate(a);
        for (keys, 0..) |key, i| if (contains(keys[0..i], key)) return error.DuplicateJobRegion;
        const copied = try a.dupe(RegionId, keys);
        errdefer a.free(copied);
        self.cut += 1;
        const old = self.jobs.get(value.identity.id);
        // A failure anywhere below invalidates the entire disposable cut.
        try self.jobs.ensureUnusedCapacity(a, 1);
        if (old) |previous| for (previous.regions) |key| {
            if (contains(keys, key)) continue;
            const region = self.regions.getPtr(key).?;
            _ = region.records.remove(value.identity.id);
            try region.change(a, .{ .left = value.identity });
            self.prune(a, key);
        };
        for (keys) |key| {
            const region = try self.ensureRegion(a, key);
            try region.records.put(a, value.identity.id, value);
            try region.change(a, if (old == null) .{ .accepted = value } else .{ .phase = value });
        }
        self.jobs.putAssumeCapacity(value.identity.id, .{ .record = value, .regions = copied });
        if (old) |previous| a.free(previous.regions);
    }

    pub fn complete(self: *Index, a: std.mem.Allocator, id: u64) !void {
        if (!self.valid) return;
        errdefer self.invalidate(a);
        const entry = self.jobs.get(id) orelse return;
        self.cut += 1;
        var value = entry.record;
        value.status = .completed;
        value.cargo = 0;
        for (entry.regions) |key| {
            const region = self.regions.getPtr(key).?;
            _ = region.records.remove(id);
            try region.change(a, .{ .completed = value });
            self.prune(a, key);
        }
        _ = self.jobs.remove(id);
        a.free(entry.regions);
    }

    /// Query only this region's active jobs or bounded history, never the world.
    pub fn publication(self: *const Index, a: std.mem.Allocator, key: RegionId, token: u64, epoch: u64, sent: ?u64) !Update {
        const region = self.regions.get(key);
        const revision = if (region) |value| value.revision else 0;
        var result: Update = .{ .region = key, .subscription_id = token, .epoch = self.epoch, .revision = revision, .cut = self.cut, .data = .check };
        if (!self.valid) {
            result.data = .unavailable;
        } else if (epoch == self.epoch and sent != null and sent.? == revision) {
            return result;
        } else if (epoch == self.epoch and sent != null and region != null and region.?.history.items.len != 0 and
            sent.? < revision and sent.? + 1 >= region.?.history.items[0].revision)
        {
            const history = region.?.history.items;
            var count: usize = 0;
            for (history) |change| if (change.revision > sent.?) {
                count += 1;
            };
            const values = try a.alloc(Change, count);
            var i: usize = 0;
            for (history) |change| if (change.revision > sent.?) {
                values[i] = change.change;
                i += 1;
            };
            result.data = .{ .changes = .{ .base_revision = sent.?, .values = values } };
        } else {
            const values = try a.alloc(Record, if (region) |value| value.records.count() else 0);
            if (region) |value| {
                var it = value.records.valueIterator();
                var i: usize = 0;
                while (it.next()) |record| : (i += 1) values[i] = record.*;
            }
            result.data = .{ .baseline = values };
        }
        return result;
    }
};
