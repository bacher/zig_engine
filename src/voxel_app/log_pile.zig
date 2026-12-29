//! Packed tree yield and stock transitions shared by manual and automatic takes.
const std = @import("std");
const shapes = @import("tree_shapes.zig");
const hash = @import("generation_hash.zig");
const warehouse = @import("warehouse_layout.zig");
const Bounds = @import("extraction_zone.zig").Bounds;

pub const Cell = warehouse.Cell;
pub const levels = warehouse.levels;
pub const dispatch_interval_ms = @import("warehouse_haul_jobs.zig").dispatch_interval_ms;
pub const max_yield: u8 = max: {
    var result: u8 = 0;
    for (shapes.adult_shapes) |shape_id| {
        const variant: shapes.Variant = .{ .shape_id = shape_id, .quarter_turns = 0 };
        result = @max(result, variant.geometry().trunk_count);
    }
    break :max result;
};

pub const Direction = enum(u8) {
    west,
    east,
    south,
    north,

    pub fn neighbor(self: Direction, world_size: Cell, root: Cell) ?Cell {
        const offset: [2]i8 = switch (self) {
            .west => .{ -1, 0 },
            .east => .{ 1, 0 },
            .south => .{ 0, -1 },
            .north => .{ 0, 1 },
        };
        const y = @as(i64, root[1]) + offset[1];
        if (y < 0 or y >= world_size[1] or world_size[0] == 0) return null;
        const x = hash.wrappedX(@as(i64, root[0]) + offset[0], world_size[0]);
        if (x == root[0] and y == root[1]) return null;
        return .{ x, @intCast(y), root[2] };
    }
};

pub const Check = enum { floor, cargo };
pub const Space = enum { available, blocked, unknown };

pub const Reader = struct {
    context: *anyopaque,
    /// Query one coherent post-removal view, including claims from earlier cuts
    /// in the same transaction. Floor means real structural support outside
    /// quarries. Cargo means air clear of claims and the player's body.
    check: *const fn (*anyopaque, Cell, Check) anyerror!Space,
};

pub const Instance = struct {
    root: Cell,
    /// Fresh nonzero lifetime supplied by the authority within the world.
    lifetime: u64,

    pub fn eql(self: Instance, other: Instance) bool {
        return self.lifetime == other.lifetime and std.meta.eql(self.root, other.root);
    }
};

pub const Column = struct {
    base: Cell,
    height: u8,

    pub fn supportCell(self: Column) Cell {
        return atZ(self.base, self.base[2] - 1);
    }

    pub fn contains(self: Column, cell: Cell) bool {
        return self.base[0] == cell[0] and self.base[1] == cell[1] and
            cell[2] >= self.base[2] and cell[2] - self.base[2] < self.height;
    }
};

pub const Take = union(enum) { manual, automatic: u64 };
pub const Withdrawal = struct {
    vacated_slot: Cell,
    released_support: ?Cell,
    retired: bool,
};

pub const Record = struct {
    identity: Instance,
    /// Keep the selected split even after the neighboring column empties.
    neighbor: ?Direction = null,
    root_height: u8,
    stock: u8,
    next_dispatch_ms: u64 = 0,

    /// Validate a live record before using a restored split or deadline.
    /// The owner checks live floor, clearance and cross-record claims.
    pub fn validate(self: Record, world_size: Cell, now_ms: u64) !void {
        if (self.identity.lifetime == 0) return error.InvalidPileLifetime;
        if (self.root_height == 0 or self.root_height > levels) return error.InvalidPileLayout;
        if (!columnInBounds(world_size, self.identity.root, self.root_height)) return error.OutOfBounds;
        if (self.neighbor) |direction| {
            if (direction.neighbor(world_size, self.identity.root) == null) return error.OutOfBounds;
        }
        const max_initial_stock = self.maxInitialStock();
        if (max_initial_stock == 0) return error.InvalidPileLayout;
        if (self.stock == 0 or self.stock > max_initial_stock) return error.InvalidPileStock;
        if (self.next_dispatch_ms != 0) {
            if (self.stock == max_initial_stock) return error.InvalidPileStock;
            if (self.next_dispatch_ms < dispatch_interval_ms or
                self.next_dispatch_ms - dispatch_interval_ms > now_ms) return error.InvalidDispatchDeadline;
        }
    }

    pub fn validateInitial(self: Record, world_size: Cell) !void {
        try self.validate(world_size, 0);
        if (self.next_dispatch_ms != 0) return error.InvalidDispatchDeadline;
        if (self.neighbor == null) {
            if (self.stock == self.root_height) return;
        } else {
            for (shapes.adult_shapes) |shape_id| {
                const variant: shapes.Variant = .{ .shape_id = shape_id, .quarter_turns = 0 };
                const logs = variant.geometry().trunk_count;
                if (self.stock == logs and self.root_height >= balancedRootHeight(logs) and self.root_height < logs) return;
            }
        }
        return error.InvalidPileStock;
    }

    /// Largest original yield compatible with this retained column layout.
    pub fn maxInitialStock(self: Record) u8 {
        if (self.neighbor == null) {
            const young: shapes.Variant = .{ .shape_id = .young, .quarter_turns = 0 };
            return if (self.root_height == levels or self.root_height == young.geometry().trunk_count) self.root_height else 0;
        }
        var result: u8 = 0;
        for (shapes.adult_shapes) |shape_id| {
            const variant: shapes.Variant = .{ .shape_id = shape_id, .quarter_turns = 0 };
            const logs = variant.geometry().trunk_count;
            if (self.root_height >= balancedRootHeight(logs) and self.root_height < logs) result = @max(result, logs);
        }
        return result;
    }

    pub fn occupiedColumn(self: Record, world_size: Cell, which: enum { root, neighbor }) ?Column {
        const root = self.identity.root;
        const height = switch (which) {
            .root => @min(self.root_height, self.stock),
            .neighbor => self.stock -| self.root_height,
        };
        if (height == 0) return null;
        const base = switch (which) {
            .root => root,
            .neighbor => (self.neighbor orelse return null).neighbor(world_size, root) orelse return null,
        };
        return .{ .base = base, .height = height };
    }

    /// Order runs bottom up on the root first, then bottom up on the neighbor.
    pub fn slotAt(self: Record, world_size: Cell, index: u8) ?Cell {
        if (index >= self.stock) return null;
        const on_root = index < self.root_height;
        const column = self.occupiedColumn(world_size, if (on_root) .root else .neighbor) orelse return null;
        const level = if (on_root) index else index - self.root_height;
        return atZ(column.base, column.base[2] + level);
    }

    pub fn occupies(self: Record, world_size: Cell, cell: Cell) bool {
        if (self.occupiedColumn(world_size, .root)) |column| if (column.contains(cell)) return true;
        if (self.occupiedColumn(world_size, .neighbor)) |column| if (column.contains(cell)) return true;
        return false;
    }

    pub fn protectsSupport(self: Record, world_size: Cell, cell: Cell) bool {
        if (self.occupiedColumn(world_size, .root)) |column| if (std.meta.eql(column.supportCell(), cell)) return true;
        if (self.occupiedColumn(world_size, .neighbor)) |column| if (std.meta.eql(column.supportCell(), cell)) return true;
        return false;
    }

    pub fn intersectsClaims(self: Record, world_size: Cell, bounds: Bounds) bool {
        for ([_]?Column{ self.occupiedColumn(world_size, .root), self.occupiedColumn(world_size, .neighbor) }) |occupied| {
            const column = occupied orelse continue;
            const claims: Bounds = .{ .min = column.supportCell(), .size = .{ 1, 1, @as(u32, column.height) + 1 } };
            if (bounds.intersects(world_size[0], claims)) return true;
        }
        return false;
    }

    pub fn canDispatch(self: Record, now_ms: u64) bool {
        return self.stock != 0 and now_ms >= self.next_dispatch_ms;
    }

    /// Commit against the current record or stage on a copy. A successful take
    /// transfers one log. The owner commits inventory or cargo and consumes
    /// retirement in the same transaction as this stock change.
    pub fn take(self: *Record, world_size: Cell, expected: Instance, kind: Take) !Withdrawal {
        if (!self.identity.eql(expected)) return error.StalePile;
        if (self.stock == 0) return error.EmptyPile;
        const deadline = switch (kind) {
            .manual => self.next_dispatch_ms,
            .automatic => |now_ms| blk: {
                if (!self.canDispatch(now_ms)) return error.DispatchCooldown;
                break :blk try std.math.add(u64, now_ms, dispatch_interval_ms);
            },
        };
        const vacated = self.slotAt(world_size, self.stock - 1) orelse return error.InvalidPileLayout;
        const support = if (vacated[2] == self.identity.root[2]) atZ(vacated, vacated[2] - 1) else null;
        self.stock -= 1;
        self.next_dispatch_ms = deadline;
        return .{ .vacated_slot = vacated, .released_support = support, .retired = self.stock == 0 };
    }
};

fn atZ(cell: Cell, z: u32) Cell {
    return .{ cell[0], cell[1], z };
}

fn balancedRootHeight(logs: u8) u8 {
    return logs / 2 + logs % 2;
}

fn columnInBounds(world_size: Cell, base: Cell, height: u8) bool {
    return base[0] < world_size[0] and base[1] < world_size[1] and
        base[2] > 0 and base[2] < world_size[2] and height <= world_size[2] - base[2];
}

fn checkColumn(world_size: Cell, base: Cell, height: u8, reader: Reader) !Space {
    if (!columnInBounds(world_size, base, height)) return .blocked;
    var result = try reader.check(reader.context, atZ(base, base[2] - 1), .floor);
    if (result == .blocked) return .blocked;
    for (0..height) |level| {
        switch (try reader.check(reader.context, atZ(base, base[2] + @as(u32, @intCast(level))), .cargo)) {
            .blocked => return .blocked,
            .unknown => result = .unknown,
            .available => {},
        }
    }
    return result;
}

fn requireRoot(world_size: Cell, root: Cell, height: u8, reader: Reader) !void {
    switch (try checkColumn(world_size, root, height, reader)) {
        .available => {},
        .blocked => return error.BlockedRoot,
        .unknown => return error.MissingData,
    }
}

/// Plan the initial stock after validating the cut's tree identity separately.
/// A higher-priority candidate with missing data defers the decision, so chunk
/// availability cannot change the split or cause overflow loss.
pub fn planPlacement(world_size: Cell, tree: shapes.Descriptor, lifetime: u64, reader: Reader) !Record {
    const logs = tree.variant.geometry().trunk_count;
    if (logs == 0 or logs > 2 * levels) return error.InvalidYield;
    if (lifetime == 0) return error.InvalidPileLifetime;
    const root = tree.root;
    if (!columnInBounds(world_size, root, 1)) return error.OutOfBounds;
    const identity: Instance = .{ .root = root, .lifetime = lifetime };

    if (logs > levels) {
        var root_height = balancedRootHeight(logs);
        while (root_height <= levels) : (root_height += 1) {
            try requireRoot(world_size, root, root_height, reader);
            for ([_]Direction{ .west, .east, .south, .north }) |direction| {
                const base = direction.neighbor(world_size, root) orelse continue;
                switch (try checkColumn(world_size, base, logs - root_height, reader)) {
                    .available => return .{ .identity = identity, .neighbor = direction, .root_height = root_height, .stock = logs },
                    .unknown => return error.MissingData,
                    .blocked => {},
                }
            }
        }
        // The last iteration already verified the complete root column.
    } else {
        try requireRoot(world_size, root, logs, reader);
    }
    const stock = @min(logs, levels);
    return .{ .identity = identity, .root_height = stock, .stock = stock };
}
