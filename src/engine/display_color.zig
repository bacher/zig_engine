const ToneMapper = @import("bind_group_layouts/_types.zig").ToneMapper;

pub const shader = @embedFile("shaders/color_space.wgsl") ++ @embedFile("shaders/quad/pbr_neutral.wgsl") ++ @embedFile("shaders/quad/tone_mapping.wgsl");

// Matches DisplaySettings in shaders/quad/tone_mapping.wgsl.
pub const GPU_DisplaySettings = extern struct {
    exposure_ev: f32 = 0,
    tone_mapper: u32 = @backingInt(ToneMapper.pbr_neutral),
};
