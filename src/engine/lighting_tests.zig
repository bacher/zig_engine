const std = @import("std");
const Scene = @import("scene.zig").Scene;
const DirectionalLightParams = @import("light.zig").DirectionalLightParams;

test "scene owns one directional light and rejects a second without changing its cascades" {
    // Light setup needs no allocator or GPU state.
    var scene: Scene = undefined;
    scene.directional_light = null;
    const params: DirectionalLightParams = .{
        .direction = .{ 0.5, 0.5, -1, 0 },
        .color = .{ 1, 1, 1, 1 },
        .intensity = 1,
    };
    try scene.addDirectionalLight(params);
    try std.testing.expectEqualDeep(params, scene.directional_light.?.params);
    scene.directional_light.?.cascades[0].chunk = .{ 2, 3, 4 };

    try std.testing.expectError(error.DirectionalLightAlreadyExists, scene.addDirectionalLight(.{
        .direction = .{ -0.5, 0.5, -1, 0 },
        .color = .{ 1, 0, 0, 1 },
        .intensity = 2,
    }));
    try std.testing.expectEqualDeep(params, scene.directional_light.?.params);
    try std.testing.expectEqual(@as(@Vector(3, i32), .{ 2, 3, 4 }), scene.directional_light.?.cascades[0].chunk);
}

test "view-space sunlight and hemisphere weights follow world orientation after camera motion" {
    const zmath = @import("zmath");
    const utils = @import("utils.zig");
    const Camera = @import("camera.zig").Camera;
    const WorldLayout = @import("world_layout.zig").WorldLayout;
    const GPU_FinalPassUniform = @import("bind_group_layouts/final_pass.zig").GPU_FinalPassUniform;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    var camera = Camera.init(&layout, 1);
    const sun: DirectionalLightParams = .{
        .direction = .{ 0, 3, -4, 0 },
        .color = .{ 0.9, 0.8, 0.7, 1 },
        .intensity = 2.5,
    };
    var uniform: GPU_FinalPassUniform = .{
        .settings = .{ .ssao_enabled = true, .debug_ssao_enabled = false, .ssao_blur_enabled = true },
        .exposure_ev = -1,
    };
    const ambient: @import("light.zig").AmbientLight = .{};
    const world_normal: zmath.Vec = .{ 0, -0.8, 0.6, 0 };
    for (0..2) |i| {
        if (i == 1) {
            camera.updatePosition(.{ 17, -9, 11 });
            camera.updateView(utils.matMul(zmath.rotationX(0.56), zmath.rotationY(-1.24)));
        }
        uniform.setLighting(camera.view_from_world_chunked, sun, ambient);
        const normal = utils.matApply(camera.view_from_world_chunked, world_normal);
        const to_sun: zmath.Vec = .{ uniform.to_sun[0], uniform.to_sun[1], uniform.to_sun[2], 0 };
        const up: zmath.Vec = .{ uniform.world_up[0], uniform.world_up[1], uniform.world_up[2], 0 };
        try std.testing.expectApproxEqAbs(@as(f32, 0.96), zmath.dot3(normal, to_sun)[0], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 0.6), zmath.dot3(normal, up)[0], 1e-6);
        try std.testing.expectEqual(sun.color[0..3].*, uniform.sun_color);
        try std.testing.expectEqual(sun.intensity, uniform.sun_intensity);
        try std.testing.expectEqual(ambient.sky, uniform.ambient_sky);
        try std.testing.expectEqual(ambient.ground, uniform.ambient_ground);
        try std.testing.expectEqual(@as(f32, -1), uniform.exposure_ev);
    }
}
