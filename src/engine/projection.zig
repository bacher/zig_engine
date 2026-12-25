const std = @import("std");
const zmath = @import("zmath");

pub const near = 0.01;

/// Right-handed WebGPU projection, looking down -Z. Clip Z is constant,
/// so depth = near / distance and zero represents the sky at infinity.
pub fn perspective(fov_y: f32, aspect: f32, near_distance: f32) zmath.Mat {
    const y = 1 / @tan(fov_y * 0.5);
    return .{
        .{ y / aspect, 0, 0, 0 },
        .{ 0, y, 0, 0 },
        .{ 0, 0, 0, -1 },
        .{ 0, 0, near_distance, 0 },
    };
}

pub fn camera(aspect: f32) zmath.Mat {
    return perspective(std.math.pi / 4.0, aspect, near);
}
