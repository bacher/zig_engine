const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

pub const shader_body = @embedFile("../shaders/voxel/block_geometry.wgsl") ++ @embedFile("../shaders/voxel/geometry.wgsl") ++ @embedFile("../shaders/shadow_map/voxel_vs.wgsl");

const Pipeline = @import("../pipeline.zig").Pipeline;
const BindGroupLayouts = @import("../bind_group_layouts.zig").BindGroupLayouts;

pub fn createShadowMapVoxelPipeline(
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
        bind_group_layouts.voxel.bind_group_layout_handle,
    });
    defer gctx.releaseResource(pipeline_layout_handle);

    const vs_module = zgpu.createWgslShaderModule(gctx.device, wgsl_vs, "vs");
    defer vs_module.release();

    const vertex_buffers = [_]wgpu.VertexBufferLayout{};

    const pipeline_descriptor = wgpu.RenderPipelineDescriptor{
        .label = "shadow_map_voxel_pipeline",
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
