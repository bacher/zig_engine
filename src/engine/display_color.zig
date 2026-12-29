const std = @import("std");
const ToneMapper = @import("bind_group_layouts/_types.zig").ToneMapper;
const GPU_ColorGrading = @import("color_grading.zig").GPU_ColorGrading;

pub const shader = @embedFile("shaders/color_space.wgsl") ++
    @embedFile("shaders/quad/pbr_neutral.wgsl") ++
    @embedFile("shaders/quad/color_grading.wgsl") ++
    @embedFile("shaders/quad/tone_mapping.wgsl");

// Matches DisplaySettings in shaders/quad/tone_mapping.wgsl.
pub const GPU_DisplaySettings = extern struct {
    exposure_ev: f32 = 0,
    tone_mapper: u32 = @backingInt(ToneMapper.pbr_neutral),
    _padding: [2]u32 = @splat(0),
    grading: GPU_ColorGrading = .{},
};

comptime {
    std.debug.assert(@sizeOf(GPU_DisplaySettings) == 80 and @alignOf(GPU_DisplaySettings) == 16);
    std.debug.assert(@offsetOf(GPU_DisplaySettings, "grading") == 16);
}
