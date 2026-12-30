//! Headless resource checks invoked by world_shader_tests.zig.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zstbi = @import("zstbi");
const scene_targets = @import("pipelines/_first_pass_color_targets.zig");
const Engine = @import("engine.zig").Engine;
const InputController = @import("input_controller.zig").InputController(Engine);
const types = @import("types.zig");
const Scene = @import("scene.zig").Scene;
const layouts_module = @import("bind_group_layouts.zig");
const Pipelines = @import("pipelines.zig").Pipelines;
const DepthTexture = @import("textures/depth_texture.zig").DepthTexture;
const ScreenTexture = @import("textures/screen_texture.zig").ScreenTexture;
const ShadowMapTexture = @import("textures/shadow_map_texture.zig").ShadowMapTexture;
const SkeletalAnimation = @import("skeletal_animation.zig");
const GltfLoader = @import("gltf_loader").GltfLoader;
const load_texture = @import("load_texture.zig");

const pool_names = .{
    "buffer_pool",          "texture_pool",          "texture_view_pool", "sampler_pool",
    "render_pipeline_pool", "compute_pipeline_pool", "bind_group_pool",   "bind_group_layout_pool",
    "pipeline_layout_pool",
};
const Counts = [pool_names.len]usize;

fn counts(gctx: *zgpu.GraphicsContext) Counts {
    var result: Counts = undefined;
    inline for (pool_names, 0..) |name, i| result[i] = @field(gctx, name).pool.liveHandleCount();
    return result;
}

fn texture(gctx: *zgpu.GraphicsContext, format: wgpu.TextureFormat) types.TextureDescriptor {
    return textureWithExtent(gctx, format, .{ .width = 1, .height = 1 });
}

fn textureWithExtent(gctx: *zgpu.GraphicsContext, format: wgpu.TextureFormat, extent: wgpu.Extent3D) types.TextureDescriptor {
    const handle = gctx.createTexture(.{
        .usage = .{ .texture_binding = true, .copy_dst = true },
        .size = extent,
        .format = format,
    });
    const view = gctx.createTextureView(handle, .{});
    return .{ .texture_handle = handle, .texture = gctx.lookupResource(handle).?, .view_handle = view, .view = gctx.lookupResource(view).? };
}

/// Exercise the real Engine.deinit with real GPU resources, without GLFW or a swapchain.
/// The input controller has no installed callback, and its window is never accessed.
fn createEngine(gctx: *zgpu.GraphicsContext) !*Engine {
    const allocator = std.testing.allocator;
    const engine = try allocator.create(Engine);
    errdefer allocator.destroy(engine);
    const input = try allocator.create(InputController);
    errdefer allocator.destroy(input);
    const content_dir = try allocator.dupe(u8, "content");
    input.* = .{
        .allocator = allocator,
        .window = undefined,
        .callbacks = .{ .context = engine },
        .pressed_keys = .init(allocator),
        .release_queue = .init(allocator),
        .cursor_position = .{ 0, 0 },
    };
    engine.* = undefined;
    engine.allocator = allocator;
    engine.io = std.testing.io;
    engine.gctx = gctx;
    engine.input_controller = input;
    engine.content_dir = content_dir;
    engine.aspect_ratio = 1;
    engine.time = 0;
    engine.state = .{};
    if (@import("builtin").mode == .debug) engine.lighting_presets = .{};
    engine.frame_stats = .{};
    engine.active_scene = null;
    engine.live_scene_count = 0;
    engine.models_hash = .init(allocator);
    engine.special_models = .empty;
    engine.temp_buffers = .{
        .visible_objects_lists = .empty,
        .visible_objects_lists_chunks = .empty,
        .regular_objects = .empty,
        .skinned_objects = .empty,
        .wireframe_objects = .empty,
        .rest_objects = .empty,
    };
    engine.world_pipeline_cache = .init(allocator, gctx);
    engine.bind_group_layouts = layouts_module.BindGroupLayouts.init(gctx);
    engine.pipelines = Pipelines.init(gctx, &engine.bind_group_layouts);
    engine.texture_sampler = gctx.createSampler(.{});
    engine.texture_repeat_sampler = gctx.createSampler(.{ .address_mode_u = .repeat });
    engine.texture_mirror_sampler = gctx.createSampler(.{ .address_mode_u = .mirror_repeat });
    engine.depth_texture = DepthTexture.init(gctx, 8, 8);
    engine.shadow_map_texture = ShadowMapTexture.init(gctx);
    engine.first_pass_color_output_texture = ScreenTexture.init(gctx, 8, 8, scene_targets.COLOR_OUTPUT_FORMAT);
    engine.first_pass_normal_output_texture = ScreenTexture.init(gctx, 8, 8, scene_targets.NORMAL_OUTPUT_FORMAT);
    engine.ssao_output_texture = ScreenTexture.init(gctx, 8, 8, .r16_float);
    engine.uv_test_texture = texture(gctx, .rgba8_unorm_srgb);
    engine.minecraft_texture = texture(gctx, .rgba8_unorm_srgb);
    const layouts = engine.bind_group_layouts;
    engine.bind_group_debug_shadow_map_texture = layouts.debug_texture.createBindGroup(gctx, engine.texture_sampler, engine.shadow_map_texture.array_view.view_handle);
    engine.bind_group_shadow_map = layouts.shadow_map.createBindGroup(gctx, engine.shadow_map_texture.sampler, engine.shadow_map_texture.array_view.view_handle);
    engine.bind_group_lines = layouts.lines.createBindGroup(gctx);
    engine.bind_group_block_outline = layouts.block_outline.createBindGroup(gctx);
    engine.bind_group_ssao_pass = layouts.ssao_pass.createBindGroup(gctx, engine.texture_sampler, engine.depth_texture.view_handle, engine.first_pass_normal_output_texture.view_handle);
    engine.bind_group_final_pass = layouts.final_pass.createBindGroup(gctx, engine.texture_sampler, engine.first_pass_color_output_texture.view_handle, engine.first_pass_normal_output_texture.view_handle, engine.ssao_output_texture.view_handle);
    engine.bind_group_debug_regular = layouts.regular.createBindGroup(gctx, engine.texture_repeat_sampler, engine.uv_test_texture);
    engine.bind_group_minecraft_texture = layouts.regular.createBindGroup(gctx, engine.texture_repeat_sampler, engine.minecraft_texture);
    engine.identity_joint_matrix_buffer = try SkeletalAnimation.createIdentityJointMatrixBuffer(gctx);
    engine.cube_wireframe_model = try engine.loadCubeWireframeModel();
    try zstbi.init(allocator);
    return engine;
}

pub fn check(device: wgpu.Device) !void {
    const allocator = std.testing.allocator;
    var gctx: zgpu.GraphicsContext = undefined;
    gctx.device = device;
    gctx.queue = device.getQueue();
    defer gctx.queue.release();
    gctx.uniforms = .{};
    gctx.stats = .{};
    gctx.mipgens = .init(allocator);
    defer gctx.mipgens.deinit();
    gctx.window_provider = .{ .window = undefined, .fn_getTime = fakeTime, .fn_getFramebufferSize = undefined };
    inline for (pool_names) |name| @field(gctx, name) = .{ .pool = try @TypeOf(@field(gctx, name).pool).initCapacity(allocator, 256) };
    defer inline for (pool_names) |name| @field(gctx, name).pool.deinit();
    gctx.uniforms.buffer = gctx.createBuffer(.{ .usage = .{ .uniform = true, .copy_dst = true }, .size = 4 * 1024 * 1024 });
    defer gctx.destroyResource(gctx.uniforms.buffer);
    var staging: [8]zgpu.BufferHandle = undefined;
    for (&staging, 0..) |*handle, i| {
        handle.* = gctx.createBuffer(.{ .usage = .{ .copy_src = true, .map_write = true }, .size = 4 * 1024 * 1024, .mapped_at_creation = .true });
        const buffer = gctx.lookupResource(handle.*).?;
        gctx.uniforms.stage.buffers[i] = .{ .buffer = buffer, .slice = buffer.getMappedRange(u8, 0, 4 * 1024 * 1024).? };
    }
    gctx.uniforms.stage.num = 8;
    defer {
        // Outstanding submissions and map callbacks reference this graphics context.
        while (gctx.stats.cpu_frame_number != gctx.stats.gpu_frame_number or !allMapped(&gctx)) device.tick();
        for (staging) |handle| gctx.destroyResource(handle);
        var mipgens = gctx.mipgens.valueIterator();
        while (mipgens.next()) |mipgen| {
            gctx.releaseResource(mipgen.pipeline);
            gctx.releaseResource(mipgen.bind_group_layout);
            for (mipgen.scratch_texture_views) |view| gctx.releaseResource(view);
            gctx.destroyResource(mipgen.scratch_texture);
        }
    }
    try checkStorageMipmaps(&gctx);
    const context_baseline = counts(&gctx);

    // Context stays alive across complete engine teardown and recreation.
    for (0..2) |iteration| {
        {
            const height_extent: wgpu.Extent3D = .{ .width = 64, .height = 1 };
            const height_texture = textureWithExtent(&gctx, .r16_uint, height_extent);
            defer height_texture.deinit(&gctx);
            var ramp: [64]u16 = undefined;
            for (&ramp, 0..) |*height, x| height.* = @intCast(1024 * x);
            gctx.queue.writeTexture(.{ .texture = height_texture.texture }, .{ .bytes_per_row = 128, .rows_per_image = 1 }, height_extent, u16, &ramp);
            {
                const engine = try createEngine(&gctx);
                defer engine.deinit();
                const held = @import("held_block.zig").Renderer.init(&gctx, engine.bind_group_layouts.regular.bind_group_layout_handle, .rgba8_unorm);
                defer held.deinit(&gctx);
                const hands = @import("empty_hands.zig").Renderer.init(&gctx, engine.bind_group_layouts.regular, engine.uv_test_texture, engine.texture_sampler, .rgba8_unorm);
                defer hands.deinit(&gctx);
                try checkHeldDraws(&gctx, engine, &held, &hands);
                try checkRegisteredBackgroundDrawOrder(engine);
                const params: Engine.CreateTerrainHeightMapDescriptorParams = .{
                    .layers = .{ engine.uv_test_texture, engine.uv_test_texture },
                    .mixing_texture = engine.uv_test_texture,
                    .depth_map_texture = height_texture,
                };
                try checkScenes(engine, params);
                try checkBorrowedFallbackAndLoadErrors(engine);
                try std.testing.expectEqual(@as(usize, 0), engine.live_scene_count);
                try std.testing.expect(engine.active_scene == null);
                if (iteration == 0) {
                    try std.testing.checkAllAllocationFailures(allocator, checkSceneFailures, .{engine});
                    const loader = try engine.initLoader("man/man.gltf");
                    defer loader.deinit();
                    inline for (std.meta.tags(ModelKind)) |kind| {
                        try std.testing.checkAllAllocationFailures(allocator, checkModelFailures, .{ engine, params, &loader, kind });
                    }
                }
            }
            try std.testing.expect(gctx.isResourceValid(height_texture.texture_handle));
        }
        try std.testing.expectEqualDeep(context_baseline, counts(&gctx));
    }
}

fn checkStorageMipmaps(gctx: *zgpu.GraphicsContext) !void {
    const allocator = std.testing.allocator;
    const side = 256;
    var pixels: [side * side][4]i8 = @splat(.{ -32, 64, -96, 127 });
    const image = zstbi.Image{
        .width = side,
        .height = side,
        .num_components = 4,
        .bytes_per_component = 1,
        .bytes_per_row = side * 4,
        .is_hdr = false,
        .data = std.mem.asBytes(&pixels),
    };
    const unsupported = load_texture.LoadTextureOptions{ .format = .rgba8_uint, .generate_mipmaps = true };
    const before = counts(gctx);
    try std.testing.expectError(error.UnsupportedMipmapFormat, load_texture.loadTextureIntoGpu(gctx, allocator, image, unsupported));
    try std.testing.expectError(error.UnsupportedMipmapFormat, load_texture.loadCubeTextureIntoGpu(gctx, allocator, @splat(image), unsupported));
    try std.testing.expectEqualDeep(before, counts(gctx));

    const format = wgpu.TextureFormat.rgba8_snorm;
    const uploaded = try load_texture.loadTextureIntoGpu(gctx, allocator, image, .{ .format = format, .generate_mipmaps = true });
    defer uploaded.deinit(gctx);
    const info = gctx.lookupResourceInfo(uploaded.texture_handle).?;
    try std.testing.expectEqual(format, info.format);
    try std.testing.expectEqual(@as(u32, 9), info.mip_level_count);
    try std.testing.expect(!info.usage.render_attachment);
    try std.testing.expect(gctx.mipgens.contains(format));
}

/// Exercise the production previews with the 3D overlay's fresh depth attachment.
fn checkHeldDraws(gctx: *zgpu.GraphicsContext, engine: *Engine, held: *const @import("held_block.zig").Renderer, hands: *const @import("empty_hands.zig").Renderer) !void {
    const color = ScreenTexture.init(gctx, 8, 8, .rgba8_unorm);
    defer color.deinit(gctx);
    const projection = @import("projection.zig").camera(1);
    const materials = [_]?@import("voxel/voxel_chunk.zig").BlockType{ .planks, .country_road_adaptive, .custom, null };
    for (materials) |material| {
        const encoder = gctx.device.createCommandEncoder(null);
        defer encoder.release();
        const colors = [_]wgpu.RenderPassColorAttachment{.{ .view = color.view, .load_op = .clear, .store_op = .store }};
        const pass = encoder.beginRenderPass(.{
            .color_attachments = &colors,
            .color_attachment_count = colors.len,
            .depth_stencil_attachment = &.{
                .view = engine.depth_texture.view,
                .depth_load_op = .clear,
                .depth_clear_value = 0,
                .depth_store_op = .discard,
            },
        });
        defer pass.release();
        if (material) |block| {
            held.draw(gctx, pass, engine.bind_group_minecraft_texture.wgpu_bind_group, projection, block, .{});
        } else {
            hands.draw(gctx, pass, projection, .{});
        }
        pass.end();
        const commands = encoder.finish(null);
        defer commands.release();
        gctx.queue.submit(&.{commands});
    }
}

/// Use the production forward encoder, skybox/primitive pipelines and readback.
/// Swap-removal reverses the flat order of two differently colored skies while
/// their spatial keys keep the original order. Set equality cannot catch this.
fn checkRegisteredBackgroundDrawOrder(engine: *Engine) !void {
    const gctx = engine.gctx;
    const allocator = std.testing.allocator;
    const loaded_sky = try engine.loadSkyBoxModel("skybox/cubemaps_skybox.png");
    const blue = texture(gctx, .rgba8_unorm);
    defer blue.deinit(gctx);
    gctx.queue.writeTexture(.{ .texture = blue.texture }, .{ .bytes_per_row = 4, .rows_per_image = 1 }, .{ .width = 1, .height = 1 }, [4]u8, &.{.{ 0, 0, 255, 255 }});
    const green = texture(gctx, .rgba8_unorm);
    defer green.deinit(gctx);
    gctx.queue.writeTexture(.{ .texture = green.texture }, .{ .bytes_per_row = 4, .rows_per_image = 1 }, .{ .width = 1, .height = 1 }, [4]u8, &.{.{ 0, 255, 0, 255 }});
    // Borrow the engine-owned geometry with an unambiguous background color.
    var sky_model: @import("model.zig").SkyBoxModel = .{
        .model_descriptor = loaded_sky.model_descriptor,
        .bind_group = engine.bind_group_layouts.regular_old.createBindGroup(gctx, engine.texture_sampler, blue),
    };
    defer sky_model.bind_group.deinit(gctx);
    var other_sky_model: @import("model.zig").SkyBoxModel = .{
        .model_descriptor = loaded_sky.model_descriptor,
        .bind_group = engine.bind_group_layouts.regular_old.createBindGroup(gctx, engine.texture_sampler, green),
    };
    defer other_sky_model.bind_group.deinit(gctx);
    var vertices = [_][3]f32{
        .{ -1, 0, -1 }, .{ 1, 0, -1 }, .{ 1, 0, 1 },
        .{ -1, 0, -1 }, .{ 1, 0, 1 },  .{ -1, 0, 1 },
    };
    const primitive = try engine.loadPrimitive(.{
        .data = &vertices,
        .buffer = std.mem.sliceAsBytes(&vertices),
        .bounding_box = .{ .min = .{ -1, 0, -1 }, .max = .{ 1, 0, 1 }, .offset = @splat(0), .radius = @sqrt(2.0), .origin_radius = @sqrt(2.0) },
    });
    const scene = try engine.createScene(.{ .size_in_chunks = .{ 8, 8, 8 } });
    defer scene.deinit();
    engine.active_scene = scene;
    try scene.addDirectionalLight(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = @splat(1), .intensity = 1 });
    const disposable = try scene.addPrimitiveObject(.{ .model = primitive, .position = .{ 0, 0, -160 } });
    var foreground = disposable;
    const sky_a = try scene.addSkyBoxObject(.{ .model = &sky_model });
    const sky_b = try scene.addSkyBoxObject(.{ .model = &other_sky_model });
    foreground.debug.color = .{ 1, 0, 0, 1 };
    try std.testing.expect(foreground.visibility_bounds.?.chunk[2] < 0);
    scene.camera.updatePosition(.{ 0, -4, -160 });

    const extent: wgpu.Extent3D = .{ .width = 64, .height = 64 };
    const color_bytes = 64 * 64 * @sizeOf([4]f16);
    const readback_bytes = color_bytes + 64 * 64 * @sizeOf(u32);
    const color = gctx.device.createTexture(.{ .size = extent, .format = scene_targets.COLOR_OUTPUT_FORMAT, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer color.release();
    const color_view = color.createView(.{});
    defer color_view.release();
    const normal = gctx.device.createTexture(.{ .size = extent, .format = .rgb10_a2_unorm, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer normal.release();
    const normal_view = normal.createView(.{});
    defer normal_view.release();
    const depth = gctx.device.createTexture(.{ .size = extent, .format = .depth32_float, .usage = .{ .render_attachment = true } });
    defer depth.release();
    const depth_view = depth.createView(.{});
    defer depth_view.release();
    const readback = gctx.device.createBuffer(.{ .size = readback_bytes, .usage = .{ .copy_dst = true, .map_read = true } });
    defer readback.release();
    const threshold = @import("scene_object_visibility.zig").Index(@import("game_object.zig").GameObject).flat_threshold;
    for ([_]usize{ 3, 3, threshold, threshold + 1, threshold + 2 }, 0..) |count, step| {
        if (step == 1) {
            // B swaps into the disposable's registry slot, leaving B,A.
            try scene.removeObject(disposable);
            foreground = try scene.addPrimitiveObject(.{ .model = primitive, .position = .{ 0, 0, -160 } });
            foreground.debug.color = .{ 1, 0, 0, 1 };
            try std.testing.expect(sky_b.visibility_index.? < sky_a.visibility_index.?);
        }
        if (count == threshold + 2) _ = try scene.addSkyBoxObject(.{ .model = &other_sky_model });
        while (scene.game_objects.items.len < count) {
            _ = try scene.addPrimitiveObject(.{ .model = primitive, .position = .{ 0, -1000000, -160 } });
        }
        engine.prepareSceneObjects();
        const chunks = engine.temp_buffers.visible_objects_lists_chunks.items;
        const camera_start = chunks[0] + chunks[1] + chunks[2];
        const candidates = engine.temp_buffers.visible_objects_lists.items[camera_start..][0..chunks[3]];
        const a_index = std.mem.indexOfScalar(*@import("game_object.zig").GameObject, candidates, sky_a).?;
        const b_index = std.mem.indexOfScalar(*@import("game_object.zig").GameObject, candidates, sky_b).?;
        try std.testing.expect(std.mem.indexOfScalar(*@import("game_object.zig").GameObject, candidates, foreground) != null);
        if (step == 0 or count > threshold) try std.testing.expect(a_index < b_index) else try std.testing.expect(b_index < a_index);
        try std.testing.expectEqual(@as(usize, if (count == threshold + 2) 4 else 3), candidates.len);

        const encoder = gctx.device.createCommandEncoder(null);
        defer encoder.release();
        const debug_inset = count == threshold + 2;
        if (debug_inset) {
            for (engine.shadow_map_texture.layers_views, scene.directional_light.?.cascades, [_]f32{ 0.25, 0.5, 1 }) |layer, cascade, clip_depth| {
                const shadow_pass = encoder.beginRenderPass(.{
                    .color_attachments = null,
                    .color_attachment_count = 0,
                    .depth_stencil_attachment = &.{ .view = layer.view, .depth_load_op = .clear, .depth_store_op = .store, .depth_clear_value = clip_depth * cascade.depth_scale },
                });
                shadow_pass.end();
                shadow_pass.release();
            }
        }
        const colors = [_]wgpu.RenderPassColorAttachment{
            .{ .view = color_view, .load_op = .clear, .store_op = .store },
            // A lit sentinel verifies that unlit writers actively erase any previous flag.
            .{ .view = normal_view, .load_op = .clear, .store_op = .store, .clear_value = .{ .r = 0.5, .g = 0.5, .b = 1, .a = 1 } },
        };
        const pass = encoder.beginRenderPass(.{
            .color_attachments = &colors,
            .color_attachment_count = colors.len,
            .depth_stencil_attachment = &.{ .view = depth_view, .depth_load_op = .clear, .depth_store_op = .discard, .depth_clear_value = 0 },
        });
        defer pass.release();
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        const saved_allocator = engine.allocator;
        engine.allocator = failing.allocator();
        engine.drawSceneForward(pass, scene, candidates);
        if (debug_inset) engine.drawTextureDebugScreen(pass);
        engine.allocator = saved_allocator;
        try std.testing.expect(!failing.has_induced_failure);
        pass.end();
        encoder.copyTextureToBuffer(.{ .texture = color }, .{ .buffer = readback, .layout = .{ .bytes_per_row = 64 * @sizeOf([4]f16), .rows_per_image = 64 } }, extent);
        encoder.copyTextureToBuffer(.{ .texture = normal }, .{ .buffer = readback, .layout = .{ .offset = color_bytes, .bytes_per_row = 64 * @sizeOf(u32), .rows_per_image = 64 } }, extent);
        const commands = encoder.finish(null);
        defer commands.release();
        gctx.submit(&.{commands});
        var mapping: MutationMap = .{};
        readback.mapAsync(.{ .read = true }, 0, readback_bytes, MutationMap.callback, &mapping);
        defer {
            readback.unmap();
            while (!mapping.done) gctx.device.tick();
        }
        try @import("world_coordinate_readback.zig").waitForCallback(gctx.device, &mapping.done);
        try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
        const pixels = readback.getConstMappedRange([4]f16, 0, 64 * 64) orelse return error.NoMappedGpuResults;
        const normals = readback.getConstMappedRange(u32, color_bytes, 64 * 64) orelse return error.NoMappedGpuResults;
        const sky_class = @as(u32, 1) << 30;
        try std.testing.expectEqual(sky_class, normals[0]);
        try std.testing.expectEqual(@as(u32, 0), normals[31 * 64 + 31]);
        try std.testing.expectEqual(@as(u32, 0), normals[36 * 64 + 36]);
        try std.testing.expectEqual(if (debug_inset) 0 else sky_class, normals[60 * 64 + 60]);
        try std.testing.expectEqual([4]f16{ 1, 0, 0, 1 }, pixels[31 * 64 + 31]);
        const expected_sky: [4]f16 = if (step == 0 or count == threshold + 2) .{ 0, 1, 0, 1 } else .{ 0, 0, 1, 1 };
        try std.testing.expectEqual(expected_sky, pixels[0]);
        // The inset shows sRGB 0.75, the inverse native depth from layer 0.
        const inset_color = [4]f16{ 0.522522, 0.522522, 0.522522, 1 };
        const red = [4]f16{ 1, 0, 0, 1 };
        try std.testing.expectEqual(if (debug_inset) inset_color else red, pixels[36 * 64 + 36]);
        try std.testing.expectEqual(if (debug_inset) inset_color else expected_sky, pixels[60 * 64 + 60]);
    }
}

fn checkScenes(engine: *Engine, params: Engine.CreateTerrainHeightMapDescriptorParams) !void {
    try checkTerrainHeightViews(engine, params);
    const terrain = try engine.createTerrainHeightMapModel(params);
    try checkTerrainGBuffer(engine, terrain, params.layers[0].texture);
    const loader = try engine.initLoader("man/man.gltf");
    defer loader.deinit();
    const mesh = loader.findFirstObjectWithMesh().?;
    const id = try engine.loadModel(&loader, mesh, .{ .animations = &.{"walkLikeMan"} });
    const model = engine.models_hash.get(id).?;
    try checkSceneMutation(engine, id);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkMutationFailures, .{ engine, id });
    const baseline = counts(engine.gctx);
    {
        const first = try engine.createScene(.{ .size_in_chunks = .{ 8, 8, 8 } });
        var first_alive = true;
        defer if (first_alive) first.deinit();
        const second = try engine.createScene(.{ .size_in_chunks = .{ 8, 8, 8 } });
        defer second.deinit();
        const group = try first.addGroup();
        const child = try group.addGroup();
        _ = try first.addTerrainHeightMapObject(.{ .model = terrain, .position = .{ 0, 0, 0 }, .parent = child });
        _ = try first.addTerrainHeightMapObject(.{ .model = terrain, .position = .{ 1, 0, 0 }, .parent = group });
        _ = try second.addTerrainHeightMapObject(.{ .model = terrain, .position = .{ 2, 0, 0 } });
        _ = try first.addObject(.{ .model_id = id, .position = .{ 0, 0, 0 }, .parent = child, .animation_name = "walkLikeMan" });
        _ = try second.addObject(.{ .model_id = id, .position = .{ 1, 0, 0 }, .parent = null, .animation_name = "walkLikeMan" });
        try std.testing.expectEqual(@as(usize, 2), engine.live_scene_count);
        first.deinit();
        first_alive = false;
        try std.testing.expect(engine.active_scene == null);
        try std.testing.expectEqual(@as(usize, 1), engine.live_scene_count);
        try std.testing.expect(engine.gctx.isResourceValid(terrain.bind_group.bind_group_handle));
        try std.testing.expect(engine.gctx.isResourceValid(model.model_descriptor.position.handle));
        engine.active_scene = second;
    }
    try std.testing.expectEqualDeep(baseline, counts(engine.gctx));

    var unskinned_mesh = mesh.*;
    unskinned_mesh.skin = null;
    const unskinned_id = try engine.loadModel(&loader, &unskinned_mesh, .{});
    try checkForwardMeshUniforms(engine, unskinned_id, id);
}

fn checkTerrainGBuffer(engine: *Engine, terrain: *@import("model.zig").TerrainHeightMapModel, material: wgpu.Texture) !void {
    const gctx = engine.gctx;
    const zmath = @import("zmath");
    const scene = try engine.createScene(.{ .size_in_chunks = .{ 8, 8, 8 } });
    defer scene.deinit();
    engine.active_scene = scene;
    try scene.addDirectionalLight(@import("light.zig").default_directional_light);
    _ = try scene.addTerrainHeightMapObject(.{ .model = terrain, .position = .{ 0, 0, 0 } });
    scene.camera.updatePosition(.{ 0, 0, 4 });
    scene.camera.updateView(zmath.rotationX(std.math.pi * 0.5));
    engine.prepareSceneObjects();

    const extent: wgpu.Extent3D = .{ .width = 64, .height = 64 };
    const color = gctx.device.createTexture(.{ .size = extent, .format = scene_targets.COLOR_OUTPUT_FORMAT, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer color.release();
    const color_view = color.createView(.{});
    defer color_view.release();
    const normal = gctx.device.createTexture(.{ .size = extent, .format = scene_targets.NORMAL_OUTPUT_FORMAT, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer normal.release();
    const normal_view = normal.createView(.{});
    defer normal_view.release();
    const depth = gctx.device.createTexture(.{ .size = extent, .format = .depth32_float, .usage = .{ .render_attachment = true } });
    defer depth.release();
    const depth_view = depth.createView(.{});
    defer depth_view.release();
    const readback = gctx.device.createBuffer(.{ .size = 512, .usage = .{ .copy_dst = true, .map_read = true } });
    defer readback.release();

    for ([_]u8{ 255, 32 }) |alpha| {
        const sample_extent: wgpu.Extent3D = .{ .width = 1, .height = 1 };
        const encoder = gctx.device.createCommandEncoder(null);
        defer encoder.release();
        for (engine.shadow_map_texture.layers_views) |layer| {
            const pass = encoder.beginRenderPass(.{
                .color_attachment_count = 0,
                .color_attachments = null,
                .depth_stencil_attachment = &.{
                    .view = layer.view,
                    .depth_load_op = .clear,
                    .depth_store_op = .store,
                    .depth_clear_value = ShadowMapTexture.clear_depth,
                },
            });
            pass.end();
            pass.release();
        }
        gctx.queue.writeTexture(.{ .texture = material }, .{ .bytes_per_row = 4, .rows_per_image = 1 }, sample_extent, [4]u8, &.{.{ 64, 128, 192, alpha }});
        const colors = [_]wgpu.RenderPassColorAttachment{
            .{ .view = color_view, .load_op = .clear, .store_op = .store },
            .{ .view = normal_view, .load_op = .clear, .store_op = .store },
        };
        const pass = encoder.beginRenderPass(.{
            .color_attachments = &colors,
            .color_attachment_count = colors.len,
            .depth_stencil_attachment = &.{ .view = depth_view, .depth_load_op = .clear, .depth_store_op = .discard },
        });
        defer pass.release();
        engine.drawSceneForward(pass, scene, scene.game_objects.items);
        pass.end();
        encoder.copyTextureToBuffer(.{ .texture = color, .origin = .{ .x = 32, .y = 32 } }, .{ .buffer = readback, .layout = .{ .bytes_per_row = 256, .rows_per_image = 1 } }, sample_extent);
        encoder.copyTextureToBuffer(.{ .texture = normal, .origin = .{ .x = 32, .y = 32 } }, .{ .buffer = readback, .layout = .{ .offset = 256, .bytes_per_row = 256, .rows_per_image = 1 } }, sample_extent);
        const commands = encoder.finish(null);
        defer commands.release();
        gctx.submit(&.{commands});
        var mapping: MutationMap = .{};
        readback.mapAsync(.{ .read = true }, 0, 512, MutationMap.callback, &mapping);
        defer {
            readback.unmap();
            while (!mapping.done) gctx.device.tick();
        }
        try @import("world_coordinate_readback.zig").waitForCallback(gctx.device, &mapping.done);
        try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
        const rgba = (readback.getConstMappedRange([4]f16, 0, 1) orelse return error.NoMappedGpuResults)[0];
        const encoded_normal = (readback.getConstMappedRange(u32, 256, 1) orelse return error.NoMappedGpuResults)[0];
        if (alpha < 64) {
            try std.testing.expectEqual([4]f16{ 0, 0, 0, 0 }, rgba);
            try std.testing.expectEqual(@as(u32, 0), encoded_normal);
        } else {
            // The material texture decodes sRGB 64/128/192 before the store.
            for ([3]f32{ 0.0512695, 0.215861, 0.527115 }, rgba[0..3]) |channel, value| {
                try std.testing.expectApproxEqAbs(channel, @as(f32, value), 0.001);
            }
            try std.testing.expectEqual(@as(f16, 1), rgba[3]);
            try std.testing.expectEqual(@as(u32, 3), encoded_normal >> 30);
            const slope = (1024.0 / 65535.0) / (2.0 / 64.0);
            const expected = zmath.normalize3(.{ -slope, 0, 1, 0 });
            inline for (0..3) |axis| {
                const encoded: f32 = @floatFromInt((encoded_normal >> (axis * 10)) & 1023);
                try std.testing.expectApproxEqAbs(expected[axis], encoded * (2.0 / 1023.0) - 1.0, 0.004);
            }
        }
    }
}

fn checkTerrainHeightViews(engine: *Engine, params: Engine.CreateTerrainHeightMapDescriptorParams) !void {
    const Case = struct { format: wgpu.TextureFormat, aspect: wgpu.TextureAspect, accepted: bool = true };
    for ([_]Case{
        .{ .format = .stencil8, .aspect = .all },
        .{ .format = .stencil8, .aspect = .stencil_only },
        .{ .format = .depth24_plus_stencil8, .aspect = .stencil_only },
        .{ .format = .depth24_plus_stencil8, .aspect = .depth_only, .accepted = false },
    }) |case| {
        const gctx = engine.gctx;
        const handle = gctx.createTexture(.{
            .usage = .{ .texture_binding = true, .render_attachment = true },
            .size = .{ .width = 1, .height = 1 },
            .format = case.format,
        });
        defer gctx.destroyResource(handle);
        const view = gctx.createTextureView(handle, .{ .aspect = case.aspect });
        defer gctx.releaseResource(view);
        var options = params;
        options.depth_map_texture = .{ .texture_handle = handle, .texture = gctx.lookupResource(handle).?, .view_handle = view, .view = gctx.lookupResource(view).? };
        if (case.accepted) {
            const model = try engine.createTerrainHeightMapModel(options);
            defer {
                const owned = engine.special_models.pop().?;
                std.debug.assert(owned.terrain == model);
                model.deinit(gctx);
                engine.allocator.destroy(model);
            }
            try std.testing.expectEqual(@as(f32, 255.0 / 65535.0), model.max_height);
            try std.testing.expect(gctx.isResourceValid(model.bind_group.bind_group_handle));
        } else {
            try std.testing.expectError(error.InvalidTerrainHeightFormat, engine.createTerrainHeightMapModel(options));
        }
    }
}

fn checkForwardMeshUniforms(engine: *Engine, unskinned_id: Engine.LoadedModelId, skinned_id: Engine.LoadedModelId) !void {
    const gctx = engine.gctx;
    const scene = try engine.createScene(.{ .size_in_chunks = .{ 8, 8, 8 } });
    defer scene.deinit();
    try scene.addDirectionalLight(@import("light.zig").default_directional_light);
    const GameObject = @import("game_object.zig").GameObject;
    const meshes = [_]*GameObject{
        try scene.addObject(.{ .model_id = unskinned_id, .position = .{ -1, 4, 0 }, .parent = null }),
        try scene.addObject(.{ .model_id = skinned_id, .position = .{ 1, 4, 0 }, .parent = null, .animation_name = "walkLikeMan" }),
    };
    engine.prepareSceneObjects();
    for (meshes) |mesh| try std.testing.expect(objectInPass(engine, 3, mesh));

    const encoder = gctx.device.createCommandEncoder(null);
    defer encoder.release();
    const colors = [_]wgpu.RenderPassColorAttachment{
        .{ .view = engine.first_pass_color_output_texture.view, .load_op = .clear, .store_op = .discard },
        .{ .view = engine.first_pass_normal_output_texture.view, .load_op = .clear, .store_op = .discard },
    };
    const cases = [_][]const *GameObject{ &.{}, &meshes };
    var uniform_bytes: [cases.len]u32 = undefined;
    for (cases, &uniform_bytes) |candidates, *bytes| {
        const pass = encoder.beginRenderPass(.{
            .color_attachments = &colors,
            .color_attachment_count = colors.len,
            .depth_stencil_attachment = &.{ .view = engine.depth_texture.view, .depth_load_op = .clear, .depth_store_op = .discard },
        });
        defer pass.release();
        const start_offset = gctx.uniforms.offset;
        engine.drawSceneForward(pass, scene, candidates);
        bytes.* = gctx.uniforms.offset - start_offset;
        pass.end();
    }
    // Dawn's validation scope also checks the bindings across both mesh pipelines.
    const commands = encoder.finish(null);
    defer commands.release();
    gctx.submit(&.{commands});
    try std.testing.expectEqual(uniform_bytes[0], uniform_bytes[1]);
}

fn checkSceneMutation(engine: *Engine, id: Engine.LoadedModelId) !void {
    const baseline = counts(engine.gctx);
    const model = engine.models_hash.get(id).?;
    {
        const scene = try engine.createScene(.{ .size_in_chunks = .{ 8, 8, 8 } });
        defer scene.deinit();
        engine.active_scene = scene;
        // Light rays across the near objects continue through every slice.
        try scene.addDirectionalLight(.{ .direction = .{ 0, 1, 0, 0 }, .color = .{ 1, 1, 1, 1 }, .intensity = 1 });
        const first = try scene.addObject(.{ .model_id = id, .position = .{ 0, 4, 0 }, .parent = null });
        engine.prepareSceneObjects();
        const uploaded = scene.instance_buffer.buffer[0];
        first.setPosition(.{ 0.125, 4.25, 0.5 });
        for (0..2) |_| {
            const changed = engine.collectSceneObjects();
            try std.testing.expect(changed.first == 0 and changed.end == 1);
            try std.testing.expect(scene.instance_buffer.outdated_indices.isSet(0));
            try std.testing.expectEqualDeep(first.getRenderTransform(scene.camera), scene.instance_buffer.buffer[0]);
            try expectGpuTransformValues(scene, &.{0}, &.{uploaded});
        }
        // Draw calls this same preparation path, which must still upload after
        // a caller has already collected and refreshed the CPU entry.
        first.setPosition(.{ 0.25, 4.5, 0.25 });
        engine.prepareSceneObjects();
        try std.testing.expect(!scene.instance_buffer.outdated_indices.isSet(0));
        try expectGpuTransforms(scene, &.{0});
        const old_buffer = scene.instance_buffer.handle;
        const old_binding = scene.scene_bind_group.bind_group_handle;
        // Grow past both the initial capacity and the previous hardcoded cap.
        for (1..4097) |i| {
            // The camera sees every object and every slice can receive its shadow.
            _ = try scene.addObject(.{ .model_id = id, .position = .{ @as(f64, @floatFromInt(i)) / 32768, 4, 0 }, .parent = null });
        }
        try std.testing.expect(scene.instance_buffer.buffer.len >= 4097);
        try std.testing.expect(!engine.gctx.isResourceValid(old_buffer));
        try std.testing.expect(!engine.gctx.isResourceValid(old_binding));
        try std.testing.expect(engine.gctx.isResourceValid(scene.scene_bind_group.bind_group_handle));
        engine.prepareSceneObjects();
        try std.testing.expectEqual(@as(usize, 4), engine.temp_buffers.visible_objects_lists_chunks.items.len);
        for (engine.temp_buffers.visible_objects_lists_chunks.items) |count| try std.testing.expectEqual(@as(usize, 4097), count);
        // The first transform is clean: growing storage must preserve it anyway.
        try expectGpuTransforms(scene, &.{ 0, 4096 });
        const last = scene.game_objects.items[4096];
        const removed = scene.game_objects.items[2048];
        try scene.removeObject(removed);
        first.setPosition(.{ 0.25, 4.5, 0.125 });
        const replacement = try scene.addObject(.{ .model_id = id, .position = .{ -0.25, 5, 0.25 }, .parent = null });
        try std.testing.expectEqual(@as(u32, 2048), replacement.instance_index.?);
        engine.prepareSceneObjects();
        try expectGpuTransforms(scene, &.{ 0, 2048, 4096 });
        try std.testing.expectEqual(@as(usize, 4097), scene.space_tree.objects.items.len);

        // A dirty off-camera caster must still reach the instance buffer before
        // its shadow pass. Find one against the fitted real model bounds.
        const View = @import("chunk_visibility.zig").View;
        const camera_view = View.init(scene.layout, scene.camera.chunk, scene.camera.clip_from_world_chunked);
        var shadow_only = false;
        search: for (1..10) |height| {
            for (0..9) |x| {
                first.setPosition(.{ (@as(f64, @floatFromInt(x)) - 4) * 20, 20, @as(f64, @floatFromInt(height)) * 20 });
                if (first.visibleInView(&camera_view, .camera)) continue;
                for (scene.directional_light.?.cascades) |cascade| {
                    const view = cascade.casterView(scene.layout);
                    if (first.visibleInView(&view, .shadow)) {
                        shadow_only = true;
                        break :search;
                    }
                }
            }
        }
        try std.testing.expect(shadow_only);
        engine.prepareSceneObjects();
        try std.testing.expect(!objectInPass(engine, 3, first));
        try std.testing.expect(objectInPass(engine, 0, first) or objectInPass(engine, 1, first) or objectInPass(engine, 2, first));
        try std.testing.expect(!scene.instance_buffer.outdated_indices.isSet(0));
        try expectGpuTransforms(scene, &.{0});

        // A fully culled dirty entry stays pending and uploads the latest
        // transform once visible again, including a reused instance slot.
        const previous = scene.instance_buffer.buffer[replacement.instance_index.?];
        replacement.setPosition(.{ 0, 1000000, 1000000 });
        first.setPosition(first.position + @Vector(3, f64){ 0, 0, 0.125 });
        last.setPosition(.{ 0.125, 4.5, 0.125 });
        const spanning = engine.collectSceneObjects();
        try std.testing.expect(spanning.first < replacement.instance_index.? and spanning.end > replacement.instance_index.?);
        engine.prepareSceneObjects();
        try std.testing.expect(scene.instance_buffer.outdated_indices.isSet(replacement.instance_index.?));
        try std.testing.expectEqualDeep(previous, scene.instance_buffer.buffer[replacement.instance_index.?]);
        replacement.setPosition(.{ 0.125, 4.25, 0.25 });
        _ = engine.collectSceneObjects();
        try std.testing.expect(scene.instance_buffer.outdated_indices.isSet(replacement.instance_index.?));
        try expectGpuTransformValues(scene, &.{2048}, &.{previous});
        engine.prepareSceneObjects();
        try std.testing.expect(objectInPass(engine, 3, replacement));
        try std.testing.expect(!scene.instance_buffer.outdated_indices.isSet(replacement.instance_index.?));
        try expectGpuTransforms(scene, &.{2048});

        // Failed animation construction rolls back hierarchy, visibility and slot state.
        const group = try scene.addGroup();
        const before_failure = counts(engine.gctx);
        try std.testing.expectError(error.AnimationNotLoaded, scene.addObject(.{
            .model_id = id,
            .position = .{ 0, 0, 0 },
            .parent = group,
            .animation_name = "missing-scene-mutation-animation",
        }));
        try std.testing.expectEqual(@as(usize, 0), group.children.items.len);
        try std.testing.expectEqual(@as(usize, 4097), scene.game_objects.items.len);
        try std.testing.expectEqual(@as(usize, 4097), scene.space_tree.objects.items.len);
        try std.testing.expectEqualDeep(before_failure, counts(engine.gctx));
        const child = try group.addGroup();
        _ = try scene.addObject(.{ .model_id = id, .position = .{ 0, 0, 0 }, .parent = child, .animation_name = "walkLikeMan" });
        try scene.removeGroup(group);
        try std.testing.expectEqualDeep(before_failure, counts(engine.gctx));
        try std.testing.expectEqual(@as(usize, 0), scene.groups.items.len);
        try std.testing.expect(engine.gctx.isResourceValid(model.model_descriptor.position.handle));
    }
    try std.testing.expectEqualDeep(baseline, counts(engine.gctx));
}

fn objectInPass(engine: *const Engine, pass: usize, object: *const @import("game_object.zig").GameObject) bool {
    const buffers = &engine.temp_buffers;
    var start: usize = 0;
    for (buffers.visible_objects_lists_chunks.items[0..pass]) |count| start += count;
    const entries = buffers.visible_objects_lists.items[start .. start + buffers.visible_objects_lists_chunks.items[pass]];
    return std.mem.indexOfScalar(*@import("game_object.zig").GameObject, entries, @constCast(object)) != null;
}

/// Inject failures into both scene storage and the engine's draw scratch lists.
/// Every failed addition must preserve the already live hierarchy and instances.
fn checkMutationFailures(allocator: std.mem.Allocator, engine: *Engine, id: Engine.LoadedModelId) !void {
    const baseline = counts(engine.gctx);
    defer std.debug.assert(std.meta.eql(baseline, counts(engine.gctx)));
    const saved_allocator = engine.allocator;
    const saved_buffers = engine.temp_buffers;
    engine.allocator = allocator;
    engine.temp_buffers = .{
        .visible_objects_lists = .empty,
        .visible_objects_lists_chunks = .empty,
        .regular_objects = .empty,
        .skinned_objects = .empty,
        .wireframe_objects = .empty,
        .rest_objects = .empty,
    };
    defer {
        inline for (.{ "visible_objects_lists", "visible_objects_lists_chunks", "regular_objects", "skinned_objects", "wireframe_objects", "rest_objects" }) |name| {
            @field(engine.temp_buffers, name).deinit(allocator);
        }
        engine.temp_buffers = saved_buffers;
        engine.allocator = saved_allocator;
    }
    const scene = try Scene.init(engine, allocator, .{ .size_in_chunks = .{ 8, 8, 8 } });
    defer scene.deinit();
    const group = try scene.addGroup();
    const child = try group.addGroup();
    for (0..65) |i| {
        const handles = counts(engine.gctx);
        _ = scene.addObject(.{
            .model_id = id,
            .position = .{ @floatFromInt(i), 0, 0 },
            .parent = child,
            .animation_name = if (i == 0) "walkLikeMan" else null,
        }) catch |err| {
            try std.testing.expectEqual(i, scene.game_objects.items.len);
            try std.testing.expectEqual(i, scene.space_tree.objects.items.len);
            try std.testing.expectEqual(i, child.children.items.len);
            try std.testing.expectEqual(i, scene.instance_buffer.next_index - scene.instance_buffer.free_indices.items.len);
            try std.testing.expectEqualDeep(handles, counts(engine.gctx));
            return err;
        };
    }
    try scene.removeGroup(group);
    try std.testing.expectEqual(@as(usize, 0), scene.game_objects.items.len);
    try std.testing.expectEqual(@as(usize, 0), scene.groups.items.len);
    const reused = try scene.addObject(.{ .model_id = id, .position = .{ 0, 0, 0 }, .parent = null });
    try std.testing.expect(reused.instance_index.? < 65);
}

const MutationMap = struct {
    done: bool = false,
    status: wgpu.BufferMapAsyncStatus = .unknown,

    fn callback(status: wgpu.BufferMapAsyncStatus, userdata: ?*anyopaque) callconv(.c) void {
        const self: *MutationMap = @ptrCast(@alignCast(userdata));
        self.status = status;
        self.done = true;
    }
};

fn expectGpuTransforms(scene: *Scene, indices: []const u32) !void {
    try expectGpuTransformValues(scene, indices, null);
}

fn expectGpuTransformValues(scene: *Scene, indices: []const u32, expected: ?[]const @import("scene.zig").GPU_InstanceBufferEntry) !void {
    const GPU_Entry = @import("scene.zig").GPU_InstanceBufferEntry;
    const device = scene.engine.gctx.device;
    const size = indices.len * @sizeOf(GPU_Entry);
    const readback = device.createBuffer(.{ .usage = .{ .copy_dst = true, .map_read = true }, .size = size });
    defer readback.release();
    const encoder = device.createCommandEncoder(null);
    defer encoder.release();
    for (indices, 0..) |index, i| {
        encoder.copyBufferToBuffer(scene.instance_buffer.gpu_buffer, @as(usize, index) * @sizeOf(GPU_Entry), readback, i * @sizeOf(GPU_Entry), @sizeOf(GPU_Entry));
    }
    const commands = encoder.finish(null);
    defer commands.release();
    scene.engine.gctx.queue.submit(&.{commands});
    var mapping: MutationMap = .{};
    readback.mapAsync(.{ .read = true }, 0, size, MutationMap.callback, &mapping);
    // Keep callback state alive after cancellation as well as successful mapping.
    defer {
        readback.unmap();
        while (!mapping.done) device.tick();
    }
    try @import("world_coordinate_readback.zig").waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    const results = readback.getConstMappedRange(GPU_Entry, 0, indices.len) orelse return error.NoMappedGpuResults;
    for (indices, results, 0..) |index, entry, i| {
        try std.testing.expectEqualDeep(if (expected) |values| values[i] else scene.instance_buffer.buffer[index], entry);
    }
}

fn checkSceneFailures(allocator: std.mem.Allocator, engine: *Engine) !void {
    const baseline = counts(engine.gctx);
    defer std.debug.assert(std.meta.eql(baseline, counts(engine.gctx)));
    const live_scenes = engine.live_scene_count;
    defer std.debug.assert(engine.live_scene_count == live_scenes);
    const scene = try Scene.init(engine, allocator, .{ .size_in_chunks = .{ 8, 8, 8 } });
    defer scene.deinit();
    try std.testing.expect(scene.directional_light == null);
    try scene.addDirectionalLight(.{ .direction = .{ 0.5, 0.5, -1, 0 }, .color = .{ 1, 1, 1, 1 }, .intensity = 1 });
    _ = try scene.addGroup();
}

fn releaseModels(engine: *Engine) void {
    var it = engine.models_hash.valueIterator();
    while (it.next()) |model| {
        model.*.deinit(engine.gctx);
        engine.allocator.destroy(model.*);
    }
    engine.models_hash.deinit();
    for (engine.special_models.items) |model| switch (model) {
        inline else => |pointer| {
            pointer.deinit(engine.gctx);
            engine.allocator.destroy(pointer);
        },
    };
    engine.special_models.deinit(engine.allocator);
}

const ModelKind = enum { wireframe, terrain, primitive, window_box, skybox, cubemap, regular, animated };

fn checkModelFailures(allocator: std.mem.Allocator, engine: *Engine, params: Engine.CreateTerrainHeightMapDescriptorParams, loader: *const GltfLoader, kind: ModelKind) !void {
    const baseline = counts(engine.gctx);
    defer std.debug.assert(std.meta.eql(baseline, counts(engine.gctx)));
    var scratch = engine.*;
    scratch.allocator = allocator;
    scratch.models_hash = .init(allocator);
    scratch.special_models = .empty;
    defer releaseModels(&scratch);
    switch (kind) {
        .wireframe => _ = try scratch.loadCubeWireframeModel(),
        .terrain => _ = try scratch.createTerrainHeightMapModel(params),
        .primitive => {
            var geometry = try @import("shape_generation/quad.zig").initCenteredQuad(allocator);
            defer geometry.deinit(allocator);
            _ = try scratch.loadPrimitive(geometry);
        },
        .window_box => _ = try scratch.loadWindowBoxModel("window-block/wb-texture.png"),
        .skybox => _ = try scratch.loadSkyBoxModel("skybox/cubemaps_skybox.png"),
        .cubemap => _ = try scratch.loadSkyBoxCubemapModel(.{
            "skybox/skybox/right.jpg",  "skybox/skybox/left.jpg",  "skybox/skybox/top.jpg",
            "skybox/skybox/bottom.jpg", "skybox/skybox/front.jpg", "skybox/skybox/back.jpg",
        }),
        .regular, .animated => _ = try scratch.loadModel(loader, loader.findFirstObjectWithMesh().?, .{
            .animations = if (kind == .animated) &.{"walkLikeMan"} else &.{},
        }),
    }
}

fn fakeTime() f64 {
    return 1;
}

fn allMapped(gctx: *zgpu.GraphicsContext) bool {
    for (gctx.uniforms.stage.buffers[0..gctx.uniforms.stage.num]) |buffer| if (buffer.slice == null) return false;
    return true;
}

fn checkBorrowedFallbackAndLoadErrors(engine: *Engine) !void {
    const allocator = std.testing.allocator;
    const loader = try engine.initLoader("man/man.gltf");
    defer loader.deinit();
    const object = loader.findFirstObjectWithMesh().?;
    const baseline = counts(engine.gctx);
    try std.testing.expectError(error.AnimationNotFound, engine.loadModel(&loader, object, .{ .animations = &.{"missing-lifetime-test-animation"} }));
    try std.testing.expectEqualDeep(baseline, counts(engine.gctx));
    try std.testing.expectError(error.ImageInitFailed, engine.loadSkyBoxCubemapModel(.{
        "skybox/skybox/right.jpg",  "skybox/skybox/left.jpg",  "skybox/skybox/top.jpg",
        "skybox/skybox/bottom.jpg", "skybox/skybox/front.jpg", "missing-lifetime-test-image.jpg",
    }));
    try std.testing.expectEqualDeep(baseline, counts(engine.gctx));

    // Reuse the real mesh with its material texture removed, forcing a borrowed fallback.
    var wrapper = loader.gltf_wrapper.*;
    const materials = try allocator.dupe(@TypeOf(wrapper.gltf_root.materials[0]), wrapper.gltf_root.materials);
    defer allocator.free(materials);
    for (materials) |*material| material.pbrMetallicRoughness.baseColorTexture = null;
    wrapper.gltf_root.materials = materials;
    var fallback_loader = loader;
    fallback_loader.gltf_wrapper = &wrapper;
    {
        var scratch = engine.*;
        scratch.models_hash = .init(allocator);
        scratch.special_models = .empty;
        defer releaseModels(&scratch);
        const id = try scratch.loadModel(&fallback_loader, object, .{});
        const model = scratch.models_hash.get(id).?;
        try std.testing.expect(!model.model_descriptor.owns_color_texture);
        try std.testing.expectEqual(engine.uv_test_texture.texture_handle, model.model_descriptor.color_texture.texture_handle);
    }
    try std.testing.expect(engine.gctx.isResourceValid(engine.uv_test_texture.texture_handle));
    try std.testing.expectEqualDeep(baseline, counts(engine.gctx));
}
