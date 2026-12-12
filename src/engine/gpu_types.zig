const std = @import("std");
const zmath = @import("zmath");

/// Column-major WGSL mat4x4f storage, including its required alignment.
pub const GPU_Mat = extern struct {
    columns: [4][4]f32 align(16),

    pub fn init(matrix: zmath.Mat) GPU_Mat {
        return .{ .columns = @bitCast(matrix) };
    }

    pub fn toMath(self: GPU_Mat) zmath.Mat {
        return @bitCast(self.columns);
    }
};

comptime {
    std.debug.assert(@sizeOf(GPU_Mat) == 64);
    std.debug.assert(@alignOf(GPU_Mat) == 16);
    std.debug.assert(@offsetOf(GPU_Mat, "columns") == 0);
}
