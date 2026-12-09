//! Models created through Engine helpers are engine-owned. Scene objects borrow them.
//! The deinit methods below are for the owning engine and failed-construction rollback.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

const ModelDescriptor = @import("./display_object_descriptors/model_descriptor.zig").ModelDescriptor;
const WindowBoxDescriptor = @import("./display_object_descriptors/window_box_descriptor.zig").WindowBoxDescriptor;
const SkyBoxDescriptor = @import("./display_object_descriptors/skybox_descriptor.zig").SkyBoxDescriptor;
const SkyBoxCubemapDescriptor = @import("./display_object_descriptors/skybox_cubemap_descriptor.zig").SkyBoxCubemapDescriptor;
const PrimitiveDescriptor = @import("./display_object_descriptors/primitive_descriptor.zig").PrimitiveDescriptor;
const CubeWireframeDescriptor = @import("./display_object_descriptors/cube_wireframe_descriptor.zig").CubeWireframeDescriptor;
const BindGroup = @import("./bind_group.zig").BindGroup;
const skeletal_animation = @import("./skeletal_animation.zig");

pub const Model = struct {
    model_descriptor: ModelDescriptor,
    bind_group: BindGroup,
    skeletal_animation_data: ?skeletal_animation.SkeletalAnimationData = null,

    pub fn deinit(model: Model, gctx: *zgpu.GraphicsContext) void {
        model.bind_group.deinit(gctx);
        model.model_descriptor.deinit(gctx);
        if (model.skeletal_animation_data) |data| {
            data.deinit();
        }
    }

    pub fn getSkeletalAnimationData(model: *const Model) ?*const skeletal_animation.SkeletalAnimationData {
        if (model.skeletal_animation_data) |*data| {
            return data;
        }

        return null;
    }
};

// TODO:
// SkyBoxModel and Model are essentially the same type, but I had to distinguish them
// because I need something to be able to choose the right pipeline.
// So maybe it makes sense to reuse Model but add some additional flag to address
// pipeline problem.
pub const SkyBoxModel = struct {
    model_descriptor: SkyBoxDescriptor,
    bind_group: BindGroup,

    pub fn deinit(model: SkyBoxModel, gctx: *zgpu.GraphicsContext) void {
        model.bind_group.deinit(gctx);
        model.model_descriptor.deinit(gctx);
    }
};

// TODO:
// SkyBoxModel and Model are essentially the same type, but I had to distinguish them
// because I need something to be able to choose the right pipeline.
// So maybe it makes sense to reuse Model but add some additional flag to address
// pipeline problem.
pub const SkyBoxCubemapModel = struct {
    model_descriptor: SkyBoxCubemapDescriptor,
    bind_group: BindGroup,

    pub fn deinit(model: SkyBoxCubemapModel, gctx: *zgpu.GraphicsContext) void {
        model.bind_group.deinit(gctx);
        model.model_descriptor.deinit(gctx);
    }
};

pub const WindowBoxModel = struct {
    model_descriptor: WindowBoxDescriptor,
    bind_group: BindGroup,

    pub fn deinit(model: WindowBoxModel, gctx: *zgpu.GraphicsContext) void {
        model.bind_group.deinit(gctx);
        model.model_descriptor.deinit(gctx);
    }
};

pub const PrimitiveModel = struct {
    model_descriptor: PrimitiveDescriptor,
    bind_group: BindGroup,

    pub fn deinit(model: PrimitiveModel, gctx: *zgpu.GraphicsContext) void {
        model.bind_group.deinit(gctx);
        model.model_descriptor.deinit(gctx);
    }
};

pub const CubeWireframeModel = struct {
    model_descriptor: CubeWireframeDescriptor,
    /// Borrowed from Engine.bind_group_lines.
    bind_group: BindGroup,

    pub fn deinit(model: @This(), gctx: *zgpu.GraphicsContext) void {
        model.model_descriptor.deinit(gctx);
    }
};

pub const TerrainHeightMapModel = struct {
    bind_group: BindGroup,
    /// textureLoad(...).r / 65535 in terrainVertex; derived from the bound view's format.
    max_height: f32 = 1,

    pub fn maxHeightForView(view: zgpu.TextureViewInfo) error{InvalidTerrainHeightFormat}!f32 {
        const max_sample: f32 = switch (view.format) {
            .stencil8 => if (view.aspect == .all or view.aspect == .stencil_only) 255 else return error.InvalidTerrainHeightFormat,
            .depth24_plus_stencil8, .depth32_float_stencil8 => if (view.aspect == .stencil_only) 255 else return error.InvalidTerrainHeightFormat,
            else => color: {
                if (view.aspect != .all) return error.InvalidTerrainHeightFormat;
                break :color switch (view.format) {
                    .r8_uint, .rg8_uint, .rgba8_uint => 255,
                    .r16_uint, .rg16_uint, .rgba16_uint => 65535,
                    .r32_uint, .rg32_uint, .rgba32_uint => @floatFromInt(std.math.maxInt(u32)),
                    else => return error.InvalidTerrainHeightFormat,
                };
            },
        };
        return max_sample / 65535.0;
    }

    // Input textures and the sampler are borrowed; this model owns only its binding.
    pub fn deinit(model: *const TerrainHeightMapModel, gctx: *zgpu.GraphicsContext) void {
        model.bind_group.deinit(gctx);
    }
};
