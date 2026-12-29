//! Camera-space block drawn in the application's depth-tested 3D overlay pass.
const GPU_Mat = @import("gpu_types.zig").GPU_Mat;
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const camera_depth = @import("camera_depth.zig");
const zmath = @import("zmath");
const utils = @import("utils.zig");
const BlockType = @import("voxel/voxel_chunk.zig").BlockType;
const RenderMaterial = @import("voxel/voxel_chunk.zig").RenderMaterial;
const Pipeline = @import("pipeline.zig").Pipeline;
const BindGroup = @import("bind_group.zig").BindGroup;
const food_container = @import("food_container.zig");
const display_color = @import("display_color.zig");
const GPU_DisplaySettings = display_color.GPU_DisplaySettings;

pub const shader = @embedFile("shaders/voxel/block_geometry.wgsl") ++ @embedFile("shaders/voxel/adaptive_geometry.wgsl") ++ @embedFile("shaders/voxel/pallet_geometry.wgsl") ++ @embedFile("shaders/voxel/sapling_geometry.wgsl") ++ food_container.shader ++ display_color.shader ++ @embedFile("shaders/voxel/material_color.wgsl") ++ @embedFile("shaders/held_block.wgsl");

pub fn vertexCount(block: BlockType) u32 {
    return switch (block) {
        .pallet => 288,
        .basket, .food_crate => food_container.vertex_count,
        .sapling => 4 * 36,
        .country_road_adaptive, .custom => @import("voxel/custom_block.zig").adaptive_vertex_count,
        else => 36,
    };
}

pub const Pose = @import("held_item_pose.zig").Pose;

/// Field order matches shaders/held_block.wgsl.
pub const GPU_Uniform = extern struct {
    clip_from_block: GPU_Mat,
    view_from_block: GPU_Mat,
    material: [2]u32,
    exposure_ev: f32 = 0,
    tone_mapper: u32 = 0,

    pub fn init(projection: zmath.Mat, block: BlockType, fill_level: u4, pose: Pose) GPU_Uniform {
        const view = pose.viewFromItem(projection);
        return .{
            .clip_from_block = GPU_Mat.init(utils.matMul(projection, view)),
            .view_from_block = GPU_Mat.init(view),
            .material = .{ @backingInt(RenderMaterial.fromBlock(block)), fill_level },
        };
    }
};

comptime {
    // Match HeldBlock in shaders/held_block.wgsl during ordinary application builds.
    std.debug.assert(@sizeOf(GPU_Uniform) == 144);
    std.debug.assert(@offsetOf(GPU_Uniform, "clip_from_block") == 0);
    std.debug.assert(@offsetOf(GPU_Uniform, "view_from_block") == 64);
    std.debug.assert(@offsetOf(GPU_Uniform, "material") == 128);
    std.debug.assert(@offsetOf(GPU_Uniform, "exposure_ev") == 136);
    std.debug.assert(@offsetOf(GPU_Uniform, "tone_mapper") == 140);
}

/// Owns preview GPU resources; borrows the engine's atlas layout and bind group.
pub const Renderer = struct {
    layout: zgpu.BindGroupLayoutHandle,
    buffer: zgpu.BufferHandle,
    binding: BindGroup,
    pipeline: Pipeline,

    pub fn init(gctx: *zgpu.GraphicsContext, atlas_layout: zgpu.BindGroupLayoutHandle, format: wgpu.TextureFormat) Renderer {
        const layout = gctx.createBindGroupLayout(&.{
            zgpu.bufferEntry(0, .{ .vertex = true, .fragment = true }, .uniform, false, @sizeOf(GPU_Uniform)),
        });
        const buffer = gctx.createBuffer(.{
            .label = "held block pose",
            .usage = .{ .uniform = true, .copy_dst = true },
            .size = @sizeOf(GPU_Uniform),
        });
        const binding = gctx.createBindGroup(layout, &.{
            .{ .binding = 0, .buffer_handle = buffer, .size = @sizeOf(GPU_Uniform) },
        });
        const pipeline_layout = gctx.createPipelineLayout(&.{ layout, atlas_layout });
        defer gctx.releaseResource(pipeline_layout);
        const module = zgpu.createWgslShaderModule(gctx.device, shader, "held block");
        defer module.release();
        const targets = [_]wgpu.ColorTargetState{.{ .format = format }};
        const pipeline = gctx.createRenderPipeline(pipeline_layout, .{
            .label = "held block",
            .primitive = .{ .topology = .triangle_list, .front_face = .ccw, .cull_mode = .back },
            .depth_stencil = &camera_depth.opaque_strict,
            .vertex = .{ .module = module, .entry_point = "vs" },
            .fragment = &.{ .module = module, .entry_point = "fs", .targets = &targets, .target_count = targets.len },
        });
        return .{
            .layout = layout,
            .buffer = buffer,
            .binding = .{ .bind_group_handle = binding, .wgpu_bind_group = gctx.lookupResource(binding).? },
            .pipeline = Pipeline.init(gctx, pipeline),
        };
    }

    pub fn deinit(renderer: Renderer, gctx: *zgpu.GraphicsContext) void {
        renderer.pipeline.deinit(gctx);
        renderer.binding.deinit(gctx);
        gctx.releaseResource(renderer.buffer);
        gctx.releaseResource(renderer.layout);
    }

    pub fn draw(renderer: *const Renderer, gctx: *zgpu.GraphicsContext, pass: wgpu.RenderPassEncoder, atlas: wgpu.BindGroup, projection: zmath.Mat, block: BlockType, pose: Pose) void {
        renderer.drawWithFill(gctx, pass, atlas, projection, block, 0, pose);
    }

    pub fn drawWithFill(renderer: *const Renderer, gctx: *zgpu.GraphicsContext, pass: wgpu.RenderPassEncoder, atlas: wgpu.BindGroup, projection: zmath.Mat, block: BlockType, fill_level: u4, pose: Pose) void {
        renderer.drawWithFillAndDisplay(gctx, pass, atlas, projection, block, fill_level, pose, .{});
    }

    pub fn drawWithFillAndDisplay(renderer: *const Renderer, gctx: *zgpu.GraphicsContext, pass: wgpu.RenderPassEncoder, atlas: wgpu.BindGroup, projection: zmath.Mat, block: BlockType, fill_level: u4, pose: Pose, display: GPU_DisplaySettings) void {
        var uniform = GPU_Uniform.init(projection, block, fill_level, pose);
        uniform.exposure_ev = display.exposure_ev;
        uniform.tone_mapper = display.tone_mapper;
        gctx.queue.writeBuffer(gctx.lookupResource(renderer.buffer).?, 0, GPU_Uniform, &.{uniform});
        pass.setPipeline(renderer.pipeline.pipeline_gpu);
        pass.setBindGroup(0, renderer.binding.wgpu_bind_group, null);
        pass.setBindGroup(1, atlas, null);
        pass.draw(vertexCount(block), 1, 0, 0);
    }
};

test "held block pose is centred below the crosshair and clipped by the bottom edge" {
    const pose: Pose = .{};
    for ([_]f32{ 1, 4.0 / 3.0, 16.0 / 9.0, 21.0 / 9.0 }) |aspect| {
        const projection = @import("projection.zig").camera(aspect);
        const uniform = GPU_Uniform.init(projection, .tree_trunk, 0, pose);
        const centre = utils.resolvePosition(utils.matApply(uniform.clip_from_block.toMath(), .{ 0.5, 0.5, 0.5, 1 }));
        try std.testing.expectApproxEqAbs(pose.screen_position[0], centre[0], 0.00001);
        try std.testing.expectApproxEqAbs(pose.screen_position[1], centre[1], 0.00001);
        // The block's upright edges should lean only by the requested roll.
        const up = utils.matApply(uniform.view_from_block.toMath(), .{ 0, 0, 1, 0 });
        try std.testing.expectApproxEqAbs(-pose.rotation_degrees[2] * std.math.pi / 180.0, std.math.atan2(up[0], up[1]), 0.00001);
        var visible_corners: usize = 0;
        var clipped_corners: usize = 0;
        for (0..8) |corner| {
            const position = utils.resolvePosition(utils.matApply(uniform.clip_from_block.toMath(), .{
                @floatFromInt(corner & 1),
                @floatFromInt((corner >> 1) & 1),
                @floatFromInt((corner >> 2) & 1),
                1,
            }));
            try std.testing.expect(position[0] > -1 and position[0] < 1);
            try std.testing.expect(position[1] < 0);
            if (position[1] > -1) visible_corners += 1 else clipped_corners += 1;
            try std.testing.expect(position[2] > 0 and position[2] < 1);
        }
        try std.testing.expect(visible_corners > 0 and clipped_corners > 0);
    }
}
