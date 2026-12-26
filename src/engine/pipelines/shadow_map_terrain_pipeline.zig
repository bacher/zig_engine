const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

const wgsl_vs = @embedFile("../shaders/terrain_height_map/geometry.wgsl") ++ @embedFile("../shaders/shadow_map/terrain_vs.wgsl");

const Pipeline = @import("../pipeline.zig").Pipeline;
const BindGroupLayouts = @import("../bind_group_layouts.zig").BindGroupLayouts;

pub fn createShadowMapTerrainPipeline(
    gctx: *zgpu.GraphicsContext,
    bind_group_layouts: *const BindGroupLayouts,
) Pipeline {
    return createWithRasterState(gctx, bind_group_layouts, &@import("../textures/shadow_map_texture.zig").ShadowMapTexture.depth_stencil, null);
}

pub fn createWithRasterState(
    gctx: *zgpu.GraphicsContext,
    bind_group_layouts: *const BindGroupLayouts,
    depth_stencil: *const wgpu.DepthStencilState,
    cull_override: ?wgpu.CullMode,
) Pipeline {
    const pipeline_layout_handle = gctx.createPipelineLayout(&.{
        bind_group_layouts.terrain_height_map.bind_group_layout_handle,
    });
    defer gctx.releaseResource(pipeline_layout_handle);

    const vs_module = zgpu.createWgslShaderModule(gctx.device, wgsl_vs, "vs");
    defer vs_module.release();

    const vertex_buffers = [_]wgpu.VertexBufferLayout{};

    const pipeline_descriptor = wgpu.RenderPipelineDescriptor{
        .label = "shadow_map_terrain_pipeline",
        .primitive = wgpu.PrimitiveState{
            .front_face = .ccw,
            .cull_mode = cull_override orelse .back,
            .topology = .triangle_strip,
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
