const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

const wgsl_vs = @embedFile("../shaders/quad/vs.wgsl");
const composite_source = @embedFile("../shaders/color_space.wgsl") ++ @embedFile("../shaders/gbuffer.wgsl") ++ @embedFile("../shaders/quad/pbr_neutral.wgsl") ++ @embedFile("../shaders/quad/tone_mapping.wgsl") ++ @embedFile("../shaders/quad/fs_final.wgsl");
pub const fragment_source = "const LIGHTING_DEBUG = true;\n" ++ composite_source;
const release_fragment_source = "const LIGHTING_DEBUG = false;\n" ++ composite_source;

const Pipeline = @import("../pipeline.zig").Pipeline;
const BindGroupLayouts = @import("../bind_group_layouts.zig").BindGroupLayouts;

pub fn createScreenQuadPipeline(
    gctx: *zgpu.GraphicsContext,
    bind_group_layouts: *const BindGroupLayouts,
    output_format: wgpu.TextureFormat,
) Pipeline {
    const pipeline_layout_handle = gctx.createPipelineLayout(&.{
        bind_group_layouts.final_pass.bind_group_layout_handle,
    });
    defer gctx.releaseResource(pipeline_layout_handle);

    const vs_module = zgpu.createWgslShaderModule(gctx.device, wgsl_vs, "vs");
    defer vs_module.release();

    const fs_source = if (@import("builtin").mode == .debug) fragment_source else release_fragment_source;
    const fs_module = zgpu.createWgslShaderModule(gctx.device, fs_source, "final composite");
    defer fs_module.release();

    const color_targets = [_]wgpu.ColorTargetState{.{
        .format = output_format,
    }};

    const pipeline_descriptor = wgpu.RenderPipelineDescriptor{
        .label = "screen_pipeline",
        .primitive = wgpu.PrimitiveState{
            .front_face = .ccw,
            .cull_mode = .none,
            .topology = .triangle_list,
        },
        .depth_stencil = null,
        .vertex = wgpu.VertexState{
            .module = vs_module,
            .entry_point = "main",
            .buffers = &.{}, // no vertex buffers, quad coordinates built-in in vertex shader itself.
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
