const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

const ViewInstance = struct {
    view: wgpu.TextureView,
    view_handle: zgpu.TextureViewHandle,
};

pub const ShadowMapTexture = struct {
    pub const resolution = @import("../light.zig").shadow_map_resolution;
    pub const clear_depth: f32 = 1;
    pub const comparison_sampler = wgpu.SamplerDescriptor{
        .address_mode_u = .clamp_to_edge,
        .address_mode_v = .clamp_to_edge,
        .mag_filter = .linear,
        .min_filter = .linear,
        .compare = .less_equal,
    };
    pub const depth_stencil = wgpu.DepthStencilState{
        .format = .depth32_float,
        .depth_write_enabled = true,
        .depth_compare = .less,
        .depth_bias_slope_scale = @import("../light.zig").shadow_depth_bias_slope_scale,
        .depth_bias_clamp = @import("../light.zig").shadow_depth_bias_clamp,
    };

    texture: zgpu.TextureHandle,
    sampler: zgpu.SamplerHandle,
    array_view: ViewInstance,
    layers_views: [3]ViewInstance,

    pub fn init(gctx: *zgpu.GraphicsContext) ShadowMapTexture {
        var layers_views: [3]ViewInstance = undefined;
        const texture = gctx.createTexture(.{
            .usage = .{ .render_attachment = true, .texture_binding = true },
            .dimension = .tdim_2d,
            .size = .{
                .width = resolution,
                .height = resolution,
                .depth_or_array_layers = layers_views.len,
            },
            .format = depth_stencil.format,
            .mip_level_count = 1,
            .sample_count = 1,
        });

        const array_view_handle = gctx.createTextureView(texture, .{ .dimension = .tvdim_2d_array, .aspect = .depth_only });
        const array_view = gctx.lookupResource(array_view_handle) orelse @panic("Can't create a texture");

        for (&layers_views, 0..) |*layer_view, i| {
            const layer_view_handle = gctx.createTextureView(texture, .{
                .dimension = .tvdim_2d,
                .base_array_layer = @intCast(i),
                .array_layer_count = 1,
                .aspect = .depth_only,
            });

            const view = gctx.lookupResource(layer_view_handle) orelse @panic("Can't create a texture");

            layer_view.* = .{
                .view = view,
                .view_handle = layer_view_handle,
            };
        }

        return .{
            .texture = texture,
            .sampler = gctx.createSampler(comparison_sampler),
            .array_view = .{
                .view = array_view,
                .view_handle = array_view_handle,
            },
            .layers_views = layers_views,
        };
    }

    pub fn deinit(gctx: *zgpu.GraphicsContext, shadow_map_texture: ShadowMapTexture) void {
        gctx.releaseResource(shadow_map_texture.sampler);
        gctx.releaseResource(shadow_map_texture.array_view.view_handle);
        for (shadow_map_texture.layers_views) |layer_view| {
            gctx.releaseResource(layer_view.view_handle);
        }
        gctx.destroyResource(shadow_map_texture.texture);
    }
};
