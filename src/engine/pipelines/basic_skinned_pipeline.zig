const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;

pub const shader_body = @embedFile("../shaders/basic/skinned_vs.wgsl");
const wgsl_fs = @import("../shadow_cascades.zig").sampling_shader ++ @import("../shadow_debug.zig").fragment(@embedFile("../shaders/basic/fs.wgsl"), "fragment_position.w", false);

const Pipeline = @import("../pipeline.zig").Pipeline;
const BindGroupLayouts = @import("../bind_group_layouts.zig").BindGroupLayouts;
const first_pass_color_with_normals_targets = @import("./_first_pass_color_targets.zig").first_pass_color_with_normals_targets;

pub fn createBasicSkinnedPipeline(
    gctx: *zgpu.GraphicsContext,
    bind_group_layouts: *const BindGroupLayouts,
    wgsl_vs: [:0]const u8,
) Pipeline {
    const pipeline_layout_handle = gctx.createPipelineLayout(&.{
        bind_group_layouts.scene.bind_group_layout_handle,
        bind_group_layouts.regular.bind_group_layout_handle,
        bind_group_layouts.shadow_map.bind_group_layout_handle,
        bind_group_layouts.joints.bind_group_layout_handle,
    });
    defer gctx.releaseResource(pipeline_layout_handle);

    const vs_module = zgpu.createWgslShaderModule(gctx.device, wgsl_vs, "vs");
    defer vs_module.release();

    const fs_module = zgpu.createWgslShaderModule(gctx.device, wgsl_fs, "fs");
    defer fs_module.release();

    const vertex_buffers = [_]wgpu.VertexBufferLayout{
        // position
        .{
            .array_stride = @sizeOf([3]f32),
            .attributes = &.{.{ .format = .float32x3, .offset = 0, .shader_location = 0 }},
            .attribute_count = 1,
        },
        // normal
        .{
            .array_stride = @sizeOf([3]f32),
            .attributes = &.{.{ .format = .float32x3, .offset = 0, .shader_location = 1 }},
            .attribute_count = 1,
        },
        // texcoord
        .{
            .array_stride = @sizeOf([2]f32),
            .attributes = &.{.{ .format = .float32x2, .offset = 0, .shader_location = 2 }},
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
        .label = "basic_skinned_pipeline",
        .primitive = wgpu.PrimitiveState{
            .front_face = .ccw,
            .cull_mode = .back,
            // .cull_mode = .none,
            .topology = .triangle_list,
        },
        .depth_stencil = &wgpu.DepthStencilState{
            .format = .depth32_float,
            .depth_write_enabled = true,
            .depth_compare = .greater,
        },
        .vertex = wgpu.VertexState{
            .module = vs_module,
            .entry_point = "main",
            .buffers = &vertex_buffers,
            .buffer_count = vertex_buffers.len,
        },
        .fragment = &wgpu.FragmentState{
            .module = fs_module,
            .entry_point = "main",
            .targets = &first_pass_color_with_normals_targets,
            .target_count = first_pass_color_with_normals_targets.len,
        },
    };

    const pipeline_handle = gctx.createRenderPipeline(
        pipeline_layout_handle,
        pipeline_descriptor,
    );

    return Pipeline.init(gctx, pipeline_handle);
}
