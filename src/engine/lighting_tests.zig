const std = @import("std");
const Scene = @import("scene.zig").Scene;
const light = @import("light.zig");
const DirectionalLightParams = light.DirectionalLightParams;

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
        .exposure_ev = -1,
    };
    const ambient: light.AmbientLight = .{ .sky_intensity = 0.5, .ground_intensity = 2 };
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
        try std.testing.expectEqual([3]f32{ 0.19, 0.23, 0.30 }, uniform.ambient_sky);
        try std.testing.expectEqual([3]f32{ 0.36, 0.30, 0.24 }, uniform.ambient_ground);
        try std.testing.expectEqual(@as(f32, -1), uniform.exposure_ev);
    }
}

test "sun angle edits preserve the shared cascade and lighting direction at both elevation limits" {
    const Camera = @import("camera.zig").Camera;
    const WorldLayout = @import("world_layout.zig").WorldLayout;
    const GPU_FinalPassUniform = @import("bind_group_layouts/final_pass.zig").GPU_FinalPassUniform;
    const layout = try WorldLayout.init(.{ .size_in_chunks = .{ 8, 8, 8 } });
    const camera = Camera.init(&layout, 1);
    var sun = light.DirectionalLight.init(light.default_directional_light);
    const angles = light.SunAngles.fromDirection(sun.params.direction);
    try std.testing.expectApproxEqAbs(@as(f32, 133), angles.azimuth, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 47), angles.elevation, 0.001);
    for ([_]f32{ -20, 110 }, [_]f32{ light.SunAngles.min_elevation, light.SunAngles.max_elevation }) |input, expected| {
        sun.params.direction = (light.SunAngles{ .azimuth = 57, .elevation = input }).direction();
        const edited = light.SunAngles.fromDirection(sun.params.direction);
        try std.testing.expectApproxEqAbs(@as(f32, 57), edited.azimuth, 0.001);
        try std.testing.expectApproxEqAbs(expected, edited.elevation, 0.001);

        var uniform: GPU_FinalPassUniform = .{};
        uniform.setLighting(camera.view_from_world_chunked, sun.params, .{});
        const to_sun: @Vector(4, f32) = .{ uniform.to_sun[0], uniform.to_sun[1], uniform.to_sun[2], 0 };
        const inverse_view = @import("zmath").inverse(camera.view_from_world_chunked);
        const incident_world = -@import("utils.zig").matApply(inverse_view, to_sun);
        for (&sun.cascades) |*cascade| {
            sun.applyCameraFrustum(cascade, &camera);
            // Along the incident direction only projected cascade depth changes.
            const shadow = @import("utils.zig").matApply(cascade.clip_from_chunk, incident_world);
            try std.testing.expectApproxEqAbs(@as(f32, 0), shadow[0], 1e-6);
            try std.testing.expectApproxEqAbs(@as(f32, 0), shadow[1], 1e-6);
            try std.testing.expect(shadow[2] > 0 and std.math.isFinite(shadow[2]));
        }
    }
}

test "sun azimuth round trips at both slider endpoints" {
    for ([_]f32{ light.SunAngles.min_azimuth, light.SunAngles.max_azimuth }) |endpoint| {
        const angles: light.SunAngles = .{ .azimuth = endpoint, .elevation = 47 };
        const readback = light.SunAngles.fromDirection(angles.direction());
        try std.testing.expectApproxEqAbs(endpoint, readback.azimuth, 0.001);
    }
}

test "directional diffuse upload clamps runtime settings and keeps toon transitions ordered" {
    const GPU_FinalPassUniform = @import("bind_group_layouts/final_pass.zig").GPU_FinalPassUniform;
    const view = @import("zmath").identity();
    var uniform: GPU_FinalPassUniform = .{};
    var sun = light.default_directional_light;
    uniform.setLighting(view, sun, .{});
    try std.testing.expectEqual(.lambert, uniform.diffuse.model);

    sun.diffuse = .{
        .model = .smooth_toon,
        .strength = -0.4,
        .wrap = 2,
        .lower_threshold = 0.7,
        .upper_threshold = 0.1,
        .softness = 1,
    };
    uniform.setLighting(view, sun, .{});
    try std.testing.expectEqual(.smooth_toon, uniform.diffuse.model);
    try std.testing.expectEqual(.three, uniform.diffuse.bands);
    try std.testing.expectEqual(@as(f32, 0), uniform.diffuse.strength);
    try std.testing.expectEqual(@as(f32, 1), uniform.diffuse.wrap);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), uniform.diffuse.lower_threshold, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.71), uniform.diffuse.upper_threshold, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.005), uniform.diffuse.softness, 1e-6);

    sun.diffuse.bands = .two;
    sun.diffuse.lower_threshold = 1.5;
    uniform.setLighting(view, sun, .{});
    try std.testing.expectEqual(.two, uniform.diffuse.bands);
    try std.testing.expectApproxEqAbs(@as(f32, 0.99), uniform.diffuse.lower_threshold, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.01), uniform.diffuse.softness, 1e-6);

    sun.diffuse = .{
        .model = .wrap,
        .strength = std.math.nan(f32),
        .wrap = std.math.inf(f32),
        .lower_threshold = -std.math.inf(f32),
        .upper_threshold = std.math.nan(f32),
        .softness = std.math.inf(f32),
    };
    uniform.setLighting(view, sun, .{});
    const defaults = light.DirectionalDiffuse.defaults;
    try std.testing.expectEqual(.wrap, uniform.diffuse.model);
    try std.testing.expectEqual(defaults.strength, uniform.diffuse.strength);
    try std.testing.expectEqual(defaults.wrap, uniform.diffuse.wrap);
    try std.testing.expectEqual(defaults.lower_threshold, uniform.diffuse.lower_threshold);
    try std.testing.expectEqual(defaults.upper_threshold, uniform.diffuse.upper_threshold);
    try std.testing.expectEqual(defaults.softness, uniform.diffuse.softness);
}

test "reset lighting restores defaults and keeps the configured cascade slots" {
    const Engine = @import("engine.zig").Engine;
    var scene: Scene = undefined;
    scene.directional_light = light.DirectionalLight.init(.{
        .direction = .{ 1, 0, -1, 0 },
        .color = .{ 0.4, 0.5, 0.6, 1 },
        .intensity = 4,
        .diffuse = .{ .model = .smooth_toon, .strength = 0.5, .bands = .two, .lower_threshold = 0.2, .softness = 0.1 },
    });
    scene.directional_light.?.cascades[1].chunk = .{ 2, 3, 4 };
    scene.ambient_light = .{ .sky = .{ 1, 0, 1 }, .sky_intensity = 3, .ground = .{ 1, 1, 0 }, .ground_intensity = 0 };
    var engine: Engine = undefined;
    engine.active_scene = &scene;
    engine.state = .{
        .ssao_enabled = false,
        .ssao_blur_enabled = false,
        .ssao_strength = 2,
        .lighting_view = .direct,
        .tone_mapper = .agx,
    };
    engine.exposure_ev = -3;
    engine.resetLighting();
    try std.testing.expectEqualDeep(@as(@TypeOf(engine.state), .{}), engine.state);
    try std.testing.expectEqual(@as(f32, 0), engine.exposure_ev);
    try std.testing.expectEqualDeep(light.default_directional_light, scene.directional_light.?.params);
    try std.testing.expectEqualDeep(light.AmbientLight{}, scene.ambient_light);
    try std.testing.expectEqual(@as(@Vector(3, i32), .{ 2, 3, 4 }), scene.directional_light.?.cascades[1].chunk);
}

test "only the Final lighting view supplies grading to scene overlays" {
    const Engine = @import("engine.zig").Engine;
    const LightingView = @import("bind_group_layouts/_types.zig").LightingView;
    var engine: Engine = undefined;
    engine.state = .{ .tone_mapper = .agx };
    engine.exposure_ev = 1;
    engine.color_grading = .{ .temperature = 0.8, .contrast = 1.6 };
    const baseline = engine.displaySettings();
    try std.testing.expect(baseline.grading.flags != 0);
    for (std.enums.values(LightingView)) |view| {
        engine.state.lighting_view = view;
        const settings = engine.displaySettings();
        try std.testing.expectEqual(baseline.exposure_ev, settings.exposure_ev);
        try std.testing.expectEqual(baseline.tone_mapper, settings.tone_mapper);
        try std.testing.expectEqual(if (view == .final) baseline.grading.flags else 0, settings.grading.flags);
    }
}

test "preset capture restores every appearance control without replacing the scene or cascades" {
    const Engine = @import("engine.zig").Engine;
    const Builtin = @import("lighting_preset.zig").Builtin;
    var camera: @import("camera.zig").Camera = undefined;
    camera.position = .{ 12, 34, 56 };
    var scene: Scene = undefined;
    scene.camera = &camera;
    scene.directional_light = .init(light.default_directional_light);
    scene.directional_light.?.cascades[1].chunk = .{ 2, 3, 4 };
    scene.ambient_light = .{};

    var engine: Engine = undefined;
    engine.active_scene = &scene;
    engine.state = .{};
    engine.exposure_ev = 0;
    engine.color_grading = .defaults;
    try std.testing.expectEqualDeep(Builtin.natural.preset(), try engine.captureLightingPreset());

    var preset = Builtin.stylized.preset();
    if (@import("builtin").mode != .debug) preset.tone_mapper = .pbr_neutral;
    preset.ssao_enabled = false;
    preset.ssao_blur_enabled = false;
    preset.ambient.sky_intensity = 2;
    preset.ambient.ground_intensity = 0.8;
    preset.diffuse.wrap = 0.39;
    preset.grading.enabled = false;
    preset.grading.split_toning.balance = -0.23;
    engine.state.lighting_view = .shadow_visibility;
    try engine.applyLightingPreset(preset);
    try std.testing.expectEqual(.final, engine.state.lighting_view);
    try std.testing.expectEqualDeep(preset, try engine.captureLightingPreset());
    try std.testing.expectEqual(&scene, engine.active_scene.?);
    try std.testing.expectEqual(@as(@TypeOf(scene.camera.position), .{ 12, 34, 56 }), scene.camera.position);
    try std.testing.expectEqual(@as(@Vector(3, i32), .{ 2, 3, 4 }), scene.directional_light.?.cascades[1].chunk);

    engine.state.lighting_view = .ambient;
    var malformed = Builtin.cozy.preset();
    malformed.grading.contrast = -1;
    try std.testing.expectError(error.InvalidPreset, engine.applyLightingPreset(malformed));
    try std.testing.expectEqual(.ambient, engine.state.lighting_view);
    try std.testing.expectEqualDeep(preset, try engine.captureLightingPreset());

    if (@import("builtin").mode != .debug) {
        engine.state.tone_mapper = .agx;
        try std.testing.expectEqualDeep(preset, try engine.captureLightingPreset());
        try std.testing.expectError(error.UnsupportedToneMapper, engine.applyLightingPreset(Builtin.stylized.preset()));
        try std.testing.expectError(error.UnsupportedToneMapper, engine.applyLightingPreset(Builtin.graphic.preset()));
        try std.testing.expectEqual(.ambient, engine.state.lighting_view);
        try std.testing.expectEqualDeep(preset, try engine.captureLightingPreset());
    }

    scene.directional_light = null;
    try std.testing.expectError(error.NoSun, engine.applyLightingPreset(Builtin.natural.preset()));
    try std.testing.expectError(error.NoSun, engine.captureLightingPreset());
    engine.active_scene = null;
    try std.testing.expectError(error.NoScene, engine.applyLightingPreset(Builtin.natural.preset()));
    try std.testing.expectEqualDeep(preset.grading, engine.color_grading);
}
