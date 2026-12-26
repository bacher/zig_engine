//! Measure raster bias and sample the resulting native shadow depths on the GPU.
const std = @import("std");
const zgpu = @import("zgpu");
const wgpu = zgpu.wgpu;
const zmath = @import("zmath");
const Camera = @import("camera.zig").Camera;
const light_module = @import("light.zig");
const utils = @import("utils.zig");
const readback = @import("world_coordinate_readback.zig");
const ShadowMapTexture = @import("textures/shadow_map_texture.zig").ShadowMapTexture;

const shader = @import("shadow_cascades.zig").sampling_shader ++
    \\@group(0) @binding(0) var map: texture_depth_2d_array;
    \\@group(0) @binding(1) var nearest: sampler;
    \\@group(0) @binding(2) var<storage, read> receivers: array<vec4f>;
    \\@group(0) @binding(3) var<storage, read_write> samples: array<vec2f>;
    \\@vertex fn renderCaster(@location(0) clip: vec3f) -> @builtin(position) vec4f {
    \\    return vec4f(clip, 1);
    \\}
    \\@compute @workgroup_size(1)
    \\fn check(@builtin(global_invocation_id) id: vec3u) {
    \\    let receiver = receivers[id.x];
    \\    let layer = i32(receiver.w);
    \\    let clip = vec4f(receiver.xyz, 1);
    \\    let stored = textureSampleLevel(map, nearest, shadowClipToUv(clip), layer, 0);
    \\    samples[id.x] = vec2f(stored, sampleShadowLayer(map, nearest, clip, layer));
    \\}
;

const width = 64;
const sample_x = width / 2;
const slopes = [_]f32{ 0.75, 5, 0 };
const yaws = [_]f32{ 0, std.math.pi / 6.0 };
const debug_caps = if (@import("shadow_debug.zig").enabled) [_]f32{ 2, 3.5 } else [_]f32{};
const Probe = struct { row: usize, x_offset: f32, gap_texels: f32, bias_texels: f32, factor: f32 };
const probes = [_]Probe{
    // A point at the far side of its texel sees its own sloped surface.
    .{ .row = 0, .x_offset = 0.45, .gap_texels = 0.45 * slopes[0], .bias_texels = slopes[0], .factor = 1 },
    .{ .row = 1, .x_offset = 0, .gap_texels = 1.75, .bias_texels = 2, .factor = 1 },
    .{ .row = 1, .x_offset = 0, .gap_texels = 2.5, .bias_texels = 2, .factor = 0.5 },
    // A one-texel flat caster preserves its nearby contact shadow.
    .{ .row = 2, .x_offset = 0, .gap_texels = 0.5, .bias_texels = 0, .factor = 0.5 },
    .{ .row = 2, .x_offset = 0, .gap_texels = 0.125, .bias_texels = 0, .factor = 1 },
    .{ .row = 2, .x_offset = 1, .gap_texels = 0.5, .bias_texels = 0, .factor = 1 },
};

pub fn check(device: wgpu.Device, mapping: *readback.MapResponse) !void {
    const module = zgpu.createWgslShaderModule(device, shader, "shadow bias readback");
    defer module.release();
    const cast_pipeline = device.createRenderPipeline(.{
        .vertex = .{ .module = module, .entry_point = "renderCaster", .buffer_count = 1, .buffers = &.{.{
            .array_stride = @sizeOf([3]f32),
            .attribute_count = 1,
            .attributes = &.{.{ .format = .float32x3, .shader_location = 0, .offset = 0 }},
        }} },
        .depth_stencil = &ShadowMapTexture.depth_stencil,
    });
    defer cast_pipeline.release();
    const sample_pipeline = device.createComputePipeline(.{ .compute = .{ .module = module, .entry_point = "check" } });
    defer sample_pipeline.release();
    const texture = device.createTexture(.{
        .size = .{ .width = width, .height = slopes.len, .depth_or_array_layers = yaws.len + debug_caps.len },
        .format = .depth32_float,
        .usage = .{ .render_attachment = true, .texture_binding = true },
    });
    defer texture.release();
    const texture_view = texture.createView(.{ .dimension = .tvdim_2d_array, .aspect = .depth_only });
    defer texture_view.release();
    const sampler = device.createSampler(.{});
    defer sampler.release();
    const standard_samples = yaws.len * probes.len;
    const sample_count = standard_samples + debug_caps.len * 2;
    const receiver_bytes = sample_count * @sizeOf([4]f32);
    const result_bytes = sample_count * @sizeOf([2]f32);
    const receiver_buffer = device.createBuffer(.{ .size = receiver_bytes, .usage = .{ .storage = true, .copy_dst = true } });
    defer receiver_buffer.release();
    const results = device.createBuffer(.{ .size = result_bytes, .usage = .{ .storage = true, .copy_src = true } });
    defer results.release();
    const mapped = device.createBuffer(.{ .size = result_bytes, .usage = .{ .map_read = true, .copy_dst = true } });
    defer mapped.release();
    const vertex_bytes = (yaws.len * slopes.len + debug_caps.len) * 3 * @sizeOf([3]f32);
    const vertices = device.createBuffer(.{ .size = vertex_bytes, .usage = .{ .vertex = true, .copy_dst = true } });
    defer vertices.release();
    const bind_layout = sample_pipeline.getBindGroupLayout(0);
    defer bind_layout.release();
    const entries = [_]wgpu.BindGroupEntry{
        .{ .binding = 0, .texture_view = texture_view, .size = 0 },
        .{ .binding = 1, .sampler = sampler, .size = 0 },
        .{ .binding = 2, .buffer = receiver_buffer, .size = receiver_bytes },
        .{ .binding = 3, .buffer = results, .size = result_bytes },
    };
    const binding = device.createBindGroup(.{ .layout = bind_layout, .entries = &entries, .entry_count = entries.len });
    defer binding.release();
    const queue = device.getQueue();
    defer queue.release();
    const encoder = device.createCommandEncoder(null);
    defer encoder.release();

    var camera = Camera.init(&@import("test_world.zig").layout, 16.0 / 9.0);
    var light = light_module.DirectionalLight.init(.{ .direction = .{ 1, 0, 0, 0 }, .color = @splat(1), .intensity = 1 });
    var receiver_data: [sample_count][4]f32 = undefined;
    var stored_depths: [sample_count]f32 = undefined;
    for (yaws, 0..) |yaw, layer| {
        camera.updateView(zmath.rotationY(yaw));
        const cascade = &light.cascades[0];
        light.applyCameraFrustum(cascade, &camera);
        const texel_width = 2 / (@abs(cascade.clip_from_chunk[1][0]) * ShadowMapTexture.resolution);
        const depth_per_texel = @abs(cascade.clip_from_chunk[0][2]) * texel_width;
        const view = texture.createView(.{ .dimension = .tvdim_2d, .base_array_layer = @intCast(layer), .array_layer_count = 1, .aspect = .depth_only });
        defer view.release();
        const pass = encoder.beginRenderPass(.{
            .color_attachments = null,
            .color_attachment_count = 0,
            .depth_stencil_attachment = &.{ .view = view, .depth_load_op = .clear, .depth_store_op = .store, .depth_clear_value = 1 },
        });
        defer pass.release();
        pass.setPipeline(cast_pipeline);
        pass.setVertexBuffer(0, vertices, 0, yaws.len * slopes.len * 3 * @sizeOf([3]f32));
        for (slopes, 0..) |slope, row| {
            const span = slope * depth_per_texel * width;
            const first_vertex = (layer * slopes.len + row) * 3;
            queue.writeBuffer(vertices, first_vertex * @sizeOf([3]f32), [3]f32, &.{
                .{ -1, -1, 0.5 - 0.5 * span }, .{ 3, -1, 0.5 + 1.5 * span }, .{ -1, 3, 0.5 - 0.5 * span },
            });
            pass.setViewport(0, @floatFromInt(row), width, 1, 0, cascade.depth_scale);
            if (slope == 0) pass.setScissorRect(sample_x, @intCast(row), 1, 1) else pass.setScissorRect(0, @intCast(row), width, 1);
            pass.draw(3, 1, @intCast(first_vertex), 0);
        }
        pass.end();

        // Use the production receiver transform with the fixture's clip frame.
        var receiver_cascade = cascade.*;
        receiver_cascade.clip_from_chunk = zmath.identity();
        for (probes, layer * probes.len..) |probe, index| {
            const center_x = sample_x + 0.5;
            const caster_z = 0.5 + (center_x - width * 0.5) * slopes[probe.row] * depth_per_texel;
            const x = 2 * (center_x + probe.x_offset) / width - 1;
            const y = 1 - 2 * (@as(f32, @floatFromInt(probe.row)) + 0.5) / slopes.len;
            const receiver = utils.matApply(receiver_cascade.receiverClipFromChunk(), .{ x, y, caster_z + probe.gap_texels * depth_per_texel, 1 });
            receiver_data[index] = .{ receiver[0], receiver[1], receiver[2], @floatFromInt(layer) };
            stored_depths[index] = if (probe.x_offset >= 1) 1 else (caster_z + probe.bias_texels * depth_per_texel) * cascade.depth_scale;
        }
    }
    if (comptime debug_caps.len != 0) {
        camera.updateView(zmath.identity());
        light.params.direction = .{ 0.2, 0.3, -1, 0 };
        for (debug_caps, 0..) |cap, cap_index| {
            const layer = yaws.len + cap_index;
            light.shadow_debug.applied.max_slope_texels = cap;
            const cascade = &light.cascades[0];
            light.applyCameraFrustum(cascade, &camera);
            const world_from_clip = cascade.chunk_from_clip;
            const clip_step = @as(f32, 2) / ShadowMapTexture.resolution;
            // A vertical voxel X face has constant world X. Solve that plane
            // for its depth change when moving right and down one raster texel.
            const dz_dx = -world_from_clip[0][0] * clip_step / world_from_clip[2][0];
            const dz_dy = world_from_clip[1][0] * clip_step / world_from_clip[2][0];
            const light_depth_row = zmath.transpose(cascade.clip_from_chunk)[2];
            const depth_per_texel = zmath.length3(light_depth_row)[0] * cascade.debug_texel_width;
            try std.testing.expectApproxEqAbs(@as(f32, 4.422), @abs(dz_dx) / depth_per_texel, 0.01);
            try std.testing.expectApproxEqAbs(@as(f32, 2.774), @abs(dz_dy) / depth_per_texel, 0.01);

            const x_span = dz_dx * width;
            const y_span = dz_dy * slopes.len;
            const first_vertex = (yaws.len * slopes.len + cap_index) * 3;
            queue.writeBuffer(vertices, first_vertex * @sizeOf([3]f32), [3]f32, &.{
                .{ -1, -1, 0.5 - 0.5 * x_span + 0.5 * y_span },
                .{ 3, -1, 0.5 + 1.5 * x_span + 0.5 * y_span },
                .{ -1, 3, 0.5 - 0.5 * x_span - 1.5 * y_span },
            });
            const view = texture.createView(.{ .dimension = .tvdim_2d, .base_array_layer = @intCast(layer), .array_layer_count = 1, .aspect = .depth_only });
            defer view.release();
            const pass = encoder.beginRenderPass(.{
                .color_attachments = null,
                .color_attachment_count = 0,
                .depth_stencil_attachment = &.{ .view = view, .depth_load_op = .clear, .depth_store_op = .store, .depth_clear_value = 1 },
            });
            defer pass.release();
            pass.setPipeline(cast_pipeline);
            pass.setVertexBuffer(0, vertices, 0, vertex_bytes);
            pass.setViewport(0, 0, width, slopes.len, 0, cascade.depth_scale);
            pass.draw(3, 1, @intCast(first_vertex), 0);
            pass.end();

            const x_offset: f32 = if (dz_dx < 0) -0.499 else 0.499;
            const y_offset: f32 = if (dz_dy < 0) -0.499 else 0.499;
            const caster_center_z = 0.5 + 0.5 * dz_dx;
            const corner_z = caster_center_z + x_offset * dz_dx + y_offset * dz_dy;
            const x = 2 * (sample_x + 0.5 + x_offset) / width - 1;
            const y = -2 * y_offset / slopes.len;
            var receiver_cascade = cascade.*;
            receiver_cascade.clip_from_chunk = zmath.identity();
            const receiver_matrix = receiver_cascade.receiverClipFromChunk();
            // Sample the face itself and a receiver behind a true caster at
            // the deepest corner that still resolves to the same texel.
            for ([_]f32{ 0, 0.5 }, standard_samples + cap_index * 2..) |gap, index| {
                const receiver = utils.matApply(receiver_matrix, .{ x, y, corner_z + gap * depth_per_texel, 1 });
                receiver_data[index] = .{ receiver[0], receiver[1], receiver[2], @floatFromInt(layer) };
                stored_depths[index] = (caster_center_z + cap * depth_per_texel) * cascade.depth_scale;
            }
        }
    }
    queue.writeBuffer(receiver_buffer, 0, [4]f32, &receiver_data);
    const pass = encoder.beginComputePass(null);
    defer pass.release();
    pass.setPipeline(sample_pipeline);
    pass.setBindGroup(0, binding, null);
    pass.dispatchWorkgroups(sample_count, 1, 1);
    pass.end();
    encoder.copyBufferToBuffer(results, 0, mapped, 0, result_bytes);
    const commands = encoder.finish(null);
    defer commands.release();
    queue.submit(&.{commands});
    mapping.* = .{};
    mapped.mapAsync(.{ .read = true }, 0, result_bytes, readback.MapResponse.callback, mapping);
    defer mapped.unmap();
    try readback.waitForCallback(device, &mapping.done);
    try std.testing.expectEqual(wgpu.BufferMapAsyncStatus.success, mapping.status);
    const values = mapped.getConstMappedRange([2]f32, 0, sample_count) orelse return error.NoMappedGpuResults;
    for (values[0..standard_samples], stored_depths[0..standard_samples], 0..) |actual, expected_depth, index| {
        errdefer std.debug.print("Shadow bias yaw={d}, probe={d}\n", .{ yaws[index / probes.len], index % probes.len });
        try std.testing.expectApproxEqAbs(expected_depth, actual[0], light_module.shadow_depth_bias_clamp / 64);
        try std.testing.expectEqual(probes[index % probes.len].factor, actual[1]);
    }
    for (debug_caps, 0..) |cap, cap_index| {
        const index = standard_samples + cap_index * 2;
        errdefer std.debug.print("Diagonal shadow bias cap={d}\n", .{cap});
        try std.testing.expectApproxEqAbs(stored_depths[index], values[index][0], light_module.shadow_depth_bias_clamp / 64);
        const self_factor: f32 = if (cap == 2) 0.5 else 1;
        try std.testing.expectEqual(self_factor, values[index][1]);
        try std.testing.expectEqual(@as(f32, 0.5), values[index + 1][1]);
    }
}
