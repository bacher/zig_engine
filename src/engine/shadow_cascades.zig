const std = @import("std");
const projection = @import("projection.zig");

const splits = [4]f32{ projection.near, 10.53, 50, 200 };
const blend_fraction = 0.1;
const fade_start = 180.0;

pub const Interval = struct {
    near: f32,
    far: f32,

    pub fn forLayer(layer: u8) Interval {
        const index = 2 - layer;
        return .{ .near = splits[index], .far = splits[index + 1] };
    }

    pub fn forReceivers(layer: u8) Interval {
        var interval = forLayer(layer);
        if (layer < 2) interval.near = transitionStart(layer + 1);
        return interval;
    }
};

pub fn transitionStart(layer: u8) f32 {
    if (layer == 0) return fade_start;
    const interval = Interval.forLayer(layer);
    return interval.far - (interval.far - interval.near) * blend_fraction;
}

// Layer 0 covers the far interval. The shader uses reciprocal thresholds for
// selection and converts to linear view depth only to evaluate a transition.
pub const sampling_shader = std.fmt.comptimePrint(
    \\const SHADOW_CASCADE_FAR = vec3f({d}, {d}, {d});
    \\const SHADOW_TRANSITION_START = vec3f({d}, {d}, {d});
    \\const SHADOW_CASCADE_FAR_RECIPROCAL = vec3f(1.0) / SHADOW_CASCADE_FAR;
    \\const SHADOW_TRANSITION_START_RECIPROCAL = vec3f(1.0) / SHADOW_TRANSITION_START;
    \\
,
    .{ Interval.forLayer(0).far, Interval.forLayer(1).far, Interval.forLayer(2).far, transitionStart(0), transitionStart(1), transitionStart(2) },
) ++ @embedFile("shaders/shadow_map/sampling.wgsl") ++ "\n";
