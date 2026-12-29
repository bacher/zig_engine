//! Recognition and spatial ownership of real workbench members, floors and aisles.
const std = @import("std");
const engine = @import("engine");
const WorldLayout = engine.WorldLayout;
const BlockType = @import("block_rules.zig").BlockType;
const extraction_zone = @import("extraction_zone.zig");
const warehouse_layout = @import("warehouse_layout.zig");
const production = @import("workbench_production.zig");
const Time = @import("world_clock.zig").Time;

pub const Cell = [3]u32;
pub const Id = u64;
pub const Identity = struct { world_session: u64, id: Id };
pub const max_entries = 262_144;

pub const Front = enum(u8) {
    north,
    east,
    south,
    west,

    fn direction(self: Front) [2]i8 {
        return switch (self) {
            .north => .{ 0, 1 },
            .east => .{ 1, 0 },
            .south => .{ 0, -1 },
            .west => .{ -1, 0 },
        };
    }

    fn opposite(self: Front, other: Front) bool {
        return (@backingInt(self) + 2) % 4 == @backingInt(other);
    }
};

pub const Geometry = struct {
    middle: Cell,
    front: Front,

    fn offset(self: Geometry, right: i8, forward: i8, up: i8) [3]i8 {
        const direction = self.front.direction();
        return .{ -right * direction[1] + forward * direction[0], right * direction[0] + forward * direction[1], up };
    }

    pub fn cell(self: Geometry, layout: *const WorldLayout, right: i8, forward: i8, up: i8) ?Cell {
        return self.cellInWorld(layout.size_in_blocks, right, forward, up);
    }

    pub fn cellInWorld(self: Geometry, world_size: Cell, right: i8, forward: i8, up: i8) ?Cell {
        return move(world_size, self.middle, self.offset(right, forward, up));
    }

    pub fn fromToolbox(layout: *const WorldLayout, toolbox: Cell, front: Front) ?Geometry {
        const direction = front.direction();
        const middle = move(layout.size_in_blocks, toolbox, .{ direction[1], -direction[0], 0 }) orelse return null;
        return .{ .middle = middle, .front = front };
    }

    pub fn input(self: Geometry, layout: *const WorldLayout) Cell {
        return self.cell(layout, -2, 0, 0).?;
    }

    pub fn output(self: Geometry, layout: *const WorldLayout) Cell {
        return self.cell(layout, 2, 0, 0).?;
    }

    pub fn bounds(self: Geometry, layout: *const WorldLayout) ?extraction_zone.Bounds {
        if (!inWorld(layout, self.middle)) return null;
        const first = self.offset(-2, 0, -1);
        const last = self.offset(2, 1, 3);
        const min = move(layout.size_in_blocks, self.middle, .{ @min(first[0], last[0]), @min(first[1], last[1]), -1 }) orelse return null;
        _ = move(layout.size_in_blocks, self.middle, .{ @max(first[0], last[0]), @max(first[1], last[1]), 3 }) orelse return null;
        const north_south = self.front == .north or self.front == .south;
        return .{ .min = min, .size = if (north_south) .{ 5, 2, 5 } else .{ 2, 5, 5 } };
    }

    pub fn requirement(self: Geometry, width: u32, world_cell: Cell) ?Requirement {
        var dx = @as(i64, world_cell[0]) - self.middle[0];
        if (comptime WorldLayout.wrap_x) dx = @mod(dx + width / 2, width) - width / 2;
        const dy = @as(i64, world_cell[1]) - self.middle[1];
        const dz = @as(i64, world_cell[2]) - self.middle[2];
        const direction = self.front.direction();
        const right = -dx * direction[1] + dy * direction[0];
        const forward = dx * direction[0] + dy * direction[1];
        if (right < -2 or right > 2 or forward < 0 or forward > 1 or dz < -1 or dz > 3) return null;
        return requirementAt(@intCast(right), @intCast(forward), @intCast(dz));
    }

    pub fn lessThan(_: void, a: Geometry, b: Geometry) bool {
        for (a.middle, b.middle) |lhs, rhs| if (lhs != rhs) return lhs < rhs;
        return @backingInt(a.front) < @backingInt(b.front);
    }
};

pub const Requirement = enum {
    plank,
    toolbox,
    floor,
    aisle,
    clearance,

    pub fn matches(self: Requirement, material: BlockType) bool {
        return switch (self) {
            .plank => material == .planks,
            .toolbox => material == .toolbox,
            .floor => material.canSupportPallet(),
            .aisle, .clearance => material == .none,
        };
    }
};

fn requirementAt(right: i8, forward: i8, up: i8) Requirement {
    if (up == -1) return .floor;
    if (forward == 1) return .aisle;
    if (up == 0) return switch (right) {
        -1, 0 => .plank,
        1 => .toolbox,
        else => .clearance,
    };
    return .clearance;
}

fn inWorld(layout: *const WorldLayout, position: Cell) bool {
    for (position, @as(Cell, layout.size_in_blocks)) |coord, limit| if (coord >= limit) return false;
    return true;
}

fn move(world_size: Cell, position: Cell, delta: [3]i8) ?Cell {
    var result: Cell = undefined;
    for (position, delta, world_size, 0..) |coord, offset, limit, axis| {
        if (limit == 0) return null;
        var value = @as(i64, coord) + offset;
        if (axis == 0 and WorldLayout.wrap_x) value = @mod(value, limit);
        if (value < 0 or value >= limit) return null;
        result[axis] = @intCast(value);
    }
    return result;
}

pub const Phase = enum(u8) { enabled, stopped, dismantled, deferred };
pub const Record = struct {
    id: Id,
    geometry: Geometry,
    phase: Phase,
    production: production.State = .{},

    pub fn registered(self: Record) bool {
        return self.phase == .enabled or self.phase == .stopped;
    }
};

const Reference = struct {
    node: std.DoublyLinkedList.Node = .{},
    owner: *Entry,
    chunk: u32,
};

pub const Entry = struct {
    record: Record,
    refs: [8]Reference = undefined,
    ref_count: usize = 0,
    deadline_index: ?usize = null,
    ready_node: std.DoublyLinkedList.Node = .{},
    ready_since_ns: ?i96 = null,
    ready_food_wait: bool = false,
    arrival_eligible_since: Time = .{},
    ready_arrival: ?struct { due: Time, food_generation: u64 } = null,
    freight_bucket_index: ?usize = null,
    freight_queue: enum { idle, ready, capacity, retry, food, failed } = .idle,
    freight_food_wait_serial: u64 = 0,
    freight_node: std.DoublyLinkedList.Node = .{},
    freight_deadline_index: ?usize = null,
    direct_retry_node: std.DoublyLinkedList.Node = .{},
    direct_retry_queued: bool = false,
};

fn chunkOf(layout: *const WorldLayout, cell: Cell) u32 {
    return layout.encodeChunkCoords(.{ @intCast(cell[0] / engine.voxel_chunk.CHUNK_SIZE), @intCast(cell[1] / engine.voxel_chunk.CHUNK_SIZE), @intCast(cell[2] / engine.voxel_chunk.CHUNK_SIZE) });
}

pub const State = struct {
    records: std.AutoHashMapUnmanaged(Id, *Entry) = .empty,
    chunks: std.AutoHashMapUnmanaged(u32, std.DoublyLinkedList) = .empty,
    max_id: Id = 0,
    revision: u64 = 0,
    record_limit: usize = max_entries,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        var entries = self.records.valueIterator();
        while (entries.next()) |entry| allocator.destroy(entry.*);
        self.records.deinit(allocator);
        self.chunks.deinit(allocator);
        self.* = .{};
    }

    pub const References = struct {
        node: ?*std.DoublyLinkedList.Node,

        pub fn next(self: *References) ?*Entry {
            const node = self.node orelse return null;
            self.node = node.next;
            const reference: *Reference = @fieldParentPtr("node", node);
            return reference.owner;
        }
    };

    pub fn chunkReferences(self: *const State, chunk: u32) References {
        return .{ .node = if (self.chunks.get(chunk)) |list| list.first else null };
    }

    pub fn cellReferences(self: *const State, layout: *const WorldLayout, cell: Cell) References {
        return self.chunkReferences(chunkOf(layout, cell));
    }

    fn find(self: *const State, layout: *const WorldLayout, geometry: Geometry) ?*Entry {
        var refs = self.cellReferences(layout, geometry.middle);
        while (refs.next()) |entry| if (std.meta.eql(entry.record.geometry, geometry)) return entry;
        return null;
    }

    pub fn claimed(self: *const State, layout: *const WorldLayout, cell: Cell) bool {
        var refs = self.cellReferences(layout, cell);
        while (refs.next()) |entry| {
            if (entry.record.registered() and entry.record.geometry.requirement(layout.size_in_blocks[0], cell) != null) return true;
        }
        return false;
    }

    pub fn blocksMutation(self: *const State, layout: *const WorldLayout, cell: Cell, replacement: BlockType) bool {
        var refs = self.cellReferences(layout, cell);
        while (refs.next()) |entry| {
            if (!entry.record.registered()) continue;
            const requirement = entry.record.geometry.requirement(layout.size_in_blocks[0], cell) orelse continue;
            if (!requirement.matches(replacement)) return true;
        }
        return false;
    }

    pub fn setEnabled(self: *State, world_session: u64, identity: Identity, enabled: bool) !void {
        const entry = self.activeEntry(world_session, identity) orelse return error.UnknownWorkbench;
        const phase: Phase = if (enabled) .enabled else .stopped;
        if (entry.record.phase == phase) return;
        entry.record.phase = phase;
        self.revision +%= 1;
    }

    pub fn unregister(self: *State, world_session: u64, identity: Identity) !void {
        const entry = self.activeEntry(world_session, identity) orelse return error.UnknownWorkbench;
        if (entry.record.phase != .stopped) return error.WorkbenchEnabled;
        if (!entry.record.production.canUnregister(false)) return error.WorkbenchBusy;
        entry.record.phase = .dismantled;
        entry.record.production = .{};
        self.revision +%= 1;
    }

    pub fn activeEntry(self: *const State, world_session: u64, identity: Identity) ?*Entry {
        if (identity.world_session != world_session) return null;
        const entry = self.records.get(identity.id) orelse return null;
        return if (entry.record.id == identity.id and entry.record.registered()) entry else null;
    }

    pub fn restoreEntry(self: *State, allocator: std.mem.Allocator, layout: *const WorldLayout, record: Record) !void {
        if (record.geometry.bounds(layout) == null or record.id == 0 or
            self.records.contains(record.id) or self.find(layout, record.geometry) != null) return error.InvalidWorkbench;
        if (record.registered() and !self.compatible(layout, record.geometry)) return error.InvalidWorkbench;
        const entry = try allocator.create(Entry);
        errdefer allocator.destroy(entry);
        try initEntry(entry, layout, record);
        try self.reserve(allocator, 1, entry.ref_count);
        self.insertPrepared(entry);
        self.max_id = @max(self.max_id, record.id);
    }

    fn reserve(self: *State, allocator: std.mem.Allocator, count: usize, refs: usize) !void {
        try self.records.ensureUnusedCapacity(allocator, @intCast(count));
        try self.chunks.ensureUnusedCapacity(allocator, @intCast(refs));
    }

    fn initEntry(entry: *Entry, layout: *const WorldLayout, record: Record) !void {
        const box = record.geometry.bounds(layout) orelse return error.InvalidWorkbench;
        entry.* = .{ .record = record };
        var chunks = box.chunks(layout.size_in_blocks);
        while (chunks.next()) |coord| {
            entry.refs[entry.ref_count] = .{ .owner = entry, .chunk = layout.encodeChunkCoords(@bitCast(coord)) };
            entry.ref_count += 1;
        }
    }

    fn insertPrepared(self: *State, entry: *Entry) void {
        self.records.putAssumeCapacityNoClobber(entry.record.id, entry);
        for (entry.refs[0..entry.ref_count]) |*ref| {
            const result = self.chunks.getOrPutAssumeCapacity(ref.chunk);
            if (!result.found_existing) result.value_ptr.* = .{};
            result.value_ptr.prepend(&ref.node);
        }
    }

    fn remove(self: *State, allocator: std.mem.Allocator, entry: *Entry) void {
        std.debug.assert(entry.deadline_index == null and entry.ready_since_ns == null);
        std.debug.assert(!entry.direct_retry_queued);
        for (entry.refs[0..entry.ref_count]) |*ref| {
            const list = self.chunks.getPtr(ref.chunk).?;
            list.remove(&ref.node);
            if (list.first == null) _ = self.chunks.remove(ref.chunk);
        }
        _ = self.records.remove(entry.record.id);
        allocator.destroy(entry);
    }

    pub fn intersects(self: *const State, layout: *const WorldLayout, bounds: extraction_zone.Bounds) bool {
        var chunks = bounds.chunks(layout.size_in_blocks);
        while (chunks.next()) |coord| {
            var refs = self.chunkReferences(layout.encodeChunkCoords(@bitCast(coord)));
            while (refs.next()) |entry| if (entry.record.registered() and bounds.intersects(layout.size_in_blocks[0], entry.record.geometry.bounds(layout).?)) return true;
        }
        return false;
    }

    pub fn compatible(self: *const State, layout: *const WorldLayout, geometry: Geometry) bool {
        const box = geometry.bounds(layout) orelse return false;
        var chunks = box.chunks(layout.size_in_blocks);
        while (chunks.next()) |coord| {
            var refs = self.chunkReferences(layout.encodeChunkCoords(@bitCast(coord)));
            while (refs.next()) |entry| {
                const other = entry.record;
                if (!other.registered() or !box.intersects(layout.size_in_blocks[0], other.geometry.bounds(layout).?)) continue;
                for (0..5) |level| for (0..2) |row| for (0..5) |column| {
                    const right = @as(i8, @intCast(column)) - 2;
                    const up = @as(i8, @intCast(level)) - 1;
                    const cell = geometry.cell(layout, right, @intCast(row), up).?;
                    const part = other.geometry.requirement(layout.size_in_blocks[0], cell) orelse continue;
                    if (up < 0 and part == .floor) continue;
                    if (row != 1 or up < 0 or part != .aisle or !geometry.front.opposite(other.geometry.front)) return false;
                };
            }
        }
        return true;
    }
};

pub const View = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, Cell) anyerror!BlockType,
    /// Conflict with quarry or warehouse claims.
    compatible: *const fn (*anyopaque, Geometry) bool,
    /// True while a construction site still owns part of this pattern.
    deferred: *const fn (*anyopaque, Geometry) bool,
};

pub const Candidates = std.AutoHashMapUnmanaged(Geometry, void);

const Probe = struct { front: Front, middle_offset: [3]i8, toolbox_offset: [3]i8 };
const ProbeList = struct {
    items: [160]Probe = undefined,
    count: usize = 0,
};
const probes = blk: {
    @setEvalBranchQuota(6000);
    var result: std.EnumArray(Requirement, ProbeList) = .initFill(.{});
    for (std.enums.values(Front)) |front| {
        const basis: Geometry = .{ .middle = .{ 0, 0, 0 }, .front = front };
        const toolbox = basis.offset(1, 0, 0);
        for (0..5) |level| for (0..2) |row| for (0..5) |column| {
            const right = @as(i8, @intCast(column)) - 2;
            const up = @as(i8, @intCast(level)) - 1;
            const offset = basis.offset(right, @intCast(row), up);
            const list = result.getPtr(requirementAt(right, @intCast(row), up));
            list.items[list.count] = .{
                .front = front,
                .middle_offset = .{ -offset[0], -offset[1], -offset[2] },
                .toolbox_offset = .{ toolbox[0] - offset[0], toolbox[1] - offset[1], -offset[2] },
            };
            list.count += 1;
        };
    }
    break :blk result;
};

/// Probe for a toolbox before retaining any candidates. Large sites containing
/// only floors and walls need no per-target candidate allocation.
pub fn addCandidates(candidates: *Candidates, allocator: std.mem.Allocator, layout: *const WorldLayout, cell: Cell, material: BlockType, view: View) !void {
    for (std.enums.values(Requirement)) |part| {
        if (!part.matches(material)) continue;
        const list = probes.getPtrConst(part);
        for (list.items[0..list.count]) |probe| {
            const toolbox = move(layout.size_in_blocks, cell, probe.toolbox_offset) orelse continue;
            if (part != .toolbox and try view.read(view.context, toolbox) != .toolbox) continue;
            const middle = move(layout.size_in_blocks, cell, probe.middle_offset) orelse continue;
            try candidates.put(allocator, .{ .middle = middle, .front = probe.front }, {});
        }
    }
}

pub fn warehouseCompatible(layout: *const WorldLayout, bench: Geometry, warehouse: warehouse_layout.Geometry) bool {
    for (0..5) |level| for (0..2) |row| for (0..5) |column| {
        const right = @as(i8, @intCast(column)) - 2;
        const up = @as(i8, @intCast(level)) - 1;
        const cell = bench.cell(layout, right, @intCast(row), up).?;
        const offset = warehouse.relativeCell(layout.size_in_blocks[0], cell) orelse continue;
        if (!warehouse.containsEnvelope(offset)) continue;
        if (up < 0 or row != 1 or warehouse.containsBody(offset)) return false;
    };
    return true;
}

pub fn matches(layout: *const WorldLayout, geometry: Geometry, view: View) !bool {
    if (geometry.bounds(layout) == null) return false;
    // Most possible centers fail one of these three reads on ordinary terrain.
    for ([_]i8{ 1, 0, -1 }) |right| {
        if (!requirementAt(right, 0, 0).matches(try view.read(view.context, geometry.cell(layout, right, 0, 0).?))) return false;
    }
    for (0..5) |level| for (0..2) |row| for (0..5) |column| {
        const right = @as(i8, @intCast(column)) - 2;
        const up = @as(i8, @intCast(level)) - 1;
        if (up == 0 and row == 0 and right >= -1 and right <= 1) continue;
        const cell = geometry.cell(layout, right, @intCast(row), up).?;
        if (!requirementAt(right, @intCast(row), up).matches(try view.read(view.context, cell))) return false;
    };
    return true;
}

pub const Plan = struct {
    additions: State = .{},
    removals: std.AutoHashMapUnmanaged(Id, *Entry) = .empty,
    record_limit: usize = max_entries,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        self.additions.deinit(allocator);
        self.removals.deinit(allocator);
    }

    pub fn reconsider(
        self: *Plan,
        state: *State,
        allocator: std.mem.Allocator,
        scratch: std.mem.Allocator,
        layout: *const WorldLayout,
        candidates: *const Candidates,
        view: View,
    ) !void {
        if (candidates.count() == 0) return;
        const ordered = try scratch.alloc(Geometry, candidates.count());
        defer scratch.free(ordered);
        var iterator = candidates.keyIterator();
        for (ordered) |*geometry| geometry.* = iterator.next().?.*;
        std.mem.sortUnstable(Geometry, ordered, {}, Geometry.lessThan);
        const Offer = struct { geometry: Geometry, phase: Phase };
        var offers: std.ArrayList(Offer) = .empty;
        defer offers.deinit(scratch);
        for (ordered) |geometry| {
            const prior = state.find(layout, geometry);
            if (prior) |entry| {
                if (entry.record.phase != .deferred or self.removals.contains(entry.record.id)) continue;
            }
            const ready = try matches(layout, geometry, view) and view.compatible(view.context, geometry) and state.compatible(layout, geometry);
            const deferred = ready and view.deferred(view.context, geometry);
            if (prior) |entry| {
                if (deferred) continue;
                try self.removePattern(allocator, entry);
            }
            if (ready) try offers.append(scratch, .{ .geometry = geometry, .phase = if (deferred) .deferred else .enabled });
        }
        self.additions.max_id = state.max_id;
        const count_after_removals = state.records.count() - self.removals.count();
        const available = @min(state.record_limit, max_entries, self.record_limit) -| count_after_removals;
        for (offers.items) |offer| {
            // An exhausted registry leaves the remaining patterns as ordinary
            // terrain. This never prevents a completed site from handing back.
            if (self.additions.records.count() == available) break;
            if (!self.additions.compatible(layout, offer.geometry)) continue;
            const id = std.math.add(Id, self.additions.max_id, 1) catch break;
            try self.additions.restoreEntry(allocator, layout, .{ .id = id, .geometry = offer.geometry, .phase = offer.phase });
        }
        try state.reserve(allocator, self.additions.records.count(), self.additions.chunks.count());
    }

    pub fn breakPatterns(self: *Plan, state: *const State, allocator: std.mem.Allocator, layout: *const WorldLayout, cell: Cell, replacement: BlockType) !void {
        var refs = state.cellReferences(layout, cell);
        while (refs.next()) |entry| {
            if (entry.record.registered()) continue;
            const part = entry.record.geometry.requirement(layout.size_in_blocks[0], cell) orelse continue;
            if (!part.matches(replacement)) try self.removePattern(allocator, entry);
        }
    }

    pub fn removePattern(self: *Plan, allocator: std.mem.Allocator, entry: *Entry) !void {
        try self.removals.put(allocator, entry.record.id, entry);
    }

    pub fn commit(self: *Plan, state: *State, allocator: std.mem.Allocator) void {
        if (self.additions.records.count() == 0 and self.removals.count() == 0) return;
        var removals = self.removals.valueIterator();
        while (removals.next()) |entry| state.remove(allocator, entry.*);
        var records = self.additions.records.valueIterator();
        while (records.next()) |entry| {
            for (entry.*.refs[0..entry.*.ref_count]) |*ref| ref.node = .{};
            state.insertPrepared(entry.*);
        }
        self.additions.records.clearRetainingCapacity();
        state.max_id = @max(state.max_id, self.additions.max_id);
        state.revision +%= 1;
    }
};
