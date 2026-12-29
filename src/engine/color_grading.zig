const std = @import("std");

pub const ColorGrading = struct {
    enabled: bool = true,
    temperature: f32 = 0,
    tint: f32 = 0,
    contrast: f32 = 1,
    saturation: f32 = 1,
    vibrance: f32 = 0,
    split_toning: SplitToning = .{},

    pub const SplitToning = struct {
        // Linear RGB. Any gray tint is neutral.
        shadows: [3]f32 = .{ 0.25, 0.4, 0.6 },
        highlights: [3]f32 = .{ 0.75, 0.55, 0.35 },
        strength: f32 = 0,
        balance: f32 = 0,
    };

    pub const defaults: ColorGrading = .{};

    pub fn clamped(input: ColorGrading) ColorGrading {
        var result = input;
        result.temperature = clampFinite(input.temperature, defaults.temperature, -1, 1);
        result.tint = clampFinite(input.tint, defaults.tint, -1, 1);
        result.contrast = clampFinite(input.contrast, defaults.contrast, 0, 2);
        result.saturation = clampFinite(input.saturation, defaults.saturation, 0, 2);
        result.vibrance = clampFinite(input.vibrance, defaults.vibrance, -1, 1);
        result.split_toning.strength = clampFinite(input.split_toning.strength, 0, 0, 1);
        result.split_toning.balance = clampFinite(input.split_toning.balance, 0, -1, 1);
        for (
            &result.split_toning.shadows,
            &result.split_toning.highlights,
            defaults.split_toning.shadows,
            defaults.split_toning.highlights,
        ) |*shadow, *highlight, default_shadow, default_highlight| {
            shadow.* = clampFinite(shadow.*, default_shadow, 0, 1);
            highlight.* = clampFinite(highlight.*, default_highlight, 0, 1);
        }
        return result;
    }
};

const Rgb = @Vector(3, f32);
const luminance_weights: Rgb = .{ 0.2126, 0.7152, 0.0722 };

fn clampFinite(value: f32, default: f32, min: f32, max: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, min, max) else default;
}

fn splitOffset(color: Rgb, strength: f32) [3]f32 {
    if (color[0] == color[1] and color[1] == color[2]) return @splat(0);
    const luminance: Rgb = @splat(@reduce(.Add, color * luminance_weights));
    return (color - luminance) * @as(Rgb, @splat(strength));
}

// Matches ColorGradingUniform in shaders/quad/color_grading.wgsl.
pub const GPU_ColorGrading = extern struct {
    white_balance: [3]f32 align(16) = @splat(1),
    flags: u32 = 0,
    shadow_offset: [3]f32 align(16) = @splat(0),
    contrast: f32 = 1,
    highlight_offset: [3]f32 align(16) = @splat(0),
    saturation: f32 = 1,
    vibrance: f32 = 0,
    balance: f32 = 0,
    _padding: [2]u32 = @splat(0),

    const white_balance_enabled = 1;
    const color_controls_enabled = 2;
    const split_toning_enabled = 4;

    pub fn init(input: ColorGrading) GPU_ColorGrading {
        if (!input.enabled) return .{};
        const grading = input.clamped();
        var result: GPU_ColorGrading = .{};
        if (grading.temperature != 0 or grading.tint != 0) {
            // Warm/cool scales red against blue. Magenta/green scales both
            // against green. Normalize the gains to keep neutral gray's luma.
            const warmth = 0.5 * grading.temperature;
            const magenta = 0.125 * grading.tint;
            const gain: Rgb = .{ @exp2(warmth + magenta), @exp2(-2 * magenta), @exp2(-warmth + magenta) };
            result.white_balance = gain / @as(Rgb, @splat(@reduce(.Add, gain * luminance_weights)));
            result.flags |= white_balance_enabled;
        }
        if (grading.contrast != 1 or grading.saturation != 1 or grading.vibrance != 0) {
            result.contrast = grading.contrast;
            result.saturation = grading.saturation;
            result.vibrance = grading.vibrance;
            result.flags |= color_controls_enabled;
        }
        const split = grading.split_toning;
        if (split.strength > 0) {
            result.shadow_offset = splitOffset(split.shadows, split.strength);
            result.highlight_offset = splitOffset(split.highlights, split.strength);
            if (@reduce(.Or, @as(Rgb, result.shadow_offset) != @as(Rgb, @splat(0))) or
                @reduce(.Or, @as(Rgb, result.highlight_offset) != @as(Rgb, @splat(0))))
            {
                result.balance = split.balance;
                result.flags |= split_toning_enabled;
            }
        }
        return result;
    }
};

comptime {
    std.debug.assert(@sizeOf(GPU_ColorGrading) == 64 and @alignOf(GPU_ColorGrading) == 16);
    std.debug.assert(@offsetOf(GPU_ColorGrading, "flags") == 12);
    std.debug.assert(@offsetOf(GPU_ColorGrading, "shadow_offset") == 16);
    std.debug.assert(@offsetOf(GPU_ColorGrading, "contrast") == 28);
    std.debug.assert(@offsetOf(GPU_ColorGrading, "highlight_offset") == 32);
    std.debug.assert(@offsetOf(GPU_ColorGrading, "saturation") == 44);
    std.debug.assert(@offsetOf(GPU_ColorGrading, "vibrance") == 48);
    std.debug.assert(@offsetOf(GPU_ColorGrading, "balance") == 52);
}

test "color grading upload skips default, disabled and inactive split toning" {
    const neutral: GPU_ColorGrading = .{};
    try std.testing.expectEqualDeep(neutral, GPU_ColorGrading.init(.{}));
    try std.testing.expectEqualDeep(neutral, GPU_ColorGrading.init(.{
        .enabled = false,
        .temperature = 0.7,
        .contrast = 1.5,
        .split_toning = .{ .shadows = .{ 0, 0, 1 }, .strength = 1 },
    }));
    try std.testing.expectEqualDeep(neutral, GPU_ColorGrading.init(.{ .split_toning = .{ .shadows = .{ 0, 0, 1 }, .balance = 1 } }));
    try std.testing.expectEqualDeep(neutral, GPU_ColorGrading.init(.{ .split_toning = .{ .shadows = @splat(1), .highlights = @splat(0), .strength = 1 } }));
}

test "color grading clamps invalid inputs and packs independent working controls" {
    const input: ColorGrading = .{
        .temperature = 3,
        .tint = std.math.inf(f32),
        .contrast = std.math.nan(f32),
        .saturation = -1,
        .vibrance = -2,
        .split_toning = .{ .shadows = .{ -1, std.math.nan(f32), 2 }, .strength = 2, .balance = 3 },
    };
    try std.testing.expectEqualDeep(ColorGrading{
        .temperature = 1,
        .saturation = 0,
        .vibrance = -1,
        .split_toning = .{ .shadows = .{ 0, 0.4, 1 }, .strength = 1, .balance = 1 },
    }, input.clamped());

    const gpu = GPU_ColorGrading.init(input);
    try std.testing.expectEqual(@as(u32, 7), gpu.flags);
    try std.testing.expectEqual(@as(f32, 0), gpu.saturation);
    try std.testing.expectEqual(@as(f32, -1), gpu.vibrance);
    try std.testing.expectEqual(@as(f32, 1), gpu.balance);
    try std.testing.expect(gpu.white_balance[0] > gpu.white_balance[1] and gpu.white_balance[1] > gpu.white_balance[2]);
    try std.testing.expect(gpu.shadow_offset[0] < 0 and gpu.shadow_offset[2] > 0);
    try std.testing.expectApproxEqAbs(@as(f32, 1), @reduce(.Add, @as(Rgb, gpu.white_balance) * luminance_weights), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), @reduce(.Add, @as(Rgb, gpu.shadow_offset) * luminance_weights), 1e-6);
    const tinted = GPU_ColorGrading.init(.{ .tint = 1 });
    try std.testing.expectEqual(tinted.white_balance[0], tinted.white_balance[2]);
    try std.testing.expect(tinted.white_balance[0] > tinted.white_balance[1]);
}
