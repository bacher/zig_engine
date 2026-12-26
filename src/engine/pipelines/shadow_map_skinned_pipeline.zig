const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

pub const shader_body = @embedFile("../shaders/shadow_map/skinned_vs.wgsl");

const Pipeline = @import("../pipeline.zig").Pipeline;
const BindGroupLayouts = @import("../bind_group_layouts.zig").BindGroupLayouts;

pub fn createShadowMapSkinnedPipeline(
    gctx: *zgpu.GraphicsContext,
    bind_group_layouts: *const BindGroupLayouts,
    wgsl_vs: [:0]const u8,
) Pipeline {
    return createWithRasterState(gctx, bind_group_layouts, wgsl_vs, &@import("../textures/shadow_map_texture.zig").ShadowMapTexture.depth_stencil, null);
}

pub fn createWithRasterState(
    gctx: *zgpu.GraphicsContext,
    bind_group_layouts: *const BindGroupLayouts,
    wgsl_vs: [:0]const u8,
    depth_stencil: *const wgpu.DepthStencilState,
    cull_override: ?wgpu.CullMode,
) Pipeline {
    const pipeline_layout_handle = gctx.createPipelineLayout(&.{
        bind_group_layouts.scene.bind_group_layout_handle,
        bind_group_layouts.joints.bind_group_layout_handle,
    });
    defer gctx.releaseResource(pipeline_layout_handle);

    const vs_module = zgpu.createWgslShaderModule(gctx.device, wgsl_vs, "vs");
    defer vs_module.release();

    const vertex_buffers = [_]wgpu.VertexBufferLayout{
        // position
        .{
            .array_stride = @sizeOf([3]f32),
            .attributes = &.{.{ .format = .float32x3, .offset = 0, .shader_location = 0 }},
            .attribute_count = 1,
        },
        // joints
        .{
            .array_stride = @sizeOf([4]u32),
            .attributes = &.{.{ .format = .uint32x4, .offset = 0, .shader_location = 3 }},
            .attribute_count = 1,
        },
        // weights
        .{
            .array_stride = @sizeOf([4]f32),
            .attributes = &.{.{ .format = .float32x4, .offset = 0, .shader_location = 4 }},
            .attribute_count = 1,
        },
    };

    const pipeline_descriptor = wgpu.RenderPipelineDescriptor{
        .label = "shadow_map_skinned_pipeline",
        .primitive = wgpu.PrimitiveState{
            .front_face = .ccw,
            .cull_mode = cull_override orelse .back,
            .topology = .triangle_list,
        },
        .depth_stencil = depth_stencil,
        .vertex = wgpu.VertexState{
            .module = vs_module,
            .entry_point = "main",
            .buffers = &vertex_buffers,
            .buffer_count = vertex_buffers.len,
        },
    };

    const pipeline_handle = gctx.createRenderPipeline(
        pipeline_layout_handle,
        pipeline_descriptor,
    );

    return Pipeline.init(gctx, pipeline_handle);
}
