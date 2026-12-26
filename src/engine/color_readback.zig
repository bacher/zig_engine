//! Read production final composite output from a BGRA8 SDR attachment.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zstbi = @import("zstbi");
const load = @import("load_texture.zig");
const callbacks = @import("world_coordinate_readback.zig");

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

    const color = device.createTexture(.{ .size = pixel_extent, .format = @import("pipelines/_first_pass_color_targets.zig").COLOR_OUTPUT_FORMAT, .usage = .{ .texture_binding = true, .copy_dst = true } });
    defer color.release();
    const color_view = color.createView(.{});
    defer color_view.release();
    gctx.queue.writeTexture(.{ .texture = color }, .{ .bytes_per_row = 8, .rows_per_image = 1 }, pixel_extent, [4]f16, &.{.{ 0.18, 0.003, 1.5, 0.4 }});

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
    const ao_flags = [_]u32{ 0, 1, 3, 5, 7 };
    // Expected outputs in BGRA order.
    const expected_ao = [ao_flags.len]Pixel{ .{ 255, 10, 118, 102 }, .{ 225, 5, 85, 102 }, .{ 128, 128, 128, 255 }, .{ 120, 1, 41, 102 }, .{ 32, 32, 32, 255 } };
    const frame_count = ao_flags.len + 3 + faces.len;
    const bytes = frame_count * offset_alignment;
    const readback = device.createBuffer(.{ .size = bytes, .usage = .{ .copy_dst = true, .map_read = true } });
    defer readback.release();
    const uniforms = device.createBuffer(.{ .size = bytes, .usage = .{ .uniform = true, .copy_dst = true } });
    defer uniforms.release();
    const texel_size = device.createBuffer(.{ .size = 8, .usage = .{ .uniform = true, .copy_dst = true } });
    defer texel_size.release();
    gctx.queue.writeBuffer(texel_size, 0, [2]f32, &.{.{ 1.0 / 3.0, 1.0 / 3.0 }});

    var views: [frame_count]wgpu.TextureView = undefined;
    @memset(views[0..ao_flags.len], color_view);
    views[ao_flags.len] = color_image.view;
    views[ao_flags.len + 1] = data_image.view;
    views[ao_flags.len + 2] = mip_view;
    const cube_views = views[ao_flags.len + 3 ..];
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
        gctx.queue.writeBuffer(uniforms, offset, u32, &.{if (i < ao_flags.len) ao_flags[i] else 0});
        const entries = [_]wgpu.BindGroupEntry{
            .{ .binding = 1, .texture_view = view, .size = 0 },
            .{ .binding = 3, .sampler = sampler, .size = 0 },
            .{ .binding = 7, .buffer = uniforms, .offset = offset, .size = 4 },
            .{ .binding = 8, .texture_view = occlusion_view, .size = 0 },
            .{ .binding = 9, .buffer = texel_size, .size = 8 },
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
        const expected: Pixel = if (i < expected_ao.len) expected_ao[i] else switch (i - expected_ao.len) {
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
