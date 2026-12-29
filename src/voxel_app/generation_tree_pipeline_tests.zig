const std = @import("std");
const engine = @import("engine");
const BlockType = engine.voxel_chunk.BlockType;
const generation = @import("world_generator.zig");
const ColumnGenerator = generation.ColumnGenerator;
const PreparedWorldGenerator = generation.PreparedWorldGenerator;
const hash = @import("generation_hash.zig");
const NaturalWorld = @import("natural_generator.zig").NaturalWorld;
const vegetation = @import("generation_vegetation.zig");
const ownership = @import("tree_ownership.zig");
const WorldChunk = @import("world.zig").WorldChunk;
const ChunkId = @import("consts.zig").ChunkId;

const allocator = std.testing.allocator;
const layout = engine.WorldLayout.init(.{ .size_in_chunks = .{ 64, 64, 4 } }) catch unreachable;

const SeamForest = struct {
    owners: [256]u8 = @splat(0),
    coast: [256]u16 = @splat(0),
    world: NaturalWorld = undefined,

    fn init(self: *SeamForest) !void {
        for (2..14) |y| for (0..8) |column| {
            const x = (column + 12) % 16;
            self.owners[y * 16 + x] = 1;
            self.coast[y * 16 + x] = @intCast(@min(column + 1, 8 - column, y - 1, 14 - y));
        };
        self.world = .{
            .layout = &layout,
            .seed = 12345,
            .settings = .{},
            .climate = .{ .seed = hash.stream(12345, .climate, 0), .width = 2048, .height = 2048, .displacement = (generation.NaturalSettings{}).climateDisplacement(2048) },
            .geography = .{ .seed = hash.stream(12345, .continents, 0), .width = 2048, .height = 2048, .depth = 128, .sea_level = 48, .continent_count = 1, .island_count = 0, .macro_width = 16, .macro_height = 16, .owners = &self.owners, .coastal_distance = &self.coast },
            .first_start = .{ 256, 640, 48 },
            .report = .{ .selected_attempt = 0 },
            .deposits = .{ .width = 2048, .height = 2048 },
            .tree_version = .catalog,
        };
        self.world.geography.core_seeds[0] = .{ 1, 8 };
        try self.world.geography.prepareCoast(allocator);
    }

    fn deinit(self: *SeamForest) void {
        self.world.geography.coast_field.deinit(allocator);
    }

    fn prepared(self: *SeamForest) PreparedWorldGenerator {
        return .{ .layout = &layout, .seed_value = self.world.seed, .kind = .{ .natural = &self.world } };
    }

    fn spanningTree(self: *const SeamForest) !vegetation.Tree {
        for (0..layout.size_in_blocks[1] / 8) |cy| for ([_]i64{ 0, layout.size_in_blocks[0] / 8 - 1 }) |cx| {
            const tree = vegetation.eligible(&self.world, cx, @intCast(cy)) orelse continue;
            const bounds = tree.form.catalog.geometry().bounds;
            const x, const y, const z = tree.root;
            const crosses_seam = @as(i64, x) + bounds.min[0] < 0 or @as(i64, x) + bounds.max[0] >= layout.size_in_blocks[0];
            if (!crosses_seam or z / 32 == (tree.top() - 1) / 32 or
                @divFloor(@as(i64, y) + bounds.min[1], 32) == @divFloor(@as(i64, y) + bounds.max[1], 32)) continue;
            if (vegetation.accepted(&self.world, tree)) return tree;
        };
        return error.NoSpanningTreeInFixture;
    }
};

fn generate(prepared: *const PreparedWorldGenerator, a: std.mem.Allocator, id: ChunkId) !WorldChunk {
    const x, const y, const z = layout.decodeChunkId(id);
    const column = ColumnGenerator.init(prepared, .{ x, y });
    return column.tryGenerateChunk(a, z);
}

fn expectExactTreeCells(chunk: WorldChunk, id: ChunkId) !void {
    const coords = layout.decodeChunkId(id);
    var seen = std.StaticBitSet(32 * 32 * 32).empty;
    for (chunk.metadata.trees.entries.items) |record| {
        try std.testing.expectEqual(@as(u64, 0), record.lifetime);
        var local_cells = ownership.intersect(record.descriptor, &layout, coords);
        const first = local_cells.next() orelse return error.EmptyTreeReference;
        var next: ?ownership.ChunkCell = first;
        while (next) |cell| : (next = local_cells.next()) {
            const index = @import("block_transformations.zig").index(cell.local);
            try std.testing.expect(!seen.isSet(index));
            seen.set(index);
            try std.testing.expectEqual(vegetation.catalogBlock(cell.role), chunk.content.getBlock(cell.local));
        }
    }
    const data = chunk.content.toData();
    for (std.mem.asBytes(&data.blocks), 0..) |material, index| {
        try std.testing.expect(material != @backingInt(BlockType.tree_trunk));
        const tree_block = material == @backingInt(BlockType.leaves) or material == @backingInt(BlockType.living_trunk);
        try std.testing.expectEqual(tree_block, seen.isSet(index));
    }
    try std.testing.expectEqual(@as(usize, 0), chunk.metadata.timed.events.items.len);
}

test "catalog forest chunks agree across XYZ and the X seam when a crown is generated before its root" {
    var forest: SeamForest = .{};
    try forest.init();
    defer forest.deinit();
    const prepared = forest.prepared();
    const tree = try forest.spanningTree();
    const record = ownership.Record.generated(.{ .root = tree.root, .variant = tree.form.catalog });
    const root_id = record.rootChunk(&layout);
    var chunk_ids: [ownership.max_intersecting_chunks]ChunkId = undefined;
    const ids = ownership.intersectingChunks(record.descriptor, &layout, &chunk_ids);
    try std.testing.expect(ids.len > 4);
    const crown_id = ids[ids.len - 1];
    try std.testing.expect(layout.decodeChunkId(crown_id)[2] > layout.decodeChunkId(root_id)[2]);

    var reverse_chunks: [ownership.max_intersecting_chunks]WorldChunk = undefined;
    var initialized: usize = 0;
    defer for (reverse_chunks[0..initialized]) |chunk| chunk.deinit(allocator);
    var projected_cells: usize = 0;
    for (0..ids.len) |i| {
        const id = ids[ids.len - 1 - i];
        const chunk = try generate(&prepared, allocator, id);
        reverse_chunks[i] = chunk;
        initialized += 1;
        try std.testing.expectEqualDeep(record, chunk.metadata.trees.find(record.instance()).?);
        try expectExactTreeCells(chunk, id);

        const coords = layout.decodeChunkId(id);
        var cells = ownership.intersect(record.descriptor, &layout, coords);
        while (cells.next()) |cell| {
            const x = @as(i64, coords[0]) * 32 + cell.local[0];
            const y = @as(u32, @intCast(coords[1])) * 32 + cell.local[1];
            const z = @as(u32, @intCast(coords[2])) * 32 + cell.local[2];
            const material = chunk.content.getBlock(cell.local);
            try std.testing.expectEqual(material, prepared.referenceMaterialAt(x, y, z));
            try std.testing.expectEqual(material, prepared.referenceMaterialAt(x - layout.size_in_blocks[0], y, z));
            projected_cells += 1;
        }
    }
    try std.testing.expectEqual(record.descriptor.variant.geometry().cells.len, projected_cells);
    for (ids, 0..) |id, i| {
        const forward = try generate(&prepared, allocator, id);
        defer forward.deinit(allocator);
        const reverse = reverse_chunks[ids.len - 1 - i];
        try std.testing.expectEqualDeep(forward.metadata.trees.entries.items, reverse.metadata.trees.entries.items);
        try std.testing.expectEqualDeep(forward.content.toData(), reverse.content.toData());
    }
}

test "catalog chunk failure during metadata allocation frees blocks and allows the same column to retry" {
    var forest: SeamForest = .{};
    try forest.init();
    defer forest.deinit();
    const prepared = forest.prepared();
    const tree = try forest.spanningTree();
    const record = ownership.Record.generated(.{ .root = tree.root, .variant = tree.form.catalog });
    var buffer: [ownership.max_intersecting_chunks]ChunkId = undefined;
    const ids = ownership.intersectingChunks(record.descriptor, &layout, &buffer);
    const x, const y, const z = layout.decodeChunkId(ids[ids.len - 1]);
    const column = ColumnGenerator.init(&prepared, .{ x, y });
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, column.tryGenerateChunk(failing.allocator(), z));
    try std.testing.expectEqual(@as(usize, 1), failing.allocations);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    const retried = try column.tryGenerateChunk(allocator, z);
    defer retried.deinit(allocator);
    const fresh = try generate(&prepared, allocator, ids[ids.len - 1]);
    defer fresh.deinit(allocator);
    try std.testing.expectEqualDeep(record, retried.metadata.trees.find(record.instance()).?);
    try std.testing.expectEqualDeep(fresh.metadata.trees.entries.items, retried.metadata.trees.entries.items);
    try std.testing.expectEqualDeep(fresh.content.toData(), retried.content.toData());
}

test "catalog generator clears support grass and rejects exposed deposits at the root" {
    var forest: SeamForest = .{};
    try forest.init();
    defer forest.deinit();
    const prepared = forest.prepared();
    const tree = try forest.spanningTree();
    const record = ownership.Record.generated(.{ .root = tree.root, .variant = tree.form.catalog });
    const x, const y, const z = record.supportCell().?;
    const coords = layout.encodeChunkId(x / 32, y / 32, z / 32);
    const local = [3]u5{ @truncate(x), @truncate(y), @truncate(z) };
    {
        const chunk = try generate(&prepared, allocator, coords);
        defer chunk.deinit(allocator);
        try std.testing.expectEqual(.dirt, chunk.content.getBlock(local));
        try std.testing.expectEqual(.dirt, prepared.referenceMaterialAt(x, y, z));
    }

    // Place a deposit whose upper face reaches the surface of this soil column.
    const deposits = &forest.world.deposits;
    deposits.items[0] = .{ .id = 0, .resource = .coal, .size_class = .small, .center = .{ x, y, z - 1 }, .radii = .{ 1, 1, 1 }, .priority = 0, .minimum_effective_blocks = 0 };
    deposits.count = 1;
    const bin = y * 8 / deposits.height * 8 + x * 8 / deposits.width;
    deposits.bins[bin][0] = 0;
    deposits.bin_counts[bin] = 1;
    try std.testing.expectEqual(.soil, forest.world.baseEnvironmentAt(x, y).surface_cover);
    try std.testing.expect(vegetation.eligible(&forest.world, tree.cell[0], tree.cell[1]) == null);
    const chunk = try generate(&prepared, allocator, coords);
    defer chunk.deinit(allocator);
    try std.testing.expectEqual(.coal, chunk.content.getBlock(local));
    try std.testing.expectEqual(.coal, prepared.referenceMaterialAt(x, y, z));
    try std.testing.expectEqual(.none, prepared.referenceMaterialAt(x, y, z + 1));
    try std.testing.expect(chunk.metadata.trees.find(record.instance()) == null);
}

test "catalog root at a vertical chunk boundary clears grass without a support-only reference" {
    var forest: SeamForest = .{};
    try forest.init();
    defer forest.deinit();
    const low_tree = try forest.spanningTree();
    const rise = 32 - low_tree.root[2] % 32;
    // The fixture has no mountains. Raising the sea level also raises its
    // unclamped mainland surface while leaving the candidate lattice fixed.
    forest.world.geography.sea_level += rise;
    const tree = vegetation.eligible(&forest.world, low_tree.cell[0], low_tree.cell[1]).?;
    try std.testing.expect(vegetation.accepted(&forest.world, tree));
    try std.testing.expectEqual(low_tree.root[2] + rise, tree.root[2]);
    try std.testing.expectEqual(@as(u32, 0), tree.root[2] % 32);

    const prepared = forest.prepared();
    const record = ownership.Record.generated(.{ .root = tree.root, .variant = tree.form.catalog });
    const x, const y, const z = record.supportCell().?;
    const support = try generate(&prepared, allocator, layout.encodeChunkId(x / 32, y / 32, z / 32));
    defer support.deinit(allocator);
    try std.testing.expectEqual(.dirt, support.content.getBlock(.{ @truncate(x), @truncate(y), @truncate(z) }));
    try std.testing.expectEqual(.dirt, prepared.referenceMaterialAt(x, y, z));
    try std.testing.expect(support.metadata.trees.find(record.instance()) == null);

    const root = try generate(&prepared, allocator, record.rootChunk(&layout));
    defer root.deinit(allocator);
    try std.testing.expectEqual(.living_trunk, root.content.getBlock(.{ @truncate(x), @truncate(y), 0 }));
    try std.testing.expectEqualDeep(record, root.metadata.trees.find(record.instance()).?);
}
