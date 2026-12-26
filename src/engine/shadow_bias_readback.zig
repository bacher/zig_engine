//! Measure raster bias and hardware percentage-closer filtering on the GPU.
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
    \\@group(0) @binding(1) var comparison: sampler_comparison;
    \\@group(0) @binding(2) var<storage, read> receivers: array<vec4f>;
    \\@group(0) @binding(3) var<storage, read_write> samples: array<vec4f>;
    \\@vertex fn renderCaster(@location(0) clip: vec3f) -> @builtin(position) vec4f {
    \\    return vec4f(clip, 1);
    \\}
    \\@compute @workgroup_size(1)
    \\fn check(@builtin(global_invocation_id) id: vec3u) {
    \\    let receiver = receivers[id.x];
    \\    let layer = i32(receiver.w);
    \\    let clip = vec4f(receiver.xyz, 1);
    \\    let texel = vec2i(shadowClipToUv(clip) * vec2f(textureDimensions(map)));
    \\    let stored = textureLoad(map, texel, layer, 0);
    \\    let factor = sampleShadowLayer(map, comparison, clip, layer);
    \\    let equal_depth = sampleShadowLayer(map, comparison, vec4f(clip.xy, stored, 1), layer);
    \\    samples[id.x] = vec4f(stored, factor, equal_depth, 0);
    \\}
;

const width = 64;
const wall_height = 2;
const wall_start = 4;
const wall_axes = [_]usize{ 0, 1 };
const height = wall_start + wall_axes.len * wall_height;
const sample_x = width / 2;
const slopes = [_]f32{ 0.75, 5, 0 };
const yaws = [_]f32{ 0, std.math.pi / 6.0 };
const wall_probes = [_]struct { phase: f32, gap_texels: f32, factor: f32 }{
    .{ .phase = 0.75, .gap_texels = 0, .factor = 1 },
    .{ .phase = 0.95, .gap_texels = 0, .factor = 1 },
    .{ .phase = 0.95, .gap_texels = 6, .factor = 0.5 },
};
const Probe = struct { row: usize, x_offset: f32, y_offset: f32 = 0, gap_texels: f32, bias_texels: f32, factor: f32 };
const probes = [_]Probe{
    // A point at the far side of its texel sees its own sloped surface.
    .{ .row = 0, .x_offset = 0.45, .gap_texels = 0.45 * slopes[0], .bias_texels = 1.65 * slopes[0], .factor = 1 },
    .{ .row = 1, .x_offset = 0, .gap_texels = 2.25, .bias_texels = 2.5, .factor = 1 },
    .{ .row = 1, .x_offset = 0, .gap_texels = 3, .bias_texels = 2.5, .factor = 0.5 },
    // A one-texel flat caster preserves its nearby contact shadow.
    .{ .row = 2, .x_offset = 0, .gap_texels = 0.5, .bias_texels = 0, .factor = 0.5 },
    .{ .row = 2, .x_offset = 0, .gap_texels = 0.125, .bias_texels = 0, .factor = 1 },
    .{ .row = 2, .x_offset = 1, .gap_texels = 0.5, .bias_texels = 0, .factor = 1 },
    // The caster covers only the top-left of the four texels. The three
    // cleared depths pass comparison and the caster fails. Interpolating
    // depths before comparing would return full light.
    .{ .row = 2, .x_offset = 0.25, .y_offset = 0.375, .gap_texels = 0.5, .bias_texels = 0, .factor = 1 - 0.5 * 0.75 * 0.625 },
};

fn wallDepth(gradient: [2]f32, x: f32, y: f32) f32 {
    return 0.5 + gradient[0] * (x - width * 0.5) + gradient[1] * (y - wall_height * 0.5);
}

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
        .size = .{ .width = width, .height = height, .depth_or_array_layers = yaws.len },
        .format = .depth32_float,
        .usage = .{ .render_attachment = true, .texture_binding = true },
    });
    defer texture.release();
    const texture_view = texture.createView(.{ .dimension = .tvdim_2d_array, .aspect = .depth_only });
    defer texture_view.release();
    const sampler = device.createSampler(ShadowMapTexture.comparison_sampler);
    defer sampler.release();
    const samples_per_layer = probes.len + wall_axes.len * wall_probes.len;
    const sample_count = yaws.len * samples_per_layer;
    const receiver_bytes = sample_count * @sizeOf([4]f32);
    const result_bytes = sample_count * @sizeOf([4]f32);
    const receiver_buffer = device.createBuffer(.{ .size = receiver_bytes, .usage = .{ .storage = true, .copy_dst = true } });
    defer receiver_buffer.release();
    const results = device.createBuffer(.{ .size = result_bytes, .usage = .{ .storage = true, .copy_src = true } });
    defer results.release();
    const mapped = device.createBuffer(.{ .size = result_bytes, .usage = .{ .map_read = true, .copy_dst = true } });
    defer mapped.release();
    const vertices_per_layer = (slopes.len + wall_axes.len) * 3;
    const vertices_size = yaws.len * vertices_per_layer * @sizeOf([3]f32);
    const vertices = device.createBuffer(.{ .size = vertices_size, .usage = .{ .vertex = true, .copy_dst = true } });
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
    var sun = light_module.DirectionalLight.init(light_module.default_directional_light);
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
        pass.setVertexBuffer(0, vertices, 0, vertices_size);
        for (slopes, 0..) |slope, row| {
            const span = slope * depth_per_texel * width;
            const first_vertex = layer * vertices_per_layer + row * 3;
            queue.writeBuffer(vertices, first_vertex * @sizeOf([3]f32), [3]f32, &.{
                .{ -1, -1, 0.5 - 0.5 * span }, .{ 3, -1, 0.5 + 1.5 * span }, .{ -1, 3, 0.5 - 0.5 * span },
            });
            pass.setViewport(0, @floatFromInt(row), width, 1, 0, cascade.depth_scale);
            if (slope == 0) pass.setScissorRect(sample_x, @intCast(row), 1, 1) else pass.setScissorRect(0, @intCast(row), width, 1);
            pass.draw(3, 1, @intCast(first_vertex), 0);
        }
        // Use the production receiver transform with the fixture's clip frame.
        var receiver_cascade = cascade.*;
        receiver_cascade.clip_from_chunk = zmath.identity();
        for (probes, layer * samples_per_layer..) |probe, index| {
            const center_x = sample_x + 0.5;
            const caster_z = 0.5 + (center_x - width * 0.5) * slopes[probe.row] * depth_per_texel;
            const x = 2 * (center_x + probe.x_offset) / width - 1;
            const y = 1 - 2 * (@as(f32, @floatFromInt(probe.row)) + 0.5 + probe.y_offset) / height;
            const receiver = utils.matApply(receiver_cascade.receiverClipFromChunk(), .{ x, y, caster_z + probe.gap_texels * depth_per_texel, 1 });
            receiver_data[index] = .{ receiver[0], receiver[1], receiver[2], @floatFromInt(layer) };
            stored_depths[index] = if (probe.x_offset >= 1) 1 else (caster_z + probe.bias_texels * depth_per_texel) * cascade.depth_scale;
        }

        const sun_cascade = &sun.cascades[0];
        sun.applyCameraFrustum(sun_cascade, &camera);
        receiver_cascade = sun_cascade.*;
        receiver_cascade.clip_from_chunk = zmath.identity();
        const inverse = sun_cascade.chunk_from_clip;
        const light_clip_per_texel = 2.0 / @as(f32, ShadowMapTexture.resolution);
        const sun_depth_per_texel = sun_cascade.receiver_depth_bias * 4;
        inline for (wall_axes, 0..) |axis, wall| {
            // Keep chunk-space X or Y constant as the light-space u and v
            // change. Crop to a small map while keeping the true texel size.
            const gradient = [2]f32{
                -inverse[0][axis] * light_clip_per_texel / inverse[2][axis],
                inverse[1][axis] * light_clip_per_texel / inverse[2][axis],
            };
            const start_y = wall_start + wall * wall_height;
            const first_vertex = layer * vertices_per_layer + (slopes.len + wall) * 3;
            queue.writeBuffer(vertices, first_vertex * @sizeOf([3]f32), [3]f32, &.{
                .{ -1, -1, wallDepth(gradient, 0, wall_height) },
                .{ 3, -1, wallDepth(gradient, 2 * width, wall_height) },
                .{ -1, 3, wallDepth(gradient, 0, -wall_height) },
            });
            pass.setViewport(0, @floatFromInt(start_y), width, wall_height, 0, sun_cascade.depth_scale);
            pass.setScissorRect(0, @intCast(start_y), width, wall_height);
            pass.draw(3, 1, @intCast(first_vertex), 0);

            const slope = @max(@abs(gradient[0]), @abs(gradient[1]));
            const state = ShadowMapTexture.depth_stencil;
            const bias = @min(slope * sun_cascade.depth_scale * state.depth_bias_slope_scale, state.depth_bias_clamp);
            const start = layer * samples_per_layer + probes.len + wall * wall_probes.len;
            for (wall_probes, start..) |probe, index| {
                // Step toward increasing depth on both axes from a texel center.
                const px = sample_x + 0.5 + if (gradient[0] > 0) probe.phase else -probe.phase;
                const py = if (gradient[1] > 0) 0.5 + probe.phase else 1.5 - probe.phase;
                const x = 2 * px / width - 1;
                const y = 1 - 2 * (@as(f32, @floatFromInt(start_y)) + py) / height;
                const depth = wallDepth(gradient, px, py) + probe.gap_texels * sun_depth_per_texel;
                const receiver = utils.matApply(receiver_cascade.receiverClipFromChunk(), .{ x, y, depth, 1 });
                receiver_data[index] = .{ receiver[0], receiver[1], receiver[2], @floatFromInt(layer) };
                stored_depths[index] = wallDepth(gradient, @floor(px) + 0.5, @floor(py) + 0.5) * sun_cascade.depth_scale + bias;
            }
        }
        pass.end();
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
    const values = mapped.getConstMappedRange([4]f32, 0, sample_count) orelse return error.NoMappedGpuResults;
    var wall_failures: usize = 0;
    for (values, stored_depths, 0..) |actual, expected_depth, index| {
        const yaw = yaws[index / samples_per_layer];
        const sample = index % samples_per_layer;
        errdefer std.debug.print("Shadow bias yaw={d}, probe={d}\n", .{ yaw, sample });
        try std.testing.expectApproxEqAbs(expected_depth, actual[0], light_module.shadow_depth_bias_clamp / 64);
        // Hardware may quantize the filtered visibility to 8 bits.
        const factor_tolerance = 0.5 / 255.0;
        if (sample < probes.len) {
            const probe = probes[sample];
            try std.testing.expectApproxEqAbs(probe.factor, actual[1], factor_tolerance);
            if (probe.x_offset == 0 and probe.y_offset == 0) {
                // At a texel center, the comparison must accept its exact stored depth.
                try std.testing.expectEqual(@as(f32, 1), actual[2]);
            }
        } else {
            const wall_sample = sample - probes.len;
            const probe = wall_probes[wall_sample % wall_probes.len];
            if (probe.factor != actual[1]) {
                std.debug.print("Shadow wall yaw={d}, axis={d}, phase={d}, gap={d}: expected factor {d}, found {d}\n", .{
                    yaw, wall_axes[wall_sample / wall_probes.len], probe.phase, probe.gap_texels, probe.factor, actual[1],
                });
                wall_failures += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wall_failures);
}
