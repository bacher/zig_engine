// re-export 3rd party libraries
pub const zgpu = @import("zgpu");
pub const zgui = @import("zgui");
pub const zglfw = @import("zglfw");

pub const TextureDescriptor = @import("types.zig").TextureDescriptor;
pub const GPU_Mat = @import("gpu_types.zig").GPU_Mat;

pub const Engine = @import("./engine.zig").Engine;
pub const KeyParams = @import("./input_controller.zig").KeyParams;
pub const MouseButtonParams = @import("./input_controller.zig").MouseButtonParams;
pub const WindowContext = @import("./glue.zig").WindowContext;
pub const GameObject = @import("./game_object.zig").GameObject;
pub const GameObjectGroup = @import("./game_object_group.zig").GameObjectGroup;
pub const Scene = @import("./scene.zig").Scene;
pub const default_directional_light = @import("light.zig").default_directional_light;
pub const DirectionalDiffuse = @import("light.zig").DirectionalDiffuse;
pub const ColorGrading = @import("color_grading.zig").ColorGrading;
pub const LightingPreset = @import("lighting_preset.zig").Preset;
pub const LightingBuiltin = @import("lighting_preset.zig").Builtin;
pub const VoxelGrid = @import("./voxel/voxel_grid.zig").VoxelGrid;
pub const voxel_chunk = @import("./voxel/voxel_chunk.zig");
pub const block_outline = @import("./block_outline.zig");
pub const held_block = @import("./held_block.zig");
pub const empty_hands = @import("./empty_hands.zig");
pub const held_item_motion = @import("./held_item_motion.zig");
pub const held_item_pose = @import("./held_item_pose.zig");
pub const tube = @import("./shape_generation/tube.zig");
pub const utils = @import("./utils.zig");
/// Compile-time options injected by the application build.
pub const config = @import("engine_config");
pub const WorldSettings = @import("world_layout.zig").WorldSettings;
pub const WorldLayout = @import("world_layout.zig").WorldLayout;
pub const chunk_utils = @import("./chunk_utils.zig");
pub const chunk_visibility = @import("./chunk_visibility.zig");
pub const world_math = @import("./world_math.zig");
pub const frustum = @import("./frustum.zig");
pub const ChunkCoords = world_math.ChunkCoords;
pub const zgui_utils = @import("./zgui_utils.zig");

test {
    _ = @import("camera_depth.zig");
    _ = @import("zgui_utils.zig");
    _ = @import("block_outline.zig");
    _ = @import("held_block.zig");
    _ = @import("cargo_renderer.zig");
    _ = @import("empty_hands.zig");
    _ = @import("held_item_motion_tests.zig");
    _ = @import("spectator_camera.zig");
    _ = @import("input_controller.zig");
    _ = @import("hierarchy_tests.zig");
    _ = @import("lighting_tests.zig");
    _ = @import("color_grading.zig");
    _ = @import("lighting_preset.zig");
    _ = @import("lighting_preset_ui.zig");
    _ = @import("preset_store.zig");
}

pub const blueprint_renderer = @import("blueprint_renderer.zig");
pub const cargo_renderer = @import("cargo_renderer.zig");
pub const packed_renderer = @import("packed_renderer.zig");
