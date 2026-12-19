//! Complete gatherer cuts from terrain subscriptions, including surface-only chunks.
const std = @import("std");
const Snapshot = @import("gatherer_stream.zig").Snapshot;
const ChunkId = @import("consts.zig").ChunkId;
const transformations = @import("block_transformations.zig");

const Chunk = struct {
    subscription_id: u64,
    revision: u64,
    snapshots: []Snapshot,
};

pub const Cache = struct {
    chunks: std.AutoHashMapUnmanaged(ChunkId, Chunk) = .empty,
    claim_revision: u64 = 0,

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        var chunks = self.chunks.valueIterator();
        while (chunks.next()) |chunk| allocator.free(chunk.snapshots);
        self.chunks.deinit(allocator);
    }

    /// Accepts ownership of snapshots when successful. An empty cut retires every
    /// previous basket in this chunk. A late packet cannot revive its lifetime.
    pub fn install(self: *Cache, allocator: std.mem.Allocator, id: ChunkId, token: u64, revision: u64, snapshots: []Snapshot) !bool {
        const previous = self.chunks.get(id);
        if (previous) |old| {
            if (revision < old.revision or (revision == old.revision and token == old.subscription_id)) return false;
        }
        std.mem.sort(Snapshot, snapshots, {}, less);
        try self.chunks.put(allocator, id, .{ .subscription_id = token, .revision = revision, .snapshots = snapshots });
        if (!sameClaims(if (previous) |old| old.snapshots else &.{}, snapshots)) self.claim_revision +%= 1;
        if (previous) |old| allocator.free(old.snapshots);
        return true;
    }

    pub fn remove(self: *Cache, allocator: std.mem.Allocator, id: ChunkId) void {
        const removed = self.chunks.fetchRemove(id) orelse return;
        if (removed.value.snapshots.len != 0) self.claim_revision +%= 1;
        allocator.free(removed.value.snapshots);
    }

    pub fn revisionAt(self: *const Cache, id: ChunkId) u64 {
        return if (self.chunks.get(id)) |chunk| chunk.revision else 0;
    }

    pub fn at(self: *const Cache, id: ChunkId, local: [3]u5) ?Snapshot {
        const chunk = self.chunks.get(id) orelse return null;
        const index = std.sort.binarySearch(Snapshot, chunk.snapshots, transformations.index(local), struct {
            fn compare(key: transformations.BlockIndex, snapshot: Snapshot) std.math.Order {
                return std.math.order(key, localIndex(snapshot));
            }
        }.compare) orelse return null;
        return chunk.snapshots[index];
    }
};

fn localIndex(snapshot: Snapshot) transformations.BlockIndex {
    const position = snapshot.record.position;
    return transformations.index(.{ @truncate(position[0]), @truncate(position[1]), @truncate(position[2]) });
}

fn less(_: void, a: Snapshot, b: Snapshot) bool {
    return localIndex(a) < localIndex(b);
}

fn sameClaims(previous: []const Snapshot, next: []const Snapshot) bool {
    if (previous.len != next.len) return false;
    for (previous, next) |a, b| {
        if (!std.meta.eql(a.record.position, b.record.position) or !std.meta.eql(a.identity, b.identity)) return false;
    }
    return true;
}
