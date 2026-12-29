const ChunkCoords = @import("../world_math.zig").ChunkCoords;
const std = @import("std");
pub const custom_block = @import("custom_block.zig");

pub const CHUNK_SIZE = @import("../chunk_utils.zig").CHUNK_SIZE;

pub const Side = enum(u8) {
    left = 0, //   -x
    right = 1, //  +x
    front = 2, //  -y
    back = 3, //   +y
    bottom = 4, // -z
    top = 5, //    +z

    pub fn getOffset(self: Side) ChunkCoords {
        return switch (self) {
            .left => .{ -1, 0, 0 },
            .right => .{ 1, 0, 0 },
            .front => .{ 0, -1, 0 },
            .back => .{ 0, 1, 0 },
            .bottom => .{ 0, 0, -1 },
            .top => .{ 0, 0, 1 },
        };
    }

    pub fn getOpposite(self: Side) Side {
        switch (self) {
            .left => return .right,
            .right => return .left,
            .front => return .back,
            .back => return .front,
            .bottom => return .top,
            .top => return .bottom,
        }
    }

    pub fn getOppositeIndex(self: Side) u8 {
        return @backingInt(self.getOpposite());
    }
};

comptime {
    if (@sizeOf(BlockType) != 1 or @sizeOf([32][32][32]BlockType) != 32768)
        @compileError("persistence v1 requires byte-sized block storage");
}

pub const BlockType = enum(u8) {
    none = 0,
    /// Natural rock. Mining yields crushed stone; players cannot place this type.
    stone = 1,
    /// Bare soil. Grass is surface cover with identical structural capability.
    dirt = 2,
    /// Grass-covered soil; not a separately placeable material.
    grass = 3,
    water = 4,
    sand = 5,
    snow = 6,
    /// Reserved legacy soil encoding. Current rulesets reject it on load.
    packed_dirt = 7,
    crushed_stone = 8,
    tree_trunk = 9,
    planks = 10,
    rebar = 11,
    reinforced_concrete = 12,
    country_road_solid = 13,
    /// Selection/validation material; stored cells use custom plus sparse metadata.
    country_road_adaptive = 14,
    leaves = 15,
    metal_ore = 16,
    limestone = 17,
    clay = 18,
    coal = 19,
    deeprock = 20,
    pallet = 23,
    toolbox = 24,
    cement = 25,
    plain_concrete = 26,
    basket = 27,
    food_crate = 28,
    // 29 is reserved for the basket in quarry records.
    /// Stem or woody branch belonging to a living tree.
    living_trunk = 30,
    /// Crafted tree starter. Ordinary terrain placement cannot plant it.
    sapling = 31,
    custom = 255,

    pub fn occludesFaces(self: BlockType) bool {
        return switch (self) {
            .none, .custom, .country_road_adaptive, .pallet, .basket, .food_crate, .sapling => false,
            else => true,
        };
    }

    pub fn isRoad(self: BlockType) bool {
        return self == .country_road_solid or self == .country_road_adaptive or self == .custom;
    }

    pub fn isEarth(self: BlockType) bool {
        return self == .dirt or self == .grass;
    }

    pub fn isWood(self: BlockType) bool {
        return self == .tree_trunk or self == .planks;
    }

    pub fn isReinforced(self: BlockType) bool {
        return self == .rebar or self == .reinforced_concrete;
    }

    pub fn isMineralConstruction(self: BlockType) bool {
        return self == .crushed_stone or self == .plain_concrete or self.isReinforced();
    }

    pub fn isNaturalRock(self: BlockType) bool {
        return switch (self) {
            .stone, .metal_ore, .limestone, .coal, .deeprock => true,
            else => false,
        };
    }

    pub fn isStablePlatformMaterial(self: BlockType) bool {
        return self.isEarth() or self == .clay or self.isNaturalRock() or self.isMineralConstruction();
    }

    pub fn isStructural(self: BlockType) bool {
        return self.isStablePlatformMaterial() or self.isWood();
    }

    /// Material selection for warehouses, including food stored by units.
    pub fn canStoreInWarehouse(self: BlockType) bool {
        return self == .food_crate or self.canStoreAsWarehouseBlock();
    }

    pub fn canStoreAsWarehouseBlock(self: BlockType) bool {
        return switch (self) {
            .dirt, .sand, .snow, .crushed_stone, .tree_trunk, .planks, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive, .metal_ore, .limestone, .clay, .coal, .pallet, .toolbox, .cement, .plain_concrete, .basket, .sapling => true,
            else => false,
        };
    }

    /// Item eligibility used by extraction and the player's carried slot.
    pub fn canCarryInInventory(self: BlockType) bool {
        return self == .sapling or self.isPlaceable();
    }

    /// Floor-dependent fixtures use one real, eligible material directly below them.
    pub fn canSupportPallet(self: BlockType) bool {
        return self.isStructural() or self == .country_road_solid;
    }

    pub fn requiresDirectFloor(self: BlockType) bool {
        return switch (self) {
            .pallet, .toolbox, .cement, .basket, .food_crate => true,
            else => false,
        };
    }

    /// Occupied cells that cannot support other blocks.
    pub fn providesNoStructuralSupport(self: BlockType) bool {
        return self.requiresDirectFloor() or self == .living_trunk or self == .leaves or self == .sapling;
    }

    pub fn isPlaceable(self: BlockType) bool {
        return switch (self) {
            .dirt, .water, .sand, .snow, .crushed_stone, .tree_trunk, .planks, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive, .metal_ore, .limestone, .clay, .coal, .pallet, .toolbox, .cement, .plain_concrete, .basket, .food_crate => true,
            else => false,
        };
    }

    /// Capability is explicit: an absent item never grants removal permission.
    pub fn miningPolicy(self: BlockType) MiningPolicy {
        return switch (self) {
            .stone => .{ .yields = .crushed_stone },
            .dirt, .grass => .{ .yields = .dirt },
            .custom => .{ .yields = .country_road_adaptive },
            .water, .sand, .snow, .crushed_stone, .tree_trunk, .planks, .rebar, .reinforced_concrete, .country_road_solid, .country_road_adaptive, .metal_ore, .limestone, .clay, .coal, .pallet, .toolbox, .cement, .plain_concrete, .basket, .food_crate => .{ .yields = self },
            .leaves => .remove_without_item,
            else => .forbidden,
        };
    }

    pub fn minedType(self: BlockType) ?BlockType {
        return switch (self.miningPolicy()) {
            .yields => |item| item,
            .forbidden, .remove_without_item => null,
        };
    }
};

pub const MiningPolicy = union(enum) {
    forbidden,
    remove_without_item,
    yields: BlockType,
};

/// GPU appearances. Climate cover IDs never enter saved blocks or inventories.
pub const RenderMaterial = enum(u8) {
    none = 0,
    stone = 1,
    dirt = 2,
    grass = 3,
    water = 4,
    sand = 5,
    snow = 6,
    packed_dirt = 7,
    crushed_stone = 8,
    tree_trunk = 9,
    planks = 10,
    rebar = 11,
    reinforced_concrete = 12,
    country_road_solid = 13,
    country_road_adaptive = 14,
    leaves = 15,
    metal_ore = 16,
    limestone = 17,
    clay = 18,
    coal = 19,
    deeprock = 20,
    grass_steppe = 21,
    grass_frozen = 22,
    pallet = 23,
    toolbox = 24,
    cement = 25,
    plain_concrete = 26,
    basket = 27,
    food_crate = 28,
    sapling = 31,
    custom = 255,

    pub fn fromBlock(block: BlockType) RenderMaterial {
        if (block == .living_trunk) return .tree_trunk;
        return @fromBackingInt(@intCast(@backingInt(block)));
    }
};

/// Four-byte face record decoded from a u32 by WGSL. See docs/rendering.md for GPU_ naming.
pub const GPU_BlockInfo = extern struct {
    coords: [3]u8,
    block_type: RenderMaterial,
};

pub fn makeInteriorBlockCoords(x: anytype, y: anytype, z: anytype) [3]u8 {
    return .{
        @intCast(x),
        @intCast(y),
        @intCast(z),
    };
}

comptime {
    std.debug.assert(@sizeOf(GPU_BlockInfo) == 4);
    std.debug.assert(@offsetOf(GPU_BlockInfo, "block_type") == 3);
    for (@typeInfo(BlockType).@"enum".field_names, @typeInfo(BlockType).@"enum".field_values) |field_name, field_value| {
        if (field_value == @backingInt(BlockType.living_trunk)) continue;
        std.debug.assert(@backingInt(@field(RenderMaterial, field_name)) == field_value);
    }
}

pub const BlockCoordList = std.ArrayList(GPU_BlockInfo);

/// Chunk metadata matching GPU_ChunkInfo in shaders/voxel/geometry.wgsl.
pub const GPU_ChunkInfo = extern struct {
    // TODO: can we hold all needed info in [8]u32 -> [8][u10,u10,u10,u2], 10 bits per coord
    // [2]u16 = {count, index}
    view_side_data_indices: [8][3][2]u16, // 96 bytes
    chunk_origin: [3]i32, // 12 bytes; explicit layout, not a padded CPU vector
    data_slot_index: u32, // 4 bytes
    // total: 112 bytes
};

comptime {
    // @compileLog("GPU_ChunkInfo size", @sizeOf(GPU_ChunkInfo));
    std.debug.assert(@sizeOf(GPU_ChunkInfo) == 112);
    std.debug.assert(@offsetOf(GPU_ChunkInfo, "chunk_origin") == 96);
    std.debug.assert(@offsetOf(GPU_ChunkInfo, "data_slot_index") == 108);
}

pub const Layer = enum { terrain, construction };

/// Identifies the complete data/composition and subscription used by a surface.
/// An upload becomes current only after it has successfully replaced its layer.
pub const GeometryStamp = struct {
    subscription_id: u64 = 0,
    chunk_revision: u64 = 0,
    surface_revision: u64 = 0,
    composition_revision: u64 = 0,
};

/// Sparse container appearance. Loose crates carry their decay anchor so the
/// client can project their fill between chunk updates.
pub const FoodContainerDraw = struct {
    coords: [3]u8,
    material: BlockType,
    units: u16 = 0,
    settled_tick: u64 = 0,
};

pub const VoxelChunk = struct {
    pub const Self = @This();

    // TODO: should we add chunk_id here?
    chunk_origin: ChunkCoords,
    layer: Layer = .terrain,
    geometry_stamp: GeometryStamp = .{},

    // if null, then it means that the chunk is not resident on the GPU most likely because does not have visible faces
    gpu_residence_info: ?GpuResidenceInfo = null,
    custom_blocks: std.ArrayList(custom_block.Draw) = .empty,
    food_containers: std.ArrayList(FoodContainerDraw) = .empty,

    // Half-open instance ranges in the formed/adaptive GPU batches.
    custom_ranges: [custom_block.vertex_counts.len]@import("../chunk_visibility.zig").InstanceRange = @splat(.{}),

    pub fn hasGeometry(self: *const Self) bool {
        return self.gpu_residence_info != null or self.custom_blocks.items.len != 0 or self.food_containers.items.len != 0;
    }

    pub fn init(chunk_origin: ChunkCoords) Self {
        return .{
            .chunk_origin = chunk_origin,
        };
    }
};

pub const GpuResidenceInfo = struct {
    faces_count_per_view: [8]u16,
    chunk_index: u32,
    data_slot_index: u32,
    data_slot_size_level: u8,

    pub fn vertexCount(self: GpuResidenceInfo, view: usize) u32 {
        return @as(u32, self.faces_count_per_view[view]) * 6;
    }

    /// A null view submits all six sides in one draw. The shader consumes
    /// the two complementary three-side lists consecutively in that mode.
    /// Returns the number of submitted triangles.
    pub fn drawFaces(self: GpuResidenceInfo, pass: anytype, view: ?u3) u32 {
        const vertices = if (view) |v| self.vertexCount(v) else self.vertexCount(0) + self.vertexCount(7);
        const mode: u32 = if (view) |v| v else 8;
        if (vertices > 0) pass.draw(vertices, 1, 0, (self.chunk_index << 4) | mode);
        return vertices / 3;
    }
};

/// Chunk surface payload: exposed block coordinates/materials grouped by face side,
/// plus separate custom blocks and food containers. Fully occluded ordinary blocks are omitted.
pub const ChunkSurfaceData = struct {
    const Self = @This();

    blocks_grouped_by_side: [6]BlockCoordList = @splat(BlockCoordList.empty),
    custom_blocks: std.ArrayList(custom_block.Draw) = .empty,
    food_containers: std.ArrayList(FoodContainerDraw) = .empty,

    pub fn clone(self: Self, allocator: std.mem.Allocator) Self {
        return self.tryClone(allocator) catch @panic("OOM");
    }

    pub fn tryClone(self: Self, allocator: std.mem.Allocator) !Self {
        var copy: Self = .{};
        errdefer copy.deinit(allocator);
        try copy.custom_blocks.appendSlice(allocator, self.custom_blocks.items);
        try copy.food_containers.appendSlice(allocator, self.food_containers.items);
        for (self.blocks_grouped_by_side, &copy.blocks_grouped_by_side) |source, *dest| {
            try dest.appendSlice(allocator, source.items);
        }
        return copy;
    }

    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.custom_blocks.deinit(allocator);
        self.food_containers.deinit(allocator);
        for (&self.blocks_grouped_by_side) |*block| {
            block.deinit(allocator);
        }
    }

    pub fn initWithTestData(allocator: std.mem.Allocator) void {
        var chunk_surface_data: Self = .{};

        chunk_surface_data.blocks_grouped_by_side[0].append(allocator, .{ .coords = .{ 0, 0, 0 }, .block_type = .stone }) catch unreachable;
        chunk_surface_data.blocks_grouped_by_side[1].append(allocator, .{ .coords = .{ 0, 0, 0 }, .block_type = .stone }) catch unreachable;
        chunk_surface_data.blocks_grouped_by_side[2].append(allocator, .{ .coords = .{ 0, 0, 0 }, .block_type = .stone }) catch unreachable;
        chunk_surface_data.blocks_grouped_by_side[3].append(allocator, .{ .coords = .{ 0, 0, 0 }, .block_type = .stone }) catch unreachable;
        chunk_surface_data.blocks_grouped_by_side[4].append(allocator, .{ .coords = .{ 0, 0, 0 }, .block_type = .stone }) catch unreachable;
        chunk_surface_data.blocks_grouped_by_side[5].append(allocator, .{ .coords = .{ 0, 0, 0 }, .block_type = .stone }) catch unreachable;

        chunk_surface_data.blocks_grouped_by_side[0].append(allocator, .{ .coords = .{ 1, 1, 0 }, .block_type = .stone }) catch unreachable;
        chunk_surface_data.blocks_grouped_by_side[0].append(allocator, .{ .coords = .{ 0, 3, 0 }, .block_type = .dirt }) catch unreachable;
        chunk_surface_data.blocks_grouped_by_side[0].append(allocator, .{ .coords = .{ 1, 1, 1 }, .block_type = .dirt }) catch unreachable;
        chunk_surface_data.blocks_grouped_by_side[0].append(allocator, .{ .coords = .{ 0, 0, CHUNK_SIZE - 1 }, .block_type = .stone }) catch unreachable;

        return chunk_surface_data;
    }
};

pub const VoxelChunkUpload = struct {
    chunk_coords: ChunkCoords,
    chunk_surface_data: ChunkSurfaceData,
    layer: Layer = .terrain,
    geometry_stamp: GeometryStamp = .{},
};
