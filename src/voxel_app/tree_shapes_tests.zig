const std = @import("std");
const shapes = @import("tree_shapes.zig");

const ShapeFixture = struct {
    id: shapes.ShapeId,
    stem: u8,
    height: i8,
    radius: i8,
    logs: u8,
    first_leaf: usize = 0,
    leaves_per_level: []const u8 = &.{},
    branches: []const shapes.Offset = &.{},
};

const fixtures = [_]ShapeFixture{
    .{ .id = .sapling, .stem = 0, .height = 1, .radius = 0, .logs = 0 },
    .{ .id = .young, .stem = 2, .height = 3, .radius = 1, .logs = 2, .first_leaf = 2, .leaves_per_level = &.{5} },
    .{ .id = .compact, .stem = 7, .height = 9, .radius = 2, .logs = 7, .first_leaf = 3, .leaves_per_level = &.{ 8, 24, 24, 24, 9, 1 } },
    .{ .id = .fork, .stem = 7, .height = 10, .radius = 2, .logs = 8, .first_leaf = 4, .leaves_per_level = &.{ 8, 21, 22, 23, 9, 1 }, .branches = &.{.{ 1, 0, 5 }} },
    .{ .id = .broad, .stem = 8, .height = 11, .radius = 3, .logs = 9, .first_leaf = 4, .leaves_per_level = &.{ 8, 23, 44, 44, 25, 9, 1 }, .branches = &.{.{ -1, 0, 5 }} },
    .{ .id = .spreading, .stem = 8, .height = 12, .radius = 3, .logs = 10, .first_leaf = 5, .leaves_per_level = &.{ 8, 23, 41, 43, 25, 9, 1 }, .branches = &.{ .{ 1, 0, 6 }, .{ 0, 1, 7 } } },
    .{ .id = .tall, .stem = 10, .height = 13, .radius = 2, .logs = 10, .first_leaf = 6, .leaves_per_level = &.{ 8, 24, 24, 24, 25, 9, 1 } },
};

test "every catalog turn has unique cells, exact bounds and column minima, and connected wood" {
    try std.testing.expectEqual(@as(u16, 1), shapes.version);
    for (fixtures, 0..) |fixture, id| {
        try std.testing.expectEqual(id, @backingInt(fixture.id));
        const original: shapes.Variant = .{ .shape_id = fixture.id, .quarter_turns = 0 };
        for (0..4) |turn| {
            const variant: shapes.Variant = .{ .shape_id = fixture.id, .quarter_turns = @intCast(turn) };
            const geometry = variant.geometry();
            try std.testing.expectEqualDeep(shapes.Bounds{
                .min = .{ -fixture.radius, -fixture.radius, 0 },
                .max = .{ fixture.radius, fixture.radius, fixture.height - 1 },
            }, geometry.bounds);
            try std.testing.expectEqual(original.geometry().cells.len, geometry.cells.len);
            try std.testing.expectEqual(fixture.stem, geometry.stem_height);
            try std.testing.expectEqual(fixture.logs, geometry.trunk_count);
            try std.testing.expect(geometry.trunk_count <= 12);

            var roles: [13][7][7]?shapes.Role = @splat(@splat(@splat(null)));
            var minima: [7][7]?i8 = @splat(@splat(null));
            var leaf_counts: [13]u8 = @splat(0);
            var logs: u8 = 0;
            var saplings: u8 = 0;
            for (geometry.cells) |cell| {
                const dx, const dy, const dz = cell.offset;
                try std.testing.expect(@abs(dx) <= fixture.radius and @abs(dy) <= fixture.radius);
                try std.testing.expect(dz >= 0 and dz < fixture.height);
                const x: usize = @intCast(dx + 3);
                const y: usize = @intCast(dy + 3);
                const z: usize = @intCast(dz);
                try std.testing.expectEqual(@as(?shapes.Role, null), roles[z][y][x]);
                roles[z][y][x] = cell.role;
                minima[y][x] = @min(minima[y][x] orelse dz, dz);
                switch (cell.role) {
                    .sapling => saplings += 1,
                    .trunk => logs += 1,
                    .leaf => leaf_counts[z] += 1,
                }
            }
            try std.testing.expectEqual(fixture.logs, logs);
            try std.testing.expectEqual(@as(u8, @intFromBool(fixture.id == .sapling)), saplings);
            if (fixture.id == .sapling) try std.testing.expectEqual(.sapling, geometry.roleAt(0, 0, 0));
            for (0..fixture.stem) |z| try std.testing.expectEqual(.trunk, geometry.roleAt(0, 0, @intCast(z)));
            for (fixture.branches) |branch| {
                const dx, const dy, const dz = rotated(branch, turn);
                try std.testing.expectEqual(.trunk, geometry.roleAt(dx, dy, dz));
                try std.testing.expect(@abs(dx) + @abs(dy) == 1 and dz >= 0 and dz < fixture.stem);
            }
            var expected_leaves: [13]u8 = @splat(0);
            @memcpy(expected_leaves[fixture.first_leaf..][0..fixture.leaves_per_level.len], fixture.leaves_per_level);
            try std.testing.expectEqual(expected_leaves, leaf_counts);

            for (geometry.columns) |column| {
                const x: usize = @intCast(column.offset[0] + 3);
                const y: usize = @intCast(column.offset[1] + 3);
                try std.testing.expectEqual(@as(?i8, column.min_z), minima[y][x]);
                minima[y][x] = null;
            }
            for (minima) |row| try std.testing.expectEqual(@as([7]?i8, @splat(null)), row);
            for (0..13) |z| for (0..7) |y| for (0..7) |x| {
                try std.testing.expectEqual(roles[z][y][x], geometry.roleAt(@as(i64, @intCast(x)) - 3, @as(i64, @intCast(y)) - 3, @intCast(z)));
            };
            for (original.geometry().cells) |cell| {
                const dx, const dy, const dz = rotated(cell.offset, turn);
                try std.testing.expectEqual(@as(?shapes.Role, cell.role), geometry.roleAt(dx, dy, dz));
            }
        }
    }
}

fn rotated(offset: shapes.Offset, turns: usize) shapes.Offset {
    var x, var y, const z = offset;
    for (0..turns) |_| {
        const previous_x = x;
        x = y;
        y = -previous_x;
    }
    return .{ x, y, z };
}

test "crown trims preserve the specified asymmetric cells and the space under the crown" {
    const fork: shapes.Variant = .{ .shape_id = .fork, .quarter_turns = 0 };
    for (5..8) |z| {
        for ([_]i64{ -2, 2 }) |y| {
            try std.testing.expectEqual(null, fork.geometry().roleAt(2, y, @intCast(z)));
            try std.testing.expectEqual(.leaf, fork.geometry().roleAt(-2, y, @intCast(z)));
        }
    }
    const broad: shapes.Variant = .{ .shape_id = .broad, .quarter_turns = 0 };
    try std.testing.expectEqual(null, broad.geometry().roleAt(3, 3, 6));
    try std.testing.expectEqual(.leaf, broad.geometry().roleAt(2, 3, 6));
    try std.testing.expectEqual(null, broad.geometry().roleAt(1, 0, 0));

    const spreading: shapes.Variant = .{ .shape_id = .spreading, .quarter_turns = 0 };
    for (7..9) |z| {
        for ([_]i64{ -2, 2 }) |y| {
            try std.testing.expectEqual(null, spreading.geometry().roleAt(3, y, @intCast(z)));
            try std.testing.expectEqual(.leaf, spreading.geometry().roleAt(2, y, @intCast(z)));
            try std.testing.expectEqual(.leaf, spreading.geometry().roleAt(-3, y, @intCast(z)));
        }
        try std.testing.expectEqual(.leaf, spreading.geometry().roleAt(3, 1, @intCast(z)));
    }
}

const world_size: shapes.WorldCell = .{ 64, 64, 64 };

test "intact descriptors reconstruct across XYZ chunks and the X seam in either traversal order" {
    const forest = [_]shapes.Descriptor{
        .{ .root = .{ 0, 31, 26 }, .variant = .{ .shape_id = .spreading, .quarter_turns = 1 } },
        .{ .root = .{ 63, 39, 31 }, .variant = .{ .shape_id = .broad, .quarter_turns = 3 } },
        .{ .root = .{ 31, 31, 30 }, .variant = .{ .shape_id = .fork, .quarter_turns = 2 } },
    };
    const chunk_count = 8;
    var projected: [chunk_count]usize = @splat(0);
    for (forest) |tree| {
        try std.testing.expect(tree.fits(world_size));
        for (tree.variant.geometry().cells) |cell| {
            const absolute = tree.worldCell(world_size, cell.offset).?;
            const x, const y, const z = absolute;
            const chunk = x / 32 + 2 * (y / 32) + 4 * (z / 32);
            projected[chunk] += 1;
            try std.testing.expectEqual(@as(?shapes.Role, cell.role), tree.roleAt(world_size, x, y, z));
            try std.testing.expectEqual(@as(?shapes.Role, cell.role), tree.roleAt(world_size, @as(i64, x) - world_size[0], y, z));
        }
    }

    for ([_]bool{ false, true }) |reverse| {
        for (0..chunk_count) |i| {
            const chunk: u32 = @intCast(if (reverse) chunk_count - 1 - i else i);
            const cx = (chunk % 2) * 32;
            const cy = (chunk / 2 % 2) * 32;
            const cz = (chunk / 4) * 32;
            var reconstructed: usize = 0;
            for (cz..cz + 32) |z| for (cy..cy + 32) |y| for (cx..cx + 32) |x| {
                var owners: u8 = 0;
                for (forest) |tree| {
                    if (tree.roleAt(world_size, @intCast(x), @intCast(y), @intCast(z)) != null) owners += 1;
                }
                try std.testing.expect(owners <= 1);
                reconstructed += owners;
            };
            try std.testing.expect(projected[chunk] > 0);
            try std.testing.expectEqual(projected[chunk], reconstructed);
        }
    }
}

test "planting repeats the catalog choice at wrapped aliases of the same canonical root" {
    const seed = 12345;
    const expected: shapes.Descriptor = .{ .root = .{ 63, 30, 28 }, .variant = .{ .shape_id = .spreading, .quarter_turns = 0 } };
    for ([_]i64{ -65, -1, 63, 127 }) |x| {
        try std.testing.expectEqualDeep(expected, shapes.choosePlantedAdult(seed, .{ x, 30, 28 }, world_size).?);
    }
    try std.testing.expectEqualDeep(shapes.Variant{ .shape_id = .broad, .quarter_turns = 2 }, shapes.choosePlantedAdult(seed, .{ 63, 30, 29 }, world_size).?.variant);
}

test "planting samples fitting variants and rejects roots without a complete adult" {
    for ([_][3]i64{ .{ 0, -1, 20 }, .{ 0, 1, 20 }, .{ 0, 62, 20 }, .{ 0, 64, 20 }, .{ 0, 20, -1 }, .{ 0, 20, 56 }, .{ 0, 20, 64 } }) |root| {
        try std.testing.expectEqual(null, shapes.choosePlantedAdult(0, root, world_size));
    }

    var all_turns: [4]bool = @splat(false);
    for (0..64) |seed| {
        const selected = shapes.choosePlantedAdult(seed, .{ 0, 2, 55 }, world_size).?;
        try std.testing.expectEqual(.compact, selected.variant.shape_id);
        try std.testing.expect(selected.fits(world_size));
        all_turns[selected.variant.quarter_turns] = true;
    }
    try std.testing.expectEqual(@as([4]bool, @splat(true)), all_turns);
}
