const std = @import("std");
const BlockType = @import("voxel/voxel_chunk.zig").BlockType;

pub const shader = @embedFile("shaders/voxel/food_container_geometry.wgsl");
/// The floor, four posts, eight rails and fill are cuboids.
pub const vertex_count = 14 * 36;

/// The container shaders read the material byte and the four-bit fill level.
pub fn materialWithFill(material: BlockType, fill_level: u4) u32 {
    std.debug.assert(material == .basket or material == .food_crate);
    std.debug.assert(fill_level <= 10);
    return @as(u32, @backingInt(material)) | (@as(u32, fill_level) << 8);
}
