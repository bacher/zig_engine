const std = @import("std");

const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zstbi = @import("zstbi");

const TextureDescriptor = @import("./types.zig").TextureDescriptor;
const mipmaps = @import("textures/mipmaps.zig");

pub const LoadTextureOptions = struct {
    generate_mipmaps: bool = false,
    format: ?wgpu.TextureFormat = null,
    srgb: bool = false,
};

fn imageFormat(image: zstbi.Image, options: LoadTextureOptions) !wgpu.TextureFormat {
    if (options.format) |format| return format;
    if (options.srgb and !image.is_hdr) {
        if (image.num_components != 4 or image.bytes_per_component != 1) return error.ExpectedRgba8ColorImage;
        return .rgba8_unorm_srgb;
    }
    return zgpu.imageInfoToTextureFormat(image.num_components, image.bytes_per_component, image.is_hdr);
}

fn createTexture(
    gctx: *zgpu.GraphicsContext,
    format: wgpu.TextureFormat,
    size: wgpu.Extent3D,
    generate_mipmaps: bool,
) !zgpu.TextureHandle {
    const level_count = if (generate_mipmaps)
        std.math.log2_int(u32, @max(size.width, size.height)) + 1
    else
        1;
    const method = if (level_count > 1) try mipmaps.selectMethod(format, true) else null;
    if (method == .storage) try mipmaps.validateStorageSize(size);
    return gctx.createTexture(.{
        .usage = .{ .texture_binding = true, .copy_dst = true, .render_attachment = method == .render },
        .size = size,
        .format = format,
        .mip_level_count = level_count,
    });
}

pub fn loadTextureIntoGpu(
    gctx: *zgpu.GraphicsContext,
    allocator: std.mem.Allocator,
    image: zstbi.Image,
    options_maybe: ?LoadTextureOptions,
) !TextureDescriptor {
    const options: LoadTextureOptions = options_maybe orelse .{};
    const format = try imageFormat(image, options);

    const texture_handle = try createTexture(gctx, format, .{ .width = image.width, .height = image.height }, options.generate_mipmaps);

    errdefer gctx.destroyResource(texture_handle);

    const view_handle = gctx.createTextureView(texture_handle, .{});

    errdefer gctx.releaseResource(view_handle);

    const texture = gctx.lookupResource(texture_handle) orelse return error.TextureIsNoAvailable;
    const view = gctx.lookupResource(view_handle) orelse return error.ViewIsNoAvailable;

    gctx.queue.writeTexture(
        .{ .texture = texture },
        .{
            .bytes_per_row = image.bytes_per_row,
            .rows_per_image = image.height,
        },
        .{ .width = image.width, .height = image.height },
        u8,
        image.data,
    );

    const texture_descriptor = TextureDescriptor{
        .texture_handle = texture_handle,
        .texture = texture,
        .view_handle = view_handle,
        .view = view,
    };

    if (options.generate_mipmaps) {
        try texture_descriptor.generateMipmaps(gctx, allocator);
    }

    return texture_descriptor;
}

pub fn loadCubeTextureIntoGpu(
    gctx: *zgpu.GraphicsContext,
    allocator: std.mem.Allocator,
    images: [6]zstbi.Image,
    options_maybe: ?LoadTextureOptions,
) !TextureDescriptor {
    const options: LoadTextureOptions = options_maybe orelse .{};
    const first = images[0];
    const format = try imageFormat(first, options);
    if (first.width != first.height) return error.NonSquareCubemapFace;
    for (images[1..]) |image| {
        if (image.width != first.width or image.height != first.height or
            image.num_components != first.num_components or image.bytes_per_component != first.bytes_per_component or image.is_hdr != first.is_hdr)
            return error.MismatchedCubemapFaces;
    }

    const texture_handle = try createTexture(gctx, format, .{
        .width = first.width,
        .height = first.height,
        .depth_or_array_layers = 6,
    }, options.generate_mipmaps);

    errdefer gctx.destroyResource(texture_handle);

    const view_handle = gctx.createTextureView(texture_handle, .{
        .dimension = .tvdim_cube,
    });

    errdefer gctx.releaseResource(view_handle);

    const texture = gctx.lookupResource(texture_handle) orelse return error.TextureIsNoAvailable;
    const view = gctx.lookupResource(view_handle) orelse return error.ViewIsNoAvailable;

    for (images, 0..) |image, i| {
        gctx.queue.writeTexture(
            .{
                .texture = texture,
                .origin = .{ .z = @intCast(i) },
            },
            .{
                .bytes_per_row = image.bytes_per_row,
                .rows_per_image = image.height,
            },
            .{ .width = image.width, .height = image.height },
            u8,
            image.data,
        );
    }

    const texture_descriptor = TextureDescriptor{
        .texture_handle = texture_handle,
        .texture = texture,
        .view_handle = view_handle,
        .view = view,
    };

    if (options.generate_mipmaps) {
        try texture_descriptor.generateMipmaps(gctx, allocator);
    }

    return texture_descriptor;
}
