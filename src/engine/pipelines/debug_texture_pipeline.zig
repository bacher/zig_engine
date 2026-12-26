const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const camera_depth = @import("../camera_depth.zig");

const wgsl_vs = @embedFile("../shaders/debug_texture/vs.wgsl");
const wgsl_fs = @embedFile("../shaders/gbuffer.wgsl") ++ @embedFile("../shaders/color_space.wgsl") ++ @embedFile("../shaders/debug_texture/fs.wgsl");

const Pipeline = @import("../pipeline.zig").Pipeline;
const BindGroupLayouts = @import("../bind_group_layouts.zig").BindGroupLayouts;

pub fn createDebugTexturePipeline(
    gctx: *zgpu.GraphicsContext,
    bind_group_layouts: *const BindGroupLayouts,
) Pipeline {
    const pipeline_layout_handle = gctx.createPipelineLayout(&.{
        bind_group_layouts.debug_texture.bind_group_layout_handle,
    });
    defer gctx.releaseResource(pipeline_layout_handle);

    const vs_module = zgpu.createWgslShaderModule(gctx.device, wgsl_vs, "vs");
    defer vs_module.release();

    const fs_module = zgpu.createWgslShaderModule(gctx.device, wgsl_fs, "fs");
    defer fs_module.release();

    const color_targets = @import("_first_pass_color_targets.zig").first_pass_color_with_normals_targets;

    const pipeline_descriptor = wgpu.RenderPipelineDescriptor{
        .label = "debug_texture_pipeline",
        .primitive = wgpu.PrimitiveState{
            .front_face = .ccw,
            .cull_mode = .back,
            .topology = .triangle_list,
        },
        .depth_stencil = &wgpu.DepthStencilState{
            .format = camera_depth.format,
            // The inset is in screen space. Preserve scene depth for SSAO and overlays.
            .depth_write_enabled = false,
            .depth_compare = .always,
        },
        .vertex = wgpu.VertexState{
            .module = vs_module,
            .entry_point = "main",
            .buffers = &.{},
            .buffer_count = 0,
        },
        .fragment = &wgpu.FragmentState{
            .module = fs_module,
            .entry_point = "main",
            .targets = &color_targets,
            .target_count = color_targets.len,
        },
    };

    const pipeline_handle = gctx.createRenderPipeline(
        pipeline_layout_handle,
        pipeline_descriptor,
    );

    return Pipeline.init(gctx, pipeline_handle);
}
