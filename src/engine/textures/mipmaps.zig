const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

const fragment_source =
    \\@group(0) @binding(0) var source: texture_2d<f32>;
    \\@group(0) @binding(1) var source_sampler: sampler;
    \\@fragment fn main(@location(0) uv: vec2f) -> @location(0) vec4f {
    \\    return textureSampleLevel(source, source_sampler, uv, 0.0);
    \\}
;

pub const Method = enum { render, storage };

pub fn selectMethod(format: wgpu.TextureFormat, render_attachment: bool) !Method {
    const supports_render_mips = switch (format) {
        .r8_unorm,
        .rg8_unorm,
        .rgba8_unorm,
        .rgba8_unorm_srgb,
        .bgra8_unorm,
        .bgra8_unorm_srgb,
        .r16_float,
        .rg16_float,
        .rgba16_float,
        => true,
        else => false,
    };
    if (supports_render_mips and render_attachment) return .render;
    // These float-sampled formats have storage shaders in the pinned zgpu.
    return switch (format) {
        .rgba8_unorm, .rgba8_snorm, .rgba16_float, .rgba32_float => .storage,
        else => if (supports_render_mips) error.MipmapsRequireRenderAttachment else error.UnsupportedMipmapFormat,
    };
}

pub fn validateStorageSize(size: wgpu.Extent3D) !void {
    // zgpu's storage downsampler uses a fixed 1024x1024 scratch texture.
    if (size.width != size.height or size.width > 2048 or !std.math.isPowerOfTwo(size.width))
        return error.UnsupportedStorageMipmapSize;
}

pub fn renderLevels(gctx: *zgpu.GraphicsContext, info: zgpu.TextureInfo) !void {
    const texture = info.gpuobj orelse return error.TextureIsNoAvailable;
    const device = gctx.device;
    const vs = zgpu.createWgslShaderModule(device, @embedFile("../shaders/quad/vs.wgsl"), "mipmap vertex");
    defer vs.release();
    const fs = zgpu.createWgslShaderModule(device, fragment_source, "mipmap fragment");
    defer fs.release();
    const pipeline = device.createRenderPipeline(.{
        .vertex = .{ .module = vs, .entry_point = "main" },
        .fragment = &.{
            .module = fs,
            .entry_point = "main",
            .target_count = 1,
            .targets = &.{.{ .format = info.format }},
        },
    });
    defer pipeline.release();
    const layout = pipeline.getBindGroupLayout(0);
    defer layout.release();
    const sampler = device.createSampler(.{ .min_filter = .linear, .mag_filter = .linear });
    defer sampler.release();
    const encoder = device.createCommandEncoder(null);
    defer encoder.release();

    // An sRGB view decodes the source before filtering and encodes the destination.
    // Render each cube face separately using nonoverlapping single-level 2D views.
    for (0..info.size.depth_or_array_layers) |layer| {
        for (1..info.mip_level_count) |level| {
            var view_desc = wgpu.TextureViewDescriptor{
                .dimension = .tvdim_2d,
                .base_array_layer = @intCast(layer),
                .array_layer_count = 1,
                .base_mip_level = @intCast(level - 1),
                .mip_level_count = 1,
            };
            const source = texture.createView(view_desc);
            defer source.release();
            view_desc.base_mip_level += 1;
            const destination = texture.createView(view_desc);
            defer destination.release();
            const bind_group = device.createBindGroup(.{
                .layout = layout,
                .entry_count = 2,
                .entries = &.{
                    .{ .binding = 0, .texture_view = source, .size = 0 },
                    .{ .binding = 1, .sampler = sampler, .size = 0 },
                },
            });
            defer bind_group.release();
            const pass = encoder.beginRenderPass(.{
                .color_attachment_count = 1,
                .color_attachments = &.{.{
                    .view = destination,
                    .load_op = .clear,
                    .store_op = .store,
                }},
            });
            defer pass.release();
            pass.setPipeline(pipeline);
            pass.setBindGroup(0, bind_group, null);
            pass.draw(6, 1, 0, 0);
            pass.end();
        }
    }
    const commands = encoder.finish(null);
    defer commands.release();
    // Mipmap passes have no staged uniforms.
    gctx.queue.submit(&.{commands});
}
