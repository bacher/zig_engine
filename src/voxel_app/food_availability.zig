//! Local wakeups for the payment locations of ready work. Multiple changes
//! coalesce while a wake is pending, and committing a stock change allocates
//! nothing. The service decides how many pending objects to revisit per turn.
const std = @import("std");
const coverage = @import("food_coverage.zig");
const payment = @import("food_payment.zig");
const zones = @import("extraction_zone.zig");
const Identity = @import("construction_state.zig").Identity;

pub const Work = struct {
    pub const Kind = enum {
        quarry,
        construction,
        warehouse_haul,
        workbench_batch,
        workbench_inbound,
        workbench_outbound,
        food_freight,
    };

    object: Identity,
    kind: Kind,
};

const Watch = struct {
    shape: coverage.Shape,
    chunks: zones.ChunkIterator,
    shortage: ?payment.Shortage,
    queued: bool = false,
    previous: ?Work = null,
    next: ?Work = null,
};

pub const State = struct {
    watchers: std.AutoHashMapUnmanaged(Work, Watch) = .empty,
    by_chunk: std.AutoHashMapUnmanaged(coverage.Cell, std.ArrayList(Work)) = .empty,
    first: ?Work = null,
    last: ?Work = null,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var buckets = self.by_chunk.valueIterator();
        while (buckets.next()) |bucket| bucket.deinit(allocator);
        self.by_chunk.deinit(allocator);
        self.watchers.deinit(allocator);
        self.* = .{};
    }

    pub fn estimatedOwnedBytes(self: *const State) usize {
        var bytes = @as(usize, self.watchers.capacity()) * (@sizeOf(Work) + @sizeOf(Watch) + 1) +
            @as(usize, self.by_chunk.capacity()) * (@sizeOf(coverage.Cell) + @sizeOf(std.ArrayList(Work)) + 1);
        var buckets = self.by_chunk.valueIterator();
        while (buckets.next()) |bucket| bytes += bucket.capacity * @sizeOf(Work);
        return bytes;
    }

    pub fn set(self: *State, allocator: std.mem.Allocator, world_size: coverage.Cell, work: Work, shape: coverage.Shape, reason: ?payment.Shortage) !void {
        const existing = self.watchers.getPtr(work);
        if (existing) |watch| {
            if (std.meta.eql(watch.shape, shape)) {
                watch.shortage = reason;
                return;
            }
        } else try self.watchers.ensureUnusedCapacity(allocator, 1);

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

        chunks = touched;
        while (chunks.next()) |key| self.by_chunk.getPtr(key).?.appendAssumeCapacity(work);
        if (existing) |watch| {
            self.removeReferences(allocator, work, watch.chunks);
            watch.shape = shape;
            watch.chunks = touched;
            watch.shortage = reason;
        } else self.watchers.putAssumeCapacity(work, .{ .shape = shape, .chunks = touched, .shortage = reason });
    }

    pub fn remove(self: *State, allocator: std.mem.Allocator, work: Work) void {
        const watch = self.watchers.getPtr(work) orelse return;
        self.unlink(watch);
        self.removeReferences(allocator, work, watch.chunks);
        _ = self.watchers.remove(work);
    }

    fn removeReferences(self: *State, allocator: std.mem.Allocator, work: Work, touched: zones.ChunkIterator) void {
        var chunks = touched;
        while (chunks.next()) |key| {
            const bucket = self.by_chunk.getPtr(key).?;
            const index = for (bucket.items, 0..) |entry, index| {
                if (std.meta.eql(entry, work)) break index;
            } else unreachable;
            _ = bucket.swapRemove(index);
            self.removeEmptyChunk(allocator, key);
        }
    }

    fn removeEmptyChunk(self: *State, allocator: std.mem.Allocator, key: coverage.Cell) void {
        const bucket = self.by_chunk.getPtr(key) orelse return;
        if (bucket.items.len != 0) return;
        bucket.deinit(allocator);
        _ = self.by_chunk.remove(key);
    }

    pub fn changed(self: *State, world_size: coverage.Cell, source: coverage.Shape) void {
        if (self.watchers.count() == 0) return;
        var chunks = source.nearbyChunks(world_size);
        while (chunks.next()) |key| {
            const bucket = self.by_chunk.get(key) orelse continue;
            for (bucket.items) |work| {
                const watch = self.watchers.getPtr(work).?;
                if (watch.queued or !source.covers(world_size[0], watch.shape)) continue;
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
        return watch.shortage;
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

    var state: State = .{};
    defer state.deinit(allocator);
    try state.set(allocator, size, quarry, .quarry(.{ .min = .{ 243, 31, 63 }, .size = .{ 20, 4, 2 } }), reason);
    try state.set(allocator, size, bench, .point(.{ 67, 34, 64 }), null);
    try state.set(allocator, size, freight, .point(.{ 65, 34, 64 }), null);
    try std.testing.expectEqual(reason, state.shortage(quarry));

    state.changed(size, .point(.{ 6, 34, 64 }));
    state.changed(size, .point(.{ 5, 34, 64 }));
    try std.testing.expect(state.ready());
    state.remove(allocator, freight);
    try std.testing.expectEqual(quarry, state.pop().?);
    try std.testing.expect(!state.ready());

    try state.set(allocator, size, quarry, .point(.{ 96, 34, 64 }), reason);
    state.changed(size, .point(.{ 6, 34, 64 }));
    try std.testing.expectEqual(null, state.pop());
    state.changed(size, .point(.{ 67, 34, 64 }));
    try std.testing.expect(state.pop() != null);
    try std.testing.expect(state.pop() != null);
    try std.testing.expectEqual(null, state.pop());
}
