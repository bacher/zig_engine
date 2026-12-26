//! Read production final composite output from a BGRA8 SDR attachment.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zstbi = @import("zstbi");
const load = @import("load_texture.zig");
const callbacks = @import("world_coordinate_readback.zig");
const GPU_FinalPassUniform = @import("bind_group_layouts/final_pass.zig").GPU_FinalPassUniform;
const GPU_PostEffectShaderRuntimeSettings = @import("bind_group_layouts/_types.zig").GPU_PostEffectShaderRuntimeSettings;

const Pixel = [4]u8;
const pixel_extent: wgpu.Extent3D = .{ .width = 1, .height = 1 };
const offset_alignment = 256;

pub fn check(device: wgpu.Device, mapping: *callbacks.MapResponse) !void {
    const allocator = std.testing.allocator;
    var gctx: zgpu.GraphicsContext = undefined;
    gctx.device = device;
    gctx.queue = device.getQueue();
    defer gctx.queue.release();
    const pools = .{ "texture_pool", "texture_view_pool" };
    inline for (pools) |name| @field(gctx, name) = .{ .pool = try @TypeOf(@field(gctx, name).pool).initCapacity(allocator, 16) };
    defer inline for (pools) |name| @field(gctx, name).pool.deinit();

    const albedo_samples = [_][4]f16{
        .{ 0.18, 0.003, 1.5, 0.4 }, // Unlit color and source alpha.
        .{ 0.18, 0.27, 0.45, 1 },
        .{ 0.18, 0.27, 0.45, 0.4 },
        .{ 0.18, 0.27, 0.45, 0 },
        .{ 4, 1.5, 0.3, 1 },
    };
    const color_format = @import("pipelines/_first_pass_color_targets.zig").COLOR_OUTPUT_FORMAT;
    const color = makeSampleArray(device, gctx.queue, color_format, [4]f16, &albedo_samples);
    defer color.release();
    const color_views = makeLayerViews(color, albedo_samples.len);
    defer for (color_views) |view| view.release();

    // Display color, lit +Z, lit -Z, lit +X, and unlit scene color.
    const normals = [_]u32{
        0,
        512 | 512 << 10 | 1023 << 20 | 3 << 30,
        512 | 512 << 10 | 3 << 30,
        1023 | 512 << 10 | 512 << 20 | 3 << 30,
        1 << 30,
    };
    const normal = makeSampleArray(device, gctx.queue, .rgb10_a2_unorm, u32, &normals);
    defer normal.release();
    const normal_views = makeLayerViews(normal, normals.len);
    defer for (normal_views) |view| view.release();

    const occlusion_extent: wgpu.Extent3D = .{ .width = 3, .height = 3 };
    const occlusion = device.createTexture(.{ .size = occlusion_extent, .format = .r16_float, .usage = .{ .texture_binding = true, .copy_dst = true } });
    defer occlusion.release();
    const occlusion_view = occlusion.createView(.{});
    defer occlusion_view.release();
    gctx.queue.writeTexture(.{ .texture = occlusion }, .{ .bytes_per_row = 6, .rows_per_image = 3 }, occlusion_extent, f16, &.{ 0, 0, 0, 0, 0.5, 0, 0, 0, 0 });

    // Each one-pixel mip must average its face's RGB in linear light and
    // alpha without any transfer function. Faces differ in alpha.
    var faces: [6]zstbi.Image = undefined;
    var face_pixels: [6][4]Pixel = undefined;
    for (&faces, &face_pixels, 0..) |*face, *pixels, i| {
        const low: u8 = @intCast(i * 20);
        pixels.* = .{ .{ 0, 0, 0, low }, .{ 255, 255, 255, low + 100 }, .{ 255, 255, 255, low + 100 }, .{ 0, 0, 0, low } };
        face.* = .{ .width = 2, .height = 2, .num_components = 4, .bytes_per_component = 1, .bytes_per_row = 8, .is_hdr = false, .data = std.mem.asBytes(pixels) };
    }
    const cube = try load.loadCubeTextureIntoGpu(&gctx, allocator, faces, .{ .srgb = true, .generate_mipmaps = true });
    defer cube.deinit(&gctx);
    try std.testing.expectEqual(wgpu.TextureFormat.rgba8_unorm_srgb, gctx.lookupResourceInfo(cube.texture_handle).?.format);

    var pixel: Pixel = .{ 128, 64, 32, 90 };
    const image = zstbi.Image{ .width = 1, .height = 1, .num_components = 4, .bytes_per_component = 1, .bytes_per_row = 4, .is_hdr = false, .data = &pixel };
    const color_image = try load.loadTextureIntoGpu(&gctx, allocator, image, .{ .srgb = true });
    defer color_image.deinit(&gctx);
    const data_image = try load.loadTextureIntoGpu(&gctx, allocator, image, .{});
    defer data_image.deinit(&gctx);
    const mip_image = try load.loadTextureIntoGpu(&gctx, allocator, faces[0], .{ .srgb = true, .generate_mipmaps = true });
    defer mip_image.deinit(&gctx);
    const mip_view = mip_image.texture.createView(.{ .base_mip_level = 1, .mip_level_count = 1 });
    defer mip_view.release();

    const sampler = device.createSampler(.{});
    defer sampler.release();
    const vs = zgpu.createWgslShaderModule(device, @embedFile("shaders/quad/vs.wgsl"), "final vertex");
    defer vs.release();
    const fs = zgpu.createWgslShaderModule(device, @import("pipelines/screen_quad_pipeline.zig").fragment_source, "final fragment");
    defer fs.release();
    const format = zgpu.GraphicsContext.swapchain_format;
    const pipeline = device.createRenderPipeline(.{
        .vertex = .{ .module = vs, .entry_point = "main" },
        .fragment = &.{ .module = fs, .entry_point = "main", .target_count = 1, .targets = &.{.{ .format = format }} },
    });
    defer pipeline.release();
    const layout = pipeline.getBindGroupLayout(0);
    defer layout.release();
    const output = device.createTexture(.{ .size = pixel_extent, .format = format, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer output.release();
    const output_view = output.createView(.{});
    defer output_view.release();
    const Probe = struct {
        color_index: usize = 1,
        normal_index: usize = 1,
        settings: GPU_PostEffectShaderRuntimeSettings = .{ .ssao_enabled = false },
        exposure_ev: f32 = 0,
        ssao_strength: f32 = 1,
        expected: Pixel,
    };
    // Expected BGRA values from the hemisphere and diffuse equations followed
    // by the reference PBR Neutral curve and the sRGB transfer function.
    const probes = [_]Probe{
        .{ .expected = .{ 198, 163, 139, 255 } },
        .{ .settings = .{ .ssao_blur_enabled = false }, .expected = .{ 176, 148, 129, 255 } },
        .{ .settings = .{ .ssao_blur_enabled = false, .lighting_view = .ambient_occlusion }, .expected = .{ 128, 128, 128, 255 } },
        .{ .settings = .{}, .expected = .{ 156, 136, 122, 255 } },
        .{ .settings = .{ .lighting_view = .ambient_occlusion }, .expected = .{ 32, 32, 32, 255 } },
        .{ .color_index = 2, .expected = .{ 163, 124, 98, 255 } },
        .{ .color_index = 3, .expected = .{ 132, 87, 50, 255 } },
        .{ .normal_index = 2, .expected = .{ 92, 56, 22, 255 } },
        .{ .normal_index = 3, .expected = .{ 114, 72, 37, 255 } },
        .{ .color_index = 4, .expected = .{ 184, 208, 254, 255 } },
        .{ .color_index = 4, .exposure_ev = 1, .expected = .{ 213, 226, 254, 255 } },
        .{ .exposure_ev = -1, .expected = .{ 140, 112, 93, 255 } },
        .{ .color_index = 0, .normal_index = 0, .exposure_ev = 1, .expected = .{ 255, 10, 118, 102 } },
        .{ .color_index = 0, .normal_index = 4, .expected = .{ 248, 76, 116, 102 } },
        .{ .color_index = 0, .normal_index = 4, .exposure_ev = 1, .expected = .{ 252, 131, 152, 102 } },
        .{ .settings = .{ .ssao_blur_enabled = false }, .ssao_strength = 0.5, .expected = .{ 188, 156, 134, 255 } },
        .{ .settings = .{ .ssao_blur_enabled = false, .lighting_view = .ambient_occlusion }, .ssao_strength = 0.5, .expected = .{ 191, 191, 191, 255 } },
        .{ .settings = .{ .ssao_enabled = false, .lighting_view = .ambient_occlusion }, .expected = .{ 255, 255, 255, 255 } },
        .{ .settings = .{ .lighting_view = .albedo, .tone_mapper = .agx }, .exposure_ev = 2, .expected = .{ 179, 142, 118, 255 } },
        .{ .settings = .{ .lighting_view = .normal }, .expected = .{ 255, 128, 128, 255 } },
        .{ .normal_index = 4, .settings = .{ .lighting_view = .normal }, .expected = .{ 0, 0, 0, 255 } },
        .{ .color_index = 2, .settings = .{ .lighting_view = .shadow_visibility }, .expected = .{ 102, 102, 102, 255 } },
        .{ .color_index = 2, .settings = .{ .lighting_view = .direct }, .expected = .{ 87, 74, 63, 255 } },
        .{ .color_index = 3, .settings = .{ .lighting_view = .direct }, .expected = .{ 0, 0, 0, 255 } },
        .{ .settings = .{ .ssao_blur_enabled = false, .lighting_view = .ambient }, .expected = .{ 92, 56, 22, 255 } },
        .{ .settings = .{ .ssao_blur_enabled = false, .lighting_view = .ambient }, .ssao_strength = 3, .expected = .{ 0, 0, 0, 255 } },
        .{ .settings = .{ .ssao_enabled = false, .tone_mapper = .agx }, .exposure_ev = 1, .expected = .{ 209, 194, 183, 255 } },
        .{ .settings = .{ .ssao_enabled = false, .tone_mapper = .aces }, .exposure_ev = 1, .expected = .{ 236, 225, 214, 255 } },
        .{ .color_index = 0, .normal_index = 0, .settings = .{ .tone_mapper = .aces }, .expected = .{ 255, 10, 118, 102 } },
        .{ .color_index = 0, .normal_index = 4, .settings = .{ .tone_mapper = .agx }, .expected = .{ 225, 100, 144, 102 } },
    };
    const frame_count = probes.len + 3 + faces.len;
    const bytes = frame_count * offset_alignment;
    const readback = device.createBuffer(.{ .size = bytes, .usage = .{ .copy_dst = true, .map_read = true } });
    defer readback.release();
    const uniforms = device.createBuffer(.{ .size = bytes, .usage = .{ .uniform = true, .copy_dst = true } });
    defer uniforms.release();

    var views: [frame_count]wgpu.TextureView = undefined;
    for (views[0..probes.len], probes) |*view, probe| view.* = color_views[probe.color_index];
    views[probes.len] = color_image.view;
    views[probes.len + 1] = data_image.view;
    views[probes.len + 2] = mip_view;
    const cube_views = views[probes.len + 3 ..];
    for (cube_views, 0..) |*view, i| {
        view.* = cube.texture.createView(.{
            .dimension = .tvdim_2d,
            .base_mip_level = 1,
            .mip_level_count = 1,
            .base_array_layer = @intCast(i),
            .array_layer_count = 1,
        });
    }
    defer for (cube_views) |view| view.release();

    const encoder = device.createCommandEncoder(null);
    defer encoder.release();
    for (views, 0..) |view, i| {
        const offset = i * offset_alignment;
        const probe: Probe = if (i < probes.len) probes[i] else .{ .normal_index = 0, .expected = undefined };
        const uniform: GPU_FinalPassUniform = .{
            .settings = probe.settings,
            .exposure_ev = probe.exposure_ev,
            .ssao_strength = probe.ssao_strength,
            .sun_color = .{ 1, 0.8, 0.6 },
            .sun_intensity = 1.25,
            .ambient_sky = .{ 0.4, 0.5, 0.6 },
            .ambient_ground = .{ 0.2, 0.25, 0.3 },
        };
        gctx.queue.writeBuffer(uniforms, offset, GPU_FinalPassUniform, &.{uniform});
        const entries = [_]wgpu.BindGroupEntry{
            .{ .binding = 0, .texture_view = view, .size = 0 },
            .{ .binding = 1, .texture_view = normal_views[probe.normal_index], .size = 0 },
            .{ .binding = 2, .texture_view = occlusion_view, .size = 0 },
            .{ .binding = 3, .sampler = sampler, .size = 0 },
            .{ .binding = 4, .buffer = uniforms, .offset = offset, .size = @sizeOf(GPU_FinalPassUniform) },
        };
        const bindings = device.createBindGroup(.{ .layout = layout, .entries = &entries, .entry_count = entries.len });
        defer bindings.release();
        const pass = encoder.beginRenderPass(.{ .color_attachment_count = 1, .color_attachments = &.{.{ .view = output_view, .load_op = .clear, .store_op = .store }} });
        defer pass.release();
        pass.setPipeline(pipeline);
        pass.setBindGroup(0, bindings, null);
        pass.draw(6, 1, 0, 0);
        pass.end();
        encoder.copyTextureToBuffer(.{ .texture = output }, .{ .buffer = readback, .layout = .{ .offset = offset, .bytes_per_row = offset_alignment, .rows_per_image = 1 } }, pixel_extent);
    }
    const commands = encoder.finish(null);
    defer commands.release();
    gctx.queue.submit(&.{commands});
    readback.mapAsync(.{ .read = true }, 0, bytes, callbacks.MapResponse.callback, mapping);
    defer readback.unmap();
    try callbacks.waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    const result = readback.getConstMappedRange(u8, 0, bytes) orelse return error.NoMappedGpuResults;
    for (0..frame_count) |i| {
        const expected: Pixel = if (i < probes.len) probes[i].expected else switch (i - probes.len) {
            0 => .{ 32, 64, 128, 90 },
            1 => .{ 99, 137, 188, 90 },
            2 => .{ 188, 188, 188, 50 },
            else => |face| .{ 188, 188, 188, @intCast((face - 3) * 20 + 50) },
        };
        const actual = result[i * offset_alignment ..][0..4];
        errdefer std.debug.print("Composite sample {d}: expected {any}, got {any}\n", .{ i, expected, actual });
        for (expected, actual) |want, got| try std.testing.expect(@abs(@as(i16, want) - got) <= 1);
    }
}

fn makeSampleArray(device: wgpu.Device, queue: wgpu.Queue, format: wgpu.TextureFormat, comptime Sample: type, samples: []const Sample) wgpu.Texture {
    const extent: wgpu.Extent3D = .{ .width = 1, .height = 1, .depth_or_array_layers = @intCast(samples.len) };
    const texture = device.createTexture(.{ .size = extent, .format = format, .usage = .{ .texture_binding = true, .copy_dst = true } });
    queue.writeTexture(.{ .texture = texture }, .{ .bytes_per_row = @sizeOf(Sample), .rows_per_image = 1 }, extent, Sample, samples);
    return texture;
}

fn makeLayerViews(texture: wgpu.Texture, comptime count: usize) [count]wgpu.TextureView {
    var views: [count]wgpu.TextureView = undefined;
    for (&views, 0..) |*view, i| {
        view.* = texture.createView(.{ .dimension = .tvdim_2d, .base_array_layer = @intCast(i), .array_layer_count = 1 });
    }
    return views;
}
