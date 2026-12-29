const std = @import("std");
const BlockType = @import("engine").voxel_chunk.BlockType;
const environment = @import("world_environment.zig");
const hash = @import("generation_hash.zig");
const vegetation = @import("generation_vegetation.zig");
const shapes = @import("tree_shapes.zig");

const Fixture = struct {
    layout: struct { size_in_blocks: [3]u32 = .{ 512, 512, 128 } } = .{},
    seed: u64 = 12345,
    report: struct { selected_attempt: ?u8 = 0 } = .{},
    first_start: [3]u32 = .{ 256, 256, 40 },
    base: environment.ColumnEnvironment = .{
        .climate = .temperate,
        .terrain_height = 40,
        .sea_level = 20,
        .water_present = false,
        .relief = .lowland,
        .mountain_strength = 0,
        .vegetation = .forest,
        .geology = .sedimentary,
        .surface_cover = .soil,
        .landmass_id = 1,
        .coast_distance = 200,
    },
    patches: [32]Patch = undefined,
    patch_count: usize = 0,
    sample_count: ?*usize = null,

    const Patch = struct { x: u32, y: u32, value: environment.ColumnEnvironment };

    pub fn baseEnvironmentAt(self: *const Fixture, x: i64, y: u32) environment.ColumnEnvironment {
        std.debug.assert(y < self.layout.size_in_blocks[1]);
        if (self.sample_count) |count| count.* += 1;
        const canonical = hash.wrappedX(x, self.layout.size_in_blocks[0]);
        for (self.patches[0..self.patch_count]) |patch| {
            if (patch.x == canonical and patch.y == y) return patch.value;
        }
        return self.base;
    }

    pub fn treeRootHasSoil(_: *const Fixture, _: u32, _: u32, e: environment.ColumnEnvironment) bool {
        return e.surface_cover == .soil;
    }

    fn set(self: *Fixture, x: i64, y: u32, value: environment.ColumnEnvironment) void {
        const canonical = hash.wrappedX(x, self.layout.size_in_blocks[0]);
        for (self.patches[0..self.patch_count]) |*patch| {
            if (patch.x == canonical and patch.y == y) {
                patch.value = value;
                return;
            }
        }
        self.patches[self.patch_count] = .{ .x = canonical, .y = y, .value = value };
        self.patch_count += 1;
    }

    fn isolate(self: *Fixture, tree: vegetation.Tree) void {
        var root = self.base;
        self.base.vegetation = .barren;
        root.terrain_height = tree.root[2];
        self.set(tree.root[0], tree.root[1], root);
    }
};

test "tree clearance retains downhill crowns far above local ground with bounded probes" {
    var world = Fixture{};
    var tree: vegetation.Tree = for (0..16) |cy| {
        const candidate = vegetation.eligible(&world, 0, @intCast(cy)) orelse continue;
        if (candidate.variant.shape_id == .broad) break candidate;
    } else return error.MissingTreeVariant;
    tree.root[2] = 60;
    world.isolate(tree);
    var samples: usize = 0;
    world.sample_count = &samples;
    const actual = vegetation.eligible(&world, tree.cell[0], tree.cell[1]).?;
    try std.testing.expectEqualDeep(tree, actual);
    try std.testing.expectEqual(tree.variant.geometry().columns.len, samples);
    try std.testing.expect(vegetation.accepted(&world, actual));

    var found_high_leaf = false;
    for (tree.variant.geometry().cells) |cell| {
        const x = @as(i64, tree.root[0]) + cell.offset[0];
        const y: u32 = @intCast(@as(i64, tree.root[1]) + cell.offset[1]);
        const z = tree.root[2] + @as(u32, @intCast(cell.offset[2]));
        const terrain = world.baseEnvironmentAt(x, y).terrain_height;
        try std.testing.expect(z >= terrain and z < world.layout.size_in_blocks[2]);
        try std.testing.expectEqual(@as(?BlockType, vegetation.blockForRole(cell.role)), vegetation.at(&world, x, y, z));
        found_high_leaf = found_high_leaf or (cell.role == .leaf and z > terrain + 8);
    }
    try std.testing.expect(found_high_leaf);
}

test "tree roots exclude exposed rock, sand, and mountains and accept steppe" {
    const tree: vegetation.Tree = for (0..16) |cy| {
        if (vegetation.eligible(&Fixture{}, 0, @intCast(cy))) |candidate| break candidate;
    } else return error.MissingTreeVariant;
    for ([_]environment.SurfaceCover{ .sand, .rock }) |cover| {
        var world = Fixture{};
        world.base.surface_cover = cover;
        try std.testing.expectEqual(@as(?vegetation.Tree, null), vegetation.eligible(&world, tree.cell[0], tree.cell[1]));
    }
    var world = Fixture{};
    world.base.relief = .mountain;
    try std.testing.expectEqual(@as(?vegetation.Tree, null), vegetation.eligible(&world, tree.cell[0], tree.cell[1]));
    world.base.relief = .lowland;
    world.base.climate = .steppe;
    try std.testing.expect(vegetation.eligible(&world, tree.cell[0], tree.cell[1]) != null);
}

test "tree clearance checks occupied columns across the X seam" {
    var world = Fixture{};
    const tree: vegetation.Tree = find: for (0..64) |cy| {
        const candidate = vegetation.eligible(&world, 0, @intCast(cy)) orelse continue;
        if (@as(i64, candidate.root[0]) + candidate.variant.geometry().bounds.min[0] < 0) break :find candidate;
    } else return error.MissingSeamTree;
    try std.testing.expectEqualDeep(tree, vegetation.eligible(&world, -64, tree.cell[1]).?);
    world.isolate(tree);
    for (tree.variant.geometry().columns) |column| {
        const x = @as(i64, tree.root[0]) + column.offset[0];
        if (x >= 0) continue;
        const y: u32 = @intCast(@as(i64, tree.root[1]) + column.offset[1]);
        const z = tree.root[2] + @as(u32, @intCast(column.min_z));
        try std.testing.expectEqual(@as(?BlockType, .leaves), vegetation.at(&world, x, y, z));
        try std.testing.expectEqual(@as(?BlockType, .leaves), vegetation.at(&world, x + 512, y, z));
        var blocker = world.base;
        blocker.terrain_height = z + 1;
        world.set(x + 512, y, blocker);
        try std.testing.expect(vegetation.eligible(&world, tree.cell[0], tree.cell[1]) == null);
        break;
    }
    try std.testing.expect(vegetation.eligible(&world, 0, -1) == null);
    try std.testing.expect(vegetation.eligible(&world, 0, 64) == null);
}

fn conflict(a: vegetation.Tree, b: vegetation.Tree) bool {
    const bounds_a = a.variant.geometry().bounds;
    const bounds_b = b.variant.geometry().bounds;
    const dx = hash.distanceX(b.root[0], a.root[0], 512);
    const dy = @as(i64, b.root[1]) - a.root[1];
    return @max(bounds_a.min[0], dx + bounds_b.min[0]) <= @min(bounds_a.max[0], dx + bounds_b.max[0]) + 1 and
        @max(bounds_a.min[1], dy + bounds_b.min[1]) <= @min(bounds_a.max[1], dy + bounds_b.max[1]) + 1;
}

test "tree priorities compare all eligible forms and retain a whole block horizontal gap" {
    var world = Fixture{};
    var trees: [256]vegetation.Tree = undefined;
    var count: usize = 0;
    for (0..16) |cy| for (0..16) |cx| {
        const tree = vegetation.eligible(&world, @intCast(cx), @intCast(cy)) orelse continue;
        trees[count] = tree;
        count += 1;
    };
    var chain_seen = false;
    chain: for (trees[0..count]) |a| for (trees[0..count]) |b| {
        if (!conflict(a, b) or b.priority <= a.priority) continue;
        for (trees[0..count]) |c| {
            if (!conflict(b, c) or conflict(a, c) or c.priority <= b.priority) continue;
            var isolated = Fixture{};
            isolated.base.vegetation = .barren;
            for ([_]vegetation.Tree{ a, b, c }) |tree| {
                var root = isolated.base;
                root.vegetation = .forest;
                isolated.set(tree.root[0], tree.root[1], root);
            }
            try std.testing.expect(!vegetation.accepted(&isolated, a));
            try std.testing.expect(!vegetation.accepted(&isolated, b));
            try std.testing.expect(vegetation.accepted(&isolated, c));
            chain_seen = true;
            break :chain;
        }
    };
    try std.testing.expect(chain_seen);
    var accepted_count: usize = 0;
    for (trees[0..count], 0..) |a, index| {
        if (!vegetation.accepted(&world, a)) continue;
        accepted_count += 1;
        for (trees[index + 1 .. count]) |b| {
            if (vegetation.accepted(&world, b)) try std.testing.expect(!conflict(a, b));
        }
    }
    try std.testing.expect(accepted_count > 10 and accepted_count < count);
}

test "catalog tree clearance uses every rotated occupied column and exact headroom" {
    var world = Fixture{};
    var variants: [shapes.adult_shapes.len][4]?vegetation.Tree = @splat(@splat(null));
    for (0..24) |cy| for (0..24) |cx| {
        const tree = vegetation.eligible(&world, @intCast(cx), @intCast(cy)) orelse continue;
        const variant = tree.variant;
        variants[@backingInt(variant.shape_id) - @backingInt(shapes.adult_shapes[0])][variant.quarter_turns] = tree;
    };
    for (variants) |turns| for (turns) |maybe_tree| {
        const tree = maybe_tree orelse return error.MissingTreeVariant;
        const geometry = tree.variant.geometry();
        world = .{};
        world.isolate(tree);
        world.layout.size_in_blocks[2] = tree.top();
        var samples: usize = 0;
        world.sample_count = &samples;
        try std.testing.expectEqualDeep(tree, vegetation.eligible(&world, tree.cell[0], tree.cell[1]).?);
        try std.testing.expectEqual(geometry.columns.len, samples);
        world.layout.size_in_blocks[2] -= 1;
        try std.testing.expect(vegetation.eligible(&world, tree.cell[0], tree.cell[1]) == null);
        world.layout.size_in_blocks[2] += 1;

        for (geometry.columns) |column| {
            const dx, const dy = column.offset;
            if (dx == 0 and dy == 0) continue;
            const x = @as(i64, tree.root[0]) + dx;
            const y: u32 = @intCast(@as(i64, tree.root[1]) + dy);
            const z = tree.root[2] + @as(u32, @intCast(column.min_z));
            const unobstructed = world;
            var neighbor = world.base;
            neighbor.terrain_height = z;
            world.set(x, y, neighbor);
            try std.testing.expectEqualDeep(tree, vegetation.eligible(&world, tree.cell[0], tree.cell[1]).?);
            try std.testing.expectEqual(tree.blockAt(x, y, z, world.layout.size_in_blocks), vegetation.at(&world, x, y, z));
            neighbor.terrain_height += 1;
            world.set(x, y, neighbor);
            try std.testing.expect(vegetation.eligible(&world, tree.cell[0], tree.cell[1]) == null);
            neighbor.terrain_height = z;
            for ([_]environment.ClimateId{ .desert, .frozen }) |climate| {
                neighbor.climate = climate;
                world.set(x, y, neighbor);
                try std.testing.expect(vegetation.eligible(&world, tree.cell[0], tree.cell[1]) == null);
            }
            neighbor.climate = .temperate;
            neighbor.water_present = true;
            world.set(x, y, neighbor);
            try std.testing.expect(vegetation.eligible(&world, tree.cell[0], tree.cell[1]) == null);
            world = unobstructed;
        }
    };
}

test "catalog tree clearance ignores empty corners and requires both finite Y bounds" {
    var world = Fixture{};
    var wide_tree: ?vegetation.Tree = null;
    for (0..24) |cy| {
        const tree = vegetation.eligible(&world, 0, @intCast(cy)) orelse continue;
        if (tree.variant.geometry().bounds.max[0] == 3) {
            wide_tree = tree;
            break;
        }
    }
    const tree = wide_tree orelse return error.MissingWideTree;
    const x, const y, _ = tree.root;
    world.isolate(tree);
    var blocked = world.base;
    blocked.terrain_height = world.layout.size_in_blocks[2];
    blocked.climate = .frozen;
    world.set(@as(i64, x) - 3, y + 3, blocked);
    try std.testing.expectEqualDeep(tree, vegetation.eligible(&world, tree.cell[0], tree.cell[1]).?);
    for ([_]i64{ 0, 63 }) |edge| {
        var clipped: usize = 0;
        var fitting: usize = 0;
        for (0..64) |seed| {
            world = .{ .seed = seed };
            const h = hash.at(hash.stream(world.seed, .trees, 0), 0, edge);
            if ((h >> 12) % 1_000_000 >= 640_000) continue;
            const selection = hash.mix(h ^ 0x5452454553484150);
            const variant: shapes.Variant = .{ .shape_id = shapes.adult_shapes[selection % shapes.adult_shapes.len], .quarter_turns = @truncate(selection >> 32) };
            const root_y = edge * 8 + @as(i64, @intCast((h >> 3) & 7));
            const bounds = variant.geometry().bounds;
            const fits = root_y + bounds.min[1] >= 0 and root_y + bounds.max[1] < 512;
            try std.testing.expectEqual(fits, vegetation.eligible(&world, 0, edge) != null);
            if (fits) fitting += 1 else clipped += 1;
        }
        try std.testing.expect(clipped > 0 and fitting > 0);
    }
}
