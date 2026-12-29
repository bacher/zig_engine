//! Local wakeups for the payment locations of ready work. Multiple changes
//! coalesce while a wake is pending, and committing a stock change allocates
//! nothing. The service decides how many pending objects to revisit per turn.
const std = @import("std");
const coverage = @import("food_coverage.zig");
const payment = @import("food_payment.zig");
const zones = @import("extraction_zone.zig");
const Identity = @import("construction_state.zig").Identity;
const BlockType = @import("engine").voxel_chunk.BlockType;
const RecipeId = @import("workbench_production.zig").RecipeId;
const food_freight = @import("food_freight.zig");

pub const Work = struct {
    pub const Kind = enum {
        quarry,
        construction,
        warehouse_haul,
        workbench_batch,
        workbench_inbound,
        workbench_outbound,
        workbench_direct,
        food_freight,
        log_pile_haul,
        tree_cut,
    };

    object: Identity,
    kind: Kind,
};

pub const Route = struct { warehouse: Identity, material: BlockType };

/// A location is a wake target. An operation records the particular candidate
/// that reached payment there, so inspection can confirm it is still pending.
pub const Operation = union(Work.Kind) {
    quarry: struct { cell: coverage.Cell, route: Route },
    construction: struct { cell: coverage.Cell, index: u32, route: Route },
    warehouse_haul: struct { route: Route, topology: ?u64 },
    workbench_batch: RecipeId,
    workbench_inbound: Route,
    workbench_outbound: Route,
    workbench_direct: void,
    food_freight: food_freight.Offer,
    log_pile_haul: Identity,
    tree_cut: @import("tree_cut_orders.zig").Ref,
};

pub const Pending = struct {
    shortage: ?payment.Shortage,
    operation: Operation,
};

const LocationKey = struct {
    work: Work,
    shape: coverage.Shape,
};

const Location = struct {
    key: LocationKey,
    chunks: zones.ChunkIterator,
    pending: ?Pending,
    last_change: u64 = 0,
    previous: ?*Location = null,
    next: ?*Location = null,
};

const Watch = struct {
    first_location: *Location,
    last_location: *Location,
    queued: bool = false,
    previous: ?Work = null,
    next: ?Work = null,
};

pub const State = struct {
    watchers: std.AutoHashMapUnmanaged(Work, Watch) = .empty,
    locations: std.AutoHashMapUnmanaged(LocationKey, *Location) = .empty,
    by_chunk: std.AutoHashMapUnmanaged(coverage.Cell, std.ArrayList(*Location)) = .empty,
    first: ?Work = null,
    last: ?Work = null,
    change_serial: u64 = 0,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var buckets = self.by_chunk.valueIterator();
        while (buckets.next()) |bucket| bucket.deinit(allocator);
        self.by_chunk.deinit(allocator);
        var locations = self.locations.valueIterator();
        while (locations.next()) |location| allocator.destroy(location.*);
        self.locations.deinit(allocator);
        self.watchers.deinit(allocator);
        self.* = .{};
    }

    pub fn estimatedOwnedBytes(self: *const State) usize {
        var bytes = @as(usize, self.watchers.capacity()) * (@sizeOf(Work) + @sizeOf(Watch) + 1) +
            @as(usize, self.locations.capacity()) * (@sizeOf(LocationKey) + @sizeOf(*Location) + 1) +
            @as(usize, self.locations.count()) * @sizeOf(Location) +
            @as(usize, self.by_chunk.capacity()) * (@sizeOf(coverage.Cell) + @sizeOf(std.ArrayList(*Location)) + 1);
        var buckets = self.by_chunk.valueIterator();
        while (buckets.next()) |bucket| bytes += bucket.capacity * @sizeOf(*Location);
        return bytes;
    }

    pub fn set(self: *State, allocator: std.mem.Allocator, world_size: coverage.Cell, work: Work, shape: coverage.Shape, pending_work: ?Pending) !void {
        const location_key: LocationKey = .{ .work = work, .shape = shape };
        if (self.locations.get(location_key)) |location| {
            location.pending = pending_work;
            return;
        }
        try self.locations.ensureUnusedCapacity(allocator, 1);
        if (!self.watchers.contains(work)) try self.watchers.ensureUnusedCapacity(allocator, 1);

        const touched = shape.chunks(world_size);
        var chunks = touched;
        errdefer {
            chunks = touched;
            while (chunks.next()) |key| self.removeEmptyChunk(allocator, key);
        }
        while (chunks.next()) |key| {
            const bucket = try self.by_chunk.getOrPut(allocator, key);
            if (!bucket.found_existing) bucket.value_ptr.* = .empty;
            try bucket.value_ptr.ensureUnusedCapacity(allocator, 1);
        }

        const location = try allocator.create(Location);
        location.* = .{ .key = location_key, .chunks = touched, .pending = pending_work };
        self.locations.putAssumeCapacityNoClobber(location_key, location);
        const result = self.watchers.getOrPutAssumeCapacity(work);
        const watch = result.value_ptr;
        if (result.found_existing) {
            watch.last_location.next = location;
            location.previous = watch.last_location;
            watch.last_location = location;
        } else watch.* = .{ .first_location = location, .last_location = location };

        chunks = touched;
        while (chunks.next()) |key| self.by_chunk.getPtr(key).?.appendAssumeCapacity(location);
    }

    pub fn remove(self: *State, allocator: std.mem.Allocator, work: Work) void {
        while (self.watchers.getPtr(work)) |watch| self.removeLocation(allocator, watch.first_location);
    }

    pub fn removeAt(self: *State, allocator: std.mem.Allocator, work: Work, shape: coverage.Shape) void {
        const location = self.locations.get(.{ .work = work, .shape = shape }) orelse return;
        self.removeLocation(allocator, location);
    }

    fn removeLocation(self: *State, allocator: std.mem.Allocator, location: *Location) void {
        const work = location.key.work;
        const watch = self.watchers.getPtr(work).?;
        if (location.previous == null and location.next == null) {
            self.unlink(watch);
            _ = self.watchers.remove(work);
        } else {
            if (location.previous) |before| {
                before.next = location.next;
            } else watch.first_location = location.next.?;
            if (location.next) |after| {
                after.previous = location.previous;
            } else watch.last_location = location.previous.?;
        }
        var chunks = location.chunks;
        while (chunks.next()) |key| {
            const bucket = self.by_chunk.getPtr(key).?;
            const index = std.mem.indexOfScalar(*Location, bucket.items, location).?;
            _ = bucket.swapRemove(index);
            self.removeEmptyChunk(allocator, key);
        }
        _ = self.locations.remove(location.key);
        allocator.destroy(location);
    }

    fn removeEmptyChunk(self: *State, allocator: std.mem.Allocator, key: coverage.Cell) void {
        const bucket = self.by_chunk.getPtr(key) orelse return;
        if (bucket.items.len != 0) return;
        bucket.deinit(allocator);
        _ = self.by_chunk.remove(key);
    }

    pub fn changed(self: *State, world_size: coverage.Cell, source: coverage.Shape) void {
        self.changedNotify(world_size, source, {}, ignoreChange);
    }

    fn ignoreChange(_: void, _: Work, _: Operation) void {}

    pub fn changedNotify(self: *State, world_size: coverage.Cell, source: coverage.Shape, context: anytype, comptime notify: anytype) void {
        if (self.watchers.count() == 0) return;
        self.change_serial +%= 1;
        var chunks = source.nearbyChunks(world_size);
        while (chunks.next()) |key| {
            const bucket = self.by_chunk.get(key) orelse continue;
            for (bucket.items) |location| {
                if (location.last_change == self.change_serial or !source.covers(world_size[0], location.key.shape)) continue;
                location.last_change = self.change_serial;
                const work = location.key.work;
                if (location.pending) |job| notify(context, work, job.operation);
                const watch = self.watchers.getPtr(work).?;
                if (watch.queued) continue;
                watch.queued = true;
                watch.previous = self.last;
                if (self.last) |last| {
                    self.watchers.getPtr(last).?.next = work;
                } else self.first = work;
                self.last = work;
            }
        }
    }

    pub fn ready(self: *const State) bool {
        return self.first != null;
    }

    pub fn pop(self: *State) ?Work {
        const work = self.first orelse return null;
        self.unlink(self.watchers.getPtr(work).?);
        return work;
    }

    pub fn shortage(self: *const State, work: Work) ?payment.Shortage {
        const watch = self.watchers.get(work) orelse return null;
        return if (watch.first_location.pending) |job| job.shortage else null;
    }

    pub fn shortageAt(self: *const State, work: Work, shape: coverage.Shape) ?payment.Shortage {
        const location = self.locations.get(.{ .work = work, .shape = shape }) orelse return null;
        return if (location.pending) |job| job.shortage else null;
    }

    pub const PendingIterator = struct {
        location: ?*const Location,

        pub fn next(self: *PendingIterator) ?struct { shape: coverage.Shape, job: Pending } {
            while (self.location) |location| {
                self.location = location.next;
                if (location.pending) |job| return .{ .shape = location.key.shape, .job = job };
            }
            return null;
        }
    };

    pub fn pending(self: *const State, work: Work) PendingIterator {
        const watch = self.watchers.get(work) orelse return .{ .location = null };
        return .{ .location = watch.first_location };
    }

    /// Leave the spatial wake in place for sibling routes. Payment can clear
    /// the accepted operation's reason even if several routes share this shape.
    pub fn clearShortageAt(self: *State, work: Work, shape: coverage.Shape, operation: Operation) void {
        const location = self.locations.get(.{ .work = work, .shape = shape }) orelse return;
        const blocked = if (location.pending) |*pending_work| pending_work else return;
        if (std.meta.eql(blocked.operation, operation)) blocked.shortage = null;
    }

    fn unlink(self: *State, watch: *Watch) void {
        if (!watch.queued) return;
        if (watch.previous) |before| {
            self.watchers.getPtr(before).?.next = watch.next;
        } else self.first = watch.next;
        if (watch.next) |after| {
            self.watchers.getPtr(after).?.previous = watch.previous;
        } else self.last = watch.previous;
        watch.queued = false;
        watch.previous = null;
        watch.next = null;
    }
};

test "local food wakeups use exact coverage and coalesce changes by job lifetime" {
    const allocator = std.testing.allocator;
    const size: coverage.Cell = .{ 256, 160, 128 };
    const quarry: Work = .{ .object = .{ .world_session = 1, .kind = .quarry, .id = 1, .lifetime = 1 }, .kind = .quarry };
    const bench: Work = .{ .object = .{ .world_session = 1, .kind = .workbench, .id = 1, .lifetime = 1 }, .kind = .workbench_batch };
    const freight: Work = .{ .object = bench.object, .kind = .workbench_outbound };
    const reason: payment.Shortage = .{ .cost = .{ .labor = 30, .delivery = 40 }, .available = 55 };
    const route: Route = .{ .warehouse = .{ .world_session = 1, .kind = .warehouse, .id = 1, .lifetime = 1 }, .material = .crushed_stone };
    const job: Pending = .{ .shortage = reason, .operation = .{ .quarry = .{ .cell = .{ 2, 31, 64 }, .route = route } } };

    var state: State = .{};
    defer state.deinit(allocator);
    try state.set(allocator, size, quarry, .quarry(.{ .min = .{ 243, 31, 63 }, .size = .{ 20, 4, 2 } }), job);
    try state.set(allocator, size, bench, .point(.{ 67, 34, 64 }), null);
    try state.set(allocator, size, freight, .point(.{ 65, 34, 64 }), null);
    try std.testing.expectEqual(reason, state.shortage(quarry));

    state.changed(size, .point(.{ 6, 34, 64 }));
    state.changed(size, .point(.{ 5, 34, 64 }));
    try std.testing.expect(state.ready());
    state.remove(allocator, freight);
    try std.testing.expectEqual(quarry, state.pop().?);
    try std.testing.expect(!state.ready());

    state.remove(allocator, quarry);
    try state.set(allocator, size, quarry, .point(.{ 96, 34, 64 }), job);
    state.changed(size, .point(.{ 6, 34, 64 }));
    try std.testing.expectEqual(null, state.pop());
    state.changed(size, .point(.{ 67, 34, 64 }));
    try std.testing.expect(state.pop() != null);
    try std.testing.expect(state.pop() != null);
    try std.testing.expectEqual(null, state.pop());
}

test "one food turn retains independent pickup locations across replenishment and success" {
    const allocator = std.testing.allocator;
    const size: coverage.Cell = .{ 384, 160, 128 };
    const site: Work = .{ .object = .{ .world_session = 1, .kind = .construction, .id = 1, .lifetime = 1 }, .kind = .construction };
    const west: coverage.Shape = .point(.{ 5, 50, 50 });
    const east: coverage.Shape = .point(.{ 160, 50, 50 });
    const west_reason: payment.Shortage = .{ .cost = .{ .labor = 20, .delivery = 40 }, .available = 30 };
    const east_reason: payment.Shortage = .{ .cost = .{ .labor = 20, .delivery = 70 }, .available = 50 };
    const west_route: Route = .{ .warehouse = .{ .world_session = 1, .kind = .warehouse, .id = 1, .lifetime = 1 }, .material = .stone };
    const east_route: Route = .{ .warehouse = .{ .world_session = 1, .kind = .warehouse, .id = 2, .lifetime = 2 }, .material = .stone };

    var state: State = .{};
    defer state.deinit(allocator);
    try state.set(allocator, size, site, west, .{ .shortage = west_reason, .operation = .{ .construction = .{ .cell = .{ 60, 50, 50 }, .index = 0, .route = west_route } } });
    try state.set(allocator, size, site, east, .{ .shortage = east_reason, .operation = .{ .construction = .{ .cell = .{ 61, 50, 50 }, .index = 1, .route = east_route } } });
    try std.testing.expectEqual(west_reason, state.shortage(site));
    try std.testing.expectEqual(east_reason, state.shortageAt(site, east));

    state.changed(size, west);
    state.changed(size, east);
    try std.testing.expectEqual(site, state.pop().?);
    try std.testing.expect(!state.ready());

    state.removeAt(allocator, site, west);
    try std.testing.expectEqual(east_reason, state.shortage(site));
    state.changed(size, west);
    try std.testing.expect(!state.ready());
    state.changed(size, east);
    try std.testing.expectEqual(site, state.pop().?);
    state.remove(allocator, site);
    try std.testing.expectEqual(0, state.locations.count());
    try std.testing.expectEqual(0, state.by_chunk.count());
}
