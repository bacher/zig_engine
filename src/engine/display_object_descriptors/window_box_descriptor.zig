const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zstbi = @import("zstbi");
const gltf_loader = @import("gltf_loader");

const types = @import("../types.zig");
const load_buffer = @import("../load_buffer.zig");
const load_texture = @import("../load_texture.zig");
const quad = @import("../shape_generation/quad.zig");
const texture_loader = @import("../texture_loader.zig");

pub const WindowBoxDescriptor = struct {
    position: types.BufferDescriptor,
    color_texture: types.TextureDescriptor,
    geometry_bounds: types.GeometryBounds,

    pub fn init(
        gctx: *zgpu.GraphicsContext,
        allocator: std.mem.Allocator,
        texture_filename: []const u8,
    ) !WindowBoxDescriptor {
        var color_texture_image = try texture_loader.loadTextureData(allocator, texture_filename);
        defer color_texture_image.deinit();

        var quad_data = try quad.initCenteredQuad(allocator);
        defer quad_data.deinit(allocator);

        // TODO: Can we omit using of gltf_loader.ModelBuffer?
        const vertex_data = gltf_loader.ModelBuffer{
            .type = .float,
            .component_number = 3,
            .elements_count = @intCast(quad_data.data.len),
            .byte_length = @intCast(@sizeOf([3]f32) * quad_data.data.len),
            .buffer = quad_data.buffer,
        };

        const positions_buffer_info = try load_buffer.loadBufferIntoGpu(
            gctx,
            .vertex,
            vertex_data,
        );
        errdefer positions_buffer_info.deinit(gctx);

        const color_texture = try load_texture.loadTextureIntoGpu(
            gctx,
            allocator,
            color_texture_image,
            .{ .generate_mipmaps = true, .srgb = true },
        );

        return .{
            .position = positions_buffer_info,
            .color_texture = color_texture,
            .geometry_bounds = quad_data.bounding_box,
        };
    }

    pub fn deinit(self: WindowBoxDescriptor, gctx: *zgpu.GraphicsContext) void {
        self.position.deinit(gctx);
        self.color_texture.deinit(gctx);
    }
};
