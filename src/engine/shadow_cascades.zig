const std = @import("std");
const projection = @import("projection.zig");

const splits = [4]f32{ projection.near, 10.53, 50, 200 };

pub const Interval = struct {
    near: f32,
    far: f32,

    pub fn forLayer(layer: u8) Interval {
        const index = 2 - layer;
        return .{ .near = splits[index], .far = splits[index + 1] };
    }
};

// Layer 0 covers the far interval. A perspective fragment's position.w is
// reciprocal camera depth, so precompute the three thresholds in that space.
pub const sampling_shader = std.fmt.comptimePrint(
    "const SHADOW_CASCADE_FAR_RECIPROCAL: vec3f = vec3f({d}, {d}, {d});\n",
    .{ 1 / Interval.forLayer(0).far, 1 / Interval.forLayer(1).far, 1 / Interval.forLayer(2).far },
) ++ @embedFile("shaders/shadow_map/sampling.wgsl") ++ "\n";
