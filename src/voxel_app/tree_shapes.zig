//! Geometry shared by tree generation, gameplay, and rendering.
const std = @import("std");
const hash = @import("generation_hash.zig");

/// Shape IDs, turns, and planted selection are stable within this version.
pub const version: u16 = 1;
pub const ShapeId = enum(u8) {
    sapling = 0,
    young = 1,
    compact = 2,
    fork = 3,
    broad = 4,
    spreading = 5,
    tall = 6,
};

pub const adult_shapes = [_]ShapeId{ .compact, .fork, .broad, .spreading, .tall };
pub const max_horizontal_radius = 3;
const side = 2 * max_horizontal_radius + 1;
pub const max_height = 13;
const volume = side * side * max_height;

pub const WorldCell = [3]u32;
pub const Offset = [3]i8;
pub const Role = enum { sapling, trunk, leaf };

pub const Cell = struct {
    offset: Offset,
    role: Role,
};

pub const Column = struct {
    offset: [2]i8,
    min_z: i8,
};

/// Inclusive bounds in offsets from the root.
pub const Bounds = struct {
    min: Offset,
    max: Offset,
};

pub const Geometry = struct {
    cells: []const Cell,
    columns: []const Column,
    bounds: Bounds,
    stem_height: u8,
    trunk_count: u8,
    roles: *const [volume]?Role,

    pub fn roleAt(self: *const Geometry, dx: i64, dy: i64, dz: i64) ?Role {
        inline for (.{ dx, dy, dz }, self.bounds.min, self.bounds.max) |coordinate, min, max| {
            if (coordinate < min or coordinate > max) return null;
        }
        return self.roles[roleIndex(.{ @intCast(dx), @intCast(dy), @intCast(dz) })];
    }
};

pub const Variant = struct {
    shape_id: ShapeId,
    /// Clockwise from +Z, matching blueprint turns.
    quarter_turns: u2,

    pub fn geometry(self: Variant) *const Geometry {
        return &catalog[@backingInt(self.shape_id)][self.quarter_turns];
    }
};

/// The canonical storage root and intact shape, independent of instance identity.
pub const Descriptor = struct {
    root: WorldCell,
    variant: Variant,

    pub fn fits(self: Descriptor, world_size: WorldCell) bool {
        const bounds = self.variant.geometry().bounds;
        return self.root[0] < world_size[0] and
            @as(i64, self.root[1]) + bounds.min[1] >= 0 and
            @as(i64, self.root[1]) + bounds.max[1] < world_size[1] and
            @as(i64, self.root[2]) + bounds.min[2] >= 0 and
            @as(i64, self.root[2]) + bounds.max[2] < world_size[2];
    }

    pub fn worldCell(self: Descriptor, world_size: WorldCell, offset: Offset) ?WorldCell {
        return canonicalCell(world_size, .{
            @as(i64, self.root[0]) + offset[0],
            @as(i64, self.root[1]) + offset[1],
            @as(i64, self.root[2]) + offset[2],
        });
    }

    pub fn roleAt(self: Descriptor, world_size: WorldCell, x: i64, y: u32, z: u32) ?Role {
        if (world_size[0] == 0 or y >= world_size[1] or z >= world_size[2]) return null;
        const dx = hash.distanceX(hash.wrappedX(x, world_size[0]), self.root[0], world_size[0]);
        return self.variant.geometry().roleAt(dx, @as(i64, y) - self.root[1], @as(i64, z) - self.root[2]);
    }
};

/// Preview and placement can both pass an unwrapped storage X. Only fixed
/// storage bounds filter the pairs, in shape ID then turn order.
pub fn choosePlantedAdult(seed: u64, storage_root: [3]i64, world_size: WorldCell) ?Descriptor {
    const root = canonicalCell(world_size, storage_root) orelse return null;
    var fitting: [adult_shapes.len * 4]Variant = undefined;
    var count: usize = 0;
    for (adult_shapes) |shape_id| for (0..4) |turn| {
        const variant: Variant = .{ .shape_id = shape_id, .quarter_turns = @intCast(turn) };
        const candidate: Descriptor = .{ .root = root, .variant = variant };
        if (!candidate.fits(world_size)) continue;
        fitting[count] = variant;
        count += 1;
    };
    if (count == 0) return null;
    const xy = hash.at(seed ^ 0x504c414e545f0001, root[0], root[1]);
    const selection = hash.mix(xy ^ hash.mix(@as(u64, root[2]) ^ 0x524f4f545f5a0001));
    return .{ .root = root, .variant = fitting[selection % count] };
}

fn canonicalCell(world_size: WorldCell, position: [3]i64) ?WorldCell {
    const x, const y, const z = position;
    if (world_size[0] == 0 or y < 0 or y >= world_size[1] or z < 0 or z >= world_size[2]) return null;
    return .{ hash.wrappedX(x, world_size[0]), @intCast(y), @intCast(z) };
}

const Form = struct {
    stem_height: u8,
    branches: []const Offset = &.{},
    crown_base: i8 = 0,
    crown_widths: []const u8 = &.{},
};

// Branches and crown bases are zero-based relative to the root. North is +Y.
const forms = [_]Form{
    .{ .stem_height = 0 }, // Sapling
    .{ .stem_height = 2, .crown_base = 2, .crown_widths = &.{3} }, // Young
    .{ .stem_height = 7, .crown_base = 3, .crown_widths = &.{ 3, 5, 5, 5, 3, 1 } }, // Compact
    .{ .stem_height = 7, .branches = &.{.{ 1, 0, 5 }}, .crown_base = 4, .crown_widths = &.{ 3, 5, 5, 5, 3, 1 } }, // Fork
    .{ .stem_height = 8, .branches = &.{.{ -1, 0, 5 }}, .crown_base = 4, .crown_widths = &.{ 3, 5, 7, 7, 5, 3, 1 } }, // Broad
    .{ .stem_height = 8, .branches = &.{ .{ 1, 0, 6 }, .{ 0, 1, 7 } }, .crown_base = 5, .crown_widths = &.{ 3, 5, 7, 7, 5, 3, 1 } }, // Spreading
    .{ .stem_height = 10, .crown_base = 6, .crown_widths = &.{ 3, 5, 5, 5, 5, 3, 1 } }, // Tall
};

const catalog: [forms.len][4]Geometry = blk: {
    @setEvalBranchQuota(600_000);
    var result: [forms.len][4]Geometry = undefined;
    for (&result, forms, 0..) |*rotations, form, id| {
        for (rotations, 0..) |*geometry, turn| {
            geometry.* = buildGeometry(@fromBackingInt(@intCast(id)), form, @intCast(turn));
        }
    }
    break :blk result;
};

/// Upper bound for the union of young and adult checks.
pub const max_transition_cells: usize = blk: {
    var adult: usize = 0;
    for (adult_shapes) |id| adult = @max(adult, catalog[@backingInt(id)][0].cells.len);
    break :blk adult + catalog[@backingInt(ShapeId.young)][0].cells.len;
};

fn buildGeometry(id: ShapeId, form: Form, turns: u2) Geometry {
    var cells: [volume]Cell = undefined;
    var columns: [side * side]Column = undefined;
    var roles: [volume]?Role = @splat(null);
    var cell_count: usize = 0;
    var column_count: usize = 0;
    var trunk_count: u8 = 0;
    var bounds: Bounds = .{ .min = @splat(0), .max = @splat(0) };

    for (0..side) |y| for (0..side) |x| {
        const dx = @as(i8, @intCast(x)) - max_horizontal_radius;
        const dy = @as(i8, @intCast(y)) - max_horizontal_radius;
        const column_start = cell_count;
        for (0..max_height) |z| {
            const offset: Offset = .{ dx, dy, @intCast(z) };
            const role = baseRole(id, form, rotate(offset, -%turns)) orelse continue;
            if (cell_count == column_start) {
                columns[column_count] = .{ .offset = .{ dx, dy }, .min_z = offset[2] };
                column_count += 1;
            }
            cells[cell_count] = .{ .offset = offset, .role = role };
            roles[roleIndex(offset)] = role;
            cell_count += 1;
            if (role == .trunk) trunk_count += 1;
            for (offset, &bounds.min, &bounds.max) |coordinate, *min, *max| {
                min.* = @min(min.*, coordinate);
                max.* = @max(max.*, coordinate);
            }
        }
    };
    const occupied = cells[0..cell_count].*;
    const occupied_columns = columns[0..column_count].*;
    const indexed_roles = roles;
    return .{
        .cells = &occupied,
        .columns = &occupied_columns,
        .bounds = bounds,
        .stem_height = form.stem_height,
        .trunk_count = trunk_count,
        .roles = &indexed_roles,
    };
}

fn baseRole(id: ShapeId, form: Form, offset: Offset) ?Role {
    const dx, const dy, const z = offset;
    if (dx == 0 and dy == 0) {
        if (id == .sapling and z == 0) return .sapling;
        if (z < form.stem_height) return .trunk;
    }
    for (form.branches) |branch| {
        if (std.mem.eql(i8, &offset, &branch)) return .trunk;
    }
    if (z < form.crown_base or z - form.crown_base >= form.crown_widths.len) return null;
    const width = form.crown_widths[@intCast(z - form.crown_base)];
    const radius = width / 2;
    const x = @abs(dx);
    const y = @abs(dy);
    if (x > radius or y > radius) return null;
    if (x == radius and y == radius) {
        if (width == 7 or id == .young or (id == .fork and width == 5 and dx > 0)) return null;
    }
    if (id == .spreading and width == 7 and dx == radius and y == 2) return null;
    return .leaf;
}

fn rotate(offset: Offset, turns: u2) Offset {
    const x, const y, const z = offset;
    return switch (turns) {
        0 => .{ x, y, z },
        1 => .{ y, -x, z },
        2 => .{ -x, -y, z },
        3 => .{ -y, x, z },
    };
}

fn roleIndex(offset: Offset) usize {
    const x: usize = @intCast(offset[0] + max_horizontal_radius);
    const y: usize = @intCast(offset[1] + max_horizontal_radius);
    const z: usize = @intCast(offset[2]);
    return (z * side + y) * side + x;
}
