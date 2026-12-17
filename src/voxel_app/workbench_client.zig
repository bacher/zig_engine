//! Local workbench records. Chunk subscriptions discover benches and carry a
//! complete authoritative view of each bench they reference.
const std = @import("std");
const engine = @import("engine");
const registration = @import("workbench_registration.zig");
const stream = @import("workbench_stream.zig");
const ChunkId = @import("consts.zig").ChunkId;
const Identity = registration.Identity;
const Layout = engine.WorldLayout;
const BlockType = engine.voxel_chunk.BlockType;

pub const Target = struct {
    identity: Identity,
    record: registration.Record,
    buffer: ?stream.Buffer = null,
    material: ?BlockType = null,
};

pub const Occupancy = union(enum) {
    unowned,
    empty,
    member: Target,
    pallet: Target,
    cargo: Target,

    pub fn target(self: Occupancy) ?Target {
        return switch (self) {
            .member, .pallet, .cargo => |value| value,
            .unowned, .empty => null,
        };
    }
};

pub const Entry = struct {
    snapshot: stream.Snapshot,
    references: usize = 0,
    retired: bool = false,
    visual_queued: bool = false,
};

const Chunk = struct {
    subscription_id: u64,
    revision: u64,
    identities: []const Identity,
};

pub const Cache = struct {
    world_session: u64 = 0,
    revision: u64 = 0,
    chunks: std.AutoHashMapUnmanaged(ChunkId, Chunk) = .empty,
    objects: std.AutoHashMapUnmanaged(Identity, Entry) = .empty,
    visual_changes: std.ArrayList(Identity) = .empty,

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        var iterator = self.chunks.valueIterator();
        while (iterator.next()) |chunk| allocator.free(chunk.identities);
        self.chunks.deinit(allocator);
        self.objects.deinit(allocator);
        self.visual_changes.deinit(allocator);
        self.* = .{};
    }

    pub fn acceptSession(self: *Cache, session: u64) bool {
        if (session == 0) return false;
        if (self.world_session == 0) self.world_session = session;
        return self.world_session == session;
    }

    fn queueVisual(self: *Cache, entry: *Entry) void {
        if (entry.visual_queued) return;
        self.visual_changes.appendAssumeCapacity(entry.snapshot.identity);
        entry.visual_queued = true;
    }

    pub fn visualApplied(self: *Cache, index: usize) void {
        const identity = self.visual_changes.swapRemove(index);
        const entry = self.objects.getPtr(identity).?;
        if (entry.references == 0) {
            _ = self.objects.remove(identity);
        } else entry.visual_queued = false;
    }

    fn retireEntry(self: *Cache, entry: *Entry, revision: u64) bool {
        if (revision < entry.snapshot.revision) return false;
        entry.snapshot.revision = revision;
        if (entry.retired) return false;
        entry.retired = true;
        self.revision +%= 1;
        self.queueVisual(entry);
        return true;
    }

    pub fn retire(self: *Cache, identity: Identity, revision: u64) bool {
        return self.retireEntry(self.objects.getPtr(identity) orelse return false, revision);
    }

    pub fn acceptResult(self: *Cache, value: stream.Snapshot) bool {
        const entry = self.objects.getPtr(value.identity) orelse return false;
        if (entry.references == 0 or entry.retired or value.revision <= entry.snapshot.revision or
            value.identity.id != value.record.id or !value.record.registered() or !value.record.production.valid() or
            !std.meta.eql(entry.snapshot.record.geometry, value.record.geometry)) return false;
        const previous = entry.snapshot.record.production;
        const next = value.record.production;
        entry.snapshot = value;
        if (!std.meta.eql(previous.input, next.input) or !std.meta.eql(previous.output, next.output)) self.queueVisual(entry);
        return true;
    }

    fn lessThan(_: void, a: Identity, b: Identity) bool {
        return a.id < b.id;
    }

    fn contains(identities: []const Identity, identity: Identity) bool {
        const Order = struct {
            fn compare(needle: Identity, candidate: Identity) std.math.Order {
                return std.math.order(needle.id, candidate.id);
            }
        };
        return std.sort.binarySearch(Identity, identities, identity, Order.compare) != null;
    }

    pub fn installChunk(self: *Cache, allocator: std.mem.Allocator, layout: *const Layout, id: ChunkId, token: u64, revision: u64, snapshots: []const stream.Snapshot) !bool {
        const old = self.chunks.get(id);
        if (old) |chunk| {
            if (token < chunk.subscription_id or revision < chunk.revision) return false;
            if (token == chunk.subscription_id and revision == chunk.revision) return false;
        }
        const identities = try allocator.alloc(Identity, snapshots.len);
        errdefer allocator.free(identities);
        var additional: u32 = 0;
        for (snapshots, identities) |value, *identity| {
            if (self.world_session == 0 or value.identity.world_session != self.world_session or value.identity.id == 0 or
                value.identity.id != value.record.id or value.revision > revision or !value.record.registered() or
                value.record.geometry.bounds(layout) == null or !value.record.production.valid()) return error.InvalidWorkbenchSnapshot;
            identity.* = value.identity;
            if (self.objects.get(value.identity)) |entry| {
                if (!std.meta.eql(entry.snapshot.record.geometry, value.record.geometry)) return error.InvalidWorkbenchSnapshot;
            } else additional += 1;
        }
        std.mem.sort(Identity, identities, {}, lessThan);
        var index: usize = 1;
        while (index < identities.len) : (index += 1)
            if (identities[index - 1].id == identities[index].id) return error.InvalidWorkbenchSnapshot;
        try self.chunks.ensureUnusedCapacity(allocator, @intFromBool(old == null));
        try self.objects.ensureUnusedCapacity(allocator, additional);
        try self.visual_changes.ensureTotalCapacity(allocator, @as(usize, self.objects.count()) + additional);
        self.chunks.putAssumeCapacity(id, .{ .subscription_id = token, .revision = revision, .identities = identities });

        var changed = false;
        var claim_changed = false;
        for (snapshots) |value| {
            const slot = self.objects.getOrPutAssumeCapacity(value.identity);
            if (!slot.found_existing) slot.value_ptr.* = .{ .snapshot = value };
            const entry = slot.value_ptr;
            if (entry.references == 0 and !entry.retired) self.queueVisual(entry);
            entry.references += 1;
            claim_changed = claim_changed or old == null or !contains(old.?.identities, value.identity);
            changed = self.acceptResult(value) or changed;
        }
        if (old) |chunk| {
            for (chunk.identities) |identity| {
                const entry = self.objects.getPtr(identity).?;
                entry.references -= 1;
                // Registration geometry is fixed. A newer authoritative cut
                // removing a referenced owner removes it across all its chunks.
                if (!contains(identities, identity)) {
                    claim_changed = true;
                    _ = self.retireEntry(entry, revision);
                }
                if (entry.references == 0) self.queueVisual(entry);
            }
            allocator.free(chunk.identities);
        }
        if (claim_changed) self.revision +%= 1;
        return changed or claim_changed;
    }

    pub fn removeChunk(self: *Cache, allocator: std.mem.Allocator, id: ChunkId) void {
        const old = self.chunks.fetchRemove(id) orelse return;
        for (old.value.identities) |identity| {
            const entry = self.objects.getPtr(identity).?;
            entry.references -= 1;
            if (entry.references == 0) self.queueVisual(entry);
        }
        if (old.value.identities.len != 0) self.revision +%= 1;
        allocator.free(old.value.identities);
    }

    pub fn snapshot(self: *const Cache, identity: Identity) ?stream.Snapshot {
        const entry = self.objects.get(identity) orelse return null;
        return if (entry.references != 0 and !entry.retired) entry.snapshot else null;
    }

    pub fn record(self: *const Cache, identity: Identity) ?registration.Record {
        return (self.snapshot(identity) orelse return null).record;
    }

    pub fn chunkIdentities(self: *const Cache, id: ChunkId) []const Identity {
        return if (self.chunks.get(id)) |chunk| chunk.identities else &.{};
    }

    pub fn occupancy(self: *const Cache, layout: *const Layout, id: ChunkId, cell: registration.Cell) Occupancy {
        var result: Occupancy = .unowned;
        for (self.chunkIdentities(id)) |identity| {
            const value = self.record(identity) orelse continue;
            const hit = stream.targetAt(layout, value, cell) orelse {
                if (value.geometry.requirement(layout.size_in_blocks[0], cell) != null) result = .empty;
                continue;
            };
            var target: Target = .{ .identity = identity, .record = value };
            const index = switch (hit) {
                .member => return .{ .member = target },
                .input => |index| index,
                .output => |index| index,
            };
            target.buffer = if (hit == .input) .input else .output;
            const buffer = if (hit == .input) value.production.input else value.production.output;
            if (index >= buffer.len) return .{ .pallet = target };
            target.material = buffer.items()[index];
            return .{ .cargo = target };
        }
        return result;
    }

    pub fn blocksMutation(self: *const Cache, id: ChunkId, width: u32, cell: registration.Cell, replacement: BlockType) bool {
        for (self.chunkIdentities(id)) |identity| {
            const value = self.record(identity) orelse continue;
            const requirement = value.geometry.requirement(width, cell) orelse continue;
            if (!requirement.matches(replacement)) return true;
        }
        return false;
    }
};
