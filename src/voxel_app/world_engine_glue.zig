const std = @import("std");
const voxel = @import("engine").voxel_chunk;
const CHUNK_SIZE = @import("./consts.zig").CHUNK_SIZE;
const ChunkContent = @import("./world.zig").ChunkContent;
const environment = @import("./world_environment.zig");
const transformations = @import("block_transformations.zig");
pub const ClimateMap = environment.ClimateMap;

pub const BoundaryMasks = @import("./boundary_mask.zig").BoundaryMasks;

pub fn extractChunkSurfaceData(
    allocator: std.mem.Allocator,
    content: ChunkContent,
    neighbors: BoundaryMasks,
) voxel.ChunkSurfaceData {
    return tryExtractChunkSurfaceData(allocator, content, neighbors) catch @panic("OOM");
}

pub fn tryExtractChunkSurfaceData(allocator: std.mem.Allocator, content: ChunkContent, neighbors: BoundaryMasks) !voxel.ChunkSurfaceData {
    const climate: ClimateMap = @splat(@splat(.temperate));
    return tryExtractChunkSurfaceDataWithClimate(allocator, content, neighbors, &climate);
}

pub fn tryExtractChunkSurfaceDataWithClimate(allocator: std.mem.Allocator, content: ChunkContent, neighbors: BoundaryMasks, climate: *const ClimateMap) !voxel.ChunkSurfaceData {
    var result: voxel.ChunkSurfaceData = .{};
    errdefer result.deinit(allocator);
    if (content == .empty) return result;
    for (content.blocks.blocks, 0..) |slice, z| {
        for (slice, 0..) |row, y| {
            for (row, 0..) |block, x| {
                if (block == .basket) try result.food_containers.append(allocator, .{
                    .coords = voxel.makeInteriorBlockCoords(x, y, z),
                    .material = .basket,
                });
                if (block == .sapling) try result.custom_blocks.append(allocator, .{
                    .coords = .{ @intCast(x), @intCast(y), @intCast(z) },
                    .shape = .sapling,
                });
                if (!block.occludesFaces()) continue;
                const local = [3]u5{ @intCast(x), @intCast(y), @intCast(z) };
                for (std.enums.values(voxel.Side)) |side| {
                    const index = @backingInt(side);
                    const axis = index / 2;
                    const positive = index % 2 == 1;
                    var adjacent = local;
                    const at_boundary = local[axis] == (if (positive) CHUNK_SIZE - 1 else @as(u5, 0));
                    const occluded = if (at_boundary) blk: {
                        break :blk neighbors[index].contains(side, local);
                    } else blk: {
                        if (positive) adjacent[axis] += 1 else adjacent[axis] -= 1;
                        break :blk content.getBlock(adjacent).occludesFaces();
                    };
                    if (!occluded) try result.blocks_grouped_by_side[index].append(allocator, .{
                        .coords = .{ local[0], local[1], local[2] },
                        .block_type = renderMaterial(block, climate[y][x]),
                    });
                }
            }
        }
    }
    return result;
}

pub fn extractChunkGeometry(allocator: std.mem.Allocator, chunk: @import("world.zig").WorldChunk, neighbors: BoundaryMasks) voxel.ChunkSurfaceData {
    return tryExtractChunkGeometry(allocator, chunk, neighbors) catch @panic("OOM");
}

pub fn tryExtractChunkGeometry(allocator: std.mem.Allocator, chunk: @import("world.zig").WorldChunk, neighbors: BoundaryMasks) !voxel.ChunkSurfaceData {
    const climate: ClimateMap = @splat(@splat(.temperate));
    return tryExtractChunkGeometryWithClimate(allocator, chunk, neighbors, &climate);
}

pub fn extractChunkGeometryWithClimate(allocator: std.mem.Allocator, chunk: @import("world.zig").WorldChunk, neighbors: BoundaryMasks, climate: *const ClimateMap) voxel.ChunkSurfaceData {
    return tryExtractChunkGeometryWithClimate(allocator, chunk, neighbors, climate) catch @panic("OOM");
}

pub fn tryExtractChunkGeometryWithClimate(allocator: std.mem.Allocator, chunk: @import("world.zig").WorldChunk, neighbors: BoundaryMasks, climate: *const ClimateMap) !voxel.ChunkSurfaceData {
    var result = try tryExtractChunkSurfaceDataWithClimate(allocator, chunk.content, neighbors, climate);
    errdefer result.deinit(allocator);
    for (chunk.metadata.roads.items) |road| {
        const local = transformations.coordinates(road.index);
        try result.custom_blocks.append(allocator, .{ .coords = .{ local[0], local[1], local[2] }, .shape = .road(road.shape()) });
    }
    for (chunk.metadata.food_crates.keys(), chunk.metadata.food_crates.values()) |index, placed| {
        const local = transformations.coordinates(index);
        try result.food_containers.append(allocator, .{
            .coords = .{ local[0], local[1], local[2] },
            .material = .food_crate,
            .units = @intCast(placed.item.crate.units.count()),
            .settled_tick = @backingInt(placed.item.settled_tick),
        });
    }
    return result;
}

fn renderMaterial(block: voxel.BlockType, climate: environment.ClimateId) voxel.RenderMaterial {
    if (block == .grass) return switch (climate) {
        .frozen => .grass_frozen,
        .steppe => .grass_steppe,
        .temperate, .desert => .grass,
    };
    return voxel.RenderMaterial.fromBlock(block);
}

test "column climate changes covered soil appearance without changing saved materials" {
    const allocator = std.testing.allocator;
    var data = @import("./world_chunk_data.zig").WorldChunkData.initEmpty();
    var climate: ClimateMap = @splat(@splat(.temperate));
    const climates = [_]environment.ClimateId{ .frozen, .steppe, .temperate, .desert };
    const appearances = [_]voxel.RenderMaterial{ .grass_frozen, .grass_steppe, .grass, .grass };
    for (climates, 0..) |column_climate, i| {
        data.blocks[2][3][i * 2] = .grass;
        climate[3][i * 2] = column_climate;
    }
    data.blocks[2][5][0] = .sand;
    data.blocks[2][5][2] = .dirt;
    data.blocks[2][5][4] = .dirt;
    climate[5] = @splat(.frozen);
    var surface = try tryExtractChunkSurfaceDataWithClimate(allocator, .{ .blocks = &data }, @splat(.{}), &climate);
    defer surface.deinit(allocator);
    const tops = surface.blocks_grouped_by_side[@backingInt(voxel.Side.top)].items;
    for (appearances, 0..) |appearance, i| {
        try std.testing.expectEqual(appearance, tops[i].block_type);
        try std.testing.expectEqual(voxel.BlockType.grass, data.blocks[2][3][i * 2]);
    }
    try std.testing.expectEqual(voxel.RenderMaterial.sand, tops[4].block_type);
    try std.testing.expectEqual(voxel.RenderMaterial.dirt, tops[5].block_type);
    try std.testing.expectEqual(voxel.RenderMaterial.dirt, tops[6].block_type);
}

test "living wood and an adjacent placed log share the same opaque cube appearance" {
    const allocator = std.testing.allocator;
    var data = @import("./world_chunk_data.zig").WorldChunkData.initEmpty();
    data.blocks[1][1][1] = .living_trunk;
    data.blocks[1][1][2] = .tree_trunk;
    var surface = try tryExtractChunkSurfaceData(allocator, .{ .blocks = &data }, @splat(.{}));
    defer surface.deinit(allocator);
    for (std.enums.values(voxel.Side)) |side| {
        const faces = surface.blocks_grouped_by_side[@backingInt(side)].items;
        try std.testing.expectEqual(@as(usize, if (side == .left or side == .right) 1 else 2), faces.len);
        for (faces) |face| try std.testing.expectEqual(voxel.RenderMaterial.tree_trunk, face.block_type);
    }
}

test "neighbor masks cull matching faces and retain real exterior surfaces" {
    const allocator = std.testing.allocator;
    const WorldChunkData = @import("./world_chunk_data.zig").WorldChunkData;
    var solid = WorldChunkData.initSolid();
    var neighbors: BoundaryMasks = @splat(.{});
    neighbors[@backingInt(voxel.Side.left)] = .{ .rows = @splat(std.math.maxInt(u32)) };
    neighbors[@backingInt(voxel.Side.top)] = .{ .rows = @splat(std.math.maxInt(u32)) };
    var surface = extractChunkSurfaceData(allocator, .{ .blocks = &solid }, neighbors);
    defer surface.deinit(allocator);
    for (surface.blocks_grouped_by_side, 0..) |faces, i| {
        const expected: usize = if (i == @backingInt(voxel.Side.left) or i == @backingInt(voxel.Side.top)) 0 else CHUNK_SIZE * CHUNK_SIZE;
        try std.testing.expectEqual(expected, faces.items.len);
    }
    var neighbor = WorldChunkData.initSolid();
    neighbor.blocks[7][8][CHUNK_SIZE - 1] = .none;
    neighbors[0] = @import("./boundary_mask.zig").extract(&neighbor)[@backingInt(voxel.Side.right)];
    var opened = extractChunkSurfaceData(allocator, .{ .blocks = &solid }, neighbors);
    defer opened.deinit(allocator);
    try std.testing.expectEqual(1, opened.blocks_grouped_by_side[0].items.len);
    try std.testing.expectEqual([3]u8{ 0, 8, 7 }, opened.blocks_grouped_by_side[0].items[0].coords);
}

fn exerciseFallibleSurface(allocator: std.mem.Allocator) !void {
    var solid = @import("world_chunk_data.zig").WorldChunkData.initSolid();
    var surface = try tryExtractChunkSurfaceData(allocator, .{ .blocks = &solid }, @splat(.{}));
    defer surface.deinit(allocator);
    var copy = try surface.tryClone(allocator);
    defer copy.deinit(allocator);
    for (copy.blocks_grouped_by_side) |faces| try std.testing.expectEqual(CHUNK_SIZE * CHUNK_SIZE, faces.items.len);
}

test "surface preparation and transfer cloning clean up every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseFallibleSurface, .{});
}

test "food container surface copies preserve baskets and crate anchors without cube faces" {
    const allocator = std.testing.allocator;
    var chunk = @import("world.zig").WorldChunk.initEmpty();
    defer chunk.deinit(allocator);
    var content = @import("world_chunk_data.zig").WorldChunkData.initEmpty();
    const basket = [3]u5{ 2, 3, 4 };
    const crate = [3]u5{ 5, 6, 7 };
    content.blocks[basket[2]][basket[1]][basket[0]] = .basket;
    content.blocks[crate[2]][crate[1]][crate[0]] = .food_crate;
    chunk.content = .{ .blocks = try allocator.create(@TypeOf(content)) };
    chunk.content.blocks.* = content;
    try chunk.metadata.food_crates.put(allocator, transformations.index(crate), .{
        .item = .{ .crate = .{ .units = .init(146) }, .settled_tick = @fromBackingInt(8) },
        .lifetime = 1,
    });

    var surface = try tryExtractChunkGeometry(allocator, chunk, @splat(.{}));
    defer surface.deinit(allocator);
    var remote = try surface.tryClone(allocator);
    defer remote.deinit(allocator);
    for (remote.blocks_grouped_by_side) |faces| try std.testing.expectEqual(0, faces.items.len);
    try std.testing.expectEqualSlices(voxel.FoodContainerDraw, &.{
        .{ .coords = .{ 2, 3, 4 }, .material = .basket },
        .{ .coords = .{ 5, 6, 7 }, .material = .food_crate, .units = 146, .settled_tick = 8 },
    }, remote.food_containers.items);
}
