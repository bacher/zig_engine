const std = @import("std");
const BlockType = @import("engine").voxel_chunk.BlockType;
const hash = @import("generation_hash.zig");
const environment = @import("world_environment.zig");
const shapes = @import("tree_shapes.zig");
const chunk_size = @import("consts.zig").CHUNK_SIZE;

const cell_size = 8;
const gap = 1;
// Even the widest pair can conflict only in the same or adjacent grid cells.
comptime {
    std.debug.assert(2 * shapes.max_horizontal_radius + gap < cell_size);
    std.debug.assert(chunk_size % cell_size == 0);
}

pub const Tree = struct {
    cell: [2]i64,
    root: [3]u32,
    variant: shapes.Variant,
    priority: u64,

    pub fn descriptor(self: Tree) shapes.Descriptor {
        return .{ .root = self.root, .variant = self.variant };
    }

    pub fn top(self: Tree) u32 {
        return self.root[2] + @as(u32, @intCast(self.variant.geometry().bounds.max[2])) + 1;
    }

    pub fn blockAt(self: Tree, x: i64, y: u32, z: u32, size: [3]u32) ?BlockType {
        const role = self.descriptor().roleAt(size, x, y, z) orelse return null;
        return blockForRole(role);
    }
};

pub fn blockForRole(role: shapes.Role) BlockType {
    return switch (role) {
        .trunk => .living_trunk,
        .leaf => .leaves,
        .sapling => unreachable,
    };
}

pub fn eligible(world: anytype, raw_x: i64, cell_y: i64) ?Tree {
    const size = world.layout.size_in_blocks;
    if (cell_y < 0 or cell_y >= size[1] / cell_size) return null;
    const cell_x = @mod(raw_x, @as(i64, size[0] / cell_size));
    const seed = hash.stream(world.seed, .trees, world.report.selected_attempt orelse 0);
    const h = hash.at(seed, cell_x, cell_y);
    const x: u32 = @intCast(cell_x * cell_size + @as(i64, @intCast(h & 7)));
    const y: u32 = @intCast(cell_y * cell_size + @as(i64, @intCast((h >> 3) & 7)));
    // Clear the spawn and the three explicitly validated dry access routes.
    if (@abs(hash.distanceX(x, world.first_start[0], size[0])) <= 80 and @abs(@as(i64, y) - world.first_start[1]) <= 80) return null;
    const e = world.baseEnvironmentAt(x, y);
    const density: u64 = switch (e.vegetation) {
        .forest => 100,
        .meadow => 5,
        .sparse => 1,
        .barren => return null,
    };
    if ((h >> 12) % 1_000_000 >= density * 6400 or e.water_present or e.surface_cover != .soil or e.relief == .mountain) return null;
    const root = [3]u32{ x, y, e.terrain_height };
    const selection = hash.mix(h ^ 0x5452454553484150);
    const variant: shapes.Variant = .{
        .shape_id = shapes.adult_shapes[selection % shapes.adult_shapes.len],
        .quarter_turns = @truncate(selection >> 32),
    };
    if (!hasClearance(world, .{ .root = root, .variant = variant }, e)) return null;
    return .{ .cell = .{ cell_x, cell_y }, .root = root, .variant = variant, .priority = hash.mix(h ^ 0x5052494f52495459) };
}

fn hasClearance(world: anytype, descriptor: shapes.Descriptor, e: environment.ColumnEnvironment) bool {
    if (!descriptor.fits(world.layout.size_in_blocks)) return false;
    const x, const y, const z = descriptor.root;
    if (z == 0 or !world.treeRootHasSoil(x, y, e)) return false;
    for (descriptor.variant.geometry().columns) |column| {
        const dx, const dy = column.offset;
        const nx = @as(i64, x) + dx;
        const ny: u32 = @intCast(@as(i64, y) + dy);
        const other = if (dx == 0 and dy == 0) e else world.baseEnvironmentAt(nx, ny);
        const lowest_block = z + @as(u32, @intCast(column.min_z));
        if (!columnClear(other, lowest_block)) return false;
    }
    return true;
}

fn columnClear(e: environment.ColumnEnvironment, lowest_block: u32) bool {
    return e.climate != .frozen and e.climate != .desert and !e.water_present and e.terrain_height <= lowest_block;
}

fn conflicts(a: Tree, b: Tree, width: u32) bool {
    const a_bounds = a.variant.geometry().bounds;
    const b_bounds = b.variant.geometry().bounds;
    const dx = hash.distanceX(b.root[0], a.root[0], width);
    const dy = @as(i64, b.root[1]) - a.root[1];
    // Leave a full empty block between at least one pair of horizontal bounds.
    return dx + b_bounds.min[0] <= @as(i64, a_bounds.max[0]) + gap and
        dx + b_bounds.max[0] >= @as(i64, a_bounds.min[0]) - gap and
        dy + b_bounds.min[1] <= @as(i64, a_bounds.max[1]) + gap and
        dy + b_bounds.max[1] >= @as(i64, a_bounds.min[1]) - gap;
}

fn higher(a: Tree, b: Tree) bool {
    return a.priority > b.priority or (a.priority == b.priority and (a.cell[1] < b.cell[1] or (a.cell[1] == b.cell[1] and a.cell[0] < b.cell[0])));
}

pub fn accepted(world: anytype, tree: Tree) bool {
    for (0..3) |oy| for (0..3) |ox| {
        if (ox == 1 and oy == 1) continue;
        const other = eligible(world, tree.cell[0] + @as(i64, @intCast(ox)) - 1, tree.cell[1] + @as(i64, @intCast(oy)) - 1) orelse continue;
        // Compare every eligible candidate, including candidates that lose a
        // different comparison. No recursive greedy/load-order acceptance.
        if (conflicts(tree, other, world.layout.size_in_blocks[0]) and higher(other, tree)) return false;
    };
    return true;
}

pub fn collect(world: anytype, coords: @Vector(2, i32), out: *[64]Tree) usize {
    const width = world.layout.size_in_blocks[0];
    const x = @as(i64, coords[0]) * chunk_size;
    const y = @as(i64, coords[1]) * chunk_size;
    const radius = shapes.max_horizontal_radius;
    const first_x = @divFloor(x - radius, cell_size) - 1;
    const last_x = @divFloor(x + chunk_size - 1 + radius, cell_size) + 1;
    const first_y = @divFloor(y - radius, cell_size) - 1;
    const last_y = @divFloor(y + chunk_size - 1 + radius, cell_size) + 1;
    const columns: usize = @intCast(last_x - first_x + 1);
    const rows: usize = @intCast(last_y - first_y + 1);
    std.debug.assert(columns <= 8 and rows <= 8);
    var candidates: [64]?Tree = @splat(null);
    for (0..rows) |row| for (0..columns) |column| {
        candidates[row * columns + column] = eligible(world, first_x + @as(i64, @intCast(column)), first_y + @as(i64, @intCast(row)));
    };
    var count: usize = 0;
    for (1..rows - 1) |row| for (1..columns - 1) |column| {
        const tree = candidates[row * columns + column] orelse continue;
        var wins = true;
        for (row - 1..row + 2) |ny| for (column - 1..column + 2) |nx| {
            if (nx == column and ny == row) continue;
            const other = candidates[ny * columns + nx] orelse continue;
            if (conflicts(tree, other, width) and higher(other, tree)) wins = false;
        };
        if (wins) {
            out[count] = tree;
            count += 1;
        }
    };
    return count;
}

pub fn at(world: anytype, x: i64, y: u32, z: u32) ?BlockType {
    const size = world.layout.size_in_blocks;
    const canonical: i64 = hash.wrappedX(x, size[0]);
    const radius = shapes.max_horizontal_radius;
    const first_x = @divFloor(canonical - radius, cell_size);
    const last_x = @divFloor(canonical + radius, cell_size);
    const first_y = @divFloor(@as(i64, y) - radius, cell_size);
    const last_y = @divFloor(@as(i64, y) + radius, cell_size);
    var cy = first_y;
    while (cy <= last_y) : (cy += 1) {
        var cx = first_x;
        while (cx <= last_x) : (cx += 1) {
            const tree = eligible(world, cx, cy) orelse continue;
            const block = tree.blockAt(canonical, y, z, size) orelse continue;
            if (accepted(world, tree)) return block;
        }
    }
    return null;
}

pub fn trunkRootAt(world: anytype, x: i64, y: u32) bool {
    const canonical = hash.wrappedX(x, world.layout.size_in_blocks[0]);
    const seed = hash.stream(world.seed, .trees, world.report.selected_attempt orelse 0);
    const h = hash.at(seed, canonical / cell_size, y / cell_size);
    if (canonical % cell_size != (h & 7) or y % cell_size != ((h >> 3) & 7)) return false;
    const tree = eligible(world, canonical / cell_size, y / cell_size) orelse return false;
    return tree.root[0] == canonical and tree.root[1] == y and accepted(world, tree);
}

test {
    _ = @import("generation_vegetation_tests.zig");
}
