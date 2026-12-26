//! WebGPU depth states for passes that use the camera projection.
const std = @import("std");
const wgpu = @import("zgpu").wgpu;
const convention = @import("projection.zig").camera_depth;

pub const format: wgpu.TextureFormat = .depth32_float;

pub const opaque_strict = wgpu.DepthStencilState{
    .format = format,
    .depth_write_enabled = true,
    .depth_compare = convention.strict,
};

pub const opaque_inclusive = wgpu.DepthStencilState{
    .format = format,
    .depth_write_enabled = true,
    .depth_compare = convention.inclusive,
};

pub const visible_overlay = wgpu.DepthStencilState{
    .format = format,
    .depth_write_enabled = false,
    .depth_compare = convention.inclusive,
};

pub const hidden_overlay = wgpu.DepthStencilState{
    .format = format,
    .depth_write_enabled = false,
    .depth_compare = convention.hidden,
};

test "camera depth states preserve comparison and write behavior" {
    const cases = [_]struct {
        state: wgpu.DepthStencilState,
        compare: wgpu.CompareFunction,
        writes: bool,
    }{
        .{ .state = opaque_strict, .compare = .greater, .writes = true },
        .{ .state = opaque_inclusive, .compare = .greater_equal, .writes = true },
        .{ .state = visible_overlay, .compare = .greater_equal, .writes = false },
        .{ .state = hidden_overlay, .compare = .less, .writes = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(wgpu.TextureFormat.depth32_float, case.state.format);
        try std.testing.expectEqual(case.compare, case.state.depth_compare);
        try std.testing.expectEqual(case.writes, case.state.depth_write_enabled);
    }
}
