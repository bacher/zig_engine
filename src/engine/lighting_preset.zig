const std = @import("std");
const light = @import("light.zig");
const ColorGrading = @import("color_grading.zig").ColorGrading;
const ToneMapper = @import("bind_group_layouts/_types.zig").ToneMapper;

pub const default_ssao_enabled = true;
pub const default_ssao_blur_enabled = true;
pub const default_ssao_strength: f32 = 1;
pub const default_exposure_ev: f32 = 0;
pub const default_tone_mapper: ToneMapper = .pbr_neutral;

pub const max_sun_intensity: f32 = 8;
pub const max_ambient_intensity: f32 = 4;
pub const max_ssao_strength: f32 = 3;
pub const max_exposure_ev: f32 = 6;

/// Appearance settings for a scene with a directional light.
pub const Preset = struct {
    sun_direction: [3]f32,
    sun_color: [3]f32,
    sun_intensity: f32,
    ambient: light.AmbientLight,
    diffuse: light.DirectionalDiffuse,
    ssao_enabled: bool,
    ssao_blur_enabled: bool,
    ssao_strength: f32,
    exposure_ev: f32,
    tone_mapper: ToneMapper,
    grading: ColorGrading,

    pub fn validate(preset: Preset) error{InvalidPreset}!void {
        for (preset.sun_direction) |component| {
            if (!inRange(component, -1, 1)) return error.InvalidPreset;
        }
        const direction: @Vector(3, f32) = preset.sun_direction;
        if (@abs(@reduce(.Add, direction * direction) - 1) > 0.0001) return error.InvalidPreset;
        const elevation = light.SunAngles.fromDirection(.{ direction[0], direction[1], direction[2], 0 }).elevation;
        // Allow roundoff at the endpoints of the azimuth/elevation controls.
        if (!inRange(elevation, light.SunAngles.min_elevation - 0.001, light.SunAngles.max_elevation + 0.001))
            return error.InvalidPreset;

        for ([_][3]f32{ preset.sun_color, preset.ambient.sky, preset.ambient.ground }) |color| {
            for (color) |channel| {
                if (!inRange(channel, 0, 1)) return error.InvalidPreset;
            }
        }
        if (!inRange(preset.sun_intensity, 0, max_sun_intensity) or
            !inRange(preset.ambient.sky_intensity, 0, max_ambient_intensity) or
            !inRange(preset.ambient.ground_intensity, 0, max_ambient_intensity) or
            !inRange(preset.ssao_strength, 0, max_ssao_strength) or
            !inRange(preset.exposure_ev, -max_exposure_ev, max_exposure_ev) or
            !std.meta.eql(preset.diffuse, preset.diffuse.clamped()) or
            !std.meta.eql(preset.grading, preset.grading.clamped()))
            return error.InvalidPreset;
    }
};

fn inRange(value: f32, min: f32, max: f32) bool {
    return value >= min and value <= max;
}

const natural: Preset = .{
    .sun_direction = .{
        light.default_directional_light.direction[0],
        light.default_directional_light.direction[1],
        light.default_directional_light.direction[2],
    },
    .sun_color = light.default_directional_light.color[0..3].*,
    .sun_intensity = light.default_directional_light.intensity,
    .ambient = .{},
    .diffuse = light.default_directional_light.diffuse,
    .ssao_enabled = default_ssao_enabled,
    .ssao_blur_enabled = default_ssao_blur_enabled,
    .ssao_strength = default_ssao_strength,
    .exposure_ev = default_exposure_ev,
    .tone_mapper = default_tone_mapper,
    .grading = .defaults,
};

pub const Builtin = enum {
    natural,
    cozy,
    stylized,
    graphic,

    pub fn label(builtin: Builtin) [:0]const u8 {
        return switch (builtin) {
            .natural => "Natural",
            .cozy => "Cozy",
            .stylized => "Stylized",
            .graphic => "Graphic",
        };
    }

    pub fn preset(builtin: Builtin) Preset {
        var look = natural;
        switch (builtin) {
            .natural => {},
            .cozy => {
                look.sun_direction = sunDirection(108, 34);
                look.sun_color = .{ 1, 0.74, 0.46 };
                look.sun_intensity = 1.05;
                look.ambient = .{
                    .sky = .{ 0.51, 0.48, 0.45 },
                    .ground = .{ 0.30, 0.20, 0.14 },
                };
                look.diffuse = .{ .model = .wrap, .strength = 0.85, .wrap = 0.5 };
                look.ssao_strength = 0.72;
                look.exposure_ev = -0.14;
                look.grading = .{
                    .temperature = 0.29,
                    .contrast = 0.91,
                    .saturation = 0.96,
                    .vibrance = 0.15,
                    .split_toning = .{
                        .shadows = .{ 0.39, 0.40, 0.50 },
                        .highlights = .{ 0.78, 0.57, 0.35 },
                        .strength = 0.20,
                    },
                };
            },
            .stylized => {
                look.sun_direction = sunDirection(157, 49);
                look.sun_color = .{ 0.88, 0.92, 1.0 };
                look.sun_intensity = 1.25;
                look.ambient = .{
                    .sky = .{ 0.38, 0.44, 0.68 },
                    .ground = .{ 0.25, 0.17, 0.37 },
                };
                look.diffuse = .{
                    .model = .smooth_toon,
                    .strength = 0.87,
                    .lower_threshold = 0.25,
                    .upper_threshold = 0.64,
                    .softness = 0.12,
                };
                look.ssao_strength = 0.86;
                look.exposure_ev = 0.15;
                look.tone_mapper = .agx;
                look.grading = .{
                    .temperature = -0.24,
                    .tint = 0.32,
                    .contrast = 1.03,
                    .saturation = 1.14,
                    .vibrance = 0.19,
                    .split_toning = .{
                        .shadows = .{ 0.46, 0.25, 0.71 },
                        .highlights = .{ 0.60, 0.66, 0.77 },
                        .strength = 0.29,
                    },
                };
            },
            .graphic => {
                look.sun_direction = sunDirection(119, 37);
                look.sun_color = .{ 1, 0.88, 0.67 };
                look.sun_intensity = 1.35;
                look.ambient = .{
                    .sky = .{ 0.36, 0.45, 0.60 },
                    .ground = .{ 0.25, 0.20, 0.19 },
                };
                look.diffuse = .{ .model = .toon, .bands = .two, .lower_threshold = 0.48 };
                look.ssao_strength = 0.82;
                look.exposure_ev = -0.32;
                look.tone_mapper = .aces;
                look.grading = .{
                    .contrast = 1.12,
                    .saturation = 1.06,
                    .vibrance = 0.22,
                };
            },
        }
        return look;
    }
};

fn sunDirection(azimuth: f32, elevation: f32) [3]f32 {
    const direction = light.SunAngles.direction(.{ .azimuth = azimuth, .elevation = elevation });
    return .{ direction[0], direction[1], direction[2] };
}

test "built-in appearance presets are valid and select distinct diffuse models" {
    for (std.enums.values(Builtin)) |builtin| try builtin.preset().validate();
    try std.testing.expectEqual(.lambert, Builtin.natural.preset().diffuse.model);
    try std.testing.expectEqual(.wrap, Builtin.cozy.preset().diffuse.model);
    try std.testing.expectEqual(.smooth_toon, Builtin.stylized.preset().diffuse.model);
    try std.testing.expectEqual(.toon, Builtin.graphic.preset().diffuse.model);
}

test "appearance validation rejects unsafe directions and out-of-range controls" {
    var preset = natural;
    for ([_][3]f32{
        .{ 0, 0, 0 },
        .{ 0, 0, -1 },
        .{ 0, 0.8, 0.6 },
        .{ 0.5, 0, -0.5 },
        .{ 0.5, 0, std.math.nan(f32) },
    }) |direction| {
        preset.sun_direction = direction;
        try std.testing.expectError(error.InvalidPreset, preset.validate());
    }
    preset.sun_direction = sunDirection(-180, light.SunAngles.min_elevation);
    try preset.validate();
    preset.sun_direction = sunDirection(180, light.SunAngles.max_elevation);
    try preset.validate();

    const invalid_controls = .{
        .{ "sun_color", [3]f32{ 1, -0.1, 0 } },
        .{ "sun_intensity", max_sun_intensity + 1 },
        .{ "ambient", light.AmbientLight{ .ground_intensity = -1 } },
        .{ "diffuse", light.DirectionalDiffuse{ .lower_threshold = 0.8, .upper_threshold = 0.2 } },
        .{ "ssao_strength", std.math.nan(f32) },
        .{ "exposure_ev", std.math.inf(f32) },
        .{ "grading", ColorGrading{ .enabled = false, .split_toning = .{ .highlights = .{ 0, 0, std.math.nan(f32) } } } },
    };
    inline for (invalid_controls) |control| {
        preset = natural;
        @field(preset, control[0]) = control[1];
        try std.testing.expectError(error.InvalidPreset, preset.validate());
    }
}
