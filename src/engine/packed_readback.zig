//! Production packed pipelines: opaque coverage, real holes, interior straps,
//! scene occlusion, directional shadow sampling/casting and global batch churn.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zmath = @import("zmath");
const cargo = @import("packed_renderer.zig");
const callbacks = @import("world_coordinate_readback.zig");
const Layouts = @import("bind_group_layouts.zig").BindGroupLayouts;
const WorldLayout = @import("world_layout.zig").WorldLayout;
const shadow_cascades = @import("shadow_cascades.zig");
const shadow_debug = @import("shadow_debug.zig");
const ShadowInterval = shadow_cascades.Interval;
const Camera = @import("camera.zig").Camera;
const light_module = @import("light.zig");
const DirectionalLight = light_module.DirectionalLight;
const side = 128;
const pixels = side * side;
const bytes = pixels * 4;
const background = [4]u8{ 32, 64, 96, 255 };
const Case = enum {
    cube_front,
    cube_top,
    cube_hidden,
    cube_near_start,
    cube_near_end,
    cube_middle_start,
    cube_middle_end,
    cube_far_start,
    cube_far_end,
    cube_far_yawed,
    cube_outside_cascades,
    cube_seam,
    packaging_front,
    packaging_inside,
    packaging_top,
    pallet_top,
    road_top,
    cargo_pallet_top,
    marker,
    stopped_marker,
    cube_oblique,
    road_oblique,
    cargo_pallet_oblique,
    marker_oblique,
    stopped_oblique,
    mixed_batch,
    crate_full_side,
    crate_low_side,
    crate_low_top,
    shadow_pallet,
    shadow_front,
    shadow_inside,
    shadow_top,
    shadow_crate_top,
    shadow_cube,
};
const cases = std.enums.values(Case);

const ShadowProbe = struct { view_depth: f32, layer: ?usize, yawed: bool = false };

fn shadowProbe(case: Case) ?ShadowProbe {
    const near = ShadowInterval.forLayer(2);
    const middle = ShadowInterval.forLayer(1);
    const far = ShadowInterval.forLayer(0);
    return switch (case) {
        .cube_near_start => .{ .view_depth = near.near, .layer = 2 },
        .cube_near_end => .{ .view_depth = shadow_cascades.transitionStart(2) - 0.01, .layer = 2 },
        .cube_middle_start => .{ .view_depth = middle.near + 0.01, .layer = 1 },
        .cube_middle_end => .{ .view_depth = shadow_cascades.transitionStart(1) - 0.01, .layer = 1 },
        .cube_far_start => .{ .view_depth = far.near + 0.01, .layer = 0 },
        .cube_far_end => .{ .view_depth = shadow_cascades.transitionStart(0) - 0.01, .layer = 0 },
        .cube_far_yawed => .{ .view_depth = shadow_cascades.transitionStart(0) - 0.01, .layer = 0, .yawed = true },
        .cube_outside_cascades => .{ .view_depth = far.far + 0.01, .layer = null },
        else => null,
    };
}

fn probeMatrix(fit: light_module.DirectionalLightCascade, projection: zmath.Mat) zmath.Mat {
    var cascade = fit;
    cascade.clip_from_chunk = projection;
    return cascade.receiverClipFromChunk();
}

const TransitionProbe = struct { view_depth: f32, layer: u8, expected_weight: f32 };
const transition_probes = probes: {
    // Assert the cubic weights at quarter points as well as both endpoints
    // and their neighbors, so a linear blend or a discontinuity both fail.
    const points = [7][2]f32{
        .{ -0.01, 0 },      .{ 0, 0 }, .{ 0.25, 0.15625 }, .{ 0.5, 0.5 },
        .{ 0.75, 0.84375 }, .{ 1, 1 }, .{ 1.01, 1 },
    };
    var probes: [3 * points.len]TransitionProbe = undefined;
    for (0..3) |i| {
        const layer: u8 = @intCast(i);
        // Pin the documented final fade independently of the shader constants.
        const start = if (layer == 0) 180 else shadow_cascades.transitionStart(layer);
        const end = if (layer == 0) 200 else ShadowInterval.forLayer(layer).far;
        const span = end - start;
        for (points, probes[i * points.len ..][0..points.len]) |point, *probe| {
            probe.* = .{ .view_depth = start + span * point[0], .layer = layer, .expected_weight = point[1] };
        }
    }
    break :probes probes;
};

const VisualizationProbe = struct {
    depth: f32,
    mode: shadow_debug.Visualization,
    layer: usize,
    rgb: [2][3]f32,
};
const visualization_probes = [_]VisualizationProbe{
    .{ .depth = 28, .mode = .shadow_factor, .layer = 1, .rgb = .{ @splat(0.5), @splat(1) } },
    .{ .depth = 190, .mode = .shadow_factor, .layer = 0, .rgb = .{ @splat(0.75), @splat(1) } },
    .{ .depth = 28, .mode = .cascades, .layer = 1, .rgb = @splat(.{ 0.95, 0.55, 0.15 }) },
    .{ .depth = 48.0265, .mode = .cascades, .layer = 1, .rgb = @splat(.{ 0.55, 0.50, 0.55 }) },
};

const CullingProbe = struct { mode: shadow_debug.Culling, view: Case, clip_depth: ?f32 };
const culling_probes = [_]CullingProbe{
    .{ .mode = .back, .view = .shadow_front, .clip_depth = 0.25 },
    .{ .mode = .back, .view = .shadow_inside, .clip_depth = null },
    .{ .mode = .front, .view = .shadow_front, .clip_depth = 0.75 },
    .{ .mode = .front, .view = .shadow_inside, .clip_depth = 0.4 },
    .{ .mode = .none, .view = .shadow_front, .clip_depth = 0.25 },
    .{ .mode = .none, .view = .shadow_inside, .clip_depth = 0.4 },
    .{ .mode = .default, .view = .shadow_inside, .clip_depth = 0.4 },
};

pub fn check(device: wgpu.Device, mapping: *callbacks.MapResponse) !void {
    const allocator = std.testing.allocator;
    var gctx: zgpu.GraphicsContext = undefined;
    gctx.device = device;
    gctx.queue = device.getQueue();
    defer gctx.queue.release();
    const pools = .{ "buffer_pool", "bind_group_pool", "bind_group_layout_pool", "pipeline_layout_pool", "render_pipeline_pool" };
    inline for (pools) |name| @field(gctx, name) = .{ .pool = try @TypeOf(@field(gctx, name).pool).initCapacity(allocator, 32) };
    defer inline for (pools) |name| @field(gctx, name).pool.deinit();
    try checkOwned(&gctx, mapping, false);
    if (std.c.getenv("PACKED_RENDER_REAL_ATLAS") != null) try checkOwned(&gctx, mapping, true);
    inline for (pools) |name| try std.testing.expectEqual(@as(usize, 0), @field(gctx, name).pool.liveHandleCount());
}

fn checkOwned(gctx: *zgpu.GraphicsContext, mapping: *callbacks.MapResponse, real_atlas: bool) !void {
    const allocator = std.testing.allocator;
    const device = gctx.device;
    var layouts: Layouts = undefined;
    layouts.scene = .init(gctx);
    defer layouts.scene.deinit(gctx);
    layouts.regular = .init(gctx, .tvdim_2d);
    defer layouts.regular.deinit(gctx);
    layouts.shadow_map = .init(gctx);
    defer layouts.shadow_map.deinit(gctx);
    const world = try WorldLayout.init(.{ .size_in_chunks = .{ 131072, 2, 2 } });
    var renderer = try cargo.Renderer.init(allocator, gctx, &world, &layouts);
    defer renderer.deinit(gctx);
    if (!real_atlas) {
        try checkDenseChanges(&renderer, gctx);
        try measureUpdates(&renderer, gctx);
        try std.testing.checkAllAllocationFailures(allocator, checkAllocationFailures, .{ gctx, &world, &layouts });
    }

    const clip_buffer = buffer(device, 64, .{ .uniform = true, .copy_dst = true });
    defer clip_buffer.release();
    const view_buffer = buffer(device, 64, .{ .uniform = true, .copy_dst = true });
    defer view_buffer.release();
    const origin_buffer = buffer(device, 16, .{ .uniform = true, .copy_dst = true });
    defer origin_buffer.release();
    const settings_buffer = buffer(device, 16, .{ .uniform = true, .copy_dst = true });
    defer settings_buffer.release();
    const dummy_instances = buffer(device, 80, .{ .storage = true });
    defer dummy_instances.release();
    const origin = [4]i32{ world.size_in_chunks[0] - 1, 1, 1, 0 };
    gctx.queue.writeBuffer(origin_buffer, 0, [4]i32, &.{origin});
    gctx.queue.writeBuffer(view_buffer, 0, zmath.Mat, &.{zmath.identity()});
    const scene_entries = [_]wgpu.BindGroupEntry{
        .{ .binding = 0, .buffer = clip_buffer, .size = 64 },
        .{ .binding = 1, .buffer = view_buffer, .size = 64 },
        .{ .binding = 2, .buffer = dummy_instances, .size = 80 },
        .{ .binding = 3, .buffer = settings_buffer, .size = 4 },
        .{ .binding = 4, .buffer = clip_buffer, .size = 64 },
        .{ .binding = 5, .buffer = origin_buffer, .size = 12 },
    };
    const scene_binding = device.createBindGroup(.{ .layout = gctx.lookupResource(layouts.scene.bind_group_layout_handle).?, .entries = &scene_entries, .entry_count = scene_entries.len });
    defer scene_binding.release();
    const extent = wgpu.Extent3D{ .width = side, .height = side, .depth_or_array_layers = 1 };
    const atlas_extent = if (real_atlas) wgpu.Extent3D{ .width = 1024, .height = 1024, .depth_or_array_layers = 1 } else extent;
    const atlas = device.createTexture(.{ .size = atlas_extent, .format = .rgba8_unorm, .usage = .{ .texture_binding = true, .copy_dst = true } });
    defer atlas.release();
    const atlas_view = atlas.createView(.{});
    defer atlas_view.release();
    const sampler = device.createSampler(.{});
    defer sampler.release();
    var atlas_pixels: [pixels][4]u8 = @splat(.{ 40, 120, 210, 255 });
    for (0..side) |y| for (24..31) |x| {
        atlas_pixels[y * side + x] = .{ 180, 100, 40, 255 };
    };
    if (real_atlas) {
        const zstbi = @import("zstbi");
        try zstbi.init(allocator);
        defer zstbi.deinit();
        var image = try @import("gltf_loader").StbiWrapper.loadTextureData(allocator, "content/minecraft.png", .{});
        defer image.deinit();
        try std.testing.expectEqual(@as(u32, 1024), image.width);
        try std.testing.expectEqual(@as(u32, 1024), image.height);
        gctx.queue.writeTexture(.{ .texture = atlas }, .{ .bytes_per_row = 1024 * 4, .rows_per_image = 1024 }, atlas_extent, u8, image.data);
    } else gctx.queue.writeTexture(.{ .texture = atlas }, .{ .bytes_per_row = side * 4, .rows_per_image = side }, extent, [4]u8, &atlas_pixels);
    const atlas_entries = [_]wgpu.BindGroupEntry{ .{ .binding = 0, .texture_view = atlas_view, .size = 0 }, .{ .binding = 1, .sampler = sampler, .size = 0 } };
    const atlas_binding = device.createBindGroup(.{ .layout = gctx.lookupResource(layouts.regular.bind_group_layout_handle).?, .entries = &atlas_entries, .entry_count = atlas_entries.len });
    defer atlas_binding.release();
    const light_buffer = buffer(device, 192, .{ .uniform = true, .copy_dst = true });
    defer light_buffer.release();
    var light_matrix = zmath.identity();
    light_matrix[0][0] = 0;
    light_matrix[1][1] = 0;
    light_matrix[2][2] = 0;
    light_matrix[3][2] = 0.75;
    var across = light_matrix;
    across[0][0] = 1;
    across[3] = .{ -0.5, 0, 0.5, 1 };
    var reversed_across = across;
    reversed_across[0][0] = -1;
    reversed_across[3][0] = 0.5;
    reversed_across[3][2] = 0.8;
    var probe_camera = Camera.init(&world, 16.0 / 9.0);
    var probe_lights: [2]DirectionalLight = @splat(.init(.{ .direction = .{ 1, 0, 0, 0 }, .color = @splat(1), .intensity = 1 }));
    for (&probe_lights, [_]f32{ 0, std.math.pi / 6.0 }) |*light, yaw| {
        probe_camera.updateView(zmath.rotationY(yaw));
        for (&light.cascades) |*cascade| light.applyCameraFrustum(cascade, &probe_camera);
    }
    const caster_depth_scale = probe_lights[0].cascades[0].depth_scale;
    const light_extent = wgpu.Extent3D{ .width = 2, .height = 1, .depth_or_array_layers = 3 };
    const light_texture = device.createTexture(.{ .size = light_extent, .format = .depth32_float, .usage = .{ .texture_binding = true, .render_attachment = true } });
    defer light_texture.release();
    const light_view = light_texture.createView(.{ .dimension = .tvdim_2d_array, .aspect = .depth_only });
    defer light_view.release();
    var light_layer_views: [3]wgpu.TextureView = undefined;
    for (&light_layer_views, 0..) |*view, i| {
        view.* = light_texture.createView(.{ .dimension = .tvdim_2d, .base_array_layer = @intCast(i), .array_layer_count = 1, .aspect = .depth_only });
    }
    defer for (light_layer_views) |view| view.release();
    // Render test depths because WebGPU depth attachments cannot be populated
    // with queue.writeTexture. The viewport maps clip Z to the desired texel.
    const fill_shader = zgpu.createWgslShaderModule(device,
        \\@vertex fn main(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
        \\    let vertices = array(vec2f(-1, -1), vec2f(3, -1), vec2f(-1, 3));
        \\    return vec4f(vertices[i], 0, 1);
        \\}
    , "packed shadow test depth fill");
    defer fill_shader.release();
    const fill_pipeline = device.createRenderPipeline(.{
        .vertex = .{ .module = fill_shader, .entry_point = "main" },
        .depth_stencil = &.{ .format = .depth32_float, .depth_compare = .always, .depth_write_enabled = true },
    });
    defer fill_pipeline.release();
    const light_entries = [_]wgpu.BindGroupEntry{ .{ .binding = 0, .buffer = light_buffer, .size = 192 }, .{ .binding = 1, .texture_view = light_view, .size = 0 }, .{ .binding = 2, .sampler = sampler, .size = 0 } };
    const light_binding = device.createBindGroup(.{ .layout = gctx.lookupResource(layouts.shadow_map.bind_group_layout_handle).?, .entries = &light_entries, .entry_count = light_entries.len });
    defer light_binding.release();

    const color = device.createTexture(.{ .size = extent, .format = .rgba8_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer color.release();
    const color_view = color.createView(.{});
    defer color_view.release();
    const normal = device.createTexture(.{ .size = extent, .format = .rgb10_a2_unorm, .usage = .{ .render_attachment = true } });
    defer normal.release();
    const normal_view = normal.createView(.{});
    defer normal_view.release();
    const depth = device.createTexture(.{ .size = extent, .format = .depth32_float, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer depth.release();
    const depth_view = depth.createView(.{});
    defer depth_view.release();
    const visualization_start = cases.len + if (real_atlas) @as(usize, 0) else transition_probes.len;
    const culling_start = visualization_start + if (shadow_debug.enabled and !real_atlas) visualization_probes.len else @as(usize, 0);
    const case_count = culling_start + if (shadow_debug.enabled and !real_atlas) culling_probes.len else @as(usize, 0);
    const mapped_size = bytes * 2 * case_count;
    const mapped = buffer(device, mapped_size, .{ .copy_dst = true, .map_read = true });
    defer mapped.release();
    var faces: [6]cargo.Face = undefined;
    for (&faces, 0..) |*face, direction| face.* = .{ .local = .{ 0, 0, 0 }, .material = 2, .direction = @intCast(direction) };
    const item = cargo.Instance{ .local = .{ 0, 0, 0 }, .material = 14 };
    const pallet_item = cargo.Instance{ .local = .{ 0, 0, 0 }, .material = 23 };
    for (0..case_count) |index| {
        const transition = if (index >= cases.len and index < visualization_start) transition_probes[index - cases.len] else null;
        const visualization = if (index >= visualization_start and index < culling_start) visualization_probes[index - visualization_start] else null;
        const culling = if (index >= culling_start) culling_probes[index - culling_start] else null;
        const case = if (index < cases.len) cases[index] else if (culling) |probe| probe.view else .cube_front;
        const top = switch (case) {
            .cube_top, .packaging_top, .pallet_top, .road_top, .cargo_pallet_top, .marker, .stopped_marker, .crate_low_top, .shadow_pallet, .shadow_top, .shadow_crate_top => true,
            else => false,
        };
        const inside = case == .packaging_inside or case == .shadow_inside;
        const shadow = switch (case) {
            .shadow_pallet, .shadow_front, .shadow_inside, .shadow_top, .shadow_crate_top, .shadow_cube => true,
            else => false,
        };
        const oblique = case == .cube_oblique or case == .road_oblique or case == .cargo_pallet_oblique or case == .marker_oblique or case == .stopped_oblique;
        var matrix: zmath.Mat = @splat(@splat(0));
        matrix[0][0] = 1.6;
        matrix[3] = .{ -0.8, -0.8, 0.25, 1 };
        if (top) {
            matrix[1][1] = 1.6;
            matrix[2][2] = -0.5;
            matrix[3][2] = 0.8;
        } else {
            matrix[2][1] = 1.6;
            matrix[1][2] = if (inside) 0.8 else 0.5;
            if (inside) matrix[3][2] = -0.4;
        }
        if (oblique) {
            matrix[0] = .{ 1.1, 0.25, 0.15, 0 };
            matrix[1] = .{ -0.6, 0.35, 0.25, 0 };
            matrix[2] = .{ 0, 1.0, -0.25, 0 };
            matrix[3] = .{ -0.25, -0.8, 0.5, 1 };
        }
        var source_chunk = @Vector(3, i32){ origin[0], origin[1], origin[2] };
        var camera_chunk = origin;
        if (case == .cube_seam) {
            if (comptime WorldLayout.wrap_x) source_chunk[0] = 0 else camera_chunk[0] -= 1;
            matrix[3][0] -= 32 * 1.6;
        }
        if (case == .mixed_batch) matrix[0][0] = 0.8;
        gctx.queue.writeBuffer(origin_buffer, 0, [4]i32, &.{camera_chunk});
        if (!shadow) {
            for (&matrix) |*row| row[2] = row[3] - row[2];
        }
        const probe = shadowProbe(case);
        const view_depth = if (probe) |p| p.view_depth else if (transition) |p| p.view_depth else if (visualization) |p| p.depth else 1;
        if (view_depth != 1) {
            // Match perspective clip W while keeping the same rasterized cube.
            for (&matrix) |*row| row.* *= @as(zmath.Vec, @splat(view_depth));
        }
        gctx.queue.writeBuffer(clip_buffer, 0, zmath.Mat, &.{matrix});
        var light_matrices: [3]zmath.Mat = @splat(light_matrix);
        var light_depths: [3][2]f32 = @splat(.{ 1, 1 });
        if (probe) |p| {
            if (p.layer) |layer| {
                // Every layer contains the cube. Only the interval-selected
                // layer straddles its biased receiver depth at the two texels.
                const cascade = probe_lights[@intFromBool(p.yawed)].cascades[layer];
                // Light points along +X, so the map's U axis is along Y.
                const texel_width = 2 / (@abs(cascade.clip_from_chunk[1][0]) * light_module.shadow_map_resolution);
                const depth_per_texel = @abs(cascade.clip_from_chunk[0][2]) * texel_width;
                // Keep the cube's test UVs and receiver depth while using the
                // bias from the real cascade fit for this camera angle.
                light_matrices[layer] = probeMatrix(cascade, across);
                light_depths = @splat(.{ 1, 0 });
                for (&light_depths[layer], [_]f32{ 0.5, 0.125 }) |*sample, gap| sample.* = (across[3][2] - gap * depth_per_texel) * cascade.depth_scale;
            } else {
                light_depths = @splat(.{ 0, 0 });
            }
        }
        if (transition) |p| {
            const cascade = probe_lights[0].cascades[p.layer];
            light_matrices[p.layer] = probeMatrix(cascade, across);
            light_depths[p.layer] = .{ 0, 0.6 * cascade.depth_scale };
            if (p.layer > 0) {
                const next = probe_lights[0].cascades[p.layer - 1];
                light_matrices[p.layer - 1] = probeMatrix(next, reversed_across);
                const current_depth = light_matrices[p.layer][3][2];
                const next_depth = light_matrices[p.layer - 1][3][2];
                try std.testing.expect(next_depth < current_depth);
                const between = (current_depth + next_depth) * 0.5;
                // The next layer reverses the UV to shadow the right sample.
                // Reusing either texture layer makes both comparisons agree.
                light_depths[p.layer][0] = between;
                light_depths[p.layer - 1] = .{ 0, between };
            }
        }
        if (comptime shadow_debug.enabled) {
            const mode = if (visualization) |p| p.mode else .normal;
            gctx.queue.writeBuffer(settings_buffer, 0, u32, &.{mode.encode(0)});
            if (visualization) |p| {
                light_matrices[p.layer] = across;
                light_depths[p.layer] = .{ 0, 1 };
            }
        }
        gctx.queue.writeBuffer(light_buffer, 0, zmath.Mat, &light_matrices);
        var source = cargo.Source{ .chunk = source_chunk, .revision = index + 1 };
        switch (case) {
            .cube_front, .cube_top, .cube_hidden, .cube_near_start, .cube_near_end, .cube_middle_start, .cube_middle_end, .cube_far_start, .cube_far_end, .cube_far_yawed, .cube_outside_cascades, .cube_oblique, .cube_seam, .shadow_cube => source.faces = &faces,
            .packaging_front, .packaging_inside, .packaging_top, .shadow_front, .shadow_inside, .shadow_top => source.packaging = &.{item},
            .pallet_top, .shadow_pallet => source.pallets = &.{pallet_item},
            .road_top => source.models = &.{item},
            .cargo_pallet_top => source.models = &.{pallet_item},
            .road_oblique => {
                source.models = &.{item};
                source.packaging = &.{item};
            },
            .cargo_pallet_oblique => {
                source.models = &.{pallet_item};
                source.packaging = &.{pallet_item};
            },
            .marker_oblique, .stopped_oblique => {
                source.pallets = &.{pallet_item};
                source.markers = &.{.{ .local = .{ 0, 0, 0 }, .material = 2, .disabled = @intFromBool(case == .stopped_oblique) }};
            },
            .mixed_batch => {
                source.models = &.{item};
                source.packaging = &.{item};
            },
            .crate_full_side, .crate_low_side, .crate_low_top, .shadow_crate_top => {
                source.pallets = &.{pallet_item};
                source.containers = &.{cargo.foodCrate(.{ 0, 0, 0 }, if (case == .crate_full_side) 10 else 1)};
            },
            .marker, .stopped_marker => {
                source.pallets = &.{pallet_item};
                source.markers = &.{.{ .local = .{ 0, 0, 0 }, .material = 2, .disabled = @intFromBool(case == .stopped_marker) }};
            },
        }
        renderer.removeSource(gctx, 2);
        if (case == .mixed_batch) try renderer.upsertSource(gctx, 2, .{ .chunk = source.chunk, .revision = index + 1, .models = &.{.{ .local = .{ 1, 0, 0 }, .material = 23 }}, .packaging = &.{.{ .local = .{ 1, 0, 0 }, .material = 23 }} });
        try renderer.upsertSource(gctx, 1, source);
        renderer.upload(gctx);
        const shadow_override: ?[cargo.category_count]zgpu.RenderPipelineHandle = if (comptime shadow_debug.enabled) blk: {
            const culling_probe = culling orelse break :blk null;
            const mode = @import("shadow_debug_pipelines.zig").cullOverride(culling_probe.mode);
            const caster_depth = &@import("textures/shadow_map_texture.zig").ShadowMapTexture.depth_stencil;
            break :blk try renderer.createDebugShadowPipelines(gctx, &layouts, &world, caster_depth, mode);
        } else null;
        defer if (shadow_override) |pipelines| {
            for (pipelines) |pipeline| gctx.releaseResource(pipeline);
        };
        const encoder = device.createCommandEncoder(null);
        defer encoder.release();
        if (!shadow) {
            for (light_layer_views, light_depths) |view, pair| {
                const fill = encoder.beginRenderPass(.{
                    .color_attachments = null,
                    .color_attachment_count = 0,
                    .depth_stencil_attachment = &.{ .view = view, .depth_load_op = .clear, .depth_store_op = .store, .depth_clear_value = pair[1] },
                });
                defer fill.release();
                if (pair[0] != pair[1]) {
                    fill.setPipeline(fill_pipeline);
                    fill.setViewport(0, 0, 2, 1, pair[0], pair[0]);
                    fill.setScissorRect(0, 0, 1, 1);
                    fill.draw(3, 1, 0, 0);
                }
                fill.end();
            }
        }
        const color_attachments = [_]wgpu.RenderPassColorAttachment{
            .{ .view = color_view, .load_op = .clear, .store_op = .store, .clear_value = .{ .r = 32.0 / 255.0, .g = 64.0 / 255.0, .b = 96.0 / 255.0, .a = 1 } },
            .{ .view = normal_view, .load_op = .clear, .store_op = .store },
        };
        const pass = encoder.beginRenderPass(.{ .color_attachments = if (shadow) null else &color_attachments, .color_attachment_count = if (shadow) 0 else color_attachments.len, .depth_stencil_attachment = &.{ .view = depth_view, .depth_load_op = .clear, .depth_store_op = .store, .depth_clear_value = if (shadow) 1 else if (case == .cube_hidden) 0.9 else 0 } });
        defer pass.release();
        if (shadow) pass.setViewport(0, 0, side, side, 0, caster_depth_scale);
        pass.setBindGroup(0, scene_binding, &.{ 0, 0, 0, 0, 0 });
        pass.setBindGroup(1, atlas_binding, &.{});
        // Match Engine.draw: shadow passes receive scene + atlas only. Binding
        // the sampled shadow map while writing it would create a feedback hazard.
        if (!shadow) pass.setBindGroup(2, light_binding, &.{0});
        const draws_before = renderer.stats().draw_calls;
        const triangles = if (shadow_override) |*pipelines| renderer.drawDebugShadows(gctx, pass, pipelines) else renderer.draw(gctx, pass, shadow);
        switch (case) {
            .cube_front, .shadow_cube => try std.testing.expectEqual(12, triangles),
            .shadow_front => try std.testing.expectEqual(cargo.packaging_vertex_count / 3, triangles),
            .mixed_batch => {
                try std.testing.expectEqual(@as(u64, 2), renderer.stats().draw_calls - draws_before);
                try std.testing.expectEqual(2 * (cargo.model_vertex_count + cargo.packaging_vertex_count) / 3, triangles);
            },
            else => {},
        }
        pass.end();
        if (!shadow) encoder.copyTextureToBuffer(.{ .texture = color }, .{ .buffer = mapped, .layout = .{ .offset = index * bytes * 2, .bytes_per_row = side * 4, .rows_per_image = side } }, extent);
        encoder.copyTextureToBuffer(.{ .texture = depth, .aspect = .depth_only }, .{ .buffer = mapped, .layout = .{ .offset = index * bytes * 2 + bytes, .bytes_per_row = side * 4, .rows_per_image = side } }, extent);
        const commands = encoder.finish(null);
        defer commands.release();
        gctx.queue.submit(&.{commands});
    }
    mapping.* = .{};
    mapped.mapAsync(.{ .read = true }, 0, mapped_size, callbacks.MapResponse.callback, mapping);
    defer mapped.unmap();
    try callbacks.waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    const results = mapped.getConstMappedRange(u8, 0, mapped_size) orelse return error.NoMappedGpuResults;
    if (!real_atlas) try inspect(results, caster_depth_scale);
    if (std.c.getenv("PACKED_RENDER_ARTIFACT_DIR")) |path| try writeArtifacts(std.mem.span(path), results, real_atlas);
    const stats = renderer.stats();
    std.debug.print("Packed GPU cases={d}, draws={d}+{d}shadow, uploads={d}B/{d}calls, moved={d}, GPUcapacity={d}B, CPUcapacity~{d}B\n", .{ case_count, stats.draw_calls, stats.shadow_draw_calls, stats.source_upload_bytes, stats.source_upload_calls, stats.moved_records, stats.gpu_capacity_bytes, stats.cpu_capacity_bytes });
}

fn writeArtifacts(directory: []const u8, data: []const u8, real_atlas: bool) !void {
    const allocator = std.testing.allocator;
    for (cases) |case| {
        if (@backingInt(case) >= @backingInt(Case.shadow_pallet)) continue;
        const image = try allocator.alloc(u8, 15 + pixels * 3);
        defer allocator.free(image);
        @memcpy(image[0..15], "P6\n128 128\n255\n");
        const input = data[@as(usize, @backingInt(case)) * bytes * 2 ..][0..bytes];
        for (0..pixels) |index| @memcpy(image[15 + index * 3 ..][0..3], input[index * 4 ..][0..3]);
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}-{s}{s}.ppm", .{ directory, @tagName(case), if (WorldLayout.wrap_x) "wrapped" else "finite", if (real_atlas) "-content" else "" });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = image });
    }
}

fn checkAllocationFailures(allocator: std.mem.Allocator, gctx: *zgpu.GraphicsContext, world: *const WorldLayout, layouts: *const Layouts) !void {
    var renderer = try cargo.Renderer.init(allocator, gctx, world, layouts);
    defer renderer.deinit(gctx);
    try renderer.upsertSource(gctx, 1, .{ .chunk = .{ 0, 0, 0 }, .revision = 1, .faces = &.{.{ .local = .{ 0, 0, 0 }, .material = 2, .direction = 5 }} });
    renderer.upload(gctx);
    var faces: [32]cargo.Face = undefined;
    for (&faces, 0..) |*face, index| face.* = .{ .local = .{ @intCast(index), 0, 0 }, .material = 10, .direction = 5 };
    const old_buffer = renderer.faces.buffer;
    renderer.upsertSource(gctx, 1, .{ .chunk = .{ 0, 0, 0 }, .revision = 2, .faces = &faces, .models = &.{.{ .local = .{ 0, 0, 0 }, .material = 14 }} }) catch |err| {
        try std.testing.expectEqual(@as(u64, 1), renderer.sources.get(1).?.revision);
        try std.testing.expectEqual(@as(usize, 1), renderer.faces.entries.items.len);
        try std.testing.expectEqual(@as(u32, 2), renderer.faces.entries.items[0].material);
        // A later category can fail after an earlier buffer has grown. Its
        // replacement binding must remain valid and reupload the old records.
        renderer.upload(gctx);
        try std.testing.expect(gctx.isResourceValid(renderer.binding));
        try std.testing.expect(gctx.isResourceValid(renderer.faces.buffer));
        if (renderer.faces.buffer.id != old_buffer.id) try std.testing.expect(!renderer.faces.replaced);
        return err;
    };
    renderer.upload(gctx);
    try std.testing.expectEqual(@as(u64, 2), renderer.sources.get(1).?.revision);
    try std.testing.expectEqual(@as(usize, 32), renderer.faces.entries.items.len);
}

fn buffer(device: wgpu.Device, size: u64, usage: wgpu.BufferUsage) wgpu.Buffer {
    return device.createBuffer(.{ .size = size, .usage = usage });
}
fn pixel(x: f32, y: f32) usize {
    const px: usize = @intFromFloat((0.1 + 0.8 * x) * side);
    const py: usize = @intFromFloat((0.9 - 0.8 * y) * side);
    return py * side + px;
}
fn colorAt(data: []const u8, case: Case, x: f32, y: f32) [4]u8 {
    return colorAtIndex(data, @backingInt(case), x, y);
}
fn colorAtIndex(data: []const u8, index: usize, x: f32, y: f32) [4]u8 {
    return data[index * bytes * 2 + pixel(x, y) * 4 ..][0..4].*;
}
fn depthAt(data: []const u8, case: Case, x: f32, y: f32) f32 {
    return depthAtIndex(data, @backingInt(case), x, y);
}
fn depthAtIndex(data: []const u8, index: usize, x: f32, y: f32) f32 {
    return @bitCast(data[index * bytes * 2 + bytes + pixel(x, y) * 4 ..][0..4].*);
}
fn inspect(data: []const u8, caster_depth_scale: f32) !void {
    const full_side = colorAt(data, .crate_full_side, 0.5, 0.65);
    try std.testing.expect(full_side[1] > @as(u16, full_side[0]) * 2 and full_side[1] > @as(u16, full_side[2]) * 2);
    try std.testing.expectEqual(background, colorAt(data, .crate_low_side, 0.5, 0.65));
    const low_top = colorAt(data, .crate_low_top, 0.5, 0.5);
    try std.testing.expect(low_top[1] > @as(u16, low_top[0]) * 2 and low_top[1] > @as(u16, low_top[2]) * 2);
    // The low fill casts a shadow at z = 0.2 + 0.09 + 0.061 above the pallet.
    try std.testing.expectApproxEqAbs((0.8 - 0.5 * 0.351) * caster_depth_scale, depthAt(data, .shadow_crate_top, 0.5, 0.5), 1e-5 * caster_depth_scale);
    try std.testing.expectApproxEqAbs(0.25 * caster_depth_scale, depthAt(data, .shadow_cube, 0.25, 0.7), 1e-5 * caster_depth_scale);
    try std.testing.expectEqual(@as(f32, 1), depthAt(data, .shadow_cube, -0.05, 0.7));
    const resource = colorAt(data, .cube_front, 0.25, 0.7);
    try std.testing.expectEqual(resource, colorAt(data, .cube_seam, 0.25, 0.7));
    try std.testing.expectEqual(depthAt(data, .cube_front, 0.25, 0.7), depthAt(data, .cube_seam, 0.25, 0.7));
    try std.testing.expect(resource[2] > resource[1] and resource[1] > resource[0]);
    const wood = colorAt(data, .cube_front, 0.25, 0.17);
    try std.testing.expect(wood[0] > wood[1] and wood[1] > wood[2]);
    const strap = colorAt(data, .cube_front, 0.5, 0.7);
    try std.testing.expect(strap[0] < 50 and strap[2] < 60);
    try std.testing.expect(depthAt(data, .cube_front, 0.25, 0.7) > 0);
    try std.testing.expectEqual(background, colorAt(data, .cube_hidden, 0.25, 0.7));
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), depthAt(data, .cube_hidden, 0.25, 0.7), 1e-5);
    const lit = colorAt(data, .cube_front, 0.75, 0.7);
    for (cases) |case| {
        const probe = shadowProbe(case) orelse continue;
        if (probe.layer == null) {
            try std.testing.expectEqual(resource, colorAt(data, case, 0.25, 0.7));
            continue;
        }
        const shaded = colorAt(data, case, 0.25, 0.7);
        for (0..3) |axis| try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(resource[axis])) / 2, @as(f32, @floatFromInt(shaded[axis])), 1);
        try std.testing.expectEqual(resource[3], shaded[3]);
        try std.testing.expectEqual(lit, colorAt(data, case, 0.75, 0.7));
    }
    for (transition_probes, cases.len..) |probe, index| {
        errdefer std.debug.print("Shadow transition layer={d} depth={d} expected weight={d}\n", .{ probe.layer, probe.view_depth, probe.expected_weight });
        const factors = [2]f32{ 0.5 + 0.5 * probe.expected_weight, if (probe.layer == 0) 1 else 1 - 0.5 * probe.expected_weight };
        for ([_]f32{ 0.25, 0.75 }, [2][4]u8{ resource, lit }, factors) |x, full_light, factor| {
            const actual = colorAtIndex(data, index, x, 0.7);
            for (actual[0..3], full_light[0..3]) |channel, unshadowed| {
                try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(unshadowed)) * factor, @as(f32, @floatFromInt(channel)), 1);
            }
            try std.testing.expectEqual(full_light[3], actual[3]);
        }
    }
    if (comptime shadow_debug.enabled) {
        for (visualization_probes, cases.len + transition_probes.len..) |probe, index| {
            for ([_]f32{ 0.25, 0.75 }, probe.rgb) |x, expected| {
                const actual = colorAtIndex(data, index, x, 0.7);
                for (actual[0..3], expected) |channel, rgb| {
                    try std.testing.expectApproxEqAbs(rgb * 255, @as(f32, @floatFromInt(channel)), 1);
                }
                try std.testing.expectEqual(@as(u8, 255), actual[3]);
            }
        }
        for (culling_probes, cases.len + transition_probes.len + visualization_probes.len..) |probe, index| {
            // The strap's near side is clipped from the interior view.
            // All culling modes still discard fragments beside the strap.
            errdefer std.debug.print("Packed shadow culling mode={s}, view={s}\n", .{ @tagName(probe.mode), @tagName(probe.view) });
            const expected_depth = if (probe.clip_depth) |depth| depth * caster_depth_scale else 1;
            try std.testing.expectApproxEqAbs(expected_depth, depthAtIndex(data, index, 0.5, 0.7), 1e-5 * caster_depth_scale);
            try std.testing.expectEqual(@as(f32, 1), depthAtIndex(data, index, 0.25, 0.7));
        }
    }
    for ([_]Case{ .packaging_front, .packaging_inside }) |case| {
        try std.testing.expectEqual(background, colorAt(data, case, 0.25, 0.7));
        try std.testing.expectEqual(@as(f32, 0), depthAt(data, case, 0.25, 0.7));
        try std.testing.expect(depthAt(data, case, 0.5, 0.7) > 0);
        try std.testing.expectEqual(strap, colorAt(data, case, 0.5, 0.7));
    }
    try std.testing.expectEqual(background, colorAt(data, .packaging_top, 0.3, 0.185));
    try std.testing.expect(depthAt(data, .packaging_top, 0.5, 0.8) > 0);
    try std.testing.expectEqual(background, colorAt(data, .pallet_top, 0.3, 0.185));
    try std.testing.expect(depthAt(data, .pallet_top, 0.3, 0.08) > 0);
    try std.testing.expect(depthAt(data, .road_top, 0.3, 0.3) > 0.5);
    try std.testing.expect(depthAt(data, .cargo_pallet_top, 0.3, 0.12) > 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2 + 0.59 * 0.5), depthAt(data, .cargo_pallet_top, 0.3, 0.12), 1e-5);
    // Centered90% cargo pallet is floating at its original model's scaled z.
    try std.testing.expectEqual(background, colorAt(data, .cargo_pallet_top, 0.025, 0.08));
    const icon = colorAt(data, .marker, 0.5, 0.5);
    const stopped = colorAt(data, .stopped_marker, 0.5, 0.5);
    try std.testing.expect(icon[2] > icon[0]);
    try std.testing.expect(stopped[0] > 180 and stopped[1] < 30);
    const stopped_background = colorAt(data, .stopped_marker, 0.38, 0.45);
    try std.testing.expect(stopped_background[0] > stopped_background[2]);
    try std.testing.expect(depthAt(data, .mixed_batch, 0.15, 0.5) > 0);
    try std.testing.expect(depthAt(data, .mixed_batch, 0.65, 0.56) > 0);
    for ([_]Case{ .shadow_front, .shadow_inside }) |case| {
        try std.testing.expectEqual(@as(f32, 1), depthAt(data, case, 0.25, 0.7));
        try std.testing.expect(depthAt(data, case, 0.5, 0.7) < 1);
    }
    try std.testing.expectEqual(@as(f32, 1), depthAt(data, .shadow_top, 0.3, 0.185));
    try std.testing.expect(depthAt(data, .shadow_top, 0.5, 0.8) < 1);
    try std.testing.expectEqual(@as(f32, 1), depthAt(data, .shadow_pallet, 0.3, 0.185));
    try std.testing.expect(depthAt(data, .shadow_pallet, 0.3, 0.08) < 1);
}

fn measureUpdates(renderer: *cargo.Renderer, gctx: *zgpu.GraphicsContext) !void {
    const source_count = 128;
    const per_source = 256;
    var items: [per_source]cargo.Instance = undefined;
    for (&items, 0..) |*item, i| item.* = .{ .local = .{ @intCast(i % 16), @intCast(i / 16), 0 }, .material = if (i % 2 == 0) 14 else 23 };
    const started = std.Io.Clock.awake.now(std.testing.io);
    for (0..source_count) |id| try renderer.upsertSource(gctx, id + 1, .{ .chunk = .{ @intCast(id), 1, 1 }, .revision = 1, .models = &items, .packaging = &items });
    renderer.upload(gctx);
    const initialized_ns = started.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds;
    const before = renderer.stats();
    const update_started = std.Io.Clock.awake.now(std.testing.io);
    try renderer.upsertSource(gctx, 1, .{ .chunk = .{ 0, 1, 1 }, .revision = 2, .models = items[0..255], .packaging = items[0..255] });
    renderer.upload(gctx);
    const update_ns = update_started.durationTo(std.Io.Clock.awake.now(std.testing.io)).nanoseconds;
    const after = renderer.stats();
    const model_count = source_count * per_source;
    // Localized replacement never uploads unchanged source geometry wholesale.
    try std.testing.expect(after.source_upload_bytes - before.source_upload_bytes < model_count * @sizeOf(cargo.GPU_Instance));
    std.debug.print("Packed batch {d}sources/{d}irregular: initCPU+queue={d}us, replace256->255CPU+queue={d}us/{d}B/{d}calls, GPU={d}B CPU~{d}B, VS/pass={d} (adaptive template overhead={d})\n", .{
        source_count,                                           model_count,              @divTrunc(initialized_ns, 1000), @divTrunc(update_ns, 1000),                                              after.source_upload_bytes - before.source_upload_bytes,
        after.source_upload_calls - before.source_upload_calls, after.gpu_capacity_bytes, after.cpu_capacity_bytes,        model_count * (cargo.model_vertex_count + cargo.packaging_vertex_count), (model_count / 2) * (cargo.model_vertex_count - 198),
    });
    renderer.clear(gctx);
}

fn checkDenseChanges(renderer: *cargo.Renderer, gctx: *zgpu.GraphicsContext) !void {
    // Alternating materials force one shared mixed-model batch over many sources.
    for (0..24) |id| {
        try renderer.upsertSource(gctx, id + 10, .{ .chunk = .{ @intCast(id), 0, 0 }, .revision = 1, .models = &.{.{ .local = .{ 0, 0, 0 }, .material = if (id % 2 == 0) 14 else 23 }}, .packaging = &.{.{ .local = .{ 0, 0, 0 }, .material = 14 }} });
    }
    renderer.upload(gctx);
    const before = renderer.stats();
    // Same revision performs zero work. Removal/resize move unrelated records;
    // their reverse references must survive further updates and slot reuse.
    try renderer.upsertSource(gctx, 10, .{ .chunk = .{ 0, 0, 0 }, .revision = 1 });
    try std.testing.expectEqual(before.source_builds, renderer.stats().source_builds);
    for (0..12) |id| renderer.removeSource(gctx, 10 + id * 2);
    for (0..12) |id| try renderer.upsertSource(gctx, 11 + id * 2, .{ .chunk = .{ @intCast(id), 1, 0 }, .revision = 2, .models = &.{ .{ .local = .{ 0, 0, 0 }, .material = 14 }, .{ .local = .{ 1, 0, 0 }, .material = 23 } } });
    for (renderer.models.refs.items, 0..) |ref, index| {
        const owner = renderer.sources.get(ref.id).?;
        try std.testing.expectEqual(index, owner.indices[1][ref.position]);
        try std.testing.expectEqual(owner.slot, renderer.models.entries.items[index].owner);
    }
    renderer.upload(gctx);
    try std.testing.expectEqual(@as(usize, 24), renderer.models.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), renderer.packaging.entries.items.len);
    renderer.clear(gctx);
    try std.testing.expectEqual(@as(usize, 0), renderer.sourceCount());
}
