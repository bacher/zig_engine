//! The simulation owns stock and lifetimes. Chunk memberships index the current
//! cargo and floor claims, including claims in chunks without a terrain image.
const std = @import("std");
const pile = @import("log_pile.zig");
const chunk_size = @import("warehouse_layout.zig").chunk_size;

pub const Id = u64;
pub const Chunk = [3]u32;

pub const Chunks = struct {
    // Two cardinally adjacent columns, each crossing at most one Z face.
    coords: [4]Chunk = undefined,
    len: u8 = 0,

    pub fn items(self: *const Chunks) []const Chunk {
        return self.coords[0..self.len];
    }

    fn contains(self: *const Chunks, chunk: Chunk) bool {
        for (self.items()) |other| if (std.meta.eql(other, chunk)) return true;
        return false;
    }

    fn add(self: *Chunks, cell: pile.Cell) void {
        const chunk = cellChunk(cell);
        if (self.contains(chunk)) return;
        self.coords[self.len] = chunk;
        self.len += 1;
    }
};

pub const Change = struct {
    /// Stock after the commit. Zero denotes retirement.
    record: pile.Record,
    /// All chunks whose pile projection needs refreshing, including release.
    chunks: Chunks,
    withdrawal: ?pile.Withdrawal = null,
};

const Insertion = struct { record: pile.Record, chunks: Chunks };

pub const State = struct {
    world_size: pile.Cell = .{ 0, 0, 0 },
    records: std.AutoHashMapUnmanaged(Id, pile.Record) = .empty,
    by_chunk: std.AutoHashMapUnmanaged(Chunk, std.ArrayList(Id)) = .empty,
    /// One key per live column. Height is derived from the owning record.
    by_support: std.AutoHashMapUnmanaged(pile.Cell, Id) = .empty,
    next_id: Id = 1,
    revision: u64 = 0,
    insertion: ?Insertion = null,

    pub fn init(world_size: pile.Cell) State {
        return .{ .world_size = world_size };
    }

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var buckets = self.by_chunk.valueIterator();
        while (buckets.next()) |bucket| bucket.deinit(allocator);
        self.by_chunk.deinit(allocator);
        self.by_support.deinit(allocator);
        self.records.deinit(allocator);
        self.* = .{};
    }

    pub fn get(self: *const State, id: Id) ?pile.Record {
        return self.records.get(id);
    }

    /// The returned borrow lasts until the next mutation of this state.
    pub fn inChunk(self: *const State, chunk: Chunk) []const Id {
        return if (self.by_chunk.get(chunk)) |bucket| bucket.items else &.{};
    }

    pub fn occupiedAt(self: *const State, cell: pile.Cell) ?pile.Instance {
        if (self.by_support.count() == 0) return null;
        var below = cell;
        const limit = cell[2] -| pile.levels;
        while (below[2] > limit) {
            below[2] -= 1;
            if (self.by_support.get(below)) |id| {
                const record = self.get(id).?;
                return if (record.occupies(self.world_size, cell)) record.identity else null;
            }
        }
        return null;
    }

    pub fn protectedSupportAt(self: *const State, cell: pile.Cell) ?pile.Instance {
        const id = self.by_support.get(cell) orelse return null;
        return self.get(id).?.identity;
    }

    pub fn claims(self: *const State, cell: pile.Cell) bool {
        return self.protectedSupportAt(cell) != null or self.occupiedAt(cell) != null;
    }

    pub fn intersects(self: *const State, bounds: @import("extraction_zone.zig").Bounds) bool {
        if (self.records.count() == 0) return false;
        var chunks = bounds.chunks(self.world_size);
        while (chunks.next()) |chunk| {
            for (self.inChunk(chunk)) |id| {
                if (self.get(id).?.intersectsClaims(self.world_size, bounds)) return true;
            }
        }
        return false;
    }

    /// Reserve the index and record before a surrounding felling commit. The
    /// owner must commit or cancel this reservation in the same mutation turn.
    /// Until commit the new record is invisible and its ID remains unspent.
    pub fn prepareInsert(self: *State, allocator: std.mem.Allocator, record: pile.Record) !void {
        if (self.next_id == std.math.maxInt(Id)) return error.PileIdExhausted;
        if (record.identity.lifetime != self.next_id) return error.StalePile;
        try record.validateInitial(self.world_size);
        try self.reserve(allocator, record);
    }

    pub fn cancelInsert(self: *State, allocator: std.mem.Allocator) void {
        const pending = self.insertion orelse return;
        for (pending.chunks.items()) |chunk| self.removeEmptyBucket(allocator, chunk);
        self.insertion = null;
    }

    pub fn commitInsert(self: *State) Change {
        const pending = self.insertion.?;
        const id = pending.record.identity.lifetime;
        self.records.putAssumeCapacityNoClobber(id, pending.record);
        for (columns(self.world_size, pending.record)) |maybe_column| {
            const column = maybe_column orelse continue;
            self.by_support.putAssumeCapacityNoClobber(column.supportCell(), id);
        }
        for (pending.chunks.items()) |chunk| self.by_chunk.getPtr(chunk).?.appendAssumeCapacity(id);
        self.next_id = id + 1;
        self.revision +%= 1;
        self.insertion = null;
        return .{ .record = pending.record, .chunks = pending.chunks };
    }

    /// Rebuild a detached restoration in strictly increasing ID order, then
    /// advance the lifetime counter past any already retired IDs.
    pub fn restoreRecord(self: *State, allocator: std.mem.Allocator, record: pile.Record, now_ms: u64) !void {
        const id = record.identity.lifetime;
        if (id < self.next_id or id == std.math.maxInt(Id)) return error.InvalidPileLifetime;
        try record.validate(self.world_size, now_ms);
        try self.reserve(allocator, record);
        _ = self.commitInsert();
    }

    pub fn restoreNextId(self: *State, next_id: Id) !void {
        if (self.insertion != null) return error.PileInsertPending;
        if (next_id < self.next_id) return error.InvalidPileLifetime;
        self.next_id = next_id;
    }

    fn reserve(self: *State, allocator: std.mem.Allocator, record: pile.Record) !void {
        if (self.insertion != null) return error.PileInsertPending;
        const chunks = claimsInChunks(self.world_size, record);
        var new_columns: u8 = 0;
        for (columns(self.world_size, record)) |maybe_column| {
            const column = maybe_column orelse continue;
            var cell = column.supportCell();
            while (cell[2] < column.base[2] + column.height) : (cell[2] += 1) {
                if (self.by_support.contains(cell) or self.occupiedAt(cell) != null) return error.ConflictingPileClaim;
            }
            new_columns += 1;
        }
        try self.records.ensureUnusedCapacity(allocator, 1);
        try self.by_support.ensureUnusedCapacity(allocator, new_columns);
        var missing: u8 = 0;
        for (chunks.items()) |chunk| missing += @intFromBool(!self.by_chunk.contains(chunk));
        try self.by_chunk.ensureUnusedCapacity(allocator, missing);
        self.insertion = .{ .record = record, .chunks = chunks };
        errdefer self.cancelInsert(allocator);
        for (chunks.items()) |chunk| {
            const entry = self.by_chunk.getOrPutAssumeCapacity(chunk);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.ensureUnusedCapacity(allocator, 1);
        }
    }

    pub fn prepareTake(self: *const State, expected: pile.Instance, kind: pile.Take) !Change {
        if (self.insertion != null) return error.PileInsertPending;
        var record = self.get(expected.lifetime) orelse return error.StalePile;
        const before = claimsInChunks(self.world_size, record);
        const withdrawal = try record.take(self.world_size, expected, kind);
        return .{ .record = record, .chunks = before, .withdrawal = withdrawal };
    }

    /// Call on the same executor turn as prepareTake, with no intervening pile mutation.
    pub fn commitTake(self: *State, allocator: std.mem.Allocator, change: Change) void {
        const expected = change.record.identity;
        const prior = self.records.getPtr(expected.lifetime).?;
        std.debug.assert(prior.identity.eql(expected) and prior.stock == change.record.stock + 1);
        const withdrawal = change.withdrawal.?;
        if (withdrawal.released_support) |cell| {
            const removed = self.by_support.fetchRemove(cell).?;
            std.debug.assert(removed.value == expected.lifetime);
        }
        const after = claimsInChunks(self.world_size, change.record);
        for (change.chunks.items()) |chunk| {
            if (after.contains(chunk)) continue;
            const ids = self.by_chunk.getPtr(chunk).?;
            const index = std.mem.indexOfScalar(Id, ids.items, expected.lifetime).?;
            _ = ids.swapRemove(index);
            self.removeEmptyBucket(allocator, chunk);
        }
        if (withdrawal.retired) {
            const removed = self.records.remove(expected.lifetime);
            std.debug.assert(removed);
        } else {
            prior.* = change.record;
        }
        self.revision +%= 1;
    }

    fn take(self: *State, allocator: std.mem.Allocator, expected: pile.Instance, kind: pile.Take) !Change {
        const change = try self.prepareTake(expected, kind);
        self.commitTake(allocator, change);
        return change;
    }

    fn removeEmptyBucket(self: *State, allocator: std.mem.Allocator, chunk: Chunk) void {
        const bucket = self.by_chunk.getPtr(chunk) orelse return;
        if (bucket.items.len != 0) return;
        bucket.deinit(allocator);
        _ = self.by_chunk.remove(chunk);
    }
};

fn cellChunk(cell: pile.Cell) Chunk {
    return .{ cell[0] / chunk_size, cell[1] / chunk_size, cell[2] / chunk_size };
}

fn claimsInChunks(world_size: pile.Cell, record: pile.Record) Chunks {
    var chunks: Chunks = .{};
    for (columns(world_size, record)) |column| {
        const occupied = column orelse continue;
        chunks.add(occupied.supportCell());
        chunks.add(.{ occupied.base[0], occupied.base[1], occupied.base[2] + occupied.height - 1 });
    }
    return chunks;
}

fn columns(world_size: pile.Cell, record: pile.Record) [2]?pile.Column {
    return .{ record.occupiedColumn(world_size, .root), record.occupiedColumn(world_size, .neighbor) };
}

const test_size: pile.Cell = .{ 128, 128, 128 };
const test_split: pile.Record = .{
    .identity = .{ .root = .{ 0, 31, 32 }, .lifetime = 1 },
    .neighbor = .west,
    .root_height = 5,
    .stock = 10,
};

test "log pile state indexes cargo and floors across the X seam and Z faces" {
    const a = std.testing.allocator;
    var state = State.init(test_size);
    defer state.deinit(a);
    try state.prepareInsert(a, test_split);
    try std.testing.expectEqual(1, state.next_id);
    try std.testing.expectEqual(null, state.get(1));
    try std.testing.expectEqual(null, state.occupiedAt(test_split.identity.root));
    state.cancelInsert(a);
    try std.testing.expectEqual(0, state.by_chunk.count());

    try state.prepareInsert(a, test_split);
    try std.testing.expectEqual(4, state.commitInsert().chunks.len);
    const root = test_split.identity.root;
    const west: pile.Cell = .{ 127, root[1], root[2] };
    for ([_]pile.Cell{ root, west }) |column| {
        try std.testing.expectEqualSlices(Id, &.{1}, state.inChunk(cellChunk(column)));
        try std.testing.expectEqualSlices(Id, &.{1}, state.inChunk(cellChunk(.{ column[0], column[1], column[2] - 1 })));
        try std.testing.expectEqual(test_split.identity, state.occupiedAt(column).?);
        try std.testing.expectEqual(test_split.identity, state.protectedSupportAt(.{ column[0], column[1], column[2] - 1 }).?);
    }

    var conflict: pile.Record = .{ .identity = .{ .root = west, .lifetime = 2 }, .root_height = 2, .stock = 2 };
    try std.testing.expectError(error.ConflictingPileClaim, state.prepareInsert(a, conflict));
    conflict.identity.root[2] += 5; // Only the new floor overlaps cargo.
    try std.testing.expectError(error.ConflictingPileClaim, state.prepareInsert(a, conflict));
    try std.testing.expectEqual(2, state.next_id);
    const first = try state.take(a, test_split.identity, .{ .automatic = 200 });
    try std.testing.expectEqual(1200, first.record.next_dispatch_ms);
    try std.testing.expectEqual(9, first.record.stock);
    try std.testing.expectEqual(null, state.occupiedAt(first.withdrawal.?.vacated_slot));
    try std.testing.expectError(error.DispatchCooldown, state.take(a, test_split.identity, .{ .automatic = 1199 }));
    for (0..3) |_| _ = try state.take(a, test_split.identity, .manual);
    const last_west = try state.take(a, test_split.identity, .manual);
    try std.testing.expectEqual(west, last_west.withdrawal.?.vacated_slot);
    try std.testing.expectEqual(.{ west[0], west[1], west[2] - 1 }, last_west.withdrawal.?.released_support.?);
    try std.testing.expectEqual(null, state.occupiedAt(west));
    try std.testing.expectEqual(null, state.protectedSupportAt(last_west.withdrawal.?.released_support.?));
    try std.testing.expectEqual(0, state.inChunk(.{ 3, 0, 0 }).len);
    try std.testing.expectEqual(0, state.inChunk(.{ 3, 0, 1 }).len);
    try std.testing.expectEqual(5, state.get(1).?.stock);
    try std.testing.expectEqual(1200, state.get(1).?.next_dispatch_ms);

    var retire: Change = undefined;
    for (0..5) |_| retire = try state.take(a, test_split.identity, .manual);
    try std.testing.expect(retire.withdrawal.?.retired);
    try std.testing.expectEqual(0, state.by_chunk.count());
    try std.testing.expectEqual(null, state.get(1));
    var replacement = test_split;
    replacement.identity.lifetime = state.next_id;
    try state.prepareInsert(a, replacement);
    _ = state.commitInsert();
    try std.testing.expectError(error.StalePile, state.take(a, test_split.identity, .manual));
    try std.testing.expectEqual(replacement, state.get(2).?);
}

test "log pile reservation cleans up after every allocation failure" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var state = State.init(test_size);
            defer state.deinit(allocator);
            state.prepareInsert(allocator, test_split) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(1, state.next_id);
                try std.testing.expectEqual(0, state.records.count());
                try std.testing.expectEqual(0, state.by_chunk.count());
                try std.testing.expectEqual(0, state.by_support.count());
                try std.testing.expectEqual(null, state.insertion);
                return err;
            };
            _ = state.commitInsert();
            try std.testing.expectEqual(test_split, state.get(1).?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}
