pub const shader = @embedFile("shaders/voxel/food_container_geometry.wgsl");
/// The floor, four posts, eight rails and fill are cuboids.
pub const vertex_count = 14 * 36;
