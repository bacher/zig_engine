const std = @import("std");

const zmath = @import("zmath");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const mipmaps = @import("textures/mipmaps.zig");

pub const max_skin_joints = 64;

pub const BufferType = enum(u8) {
    index,
    vertex,
};

pub const BufferDescriptor = struct {
    type: BufferType,
    index_format: wgpu.IndexFormat,
    handle: zgpu.BufferHandle,
    gpu_buffer: wgpu.Buffer,
    elements_count: u32,
    buffer_size: u64,

    pub fn deinit(descriptor: BufferDescriptor, gctx: *zgpu.GraphicsContext) void {
        gctx.destroyResource(descriptor.handle);
    }

    pub fn applyVertexBuffer(
        descriptor: *const BufferDescriptor,
        pass: wgpu.RenderPassEncoder,
        slot: u32,
    ) void {
        pass.setVertexBuffer(
            slot,
            descriptor.gpu_buffer,
            0,
            descriptor.buffer_size,
        );
    }

    pub fn applyIndexBuffer(
        descriptor: *const BufferDescriptor,
        pass: wgpu.RenderPassEncoder,
    ) void {
        pass.setIndexBuffer(
            descriptor.gpu_buffer,
            descriptor.index_format,
            0,
            descriptor.buffer_size,
        );
    }
};

pub const TextureDescriptor = struct {
    texture_handle: zgpu.TextureHandle,
    texture: wgpu.Texture,
    view_handle: zgpu.TextureViewHandle,
    view: wgpu.TextureView,

    /// Releases this owned view and texture. Borrowed copies must not call this.
    pub fn deinit(descriptor: TextureDescriptor, gctx: *zgpu.GraphicsContext) void {
        gctx.releaseResource(descriptor.view_handle);
        gctx.destroyResource(descriptor.texture_handle);
    }

    pub fn applyTexture(
        descriptor: *const TextureDescriptor,
        pass: wgpu.RenderPassEncoder,
    ) void {
        _ = descriptor;
        _ = pass;
    }

    pub fn generateMipmaps(
        descriptor: *const TextureDescriptor,
        gctx: *zgpu.GraphicsContext,
        allocator: std.mem.Allocator,
    ) !void {
        const info = gctx.lookupResourceInfo(descriptor.texture_handle) orelse return error.TextureIsNoAvailable;
        if (info.mip_level_count <= 1) return;
        const method = try mipmaps.selectMethod(info.format, info.usage.render_attachment);
        if (info.dimension != .tdim_2d or info.sample_count != 1 or !info.usage.texture_binding)
            return error.InvalidMipmapTexture;
        if (method == .render) return mipmaps.renderLevels(gctx, info);

        if (!info.usage.copy_dst) return error.InvalidMipmapTexture;
        try mipmaps.validateStorageSize(info.size);
        const encoder = gctx.device.createCommandEncoder(null);
        defer encoder.release();
        gctx.generateMipmaps(allocator, encoder, descriptor.texture_handle);
        const commands = encoder.finish(null);
        defer commands.release();
        gctx.submit(&.{commands});
    }
};

const F32x3 = @Vector(3, f32);

pub const GeometryBounds = struct {
    pub const unit_geometry_bounds = GeometryBounds{
        .min = .{ -1.0, -1.0, -1.0 },
        .max = .{ 1.0, 1.0, 1.0 },
        .offset = .{ 0, 0, 0, 0 },
        .radius = std.math.sqrt(3.0),
        .origin_radius = std.math.sqrt(3.0),
    };

    min: F32x3,
    max: F32x3,
    offset: zmath.Vec,
    radius: f32,
    // TODO: @deprecated, not sure where it can be actually used.
    origin_radius: f32,

    pub fn getCenter(self: GeometryBounds) F32x3 {
        return (self.min + self.max) * @as(F32x3, @splat(0.5));
    }
};

pub const GPUBuffer = struct {
    handle: zgpu.BufferHandle,
    buffer: wgpu.Buffer,
    size: usize,
};
