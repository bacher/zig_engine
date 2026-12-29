//! Single-owner durable store. Called only by a persistence worker; source chunk
//! references never enter this module. Output is bounded to one encoded record.
const std = @import("std");
pub const io = @import("io.zig");
const format = @import("format.zig");
const food = @import("../food.zig");
pub const blueprint_records = @import("blueprints.zig");
const deferred_work = @import("../deferred_world_work.zig");
const workbench_records = @import("workbenches.zig");
const gatherer_records = @import("gatherers.zig");
const pile_records = @import("log_piles.zig");
const cut_orders = @import("tree_cut_orders.zig");
const growth_records = @import("tree_growth.zig");
pub const warehouse_records = @import("warehouses.zig");
pub const zone_records = @import("extraction_zones.zig");
pub const Uuid = [16]u8;
pub const Digest = [32]u8;
pub const SnapshotIdentity = struct { sequence: u64, digest: Digest };
fn validSnapshotGlobalSize(len: usize, limits: Limits) bool {
    return len >= format.global_size and len <= @min(limits.max_tree_global_bytes, std.math.maxInt(u32));
}

fn validateGlobal(allocator: std.mem.Allocator, bytes: []const u8, dimensions: [3]u32, limits: Limits) !format.GlobalSimulation {
    const time = try format.decodeGlobal(bytes);
    const simulation = try format.globalSimulation(bytes);
    try validateGlobalSimulation(allocator, simulation, dimensions, time, limits, false);
    return simulation;
}

fn validateGlobalSimulation(allocator: std.mem.Allocator, simulation: format.GlobalSimulation, dimensions: [3]u32, time: format.WorldTime, limits: Limits, retain_simulation: bool) !void {
    try workbench_records.validate(simulation.workbenches, dimensions, time);
    var records: format.Reader = .{ .bytes = simulation.gatherer_records };
    var previous_id: u64 = 0;
    while (records.pos != records.bytes.len) {
        const record = try gatherer_records.read(&records, time);
        if (record.id <= previous_id or record.id >= simulation.next_gatherer or record.position[2] == 0) return error.InvalidGatherer;
        for (record.position, dimensions) |coordinate, dimension| {
            if (coordinate / 32 >= dimension) return error.InvalidGatherer;
        }
        previous_id = record.id;
    }
    if (simulation.piles.records.len != 0) try pile_records.validate(simulation.piles, try zoneWorldSize(dimensions), time);
    if (simulation.growth.records.len != 0) {
        const size = try zoneWorldSize(dimensions);
        if (retain_simulation) {
            try growth_records.validateRows(simulation.growth, size, time);
        } else try growth_records.validate(allocator, simulation.growth, size, time);
    }
    if (simulation.cuts.order_count != 0) {
        const size = try zoneWorldSize(dimensions);
        const budgets = limits.zones.zone_budgets;
        if (retain_simulation) {
            try cut_orders.validateRows(simulation.cuts, size, budgets, time, simulation.growth.next_id);
        } else try cut_orders.validate(allocator, simulation.cuts, size, budgets, time, simulation.growth.next_id);
    }
}

pub const Limits = struct { max_chunks: usize = 1_000_000, max_segments: usize = 128, max_players_bytes: usize = 16 * 1024 * 1024, max_tree_global_bytes: usize = 64 * 1024 * 1024, max_pending_work: usize = 4096, blueprints: blueprint_records.Limits = .{}, warehouses: warehouse_records.Limits = .{}, zones: zone_records.Limits = .{} };
pub const Initial = struct { world_uuid: Uuid, descriptor: []const u8, global: []const u8, players: []const u8, player_count: u64, chunks: []const []const u8 = &.{}, blueprints: []const u8 = &.{}, pending_work: []const u8 = &.{}, warehouses: []const u8 = &.{}, zones: []const u8 = &.{} };
const HeaderSize = 120;
const Location = struct { file: io.File, offset: u64, length: u32, revision: u64, food_expiry: ?food.Time = null };
const Segment = struct { name: [:0]u8, file: io.File, header: [120]u8, predecessor: SnapshotIdentity, end: u64, final: SnapshotIdentity, tail: bool = false, used: bool = false, established: bool = true };
pub const Phase = enum { ready, appending, committing, repair_required };
const Transaction = struct {
    sequence: u64,
    captured_tick: food.Tick,
    next_tree_lifetime: u64,
    global: []u8,
    players: []u8,
    player_count: u64,
    expected: u64,
    count: u64 = 0,
    start: u64,
    cursor: u64,
    hash: std.crypto.hash.Blake3,
    chunks: std.AutoHashMap(u32, Location),
    blueprint_changes: blueprint_records.Prepared,
    pending_work: []u8,
    warehouses: ?[]u8 = null,
    zones: ?zone_records.Prepared = null,
};
pub const Store = struct {
    allocator: std.mem.Allocator,
    directory: io.Directory,
    limits: Limits,
    world_uuid: Uuid,
    dimensions: [3]u32,
    descriptor: []u8,
    global: []u8,
    players: []u8,
    player_count: u64,
    blueprints: blueprint_records.State = .{ .allocator = std.heap.page_allocator },
    /// Canonical complete set belonging to the latest durable snapshot.
    pending_work: []u8 = &.{},
    warehouses: []u8 = &.{},
    zones: zone_records.Snapshot = .{},
    sequence: u64,
    digest: Digest,
    base: io.File,
    base_sequence: u64,
    index: std.AutoHashMap(u32, Location),
    segments: std.ArrayList(Segment) = .empty,
    active: ?usize = null,
    compaction_in_flight: bool = false,
    cancellation: ?*std.atomic.Value(bool) = null,
    phase: Phase = .ready,
    transaction: ?Transaction = null,
    pub fn create(a: std.mem.Allocator, path: [:0]const u8, initial: Initial, limits: Limits) !Store {
        return createWithFaults(a, path, initial, limits, null);
    }
    fn createWithFaults(a: std.mem.Allocator, path: [:0]const u8, initial: Initial, limits: Limits, faults: ?*io.Faults) !Store {
        var creation_path = try io.CreationPath.init(a, path, faults);
        defer creation_path.deinit();
        var dir = try creation_path.openDirectory();
        dir.faults = faults;
        errdefer dir.close();
        // Never invent a fresh anchor beside orphaned persistence evidence.
        // An empty precreated directory (including its stable lock) is allowed.
        for ([_][:0]const u8{ "world.base", "initial.tmp", "initial-chunks.tmp", "compact.tmp", "segment.pending" }) |name| {
            if (dir.exists(name)) return error.AlreadyExists;
        }
        const existing_segments = try dir.names(a, limits.max_segments);
        defer {
            for (existing_segments) |name| a.free(name);
            a.free(existing_segments);
        }
        if (existing_segments.len != 0) return error.AlreadyExists;
        const desc = try format.decodeDescriptor(initial.descriptor);
        const codec: format.ChunkCodec = .{ .dimensions = desc.dimensions };
        if (!validSnapshotGlobalSize(initial.global.len, limits)) return error.Capacity;
        const simulation = try validateGlobal(a, initial.global, desc.dimensions, limits);
        const captured_tick: food.Tick = .at(try format.decodeGlobal(initial.global));
        try format.validatePlayersAt(initial.players, initial.player_count, captured_tick);
        if (initial.players.len > limits.max_players_bytes) return error.Capacity;
        try deferred_work.validate(initial.pending_work, desc.dimensions, limits.max_pending_work);
        try validateWarehouses(a, initial.warehouses, desc.dimensions, limits.warehouses, initial.global);
        try validateZones(initial.zones, desc.dimensions, limits.zones);
        var blueprints = try blueprint_records.decodeState(a, initial.blueprints, desc.dimensions, limits.blueprints);
        errdefer blueprints.deinit();
        var hash = hasher("ZGW-INIT-1\x00");
        hash.update(&initial.world_uuid);
        hashInt(&hash, u32, format.current_write_version);
        hashInt(&hash, u64, 0);
        hashInt(&hash, u32, @intCast(initial.descriptor.len));
        hash.update(initial.descriptor);
        hashInt(&hash, u32, @intCast(initial.global.len));
        hash.update(initial.global);
        hashInt(&hash, u64, initial.player_count);
        hashInt(&hash, u64, initial.players.len);
        hash.update(initial.players);
        hashInt(&hash, u64, initial.blueprints.len);
        hash.update(initial.blueprints);
        hashInt(&hash, u64, initial.pending_work.len);
        hash.update(initial.pending_work);
        hashInt(&hash, u64, initial.warehouses.len);
        hash.update(initial.warehouses);
        hashInt(&hash, u64, initial.zones.len);
        hash.update(initial.zones);
        hashInt(&hash, u64, initial.chunks.len);
        if (initial.chunks.len > limits.max_chunks) return error.Capacity;
        var last_id: ?u32 = null;
        for (initial.chunks) |bytes| {
            _ = try codec.validateSnapshot(initial.world_uuid, bytes, captured_tick, simulation.growth.next_id);
            const id = get(u32, bytes, 4);
            if (last_id != null and id <= last_id.?) return error.Corruption;
            last_id = id;
            hash.update(bytes);
        }
        var digest: Digest = undefined;
        hash.final(&digest);
        const descriptor = try a.dupe(u8, initial.descriptor);
        errdefer a.free(descriptor);
        const global = try a.dupe(u8, initial.global);
        errdefer a.free(global);
        const players = try a.dupe(u8, initial.players);
        errdefer a.free(players);
        var self: Store = .{ .allocator = a, .directory = dir, .limits = limits, .world_uuid = initial.world_uuid, .dimensions = desc.dimensions, .descriptor = descriptor, .global = global, .players = players, .player_count = initial.player_count, .sequence = 0, .digest = digest, .base = undefined, .base_sequence = 0, .index = std.AutoHashMap(u32, Location).init(a) };
        const pending_work = try a.dupe(u8, initial.pending_work);
        errdefer a.free(pending_work);
        self.pending_work = pending_work;
        self.warehouses = try a.dupe(u8, initial.warehouses);
        errdefer a.free(self.warehouses);
        self.zones = try zone_records.Snapshot.decode(a, initial.zones, try zoneWorldSize(desc.dimensions), limits.zones);
        errdefer self.zones.deinit();
        self.blueprints = blueprints;
        errdefer {
            self.index.deinit();
            for (self.segments.items) |segment| {
                segment.file.close();
                a.free(segment.name);
            }
            self.segments.deinit(a);
        }
        const candidate = try dir.file("initial.tmp", true);
        errdefer candidate.close();
        const source = try dir.file("initial-chunks.tmp", true);
        defer source.close();
        var source_offset: u64 = 0;
        for (initial.chunks) |bytes| {
            try source.write(bytes, source_offset);
            const expiry = try codec.validateSnapshot(initial.world_uuid, bytes, captured_tick, simulation.growth.next_id);
            try self.index.put(get(u32, bytes, 4), .{ .file = source, .offset = source_offset, .length = @intCast(bytes.len), .revision = get(u64, bytes, 8), .food_expiry = expiry });
            source_offset = try add(source_offset, bytes.len);
        }
        try self.writeBase(candidate);
        try candidate.sync();
        try dir.rename("initial.tmp", "world.base", true);
        try dir.sync(candidate);
        try creation_path.sync(candidate);
        self.base = candidate;
        var initial_index: u64 = 120 + descriptor.len + global.len;
        for (initial.chunks) |bytes| {
            var entry: [12]u8 = undefined;
            try candidate.read(&entry, initial_index);
            initial_index = try add(initial_index, 12);
            const location = self.index.getPtr(get(u32, bytes, 4)).?;
            location.file = candidate;
            location.offset = get(u64, &entry, 4);
        }
        try dir.remove("initial-chunks.tmp");
        try dir.sync(candidate);
        try self.newSegment();
        return self;
    }
    pub fn open(a: std.mem.Allocator, path: [:0]const u8, limits: Limits) !Store {
        var owned = false;
        const dir = try io.Directory.open(path);
        errdefer if (!owned) dir.close();
        const base = try dir.file("world.base", false);
        errdefer if (!owned) base.close();
        var header: [120]u8 = undefined;
        try base.read(&header, 0);
        const version = get(u32, &header, 8);
        if (!std.mem.eql(u8, header[0..8], "ZGWORLD\x00") or !format.supportsVersion(version) or get(u32, &header, 12) != 120) return error.UnsupportedFormat;
        const size = try base.size();
        if (get(u64, &header, 16) != size) return error.Corruption;
        try verifyFile(base, size, "ZGW-BASE-1\x00", null);
        const descriptor_len = get(u32, &header, 80);
        const global_len = get(u32, &header, 84);
        const chunk_count = get(u64, &header, 88);
        const player_count = get(u64, &header, 96);
        const player_len = get(u64, &header, 104);
        const chunk_len = get(u64, &header, 112);
        if (descriptor_len > format.maximum_descriptor_size or !validSnapshotGlobalSize(global_len, limits) or chunk_count > limits.max_chunks or player_len > limits.max_players_bytes) return error.Capacity;
        const index_start = try add(120, try add(descriptor_len, global_len));
        const player_start = try add(index_start, try mul(chunk_count, 12));
        const blueprint_start = try add(player_start, player_len);
        if (blueprint_start > size or size - blueprint_start < 8) return error.Corruption;
        var blueprint_prefix: [8]u8 = undefined;
        try base.read(&blueprint_prefix, blueprint_start);
        const blueprint_len = get(u64, &blueprint_prefix, 0);
        if (blueprint_len > limits.blueprints.max_state_bytes) return error.Capacity;
        const work_start = try add(try add(blueprint_start, 8), blueprint_len);
        if (work_start > size or size - work_start < 8) return error.Corruption;
        var work_prefix: [8]u8 = undefined;
        try base.read(&work_prefix, work_start);
        const work_len = get(u64, &work_prefix, 0);
        if (work_len > try deferred_work.encodedSize(limits.max_pending_work)) return error.Capacity;
        const warehouse_start = try add(try add(work_start, 8), work_len);
        if (warehouse_start > size or size - warehouse_start < 8) return error.Corruption;
        var warehouse_prefix: [8]u8 = undefined;
        try base.read(&warehouse_prefix, warehouse_start);
        const warehouse_len = get(u64, &warehouse_prefix, 0);
        if (warehouse_len > limits.warehouses.max_bytes) return error.Capacity;
        const zone_start = try add(try add(warehouse_start, 8), warehouse_len);
        if (zone_start > size or size - zone_start < 8) return error.Corruption;
        var zone_prefix: [8]u8 = undefined;
        try base.read(&zone_prefix, zone_start);
        const zone_len = get(u64, &zone_prefix, 0);
        if (zone_len > limits.zones.max_bytes) return error.Capacity;
        const chunk_start = try add(try add(zone_start, 8), zone_len);
        if (try add(try add(chunk_start, chunk_len), 32) != size) return error.Corruption;
        const descriptor = try readAlloc(a, base, 120, descriptor_len);
        errdefer if (!owned) a.free(descriptor);
        const desc = try format.decodeDescriptor(descriptor);
        const global = try readAlloc(a, base, 120 + descriptor_len, global_len);
        errdefer if (!owned) a.free(global);
        const simulation = try validateGlobal(a, global, desc.dimensions, limits);
        const players = try readAlloc(a, base, player_start, player_len);
        errdefer if (!owned) a.free(players);
        const captured_tick: food.Tick = .at(try format.decodeGlobal(global));
        try format.validatePlayersAt(players, player_count, captured_tick);
        var self: Store = .{ .allocator = a, .directory = dir, .limits = limits, .world_uuid = header[24..40].*, .dimensions = desc.dimensions, .descriptor = descriptor, .global = global, .players = players, .player_count = player_count, .sequence = get(u64, &header, 40), .digest = header[48..80].*, .base = base, .base_sequence = get(u64, &header, 40), .index = std.AutoHashMap(u32, Location).init(a) };
        owned = true;
        errdefer self.deinit();
        const blueprint_bytes = try readAlloc(a, base, blueprint_start + 8, blueprint_len);
        defer a.free(blueprint_bytes);
        self.blueprints = try blueprint_records.decodeState(a, blueprint_bytes, desc.dimensions, limits.blueprints);
        self.pending_work = try readAlloc(a, base, work_start + 8, work_len);
        try deferred_work.validate(self.pending_work, desc.dimensions, limits.max_pending_work);
        self.warehouses = try readAlloc(a, base, warehouse_start + 8, warehouse_len);
        try validateWarehouses(a, self.warehouses, desc.dimensions, limits.warehouses, self.global);
        var anchor = hasher("ZGW-INIT-1\x00");
        anchor.update(&self.world_uuid);
        hashInt(&anchor, u32, version);
        hashInt(&anchor, u64, 0);
        hashInt(&anchor, u32, descriptor_len);
        anchor.update(descriptor);
        hashInt(&anchor, u32, global_len);
        anchor.update(global);
        hashInt(&anchor, u64, player_count);
        hashInt(&anchor, u64, player_len);
        anchor.update(players);
        hashInt(&anchor, u64, blueprint_len);
        anchor.update(blueprint_bytes);
        hashInt(&anchor, u64, work_len);
        anchor.update(self.pending_work);
        hashInt(&anchor, u64, warehouse_len);
        anchor.update(self.warehouses);
        hashInt(&anchor, u64, zone_len);
        {
            // Decode owns its record buffers. Release the raw base image after
            // its final hash read, before replay and full compaction overlap it.
            const zone_bytes = try readAlloc(a, base, zone_start + 8, zone_len);
            defer a.free(zone_bytes);
            self.zones = try zone_records.Snapshot.decode(a, zone_bytes, try zoneWorldSize(desc.dimensions), limits.zones);
            anchor.update(zone_bytes);
        }
        hashInt(&anchor, u64, chunk_count);
        var cursor = chunk_start;
        var previous: ?u32 = null;
        var i: u64 = 0;
        while (i < chunk_count) : (i += 1) {
            var entry: [12]u8 = undefined;
            try base.read(&entry, index_start + i * 12);
            const id = get(u32, &entry, 0);
            if (previous != null and id <= previous.?) return error.Corruption;
            if (get(u64, &entry, 4) != cursor) return error.Corruption;
            var expiry: ?food.Time = null;
            const encoded = try self.record(base, cursor, size - 32, captured_tick, simulation.growth.next_id, &expiry);
            defer a.free(encoded);
            if (get(u32, encoded, 4) != id) return error.Corruption;
            if (self.sequence == 0) anchor.update(encoded);
            try self.index.put(id, .{ .file = base, .offset = cursor, .length = @intCast(encoded.len), .revision = get(u64, encoded, 8), .food_expiry = expiry });
            cursor = try add(cursor, encoded.len);
            previous = id;
        }
        if (cursor != size - 32) return error.Corruption;
        if (self.sequence == 0) {
            var expected: Digest = undefined;
            anchor.final(&expected);
            if (!std.mem.eql(u8, &expected, &self.digest)) return error.Corruption;
        }
        try self.recover();
        if (self.sequence != self.base_sequence or self.segments.items.len > 0) try self.compact();
        try self.newSegment();
        return self;
    }
    pub fn deinit(self: *Store) void {
        self.clearTransaction();
        for (self.segments.items) |s| {
            s.file.close();
            self.allocator.free(s.name);
        }
        self.segments.deinit(self.allocator);
        self.index.deinit();
        self.base.close();
        self.directory.close();
        self.allocator.free(self.descriptor);
        self.allocator.free(self.global);
        self.allocator.free(self.players);
        self.blueprints.deinit();
        self.allocator.free(self.pending_work);
        self.allocator.free(self.warehouses);
        self.zones.deinit();
        self.* = undefined;
    }
    pub fn snapshotCatalog(self: *const Store) !BaseCatalog {
        const file = try self.base.duplicate();
        errdefer file.close();
        var index = std.AutoHashMap(u32, Location).init(self.allocator);
        errdefer index.deinit();
        try index.ensureTotalCapacity(@intCast(self.index.count()));
        var it = self.index.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.file.fd == self.base.fd) {
                var location = entry.value_ptr.*;
                location.file = file;
                index.putAssumeCapacity(entry.key_ptr.*, location);
            }
        }
        return .{ .allocator = self.allocator, .file = file, .index = index, .world_uuid = self.world_uuid, .codec = self.chunkCodec(), .sequence = self.base_sequence };
    }

    pub fn chunkCodec(self: *const Store) format.ChunkCodec {
        return .{ .dimensions = self.dimensions };
    }
    pub fn setFaults(self: *Store, faults: ?*io.Faults) void {
        self.directory.faults = faults;
        self.base.faults = faults;
        for (self.segments.items) |*segment| segment.file.faults = faults;
        var it = self.index.valueIterator();
        while (it.next()) |location| location.file.faults = faults;
    }
    fn checkpoint(self: *Store) !void {
        if (self.cancellation) |flag| {
            if (flag.load(.acquire)) return error.Cancelled;
            try std.Thread.yield();
        }
    }
    pub fn readChunk(self: *Store, a: std.mem.Allocator, id: u32) !?[]u8 {
        const location = self.index.get(id) orelse return null;
        // Gameplay reads use only the installed generation. WAL-only versions stay resident.
        if (location.file.fd != self.base.fd) return error.NotInBase;
        const bytes = try readAlloc(a, location.file, location.offset, location.length);
        errdefer a.free(bytes);
        try self.chunkCodec().validate(self.world_uuid, bytes);
        if (get(u32, bytes, 4) != id or get(u64, bytes, 8) != location.revision) return error.Corruption;
        return bytes;
    }
    pub fn beginSnapshot(self: *Store, sequence: u64, global: []const u8, players: []const u8, player_count: u64, changed_count: u64) !void {
        return self.beginSnapshotWithBlueprints(sequence, global, players, player_count, changed_count, &.{});
    }
    pub fn beginSnapshotWithBlueprints(self: *Store, sequence: u64, global: []const u8, players: []const u8, player_count: u64, changed_count: u64, blueprint_changes: []const u8) !void {
        return self.beginSnapshotWithState(sequence, global, players, player_count, changed_count, blueprint_changes, self.pending_work);
    }
    /// Replaces the complete pending-work set in the same transaction as its terrain.
    /// Older wrappers retain the current set; callers pass an empty set here to clear it.
    pub fn beginSnapshotWithState(self: *Store, sequence: u64, global: []const u8, players: []const u8, player_count: u64, changed_count: u64, blueprint_changes: []const u8, pending_work: []const u8) !void {
        return self.beginSnapshotWithSimulation(sequence, global, players, player_count, changed_count, blueprint_changes, pending_work, null);
    }
    /// A null warehouse snapshot retains the prior complete state. An empty
    /// non-null slice explicitly replaces it with the empty initial state.
    pub fn beginSnapshotWithSimulation(self: *Store, sequence: u64, global: []const u8, players: []const u8, player_count: u64, changed_count: u64, blueprint_changes: []const u8, pending_work: []const u8, warehouses: ?[]const u8) !void {
        return self.beginSnapshotWithZones(sequence, global, players, player_count, changed_count, blueprint_changes, pending_work, warehouses, null);
    }

    fn validateRetainedFoodFreight(self: *const Store, capture: warehouse_records.FoodCapture) !void {
        if (!warehouse_records.hasFoodFreight(self.warehouses)) return;
        const previous_time = try format.decodeGlobal(self.global);
        if (food.Time.order(capture.time, previous_time) == .lt) {
            try warehouse_records.validateCapture(self.allocator, self.warehouses, try zoneWorldSize(self.dimensions), self.limits.warehouses, capture);
            return;
        }
        const previous = try format.globalSimulation(self.global);
        if (std.mem.eql(u8, previous.gatherer_records, capture.gatherers)) return;
        try warehouse_records.validateRetainedGatherers(self.warehouses, try zoneWorldSize(self.dimensions), self.limits.warehouses, capture);
    }

    /// A non-null zone value is an incremental ZGEXDL02 update. Empty bytes do
    /// not clear permanent claims; null retains the preceding zone cut.
    pub fn beginSnapshotWithZones(self: *Store, sequence: u64, global_snapshot: []const u8, players: []const u8, player_count: u64, changed_count: u64, blueprint_changes: []const u8, pending_work: []const u8, warehouses: ?[]const u8, zones: ?[]const u8) !void {
        if (self.phase != .ready or self.transaction != null) return error.WriterBusy;
        if (sequence <= self.sequence) return error.InvalidSequence;
        if (players.len > self.limits.max_players_bytes or changed_count > self.limits.max_chunks) return error.Capacity;
        // Clock-only callers retain the last simulation snapshot and its schema.
        const time = try format.decodeGlobal(global_snapshot);
        const retain = global_snapshot.len == format.global_size and self.global.len > format.global_size;
        const snapshot = if (retain) self.global else global_snapshot;
        if (!validSnapshotGlobalSize(snapshot.len, self.limits)) return error.Capacity;
        const simulation = try format.globalSimulation(snapshot);
        try validateGlobalSimulation(self.allocator, simulation, self.dimensions, time, self.limits, retain);
        if (!retain) {
            const prior = try format.globalSimulation(self.global);
            if (simulation.piles.next_id < prior.piles.next_id) return error.InvalidPileLifetime;
            if (simulation.growth.next_id < prior.growth.next_id) return error.InvalidTreeLifetime;
            if (prior.cuts.next_id != 1 or simulation.cuts.next_id != 1) {
                try cut_orders.validateAdvance(prior.cuts, simulation.cuts, try format.decodeGlobal(self.global), time);
            }
        }
        try format.validatePlayersAt(players, player_count, .at(time));
        try deferred_work.validate(pending_work, self.dimensions, self.limits.max_pending_work);
        if (warehouses) |replacement| {
            if (warehouse_records.hasFoodFreight(replacement)) {
                try warehouse_records.validateCapture(self.allocator, replacement, try zoneWorldSize(self.dimensions), self.limits.warehouses, .{ .time = time, .gatherers = simulation.gatherer_records });
            } else try warehouse_records.validateAt(self.allocator, replacement, try zoneWorldSize(self.dimensions), self.limits.warehouses, .at(time));
        } else try self.validateRetainedFoodFreight(.{ .time = time, .gatherers = simulation.gatherer_records });

        var prepared = try self.blueprints.prepare(blueprint_changes, self.dimensions, self.limits.blueprints);
        errdefer if (self.transaction == null) prepared.deinit();
        if (self.active == null) try self.newSegment();
        const s = &self.segments.items[self.active.?];
        if (!s.established) {
            try self.directory.establish(s.file);
            s.established = true;
        }
        const global = if (retain)
            try std.mem.concat(self.allocator, u8, &.{ global_snapshot, self.global[format.global_size..] })
        else
            try self.allocator.dupe(u8, global_snapshot);
        errdefer if (self.transaction == null) self.allocator.free(global);
        if (retain) @memcpy(global[0..2], self.global[0..2]);
        const p = try self.allocator.dupe(u8, players);
        errdefer if (self.transaction == null) self.allocator.free(p);
        const work = try self.allocator.dupe(u8, pending_work);
        errdefer if (self.transaction == null) self.allocator.free(work);
        const warehouse_copy = if (warehouses) |bytes| try self.allocator.dupe(u8, bytes) else null;
        errdefer if (self.transaction == null) if (warehouse_copy) |bytes| self.allocator.free(bytes);
        var zone_prepared = if (zones) |bytes| try self.zones.prepare(bytes, try zoneWorldSize(self.dimensions), self.limits.zones) else null;
        errdefer if (self.transaction == null) if (zone_prepared) |*prepared_zones| prepared_zones.deinit();
        var tx: Transaction = .{ .sequence = sequence, .captured_tick = .at(time), .next_tree_lifetime = simulation.growth.next_id, .global = global, .players = p, .player_count = player_count, .expected = changed_count, .start = s.end, .cursor = s.end, .hash = hasher("ZGW-WALTX-1\x00"), .chunks = std.AutoHashMap(u32, Location).init(self.allocator), .blueprint_changes = prepared, .pending_work = work, .warehouses = warehouse_copy, .zones = zone_prepared };
        tx.hash.update(&s.header);
        var header: [84]u8 = @splat(0);
        @memcpy(header[0..8], "ZGTXBEG1");
        put(u64, &header, 8, sequence);
        put(u64, &header, 16, self.sequence);
        @memcpy(header[24..56], &self.digest);
        put(u32, &header, 56, @intCast(global.len));
        put(u64, &header, 60, player_count);
        put(u64, &header, 68, players.len);
        put(u64, &header, 76, changed_count);
        self.transaction = tx;
        self.phase = .appending;
        errdefer self.phase = .repair_required;
        try self.append(&header);
        try self.append(global);
        try self.append(players);
        var blueprint_prefix: [8]u8 = undefined;
        put(u64, &blueprint_prefix, 0, blueprint_changes.len);
        try self.append(&blueprint_prefix);
        try self.append(blueprint_changes);
        var work_prefix: [8]u8 = undefined;
        put(u64, &work_prefix, 0, pending_work.len);
        try self.append(&work_prefix);
        try self.append(pending_work);
        var warehouse_prefix: [8]u8 = undefined;
        put(u64, &warehouse_prefix, 0, if (warehouses) |bytes| bytes.len else std.math.maxInt(u64));
        try self.append(&warehouse_prefix);
        if (warehouses) |bytes| try self.append(bytes);
        var zone_prefix: [8]u8 = undefined;
        put(u64, &zone_prefix, 0, if (zones) |bytes| bytes.len else std.math.maxInt(u64));
        try self.append(&zone_prefix);
        if (zones) |bytes| try self.append(bytes);
    }
    pub fn appendChunk(self: *Store, bytes: []const u8) !void {
        if (self.phase != .appending) return error.WriterBusy;
        const tx = &self.transaction.?;
        const expiry = try self.chunkCodec().validateSnapshot(self.world_uuid, bytes, tx.captured_tick, tx.next_tree_lifetime);
        if (tx.count >= tx.expected) return error.Corruption;
        const id = get(u32, bytes, 4);
        if (tx.chunks.contains(id)) return error.Corruption;
        const s = self.segments.items[self.active.?];
        try tx.chunks.put(id, .{ .file = s.file, .offset = tx.cursor, .length = @intCast(bytes.len), .revision = get(u64, bytes, 8), .food_expiry = expiry });
        errdefer self.phase = .repair_required;
        try self.append(bytes);
        self.transaction.?.count += 1;
    }
    pub fn commitSnapshot(self: *Store) !SnapshotIdentity {
        return self.commit(null);
    }
    pub fn commitSnapshotControlled(self: *Store, context: *anyopaque, authorize: *const fn (*anyopaque) bool) !SnapshotIdentity {
        return self.commit(.{ .context = context, .authorize = authorize });
    }
    const CommitGate = struct { context: *anyopaque, authorize: *const fn (*anyopaque) bool };
    fn commit(self: *Store, gate: ?CommitGate) !SnapshotIdentity {
        if (self.phase != .appending) return error.WriterBusy;
        const tx = &self.transaction.?;
        if (tx.count != tx.expected) return error.IncompleteSnapshot;
        var added: usize = 0;
        var ids = tx.chunks.keyIterator();
        while (ids.next()) |id| {
            if (!self.index.contains(id.*)) added += 1;
        }
        if (self.index.count() + added > self.limits.max_chunks) return error.Capacity;
        // Reserve all fallible bookkeeping before the irreversible commit attempt.
        try self.index.ensureUnusedCapacity(@intCast(tx.chunks.count()));
        var footer: [56]u8 = @splat(0);
        @memcpy(footer[0..8], "ZGTXEND1");
        put(u64, &footer, 8, try add(tx.cursor - tx.start, 56));
        put(u64, &footer, 16, tx.sequence);
        const end_offset = try add(tx.cursor, 56);
        // The caller serializes accepted cancellation against this exact point.
        // No allocation or fallible framing arithmetic remains before footer I/O.
        if (gate) |boundary| if (!boundary.authorize(boundary.context)) return error.Cancelled;
        tx.hash.update(footer[0..24]);
        tx.hash.final(footer[24..56]);
        self.phase = .committing;
        errdefer self.phase = .repair_required;
        const s = &self.segments.items[self.active.?];
        try s.file.write(&footer, tx.cursor);
        try s.file.sync();
        s.end = end_offset;
        self.sequence = tx.sequence;
        self.digest = footer[24..56].*;
        s.final = .{ .sequence = self.sequence, .digest = self.digest };
        var it = tx.chunks.iterator();
        while (it.next()) |entry| self.index.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
        self.allocator.free(self.global);
        self.allocator.free(self.players);
        self.global = tx.global;
        self.players = tx.players;
        self.player_count = tx.player_count;
        self.blueprints.apply(&tx.blueprint_changes);
        self.allocator.free(self.pending_work);
        self.pending_work = tx.pending_work;
        if (tx.warehouses) |bytes| {
            self.allocator.free(self.warehouses);
            self.warehouses = bytes;
        }
        if (tx.zones) |*prepared_zones| {
            self.zones.apply(prepared_zones);
            prepared_zones.deinit();
        }
        tx.blueprint_changes.deinit();
        tx.chunks.deinit();
        self.transaction = null;
        self.phase = .ready;
        return .{ .sequence = self.sequence, .digest = self.digest };
    }
    pub fn cancelSnapshot(self: *Store) !void {
        if (self.phase == .committing) return error.CommitInProgress;
        if (self.transaction != null) self.phase = .repair_required;
        try self.repair();
    }
    pub fn repair(self: *Store) !void {
        if (self.phase != .repair_required) return;
        const s = self.segments.items[self.active.?];
        try s.file.truncate(s.end);
        try s.file.sync();
        self.clearTransaction();
        self.phase = .ready;
    }
    fn clearTransaction(self: *Store) void {
        if (self.transaction) |*tx| {
            self.allocator.free(tx.global);
            self.allocator.free(tx.players);
            tx.blueprint_changes.deinit();
            self.allocator.free(tx.pending_work);
            if (tx.warehouses) |bytes| self.allocator.free(bytes);
            if (tx.zones) |*prepared_zones| prepared_zones.deinit();
            tx.chunks.deinit();
            self.transaction = null;
        }
    }
    fn append(self: *Store, bytes: []const u8) !void {
        const tx = &self.transaction.?;
        try self.segments.items[self.active.?].file.write(bytes, tx.cursor);
        tx.hash.update(bytes);
        tx.cursor = try add(tx.cursor, bytes.len);
    }
    fn newSegment(self: *Store) !void {
        if (self.segments.items.len >= self.limits.max_segments) return error.Capacity;
        var uuid: Uuid = undefined;
        std.c.arc4random_buf(&uuid, uuid.len);
        var adopted = false;
        const name = try std.fmt.allocPrintSentinel(self.allocator, "segment-{x}.wal", .{uuid}, 0);
        errdefer if (!adopted) self.allocator.free(name);
        try self.segments.ensureUnusedCapacity(self.allocator, 1);
        if (self.directory.exists("segment.pending")) try self.directory.remove("segment.pending");
        const file = try self.directory.file("segment.pending", true);
        errdefer if (!adopted) file.close();
        var header: [120]u8 = @splat(0);
        @memcpy(header[0..8], "ZGWAL\x00\x00\x00");
        put(u32, &header, 8, format.current_write_version);
        put(u32, &header, 12, 120);
        @memcpy(header[16..32], &self.world_uuid);
        @memcpy(header[32..48], &uuid);
        put(u64, &header, 48, self.sequence);
        @memcpy(header[56..88], &self.digest);
        var hash = hasher("ZGW-WALHDR-1\x00");
        hash.update(header[0..88]);
        hash.final(header[88..120]);
        try file.write(&header, 0);
        try file.sync();
        try self.directory.rename("segment.pending", name, true);
        self.segments.appendAssumeCapacity(.{ .name = name, .file = file, .header = header, .predecessor = .{ .sequence = self.sequence, .digest = self.digest }, .end = 120, .final = .{ .sequence = self.sequence, .digest = self.digest }, .established = false });
        self.active = self.segments.items.len - 1;
        adopted = true;
        try self.directory.establish(file);
        self.segments.items[self.active.?].established = true;
    }
    pub fn rotate(self: *Store) !void {
        if (self.phase != .ready or self.transaction != null) return error.WriterBusy;
        if (self.active) |i| {
            if (self.segments.items[i].end == 120) {
                if (!self.segments.items[i].established) {
                    try self.directory.establish(self.segments.items[i].file);
                    self.segments.items[i].established = true;
                }
                return;
            }
        }
        try self.newSegment();
    }
    /// Freeze an immutable generation without holding a world source. Only the
    /// bounded index and small global records are copied; chunk bytes stay on disk.
    pub fn prepareCompaction(self: *Store) !Compaction {
        if (self.phase != .ready or self.compaction_in_flight) return error.WriterBusy;
        try self.rotate();
        const a = self.allocator;
        const dir = try self.directory.duplicate();
        errdefer dir.close();
        const base = try self.base.duplicate();
        errdefer base.close();
        const descriptor = try a.dupe(u8, self.descriptor);
        errdefer a.free(descriptor);
        const global = try a.dupe(u8, self.global);
        errdefer a.free(global);
        const players = try a.dupe(u8, self.players);
        errdefer a.free(players);
        const pending_work = try a.dupe(u8, self.pending_work);
        errdefer a.free(pending_work);
        const warehouses = try a.dupe(u8, self.warehouses);
        errdefer a.free(warehouses);
        var zones = try self.zones.clone(a);
        errdefer zones.deinit();
        var frozen: Store = .{ .allocator = a, .directory = dir, .limits = self.limits, .world_uuid = self.world_uuid, .dimensions = self.dimensions, .descriptor = descriptor, .global = global, .players = players, .player_count = self.player_count, .sequence = self.sequence, .digest = self.digest, .base = base, .base_sequence = self.base_sequence, .index = std.AutoHashMap(u32, Location).init(a) };
        frozen.pending_work = pending_work;
        frozen.warehouses = warehouses;
        frozen.zones = zones;
        frozen.blueprints = try self.blueprints.clone(a);
        errdefer {
            frozen.blueprints.deinit();
            frozen.index.deinit();
            for (frozen.segments.items) |segment| {
                segment.file.close();
                a.free(segment.name);
            }
            frozen.segments.deinit(a);
        }
        for (self.segments.items, 0..) |segment, i| {
            if (i == self.active.?) continue;
            const name = try a.dupeSentinel(u8, segment.name, 0);
            errdefer a.free(name);
            const file = try segment.file.duplicate();
            errdefer file.close();
            var copy = segment;
            copy.name = name;
            copy.file = file;
            try frozen.segments.append(a, copy);
        }
        try frozen.index.ensureTotalCapacity(@intCast(self.index.count()));
        var it = self.index.iterator();
        while (it.next()) |entry| {
            var location = entry.value_ptr.*;
            if (location.file.fd == self.base.fd) {
                location.file = base;
            } else {
                var found = false;
                for (self.segments.items) |source| {
                    if (source.file.fd != location.file.fd) continue;
                    for (frozen.segments.items) |copy| {
                        if (std.mem.eql(u8, &copy.header, &source.header)) {
                            location.file = copy.file;
                            found = true;
                            break;
                        }
                    }
                    break;
                }
                if (!found) return error.Corruption;
            }
            frozen.index.putAssumeCapacity(entry.key_ptr.*, location);
        }
        const sealed = try a.alloc(Uuid, frozen.segments.items.len);
        for (frozen.segments.items, 0..) |segment, i| sealed[i] = segment.header[32..48].*;
        self.compaction_in_flight = true;
        return .{ .store = frozen, .sealed = sealed };
    }
    /// Runs only on the writer owner after background completion. Updated chunks
    /// retain their newer WAL locations; equal revisions move to the new base.
    pub fn installCompaction(self: *Store, compaction: *Compaction) !void {
        if (!self.compaction_in_flight or !compaction.completed) return error.WriterBusy;
        const frozen = &compaction.store;
        if (frozen.sequence > self.sequence) return error.Corruption;
        const new_base = try frozen.base.duplicate();
        var it = frozen.index.iterator();
        while (it.next()) |entry| {
            if (self.index.getPtr(entry.key_ptr.*)) |current| {
                if (current.revision == entry.value_ptr.revision) {
                    current.* = entry.value_ptr.*;
                    current.file = new_base;
                }
            }
        }
        const old_base = self.base;
        self.base = new_base;
        self.base_sequence = frozen.sequence;
        old_base.close();
        var i: usize = 0;
        while (i < self.segments.items.len) {
            const segment = self.segments.items[i];
            // Compaction target includes every sealed segment at preparation.
            var included = false;
            for (compaction.sealed) |uuid| {
                if (std.mem.eql(u8, &uuid, segment.header[32..48])) {
                    included = true;
                    break;
                }
            }
            if (included) {
                segment.file.close();
                self.allocator.free(segment.name);
                _ = self.segments.swapRemove(i);
            } else i += 1;
        }
        self.active = null;
        for (self.segments.items, 0..) |segment, j| if (segment.predecessor.sequence >= frozen.sequence and segment.final.sequence == self.sequence) {
            self.active = j;
        };
        self.compaction_in_flight = false;
    }
    pub fn abandonCompaction(self: *Store) void {
        self.compaction_in_flight = false;
    }
    pub fn baseRevision(self: *const Store, id: u32) ?u64 {
        const location = self.index.get(id) orelse return null;
        return if (location.file.fd == self.base.fd) location.revision else null;
    }
    fn record(self: *Store, file: io.File, offset: u64, end: u64, captured_tick: food.Tick, next_tree_lifetime: u64, expiry: *?food.Time) ![]u8 {
        if (offset > end or end - offset < 4) return error.UnexpectedEof;
        var prefix: [4]u8 = undefined;
        try file.read(&prefix, offset);
        const length = get(u32, &prefix, 0);
        const codec = self.chunkCodec();
        if (length < 58 or length > format.max_chunk_record_bytes) return error.Corruption;
        if (length > end - offset) return error.UnexpectedEof;
        const bytes = try readAlloc(self.allocator, file, offset, length);
        errdefer self.allocator.free(bytes);
        expiry.* = try codec.validateSnapshot(self.world_uuid, bytes, captured_tick, next_tree_lifetime);
        return bytes;
    }
    fn recover(self: *Store) !void {
        const base_digest = self.digest;
        const names = try self.directory.names(self.allocator, self.limits.max_segments);
        defer {
            for (names) |name| self.allocator.free(name);
            self.allocator.free(names);
        }
        for (names) |name| {
            const z = try self.allocator.dupeSentinel(u8, name, 0);
            errdefer self.allocator.free(z);
            const file = try self.directory.file(z, false);
            errdefer file.close();
            var header: [120]u8 = undefined;
            try file.read(&header, 0);
            const version = get(u32, &header, 8);
            if (!std.mem.eql(u8, header[0..8], "ZGWAL\x00\x00\x00") or get(u32, &header, 12) != 120 or !std.mem.eql(u8, header[16..32], &self.world_uuid)) return error.Corruption;
            var h = hasher("ZGW-WALHDR-1\x00");
            h.update(header[0..88]);
            var digest: Digest = undefined;
            h.final(&digest);
            if (!std.mem.eql(u8, &digest, header[88..120])) return error.Corruption;
            if (!format.supportsVersion(version)) return error.UnsupportedFormat;
            const pred: SnapshotIdentity = .{ .sequence = get(u64, &header, 48), .digest = header[56..88].* };
            for (self.segments.items) |s| if (std.mem.eql(u8, s.header[32..48], header[32..48])) return error.Corruption;
            var segment: Segment = .{ .name = z, .file = file, .header = header, .predecessor = pred, .end = 120, .final = pred };
            try self.scan(&segment, false);
            try self.segments.append(self.allocator, segment);
        }
        // The chain is determined by validated identities, never directory order.
        while (true) {
            var found: ?usize = null;
            for (self.segments.items, 0..) |s, i| {
                if (s.used or s.predecessor.sequence != self.sequence or !std.mem.eql(u8, &s.predecessor.digest, &self.digest)) continue;
                if (found != null) return error.AmbiguousHistory;
                found = i;
            }
            const i = found orelse break;
            const s = &self.segments.items[i];
            try self.scan(s, true);
            s.used = true;
            // An empty segment cannot make progress; there may only be one such continuation.
            if (s.final.sequence == s.predecessor.sequence) break;
        }
        for (self.segments.items) |s| {
            if (s.used) continue;
            if (s.final.sequence > self.base_sequence or s.predecessor.sequence > self.base_sequence) return error.MissingCommittedDependency;
            if (s.final.sequence == self.base_sequence and !std.mem.eql(u8, &s.final.digest, &base_digest)) return error.Corruption;
            if (s.tail) return error.AmbiguousHistory;
        }
        // Every segment with an incomplete tail must be terminal: no successor may
        // rely on bytes discarded as an uncommitted append.
        for (self.segments.items) |s| if (s.tail) {
            for (self.segments.items) |other| if (other.predecessor.sequence > s.final.sequence and other.predecessor.sequence > self.base_sequence) return error.MissingCommittedDependency;
        };
        self.active = null;
    }
    fn scan(self: *Store, segment: *Segment, apply: bool) !void {
        const file = segment.file;
        const size = try file.size();
        const confirmed_end = segment.end;
        const confirmed_final = segment.final;
        const confirmed_tail = segment.tail;
        errdefer {
            segment.end = confirmed_end;
            segment.final = confirmed_final;
            segment.tail = confirmed_tail;
        }
        var cursor: u64 = 120;
        var previous = segment.predecessor;
        const prior = if (apply) try format.globalSimulation(self.global) else format.GlobalSimulation{};
        var next_pile_id = prior.piles.next_id;
        var next_tree_id = prior.growth.next_id;
        var next_cut_order_id = prior.cuts.next_id;
        segment.end = 120;
        segment.final = segment.predecessor;
        segment.tail = false;
        while (cursor < size) {
            try self.checkpoint();
            if (size - cursor < 84) {
                try partialMarker(file, cursor, size, "ZGTXBEG1");
                var partial: [84]u8 = @splat(0);
                const available: usize = @intCast(size - cursor);
                try file.read(partial[0..available], cursor);
                if (available >= 16 and get(u64, &partial, 8) <= previous.sequence) return error.Corruption;
                if (available >= 24 and get(u64, &partial, 16) != previous.sequence) return error.Corruption;
                if (available >= 56 and !std.mem.eql(u8, partial[24..56], &previous.digest)) return error.Corruption;
                if (available >= 60 and !validSnapshotGlobalSize(get(u32, &partial, 56), self.limits)) return error.Corruption;
                segment.tail = true;
                break;
            }
            const start = cursor;
            var header: [84]u8 = undefined;
            try file.read(&header, cursor);
            if (!std.mem.eql(u8, header[0..8], "ZGTXBEG1")) return error.Corruption;
            const sequence = get(u64, &header, 8);
            if (sequence <= previous.sequence or get(u64, &header, 16) != previous.sequence or !std.mem.eql(u8, header[24..56], &previous.digest)) return error.Corruption;
            const glen = get(u32, &header, 56);
            const pcount = get(u64, &header, 60);
            const plen = get(u64, &header, 68);
            const count = get(u64, &header, 76);
            if (!validSnapshotGlobalSize(glen, self.limits) or plen > self.limits.max_players_bytes or count > self.limits.max_chunks) return error.Corruption;
            cursor = try add(cursor, 84);
            if (try add(glen, plen) > size - cursor) {
                segment.tail = true;
                break;
            }
            const global = try readAlloc(self.allocator, file, cursor, glen);
            defer self.allocator.free(global);
            cursor = try add(cursor, glen);
            const simulation = try validateGlobal(self.allocator, global, self.dimensions, self.limits);
            const players = try readAlloc(self.allocator, file, cursor, plen);
            defer self.allocator.free(players);
            cursor = try add(cursor, plen);
            const captured_time = try format.decodeGlobal(global);
            const captured_tick: food.Tick = .at(captured_time);
            try format.validatePlayersAt(players, pcount, captured_tick);
            if (size - cursor < 8) {
                segment.tail = true;
                break;
            }
            var blueprint_prefix: [8]u8 = undefined;
            try file.read(&blueprint_prefix, cursor);
            cursor = try add(cursor, 8);
            const blueprint_len = get(u64, &blueprint_prefix, 0);
            if (blueprint_len > self.limits.blueprints.max_changes_bytes) return error.Capacity;
            if (blueprint_len > size - cursor) {
                segment.tail = true;
                break;
            }
            const blueprint_changes = try readAlloc(self.allocator, file, cursor, blueprint_len);
            defer self.allocator.free(blueprint_changes);
            cursor = try add(cursor, blueprint_len);
            try blueprint_records.validateOps(blueprint_changes, self.dimensions, self.limits.blueprints);
            if (size - cursor < 8) {
                segment.tail = true;
                break;
            }
            var work_prefix: [8]u8 = undefined;
            try file.read(&work_prefix, cursor);
            cursor = try add(cursor, 8);
            const work_len = get(u64, &work_prefix, 0);
            if (work_len > try deferred_work.encodedSize(self.limits.max_pending_work)) return error.Capacity;
            if (work_len > size - cursor) {
                segment.tail = true;
                break;
            }
            const pending_work = try readAlloc(self.allocator, file, cursor, work_len);
            defer self.allocator.free(pending_work);
            cursor = try add(cursor, work_len);
            try deferred_work.validate(pending_work, self.dimensions, self.limits.max_pending_work);
            if (size - cursor < 8) {
                segment.tail = true;
                break;
            }
            var warehouse_prefix: [8]u8 = undefined;
            try file.read(&warehouse_prefix, cursor);
            cursor = try add(cursor, 8);
            const warehouse_length = get(u64, &warehouse_prefix, 0);
            const retains_warehouses = warehouse_length == std.math.maxInt(u64);
            const warehouse_len = if (retains_warehouses) 0 else warehouse_length;
            if (warehouse_len > self.limits.warehouses.max_bytes) return error.Capacity;
            if (warehouse_len > size - cursor) {
                segment.tail = true;
                break;
            }
            const warehouse_bytes = try readAlloc(self.allocator, file, cursor, warehouse_len);
            defer self.allocator.free(warehouse_bytes);
            cursor = try add(cursor, warehouse_len);
            if (!retains_warehouses) {
                try validateWarehouses(self.allocator, warehouse_bytes, self.dimensions, self.limits.warehouses, global);
            } else if (apply and warehouse_records.hasFoodFreight(self.warehouses)) {
                try self.validateRetainedFoodFreight(.{
                    .time = try format.decodeGlobal(global),
                    .gatherers = simulation.gatherer_records,
                });
            }
            if (size - cursor < 8) {
                segment.tail = true;
                break;
            }
            var zone_prefix: [8]u8 = undefined;
            try file.read(&zone_prefix, cursor);
            cursor = try add(cursor, 8);
            const zone_length = get(u64, &zone_prefix, 0);
            const retains_zones = zone_length == std.math.maxInt(u64);
            const zone_len = if (retains_zones) 0 else zone_length;
            if (zone_len > self.limits.zones.max_changes_bytes) return error.Capacity;
            if (zone_len > size - cursor) {
                segment.tail = true;
                break;
            }
            const zone_bytes = if (retains_zones) &.{} else try readAlloc(self.allocator, file, cursor, zone_len);
            defer self.allocator.free(zone_bytes);
            cursor = try add(cursor, zone_len);
            // Verification and already-applied history need no native state.
            // Applied commits validate while preparing after footer verification.
            if (!retains_zones and !apply) try zone_records.validateChanges(zone_bytes, try zoneWorldSize(self.dimensions), self.limits.zones);
            var hash = hasher("ZGW-WALTX-1\x00");
            hash.update(&segment.header);
            hash.update(&header);
            hash.update(global);
            hash.update(players);
            hash.update(&blueprint_prefix);
            hash.update(blueprint_changes);
            hash.update(&work_prefix);
            hash.update(pending_work);
            hash.update(&warehouse_prefix);
            hash.update(warehouse_bytes);
            hash.update(&zone_prefix);
            hash.update(zone_bytes);
            var changed = std.AutoHashMap(u32, Location).init(self.allocator);
            defer changed.deinit();
            var n: u64 = 0;
            while (n < count) : (n += 1) {
                try self.checkpoint();
                var expiry: ?food.Time = null;
                const bytes = self.record(file, cursor, size, captured_tick, simulation.growth.next_id, &expiry) catch |err| switch (err) {
                    error.UnexpectedEof => {
                        segment.tail = true;
                        break;
                    },
                    else => return err,
                };
                defer self.allocator.free(bytes);
                const id = get(u32, bytes, 4);
                if (changed.contains(id)) return error.Corruption;
                try changed.put(id, .{ .file = file, .offset = cursor, .length = @intCast(bytes.len), .revision = get(u64, bytes, 8), .food_expiry = expiry });
                hash.update(bytes);
                cursor = try add(cursor, bytes.len);
            }
            // A complete zone payload in an incomplete transaction still gets
            // its strict field/framing checks, without allocating prepared state.
            if (apply and !retains_zones and (segment.tail or size - cursor < 56))
                try zone_records.validateChanges(zone_bytes, try zoneWorldSize(self.dimensions), self.limits.zones);
            if (segment.tail) break;
            if (size - cursor < 56) {
                try partialMarker(file, cursor, size, "ZGTXEND1");
                if (size - cursor >= 16) {
                    var partial: [24]u8 = @splat(0);
                    const available: usize = @intCast(@min(24, size - cursor));
                    try file.read(partial[0..available], cursor);
                    if (get(u64, &partial, 8) != cursor - start + 56 or (available >= 24 and get(u64, &partial, 16) != sequence)) return error.Corruption;
                }
                segment.tail = true;
                break;
            }
            var footer: [56]u8 = undefined;
            try file.read(&footer, cursor);
            if (!std.mem.eql(u8, footer[0..8], "ZGTXEND1") or get(u64, &footer, 8) != cursor - start + 56 or get(u64, &footer, 16) != sequence) return error.Corruption;
            hash.update(footer[0..24]);
            var digest: Digest = undefined;
            hash.final(&digest);
            if (!std.mem.eql(u8, &digest, footer[24..56])) return error.Corruption;
            if (simulation.piles.next_id < next_pile_id) return error.InvalidPileLifetime;
            next_pile_id = simulation.piles.next_id;
            if (simulation.growth.next_id < next_tree_id) return error.InvalidTreeLifetime;
            next_tree_id = simulation.growth.next_id;
            if (simulation.cuts.next_id < next_cut_order_id) return error.InvalidCutOrderLifetime;
            next_cut_order_id = simulation.cuts.next_id;
            if (apply and next_cut_order_id != 1) {
                const previous_time = try format.decodeGlobal(self.global);
                try cut_orders.validateAdvance((try format.globalSimulation(self.global)).cuts, simulation.cuts, previous_time, captured_time);
            }
            cursor = try add(cursor, 56);
            previous = .{ .sequence = sequence, .digest = digest };
            if (apply) {
                var added: usize = 0;
                var ids = changed.keyIterator();
                while (ids.next()) |id| {
                    if (!self.index.contains(id.*)) added += 1;
                }
                if (self.index.count() + added > self.limits.max_chunks) return error.Capacity;
                try self.index.ensureUnusedCapacity(@intCast(changed.count()));
                const new_global = try self.allocator.dupe(u8, global);
                errdefer self.allocator.free(new_global);
                const new_players = try self.allocator.dupe(u8, players);
                errdefer self.allocator.free(new_players);
                const new_work = try self.allocator.dupe(u8, pending_work);
                errdefer self.allocator.free(new_work);
                const new_warehouses = if (!retains_warehouses) try self.allocator.dupe(u8, warehouse_bytes) else null;
                errdefer if (new_warehouses) |bytes| self.allocator.free(bytes);
                var new_zones = if (!retains_zones) try self.zones.prepare(zone_bytes, try zoneWorldSize(self.dimensions), self.limits.zones) else null;
                defer if (new_zones) |*prepared_zones| prepared_zones.deinit();
                var prepared = try self.blueprints.prepare(blueprint_changes, self.dimensions, self.limits.blueprints);
                defer prepared.deinit();
                var it = changed.iterator();
                while (it.next()) |entry| self.index.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
                self.allocator.free(self.global);
                self.allocator.free(self.players);
                self.global = new_global;
                self.players = new_players;
                self.player_count = pcount;
                self.blueprints.apply(&prepared);
                self.allocator.free(self.pending_work);
                self.pending_work = new_work;
                if (new_warehouses) |bytes| {
                    self.allocator.free(self.warehouses);
                    self.warehouses = bytes;
                }
                if (new_zones) |*prepared_zones| self.zones.apply(prepared_zones);
                self.sequence = sequence;
                self.digest = digest;
            }
            segment.end = cursor;
            segment.final = previous;
        }
        if (confirmed_end > 120 and (segment.end != confirmed_end or segment.final.sequence != confirmed_final.sequence or !std.mem.eql(u8, &segment.final.digest, &confirmed_final.digest))) return error.Corruption;
    }
    /// Serial owner operation. Application worker runs this with background QoS;
    /// gameplay loads are queued, so a file handle and its index are one generation.
    pub fn compact(self: *Store) !void {
        if (self.phase != .ready or self.transaction != null or self.compaction_in_flight) return error.WriterBusy;
        const priority = try io.enterBackgroundPriority();
        defer priority.restore() catch |err| std.log.err("Failed to restore compaction thread QoS: {s}", .{@errorName(err)});
        // Verify all input history, including overwritten records, before copying.
        try verifyFile(self.base, try self.base.size(), "ZGW-BASE-1\x00", self.cancellation);
        for (self.segments.items) |*segment| try self.scan(segment, false);
        // A fixed temp identity is safe under the stable exclusive world lock.
        if (self.directory.exists("compact.tmp")) try self.directory.remove("compact.tmp");
        var adopted = false;
        const candidate = try self.directory.file("compact.tmp", true);
        errdefer if (!adopted) candidate.close();
        try self.writeBase(candidate);
        // Recheck source containers after copying; selected bytes themselves are
        // checksum-verified by writeBase. Never bless copied corrupted input.
        try verifyFile(self.base, try self.base.size(), "ZGW-BASE-1\x00", self.cancellation);
        for (self.segments.items) |*segment| try self.scan(segment, false);
        try verifyFile(candidate, try candidate.size(), "ZGW-BASE-1\x00", self.cancellation);
        // Prepare the complete matching generation before publication; after the
        // directory barrier no allocation/read may leave a partially switched index.
        var replacement = std.AutoHashMap(u32, Location).init(self.allocator);
        defer replacement.deinit();
        try replacement.ensureTotalCapacity(@intCast(self.index.count()));
        var pos: u64 = 120 + self.descriptor.len + self.global.len;
        var i: usize = 0;
        while (i < self.index.count()) : (i += 1) {
            var entry: [12]u8 = undefined;
            try candidate.read(&entry, pos);
            pos = try add(pos, 12);
            const id = get(u32, &entry, 0);
            var location = self.index.get(id) orelse return error.Corruption;
            location.file = candidate;
            location.offset = get(u64, &entry, 4);
            replacement.putAssumeCapacity(id, location);
        }
        try candidate.sync();
        try self.directory.rename("compact.tmp", "world.base", false);
        // Retain all inputs and withhold generation publication on barrier failure.
        try self.directory.sync(candidate);
        const old = self.base;
        self.base = candidate;
        self.base_sequence = self.sequence;
        adopted = true;
        std.mem.swap(@TypeOf(self.index), &self.index, &replacement);
        old.close();
        self.active = null;
        // Candidate is installed before retiring any source. A cleanup failure
        // leaves redundant history, which startup validates rather than replaying.
        for (self.segments.items) |segment| try self.directory.remove(segment.name);
        try self.directory.sync(candidate);
        for (self.segments.items) |segment| {
            segment.file.close();
            self.allocator.free(segment.name);
        }
        self.segments.clearRetainingCapacity();
    }
    fn writeBase(self: *Store, output: io.File) !void {
        const count = self.index.count();
        const ids = try self.allocator.alloc(u32, count);
        defer self.allocator.free(ids);
        var keys = self.index.keyIterator();
        var n: usize = 0;
        while (keys.next()) |id| : (n += 1) ids[n] = id.*;
        std.mem.sort(u32, ids, {}, std.sort.asc(u32));
        const index_start: u64 = 120 + self.descriptor.len + self.global.len;
        const player_start = try add(index_start, try mul(count, 12));
        const blueprint_bytes = try blueprint_records.encodeState(self.allocator, &self.blueprints);
        defer self.allocator.free(blueprint_bytes);
        if (blueprint_bytes.len > self.limits.blueprints.max_state_bytes) return error.Capacity;
        const blueprint_start = try add(player_start, self.players.len);
        const work_start = try add(try add(blueprint_start, 8), blueprint_bytes.len);
        const warehouse_start = try add(try add(work_start, 8), self.pending_work.len);
        const zone_start = try add(try add(warehouse_start, 8), self.warehouses.len);
        const zone_bytes = try self.zones.encode(self.allocator);
        defer self.allocator.free(zone_bytes);
        const chunk_start = try add(try add(zone_start, 8), zone_bytes.len);
        try output.write(self.descriptor, 120);
        try output.write(self.global, 120 + self.descriptor.len);
        try output.write(self.players, player_start);
        var blueprint_prefix: [8]u8 = undefined;
        put(u64, &blueprint_prefix, 0, blueprint_bytes.len);
        try output.write(&blueprint_prefix, blueprint_start);
        try output.write(blueprint_bytes, blueprint_start + 8);
        var work_prefix: [8]u8 = undefined;
        put(u64, &work_prefix, 0, self.pending_work.len);
        try output.write(&work_prefix, work_start);
        try output.write(self.pending_work, work_start + 8);
        var warehouse_prefix: [8]u8 = undefined;
        put(u64, &warehouse_prefix, 0, self.warehouses.len);
        try output.write(&warehouse_prefix, warehouse_start);
        try output.write(self.warehouses, warehouse_start + 8);
        var zone_prefix: [8]u8 = undefined;
        put(u64, &zone_prefix, 0, zone_bytes.len);
        try output.write(&zone_prefix, zone_start);
        try output.write(zone_bytes, zone_start + 8);
        var cursor = chunk_start;
        const captured_tick: food.Tick = .at(try format.decodeGlobal(self.global));
        const simulation = try format.globalSimulation(self.global);
        for (ids, 0..) |id, i| {
            try self.checkpoint();
            const location = self.index.get(id).?;
            var expiry: ?food.Time = null;
            const bytes = try self.record(location.file, location.offset, try location.file.size(), captured_tick, simulation.growth.next_id, &expiry);
            defer self.allocator.free(bytes);
            if (get(u32, bytes, 4) != id or get(u64, bytes, 8) != location.revision or bytes.len != location.length or !std.meta.eql(expiry, location.food_expiry)) return error.Corruption;
            var entry: [12]u8 = undefined;
            put(u32, &entry, 0, id);
            put(u64, &entry, 4, cursor);
            try output.write(&entry, index_start + i * 12);
            try output.write(bytes, cursor);
            cursor = try add(cursor, bytes.len);
        }
        var header: [120]u8 = @splat(0);
        @memcpy(header[0..8], "ZGWORLD\x00");
        put(u32, &header, 8, format.current_write_version);
        put(u32, &header, 12, 120);
        put(u64, &header, 16, try add(cursor, 32));
        @memcpy(header[24..40], &self.world_uuid);
        put(u64, &header, 40, self.sequence);
        @memcpy(header[48..80], &self.digest);
        put(u32, &header, 80, @intCast(self.descriptor.len));
        put(u32, &header, 84, @intCast(self.global.len));
        put(u64, &header, 88, count);
        put(u64, &header, 96, self.player_count);
        put(u64, &header, 104, self.players.len);
        put(u64, &header, 112, cursor - chunk_start);
        try output.write(&header, 0);
        const digest = try hashFile(output, cursor, "ZGW-BASE-1\x00", self.cancellation);
        try output.write(&digest, cursor);
        try output.truncate(try add(cursor, 32));
    }
};
/// Immutable catalog generation. Swap catalogs under a short service mutex;
/// already-prepared read jobs retain a matching fd/offset/revision independently.
pub const BaseCatalog = struct {
    allocator: std.mem.Allocator,
    file: io.File,
    index: std.AutoHashMap(u32, Location),
    world_uuid: Uuid,
    codec: format.ChunkCodec,
    sequence: u64,
    pub fn deinit(self: *BaseCatalog) void {
        self.file.close();
        self.index.deinit();
        self.* = undefined;
    }
    pub fn revision(self: *const BaseCatalog, id: u32) ?u64 {
        return if (self.index.get(id)) |location| location.revision else null;
    }
    pub fn prepareRead(self: *const BaseCatalog, id: u32) !?BaseRead {
        const location = self.index.get(id) orelse return null;
        return .{ .file = try self.file.duplicate(), .offset = location.offset, .length = location.length, .revision = location.revision, .id = id, .world_uuid = self.world_uuid, .codec = self.codec };
    }
};
pub const BaseRead = struct {
    file: io.File,
    offset: u64,
    length: u32,
    revision: u64,
    id: u32,
    world_uuid: Uuid,
    codec: format.ChunkCodec,
    pub fn deinit(self: *BaseRead) void {
        self.file.close();
        self.* = undefined;
    }
    pub fn read(self: *const BaseRead, a: std.mem.Allocator) ![]u8 {
        const bytes = try readAlloc(a, self.file, self.offset, self.length);
        errdefer a.free(bytes);
        try self.codec.validate(self.world_uuid, bytes);
        if (get(u32, bytes, 4) != self.id or get(u64, bytes, 8) != self.revision) return error.Corruption;
        return bytes;
    }
};
/// Detached generation: allocator must support concurrent worker allocations.
/// Deinitialize only after run has stopped and install/abandon has completed.
pub const Compaction = struct {
    store: Store,
    completed: bool = false,
    sealed: []Uuid,
    cancellation: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pub fn cancel(self: *Compaction) void {
        self.cancellation.store(true, .release);
    }
    pub fn run(self: *Compaction) !void {
        try self.runWithCancellation(&self.cancellation);
    }
    pub fn runWithCancellation(self: *Compaction, flag: *std.atomic.Value(bool)) !void {
        self.store.cancellation = flag;
        defer self.store.cancellation = null;
        try self.store.compact();
        self.completed = true;
    }
    pub fn deinit(self: *Compaction) void {
        self.store.allocator.free(self.sealed);
        self.store.deinit();
        self.* = undefined;
    }
};
fn partialMarker(file: io.File, offset: u64, end: u64, marker: *const [8]u8) !void {
    var prefix: [8]u8 = undefined;
    const length: usize = @intCast(@min(8, end - offset));
    try file.read(prefix[0..length], offset);
    if (!std.mem.eql(u8, prefix[0..length], marker[0..length])) return error.Corruption;
}
fn hasher(domain: []const u8) std.crypto.hash.Blake3 {
    var h = std.crypto.hash.Blake3.init(.{});
    h.update(domain);
    return h;
}
fn put(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}
fn get(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}
fn hashInt(h: *std.crypto.hash.Blake3, comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    put(T, &bytes, 0, value);
    h.update(&bytes);
}
fn add(a: u64, b: u64) !u64 {
    return std.math.add(u64, a, b) catch error.Corruption;
}
fn mul(a: u64, b: u64) !u64 {
    return std.math.mul(u64, a, b) catch error.Corruption;
}
fn readAlloc(a: std.mem.Allocator, file: io.File, offset: u64, length: u64) ![]u8 {
    const bytes = try a.alloc(u8, std.math.cast(usize, length) orelse return error.Capacity);
    errdefer a.free(bytes);
    try file.read(bytes, offset);
    return bytes;
}
fn hashFile(file: io.File, end: u64, domain: []const u8, cancel: ?*std.atomic.Value(bool)) !Digest {
    var hash = hasher(domain);
    var buffer: [64 * 1024]u8 = undefined;
    var cursor: u64 = 0;
    while (cursor < end) {
        if (cancel) |flag| {
            if (flag.load(.acquire)) return error.Cancelled;
            try std.Thread.yield();
        }
        const length: usize = @intCast(@min(buffer.len, end - cursor));
        try file.read(buffer[0..length], cursor);
        hash.update(buffer[0..length]);
        cursor += length;
    }
    var digest: Digest = undefined;
    hash.final(&digest);
    return digest;
}
fn verifyFile(file: io.File, size: u64, domain: []const u8, cancel: ?*std.atomic.Value(bool)) !void {
    if (size < 32) return error.Corruption;
    const digest = try hashFile(file, size - 32, domain, cancel);
    var expected: Digest = undefined;
    try file.read(&expected, size - 32);
    if (!std.mem.eql(u8, &digest, &expected)) return error.Corruption;
}

test "checked file arithmetic never wraps" {
    try std.testing.expectError(error.Corruption, add(std.math.maxInt(u64), 1));
    try std.testing.expectError(error.Corruption, mul(std.math.maxInt(u64), 12));
}

test "native durable creation, WAL commit, repair, recovery, and indexed base reads" {
    const a = std.testing.allocator;
    var uuid: Uuid = undefined;
    std.c.arc4random_buf(&uuid, uuid.len);
    const path = try std.fmt.allocPrintSentinel(a, "/private/tmp/zig-world-{x}", .{uuid}, 0);
    defer a.free(path);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
    const descriptor = try format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = 2, .seed = 0, .settings = &format.flat_settings });
    defer a.free(descriptor);
    const global = format.encodeGlobal(.{});
    var store = try Store.create(a, path, .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = &.{}, .player_count = 0 }, .{});
    try std.testing.expectError(error.Busy, Store.open(a, path, .{}));
    var blocks: [32768]u8 = @splat(0);
    blocks[17] = 1;
    const encoded = try store.chunkCodec().encode(a, uuid, .{ .id = 1, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = &format.empty_metadata });
    defer a.free(encoded);
    const later = format.encodeGlobal(.{ .milliseconds = 60 });
    try store.beginSnapshot(1, &later, &.{}, 0, 1);
    try store.appendChunk(encoded);
    _ = try store.commitSnapshot();
    try store.beginSnapshot(2, &later, &.{}, 0, 0);
    try store.cancelSnapshot();
    try std.testing.expectEqual(Phase.ready, store.phase);
    try store.rotate();
    try store.beginSnapshot(3, &later, &.{}, 0, 0);
    _ = try store.commitSnapshot();
    store.deinit();
    store = try Store.open(a, path, .{});
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 3), store.sequence);
    const read = (try store.readChunk(a, 1)).?;
    defer a.free(read);
    try std.testing.expectEqualSlices(u8, encoded, read);
    var compact = try store.prepareCompaction();
    defer compact.deinit();
    try store.beginSnapshot(4, &later, &.{}, 0, 0);
    _ = try store.commitSnapshot();
    try compact.run();
    try store.installCompaction(&compact);
    try std.testing.expectEqual(@as(u64, 4), store.sequence);
    try std.testing.expectEqual(@as(u64, 3), store.base_sequence);
    try std.testing.expectEqual(@as(?u64, 1), store.baseRevision(1));
    try store.compact();
}

const Fixture = struct {
    path: [:0]u8,
    store: Store,
    fn init() !Fixture {
        const a = std.testing.allocator;
        var uuid: Uuid = undefined;
        std.c.arc4random_buf(&uuid, uuid.len);
        const path = try std.fmt.allocPrintSentinel(a, "/private/tmp/zig-persistence-fault-{x}", .{uuid}, 0);
        errdefer a.free(path);
        const descriptor = try format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = 2, .seed = 0, .settings = &format.flat_settings });
        defer a.free(descriptor);
        const global = format.encodeGlobal(.{});
        return .{ .path = path, .store = try Store.create(a, path, .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = &.{}, .player_count = 0 }, .{}) };
    }
    fn deinit(self: *Fixture) void {
        self.store.setFaults(null);
        self.store.deinit();
        // Open only for bounded test cleanup. Production never removes world.lock.
        const dir = io.Directory.open(self.path) catch {
            std.testing.allocator.free(self.path);
            return;
        };
        const names = dir.names(std.testing.allocator, 128) catch unreachable;
        for (names) |name| {
            const z = std.testing.allocator.dupeSentinel(u8, name, 0) catch unreachable;
            dir.remove(z) catch {};
            std.testing.allocator.free(z);
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(names);
        for ([_][:0]const u8{ "world.base", "world.lock", "compact.tmp", "initial.tmp", "initial-chunks.tmp", "segment.pending" }) |name| dir.remove(name) catch {};
        dir.close();
        io.removeDirectory(self.path);
        std.testing.allocator.free(self.path);
    }
    fn reopen(self: *Fixture) !void {
        self.store.setFaults(null);
        self.store.deinit();
        self.store = try Store.open(std.testing.allocator, self.path, .{});
    }
};

test "log pile global section validates version counts times and lifetime and retains clock-only cuts" {
    const time: format.WorldTime = .{ .milliseconds = 400 };
    const section = format.global_size + format.gatherer_header_size;
    const payload = section + format.global_section_header_size;
    const row = payload + pile_records.header_size;
    var bytes: [row + pile_records.record_size]u8 = undefined;
    bytes[0..format.global_size].* = format.encodeGlobal(time);
    std.mem.writeInt(u16, bytes[0..2], format.global_tree_version, .little);
    var pos: usize = format.global_size;
    format.put(u32, &bytes, &pos, 0);
    format.put(u64, &bytes, &pos, 1);
    format.put(u32, &bytes, &pos, 0);
    format.put(u8, &bytes, &pos, pile_records.kind);
    format.put(u16, &bytes, &pos, pile_records.version);
    format.put(u32, &bytes, &pos, pile_records.header_size + pile_records.record_size);
    format.put(u64, &bytes, &pos, 3);
    format.put(u32, &bytes, &pos, 1);
    try pile_records.write(&bytes, &pos, .{
        .identity = .{ .lifetime = 2, .root = .{ 0, 31, 32 } },
        .neighbor = .west,
        .root_height = 5,
        .stock = 8,
        .next_dispatch_ms = 1100,
    }, .{ 128, 128, 128 }, time);
    try std.testing.expectEqual(bytes.len, pos);

    var tree = try Fixture.init();
    defer tree.deinit();
    const malformed = [_]struct { offset: usize, value: u8, reason: anyerror }{
        .{ .offset = section, .value = 99, .reason = error.UnsupportedVersion },
        .{ .offset = section + 1, .value = 2, .reason = error.UnsupportedVersion },
        .{ .offset = section + 3, .value = 255, .reason = error.InvalidFormat },
        .{ .offset = payload, .value = 2, .reason = error.InvalidPileLifetime },
        .{ .offset = payload + 11, .value = 255, .reason = error.InvalidFormat },
        .{ .offset = row, .value = 0, .reason = error.InvalidPileLifetime },
        .{ .offset = row + 8, .value = 128, .reason = error.OutOfBounds },
        .{ .offset = row + 20, .value = 4, .reason = error.InvalidPileLayout },
        .{ .offset = row + 22, .value = 0, .reason = error.InvalidPileStock },
        .{ .offset = row + 24, .value = 9, .reason = error.InvalidDispatchDeadline },
    };
    for (malformed) |mutation| {
        var copy = bytes;
        copy[mutation.offset] = mutation.value;
        try std.testing.expectError(mutation.reason, tree.store.beginSnapshot(1, &copy, &.{}, 0, 0));
        try std.testing.expectEqual(Phase.ready, tree.store.phase);
    }
    try std.testing.expectError(error.InvalidFormat, tree.store.beginSnapshot(1, bytes[0 .. bytes.len - 1], &.{}, 0, 0));
    try tree.store.beginSnapshot(1, &bytes, &.{}, 0, 0);
    _ = try tree.store.commitSnapshot();
    var reset = bytes;
    reset[payload] = 2;
    reset[row] = 1;
    try std.testing.expectError(error.InvalidPileLifetime, tree.store.beginSnapshot(2, &reset, &.{}, 0, 0));

    const later = format.encodeGlobal(.{ .milliseconds = 500 });
    try tree.store.beginSnapshot(2, &later, &.{}, 0, 0);
    _ = try tree.store.commitSnapshot();
    try tree.reopen();
    try std.testing.expectEqual(500, (try format.decodeGlobal(tree.store.global)).milliseconds);
    try std.testing.expectEqual(3, (try format.globalSimulation(tree.store.global)).piles.next_id);
    try std.testing.expectEqualSlices(u8, bytes[row..], (try format.globalSimulation(tree.store.global)).piles.records);
    try std.testing.expectEqual(growth_records.Snapshot{}, (try format.globalSimulation(tree.store.global)).growth);
}

test "retired planted tree lifetimes survive clock-only commits, reopen and compaction" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const a = std.testing.allocator;
    const time: format.WorldTime = .{ .milliseconds = 13 };
    const growth = @import("../tree_growth.zig");
    var state = growth.State.init(try zoneWorldSize(fixture.store.dimensions));
    defer state.deinit(a);
    const first = try state.preparePlant(a, 1, .{ 12, 11, 15 }, time);
    state.commitPlant(first);
    try std.testing.expect(state.retire(a, first.instance, .sapling));
    var bytes: [test_growth_payload + growth_records.header_size]u8 = undefined;
    try writeTestGrowthGlobal(a, &bytes, &state, time);
    try fixture.store.beginSnapshot(1, &bytes, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();
    var reset = bytes;
    reset[test_growth_payload + 2] = 1;
    try std.testing.expectError(error.InvalidTreeLifetime, fixture.store.beginSnapshot(2, &reset, &.{}, 0, 0));

    const later = format.encodeGlobal(.{ .milliseconds = 800_000 });
    try fixture.store.beginSnapshot(2, &later, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();
    try fixture.reopen();
    try fixture.store.compact();
    try fixture.reopen();
    const saved = (try format.globalSimulation(fixture.store.global)).growth;
    try std.testing.expectEqual(2, saved.next_id);
    try std.testing.expectEqual(0, saved.records.len);
}

test "tree cut order WAL keeps paid terms and prevents an order ID from being resurrected" {
    const Orders = @import("../tree_cut_orders.zig");
    const a = std.testing.allocator;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const time: format.WorldTime = .{ .milliseconds = 101, .sub_ms_ns = 808 };
    var state = Orders.State.init(try zoneWorldSize(fixture.store.dimensions));
    defer state.deinit(a);
    const record = @import("../tree_ownership.zig").Record.generated(.{ .root = .{ 12, 11, 15 }, .variant = .{ .shape_id = .compact, .quarter_turns = 0 } });
    const selection = try Orders.Selection.fromCorners(state.world_size, record.descriptor.root, .{ 12, 11, 15 });
    const order = try state.confirm(a, try state.prepareConfirmation(a, selection, .{}, &.{record}, 1));
    const pending = try testCutGlobal(a, &state, time);
    defer a.free(pending);
    const job = try state.preparePaid(order, record.instance(), time);
    state.commitPaid(job);
    const paid = try testCutGlobal(a, &state, time);
    defer a.free(paid);

    const clock = format.encodeGlobal(time);
    try fixture.store.beginSnapshot(1, &clock, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();
    const backdated = try a.dupe(u8, paid);
    defer a.free(backdated);
    const timing = backdated.len - 2 * (8 + 4);
    std.mem.writeInt(u64, backdated[timing..][0..8], job.timing.start.milliseconds - 1, .little);
    std.mem.writeInt(u64, backdated[timing + 12 ..][0..8], job.timing.deadline.milliseconds - 1, .little);
    try std.testing.expectError(error.InvalidCutOrderTransition, fixture.store.beginSnapshot(2, backdated, &.{}, 0, 0));
    try fixture.store.beginSnapshot(2, pending, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();
    try std.testing.expectError(error.InvalidCutOrderTransition, fixture.store.beginSnapshot(3, backdated, &.{}, 0, 0));
    try fixture.store.beginSnapshot(3, paid, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();
    try std.testing.expectError(error.InvalidCutOrderTransition, fixture.store.beginSnapshot(4, pending, &.{}, 0, 0));
    var premature = Orders.State.init(state.world_size);
    defer premature.deinit(a);
    premature.next_id = state.next_id;
    const early = try testCutGlobal(a, &premature, time);
    defer a.free(early);
    try std.testing.expectError(error.InvalidCutOrderTransition, fixture.store.beginSnapshot(4, early, &.{}, 0, 0));
    const later = format.encodeGlobal(job.timing.deadline);
    try fixture.store.beginSnapshot(4, &later, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();
    try fixture.reopen();
    try std.testing.expectEqualSlices(u8, (try format.globalSimulation(paid)).cuts.records, (try format.globalSimulation(fixture.store.global)).cuts.records);

    try state.finishPaid(a, job, job.timing.deadline);
    const retired = try testCutGlobal(a, &state, job.timing.deadline);
    defer a.free(retired);
    try fixture.store.beginSnapshot(5, retired, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();
    try fixture.reopen();
    try fixture.store.compact();
    try fixture.reopen();
    try std.testing.expectEqual(2, (try format.globalSimulation(fixture.store.global)).cuts.next_id);
    try std.testing.expectError(error.InvalidCutOrderLifetime, fixture.store.beginSnapshot(6, paid, &.{}, 0, 0));
}

test "tree cut order WAL enforces the worker cap between captures and allows an equal-time handoff" {
    const Orders = @import("../tree_cut_orders.zig");
    const a = std.testing.allocator;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var state = Orders.State.init(try zoneWorldSize(fixture.store.dimensions));
    defer state.deinit(a);
    const tree = @import("../tree_ownership.zig");
    const first = tree.Record.generated(.{ .root = .{ 12, 11, 15 }, .variant = .{ .shape_id = .compact, .quarter_turns = 0 } });
    const second = tree.Record.generated(.{ .root = .{ 13, 11, 15 }, .variant = .{ .shape_id = .compact, .quarter_turns = 0 } });
    const selection = try Orders.Selection.fromCorners(state.world_size, first.descriptor.root, .{ 13, 11, 15 });
    const order = try state.confirm(a, try state.prepareConfirmation(a, selection, .{}, &.{ first, second }, 1));
    const initial = try state.preparePaid(order, first.instance(), .{});
    state.commitPaid(initial);
    const previous_time: format.WorldTime = .{ .milliseconds = 10_000 };
    const previous = try testCutGlobal(a, &state, previous_time);
    defer a.free(previous);
    try fixture.store.beginSnapshot(1, previous, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();

    try state.finishPaid(a, initial, initial.timing.deadline);
    const next = try state.preparePaid(order, second.instance(), initial.timing.deadline);
    state.commitPaid(next);
    const handoff = try testCutGlobal(a, &state, next.timing.start);
    defer a.free(handoff);
    const overlap = try a.dupe(u8, handoff);
    defer a.free(overlap);
    const offset = overlap.len - 2 * (8 + 4);
    std.mem.writeInt(u64, overlap[offset..][0..8], previous_time.milliseconds, .little);
    std.mem.writeInt(u64, overlap[offset + 12 ..][0..8], previous_time.milliseconds + Orders.duration_ms, .little);
    try std.testing.expectError(error.InvalidCutOrderTransition, fixture.store.beginSnapshot(2, overlap, &.{}, 0, 0));
    try fixture.store.beginSnapshot(2, handoff, &.{}, 0, 0);
    _ = try fixture.store.commitSnapshot();
    try fixture.reopen();
    var restored = try cut_orders.restore(a, (try format.globalSimulation(fixture.store.global)).cuts, state.world_size, .{}, next.timing.start, 1);
    defer restored.deinit(a);
    try std.testing.expectEqual(next, restored.nextPaid().?);
}

fn testCutGlobal(a: std.mem.Allocator, state: *const @import("../tree_cut_orders.zig").State, time: format.WorldTime) ![]u8 {
    const payload = cut_orders.size(state.orders.count(), state.snapshot_targets);
    const bytes = try a.alloc(u8, format.global_size + format.gatherer_header_size + format.global_section_header_size + payload);
    errdefer a.free(bytes);
    bytes[0..format.global_size].* = format.encodeGlobal(time);
    std.mem.writeInt(u16, bytes[0..2], format.global_tree_version, .little);
    var pos: usize = format.global_size;
    format.put(u32, bytes, &pos, 0);
    format.put(u64, bytes, &pos, 1);
    format.put(u32, bytes, &pos, 0);
    format.put(u8, bytes, &pos, cut_orders.kind);
    format.put(u16, bytes, &pos, cut_orders.version);
    format.put(u32, bytes, &pos, @intCast(payload));
    try cut_orders.write(a, bytes, &pos, state);
    try std.testing.expectEqual(bytes.len, pos);
    return bytes;
}

const test_growth_payload = format.global_size + format.gatherer_header_size + format.global_section_header_size;

fn writeTestGrowthGlobal(a: std.mem.Allocator, bytes: []u8, state: *const @import("../tree_growth.zig").State, time: format.WorldTime) !void {
    bytes[0..format.global_size].* = format.encodeGlobal(time);
    std.mem.writeInt(u16, bytes[0..2], format.global_tree_version, .little);
    var pos: usize = format.global_size;
    format.put(u32, bytes, &pos, 0);
    format.put(u64, bytes, &pos, 1);
    format.put(u32, bytes, &pos, 0);
    format.put(u8, bytes, &pos, growth_records.kind);
    format.put(u16, bytes, &pos, growth_records.version);
    format.put(u32, bytes, &pos, @intCast(bytes.len - test_growth_payload));
    try growth_records.write(a, bytes, &pos, state, time);
    try std.testing.expectEqual(bytes.len, pos);
}

test "tree growth storage rejects duplicate roots before opening a WAL transaction" {
    const a = std.testing.allocator;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const time: format.WorldTime = .{};
    var state = @import("../tree_growth.zig").State.init(try zoneWorldSize(fixture.store.dimensions));
    defer state.deinit(a);
    for ([_][3]i64{ .{ 12, 11, 15 }, .{ 13, 11, 15 } }) |root| {
        const plant = try state.preparePlant(a, 1, root, time);
        state.commitPlant(plant);
    }
    var bytes: [test_growth_payload + growth_records.header_size + 2 * growth_records.record_size]u8 = undefined;
    try writeTestGrowthGlobal(a, &bytes, &state, time);
    const first_root = test_growth_payload + growth_records.header_size + @sizeOf(u64);
    @memcpy(bytes[first_root + growth_records.record_size ..][0..12], bytes[first_root..][0..12]);
    try std.testing.expectError(error.DuplicateTreeRoot, fixture.store.beginSnapshot(1, &bytes, &.{}, 0, 0));
    try std.testing.expectEqual(.ready, fixture.store.phase);
    try std.testing.expectEqual(0, fixture.store.sequence);
}

test "format 30 snapshots without growth reject sapling young and mature planted trees" {
    const a = std.testing.allocator;
    const ownership = @import("../tree_ownership.zig");
    const shapes = @import("../tree_shapes.zig");
    const materials = @import("trees.zig");
    const index = @import("../block_transformations.zig").index;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const layout = try @import("engine").WorldLayout.init(.{ .size_in_chunks = fixture.store.dimensions });
    const coords: @import("engine").ChunkCoords = .{ 0, 0, 1 };
    const id = layout.encodeChunkCoords(coords);
    const global = format.encodeGlobal(.{});
    try fixture.store.beginSnapshot(1, &global, &.{}, 0, 1);
    for ([_]shapes.ShapeId{ .sapling, .young, .compact, .compact }, [_]u64{ 1, 1, 1, 0 }) |shape_id, lifetime| {
        const record: ownership.Record = .{
            .descriptor = .{ .root = .{ 10, 10, 38 }, .variant = .{ .shape_id = shape_id, .quarter_turns = 0 } },
            .lifetime = lifetime,
        };
        var blocks: [format.cell_count]u8 = @splat(0);
        blocks[index(.{ 10, 10, 5 })] = 2;
        var cells = ownership.intersect(record.descriptor, &layout, coords);
        while (cells.next()) |cell| blocks[index(cell.local)] = switch (cell.role) {
            .sapling => materials.sapling_material,
            .trunk => materials.trunk_material,
            .leaf => materials.leaf_material,
        };
        const metadata = try format.encodeMetadata(a, .{ .tree_records = &.{record} });
        defer a.free(metadata);
        const encoded = try fixture.store.chunkCodec().encode(a, fixture.store.world_uuid, .{
            .id = id,
            .revision = 1,
            .is_unreachable = false,
            .blocks = &blocks,
            .metadata = metadata,
        });
        defer a.free(encoded);
        if (lifetime != 0) {
            try std.testing.expectError(error.InvalidMetadata, fixture.store.appendChunk(encoded));
        } else try fixture.store.appendChunk(encoded);
    }
    _ = try fixture.store.commitSnapshot();
    try fixture.reopen();
    try std.testing.expectEqual(1, fixture.store.index.count());
}

test "workbench production global survives clock-only commits WAL reopen and compaction" {
    const a = std.testing.allocator;
    const workbench = @import("../workbench_registration.zig");
    const production = @import("../workbench_production.zig");
    const WorldLayout = @import("engine").WorldLayout;
    var f = try Fixture.init();
    defer f.deinit();
    const layout = try WorldLayout.init(.{ .size_in_chunks = f.store.dimensions });

    var legacy: [format.global_size + 12 + 22]u8 = undefined;
    legacy[0..format.global_size].* = format.encodeGlobal(.{ .milliseconds = 10 });
    std.mem.writeInt(u16, legacy[0..2], 3, .little);
    @memcpy(legacy[format.global_size..][0..4], "WB01");
    var pos: usize = format.global_size + 4;
    format.put(u64, &legacy, &pos, 7);
    format.put(u64, &legacy, &pos, 4);
    for ([_]u32{ 12, 12, 4 }) |coordinate| format.put(u32, &legacy, &pos, coordinate);
    format.put(u8, &legacy, &pos, 1); // East
    format.put(u8, &legacy, &pos, 0); // Enabled
    try f.store.beginSnapshot(1, &legacy, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    const later = format.encodeGlobal(.{ .milliseconds = 15 });
    try f.store.beginSnapshot(2, &later, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try f.reopen();
    try std.testing.expectEqual(@as(u16, 3), get(u16, f.store.global, 0));
    try std.testing.expectEqualSlices(u8, legacy[format.global_size..], f.store.global[format.global_size..]);

    var prior = try workbench_records.Reader.init(f.store.global[format.global_size..]);
    var record = (try prior.next(&layout)).?.record;
    try std.testing.expectEqual(@as(workbench.Id, 7), prior.max_id);
    try std.testing.expectEqual(@as(workbench.Id, 4), record.id);
    try std.testing.expectEqual(workbench.Front.east, record.geometry.front);
    try std.testing.expectEqualDeep(production.State{}, record.production);
    try std.testing.expectEqual(@as(?workbench_records.Snapshot, null), try prior.next(&layout));

    try std.testing.expect(try record.production.selectRecipe(true, .planks));
    try std.testing.expect(record.production.depositInput(.tree_trunk));
    const started: format.WorldTime = .{ .milliseconds = 20, .sub_ms_ns = 100 };
    var workbench_food: production.Food = .unlimited;
    try std.testing.expect(record.production.start(true, .npc, started, started, &workbench_food));
    var state: workbench.State = .{};
    defer state.deinit(a);
    try state.restoreEntry(a, &layout, record);
    state.max_id = prior.max_id;
    const upgrade = try workbench_records.encode(a, started, &state, &.{});
    defer a.free(upgrade);
    try f.store.beginSnapshot(3, upgrade, &.{}, 0, 0);
    try f.reopen(); // The uncommitted production cut must not overwrite the registration.
    try std.testing.expectEqual(@as(u64, 2), f.store.sequence);
    try std.testing.expectEqual(@as(u16, 3), get(u16, f.store.global, 0));
    try f.store.beginSnapshot(3, upgrade, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try std.testing.expectError(error.InvalidWorkbench, f.store.beginSnapshot(4, &later, &.{}, 0, 0));

    const due = record.production.batch.?.deadline;
    try f.store.beginSnapshot(4, &format.encodeGlobal(due), &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 4), f.store.sequence);
    try std.testing.expectEqualDeep(due, try format.decodeGlobal(f.store.global));
    try std.testing.expectEqual(format.global_workbench_version, get(u16, f.store.global, 0));
    try std.testing.expectEqualSlices(u8, upgrade[format.global_size..], f.store.global[format.global_size..]);
    try f.store.compact();
    try f.reopen();
    var reader = try workbench_records.Reader.init(f.store.global[format.global_size..]);
    try std.testing.expectEqualDeep(record, (try reader.next(&layout)).?.record);
    try std.testing.expectEqualDeep(due, try format.decodeGlobal(f.store.global));
}

test "warehouse persistence commits stock cargo promises and player state at one crash boundary" {
    const a = std.testing.allocator;
    const model = @import("../warehouse_state.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var state = model.State.init(17, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 70 }, .{ 2, 2 }), .dirt);
    const destination = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 10, 70 }, .{ 2, 2 }), .dirt);
    try state.getPtr(source.identity).?.put(.dirt, 8);
    const before = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(before);
    const tick = format.encodeGlobal(.{ .milliseconds = 12 });
    const player_before = try format.encodePlayer(.{ .id = 9, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0, .inventory = @backingInt(model.BlockType.dirt) });
    const player_after = try format.encodePlayer(.{ .id = 9, .feet = .{ 1, 2, 3 }, .yaw = 0, .pitch = 0 });
    try f.store.beginSnapshotWithSimulation(1, &tick, &player_before, 1, 0, &.{}, &.{}, before);
    _ = try f.store.commitSnapshot();
    _ = try state.startDelivery(a, 1, source.identity, destination.identity, .dirt, 3);
    const traveling = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(traveling);
    try f.store.beginSnapshotWithSimulation(2, &tick, &player_after, 1, 0, &.{}, &.{}, traveling);
    try f.reopen(); // Complete payload without a commit footer owns nothing.
    try std.testing.expectEqualSlices(u8, before, f.store.warehouses);
    try std.testing.expectEqualSlices(u8, &player_before, f.store.players);
    try f.store.beginSnapshotWithSimulation(2, &tick, &player_after, 1, 0, &.{}, &.{}, traveling);
    var sync_failure: io.Faults = .{ .operation = .full_sync };
    f.store.setFaults(&sync_failure);
    try std.testing.expectError(error.Io, f.store.commitSnapshot());
    try f.reopen(); // A complete unacknowledged footer recovers the entire cut.
    try std.testing.expectEqualSlices(u8, traveling, f.store.warehouses);
    try std.testing.expectEqualSlices(u8, &player_after, f.store.players);
    _ = try state.handover(1);
    const arrived = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(arrived);
    try f.store.beginSnapshotWithSimulation(3, &tick, &player_after, 1, 0, &.{}, &.{}, arrived);
    try f.reopen();
    try std.testing.expectEqualSlices(u8, traveling, f.store.warehouses);
    var restored = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 99, .{});
    defer restored.deinit(a);
    try std.testing.expectEqual(@as(u16, 3), restored.records.get(destination.identity.id).?.incoming);
    _ = try restored.handover(1);
    _ = try restored.handover(1);
    try std.testing.expectEqual(@as(u16, 3), restored.records.get(destination.identity.id).?.stock);
    try f.store.beginSnapshotWithSimulation(3, &tick, &player_after, 1, 0, &.{}, &.{}, arrived);
    _ = try f.store.commitSnapshot();
    try f.reopen();
    try std.testing.expectEqualSlices(u8, arrived, f.store.warehouses);
}

test "warehouse timed haul persistence commits dispatch clock custody and cooldown across torn WAL and compaction" {
    const a = std.testing.allocator;
    const warehouse = @import("../warehouse_state.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var state = warehouse.State.init(17, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.registerWithRole(a, try warehouse.Geometry.fromMinimum(state.world_size, .{ 10, 10, 70 }, .{ 1, 1 }), .clay, .providing);
    const destination = try state.registerWithRole(a, try warehouse.Geometry.fromMinimum(state.world_size, .{ 13, 10, 70 }, .{ 1, 1 }), .clay, .requesting);
    try state.getPtr(source.identity).?.put(.clay, 4);
    const before = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(before);
    const initial_clock = format.encodeGlobal(.{ .milliseconds = 99 });
    const dispatch_clock = format.encodeGlobal(.{ .milliseconds = 100 });
    try f.store.beginSnapshotWithSimulation(1, &initial_clock, &.{}, 0, 0, &.{}, &.{}, before);
    _ = try f.store.commitSnapshot();
    _ = try state.startWarehouseHaulDelivery(a, 1, source.identity, destination.identity, .clay, 100);
    const schedule = state.delivery_state.records.get(1).?.warehouseHaulSchedule().?;
    const traveling = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(traveling);
    try f.store.beginSnapshotWithSimulation(2, &dispatch_clock, &.{}, 0, 0, &.{}, &.{}, traveling);
    try f.reopen();
    try std.testing.expectEqualSlices(u8, before, f.store.warehouses);
    try std.testing.expectEqual(@as(u64, 99), (try format.decodeGlobal(f.store.global)).milliseconds);
    try f.store.beginSnapshotWithSimulation(2, &dispatch_clock, &.{}, 0, 0, &.{}, &.{}, traveling);
    var sync_failure: io.Faults = .{ .operation = .full_sync };
    f.store.setFaults(&sync_failure);
    try std.testing.expectError(error.Io, f.store.commitSnapshot());
    try f.reopen();
    try std.testing.expectEqualSlices(u8, traveling, f.store.warehouses);
    try std.testing.expectEqual(@as(u64, 100), (try format.decodeGlobal(f.store.global)).milliseconds);
    var restored = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 18, .{});
    defer restored.deinit(a);
    try std.testing.expectEqualDeep(schedule, restored.delivery_state.records.get(1).?.warehouseHaulSchedule().?);
    try std.testing.expectEqual(@as(u64, 1100), restored.records.get(source.identity.id).?.next_warehouse_dispatch_ms);
    const event = restored.haul_work.peek().?;
    _ = try restored.advanceWarehouseHaulEvent(event, event.at);
    restored.haul_work.pop();
    const arrived = try warehouse_records.encodeState(a, &restored, .{});
    defer a.free(arrived);
    const arrival_clock = format.encodeGlobal(.{ .milliseconds = schedule.arrival_ms });
    try f.store.beginSnapshotWithSimulation(3, &arrival_clock, &.{}, 0, 0, &.{}, &.{}, arrived);
    try f.reopen();
    try std.testing.expectEqualSlices(u8, traveling, f.store.warehouses);
    var retried = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 19, .{});
    defer retried.deinit(a);
    const retry_event = retried.haul_work.peek().?;
    _ = try retried.advanceWarehouseHaulEvent(retry_event, retry_event.at);
    retried.haul_work.pop();
    _ = try retried.advanceWarehouseHaulEvent(retry_event, retry_event.at);
    try std.testing.expectEqual(@as(u16, 1), retried.records.get(destination.identity.id).?.stock);
    const retried_arrival = try warehouse_records.encodeState(a, &retried, .{});
    defer a.free(retried_arrival);
    try std.testing.expectEqualSlices(u8, arrived, retried_arrival);
    try f.store.beginSnapshotWithSimulation(3, &arrival_clock, &.{}, 0, 0, &.{}, &.{}, arrived);
    _ = try f.store.commitSnapshot();
    try f.store.compact();
    try f.reopen();
    var final = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 20, .{});
    defer final.deinit(a);
    try std.testing.expectEqual(@as(u64, 1100), final.records.get(source.identity.id).?.next_warehouse_dispatch_ms);
    try std.testing.expectEqual(@as(u64, 1), final.delivery_state.retired_count);
    try std.testing.expectEqual(@as(usize, 0), final.haul_work.deadlines.items.len);
    try std.testing.expectEqual(@as(u16, 1), final.records.get(destination.identity.id).?.stock);
    try std.testing.expectEqual(@as(u16, 0), final.records.get(destination.identity.id).?.incoming);
    try std.testing.expectEqual(schedule.arrival_ms, (try format.decodeGlobal(f.store.global)).milliseconds);
}

test "warehouse balance direction survives torn WAL uncertain commit and compaction without live cargo" {
    const a = std.testing.allocator;
    const warehouse = @import("../warehouse_state.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var state = warehouse.State.init(17, .{ 128, 128, 128 });
    defer state.deinit(a);
    const first = try state.register(a, try warehouse.Geometry.fromMinimum(state.world_size, .{ 10, 10, 70 }, .{ 5, 5 }), .dirt);
    const second = try state.register(a, try warehouse.Geometry.fromMinimum(state.world_size, .{ 40, 10, 70 }, .{ 5, 5 }), .dirt);
    try state.getPtr(first.identity).?.put(.dirt, 42);
    try state.getPtr(second.identity).?.put(.dirt, 30);
    const before = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(before);
    const clock_before = format.encodeGlobal(.{ .milliseconds = 99 });
    try f.store.beginSnapshotWithSimulation(1, &clock_before, &.{}, 0, 0, &.{}, &.{}, before);
    _ = try f.store.commitSnapshot();
    _ = try state.startBalancedWarehouseHaulDelivery(a, 1, first.identity, second.identity, .dirt, 100);
    const event = state.haul_work.peek().?;
    _ = try state.advanceWarehouseHaulEvent(event, event.at);
    state.haul_work.pop();
    try std.testing.expectEqual(@as(u32, 0), state.delivery_state.records.count());
    const active = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(active);
    const clock_after = format.encodeGlobal(.{ .milliseconds = event.at });
    try f.store.beginSnapshotWithSimulation(2, &clock_after, &.{}, 0, 0, &.{}, &.{}, active);
    try f.reopen();
    try std.testing.expectEqualSlices(u8, before, f.store.warehouses);
    try std.testing.expectEqual(@as(u64, 99), (try format.decodeGlobal(f.store.global)).milliseconds);
    try f.store.beginSnapshotWithSimulation(2, &clock_after, &.{}, 0, 0, &.{}, &.{}, active);
    var sync_failure: io.Faults = .{ .operation = .full_sync };
    f.store.setFaults(&sync_failure);
    try std.testing.expectError(error.Io, f.store.commitSnapshot());
    try f.reopen();
    try std.testing.expectEqualSlices(u8, active, f.store.warehouses);
    try f.store.compact();
    try f.reopen();
    var restored = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 18, .{});
    defer restored.deinit(a);
    try std.testing.expectEqual(@as(u32, 0), restored.delivery_state.records.count());
    try std.testing.expectEqual(@as(usize, 1), warehouse_records.activeBalancePairCount(&restored));
    try std.testing.expectEqual(event.at, (try format.decodeGlobal(f.store.global)).milliseconds);
    const source = restored.records.get(first.identity.id).?.identity;
    const destination = restored.records.get(second.identity.id).?.identity;
    // Ten percentage points is below idle's strict start threshold. The
    // direction retained after arrival resumes its previous source instead.
    _ = try restored.startBalancedWarehouseHaulDelivery(a, 2, source, destination, .dirt, event.at + 1000);
    try std.testing.expectEqual(@as(u32, 1), restored.delivery_state.records.count());
}

test "format 30 validates all workbench cargo routes" {
    const a = std.testing.allocator;
    const model = @import("../warehouse_state.zig");
    const Geometry = @import("../workbench_registration.zig").Geometry;
    var state = model.State.init(1, .{ 128, 128, 128 });
    defer state.deinit(a);
    const warehouse = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 45, 20, 40 }, .{ 1, 1 }), .planks);
    const producer: model.Identity = .{ .world_session = 1, .kind = .workbench, .id = 1, .lifetime = 1 };
    const consumer: model.Identity = .{ .world_session = 1, .kind = .workbench, .id = 2, .lifetime = 2 };
    const source: Geometry = .{ .middle = .{ 10, 20, 40 }, .front = .north };
    const destination: Geometry = .{ .middle = .{ 20, 20, 40 }, .front = .north };
    state.commitWorkbenchHaulDelivery(try state.prepareWorkbenchHaulDelivery(a, 1, producer, warehouse.identity, .planks, source, 0));
    const global = format.encodeGlobal(.{ .milliseconds = 1000 });
    const legacy = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(legacy);
    try validateWarehouses(a, legacy, .{ 4, 4, 4 }, .{}, &global);
    state.commitDirectWorkbenchHaulDelivery(try state.prepareDirectWorkbenchHaulDelivery(a, 2, producer, consumer, .planks, source, destination, 1000));
    const current = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(current);
    try validateWarehouses(a, current, .{ 4, 4, 4 }, .{}, &global);

    const direct = @import("../direct_workbench_geometry.zig");
    const site: model.Identity = .{ .world_session = 1, .kind = .construction, .id = 1, .lifetime = 1 };
    const target: model.Cell = .{ 30, 20, 40 };
    const range = direct.SiteRange.init(state.world_size[0], .{ .min = target, .size = .{ 1, 1, 1 } });
    const route = try direct.siteRoute(state.world_size, source, range, target);
    state.commitConstructionDelivery(a, try state.prepareDirectWorkbenchConstructionDelivery(a, 3, producer, site, .planks, try route.schedule(0, 2000)));
    const builder = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(builder);
    const later = format.encodeGlobal(.{ .milliseconds = 2000 });
    try validateWarehouses(a, builder, .{ 4, 4, 4 }, .{}, &later);
}

test "warehouse component schemas survive format 30 snapshots and role rewrite" {
    for ([_]u32{ 16, 17, 18, 19, 20, 21 }) |legacy_version| {
        const a = std.testing.allocator;
        const warehouse = @import("../warehouse_state.zig");
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        var state = warehouse.State.init(1, .{ 128, 128, 128 });
        defer state.deinit(a);
        const record = try state.registerWithRole(a, try warehouse.Geometry.fromMinimum(state.world_size, .{ 10, 10, 70 }, .{ 1, 1 }), .clay, .requesting);
        const current = try warehouse_records.encodeState(a, &state, .{});
        defer a.free(current);
        const warehouse_bytes: usize = if (legacy_version == 16) 51 else if (legacy_version == 17) 52 else 60;
        const header_bytes: usize = if (legacy_version < 19) 48 else 53;
        const legacy = try a.alloc(u8, header_bytes + warehouse_bytes);
        defer a.free(legacy);
        @memcpy(legacy[0..header_bytes], current[0..header_bytes]);
        @memcpy(legacy[header_bytes..], current[53..][0..warehouse_bytes]);
        @memcpy(legacy[0..8], switch (legacy_version) {
            16 => "ZGWARE04",
            17 => "ZGWARE05",
            18 => "ZGWARE06",
            else => "ZGWARE07",
        });
        try f.store.beginSnapshotWithSimulation(1, f.store.global, &.{}, 0, 0, &.{}, &.{}, legacy);
        _ = try f.store.commitSnapshot();
        try f.store.compact();
        try f.reopen();
        try std.testing.expectEqualSlices(u8, legacy, f.store.warehouses);
        const active = f.store.segments.items[f.store.active.?];
        try std.testing.expectEqual(format.current_write_version, get(u32, &active.header, 8));
        try f.store.beginSnapshot(2, f.store.global, &.{}, 0, 0);
        _ = try f.store.commitSnapshot();
        try f.reopen();
        try std.testing.expectEqualSlices(u8, legacy, f.store.warehouses);
        var restored = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 2, .{});
        defer restored.deinit(a);
        const changed = restored.records.getPtr(record.identity.id).?;
        try std.testing.expectEqual(if (legacy_version == 16) warehouse.Role.normal else .requesting, changed.role);
        try std.testing.expectEqual(@as(u64, 0), changed.next_warehouse_dispatch_ms);
        _ = try changed.setRole(.providing);
        const upgraded = try warehouse_records.encodeState(a, &restored, .{});
        defer a.free(upgraded);
        try f.store.beginSnapshotWithSimulation(3, f.store.global, &.{}, 0, 0, &.{}, &.{}, upgraded);
        _ = try f.store.commitSnapshot();
        try f.reopen();
        var final = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 3, .{});
        defer final.deinit(a);
        try std.testing.expectEqual(warehouse.Role.providing, final.records.get(record.identity.id).?.role);
        var header: [120]u8 = undefined;
        try f.store.base.read(&header, 0);
        try std.testing.expectEqual(format.current_write_version, get(u32, &header, 8));
    }
}

test "format 30 initial anchor survives repeated reopen and detached compaction" {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    var f = try Fixture.init();
    defer f.deinit();
    const initial_digest = f.store.digest;
    try f.store.compact();
    for (0..2) |_| try f.reopen();
    {
        var compaction = try f.store.prepareCompaction();
        defer compaction.deinit();
        try compaction.run();
        try f.store.installCompaction(&compaction);
    }
    try f.reopen();
    var header: [120]u8 = undefined;
    try f.store.base.read(&header, 0);
    try std.testing.expectEqual(format.current_write_version, get(u32, &header, 8));
    try std.testing.expectEqual(initial_digest, f.store.digest);
    try f.store.beginSnapshot(1, f.store.global, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try f.reopen();
    try f.store.base.read(&header, 0);
    try std.testing.expectEqual(format.current_write_version, get(u32, &header, 8));
}

test "construction persistence recovers accepted cargo refund room and deadlines across torn WAL and compaction" {
    const a = std.testing.allocator;
    const model = @import("../warehouse_state.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var state = model.State.init(17, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 70 }, .{ 1, 1 }), .dirt);
    try state.getPtr(source.identity).?.put(.dirt, 6);
    const before = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(before);
    const dispatch_time = format.encodeGlobal(.{ .milliseconds = 100 });
    try f.store.beginSnapshotWithSimulation(1, &dispatch_time, &.{}, 0, 0, &.{}, &.{}, before);
    _ = try f.store.commitSnapshot();
    const site: model.Identity = .{ .world_session = 17, .kind = .construction, .id = 99, .lifetime = 199 };
    state.commitConstructionDelivery(a, try state.prepareConstructionDelivery(a, 1, source.identity, site, .dirt, .{
        .target_cell = .{ 20, 10, 71 },
        .cell_index = 3,
        .pickup = .{ 11, 10, 70 },
        .dispatch_ms = 100,
        .arrival_ms = 5600,
        .finish_ms = 8600,
        .food_cost = 48,
    }));
    const accepted = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(accepted);
    const malformed = try a.dupe(u8, accepted);
    defer a.free(malformed);
    malformed[malformed.len - 1] = 1;
    try std.testing.expectError(error.InvalidWarehouse, f.store.beginSnapshotWithSimulation(2, &dispatch_time, &.{}, 0, 0, &.{}, &.{}, malformed));
    try std.testing.expectEqual(Phase.ready, f.store.phase);
    try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
    try f.store.beginSnapshotWithSimulation(2, &dispatch_time, &.{}, 0, 0, &.{}, &.{}, accepted);
    try f.reopen();
    try std.testing.expectEqualSlices(u8, before, f.store.warehouses);
    try f.store.beginSnapshotWithSimulation(2, &dispatch_time, &.{}, 0, 0, &.{}, &.{}, accepted);
    _ = try f.store.commitSnapshot();
    {
        var compact = try f.store.prepareCompaction();
        defer compact.deinit();
        try compact.run();
        try f.store.installCompaction(&compact);
    }
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 100), (try format.decodeGlobal(f.store.global)).milliseconds);
    var restored = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 99, .{});
    defer restored.deinit(a);
    try std.testing.expectEqual(@as(u16, 5), restored.records.get(1).?.stock);
    try std.testing.expectEqual(@as(u16, 1), restored.records.get(1).?.refund_slots);
    try std.testing.expectEqual(@as(u32, 1), restored.records.get(1).?.obligations);
    try std.testing.expectEqual(@as(u64, 8600), restored.construction_work.peek().?.at);
    const job = restored.delivery_state.records.get(1).?;
    try std.testing.expectEqual(@as(u16, 1), job.cargo);
    try std.testing.expectEqual(@as(u16, 0), job.remaining_promise);
    try std.testing.expectEqual(@as(u64, 99), job.intent.destination.world_session);
    restored.commitConstructionFinish(try restored.prepareConstructionFinish(1), true);
    restored.construction_work.pop();
    const refunded = try warehouse_records.encodeState(a, &restored, .{});
    defer a.free(refunded);
    const finish_time = format.encodeGlobal(.{ .milliseconds = 8600 });
    try f.store.beginSnapshotWithSimulation(3, &finish_time, &.{}, 0, 0, &.{}, &.{}, refunded);
    try f.reopen();
    try std.testing.expectEqualSlices(u8, accepted, f.store.warehouses);
    try f.store.beginSnapshotWithSimulation(3, &finish_time, &.{}, 0, 0, &.{}, &.{}, refunded);
    _ = try f.store.commitSnapshot();
    try f.reopen();
    var final = try warehouse_records.decodeState(a, f.store.warehouses, state.world_size, 100, .{});
    defer final.deinit(a);
    try std.testing.expectEqual(@as(u16, 6), final.records.get(1).?.stock);
    try std.testing.expectEqual(@as(u16, 0), final.records.get(1).?.refund_slots);
    try std.testing.expectEqual(@as(u64, 1), final.delivery_state.retired_count);
    try std.testing.expectEqual(@as(u32, 0), final.delivery_state.records.count());
}

test "warehouse persistence retains unchanged snapshots and freezes compaction generations" {
    const a = std.testing.allocator;
    const model = @import("../warehouse_state.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var state = model.State.init(17, .{ 128, 128, 128 });
    defer state.deinit(a);
    _ = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 70 }, .{ 2, 2 }), .pallet);
    const initial = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(initial);
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    try f.store.beginSnapshotWithSimulation(1, &tick, &.{}, 0, 0, &.{}, &.{}, initial);
    _ = try f.store.commitSnapshot();
    const segment = f.store.segments.items[f.store.active.?];
    const start = segment.end;
    try f.store.beginSnapshot(2, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try std.testing.expectEqual(@as(u64, 84 + format.global_size + 8 + 8 + 8 + 8 + 56), f.store.segments.items[f.store.active.?].end - start);
    try std.testing.expectEqualSlices(u8, initial, f.store.warehouses);
    var compact = try f.store.prepareCompaction();
    var compact_alive = true;
    defer if (compact_alive) compact.deinit();
    try f.store.beginSnapshotWithSimulation(3, &tick, &.{}, 0, 0, &.{}, &.{}, &.{});
    _ = try f.store.commitSnapshot();
    try compact.run();
    try f.store.installCompaction(&compact);
    try std.testing.expectEqualSlices(u8, initial, compact.store.warehouses);
    try std.testing.expectEqual(@as(usize, 0), f.store.warehouses.len);
    compact.deinit();
    compact_alive = false;
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 3), f.store.sequence);
    try std.testing.expectEqual(@as(usize, 0), f.store.warehouses.len);
}

test "food freight clock-only captures retire expired pair directions on reopen" {
    const a = std.testing.allocator;
    const model = @import("../warehouse_state.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var state = model.State.init(17, .{ 128, 128, 128 });
    defer state.deinit(a);
    const source = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 40, 31 }, .{ 1, 1 }), .food_crate);
    const destination = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 20, 40, 31 }, .{ 1, 1 }), .food_crate);
    try state.getPtr(source.identity).?.putFood(try .init(.init(1000)), .zero);
    try state.getPtr(source.identity).?.putFood(try .init(.init(300)), .zero);
    try state.getPtr(destination.identity).?.putFood(try .init(.init(1000)), .zero);
    const pair = model.balance_pairs.Pair.init(source.identity, destination.identity);
    try state.restoreBalancePair(a, pair, .first_to_second);

    const bytes = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(bytes);
    try std.testing.expect(warehouse_records.hasFoodFreight(bytes));
    const initial = format.encodeGlobal(.{});
    try f.store.beginSnapshotWithSimulation(1, &initial, &.{}, 0, 0, &.{}, &.{}, bytes);
    _ = try f.store.commitSnapshot();
    for ([_]u64{ 1, 2 }) |ticks| {
        const time: food.Time = .{ .milliseconds = ticks * food.decay_interval_ms };
        const global = format.encodeGlobal(time);
        try f.store.beginSnapshot(ticks + 1, &global, &.{}, 0, 0);
        _ = try f.store.commitSnapshot();
        try f.reopen();
        try std.testing.expectEqualDeep(time, try format.decodeGlobal(f.store.global));
        try std.testing.expectEqualSlices(u8, bytes, f.store.warehouses);
        var reopened = try warehouse_records.decodeStateAt(a, f.store.warehouses, state.world_size, 19, .{}, .at(time));
        defer reopened.deinit(a);
        try std.testing.expectEqual(@as(usize, @intFromBool(ticks == 1)), reopened.balance_state.count());
    }

    try f.store.compact();
    try f.reopen();
    var compacted = try warehouse_records.decodeStateAt(a, f.store.warehouses, state.world_size, 20, .{}, .at(try format.decodeGlobal(f.store.global)));
    defer compacted.deinit(a);
    try std.testing.expectEqual(0, compacted.balance_state.count());
}

test "warehouse persistence preparation failures preserve the preceding durable cut" {
    const a = std.testing.allocator;
    const model = @import("../warehouse_state.zig");
    var f = try Fixture.init();
    defer f.deinit();
    var state = model.State.init(17, .{ 128, 128, 128 });
    defer state.deinit(a);
    const record = try state.register(a, try model.Geometry.fromMinimum(state.world_size, .{ 10, 10, 70 }, .{ 2, 2 }), .dirt);
    const before = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(before);
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    try f.store.beginSnapshotWithSimulation(1, &tick, &.{}, 0, 0, &.{}, &.{}, before);
    _ = try f.store.commitSnapshot();
    try state.getPtr(record.identity).?.put(.dirt, 1);
    try state.touch();
    const changed = try warehouse_records.encodeState(a, &state, .{});
    defer a.free(changed);
    const malformed = try a.dupe(u8, changed);
    defer a.free(malformed);
    malformed[53 + 35] = 1; // An incoming promise without its accepted task.
    try std.testing.expectError(error.InvalidObligations, f.store.beginSnapshotWithSimulation(2, &tick, &.{}, 0, 0, &.{}, &.{}, malformed));
    try std.testing.expectEqual(Phase.ready, f.store.phase);
    var succeeded = false;
    var failures: usize = 0;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        f.store.allocator = failing.allocator();
        const attempt = f.store.beginSnapshotWithSimulation(2, &tick, &.{}, 0, 0, &.{}, &.{}, changed);
        f.store.allocator = a;
        if (attempt) |_| {
            try f.store.cancelSnapshot();
            succeeded = true;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(Phase.ready, f.store.phase);
            try std.testing.expect(f.store.transaction == null);
            failures += 1;
        }
        try std.testing.expectEqualSlices(u8, before, f.store.warehouses);
        try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
        if (succeeded) break;
    }
    // Every actual allocation before the first successful preparation was exercised.
    try std.testing.expect(succeeded and failures != 0);
    try f.store.beginSnapshotWithSimulation(2, &tick, &.{}, 0, 0, &.{}, &.{}, changed);
    _ = try f.store.commitSnapshot();
    try f.reopen();
    try std.testing.expectEqualSlices(u8, changed, f.store.warehouses);
}

test "torn append and failed truncation/fullflush require successful repair before retry" {
    var f = try Fixture.init();
    defer f.deinit();
    const tick = format.encodeGlobal(.{ .milliseconds = 12 });
    var fault: io.Faults = .{ .operation = .write, .partial_write = 17 };
    f.store.setFaults(&fault);
    try std.testing.expectError(error.Io, f.store.beginSnapshot(1, &tick, &.{}, 0, 0));
    try std.testing.expectEqual(Phase.repair_required, f.store.phase);
    try std.testing.expectError(error.WriterBusy, f.store.rotate());
    fault = .{ .operation = .truncate };
    try std.testing.expectError(error.Io, f.store.repair());
    try std.testing.expectEqual(Phase.repair_required, f.store.phase);
    fault = .{ .operation = .full_sync };
    try std.testing.expectError(error.Io, f.store.repair());
    try std.testing.expectEqual(Phase.repair_required, f.store.phase);
    try f.store.repair();
    try f.store.beginSnapshot(2, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 2), f.store.sequence);
}

test "failed commit synchronization is unacknowledged and repaired to memory boundary" {
    var f = try Fixture.init();
    defer f.deinit();
    const tick = format.encodeGlobal(.{ .milliseconds = 12 });
    try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
    var fault: io.Faults = .{ .operation = .full_sync };
    f.store.setFaults(&fault);
    try std.testing.expectError(error.Io, f.store.commitSnapshot());
    try std.testing.expectEqual(@as(u64, 0), f.store.sequence);
    try std.testing.expectEqual(Phase.repair_required, f.store.phase);
    try f.store.repair();
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 0), f.store.sequence);
}

test "restart may recover complete unacknowledged commit after sync error" {
    var f = try Fixture.init();
    defer f.deinit();
    const tick = format.encodeGlobal(.{ .milliseconds = 12 });
    try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
    var fault: io.Faults = .{ .operation = .full_sync };
    f.store.setFaults(&fault);
    try std.testing.expectError(error.Io, f.store.commitSnapshot());
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
}

test "compaction primitive failures preserve committed state across restart" {
    for ([_]io.Operation{ .write, .full_sync, .rename, .directory_sync, .remove }) |operation| {
        var f = try Fixture.init();
        defer f.deinit();
        const tick = format.encodeGlobal(.{ .milliseconds = 99 });
        try f.store.beginSnapshot(7, &tick, &.{}, 0, 0);
        _ = try f.store.commitSnapshot();
        var fault: io.Faults = .{ .operation = operation };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.compact());
        try f.reopen();
        try std.testing.expectEqual(@as(u64, 7), f.store.sequence);
        try std.testing.expectEqual(@as(u64, 99), (try format.decodeGlobal(f.store.global)).milliseconds);
    }
}

test "incomplete final transaction is excluded but complete digest corruption is fatal" {
    var f = try Fixture.init();
    defer f.deinit();
    const tick = format.encodeGlobal(.{ .milliseconds = 20 });
    try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try f.store.beginSnapshot(2, &tick, &.{}, 0, 0);
    // Crash before the footer: restart validates and retains snapshot one.
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
    try f.store.beginSnapshot(3, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    const segment = f.store.segments.items[f.store.active.?];
    const before = try segment.file.size();
    var bad: [1]u8 = undefined;
    try segment.file.read(&bad, before - 1);
    bad[0] ^= 0xff;
    try segment.file.write(&bad, before - 1);
    try segment.file.sync();
    // Keep the owner object alive so cleanup can preserve evidence after failed open.
    const path = f.path;
    f.store.deinit();
    try std.testing.expectError(error.Corruption, Store.open(std.testing.allocator, path, .{}));
    // Reconstruct the test-only cleanup owner without loading corrupt history.
    const dir = try io.Directory.open(path);
    const raw = try dir.file("world.base", false);
    f.store = .{ .allocator = std.testing.allocator, .directory = dir, .limits = .{}, .world_uuid = @splat(0), .dimensions = .{ 4, 4, 4 }, .descriptor = try std.testing.allocator.alloc(u8, 0), .global = try std.testing.allocator.alloc(u8, 0), .players = try std.testing.allocator.alloc(u8, 0), .player_count = 0, .sequence = 0, .digest = @splat(0), .base = raw, .base_sequence = 0, .index = std.AutoHashMap(u32, Location).init(std.testing.allocator) };
    const wal_names = try dir.names(std.testing.allocator, 128);
    defer std.testing.allocator.free(wal_names);
    for (wal_names) |name| {
        defer std.testing.allocator.free(name);
        const z = try std.testing.allocator.dupeSentinel(u8, name, 0);
        defer std.testing.allocator.free(z);
        const wal = try dir.file(z, false);
        defer wal.close();
        try std.testing.expectEqual(before, try wal.size());
    }
}

test "detached cancellation preserves inputs and newer WAL commits" {
    var f = try Fixture.init();
    defer f.deinit();
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    var compact = try f.store.prepareCompaction();
    compact.cancel();
    try std.testing.expectError(error.Cancelled, compact.run());
    f.store.abandonCompaction();
    compact.deinit();
    try f.store.beginSnapshot(2, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 2), f.store.sequence);
}

test "rotation establishes complete headers before admission and retries uncertain barriers" {
    for ([_]io.Operation{ .write, .full_sync, .rename, .directory_sync }) |operation| {
        var f = try Fixture.init();
        defer f.deinit();
        const tick = format.encodeGlobal(.{ .milliseconds = 1 });
        try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
        _ = try f.store.commitSnapshot();
        var fault: io.Faults = .{ .operation = operation, .partial_write = 23 };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.rotate());
        f.store.setFaults(null);
        // Retrying is required before a transaction can be acknowledged.
        try f.store.beginSnapshot(2, &tick, &.{}, 0, 0);
        _ = try f.store.commitSnapshot();
        try f.reopen();
        try std.testing.expectEqual(@as(u64, 2), f.store.sequence);
    }
}

test "old indexed read handles survive replacement while latest catalog tracks exact revisions" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = std.testing.allocator;
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    var blocks: [32768]u8 = @splat(0);
    blocks[3] = 1;
    const first = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 1, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = &format.empty_metadata });
    defer a.free(first);
    try f.store.beginSnapshot(1, &tick, &.{}, 0, 1);
    try f.store.appendChunk(first);
    _ = try f.store.commitSnapshot();
    try f.store.compact();
    var catalog = try f.store.snapshotCatalog();
    var read = (try catalog.prepareRead(1)).?;
    defer read.deinit();
    catalog.deinit();
    blocks[3] = 2;
    const second = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 1, .revision = 2, .is_unreachable = true, .blocks = &blocks, .metadata = &format.empty_metadata });
    defer a.free(second);
    try f.store.beginSnapshot(2, &tick, &.{}, 0, 1);
    try f.store.appendChunk(second);
    _ = try f.store.commitSnapshot();
    try std.testing.expectEqual(@as(?u64, null), f.store.baseRevision(1));
    var compact = try f.store.prepareCompaction();
    defer compact.deinit();
    try compact.run();
    try f.store.installCompaction(&compact);
    const old = try read.read(a);
    defer a.free(old);
    try std.testing.expectEqualSlices(u8, first, old);
    var latest = try f.store.snapshotCatalog();
    defer latest.deinit();
    try std.testing.expectEqual(@as(?u64, 2), latest.revision(1));
    var current = (try latest.prepareRead(1)).?;
    defer current.deinit();
    const bytes = try current.read(a);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, second, bytes);
    // Corruption after startup is checked on every indexed read.
    const bad: [1]u8 = .{bytes[bytes.len - 1] ^ 0xff};
    try current.file.write(&bad, current.offset + current.length - 1);
    if (current.read(a)) |unexpected| {
        a.free(unexpected);
        return error.ExpectedChecksumMismatch;
    } else |err| try std.testing.expectEqual(error.ChecksumMismatch, err);
}

test "missing committed predecessor fails without deleting surviving evidence" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = std.testing.allocator;
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    const missing = try a.dupeSentinel(u8, f.store.segments.items[f.store.active.?].name, 0);
    defer a.free(missing);
    try f.store.rotate();
    try f.store.beginSnapshot(2, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    try f.store.directory.remove(missing);
    f.store.deinit();
    try std.testing.expectError(error.MissingCommittedDependency, Store.open(a, f.path, .{}));
    // The surviving WAL must remain untouched. Build only a cleanup owner.
    const dir = try io.Directory.open(f.path);
    const raw = try dir.file("world.base", false);
    f.store = .{ .allocator = a, .directory = dir, .limits = .{}, .world_uuid = @splat(0), .dimensions = .{ 4, 4, 4 }, .descriptor = try a.alloc(u8, 0), .global = try a.alloc(u8, 0), .players = try a.alloc(u8, 0), .player_count = 0, .sequence = 0, .digest = @splat(0), .base = raw, .base_sequence = 0, .index = std.AutoHashMap(u32, Location).init(a) };
    const names = try dir.names(a, 128);
    defer a.free(names);
    defer for (names) |name| a.free(name);
    try std.testing.expectEqual(@as(usize, 1), names.len);
}

test "modeled power loss distinguishes unacknowledged sync survival and validates logical snapshot contents" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |failed_sync_survives| for ([_]io.Model.Survival{ .lose_unsynced, .survive_unsynced }) |survival| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        var blocks: [32768]u8 = @splat(0);
        blocks[9] = 2;
        const record = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 2, .revision = 37, .is_unreachable = true, .blocks = &blocks, .metadata = &format.empty_metadata });
        defer a.free(record);
        const player = try format.encodePlayer(.{ .id = 99, .feet = .{ 12.5, 1.5, 2.5 }, .yaw = 0.25, .pitch = -0.5 });
        const tick = format.encodeGlobal(.{ .milliseconds = 321 });
        try f.store.beginSnapshot(8, &tick, &player, 1, 1);
        try f.store.appendChunk(record);
        model.failed_sync_survives = failed_sync_survives;
        var fault: io.Faults = .{ .operation = .full_sync };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.commitSnapshot());
        try std.testing.expectEqual(@as(u64, 0), f.store.sequence);
        f.store.setFaults(null);
        try model.crash(survival);
        f.store.deinit();
        f.store = try Store.open(a, f.path, .{});
        const survives = failed_sync_survives or survival == .survive_unsynced;
        try std.testing.expectEqual(@as(u64, if (survives) 8 else 0), f.store.sequence);
        try std.testing.expectEqual(@as(u64, if (survives) 321 else 0), (try format.decodeGlobal(f.store.global)).milliseconds);
        try std.testing.expectEqual(@as(u64, if (survives) 1 else 0), f.store.player_count);
        const loaded = try f.store.readChunk(a, 2);
        if (survives) {
            defer a.free(loaded.?);
            var decoded = try format.decodeChunk(a, f.store.world_uuid, loaded.?, f.store.dimensions);
            defer decoded.deinit(a);
            try std.testing.expectEqualSlices(u8, &blocks, decoded.blocks);
            try std.testing.expectEqual(@as(u64, 37), decoded.revision);
            try std.testing.expect(decoded.is_unreachable);
            const restored = try format.decodePlayer(f.store.players);
            try std.testing.expectEqual(@as(u64, 99), restored.id);
            try std.testing.expectEqual(@as(f64, 12.5), restored.feet[0]);
            try std.testing.expectEqual(@as(f32, -0.5), restored.pitch);
        } else try std.testing.expect(loaded == null);
    };
}

test "modeled rename before directory barrier and reappearing retired segments retain committed state" {
    const a = std.testing.allocator;
    for ([_]usize{ 0, 1 }) |failed_directory_barrier| for ([_]io.Model.Survival{ .lose_unsynced, .survive_unsynced }) |survival| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        const tick = format.encodeGlobal(.{ .milliseconds = 123 });
        try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
        _ = try f.store.commitSnapshot();
        var fault: io.Faults = .{ .operation = .directory_sync, .after = failed_directory_barrier };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.compact());
        f.store.setFaults(null);
        try model.crash(survival);
        f.store.deinit();
        // Inspect the modeled namespace before recovery mutates it: this checks
        // the syscall ordering itself, rather than asserting a separate protocol.
        const base_id = try model.open("world.base", false);
        var header: [120]u8 = undefined;
        try model.read(base_id, &header, 0);
        model.close(base_id);
        const expected_base: u64 = if (failed_directory_barrier == 0 and survival == .lose_unsynced) 0 else 1;
        try std.testing.expectEqual(expected_base, get(u64, &header, 40));
        const names = try model.names(a, 128);
        defer {
            for (names) |name| a.free(name);
            a.free(names);
        }
        if (survival == .lose_unsynced) try std.testing.expect(names.len > 0);
        if (failed_directory_barrier == 1 and survival == .survive_unsynced) try std.testing.expectEqual(@as(usize, 0), names.len);
        f.store = try Store.open(a, f.path, .{});
        try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
        try std.testing.expectEqual(@as(u64, 123), (try format.decodeGlobal(f.store.global)).milliseconds);
    };
}

test "modeled unsynced partial appends and repaired lengths obey power-loss boundaries" {
    const a = std.testing.allocator;
    for ([_]io.Model.Survival{ .lose_unsynced, .survive_unsynced }) |survival| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        const tick = format.encodeGlobal(.{ .milliseconds = 1 });
        try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
        _ = try f.store.commitSnapshot();
        var fault: io.Faults = .{ .operation = .write, .partial_write = 25 };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.beginSnapshot(2, &tick, &.{}, 0, 0));
        f.store.setFaults(null);
        try model.crash(survival);
        f.store.deinit();
        f.store = try Store.open(a, f.path, .{});
        try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
        try f.store.beginSnapshot(3, &tick, &.{}, 0, 0);
        try f.store.cancelSnapshot();
        try model.crash(survival);
        f.store.deinit();
        f.store = try Store.open(a, f.path, .{});
        try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
    }
}

test "modeled crash releases stable ownership while live compaction references retain it" {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    var f = try Fixture.init();
    defer f.deinit();
    var compact = try f.store.prepareCompaction();
    f.store.deinit();
    try std.testing.expectError(error.Busy, Store.open(a, f.path, .{}));
    try model.crash(.lose_unsynced);
    compact.deinit();
    f.store = try Store.open(a, f.path, .{});
}

test "snapshot zero includes initial overrides and canonical players and survives reopen" {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    const uuid: Uuid = @splat(0x4a);
    const descriptor = try format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = 2, .seed = 0, .settings = &format.flat_settings });
    defer a.free(descriptor);
    var blocks: [32768]u8 = @splat(0);
    blocks[17] = 1;
    const encoded = try (format.ChunkCodec{ .dimensions = .{ 4, 4, 4 } }).encode(a, uuid, .{ .id = 2, .revision = 9, .is_unreachable = true, .blocks = &blocks, .metadata = &format.empty_metadata });
    defer a.free(encoded);
    const player = try format.encodePlayer(.{ .id = 17, .feet = .{ 1, 2, 3 }, .yaw = 0.5, .pitch = 0.25 });
    const tick = format.encodeGlobal(.{ .milliseconds = 7 });
    var store = try Store.create(a, "model", .{ .world_uuid = uuid, .descriptor = descriptor, .global = &tick, .players = &player, .player_count = 1, .chunks = &.{encoded} }, .{});
    const initial_digest = store.digest;
    store.deinit();
    try model.crash(.lose_unsynced);
    store = try Store.open(a, "model", .{});
    defer store.deinit();
    try std.testing.expectEqualSlices(u8, &initial_digest, &store.digest);
    try std.testing.expectEqual(@as(u64, 0), store.sequence);
    try std.testing.expectEqual(@as(u64, 7), (try format.decodeGlobal(store.global)).milliseconds);
    const record = (try store.readChunk(a, 2)).?;
    defer a.free(record);
    try std.testing.expectEqualSlices(u8, encoded, record);
    try std.testing.expectEqualSlices(u8, &player, store.players);
}

test "natural and seeded flat identities survive durable creation and reopen" {
    const a = std.testing.allocator;
    const natural_settings = format.encodeNaturalSettings(.{ .climate_displacement = 112, .island_count = 10 });
    const descriptors = [_]format.Descriptor{
        .{ .dimensions = .{ 4, 4, 4 }, .generator_id = format.generator_id, .seed = 0x123456789abcdef0, .settings = &format.flat_settings },
        .{ .dimensions = .{ 2048, 1024, 32 }, .generator_id = format.generator_id, .seed = 0xfedcba9876543210, .settings = &natural_settings },
    };
    for (descriptors) |descriptor| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        const encoded_descriptor = try format.encodeDescriptor(a, descriptor);
        defer a.free(encoded_descriptor);
        const global = format.encodeGlobal(.{});
        var store = try Store.create(a, "model", .{ .world_uuid = @splat(0x6b), .descriptor = encoded_descriptor, .global = &global, .players = &.{}, .player_count = 0 }, .{});
        store.deinit();
        try model.crash(.lose_unsynced);
        store = try Store.open(a, "model", .{});
        defer store.deinit();
        const restored = try format.decodeDescriptor(store.descriptor);
        try std.testing.expectEqualDeep(descriptor, restored);
        try format.validateRuntimeIdentity(restored, descriptor.dimensions, descriptor.seed, try format.decodeGeneratorSettings(descriptor.settings));
    }
}

test "checksummed invalid descriptors fail before recovery or source retirement" {
    const a = std.testing.allocator;
    const Case = struct { offset: usize, value: u8, expected: anyerror };
    for ([_]Case{
        .{ .offset = 120, .value = 2, .expected = error.UnsupportedVersion },
        .{ .offset = 122, .value = 2, .expected = error.UnsupportedVersion },
        .{ .offset = 124, .value = 16, .expected = error.UnsupportedVersion },
        .{ .offset = 126, .value = 3, .expected = error.InvalidDescriptor },
        .{ .offset = 138, .value = 0, .expected = error.InvalidDescriptor },
        .{ .offset = 139, .value = 0, .expected = error.UnsupportedGenerator },
        .{ .offset = 139, .value = 1, .expected = error.UnsupportedGenerator },
        .{ .offset = 139, .value = 3, .expected = error.UnsupportedGenerator },
        .{ .offset = 141, .value = 1, .expected = error.UnsupportedVersion },
        .{ .offset = 157, .value = 255, .expected = error.UnsupportedGenerator },
        .{ .offset = 158, .value = 61, .expected = error.InvalidDescriptor },
    }) |case| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        const base = try f.store.base.duplicate();
        defer base.close();
        const size = try base.size();
        f.store.deinit();
        try base.write(&.{case.value}, case.offset);
        const digest = try hashFile(base, size - 32, "ZGW-BASE-1\x00", null);
        try base.write(&digest, size - 32);
        try base.sync();
        const before = try readAlloc(a, base, 0, size);
        defer a.free(before);
        const before_names = model.working.items.len;
        try std.testing.expectError(case.expected, Store.open(a, f.path, .{}));
        const after = try readAlloc(a, base, 0, size);
        defer a.free(after);
        try std.testing.expectEqualSlices(u8, before, after);
        try std.testing.expectEqual(before_names, model.working.items.len);
        a.free(f.path);
    }
}

test "format 30 base loading rejects malformed tree metadata in a saved chunk" {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    var f = try Fixture.init();
    defer a.free(f.path);
    {
        defer f.store.deinit();
        const blocks = @as([format.cell_count]u8, @splat(0));
        const encoded = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{
            .id = 1,
            .revision = 1,
            .is_unreachable = false,
            .blocks = &blocks,
            .metadata = &format.empty_metadata,
        });
        defer a.free(encoded);
        try f.store.beginSnapshot(1, f.store.global, &.{}, 0, 1);
        try f.store.appendChunk(encoded);
        _ = try f.store.commitSnapshot();
        try f.store.compact();

        // Change only the catalog version in an otherwise valid chunk frame.
        const metadata_offset = encoded.len - 32 - format.empty_metadata.len;
        encoded[metadata_offset + format.chunk_section_header_size] = 255;
        const chunk_digest = format.hash("ZGW-CHUNK-1\x00", &.{ &f.store.world_uuid, encoded[0 .. encoded.len - 32] });
        @memcpy(encoded[encoded.len - 32 ..], &chunk_digest);
        try f.store.base.write(encoded, f.store.index.get(1).?.offset);
        const footer = (try f.store.base.size()) - 32;
        const base_digest = try hashFile(f.store.base, footer, "ZGW-BASE-1\x00", null);
        try f.store.base.write(&base_digest, footer);
        try f.store.base.sync();
    }
    try std.testing.expectError(error.InvalidMetadata, Store.open(a, f.path, .{}));
}

test "controlled commit rejects before hash mutation and durable footer I/O" {
    var f = try Fixture.init();
    defer f.deinit();
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
    const before = try f.store.segments.items[f.store.active.?].file.size();
    var allowed = false;
    const Gate = struct {
        fn authorize(context: *anyopaque) bool {
            const value: *bool = @ptrCast(@alignCast(context));
            return value.*;
        }
    };
    try std.testing.expectError(error.Cancelled, f.store.commitSnapshotControlled(&allowed, Gate.authorize));
    try std.testing.expectEqual(Phase.appending, f.store.phase);
    try std.testing.expectEqual(before, try f.store.segments.items[f.store.active.?].file.size());
    allowed = true;
    _ = try f.store.commitSnapshotControlled(&allowed, Gate.authorize);
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
}

test "native file offsets and durable sparse lengths exceed four GiB" {
    var f = try Fixture.init();
    defer f.deinit();
    const file = try f.store.directory.file("large.tmp", true);
    defer file.close();
    defer f.store.directory.remove("large.tmp") catch {};
    const offset: u64 = (@as(u64, 1) << 32) + 17;
    const bytes = [_]u8{ 1, 2, 3, 4 };
    try file.write(&bytes, offset);
    try file.sync();
    try std.testing.expectEqual(offset + bytes.len, try file.size());
    var restored: [4]u8 = undefined;
    try file.read(&restored, offset);
    try std.testing.expectEqualSlices(u8, &bytes, &restored);
    try file.truncate(offset + 2);
    try file.sync();
    try std.testing.expectEqual(offset + 2, try file.size());
}

test "world clock modeled crash never publishes half a multi-chunk snapshot or its global/player state" {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    var f = try Fixture.init();
    defer f.deinit();
    var blocks: [32768]u8 = @splat(0);
    blocks[0] = 255;
    const player1 = try format.encodePlayer(.{ .id = 1, .feet = .{ 1, 2, 3 }, .yaw = 0, .pitch = 0, .inventory = 2 });
    const first_time: format.WorldTime = .{ .milliseconds = 16, .sub_ms_ns = 666_666 };
    const tick1 = format.encodeGlobal(first_time);
    try f.store.beginSnapshot(1, &tick1, &player1, 1, 2);
    for (0..2) |section| {
        const metadata = try format.encodeMetadata(a, .{ .roads = &.{.{ .formation = .{ .high_endpoint = .{ 32, 0, 0 }, .direction = 1, .length = 2, .section = @intCast(section) } }}, .construction = &.{0}, .timers = &.{.{ .cell = 0, .kind = 1, .deadline = 100 }} });
        defer a.free(metadata);
        const record = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = @intCast(section), .revision = 1, .is_unreachable = section == 1, .blocks = &blocks, .metadata = metadata });
        defer a.free(record);
        try f.store.appendChunk(record);
    }
    _ = try f.store.commitSnapshot();
    const player2 = try format.encodePlayer(.{ .id = 1, .feet = .{ 9, 9, 9 }, .yaw = 1, .pitch = 1, .inventory = 8 });
    const tick2 = format.encodeGlobal(.{ .milliseconds = 16, .sub_ms_ns = 666_667 });
    try f.store.beginSnapshot(2, &tick2, &player2, 1, 2);
    @memset(&blocks, 0);
    const changed = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 2, .is_unreachable = false, .blocks = &blocks, .metadata = &format.empty_metadata });
    defer a.free(changed);
    try f.store.appendChunk(changed);
    // All unsynced bytes survive, including one newer chunk and newer global/player
    // records. The missing second chunk/footer must exclude this entire snapshot.
    try model.crash(.survive_unsynced);
    f.store.deinit();
    f.store = try Store.open(a, f.path, .{});
    try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
    try std.testing.expectEqual(first_time, try format.decodeGlobal(f.store.global));
    const player = try format.decodePlayer(f.store.players);
    try std.testing.expectEqual(@as(f64, 1), player.feet[0]);
    try std.testing.expectEqual(@as(?u8, 2), player.inventory);
    for (0..2) |section| {
        const record = (try f.store.readChunk(a, @intCast(section))).?;
        defer a.free(record);
        var chunk = try format.decodeChunk(a, f.store.world_uuid, record, f.store.dimensions);
        defer chunk.deinit(a);
        try std.testing.expectEqual(@as(u64, 1), chunk.revision);
        try std.testing.expectEqual(@as(u8, 255), chunk.blocks[0]);
        try std.testing.expectEqual(section == 1, chunk.is_unreachable);
        var meta = try f.store.chunkCodec().decodeMetadata(a, chunk.view());
        defer meta.deinit(a);
        try std.testing.expectEqual(@as(u32, @intCast(section)), meta.roads[0].formation.?.section);
        try std.testing.expectEqual(@as(u16, 0), meta.construction[0]);
        try std.testing.expectEqual(@as(u64, 100), meta.timers[0].deadline);
    }
}

test "modeled failed fullflush at publication and retirement has both uncertain outcomes" {
    const a = std.testing.allocator;
    for ([_]usize{ 1, 2 }) |failed_flush| for ([_]bool{ false, true }) |survives| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        const tick = format.encodeGlobal(.{ .milliseconds = 99 });
        try f.store.beginSnapshot(1, &tick, &.{}, 0, 0);
        _ = try f.store.commitSnapshot();
        model.failed_sync_survives = survives;
        var fault: io.Faults = .{ .operation = .full_sync, .after = failed_flush };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.compact());
        f.store.setFaults(null);
        try model.crash(.lose_unsynced);
        f.store.deinit();
        const id = try model.open("world.base", false);
        var header: [120]u8 = undefined;
        try model.read(id, &header, 0);
        model.close(id);
        try std.testing.expectEqual(@as(u64, if (failed_flush == 1 and !survives) 0 else 1), get(u64, &header, 40));
        const names = try model.names(a, 128);
        defer {
            for (names) |name| a.free(name);
            a.free(names);
        }
        if (failed_flush == 2 and survives) try std.testing.expectEqual(@as(usize, 0), names.len) else try std.testing.expect(names.len > 0);
        f.store = try Store.open(a, f.path, .{});
        try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
        try std.testing.expectEqual(@as(u64, 99), (try format.decodeGlobal(f.store.global)).milliseconds);
    };
}

test "creation preserves orphaned persistence artifacts and accepts an empty precreated directory" {
    const a = std.testing.allocator;
    const descriptor = try format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = 2, .seed = 0, .settings = &format.flat_settings });
    defer a.free(descriptor);
    const global = format.encodeGlobal(.{});
    for ([_]?[:0]const u8{ null, "world.base", "orphan.wal", "initial.tmp", "initial-chunks.tmp", "compact.tmp", "segment.pending" }) |artifact| {
        var uuid: Uuid = undefined;
        std.c.arc4random_buf(&uuid, uuid.len);
        const path = try std.fmt.allocPrintSentinel(a, "/private/tmp/zig-persistence-create-evidence-{x}", .{uuid}, 0);
        defer a.free(path);
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch {};
        try io.makeDirectory(path);
        const evidence = "incomplete previous world: preserve these exact bytes";
        {
            const dir = try io.Directory.open(path);
            defer dir.close();
            if (artifact) |name| {
                const file = try dir.file(name, true);
                defer file.close();
                try file.write(evidence, 0);
                try file.sync();
                try dir.sync(file);
            }
        }
        const initial: Initial = .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = &.{}, .player_count = 0 };
        if (artifact) |name| {
            if (Store.create(a, path, initial, .{})) |unexpected_store| {
                var unexpected = unexpected_store;
                unexpected.deinit();
                return error.ExpectedExistingEvidenceRejection;
            } else |err| try std.testing.expectEqual(error.AlreadyExists, err);
            const dir = try io.Directory.open(path);
            defer dir.close();
            const file = try dir.file(name, false);
            defer file.close();
            var restored: [evidence.len]u8 = undefined;
            try file.read(&restored, 0);
            try std.testing.expectEqualSlices(u8, evidence, &restored);
            try std.testing.expectEqual(@as(u64, evidence.len), try file.size());
            if (!std.mem.eql(u8, name, "world.base")) try std.testing.expect(!dir.exists("world.base"));
        } else {
            var store = try Store.create(a, path, initial, .{});
            defer store.deinit();
            try std.testing.expectEqual(@as(u64, 0), store.sequence);
        }
    }
}

test "fresh nested save path through a parent alias creates parents and preserves world identity" {
    const a = std.testing.allocator;
    var uuid: Uuid = undefined;
    std.c.arc4random_buf(&uuid, uuid.len);
    const root = try std.fmt.allocPrintSentinel(a, "/private/tmp/zig-persistence-nested-{x}", .{uuid}, 0);
    defer a.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    // macOS /tmp is a symlink to /private/tmp. Existing ancestor aliases
    // retain ordinary path semantics; only the world leaf rejects symlinks.
    const path = try std.fmt.allocPrintSentinel(a, "/tmp/zig-persistence-nested-{x}/saves/default", .{uuid}, 0);
    defer a.free(path);
    const descriptor = try format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = 2, .seed = 0, .settings = &format.flat_settings });
    defer a.free(descriptor);
    const global = format.encodeGlobal(.{ .milliseconds = 17 });
    const initial: Initial = .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = &.{}, .player_count = 0 };
    var trace: io.Faults = .{ .enabled = false };
    var store = try Store.createWithFaults(a, path, initial, .{}, &trace);
    store.setFaults(null);
    store.deinit();
    var created: usize = 0;
    var between_flushes: usize = 0;
    var max_directory_chain: usize = 0;
    for (trace.trace[0..trace.trace_len]) |operation| switch (operation) {
        .make_directory => created += 1,
        .directory_sync => between_flushes += 1,
        .full_sync => {
            max_directory_chain = @max(max_directory_chain, between_flushes);
            between_flushes = 0;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 3), created);
    // New root/saves/default plus the existing parent must precede full flush.
    try std.testing.expect(max_directory_chain >= 4);
    try std.testing.expectError(error.AlreadyExists, Store.create(a, path, initial, .{}));
    var reopened = try Store.open(a, path, .{});
    defer reopened.deinit();
    try std.testing.expectEqualSlices(u8, &uuid, &reopened.world_uuid);
    try std.testing.expectEqual(@as(u64, 17), (try format.decodeGlobal(reopened.global)).milliseconds);
}

test "nested creation propagates mkdir namespace and fullflush failures without overwriting evidence" {
    const a = std.testing.allocator;
    const descriptor = try format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = 2, .seed = 0, .settings = &format.flat_settings });
    defer a.free(descriptor);
    const global = format.encodeGlobal(.{});
    const Failure = struct { operation: io.Operation, after: usize };
    // directory_sync0 is base installation, subsequent ones are bottom-up
    // ancestor barriers; full_sync2 is the flush after that complete chain.
    for ([_]Failure{ .{ .operation = .make_directory, .after = 1 }, .{ .operation = .directory_sync, .after = 2 }, .{ .operation = .full_sync, .after = 2 } }) |failure| {
        var uuid: Uuid = undefined;
        std.c.arc4random_buf(&uuid, uuid.len);
        const root = try std.fmt.allocPrintSentinel(a, "/private/tmp/zig-persistence-nested-fault-{x}", .{uuid}, 0);
        defer a.free(root);
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
        const path = try std.fmt.allocPrintSentinel(a, "{s}/saves/default", .{root}, 0);
        defer a.free(path);
        const initial: Initial = .{ .world_uuid = uuid, .descriptor = descriptor, .global = &global, .players = &.{}, .player_count = 0 };
        var fault: io.Faults = .{ .operation = failure.operation, .after = failure.after };
        try std.testing.expectError(error.Io, Store.createWithFaults(a, path, initial, .{}, &fault));
        if (failure.operation == .make_directory) {
            // The first parent remains. A retry must persist it too, even though
            // it now exists, and may create only the remaining two directories.
            var trace: io.Faults = .{ .enabled = false };
            var retry = try Store.createWithFaults(a, path, initial, .{}, &trace);
            retry.setFaults(null);
            retry.deinit();
            var created: usize = 0;
            for (trace.trace[0..trace.trace_len]) |op| if (op == .make_directory) {
                created += 1;
            };
            try std.testing.expectEqual(@as(usize, 2), created);
        } else {
            // A failed durability barrier cannot report successful creation or
            // establish a WAL; its installed base remains recovery evidence.
            const before = read_before: {
                const dir = try io.Directory.open(path);
                defer dir.close();
                const names = try dir.names(a, 128);
                defer a.free(names);
                for (names) |name| a.free(name);
                try std.testing.expectEqual(@as(usize, 0), names.len);
                const base = try dir.file("world.base", false);
                defer base.close();
                break :read_before try readAlloc(a, base, 0, try base.size());
            };
            defer a.free(before);
            try std.testing.expectError(error.AlreadyExists, Store.create(a, path, initial, .{}));
            const dir = try io.Directory.open(path);
            defer dir.close();
            const base = try dir.file("world.base", false);
            defer base.close();
            const after = try readAlloc(a, base, 0, try base.size());
            defer a.free(after);
            try std.testing.expectEqualSlices(u8, before, after);
        }
    }
}

fn rejectDevelopmentVersion(version: u32) !void {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    var f = try Fixture.init();
    defer f.deinit();
    const original_base = try readAlloc(a, f.store.base, 0, try f.store.base.size());
    defer a.free(original_base);
    var old_header: [120]u8 = original_base[0..120].*;
    put(u32, &old_header, 8, version);
    try f.store.base.write(&old_header, 0);
    const wal_name = try a.dupeSentinel(u8, f.store.segments.items[0].name, 0);
    defer a.free(wal_name);
    const original_wal = f.store.segments.items[0].header;
    f.store.deinit();
    try std.testing.expectError(error.UnsupportedFormat, Store.open(a, f.path, .{}));
    {
        const dir = try io.Directory.open(f.path);
        defer dir.close();
        const base = try dir.file("world.base", false);
        defer base.close();
        const rejected = try readAlloc(a, base, 0, try base.size());
        defer a.free(rejected);
        try std.testing.expectEqualSlices(u8, &old_header, rejected[0..120]);
        try std.testing.expectEqualSlices(u8, original_base[120..], rejected[120..]);
        const wal = try dir.file(wal_name, false);
        defer wal.close();
        var header: [120]u8 = undefined;
        try wal.read(&header, 0);
        try std.testing.expectEqualSlices(u8, &original_wal, &header);
    }
    {
        const dir = try io.Directory.open(f.path);
        defer dir.close();
        const base = try dir.file("world.base", false);
        defer base.close();
        put(u32, &old_header, 8, 1);
        try base.write(&old_header, 0);
    }
    try std.testing.expectError(error.UnsupportedFormat, Store.open(a, f.path, .{}));
    {
        const dir = try io.Directory.open(f.path);
        defer dir.close();
        const base = try dir.file("world.base", false);
        defer base.close();
        try base.write(original_base, 0);
        const wal = try dir.file(wal_name, false);
        defer wal.close();
        var header = original_wal;
        put(u32, &header, 8, version);
        var h = hasher("ZGW-WALHDR-1\x00");
        h.update(header[0..88]);
        h.final(header[88..120]);
        try wal.write(&header, 0);
    }
    try std.testing.expectError(error.UnsupportedFormat, Store.open(a, f.path, .{}));
    {
        const dir = try io.Directory.open(f.path);
        defer dir.close();
        const wal = try dir.file(wal_name, false);
        defer wal.close();
        var rejected: [120]u8 = undefined;
        try wal.read(&rejected, 0);
        try std.testing.expectEqual(version, get(u32, &rejected, 8));
        try std.testing.expectEqual(@as(u64, 120), try wal.size());
        const base = try dir.file("world.base", false);
        defer base.close();
        const rejected_base = try readAlloc(a, base, 0, try base.size());
        defer a.free(rejected_base);
        try std.testing.expectEqualSlices(u8, original_base, rejected_base);
        try wal.write(&original_wal, 0);
    }
    f.store = try Store.open(a, f.path, .{});
    try std.testing.expectEqual(@as(u64, 0), f.store.sequence);
}

test "version nine development worlds are rejected read only by both base and WAL gates" {
    try rejectDevelopmentVersion(9);
}

test "version ten full-zone WAL worlds are rejected read only by both base and WAL gates" {
    try rejectDevelopmentVersion(10);
}

test "world clock rejects version eleven tick-only worlds read only at base and WAL gates" {
    try rejectDevelopmentVersion(11);
}

test "durable quarry job rejects version twelve worlds read only at base and WAL gates" {
    try rejectDevelopmentVersion(12);
}

test "quarry mode rejects version thirteen worlds read only at base and WAL gates" {
    try rejectDevelopmentVersion(13);
}

test "sparse delivery ledger rejects version fourteen worlds read only at base and WAL gates" {
    try rejectDevelopmentVersion(14);
}

test "construction delivery ledger rejects version fifteen worlds read only at base and WAL gates" {
    try rejectDevelopmentVersion(15);
}

test "format 30 rejects all previously readable development base and WAL versions" {
    for (16..30) |version| try rejectDevelopmentVersion(@intCast(version));
}

test "damaged WAL version bytes are corruption before compatibility classification" {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    var f = try Fixture.init();
    defer f.deinit();
    const original_base = try readAlloc(a, f.store.base, 0, try f.store.base.size());
    defer a.free(original_base);
    const original_header = f.store.segments.items[0].header;
    // Duplicated files do not retain the directory lock, so each assertion exercises
    // public Store.open rather than failing at ownership acquisition.
    const wal = try f.store.segments.items[0].file.duplicate();
    defer wal.close();
    const base = try f.store.base.duplicate();
    defer base.close();
    f.store.deinit();
    defer {
        wal.write(&original_header, 0) catch unreachable;
        f.store = Store.open(a, f.path, .{}) catch unreachable;
    }
    for ([_]u32{ 9, 10, 11, 12, 13, 14, 15, format.current_write_version + 1 }) |version| {
        var damaged = original_header;
        put(u32, &damaged, 8, version);
        try wal.write(&damaged, 0);
        // A single damaged version byte keeps the old digest. It must not turn
        // current-format corruption into an unsupported-save diagnosis.
        try std.testing.expectError(error.Corruption, Store.open(a, f.path, .{}));
        var after: [120]u8 = undefined;
        try wal.read(&after, 0);
        try std.testing.expectEqualSlices(u8, &damaged, &after);
        try std.testing.expectEqual(@as(u64, 120), try wal.size());
    }
    const after_base = try readAlloc(a, base, 0, try base.size());
    defer a.free(after_base);
    try std.testing.expectEqualSlices(u8, original_base, after_base);
}

test "blueprint publication and fulfillment recover atomically with terrain and inventory after failed sync" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |survives| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        const initial_player = try format.encodePlayer(.{ .id = 7, .feet = .{ 1, 1, 5 }, .yaw = 0, .pitch = 0, .inventory = 2 });
        const tick = format.encodeGlobal(.{ .milliseconds = 1 });
        try f.store.beginSnapshot(1, &tick, &initial_player, 1, 0);
        _ = try f.store.commitSnapshot();
        const changes = try blueprint_records.encodeOps(a, &.{ .{ .definition = .{ .id = 1, .owner = 7, .name = "Soil", .size = .{ 2, 1, 1 }, .cells = &.{ 2, 2 }, .target_count = 2 } }, .{ .instance = .{ .id = 1, .definition_id = 1, .owner = 7, .origin = .{ 0, 0, 0 }, .rotation = 0 } }, .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } } });
        defer a.free(changes);
        var blocks: [32768]u8 = @splat(0);
        blocks[0] = 2;
        const metadata = try format.encodeMetadata(a, .{ .construction = &.{0} });
        defer a.free(metadata);
        const record = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = metadata });
        defer a.free(record);
        const empty_player = try format.encodePlayer(.{ .id = 7, .feet = .{ 1, 1, 5 }, .yaw = 0, .pitch = 0 });
        try f.store.beginSnapshotWithBlueprints(2, &tick, &empty_player, 1, 1, changes);
        try f.store.appendChunk(record);
        var fault: io.Faults = .{ .operation = .full_sync };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.commitSnapshot());
        try std.testing.expectEqual(@as(u32, 0), f.store.blueprints.definitions.count());
        f.store.setFaults(null);
        try model.crash(if (survives) .survive_unsynced else .lose_unsynced);
        f.store.deinit();
        f.store = try Store.open(a, f.path, .{});
        try std.testing.expectEqual(@as(u64, if (survives) 2 else 1), f.store.sequence);
        try std.testing.expectEqual(@as(u32, if (survives) 1 else 0), f.store.blueprints.definitions.count());
        try std.testing.expectEqual(@as(?u8, if (survives) null else 2), (try format.decodePlayer(f.store.players)).inventory);
        const loaded = try f.store.readChunk(a, 0);
        defer if (loaded) |bytes| a.free(bytes);
        try std.testing.expectEqual(survives, loaded != null);
        if (survives) {
            const site = f.store.blueprints.instances.get(1).?;
            try std.testing.expectEqual(@as(u32, 1), site.remaining);
            try std.testing.expect(site.isFulfilled(0));
            try std.testing.expect(!site.isFulfilled(1));
            var chunk = try format.decodeChunk(a, f.store.world_uuid, loaded.?, f.store.dimensions);
            defer chunk.deinit(a);
            try std.testing.expectEqualSlices(u8, &blocks, chunk.blocks);
        }
    }
}

test "completed blueprint site frees quota for a same-batch replacement across WAL and compaction recovery" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    const definition: blueprint_records.DefinitionView = .{ .id = 1, .owner = 7, .name = "Soil", .size = .{ 1, 1, 1 }, .cells = &.{2}, .target_count = 1 };
    const state_bytes = 28 + 38 + definition.name.len + definition.cells.len + 54 + 1 + 12;
    const limits: Limits = .{ .blueprints = .{ .max_instances = 1, .max_state_bytes = state_bytes + 24 } };
    f.store.limits = limits;
    const initial = try blueprint_records.encodeOps(a, &.{ .{ .definition = definition }, .{ .instance = .{ .id = 1, .definition_id = 1, .owner = 7, .origin = .{ 0, 0, 0 }, .rotation = 0 } } });
    defer a.free(initial);
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    try f.store.beginSnapshotWithBlueprints(1, &tick, &.{}, 0, 0, initial);
    _ = try f.store.commitSnapshot();
    const replacement = try blueprint_records.encodeOps(a, &.{ .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } }, .{ .transfer = .{ .instance_id = 1, .chunk_id = 0, .terrain_revision = 1 } }, .{ .complete = .{ .instance_id = 1, .completion_tick = 1, .soil_group_count = 1 } }, .{ .grass_initialized = .{ .instance_id = 1, .chunk_id = 0 } }, .{ .instance = .{ .id = 2, .definition_id = 1, .owner = 7, .origin = .{ 1, 0, 0 }, .rotation = 0 } } });
    defer a.free(replacement);
    var blocks: [32768]u8 = @splat(0);
    blocks[0] = 2;
    const record = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = &format.empty_metadata });
    defer a.free(record);
    try f.store.beginSnapshotWithBlueprints(2, &tick, &.{}, 0, 1, replacement);
    try f.store.appendChunk(record);
    _ = try f.store.commitSnapshot();
    // Recover first from WAL, then from the compacted base under the same limits.
    for ([_]bool{ false, true }) |compact| {
        if (compact) try f.store.compact();
        f.store.deinit();
        f.store = try Store.open(a, f.path, limits);
        try std.testing.expectEqual(@as(u64, 2), f.store.sequence);
        try std.testing.expectEqual(@as(u32, 1), f.store.blueprints.definitions.count());
        try std.testing.expectEqual(@as(u32, 1), f.store.blueprints.instances.count());
        try std.testing.expect(!f.store.blueprints.instances.contains(1));
        const site = f.store.blueprints.instances.get(2).?;
        try std.testing.expectEqual(@as(u32, 1), site.remaining);
        try std.testing.expectEqual([3]u32{ 1, 0, 0 }, site.origin);
        try std.testing.expectEqual(@as(u64, 2), f.store.blueprints.max_instance_id);
        try std.testing.expectEqual(@as(u64, 3), try f.store.blueprints.nextInstanceId());
        const encoded = try blueprint_records.encodeState(a, &f.store.blueprints);
        defer a.free(encoded);
        try std.testing.expectEqual(state_bytes, encoded.len);
    }
}

test "unfinished progress survives checkpoint racing a final fulfillment and uncommitted tails" {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    var f = try Fixture.init();
    defer f.deinit();
    const changes = try blueprint_records.encodeOps(a, &.{ .{ .definition = .{ .id = 1, .owner = 7, .name = "Soil", .size = .{ 2, 1, 1 }, .cells = &.{ 2, 2 }, .target_count = 2 } }, .{ .instance = .{ .id = 9, .definition_id = 1, .owner = 7, .origin = .{ 0, 0, 0 }, .rotation = 0 } }, .{ .fulfill = .{ .instance_id = 9, .cell_index = 0 } } });
    defer a.free(changes);
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    const carrying = try format.encodePlayer(.{ .id = 7, .feet = .{ 1, 1, 5 }, .yaw = 0, .pitch = 0, .inventory = 2 });
    var blocks: [32768]u8 = @splat(0);
    blocks[0] = 3;
    const first = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = &format.empty_metadata });
    defer a.free(first);
    try f.store.beginSnapshotWithBlueprints(1, &tick, &carrying, 1, 1, changes);
    try f.store.appendChunk(first);
    _ = try f.store.commitSnapshot();
    const final = try blueprint_records.encodeOps(a, &.{.{ .fulfill = .{ .instance_id = 9, .cell_index = 1 } }});
    defer a.free(final);
    const empty = try format.encodePlayer(.{ .id = 7, .feet = .{ 1, 1, 5 }, .yaw = 0, .pitch = 0 });
    blocks[1] = 2;
    const second = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 2, .is_unreachable = false, .blocks = &blocks, .metadata = &format.empty_metadata });
    defer a.free(second);
    try f.store.beginSnapshotWithBlueprints(2, &tick, &empty, 1, 1, final);
    try f.store.appendChunk(second);
    try model.crash(.survive_unsynced);
    f.store.deinit();
    f.store = try Store.open(a, f.path, .{});
    try std.testing.expectEqual(@as(u32, 1), f.store.blueprints.instances.get(9).?.remaining);
    try std.testing.expectEqual(@as(?u8, 2), (try format.decodePlayer(f.store.players)).inventory);
    var checkpoint = try f.store.prepareCompaction();
    defer checkpoint.deinit();
    try f.store.beginSnapshotWithBlueprints(3, &tick, &empty, 1, 1, final);
    try f.store.appendChunk(second);
    _ = try f.store.commitSnapshot();
    try checkpoint.run();
    try f.store.installCompaction(&checkpoint);
    try model.crash(.lose_unsynced);
    f.store.deinit();
    f.store = try Store.open(a, f.path, .{});
    try std.testing.expectEqual(@as(u64, 3), f.store.sequence);
    try std.testing.expectEqual(@as(u32, 1), f.store.blueprints.instances.count());
    try std.testing.expectEqual(blueprint_records.Phase.materializing, f.store.blueprints.instances.get(9).?.phase);
    try std.testing.expectEqual(@as(u64, 9), f.store.blueprints.max_instance_id);
    try std.testing.expectEqual(@as(u32, 1), f.store.blueprints.definitions.count());
    try std.testing.expectEqual(@as(?u8, null), (try format.decodePlayer(f.store.players)).inventory);
    const loaded = (try f.store.readChunk(a, 0)).?;
    defer a.free(loaded);
    var chunk = try format.decodeChunk(a, f.store.world_uuid, loaded, f.store.dimensions);
    defer chunk.deinit(a);
    try std.testing.expectEqualSlices(u8, &blocks, chunk.blocks);
}

test "pending work replaces and clears with road terrain across concurrent compaction" {
    const a = std.testing.allocator;
    var f = try Fixture.init();
    defer f.deinit();
    const pending = [_]u8{ 1, 2, 0, 0, 0 };
    const tick = format.encodeGlobal(.{ .milliseconds = 1 });
    var blocks: [32768]u8 = @splat(0);
    blocks[0] = 255;
    const unfinished_metadata = try format.encodeMetadata(a, .{ .roads = &.{.{}} });
    defer a.free(unfinished_metadata);
    const unfinished = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 2, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = unfinished_metadata });
    defer a.free(unfinished);
    try f.store.beginSnapshotWithState(1, &tick, &.{}, 0, 1, &.{}, &pending);
    try f.store.appendChunk(unfinished);
    _ = try f.store.commitSnapshot();
    try std.testing.expectEqualSlices(u8, &pending, f.store.pending_work);
    // Callers without a complete set preserve it.
    try f.store.beginSnapshot(2, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    var compaction = try f.store.prepareCompaction();
    var compaction_alive = true;
    defer if (compaction_alive) compaction.deinit();
    try std.testing.expectEqualSlices(u8, &pending, compaction.store.pending_work);
    const formed_metadata = try format.encodeMetadata(a, .{ .roads = &.{.{ .formation = .{ .high_endpoint = .{ 64, 0, 0 }, .direction = 1, .length = 3, .section = 1 } }} });
    defer a.free(formed_metadata);
    const formed = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 2, .revision = 2, .is_unreachable = false, .blocks = &blocks, .metadata = formed_metadata });
    defer a.free(formed);
    try f.store.beginSnapshotWithState(3, &tick, &.{}, 0, 1, &.{}, &.{});
    try f.store.appendChunk(formed);
    _ = try f.store.commitSnapshot();
    try compaction.run();
    try f.store.installCompaction(&compaction);
    try std.testing.expectEqual(@as(u64, 2), f.store.base_sequence);
    try std.testing.expectEqual(@as(usize, 0), f.store.pending_work.len);
    try std.testing.expectEqualSlices(u8, &pending, compaction.store.pending_work);
    compaction.deinit();
    compaction_alive = false;
    try f.reopen();
    try std.testing.expectEqual(@as(u64, 3), f.store.sequence);
    try std.testing.expectEqual(@as(usize, 0), f.store.pending_work.len);
    const restored = (try f.store.readChunk(a, 2)).?;
    defer a.free(restored);
    try std.testing.expectEqualSlices(u8, formed, restored);
    // An outstanding set is retained by an ordinary compact/reopen too.
    const another = [_]u8{ 1, 3, 0, 0, 0 };
    try f.store.beginSnapshotWithState(4, &tick, &.{}, 0, 0, &.{}, &another);
    _ = try f.store.commitSnapshot();
    try f.store.compact();
    try f.reopen();
    try std.testing.expectEqualSlices(u8, &another, f.store.pending_work);
}

test "modeled uncertain commit keeps road result and work clear atomic" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |survives| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        const pending = [_]u8{ 1, 0, 0, 0, 0 };
        const tick = format.encodeGlobal(.{ .milliseconds = 1 });
        var blocks: [32768]u8 = @splat(0);
        blocks[0] = 255;
        const unfinished_metadata = try format.encodeMetadata(a, .{ .roads = &.{.{}} });
        defer a.free(unfinished_metadata);
        const unfinished = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = unfinished_metadata });
        defer a.free(unfinished);
        try f.store.beginSnapshotWithState(1, &tick, &.{}, 0, 1, &.{}, &pending);
        try f.store.appendChunk(unfinished);
        _ = try f.store.commitSnapshot();
        const formed_metadata = try format.encodeMetadata(a, .{ .roads = &.{.{ .formation = .{ .high_endpoint = .{ 0, 0, 0 }, .direction = 0, .length = 1, .section = 0 } }} });
        defer a.free(formed_metadata);
        const formed = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 2, .is_unreachable = false, .blocks = &blocks, .metadata = formed_metadata });
        defer a.free(formed);
        try f.store.beginSnapshotWithState(2, &tick, &.{}, 0, 1, &.{}, &.{});
        try f.store.appendChunk(formed);
        model.failed_sync_survives = survives;
        var fault: io.Faults = .{ .operation = .full_sync, .after = 0 };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.commitSnapshot());
        f.store.setFaults(null);
        try model.crash(.lose_unsynced);
        try f.reopen();
        try std.testing.expectEqual(@as(u64, if (survives) 2 else 1), f.store.sequence);
        try std.testing.expectEqualSlices(u8, if (survives) &.{} else &pending, f.store.pending_work);
        const restored = (try f.store.readChunk(a, 0)).?;
        defer a.free(restored);
        try std.testing.expectEqualSlices(u8, if (survives) formed else unfinished, restored);
    }
}

test "snapshot zero pending work and torn replacements survive model recovery" {
    const a = std.testing.allocator;
    var model = io.Model.init(a);
    defer model.deinit();
    io.test_model = &model;
    defer io.test_model = null;
    const descriptor = try format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = 2, .seed = 0, .settings = &format.flat_settings });
    defer a.free(descriptor);
    const tick = format.encodeGlobal(.{});
    const pending = [_]u8{ 1, 2, 0, 0, 0 };
    var store = try Store.create(a, "model", .{ .world_uuid = @splat(4), .descriptor = descriptor, .global = &tick, .players = &.{}, .player_count = 0, .pending_work = &pending }, .{});
    const digest = store.digest;
    store.deinit();
    store = try Store.open(a, "model", .{});
    try std.testing.expectEqualSlices(u8, &pending, store.pending_work);
    try std.testing.expectEqualSlices(u8, &digest, &store.digest);
    // A valid replacement without its required changed chunk/footer is discarded.
    try store.beginSnapshotWithState(1, &tick, &.{}, 0, 1, &.{}, &.{});
    try model.crash(.survive_unsynced);
    store.deinit();
    store = try Store.open(a, "model", .{});
    defer store.deinit();
    try std.testing.expectEqual(@as(u64, 0), store.sequence);
    try std.testing.expectEqualSlices(u8, &pending, store.pending_work);
}

test "pending work preflight rejects invalid and over-capacity sets before WAL mutation" {
    var f = try Fixture.init();
    defer f.deinit();
    const tick = format.encodeGlobal(.{});
    const invalid = [_]u8{ 2, 0, 0, 0, 0 };
    const before = try f.store.segments.items[f.store.active.?].file.size();
    try std.testing.expectError(error.InvalidDeferredWork, f.store.beginSnapshotWithState(1, &tick, &.{}, 0, 0, &.{}, &invalid));
    f.store.limits.max_pending_work = 0;
    try std.testing.expectError(error.Capacity, f.store.beginSnapshotWithState(1, &tick, &.{}, 0, 0, &.{}, &.{ 1, 0, 0, 0, 0 }));
    try std.testing.expectEqual(Phase.ready, f.store.phase);
    try std.testing.expectEqual(before, try f.store.segments.items[f.store.active.?].file.size());
}

test "modeled torn pending-work length and keys cannot publish a partial snapshot" {
    const a = std.testing.allocator;
    const pending = [_]u8{ 1, 2, 0, 0, 0 };
    for (0..8 + pending.len + 1) |cut| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        const tick = format.encodeGlobal(.{ .milliseconds = 1 });
        try f.store.beginSnapshotWithState(1, &tick, &.{}, 0, 1, &.{}, &pending);
        const tx = &f.store.transaction.?;
        const file = f.store.segments.items[f.store.active.?].file;
        try file.truncate(tx.cursor - pending.len - 24 + cut);
        try file.sync();
        try model.crash(.lose_unsynced);
        try f.reopen();
        try std.testing.expectEqual(@as(u64, 0), f.store.sequence);
        try std.testing.expectEqual(@as(usize, 0), f.store.pending_work.len);
    }
}

test "checksummed unknown pending-work kinds are rejected from base and WAL" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |from_wal| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        const descriptor = try format.encodeDescriptor(a, .{ .dimensions = .{ 4, 4, 4 }, .generator_id = 2, .seed = 0, .settings = &format.flat_settings });
        defer a.free(descriptor);
        const tick = format.encodeGlobal(.{});
        const pending = [_]u8{ 1, 2, 0, 0, 0 };
        var store = try Store.create(a, "model", .{ .world_uuid = @splat(5), .descriptor = descriptor, .global = &tick, .players = &.{}, .player_count = 0, .pending_work = if (from_wal) &.{} else &pending }, .{});
        if (from_wal) {
            try store.beginSnapshotWithState(1, &tick, &.{}, 0, 0, &.{}, &pending);
            _ = try store.commitSnapshot();
        }
        const file = try (if (from_wal) store.segments.items[store.active.?].file else store.base).duplicate();
        defer file.close();
        const original = try readAlloc(a, file, 0, try file.size());
        defer a.free(original);
        const corrupted = try a.dupe(u8, original);
        defer a.free(corrupted);
        const work_offset = if (from_wal) original.len - 56 - 16 - pending.len else offset: {
            const blueprint_start = 120 + descriptor.len + tick.len;
            break :offset blueprint_start + 8 + get(u64, original, blueprint_start) + 8;
        };
        corrupted[@intCast(work_offset)] = 2;
        const digest = format.hash(if (from_wal) "ZGW-WALTX-1\x00" else "ZGW-BASE-1\x00", &.{corrupted[0 .. corrupted.len - 32]});
        @memcpy(corrupted[corrupted.len - 32 ..], &digest);
        try file.write(corrupted, 0);
        try file.sync();
        store.deinit();
        try std.testing.expectError(error.InvalidDeferredWork, Store.open(a, "model", .{}));
        const retained = try readAlloc(a, file, 0, original.len);
        defer a.free(retained);
        try std.testing.expectEqualSlices(u8, corrupted, retained);
        try file.write(original, 0);
        try file.sync();
        store = try Store.open(a, "model", .{});
        defer store.deinit();
        try std.testing.expectEqualSlices(u8, &pending, store.pending_work);
    }
}

test "construction transfer completion and grass activation recover atomically after failed sync" {
    const a = std.testing.allocator;
    for (0..3) |stage| for ([_]bool{ false, true }) |survives| {
        var model = io.Model.init(a);
        defer model.deinit();
        io.test_model = &model;
        defer io.test_model = null;
        var f = try Fixture.init();
        defer f.deinit();
        const fill: blueprint_records.Op = .{ .fulfill = .{ .instance_id = 1, .cell_index = 0 } };
        const transfer: blueprint_records.Op = .{ .transfer = .{ .instance_id = 1, .chunk_id = 0, .terrain_revision = 1 } };
        const complete: blueprint_records.Op = .{ .complete = .{ .instance_id = 1, .completion_tick = 1000, .soil_group_count = 1 } };
        const initialized: blueprint_records.Op = .{ .grass_initialized = .{ .instance_id = 1, .chunk_id = 0 } };
        const initial_ops = [_]blueprint_records.Op{
            .{ .definition = .{ .id = 1, .owner = 7, .name = "Soil", .size = .{ 1, 1, 1 }, .cells = &.{2}, .target_count = 1 } },
            .{ .instance = .{ .id = 1, .definition_id = 1, .owner = 7, .origin = .{ 0, 0, 0 }, .rotation = 0 } },
            fill,
            transfer,
            complete,
        };
        const initial = try blueprint_records.encodeOps(a, initial_ops[0 .. 3 + stage]);
        defer a.free(initial);
        const tick = format.encodeGlobal(.{ .milliseconds = 1 });
        var blocks: [32768]u8 = @splat(0);
        blocks[0] = 2;
        const marker = try format.encodeMetadata(a, .{ .construction = &.{0}, .timers = &.{.{ .cell = 0, .kind = 2, .deadline = 1 }} });
        defer a.free(marker);
        const transferred_record = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 1, .is_unreachable = false, .blocks = &blocks, .metadata = marker });
        defer a.free(transferred_record);
        try f.store.beginSnapshotWithBlueprints(1, &tick, &.{}, 0, @intFromBool(stage != 0), initial);
        if (stage != 0) try f.store.appendChunk(transferred_record);
        _ = try f.store.commitSnapshot();
        const operation = [_]blueprint_records.Op{ transfer, complete, initialized };
        const changes = try blueprint_records.encodeOps(a, operation[stage..][0..1]);
        defer a.free(changes);
        const activated = try format.encodeMetadata(a, .{ .construction = &.{0}, .timers = &.{.{ .cell = 0, .kind = 1, .deadline = 2000 }} });
        defer a.free(activated);
        const activated_record = try f.store.chunkCodec().encode(a, f.store.world_uuid, .{ .id = 0, .revision = 2, .is_unreachable = false, .blocks = &blocks, .metadata = activated });
        defer a.free(activated_record);
        try f.store.beginSnapshotWithBlueprints(2, &tick, &.{}, 0, @intFromBool(stage != 1), changes);
        if (stage != 1) try f.store.appendChunk(if (stage == 0) transferred_record else activated_record);
        var fault: io.Faults = .{ .operation = .full_sync };
        f.store.setFaults(&fault);
        try std.testing.expectError(error.Io, f.store.commitSnapshot());
        f.store.setFaults(null);
        try model.crash(if (survives) .survive_unsynced else .lose_unsynced);
        f.store.deinit();
        f.store = try Store.open(a, f.path, .{});
        // Verify both WAL replay and a subsequently compacted checkpoint.
        for ([_]bool{ false, true }) |compact| {
            if (compact) {
                try f.store.compact();
                f.store.deinit();
                f.store = try Store.open(a, f.path, .{});
            }
            try std.testing.expectEqual(@as(u64, if (survives) 2 else 1), f.store.sequence);
            const completed = stage == 2 or (stage == 1 and survives);
            try std.testing.expectEqual(!completed, f.store.blueprints.instances.contains(1));
            const obligation = (stage == 1 and survives) or (stage == 2 and !survives);
            try std.testing.expectEqual(@as(u32, @intFromBool(obligation)), f.store.blueprints.grass_initializations.count());
            if (!completed) try std.testing.expectEqual(@as(u64, if (stage != 0 or survives) 1 else 0), f.store.blueprints.instances.get(1).?.portions[0].terrain_revision);
            const raw = try f.store.readChunk(a, 0);
            defer if (raw) |bytes| a.free(bytes);
            try std.testing.expectEqual(stage != 0 or survives, raw != null);
            if (raw) |bytes| {
                var chunk = try format.decodeChunk(a, f.store.world_uuid, bytes, f.store.dimensions);
                defer chunk.deinit(a);
                var metadata = try f.store.chunkCodec().decodeMetadata(a, chunk.view());
                defer metadata.deinit(a);
                const growth = stage == 2 and survives;
                try std.testing.expectEqual(@as(u64, if (growth) 2 else 1), chunk.revision);
                try std.testing.expectEqual(@as(u8, 2), chunk.blocks[0]);
                try std.testing.expectEqual(@as(u8, if (growth) 1 else 2), metadata.timers[0].kind);
                try std.testing.expectEqual(@as(u64, if (growth) 2000 else 1), metadata.timers[0].deadline);
            }
        }
    };
}

fn validateWarehouses(a: std.mem.Allocator, bytes: []const u8, dimensions: [3]u32, limits: warehouse_records.Limits, global: []const u8) !void {
    const time = try format.decodeGlobal(global);
    const size = try zoneWorldSize(dimensions);
    if (warehouse_records.hasFoodFreight(bytes)) {
        const simulation = try format.globalSimulation(global);
        try warehouse_records.validateCapture(a, bytes, size, limits, .{ .time = time, .gatherers = simulation.gatherer_records });
    } else try warehouse_records.validateAt(a, bytes, size, limits, .at(time));
}

fn validateZones(bytes: []const u8, dimensions: [3]u32, limits: zone_records.Limits) !void {
    if (bytes.len == 0) return;
    try zone_records.validate(bytes, try zoneWorldSize(dimensions), limits);
}

fn zoneWorldSize(dimensions: [3]u32) ![3]u32 {
    var size: [3]u32 = undefined;
    for (&size, dimensions) |*axis, chunks| axis.* = try std.math.mul(u32, chunks, 32);
    return size;
}

const IncrementalZoneTest = struct {
    const model = @import("../extraction_zone_state.zig");
    const world_size: model.Cell = .{ 128, 128, 128 };
    const first: model.Cell = .{ 31, 10, 20 };
    const second: model.Cell = .{ 32, 10, 20 };

    fn seed(a: std.mem.Allocator) !model.State {
        var state = model.State.init(world_size);
        errdefer state.deinit(a);
        _ = try state.register(a, .{ .min = first, .size = .{ 2, 1, 1 } }, .{}, &.{
            .{ .cell = first, .value = .{ .material = .stone } },
            .{ .cell = second, .value = .{ .material = .dirt } },
        });
        return state;
    }

    fn commit(store: *Store, state: *model.State, tick: u64, player: []const u8) !void {
        var capture = try zone_records.encodeChanges(store.allocator, state, store.zones.revision, store.limits.zones);
        defer capture.deinit(store.allocator);
        const global = format.encodeGlobal(.{ .milliseconds = tick });
        try store.beginSnapshotWithZones(store.sequence + 1, &global, player, @intFromBool(player.len != 0), 0, &.{}, &.{}, null, capture.bytes);
        _ = try store.commitSnapshot();
        state.acknowledgeCapture(capture.record_count, capture.versions, capture.modes);
    }
};

test "quarry mode incremental WAL torn prefixes and footer preserve the previous player and zone cut for retry" {
    const a = std.testing.allocator;
    const T = IncrementalZoneTest;
    const old_player = try format.encodePlayer(.{ .id = 1, .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
    const new_player = try format.encodePlayer(.{ .id = 1, .inventory = @backingInt(@import("engine").voxel_chunk.BlockType.crushed_stone), .feet = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0 });
    // Ten prefix writes (including zero-length fields) and the commit footer.
    for (0..11) |failure_at| {
        var f = try Fixture.init();
        defer f.deinit();
        var state = try T.seed(a);
        defer state.deinit(a);
        try T.commit(&f.store, &state, 10, &old_player);
        try std.testing.expect(state.removeCell(T.first));
        _ = try state.setEnabled(1, false);
        var capture = try zone_records.encodeChanges(a, &state, f.store.zones.revision, .{});
        defer capture.deinit(a);
        const global = format.encodeGlobal(.{ .milliseconds = 20 });
        var faults: io.Faults = .{ .operation = .write, .after = failure_at, .partial_write = 17 };
        f.store.setFaults(&faults);
        const attempt: ?anyerror = blk: {
            f.store.beginSnapshotWithZones(2, &global, &new_player, 1, 0, &.{}, &.{}, null, capture.bytes) catch |err| break :blk err;
            _ = f.store.commitSnapshot() catch |err| break :blk err;
            break :blk null;
        };
        try std.testing.expectEqual(@as(?anyerror, error.Io), attempt);
        f.store.setFaults(null);
        // Close without repair: recovery must ignore the actual torn final cut.
        f.store.deinit();
        f.store = try Store.open(a, f.path, .{});
        try std.testing.expectEqual(@as(u64, 1), f.store.sequence);
        try std.testing.expectEqual(@as(u64, 10), (try format.decodeGlobal(f.store.global)).milliseconds);
        try std.testing.expectEqualSlices(u8, &old_player, f.store.players);
        var before = try f.store.zones.restore(a, T.world_size, .{});
        defer before.deinit(a);
        try std.testing.expect(before.cellAt(T.first) != null);
        try std.testing.expect(before.get(1).?.enabled);
        try std.testing.expectEqual(@as(usize, 1), state.dirty_chunks.items.len);
        try std.testing.expectEqual(@as(usize, 1), state.dirty_modes.items.len);
        try T.commit(&f.store, &state, 20, &new_player);
        try std.testing.expectEqual(@as(usize, 0), state.dirty_chunks.items.len);
        try std.testing.expectEqual(@as(usize, 0), state.dirty_modes.items.len);
        try std.testing.expect(!f.store.zones.records.items[0].enabled);
        try std.testing.expectEqualSlices(u8, &new_player, f.store.players);
        try std.testing.expect(!f.store.zones.chunks.contains(T.model.cellChunk(T.first)));
        try std.testing.expectEqual(@as(usize, 1), f.store.zones.records.items.len);
        try std.testing.expectError(error.InvalidExtractionZone, f.store.beginSnapshotWithZones(3, &global, &new_player, 1, 0, &.{}, &.{}, null, capture.bytes));
        try std.testing.expectEqual(@as(u64, 2), f.store.sequence);
    }
}

test "quarry mode incremental WAL compaction freezes old buffers and save-as exports the complete latest image" {
    const a = std.testing.allocator;
    const T = IncrementalZoneTest;
    var f = try Fixture.init();
    defer f.deinit();
    var state = try T.seed(a);
    defer state.deinit(a);
    try T.commit(&f.store, &state, 10, &.{});
    var compact = try f.store.prepareCompaction();
    var compact_alive = true;
    defer if (compact_alive) compact.deinit();
    try std.testing.expect(state.removeCell(T.first));
    try state.setGrass(a, T.second, 4242);
    _ = try state.setEnabled(1, false);
    try T.commit(&f.store, &state, 20, &.{});
    try std.testing.expect(compact.store.zones.chunks.contains(T.model.cellChunk(T.first)));
    try std.testing.expect(compact.store.zones.records.items[0].enabled);
    try std.testing.expect(!f.store.zones.records.items[0].enabled);
    try compact.run();
    try f.store.installCompaction(&compact);
    try std.testing.expectEqual(@as(u64, 1), f.store.base_sequence);
    try std.testing.expectEqual(@as(u64, 2), f.store.sequence);
    try std.testing.expect(!f.store.zones.chunks.contains(T.model.cellChunk(T.first)));
    compact.deinit();
    compact_alive = false;
    const canonical = try zone_records.encodeState(a, &state, .{});
    defer a.free(canonical);
    const saved = try f.store.zones.encode(a);
    defer a.free(saved);
    try std.testing.expectEqualSlices(u8, canonical, saved);
    var target = try Fixture.init();
    // Replace only this disposable target directory with a separate new world.
    const target_path = try a.dupeSentinel(u8, target.path, 0);
    defer a.free(target_path);
    target.deinit();
    var exported = try Store.create(a, target_path, .{ .world_uuid = f.store.world_uuid, .descriptor = f.store.descriptor, .global = f.store.global, .players = f.store.players, .player_count = f.store.player_count, .zones = saved }, .{});
    var exported_alive = true;
    defer {
        if (exported_alive) exported.deinit();
        std.Io.Dir.cwd().deleteTree(std.testing.io, target_path) catch {};
    }
    exported.deinit();
    exported_alive = false;
    exported = try Store.open(a, target_path, .{});
    exported_alive = true;
    const exported_bytes = try exported.zones.encode(a);
    defer a.free(exported_bytes);
    try std.testing.expectEqualSlices(u8, canonical, exported_bytes);
    var exported_zones = try exported.zones.restore(a, T.world_size, .{});
    defer exported_zones.deinit(a);
    try std.testing.expectEqual(null, exported_zones.cellAt(T.first));
    try std.testing.expectEqual(@as(?u64, 4242), exported_zones.cellAt(T.second).?.grass_due);
    f.store.deinit();
    f.store = try Store.open(a, f.path, .{});
    const reopened = try f.store.zones.encode(a);
    defer a.free(reopened);
    try std.testing.expectEqualSlices(u8, canonical, reopened);
}

test "incremental extraction base decode releases its raw image before recovery compaction allocates another" {
    const ImageAllocations = struct {
        backing: std.mem.Allocator,
        image_size: usize,
        allocations: usize = 0,
        live: usize = 0,
        peak: usize = 0,
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            const bytes = self.backing.rawAlloc(len, alignment, ra) orelse return null;
            if (len == self.image_size) {
                self.allocations += 1;
                self.live += 1;
                self.peak = @max(self.peak, self.live);
            }
            return bytes;
        }
        fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn free(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (bytes.len == self.image_size) self.live -= 1;
            self.backing.rawFree(bytes, alignment, ra);
        }
    };
    const a = std.testing.allocator;
    const T = IncrementalZoneTest;
    var f = try Fixture.init();
    defer f.deinit();
    var state = try T.seed(a);
    defer state.deinit(a);
    try T.commit(&f.store, &state, 10, &.{});
    try f.store.compact();
    const tick = format.encodeGlobal(.{ .milliseconds = 20 });
    try f.store.beginSnapshot(2, &tick, &.{}, 0, 0);
    _ = try f.store.commitSnapshot();
    var images: ImageAllocations = .{ .backing = a, .image_size = f.store.zones.encoded_size };
    f.store.deinit();
    f.store = try Store.open(images.allocator(), f.path, .{});
    // One raw base read, then one full-image encode for recovery compaction.
    try std.testing.expectEqual(@as(usize, 2), images.allocations);
    try std.testing.expectEqual(@as(usize, 1), images.peak);
    try std.testing.expectEqual(@as(usize, 0), images.live);
    try std.testing.expectEqual(@as(u64, 2), f.store.base_sequence);
}

test "incremental extraction replay verification and complete-payload torn tails reject invalid cells" {
    const a = std.testing.allocator;
    const T = IncrementalZoneTest;
    var f = try Fixture.init();
    defer f.deinit();
    var state = try T.seed(a);
    defer state.deinit(a);
    try T.commit(&f.store, &state, 10, &.{});
    const segment = &f.store.segments.items[f.store.active.?];
    const original = try readAlloc(a, segment.file, 0, segment.end);
    defer a.free(original);
    const malformed = try a.dupe(u8, original);
    defer a.free(malformed);
    // This fixture has no terrain records; the final zone flag precedes footer.
    malformed[malformed.len - 56 - 1] = @backingInt(@import("engine").voxel_chunk.BlockType.water);
    var hash = hasher("ZGW-WALTX-1\x00");
    hash.update(malformed[0..120]);
    hash.update(malformed[120 .. malformed.len - 32]);
    hash.final(malformed[malformed.len - 32 ..][0..32]);
    try segment.file.write(malformed, 0);
    // Verification includes history already incorporated by the live Store.
    try std.testing.expectError(error.InvalidExtractionZone, f.store.scan(segment, false));
    const retained = f.store.zones;
    f.store.zones = .{ .allocator = a };
    defer {
        f.store.zones.deinit();
        f.store.zones = retained;
    }
    // Applied replay verifies the footer, then validates fields as it prepares.
    try std.testing.expectError(error.InvalidExtractionZone, f.store.scan(segment, true));
    try std.testing.expectEqual(@as(usize, 0), f.store.zones.records.items.len);
    try segment.file.truncate(segment.end - 17);
    for ([_]bool{ false, true }) |apply| {
        try std.testing.expectError(error.InvalidExtractionZone, f.store.scan(segment, apply));
    }
}
